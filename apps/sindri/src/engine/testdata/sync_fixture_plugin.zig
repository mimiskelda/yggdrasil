const std = @import("std");
const Allocator = std.mem.Allocator;
const sdk = @import("sindri_plugin");

pub const panic = sdk.wasm.panic;

comptime {
    sdk.wasm.exportPlugin("sync fixture", .{ .plugin = plugin, .resolve = resolve });
}

fn plugin(a: Allocator, input: []const u8) Allocator.Error![]const u8 {
    return sdk.reply.handshake(a, input, .{ .sync = sdk.sync.protocol_version });
}

fn resolve(a: Allocator, input: []const u8) Allocator.Error![]const u8 {
    return respond(a, input) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => sdk.sync.failure(a, try std.fmt.allocPrint(a, "fixture: {s}", .{@errorName(err)})),
    };
}

const rules = [_]sdk.sync.Rule{
    .{ .rule = "fixture_lib", .kind = .required, .when = "every .fixture file" },
    .{ .rule = "fixture_test", .kind = .default, .when = "a .fixture file with a `test` line" },
    .{ .rule = "fixture_extra", .kind = .existing, .when = "a .fixture file with an `extra` line" },
};

const File = struct { path: []const u8, contents: []const u8 };

const Request = struct {
    request: []const u8,
    files: []const File = &.{},
    skip: []const sdk.sync.Skip = &.{},
    options: struct { suffix: ?[]const u8 = null } = .{},
};

fn respond(a: Allocator, input: []const u8) ![]const u8 {
    const request = try std.json.parseFromSliceLeaky(Request, a, input, .{ .ignore_unknown_fields = true });
    if (std.mem.eql(u8, request.request, "declare")) return sdk.sync.declare(a, .{
        .files = &.{"**/*.fixture"},
        .rules = &rules,
        .options = &.{.{ .name = "suffix", .type = .string, .about = "appended to each test target's name" }},
    });

    const skips: sdk.sync.Skips = .{ .list = request.skip };
    const suffix = request.options.suffix orelse "-test";
    var targets: std.ArrayList(sdk.sync.Target) = .empty;
    for (request.files) |file| {
        const slash = std.mem.findScalarLast(u8, file.path, '/');
        const dir = if (slash) |s| file.path[0..s] else "";
        const base = if (slash) |s| file.path[s + 1 ..] else file.path;
        const name = base[0 .. base.len - ".fixture".len];

        var rule: []const u8 = "fixture_lib";
        var provides: std.ArrayList([]const u8) = .empty;
        var attrs: std.ArrayList(sdk.sync.Attr) = .empty;
        var deps: std.ArrayList(sdk.sync.Dep) = .empty;
        var wants_test = false;
        var wants_extra = false;
        var obeys_skip = true;
        var lines = std.mem.splitScalar(u8, file.contents, '\n');
        while (lines.next()) |line| {
            if (value(line, "rule ")) |v| rule = v;
            if (value(line, "provides ")) |v| try provides.append(a, v);
            if (value(line, "error ")) |v| return sdk.sync.failure(a, v);
            if (value(line, "crash ")) |v| sdk.wasm.crash(v);
            if (value(line, "attr ")) |v| {
                const space = std.mem.findScalar(u8, v, ' ') orelse return error.BadAttrLine;
                try attrs.append(a, .{ .key = v[0..space], .value = v[space + 1 ..] });
            }
            if (value(line, "import ")) |v| try deps.append(a, .{ .import = v });
            if (value(line, "target ")) |v| {
                const colon = std.mem.findScalar(u8, v, ':') orelse return error.BadTargetLine;
                try deps.append(a, .{ .target = .{ .dir = v[0..colon], .name = v[colon + 1 ..] } });
            }
            const l = std.mem.trim(u8, line, " \r");
            if (std.mem.eql(u8, l, "test")) wants_test = true;
            if (std.mem.eql(u8, l, "extra")) wants_extra = true;
            if (std.mem.eql(u8, l, "ignore-skip")) obeys_skip = false;
        }

        const srcs = try a.dupe([]const u8, &.{base});
        try targets.append(a, .{ .dir = dir, .rule = rule, .name = name, .srcs = srcs, .provides = provides.items, .deps = deps.items, .attrs = attrs.items });
        const extras = [_]struct { wanted: bool, rule: []const u8, suffix: []const u8 }{
            .{ .wanted = wants_test, .rule = "fixture_test", .suffix = suffix },
            .{ .wanted = wants_extra, .rule = "fixture_extra", .suffix = "-extra" },
        };
        for (extras) |e| {
            if (!e.wanted or (obeys_skip and skips.has(e.rule, dir))) continue;
            const lib = try a.dupe(sdk.sync.Dep, &.{.{ .target = .{ .dir = dir, .name = name } }});
            try targets.append(a, .{ .dir = dir, .rule = e.rule, .name = try std.fmt.allocPrint(a, "{s}{s}", .{ name, e.suffix }), .deps = lib });
        }
    }
    return sdk.sync.packages(a, targets.items);
}

fn value(line: []const u8, prefix: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, prefix)) return null;
    return std.mem.trim(u8, line[prefix.len..], " \r");
}
