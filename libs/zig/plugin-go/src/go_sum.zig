const std = @import("std");
const Allocator = std.mem.Allocator;
const module_path = @import("module_path.zig");

pub const Kind = enum { mod, zip };

pub const Pin = struct {
    module: []const u8,
    version: []const u8,
    kind: Kind,
    hash: []const u8,
    line: usize,
};

pub const Error = error{ InvalidInput, OutOfMemory };

const go_mod_suffix = "/go.mod";
const malformed = "malformed line: want \"<module> <version> h1:<hash>\" or \"<module> <version>/go.mod h1:<hash>\"";

pub fn parse(a: Allocator, path: []const u8, contents: []const u8, message: *[]const u8) Error![]const Pin {
    var pins: std.ArrayList(Pin) = .empty;
    var lines = std.mem.splitScalar(u8, contents, '\n');
    var number: usize = 0;
    while (lines.next()) |line| {
        number += 1;
        var fields = std.mem.tokenizeAny(u8, line, " \t\r");
        const module = fields.next() orelse continue;
        const version_field = fields.next() orelse return fail(a, message, path, number, malformed, .{});
        const hash = fields.next() orelse return fail(a, message, path, number, malformed, .{});
        if (fields.next() != null) return fail(a, message, path, number, malformed, .{});

        const kind: Kind = if (std.mem.endsWith(u8, version_field, go_mod_suffix)) .mod else .zip;
        const version = if (kind == .mod) version_field[0 .. version_field.len - go_mod_suffix.len] else version_field;
        if (module_path.checkPath(module)) |reason| return fail(a, message, path, number, "invalid module path \"{s}\": it {s}", .{ module, reason });
        if (module_path.checkVersion(version)) |reason| return fail(a, message, path, number, "invalid version \"{s}\" of {s}: it {s}", .{ version, module, reason });
        if (!std.mem.startsWith(u8, hash, "h1:")) return fail(a, message, path, number, "hash \"{s}\" of {s} {s} is not an h1: hash", .{ hash, module, version_field });
        if (!isSha256Base64(hash[3..])) return fail(a, message, path, number, "hash \"{s}\" of {s} {s} is not the standard base64 of a sha256 digest", .{ hash, module, version_field });
        try pins.append(a, .{ .module = module, .version = version, .kind = kind, .hash = hash, .line = number });
    }
    return pins.items;
}

fn isSha256Base64(s: []const u8) bool {
    if (s.len != 44) return false;
    var digest: [32]u8 = undefined;
    const decoder = std.base64.standard.Decoder;
    const size = decoder.calcSizeForSlice(s) catch return false;
    if (size != digest.len) return false;
    decoder.decode(&digest, s) catch return false;
    var again: [44]u8 = undefined;
    return std.mem.eql(u8, std.base64.standard.Encoder.encode(&again, &digest), s);
}

fn fail(a: Allocator, message: *[]const u8, path: []const u8, line: usize, comptime fmt: []const u8, args: anytype) Error {
    message.* = try std.fmt.allocPrint(a, "{s}:{d}: " ++ fmt, .{ path, line } ++ args);
    return error.InvalidInput;
}
