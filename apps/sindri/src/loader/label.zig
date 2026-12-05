const std = @import("std");
const Allocator = std.mem.Allocator;

pub const LabelError = error{
    InvalidLabel,
} || Allocator.Error;

pub const Label = struct {
    repo: ?[]const u8 = null,
    package: []const u8,
    name: []const u8,

    pub fn parseCanonical(raw: []const u8) LabelError!Label {
        var repo: ?[]const u8 = null;
        var after_repo = raw;
        if (std.mem.startsWith(u8, raw, "@")) {
            const slashes = std.mem.indexOf(u8, raw, "//") orelse return error.InvalidLabel;
            const repo_name = raw[1..slashes];
            try validateRepoName(repo_name);
            repo = repo_name;
            after_repo = raw[slashes..];
        }

        if (!std.mem.startsWith(u8, after_repo, "//")) return error.InvalidLabel;
        const rest = after_repo[2..];
        const colon = std.mem.indexOfScalar(u8, rest, ':') orelse {
            if (rest.len == 0) return error.InvalidLabel;
            const pkg = try validatePackagePath(rest);
            const basename = if (std.mem.lastIndexOfScalar(u8, pkg, '/')) |idx|
                pkg[idx + 1 ..]
            else
                pkg;
            try validateTargetName(basename);
            return .{ .repo = repo, .package = pkg, .name = basename };
        };

        const pkg_raw = rest[0..colon];
        const name = rest[colon + 1 ..];
        const pkg = try validatePackagePath(pkg_raw);
        try validateTargetName(name);
        return .{ .repo = repo, .package = pkg, .name = name };
    }

    pub fn parseRelative(raw: []const u8, current_package: []const u8) LabelError!Label {
        if (std.mem.startsWith(u8, raw, "//") or std.mem.startsWith(u8, raw, "@")) {
            return parseCanonical(raw);
        }
        if (std.mem.startsWith(u8, raw, ":")) {
            const name = raw[1..];
            try validateTargetName(name);
            return .{ .repo = null, .package = current_package, .name = name };
        }
        return error.InvalidLabel;
    }

    pub fn formatAlloc(self: Label, allocator: Allocator) Allocator.Error![]u8 {
        if (self.repo) |r| {
            return std.fmt.allocPrint(allocator, "@{s}//{s}:{s}", .{ r, self.package, self.name });
        }
        return std.fmt.allocPrint(allocator, "//{s}:{s}", .{ self.package, self.name });
    }

    pub fn eql(self: Label, other: Label) bool {
        const repo_eql = if (self.repo) |a|
            (if (other.repo) |b| std.mem.eql(u8, a, b) else false)
        else
            other.repo == null;
        return repo_eql and
            std.mem.eql(u8, self.package, other.package) and
            std.mem.eql(u8, self.name, other.name);
    }
};

fn validateRepoName(name: []const u8) LabelError!void {
    if (name.len == 0) return error.InvalidLabel;
    for (name) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.';
        if (!ok) return error.InvalidLabel;
    }
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.InvalidLabel;
}

fn validatePackagePath(pkg: []const u8) LabelError![]const u8 {
    if (pkg.len == 0) return pkg;
    if (pkg[0] == '/' or pkg[pkg.len - 1] == '/') return error.InvalidLabel;
    var it = std.mem.splitScalar(u8, pkg, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) {
            return error.InvalidLabel;
        }
        if (std.mem.indexOfAny(u8, seg, ":\\") != null) return error.InvalidLabel;
    }
    return pkg;
}

fn validateTargetName(name: []const u8) LabelError!void {
    if (name.len == 0) return error.InvalidLabel;
    if (std.mem.indexOfAny(u8, name, ":/\\") != null) return error.InvalidLabel;
}

test "parse canonical and relative labels" {
    const l1 = try Label.parseCanonical("//libs/zig/kdl:lib");
    try std.testing.expectEqualStrings("libs/zig/kdl", l1.package);
    try std.testing.expectEqualStrings("lib", l1.name);

    const l2 = try Label.parseCanonical("//:root_target");
    try std.testing.expectEqualStrings("", l2.package);
    try std.testing.expectEqualStrings("root_target", l2.name);

    const l3 = try Label.parseCanonical("//apps/api");
    try std.testing.expectEqualStrings("apps/api", l3.package);
    try std.testing.expectEqualStrings("api", l3.name);

    const l4 = try Label.parseRelative(":helper", "apps/api");
    try std.testing.expectEqualStrings("apps/api", l4.package);
    try std.testing.expectEqualStrings("helper", l4.name);

    const formatted = try l1.formatAlloc(std.testing.allocator);
    defer std.testing.allocator.free(formatted);
    try std.testing.expectEqualStrings("//libs/zig/kdl:lib", formatted);

    const ext = try Label.parseCanonical("@some_lib//pkg/sub:target");
    try std.testing.expectEqualStrings("some_lib", ext.repo.?);
    try std.testing.expectEqualStrings("pkg/sub", ext.package);
    try std.testing.expectEqualStrings("target", ext.name);
    const ext_fmt = try ext.formatAlloc(std.testing.allocator);
    defer std.testing.allocator.free(ext_fmt);
    try std.testing.expectEqualStrings("@some_lib//pkg/sub:target", ext_fmt);

    const ext_root = try Label.parseRelative("@zig_toolchain//:compiler", "apps/api");
    try std.testing.expectEqualStrings("zig_toolchain", ext_root.repo.?);
    try std.testing.expectEqualStrings("", ext_root.package);
    try std.testing.expectEqualStrings("compiler", ext_root.name);
}

test "reject malformed labels" {
    const bad = [_][]const u8{
        "",
        "libs/zig/kdl:lib",
        "//",
        "//libs/zig/kdl:",
        "//libs/../apps:x",
        "//libs//kdl:lib",
        "///libs:lib",
        "//libs:a:b",
        "//libs:a/b",
        "@//libs:lib",
        "@bad/repo//libs:lib",
        "@..//libs:lib",
        "@repo:lib",
    };
    for (bad) |raw| {
        try std.testing.expectError(error.InvalidLabel, Label.parseCanonical(raw));
    }
}
