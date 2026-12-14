const std = @import("std");
const Allocator = std.mem.Allocator;

pub const protocol = @import("protocol.zig");
pub const json = @import("json.zig");
pub const attr = @import("attr.zig");
pub const target = @import("target.zig");
pub const cmd = @import("cmd.zig");
pub const action = @import("action.zig");
pub const exec = @import("exec.zig");
pub const toolchain = @import("toolchain.zig");
pub const rust = @import("rust.zig");
pub const bun = @import("bun.zig");
pub const buf = @import("buf.zig");
pub const zig = @import("zig.zig");
pub const npm = @import("npm.zig");
pub const release = @import("release.zig");
pub const terraform = @import("terraform.zig");
pub const go = @import("go.zig");
pub const go_pkg = @import("go_pkg.zig");
pub const store = @import("store.zig");

pub const protocol_version = protocol.protocol_version;
pub const Input = protocol.Input;
pub const Output = protocol.Output;
pub const Action = protocol.Action;
pub const RunSpec = protocol.RunSpec;
pub const DepsetDecl = protocol.DepsetDecl;
pub const Provider = protocol.Provider;
pub const ProviderField = protocol.ProviderField;
pub const ProviderValue = protocol.ProviderValue;
pub const Dep = protocol.Dep;
pub const AttrEntry = protocol.AttrEntry;
pub const KeyValue = protocol.KeyValue;
pub const EnvVar = protocol.EnvVar;
pub const DepsetFiles = protocol.DepsetFiles;
pub const Exec = protocol.Exec;
pub const StoreRequest = protocol.StoreRequest;
pub const StoreDef = protocol.StoreDef;
pub const Value = std.json.Value;

pub const Error = error{ RuleFailed, OutOfMemory };

pub const Context = struct {
    arena: Allocator,
    message: []const u8 = "",

    pub fn fail(self: *Context, comptime fmt: []const u8, args: anytype) Error {
        self.message = try std.fmt.allocPrint(self.arena, fmt, args);
        return error.RuleFailed;
    }

    pub fn list(self: *Context, comptime T: type, items: []const T) Error![]const T {
        return self.arena.dupe(T, items);
    }

    pub fn concat(self: *Context, comptime T: type, parts: []const []const T) Error![]const T {
        return std.mem.concat(self.arena, T, parts);
    }

    pub fn print(self: *Context, comptime fmt: []const u8, args: anytype) Error![]const u8 {
        return std.fmt.allocPrint(self.arena, fmt, args);
    }
};

pub fn declaredOf(comptime R: type) []const []const u8 {
    return &Declared(R).names;
}

fn Declared(comptime R: type) type {
    return struct {
        const names = blk: {
            const tuple = R.declared_providers;
            var out: [tuple.len][]const u8 = undefined;
            for (&out, 0..) |*n, i| n.* = tuple[i];
            var found: []const []const u8 = &.{};
            for (protocol.behaviours) |b| {
                for (out) |n| if (std.mem.eql(u8, n, b)) {
                    found = found ++ .{b};
                    break;
                };
            }
            if (found.len > 1) @compileError(std.fmt.comptimePrint(
                "a rule declares at most one built-in behaviour ({s}); `declared_providers` has {s}",
                .{ joinComptime(&protocol.behaviours, ", "), joinComptime(found, ", ") },
            ));
            const final = out;
            break :blk final;
        };
    };
}

fn joinComptime(comptime items: []const []const u8, comptime sep: []const u8) []const u8 {
    comptime {
        var out: []const u8 = "";
        for (items, 0..) |item, i| out = out ++ (if (i == 0) "" else sep) ++ item;
        return out;
    }
}

pub fn run(arena: Allocator, bytes: []const u8, comptime R: type) Allocator.Error![]u8 {
    return runWith(arena, bytes, R.rule, declaredOf(R));
}

pub fn runWith(
    arena: Allocator,
    bytes: []const u8,
    comptime rule: fn (*Context, Input) Error!Output,
    declared: []const []const u8,
) Allocator.Error![]u8 {
    var decoder: json.Decoder = .{ .arena = arena };
    const input = decoder.input(bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidInput => return json.encodeError(arena, try std.fmt.allocPrint(arena, "invalid rule input: {s}", .{decoder.message})),
    };
    var ctx: Context = .{ .arena = arena };
    const out = rule(&ctx, input) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.RuleFailed => return json.encodeError(arena, ctx.message),
    };
    if (try providerMismatch(arena, out, declared)) |message| return json.encodeError(arena, message);
    return json.encodeOutput(arena, out);
}

fn providerMismatch(arena: Allocator, out: Output, declared: []const []const u8) Allocator.Error!?[]const u8 {
    var undeclared: std.ArrayList([]const u8) = .empty;
    var missing: std.ArrayList([]const u8) = .empty;
    for (out.providers) |p| if (!contains(declared, p.name)) try undeclared.append(arena, p.name);
    for (declared) |d| {
        for (out.providers) |p| {
            if (std.mem.eql(u8, p.name, d)) break;
        } else try missing.append(arena, d);
    }
    if (undeclared.items.len == 0 and missing.items.len == 0) return null;
    return try std.fmt.allocPrint(arena, "the result's providers differ from the rule's `declared_providers` (undeclared: [{s}], missing: [{s}])", .{
        try std.mem.join(arena, ", ", undeclared.items),
        try std.mem.join(arena, ", ", missing.items),
    });
}

pub fn contains(items: []const []const u8, item: []const u8) bool {
    for (items) |i| if (std.mem.eql(u8, i, item)) return true;
    return false;
}

pub const testing = @import("testing.zig");

test {
    std.testing.refAllDecls(@This());
}

const example_input = "{\"label\":\"//apps/regent:native\",\"package\":\"apps/regent\",\"name\":\"native\",\"rule\":\"x\"}";

test "run encodes the rule's error, rejects bad input and checks the declared providers" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Boom = struct {
        fn rule(ctx: *Context, input: Input) Error!Output {
            return ctx.fail("boom in {s}", .{input.label});
        }
    };
    try std.testing.expectEqualStrings("{\"error\":\"boom in //apps/regent:native\"}", try runWith(arena, example_input, Boom.rule, &.{}));
    try std.testing.expect(std.mem.startsWith(u8, try runWith(arena, "{not json", Boom.rule, &.{}), "{\"error\":\"invalid rule input: "));

    const Two = struct {
        fn rule(_: *Context, _: Input) Error!Output {
            return .{ .providers = &.{ .{ .name = "DefaultInfo" }, .{ .name = "TestInfo" } } };
        }
    };
    try std.testing.expectEqualStrings(
        "{\"depsets\":[],\"actions\":[],\"run_spec\":null,\"providers\":[{\"name\":\"DefaultInfo\",\"fields\":[]},{\"name\":\"TestInfo\",\"fields\":[]}],\"externals\":[]}",
        try runWith(arena, example_input, Two.rule, &.{ "TestInfo", "DefaultInfo" }),
    );
    try std.testing.expectEqualStrings(
        "{\"error\":\"the result's providers differ from the rule's `declared_providers` (undeclared: [TestInfo], missing: [ExecutableInfo])\"}",
        try runWith(arena, example_input, Two.rule, &.{ "DefaultInfo", "ExecutableInfo" }),
    );
}

test "declaredOf turns the rule's tuple into names" {
    const R = struct {
        pub const declared_providers = .{ "DefaultInfo", "TestInfo", "ReleaseAssetInfo" };
    };
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "DefaultInfo", "TestInfo", "ReleaseAssetInfo" }), declaredOf(R));
    const Empty = struct {
        pub const declared_providers = .{};
    };
    try std.testing.expectEqual(@as(usize, 0), declaredOf(Empty).len);
}
