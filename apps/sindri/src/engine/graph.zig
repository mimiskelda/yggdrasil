const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const label_mod = @import("../loader/label.zig");
const workspace_mod = @import("../loader/workspace.zig");
const build_file_mod = @import("../loader/build_file.zig");
const select_mod = @import("../loader/select.zig");
const path_mod = @import("../loader/path.zig");
const fs_mod = @import("../loader/fs.zig");
const tags_mod = @import("../loader/target_tags.zig");
const glob_match = @import("../loader/glob_match.zig");
const diagnostic = @import("../diagnostic/diagnostic.zig");

pub const Label = label_mod.Label;
pub const BuildConfig = select_mod.BuildConfig;
pub const WorkspaceConfig = workspace_mod.WorkspaceConfig;
pub const Target = build_file_mod.Target;
pub const AttrEntry = build_file_mod.AttrEntry;
pub const AttrValue = build_file_mod.AttrValue;

pub const ResolvedGraph = struct {
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    roots: []const []const u8,
    workspace_root: []const u8,
    targets: []const Target,
    parsed_packages: []const []const u8,

    pub fn deinit(self: *ResolvedGraph) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn findTarget(self: *const ResolvedGraph, canonical_label: []const u8) ?Target {
        for (self.targets) |t| {
            if (std.mem.eql(u8, t.label, canonical_label)) return t;
        }
        return null;
    }

    pub fn subgraph(self: *const ResolvedGraph, gpa: Allocator, root_labels_raw: []const []const u8) !ResolvedGraph {
        if (root_labels_raw.len == 0) return error.TargetNotFound;
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();

        var roots: std.ArrayList([]const u8) = .empty;
        for (root_labels_raw) |raw| try roots.append(a, try (try Label.parseCanonical(raw)).formatAlloc(a));
        std.mem.sort([]const u8, roots.items, {}, path_mod.lessThanStr);
        var unique: usize = 0;
        for (roots.items) |r| {
            if (unique > 0 and std.mem.eql(u8, roots.items[unique - 1], r)) continue;
            roots.items[unique] = r;
            unique += 1;
        }
        roots.shrinkRetainingCapacity(unique);

        var by_label: std.StringHashMapUnmanaged(usize) = .empty;
        defer by_label.deinit(gpa);
        try by_label.ensureTotalCapacity(gpa, @intCast(self.targets.len));
        for (self.targets, 0..) |t, i| by_label.putAssumeCapacity(t.label, i);

        const reached = try gpa.alloc(bool, self.targets.len);
        defer gpa.free(reached);
        @memset(reached, false);
        var stack: std.ArrayList(usize) = .empty;
        defer stack.deinit(gpa);
        for (roots.items) |r| try stack.append(gpa, by_label.get(r) orelse return error.TargetNotFound);
        while (stack.pop()) |i| {
            if (reached[i]) continue;
            reached[i] = true;
            for (self.targets[i].deps) |d| try stack.append(gpa, by_label.get(d) orelse return error.TargetNotFound);
        }

        var targets: std.ArrayList(Target) = .empty;
        var packages: std.ArrayList([]const u8) = .empty;
        for (self.targets, reached) |t, r| {
            if (!r) continue;
            try targets.append(a, try cloneTarget(a, t));
            try packages.append(a, try a.dupe(u8, t.package));
        }
        std.mem.sort([]const u8, packages.items, {}, path_mod.lessThanStr);
        unique = 0;
        for (packages.items) |p| {
            if (unique > 0 and std.mem.eql(u8, packages.items[unique - 1], p)) continue;
            packages.items[unique] = p;
            unique += 1;
        }
        packages.shrinkRetainingCapacity(unique);

        const roots_slice = try roots.toOwnedSlice(a);
        const ws_root = try a.dupe(u8, self.workspace_root);
        const targets_slice = try targets.toOwnedSlice(a);
        const packages_slice = try packages.toOwnedSlice(a);
        return .{
            .arena = arena,
            .root = roots_slice[0],
            .roots = roots_slice,
            .workspace_root = ws_root,
            .targets = targets_slice,
            .parsed_packages = packages_slice,
        };
    }

    pub fn writeJson(self: *const ResolvedGraph, writer: *Io.Writer, options: std.json.Stringify.Options) !void {
        var jws: std.json.Stringify = .{
            .writer = writer,
            .options = options,
        };
        try jws.beginObject();

        try jws.objectField("root");
        try jws.write(self.root);

        try jws.objectField("roots");
        try jws.write(self.roots);

        try jws.objectField("targets");
        try jws.beginArray();
        for (self.targets) |t| {
            try jws.beginObject();

            try jws.objectField("label");
            try jws.write(t.label);

            try jws.objectField("package");
            try jws.write(t.package);

            try jws.objectField("name");
            try jws.write(t.name);

            try jws.objectField("rule");
            try jws.write(t.rule);

            try jws.objectField("srcs");
            try jws.write(t.srcs);

            try jws.objectField("deps");
            try jws.write(t.deps);

            try jws.objectField("tags");
            try jws.write(t.tags);

            if (t.runs_on) |r| {
                try jws.objectField("runs_on");
                try jws.write(@tagName(r));
            }

            try jws.objectField("attrs");
            try jws.beginObject();
            for (t.attrs) |attr| {
                try jws.objectField(attr.key);
                try jws.write(attr.value);
            }
            try jws.endObject();

            try jws.endObject();
        }
        try jws.endArray();

        try jws.endObject();
    }
};

const PackageSlot = struct {
    package: ?build_file_mod.Package = null,
    err: ?anyerror = null,
    message: ?[]u8 = null,
};

const SharedLoader = struct {
    io: Io,
    gpa: Allocator,
    workspace_root: []const u8,
    config: *const BuildConfig,
    vocab: *const tags_mod.Vocabulary,
    slots: std.StringHashMapUnmanaged(*PackageSlot) = .empty,

    fn deinit(self: *SharedLoader) void {
        var it = self.slots.iterator();
        while (it.next()) |entry| {
            self.gpa.free(entry.key_ptr.*);
            if (entry.value_ptr.*.package) |*pkg| {
                pkg.deinit();
            }
            if (entry.value_ptr.*.message) |m| self.gpa.free(m);
            self.gpa.destroy(entry.value_ptr.*);
        }
        self.slots.deinit(self.gpa);
    }

    fn loadBatch(self: *SharedLoader, pkg_paths: []const []const u8) !void {
        var group: Io.Group = .init;
        defer group.cancel(self.io);

        var spawned_any = false;
        for (pkg_paths) |pkg_path| {
            const slot_to_load: ?struct { key: []const u8, slot: *PackageSlot } = blk: {
                if (self.slots.contains(pkg_path)) break :blk null;

                const owned_key = try self.gpa.dupe(u8, pkg_path);
                errdefer self.gpa.free(owned_key);

                const slot = try self.gpa.create(PackageSlot);
                errdefer self.gpa.destroy(slot);
                slot.* = .{};

                try self.slots.put(self.gpa, owned_key, slot);
                break :blk .{ .key = owned_key, .slot = slot };
            };

            if (slot_to_load) |item| {
                spawned_any = true;
                group.async(self.io, parsePackageWorker, .{ self, item.key, item.slot });
            }
        }

        if (spawned_any) {
            try group.await(self.io);
        }
    }

    fn getPackage(self: *SharedLoader, pkg_path: []const u8, diag: ?*diagnostic.Diagnostic) !*const build_file_mod.Package {
        const slot = self.slots.get(pkg_path) orelse return error.PackageNotFound;
        if (slot.err) |e| {
            if (slot.message) |m| diagnostic.report(diag, "{s}", .{m});
            return e;
        }
        if (slot.package) |*p| return p;
        return error.PackageNotFound;
    }
};

fn parsePackageWorker(loader: *SharedLoader, pkg_path: []const u8, slot: *PackageSlot) void {
    var diag = diagnostic.Diagnostic.init(loader.gpa);
    const result = parsePackageFromDisk(loader.io, loader.gpa, loader.workspace_root, pkg_path, loader.config, loader.vocab, &diag);
    if (result) |pkg| {
        diag.deinit();
        slot.package = pkg;
    } else |err| {
        slot.err = err;
        slot.message = diag.message;
    }
}

fn parsePackageFromDisk(
    io: Io,
    gpa: Allocator,
    workspace_root: []const u8,
    pkg_path: []const u8,
    config: *const BuildConfig,
    vocab: *const tags_mod.Vocabulary,
    diag: ?*diagnostic.Diagnostic,
) !build_file_mod.Package {
    const abs_pkg_dir = if (pkg_path.len == 0)
        try gpa.dupe(u8, workspace_root)
    else
        try Io.Dir.path.join(gpa, &.{ workspace_root, pkg_path });
    defer gpa.free(abs_pkg_dir);

    var pkg_dir = Io.Dir.openDirAbsolute(io, abs_pkg_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return error.PackageNotFound,
        else => return err,
    };
    defer pkg_dir.close(io);

    const build_source = pkg_dir.readFileAlloc(io, path_mod.build_filename, gpa, .limited(path_mod.max_kdl_bytes)) catch |err| switch (err) {
        error.FileNotFound => return error.PackageNotFound,
        else => return err,
    };
    defer gpa.free(build_source);

    const dir_glob: fs_mod.DirGlob = .{ .io = io, .dir = pkg_dir };
    var pkg = try build_file_mod.parseBuildFileReporting(gpa, pkg_path, build_source, config, dir_glob.expander(), diag);
    errdefer pkg.deinit();
    try resolvePackageTags(&pkg, vocab, diag);
    return pkg;
}

fn resolvePackageTags(pkg: *build_file_mod.Package, vocab: *const tags_mod.Vocabulary, diag: ?*diagnostic.Diagnostic) !void {
    const a = pkg.arena.allocator();
    const resolved = try a.dupe(Target, pkg.targets);
    for (resolved) |*t| {
        t.tags = tags_mod.resolveTags(a, vocab, pkg.path, t.tags) catch |err| {
            if (err == error.UndeclaredTag) diagnostic.report(diag, "target {s} has tag '{s}' that WORKSPACE.kdl does not declare (add it to the `tags` block)", .{ t.label, tags_mod.firstUndeclaredTag(a, vocab, pkg.path, t.tags) });
            return err;
        };
    }
    pkg.targets = resolved;
}

pub fn loadTargetGraph(
    io: Io,
    gpa: Allocator,
    workspace_root: []const u8,
    root_label_raw: []const u8,
    config: *const BuildConfig,
) !ResolvedGraph {
    return loadTargetGraphRoots(io, gpa, workspace_root, &.{root_label_raw}, config);
}

pub fn loadTargetGraphRoots(
    io: Io,
    gpa: Allocator,
    workspace_root: []const u8,
    root_labels_raw: []const []const u8,
    config: *const BuildConfig,
) !ResolvedGraph {
    return loadTargetGraphRootsWith(io, gpa, workspace_root, root_labels_raw, config, .{});
}

pub const LoadOptions = struct {
    check_visibility: bool = true,
    diagnostic: ?*diagnostic.Diagnostic = null,
};

pub fn loadTargetGraphRootsWith(
    io: Io,
    gpa: Allocator,
    workspace_root: []const u8,
    root_labels_raw: []const []const u8,
    config: *const BuildConfig,
    options: LoadOptions,
) !ResolvedGraph {
    if (root_labels_raw.len == 0) return error.TargetNotFound;
    var root_canon: std.ArrayList([]const u8) = .empty;
    defer {
        for (root_canon.items) |r| gpa.free(r);
        root_canon.deinit(gpa);
    }
    for (root_labels_raw) |raw| {
        const lbl = try Label.parseCanonical(raw);
        try root_canon.append(gpa, try lbl.formatAlloc(gpa));
    }
    std.mem.sort([]const u8, root_canon.items, {}, path_mod.lessThanStr);

    const ws_path = try Io.Dir.path.join(gpa, &.{ workspace_root, path_mod.workspace_filename });
    defer gpa.free(ws_path);

    const ws_source = try Io.Dir.cwd().readFileAlloc(io, ws_path, gpa, .limited(path_mod.max_kdl_bytes));
    defer gpa.free(ws_source);

    var ws_config = try workspace_mod.parseReporting(gpa, ws_source, options.diagnostic);
    defer ws_config.deinit();

    var loader = SharedLoader{
        .io = io,
        .gpa = gpa,
        .workspace_root = workspace_root,
        .config = config,
        .vocab = &ws_config.tags,
    };
    defer loader.deinit();

    var frontier: std.ArrayList([]const u8) = .empty;
    defer {
        for (frontier.items) |s| gpa.free(s);
        frontier.deinit(gpa);
    }

    var expanded_targets = std.StringHashMapUnmanaged(void).empty;
    defer {
        var it = expanded_targets.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        expanded_targets.deinit(gpa);
    }

    var reachable = std.StringHashMapUnmanaged(Target).empty;
    defer reachable.deinit(gpa);

    var dependents = std.StringHashMapUnmanaged([]const u8).empty;
    defer {
        var it = dependents.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        dependents.deinit(gpa);
    }

    for (root_canon.items) |r| try frontier.append(gpa, try gpa.dupe(u8, r));

    while (frontier.items.len > 0) {
        var pkgs_to_load: std.ArrayList([]const u8) = .empty;
        defer pkgs_to_load.deinit(gpa);

        var wave_pkg_set = std.StringHashMapUnmanaged(void).empty;
        defer wave_pkg_set.deinit(gpa);

        for (frontier.items) |lbl_str| {
            const lbl = try Label.parseCanonical(lbl_str);
            if (!loader.slots.contains(lbl.package)) {
                const gop = try wave_pkg_set.getOrPut(gpa, lbl.package);
                if (!gop.found_existing) {
                    try pkgs_to_load.append(gpa, lbl.package);
                }
            }
        }

        if (pkgs_to_load.items.len > 0) {
            try loader.loadBatch(pkgs_to_load.items);
        }

        var next_frontier: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (next_frontier.items) |s| gpa.free(s);
            next_frontier.deinit(gpa);
        }

        for (frontier.items) |lbl_str| {
            if (expanded_targets.contains(lbl_str)) continue;
            {
                const owned_lbl = try gpa.dupe(u8, lbl_str);
                errdefer gpa.free(owned_lbl);
                try expanded_targets.put(gpa, owned_lbl, {});
            }

            const lbl = try Label.parseCanonical(lbl_str);
            const dependent = dependents.get(lbl_str);
            const pkg = loader.getPackage(lbl.package, options.diagnostic) catch |err| {
                if (err == error.PackageNotFound) reportMissing(options.diagnostic, dependent, lbl_str, lbl.package, null);
                return err;
            };
            const target = pkg.findTarget(lbl.name) orelse {
                reportMissing(options.diagnostic, dependent, lbl_str, lbl.package, lbl.name);
                return error.TargetNotFound;
            };

            try reachable.put(gpa, target.label, target);

            for (target.deps) |dep_str| {
                const dep_lbl = try Label.parseCanonical(dep_str);
                if (options.check_visibility) ws_config.checkDependency(target.package, dep_lbl.package) catch |err| {
                    reportVisibilityViolation(gpa, options.diagnostic, &ws_config, target.label, target.package, dep_str);
                    return err;
                };

                if (!expanded_targets.contains(dep_str)) {
                    try next_frontier.append(gpa, try gpa.dupe(u8, dep_str));
                    if (!dependents.contains(dep_str)) {
                        const key = try gpa.dupe(u8, dep_str);
                        errdefer gpa.free(key);
                        try dependents.put(gpa, key, target.label);
                    }
                }
            }
        }

        for (frontier.items) |s| gpa.free(s);
        frontier.deinit(gpa);
        frontier = next_frontier;
    }

    try detectCycles(gpa, &reachable, root_canon.items, options.diagnostic);

    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    var targets_out: std.ArrayList(Target) = .empty;
    var rit = reachable.valueIterator();
    while (rit.next()) |t| {
        try targets_out.append(a, try cloneTarget(a, t.*));
    }
    std.mem.sort(Target, targets_out.items, {}, struct {
        fn lessThan(_: void, x: Target, y: Target) bool {
            return std.mem.order(u8, x.label, y.label) == .lt;
        }
    }.lessThan);

    var parsed_pkgs: std.ArrayList([]const u8) = .empty;
    var pit = loader.slots.keyIterator();
    while (pit.next()) |k| {
        try parsed_pkgs.append(a, try a.dupe(u8, k.*));
    }
    std.mem.sort([]const u8, parsed_pkgs.items, {}, path_mod.lessThanStr);

    var roots_out: std.ArrayList([]const u8) = .empty;
    for (root_canon.items, 0..) |r, i| {
        if (i > 0 and std.mem.eql(u8, r, root_canon.items[i - 1])) continue;
        try roots_out.append(a, try a.dupe(u8, r));
    }
    const roots_slice = try roots_out.toOwnedSlice(a);
    const root_duped = roots_slice[0];
    const ws_duped = try a.dupe(u8, workspace_root);
    const targets_slice = try targets_out.toOwnedSlice(a);
    const parsed_pkgs_slice = try parsed_pkgs.toOwnedSlice(a);

    return .{
        .arena = arena,
        .root = root_duped,
        .roots = roots_slice,
        .workspace_root = ws_duped,
        .targets = targets_slice,
        .parsed_packages = parsed_pkgs_slice,
    };
}

fn reportVisibilityViolation(
    gpa: Allocator,
    diag: ?*diagnostic.Diagnostic,
    ws_config: *const WorkspaceConfig,
    from_label: []const u8,
    from_pkg: []const u8,
    dep_label: []const u8,
) void {
    const d = diag orelse return;
    var allowed: Io.Writer.Allocating = .init(gpa);
    defer allowed.deinit();
    var count: usize = 0;
    for (ws_config.visibility_rules) |rule| {
        if (!glob_match.match(rule.from, from_pkg)) continue;
        for (rule.to) |to_pattern| {
            allowed.writer.print("{s}\"{s}\"", .{ if (count == 0) "" else ", ", to_pattern }) catch return;
            count += 1;
        }
    }
    if (count == 0) {
        d.set("target {s} may not depend on {s}: no allow_deps rule in the WORKSPACE.kdl visibility block matches package \"{s}\"", .{ from_label, dep_label, from_pkg });
    } else {
        d.set("target {s} may not depend on {s}: the WORKSPACE.kdl visibility block lets package \"{s}\" depend only on its own targets and packages matching {s}", .{ from_label, dep_label, from_pkg, allowed.written() });
    }
}

const VisitColor = enum(u2) {
    visiting,
    visited,
};

fn reportMissing(diag: ?*diagnostic.Diagnostic, dependent: ?[]const u8, label: []const u8, package: []const u8, name: ?[]const u8) void {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = build_file_mod.buildFilePath(&path_buf, package);
    var prefix_buf: [512]u8 = undefined;
    const prefix = if (dependent) |d|
        std.fmt.bufPrint(&prefix_buf, "target {s} depends on {s}, but ", .{ d, label }) catch ""
    else
        std.fmt.bufPrint(&prefix_buf, "cannot load {s}: ", .{label}) catch "";
    if (name) |n| {
        diagnostic.report(diag, "{s}{s} declares no target \"{s}\"", .{ prefix, path, n });
    } else {
        diagnostic.report(diag, "{s}there is no {s}", .{ prefix, path });
    }
}

fn detectCycles(
    gpa: Allocator,
    reachable: *const std.StringHashMapUnmanaged(Target),
    start_labels: []const []const u8,
    diag: ?*diagnostic.Diagnostic,
) !void {
    var colors = std.StringHashMapUnmanaged(VisitColor).empty;
    defer colors.deinit(gpa);
    var path: std.ArrayList([]const u8) = .empty;
    defer path.deinit(gpa);

    for (start_labels) |start| dfsCycle(gpa, reachable, &colors, &path, start) catch |err| {
        if (err == error.DependencyCycle) if (diag) |d| reportCycle(d, path.items);
        return err;
    };
}

fn reportCycle(d: *diagnostic.Diagnostic, path: []const []const u8) void {
    const last = path[path.len - 1];
    var start: usize = 0;
    while (!std.mem.eql(u8, path[start], last)) start += 1;
    var out: Io.Writer.Allocating = .init(d.allocator);
    defer out.deinit();
    out.writer.writeAll("dependency cycle: ") catch return;
    for (path[start..], 0..) |label, i| out.writer.print("{s}{s}", .{ if (i == 0) "" else " -> ", label }) catch return;
    d.set("{s}", .{out.written()});
}

fn dfsCycle(
    gpa: Allocator,
    reachable: *const std.StringHashMapUnmanaged(Target),
    colors: *std.StringHashMapUnmanaged(VisitColor),
    path: *std.ArrayList([]const u8),
    label: []const u8,
) !void {
    if (colors.get(label)) |c| {
        switch (c) {
            .visiting => {
                try path.append(gpa, label);
                return error.DependencyCycle;
            },
            .visited => return,
        }
    }

    try colors.put(gpa, label, .visiting);
    try path.append(gpa, label);
    const target = reachable.get(label) orelse return error.TargetNotFound;
    for (target.deps) |dep| {
        try dfsCycle(gpa, reachable, colors, path, dep);
    }
    _ = path.pop();
    try colors.put(gpa, label, .visited);
}

fn cloneTarget(a: Allocator, src: Target) Allocator.Error!Target {
    const srcs_copy = try a.alloc([]const u8, src.srcs.len);
    for (src.srcs, 0..) |s, i| srcs_copy[i] = try a.dupe(u8, s);

    const globs_copy: []build_file_mod.SrcGlob = if (src.src_globs.len == 0) &.{} else try a.alloc(build_file_mod.SrcGlob, src.src_globs.len);
    for (globs_copy, src.src_globs) |*dst, g| dst.* = .{
        .patterns = try cloneStrings(a, g.patterns),
        .excludes = try cloneStrings(a, g.excludes),
    };

    const deps_copy = try a.alloc([]const u8, src.deps.len);
    for (src.deps, 0..) |d, i| deps_copy[i] = try a.dupe(u8, d);

    const attrs_copy = try a.alloc(AttrEntry, src.attrs.len);
    for (src.attrs, 0..) |entry, i| {
        attrs_copy[i] = .{
            .key = try a.dupe(u8, entry.key),
            .value = try cloneAttrValue(a, entry.value),
        };
    }

    const tags_copy = try a.alloc([]const u8, src.tags.len);
    for (src.tags, 0..) |t, i| tags_copy[i] = try a.dupe(u8, t);

    return .{
        .tags = tags_copy,
        .label = try a.dupe(u8, src.label),
        .package = try a.dupe(u8, src.package),
        .name = try a.dupe(u8, src.name),
        .rule = try a.dupe(u8, src.rule),
        .srcs = srcs_copy,
        .src_globs = globs_copy,
        .deps = deps_copy,
        .attrs = attrs_copy,
        .timeout = src.timeout,
        .flaky_attempts = src.flaky_attempts,
        .runs_on = src.runs_on,
    };
}

fn cloneStrings(a: Allocator, items: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try a.alloc([]const u8, items.len);
    for (out, items) |*o, s| o.* = try a.dupe(u8, s);
    return out;
}

fn cloneAttrValue(a: Allocator, val: AttrValue) Allocator.Error!AttrValue {
    return switch (val) {
        .string => |s| .{ .string = try a.dupe(u8, s) },
        .integer => |n| .{ .integer = n },
        .float => |f| .{ .float = f },
        .boolean => |b| .{ .boolean = b },
        .null => .null,
        .list => |items| blk: {
            const out = try a.alloc(AttrValue, items.len);
            for (items, 0..) |item, i| out[i] = try cloneAttrValue(a, item);
            break :blk .{ .list = out };
        },
    };
}

const FixtureRepo = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    gpa: Allocator,

    fn create(gpa: Allocator) !FixtureRepo {
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();

        try tmp.dir.writeFile(io, .{
            .sub_path = "WORKSPACE.kdl",
            .data =
            \\workspace "fixture-monorepo"
            \\visibility {
            \\    allow_deps from="libs/**" to="libs/**"
            \\    allow_deps from="apps/**" to="libs/**"
            \\    allow_deps from="infra/**" to="infra/**" "libs/**"
            \\    allow_deps from="stacks/**" to="infra/**" "apps/**" "libs/**"
            \\}
            \\
            ,
        });

        try tmp.dir.createDirPath(io, "libs/zig/kdl/src");
        try tmp.dir.writeFile(io, .{ .sub_path = "libs/zig/kdl/src/root.zig", .data = "" });
        try tmp.dir.writeFile(io, .{
            .sub_path = "libs/zig/kdl/BUILD.kdl",
            .data =
            \\zig_library "lib" {
            \\    srcs "src/root.zig"
            \\    edition "2026"
            \\}
            \\
            ,
        });

        try tmp.dir.createDirPath(io, "libs/zig/net/src");
        try tmp.dir.writeFile(io, .{ .sub_path = "libs/zig/net/src/b.zig", .data = "" });
        try tmp.dir.writeFile(io, .{ .sub_path = "libs/zig/net/src/a.zig", .data = "" });
        try tmp.dir.writeFile(io, .{
            .sub_path = "libs/zig/net/BUILD.kdl",
            .data =
            \\zig_library "net" {
            \\    srcs {
            \\        glob "src/**/*.zig"
            \\        select {
            \\            os="linux" "src/epoll.zig"
            \\            os="macos" "src/kqueue.zig"
            \\            default "src/fallback.zig"
            \\        }
            \\    }
            \\    deps "//libs/zig/kdl:lib"
            \\}
            \\
            ,
        });

        try tmp.dir.createDirPath(io, "apps/api/src");
        try tmp.dir.writeFile(io, .{ .sub_path = "apps/api/src/main.zig", .data = "" });
        try tmp.dir.writeFile(io, .{
            .sub_path = "apps/api/BUILD.kdl",
            .data =
            \\zig_binary "server" {
            \\    srcs "src/main.zig"
            \\    deps "//libs/zig/net:net" "//libs/zig/kdl:lib"
            \\    port 8080
            \\}
            \\
            ,
        });

        try tmp.dir.createDirPath(io, "infra/vpc");
        try tmp.dir.writeFile(io, .{
            .sub_path = "infra/vpc/BUILD.kdl",
            .data =
            \\pulumi_component "mod" {
            \\    srcs "index.ts"
            \\    deps "//libs/zig/kdl:lib"
            \\}
            \\
            ,
        });

        try tmp.dir.createDirPath(io, "stacks/prod");
        try tmp.dir.writeFile(io, .{
            .sub_path = "stacks/prod/BUILD.kdl",
            .data =
            \\pulumi_stack "infra" {
            \\    srcs "main.ts"
            \\    deps "//infra/vpc:mod" "//apps/api:server"
            \\}
            \\
            ,
        });

        try tmp.dir.createDirPath(io, "apps/unreached");
        try tmp.dir.writeFile(io, .{
            .sub_path = "apps/unreached/BUILD.kdl",
            .data = "this is {{{ completely invalid kdl \"unterminated",
        });

        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        return .{ .tmp = tmp, .root = root, .gpa = gpa };
    }

    fn deinit(self: *FixtureRepo) void {
        self.gpa.free(self.root);
        self.tmp.cleanup();
    }
};

test "integration: lazy parallel loader parses only reachable packages and emits deterministic JSON" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try FixtureRepo.create(gpa);
    defer fixture.deinit();

    var cfg = BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();

    var graph = try loadTargetGraph(io, gpa, fixture.root, "//stacks/prod:infra", &cfg);
    defer graph.deinit();

    try std.testing.expectEqualStrings("//stacks/prod:infra", graph.root);
    try std.testing.expectEqual(@as(usize, 5), graph.targets.len);
    try std.testing.expectEqual(@as(usize, 5), graph.parsed_packages.len);

    try std.testing.expectEqualStrings("//apps/api:server", graph.targets[0].label);
    try std.testing.expectEqualStrings("//infra/vpc:mod", graph.targets[1].label);
    try std.testing.expectEqualStrings("//libs/zig/kdl:lib", graph.targets[2].label);
    try std.testing.expectEqualStrings("//libs/zig/net:net", graph.targets[3].label);
    try std.testing.expectEqualStrings("//stacks/prod:infra", graph.targets[4].label);

    const net = graph.findTarget("//libs/zig/net:net").?;
    try std.testing.expectEqual(@as(usize, 3), net.srcs.len);
    try std.testing.expectEqualStrings("src/a.zig", net.srcs[0]);
    try std.testing.expectEqualStrings("src/b.zig", net.srcs[1]);
    try std.testing.expectEqualStrings("src/epoll.zig", net.srcs[2]);

    var out1: Io.Writer.Allocating = .init(gpa);
    defer out1.deinit();
    try graph.writeJson(&out1.writer, .{ .whitespace = .indent_2 });

    var graph2 = try loadTargetGraph(io, gpa, fixture.root, "//stacks/prod:infra", &cfg);
    defer graph2.deinit();
    var out2: Io.Writer.Allocating = .init(gpa);
    defer out2.deinit();
    try graph2.writeJson(&out2.writer, .{ .whitespace = .indent_2 });

    try std.testing.expectEqualStrings(out1.written(), out2.written());

    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, out1.written(), .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("//stacks/prod:infra", parsed.value.object.get("root").?.string);
    try std.testing.expectEqual(@as(usize, 5), parsed.value.object.get("targets").?.array.items.len);

    var small = try loadTargetGraph(io, gpa, fixture.root, "//libs/zig/kdl:lib", &cfg);
    defer small.deinit();
    try std.testing.expectEqual(@as(usize, 1), small.parsed_packages.len);
    try std.testing.expectEqualStrings("libs/zig/kdl", small.parsed_packages[0]);
}

test "subgraph of a loaded graph equals loading its roots" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try FixtureRepo.create(gpa);
    defer fixture.deinit();

    var cfg = BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();

    var full = try loadTargetGraph(io, gpa, fixture.root, "//stacks/prod:infra", &cfg);
    defer full.deinit();

    const cases = [_][]const []const u8{
        &.{"//libs/zig/net:net"},
        &.{ "//libs/zig/kdl:lib", "//apps/api:server", "//libs/zig/kdl:lib" },
        &.{"//stacks/prod:infra"},
    };
    for (cases) |roots| {
        var sub = try full.subgraph(gpa, roots);
        defer sub.deinit();
        var loaded = try loadTargetGraphRoots(io, gpa, fixture.root, roots, &cfg);
        defer loaded.deinit();

        var sub_json: Io.Writer.Allocating = .init(gpa);
        defer sub_json.deinit();
        try sub.writeJson(&sub_json.writer, .{ .whitespace = .indent_2 });
        var loaded_json: Io.Writer.Allocating = .init(gpa);
        defer loaded_json.deinit();
        try loaded.writeJson(&loaded_json.writer, .{ .whitespace = .indent_2 });
        try std.testing.expectEqualStrings(loaded_json.written(), sub_json.written());

        try std.testing.expectEqual(loaded.parsed_packages.len, sub.parsed_packages.len);
        for (loaded.parsed_packages, sub.parsed_packages) |want, got| try std.testing.expectEqualStrings(want, got);
    }

    try std.testing.expectError(error.TargetNotFound, full.subgraph(gpa, &.{"//nowhere:x"}));
}

test "visibility violation names the target, the dep and the patterns its package may depend on" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try FixtureRepo.create(gpa);
    defer fixture.deinit();

    try fixture.tmp.dir.createDirPath(io, "libs/zig/bad");
    try fixture.tmp.dir.writeFile(io, .{
        .sub_path = "libs/zig/bad/BUILD.kdl",
        .data =
        \\zig_library "bad" {
        \\    deps "//apps/api:server"
        \\}
        \\
        ,
    });

    var cfg = BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();

    var diag = diagnostic.Diagnostic.init(gpa);
    defer diag.deinit();
    try std.testing.expectError(
        error.VisibilityViolation,
        loadTargetGraphRootsWith(io, gpa, fixture.root, &.{"//libs/zig/bad:bad"}, &cfg, .{ .diagnostic = &diag }),
    );
    try std.testing.expectEqualStrings(
        "target //libs/zig/bad:bad may not depend on //apps/api:server: the WORKSPACE.kdl visibility block lets package \"libs/zig/bad\" depend only on its own targets and packages matching \"libs/**\"",
        diag.get().?,
    );
}

test "visibility violation from a package no allow_deps rule covers says so" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try FixtureRepo.create(gpa);
    defer fixture.deinit();

    try fixture.tmp.dir.createDirPath(io, "tools/gen");
    try fixture.tmp.dir.writeFile(io, .{
        .sub_path = "tools/gen/BUILD.kdl",
        .data =
        \\zig_library "gen" {
        \\    deps "//libs/zig/kdl:lib"
        \\}
        \\
        ,
    });

    var cfg = BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();

    var diag = diagnostic.Diagnostic.init(gpa);
    defer diag.deinit();
    try std.testing.expectError(
        error.VisibilityViolation,
        loadTargetGraphRootsWith(io, gpa, fixture.root, &.{"//tools/gen:gen"}, &cfg, .{ .diagnostic = &diag }),
    );
    try std.testing.expectEqualStrings(
        "target //tools/gen:gen may not depend on //libs/zig/kdl:lib: no allow_deps rule in the WORKSPACE.kdl visibility block matches package \"tools/gen\"",
        diag.get().?,
    );
}

test "cycle detection: direct and transitive cycles fail with error.DependencyCycle" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try FixtureRepo.create(gpa);
    defer fixture.deinit();

    try fixture.tmp.dir.createDirPath(io, "libs/zig/cyc_a");
    try fixture.tmp.dir.createDirPath(io, "libs/zig/cyc_b");
    try fixture.tmp.dir.writeFile(io, .{
        .sub_path = "libs/zig/cyc_a/BUILD.kdl",
        .data =
        \\zig_library "a" {
        \\    deps "//libs/zig/cyc_b:b"
        \\}
        \\
        ,
    });
    try fixture.tmp.dir.writeFile(io, .{
        .sub_path = "libs/zig/cyc_b/BUILD.kdl",
        .data =
        \\zig_library "b" {
        \\    deps "//libs/zig/cyc_a:a"
        \\}
        \\
        ,
    });

    var cfg = BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();

    try std.testing.expectError(
        error.DependencyCycle,
        loadTargetGraph(io, gpa, fixture.root, "//libs/zig/cyc_a:a", &cfg),
    );
}

test "cycle detection: self-dependency fails with error.DependencyCycle" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try FixtureRepo.create(gpa);
    defer fixture.deinit();

    try fixture.tmp.dir.createDirPath(io, "libs/zig/self_cyc");
    try fixture.tmp.dir.writeFile(io, .{
        .sub_path = "libs/zig/self_cyc/BUILD.kdl",
        .data =
        \\zig_library "loop" {
        \\    deps ":loop"
        \\}
        \\
        ,
    });

    var cfg = BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();

    try std.testing.expectError(
        error.DependencyCycle,
        loadTargetGraph(io, gpa, fixture.root, "//libs/zig/self_cyc:loop", &cfg),
    );
}

fn expectLoadError(fixture: *FixtureRepo, files: []const [2][]const u8, root: []const u8, want_err: anyerror, want_msg: []const u8) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for (files) |f| {
        if (Io.Dir.path.dirname(f[0])) |dir| try fixture.tmp.dir.createDirPath(io, dir);
        try fixture.tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
    }
    var cfg = BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    var diag = diagnostic.Diagnostic.init(gpa);
    defer diag.deinit();
    try std.testing.expectError(want_err, loadTargetGraphRootsWith(io, gpa, fixture.root, &.{root}, &cfg, .{ .diagnostic = &diag }));
    try std.testing.expectEqualStrings(want_msg, diag.get().?);
}

test "a dependency cycle is reported as the chain of labels that closes it" {
    var fixture = try FixtureRepo.create(std.testing.allocator);
    defer fixture.deinit();
    try expectLoadError(&fixture, &.{
        .{ "libs/zig/top/BUILD.kdl", "zig_library \"top\" {\n    deps \"//libs/zig/cyc_a:a\"\n}\n" },
        .{ "libs/zig/cyc_a/BUILD.kdl", "zig_library \"a\" {\n    deps \"//libs/zig/cyc_b:b\"\n}\n" },
        .{ "libs/zig/cyc_b/BUILD.kdl", "zig_library \"b\" {\n    deps \"//libs/zig/cyc_a:a\"\n}\n" },
    }, "//libs/zig/top:top", error.DependencyCycle, "dependency cycle: //libs/zig/cyc_a:a -> //libs/zig/cyc_b:b -> //libs/zig/cyc_a:a");
}

test "a dependency on a missing package or target names the dependent and the BUILD.kdl it looked in" {
    var fixture = try FixtureRepo.create(std.testing.allocator);
    defer fixture.deinit();
    try expectLoadError(&fixture, &.{
        .{ "libs/zig/needs/BUILD.kdl", "zig_library \"needs\" {\n    deps \"//libs/zig/gone:x\"\n}\n" },
    }, "//libs/zig/needs:needs", error.PackageNotFound, "target //libs/zig/needs:needs depends on //libs/zig/gone:x, but there is no libs/zig/gone/BUILD.kdl");
    try expectLoadError(&fixture, &.{
        .{ "libs/zig/needs2/BUILD.kdl", "zig_library \"needs2\" {\n    deps \"//libs/zig/kdl:nope\"\n}\n" },
    }, "//libs/zig/needs2:needs2", error.TargetNotFound, "target //libs/zig/needs2:needs2 depends on //libs/zig/kdl:nope, but libs/zig/kdl/BUILD.kdl declares no target \"nope\"");
    try expectLoadError(&fixture, &.{}, "//libs/zig/kdl:nope", error.TargetNotFound, "cannot load //libs/zig/kdl:nope: libs/zig/kdl/BUILD.kdl declares no target \"nope\"");
}

test "a malformed or invalid BUILD.kdl of a dependency is reported with its path, line and column" {
    var fixture = try FixtureRepo.create(std.testing.allocator);
    defer fixture.deinit();
    try expectLoadError(&fixture, &.{
        .{ "libs/zig/user/BUILD.kdl", "zig_library \"user\" {\n    deps \"//libs/zig/broken:b\"\n}\n" },
        .{ "libs/zig/broken/BUILD.kdl", "zig_library \"b\" {\n    srcs \"a.zig\" }}\n" },
    }, "//libs/zig/user:user", error.UnexpectedClosingBrace, "libs/zig/broken/BUILD.kdl:2:19: `}` closes no children block\n        srcs \"a.zig\" }}\n                      ^");
    try expectLoadError(&fixture, &.{
        .{ "libs/zig/slow/BUILD.kdl", "zig_library \"slow\" {\n    timeout \"forever\"\n}\n" },
    }, "//libs/zig/slow:slow", error.InvalidAttribute, "libs/zig/slow/BUILD.kdl:2:5: zig_library \"slow\": `timeout`: invalid attribute value\n        timeout \"forever\"\n        ^");
}

test "an undeclared tag names the target and the tag" {
    var fixture = try FixtureRepo.create(std.testing.allocator);
    defer fixture.deinit();
    try expectLoadError(&fixture, &.{
        .{ "libs/zig/tagged/BUILD.kdl", "zig_library \"tagged\" {\n    tags \"nightly\"\n}\n" },
    }, "//libs/zig/tagged:tagged", error.UndeclaredTag, "target //libs/zig/tagged:tagged has tag 'nightly' that WORKSPACE.kdl does not declare (add it to the `tags` block)");
}

test "writeJson shows runs_on only on a target that sets it" {
    const gpa = std.testing.allocator;
    const targets = [_]Target{
        .{ .label = "//p:native", .package = "p", .name = "native", .rule = "zig_test", .srcs = &.{}, .deps = &.{}, .attrs = &.{}, .runs_on = .target },
        .{ .label = "//p:plain", .package = "p", .name = "plain", .rule = "zig_test", .srcs = &.{}, .deps = &.{}, .attrs = &.{} },
    };
    const graph: ResolvedGraph = .{
        .arena = undefined,
        .root = "//p:native",
        .roots = &.{"//p:native"},
        .workspace_root = "/w",
        .targets = &targets,
        .parsed_packages = &.{"p"},
    };
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try graph.writeJson(&out.writer, .{});
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, out.written(), .{});
    defer parsed.deinit();
    const items = parsed.value.object.get("targets").?.array.items;
    try std.testing.expectEqualStrings("target", items[0].object.get("runs_on").?.string);
    try std.testing.expect(items[1].object.get("runs_on") == null);
}
