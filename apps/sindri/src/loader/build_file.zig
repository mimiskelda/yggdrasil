const std = @import("std");
const Io = std.Io;
const kdl = @import("kdl");
const Allocator = std.mem.Allocator;
const label_mod = @import("label.zig");
const select_mod = @import("select.zig");
const fs_mod = @import("fs.zig");
const glob_match = @import("glob_match.zig");
const timeout_mod = @import("timeout.zig");
const attempts_mod = @import("attempts.zig");
const exec_constraint = @import("exec_constraint.zig");
const diagnostic = @import("../diagnostic/diagnostic.zig");
const kdl_report = @import("kdl_report.zig");

pub const Label = label_mod.Label;
pub const BuildConfig = select_mod.BuildConfig;

pub const BuildFileError = error{
    InvalidTarget,
    DuplicateTarget,
    InvalidAttribute,
    InvalidGlob,
} || kdl.ParseError || label_mod.LabelError || select_mod.SelectError;

pub const AttrValue = union(enum) {
    string: []const u8,
    integer: i128,
    float: f64,
    boolean: bool,
    null,
    list: []const AttrValue,

    pub fn jsonStringify(self: AttrValue, jws: anytype) !void {
        switch (self) {
            .string => |s| try jws.write(s),
            .integer => |n| try jws.write(n),
            .float => |f| try jws.write(f),
            .boolean => |b| try jws.write(b),
            .null => try jws.write(null),
            .list => |items| {
                try jws.beginArray();
                for (items) |item| {
                    try jws.write(item);
                }
                try jws.endArray();
            },
        }
    }
};

pub const AttrEntry = struct {
    key: []const u8,
    value: AttrValue,
};

pub const SrcGlob = glob_match.Glob;

pub const Target = struct {
    label: []const u8,
    package: []const u8,
    name: []const u8,
    rule: []const u8,
    srcs: []const []const u8,
    src_globs: []const SrcGlob = &.{},
    deps: []const []const u8,
    attrs: []const AttrEntry,
    tags: []const []const u8 = &.{},
    timeout: ?timeout_mod.Limit = null,
    flaky_attempts: ?u32 = null,
    runs_on: ?exec_constraint.Constraint = null,
};

pub const Package = struct {
    arena: std.heap.ArenaAllocator,
    path: []const u8,
    targets: []const Target,

    pub fn deinit(self: *Package) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn findTarget(self: *const Package, name: []const u8) ?Target {
        for (self.targets) |t| {
            if (std.mem.eql(u8, t.name, name)) return t;
        }
        return null;
    }
};

pub const GlobExpander = struct {
    ctx: *const anyopaque,
    expandFn: *const fn (ctx: *const anyopaque, allocator: Allocator, pattern: []const u8, excludes: []const []const u8) anyerror![]const []const u8,

    pub fn expand(self: GlobExpander, allocator: Allocator, pattern: []const u8, excludes: []const []const u8) anyerror![]const []const u8 {
        return self.expandFn(self.ctx, allocator, pattern, excludes);
    }

    pub fn fromDir(io: Io, dir: Io.Dir) DirGlobCtx {
        return .{ .io = io, .dir = dir };
    }
};

pub const DirGlobCtx = struct {
    io: Io,
    dir: Io.Dir,

    pub fn expander(self: *const DirGlobCtx) GlobExpander {
        return .{
            .ctx = self,
            .expandFn = expandDirFn,
        };
    }

    fn expandDirFn(ctx: *const anyopaque, allocator: Allocator, pattern: []const u8, excludes: []const []const u8) anyerror![]const []const u8 {
        const self: *const DirGlobCtx = @ptrCast(@alignCast(ctx));
        return fs_mod.expandGlob(self.io, allocator, self.dir, pattern, excludes);
    }
};

pub fn parseBuildFile(
    allocator: Allocator,
    package_path: []const u8,
    source: []const u8,
    config: *const BuildConfig,
    glob_expander: ?GlobExpander,
) !Package {
    return parseBuildFileReporting(allocator, package_path, source, config, glob_expander, null);
}

fn parseTarget(
    a: Allocator,
    pkg_copy: []const u8,
    package_tags: []const []const u8,
    node: kdl.Node,
    config: *const BuildConfig,
    glob_expander: ?GlobExpander,
    seen_names: *std.StringHashMap(void),
    failure: *Failure,
) !Target {
    const target_name_raw = try targetNameOf(node);
    failure.target = target_name_raw;

    const gop = try seen_names.getOrPut(target_name_raw);
    if (gop.found_existing) return error.DuplicateTarget;

    const target_name = try a.dupe(u8, target_name_raw);
    const rule_name = try a.dupe(u8, node.name);
    const canonical = try (Label{ .package = pkg_copy, .name = target_name }).formatAlloc(a);
    const target_tags = try targetTagsOf(a, package_tags, node);

    var srcs: std.ArrayList([]const u8) = .empty;
    var src_globs: std.ArrayList(SrcGlob) = .empty;
    var deps: std.ArrayList([]const u8) = .empty;
    var attrs: std.ArrayList(AttrEntry) = .empty;

    var target_timeout: ?timeout_mod.Limit = null;
    var target_attempts: ?u32 = null;
    var target_runs_on: ?exec_constraint.Constraint = null;

    for (node.properties) |prop| {
        failure.offset = prop.span.start;
        failure.attr = prop.key;
        if (std.mem.eql(u8, prop.key, timeout_attr) or std.mem.eql(u8, prop.key, attempts_attr) or
            std.mem.eql(u8, prop.key, runs_on_attr)) return error.InvalidAttribute;
        try upsertAttr(a, &attrs, prop.key, try convertScalarValue(a, prop.value));
    }

    for (node.children) |child| {
        failure.offset = child.name_span.start;
        failure.attr = child.name;
        if (std.mem.eql(u8, child.name, tags_attr)) {
            continue;
        } else if (std.mem.eql(u8, child.name, timeout_attr)) {
            if (target_timeout != null) return error.InvalidAttribute;
            target_timeout = try timeoutOf(child);
        } else if (std.mem.eql(u8, child.name, attempts_attr)) {
            if (target_attempts != null) return error.InvalidAttribute;
            target_attempts = try attemptsOf(child);
        } else if (std.mem.eql(u8, child.name, runs_on_attr)) {
            if (target_runs_on != null) return error.InvalidAttribute;
            if (child.properties.len != 0) return error.InvalidAttribute;
            target_runs_on = try runsOnOf(child, config);
        } else if (std.mem.eql(u8, child.name, "srcs")) {
            try evalStringListNode(a, child, config, glob_expander, &srcs, &src_globs);
        } else if (std.mem.eql(u8, child.name, "deps")) {
            var raw_deps: std.ArrayList([]const u8) = .empty;
            try evalStringListNode(a, child, config, null, &raw_deps, null);
            for (raw_deps.items) |raw_dep| {
                const parsed_lbl = try Label.parseRelative(raw_dep, pkg_copy);
                const canon_dep = try parsed_lbl.formatAlloc(a);
                try deps.append(a, canon_dep);
            }
        } else {
            const attr_val = try evalAttrNode(a, child, config, glob_expander);
            try upsertAttr(a, &attrs, child.name, attr_val);
        }
    }

    std.mem.sort(AttrEntry, attrs.items, {}, struct {
        fn lessThan(_: void, x: AttrEntry, y: AttrEntry) bool {
            return std.mem.order(u8, x.key, y.key) == .lt;
        }
    }.lessThan);

    return .{
        .label = canonical,
        .package = pkg_copy,
        .name = target_name,
        .rule = rule_name,
        .srcs = try srcs.toOwnedSlice(a),
        .src_globs = if (src_globs.items.len == 0) &.{} else try src_globs.toOwnedSlice(a),
        .deps = try deps.toOwnedSlice(a),
        .attrs = try attrs.toOwnedSlice(a),
        .tags = target_tags,
        .timeout = target_timeout,
        .flaky_attempts = target_attempts,
        .runs_on = target_runs_on,
    };
}

pub fn buildFilePath(buf: []u8, package_path: []const u8) []const u8 {
    if (package_path.len == 0) return fs_mod.build_filename;
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ package_path, fs_mod.build_filename }) catch fs_mod.build_filename;
}

const Failure = struct {
    offset: usize,
    target: ?[]const u8 = null,
    attr: ?[]const u8 = null,

    fn report(self: Failure, d: *diagnostic.Diagnostic, path: []const u8, source: []const u8, rule: []const u8, err: anyerror) void {
        const what = describeError(err);
        if (self.target) |t| {
            if (self.attr) |attr| {
                kdl_report.at(d, path, source, self.offset, "{f} \"{f}\": `{f}`: {s}", .{ std.zig.fmtString(rule), std.zig.fmtString(t), std.zig.fmtString(attr), what });
            } else {
                kdl_report.at(d, path, source, self.offset, "{f} \"{f}\": {s}", .{ std.zig.fmtString(rule), std.zig.fmtString(t), what });
            }
        } else {
            kdl_report.at(d, path, source, self.offset, "`{f}` node: {s}", .{ std.zig.fmtString(rule), what });
        }
    }
};

fn describeError(err: anyerror) []const u8 {
    return switch (err) {
        error.InvalidTarget => "a target is a rule name with one string argument, its target name, which has no `:`, `/` or `\\`",
        error.DuplicateTarget => "another target in this file has the same name",
        error.InvalidAttribute => "invalid attribute value",
        error.InvalidGlob => "invalid glob",
        error.NoSelectMatch => "no `select` branch matches this build and it has no `default`",
        error.AmbiguousSelectMatch => "more than one `select` branch matches this build",
        error.InvalidSelectBranch => "invalid `select` branch",
        error.InvalidLabel => "invalid label",
        else => @errorName(err),
    };
}

pub fn parseBuildFileReporting(
    allocator: Allocator,
    package_path: []const u8,
    source: []const u8,
    config: *const BuildConfig,
    glob_expander: ?GlobExpander,
    diag: ?*diagnostic.Diagnostic,
) !Package {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = buildFilePath(&path_buf, package_path);
    var doc = try kdl_report.parse(allocator, path, source, diag);
    defer doc.deinit();

    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    const pkg_copy = try a.dupe(u8, package_path);
    const package_tags = packageDefaultTags(a, doc.nodes) catch |err| {
        if (diag) |d| if (packageBlockOffset(doc.nodes)) |offset| (Failure{ .offset = offset }).report(d, path, source, "package", err);
        return err;
    };

    var targets: std.ArrayList(Target) = .empty;
    var seen_names = std.StringHashMap(void).init(a);

    for (doc.nodes) |node| {
        if (isPackageBlock(node)) continue;
        var failure: Failure = .{ .offset = node.name_span.start };
        const target = parseTarget(a, pkg_copy, package_tags, node, config, glob_expander, &seen_names, &failure) catch |err| {
            if (diag) |d| failure.report(d, path, source, node.name, err);
            return err;
        };
        try targets.append(a, target);
    }

    return .{
        .arena = arena,
        .path = pkg_copy,
        .targets = try targets.toOwnedSlice(a),
    };
}

const timeout_attr = "timeout";

fn timeoutOf(node: kdl.Node) BuildFileError!timeout_mod.Limit {
    if (node.args.len != 1 or node.properties.len != 0 or node.children.len != 0) return error.InvalidAttribute;
    const text = node.args[0].asString() orelse return error.InvalidAttribute;
    return timeout_mod.parse(text) catch error.InvalidAttribute;
}

const attempts_attr = "flaky_attempts";

fn attemptsOf(node: kdl.Node) BuildFileError!u32 {
    if (node.args.len != 1 or node.properties.len != 0 or node.children.len != 0) return error.InvalidAttribute;
    return switch (node.args[0]) {
        .integer => |n| attempts_mod.fromInt(n),
        .string => |s| attempts_mod.parse(s),
        else => error.InvalidAttempts,
    } catch error.InvalidAttribute;
}

const runs_on_attr = "runs_on";

fn runsOnOf(node: kdl.Node, config: *const BuildConfig) BuildFileError!exec_constraint.Constraint {
    if (node.args.len == 1 and node.children.len == 0) {
        const text = node.args[0].asString() orelse return error.InvalidAttribute;
        return exec_constraint.Constraint.parse(text) orelse error.InvalidAttribute;
    }
    if (node.args.len == 0 and node.children.len == 1 and std.mem.eql(u8, node.children[0].name, "select")) {
        const select = node.children[0];
        if (select.args.len != 0 or select.properties.len != 0) return error.InvalidAttribute;
        return runsOnOf(try select_mod.resolve(select, config), config);
    }
    return error.InvalidAttribute;
}

pub const IndexEntry = struct {
    name: []const u8,
    label: []const u8,
    rule: []const u8,
    tags: []const []const u8,
};

pub const PackageIndex = struct {
    arena: std.heap.ArenaAllocator,
    path: []const u8,
    targets: []const IndexEntry,

    pub fn deinit(self: *PackageIndex) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub fn indexBuildFile(allocator: Allocator, package_path: []const u8, source: []const u8) !PackageIndex {
    return indexBuildFileReporting(allocator, package_path, source, null);
}

pub fn indexBuildFileReporting(allocator: Allocator, package_path: []const u8, source: []const u8, diag: ?*diagnostic.Diagnostic) !PackageIndex {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = buildFilePath(&path_buf, package_path);
    var doc = try kdl_report.parse(allocator, path, source, diag);
    defer doc.deinit();

    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    const pkg_copy = try a.dupe(u8, package_path);
    const package_tags = packageDefaultTags(a, doc.nodes) catch |err| {
        if (diag) |d| if (packageBlockOffset(doc.nodes)) |offset| (Failure{ .offset = offset }).report(d, path, source, "package", err);
        return err;
    };

    var entries: std.ArrayList(IndexEntry) = .empty;
    var seen_names = std.StringHashMap(void).init(a);

    for (doc.nodes) |node| {
        if (isPackageBlock(node)) continue;
        var failure: Failure = .{ .offset = node.name_span.start };
        const entry = indexTarget(a, pkg_copy, package_tags, node, &seen_names, &failure) catch |err| {
            if (diag) |d| failure.report(d, path, source, node.name, err);
            return err;
        };
        try entries.append(a, entry);
    }

    return .{
        .arena = arena,
        .path = pkg_copy,
        .targets = try entries.toOwnedSlice(a),
    };
}

fn indexTarget(
    a: Allocator,
    pkg_copy: []const u8,
    package_tags: []const []const u8,
    node: kdl.Node,
    seen_names: *std.StringHashMap(void),
    failure: *Failure,
) !IndexEntry {
    const target_name_raw = try targetNameOf(node);
    failure.target = target_name_raw;

    const gop = try seen_names.getOrPut(target_name_raw);
    if (gop.found_existing) return error.DuplicateTarget;

    const target_name = try a.dupe(u8, target_name_raw);
    return .{
        .name = target_name,
        .label = try (Label{ .package = pkg_copy, .name = target_name }).formatAlloc(a),
        .rule = try a.dupe(u8, node.name),
        .tags = try targetTagsOf(a, package_tags, node),
    };
}

const tags_attr = "tags";

fn packageBlockOffset(nodes: []const kdl.Node) ?usize {
    var found: ?usize = null;
    for (nodes) |node| {
        if (!isPackageBlock(node)) continue;
        if (found != null) return node.name_span.start;
        found = node.name_span.start;
    }
    return found;
}

fn isPackageBlock(node: kdl.Node) bool {
    return std.mem.eql(u8, node.name, "package") and node.args.len == 0;
}

fn targetNameOf(node: kdl.Node) BuildFileError![]const u8 {
    if (node.name.len == 0) return error.InvalidTarget;
    if (node.args.len != 1) return error.InvalidTarget;
    const name = node.args[0].asString() orelse return error.InvalidTarget;
    if (name.len == 0 or std.mem.findAny(u8, name, ":/\\") != null) return error.InvalidTarget;
    return name;
}

const sync_attr = "sync";

fn packageDefaultTags(a: Allocator, nodes: []const kdl.Node) BuildFileError![]const []const u8 {
    var found = false;
    var out: std.ArrayList([]const u8) = .empty;
    for (nodes) |node| {
        if (!isPackageBlock(node)) continue;
        if (found or node.properties.len != 0) return error.InvalidTarget;
        found = true;
        for (node.children) |child| {
            if (std.mem.eql(u8, child.name, sync_attr)) {
                const ok = child.args.len == 1 and child.args[0].asBool() != null and
                    child.properties.len == 0 and child.children.len == 0;
                if (!ok) return error.InvalidTarget;
                continue;
            }
            if (!std.mem.eql(u8, child.name, tags_attr)) return error.InvalidTarget;
            try appendLiteralTags(a, child, &out);
        }
    }
    return out.toOwnedSlice(a);
}

fn targetTagsOf(a: Allocator, package_tags: []const []const u8, node: kdl.Node) BuildFileError![]const []const u8 {
    for (node.properties) |prop| {
        if (std.mem.eql(u8, prop.key, tags_attr)) return error.InvalidAttribute;
    }
    var out: std.ArrayList([]const u8) = .empty;
    try out.appendSlice(a, package_tags);
    for (node.children) |child| {
        if (std.mem.eql(u8, child.name, tags_attr)) try appendLiteralTags(a, child, &out);
    }
    return out.toOwnedSlice(a);
}

fn appendLiteralTags(a: Allocator, node: kdl.Node, out: *std.ArrayList([]const u8)) BuildFileError!void {
    if (node.children.len != 0 or node.properties.len != 0) return error.InvalidAttribute;
    for (node.args) |arg| {
        const s = arg.asString() orelse return error.InvalidAttribute;
        try out.append(a, try a.dupe(u8, s));
    }
}

fn evalStringListNode(
    a: Allocator,
    node: kdl.Node,
    config: *const BuildConfig,
    glob_expander: ?GlobExpander,
    out: *std.ArrayList([]const u8),
    globs_out: ?*std.ArrayList(SrcGlob),
) !void {
    for (node.args) |arg| {
        const s = arg.asString() orelse return error.InvalidAttribute;
        try out.append(a, try a.dupe(u8, s));
    }

    for (node.children) |child| {
        if (std.mem.eql(u8, child.name, "select")) {
            const branch = try select_mod.resolve(child, config);
            try evalStringListNode(a, branch, config, glob_expander, out, globs_out);
        } else if (std.mem.eql(u8, child.name, "glob")) {
            const g = try parseGlobNode(a, child);
            try out.appendSlice(a, try expandGlobNode(a, g, glob_expander));
            if (globs_out) |gs| try gs.append(a, g);
        } else {
            return error.InvalidAttribute;
        }
    }
}

fn evalGlobNode(a: Allocator, node: kdl.Node, glob_expander: ?GlobExpander) ![]const []const u8 {
    return expandGlobNode(a, try parseGlobNode(a, node), glob_expander);
}

fn parseGlobNode(a: Allocator, node: kdl.Node) !SrcGlob {
    if (node.args.len == 0 or node.properties.len > 0) return error.InvalidGlob;

    var excludes: std.ArrayList([]const u8) = .empty;
    for (node.children) |child| {
        if (!std.mem.eql(u8, child.name, "exclude") or child.args.len == 0 or
            child.properties.len > 0 or child.children.len > 0) return error.InvalidGlob;
        for (child.args) |v| try excludes.append(a, try a.dupe(u8, v.asString() orelse return error.InvalidGlob));
    }
    const patterns = try a.alloc([]const u8, node.args.len);
    for (patterns, node.args) |*p, v| p.* = try a.dupe(u8, v.asString() orelse return error.InvalidGlob);
    return .{ .patterns = patterns, .excludes = try excludes.toOwnedSlice(a) };
}

fn expandGlobNode(a: Allocator, g: SrcGlob, glob_expander: ?GlobExpander) ![]const []const u8 {
    const expander = glob_expander orelse return error.InvalidGlob;
    var out: std.ArrayList([]const u8) = .empty;
    for (g.patterns) |pattern| try out.appendSlice(a, try expander.expand(a, pattern, g.excludes));
    return out.items;
}

fn evalAttrNode(
    a: Allocator,
    node: kdl.Node,
    config: *const BuildConfig,
    glob_expander: ?GlobExpander,
) !AttrValue {
    if (node.children.len > 0) {
        var values: std.ArrayList(AttrValue) = .empty;
        for (node.args) |arg| {
            try values.append(a, try convertScalarValue(a, arg));
        }
        for (node.children) |child| {
            if (std.mem.eql(u8, child.name, "select")) {
                const branch = try select_mod.resolve(child, config);
                const resolved = try evalAttrNode(a, branch, config, glob_expander);
                switch (resolved) {
                    .list => |items| try values.appendSlice(a, items),
                    else => try values.append(a, resolved),
                }
            } else if (std.mem.eql(u8, child.name, "glob")) {
                for (try evalGlobNode(a, child, glob_expander)) |path| {
                    try values.append(a, .{ .string = path });
                }
            } else {
                return error.InvalidAttribute;
            }
        }
        if (node.args.len == 0 and values.items.len == 1 and node.children.len == 1 and std.mem.eql(u8, node.children[0].name, "select")) {
            return values.items[0];
        }
        return .{ .list = try values.toOwnedSlice(a) };
    }

    if (node.args.len == 1) {
        return try convertScalarValue(a, node.args[0]);
    }
    if (node.args.len == 0) {
        return .{ .list = &.{} };
    }

    var list: std.ArrayList(AttrValue) = .empty;
    for (node.args) |arg| {
        try list.append(a, try convertScalarValue(a, arg));
    }
    return .{ .list = try list.toOwnedSlice(a) };
}

fn convertScalarValue(a: Allocator, val: kdl.Value) Allocator.Error!AttrValue {
    return switch (val) {
        .string => |s| .{ .string = try a.dupe(u8, s) },
        .integer => |n| .{ .integer = n },
        .float => |f| .{ .float = f },
        .boolean => |b| .{ .boolean = b },
        .null => .null,
    };
}

fn upsertAttr(a: Allocator, attrs: *std.ArrayList(AttrEntry), key: []const u8, val: AttrValue) Allocator.Error!void {
    for (attrs.items) |*entry| {
        if (std.mem.eql(u8, entry.key, key)) {
            entry.value = val;
            return;
        }
    }
    try attrs.append(a, .{
        .key = try a.dupe(u8, key),
        .value = val,
    });
}

test "parseBuildFile resolves select, globs, deps, and attributes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "src/net");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/net/b.zig", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/net/a.zig", .data = "" });

    const src =
        \\zig_binary "server" {
        \\    srcs "src/main.zig" {
        \\        select {
        \\            os="linux" "src/epoll.zig"
        \\            os="macos" "src/kqueue.zig"
        \\            default "src/fallback.zig"
        \\        }
        \\        glob "src/net/*.zig"
        \\    }
        \\    deps "//libs/zig/kdl:lib" ":local_helper"
        \\    optimize "ReleaseFast"
        \\    strip true
        \\}
        \\zig_library "local_helper" {
        \\    srcs "src/helper.zig"
        \\}
    ;

    var cfg = BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();

    const dir_ctx = GlobExpander.fromDir(io, tmp.dir);
    var pkg = try parseBuildFile(gpa, "apps/api", src, &cfg, dir_ctx.expander());
    defer pkg.deinit();

    try std.testing.expectEqual(@as(usize, 2), pkg.targets.len);
    const server = pkg.findTarget("server").?;
    try std.testing.expectEqualStrings("//apps/api:server", server.label);
    try std.testing.expectEqualStrings("zig_binary", server.rule);
    try std.testing.expectEqual(@as(usize, 4), server.srcs.len);
    try std.testing.expectEqualStrings("src/main.zig", server.srcs[0]);
    try std.testing.expectEqualStrings("src/epoll.zig", server.srcs[1]);
    try std.testing.expectEqualStrings("src/net/a.zig", server.srcs[2]);
    try std.testing.expectEqualStrings("src/net/b.zig", server.srcs[3]);

    try std.testing.expectEqual(@as(usize, 2), server.deps.len);
    try std.testing.expectEqualStrings("//libs/zig/kdl:lib", server.deps[0]);
    try std.testing.expectEqualStrings("//apps/api:local_helper", server.deps[1]);

    try std.testing.expectEqual(@as(usize, 2), server.attrs.len);
    try std.testing.expectEqualStrings("optimize", server.attrs[0].key);
    try std.testing.expectEqualStrings("ReleaseFast", server.attrs[0].value.string);
    try std.testing.expectEqualStrings("strip", server.attrs[1].key);
    try std.testing.expectEqual(true, server.attrs[1].value.boolean);
}

test "parseBuildFile applies a glob's exclude patterns and rejects other glob children" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "ts/a/dist");
    try tmp.dir.writeFile(io, .{ .sub_path = "ts/a/index.ts", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ts/a/dist/index.js", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ts/a/index.test.ts", .data = "" });

    var cfg = BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    const dir_ctx = GlobExpander.fromDir(io, tmp.dir);

    const src =
        \\ts_library "tree" {
        \\    srcs {
        \\        glob "ts/a/*.ts" "ts/a/dist/*" {
        \\            exclude "**/dist/**" "**/*.test.ts"
        \\        }
        \\    }
        \\}
    ;
    var pkg = try parseBuildFile(gpa, "gen", src, &cfg, dir_ctx.expander());
    defer pkg.deinit();
    const srcs = pkg.findTarget("tree").?.srcs;
    try std.testing.expectEqual(@as(usize, 1), srcs.len);
    try std.testing.expectEqualStrings("ts/a/index.ts", srcs[0]);
    const globs = pkg.findTarget("tree").?.src_globs;
    try std.testing.expectEqual(@as(usize, 1), globs.len);
    try std.testing.expect(globs[0].matchesPath("ts/a/gone.ts"));
    try std.testing.expect(!globs[0].matchesPath("ts/a/gone.test.ts"));
    try std.testing.expect(!globs[0].matchesPath("ts/a/dist/gone.ts"));

    const bad_globs = [_][]const u8{
        \\ts_library "tree" { srcs { glob "**" { include "*.ts"; }; }; }
        ,
        \\ts_library "tree" { srcs { glob "**" exclude="dist/**"; }; }
        ,
        \\ts_library "tree" { srcs { glob "**" { exclude; }; }; }
        ,
        \\ts_library "tree" { srcs { glob "**" { exclude 1; }; }; }
        ,
    };
    for (bad_globs) |bad| {
        try std.testing.expectError(error.InvalidGlob, parseBuildFile(gpa, "gen", bad, &cfg, dir_ctx.expander()));
    }
}

test "parseBuildFile collects tags outside attrs and prepends package defaults" {
    const gpa = std.testing.allocator;
    const src =
        \\zig_binary "server" {
        \\    tags "slow" "env=staging"
        \\    optimize "ReleaseFast"
        \\    tags "owner=core"
        \\}
        \\package {
        \\    tags "project=ledger" "env=prod"
        \\    sync #false
        \\}
        \\(keep)zig_library "helper" {
        \\    deps (keep)":server"
        \\}
    ;
    var cfg = BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    var pkg = try parseBuildFile(gpa, "apps/api", src, &cfg, null);
    defer pkg.deinit();

    try std.testing.expectEqual(@as(usize, 2), pkg.targets.len);
    const server = pkg.findTarget("server").?;
    const expected = [_][]const u8{ "project=ledger", "env=prod", "slow", "env=staging", "owner=core" };
    try std.testing.expectEqual(expected.len, server.tags.len);
    for (expected, server.tags) |e, t| try std.testing.expectEqualStrings(e, t);
    try std.testing.expectEqual(@as(usize, 1), server.attrs.len);
    try std.testing.expectEqualStrings("optimize", server.attrs[0].key);

    const helper = pkg.findTarget("helper").?;
    try std.testing.expectEqual(@as(usize, 2), helper.tags.len);
    try std.testing.expectEqualStrings("project=ledger", helper.tags[0]);
    try std.testing.expectEqual(@as(usize, 0), helper.attrs.len);
    try std.testing.expectEqualStrings("//apps/api:server", helper.deps[0]);
}

test "parseBuildFile reads a target's timeout outside attrs" {
    const gpa = std.testing.allocator;
    var cfg = BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    var pkg = try parseBuildFile(gpa, "apps/api",
        \\zig_test "test" {
        \\    timeout "30m"
        \\}
        \\bun_run "dev" {
        \\    timeout "none"
        \\}
        \\bun_test "unit"
    , &cfg, null);
    defer pkg.deinit();
    try std.testing.expectEqual(timeout_mod.Limit{ .seconds = 1800 }, pkg.findTarget("test").?.timeout.?);
    try std.testing.expectEqual(@as(usize, 0), pkg.findTarget("test").?.attrs.len);
    try std.testing.expectEqual(timeout_mod.Limit.none, pkg.findTarget("dev").?.timeout.?);
    try std.testing.expect(pkg.findTarget("unit").?.timeout == null);

    const bad = [_][]const u8{
        "zig_test \"t\" { timeout \"30\"; }",
        "zig_test \"t\" { timeout \"1m\" \"2m\"; }",
        "zig_test \"t\" { timeout \"1m\"; timeout \"2m\"; }",
        "zig_test \"t\" timeout=\"1m\"",
    };
    for (bad) |src| try std.testing.expectError(error.InvalidAttribute, parseBuildFile(gpa, "p", src, &cfg, null));
}

test "parseBuildFile reads a target's flaky_attempts outside attrs" {
    const gpa = std.testing.allocator;
    var cfg = BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    var pkg = try parseBuildFile(gpa, "apps/api",
        \\bun_test "unit" {
        \\    flaky_attempts 3
        \\}
        \\zig_test "test" {
        \\    flaky_attempts "2"
        \\    timeout "5m"
        \\}
        \\bun_test "e2e"
    , &cfg, null);
    defer pkg.deinit();
    try std.testing.expectEqual(@as(?u32, 3), pkg.findTarget("unit").?.flaky_attempts);
    try std.testing.expectEqual(@as(usize, 0), pkg.findTarget("unit").?.attrs.len);
    try std.testing.expectEqual(@as(?u32, 2), pkg.findTarget("test").?.flaky_attempts);
    try std.testing.expectEqual(@as(usize, 0), pkg.findTarget("test").?.attrs.len);
    try std.testing.expect(pkg.findTarget("e2e").?.flaky_attempts == null);

    const bad = [_][]const u8{
        "bun_test \"t\" { flaky_attempts 0; }",
        "bun_test \"t\" { flaky_attempts 101; }",
        "bun_test \"t\" { flaky_attempts \"x\"; }",
        "bun_test \"t\" { flaky_attempts; }",
        "bun_test \"t\" { flaky_attempts 2 3; }",
        "bun_test \"t\" { flaky_attempts 2; flaky_attempts 3; }",
        "bun_test \"t\" flaky_attempts=2",
    };
    for (bad) |src| try std.testing.expectError(error.InvalidAttribute, parseBuildFile(gpa, "p", src, &cfg, null));
}

test "parseBuildFile reads a target's runs_on outside attrs, literal or through select" {
    const gpa = std.testing.allocator;
    const src =
        \\zig_test "native" {
        \\    runs_on "target"
        \\}
        \\zig_test "anywhere" {
        \\    runs_on "any"
        \\}
        \\zig_test "mac_only" {
        \\    runs_on {
        \\        select {
        \\            os="macos" "target"
        \\            default "any"
        \\        }
        \\    }
        \\}
        \\zig_test "unset"
    ;
    var linux = BuildConfig.init(gpa, "linux", "x86_64");
    defer linux.deinit();
    var macos = BuildConfig.init(gpa, "macos", "aarch64");
    defer macos.deinit();

    var on_linux = try parseBuildFile(gpa, "p", src, &linux, null);
    defer on_linux.deinit();
    try std.testing.expectEqual(exec_constraint.Constraint.target, on_linux.findTarget("native").?.runs_on.?);
    try std.testing.expectEqual(@as(usize, 0), on_linux.findTarget("native").?.attrs.len);
    try std.testing.expectEqual(exec_constraint.Constraint.any, on_linux.findTarget("anywhere").?.runs_on.?);
    try std.testing.expectEqual(exec_constraint.Constraint.any, on_linux.findTarget("mac_only").?.runs_on.?);
    try std.testing.expectEqual(@as(usize, 0), on_linux.findTarget("mac_only").?.attrs.len);
    try std.testing.expect(on_linux.findTarget("unset").?.runs_on == null);

    var on_macos = try parseBuildFile(gpa, "p", src, &macos, null);
    defer on_macos.deinit();
    try std.testing.expectEqual(exec_constraint.Constraint.target, on_macos.findTarget("mac_only").?.runs_on.?);

    const bad = [_][]const u8{
        "zig_test \"t\" { runs_on \"host\"; }",
        "zig_test \"t\" { runs_on \"Target\"; }",
        "zig_test \"t\" { runs_on; }",
        "zig_test \"t\" { runs_on \"target\" \"any\"; }",
        "zig_test \"t\" { runs_on #true; }",
        "zig_test \"t\" { runs_on os=\"linux\" arch=\"x86_64\"; }",
        "zig_test \"t\" { runs_on \"target\"; runs_on \"any\"; }",
        "zig_test \"t\" { runs_on { select { default \"linux\"; }; }; }",
        "zig_test \"t\" { runs_on { glob \"*\"; }; }",
        "zig_test \"t\" { runs_on { select \"host\" { default \"target\"; }; }; }",
        "zig_test \"t\" runs_on=\"target\"",
    };
    for (bad) |bad_src| try std.testing.expectError(error.InvalidAttribute, parseBuildFile(gpa, "p", bad_src, &linux, null));
}

test "non-literal tags and malformed package blocks are rejected by both parsers" {
    const gpa = std.testing.allocator;
    var cfg = BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();

    const bad_attr = [_][]const u8{
        "lib \"a\" {\n    tags {\n        select {\n            default \"x\"\n        }\n    }\n}",
        "lib \"a\" {\n    tags {\n        glob \"*.zig\"\n    }\n}",
        "lib \"a\" {\n    tags \"ok\" 1\n}",
        "lib \"a\" {\n    tags true\n}",
        "lib \"a\" {\n    tags k=\"v\"\n}",
        "lib \"a\" tags=\"slow\"",
        "package {\n    tags \"a\" {\n        select {\n            default \"x\"\n        }\n    }\n}",
    };
    for (bad_attr) |src| {
        try std.testing.expectError(error.InvalidAttribute, parseBuildFile(gpa, "p", src, &cfg, null));
        try std.testing.expectError(error.InvalidAttribute, indexBuildFile(gpa, "p", src));
    }

    const bad_target = [_][]const u8{
        "package {\n    srcs \"a.zig\"\n}",
        "package {\n    sync \"off\"\n}",
        "package {\n    sync\n}",
        "package {\n    tags \"a\"\n}\npackage {\n    tags \"b\"\n}",
        "package visibility=\"public\" {\n}",
        "lib \"a\" \"b\"",
        "lib \"\"",
    };
    for (bad_target) |src| {
        try std.testing.expectError(error.InvalidTarget, parseBuildFile(gpa, "p", src, &cfg, null));
        try std.testing.expectError(error.InvalidTarget, indexBuildFile(gpa, "p", src));
    }

    const dup = "lib \"a\"\nbin \"a\"";
    try std.testing.expectError(error.DuplicateTarget, parseBuildFile(gpa, "p", dup, &cfg, null));
    try std.testing.expectError(error.DuplicateTarget, indexBuildFile(gpa, "p", dup));
}

test "indexBuildFile reads names, rules and tags without evaluating select or glob" {
    const gpa = std.testing.allocator;
    const src =
        \\package {
        \\    tags "env=prod"
        \\}
        \\zig_binary "server" {
        \\    srcs {
        \\        glob "src/**/*.zig"
        \\    }
        \\    deps {
        \\        select {
        \\            os="plan9" ":nowhere"
        \\        }
        \\    }
        \\    tags "slow"
        \\}
        \\package "pkg_rule"
    ;

    var cfg = BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    try std.testing.expectError(error.InvalidGlob, parseBuildFile(gpa, "apps/api", src, &cfg, null));

    var index = try indexBuildFile(gpa, "apps/api", src);
    defer index.deinit();
    try std.testing.expectEqualStrings("apps/api", index.path);
    try std.testing.expectEqual(@as(usize, 2), index.targets.len);

    const server = index.targets[0];
    try std.testing.expectEqualStrings("server", server.name);
    try std.testing.expectEqualStrings("//apps/api:server", server.label);
    try std.testing.expectEqualStrings("zig_binary", server.rule);
    try std.testing.expectEqual(@as(usize, 2), server.tags.len);
    try std.testing.expectEqualStrings("env=prod", server.tags[0]);
    try std.testing.expectEqualStrings("slow", server.tags[1]);

    const pkg_rule = index.targets[1];
    try std.testing.expectEqualStrings("package", pkg_rule.rule);
    try std.testing.expectEqualStrings("//apps/api:pkg_rule", pkg_rule.label);
    try std.testing.expectEqual(@as(usize, 1), pkg_rule.tags.len);
}

test "a target name a label cannot address is rejected by both parsers" {
    const gpa = std.testing.allocator;
    var cfg = BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    for ([_][]const u8{ "lib \"a/b\"", "lib \"a:b\"", "lib \"a\\\\b\"" }) |src| {
        try std.testing.expectError(error.InvalidTarget, parseBuildFile(gpa, "p", src, &cfg, null));
        try std.testing.expectError(error.InvalidTarget, indexBuildFile(gpa, "p", src));
    }
}

test "a BUILD.kdl error names the file, line, target and attribute in both parsers" {
    const gpa = std.testing.allocator;
    var cfg = BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    const cases = [_]struct { src: []const u8, full: []const u8, index: ?[]const u8 = null }{
        .{
            .src = "genrule \"a\" {\n    cmd \"true\"\n    flaky_attempts 0\n}\n",
            .full = "pkg/BUILD.kdl:3:5: genrule \"a\": `flaky_attempts`: invalid attribute value\n        flaky_attempts 0\n        ^",
        },
        .{
            .src = "genrule \"a\" mode=\"x\" timeout=\"5s\"\n",
            .full = "pkg/BUILD.kdl:1:22: genrule \"a\": `timeout`: invalid attribute value\n    genrule \"a\" mode=\"x\" timeout=\"5s\"\n                         ^",
        },
        .{
            .src = "genrule \"a\"\ngenrule \"a\"\n",
            .full = "pkg/BUILD.kdl:2:1: genrule \"a\": another target in this file has the same name\n    genrule \"a\"\n    ^",
            .index = "pkg/BUILD.kdl:2:1: genrule \"a\": another target in this file has the same name\n    genrule \"a\"\n    ^",
        },
        .{
            .src = "genrule \"a\"\ngenrule \"b/c\"\n",
            .full = "pkg/BUILD.kdl:2:1: `genrule` node: a target is a rule name with one string argument, its target name, which has no `:`, `/` or `\\`\n    genrule \"b/c\"\n    ^",
            .index = "pkg/BUILD.kdl:2:1: `genrule` node: a target is a rule name with one string argument, its target name, which has no `:`, `/` or `\\`\n    genrule \"b/c\"\n    ^",
        },
        .{
            .src = "genrule \"a\" {\n    deps \"//x:y:z\"\n}\n",
            .full = "pkg/BUILD.kdl:2:5: genrule \"a\": `deps`: invalid label\n        deps \"//x:y:z\"\n        ^",
        },
        .{
            .src = "genrule \"a\" {\n    out {\n        select {\n            os=\"windows\" \"a.exe\"\n        }\n    }\n}\n",
            .full = "pkg/BUILD.kdl:2:5: genrule \"a\": `out`: no `select` branch matches this build and it has no `default`\n        out {\n        ^",
        },
        .{
            .src = "genrule \"a\" {\n    cmd \"\\q\"\n}\n",
            .full = "pkg/BUILD.kdl:2:9: invalid escape in string\n        cmd \"\\q\"\n            ^",
            .index = "pkg/BUILD.kdl:2:9: invalid escape in string\n        cmd \"\\q\"\n            ^",
        },
    };
    for (cases) |c| {
        var diag = diagnostic.Diagnostic.init(gpa);
        defer diag.deinit();
        try std.testing.expect(std.meta.isError(parseBuildFileReporting(gpa, "pkg", c.src, &cfg, null, &diag)));
        try std.testing.expectEqualStrings(c.full, diag.get().?);
        var index_diag = diagnostic.Diagnostic.init(gpa);
        defer index_diag.deinit();
        if (c.index) |want| {
            try std.testing.expect(std.meta.isError(indexBuildFileReporting(gpa, "pkg", c.src, &index_diag)));
            try std.testing.expectEqualStrings(want, index_diag.get().?);
        } else {
            var index = try indexBuildFileReporting(gpa, "pkg", c.src, &index_diag);
            index.deinit();
        }
    }
}

test "a root package's errors name BUILD.kdl alone" {
    const gpa = std.testing.allocator;
    var cfg = BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    var diag = diagnostic.Diagnostic.init(gpa);
    defer diag.deinit();
    try std.testing.expectError(error.UnclosedChildrenBlock, parseBuildFileReporting(gpa, "", "genrule \"a\" {\n", &cfg, null, &diag));
    try std.testing.expectEqualStrings("BUILD.kdl:1:13: children block `{` is never closed\n    genrule \"a\" {\n                ^", diag.get().?);
}

test "a repeated attribute keeps one entry, the last one given" {
    const gpa = std.testing.allocator;
    var cfg = BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    var pkg = try parseBuildFile(gpa, "p",
        \\lib "props" mode="a" mode="b"
        \\lib "mixed" mode="a" {
        \\    mode "c"
        \\}
    , &cfg, null);
    defer pkg.deinit();
    for ([_][2][]const u8{ .{ "props", "b" }, .{ "mixed", "c" } }) |case| {
        const attrs = pkg.findTarget(case[0]).?.attrs;
        try std.testing.expectEqual(@as(usize, 1), attrs.len);
        try std.testing.expectEqualStrings("mode", attrs[0].key);
        try std.testing.expectEqualStrings(case[1], attrs[0].value.string);
    }
}
