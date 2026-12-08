const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const graph_mod = @import("../engine/graph.zig");
const ir = @import("../engine/ir.zig");
const select_mod = @import("../loader/select.zig");
const build_file = @import("../loader/build_file.zig");
const local_cas = @import("../cas/local_cas.zig");
const depset_mod = @import("../depset/depset.zig");
const wasm_host = @import("wasm_host.zig");
const rule_cache = @import("rule_cache.zig");
const wat_fixture = @import("wat_fixture.zig");

const ArtifactId = depset_mod.ArtifactId;
const DepsetStore = depset_mod.DepsetStore;
const ArtifactRegistry = wasm_host.ArtifactRegistry;
const LocalCas = local_cas.LocalCas;
const WasmHost = wasm_host.WasmHost;
const RuleEngine = rule_cache.RuleEngine;
const DepProviders = wasm_host.DepProviders;

const concat_template =
    "{\"depsets\":[{\"direct\":\x01\"src_artifact_ids\":\x02,\"generated\":[],\"transitive\":[\x03]}]," ++
    "\"actions\":[{\"argv\":[\"/bin/sh\",\"-c\",\"cat \\\"$@\\\" > \\\"$0\\\"\"],\"env\":[]," ++
    "\"input_depset\":0,\"outputs\":[\"\x04\"package\":\x02/\x04\"out\":\x02\"],\"platform_properties\":[]}]," ++
    "\"run_spec\":null,\"providers\":[{\"name\":\"DefaultInfo\",\"fields\":[{\"key\":\"files\",\"value\":{\"type\":\"depset\",\"value\":0}}]}]}";

const Stores = struct {
    depsets: DepsetStore,
    artifacts: ArtifactRegistry,

    fn init(gpa: Allocator) Stores {
        return .{ .depsets = DepsetStore.init(gpa), .artifacts = ArtifactRegistry.init(gpa) };
    }

    fn deinit(self: *Stores) void {
        self.artifacts.deinit();
        self.depsets.deinit();
    }
};

fn evaluateGraphBottomUp(
    allocator: Allocator,
    resolved: *const graph_mod.ResolvedGraph,
    engine: *RuleEngine,
    rule_wasm_digest: local_cas.Digest,
    stores: *Stores,
) !std.StringHashMapUnmanaged(ir.RuleOutput) {
    var target_map: std.StringHashMapUnmanaged(*const build_file.Target) = .empty;
    defer target_map.deinit(allocator);
    for (resolved.targets) |*t| try target_map.put(allocator, t.label, t);

    var results: std.StringHashMapUnmanaged(ir.RuleOutput) = .empty;
    errdefer {
        var it = results.valueIterator();
        while (it.next()) |v| v.deinit();
        results.deinit(allocator);
    }

    const EvalCtx = struct {
        alloc: Allocator,
        tmap: *const std.StringHashMapUnmanaged(*const build_file.Target),
        res: *std.StringHashMapUnmanaged(ir.RuleOutput),
        eng: *RuleEngine,
        wasm_digest: local_cas.Digest,
        stores: *Stores,

        fn evalTarget(ctx: *@This(), label: []const u8) anyerror!void {
            if (ctx.res.contains(label)) return;
            const target = ctx.tmap.get(label) orelse return error.TargetNotFound;

            var dep_provs: std.ArrayList(DepProviders) = .empty;
            defer dep_provs.deinit(ctx.alloc);
            for (target.deps) |dep_label| {
                try ctx.evalTarget(dep_label);
                try dep_provs.append(ctx.alloc, .{
                    .label = dep_label,
                    .providers = ctx.res.getPtr(dep_label).?.providers,
                });
            }

            const src_ids = try ctx.alloc.alloc(ArtifactId, target.srcs.len);
            defer ctx.alloc.free(src_ids);
            for (target.srcs, 0..) |src, i| {
                const full = try std.fmt.allocPrint(ctx.alloc, "{s}/{s}", .{ target.package, src });
                defer ctx.alloc.free(full);
                src_ids[i] = try ctx.stores.artifacts.registerSource(full, local_cas.Digest.fromBytes(full), false);
            }

            const out = try ctx.eng.evaluateRule(ctx.wasm_digest, .{
                .label = target.label,
                .package = target.package,
                .name = target.name,
                .rule = target.rule,
                .srcs = target.srcs,
                .src_artifact_ids = src_ids,
                .deps = dep_provs.items,
                .attrs = target.attrs,
            }, &ctx.stores.depsets, &ctx.stores.artifacts, null);
            try ctx.res.put(ctx.alloc, target.label, out);
        }
    };

    var ctx: EvalCtx = .{
        .alloc = allocator,
        .tmap = &target_map,
        .res = &results,
        .eng = engine,
        .wasm_digest = rule_wasm_digest,
        .stores = stores,
    };
    try ctx.evalTarget(resolved.root);
    return results;
}

fn freeResults(gpa: Allocator, results: *std.StringHashMapUnmanaged(ir.RuleOutput)) void {
    var it = results.valueIterator();
    while (it.next()) |v| v.deinit();
    results.deinit(gpa);
}

fn bundleInputPaths(gpa: Allocator, results: *const std.StringHashMapUnmanaged(ir.RuleOutput), stores: *const Stores) ![][]const u8 {
    const app_out = results.get("//apps/demo:bundle").?;
    const ids = try stores.depsets.flatten(gpa, app_out.actions[0].input_depset);
    defer gpa.free(ids);
    const paths = try gpa.alloc([]const u8, ids.len);
    for (ids, 0..) |id, i| paths[i] = stores.artifacts.get(id).?.exec_path;
    return paths;
}

test "2-level libs -> apps concat_files rule via Wasmtime, declared depsets, and memoization" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    try tmp.dir.writeFile(io, .{
        .sub_path = "WORKSPACE.kdl",
        .data =
        \\workspace "roc-host-e2e"
        \\rules_dir "rules"
        \\visibility {
        \\    allow_deps from="apps/**" to="libs/**"
        \\    allow_deps from="libs/**" to="libs/**"
        \\}
        ,
    });
    try tmp.dir.createDirPath(io, "libs/data/part");
    try tmp.dir.writeFile(io, .{ .sub_path = "libs/data/part/a.txt", .data = "hello " });
    try tmp.dir.writeFile(io, .{ .sub_path = "libs/data/part/b.txt", .data = "from lib\n" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "libs/data/part/BUILD.kdl",
        .data =
        \\concat_files "part" {
        \\    srcs "a.txt" "b.txt"
        \\    out "part.concat"
        \\}
        ,
    });
    try tmp.dir.createDirPath(io, "apps/demo");
    try tmp.dir.writeFile(io, .{ .sub_path = "apps/demo/c.txt", .data = "from app\n" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "apps/demo/BUILD.kdl",
        .data =
        \\concat_files "bundle" {
        \\    srcs "c.txt"
        \\    deps "//libs/data/part:part"
        \\    out "bundle.concat"
        \\}
        ,
    });
    try tmp.dir.createDirPath(io, "rules");
    try tmp.dir.writeFile(io, .{ .sub_path = "rules/concat_files.roc", .data = concat_template });
    const rule_roc_path = try Io.Dir.path.join(gpa, &.{ root, "rules/concat_files.roc" });
    defer gpa.free(rule_roc_path);

    var cfg = select_mod.BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    var resolved = try graph_mod.loadTargetGraph(io, gpa, root, "//apps/demo:bundle", &cfg);
    defer resolved.deinit();
    try std.testing.expectEqual(@as(usize, 2), resolved.targets.len);

    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var host = try WasmHost.init(gpa);
    defer host.deinit();
    var engine = try RuleEngine.init(io, gpa, &cas, &host);
    defer engine.deinit();
    var compiler_state: wat_fixture.TemplateCompiler = .{};
    engine.compiler = compiler_state.compiler();

    const rule_wasm_digest = try engine.compileRule(rule_roc_path, null);
    try std.testing.expectEqual(@as(usize, 1), compiler_state.compiles);
    try std.testing.expect(cas.contains(io, rule_wasm_digest));

    var stores1 = Stores.init(gpa);
    defer stores1.deinit();
    var run1 = try evaluateGraphBottomUp(gpa, &resolved, &engine, rule_wasm_digest, &stores1);
    defer freeResults(gpa, &run1);
    try std.testing.expectEqual(@as(usize, 2), engine.stats.eval_misses);
    try std.testing.expectEqual(@as(usize, 0), engine.stats.eval_hits);

    const app_out = run1.get("//apps/demo:bundle").?;
    try std.testing.expectEqualStrings("apps/demo/bundle.concat", app_out.actions[0].outputs[0]);
    try std.testing.expectEqual(app_out.actions[0].input_depset, app_out.findProvider("DefaultInfo").?.getField("files").?.depset);
    const paths1 = try bundleInputPaths(gpa, &run1, &stores1);
    defer gpa.free(paths1);
    try std.testing.expectEqual(@as(usize, 3), paths1.len);
    try std.testing.expectEqualStrings("libs/data/part/a.txt", paths1[0]);
    try std.testing.expectEqualStrings("libs/data/part/b.txt", paths1[1]);
    try std.testing.expectEqualStrings("apps/demo/c.txt", paths1[2]);

    {
        const blob_rel = try Io.Dir.path.join(gpa, &.{ ".sindri", "cas", "blobs", &rule_wasm_digest.toHex() });
        defer gpa.free(blob_rel);
        try tmp.dir.deleteFile(io, blob_rel);
    }

    var stores2 = Stores.init(gpa);
    defer stores2.deinit();
    var run2 = try evaluateGraphBottomUp(gpa, &resolved, &engine, rule_wasm_digest, &stores2);
    defer freeResults(gpa, &run2);
    try std.testing.expectEqual(@as(usize, 2), engine.stats.eval_misses);
    try std.testing.expectEqual(@as(usize, 2), engine.stats.eval_hits);
    try std.testing.expectEqual(stores1.depsets.count(), stores2.depsets.count());
    const paths2 = try bundleInputPaths(gpa, &run2, &stores2);
    defer gpa.free(paths2);
    try std.testing.expectEqual(paths1.len, paths2.len);
    for (paths1, paths2) |p1, p2| try std.testing.expectEqualStrings(p1, p2);
}

fn findRepoFile(io: Io, gpa: Allocator, rel: []const u8) !?[]u8 {
    const start = try Io.Dir.cwd().realPathFileAlloc(io, ".", gpa);
    defer gpa.free(start);
    var dir: []u8 = try gpa.dupe(u8, start);
    while (true) {
        const candidate = try Io.Dir.path.join(gpa, &.{ dir, rel });
        if (Io.Dir.accessAbsolute(io, candidate, .{})) |_| {
            gpa.free(dir);
            return candidate;
        } else |_| gpa.free(candidate);
        const parent = Io.Dir.path.dirname(dir) orelse break;
        if (parent.len == dir.len) break;
        const next = try gpa.dupe(u8, parent);
        gpa.free(dir);
        dir = next;
    }
    gpa.free(dir);
    return null;
}

test "the real genrule.zig compiles with zig and evaluates to its action and DefaultInfo" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const genrule_path = try findRepoFile(io, gpa, "libs/roc/build-rules/genrule.zig") orelse return error.SkipZigTest;
    defer gpa.free(genrule_path);
    const entry_path = try findRepoFile(io, gpa, "libs/zig/sindri-rule/src/entry.zig") orelse return error.SkipZigTest;
    defer gpa.free(entry_path);
    const library = Io.Dir.path.dirname(Io.Dir.path.dirname(entry_path).?).?;
    const zig_bin = std.c.getenv("SINDRI_ZIG");
    const zig: []const u8 = if (zig_bin) |z| (if (std.mem.span(z).len > 0) std.mem.span(z) else "zig") else "zig";

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const genrule_source = try Io.Dir.cwd().readFileAlloc(io, genrule_path, gpa, .limited(1 << 20));
    defer gpa.free(genrule_source);
    try tmp.dir.createDirPath(io, "rules");
    try tmp.dir.writeFile(io, .{ .sub_path = "rules/genrule.zig", .data = genrule_source });
    try tmp.dir.symLink(io, library, "rules/sindri-rule", .{ .is_directory = true });
    const rule_path = try Io.Dir.path.join(gpa, &.{ root, "rules/genrule.zig" });
    defer gpa.free(rule_path);
    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var host = try WasmHost.init(gpa);
    defer host.deinit();
    var engine = try RuleEngine.init(io, gpa, &cas, &host);
    defer engine.deinit();
    engine.zig_bin = zig;

    var diag = @import("../engine/diagnostic.zig").Diagnostic.init(gpa);
    defer diag.deinit();
    const wasm = engine.compileRule(rule_path, &diag) catch |err| switch (err) {
        error.ZigNotFound => return error.SkipZigTest,
        else => {
            std.debug.print("{s}\n", .{diag.get() orelse @errorName(err)});
            return err;
        },
    };
    try std.testing.expectEqual(@as(usize, 1), engine.stats.compile_misses);
    try std.testing.expectEqual(wasm, try engine.compileRule(rule_path, &diag));

    var stores = Stores.init(gpa);
    defer stores.deinit();
    const outs = [_]build_file.AttrValue{.{ .string = "out.txt" }};
    var out = engine.evaluateRule(wasm, .{
        .label = "//apps/demo:gen",
        .package = "apps/demo",
        .name = "gen",
        .rule = "genrule",
        .srcs = &.{},
        .src_artifact_ids = &.{},
        .deps = &.{},
        .attrs = &.{
            .{ .key = "cmd", .value = .{ .string = "echo hi > $0" } },
            .{ .key = "outs", .value = .{ .list = &outs } },
        },
    }, &stores.depsets, &stores.artifacts, &diag) catch |err| {
        std.debug.print("{s}\n", .{diag.get() orelse @errorName(err)});
        return err;
    };
    defer out.deinit();
    try std.testing.expectEqual(@as(usize, 1), out.actions.len);
    const action = out.actions[0];
    try std.testing.expectEqual(@as(usize, 3), action.argv.len);
    try std.testing.expectEqualStrings("echo hi > $0", action.argv[2]);
    try std.testing.expectEqual(@as(usize, 1), action.outputs.len);
    try std.testing.expectEqualStrings("apps/demo/out.txt", action.outputs[0]);
    try std.testing.expectEqual(@as(usize, 1), out.providers.len);
    try std.testing.expectEqualStrings("DefaultInfo", out.providers[0].name);
}
