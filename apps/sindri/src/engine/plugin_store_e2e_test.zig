const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const pipeline = @import("pipeline.zig");
const select_mod = @import("../loader/select.zig");
const wat_fixture = @import("../rule_host/wat_fixture.zig");
const archive = @import("archive.zig");
const externals = @import("externals.zig");
const toolchains = @import("toolchains.zig");
const TestRegistry = @import("package_store.zig").TestRegistry;
const store_fixture = @import("store_fixture_plugin");

const store_user_rule =
    "{\"depsets\":[{\"direct\":[],\"generated\":[],\"transitive\":[]}," ++
    "{\"direct\":[],\"generated\":[\"\x04\"package\":\x02/out.txt\"],\"transitive\":[]}]," ++
    "\"actions\":[{\"argv\":[\"/bin/sh\",\"-c\",\"cat \\\"$SINDRI_TOOLCHAIN_PKGS/manifest.txt\\\" > \x04\"package\":\x02/out.txt\"]," ++
    "\"env\":[{\"key\":\"PATH\",\"value\":\"/usr/bin:/bin\"}]," ++
    "\"input_depset\":0,\"outputs\":[\"\x04\"package\":\x02/out.txt\"],\"platform_properties\":[],\"toolchains\":[\"pkgs\"]}]," ++
    "\"run_spec\":null,\"providers\":[{\"name\":\"DefaultInfo\",\"fields\":[{\"key\":\"files\",\"value\":{\"type\":\"depset\",\"value\":1}}]}]}";

const plugin_genrule =
    \\genrule "plugin" {
    \\    srcs "fixture.wasm"
    \\    outs "plugin.wasm"
    \\    cmd "cp tools/fixture.wasm tools/plugin.wasm"
    \\}
    \\
;

const Fixture = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,

    fn init(io: Io, gpa: std.mem.Allocator, workspace_kdl: []const u8, tools_build: []const u8) !Fixture {
        var tmp = testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "WORKSPACE.kdl", .data = workspace_kdl });
        try tmp.dir.createDirPath(io, "pkg");
        try tmp.dir.writeFile(io, .{ .sub_path = "pkg/BUILD.kdl", .data = "store_user \"x\"\n" });
        try tmp.dir.createDirPath(io, "tools");
        try tmp.dir.writeFile(io, .{ .sub_path = "tools/BUILD.kdl", .data = tools_build });
        try tmp.dir.writeFile(io, .{ .sub_path = "tools/fixture.wasm", .data = store_fixture.wasm });
        try wat_fixture.writeRuleProtocol(io, tmp.dir, "rules");
        for ([_][2][]const u8{ .{ "rules/genrule.zig", wat_fixture.genrule_template }, .{ "rules/store_user.zig", store_user_rule } }) |rule| {
            const src = try wat_fixture.withMatchingDeclaration(gpa, rule[1]);
            defer gpa.free(src);
            try tmp.dir.writeFile(io, .{ .sub_path = rule[0], .data = src });
        }
        return .{ .tmp = tmp, .root = try tmp.dir.realPathFileAlloc(io, ".", gpa) };
    }

    fn deinit(self: *Fixture, gpa: std.mem.Allocator) void {
        externals.deleteTreeForce(testing.io, self.tmp.dir, ".sindri/" ++ toolchains.store_dir);
        gpa.free(self.root);
        self.tmp.cleanup();
    }

    fn build(self: *Fixture, diag: ?*pipeline.Diagnostic) !pipeline.BuildSummary {
        return self.buildLabels(&.{"//pkg:x"}, diag);
    }

    fn buildLabels(self: *Fixture, labels: []const []const u8, diag: ?*pipeline.Diagnostic) !pipeline.BuildSummary {
        const gpa = testing.allocator;
        var cfg = select_mod.BuildConfig.init(gpa, "linux", "x86_64");
        defer cfg.deinit();
        var compiler: wat_fixture.TemplateCompiler = .{};
        var warn: Io.Writer.Allocating = .init(gpa);
        defer warn.deinit();
        return pipeline.buildTarget(testing.io, gpa, .{
            .workspace_root = self.root,
            .target_labels = labels,
            .config = &cfg,
            .rule_compiler = compiler.compiler(),
            .diagnostic = diag,
            .warn_writer = &warn.writer,
        });
    }
};

const BuildCall = struct {
    fx: *Fixture,
    diag: *pipeline.Diagnostic,
    executed: usize = 0,

    fn run(c: *BuildCall) !void {
        var summary = try c.fx.build(c.diag);
        defer summary.deinit();
        c.executed = summary.stats.executed;
    }
};

fn serveWhile(server: Io.net.Server, requests: usize, routes: []const TestRegistry.Route, call: *BuildCall) !usize {
    var reg: TestRegistry = .{ .server = server, .io = testing.io, .requests = requests, .routes = routes };
    const t = try std.Thread.spawn(.{}, TestRegistry.run, .{&reg});
    const result = call.run();
    const served = reg.served.load(.monotonic);
    if (served < requests) {
        const addr = Io.net.IpAddress.parseIp4("127.0.0.1", server.socket.address.getPort()) catch unreachable;
        if (addr.connect(testing.io, .{ .mode = .stream })) |s| s.close(testing.io) else |_| {}
    }
    t.join();
    try result;
    return served;
}

test "a store whose plugin is a workspace label builds the plugin first, then fills the store with it" {
    const gpa = testing.allocator;
    const io = testing.io;
    const addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const base = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}", .{server.socket.address.getPort()});
    defer gpa.free(base);
    const alpha = try archive.buildArchive(gpa, .zip, &.{.{ .name = "alpha-1.0/README", .data = "alpha" }});
    defer gpa.free(alpha);
    const index = try std.fmt.allocPrint(gpa, "{{\"alpha\":\"{s}/alpha.zip\"}}", .{base});
    defer gpa.free(index);
    var alpha_sha: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(alpha, &alpha_sha, .{});
    const lock = try std.fmt.allocPrint(gpa, "base {s}\npkg alpha {s}\n", .{ base, &std.fmt.bytesToHex(alpha_sha, .lower) });
    defer gpa.free(lock);

    var fx = try Fixture.init(io, gpa,
        \\workspace "w"
        \\rules_dir "rules"
        \\plugin "fixture" wasm="//tools:plugin" {
        \\    store "pkgs" {
        \\        lockfile "registry.lock"
        \\    }
        \\}
        \\
    , plugin_genrule);
    defer fx.deinit(gpa);
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "registry.lock", .data = lock });

    var diag = pipeline.Diagnostic.init(gpa);
    defer diag.deinit();
    const routes = [_]TestRegistry.Route{
        .{ .path = "/index.json", .body = index },
        .{ .path = "/alpha.zip", .body = alpha },
    };
    var first: BuildCall = .{ .fx = &fx, .diag = &diag };
    try testing.expectEqual(@as(usize, 2), try serveWhile(server, 2, &routes, &first));
    try testing.expectEqual(@as(usize, 1), first.executed);
    const built = try fx.tmp.dir.readFileAlloc(io, "sindri-out/tools/plugin.wasm", gpa, .limited(1 << 20));
    defer gpa.free(built);
    try testing.expectEqualSlices(u8, store_fixture.wasm, built);
    const out = try fx.tmp.dir.readFileAlloc(io, "sindri-out/pkg/out.txt", gpa, .limited(256));
    defer gpa.free(out);
    try testing.expectEqualStrings("alpha\n", out);

    var second: BuildCall = .{ .fx = &fx, .diag = &diag };
    try testing.expectEqual(@as(usize, 0), try serveWhile(server, 0, &routes, &second));
    try testing.expectEqual(@as(usize, 0), second.executed);
}

test "a store with several lock files reads a pin from the second and is keyed again when that file changes" {
    const gpa = testing.allocator;
    const io = testing.io;
    const addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const base = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}", .{server.socket.address.getPort()});
    defer gpa.free(base);
    const alpha = try archive.buildArchive(gpa, .zip, &.{.{ .name = "alpha-1.0/README", .data = "alpha" }});
    defer gpa.free(alpha);
    const index = try std.fmt.allocPrint(gpa, "{{\"alpha\":\"{s}/alpha.zip\"}}", .{base});
    defer gpa.free(index);
    var alpha_sha: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(alpha, &alpha_sha, .{});
    const first = try std.fmt.allocPrint(gpa, "base {s}\n", .{base});
    defer gpa.free(first);
    const second = try std.fmt.allocPrint(gpa, "pkg alpha {s}\n", .{&std.fmt.bytesToHex(alpha_sha, .lower)});
    defer gpa.free(second);

    var fx = try Fixture.init(io, gpa,
        \\workspace "w"
        \\rules_dir "rules"
        \\plugin "fixture" wasm="tools/fixture.wasm" {
        \\    store "pkgs" {
        \\        lockfile "registry.lock" "deps/second.lock"
        \\    }
        \\}
        \\
    , "");
    defer fx.deinit(gpa);
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "registry.lock", .data = first });
    try fx.tmp.dir.createDirPath(io, "deps");
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "deps/second.lock", .data = second });

    var diag = pipeline.Diagnostic.init(gpa);
    defer diag.deinit();
    const routes = [_]TestRegistry.Route{
        .{ .path = "/index.json", .body = index },
        .{ .path = "/alpha.zip", .body = alpha },
    };
    var built: BuildCall = .{ .fx = &fx, .diag = &diag };
    try testing.expectEqual(@as(usize, 2), try serveWhile(server, 2, &routes, &built));
    const out = try fx.tmp.dir.readFileAlloc(io, "sindri-out/pkg/out.txt", gpa, .limited(256));
    defer gpa.free(out);
    try testing.expectEqualStrings("alpha\n", out);

    var unchanged: BuildCall = .{ .fx = &fx, .diag = &diag };
    try testing.expectEqual(@as(usize, 0), try serveWhile(server, 0, &routes, &unchanged));

    const edited = try std.fmt.allocPrint(gpa, "{s}mode normalize\n", .{second});
    defer gpa.free(edited);
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "deps/second.lock", .data = edited });
    var rekeyed: BuildCall = .{ .fx = &fx, .diag = &diag };
    try testing.expectEqual(@as(usize, 1), try serveWhile(server, 1, &routes, &rekeyed));
}

test "a label plugin whose own build needs its store fails, naming the store, the plugin and the label" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(io, gpa,
        \\workspace "w"
        \\rules_dir "rules"
        \\plugin "fixture" wasm="//tools:plugin" {
        \\    store "pkgs" {
        \\        lockfile "registry.lock"
        \\    }
        \\}
        \\
    , "store_user \"plugin\"\n");
    defer fx.deinit(gpa);
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "registry.lock", .data = "base http://127.0.0.1:1\n" });

    var diag = pipeline.Diagnostic.init(gpa);
    defer diag.deinit();
    try testing.expectError(error.ToolchainUnavailableForPlatform, fx.build(&diag));
    try testing.expectEqualStrings(
        "rule for //tools:plugin requested store 'pkgs', but its plugin \"fixture\" is built from //tools:plugin, and building that label needs the store itself; pin the plugin by url=/sha256= or a workspace file path",
        diag.get().?,
    );
    try testing.expectError(error.FileNotFound, fx.tmp.dir.statFile(io, "sindri-out/pkg/out.txt", .{}));
}

test "a label plugin is built before a build even when no WORKSPACE.kdl store names it, since a target may define one" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(io, gpa,
        \\workspace "w"
        \\rules_dir "rules"
        \\plugin "fixture" wasm="//tools:plugin" {
        \\    sync { include "pkg/**"; }
        \\}
        \\
    , plugin_genrule);
    defer fx.deinit(gpa);

    var diag = pipeline.Diagnostic.init(gpa);
    defer diag.deinit();
    try testing.expectError(error.UnknownToolchain, fx.build(&diag));
    try testing.expectEqualStrings("rule for //pkg:x requested unknown toolchain 'pkgs' (not declared in WORKSPACE.kdl)", diag.get().?);
    const built = try fx.tmp.dir.readFileAlloc(io, "sindri-out/tools/plugin.wasm", gpa, .limited(1 << 20));
    defer gpa.free(built);
    try testing.expectEqualSlices(u8, store_fixture.wasm, built);
}

test "a build of only store-serving label plugins builds them once, in the build itself" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(io, gpa,
        \\workspace "w"
        \\rules_dir "rules"
        \\plugin "fixture" wasm="//tools:plugin" {
        \\    store "pkgs" {
        \\        lockfile "registry.lock"
        \\    }
        \\}
        \\
    , plugin_genrule);
    defer fx.deinit(gpa);

    var diag = pipeline.Diagnostic.init(gpa);
    defer diag.deinit();
    var first = try fx.buildLabels(&.{"//tools:plugin"}, &diag);
    defer first.deinit();
    try testing.expectEqual(@as(usize, 1), first.stats.executed);
    const built = try fx.tmp.dir.readFileAlloc(io, "sindri-out/tools/plugin.wasm", gpa, .limited(1 << 20));
    defer gpa.free(built);
    try testing.expectEqualSlices(u8, store_fixture.wasm, built);

    var second = try fx.buildLabels(&.{"//tools:plugin"}, &diag);
    defer second.deinit();
    try testing.expectEqual(@as(usize, 0), second.stats.executed);
    try testing.expectEqual(@as(usize, 1), second.stats.cache_hits);
}

test "a build of only a label plugin whose own build needs its store still fails, naming the store, the plugin and the label" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(io, gpa,
        \\workspace "w"
        \\rules_dir "rules"
        \\plugin "fixture" wasm="//tools:plugin" {
        \\    store "pkgs" {
        \\        lockfile "registry.lock"
        \\    }
        \\}
        \\
    , "store_user \"plugin\"\n");
    defer fx.deinit(gpa);
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "registry.lock", .data = "base http://127.0.0.1:1\n" });

    var diag = pipeline.Diagnostic.init(gpa);
    defer diag.deinit();
    try testing.expectError(error.ToolchainUnavailableForPlatform, fx.buildLabels(&.{"//tools:plugin"}, &diag));
    try testing.expectEqualStrings(
        "rule for //tools:plugin requested store 'pkgs', but its plugin \"fixture\" is built from //tools:plugin, and building that label needs the store itself; pin the plugin by url=/sha256= or a workspace file path",
        diag.get().?,
    );
}
