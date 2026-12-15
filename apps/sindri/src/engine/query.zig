const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const qe = @import("query_expr.zig");
const qg = @import("query_graph.zig");
const selection = @import("selection.zig");
const graph_mod = @import("graph.zig");
const select_mod = @import("../loader/select.zig");
const workspace_mod = @import("../loader/workspace.zig");
const tags_mod = @import("../loader/target_tags.zig");
const pattern_mod = @import("../loader/pattern.zig");
const path_mod = @import("../loader/path.zig");
const diagnostic = @import("../diagnostic/diagnostic.zig");
const rule_decls = @import("rule_decls.zig");
const wat_fixture = @import("../rule_host/wat_fixture.zig");
const rules_source = @import("rules_source.zig");

pub const isExpression = qe.isExpression;

pub const Request = struct {
    expression: []const u8,
    kinds: []const []const u8 = &.{},
    providers: []const []const u8 = &.{},
    tag_filters: []const []const u8 = &.{},
    excludes: []const []const u8 = &.{},
    affected: ?selection.AffectedRequest = null,
    affected_plugins: selection.AffectedPlugins = .{},
    allow_empty: bool = false,
    want_edges: bool = false,
    rules: ?*rules_source.Resolver = null,
};

pub const Stats = struct {
    selections: usize = 0,
    packages_loaded: usize = 0,
    rule_declarations_read: usize = 0,
};

pub const Result = struct {
    arena: std.heap.ArenaAllocator,
    resolved: ?graph_mod.ResolvedGraph = null,
    preloaded: ?graph_mod.ResolvedGraph = null,
    graph: *const qg.Graph,
    has_edges: bool,
    value: qe.Value,
    labels: []const []const u8,
    stats: Stats = .{},
    plugin_inputs: []const selection.PluginInput = &.{},
    index: selection.IndexStats = .{},

    pub fn deinit(self: *Result) void {
        if (self.resolved) |*r| r.deinit();
        if (self.preloaded) |*p| p.deinit();
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn labelGraph(
        self: *const Result,
        io: Io,
        gpa: Allocator,
        workspace_root: []const u8,
        config: *const select_mod.BuildConfig,
        diag: ?*diagnostic.Diagnostic,
    ) !graph_mod.ResolvedGraph {
        const loaded = if (self.resolved) |*r| r else if (self.preloaded) |*p| p else null;
        if (loaded) |g| {
            if (g.subgraph(gpa, self.labels)) |sub| return sub else |err| if (err != error.TargetNotFound) return err;
        }
        return graph_mod.loadTargetGraphRootsWith(io, gpa, workspace_root, self.labels, config, .{ .diagnostic = diag, .check_visibility = false });
    }
};

pub fn run(
    io: Io,
    gpa: Allocator,
    workspace_root: []const u8,
    cwd_abs: []const u8,
    config: *const select_mod.BuildConfig,
    env: *const std.process.Environ.Map,
    req: Request,
    diag: ?*diagnostic.Diagnostic,
) !Result {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    var own_rules = rules_source.Resolver.init(gpa, workspace_root, null, null);
    defer own_rules.deinit();
    const rules = req.rules orelse &own_rules;

    var failure: qe.Failure = .{};
    var expr = qe.parse(a, req.expression, &failure) catch |err| {
        if (err == error.InvalidQuery) diagnostic.report(diag, "invalid query at column {d}: {s}\n  {s}\n  {s}^", .{
            failure.pos + 1,
            failure.message,
            req.expression,
            try spaces(a, failure.pos),
        });
        return err;
    };
    expr = try applyFlags(a, expr, req);

    var needs: qe.Needs = .{};
    try qe.collect(a, expr, &needs);
    if (req.want_edges) needs.graph = true;

    if (needs.tag_filters.items.len > 0) {
        const ws_source = try Io.Dir.cwd().readFileAlloc(io, try Io.Dir.path.join(a, &.{ workspace_root, path_mod.workspace_filename }), a, .limited(path_mod.max_kdl_bytes));
        var ws_config = try workspace_mod.parseReporting(gpa, ws_source, diag);
        defer ws_config.deinit();
        for (needs.tag_filters.items) |raw| {
            var clauses: std.ArrayList(tags_mod.Clause) = .empty;
            tags_mod.parseFilterInto(a, &clauses, raw) catch |err| {
                diagnostic.report(diag, "invalid tag filter '{s}'", .{raw});
                return err;
            };
            const filter: tags_mod.Filter = .{ .clauses = clauses.items };
            if (tags_mod.firstUndeclaredTerm(filter, &ws_config.tags)) |term| {
                diagnostic.report(diag, "tag filter term '{s}{s}{s}' is not declared in the WORKSPACE.kdl `tags` block", .{ term.key, if (term.value != null) "=" else "", term.value orelse "" });
                return error.UndeclaredTag;
            }
        }
    }

    var scope: std.ArrayList([]const u8) = .empty;
    try scope.appendSlice(a, needs.patterns.items);
    if (needs.affected.items.len > 0) try scope.append(a, "//...");
    var index: selection.PackageIndex = .init(gpa, workspace_root, scope.items);
    defer index.deinit();
    for (needs.affected.items, 0..) |ref, i| {
        if (for (needs.affected.items[0..i]) |prev| {
            if (std.mem.eql(u8, prev orelse "", ref orelse "")) break true;
        } else false) continue;
        try index.prefetchAffected(io, ref, env);
    }

    var stats: Stats = .{};
    var roots: std.ArrayList([]const u8) = .empty;
    var pattern_labels: std.StringHashMapUnmanaged([]const []const u8) = .empty;
    for (needs.patterns.items) |p| {
        if (pattern_labels.contains(p)) continue;
        const ls = try selectLabels(io, gpa, a, workspace_root, cwd_abs, config, env, rules, &index, .{ .patterns = &.{p}, .allow_empty = true, .wildcard_providers = needs.provider_names.items }, diag);
        stats.selections += 1;
        try pattern_labels.put(a, p, ls);
        try roots.appendSlice(a, ls);
    }
    var affected_labels: std.StringHashMapUnmanaged([]const []const u8) = .empty;
    var plugin_inputs: std.ArrayList(selection.PluginInput) = .empty;
    for (needs.affected.items) |ref| {
        const key = ref orelse "";
        if (affected_labels.contains(key)) continue;
        var sel = try selection.select(io, gpa, workspace_root, cwd_abs, config, env, .{
            .affected = .{ .base_ref = ref, .plugins = req.affected_plugins },
            .allow_empty = true,
            .wildcard_providers = needs.provider_names.items,
            .check_visibility = false,
            .rules = rules,
            .index = &index,
        }, diag);
        defer sel.deinit();
        const ls = try dupeStrings(a, sel.labels);
        if (sel.affected) |aff| for (aff.plugin_inputs) |pi| try plugin_inputs.append(a, .{
            .plugin = try a.dupe(u8, pi.plugin),
            .files = try dupeStrings(a, pi.files),
            .packages = try dupeStrings(a, pi.packages),
            .named_targets = try dupeStrings(a, pi.named_targets),
            .targets = try dupeStrings(a, pi.targets),
            .fallback = if (pi.fallback) |f| try a.dupe(u8, f) else null,
            .rounds = pi.rounds,
            .store_files = pi.store_files,
            .store_bytes = pi.store_bytes,
        });
        stats.selections += 1;
        try affected_labels.put(a, key, ls);
        try roots.appendSlice(a, ls);
    }
    var owner_files: std.StringHashMapUnmanaged([]const u8) = .empty;
    if (needs.owner_files.items.len > 0) {
        const cwd_pkg = (try pattern_mod.cwdPackage(a, workspace_root, cwd_abs)) orelse "";
        const owner_providers = try std.mem.concat(a, []const u8, &.{ needs.provider_names.items, &.{ "PublishInfo", "ServeInfo" } });
        for (needs.owner_files.items) |raw| {
            if (owner_files.contains(raw)) continue;
            const path = try workspacePath(a, cwd_pkg, raw) orelse {
                try owner_files.put(a, raw, "");
                continue;
            };
            try owner_files.put(a, raw, path);
            const pkg = try selection.ownerPackage(io, a, workspace_root, path) orelse continue;
            const ls = try selectLabels(io, gpa, a, workspace_root, cwd_abs, config, env, rules, &index, .{
                .patterns = &.{try std.fmt.allocPrint(a, "//{s}:all", .{pkg})},
                .allow_empty = true,
                .wildcard_providers = owner_providers,
            }, diag);
            stats.selections += 1;
            try roots.appendSlice(a, ls);
        }
    }

    var resolved: ?graph_mod.ResolvedGraph = null;
    errdefer if (resolved) |*r| r.deinit();
    var has_edges = false;

    var nodes: std.ArrayList(qg.Node) = .empty;
    if (needs.graph and roots.items.len > 0) {
        if (index.graph) |*g| resolved = g.subgraph(gpa, roots.items) catch |err| switch (err) {
            error.TargetNotFound => null,
            else => |e| return e,
        };
        if (resolved == null) {
            resolved = graph_mod.loadTargetGraphRootsWith(io, gpa, workspace_root, roots.items, config, .{ .check_visibility = false }) catch |err| {
                diagnostic.report(diag, "failed to load the dependency graph of the query ({s})", .{@errorName(err)});
                return err;
            };
            index.stats.graph_loads += 1;
        }
        const r = &resolved.?;
        stats.packages_loaded = r.parsed_packages.len;
        try nodes.ensureTotalCapacity(a, r.targets.len);
        for (r.targets) |t| nodes.appendAssumeCapacity(.{
            .label = t.label,
            .package = t.package,
            .srcs = t.srcs,
            .deps = t.deps,
            .rule = t.rule,
            .tags = t.tags,
            .attrs = t.attrs,
        });
        if (needs.providers) {
            const ws_source = try Io.Dir.cwd().readFileAlloc(io, try Io.Dir.path.join(a, &.{ workspace_root, path_mod.workspace_filename }), a, .limited(path_mod.max_kdl_bytes));
            var ws_config = try workspace_mod.parseReporting(gpa, ws_source, diag);
            defer ws_config.deinit();
            var decls = try rule_decls.Cache.openRoot(io, a, workspace_root, try selection.requireRules(io, rules, &ws_config, diag), diag);
            for (nodes.items) |*n| n.providers = try decls.get(io, n.rule, n.label, diag);
            stats.rule_declarations_read = decls.reads;
        }
        has_edges = true;
    } else {
        for (roots.items) |l| try nodes.append(a, .{ .label = l });
    }
    const graph = try a.create(qg.Graph);
    graph.* = try qg.Graph.init(a, nodes.items);

    var pattern_sets: std.StringHashMapUnmanaged(qg.Set) = .empty;
    var pit = pattern_labels.iterator();
    while (pit.next()) |e| try pattern_sets.put(a, e.key_ptr.*, try graph.setOf(a, e.value_ptr.*));
    var affected_sets: std.StringHashMapUnmanaged(qg.Set) = .empty;
    var ait = affected_labels.iterator();
    while (ait.next()) |e| try affected_sets.put(a, e.key_ptr.*, try graph.setOf(a, e.value_ptr.*));

    const value = try qe.eval(a, .{
        .graph = graph,
        .patterns = &pattern_sets,
        .affected = &affected_sets,
        .owner_files = &owner_files,
    }, expr);
    const labels = switch (value) {
        .set => |s| try graph.labels(a, s),
        .path => |p| blk: {
            const out = try a.alloc([]const u8, p.len);
            for (out, p) |*o, i| o.* = graph.nodes[i].label;
            break :blk out;
        },
    };
    if (labels.len == 0 and !req.allow_empty) {
        diagnostic.report(diag, "the query matched no targets (pass --allow-empty to accept an empty result)", .{});
        return error.NoTargetsMatched;
    }
    return .{
        .arena = arena,
        .resolved = resolved,
        .preloaded = if (resolved == null) index.takeGraph() else null,
        .index = index.stats,
        .graph = graph,
        .has_edges = has_edges,
        .value = value,
        .labels = labels,
        .stats = stats,
        .plugin_inputs = plugin_inputs.items,
    };
}

fn workspacePath(a: Allocator, cwd_pkg: []const u8, raw: []const u8) Allocator.Error!?[]const u8 {
    var segs: std.ArrayList([]const u8) = .empty;
    const rooted = std.mem.startsWith(u8, raw, "//");
    if (!rooted) {
        var it = std.mem.tokenizeScalar(u8, cwd_pkg, '/');
        while (it.next()) |seg| try segs.append(a, seg);
    }
    var it = std.mem.tokenizeScalar(u8, if (rooted) raw[2..] else raw, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (segs.pop() == null) return null;
            continue;
        }
        try segs.append(a, seg);
    }
    if (segs.items.len == 0) return null;
    return try std.mem.join(a, "/", segs.items);
}

fn applyFlags(a: Allocator, expr: *const qe.Expr, req: Request) Allocator.Error!*const qe.Expr {
    var e = expr;
    if (req.kinds.len > 0) e = try newExpr(a, .{ .kind = .{ .rules = req.kinds, .x = e } });
    if (req.providers.len > 0) e = try newExpr(a, .{ .provides = .{ .providers = req.providers, .x = e } });
    for (req.tag_filters) |f| e = try newExpr(a, .{ .tags = .{ .filter = f, .x = e } });
    for (req.excludes) |p| e = try newExpr(a, .{ .set_op = .{ .op = .except, .lhs = e, .rhs = try newExpr(a, .{ .pattern = p }) } });
    if (req.affected) |aff| e = try newExpr(a, .{ .set_op = .{ .op = .intersect, .lhs = e, .rhs = try newExpr(a, .{ .affected = aff.base_ref }) } });
    return e;
}

fn newExpr(a: Allocator, e: qe.Expr) Allocator.Error!*const qe.Expr {
    const p = try a.create(qe.Expr);
    p.* = e;
    return p;
}

fn spaces(a: Allocator, n: usize) Allocator.Error![]const u8 {
    const s = try a.alloc(u8, n);
    @memset(s, ' ');
    return s;
}

fn selectLabels(
    io: Io,
    gpa: Allocator,
    a: Allocator,
    workspace_root: []const u8,
    cwd_abs: []const u8,
    config: *const select_mod.BuildConfig,
    env: *const std.process.Environ.Map,
    rules: *rules_source.Resolver,
    index: *selection.PackageIndex,
    req: selection.Request,
    diag: ?*diagnostic.Diagnostic,
) ![]const []const u8 {
    var with_rules = req;
    with_rules.rules = rules;
    with_rules.index = index;
    with_rules.check_visibility = false;
    var sel = try selection.select(io, gpa, workspace_root, cwd_abs, config, env, with_rules, diag);
    defer sel.deinit();
    return dupeStrings(a, sel.labels);
}

fn dupeStrings(a: Allocator, strings: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try a.alloc([]const u8, strings.len);
    for (out, strings) |*o, l| o.* = try a.dupe(u8, l);
    return out;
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
                \\}
                \\visibility {
                \\    allow_deps from="apps/**" to="libs/**"
                \\    allow_deps from="libs/**" to="libs/**"
                \\}
                \\
            },
            .{ "rules/sindri-rule/src/protocol.zig", wat_fixture.zig_protocol_source },
            .{ "rules/lib.zig", "pub const declared_providers = .{\"DefaultInfo\"};\n" },
            .{ "rules/test.zig", "pub const declared_providers = .{\"DefaultInfo\", \"TestInfo\"};\n" },
            .{ "rules/bin.zig", "pub const declared_providers = .{\"DefaultInfo\", \"ExecutableInfo\"};\n" },
            .{ "rules/pub.zig", "pub const declared_providers = .{\"DefaultInfo\", \"PublishInfo\"};\n" },
            .{ "rules/srv.zig", "pub const declared_providers = .{\"DefaultInfo\", \"ServeInfo\"};\n" },
            .{ "libs/base/BUILD.kdl", "lib \"base\" {\n    srcs \"base.c\"\n}\npub \"release\" {\n    deps \":base\"\n}\n" },
            .{ "libs/base/base.c", "" },
            .{
                "libs/core/BUILD.kdl",
                \\lib "core" {
                \\    srcs "core.c" "sub/util.c"
                \\    deps "//libs/base:base"
                \\}
                \\test "core-test" {
                \\    tags "slow"
                \\    deps ":core"
                \\}
                \\
            },
            .{ "libs/core/core.c", "" },
            .{ "libs/core/sub/util.c", "" },
            .{ "apps/x/BUILD.kdl", "bin \"x\" {\n    srcs \"main.c\"\n    deps \"//libs/core:core\"\n}\n" },
            .{ "apps/x/main.c", "" },
            .{ "apps/y/BUILD.kdl", "bin \"y\" {\n    deps \"//apps/x:x\"\n}\n" },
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

    fn run(self: *Fixture, cwd_rel: []const u8, req: Request, diag: ?*diagnostic.Diagnostic) !Result {
        const gpa = std.testing.allocator;
        const cwd = if (cwd_rel.len == 0) try gpa.dupe(u8, self.root) else try Io.Dir.path.join(gpa, &.{ self.root, cwd_rel });
        defer gpa.free(cwd);
        return run_(std.testing.io, gpa, self.root, cwd, &self.cfg, &self.env, req, diag);
    }

    fn expect(self: *Fixture, req: Request, expected: []const []const u8) !void {
        var r = try self.run("", req, null);
        defer r.deinit();
        errdefer {
            std.debug.print("query {s}:\n", .{req.expression});
            for (r.labels) |l| std.debug.print("  {s}\n", .{l});
        }
        try std.testing.expectEqual(expected.len, r.labels.len);
        for (expected, r.labels) |e, l| try std.testing.expectEqualStrings(e, l);
    }
};

const run_ = run;

test "graph functions over the loaded graph, with selector flags filtering the result" {
    var fx = try Fixture.create();
    defer fx.deinit();
    try fx.expect(.{ .expression = "rdeps(//..., //libs/base:base)" }, &.{ "//apps/x:x", "//apps/y:y", "//libs/base:base", "//libs/core:core", "//libs/core:core-test" });
    try fx.expect(.{ .expression = "rdeps(//..., //libs/base:base)", .kinds = &.{"bin"}, .excludes = &.{"//apps/y:y"} }, &.{"//apps/x:x"});
    try fx.expect(.{ .expression = "rdeps(//libs/..., //libs/base:base, 1)", .tag_filters = &.{"!slow"} }, &.{ "//libs/base:base", "//libs/core:core" });
    try fx.expect(.{ .expression = "deps(//apps/y:y) ^ //libs/...", .kinds = &.{ "lib", "test" } }, &.{ "//libs/base:base", "//libs/core:core" });
    try fx.expect(.{ .expression = "somepath(//apps/y:y, //libs/base:base)" }, &.{ "//apps/y:y", "//apps/x:x", "//libs/core:core", "//libs/base:base" });
    try fx.expect(.{ .expression = "allpaths(//libs/..., //libs/base:base) - //libs/base:base" }, &.{ "//libs/core:core", "//libs/core:core-test" });
}

test "wildcards reach publish targets only when the query asks for PublishInfo" {
    var fx = try Fixture.create();
    defer fx.deinit();
    try fx.expect(.{ .expression = "//libs/..." }, &.{ "//libs/base:base", "//libs/core:core", "//libs/core:core-test" });
    try fx.expect(.{ .expression = "//libs/base:release" }, &.{"//libs/base:release"});
    try fx.expect(.{ .expression = "//libs/...", .providers = &.{"PublishInfo"} }, &.{"//libs/base:release"});
    try fx.expect(.{ .expression = "provides(PublishInfo, rdeps(//..., //libs/base:base))" }, &.{"//libs/base:release"});
}

test "provides() and --provides keep the targets whose rule declares a provider" {
    var fx = try Fixture.create();
    defer fx.deinit();
    try fx.expect(.{ .expression = "provides(TestInfo, //...)" }, &.{"//libs/core:core-test"});
    try fx.expect(.{ .expression = "rdeps(//..., //libs/base:base)", .providers = &.{ "ExecutableInfo", "TestInfo" }, .excludes = &.{"//apps/y:y"} }, &.{ "//apps/x:x", "//libs/core:core-test" });
    var r = try fx.run("", .{ .expression = "provides(ExecutableInfo, deps(//apps/y:y))" }, null);
    defer r.deinit();
    try std.testing.expectEqual(@as(usize, 2), r.stats.rule_declarations_read);
}

test "plain set operations need no graph; owner resolves paths against the cwd" {
    var fx = try Fixture.create();
    defer fx.deinit();
    {
        var r = try fx.run("", .{ .expression = "//apps/... + //libs/base:base -//apps/y:y" }, null);
        defer r.deinit();
        try std.testing.expect(!r.has_edges);
        try std.testing.expectEqual(@as(usize, 0), r.stats.packages_loaded);
        try std.testing.expectEqual(@as(usize, 2), r.labels.len);
    }
    {
        var r = try fx.run("libs/core", .{ .expression = "owner(sub/util.c) + owner(//libs/base/base.c, //apps/x/missing.c)" }, null);
        defer r.deinit();
        try std.testing.expectEqual(@as(usize, 2), r.labels.len);
        try std.testing.expectEqualStrings("//libs/base:base", r.labels[0]);
        try std.testing.expectEqualStrings("//libs/core:core", r.labels[1]);
    }
}

test "owner reaches publish targets and resolves . and .. segments" {
    var fx = try Fixture.create();
    defer fx.deinit();
    try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "libs/base/BUILD.kdl", .data = "lib \"base\" {\n    srcs \"base.c\"\n}\npub \"release\" {\n    srcs \"base.c\"\n    deps \":base\"\n}\nsrv \"dev\" {\n    srcs \"base.c\"\n}\n" });
    try fx.expect(.{ .expression = "//libs/base/..." }, &.{"//libs/base:base"});
    try fx.expect(.{ .expression = "owner(//libs/base/base.c)" }, &.{ "//libs/base:base", "//libs/base:dev", "//libs/base:release" });
    var r = try fx.run("libs/core", .{ .expression = "owner(./sub/util.c, ../base/./base.c, //apps/x/../x/main.c, ../../../outside.c)" }, null);
    defer r.deinit();
    try std.testing.expectEqual(@as(usize, 5), r.labels.len);
    try std.testing.expectEqualStrings("//apps/x:x", r.labels[0]);
    try std.testing.expectEqualStrings("//libs/base:base", r.labels[1]);
    try std.testing.expectEqualStrings("//libs/base:dev", r.labels[2]);
    try std.testing.expectEqualStrings("//libs/base:release", r.labels[3]);
    try std.testing.expectEqualStrings("//libs/core:core", r.labels[4]);
}

test "an exclusion with nothing before it is an error, not everything but it" {
    var fx = try Fixture.create();
    defer fx.deinit();
    var diag = diagnostic.Diagnostic.init(std.testing.allocator);
    defer diag.deinit();
    try std.testing.expectError(error.InvalidQuery, fx.run("", .{ .expression = "deps(-//apps/y:y)" }, &diag));
    try std.testing.expectEqualStrings(
        \\invalid query at column 6: exclusion '-//apps/y:y' has nothing to subtract from; write '//... -//apps/y:y' for everything but it
        \\  deps(-//apps/y:y)
        \\       ^
    , diag.get().?);
    try std.testing.expectError(error.InvalidQuery, fx.run("", .{ .expression = "//libs/base:base + -//apps/y:y" }, null));
    try fx.expect(.{ .expression = "//apps/... -//apps/y:y" }, &.{"//apps/x:x"});
}

test "errors: syntax, undeclared tags, empty results" {
    var fx = try Fixture.create();
    defer fx.deinit();
    var diag = diagnostic.Diagnostic.init(std.testing.allocator);
    defer diag.deinit();
    try std.testing.expectError(error.InvalidQuery, fx.run("", .{ .expression = "deps(//apps/x:x" }, &diag));
    try std.testing.expectEqualStrings(
        \\invalid query at column 16: expected ')'
        \\  deps(//apps/x:x
        \\                 ^
    , diag.get().?);
    try std.testing.expectError(error.UndeclaredTag, fx.run("", .{ .expression = "tags(fast, //...)" }, null));
    try std.testing.expectError(error.NoTargetsMatched, fx.run("", .{ .expression = "somepath(//libs/base:base, //apps/x:x)" }, null));
    try fx.expect(.{ .expression = "somepath(//libs/base:base, //apps/x:x)", .allow_empty = true }, &.{});
    try std.testing.expectError(error.TargetNotFound, fx.run("", .{ .expression = "deps(//apps/x:nope)" }, null));
}

test "a pattern query with --affected and an affected() expression both report the inputs a plugin narrowed or fell back on" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const files = [_][2][]const u8{
        .{ "WORKSPACE.kdl", "workspace \"t\"\nrules_dir \"rules\"\nplugin \"deps\" wasm=\"tools/affected.wasm\" {\n    affected \"**/deps.lock\"\n}\n" },
        .{ "tools/affected.wasm", @import("affected_fixture_plugin").wasm },
        .{ "rules/sindri-rule/src/protocol.zig", wat_fixture.zig_protocol_source },
        .{ "rules/lib.zig", "pub const declared_providers = .{\"DefaultInfo\"};\n" },
        .{ "BUILD.kdl", "lib \"lock\" {\n    srcs \"deps.lock\"\n}\n" },
        .{ "deps.lock", "m1 1\nm2 1\n" },
        .{ "apps/a/BUILD.kdl", "lib \"test\" {\n    deps \"//:lock\"\n}\n" },
        .{ "apps/a/uses.txt", "m1\n" },
        .{ "apps/b/BUILD.kdl", "lib \"test\" {\n    deps \"//:lock\"\n}\n" },
        .{ "apps/b/uses.txt", "m2\n" },
    };
    for (files) |f| {
        if (Io.Dir.path.dirname(f[0])) |d| try tmp.dir.createDirPath(io, d);
        try tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
    }
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const git = [_][]const []const u8{
        &.{ "git", "init", "-q", "-b", "main" },
        &.{ "git", "add", "-A" },
        &.{ "git", "-c", "user.email=t@t", "-c", "user.name=t", "-c", "commit.gpgsign=false", "commit", "-qm", "init" },
    };
    for (git) |argv| {
        const res = std.process.run(gpa, io, .{ .argv = argv, .cwd = .{ .path = root } }) catch return error.SkipZigTest;
        gpa.free(res.stdout);
        gpa.free(res.stderr);
        if (!res.term.success()) return error.SkipZigTest;
    }
    var cfg = select_mod.BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    const queries = [_]Request{
        .{ .expression = "//...", .affected = .{ .base_ref = "HEAD" }, .allow_empty = true },
        .{ .expression = "affected(HEAD)", .allow_empty = true },
    };

    try tmp.dir.writeFile(io, .{ .sub_path = "deps.lock", .data = "m1 1\nm2 2\n" });
    for (queries) |q| {
        var r = try run_(io, gpa, root, root, &cfg, &env, q, null);
        defer r.deinit();
        try std.testing.expectEqual(@as(usize, 1), r.labels.len);
        try std.testing.expectEqualStrings("//apps/b:test", r.labels[0]);
        try std.testing.expectEqual(@as(usize, 1), r.plugin_inputs.len);
        const pi = r.plugin_inputs[0];
        try std.testing.expectEqualStrings("deps", pi.plugin);
        try std.testing.expectEqual(@as(usize, 1), pi.files.len);
        try std.testing.expectEqualStrings("deps.lock", pi.files[0]);
        try std.testing.expectEqual(@as(usize, 1), pi.packages.len);
        try std.testing.expectEqualStrings("apps/b", pi.packages[0]);
        try std.testing.expect(pi.fallback == null);
    }

    try tmp.dir.writeFile(io, .{ .sub_path = "deps.lock", .data = "m1 1\nm2\n" });
    for (queries) |q| {
        var r = try run_(io, gpa, root, root, &cfg, &env, q, null);
        defer r.deinit();
        try std.testing.expectEqual(@as(usize, 3), r.labels.len);
        try std.testing.expectEqual(@as(usize, 1), r.plugin_inputs.len);
        try std.testing.expect(std.mem.find(u8, r.plugin_inputs[0].fallback.?, "cannot parse deps.lock") != null);
        try std.testing.expectEqual(@as(usize, 0), r.plugin_inputs[0].targets.len);
    }
}

fn expectUnionOfParts(fx: *Fixture, cwd_rel: []const u8, expression: []const u8, parts: []const []const u8) !Result {
    const gpa = std.testing.allocator;
    var want: std.StringArrayHashMapUnmanaged(void) = .empty;
    defer want.deinit(gpa);
    var part_results: std.ArrayList(Result) = .empty;
    defer {
        for (part_results.items) |*r| r.deinit();
        part_results.deinit(gpa);
    }
    for (parts) |part| {
        try part_results.append(gpa, try fx.run(cwd_rel, .{ .expression = part, .allow_empty = true }, null));
        for (part_results.items[part_results.items.len - 1].labels) |l| try want.put(gpa, l, {});
    }
    const keys = want.keys();
    std.mem.sort([]const u8, keys, {}, path_mod.lessThanStr);
    var r = try fx.run(cwd_rel, .{ .expression = expression }, null);
    errdefer r.deinit();
    try std.testing.expectEqual(keys.len, r.labels.len);
    for (keys, r.labels) |e, l| try std.testing.expectEqualStrings(e, l);
    return r;
}

test "an expression's patterns share the index: a pattern inside a wider one is not walked again and each BUILD.kdl is parsed once" {
    var fx = try Fixture.create();
    defer fx.deinit();
    {
        var r = try expectUnionOfParts(&fx, "", "//apps/... + //libs/... + //libs/core:all + //apps/*:all + deps(//apps/y:y)", &.{ "//apps/...", "//libs/...", "//libs/core:all", "//apps/*:all", "deps(//apps/y:y)" });
        defer r.deinit();
        try std.testing.expectEqual(@as(usize, 2), r.index.walks);
        try std.testing.expectEqual(@as(usize, 4), r.index.packages_parsed);
        try std.testing.expectEqual(@as(usize, 1), r.index.graph_loads);
        try std.testing.expectEqual(@as(usize, 5), r.stats.selections);
    }
    {
        var r = try expectUnionOfParts(&fx, "", "//apps/x/... + //apps/... + rdeps(//..., //libs/core:core)", &.{ "//apps/x/...", "//apps/...", "rdeps(//..., //libs/core:core)" });
        defer r.deinit();
        try std.testing.expectEqual(@as(usize, 1), r.index.walks);
        try std.testing.expectEqual(@as(usize, 4), r.index.packages_parsed);
    }
    {
        var r = try expectUnionOfParts(&fx, "libs", "core/... + //libs/... + base:all + //apps/y/...", &.{ "core/...", "//libs/...", "base:all", "//apps/y/..." });
        defer r.deinit();
        try std.testing.expectEqual(@as(usize, 2), r.index.walks);
        try std.testing.expectEqual(@as(usize, 3), r.index.packages_parsed);
    }
    try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "libs/base/BUILD.kdl", .data = "lib \"base\" {\n    srcs \"base.c\"\n}\npub \"release\" {\n    srcs \"base.c\"\n    deps \":base\"\n}\n" });
    {
        var r = try expectUnionOfParts(&fx, "", "//libs/... + owner(//libs/base/base.c)", &.{ "//libs/...", "owner(//libs/base/base.c)" });
        defer r.deinit();
        try std.testing.expectEqual(@as(usize, 2), r.index.packages_parsed);
        try std.testing.expectEqual(@as(usize, 4), r.labels.len);
    }
    {
        var r = try fx.run("", .{ .expression = "//libs/core:all" }, null);
        defer r.deinit();
        try std.testing.expectEqual(@as(usize, 0), r.index.walks);
        try std.testing.expectEqual(@as(usize, 1), r.index.packages_parsed);
    }
}

test "the shared index reports a broken BUILD.kdl to every pattern that reaches it, and none other" {
    var fx = try Fixture.create();
    defer fx.deinit();
    try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "apps/y/BUILD.kdl", .data = "bin \"y\" {\n" });
    try fx.expect(.{ .expression = "//libs/... + //apps/x:all" }, &.{ "//apps/x:x", "//libs/base:base", "//libs/core:core", "//libs/core:core-test" });
    var diag = diagnostic.Diagnostic.init(std.testing.allocator);
    defer diag.deinit();
    try std.testing.expectError(error.UnclosedChildrenBlock, fx.run("", .{ .expression = "//libs/... + //apps/..." }, &diag));
    try std.testing.expect(std.mem.find(u8, diag.get().?, "apps/y") != null);
}

fn graphJson(g: *const graph_mod.ResolvedGraph) ![]u8 {
    var out: Io.Writer.Allocating = .init(std.testing.allocator);
    errdefer out.deinit();
    try g.writeJson(&out.writer, .{ .whitespace = .indent_2 });
    return out.toOwnedSlice();
}

fn expectLoadedGraph(fx: *Fixture, roots: []const []const u8, got: *const graph_mod.ResolvedGraph) !void {
    const gpa = std.testing.allocator;
    var want = try graph_mod.loadTargetGraphRootsWith(std.testing.io, gpa, fx.root, roots, &fx.cfg, .{ .check_visibility = false });
    defer want.deinit();
    const want_json = try graphJson(&want);
    defer gpa.free(want_json);
    const got_json = try graphJson(got);
    defer gpa.free(got_json);
    try std.testing.expectEqualStrings(want_json, got_json);
    try std.testing.expectEqual(want.parsed_packages.len, got.parsed_packages.len);
}

test "affected() loads the graph once, and the query graph and --output=graph are subgraphs of it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx = try Fixture.create();
    defer fx.deinit();
    const git = [_][]const []const u8{
        &.{ "git", "init", "-q", "-b", "main" },
        &.{ "git", "add", "-A" },
        &.{ "git", "-c", "user.email=t@t", "-c", "user.name=t", "-c", "commit.gpgsign=false", "commit", "-qm", "init" },
    };
    for (git) |argv| {
        const res = std.process.run(gpa, io, .{ .argv = argv, .cwd = .{ .path = fx.root } }) catch return error.SkipZigTest;
        gpa.free(res.stdout);
        gpa.free(res.stderr);
        if (!res.term.success()) return error.SkipZigTest;
    }
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "libs/core/core.c", .data = "int core;\n" });

    {
        var r = try expectUnionOfParts(&fx, "", "affected(HEAD) + deps(//apps/x:x) + //libs/base:all + affected(HEAD)", &.{ "affected(HEAD)", "deps(//apps/x:x)", "//libs/base:all" });
        defer r.deinit();
        try std.testing.expectEqual(@as(usize, 1), r.index.walks);
        try std.testing.expectEqual(@as(usize, 4), r.index.packages_parsed);
        try std.testing.expectEqual(@as(usize, 1), r.index.graph_loads);
        try std.testing.expectEqual(@as(usize, 3), r.stats.selections);
        try std.testing.expect(r.preloaded == null);
        try expectLoadedGraph(&fx, r.resolved.?.roots, &r.resolved.?);
        try std.testing.expectEqual(r.resolved.?.parsed_packages.len, r.stats.packages_loaded);

        try fx.tmp.dir.deleteFile(io, "apps/y/BUILD.kdl");
        defer fx.tmp.dir.writeFile(io, .{ .sub_path = "apps/y/BUILD.kdl", .data = "bin \"y\" {\n    deps \"//apps/x:x\"\n}\n" }) catch {};
        var out = try r.labelGraph(io, gpa, fx.root, &fx.cfg, null);
        defer out.deinit();
        try std.testing.expectEqual(r.labels.len, out.roots.len);
        for (r.labels, out.roots) |l, root| try std.testing.expectEqualStrings(l, root);
    }
    {
        var r = try fx.run("", .{ .expression = "affected(HEAD) - //apps/y:y" }, null);
        defer r.deinit();
        try std.testing.expectEqual(@as(usize, 1), r.index.graph_loads);
        try std.testing.expect(r.resolved == null);
        try std.testing.expect(r.preloaded != null);
        var out = try r.labelGraph(io, gpa, fx.root, &fx.cfg, null);
        defer out.deinit();
        try expectLoadedGraph(&fx, r.labels, &out);
    }
    {
        var diag = diagnostic.Diagnostic.init(gpa);
        defer diag.deinit();
        try std.testing.expectError(error.TargetNotFound, fx.run("", .{ .expression = "//apps/x:nope + affected(no-such-ref) + affected(HEAD)" }, &diag));
        try std.testing.expectEqualStrings("target //apps/x:nope not found", diag.get().?);
        var bad_ref = diagnostic.Diagnostic.init(gpa);
        defer bad_ref.deinit();
        if (fx.run("", .{ .expression = "//apps/x:x + affected(no-such-ref) + affected(HEAD)" }, &bad_ref)) |ok| {
            var r = ok;
            r.deinit();
            return error.TestUnexpectedResult;
        } else |_| {}
        try std.testing.expect(std.mem.find(u8, bad_ref.get().?, "no-such-ref") != null);
    }
    {
        var r = try fx.run("", .{ .expression = "affected(HEAD) + //libs/base:release" }, null);
        defer r.deinit();
        var out = try r.labelGraph(io, gpa, fx.root, &fx.cfg, null);
        defer out.deinit();
        try expectLoadedGraph(&fx, r.labels, &out);
    }
}
