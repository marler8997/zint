const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "zint",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    // The analyzer recurses over the AST; deep expressions need room.
    exe.stack_size = 64 * 1024 * 1024;
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    b.step("run", "Run zint").dependOn(&run.step);

    // Fixture tests: every `//~ <check>` annotation in tests/cases must match exactly.
    const cases = b.addRunArtifact(exe);
    cases.addArg("--test");
    cases.addDirectoryArg(b.path("tests/cases"));
    const self_check = b.addRunArtifact(exe);
    self_check.addArg("--self-check");
    self_check.addDirectoryArg(b.path("src"));
    self_check.addDirectoryArg(b.path("tests"));
    const test_step = b.step("test", "Run fixture tests, walker self-check, and the build integration test");
    test_step.dependOn(&cases.step);
    test_step.dependOn(&self_check.step);

    // tests/build-integration uses zint the way a project would (`addCheckOptions` on a
    // compile step). Its `lint` step must fail with exactly its three planted findings:
    // one in the root file, one in a file imported by path, one in a named module, and
    // none from the file nothing imports.
    const integration = std.Build.Step.Run.create(b, "zig build lint in tests/build-integration");
    integration.addFileArg(std.Build.LazyPath.zig_exe);
    integration.addArgs(&.{ "build", "lint" });
    integration.setCwd(b.path("tests/build-integration"));
    integration.addCheck(.{ .expect_term = .{ .exited = 1 } });
    integration.addCheck(.{ .expect_stderr_match = "zint: 3 files, 3 functions, 0 parse failures, stack-escape=0, use-after-free=0, stale-payload=0, undefined-read=0, invalidation=3," });
    integration.addCheck(.{ .expect_stderr_match = "main.zig:13:5: [invalidation]" });
    integration.addCheck(.{ .expect_stderr_match = "helper.zig:9:32: [invalidation]" });
    integration.addCheck(.{ .expect_stderr_match = "util.zig:8:5: [invalidation]" });
    integration.has_side_effects = true;
    test_step.dependOn(&integration.step);
}

/// zint's rules: one field per rule, documented where it's declared (src/rules.zig).
pub const Rules = @import("src/rules.zig").Rules;

pub const CheckOptions = struct {
    /// Which rules to report. The defaults are the `bug` rules, which never report
    /// correct code; turn on others (`.{ .invalidation = true }`) or off.
    rules: Rules = .{},
    /// Also analyze modules that aren't the project's own source: generated code and
    /// modules from other packages. By default only modules whose root is one of the
    /// project's source files (`b.path(...)`) are analyzed.
    include_dependencies: bool = false,
    /// Findings the project has accepted for now: only findings not in this file fail
    /// the step. Create or refresh it with `addBaselineUpdate`.
    baseline: ?std.Build.LazyPath = null,
};

/// Adds a step that runs zint over the modules `compile` builds, and returns it so it
/// can be added to a step such as `lint`. It fails when zint reports findings.
///
///   // build.zig.zon: .zint = .{ .url = ..., .hash = ... },
///   const zint = @import("zint");
///   const lint = b.step("lint", "Run zint");
///   lint.dependOn(&zint.addCheck(exe).step);
pub fn addCheck(compile: *std.Build.Step.Compile) *std.Build.Step.Run {
    return addCheckOptions(compile, .{});
}

pub fn addCheckOptions(compile: *std.Build.Step.Compile, options: CheckOptions) *std.Build.Step.Run {
    const run = zintRun(compile, options);
    if (options.baseline) |path| {
        run.addArg("--baseline");
        run.addFileArg(path);
    }
    // zint reads files reached through @import, which the build system doesn't know
    // about; the dep file tells it what to watch.
    run.addArg("--depfile");
    _ = run.addDepFileOutputArg("zint.d");
    return run;
}

/// Adds a step that records `compile`'s current findings as the baseline at `sub_path`
/// (relative to the project's build root), for `CheckOptions.baseline`:
///
///   b.step("lint-baseline", "Accept zint's current findings")
///       .dependOn(&zint.addBaselineUpdate(exe, options, "zint-baseline.txt").step);
pub fn addBaselineUpdate(compile: *std.Build.Step.Compile, options: CheckOptions, sub_path: []const u8) *std.Build.Step.Run {
    const b = compile.step.owner;
    const run = zintRun(compile, options);
    run.setName(b.fmt("zint {s}: write {s}", .{ compile.name, sub_path }));
    run.addArgs(&.{ "--baseline-write", b.root.joinString(b.allocator, sub_path) catch @panic("OOM") });
    run.has_side_effects = true;
    return run;
}

/// zint with `options.rules` and `compile`'s module graph as arguments.
fn zintRun(compile: *std.Build.Step.Compile, options: CheckOptions) *std.Build.Step.Run {
    const b = compile.step.owner;
    const zint = b.dependencyFromBuildZig(@This(), .{ .optimize = .safe }).artifact("zint");
    const run = b.addRunArtifact(zint);
    run.setName(b.fmt("zint {s}", .{compile.name}));
    // Rules that differ from their default; zint's names are the field names with dashes.
    const info = @typeInfo(Rules).@"struct";
    inline for (info.field_names, info.field_attrs) |field, attrs| {
        const on = @field(options.rules, field);
        if (on != attrs.defaultValue(bool).?) {
            const rule_name = comptime blk: {
                var buf: [field.len]u8 = undefined;
                for (field, &buf) |c, *o| o.* = if (c == '_') '-' else c;
                const final = buf;
                break :blk &final;
            };
            run.addArgs(&.{ if (on) "--enable" else "--disable", rule_name });
        }
    }

    // The module graph, the way the compiler gets it: each module's deps (`--dep`), then
    // the module itself (`-M`). Modules are named by index, since import names can repeat.
    const graph = compile.root_module.getGraph();
    const project = compile.root_module.owner;
    for (graph.modules, 0..) |mod, i| {
        if (!analyzed(mod, project, options)) continue;
        const root = mod.root_source_file orelse continue;
        for (mod.import_table.keys(), mod.import_table.values()) |import_name, dep| {
            if (!analyzed(dep, project, options) or dep.root_source_file == null) continue;
            const di = std.mem.findScalar(*std.Build.Module, graph.modules, dep).?;
            run.addArgs(&.{ "--dep", b.fmt("{s}=m{d}", .{ import_name, di }) });
        }
        run.addPrefixedFileArg(b.fmt("-Mm{d}=", .{i}), root);
    }
    return run;
}

/// A module is the project's own code if its root is one of the project's source files
/// (`b.path(...)`). Generated roots (an `options.zig`, or anyzig's patched copy of
/// zig's lib/compiler) and files from dependencies (`dep.path(...)`) aren't.
fn analyzed(mod: *std.Build.Module, project: *std.Build, options: CheckOptions) bool {
    const root = mod.root_source_file orelse return false;
    if (options.include_dependencies) return true;
    return switch (root) {
        .src_path => |sp| sp.owner == project,
        else => false,
    };
}
