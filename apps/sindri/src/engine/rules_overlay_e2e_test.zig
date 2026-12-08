const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const select_mod = @import("../loader/select.zig");
const pipeline = @import("pipeline.zig");
const archive_mod = @import("archive.zig");
const rules_source = @import("rules_source.zig");
const externals = @import("externals.zig");
const diagnostic = @import("diagnostic.zig");
const rule_cache = @import("../roc_host/rule_cache.zig");
const workspace_mod = @import("../loader/workspace.zig");
const wat_fixture = @import("../roc_host/wat_fixture.zig");

const BuildConfig = select_mod.BuildConfig;
const testing = std.testing;

fn stampTemplate(comptime env: []const u8) []const u8 {
    return "{\"depsets\":[{\"direct\":\x01\"src_artifact_ids\":\x02,\"generated\":[],\"transitive\":[\x03]}," ++
        "{\"direct\":[],\"generated\":[\"\x04\"package\":\x02/\x04\"outs\":\x02\"],\"transitive\":[]}]," ++
        "\"actions\":[{\"argv\":[\"/bin/sh\",\"-c\",\x01\"cmd\":\x02],\"env\":[{\"key\":\"PATH\",\"value\":\"/usr/bin:/bin\"}" ++ env ++ "]," ++
        "\"input_depset\":0,\"outputs\":[\"\x04\"package\":\x02/\x04\"outs\":\x02\"],\"platform_properties\":[]}]," ++
        "\"run_spec\":null,\"providers\":[{\"name\":\"DefaultInfo\",\"fields\":[{\"key\":\"files\",\"value\":{\"type\":\"depset\",\"value\":1}}]}]}";
}

const base_stamp = wat_fixture.declared("\"DefaultInfo\"", stampTemplate(""));

fn overlayStamp(comptime value: []const u8) []const u8 {
    return wat_fixture.declared("\"DefaultInfo\"", stampTemplate(",{\"key\":\"STAMP\",\"value\":\"" ++ value ++ "\"}"));
}

const genrule_source = wat_fixture.declared("\"DefaultInfo\"", wat_fixture.genrule_template);

const packages =
    \\genrule "lib" {
    \\    srcs "src/a.txt"
    \\    outs "a.built"
    \\    cmd "printf '[A:%s]' \"$(cat libs/a/src/a.txt)\" > libs/a/a.built"
    \\}
    \\stamp "stamp" {
    \\    outs "s.built"
    \\    cmd "printf '[S:%s]' \"${STAMP:-base}\" > libs/a/s.built"
    \\}
    \\extra "extra" {
    \\    outs "e.built"
    \\    cmd "printf '[E:%s]' \"${STAMP:-none}\" > libs/a/e.built"
    \\}
    \\
;

const Fixture = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    store: [:0]u8,
    base_line: []const u8,
    server: ?*Server = null,

    fn init(gpa: Allocator, archive_base: bool) !Fixture {
        const io = testing.io;
        var tmp = testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io, "store");
        try tmp.dir.createDirPath(io, "ws/libs/a/src");
        try tmp.dir.writeFile(io, .{ .sub_path = "ws/libs/a/src/a.txt", .data = "libA" });
        try tmp.dir.writeFile(io, .{ .sub_path = "ws/libs/a/BUILD.kdl", .data = packages });
        var fx: Fixture = .{
            .tmp = tmp,
            .root = try tmp.dir.realPathFileAlloc(io, "ws", gpa),
            .store = try tmp.dir.realPathFileAlloc(io, "store", gpa),
            .base_line = "",
        };
        if (archive_base) {
            const archive = try archive_mod.buildArchive(gpa, .tar_gz, &.{
                .{ .name = "genrule.roc", .data = genrule_source },
                .{ .name = "stamp.roc", .data = base_stamp },
                .{ .name = "platform/Rule.roc", .data = wat_fixture.rule_protocol_source },
                .{ .name = "README.md", .data = "stub rules\n" },
            });
            const server = try gpa.create(Server);
            server.start(archive) catch |err| {
                gpa.destroy(server);
                gpa.free(archive);
                return err;
            };
            fx.server = server;
            var sha: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(archive, &sha, .{});
            fx.base_line = try std.fmt.allocPrint(gpa, "rules {{\n    http_archive url=\"http://127.0.0.1:{d}/sindri-rules.tar.gz\" sha256=\"{s}\"\n}}\n", .{ server.port, &std.fmt.bytesToHex(sha, .lower) });
        } else {
            try wat_fixture.writeRuleProtocol(io, tmp.dir, "ws/rules");
            try tmp.dir.writeFile(io, .{ .sub_path = "ws/rules/genrule.roc", .data = genrule_source });
            try tmp.dir.writeFile(io, .{ .sub_path = "ws/rules/stamp.roc", .data = base_stamp });
            fx.base_line = try gpa.dupe(u8, "rules_dir \"rules\"\n");
        }
        return fx;
    }

    fn deinit(self: *Fixture, gpa: Allocator) void {
        if (self.server) |s| {
            s.stop();
            gpa.free(s.payload);
            gpa.destroy(s);
        }
        var store_dir = self.tmp.dir.openDir(testing.io, "store", .{}) catch unreachable;
        externals.deleteTreeForce(testing.io, store_dir, rules_source.store_subdir);
        store_dir.close(testing.io);
        gpa.free(self.base_line);
        gpa.free(self.root);
        gpa.free(self.store);
        self.tmp.cleanup();
    }

    fn workspace(self: *Fixture, gpa: Allocator, overlay: []const u8) !void {
        const src = try std.fmt.allocPrint(gpa, "workspace \"overlay-fixture\"\n{s}{s}", .{ self.base_line, overlay });
        defer gpa.free(src);
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = "ws/WORKSPACE.kdl", .data = src });
    }

    fn overlayFile(self: *Fixture, name: []const u8, data: []const u8) !void {
        try self.tmp.dir.createDirPath(testing.io, "ws/overlay");
        var dir = try self.tmp.dir.openDir(testing.io, "ws/overlay", .{});
        defer dir.close(testing.io);
        try dir.writeFile(testing.io, .{ .sub_path = name, .data = data });
    }

    fn build(self: *Fixture, gpa: Allocator, labels: []const []const u8, compiler: rule_cache.RuleCompiler, diag: ?*diagnostic.Diagnostic) !pipeline.BuildSummary {
        return self.buildWith(gpa, labels, compiler, diag, .{});
    }

    const BuildExtra = struct { rules: ?*rules_source.Resolver = null, all_rules: bool = false };

    fn buildWith(self: *Fixture, gpa: Allocator, labels: []const []const u8, compiler: rule_cache.RuleCompiler, diag: ?*diagnostic.Diagnostic, extra: BuildExtra) !pipeline.BuildSummary {
        var cfg = BuildConfig.init(gpa, "linux", "x86_64");
        defer cfg.deinit();
        var warn_buf: Io.Writer.Allocating = .init(gpa);
        defer warn_buf.deinit();
        return pipeline.buildTarget(testing.io, gpa, .{
            .workspace_root = self.root,
            .store_root = self.store,
            .rules = extra.rules,
            .all_rules = extra.all_rules,
            .target_labels = labels,
            .config = &cfg,
            .rule_compiler = compiler,
            .max_jobs = 2,
            .diagnostic = diag,
            .warn_writer = &warn_buf.writer,
        });
    }

    fn expectOutput(self: *Fixture, gpa: Allocator, file: []const u8, want: []const u8) !void {
        const path = try std.fmt.allocPrint(gpa, "ws/sindri-out/libs/a/{s}", .{file});
        defer gpa.free(path);
        const got = try self.tmp.dir.readFileAlloc(testing.io, path, gpa, .limited(4096));
        defer gpa.free(got);
        try testing.expectEqualStrings(want, got);
    }

    fn resolve(self: *Fixture, gpa: Allocator, ws: *workspace_mod.WorkspaceConfig, resolver: *rules_source.Resolver, diag: *diagnostic.Diagnostic) !?rules_source.Root {
        const src = try self.tmp.dir.readFileAlloc(testing.io, "ws/WORKSPACE.kdl", gpa, .unlimited);
        defer gpa.free(src);
        ws.* = try workspace_mod.parseReporting(gpa, src, diag);
        resolver.* = rules_source.Resolver.init(gpa, self.root, self.store, null);
        return resolver.root(testing.io, ws, diag);
    }
};

const Server = struct {
    server: Io.net.Server,
    payload: []const u8,
    stopping: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,
    port: u16 = 0,

    fn start(self: *Server, payload: []const u8) !void {
        const io = testing.io;
        const addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        self.* = .{ .server = try addr.listen(io, .{ .reuse_address = true }), .payload = payload };
        self.port = self.server.socket.address.getPort();
        self.thread = try std.Thread.spawn(.{}, loop, .{self});
    }

    fn stop(self: *Server) void {
        const io = testing.io;
        self.stopping.store(true, .release);
        if (Io.net.IpAddress.parseIp4("127.0.0.1", self.port)) |addr| {
            if (addr.connect(io, .{ .mode = .stream })) |s| s.close(io) else |_| {}
        } else |_| {}
        self.thread.join();
        self.server.deinit(io);
    }

    fn loop(self: *Server) void {
        const io = testing.io;
        while (true) {
            var stream = self.server.accept(io) catch return;
            defer stream.close(io);
            if (self.stopping.load(.acquire)) return;
            var recv_buf: [4096]u8 = undefined;
            var send_buf: [4096]u8 = undefined;
            var net_reader = stream.reader(io, &recv_buf);
            var net_writer = stream.writer(io, &send_buf);
            var http_server = std.http.Server.init(&net_reader.interface, &net_writer.interface);
            var req = http_server.receiveHead() catch continue;
            req.respond(self.payload, .{ .keep_alive = false }) catch {};
        }
    }
};

const overlay_block = "rules_overlay \"overlay\" {\n    override \"stamp\"\n}\n";

fn expectOverlayBuilds(archive_base: bool) !void {
    const gpa = testing.allocator;
    var fx = try Fixture.init(gpa, archive_base);
    defer fx.deinit(gpa);
    var compiler: wat_fixture.TemplateCompiler = .{};
    const both = &[_][]const u8{ "//libs/a:lib", "//libs/a:stamp" };

    try fx.workspace(gpa, "");
    {
        var s = try fx.build(gpa, both, compiler.compiler(), null);
        defer s.deinit();
        try testing.expectEqual(@as(usize, 2), s.stats.executed);
    }
    try fx.expectOutput(gpa, "a.built", "[A:libA]");
    try fx.expectOutput(gpa, "s.built", "[S:base]");

    try fx.overlayFile("stamp.roc", overlayStamp("overlay"));
    try fx.overlayFile("extra.roc", overlayStamp("extra"));
    try fx.overlayFile("README.md", "local rules\n");
    try fx.workspace(gpa, overlay_block);
    {
        var s = try fx.build(gpa, both, compiler.compiler(), null);
        defer s.deinit();
        try testing.expectEqual(@as(usize, 1), s.stats.cache_hits);
        try testing.expectEqual(@as(usize, 1), s.stats.executed);
        try testing.expectEqual(@as(usize, 1), s.rule_stats.compile_misses);
        try testing.expectEqual(@as(usize, 1), s.rule_stats.compile_hits);
        try testing.expectEqual(@as(usize, 1), s.rule_stats.eval_hits);
    }
    try fx.expectOutput(gpa, "a.built", "[A:libA]");
    try fx.expectOutput(gpa, "s.built", "[S:overlay]");

    {
        var s = try fx.build(gpa, &.{"//libs/a:extra"}, compiler.compiler(), null);
        defer s.deinit();
        try testing.expectEqual(@as(usize, 1), s.stats.executed);
    }
    try fx.expectOutput(gpa, "e.built", "[E:extra]");

    try fx.overlayFile("extra.roc", overlayStamp("extra-2"));
    {
        var s = try fx.build(gpa, both, compiler.compiler(), null);
        defer s.deinit();
        try testing.expectEqual(@as(usize, 2), s.stats.cache_hits);
        try testing.expectEqual(@as(usize, 0), s.rule_stats.compile_misses);
        try testing.expectEqual(@as(usize, 2), s.rule_stats.eval_hits);
    }

    try fx.overlayFile("stamp.roc", overlayStamp("edited"));
    {
        var s = try fx.build(gpa, both, compiler.compiler(), null);
        defer s.deinit();
        try testing.expectEqual(@as(usize, 1), s.stats.cache_hits);
        try testing.expectEqual(@as(usize, 1), s.stats.executed);
        try testing.expectEqual(@as(usize, 1), s.rule_stats.compile_misses);
        try testing.expectEqual(@as(usize, 1), s.rule_stats.eval_hits);
    }
    try fx.expectOutput(gpa, "s.built", "[S:edited]");

    var ws: workspace_mod.WorkspaceConfig = undefined;
    var resolver: rules_source.Resolver = undefined;
    var diag = diagnostic.Diagnostic.init(gpa);
    defer diag.deinit();
    const root = (try fx.resolve(gpa, &ws, &resolver, &diag)).?;
    defer ws.deinit();
    defer resolver.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const listing = try rules_source.listRules(testing.io, arena.allocator(), fx.root, root);
    try testing.expectEqual(@as(usize, 3), listing.len);
    try testing.expectEqualStrings("extra", listing[0].name);
    try testing.expectEqual(rules_source.RuleSource.overlay, listing[0].source);
    try testing.expectEqualStrings("overlay/extra.roc", listing[0].file);
    try testing.expectEqualStrings("genrule", listing[1].name);
    try testing.expectEqual(rules_source.RuleSource.base, listing[1].source);
    try testing.expect(std.mem.endsWith(u8, listing[1].file, "/genrule.roc"));
    try testing.expectEqualStrings("stamp", listing[2].name);
    try testing.expectEqual(rules_source.RuleSource.override, listing[2].source);
    try testing.expectEqualStrings("overlay/stamp.roc", listing[2].file);
}

test "an overlay over a rules_dir adds a rule and overrides another; untouched rules keep their keys and an overlay edit invalidates only what uses it" {
    try expectOverlayBuilds(false);
}

test "an overlay over a pinned rules archive adds a rule and overrides another; untouched rules keep their keys and an overlay edit invalidates only what uses it" {
    try expectOverlayBuilds(true);
}

fn expectLoadError(archive_base: bool, overlay: []const u8, files: []const [2][]const u8, want: []const u8) !void {
    const gpa = testing.allocator;
    var fx = try Fixture.init(gpa, archive_base);
    defer fx.deinit(gpa);
    for (files) |f| try fx.overlayFile(f[0], f[1]);
    try fx.workspace(gpa, overlay);
    var compiler: wat_fixture.TemplateCompiler = .{};
    var diag = diagnostic.Diagnostic.init(gpa);
    defer diag.deinit();
    if (fx.build(gpa, &.{"//libs/a:lib"}, compiler.compiler(), &diag)) |s| {
        var summary = s;
        summary.deinit();
        return error.TestUnexpectedResult;
    } else |err| try testing.expectEqual(error.InvalidRulesOverlay, err);
    const got = diag.get() orelse "";
    if (std.mem.find(u8, got, want) == null) {
        std.debug.print("want: {s}\ngot:  {s}\n", .{ want, got });
        return error.TestUnexpectedResult;
    }
}

test "an overlay rule with a base rule's name and no override line fails to load, naming the rule" {
    for ([_]bool{ false, true }) |archive_base| {
        try expectLoadError(archive_base, "rules_overlay \"overlay\"\n", &.{.{ "stamp.roc", overlayStamp("x") }}, "overlay rule 'stamp' (overlay/stamp.roc) has the name of a base rule");
    }
}

test "an override without an overlay file, or naming a rule the base lacks, fails to load" {
    for ([_]bool{ false, true }) |archive_base| {
        try expectLoadError(archive_base, "rules_overlay \"overlay\" {\n    override \"stamp\"\n}\n", &.{.{ "extra.roc", overlayStamp("x") }}, "overrides rule 'stamp', but neither overlay/stamp.roc nor overlay/stamp.zig exists");
        try expectLoadError(archive_base, "rules_overlay \"overlay\" {\n    override \"extra\"\n}\n", &.{.{ "extra.roc", overlayStamp("x") }}, "overrides rule 'extra', but the base rules");
    }
}

test "an overlay that carries a platform directory fails to load" {
    const gpa = testing.allocator;
    var fx = try Fixture.init(gpa, false);
    defer fx.deinit(gpa);
    try fx.tmp.dir.createDirPath(testing.io, "ws/overlay/platform");
    try fx.workspace(gpa, "rules_overlay \"overlay\"\n");
    var compiler: wat_fixture.TemplateCompiler = .{};
    var diag = diagnostic.Diagnostic.init(gpa);
    defer diag.deinit();
    try testing.expectError(error.InvalidRulesOverlay, fx.build(gpa, &.{"//libs/a:lib"}, compiler.compiler(), &diag));
    try testing.expect(std.mem.find(u8, diag.get().?, "contains platform/") != null);
}

const FailingCompiler = struct {
    inner: wat_fixture.TemplateCompiler = .{},

    fn compiler(self: *FailingCompiler) rule_cache.RuleCompiler {
        return .{ .ctx = self, .compileFn = compile };
    }

    fn compile(ctx: *anyopaque, io: Io, allocator: Allocator, path: []const u8) anyerror![]u8 {
        const self: *FailingCompiler = @ptrCast(@alignCast(ctx));
        if (std.mem.endsWith(u8, path, "/stamp.roc")) return error.RocCompileFailed;
        if (std.mem.endsWith(u8, path, "/stamp.zig")) return error.ZigCompileFailed;
        return self.inner.compiler().compileFn(&self.inner, io, allocator, path);
    }
};

test "an overlay rule that does not compile against the base platform names the overlay rule and the base protocol" {
    const gpa = testing.allocator;
    var fx = try Fixture.init(gpa, false);
    defer fx.deinit(gpa);
    try fx.overlayFile("stamp.roc", overlayStamp("x"));
    try fx.workspace(gpa, overlay_block);
    var compiler: FailingCompiler = .{};
    var diag = diagnostic.Diagnostic.init(gpa);
    defer diag.deinit();
    try testing.expectError(error.RocCompileFailed, fx.build(gpa, &.{"//libs/a:stamp"}, compiler.compiler(), &diag));
    const want = std.fmt.comptimePrint("overlay rule 'stamp' (overlay/stamp.roc) for //libs/a:stamp does not compile against the platform of the base rules (rules_dir from WORKSPACE.kdl, rule protocol {d})", .{@import("../loader/rule_protocol.zig").supported.max});
    try testing.expect(std.mem.startsWith(u8, diag.get().?, want));
}

test "an overlay inside the base rules_dir, or a symlinked overlay rule, fails to load" {
    const gpa = testing.allocator;
    {
        var fx = try Fixture.init(gpa, false);
        defer fx.deinit(gpa);
        try fx.tmp.dir.createDirPath(testing.io, "ws/rules/local");
        try fx.workspace(gpa, "rules_overlay \"rules/local\"\n");
        var compiler: wat_fixture.TemplateCompiler = .{};
        var diag = diagnostic.Diagnostic.init(gpa);
        defer diag.deinit();
        try testing.expectError(error.InvalidRulesOverlay, fx.build(gpa, &.{"//libs/a:lib"}, compiler.compiler(), &diag));
        try testing.expect(std.mem.find(u8, diag.get().?, "overlaps the base rules") != null);
    }
    {
        var fx = try Fixture.init(gpa, false);
        defer fx.deinit(gpa);
        try fx.overlayFile("real.txt", overlayStamp("x"));
        try fx.tmp.dir.symLink(testing.io, "real.txt", "ws/overlay/extra.roc", .{});
        try fx.workspace(gpa, "rules_overlay \"overlay\"\n");
        var compiler: wat_fixture.TemplateCompiler = .{};
        var diag = diagnostic.Diagnostic.init(gpa);
        defer diag.deinit();
        try testing.expectError(error.InvalidRulesOverlay, fx.build(gpa, &.{"//libs/a:lib"}, compiler.compiler(), &diag));
        try testing.expect(std.mem.find(u8, diag.get().?, "extra.roc is a symlink") != null);
    }
}

test "an overlay applies over a base given only by the rules-dir override, and without any base fails naming the override" {
    const gpa = testing.allocator;
    var fx = try Fixture.init(gpa, false);
    defer fx.deinit(gpa);
    try fx.overlayFile("stamp.roc", overlayStamp("over-override"));
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "ws/WORKSPACE.kdl", .data = "workspace \"overlay-fixture\"\n" ++ overlay_block });
    var compiler: wat_fixture.TemplateCompiler = .{};
    {
        var diag = diagnostic.Diagnostic.init(gpa);
        defer diag.deinit();
        try testing.expectError(error.InvalidRulesOverlay, fx.build(gpa, &.{"//libs/a:stamp"}, compiler.compiler(), &diag));
        try testing.expect(std.mem.find(u8, diag.get().?, "no base rules") != null);
    }
    var rules = rules_source.Resolver.init(gpa, fx.root, fx.store, rules_source.Override.select("rules", null));
    defer rules.deinit();
    var s = try fx.buildWith(gpa, &.{"//libs/a:stamp"}, compiler.compiler(), null, .{ .rules = &rules });
    s.deinit();
    try fx.expectOutput(gpa, "s.built", "[S:over-override]");
}

test "build --all-rules names a broken overlay rule by its overlay file" {
    const gpa = testing.allocator;
    var fx = try Fixture.init(gpa, false);
    defer fx.deinit(gpa);
    try fx.overlayFile("stamp.roc", overlayStamp("x"));
    try fx.workspace(gpa, overlay_block);
    var compiler: FailingCompiler = .{};
    var diag = diagnostic.Diagnostic.init(gpa);
    defer diag.deinit();
    try testing.expectError(error.RocCompileFailed, fx.buildWith(gpa, &.{}, compiler.compiler(), &diag, .{ .all_rules = true }));
    try testing.expect(std.mem.startsWith(u8, diag.get().?, "overlay rule 'stamp' (overlay/stamp.roc) does not compile against the platform of the base rules"));
}

fn zigOverlayStamp(comptime value: []const u8) []const u8 {
    return wat_fixture.zigDeclared("\"DefaultInfo\"", stampTemplate(",{\"key\":\"STAMP\",\"value\":\"" ++ value ++ "\"}"));
}

fn writeZigLibrary(fx: *Fixture) !void {
    try fx.tmp.dir.createDirPath(testing.io, "ws/rules/sindri-rule/src");
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "ws/rules/sindri-rule/src/protocol.zig", .data = wat_fixture.zig_protocol_source });
}

test "an overlay Zig rule overrides a base Roc rule and compiles in a tree that links the base's Zig rule library" {
    const gpa = testing.allocator;
    var fx = try Fixture.init(gpa, false);
    defer fx.deinit(gpa);
    try writeZigLibrary(&fx);
    try fx.overlayFile("stamp.zig", zigOverlayStamp("zig"));
    try fx.workspace(gpa, overlay_block);
    var compiler: wat_fixture.TemplateCompiler = .{};
    {
        var s = try fx.build(gpa, &.{ "//libs/a:lib", "//libs/a:stamp" }, compiler.compiler(), null);
        defer s.deinit();
        try testing.expectEqual(@as(usize, 2), s.stats.executed);
    }
    try fx.expectOutput(gpa, "s.built", "[S:zig]");

    var store = try fx.tmp.dir.openDir(testing.io, "store/" ++ rules_source.store_subdir, .{ .iterate = true });
    defer store.close(testing.io);
    var it = store.iterate();
    var trees: usize = 0;
    while (try it.next(testing.io)) |entry| {
        if (!std.mem.startsWith(u8, entry.name, rules_source.overlay_tree_prefix)) continue;
        trees += 1;
        var tree = try store.openDir(testing.io, entry.name, .{});
        defer tree.close(testing.io);
        _ = try tree.statFile(testing.io, "stamp.zig", .{});
        _ = try tree.statFile(testing.io, "sindri-rule/src/protocol.zig", .{});
    }
    try testing.expectEqual(@as(usize, 1), trees);

    var ws: workspace_mod.WorkspaceConfig = undefined;
    var resolver: rules_source.Resolver = undefined;
    var diag = diagnostic.Diagnostic.init(gpa);
    defer diag.deinit();
    const root = (try fx.resolve(gpa, &ws, &resolver, &diag)).?;
    defer ws.deinit();
    defer resolver.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const listing = try rules_source.listRules(testing.io, arena.allocator(), fx.root, root);
    try testing.expectEqual(@as(usize, 2), listing.len);
    try testing.expectEqualStrings("rules/genrule.roc", listing[0].file);
    try testing.expectEqualStrings("overlay/stamp.zig", listing[1].file);
    try testing.expectEqual(rules_source.RuleSource.override, listing[1].source);
}

test "base rules mixing Roc and Zig load each rule from its own file" {
    const gpa = testing.allocator;
    var fx = try Fixture.init(gpa, false);
    defer fx.deinit(gpa);
    try writeZigLibrary(&fx);
    try fx.tmp.dir.deleteFile(testing.io, "ws/rules/stamp.roc");
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "ws/rules/stamp.zig", .data = zigOverlayStamp("base-zig") });
    try fx.workspace(gpa, "");
    var compiler: wat_fixture.TemplateCompiler = .{};
    {
        var s = try fx.build(gpa, &.{ "//libs/a:lib", "//libs/a:stamp" }, compiler.compiler(), null);
        defer s.deinit();
        try testing.expectEqual(@as(usize, 2), s.stats.executed);
    }
    try fx.expectOutput(gpa, "a.built", "[A:libA]");
    try fx.expectOutput(gpa, "s.built", "[S:base-zig]");
    {
        var s = try fx.buildWith(gpa, &.{}, compiler.compiler(), null, .{ .all_rules = true });
        defer s.deinit();
        try testing.expectEqual(@as(usize, 2), s.rules_compiled);
    }
}

test "a rule written in both languages fails to load naming both files, in the base rules or in the overlay" {
    const gpa = testing.allocator;
    {
        var fx = try Fixture.init(gpa, false);
        defer fx.deinit(gpa);
        try writeZigLibrary(&fx);
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "ws/rules/stamp.zig", .data = zigOverlayStamp("x") });
        try fx.workspace(gpa, "");
        var compiler: wat_fixture.TemplateCompiler = .{};
        var diag = diagnostic.Diagnostic.init(gpa);
        defer diag.deinit();
        try testing.expectError(error.RuleInBothLanguages, fx.build(gpa, &.{"//libs/a:lib"}, compiler.compiler(), &diag));
        try testing.expectEqualStrings("rule 'stamp' is defined twice, as rules/stamp.roc and rules/stamp.zig; a rule is written in one language: remove one of the files", diag.get().?);
    }
    {
        var fx = try Fixture.init(gpa, false);
        defer fx.deinit(gpa);
        try writeZigLibrary(&fx);
        try fx.overlayFile("stamp.roc", overlayStamp("x"));
        try fx.overlayFile("stamp.zig", zigOverlayStamp("x"));
        try fx.workspace(gpa, overlay_block);
        var compiler: wat_fixture.TemplateCompiler = .{};
        var diag = diagnostic.Diagnostic.init(gpa);
        defer diag.deinit();
        try testing.expectError(error.RuleInBothLanguages, fx.build(gpa, &.{"//libs/a:lib"}, compiler.compiler(), &diag));
        try testing.expectEqualStrings("rule 'stamp' is defined twice, as overlay/stamp.roc and overlay/stamp.zig; a rule is written in one language: remove one of the files", diag.get().?);
    }
}

test "an overlay that carries a Zig rule library fails to load" {
    const gpa = testing.allocator;
    var fx = try Fixture.init(gpa, false);
    defer fx.deinit(gpa);
    try fx.tmp.dir.createDirPath(testing.io, "ws/overlay/sindri-rule/src");
    try fx.workspace(gpa, "rules_overlay \"overlay\"\n");
    var compiler: wat_fixture.TemplateCompiler = .{};
    var diag = diagnostic.Diagnostic.init(gpa);
    defer diag.deinit();
    try testing.expectError(error.InvalidRulesOverlay, fx.build(gpa, &.{"//libs/a:lib"}, compiler.compiler(), &diag));
    try testing.expectEqualStrings("rules_overlay \"overlay\" contains sindri-rule: an overlay adds or replaces rules and always compiles against the base rules' Zig rule library (rules_dir from WORKSPACE.kdl); remove it", diag.get().?);
}

test "an overlay Zig rule that does not compile names the overlay file and the base's Zig rule library protocol" {
    const gpa = testing.allocator;
    var fx = try Fixture.init(gpa, false);
    defer fx.deinit(gpa);
    try writeZigLibrary(&fx);
    try fx.overlayFile("stamp.zig", zigOverlayStamp("x"));
    try fx.workspace(gpa, overlay_block);
    var compiler: FailingCompiler = .{};
    var diag = diagnostic.Diagnostic.init(gpa);
    defer diag.deinit();
    try testing.expectError(error.ZigCompileFailed, fx.build(gpa, &.{"//libs/a:stamp"}, compiler.compiler(), &diag));
    const want = std.fmt.comptimePrint("overlay rule 'stamp' (overlay/stamp.zig) for //libs/a:stamp does not compile against the Zig rule library of the base rules (rules_dir from WORKSPACE.kdl, rule protocol {d})", .{@import("../loader/rule_protocol.zig").supported.max});
    try testing.expect(std.mem.startsWith(u8, diag.get().?, want));
}
