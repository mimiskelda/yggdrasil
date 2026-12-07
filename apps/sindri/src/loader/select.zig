const std = @import("std");
const kdl = @import("kdl");
const Allocator = std.mem.Allocator;

pub const SelectError = error{
    AmbiguousSelectMatch,
    NoSelectMatch,
    InvalidSelectBranch,
};

pub const BuildConfig = struct {
    os: []const u8,
    arch: []const u8,
    features: std.StringHashMap(void),

    pub fn init(allocator: Allocator, os: []const u8, arch: []const u8) BuildConfig {
        return .{
            .os = os,
            .arch = arch,
            .features = std.StringHashMap(void).init(allocator),
        };
    }

    pub fn deinit(self: *BuildConfig) void {
        self.features.deinit();
        self.* = undefined;
    }

    pub fn addFeature(self: *BuildConfig, feature: []const u8) Allocator.Error!void {
        try self.features.put(feature, {});
    }

    pub fn hasFeature(self: *const BuildConfig, feature: []const u8) bool {
        return self.features.contains(feature);
    }
};

pub fn resolve(select_node: kdl.Node, config: *const BuildConfig) SelectError!kdl.Node {
    var matched_branch: ?kdl.Node = null;
    var default_branch: ?kdl.Node = null;
    var ambiguous = false;

    for (select_node.children) |branch| {
        if (std.mem.eql(u8, branch.name, "default")) {
            if (branch.properties.len != 0) return error.InvalidSelectBranch;
            if (default_branch != null) ambiguous = true;
            default_branch = branch;
            continue;
        }

        if (branch.properties.len == 0) {
            return error.InvalidSelectBranch;
        }

        if (try branchMatches(branch, config)) {
            if (matched_branch != null) ambiguous = true;
            matched_branch = branch;
        }
    }

    if (ambiguous) return error.AmbiguousSelectMatch;

    if (matched_branch) |b| return b;
    if (default_branch) |d| return d;
    return error.NoSelectMatch;
}

fn branchMatches(branch: kdl.Node, config: *const BuildConfig) SelectError!bool {
    var matches = true;
    for (branch.properties) |prop| {
        const value = prop.value.asString() orelse return error.InvalidSelectBranch;
        const holds = if (std.mem.eql(u8, prop.key, "os"))
            std.mem.eql(u8, config.os, value)
        else if (std.mem.eql(u8, prop.key, "arch"))
            std.mem.eql(u8, config.arch, value)
        else if (std.mem.eql(u8, prop.key, "feature"))
            config.hasFeature(value)
        else
            return error.InvalidSelectBranch;
        matches = matches and holds;
    }
    return matches;
}

test "select exact match, multi-condition match, and default fallback" {
    const src =
        \\select {
        \\    os="linux" arch="x86_64" "src/linux_x64.zig"
        \\    os="linux" arch="aarch64" "src/linux_arm64.zig"
        \\    os="macos" "src/kqueue.zig"
        \\    default "src/fallback.zig"
        \\}
    ;
    var doc = try kdl.parse(std.testing.allocator, src);
    defer doc.deinit();

    var linux_x64 = BuildConfig.init(std.testing.allocator, "linux", "x86_64");
    defer linux_x64.deinit();
    const b1 = try resolve(doc.nodes[0], &linux_x64);
    try std.testing.expectEqualStrings("src/linux_x64.zig", b1.args[0].asString().?);

    var mac_arm = BuildConfig.init(std.testing.allocator, "macos", "aarch64");
    defer mac_arm.deinit();
    const b2 = try resolve(doc.nodes[0], &mac_arm);
    try std.testing.expectEqualStrings("src/kqueue.zig", b2.args[0].asString().?);

    var win_x64 = BuildConfig.init(std.testing.allocator, "windows", "x86_64");
    defer win_x64.deinit();
    const b3 = try resolve(doc.nodes[0], &win_x64);
    try std.testing.expectEqualStrings("src/fallback.zig", b3.args[0].asString().?);
}

test "select feature flag matching" {
    const src =
        \\select {
        \\    os="linux" feature="io_uring" "src/uring.zig"
        \\    default "src/epoll.zig"
        \\}
    ;
    var doc = try kdl.parse(std.testing.allocator, src);
    defer doc.deinit();

    var cfg = BuildConfig.init(std.testing.allocator, "linux", "x86_64");
    defer cfg.deinit();
    try std.testing.expectEqualStrings("src/epoll.zig", (try resolve(doc.nodes[0], &cfg)).args[0].asString().?);

    try cfg.addFeature("io_uring");
    try std.testing.expectEqualStrings("src/uring.zig", (try resolve(doc.nodes[0], &cfg)).args[0].asString().?);
}

test "select returns AmbiguousSelectMatch when multiple branches match" {
    const src =
        \\select {
        \\    os="linux" "src/a.zig"
        \\    arch="x86_64" "src/b.zig"
        \\    default "src/c.zig"
        \\}
    ;
    var doc = try kdl.parse(std.testing.allocator, src);
    defer doc.deinit();

    var cfg = BuildConfig.init(std.testing.allocator, "linux", "x86_64");
    defer cfg.deinit();
    try std.testing.expectError(error.AmbiguousSelectMatch, resolve(doc.nodes[0], &cfg));
}

test "select returns NoSelectMatch when no branch matches and no default exists" {
    const src =
        \\select {
        \\    os="linux" "src/epoll.zig"
        \\    os="macos" "src/kqueue.zig"
        \\}
    ;
    var doc = try kdl.parse(std.testing.allocator, src);
    defer doc.deinit();

    var cfg = BuildConfig.init(std.testing.allocator, "windows", "x86_64");
    defer cfg.deinit();
    try std.testing.expectError(error.NoSelectMatch, resolve(doc.nodes[0], &cfg));
}

test "select validates every branch's conditions whichever branch matches" {
    const srcs = [_][]const u8{
        "select {\n    os=\"macos\" archh=\"aarch64\" \"src/a.zig\"\n    default \"src/b.zig\"\n}",
        "select {\n    os=\"macos\" arch=1 \"src/a.zig\"\n    default \"src/b.zig\"\n}",
        "select {\n    os=\"linux\" \"src/a.zig\"\n    os=\"macos\" feature=#true \"src/b.zig\"\n}",
        "select {\n    os=\"linux\" \"src/a.zig\"\n    os=\"linux\" \"src/b.zig\"\n    os=\"macos\" archh=\"aarch64\" \"src/c.zig\"\n}",
        "select {\n    default \"src/a.zig\"\n    default \"src/b.zig\"\n    os=\"macos\" archh=\"aarch64\" \"src/c.zig\"\n}",
    };
    for (srcs) |src| {
        var doc = try kdl.parse(std.testing.allocator, src);
        defer doc.deinit();
        for ([_][]const u8{ "linux", "macos" }) |os| {
            var cfg = BuildConfig.init(std.testing.allocator, os, "aarch64");
            defer cfg.deinit();
            try std.testing.expectError(error.InvalidSelectBranch, resolve(doc.nodes[0], &cfg));
        }
    }
}
