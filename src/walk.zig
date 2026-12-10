//! Generic child enumeration for std.zig.Ast nodes, in source order, without heap allocation.
//!
//! `std.zig.Ast` doesn't ship a "visit children" helper, so this switch covers every
//! `Node.Tag`. `zint --self-check` walks a corpus and verifies every node is reached
//! exactly once from the root, which keeps this table honest across Zig releases.
const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;

pub const Children = struct {
    /// Slots are yielded in order: pre, small, list, post. `.none` slots are skipped.
    pre: [3]Node.OptionalIndex = @splat(.none),
    /// Holds results of `full.*` helpers that returned a slice into a caller buffer.
    small: [2]Node.OptionalIndex = @splat(.none),
    list: []const Node.Index = &.{},
    post: [5]Node.OptionalIndex = @splat(.none),
    i: usize = 0,

    pub fn next(c: *Children) ?Node.Index {
        while (true) {
            const i = c.i;
            const total = c.pre.len + c.small.len + c.list.len + c.post.len;
            if (i >= total) return null;
            c.i += 1;
            var j = i;
            if (j < c.pre.len) {
                if (c.pre[j].unwrap()) |n| return n;
                continue;
            }
            j -= c.pre.len;
            if (j < c.small.len) {
                if (c.small[j].unwrap()) |n| return n;
                continue;
            }
            j -= c.small.len;
            if (j < c.list.len) return c.list[j];
            j -= c.list.len;
            if (c.post[j].unwrap()) |n| return n;
        }
    }

    /// Store a slice that may point into a stack buffer owned by the caller.
    fn setList(c: *Children, slice: []const Node.Index, buf: []const Node.Index) void {
        const in_buf = slice.len != 0 and @intFromPtr(slice.ptr) >= @intFromPtr(buf.ptr) and
            @intFromPtr(slice.ptr) < @intFromPtr(buf.ptr) + buf.len * @sizeOf(Node.Index);
        if (in_buf) {
            std.debug.assert(slice.len <= c.small.len);
            for (slice, 0..) |n, k| c.small[k] = n.toOptional();
        } else {
            c.list = slice;
        }
    }
};

fn opt(n: Node.Index) Node.OptionalIndex {
    return n.toOptional();
}

pub fn children(tree: *const Ast, node: Node.Index) Children {
    var c: Children = .{};
    const tag = tree.nodeTag(node);
    switch (tag) {
        .root => c.list = tree.rootDecls(),

        .test_decl => c.pre[0] = opt(tree.nodeData(node).opt_token_and_node[1]),

        .global_var_decl, .local_var_decl, .simple_var_decl, .aligned_var_decl => {
            const v = tree.fullVarDecl(node).?;
            c.pre = .{ v.ast.type_node, v.ast.align_node, v.ast.addrspace_node };
            c.post[0] = v.ast.section_node;
            c.post[1] = v.ast.init_node;
        },

        .@"errdefer", .@"defer", .@"comptime", .@"nosuspend", .@"suspend", .@"resume", .deref => {
            c.pre[0] = opt(tree.nodeData(node).node);
        },
        .bool_not, .negation, .bit_not, .negation_wrap, .address_of, .@"try", .optional_type => {
            c.pre[0] = opt(tree.nodeData(node).node);
        },

        .@"catch",
        .equal_equal,
        .bang_equal,
        .less_than,
        .greater_than,
        .less_or_equal,
        .greater_or_equal,
        .assign_mul,
        .assign_div,
        .assign_mod,
        .assign_add,
        .assign_sub,
        .assign_shl,
        .assign_shl_sat,
        .assign_shr,
        .assign_bit_and,
        .assign_bit_xor,
        .assign_bit_or,
        .assign_mul_wrap,
        .assign_add_wrap,
        .assign_sub_wrap,
        .assign_mul_sat,
        .assign_add_sat,
        .assign_sub_sat,
        .assign,
        .merge_error_sets,
        .mul,
        .div,
        .mod,
        .mul_wrap,
        .mul_sat,
        .add,
        .sub,
        .array_cat,
        .add_wrap,
        .sub_wrap,
        .add_sat,
        .sub_sat,
        .shl,
        .shl_sat,
        .shr,
        .bit_and,
        .bit_xor,
        .bit_or,
        .@"orelse",
        .bool_and,
        .bool_or,
        .array_type,
        .array_access,
        .array_init_one,
        .array_init_one_comma,
        .slice_open,
        .switch_range,
        .error_union,
        .fn_decl,
        => {
            const d = tree.nodeData(node).node_and_node;
            c.pre[0] = opt(d[0]);
            c.pre[1] = opt(d[1]);
        },

        .for_range => {
            const d = tree.nodeData(node).node_and_opt_node;
            c.pre[0] = opt(d[0]);
            c.pre[1] = d[1];
        },

        .field_access, .unwrap_optional, .grouped_expression, .asm_simple, .asm_input => {
            c.pre[0] = opt(tree.nodeData(node).node_and_token[0]);
        },
        .asm_output => c.pre[0] = tree.nodeData(node).opt_node_and_token[0],

        .assign_destructure => {
            const d = tree.assignDestructure(node);
            c.list = d.ast.variables;
            c.post[0] = opt(d.ast.value_expr);
        },

        .array_type_sentinel => {
            const a = tree.fullArrayType(node).?;
            c.pre = .{ opt(a.ast.elem_count), a.ast.sentinel, opt(a.ast.elem_type) };
        },
        .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range => {
            const p = tree.fullPtrType(node).?;
            // Source order: sentinel, align(..:start:end), addrspace, child.
            c.pre = .{ p.ast.sentinel, p.ast.align_node, p.ast.bit_range_start };
            c.post = .{ p.ast.bit_range_end, p.ast.addrspace_node, opt(p.ast.child_type), .none, .none };
        },
        .slice, .slice_sentinel => {
            const s = tree.fullSlice(node).?;
            c.pre = .{ opt(s.ast.sliced), opt(s.ast.start), s.ast.end };
            c.post[0] = s.ast.sentinel;
        },

        .array_init_dot_two, .array_init_dot_two_comma, .array_init_dot, .array_init_dot_comma, .array_init, .array_init_comma => {
            var buf: [2]Node.Index = undefined;
            const a = tree.fullArrayInit(&buf, node).?;
            c.pre[0] = a.ast.type_expr;
            c.setList(a.ast.elements, &buf);
        },
        .struct_init_one,
        .struct_init_one_comma,
        .struct_init_dot_two,
        .struct_init_dot_two_comma,
        .struct_init_dot,
        .struct_init_dot_comma,
        .struct_init,
        .struct_init_comma,
        => {
            var buf: [2]Node.Index = undefined;
            const s = tree.fullStructInit(&buf, node).?;
            c.pre[0] = s.ast.type_expr;
            c.setList(s.ast.fields, &buf);
        },
        .call_one, .call_one_comma, .call, .call_comma => {
            var buf: [1]Node.Index = undefined;
            const call = tree.fullCall(&buf, node).?;
            c.pre[0] = opt(call.ast.fn_expr);
            c.setList(call.ast.params, &buf);
        },
        .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
            var buf: [2]Node.Index = undefined;
            c.setList(tree.builtinCallParams(&buf, node).?, &buf);
        },
        .@"switch", .switch_comma => {
            const s = tree.fullSwitch(node).?;
            c.pre[0] = opt(s.ast.condition);
            c.list = s.ast.cases;
        },
        .switch_case_one, .switch_case_inline_one, .switch_case, .switch_case_inline => {
            const s = tree.fullSwitchCase(node).?;
            // switch_case_one stores its single value inside the node data, not a caller buffer.
            c.list = s.ast.values;
            c.post[0] = opt(s.ast.target_expr);
        },
        .while_simple, .while_cont, .@"while" => {
            const w = tree.fullWhile(node).?;
            c.pre = .{ opt(w.ast.cond_expr), w.ast.cont_expr, opt(w.ast.then_expr) };
            c.post[0] = w.ast.else_expr;
        },
        .for_simple, .@"for" => {
            const f = tree.fullFor(node).?;
            c.list = f.ast.inputs;
            c.post[0] = opt(f.ast.then_expr);
            c.post[1] = f.ast.else_expr;
        },
        .if_simple, .@"if" => {
            const f = tree.fullIf(node).?;
            c.pre = .{ opt(f.ast.cond_expr), opt(f.ast.then_expr), f.ast.else_expr };
        },
        .@"continue", .@"break" => c.pre[0] = tree.nodeData(node).opt_token_and_opt_node[1],
        .@"return" => c.pre[0] = tree.nodeData(node).opt_node,

        .fn_proto_simple, .fn_proto_multi, .fn_proto_one, .fn_proto => {
            var buf: [1]Node.Index = undefined;
            const p = tree.fullFnProto(&buf, node).?;
            c.setList(p.ast.params, &buf);
            c.post = .{ p.ast.align_expr, p.ast.addrspace_expr, p.ast.section_expr, p.ast.callconv_expr, p.ast.return_type };
        },
        .anyframe_type => c.pre[0] = opt(tree.nodeData(node).token_and_node[1]),

        .container_decl,
        .container_decl_trailing,
        .container_decl_two,
        .container_decl_two_trailing,
        .container_decl_arg,
        .container_decl_arg_trailing,
        .tagged_union,
        .tagged_union_trailing,
        .tagged_union_two,
        .tagged_union_two_trailing,
        .tagged_union_enum_tag,
        .tagged_union_enum_tag_trailing,
        => {
            var buf: [2]Node.Index = undefined;
            const d = tree.fullContainerDecl(&buf, node).?;
            c.pre[0] = d.ast.arg;
            c.setList(d.ast.members, &buf);
        },
        .container_field_init, .container_field_align, .container_field => {
            const f = tree.fullContainerField(node).?;
            c.pre = .{ f.ast.type_expr, f.ast.align_expr, f.ast.value_expr };
        },
        .block_two, .block_two_semicolon, .block, .block_semicolon => {
            var buf: [2]Node.Index = undefined;
            c.setList(tree.blockStatements(&buf, node).?, &buf);
        },
        .@"asm" => {
            const a = tree.fullAsm(node).?;
            c.pre[0] = opt(a.ast.template);
            c.list = a.ast.items;
            c.post[0] = a.ast.clobbers;
        },

        .anyframe_literal,
        .char_literal,
        .number_literal,
        .unreachable_literal,
        .identifier,
        .enum_literal,
        .string_literal,
        .multiline_string_literal,
        .error_set_decl,
        .error_value,
        => {},
    }
    return c;
}

/// Verifies that walking from the root reaches every node exactly once.
/// Returns the number of problems found (also printed to `w`).
pub fn selfCheck(gpa: std.mem.Allocator, tree: *const Ast, path: []const u8, w: *std.Io.Writer) !usize {
    const n = tree.nodes.len;
    const seen = try gpa.alloc(u8, n);
    defer gpa.free(seen);
    @memset(seen, 0);
    var stack: std.ArrayList(Node.Index) = .empty;
    defer stack.deinit(gpa);
    try stack.append(gpa, .root);
    seen[0] = 1;
    while (stack.pop()) |node| {
        var it = children(tree, node);
        while (it.next()) |child| {
            const ci: usize = @backingInt(child);
            seen[ci] +|= 1;
            if (seen[ci] == 1) try stack.append(gpa, child);
        }
    }
    var problems: usize = 0;
    for (seen, 0..) |count, i| {
        if (count == 1) continue;
        problems += 1;
        const node: Node.Index = @fromBackingInt(@as(u32, @intCast(i)));
        const loc = tree.tokenLocation(0, tree.nodeMainToken(node));
        try w.print("{s}:{d}:{d}: self-check: node {d} ({t}) visited {d} times\n", .{
            path, loc.line + 1, loc.column + 1, i, tree.nodeTag(node), count,
        });
    }
    return problems;
}
