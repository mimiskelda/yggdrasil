const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const pattern_mod = @import("../loader/pattern.zig");
const tags_mod = @import("../loader/target_tags.zig");
const build_file = @import("../loader/build_file.zig");
const workspace_mod = @import("../loader/workspace.zig");
const glob_match = @import("../loader/glob_match.zig");
const path_mod = @import("../loader/path.zig");
const select_mod = @import("../loader/select.zig");
const graph_mod = @import("graph.zig");
const affected_mod = @import("affected.zig");
const diagnostic = @import("../diagnostic/diagnostic.zig");
const failure_report = @import("failure_report.zig");
const rule_decl = @import("../loader/rule_decl.zig");
const rule_decls = @import("rule_decls.zig");
const wat_fixture = @import("../rule_host/wat_fixture.zig");
const rules_source = @import("rules_source.zig");
const rule_file = @import("../loader/rule_file.zig");
const plugin = @import("plugin.zig");
const affected_plugin = @import("affected_plugin.zig");
const git_blobs = @import("git_blobs.zig");
const wasm_host = @import("../rule_host/wasm_host.zig");
const rule_cache = @import("../rule_host/rule_cache.zig");
const LocalCas = @import("../cas/local_cas.zig").LocalCas;
const toolchains_mod = @import("toolchains.zig");
const externals = @import("externals.zig");
const ir = @import("../ir/ir.zig");

pub const Diagnostic = diagnostic.Diagnostic;
pub const StoreAnalyzer = plugin.StoreAnalyzer;
pub const StoreDef = ir.StoreDef;

pub const AffectedRequest = struct {
    base_ref: ?[]const u8 = null,
    plugins: AffectedPlugins = .{},
};

pub const AffectedPlugins = struct {
    store_root: ?[]const u8 = null,
    module_builder: ?plugin.ModuleBuilder = null,
    store_analyzer: ?plugin.StoreAnalyzer = null,
};

pub const Request = struct {
    patterns: []const []const u8 = &.{},
    excludes: []const []const u8 = &.{},
    tag_filters: []const []const u8 = &.{},
    kinds: []const []const u8 = &.{},
    providers: []const []const u8 = &.{},
    only: ?rule_decl.Behaviour = null,
    wildcard_providers: []const []const u8 = &.{},
    affected: ?AffectedRequest = null,
    allow_empty: bool = false,
    check_visibility: bool = true,
    rules: ?*rules_source.Resolver = null,
    index: ?*PackageIndex = null,
};

pub const AffectedInfo = struct {
    base_ref: []const u8,
    merge_base: []const u8,
    changed_files: []const affected_mod.ChangedFile,
    global_input: ?[]const u8,
    plugin_inputs: []const PluginInput = &.{},
    workspace_targets: []const []const u8 = &.{},
};

pub const PluginInput = struct {
    plugin: []const u8,
    files: []const []const u8,
    packages: []const []const u8 = &.{},
    named_targets: []const []const u8 = &.{},
    targets: []const []const u8 = &.{},
    fallback: ?[]const u8 = null,
    rounds: u32 = 0,
    store_files: usize = 0,
    store_bytes: usize = 0,
};

pub const Stats = struct {
    packages_indexed: usize = 0,
    universe_targets: usize = 0,
    packages_loaded: usize = 0,
    rule_declarations_read: usize = 0,
    other_behaviour: usize = 0,
};

pub const Selection = struct {
    arena: std.heap.ArenaAllocator,
    labels: []const []const u8,
    graph: ?graph_mod.ResolvedGraph = null,
    affected: ?AffectedInfo = null,
    stats: Stats = .{},

    pub fn deinit(self: *Selection) void {
        if (self.graph) |*g| g.deinit();
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const IndexStats = struct {
    walks: usize = 0,
    packages_parsed: usize = 0,
    graph_loads: usize = 0,
};

pub const PackageIndex = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    workspace_root: []const u8,
    ws_config: ?workspace_mod.WorkspaceConfig = null,
    scope: []const []const u8,
    walk_excludes: []const pattern_mod.Pattern = &.{},
    pending: std.ArrayList(pattern_mod.Pattern) = .empty,
    walked: std.ArrayList(pattern_mod.Pattern) = .empty,
    scope_parsed: bool = false,
    packages: std.StringArrayHashMapUnmanaged(void) = .empty,
    indexed: std.StringHashMapUnmanaged(IndexedPackage) = .empty,
    graph: ?graph_mod.ResolvedGraph = null,
    graph_roots: []const []const u8 = &.{},
    graph_visibility: bool = false,
    git: std.ArrayList(GitPrefetch) = .empty,
    stats: IndexStats = .{},

    const GitPrefetch = struct {
        io: Io,
        base_ref: ?[]const u8,
        future: ?Io.Future(GitChanges),
    };

    pub fn init(gpa: Allocator, workspace_root: []const u8, scope: []const []const u8) PackageIndex {
        return .{ .gpa = gpa, .arena = .init(gpa), .workspace_root = workspace_root, .scope = scope };
    }

    pub fn deinit(self: *PackageIndex) void {
        for (self.git.items) |*g| if (g.future) |*f| {
            var c = f.cancel(g.io);
            c.deinit();
        };
        if (self.graph) |*g| g.deinit();
        if (self.ws_config) |*c| c.deinit();
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn prefetchAffected(self: *PackageIndex, io: Io, base_ref: ?[]const u8, env: *const std.process.Environ.Map) !void {
        const a = self.arena.allocator();
        const ref = if (base_ref) |r| try a.dupe(u8, r) else null;
        try self.git.ensureUnusedCapacity(a, 1);
        self.git.appendAssumeCapacity(.{ .io = io, .base_ref = ref, .future = io.async(collectGitChanges, .{ io, self.gpa, self.workspace_root, ref, baseRefEnv(env) }) });
    }

    fn takeGit(self: *PackageIndex, base_ref: ?[]const u8) ?Io.Future(GitChanges) {
        for (self.git.items) |*g| {
            const same = if (g.base_ref) |x| (if (base_ref) |y| std.mem.eql(u8, x, y) else false) else base_ref == null;
            if (!same) continue;
            const f = g.future orelse continue;
            g.future = null;
            return f;
        }
        return null;
    }

    pub fn takeGraph(self: *PackageIndex) ?graph_mod.ResolvedGraph {
        const g = self.graph;
        self.graph = null;
        return g;
    }

    fn workspace(self: *PackageIndex, io: Io, diag: ?*Diagnostic) !*const workspace_mod.WorkspaceConfig {
        if (self.ws_config == null) {
            const a = self.arena.allocator();
            const ws_source = try readWorkspaceFile(io, a, self.workspace_root, path_mod.workspace_filename, path_mod.max_kdl_bytes);
            self.ws_config = try workspace_mod.parseReporting(self.gpa, ws_source, diag);
        }
        return &self.ws_config.?;
    }

    fn parseScope(self: *PackageIndex, cwd_pkg: []const u8) !void {
        if (self.scope_parsed) return;
        self.scope_parsed = true;
        const a = self.arena.allocator();
        for (self.scope) |raw| {
            const p = pattern_mod.parse(a, raw, cwd_pkg) catch |err| switch (err) {
                error.InvalidPattern => continue,
                else => |e| return e,
            };
            if (p.exclude or try p.literalPackage(a) != null) continue;
            try self.pending.append(a, p);
        }
    }

    fn covered(self: *const PackageIndex, p: pattern_mod.Pattern) bool {
        for (self.walked.items) |w| if (walkCovers(w, p)) return true;
        return false;
    }

    fn ensureWalked(self: *PackageIndex, io: Io, root_dir: Io.Dir, cwd_pkg: []const u8, wildcard: []const pattern_mod.Pattern) !void {
        try self.parseScope(cwd_pkg);
        const a = self.arena.allocator();
        var todo: std.ArrayList(pattern_mod.Pattern) = .empty;
        for (wildcard) |p| {
            if (self.covered(p)) continue;
            var widest = p;
            var widest_at: ?usize = null;
            for (self.pending.items, 0..) |s, i| if (walkCovers(s, widest)) {
                widest = s;
                widest_at = i;
            };
            if (widest_at) |i| _ = self.pending.swapRemove(i);
            try todo.append(a, widest);
        }
        if (todo.items.len == 0) return;
        const counts = try a.alloc(usize, todo.items.len);
        @memset(counts, 0);
        try walk(io, self.gpa, a, root_dir, todo.items, self.walk_excludes, &self.packages, counts);
        self.stats.walks += 1;
        try self.walked.appendSlice(a, todo.items);
    }

    fn universe(
        self: *PackageIndex,
        io: Io,
        a: Allocator,
        cwd_pkg: []const u8,
        includes: []const pattern_mod.Pattern,
        excludes: []const pattern_mod.Pattern,
        allow_empty: bool,
        diag: ?*Diagnostic,
    ) !std.ArrayList([]const u8) {
        var found = std.StringArrayHashMapUnmanaged(void).empty;
        var wildcard: std.ArrayList(pattern_mod.Pattern) = .empty;

        var root_dir = try Io.Dir.openDirAbsolute(io, self.workspace_root, .{});
        defer root_dir.close(io);

        for (includes) |p| {
            if (try p.literalPackage(a)) |pkg| {
                if (!try hasBuildFile(io, a, root_dir, pkg)) {
                    diagnostic.report(diag, "no BUILD.kdl for package '{s}' (pattern {s})", .{ pkg, p.raw });
                    return error.PackageNotFound;
                }
                try found.put(a, pkg, {});
            } else {
                try wildcard.append(a, p);
            }
        }

        if (wildcard.items.len > 0) {
            try self.ensureWalked(io, root_dir, cwd_pkg, wildcard.items);
            const matched_counts = try a.alloc(usize, wildcard.items.len);
            @memset(matched_counts, 0);
            for (self.packages.keys()) |pkg| {
                if (underExcludedSubtree(excludes, pkg)) continue;
                for (wildcard.items, 0..) |p, i| {
                    if (p.matchesPackage(pkg)) {
                        matched_counts[i] += 1;
                        try found.put(a, pkg, {});
                    }
                }
            }
            if (!allow_empty) {
                for (wildcard.items, matched_counts) |p, n| {
                    if (n == 0) {
                        diagnostic.report(diag, "pattern {s} matched no packages", .{p.raw});
                        return error.PatternMatchedNothing;
                    }
                }
            }
        }

        var out: std.ArrayList([]const u8) = .empty;
        try out.appendSlice(a, found.keys());
        return out;
    }

    fn ensureIndexed(self: *PackageIndex, io: Io, vocab: *const tags_mod.Vocabulary, pkgs: []const []const u8) !void {
        const a = self.arena.allocator();
        var missing: std.ArrayList([]const u8) = .empty;
        defer missing.deinit(self.gpa);
        for (pkgs) |pkg| if (!self.indexed.contains(pkg)) try missing.append(self.gpa, pkg);
        if (missing.items.len == 0) return;
        const slots = try self.gpa.alloc(IndexSlot, missing.items.len);
        defer self.gpa.free(slots);
        for (slots, missing.items) |*slot, pkg| slot.* = .{ .arena = .init(self.gpa), .pkg = pkg };
        defer for (slots) |*slot| slot.arena.deinit();
        {
            var group: Io.Group = .init;
            defer group.cancel(io);
            for (slots) |*slot| group.async(io, indexWorker, .{ io, self.workspace_root, vocab, slot });
            try group.await(io);
        }
        try self.indexed.ensureUnusedCapacity(a, @intCast(slots.len));
        for (slots) |*slot| self.indexed.putAssumeCapacity(try a.dupe(u8, slot.pkg), try compactSlot(a, slot));
        self.stats.packages_parsed += slots.len;
    }

    fn cachedGraph(self: *const PackageIndex, roots: []const []const u8, check_visibility: bool) ?*const graph_mod.ResolvedGraph {
        const g = if (self.graph) |*g| g else return null;
        if (self.graph_visibility != check_visibility or self.graph_roots.len != roots.len) return null;
        for (self.graph_roots, roots) |x, y| if (!std.mem.eql(u8, x, y)) return null;
        return g;
    }

    fn adoptGraph(self: *PackageIndex, g: graph_mod.ResolvedGraph, roots: []const []const u8, check_visibility: bool) !bool {
        if (self.graph != null) return false;
        const a = self.arena.allocator();
        const owned = try a.alloc([]const u8, roots.len);
        for (owned, roots) |*o, r| o.* = try a.dupe(u8, r);
        self.graph = g;
        self.graph_roots = owned;
        self.graph_visibility = check_visibility;
        return true;
    }
};

const IndexedPackage = struct {
    targets: []const build_file.IndexEntry = &.{},
    tags: []const []const []const u8 = &.{},
    err: ?anyerror = null,
    bad_label: []const u8 = "",
    bad_tag: ?[]const u8 = null,
    message: ?[]const u8 = null,
};

fn compactSlot(a: Allocator, slot: *const IndexSlot) Allocator.Error!IndexedPackage {
    const targets = try a.alloc(build_file.IndexEntry, slot.targets.len);
    for (targets, slot.targets) |*t, e| t.* = .{ .name = try a.dupe(u8, e.name), .label = try a.dupe(u8, e.label), .rule = try a.dupe(u8, e.rule), .tags = &.{} };
    const tags = try a.alloc([]const []const u8, slot.tags.len);
    for (tags, slot.tags) |*t, src| t.* = if (src.len == 0) &.{} else try dupeStrings(a, src);
    return .{
        .targets = targets,
        .tags = tags,
        .err = slot.err,
        .bad_label = try a.dupe(u8, slot.bad_label),
        .bad_tag = if (slot.bad_tag) |t| try a.dupe(u8, t) else null,
        .message = if (slot.message) |m| try a.dupe(u8, m) else null,
    };
}

fn walkCovers(walked: pattern_mod.Pattern, p: pattern_mod.Pattern) bool {
    if (walked.segments.len > p.segments.len) return false;
    if (!walked.recursive and (p.recursive or walked.segments.len != p.segments.len)) return false;
    for (walked.segments, p.segments[0..walked.segments.len]) |w, s| if (!std.mem.eql(u8, w, s)) return false;
    return true;
}

fn underExcludedSubtree(excludes: []const pattern_mod.Pattern, pkg: []const u8) bool {
    if (excludes.len == 0) return false;
    if (subtreeExcluded(excludes, "")) return true;
    var i: usize = 0;
    while (i < pkg.len) : (i += 1) {
        if (pkg[i] == '/' and subtreeExcluded(excludes, pkg[0..i])) return true;
    }
    return pkg.len > 0 and subtreeExcluded(excludes, pkg);
}

pub fn requireRules(io: Io, rules: *rules_source.Resolver, ws_config: *const workspace_mod.WorkspaceConfig, diag: ?*Diagnostic) !rules_source.Root {
    return try rules.root(io, ws_config, diag) orelse {
        diagnostic.report(diag, "selecting targets by provider (--provides, provides(), sindri test) reads the rules' declarations, but WORKSPACE.kdl names no rules source (rules_dir or a rules block)", .{});
        return error.MissingRulesDir;
    };
}

fn anyWildcard(patterns: []const pattern_mod.Pattern) bool {
    for (patterns) |p| if (!p.explicit) return true;
    return false;
}

fn admittedBehaviours(providers: []const []const u8, extra: []const []const u8) std.EnumSet(rule_decl.Behaviour) {
    var set: std.EnumSet(rule_decl.Behaviour) = .empty;
    for ([_][]const []const u8{ providers, extra }) |names| for (names) |n| {
        if (rule_decl.Behaviour.fromProvider(n)) |b| set.insert(b);
    };
    return set;
}

fn cwdPackage(a: Allocator, ws_root: []const u8, cwd_abs: []const u8) ![]const u8 {
    return (try pattern_mod.cwdPackage(a, ws_root, cwd_abs)) orelse "";
}

pub fn select(
    io: Io,
    gpa: Allocator,
    workspace_root: []const u8,
    cwd_abs: []const u8,
    config: *const select_mod.BuildConfig,
    env: *const std.process.Environ.Map,
    req: Request,
    diag: ?*Diagnostic,
) !Selection {
    var arena = std.heap.ArenaAllocator.init(gpa);
    var arena_owned_by_result = false;
    errdefer if (!arena_owned_by_result) arena.deinit();
    const a = arena.allocator();

    var own_index: PackageIndex = .init(gpa, workspace_root, &.{});
    defer own_index.deinit();
    const index = req.index orelse &own_index;
    const ws_config = try index.workspace(io, diag);
    var own_rules = rules_source.Resolver.init(gpa, workspace_root, null, null);
    defer own_rules.deinit();
    const rules = req.rules orelse &own_rules;

    var git_future: ?Io.Future(GitChanges) = if (req.affected) |aff|
        (if (req.index) |ix| ix.takeGit(aff.base_ref) else null) orelse io.async(collectGitChanges, .{ io, gpa, workspace_root, aff.base_ref, baseRefEnv(env) })
    else
        null;
    var git_taken = false;
    defer if (git_future) |*f| {
        if (!git_taken) {
            var c = f.cancel(io);
            c.deinit();
        }
    };

    const cwd_pkg = try cwdPackage(a, workspace_root, cwd_abs);
    var includes: std.ArrayList(pattern_mod.Pattern) = .empty;
    var excludes: std.ArrayList(pattern_mod.Pattern) = .empty;
    for (req.patterns) |raw| {
        const p = pattern_mod.parse(a, raw, cwd_pkg) catch |err| {
            diagnostic.report(diag, "invalid target pattern '{s}'", .{raw});
            return err;
        };
        if (p.exclude) try excludes.append(a, p) else try includes.append(a, p);
    }
    for (req.excludes) |raw| {
        var p = pattern_mod.parse(a, raw, cwd_pkg) catch |err| {
            diagnostic.report(diag, "invalid --exclude pattern '{s}'", .{raw});
            return err;
        };
        p.exclude = true;
        try excludes.append(a, p);
    }
    if (includes.items.len == 0) {
        try includes.append(a, try pattern_mod.parse(a, "//...", ""));
    }
    if (req.index == null) own_index.walk_excludes = excludes.items;

    var clauses: std.ArrayList(tags_mod.Clause) = .empty;
    for (req.tag_filters) |raw| {
        tags_mod.parseFilterInto(a, &clauses, raw) catch |err| {
            diagnostic.report(diag, "invalid --tags filter '{s}'", .{raw});
            return err;
        };
    }
    const filter: tags_mod.Filter = .{ .clauses = clauses.items };
    tags_mod.validateFilter(filter, &ws_config.tags) catch |err| {
        const term = tags_mod.firstUndeclaredTerm(filter, &ws_config.tags).?;
        diagnostic.report(diag, "--tags term '{s}{s}{s}' is not declared in the WORKSPACE.kdl `tags` block", .{ term.key, if (term.value != null) "=" else "", term.value orelse "" });
        return err;
    };

    const universe_pkgs = try index.universe(io, a, cwd_pkg, includes.items, excludes.items, req.allow_empty, diag);
    std.mem.sort([]const u8, universe_pkgs.items, {}, path_mod.lessThanStr);

    var stats: Stats = .{ .packages_indexed = universe_pkgs.items.len };
    var decls: ?rule_decls.Cache = null;
    defer if (decls) |*d| d.deinit();
    if (req.providers.len > 0 or req.only != null) {
        decls = try rule_decls.Cache.openRoot(io, gpa, workspace_root, try requireRules(io, rules, ws_config, diag), diag);
    } else if (anyWildcard(includes.items) or anyWildcard(excludes.items)) {
        if (try rules.root(io, ws_config, diag)) |root| decls = try rule_decls.Cache.openRoot(io, gpa, workspace_root, root, diag);
    }
    const wildcard_behaviours = admittedBehaviours(req.providers, req.wildcard_providers);
    var candidates: std.ArrayList([]const u8) = .empty;
    var explicit_found = std.StringHashMapUnmanaged(void).empty;

    index_block: {
        try index.ensureIndexed(io, &ws_config.tags, universe_pkgs.items);
        for (universe_pkgs.items) |pkg_path| {
            const slot = index.indexed.get(pkg_path).?;
            if (slot.err) |err| {
                if (slot.bad_tag) |bad| {
                    diagnostic.report(diag, "target {s} has tag '{s}' that WORKSPACE.kdl does not declare (add it to the `tags` block)", .{ slot.bad_label, bad });
                } else if (slot.message) |m| {
                    diagnostic.report(diag, "{s}", .{m});
                } else {
                    diagnostic.report(diag, "failed to read {s}/BUILD.kdl ({s})", .{ if (pkg_path.len == 0) "." else pkg_path, @errorName(err) });
                }
                return err;
            }
            for (slot.targets, slot.tags) |entry, resolved_tags| {
                stats.universe_targets += 1;
                var named_only = false;
                if (decls) |*d| {
                    if (try d.behaviourOrNull(io, entry.rule)) |b| named_only = b.namedOnly() and !wildcard_behaviours.contains(b) and
                        !(req.kinds.len > 0 and matchesAnyKind(req.kinds, entry.rule));
                }

                var included = false;
                for (includes.items) |p| {
                    if (p.matchesTarget(pkg_path, entry.name, named_only)) {
                        included = true;
                        if (p.explicit) try explicit_found.put(a, p.raw, {});
                    }
                }
                if (!included) continue;
                var excluded = false;
                for (excludes.items) |p| {
                    if (p.matchesTarget(pkg_path, entry.name, named_only)) {
                        excluded = true;
                        break;
                    }
                }
                if (excluded) continue;
                if (req.kinds.len > 0 and !matchesAnyKind(req.kinds, entry.rule)) continue;
                if (!filter.matches(resolved_tags)) continue;
                if (req.providers.len > 0 or req.only != null) {
                    const declared = try decls.?.get(io, entry.rule, entry.label, diag);
                    if (req.providers.len > 0 and !rule_decl.declaresAny(declared, req.providers)) continue;
                    if (req.only) |b| if (!rule_decl.declares(declared, b.provider())) {
                        stats.other_behaviour += 1;
                        continue;
                    };
                }
                try candidates.append(a, try a.dupe(u8, entry.label));
            }
        }
        break :index_block;
    }
    if (decls) |d| stats.rule_declarations_read = d.reads;

    for (includes.items) |p| {
        if (p.explicit and !explicit_found.contains(p.raw)) {
            diagnostic.report(diag, "target {s} not found", .{p.raw});
            return error.TargetNotFound;
        }
    }

    std.mem.sort([]const u8, candidates.items, {}, path_mod.lessThanStr);
    const none_of_kind = req.only != null and candidates.items.len == 0 and stats.other_behaviour > 0;

    var result: Selection = .{
        .arena = arena,
        .labels = candidates.items,
        .stats = stats,
    };
    arena_owned_by_result = true;

    if (git_future) |*f| {
        git_taken = true;
        var changes = f.await(io);
        defer changes.deinit();
        if (changes.err) |err| {
            diagnostic.report(diag, "{s}", .{changes.message});
            result.deinit();
            return err;
        }
        narrowToAffected(io, gpa, &result, workspace_root, config, ws_config, rules, &changes, &decls, req.check_visibility, req.affected.?.plugins, req.index, diag) catch |err| {
            result.deinit();
            return err;
        };
        if (decls) |d| result.stats.rule_declarations_read = d.reads;
    }

    if (result.labels.len == 0 and !req.allow_empty) {
        result.deinit();
        if (none_of_kind) {
            const b = req.only.?;
            const noun = if (b == .@"test") "test" else "check";
            diagnostic.report(diag, "none of the {d} selected targets is a {s} (a {s}'s rule declares {s}; pass --allow-empty to accept no {s}s)", .{ stats.other_behaviour, noun, noun, b.provider(), noun });
            return if (b == .@"test") error.NoTestTargets else error.NoCheckTargets;
        }
        diagnostic.report(diag, "no targets matched the selection (pass --allow-empty to accept an empty selection)", .{});
        return error.NoTargetsMatched;
    }
    return result;
}

const zig_library_inputs = [_][]const u8{ "src/**/*.zig", "src/*/*" };

const rules_global_inputs = [_][]const u8{
    "*.zig",
    rule_file.zig_library_dir,
    rule_file.zig_library_dir ++ "/" ++ zig_library_inputs[0],
    rule_file.zig_library_dir ++ "/" ++ zig_library_inputs[1],
    "scripts/**",
};

fn zigLibraryInputs(io: Io, a: Allocator, workspace_root: []const u8, rules_dir: []const u8) !?[zig_library_inputs.len][]const u8 {
    const link = try Io.Dir.path.resolve(a, &.{ workspace_root, rules_dir, rule_file.zig_library_dir });
    const real = Io.Dir.cwd().realPathFileAlloc(io, link, a) catch return null;
    const real_ws = Io.Dir.cwd().realPathFileAlloc(io, workspace_root, a) catch return null;
    if (real.len <= real_ws.len + 1 or !std.mem.startsWith(u8, real, real_ws) or real[real_ws.len] != '/') return null;
    var out: [zig_library_inputs.len][]const u8 = undefined;
    for (&out, zig_library_inputs) |*o, p| o.* = try std.fmt.allocPrint(a, "{s}/{s}", .{ real[real_ws.len + 1 ..], p });
    return out;
}

fn rulesGlobalInputs(a: Allocator, rules_dir: []const u8) ![rules_global_inputs.len][]const u8 {
    const dir = std.mem.trimEnd(u8, rules_dir, "/");
    if (dir.len == 0 or std.mem.eql(u8, dir, ".")) return rules_global_inputs;
    var out: [rules_global_inputs.len][]const u8 = undefined;
    for (&out, rules_global_inputs) |*o, p| o.* = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, p });
    return out;
}

fn narrowToAffected(
    io: Io,
    gpa: Allocator,
    sel: *Selection,
    workspace_root: []const u8,
    config: *const select_mod.BuildConfig,
    ws_config: *const workspace_mod.WorkspaceConfig,
    rules: *rules_source.Resolver,
    git_changes: *const GitChanges,
    decls: *?rule_decls.Cache,
    check_visibility: bool,
    plugins: AffectedPlugins,
    shared: ?*PackageIndex,
    diag: ?*Diagnostic,
) !void {
    const a = sel.arena.allocator();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const s = scratch.allocator();

    const base_ref = try a.dupe(u8, git_changes.base_ref);
    const merge_base = try a.dupe(u8, git_changes.merge_base);
    var base = git_blobs.BlobReader.init(io, workspace_root, merge_base);
    defer base.deinit();
    const changed = try a.alloc(affected_mod.ChangedFile, git_changes.changed.len);
    for (changed, git_changes.changed) |*dst, src| dst.* = .{ .path = try a.dupe(u8, src.path), .kind = src.kind };

    var globals: std.ArrayList([]const u8) = .empty;
    try globals.append(s, "mise.toml");
    const untracked_rules = rules.untracked(ws_config);
    if (!untracked_rules) if (ws_config.rules_dir) |rd| {
        try globals.appendSlice(s, &try rulesGlobalInputs(s, rd));
        if (try zigLibraryInputs(io, s, workspace_root, rd)) |library| try globals.appendSlice(s, &library);
    };
    try globals.appendSlice(s, ws_config.global_inputs);

    var global_input: ?[]const u8 = if (untracked_rules)
        (if (rules.override) |o| o.origin else "rules_dir outside the workspace")
    else
        affected_mod.firstGlobalInput(changed, globals.items);
    var overlay_rules: std.ArrayList([]const u8) = .empty;
    if (global_input == null) if (ws_config.rules_overlay) |spec| {
        for (changed) |cf| switch (overlayChange(spec.dir, cf.path)) {
            .none => {},
            .rule => |name| try overlay_rules.append(s, name),
            .global => if (global_input == null) {
                global_input = cf.path;
            },
        };
    };
    if (global_input == null) {
        for (changed) |cf| {
            if (!std.mem.eql(u8, cf.path, path_mod.workspace_filename)) continue;
            const old = try readBase(&base, s, path_mod.workspace_filename, diag);
            const new = if (cf.kind == .deleted) "" else try readWorkspaceFile(io, s, workspace_root, path_mod.workspace_filename, path_mod.max_kdl_bytes);
            if (try affected_mod.workspaceChangedIgnoringTags(s, old, new)) global_input = cf.path;
        }
    }

    var claimed: []const []const affected_mod.ChangedFile = &.{};
    if (global_input == null and ws_config.affected_plugins.len > 0) {
        const claim_lists = try s.alloc([]const []const u8, ws_config.affected_plugins.len);
        for (claim_lists, ws_config.affected_plugins) |*c, spec| c.* = spec.claims;
        claimed = try affected_plugin.assign(s, claim_lists, changed);
    }

    var plugin_inputs: std.ArrayList(PluginInput) = .empty;
    var workspace_targets: std.ArrayList([]const u8) = .empty;
    if (global_input == null and sel.labels.len > 0) {
        const roots = sel.labels;
        var loaded: ?graph_mod.ResolvedGraph = null;
        errdefer if (loaded) |*l| l.deinit();
        const g: *const graph_mod.ResolvedGraph = if (if (shared) |ix| ix.cachedGraph(roots, check_visibility) else null) |cached| cached else blk: {
            loaded = graph_mod.loadTargetGraphRootsWith(io, gpa, workspace_root, roots, config, .{ .diagnostic = diag, .check_visibility = check_visibility }) catch |err| {
                if (err == error.VisibilityViolation) return err;
                diagnostic.report(diag, "failed to load the dependency graph of the selected targets ({s})", .{@errorName(err)});
                return err;
            };
            if (shared) |ix| ix.stats.graph_loads += 1;
            break :blk &loaded.?;
        };
        sel.stats.packages_loaded = g.parsed_packages.len;

        var loaded_pkgs = std.StringHashMapUnmanaged(void).empty;
        for (g.parsed_packages) |p| try loaded_pkgs.put(s, p, {});

        if (decls.* == null) if (try rules.root(io, ws_config, diag)) |root| {
            decls.* = try rule_decls.Cache.openRoot(io, gpa, workspace_root, root, diag);
        };
        var index_targets = try s.alloc(affected_mod.IndexTarget, g.targets.len);
        var direct: std.ArrayList([]const u8) = .empty;
        for (g.targets, 0..) |t, i| {
            for (overlay_rules.items) |r| if (std.mem.eql(u8, r, t.rule)) {
                try direct.append(s, t.label);
                break;
            };
            var all_packages = false;
            var defines_store = false;
            if (decls.*) |*d| {
                all_packages = try d.declaresMarker(io, t.rule, .all_packages);
                defines_store = try d.declaresMarker(io, t.rule, .store);
                if (try d.declaresMarker(io, t.rule, .workspace)) try workspace_targets.append(a, t.label);
            }
            index_targets[i] = .{
                .label = t.label,
                .package = t.package,
                .srcs = t.srcs,
                .src_globs = t.src_globs,
                .deps = t.deps,
                .all_packages = all_packages,
                .rule = t.rule,
                .defines_store = defines_store,
            };
        }

        var narrowed: std.StringHashMapUnmanaged(void) = .empty;
        var runtime: ?*PluginRuntime = null;
        defer if (runtime) |r| r.deinit(io);
        for (ws_config.affected_plugins, 0..) |spec, pi| {
            const listed = if (pi < claimed.len) claimed[pi] else &.{};
            if (listed.len == 0) continue;
            const files = try s.dupe(affected_mod.ChangedFile, listed);
            for (files) |*cf| if (cf.kind == .deleted) {
                cf.owner_package = try ownerPackage(io, s, workspace_root, cf.path);
            };
            const paths = try a.alloc([]const u8, files.len);
            for (paths, files) |*p, cf| p.* = try a.dupe(u8, cf.path);
            var input: PluginInput = .{ .plugin = try a.dupe(u8, spec.name), .files = paths };
            const ctx: PluginCall = .{ .io = io, .gpa = gpa, .s = s, .workspace_root = workspace_root, .base = &base, .head_paths = git_changes.head_paths, .plugins = plugins, .runtime = &runtime, .input = &input };
            switch (try runAffectedPlugin(ctx, spec, files, changed, index_targets)) {
                .fallback => |why| input.fallback = try a.dupe(u8, why),
                .narrowed => |n| {
                    input.packages = try dupeStrings(a, n.packages);
                    input.named_targets = try dupeStrings(a, n.targets);
                    input.targets = try dupeStrings(a, try affected_mod.pluginAffected(s, index_targets, files, n.packages, n.targets));
                    try direct.appendSlice(s, input.targets);
                    for (paths) |p| try narrowed.put(s, p, {});
                },
            }
            try plugin_inputs.append(a, input);
        }

        var owned: std.ArrayList(affected_mod.ChangedFile) = .empty;
        var build_changes: std.ArrayList(affected_mod.BuildFileChange) = .empty;
        for (changed) |cf| {
            var c = cf;
            if (path_mod.isBuildFile(cf.path)) {
                try owned.append(s, c);
                const pkg = buildFilePackage(cf.path);
                if (!loaded_pkgs.contains(pkg)) continue;
                const old = try readBase(&base, s, cf.path, diag);
                const new = try readBuildFile(io, s, workspace_root, pkg);
                try build_changes.append(s, .{ .package = pkg, .diff = try affected_mod.diffBuildFile(s, old, new) });
                continue;
            }
            if (narrowed.contains(cf.path)) continue;
            if (cf.kind == .deleted) c.owner_package = try ownerPackage(io, s, workspace_root, cf.path);
            try owned.append(s, c);
        }

        std.mem.sort([]const u8, workspace_targets.items, {}, path_mod.lessThanStr);
        try direct.appendSlice(s, workspace_targets.items);
        try direct.appendSlice(s, try affected_mod.directlyAffected(s, index_targets, owned.items, build_changes.items));
        sel.labels = try a.dupe([]const u8, try affected_mod.affectedAmong(s, index_targets, direct.items, sel.labels));
        if (loaded) |l| {
            if (shared) |ix| {
                if (try ix.adoptGraph(l, roots, check_visibility)) loaded = null;
            }
            if (loaded) |own| sel.graph = own;
            loaded = null;
        }
    }

    sel.affected = .{
        .base_ref = base_ref,
        .merge_base = try a.dupe(u8, merge_base),
        .changed_files = changed,
        .global_input = global_input,
        .plugin_inputs = plugin_inputs.items,
        .workspace_targets = workspace_targets.items,
    };
}

fn dupeStrings(a: Allocator, items: []const []const u8) ![]const []const u8 {
    const out = try a.alloc([]const u8, items.len);
    for (out, items) |*o, i| o.* = try a.dupe(u8, i);
    return out;
}

const StoreBudget = struct {
    files: usize = 0,
    bytes: usize = 0,
};

const PluginRuntime = struct {
    cas: LocalCas,
    host: wasm_host.WasmHost,
    engine: rule_cache.RuleEngine,
    store_roots: std.StringHashMapUnmanaged([]const u8) = .empty,
    budget: StoreBudget = .{},

    fn create(io: Io, gpa: Allocator, s: Allocator, workspace_root: []const u8, store_root: ?[]const u8) !*PluginRuntime {
        const r = try s.create(PluginRuntime);
        r.* = .{ .cas = undefined, .host = undefined, .engine = undefined };
        r.cas = try LocalCas.openFor(io, gpa, workspace_root, store_root);
        errdefer r.cas.deinit(io);
        r.host = try wasm_host.WasmHost.init(gpa);
        errdefer r.host.deinit();
        r.engine = try rule_cache.RuleEngine.init(io, gpa, &r.cas, &r.host);
        return r;
    }

    fn deinit(self: *PluginRuntime, io: Io) void {
        self.engine.deinit();
        self.host.deinit();
        self.cas.deinit(io);
    }
};

const PluginCall = struct {
    io: Io,
    gpa: Allocator,
    s: Allocator,
    workspace_root: []const u8,
    base: *git_blobs.BlobReader,
    head_paths: []const []const u8,
    plugins: AffectedPlugins,
    runtime: *?*PluginRuntime,
    input: *PluginInput,
};

const PluginOutcome = union(enum) {
    narrowed: affected_plugin.Narrowed,
    fallback: []const u8,
};

const max_plugin_file_bytes = affected_plugin.max_file_bytes;

fn runAffectedPlugin(
    ctx: PluginCall,
    spec: workspace_mod.AffectedPluginSpec,
    claimed: []const affected_mod.ChangedFile,
    changed: []const affected_mod.ChangedFile,
    targets: []const affected_mod.IndexTarget,
) Allocator.Error!PluginOutcome {
    var local = Diagnostic.init(ctx.gpa);
    defer local.deinit();
    return runAffectedPluginInner(ctx, spec, claimed, changed, targets, &local) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => {
            var why: Io.Writer.Allocating = .init(ctx.s);
            failure_report.writeMessage(ctx.io, &why.writer, local.get() orelse @errorName(err)) catch return error.OutOfMemory;
            return .{ .fallback = why.written() };
        },
    };
}

fn targetDefinedStores(
    ctx: PluginCall,
    spec: workspace_mod.AffectedPluginSpec,
    targets: []const affected_mod.IndexTarget,
    readers: []const affected_mod.Reader,
    diag: *Diagnostic,
) ![]const affected_plugin.StoreDecl {
    const s = ctx.s;
    var labels: std.ArrayList([]const u8) = .empty;
    for (readers) |r| if (targets[r.target].defines_store) try labels.append(s, targets[r.target].label);
    if (labels.items.len == 0) return &.{};
    const analyzer = ctx.plugins.store_analyzer orelse {
        diag.set("cannot analyse {s} here to learn the store it defines", .{labels.items[0]});
        return error.StoreAnalysisUnsupported;
    };
    const defs = try analyzer.analyzeFn(analyzer.ctx, s, labels.items, diag);
    var out: std.ArrayList(affected_plugin.StoreDecl) = .empty;
    for (labels.items, defs) |label, def| {
        const d = def orelse continue;
        if (std.mem.eql(u8, d.plugin, spec.name)) try out.append(s, .{ .label = label, .lockfiles = d.lockfiles });
    }
    return out.items;
}

fn runAffectedPluginInner(
    ctx: PluginCall,
    spec: workspace_mod.AffectedPluginSpec,
    claimed: []const affected_mod.ChangedFile,
    changed: []const affected_mod.ChangedFile,
    targets: []const affected_mod.IndexTarget,
    diag: *Diagnostic,
) !PluginOutcome {
    const s = ctx.s;
    const rt = ctx.runtime.* orelse blk: {
        const r = try PluginRuntime.create(ctx.io, ctx.gpa, s, ctx.workspace_root, ctx.plugins.store_root);
        ctx.runtime.* = r;
        break :blk r;
    };
    var module_path: ?[]const u8 = null;
    const source: plugin.ModuleSource = switch (spec.module) {
        .path => |p| blk: {
            module_path = p;
            break :blk .{ .path = .{ .path = p } };
        },
        .http => |pin| .{ .http = pin },
        .label => |label| blk: {
            const b = ctx.plugins.module_builder orelse {
                diag.set("cannot build {s} here", .{label});
                return error.PluginModuleUnsupported;
            };
            const built = try b.buildFn(b.ctx, s, &.{label}, diag);
            module_path = built[0];
            break :blk .{ .path = .{ .path = built[0] } };
        },
    };
    var ws_dir = try Io.Dir.openDirAbsolute(ctx.io, ctx.workspace_root, .{});
    defer ws_dir.close(ctx.io);
    const module = try plugin.loadModule(ctx.io, s, ws_dir, &rt.cas, &rt.engine, .{ .plugin = spec.name }, source, diag);
    const caps = try plugin.query(s, &rt.host, module, spec.name, diag);
    try plugin.require(caps, spec.name, .affected, affected_plugin.protocol_version, diag);

    const files_reply = try callAffected(s, &rt.host, module, try affected_plugin.filesRequestJson(s, claimed), diag);
    const globs = switch (try affected_plugin.parseFilesReply(s, files_reply)) {
        .files => |g| g,
        .fallback => |why| return .{ .fallback = why },
        .narrowed, .read => unreachable,
    };
    const refs = try affected_plugin.fileRefs(s, globs, ctx.head_paths, changed, claimed);
    const files = try s.alloc(affected_plugin.File, refs.len);
    for (files, refs) |*f, r| {
        f.* = .{ .path = r.path, .kind = r.kind };
        if (r.kind == .modified or r.kind == .deleted) {
            const base = try readBase(ctx.base, s, r.path, diag) orelse {
                diag.set("cannot read {s} at the merge base", .{r.path});
                return error.MissingBaseContents;
            };
            f.base = try checkText(diag, r.path, "at the merge base", base);
        }
        if (r.kind != .deleted) {
            const head = readWorkspaceFile(ctx.io, s, ctx.workspace_root, r.path, max_plugin_file_bytes) catch |err| {
                diag.set("cannot read {s} ({s})", .{ r.path, @errorName(err) });
                return err;
            };
            f.head = try checkText(diag, r.path, "in the working tree", head);
        }
    }

    const readers = try affected_mod.readersOf(s, targets, claimed);
    const candidates = try s.alloc(affected_plugin.Candidate, readers.len);
    for (candidates, readers) |*c, r| {
        const t = targets[r.target];
        c.* = .{ .label = t.label, .package = t.package, .rule = t.rule, .srcs = t.srcs, .reads = r.reads };
    }
    const stores = try targetDefinedStores(ctx, spec, targets, readers, diag);
    var req: affected_plugin.AffectedRequest = .{ .changed = claimed, .files = files, .stores = stores, .candidates = candidates };
    var prev = std.heap.ArenaAllocator.init(ctx.gpa);
    defer prev.deinit();
    while (true) {
        var cur = std.heap.ArenaAllocator.init(ctx.gpa);
        var keep_cur = false;
        defer if (!keep_cur) cur.deinit();
        const c = cur.allocator();
        const reply = try callAffected(c, &rt.host, module, try affected_plugin.affectedRequestJson(c, req), diag);
        switch (try affected_plugin.parseAffectedReply(c, reply, candidates, stores)) {
            .narrowed => |n| return .{ .narrowed = .{ .packages = try dupeStrings(s, n.packages), .targets = try dupeStrings(s, n.targets) } },
            .fallback => |why| return .{ .fallback = try s.dupe(u8, why) },
            .files => unreachable,
            .read => |r| {
                if (ctx.input.rounds >= affected_plugin.max_read_rounds) {
                    diag.set("the plugin asked to read its store in round {d}; at most {d} read rounds are allowed", .{ req.round + 1, affected_plugin.max_read_rounds });
                    return error.TooManyReadRounds;
                }
                ctx.input.rounds += 1;
                const store_root = try ensurePluginStore(ctx, rt, spec, module_path, r.store, stores, diag);
                req.store = try readStore(ctx.io, c, store_root, r.store, r.paths, &rt.budget, ctx.input, diag);
                req.state = r.state;
                req.round += 1;
                prev.deinit();
                prev = cur;
                keep_cur = true;
            },
        }
    }
}

fn ensurePluginStore(
    ctx: PluginCall,
    rt: *PluginRuntime,
    spec: workspace_mod.AffectedPluginSpec,
    module_path: ?[]const u8,
    label: []const u8,
    stores: []const affected_plugin.StoreDecl,
    diag: *Diagnostic,
) ![]const u8 {
    if (rt.store_roots.get(label)) |root| return root;
    const s = ctx.s;
    const lockfiles = for (stores) |d| {
        if (std.mem.eql(u8, d.label, label)) break d.lockfiles;
    } else unreachable;
    var ws_dir = try Io.Dir.openDirAbsolute(ctx.io, ctx.workspace_root, .{});
    defer ws_dir.close(ctx.io);
    const sums = try s.alloc([32]u8, lockfiles.len);
    for (lockfiles, sums) |path, *sum| {
        sum.* = sha256File(ctx.io, s, ws_dir, path) catch |err| {
            diag.set("cannot read lock file {s} of store {s} ({s})", .{ path, label, @errorName(err) });
            return err;
        };
    }
    const module: workspace_mod.PluginModule = switch (spec.module) {
        .http => spec.module,
        .path, .label => .{ .path = module_path.? },
    };
    const file_sha256: ?[32]u8 = if (module_path) |path| sha256File(ctx.io, s, ws_dir, path) catch |err| {
        diag.set("cannot read the plugin module {s} ({s})", .{ path, @errorName(err) });
        return err;
    } else null;
    const module_sha256 = toolchains_mod.pluginModuleSha256(spec.module, file_sha256) orelse {
        diag.set("plugin \"{s}\" has no usable module sha256", .{spec.name});
        return error.PluginModuleUnsupported;
    };
    const host = toolchains_mod.Platform.host;
    const resolved = try toolchains_mod.resolveTargetStore(s, label, .{ .name = spec.name, .module = spec.module }, .{ .module = module, .sha256 = module_sha256 }, lockfiles, sums, host);
    const root = try toolchains_mod.install(ctx.io, ctx.gpa, s, ctx.workspace_root, &rt.cas, &resolved, diag);
    try rt.store_roots.put(s, try s.dupe(u8, label), root);
    return root;
}

fn sha256File(io: Io, a: Allocator, dir: Io.Dir, rel: []const u8) ![32]u8 {
    const bytes = try dir.readFileAlloc(io, rel, a, .limited(64 * 1024 * 1024));
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &out, .{});
    return out;
}

fn openStoreDir(io: Io, root: Io.Dir, rel: []const u8) !Io.Dir {
    var dir = try root.openDir(io, ".", .{ .iterate = true });
    if (rel.len == 0) return dir;
    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |seg| {
        const next = dir.openDir(io, seg, .{ .iterate = true, .follow_symlinks = false });
        dir.close(io);
        dir = try next;
    }
    return dir;
}

fn readStore(
    io: Io,
    a: Allocator,
    root_abs: []const u8,
    name: []const u8,
    patterns: []const []const u8,
    budget: *StoreBudget,
    input: *PluginInput,
    diag: *Diagnostic,
) !affected_plugin.StoreAnswer {
    var root = try Io.Dir.openDirAbsolute(io, root_abs, .{});
    defer root.close(io);
    var found: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
    var missing: std.ArrayList([]const u8) = .empty;
    var seen_missing: std.StringHashMapUnmanaged(void) = .empty;
    const reader: StoreReader = .{ .io = io, .a = a, .store = name, .budget = budget, .input = input, .found = &found, .diag = diag };
    for (patterns) |p| {
        const pat = affected_plugin.splitPattern(p);
        var dir = openStoreDir(io, root, pat.dir) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.SymLinkLoop => {
                try addMissing(a, &missing, &seen_missing, p);
                continue;
            },
            else => return err,
        };
        defer dir.close(io);
        if (!pat.wildcard) {
            if (!try reader.readOne(dir, pat.dir, pat.name)) try addMissing(a, &missing, &seen_missing, p);
            continue;
        }
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if ((entry.kind != .file and entry.kind != .unknown) or !affected_plugin.nameMatches(pat, entry.name)) continue;
            _ = try reader.readOne(dir, pat.dir, entry.name);
        }
    }
    const files = try a.alloc(affected_plugin.StoreFile, found.count());
    for (files, found.keys(), found.values()) |*f, path, contents| f.* = .{ .path = path, .contents = contents };
    affected_plugin.sortStoreFiles(files);
    return .{ .label = name, .files = files, .missing = missing.items };
}

fn addMissing(a: Allocator, missing: *std.ArrayList([]const u8), seen: *std.StringHashMapUnmanaged(void), pattern: []const u8) !void {
    if ((try seen.getOrPut(a, pattern)).found_existing) return;
    try missing.append(a, pattern);
}

const StoreReader = struct {
    io: Io,
    a: Allocator,
    store: []const u8,
    budget: *StoreBudget,
    input: *PluginInput,
    found: *std.StringArrayHashMapUnmanaged([]const u8),
    diag: *Diagnostic,

    fn readOne(r: StoreReader, dir: Io.Dir, dir_rel: []const u8, file_name: []const u8) !bool {
        if (dir_rel.len == 0 and std.mem.eql(u8, file_name, externals.marker_name)) return false;
        const st = dir.statFile(r.io, file_name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return false,
            else => return err,
        };
        if (st.kind != .file) return false;
        const path = if (dir_rel.len == 0) try r.a.dupe(u8, file_name) else try std.fmt.allocPrint(r.a, "{s}/{s}", .{ dir_rel, file_name });
        if (r.found.contains(path)) return true;
        if (st.size > max_plugin_file_bytes) {
            r.diag.set("store file {s} of store \"{s}\" is larger than 16 MiB", .{ path, r.store });
            return error.FileTooBig;
        }
        if (r.budget.files + 1 > affected_plugin.max_store_files) {
            r.diag.set("the plugin read more than {d} store files in one run", .{affected_plugin.max_store_files});
            return error.StoreReadTooLarge;
        }
        const bytes = dir.readFileAlloc(r.io, file_name, r.a, .limited(max_plugin_file_bytes + 1)) catch |err| switch (err) {
            error.StreamTooLong => {
                r.diag.set("store file {s} of store \"{s}\" is larger than 16 MiB", .{ path, r.store });
                return error.FileTooBig;
            },
            else => {
                r.diag.set("cannot read store file {s} of store \"{s}\" ({s})", .{ path, r.store, @errorName(err) });
                return err;
            },
        };
        if (r.budget.bytes + bytes.len > affected_plugin.max_store_bytes) {
            r.diag.set("the plugin read more than {d} bytes (256 MiB) of store files in one run", .{affected_plugin.max_store_bytes});
            return error.StoreReadTooLarge;
        }
        if (!std.unicode.utf8ValidateSlice(bytes)) {
            r.diag.set("store file {s} of store {s} is not UTF-8 text", .{ path, r.store });
            return error.InvalidSourceFile;
        }
        r.budget.files += 1;
        r.budget.bytes += bytes.len;
        r.input.store_files += 1;
        r.input.store_bytes += bytes.len;
        try r.found.put(r.a, path, bytes);
        return true;
    }
};

fn checkText(diag: *Diagnostic, path: []const u8, where: []const u8, bytes: []const u8) ![]const u8 {
    if (bytes.len > max_plugin_file_bytes) {
        diag.set("{s} {s} is larger than 16 MiB", .{ path, where });
        return error.FileTooBig;
    }
    if (!std.unicode.utf8ValidateSlice(bytes)) {
        diag.set("{s} {s} is not UTF-8 text", .{ path, where });
        return error.InvalidSourceFile;
    }
    return bytes;
}

fn callAffected(s: Allocator, host: *wasm_host.WasmHost, module: *wasm_host.Module, request: []const u8, diag: *Diagnostic) ![]const u8 {
    return host.callEntry(s, module, affected_plugin.entry, request, diag) catch |err| {
        diag.set("{s} failed: {s}", .{ affected_plugin.entry, diag.get() orelse @errorName(err) });
        return err;
    };
}

const OverlayChange = union(enum) { none, rule: []const u8, global };

fn overlayChange(overlay_dir: []const u8, path: []const u8) OverlayChange {
    if (path.len <= overlay_dir.len + 1 or !std.mem.startsWith(u8, path, overlay_dir) or path[overlay_dir.len] != '/') return .none;
    const rest = path[overlay_dir.len + 1 ..];
    if (!std.mem.endsWith(u8, rest, rule_file.extension)) return .none;
    if (std.mem.findScalar(u8, rest, '/') != null) return .global;
    const name = rule_file.split(rest) orelse return .none;
    if (std.ascii.isUpper(name[0])) return .global;
    return .{ .rule = name };
}

const IndexSlot = struct {
    arena: std.heap.ArenaAllocator,
    pkg: []const u8,
    targets: []const build_file.IndexEntry = &.{},
    tags: []const []const []const u8 = &.{},
    err: ?anyerror = null,
    bad_label: []const u8 = "",
    bad_tag: ?[]const u8 = null,
    message: ?[]const u8 = null,
};

fn indexWorker(io: Io, ws_root: []const u8, vocab: *const tags_mod.Vocabulary, slot: *IndexSlot) void {
    indexPackage(io, ws_root, vocab, slot) catch |err| {
        slot.err = err;
    };
}

fn indexPackage(io: Io, ws_root: []const u8, vocab: *const tags_mod.Vocabulary, slot: *IndexSlot) !void {
    const a = slot.arena.allocator();
    const src = try readBuildFile(io, a, ws_root, slot.pkg);
    var diag = diagnostic.Diagnostic.init(a);
    const index = build_file.indexBuildFileReporting(a, slot.pkg, src, &diag) catch |err| {
        slot.message = diag.get();
        return err;
    };
    const tags = try a.alloc([]const []const u8, index.targets.len);
    for (index.targets, tags) |entry, *out| {
        out.* = tags_mod.resolveTags(a, vocab, slot.pkg, entry.tags) catch |err| {
            slot.bad_label = entry.label;
            slot.bad_tag = tags_mod.firstUndeclaredTag(a, vocab, slot.pkg, entry.tags);
            return err;
        };
    }
    slot.targets = index.targets;
    slot.tags = tags;
}

const GitChanges = struct {
    arena: std.heap.ArenaAllocator,
    base_ref: []const u8 = "",
    merge_base: []const u8 = "",
    changed: []const affected_mod.ChangedFile = &.{},
    head_paths: []const []const u8 = &.{},
    err: ?anyerror = null,
    message: []const u8 = "",

    fn deinit(self: *GitChanges) void {
        self.arena.deinit();
    }
};

fn baseRefEnv(env: *const std.process.Environ.Map) affected_mod.BaseRefEnv {
    return .{
        .github_base_ref = env.get("GITHUB_BASE_REF"),
        .gitlab_target = env.get("CI_MERGE_REQUEST_TARGET_BRANCH_NAME"),
        .buildkite_base = env.get("BUILDKITE_PULL_REQUEST_BASE_BRANCH"),
    };
}

fn collectGitChanges(io: Io, gpa: Allocator, ws_root: []const u8, base_ref_opt: ?[]const u8, ci_env: affected_mod.BaseRefEnv) GitChanges {
    var out: GitChanges = .{ .arena = .init(gpa) };
    var local_diag = Diagnostic.init(gpa);
    defer local_diag.deinit();
    collectGitChangesInner(io, &out, ws_root, base_ref_opt, ci_env, &local_diag) catch |err| {
        out.err = err;
        out.message = out.arena.allocator().dupe(u8, local_diag.get() orelse @errorName(err)) catch @errorName(err);
    };
    return out;
}

fn collectGitChangesInner(io: Io, out: *GitChanges, ws_root: []const u8, base_ref_opt: ?[]const u8, ci_env: affected_mod.BaseRefEnv, diag: *Diagnostic) !void {
    const a = out.arena.allocator();
    out.base_ref = if (base_ref_opt) |b| try a.dupe(u8, b) else try affected_mod.defaultBaseRef(a, ci_env);

    const mb_out = try git(io, a, ws_root, &.{ "merge-base", out.base_ref, "HEAD" }, diag);
    out.merge_base = std.mem.trim(u8, mb_out, " \t\r\n");

    const diff_out = try git(io, a, ws_root, &.{ "diff", "--name-status", "--no-renames", "--relative", "-z", out.merge_base }, diag);
    const files_out = try git(io, a, ws_root, &.{ "ls-files", "-t", "--cached", "--others", "--deleted", "--exclude-standard", "-z", "--", ".", ":(exclude).sindri", ":(exclude)sindri-out" }, diag);
    const listing = try affected_mod.parseTaggedFilesZ(a, files_out);
    out.head_paths = listing.head;
    const tracked = try affected_mod.parseNameStatusZ(a, diff_out);
    const untracked = listing.untracked;
    const merged = try affected_mod.mergeChanges(a, &.{ tracked, untracked });
    var kept: std.ArrayList(affected_mod.ChangedFile) = .empty;
    for (merged) |cf| {
        if (std.mem.startsWith(u8, cf.path, ".sindri/") or std.mem.startsWith(u8, cf.path, "sindri-out/")) continue;
        try kept.append(a, cf);
    }
    out.changed = kept.items;
}

const DirVisit = struct {
    arena: std.heap.ArenaAllocator,
    rel: []const u8,
    has_build: bool = false,
    subdirs: std.ArrayList([]const u8) = .empty,
    err: ?anyerror = null,
};

fn walk(
    io: Io,
    gpa: Allocator,
    a: Allocator,
    root_dir: Io.Dir,
    patterns: []const pattern_mod.Pattern,
    excludes: []const pattern_mod.Pattern,
    found: *std.StringArrayHashMapUnmanaged(void),
    matched_counts: []usize,
) !void {
    var frontier: std.ArrayList([]const u8) = .empty;
    if (!subtreeExcluded(excludes, "")) try frontier.append(a, "");

    while (frontier.items.len > 0) {
        const visits = try a.alloc(DirVisit, frontier.items.len);
        for (visits, frontier.items) |*v, rel| v.* = .{ .arena = .init(gpa), .rel = rel };
        defer for (visits) |*v| v.arena.deinit();
        {
            var group: Io.Group = .init;
            defer group.cancel(io);
            for (visits) |*v| group.async(io, visitDir, .{ io, root_dir, patterns, excludes, v });
            try group.await(io);
        }

        var next: std.ArrayList([]const u8) = .empty;
        for (visits) |*v| {
            if (v.err) |err| return err;
            if (v.has_build) {
                for (patterns, 0..) |p, i| {
                    if (p.matchesPackage(v.rel)) {
                        matched_counts[i] += 1;
                        try found.put(a, try a.dupe(u8, v.rel), {});
                    }
                }
            }
            for (v.subdirs.items) |child| try next.append(a, try a.dupe(u8, child));
        }
        frontier = next;
    }
}

fn visitDir(
    io: Io,
    root_dir: Io.Dir,
    patterns: []const pattern_mod.Pattern,
    excludes: []const pattern_mod.Pattern,
    visit: *DirVisit,
) void {
    visitDirInner(io, visit.arena.allocator(), root_dir, patterns, excludes, visit) catch |err| {
        visit.err = err;
    };
}

fn visitDirInner(
    io: Io,
    a: Allocator,
    root_dir: Io.Dir,
    patterns: []const pattern_mod.Pattern,
    excludes: []const pattern_mod.Pattern,
    visit: *DirVisit,
) !void {
    const rel = visit.rel;
    var dir = root_dir.openDir(io, if (rel.len == 0) "." else rel, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.AccessDenied => return,
        else => return err,
    };
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        switch (entry.kind) {
            .file, .sym_link => if (std.mem.eql(u8, entry.name, path_mod.build_filename)) {
                visit.has_build = true;
            },
            .directory => {
                if (entry.name.len == 0 or entry.name[0] == '.') continue;
                if (glob_match.isSkippedDirName(entry.name)) continue;
                const child = if (rel.len == 0)
                    try a.dupe(u8, entry.name)
                else
                    try std.fmt.allocPrint(a, "{s}/{s}", .{ rel, entry.name });
                if (subtreeExcluded(excludes, child)) continue;
                for (patterns) |p| {
                    if (p.mayContain(child)) {
                        try visit.subdirs.append(a, child);
                        break;
                    }
                }
            },
            else => {},
        }
    }
}

fn subtreeExcluded(excludes: []const pattern_mod.Pattern, dir: []const u8) bool {
    for (excludes) |p| {
        if (p.excludesSubtree(dir)) return true;
    }
    return false;
}

fn hasBuildFile(io: Io, a: Allocator, root_dir: Io.Dir, pkg: []const u8) !bool {
    const rel = if (pkg.len == 0) try a.dupe(u8, path_mod.build_filename) else try std.fmt.allocPrint(a, "{s}/{s}", .{ pkg, path_mod.build_filename });
    root_dir.access(io, rel, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

fn readWorkspaceFile(io: Io, a: Allocator, ws_root: []const u8, rel: []const u8, limit: usize) ![]const u8 {
    if (!path_mod.isCleanRelativePath(rel)) return error.FileOutsideWorkspace;
    var root_dir = try Io.Dir.openDirAbsolute(io, ws_root, .{});
    defer root_dir.close(io);
    const root_real = try root_dir.realPathFileAlloc(io, ".", a);
    defer a.free(root_real);
    const real = try root_dir.realPathFileAlloc(io, rel, a);
    defer a.free(real);
    if (!path_mod.isWithinRoot(root_real, real)) return error.FileOutsideWorkspace;
    return Io.Dir.cwd().readFileAlloc(io, real, a, .limited(limit));
}

fn readBuildFile(io: Io, a: Allocator, ws_root: []const u8, pkg: []const u8) ![]const u8 {
    const path = if (pkg.len == 0)
        try Io.Dir.path.join(a, &.{ ws_root, path_mod.build_filename })
    else
        try Io.Dir.path.join(a, &.{ ws_root, pkg, path_mod.build_filename });
    return Io.Dir.cwd().readFileAlloc(io, path, a, .limited(path_mod.max_kdl_bytes));
}

fn buildFilePackage(path: []const u8) []const u8 {
    if (std.mem.eql(u8, path, path_mod.build_filename)) return "";
    return path[0 .. path.len - path_mod.build_filename.len - 1];
}

pub fn ownerPackage(io: Io, a: Allocator, ws_root: []const u8, path: []const u8) !?[]const u8 {
    var root_dir = try Io.Dir.openDirAbsolute(io, ws_root, .{});
    defer root_dir.close(io);
    var dir: []const u8 = path;
    while (true) {
        dir = if (std.mem.findScalarLast(u8, dir, '/')) |i| dir[0..i] else "";
        if (try hasBuildFile(io, a, root_dir, dir)) return dir;
        if (dir.len == 0) return null;
    }
}

fn git(io: Io, a: Allocator, cwd: []const u8, args: []const []const u8, diag: ?*Diagnostic) ![]const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{ "git", "-C", cwd });
    try argv.appendSlice(a, args);
    const res = std.process.run(a, io, .{ .argv = argv.items }) catch |err| switch (err) {
        error.FileNotFound => {
            diagnostic.report(diag, "--affected needs git, but `git` was not found on PATH", .{});
            return error.GitNotFound;
        },
        else => return err,
    };
    if (!res.term.success()) {
        const joined = joinAlloc(a, args) catch "";
        diagnostic.report(diag, "--affected: `git {s}` failed: {s}", .{ joined, std.mem.trim(u8, res.stderr, " \t\r\n") });
        return error.GitFailed;
    }
    return res.stdout;
}

fn readBase(base: *git_blobs.BlobReader, a: Allocator, path: []const u8, diag: ?*Diagnostic) !?[]const u8 {
    return base.read(a, path) catch |err| {
        switch (err) {
            error.GitNotFound => diagnostic.report(diag, "--affected needs git, but `git` was not found on PATH", .{}),
            error.GitFailed => diagnostic.report(diag, "--affected: `git cat-file --batch` failed to read {s} at the merge base {s}", .{ path, base.rev }),
            error.OutOfMemory => {},
        }
        return err;
    };
}

fn joinAlloc(a: Allocator, parts: []const []const u8) ![]const u8 {
    return std.mem.join(a, " ", parts);
}

fn matchesAnyKind(kinds: []const []const u8, rule: []const u8) bool {
    for (kinds) |k| {
        if (glob_match.match(k, rule)) return true;
    }
    return false;
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    cfg: select_mod.BuildConfig,
    env: std.process.Environ.Map,

    fn create() !Fixture {
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        const files = [_][2][]const u8{
            .{
                "WORKSPACE.kdl",
                \\workspace "t"
                \\rules_dir "rules"
                \\tags {
                \\    tag "slow"
                \\    key "owner"
                \\    key "env" "dev" "prod"
                \\    key "project"
                \\    derive "stacks/projects/{project}/aws/{env}"
                \\}
                \\
            },
            .{ "modules/net/BUILD.kdl", "module \"mod\" {\n    srcs \"main.tf\"\n}\n" },
            .{ "modules/net/main.tf", "# net\n" },
            .{
                "stacks/projects/ledger/aws/prod/BUILD.kdl",
                \\package {
                \\    tags "owner=pay"
                \\}
                \\stack "plan" {
                \\    srcs "main.tf"
                \\    deps "//modules/net:mod"
                \\}
                \\publish "deploy" {}
                \\check "lint" {
                \\    tags "slow"
                \\}
                \\publish "release" {}
                \\
            },
            .{ "stacks/projects/ledger/aws/prod/main.tf", "# ledger prod\n" },
            .{ "stacks/projects/ledger/aws/dev/BUILD.kdl", "stack \"plan\" {\n    srcs \"main.tf\"\n}\nserve \"dev\" {}\n" },
            .{ "stacks/projects/ledger/aws/dev/main.tf", "# ledger dev\n" },
            .{ "stacks/projects/billing/aws/prod/BUILD.kdl", "stack \"plan\" {\n    srcs \"main.tf\"\n    deps \"//modules/net:mod\"\n}\n" },
            .{ "stacks/projects/billing/aws/prod/main.tf", "# billing prod\n" },
            .{ "rules/module.zig", "pub const declared_providers = .{\"DefaultInfo\"};\n" },
            .{ "rules/sindri-rule/src/protocol.zig", wat_fixture.zig_protocol_source },
            .{ "rules/stack.zig", "const sr = @import(\"sindri_rule\");\n\npub const declared_providers = .{\n\t\"DefaultInfo\",\n\t\"StackInfo\",\n};\n" },
            .{ "rules/publish.zig", "pub const declared_providers = .{\"DefaultInfo\", \"PublishInfo\"};\n" },
            .{ "rules/serve.zig", "pub const declared_providers = .{\"DefaultInfo\", \"ServeInfo\"};\n" },
            .{ "rules/check.zig", "pub const declared_providers = .{\"DefaultInfo\", \"TestInfo\"};\n" },
            .{ "broken/BUILD.kdl", "this is {{{ not kdl \"" },
        };
        for (files) |f| {
            if (Io.Dir.path.dirname(f[0])) |d| try tmp.dir.createDirPath(io, d);
            try tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
        }
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        return .{
            .tmp = tmp,
            .root = root,
            .cfg = select_mod.BuildConfig.init(gpa, "linux", "x86_64"),
            .env = std.process.Environ.Map.init(gpa),
        };
    }

    fn deinit(self: *Fixture) void {
        self.env.deinit();
        self.cfg.deinit();
        std.testing.allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn run(self: *Fixture, cwd_rel: []const u8, req: Request) !Selection {
        const gpa = std.testing.allocator;
        const cwd = if (cwd_rel.len == 0) try gpa.dupe(u8, self.root) else try Io.Dir.path.join(gpa, &.{ self.root, cwd_rel });
        defer gpa.free(cwd);
        return select(std.testing.io, gpa, self.root, cwd, &self.cfg, &self.env, req, null);
    }

    fn expectLabels(self: *Fixture, req: Request, expected: []const []const u8) !void {
        var sel = try self.run("", req);
        defer sel.deinit();
        try expectStrings(expected, sel.labels);
    }

    fn write(self: *Fixture, rel: []const u8, data: []const u8) !void {
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = rel, .data = data });
    }

    fn gitInit(self: *Fixture) !bool {
        const cmds = [_][]const []const u8{
            &.{ "git", "init", "-q", "-b", "main" },
            &.{ "git", "add", "-A" },
            &.{ "git", "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qm", "init" },
        };
        for (cmds) |argv| {
            const res = std.process.run(std.testing.allocator, std.testing.io, .{ .argv = argv, .cwd = .{ .path = self.root } }) catch return false;
            std.testing.allocator.free(res.stdout);
            std.testing.allocator.free(res.stderr);
            if (!res.term.success()) return false;
        }
        return true;
    }
};

fn expectStrings(expected: []const []const u8, actual: []const []const u8) !void {
    errdefer {
        std.debug.print("actual labels:\n", .{});
        for (actual) |l| std.debug.print("  {s}\n", .{l});
    }
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |e, a| try std.testing.expectEqualStrings(e, a);
}

test "wildcard segment pattern reads only matching packages and skips named-only targets" {
    var fx = try Fixture.create();
    defer fx.deinit();
    var sel = try fx.run("", .{ .patterns = &.{"//stacks/projects/*/aws/prod/..."} });
    defer sel.deinit();
    try expectStrings(&.{
        "//stacks/projects/billing/aws/prod:plan",
        "//stacks/projects/ledger/aws/prod:lint",
        "//stacks/projects/ledger/aws/prod:plan",
    }, sel.labels);
    try std.testing.expectEqual(@as(usize, 2), sel.stats.packages_indexed);
}

test "explicitly named publish target is selected, also through a wildcard exclusion" {
    var fx = try Fixture.create();
    defer fx.deinit();
    try fx.expectLabels(.{ .patterns = &.{ "//stacks/projects/ledger/aws/prod:deploy", "-//stacks/..." } }, &.{
        "//stacks/projects/ledger/aws/prod:deploy",
    });
    try fx.expectLabels(.{ .patterns = &.{"//stacks/projects/ledger/aws/prod:all"} }, &.{
        "//stacks/projects/ledger/aws/prod:lint",
        "//stacks/projects/ledger/aws/prod:plan",
    });
}

test "tag filters use package defaults and path-derived tags; --kind filters by rule" {
    var fx = try Fixture.create();
    defer fx.deinit();
    try fx.expectLabels(.{ .patterns = &.{"//stacks/..."}, .tag_filters = &.{"env=prod,!slow"} }, &.{
        "//stacks/projects/billing/aws/prod:plan",
        "//stacks/projects/ledger/aws/prod:plan",
    });
    try fx.expectLabels(.{ .patterns = &.{"//stacks/..."}, .tag_filters = &.{ "owner", "project=ledger|billing" } }, &.{
        "//stacks/projects/ledger/aws/prod:lint",
        "//stacks/projects/ledger/aws/prod:plan",
    });
    try fx.expectLabels(.{ .patterns = &.{"//stacks/..."}, .kinds = &.{"che*"} }, &.{
        "//stacks/projects/ledger/aws/prod:lint",
    });
}

test "--provides keeps targets whose rule declares a provider, reading each rule once" {
    var fx = try Fixture.create();
    defer fx.deinit();
    var sel = try fx.run("", .{ .patterns = &.{"//..."}, .excludes = &.{"//broken/..."}, .providers = &.{"StackInfo"} });
    defer sel.deinit();
    try expectStrings(&.{
        "//stacks/projects/billing/aws/prod:plan",
        "//stacks/projects/ledger/aws/dev:plan",
        "//stacks/projects/ledger/aws/prod:plan",
    }, sel.labels);
    try std.testing.expectEqual(@as(usize, 5), sel.stats.rule_declarations_read);
    try fx.expectLabels(.{ .patterns = &.{"//stacks/..."}, .providers = &.{ "TestInfo", "StackInfo" }, .tag_filters = &.{"env=prod"} }, &.{
        "//stacks/projects/billing/aws/prod:plan",
        "//stacks/projects/ledger/aws/prod:lint",
        "//stacks/projects/ledger/aws/prod:plan",
    });
    try std.testing.expectError(error.NoTargetsMatched, fx.run("", .{ .patterns = &.{"//modules/..."}, .providers = &.{"StackInfo"} }));
}

test "wildcards skip publish and serve targets unless --provides asks for that behaviour" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const plain = [_][]const u8{
        "//stacks/projects/billing/aws/prod:plan",
        "//stacks/projects/ledger/aws/dev:plan",
        "//stacks/projects/ledger/aws/prod:lint",
        "//stacks/projects/ledger/aws/prod:plan",
    };
    try fx.expectLabels(.{ .patterns = &.{"//stacks/..."} }, &plain);
    try fx.expectLabels(.{ .patterns = &.{"//stacks/projects/*/aws/*:all"} }, &plain);
    try fx.expectLabels(.{ .patterns = &.{"//stacks/..."}, .providers = &.{"PublishInfo"} }, &.{
        "//stacks/projects/ledger/aws/prod:deploy",
        "//stacks/projects/ledger/aws/prod:release",
    });
    try fx.expectLabels(.{ .patterns = &.{"//stacks/..."}, .providers = &.{ "ServeInfo", "TestInfo" } }, &.{
        "//stacks/projects/ledger/aws/dev:dev",
        "//stacks/projects/ledger/aws/prod:lint",
    });
    try fx.expectLabels(.{ .patterns = &.{"//stacks/..."}, .wildcard_providers = &.{"PublishInfo"} }, &.{
        "//stacks/projects/billing/aws/prod:plan",
        "//stacks/projects/ledger/aws/dev:plan",
        "//stacks/projects/ledger/aws/prod:deploy",
        "//stacks/projects/ledger/aws/prod:lint",
        "//stacks/projects/ledger/aws/prod:plan",
        "//stacks/projects/ledger/aws/prod:release",
    });
    try fx.expectLabels(.{ .patterns = &.{ "//stacks/projects/ledger/aws/prod:release", "//stacks/projects/ledger/aws/dev:dev", "-//stacks/..." } }, &.{
        "//stacks/projects/ledger/aws/dev:dev",
        "//stacks/projects/ledger/aws/prod:release",
    });
    try std.testing.expectError(error.NoTargetsMatched, fx.run("", .{ .patterns = &.{ "//stacks/...", "-//stacks/projects/ledger/..." }, .providers = &.{"PublishInfo"} }));
    try fx.expectLabels(.{ .patterns = &.{"//stacks/..."}, .kinds = &.{"publish"} }, &.{
        "//stacks/projects/ledger/aws/prod:deploy",
        "//stacks/projects/ledger/aws/prod:release",
    });
    try fx.expectLabels(.{ .patterns = &.{"//stacks/..."}, .kinds = &.{ "pub*", "serve" } }, &.{
        "//stacks/projects/ledger/aws/dev:dev",
        "//stacks/projects/ledger/aws/prod:deploy",
        "//stacks/projects/ledger/aws/prod:release",
    });
    try fx.expectLabels(.{ .patterns = &.{"//stacks/..."}, .kinds = &.{"stack"} }, &.{
        "//stacks/projects/billing/aws/prod:plan",
        "//stacks/projects/ledger/aws/dev:plan",
        "//stacks/projects/ledger/aws/prod:plan",
    });
}

test "plain selection reads no rule source when every pattern names a target" {
    var fx = try Fixture.create();
    defer fx.deinit();
    var named = try fx.run("", .{ .patterns = &.{"//stacks/projects/ledger/aws/prod:release"} });
    defer named.deinit();
    try std.testing.expectEqual(@as(usize, 0), named.stats.rule_declarations_read);
    try fx.write("modules/net/BUILD.kdl", "nope \"mod\" {}\n");
    try fx.expectLabels(.{ .patterns = &.{"//modules/..."} }, &.{"//modules/net:mod"});
}

test "only = check keeps the targets whose rule declares CheckInfo" {
    var fx = try Fixture.create();
    defer fx.deinit();
    var diag = Diagnostic.init(std.testing.allocator);
    defer diag.deinit();
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.NoCheckTargets, select(std.testing.io, gpa, fx.root, fx.root, &fx.cfg, &fx.env, .{ .patterns = &.{"//stacks/..."}, .only = .check }, &diag));
    try std.testing.expectEqualStrings("none of the 4 selected targets is a check (a check's rule declares CheckInfo; pass --allow-empty to accept no checks)", diag.get().?);
    try fx.write("rules/module.zig", "pub const declared_providers = .{\"DefaultInfo\", \"CheckInfo\"};\n");
    try fx.expectLabels(.{ .patterns = &.{"//..."}, .excludes = &.{"//broken/..."}, .only = .check }, &.{"//modules/net:mod"});
}

test "only = test keeps the targets whose rule declares TestInfo and names a selection without one" {
    var fx = try Fixture.create();
    defer fx.deinit();
    try fx.expectLabels(.{ .patterns = &.{"//stacks/..."}, .only = .@"test" }, &.{"//stacks/projects/ledger/aws/prod:lint"});
    var diag = Diagnostic.init(std.testing.allocator);
    defer diag.deinit();
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.NoTestTargets, select(std.testing.io, gpa, fx.root, fx.root, &fx.cfg, &fx.env, .{ .patterns = &.{"//modules/..."}, .only = .@"test" }, &diag));
    try std.testing.expectEqualStrings("none of the 1 selected targets is a test (a test's rule declares TestInfo; pass --allow-empty to accept no tests)", diag.get().?);
    var empty = try fx.run("", .{ .patterns = &.{"//modules/..."}, .only = .@"test", .allow_empty = true });
    defer empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty.labels.len);
}

test "a rule without a declaration fails selection by provider, naming the rule" {
    var fx = try Fixture.create();
    defer fx.deinit();
    try fx.write("rules/module.zig", "rule = 1\n");
    var diag = Diagnostic.init(std.testing.allocator);
    defer diag.deinit();
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.InvalidRuleDeclaration, select(std.testing.io, gpa, fx.root, fx.root, &fx.cfg, &fx.env, .{ .patterns = &.{"//modules/..."}, .providers = &.{"DefaultInfo"} }, &diag));
    try std.testing.expect(std.mem.startsWith(u8, diag.get().?, "rule 'module' (rules/module.zig) must declare its providers"));
}

test "a wildcard selection checks the rules' protocol before reading a declaration; a named one reads nothing" {
    var fx = try Fixture.create();
    defer fx.deinit();
    try fx.write("rules/sindri-rule/src/protocol.zig", "pub const protocol_version = 1;\n");
    var diag = Diagnostic.init(std.testing.allocator);
    defer diag.deinit();
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.UnsupportedRuleProtocol, select(std.testing.io, gpa, fx.root, fx.root, &fx.cfg, &fx.env, .{ .patterns = &.{"//modules/..."} }, &diag));
    try std.testing.expectEqualStrings("rules at rules speak rule protocol 1; this Sindri speaks 5: update the rules pin (or rules_dir) to rules for protocol 5", diag.get().?);
    try fx.expectLabels(.{ .patterns = &.{"//modules/net:mod"} }, &.{"//modules/net:mod"});
}

test "exclusions subtract, and relative patterns resolve against the cwd package" {
    var fx = try Fixture.create();
    defer fx.deinit();
    try fx.expectLabels(.{ .patterns = &.{"//stacks/..."}, .excludes = &.{"//stacks/projects/ledger/..."} }, &.{
        "//stacks/projects/billing/aws/prod:plan",
    });
    var sel = try fx.run("stacks/projects/ledger", .{ .patterns = &.{ "aws/...", "-aws/prod:lint" } });
    defer sel.deinit();
    try expectStrings(&.{
        "//stacks/projects/ledger/aws/dev:plan",
        "//stacks/projects/ledger/aws/prod:plan",
    }, sel.labels);
}

test "typos fail: undeclared filter tag, undeclared target tag, empty selection, missing package" {
    var fx = try Fixture.create();
    defer fx.deinit();
    try std.testing.expectError(error.UndeclaredTag, fx.run("", .{ .patterns = &.{"//stacks/..."}, .tag_filters = &.{"evn=prod"} }));
    try std.testing.expectError(error.NoTargetsMatched, fx.run("", .{ .patterns = &.{"//stacks/..."}, .kinds = &.{"nope"} }));
    var empty = try fx.run("", .{ .patterns = &.{"//stacks/..."}, .kinds = &.{"nope"}, .allow_empty = true });
    empty.deinit();
    try std.testing.expectError(error.PatternMatchedNothing, fx.run("", .{ .patterns = &.{"//stacks/nope/..."} }));
    try std.testing.expectError(error.PackageNotFound, fx.run("", .{ .patterns = &.{"//stacks/nope:x"} }));
    try std.testing.expectError(error.TargetNotFound, fx.run("", .{ .patterns = &.{"//modules/net:nope"} }));

    try fx.write("modules/net/BUILD.kdl", "module \"mod\" {\n    tags \"fast\"\n}\n");
    try std.testing.expectError(error.UndeclaredTag, fx.run("", .{ .patterns = &.{"//modules/..."} }));
}

test "--affected: source changes propagate to dependents; tag-only edits do not count" {
    var fx = try Fixture.create();
    defer fx.deinit();
    if (!try fx.gitInit()) return error.SkipZigTest;
    const req: Request = .{ .patterns = &.{"//stacks/..."}, .affected = .{ .base_ref = "HEAD" } };

    try fx.expectLabels(.{ .patterns = req.patterns, .affected = req.affected, .allow_empty = true }, &.{});

    try fx.write("stacks/projects/ledger/aws/dev/BUILD.kdl", "stack \"plan\" {\n    srcs \"main.tf\"\n    tags \"slow\"\n}\n");
    try fx.write("WORKSPACE.kdl",
        \\workspace "t"
        \\rules_dir "rules"
        \\tags {
        \\    tag "slow" "flaky"
        \\    key "owner"
        \\    key "env" "dev" "prod"
        \\    key "project"
        \\    derive "stacks/projects/{project}/aws/{env}"
        \\}
        \\
    );
    try std.testing.expectError(error.NoTargetsMatched, fx.run("", req));

    try fx.write("modules/net/main.tf", "# net v2\n");
    {
        var sel = try fx.run("", req);
        defer sel.deinit();
        try expectStrings(&.{
            "//stacks/projects/billing/aws/prod:plan",
            "//stacks/projects/ledger/aws/prod:plan",
        }, sel.labels);
        try std.testing.expect(sel.affected.?.global_input == null);
        try std.testing.expect(sel.graph != null);
    }

    try fx.write("stacks/projects/ledger/aws/dev/BUILD.kdl", "stack \"plan\" {\n    srcs \"main.tf\"\n    region \"us-east-1\"\n}\n");
    try fx.expectLabels(req, &.{
        "//stacks/projects/billing/aws/prod:plan",
        "//stacks/projects/ledger/aws/dev:plan",
        "//stacks/projects/ledger/aws/prod:plan",
    });

    try fx.write("mise.toml", "[tools]\n");
    var sel = try fx.run("", req);
    defer sel.deinit();
    try std.testing.expectEqualStrings("mise.toml", sel.affected.?.global_input.?);
    try std.testing.expectEqual(@as(usize, 4), sel.labels.len);
}

test "--provides reads the overlay's declaration of an overridden or added rule" {
    var fx = try Fixture.create();
    defer fx.deinit();
    try fx.write("WORKSPACE.kdl", "workspace \"t\"\nrules_dir \"rules\"\nrules_overlay \"overlay\" {\n    override \"stack\"\n}\ntags {\n    tag \"slow\"\n    key \"owner\"\n    key \"env\" \"dev\" \"prod\"\n    key \"project\"\n    derive \"stacks/projects/{project}/aws/{env}\"\n}\n");
    try fx.tmp.dir.createDirPath(std.testing.io, "overlay");
    try fx.write("overlay/stack.zig", "pub const declared_providers = .{\"DefaultInfo\", \"PublishInfo\"};\n");
    try fx.write("overlay/smoke.zig", "pub const declared_providers = .{\"DefaultInfo\", \"PublishInfo\"};\n");
    try fx.write("modules/net/BUILD.kdl", "module \"mod\" {\n    srcs \"main.tf\"\n}\nsmoke \"smoke\" {}\n");
    try fx.expectLabels(.{ .patterns = &.{ "//stacks/projects/billing/...", "//modules/..." }, .providers = &.{"PublishInfo"} }, &.{
        "//modules/net:smoke",
        "//stacks/projects/billing/aws/prod:plan",
    });
}

test "--affected: an overlay rule file affects only the targets of that rule; an overlay helper module affects everything" {
    var fx = try Fixture.create();
    defer fx.deinit();
    try fx.write("WORKSPACE.kdl", "workspace \"t\"\nrules_dir \"rules\"\nrules_overlay \"overlay\" {\n    override \"stack\"\n}\ntags {\n    tag \"slow\"\n    key \"owner\"\n    key \"env\" \"dev\" \"prod\"\n    key \"project\"\n    derive \"stacks/projects/{project}/aws/{env}\"\n}\n");
    try fx.tmp.dir.createDirPath(std.testing.io, "overlay");
    try fx.write("overlay/stack.zig", "pub const declared_providers = .{\"DefaultInfo\", \"StackInfo\"};\n");
    try fx.write("overlay/extra.zig", "pub const declared_providers = .{\"DefaultInfo\"};\n");
    try fx.write("overlay/Helper.zig", "pub const v = 1;\n");
    try fx.write("overlay/README.md", "# overlay\n");
    if (!try fx.gitInit()) return error.SkipZigTest;
    const req: Request = .{ .patterns = &.{ "//stacks/...", "//modules/..." }, .affected = .{ .base_ref = "HEAD" }, .allow_empty = true };

    try fx.write("overlay/stack.zig", "pub const declared_providers = .{\"DefaultInfo\", \"StackInfo\"};\n\nconst v = 2;\n");
    {
        var sel = try fx.run("", req);
        defer sel.deinit();
        try std.testing.expect(sel.affected.?.global_input == null);
        try expectStrings(&.{
            "//stacks/projects/billing/aws/prod:plan",
            "//stacks/projects/ledger/aws/dev:plan",
            "//stacks/projects/ledger/aws/prod:plan",
        }, sel.labels);
    }
    try fx.write("overlay/stack.zig", "pub const declared_providers = .{\"DefaultInfo\", \"StackInfo\"};\n");

    try fx.write("overlay/extra.zig", "pub const declared_providers = .{\"DefaultInfo\"};\n\nconst v = 2;\n");
    try fx.write("overlay/README.md", "# overlay v2\n");
    try fx.expectLabels(req, &.{});

    try fx.write("overlay/Helper.zig", "pub const v = 2;\n");
    {
        var sel = try fx.run("", req);
        defer sel.deinit();
        try std.testing.expectEqualStrings("overlay/Helper.zig", sel.affected.?.global_input.?);
        var all = try fx.run("", .{ .patterns = req.patterns, .allow_empty = true });
        defer all.deinit();
        try expectStrings(all.labels, sel.labels);
    }
}

test "--affected: under rules_dir only top-level .zig rules, the Zig rule library's sources and scripts/ mark everything; other files there are package sources" {
    var fx = try Fixture.create();
    defer fx.deinit();
    try fx.write("rules/BUILD.kdl", "check \"test\" {\n    srcs \"README.md\" \"stack.test.mjs\"\n}\n");
    try fx.write("rules/README.md", "# rules\n");
    try fx.write("rules/CHANGELOG.md", "# changelog\n");
    try fx.write("rules/stack.test.mjs", "// v1\n");
    try fx.write("rules/genrule.zig", "pub const declared_providers = .{\"DefaultInfo\"};\n");
    try fx.tmp.dir.deleteTree(std.testing.io, "rules/sindri-rule");
    try fx.tmp.dir.createDirPath(std.testing.io, "libs/zig/sindri-rule/src");
    try fx.write("libs/zig/sindri-rule/src/root.zig", "const v = 1;\n");
    try fx.write("libs/zig/sindri-rule/src/protocol.zig", wat_fixture.zig_protocol_source);
    try fx.write("libs/zig/sindri-rule/README.md", "# sindri-rule\n");
    try fx.tmp.dir.symLink(std.testing.io, "../libs/zig/sindri-rule", "rules/sindri-rule", .{ .is_directory = true });
    try fx.tmp.dir.createDirPath(std.testing.io, "rules/testdata");
    try fx.write("rules/testdata/fixture.zig", "const v = 1;\n");
    if (!try fx.gitInit()) return error.SkipZigTest;
    const req: Request = .{ .patterns = &.{ "//stacks/...", "//rules/..." }, .affected = .{ .base_ref = "HEAD" }, .allow_empty = true };

    try fx.write("rules/CHANGELOG.md", "# changelog v2\n");
    try fx.expectLabels(req, &.{});

    for ([_][]const u8{ "rules/README.md", "rules/stack.test.mjs" }) |path| {
        const original = try fx.tmp.dir.readFileAlloc(std.testing.io, path, std.testing.allocator, .limited(4096));
        defer std.testing.allocator.free(original);
        try fx.write(path, "v2\n");
        {
            var sel = try fx.run("", req);
            defer sel.deinit();
            try std.testing.expect(sel.affected.?.global_input == null);
            try expectStrings(&.{"//rules:test"}, sel.labels);
        }
        try fx.write(path, original);
    }

    try fx.tmp.dir.createDirPath(std.testing.io, "rules/scripts");
    try fx.write("rules/scripts/helper.ts", "export {};\n");
    {
        var sel = try fx.run("", req);
        defer sel.deinit();
        try std.testing.expectEqualStrings("rules/scripts/helper.ts", sel.affected.?.global_input.?);
        try std.testing.expectEqual(@as(usize, 5), sel.labels.len);
    }
    try fx.tmp.dir.deleteTree(std.testing.io, "rules/scripts");

    try fx.write("rules/testdata/fixture.zig", "const v = 2;\n");
    try fx.expectLabels(req, &.{});

    try fx.write("libs/zig/sindri-rule/README.md", "# sindri-rule v2\n");
    try fx.expectLabels(req, &.{});

    for ([_][]const u8{ "rules/genrule.zig", "libs/zig/sindri-rule/src/root.zig" }) |path| {
        const original = try fx.tmp.dir.readFileAlloc(std.testing.io, path, std.testing.allocator, .limited(4096));
        defer std.testing.allocator.free(original);
        try fx.write(path, "const v = 2;\n");
        {
            var sel = try fx.run("", req);
            defer sel.deinit();
            try std.testing.expectEqualStrings(path, sel.affected.?.global_input.?);
            try std.testing.expectEqual(@as(usize, 5), sel.labels.len);
        }
        try fx.write(path, original);
    }

    try fx.write("rules/serve.zig", "pub const declared_providers = .{\"DefaultInfo\", \"ServeInfo\"};\n\n");
    {
        var sel = try fx.run("", req);
        defer sel.deinit();
        try std.testing.expectEqualStrings("rules/serve.zig", sel.affected.?.global_input.?);
        try std.testing.expectEqual(@as(usize, 5), sel.labels.len);
    }
}

test "the rules' global inputs cover top-level Zig rules and the Zig rule library's sources, not other files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const patterns = try rulesGlobalInputs(arena.allocator(), "tools/rules/");
    const global = [_][]const u8{ "tools/rules/genrule.zig", "tools/rules/sindri-rule/src/json.zig", "tools/rules/sindri-rule/src/templates/main.go", "tools/rules/sindri-rule", "tools/rules/scripts/helper.ts" };
    for (global) |path| try std.testing.expectEqualStrings(path, affected_mod.firstGlobalInput(&.{.{ .path = path, .kind = .modified }}, &patterns).?);
    for ([_][]const u8{ "tools/rules/testdata/fixture.zig", "tools/rules/platform/host.zig", "tools/rules/x/y.roc", "tools/genrule.zig", "tools/rules/sindri-rule/README.md", "tools/rules/sindri-rule/build.zig", "tools/rules/sindri-rule/CHANGELOG.md" }) |path|
        try std.testing.expect(affected_mod.firstGlobalInput(&.{.{ .path = path, .kind = .modified }}, &patterns) == null);
}

test "--affected fails loudly when the base ref does not exist" {
    var fx = try Fixture.create();
    defer fx.deinit();
    if (!try fx.gitInit()) return error.SkipZigTest;
    try std.testing.expectError(error.GitFailed, fx.run("", .{ .patterns = &.{"//stacks/..."}, .affected = .{ .base_ref = "origin/does-not-exist" } }));
}

test "--affected: an unclaimed bun.lock or package.json is an ordinary input that affects every target reading it, even when its plugin is declared" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const lock =
        \\{
        \\  "lockfileVersion": 1,
        \\  "workspaces": {
        \\    "": { "name": "root" },
        \\    "apps/a": { "name": "a", "dependencies": { "ms": "^2" } },
        \\    "apps/b": { "name": "b" },
        \\  },
        \\  "packages": {
        \\    "ms": ["ms@2.1.3", "", {}, "sha512-ms"],
        \\  },
        \\}
        \\
    ;
    const files = [_][2][]const u8{
        .{ "WORKSPACE.kdl", "workspace \"t\"\nrules_dir \"rules\"\nplugin \"typescript\" wasm=\"tools/plugin-typescript.wasm\"\n" },
        .{ "rules/sindri-rule/src/protocol.zig", wat_fixture.zig_protocol_source },
        .{
            "BUILD.kdl",
            \\lib "bun-workspace" {
            \\    srcs "package.json" "bun.lock"
            \\}
            \\lib "install" {
            \\    srcs "package.json" "bun.lock"
            \\}
            \\
        },
        .{ "package.json", "{ \"name\": \"root\", \"workspaces\": [\"apps/*\"] }\n" },
        .{ "bun.lock", lock },
        .{ "apps/a/BUILD.kdl", "test_rule \"test\" {\n    deps \"//:bun-workspace\"\n}\n" },
        .{ "apps/b/BUILD.kdl", "test_rule \"test\" {\n    deps \"//:bun-workspace\"\n}\n" },
        .{ "libs/zig/k/BUILD.kdl", "zig_test \"test\" {\n    srcs \"k.zig\"\n}\n" },
        .{ "libs/zig/k/k.zig", "test {}\n" },
    };
    for (files) |f| {
        if (Io.Dir.path.dirname(f[0])) |d| try fx.tmp.dir.createDirPath(std.testing.io, d);
        try fx.write(f[0], f[1]);
    }
    if (!try fx.gitInit()) return error.SkipZigTest;
    const req: Request = .{ .patterns = &.{ "//:all", "//apps/...", "//libs/..." }, .affected = .{ .base_ref = "HEAD" }, .allow_empty = true };
    const readers: []const []const u8 = &.{ "//:bun-workspace", "//:install", "//apps/a:test", "//apps/b:test" };

    const added = try std.mem.replaceOwned(u8, std.testing.allocator, lock, "\"name\": \"b\" }", "\"name\": \"b\", \"dependencies\": { \"ms\": \"^2\" } }");
    defer std.testing.allocator.free(added);
    try fx.write("bun.lock", added);
    {
        var sel = try fx.run("", req);
        defer sel.deinit();
        try expectStrings(readers, sel.labels);
        try std.testing.expect(sel.affected.?.global_input == null);
        try std.testing.expectEqual(@as(usize, 0), sel.affected.?.plugin_inputs.len);
    }

    try fx.write("bun.lock", "<<<<<<< HEAD\n");
    {
        var sel = try fx.run("", req);
        defer sel.deinit();
        try expectStrings(readers, sel.labels);
        try std.testing.expect(sel.affected.?.global_input == null);
    }

    try fx.write("bun.lock", lock);
    try fx.write("package.json", "{\n  \"workspaces\": [\"apps/*\"],\n  \"name\": \"root\"\n}\n");
    try fx.expectLabels(req, readers);
}

test "--affected always selects the targets whose rule declares WorkspaceInfo, and their dependents" {
    var fx = try Fixture.create();
    defer fx.deinit();
    try fx.tmp.dir.createDirPath(std.testing.io, "tree");
    try fx.write("rules/whole_tree.zig", "pub const declared_providers = .{\"DefaultInfo\", \"CheckInfo\", \"WorkspaceInfo\"};\n");
    try fx.write("tree/BUILD.kdl", "whole_tree \"lint\" {}\nmodule \"after-lint\" {\n    deps \":lint\"\n}\nmodule \"other\" {}\n");
    if (!try fx.gitInit()) return error.SkipZigTest;
    const req: Request = .{ .patterns = &.{ "//tree/...", "//modules/..." }, .affected = .{ .base_ref = "HEAD" } };

    {
        var sel = try fx.run("", req);
        defer sel.deinit();
        try expectStrings(&.{ "//tree:after-lint", "//tree:lint" }, sel.labels);
        try expectStrings(&.{"//tree:lint"}, sel.affected.?.workspace_targets);
        try std.testing.expect(sel.stats.rule_declarations_read > 0);
    }

    try fx.write("modules/net/main.tf", "# net v2\n");
    try fx.expectLabels(req, &.{ "//modules/net:mod", "//tree:after-lint", "//tree:lint" });
}

test "--affected: a deleted file a cross-package srcs glob matched selects that target" {
    var fx = try Fixture.create();
    defer fx.deinit();
    try fx.write("BUILD.kdl",
        \\module "stacks-check" {
        \\    srcs {
        \\        glob "stacks/*/*/*/*/*" {
        \\            exclude "**/README.md"
        \\        }
        \\    }
        \\}
        \\
    );
    try fx.write("stacks/projects/ledger/aws/dev/extra.tf", "# extra\n");
    try fx.write("stacks/projects/ledger/aws/dev/README.md", "# dev\n");
    if (!try fx.gitInit()) return error.SkipZigTest;
    const req: Request = .{ .patterns = &.{ "//:stacks-check", "//stacks/projects/billing/..." }, .affected = .{ .base_ref = "HEAD" }, .allow_empty = true };

    try fx.tmp.dir.deleteFile(std.testing.io, "stacks/projects/ledger/aws/dev/README.md");
    try fx.expectLabels(req, &.{});

    try fx.tmp.dir.createDirPath(std.testing.io, "stacks/projects/ledger/aws/dev/old");
    try fx.write("stacks/projects/ledger/aws/dev/old/extra.tf", "# extra\n");
    try fx.tmp.dir.deleteFile(std.testing.io, "stacks/projects/ledger/aws/dev/extra.tf");
    try fx.expectLabels(req, &.{"//:stacks-check"});
}

test "--affected: a deleted file whose directory became a file finds its package" {
    var fx = try Fixture.create();
    defer fx.deinit();
    try fx.write("modules/net/BUILD.kdl", "module \"mod\" {\n    srcs \"main.tf\" \"sub/extra.tf\"\n}\n");
    try fx.tmp.dir.createDirPath(std.testing.io, "modules/net/sub");
    try fx.write("modules/net/sub/extra.tf", "# extra\n");
    if (!try fx.gitInit()) return error.SkipZigTest;

    try fx.tmp.dir.deleteTree(std.testing.io, "modules/net/sub");
    try fx.write("modules/net/sub", "# now a file\n");
    try fx.expectLabels(.{ .patterns = &.{ "//modules/...", "//stacks/..." }, .affected = .{ .base_ref = "HEAD" } }, &.{
        "//modules/net:mod",
        "//stacks/projects/billing/aws/prod:plan",
        "//stacks/projects/ledger/aws/prod:plan",
    });
}

test "--affected: a change of the rules pin marks everything, and an override marks everything" {
    var fx = try Fixture.create();
    defer fx.deinit();
    const pin = "workspace \"t\"\nrules {{\n    http_archive url=\"http://127.0.0.1:1/rules.tar.gz\" sha256=\"{s}\"\n}}\ntags {{\n    tag \"slow\"\n    key \"owner\"\n    key \"env\" \"dev\" \"prod\"\n    key \"project\"\n    derive \"stacks/projects/{{project}}/aws/{{env}}\"\n}}\n";
    var buf: [1024]u8 = undefined;
    try fx.write("WORKSPACE.kdl", try std.fmt.bufPrint(&buf, pin, .{&@as([64]u8, @splat('a'))}));
    if (!try fx.gitInit()) return error.SkipZigTest;
    const req: Request = .{ .patterns = &.{"//stacks/..."}, .affected = .{ .base_ref = "HEAD" } };

    var rules = rules_source.Resolver.init(std.testing.allocator, fx.root, null, .{ .path = "rules", .origin = rules_source.override_env });
    defer rules.deinit();
    {
        var with_override = req;
        with_override.rules = &rules;
        var sel = try fx.run("", with_override);
        defer sel.deinit();
        try std.testing.expectEqualStrings(rules_source.override_env, sel.affected.?.global_input.?);
        try std.testing.expectEqual(@as(usize, 4), sel.labels.len);
    }

    const io = std.testing.io;
    const tree = ".sindri/rules/" ++ @as([64]u8, @splat('b'));
    try fx.tmp.dir.createDirPath(io, tree);
    try wat_fixture.writeRuleProtocol(io, fx.tmp.dir, tree);
    for ([_][]const u8{ "module", "stack", "publish", "serve", "check" }) |rule| {
        var src_buf: [64]u8 = undefined;
        var dst_buf: [128]u8 = undefined;
        const data = try fx.tmp.dir.readFileAlloc(io, try std.fmt.bufPrint(&src_buf, "rules/{s}.zig", .{rule}), std.testing.allocator, .limited(4096));
        defer std.testing.allocator.free(data);
        try fx.write(try std.fmt.bufPrint(&dst_buf, tree ++ "/{s}.zig", .{rule}), data);
    }
    {
        var installed = try fx.tmp.dir.openDir(io, tree, .{ .iterate = true });
        defer installed.close(io);
        try @import("externals.zig").finishTemp(io, installed, &@as([64]u8, @splat('b')), true);
    }
    try @import("externals.zig").seal(io, fx.tmp.dir, tree, tree ++ "/" ++ @import("externals.zig").marker_name);
    defer @import("externals.zig").deleteTreeForce(io, fx.tmp.dir, ".sindri/rules");
    try fx.write("WORKSPACE.kdl", try std.fmt.bufPrint(&buf, pin, .{&@as([64]u8, @splat('b'))}));
    var sel = try fx.run("", req);
    defer sel.deinit();
    try std.testing.expectEqualStrings("WORKSPACE.kdl", sel.affected.?.global_input.?);
    try std.testing.expectEqual(@as(usize, 4), sel.labels.len);
}

const affected_fixture = @import("affected_fixture_plugin");

fn affectedPluginFixture(module: []const u8) !Fixture {
    var fx = try Fixture.create();
    errdefer fx.deinit();
    const ws = try std.fmt.allocPrint(std.testing.allocator, "workspace \"t\"\nrules_dir \"rules\"\nplugin \"deps\" wasm=\"{s}\" {{\n    affected \"**/deps.lock\"\n}}\n", .{module});
    defer std.testing.allocator.free(ws);
    const files = [_][2][]const u8{
        .{ "WORKSPACE.kdl", ws },
        .{ "tools/affected.wasm", affected_fixture.wasm },
        .{ "tools/garbage.wasm", "not a wasm module" },
        .{ "rules/sindri-rule/src/protocol.zig", wat_fixture.zig_protocol_source },
        .{ "rules/lib.zig", "pub const declared_providers = .{\"DefaultInfo\"};\n" },
        .{ "rules/fixture_all.zig", "pub const declared_providers = .{\"DefaultInfo\"};\n" },
        .{ "BUILD.kdl", "lib \"lock\" {\n    srcs \"deps.lock\"\n}\nfixture_all \"all\" {\n    srcs \"deps.lock\"\n}\n" },
        .{ "deps.lock", "m1 1\nm2 1\n" },
        .{ "apps/a/BUILD.kdl", "lib \"test\" {\n    deps \"//:lock\"\n}\n" },
        .{ "apps/a/uses.txt", "m1\n" },
        .{ "apps/b/BUILD.kdl", "lib \"test\" {\n    deps \"//:lock\"\n}\n" },
        .{ "apps/b/uses.txt", "m2\n" },
        .{ "apps/c/BUILD.kdl", "deploy \"deploy\" {\n    deps \"//apps/b:test\"\n}\n" },
        .{ "mods/x/BUILD.kdl", "lib \"test\" {\n    srcs \"deps.lock\" \"uses.txt\"\n}\n" },
        .{ "mods/x/deps.lock", "m9 1\n" },
        .{ "mods/x/uses.txt", "m9\n" },
        .{ "mods/y/BUILD.kdl", "lib \"test\" {\n    srcs \"deps.lock\" \"uses.txt\"\n}\n" },
        .{ "mods/y/deps.lock", "m9 1\nm8 1\n" },
        .{ "mods/y/uses.txt", "m9\n" },
        .{ "mods/z/BUILD.kdl", "lib \"test\" {\n    srcs \"uses.txt\" {\n        glob \"*.lock\"\n    }\n}\n" },
        .{ "mods/z/deps.lock", "m9 1\n" },
        .{ "mods/z/uses.txt", "m9\n" },
        .{ "libs/zig/k/BUILD.kdl", "zig_test \"test\" {\n    srcs \"k.zig\"\n}\n" },
        .{ "libs/zig/k/k.zig", "test {}\n" },
    };
    for (files) |f| {
        if (Io.Dir.path.dirname(f[0])) |d| try fx.tmp.dir.createDirPath(std.testing.io, d);
        try fx.write(f[0], f[1]);
    }
    return fx;
}

const plugin_req: Request = .{ .patterns = &.{ "//:all", "//apps/...", "//libs/...", "//mods/..." }, .affected = .{ .base_ref = "HEAD" }, .allow_empty = true };

test "--affected: a plugin narrows a lockfile change to the targets of the packages that use the changed module" {
    var fx = try affectedPluginFixture("tools/affected.wasm");
    defer fx.deinit();
    if (!try fx.gitInit()) return error.SkipZigTest;

    try fx.write("deps.lock", "m1 1\nm2 2\n");
    {
        var sel = try fx.run("", plugin_req);
        defer sel.deinit();
        try expectStrings(&.{ "//:all", "//apps/b:test", "//apps/c:deploy" }, sel.labels);
        const aff = sel.affected.?;
        try std.testing.expect(aff.global_input == null);
        try std.testing.expectEqual(@as(usize, 1), aff.plugin_inputs.len);
        const pi = aff.plugin_inputs[0];
        try std.testing.expectEqualStrings("deps", pi.plugin);
        try expectStrings(&.{"deps.lock"}, pi.files);
        try expectStrings(&.{"apps/b"}, pi.packages);
        try expectStrings(&.{"//:all"}, pi.named_targets);
        try expectStrings(&.{ "//:all", "//apps/b:test", "//apps/c:deploy" }, pi.targets);
        try std.testing.expect(pi.fallback == null);
    }

    try fx.write("deps.lock", "m2 1\nm1 1\n");
    try fx.expectLabels(plugin_req, &.{"//:all"});

    try fx.write("deps.lock", "m1 1\nm2 1\n");
    try fx.write("apps/a/uses.txt", "m1\nm2\n");
    try fx.expectLabels(plugin_req, &.{});
}

test "--affected: a plugin error, an unparsable lockfile or a trap falls back to every target that reads the file" {
    var fx = try affectedPluginFixture("tools/affected.wasm");
    defer fx.deinit();
    if (!try fx.gitInit()) return error.SkipZigTest;
    const readers = [_][]const u8{ "//:all", "//:lock", "//apps/a:test", "//apps/b:test", "//apps/c:deploy" };

    const cases = [_]struct { lock: []const u8, why: []const u8 }{
        .{ .lock = "m1 1\nm2\n", .why = "the plugin failed: cannot parse deps.lock" },
        .{ .lock = "m1 2\nglobal the format changed\n", .why = "the format changed" },
        .{ .lock = "trap\n", .why = "sindri_affected failed" },
    };
    for (cases) |c| {
        try fx.write("deps.lock", c.lock);
        var sel = try fx.run("", plugin_req);
        defer sel.deinit();
        try expectStrings(&readers, sel.labels);
        const pi = sel.affected.?.plugin_inputs[0];
        try std.testing.expect(std.mem.find(u8, pi.fallback.?, c.why) != null);
        try std.testing.expectEqual(@as(usize, 0), pi.targets.len);
    }
}

test "--affected loads no plugin unless a file it claims changed, and falls back when it cannot load one" {
    var fx = try affectedPluginFixture("tools/garbage.wasm");
    defer fx.deinit();
    if (!try fx.gitInit()) return error.SkipZigTest;

    try fx.write("libs/zig/k/k.zig", "test { _ = 1; }\n");
    {
        var sel = try fx.run("", plugin_req);
        defer sel.deinit();
        try expectStrings(&.{"//libs/zig/k:test"}, sel.labels);
        try std.testing.expectEqual(@as(usize, 0), sel.affected.?.plugin_inputs.len);
    }

    try fx.write("mods/y/deps.lock", "m9 2\nm8 1\n");
    {
        var sel = try fx.run("", plugin_req);
        defer sel.deinit();
        try expectStrings(&.{ "//libs/zig/k:test", "//mods/y:test" }, sel.labels);
        try std.testing.expect(sel.affected.?.plugin_inputs[0].fallback != null);
    }

    try fx.write("WORKSPACE.kdl", "workspace \"t\"\nrules_dir \"rules\"\nplugin \"deps\" wasm=\"//tools:plugin\" {\n    affected \"**/deps.lock\"\n}\n");
    if (!try fx.gitInit()) return error.SkipZigTest;
    try fx.write("mods/y/deps.lock", "m9 3\nm8 1\n");
    {
        var sel = try fx.run("", plugin_req);
        defer sel.deinit();
        try expectStrings(&.{"//mods/y:test"}, sel.labels);
        try std.testing.expectEqualStrings("cannot build //tools:plugin here", sel.affected.?.plugin_inputs[0].fallback.?);
    }
}

test "--affected builds a plugin named by a label only when a file it claims changed, and narrows with the built module" {
    var fx = try affectedPluginFixture("//tools:plugin");
    defer fx.deinit();
    if (!try fx.gitInit()) return error.SkipZigTest;

    const Builder = struct {
        calls: usize = 0,
        labels: std.ArrayList(u8) = .empty,
        fn build(ctx: *anyopaque, a: std.mem.Allocator, labels: []const []const u8, _: ?*Diagnostic) anyerror![]const []const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            const paths = try a.alloc([]const u8, labels.len);
            for (labels, paths) |label, *path| {
                try self.labels.print(std.testing.allocator, "{s};", .{label});
                path.* = "tools/affected.wasm";
            }
            return paths;
        }
    };
    var builder: Builder = .{};
    defer builder.labels.deinit(std.testing.allocator);
    var req = plugin_req;
    req.affected = .{ .base_ref = "HEAD", .plugins = .{ .module_builder = .{ .ctx = &builder, .buildFn = Builder.build } } };

    try fx.write("libs/zig/k/k.zig", "test { _ = 1; }\n");
    try fx.expectLabels(req, &.{"//libs/zig/k:test"});
    try std.testing.expectEqual(@as(usize, 0), builder.calls);

    try fx.write("deps.lock", "m1 1\nm2 2\n");
    var sel = try fx.run("", req);
    defer sel.deinit();
    try std.testing.expectEqual(@as(usize, 1), builder.calls);
    try std.testing.expectEqualStrings("//tools:plugin;", builder.labels.items);
    try expectStrings(&.{ "//:all", "//apps/b:test", "//apps/c:deploy", "//libs/zig/k:test" }, sel.labels);
    const pi = sel.affected.?.plugin_inputs[0];
    try std.testing.expect(pi.fallback == null);
    try expectStrings(&.{"apps/b"}, pi.packages);
}

test "--affected: with a lockfile per module, a plugin narrows each change to the packages of that module" {
    var fx = try affectedPluginFixture("tools/affected.wasm");
    defer fx.deinit();
    if (!try fx.gitInit()) return error.SkipZigTest;

    try fx.write("mods/y/deps.lock", "m9 1\nm8 2\n");
    {
        var sel = try fx.run("", plugin_req);
        defer sel.deinit();
        try expectStrings(&.{}, sel.labels);
        try expectStrings(&.{"mods/y/deps.lock"}, sel.affected.?.plugin_inputs[0].files);
    }

    try fx.write("mods/x/deps.lock", "m9 2\n");
    {
        var sel = try fx.run("", plugin_req);
        defer sel.deinit();
        try expectStrings(&.{"//mods/x:test"}, sel.labels);
        const pi = sel.affected.?.plugin_inputs[0];
        try expectStrings(&.{ "mods/x/deps.lock", "mods/y/deps.lock" }, pi.files);
        try expectStrings(&.{"mods/x"}, pi.packages);
    }

    try fx.write("mods/y/deps.lock", "m9 1\nm8 1\n");
    try fx.write("deps.lock", "m1 2\nm2 1\n");
    try fx.expectLabels(plugin_req, &.{ "//:all", "//apps/a:test", "//mods/x:test" });
}

test "--affected: a plugin narrows a deleted claimed file that a target reads through a srcs glob" {
    var fx = try affectedPluginFixture("tools/affected.wasm");
    defer fx.deinit();
    if (!try fx.gitInit()) return error.SkipZigTest;

    try fx.tmp.dir.deleteFile(std.testing.io, "mods/z/deps.lock");
    var sel = try fx.run("", plugin_req);
    defer sel.deinit();
    try expectStrings(&.{"//mods/z:test"}, sel.labels);
    const pi = sel.affected.?.plugin_inputs[0];
    try std.testing.expect(pi.fallback == null);
    try expectStrings(&.{"mods/z"}, pi.packages);
}

fn storePluginFixture(module: []const u8) !Fixture {
    var fx = try Fixture.create();
    errdefer fx.deinit();
    const ws = try std.fmt.allocPrint(std.testing.allocator, "workspace \"t\"\nrules_dir \"rules\"\nplugin \"deps\" wasm=\"{s}\" {{\n    affected \"store.lock\"\n}}\n", .{module});
    defer std.testing.allocator.free(ws);
    const files = [_][2][]const u8{
        .{ "WORKSPACE.kdl", ws },
        .{ "tools/affected.wasm", affected_fixture.wasm },
        .{ "rules/sindri-rule/src/protocol.zig", wat_fixture.zig_protocol_source },
        .{ "rules/lib.zig", "pub const declared_providers = .{\"DefaultInfo\"};\n" },
        .{ "rules/zig_test.zig", "pub const declared_providers = .{\"DefaultInfo\"};\n" },
        .{ "rules/store_def.zig", "pub const declared_providers = .{\"DefaultInfo\", \"StoreInfo\"};\n" },
        .{ "BUILD.kdl", "store_def \"lock\" {\n    srcs \"store.lock\"\n}\n" },
        .{ "store.lock", "app1 1 lib1\nlib1 1 core\ncore 1\nother 1\n" },
        .{ "apps/a/BUILD.kdl", "lib \"test\" {\n    deps \"//:lock\"\n}\n" },
        .{ "apps/a/uses.txt", "app1\n" },
        .{ "apps/b/BUILD.kdl", "lib \"test\" {\n    deps \"//:lock\"\n}\n" },
        .{ "apps/b/uses.txt", "other\n" },
        .{ "libs/zig/k/BUILD.kdl", "zig_test \"test\" {\n    srcs \"k.zig\"\n}\n" },
        .{ "libs/zig/k/k.zig", "test {}\n" },
    };
    for (files) |f| {
        if (Io.Dir.path.dirname(f[0])) |d| try fx.tmp.dir.createDirPath(std.testing.io, d);
        try fx.write(f[0], f[1]);
    }
    return fx;
}

const LockAnalyzer = struct {
    var ctx: u8 = 0;

    fn analyze(_: *anyopaque, a: Allocator, labels: []const []const u8, _: ?*Diagnostic) anyerror![]const ?StoreDef {
        const out = try a.alloc(?StoreDef, labels.len);
        for (labels, out) |label, *def| def.* = if (std.mem.eql(u8, label, "//:lock")) .{ .plugin = "deps", .lockfiles = &.{"store.lock"} } else null;
        return out;
    }

    const analyzer: StoreAnalyzer = .{ .ctx = &ctx, .analyzeFn = analyze };
};

const store_req: Request = .{ .patterns = &.{ "//:lock", "//apps/...", "//libs/..." }, .affected = .{ .base_ref = "HEAD", .plugins = .{ .store_analyzer = LockAnalyzer.analyzer } }, .allow_empty = true };
const store_readers = [_][]const u8{ "//:lock", "//apps/a:test", "//apps/b:test" };

const store_dir_rel = ".sindri/" ++ toolchains_mod.store_dir;

fn fixtureStoreHex(lock: []const u8) [64]u8 {
    var module: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(affected_fixture.wasm, &module, .{});
    var lock_sha: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(lock, &lock_sha, .{});
    const host = toolchains_mod.Platform.host;
    return std.fmt.bytesToHex(toolchains_mod.targetStoreDigest(module, &.{"store.lock"}, &.{lock_sha}, host.os, host.arch), .lower);
}

fn storePath(a: Allocator, lock: []const u8, rel: []const u8) ![]const u8 {
    const hex = fixtureStoreHex(lock);
    return if (rel.len == 0) std.fmt.allocPrint(a, store_dir_rel ++ "/{s}", .{&hex}) else std.fmt.allocPrint(a, store_dir_rel ++ "/{s}/{s}", .{ &hex, rel });
}

fn exists(fx: *Fixture, rel: []const u8) bool {
    fx.tmp.dir.access(std.testing.io, rel, .{}) catch return false;
    return true;
}

fn expectStoreFallback(fx: *Fixture, why: []const u8) !void {
    var sel = try fx.run("", store_req);
    defer sel.deinit();
    try expectStrings(&store_readers, sel.labels);
    const pi = sel.affected.?.plugin_inputs[0];
    errdefer std.debug.print("fallback: {s}\n", .{pi.fallback orelse "(none)"});
    try std.testing.expect(std.mem.find(u8, pi.fallback.?, why) != null);
    try std.testing.expectEqual(@as(usize, 0), pi.targets.len);
}

test "--affected: a plugin follows dependencies through its own store over several read rounds, materialising the store on its first read" {
    var fx = try storePluginFixture("tools/affected.wasm");
    defer fx.deinit();
    defer externals.deleteTreeForce(std.testing.io, fx.tmp.dir, store_dir_rel);
    if (!try fx.gitInit()) return error.SkipZigTest;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lock = "app1 1 lib1\nlib1 1 core\ncore 2\nother 1\n";
    try fx.write("store.lock", lock);
    try std.testing.expect(!exists(&fx, store_dir_rel));
    {
        var sel = try fx.run("", store_req);
        defer sel.deinit();
        try expectStrings(&.{"//apps/a:test"}, sel.labels);
        const pi = sel.affected.?.plugin_inputs[0];
        try std.testing.expect(pi.fallback == null);
        try expectStrings(&.{"apps/a"}, pi.packages);
        try std.testing.expectEqual(@as(u32, 3), pi.rounds);
        try std.testing.expectEqual(@as(usize, 4), pi.store_files);
        try std.testing.expectEqual(@as(usize, "lib1\n".len + "core\n".len), pi.store_bytes);
    }
    try std.testing.expect(exists(&fx, try storePath(a, lock, externals.marker_name)));
    try std.testing.expect(exists(&fx, try storePath(a, lock, "core@2/deps.txt")));

    try fx.write("store.lock", "app1 1 lib1\nlib1 1 core\ncore 1\nother 2\n");
    try fx.expectLabels(store_req, &.{"//apps/b:test"});

    try fx.write("store.lock", "app1 1 lib1\nlib1 1 core\ncore 1\nother 1\nunused 1\n");
    try fx.expectLabels(store_req, &.{});
}

test "--affected: a store file the plugin needs that is missing falls back to every target that reads the lock file" {
    var fx = try storePluginFixture("tools/affected.wasm");
    defer fx.deinit();
    defer externals.deleteTreeForce(std.testing.io, fx.tmp.dir, store_dir_rel);
    if (!try fx.gitInit()) return error.SkipZigTest;

    try fx.write("store.lock", "app1 1 lib1\nlib1 1 core\ncore 2\nother 1\nnostore lib1\n");
    try expectStoreFallback(&fx, "store file lib1@1/*.txt is missing");
}

test "--affected: more read rounds or patterns than the caps allow fall back, naming the cap" {
    var fx = try storePluginFixture("tools/affected.wasm");
    defer fx.deinit();
    defer externals.deleteTreeForce(std.testing.io, fx.tmp.dir, store_dir_rel);
    if (!try fx.gitInit()) return error.SkipZigTest;

    var chain: std.ArrayList(u8) = .empty;
    defer chain.deinit(std.testing.allocator);
    try chain.appendSlice(std.testing.allocator, "app1 1 c0\nother 1\n");
    for (0..70) |i| try chain.print(std.testing.allocator, "c{d} 1 c{d}\n", .{ i, i + 1 });
    try chain.appendSlice(std.testing.allocator, "c70 2\n");
    try fx.write("store.lock", chain.items);
    {
        var sel = try fx.run("", store_req);
        defer sel.deinit();
        try expectStrings(&store_readers, sel.labels);
        const pi = sel.affected.?.plugin_inputs[0];
        try std.testing.expect(std.mem.find(u8, pi.fallback.?, "at most 64 read rounds are allowed") != null);
        try std.testing.expectEqual(@as(u32, affected_plugin.max_read_rounds), pi.rounds);
    }

    try fx.write("store.lock", "wide 4097\napp1 2\n");
    try expectStoreFallback(&fx, "asked to read 4097 store patterns at once; at most 4096 are allowed");
}

test "--affected: a read of an unknown store or a malformed pattern breaks the protocol and touches no store" {
    var fx = try storePluginFixture("tools/affected.wasm");
    defer fx.deinit();
    defer externals.deleteTreeForce(std.testing.io, fx.tmp.dir, store_dir_rel);
    if (!try fx.gitInit()) return error.SkipZigTest;

    const cases = [_]struct { lock: []const u8, why: []const u8 }{
        .{ .lock = "echo other a@1/deps.txt\n", .why = "store \"other\" is not one of the stores it was sent" },
        .{ .lock = "echo //:lock a@1/**/deps.txt\n", .why = "read pattern \"a@1/**/deps.txt\" uses **" },
        .{ .lock = "echo //:lock a@1/../x\n", .why = "has an empty, \".\" or \"..\" segment" },
        .{ .lock = "echo //:lock /etc/passwd\n", .why = "read pattern \"/etc/passwd\" is absolute" },
        .{ .lock = "echo //:lock */deps.txt\n", .why = "has a wildcard outside its last segment" },
    };
    for (cases) |c| {
        try fx.write("store.lock", c.lock);
        try expectStoreFallback(&fx, "broke the affected protocol 3");
        try expectStoreFallback(&fx, c.why);
    }
    try std.testing.expect(!exists(&fx, store_dir_rel));
}

test "--affected: a store already on disk is read as it is, one file per path, without symlinks, directories or its marker" {
    var fx = try storePluginFixture("tools/affected.wasm");
    defer fx.deinit();
    defer externals.deleteTreeForce(std.testing.io, fx.tmp.dir, store_dir_rel);
    if (!try fx.gitInit()) return error.SkipZigTest;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const lock = "echo //:lock a@1/*.txt a@1/deps.txt b@1/deps.txt a@1/sub a@1/link.txt zz/*.txt a@1/*.none top.txt .extracted\n";
    try fx.tmp.dir.createDirPath(io, try storePath(a, lock, "a@1/sub"));
    try fx.write(try storePath(a, lock, "a@1/deps.txt"), "x\n");
    try fx.write(try storePath(a, lock, "a@1/extra.txt"), "y\n");
    try fx.write(try storePath(a, lock, "a@1/sub/inner.txt"), "z\n");
    try fx.write(try storePath(a, lock, "top.txt"), "t\n");
    try fx.tmp.dir.symLink(io, "deps.txt", try storePath(a, lock, "a@1/link.txt"), .{});
    try fx.write(try storePath(a, lock, externals.marker_name), &fixtureStoreHex(lock));
    try fx.write("store.lock", lock);

    var sel = try fx.run("", store_req);
    defer sel.deinit();
    try expectStrings(&store_readers, sel.labels);
    const pi = sel.affected.?.plugin_inputs[0];
    try std.testing.expectEqualStrings(
        "the plugin failed: {\"label\":\"//:lock\",\"files\":[{\"path\":\"a@1/deps.txt\",\"contents\":\"x\\n\"},{\"path\":\"a@1/extra.txt\",\"contents\":\"y\\n\"},{\"path\":\"top.txt\",\"contents\":\"t\\n\"}]," ++
            "\"missing\":[\"b@1/deps.txt\",\"a@1/sub\",\"a@1/link.txt\",\"zz/*.txt\",\".extracted\"]}",
        pi.fallback.?,
    );
    try std.testing.expectEqual(@as(u32, 1), pi.rounds);
    try std.testing.expectEqual(@as(usize, 3), pi.store_files);
}

test "--affected: a store file that is not UTF-8 falls back, naming the file" {
    var fx = try storePluginFixture("tools/affected.wasm");
    defer fx.deinit();
    defer externals.deleteTreeForce(std.testing.io, fx.tmp.dir, store_dir_rel);
    if (!try fx.gitInit()) return error.SkipZigTest;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lock = "echo //:lock a@1/*.bin\n";
    try fx.tmp.dir.createDirPath(std.testing.io, try storePath(a, lock, "a@1"));
    try fx.write(try storePath(a, lock, "a@1/blob.bin"), "\xff\xfe");
    try fx.write(try storePath(a, lock, externals.marker_name), &fixtureStoreHex(lock));
    try fx.write("store.lock", lock);
    try expectStoreFallback(&fx, "store file a@1/blob.bin of store //:lock is not UTF-8 text");
}

test "--affected neither builds a plugin nor creates its store unless a file it claims changed, and keys the store on the built module" {
    var fx = try storePluginFixture("//tools:plugin");
    defer fx.deinit();
    defer externals.deleteTreeForce(std.testing.io, fx.tmp.dir, store_dir_rel);
    if (!try fx.gitInit()) return error.SkipZigTest;

    const Builder = struct {
        calls: usize = 0,
        fn build(ctx: *anyopaque, a: std.mem.Allocator, labels: []const []const u8, _: ?*Diagnostic) anyerror![]const []const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            const paths = try a.alloc([]const u8, labels.len);
            for (paths) |*path| path.* = "tools/affected.wasm";
            return paths;
        }
    };
    var builder: Builder = .{};
    var req = store_req;
    req.affected = .{ .base_ref = "HEAD", .plugins = .{ .module_builder = .{ .ctx = &builder, .buildFn = Builder.build }, .store_analyzer = LockAnalyzer.analyzer } };

    try fx.write("libs/zig/k/k.zig", "test { _ = 1; }\n");
    try fx.write("apps/a/uses.txt", "other\n");
    {
        var sel = try fx.run("", req);
        defer sel.deinit();
        try expectStrings(&.{"//libs/zig/k:test"}, sel.labels);
        try std.testing.expectEqual(@as(usize, 0), sel.affected.?.plugin_inputs.len);
    }
    try std.testing.expectEqual(@as(usize, 0), builder.calls);
    try std.testing.expect(!exists(&fx, store_dir_rel));

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const lock = "app1 1 lib1\nlib1 1 core\ncore 1\nother 2\n";
    try fx.write("store.lock", lock);
    try fx.expectLabels(req, &.{ "//apps/a:test", "//apps/b:test", "//libs/zig/k:test" });
    try std.testing.expectEqual(@as(usize, 1), builder.calls);
    try std.testing.expect(exists(&fx, try storePath(arena.allocator(), lock, externals.marker_name)));
}

test "readWorkspaceFile reads a file or an in-workspace link and refuses one that resolves outside the workspace" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "ws/pkg");
    try tmp.dir.writeFile(io, .{ .sub_path = "secret.txt", .data = "host secret" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/pkg/real.txt", .data = "inside" });
    var ws = try tmp.dir.openDir(io, "ws", .{});
    defer ws.close(io);
    try ws.symLink(io, "../../secret.txt", "pkg/leak.txt", .{});
    try ws.symLink(io, "../..", "pkg/host", .{ .is_directory = true });
    try ws.symLink(io, "..", "pkg/root", .{ .is_directory = true });
    try ws.symLink(io, "real.txt", "pkg/alias.txt", .{});
    const root = try ws.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    for ([_][]const u8{ "pkg/real.txt", "pkg/alias.txt", "pkg/root/pkg/real.txt" }) |rel| {
        const got = try readWorkspaceFile(io, gpa, root, rel, 1024);
        defer gpa.free(got);
        try std.testing.expectEqualStrings("inside", got);
    }
    for ([_][]const u8{ "pkg/leak.txt", "pkg/host/secret.txt", "../secret.txt", "/etc/hosts" }) |rel| {
        try std.testing.expectError(error.FileOutsideWorkspace, readWorkspaceFile(io, gpa, root, rel, 1024));
    }
}

fn targetStoreFixture() !Fixture {
    var fx = try Fixture.create();
    errdefer fx.deinit();
    const files = [_][2][]const u8{
        .{ "WORKSPACE.kdl", "workspace \"t\"\nrules_dir \"rules\"\nplugin \"deps\" wasm=\"tools/affected.wasm\" {\n    affected \"store.lock\" \"store.work\"\n}\n" },
        .{ "tools/affected.wasm", affected_fixture.wasm },
        .{ "rules/sindri-rule/src/protocol.zig", wat_fixture.zig_protocol_source },
        .{ "rules/lib.zig", "pub const declared_providers = .{\"DefaultInfo\"};\n" },
        .{ "rules/store_def.zig", "pub const declared_providers = .{\"DefaultInfo\", \"StoreInfo\"};\n" },
        .{ "BUILD.kdl", "store_def \"lock\" {\n    srcs \"store.lock\" \"store.work\"\n}\nlib \"other\" {\n    srcs \"store.lock\"\n}\n" },
        .{ "store.lock", "app1 1 lib1\nlib1 1 core\ncore 1\nother 1\n" },
        .{ "store.work", "work 1\n" },
        .{ "apps/a/BUILD.kdl", "lib \"test\" {\n    deps \"//:lock\"\n}\n" },
        .{ "apps/a/uses.txt", "app1\n" },
        .{ "apps/b/BUILD.kdl", "lib \"test\" {\n    deps \"//:lock\"\n}\n" },
        .{ "apps/b/uses.txt", "other\n" },
    };
    for (files) |f| {
        if (Io.Dir.path.dirname(f[0])) |d| try fx.tmp.dir.createDirPath(std.testing.io, d);
        try fx.write(f[0], f[1]);
    }
    return fx;
}

const StubAnalyzer = struct {
    asked: std.ArrayList(u8) = .empty,
    plugin: []const u8 = "deps",

    fn analyze(ctx: *anyopaque, a: Allocator, labels: []const []const u8, _: ?*Diagnostic) anyerror![]const ?StoreDef {
        const self: *StubAnalyzer = @ptrCast(@alignCast(ctx));
        const out = try a.alloc(?StoreDef, labels.len);
        for (labels, out) |label, *def| {
            try self.asked.print(std.testing.allocator, "{s};", .{label});
            def.* = if (std.mem.eql(u8, label, "//:lock")) .{ .plugin = self.plugin, .lockfiles = &.{"store.lock"} } else null;
        }
        return out;
    }

    fn request(self: *StubAnalyzer) Request {
        return targetStoreRequest(.{ .ctx = self, .analyzeFn = analyze });
    }
};

fn targetStoreRequest(analyzer: ?StoreAnalyzer) Request {
    return .{ .patterns = &.{ "//:lock", "//:other", "//apps/..." }, .affected = .{ .base_ref = "HEAD", .plugins = .{ .store_analyzer = analyzer } }, .allow_empty = true };
}

fn targetStoreRel(a: Allocator, lock: []const u8, rel: []const u8) ![]const u8 {
    var module: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(affected_fixture.wasm, &module, .{});
    var lock_sha: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(lock, &lock_sha, .{});
    const host = toolchains_mod.Platform.host;
    const hex = std.fmt.bytesToHex(toolchains_mod.targetStoreDigest(module, &.{"store.lock"}, &.{lock_sha}, host.os, host.arch), .lower);
    return std.fmt.allocPrint(a, store_dir_rel ++ "/{s}/{s}", .{ &hex, rel });
}

test "--affected: a changed lock file of a target-defined store is narrowed through that store, which the plugin reads by the target's label" {
    var fx = try targetStoreFixture();
    defer fx.deinit();
    defer externals.deleteTreeForce(std.testing.io, fx.tmp.dir, store_dir_rel);
    if (!try fx.gitInit()) return error.SkipZigTest;
    var analyzer: StubAnalyzer = .{};
    defer analyzer.asked.deinit(std.testing.allocator);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lock = "app1 1 lib1\nlib1 1 core\ncore 1\nother 2\n";
    try fx.write("store.lock", lock);
    var sel = try fx.run("", analyzer.request());
    defer sel.deinit();
    const pi = sel.affected.?.plugin_inputs[0];
    errdefer std.debug.print("fallback: {s}\n", .{pi.fallback orelse "(none)"});
    try std.testing.expect(pi.fallback == null);
    try expectStrings(&.{"//apps/b:test"}, sel.labels);
    try std.testing.expectEqualStrings("//:lock;", analyzer.asked.items);
    try std.testing.expect(pi.rounds > 0);
    try std.testing.expect(exists(&fx, try targetStoreRel(a, lock, externals.marker_name)));

    try fx.write("store.lock", "echo //:lock top.txt\n");
    var echoed = try fx.run("", analyzer.request());
    defer echoed.deinit();
    try std.testing.expectEqualStrings("the plugin failed: {\"label\":\"//:lock\",\"files\":[],\"missing\":[\"top.txt\"]}", echoed.affected.?.plugin_inputs[0].fallback.?);
}

test "--affected analyses only the store-defining targets that read a changed claimed file, also when that file is not a lock file" {
    var fx = try targetStoreFixture();
    defer fx.deinit();
    defer externals.deleteTreeForce(std.testing.io, fx.tmp.dir, store_dir_rel);
    if (!try fx.gitInit()) return error.SkipZigTest;
    var analyzer: StubAnalyzer = .{};
    defer analyzer.asked.deinit(std.testing.allocator);

    try fx.write("apps/a/uses.txt", "app1\nlib1\n");
    try fx.expectLabels(analyzer.request(), &.{});
    try std.testing.expectEqualStrings("", analyzer.asked.items);

    try fx.write("store.work", "work 2\n");
    var sel = try fx.run("", analyzer.request());
    defer sel.deinit();
    try std.testing.expectEqualStrings("//:lock;", analyzer.asked.items);
    try std.testing.expect(sel.affected.?.plugin_inputs[0].fallback == null);
}

test "--affected falls back to every reader when a target-defined store cannot be learned, and ignores a store of another plugin" {
    var fx = try targetStoreFixture();
    defer fx.deinit();
    defer externals.deleteTreeForce(std.testing.io, fx.tmp.dir, store_dir_rel);
    if (!try fx.gitInit()) return error.SkipZigTest;
    try fx.write("store.lock", "app1 1 lib1\nlib1 1 core\ncore 1\nother 2\n");
    const readers = [_][]const u8{ "//:lock", "//:other", "//apps/a:test", "//apps/b:test" };

    {
        var sel = try fx.run("", targetStoreRequest(null));
        defer sel.deinit();
        try expectStrings(&readers, sel.labels);
        try std.testing.expectEqualStrings("cannot analyse //:lock here to learn the store it defines", sel.affected.?.plugin_inputs[0].fallback.?);
    }

    const Failing = struct {
        fn analyze(_: *anyopaque, _: Allocator, _: []const []const u8, diag: ?*Diagnostic) anyerror![]const ?StoreDef {
            diagnostic.report(diag, "rule for //:lock failed", .{});
            return error.RuleFailed;
        }
    };
    var unused: u8 = 0;
    {
        var sel = try fx.run("", targetStoreRequest(.{ .ctx = &unused, .analyzeFn = Failing.analyze }));
        defer sel.deinit();
        try expectStrings(&readers, sel.labels);
        try std.testing.expectEqualStrings("rule for //:lock failed", sel.affected.?.plugin_inputs[0].fallback.?);
    }

    var other: StubAnalyzer = .{ .plugin = "rust" };
    defer other.asked.deinit(std.testing.allocator);
    var sel = try fx.run("", other.request());
    defer sel.deinit();
    try std.testing.expectEqualStrings("//:lock;", other.asked.items);
    try std.testing.expect(!exists(&fx, store_dir_rel));
}
