const std = @import("std");
const Allocator = std.mem.Allocator;
const go_mod = @import("go_mod.zig");
const go_work = @import("go_work.zig");
const path = @import("path.zig");

pub const Error = error{ InvalidInput, OutOfMemory };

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
