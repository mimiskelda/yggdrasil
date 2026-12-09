const std = @import("std");
const Allocator = std.mem.Allocator;
const go_mod = @import("go_mod.zig");
const go_work = @import("go_work.zig");
const path = @import("path.zig");

pub const Error = error{ InvalidInput, OutOfMemory };

pub const name = "sindri-go-deps.json";
pub const version = 1;

pub const FileMap = std.StringHashMapUnmanaged([]const u8);

pub const Root = struct {
    dir: []const u8,
    work: bool,
    modules: []const []const u8,
    replace_dirs: []const []const u8,
    inputs: []const []const u8,
};

pub fn describe(dir: []const u8) []const u8 {
    return if (dir.len == 0) "the root" else dir;
}

pub fn root(a: Allocator, files: *const FileMap, dir: []const u8, message: *[]const u8) Error!Root {
    var inputs: std.ArrayList([]const u8) = .empty;
    var modules: std.ArrayList([]const u8) = .empty;
    var replace_dirs: std.ArrayList([]const u8) = .empty;
    const work_path = try path.join(a, dir, "go.work");
    if (files.get(work_path)) |contents| {
        const work = try go_work.parse(a, work_path, contents, message);
        try inputs.append(a, "go.work");
        if (files.contains(try path.join(a, dir, "go.work.sum"))) try inputs.append(a, "go.work.sum");
        for (work.uses) |use| {
            const rel = (try path.resolve(a, "", use.dir)) orelse
                return go_mod.fail(a, message, work_path, use.line, "use {s} leaves the Go workspace at {s}", .{ use.dir, describe(dir) });
            const mod_rel = try path.join(a, rel, "go.mod");
            const mod_path = try path.join(a, dir, mod_rel);
            const mod_contents = files.get(mod_path) orelse
                return go_mod.fail(a, message, work_path, use.line, "use {s}: {s} does not exist", .{ use.dir, mod_path });
            try inputs.append(a, mod_rel);
            const sum_rel = try path.join(a, rel, "go.sum");
            if (files.contains(try path.join(a, dir, sum_rel))) try inputs.append(a, sum_rel);
            try modules.append(a, try path.join(a, dir, rel));
            const mod = try go_mod.parse(a, mod_path, mod_contents, message);
            for (mod.replaces) |r| try addReplace(a, files, &inputs, &replace_dirs, dir, rel, mod_path, r, message);
        }
        for (work.replaces) |r| try addReplace(a, files, &inputs, &replace_dirs, dir, "", work_path, r, message);
    } else {
        const mod_path = try path.join(a, dir, "go.mod");
        const contents = files.get(mod_path) orelse {
            message.* = try std.fmt.allocPrint(a, "the Go workspace at {s} has neither go.work nor go.mod", .{describe(dir)});
            return error.InvalidInput;
        };
        try inputs.append(a, "go.mod");
        if (files.contains(try path.join(a, dir, "go.sum"))) try inputs.append(a, "go.sum");
        try modules.append(a, dir);
        const mod = try go_mod.parse(a, mod_path, contents, message);
        for (mod.replaces) |r| try addReplace(a, files, &inputs, &replace_dirs, dir, "", mod_path, r, message);
    }
    return .{
        .dir = dir,
        .work = files.contains(work_path),
        .modules = modules.items,
        .replace_dirs = try path.sortedUnique(a, replace_dirs.items),
        .inputs = try path.sortedUnique(a, inputs.items),
    };
}

fn addReplace(a: Allocator, files: *const FileMap, inputs: *std.ArrayList([]const u8), replace_dirs: *std.ArrayList([]const u8), dir: []const u8, decl: []const u8, file: []const u8, r: go_mod.Replace, message: *[]const u8) Error!void {
    if (!r.local) return;
    const target = (try path.resolve(a, decl, r.new_path)) orelse
        return go_mod.fail(a, message, file, r.line, "replacement directory {s} leaves the Go workspace at {s}", .{ r.new_path, describe(dir) });
    const mod_rel = try path.join(a, target, "go.mod");
    const mod_path = try path.join(a, dir, mod_rel);
    if (!files.contains(mod_path)) return go_mod.fail(a, message, file, r.line, "replacement directory {s}: {s} does not exist", .{ r.new_path, mod_path });
    try inputs.append(a, mod_rel);
    try replace_dirs.append(a, try path.join(a, dir, target));
}

pub fn digest(a: Allocator, files: *const FileMap, dir: []const u8, inputs: []const []const u8) Allocator.Error!?[64]u8 {
    const sorted = try path.sortedUnique(a, inputs);
    var sha = std.crypto.hash.sha2.Sha256.init(.{});
    for (sorted) |input| {
        const contents = files.get(try path.join(a, dir, input)) orelse return null;
        var file_sha: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(contents, &file_sha, .{});
        sha.update(input);
        sha.update("\x00");
        sha.update(&std.fmt.bytesToHex(file_sha, .lower));
        sha.update("\n");
    }
    return std.fmt.bytesToHex(sha.finalResult(), .lower);
}

pub const Sets = struct {
    build: []const []const u8,
    @"test": []const []const u8,
};

pub const Map = struct {
    digest: []const u8,
    inputs: []const []const u8,
    packages: std.StringHashMapUnmanaged(Sets),
};

pub fn parse(a: Allocator, contents: []const u8, message: *[]const u8) Error!Map {
    const value = std.json.parseFromSliceLeaky(std.json.Value, a, contents, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return reason(a, message, "it is not valid JSON", .{}),
    };
    const obj = switch (value) {
        .object => |o| o,
        else => return reason(a, message, "it is not a JSON object", .{}),
    };
    const v = obj.get("sindri_go_deps") orelse return reason(a, message, "it has no \"sindri_go_deps\"", .{});
    switch (v) {
        .integer => |n| if (n != version) return reason(a, message, "it has \"sindri_go_deps\" {d}, not {d}", .{ n, version }),
        else => return reason(a, message, "\"sindri_go_deps\" is not a number", .{}),
    }
    const dig = switch (obj.get("digest") orelse .null) {
        .string => |s| s,
        else => return reason(a, message, "\"digest\" is not a string", .{}),
    };
    const inputs = try strings(a, obj.get("inputs"), "inputs", message);
    const pkgs = switch (obj.get("packages") orelse .null) {
        .object => |o| o,
        else => return reason(a, message, "\"packages\" is not an object", .{}),
    };
    var packages: std.StringHashMapUnmanaged(Sets) = .empty;
    var it = pkgs.iterator();
    while (it.next()) |entry| {
        const sets = switch (entry.value_ptr.*) {
            .object => |o| o,
            else => return reason(a, message, "package \"{s}\" is not an object", .{entry.key_ptr.*}),
        };
        try packages.put(a, entry.key_ptr.*, .{
            .build = try strings(a, sets.get("build"), "build", message),
            .@"test" = try strings(a, sets.get("test"), "test", message),
        });
    }
    return .{ .digest = dig, .inputs = inputs, .packages = packages };
}

fn strings(a: Allocator, value: ?std.json.Value, field: []const u8, message: *[]const u8) Error![]const []const u8 {
    const arr = switch (value orelse .null) {
        .array => |arr| arr,
        else => return reason(a, message, "\"{s}\" is not an array", .{field}),
    };
    const out = try a.alloc([]const u8, arr.items.len);
    for (arr.items, out) |item, *o| o.* = switch (item) {
        .string => |s| s,
        else => return reason(a, message, "\"{s}\" holds a value that is not a string", .{field}),
    };
    return out;
}

fn reason(a: Allocator, message: *[]const u8, comptime fmt: []const u8, args: anytype) Error {
    message.* = try std.fmt.allocPrint(a, fmt, args);
    return error.InvalidInput;
}
