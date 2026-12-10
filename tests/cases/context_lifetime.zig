const std = @import("std");
const Allocator = std.mem.Allocator;

// Stand-ins for zig-wayland objects: `setListener` keeps the data pointer.
const Registry = struct {
    fn setListener(r: *Registry, comptime T: type, f: anytype, data: T) void {
        _ = r;
        _ = f;
        _ = data;
    }
    fn destroy(r: *Registry) void {
        _ = r;
    }
};
const Display = struct {
    fn getRegistry(d: *Display) !*Registry {
        _ = d;
        return undefined;
    }
};
fn listener(_: *Registry, _: anytype) void {}

// ---- listeners ----

/// ghostty's wayland/Globals.zig before the fix: the registry isn't kept.
const LocalRegistry = struct {
    alloc: Allocator,

    fn init(alloc: Allocator, display: *Display) !*LocalRegistry {
        const self = try alloc.create(LocalRegistry); //~ missing-errdefer
        self.* = .{ .alloc = alloc };
        const registry = try display.getRegistry();
        try start(self, registry);
        return self;
    }
    fn start(self: *LocalRegistry, registry: *Registry) !void {
        registry.setListener(*LocalRegistry, listener, self); //~ context-lifetime
    }
    fn deinit(self: *LocalRegistry) void {
        self.alloc.destroy(self);
    }
};

const StoredNotDestroyed = struct {
    alloc: Allocator,
    registry: ?*Registry = null,

    fn start(self: *StoredNotDestroyed, display: *Display) !void {
        const registry = try display.getRegistry();
        self.registry = registry;
        registry.setListener(*StoredNotDestroyed, listener, self); //~ context-lifetime
    }
    fn deinit(self: *StoredNotDestroyed) void {
        self.alloc.destroy(self);
    }
};

/// ghostty's wayland/Globals.zig after the fix.
const StoredAndDestroyed = struct {
    alloc: Allocator,
    registry: ?*Registry = null,

    fn start(self: *StoredAndDestroyed, display: *Display) !void {
        const registry = try display.getRegistry();
        self.registry = registry;
        registry.setListener(*StoredAndDestroyed, listener, self);
    }
    fn deinit(self: *StoredAndDestroyed) void {
        if (self.registry) |registry| registry.destroy();
        self.alloc.destroy(self);
    }
};

const FieldReceiver = struct {
    alloc: Allocator,
    registry: *Registry,

    fn start(self: *FieldReceiver) void {
        self.registry.setListener(*FieldReceiver, listener, self);
    }
    fn deinit(self: *FieldReceiver) void {
        self.registry.destroy();
        self.alloc.destroy(self);
    }
};

const Elements = struct {
    alloc: Allocator,
    map: std.AutoArrayHashMapUnmanaged(u32, *Registry) = .empty,

    fn attach(self: *Elements, key: u32) void {
        const v = self.map.get(key) orelse return;
        v.setListener(*Elements, listener, self); //~ context-lifetime
    }
    fn deinit(self: *Elements) void {
        self.map.deinit(self.alloc);
        self.alloc.destroy(self);
    }
};

const ElementsDestroyed = struct {
    alloc: Allocator,
    map: std.AutoArrayHashMapUnmanaged(u32, *Registry) = .empty,

    fn attach(self: *ElementsDestroyed, key: u32) void {
        const v = self.map.get(key) orelse return;
        v.setListener(*ElementsDestroyed, listener, self);
    }
    fn deinit(self: *ElementsDestroyed) void {
        for (self.map.values()) |v| v.destroy();
        self.map.deinit(self.alloc);
        self.alloc.destroy(self);
    }
};

/// No deinit: nothing to compare against.
const NoDeinit = struct {
    fn start(self: *NoDeinit, registry: *Registry) void {
        registry.setListener(*NoDeinit, listener, self);
    }
};

// ---- threads ----

fn work(_: anytype) void {}

const JoinedInDeinit = struct {
    thread: std.Thread,

    fn start(self: *JoinedInDeinit) !void {
        self.thread = try std.Thread.spawn(.{}, work, .{self});
    }
    fn deinit(self: *JoinedInDeinit) void {
        self.thread.join();
    }
};

const JoinedViaHelper = struct {
    thread: ?std.Thread = null,

    fn start(self: *JoinedViaHelper) !void {
        self.thread = try std.Thread.spawn(.{}, work, .{self});
    }
    fn stop(self: *JoinedViaHelper) void {
        if (self.thread) |t| t.join();
    }
    fn deinit(self: *JoinedViaHelper) void {
        self.stop();
    }
};

const NeverJoined = struct {
    thread: std.Thread,

    fn start(self: *NeverJoined) !void {
        self.thread = try std.Thread.spawn(.{}, work, .{self}); //~ context-lifetime
    }
    fn deinit(self: *NeverJoined) void {
        _ = self;
    }
};

const Detached = struct {
    fn start(self: *Detached) !void {
        const t = try std.Thread.spawn(.{}, work, .{ 1, self }); //~ context-lifetime
        t.detach();
    }
    fn deinit(self: *Detached) void {
        _ = self;
    }
};

const ScopedJoin = struct {
    fn run(self: *ScopedJoin) !void {
        const t = try std.Thread.spawn(.{}, work, .{self});
        t.join();
    }
    fn deinit(self: *ScopedJoin) void {
        _ = self;
    }
};

// ---- found in the corpus ----

/// ghostty's wayland/Globals.zig `init` before the fix: `self` is a local from
/// `alloc.create`, and the registry isn't kept.
const InitLocal = struct {
    alloc: Allocator,

    fn init(alloc: Allocator, display: *Display) !*InitLocal {
        const self = try alloc.create(InitLocal);
        errdefer alloc.destroy(self);
        self.* = .{ .alloc = alloc };
        const registry = try display.getRegistry();
        registry.setListener(*InitLocal, listener, self); //~ context-lifetime
        return self;
    }
    fn deinit(self: *InitLocal) void {
        self.alloc.destroy(self);
    }
};

/// ghostty's wayland.zig `Window.setUrgent`: the token is stored through a labeled
/// block, but `deinit` doesn't destroy it.
const Token = struct {
    token: ?*Registry = null,

    fn setUrgent(self: *Token, display: *Display, urgent: bool) !void {
        if (self.token) |t| t.destroy();
        self.token = if (urgent) blk: {
            const t = try display.getRegistry();
            t.setListener(*Token, listener, self); //~ context-lifetime
            break :blk t;
        } else null;
    }
    fn deinit(self: *Token) void {
        _ = self;
    }
};

const TokenDestroyed = struct {
    token: ?*Registry = null,

    fn setUrgent(self: *TokenDestroyed, display: *Display, urgent: bool) !void {
        self.token = if (urgent) blk: {
            const t = try display.getRegistry();
            t.setListener(*TokenDestroyed, listener, self);
            break :blk t;
        } else null;
    }
    fn deinit(self: *TokenDestroyed) void {
        if (self.token) |t| t.destroy();
    }
};

/// std.Io.Kqueue: thread handles live in elements of `k.threads.allocated`, and
/// deinit joins them in a loop.
const Pool = struct {
    threads: []Worker,

    const Worker = struct { thread: std.Thread };

    fn spawnOne(k: *Pool, i: usize) !void {
        const new_thread = &k.threads[i];
        new_thread.thread = try std.Thread.spawn(.{}, work, .{ k, i });
    }
    fn deinit(k: *Pool) void {
        for (k.threads) |*t| t.thread.join();
    }
};

const PoolNotJoined = struct {
    threads: []Pool.Worker,

    fn spawnOne(k: *PoolNotJoined, i: usize) !void {
        const new_thread = &k.threads[i];
        new_thread.thread = try std.Thread.spawn(.{}, work, .{ k, i }); //~ context-lifetime
    }
    fn deinit(k: *PoolNotJoined) void {
        _ = k;
    }
};

/// ghostty's font/shaper/coretext.zig: `init` returns a struct literal holding the
/// thread handle, and deinit joins it.
const ReturnedInit = struct {
    thread: std.Thread,
    state: *u32,

    fn init(alloc: Allocator) !ReturnedInit {
        const state = try alloc.create(u32);
        errdefer alloc.destroy(state);
        const thread = try std.Thread.spawn(.{}, work, .{state});
        return .{ .thread = thread, .state = state };
    }
    fn deinit(self: *ReturnedInit) void {
        self.thread.join();
    }
};
