const std = @import("std");
const Allocator = std.mem.Allocator;
const go_mod = @import("go_mod.zig");

pub const Error = go_mod.Error;

pub const Use = struct {
    dir: []const u8,
    line: usize,
};

pub const GoWork = struct {
    uses: []const Use,
    replaces: []const go_mod.Replace,
    fingerprint: []const u8,
};

pub fn parse(a: Allocator, path: []const u8, contents: []const u8, message: *[]const u8) Error!GoWork {
    const lines = try go_mod.lex(a, path, contents, message);
    var uses: std.ArrayList(Use) = .empty;
    var replaces: std.ArrayList(go_mod.Replace) = .empty;
    var fingerprint: std.ArrayList(u8) = .empty;
    for (lines) |line| {
        const verb = line.verb;
        if (std.mem.eql(u8, verb, "use")) {
            if (line.args.len != 1) return go_mod.fail(a, message, path, line.number, "malformed use: want \"use <directory>\"", .{});
            try uses.append(a, .{ .dir = line.args[0], .line = line.number });
            continue;
        }
        if (std.mem.eql(u8, verb, "replace")) {
            try replaces.append(a, try go_mod.parseReplace(a, path, line, message));
            continue;
        }
        if (std.mem.eql(u8, verb, "go") or std.mem.eql(u8, verb, "toolchain")) {
            if (line.args.len != 1) return go_mod.fail(a, message, path, line.number, "malformed {s}: want \"{s} <version>\"", .{ verb, verb });
        } else if (std.mem.eql(u8, verb, "godebug")) {
            if (line.args.len == 0) return go_mod.fail(a, message, path, line.number, "malformed godebug: want \"godebug <key>=<value>\"", .{});
        }
        try go_mod.appendFingerprint(a, &fingerprint, line);
    }
    return .{ .uses = uses.items, .replaces = replaces.items, .fingerprint = fingerprint.items };
}
