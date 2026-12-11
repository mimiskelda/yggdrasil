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

const store_owner_rule =
    "{\"depsets\":[{\"direct\":\x01\"src_artifact_ids\":\x02,\"generated\":[],\"transitive\":[]}],\"actions\":[],\"run_spec\":null," ++
    "\"providers\":[{\"name\":\"DefaultInfo\",\"fields\":[{\"key\":\"files\",\"value\":{\"type\":\"depset\",\"value\":0}}]}]," ++
    "\"store\":{\"plugin\":\x01\"plugin\":\x02,\"lockfiles\":[\x01\"lockfile\":\x02]}}";

const store_locks_rule =
    "{\"depsets\":[{\"direct\":\x01\"src_artifact_ids\":\x02,\"generated\":[],\"transitive\":[]}],\"actions\":[],\"run_spec\":null," ++
    "\"providers\":[{\"name\":\"DefaultInfo\",\"fields\":[{\"key\":\"files\",\"value\":{\"type\":\"depset\",\"value\":0}}]}]," ++
    "\"store\":{\"plugin\":\x01\"plugin\":\x02,\"lockfiles\":\x01\"lockfiles\":\x02}}";

const store_consumer_rule =
    "{\"depsets\":[{\"direct\":[],\"generated\":[],\"transitive\":[]}," ++
    "{\"direct\":[],\"generated\":[\"\x04\"package\":\x02/out.txt\"],\"transitive\":[]}]," ++
    "\"actions\":[{\"argv\":[\"/bin/sh\",\"-c\",\"cat \\\"$SINDRI_TOOLCHAIN_PKGS/manifest.txt\\\" > \x04\"package\":\x02/out.txt\"]," ++
    "\"env\":[{\"key\":\"PATH\",\"value\":\"/usr/bin:/bin\"}]," ++
    "\"input_depset\":0,\"outputs\":[\"\x04\"package\":\x02/out.txt\"],\"platform_properties\":[]," ++
    "\"stores\":[{\"role\":\x01\"role\":\x02,\"label\":\x01\"store\":\x02}]}]," ++
    "\"run_spec\":null,\"providers\":[{\"name\":\"DefaultInfo\",\"fields\":[{\"key\":\"files\",\"value\":{\"type\":\"depset\",\"value\":1}}]}]}";

const store_runner_rule =
    "{\"depsets\":[{\"direct\":[],\"generated\":[],\"transitive\":[]}],\"actions\":[]," ++
    "\"run_spec\":{\"entrypoint\":[\"/bin/sh\",\"-c\",\"cat \\\"$SINDRI_TOOLCHAIN_PKGS/manifest.txt\\\"\"],\"pass_through_env\":[\"PATH\"],\"input_depset\":0," ++
    "\"stores\":[{\"role\":\x01\"role\":\x02,\"label\":\x01\"store\":\x02}]}," ++
    "\"providers\":[]}";

const plain_rule = "{\"depsets\":[],\"actions\":[],\"run_spec\":null,\"providers\":[]}";

const plugin_genrule =
    \\genrule "plugin" {
    \\    srcs "fixture.wasm"
    \\    outs "plugin.wasm"
    \\    cmd "cp tools/fixture.wasm tools/plugin.wasm"
    \\}
    \\
;

const label_plugin_workspace =
    \\workspace "w"
    \\rules_dir "rules"
    \\plugin "fixture" wasm="//tools:plugin"
    \\toolchain "zig" version="0.0.1" {
    \\    platform os="linux" arch="x86_64" url="https://example.invalid/zig.tar.xz" sha256="3333333333333333333333333333333333333333333333333333333333333333"
    \\}
    \\
;

const lock_build =
    \\store_owner "store" {
    \\    srcs "registry.lock"
    \\    plugin "fixture"
    \\    lockfile "lock/registry.lock"
    \\}
    \\store_owner "same" {
    \\    srcs "registry.lock"
    \\    plugin "fixture"
    \\    lockfile "lock/registry.lock"
    \\}
    \\plain "plain"
    \\
;

const consumer_build =
    \\store_consumer "x" {
    \\    deps "//lock:store"
    \\    role "pkgs"
    \\    store "//lock:store"
    \\}
    \\
;

const Fixture = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,

    fn init(io: Io, gpa: std.mem.Allocator, workspace_kdl: []const u8, lock: []const u8, pkg: []const u8, tools: []const u8) !Fixture {
        var tmp = testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "WORKSPACE.kdl", .data = workspace_kdl });
        for ([_][2][]const u8{ .{ "lock/BUILD.kdl", lock_build }, .{ "pkg/BUILD.kdl", pkg }, .{ "tools/BUILD.kdl", tools } }) |file| {
            try tmp.dir.createDirPath(io, std.fs.path.dirname(file[0]).?);
            try tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
        }
        try tmp.dir.writeFile(io, .{ .sub_path = "lock/registry.lock", .data = lock });
        try tmp.dir.writeFile(io, .{ .sub_path = "tools/fixture.wasm", .data = store_fixture.wasm });
        try wat_fixture.writeRuleProtocol(io, tmp.dir, "rules");
        for ([_][2][]const u8{
            .{ "rules/genrule.zig", wat_fixture.genrule_template },
            .{ "rules/store_owner.zig", store_owner_rule },
            .{ "rules/store_locks.zig", store_locks_rule },
            .{ "rules/store_consumer.zig", store_consumer_rule },
            .{ "rules/plain.zig", plain_rule },
            .{ "rules/store_runner.zig", store_runner_rule },
        }) |rule| {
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

    fn build(self: *Fixture, labels: []const []const u8, diag: ?*pipeline.Diagnostic) !pipeline.BuildSummary {
        return self.buildWith(labels, diag, false, null);
    }

    fn buildWith(self: *Fixture, labels: []const []const u8, diag: ?*pipeline.Diagnostic, ci: bool, invocation: ?*pipeline.InvocationActions) !pipeline.BuildSummary {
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
            .remote = .{ .ci_mode = ci },
            .invocation = invocation,
        });
    }

    fn expectError(self: *Fixture, labels: []const []const u8, err: anyerror, message: []const u8) !void {
        var diag = pipeline.Diagnostic.init(testing.allocator);
        defer diag.deinit();
        try testing.expectError(err, self.build(labels, &diag));
        try testing.expectEqualStrings(message, diag.get().?);
    }
};

const BuildCall = struct {
    fx: *Fixture,
    labels: []const []const u8,
    ci: bool = false,
    invocation: ?*pipeline.InvocationActions = null,
    executed: usize = 0,
    cache_hits: usize = 0,

    fn run(c: *BuildCall) !void {
        var diag = pipeline.Diagnostic.init(testing.allocator);
        defer diag.deinit();
        var summary = c.fx.buildWith(c.labels, &diag, c.ci, c.invocation) catch |err| {
            std.debug.print("build failed: {s}\n", .{diag.get() orelse @errorName(err)});
            return err;
        };
        defer summary.deinit();
        c.executed = summary.stats.executed;
        c.cache_hits = summary.stats.cache_hits;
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

const Registry = struct {
    server: Io.net.Server,
    base: []const u8,
    alpha: []const u8,
    index: []const u8,
    lock: []const u8,

    fn init(gpa: std.mem.Allocator) !Registry {
        const io = testing.io;
        const addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        var server = try addr.listen(io, .{ .reuse_address = true });
        errdefer server.deinit(io);
        const base = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}", .{server.socket.address.getPort()});
        const alpha = try archive.buildArchive(gpa, .zip, &.{.{ .name = "alpha-1.0/README", .data = "alpha" }});
        var alpha_sha: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(alpha, &alpha_sha, .{});
        return .{
            .server = server,
            .base = base,
            .alpha = alpha,
            .index = try std.fmt.allocPrint(gpa, "{{\"alpha\":\"{s}/alpha.zip\"}}", .{base}),
            .lock = try std.fmt.allocPrint(gpa, "base {s}\npkg alpha {s}\n", .{ base, &std.fmt.bytesToHex(alpha_sha, .lower) }),
        };
    }

    fn deinit(self: *Registry, gpa: std.mem.Allocator) void {
        for ([_][]const u8{ self.base, self.alpha, self.index, self.lock }) |b| gpa.free(b);
        self.server.deinit(testing.io);
    }

    fn routes(self: *const Registry) [2]TestRegistry.Route {
        return .{ .{ .path = "/index.json", .body = self.index }, .{ .path = "/alpha.zip", .body = self.alpha } };
    }
};

test "a target-defined store served by a label plugin installs once at execution, and a warm action cache never downloads it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var reg = try Registry.init(gpa);
    defer reg.deinit(gpa);
    var fx = try Fixture.init(io, gpa, label_plugin_workspace, reg.lock, consumer_build, plugin_genrule);
    defer fx.deinit(gpa);
    const routes = reg.routes();
    const x: []const []const u8 = &.{"//pkg:x"};

    var first: BuildCall = .{ .fx = &fx, .labels = x };
    try testing.expectEqual(@as(usize, 2), try serveWhile(reg.server, 2, &routes, &first));
    try testing.expectEqual(@as(usize, 1), first.executed);
    const out = try fx.tmp.dir.readFileAlloc(io, "sindri-out/pkg/out.txt", gpa, .limited(256));
    defer gpa.free(out);
    try testing.expectEqualStrings("alpha\n", out);

    externals.deleteTreeForce(io, fx.tmp.dir, ".sindri/" ++ toolchains.store_dir);
    var warm: BuildCall = .{ .fx = &fx, .labels = x };
    try testing.expectEqual(@as(usize, 0), try serveWhile(reg.server, 0, &routes, &warm));
    try testing.expectEqual(@as(usize, 0), warm.executed);

    const edited = try std.fmt.allocPrint(gpa, "{s}mode normalize\n", .{reg.lock});
    defer gpa.free(edited);
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "lock/registry.lock", .data = edited });
    var rekeyed: BuildCall = .{ .fx = &fx, .labels = x };
    try testing.expect(try serveWhile(reg.server, 2, &routes, &rekeyed) >= 1);
    try testing.expectEqual(@as(usize, 1), rekeyed.executed);
}

test "two targets defining the same lock set share one install, and the defining label is not part of the action key" {
    const gpa = testing.allocator;
    const io = testing.io;
    var reg = try Registry.init(gpa);
    defer reg.deinit(gpa);
    var fx = try Fixture.init(io, gpa, label_plugin_workspace, reg.lock, consumer_build, plugin_genrule);
    defer fx.deinit(gpa);
    try fx.tmp.dir.createDirPath(io, "pkg2");
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "pkg2/BUILD.kdl", .data =
        \\store_consumer "y" {
        \\    deps "//lock:same"
        \\    role "pkgs"
        \\    store "//lock:same"
        \\}
        \\
    });
    const routes = reg.routes();

    var first: BuildCall = .{ .fx = &fx, .labels = &.{"//pkg:x"} };
    try testing.expectEqual(@as(usize, 2), try serveWhile(reg.server, 2, &routes, &first));
    var shared: BuildCall = .{ .fx = &fx, .labels = &.{"//pkg2:y"} };
    try testing.expectEqual(@as(usize, 0), try serveWhile(reg.server, 0, &routes, &shared));
    try testing.expectEqual(@as(usize, 1), shared.executed);
    const out = try fx.tmp.dir.readFileAlloc(io, "sindri-out/pkg2/out.txt", gpa, .limited(256));
    defer gpa.free(out);
    try testing.expectEqualStrings("alpha\n", out);

    try fx.tmp.dir.writeFile(io, .{ .sub_path = "pkg/BUILD.kdl", .data =
        \\store_consumer "x" {
        \\    deps "//lock:same"
        \\    role "pkgs"
        \\    store "//lock:same"
        \\}
        \\
    });
    var relabelled: BuildCall = .{ .fx = &fx, .labels = &.{"//pkg:x"} };
    try testing.expectEqual(@as(usize, 0), try serveWhile(reg.server, 0, &routes, &relabelled));
    try testing.expectEqual(@as(usize, 0), relabelled.executed);
}

test "a store request fails at analysis unless its label is a dep that defines a usable store under a free role" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(io, gpa, label_plugin_workspace, "base http://127.0.0.1:1\n", consumer_build, plugin_genrule);
    defer fx.deinit(gpa);
    const cases = [_]struct { build: []const u8, err: anyerror, message: []const u8 }{
        .{
            .build = "store_consumer \"x\" {\n    role \"pkgs\"\n    store \"//lock:store\"\n}\n",
            .err = error.UnknownStore,
            .message = "rule for //pkg:x requested store //lock:store as role 'pkgs', but //lock:store is not among its deps; a store comes through deps",
        },
        .{
            .build = "store_consumer \"x\" {\n    deps \"//lock:plain\"\n    role \"pkgs\"\n    store \"//lock:plain\"\n}\n",
            .err = error.UnknownStore,
            .message = "rule for //pkg:x requested store //lock:plain as role 'pkgs', but //lock:plain defines no store",
        },
        .{
            .build = "store_consumer \"x\" {\n    deps \"//lock:store\"\n    role \"zig\"\n    store \"//lock:store\"\n}\n",
            .err = error.InvalidStoreRole,
            .message = "rule for //pkg:x requested store //lock:store as role 'zig', which is the name of a toolchain; choose another role",
        },
        .{
            .build = "store_consumer \"x\" {\n    deps \"//lock:store\"\n    role \"Pkgs\"\n    store \"//lock:store\"\n}\n",
            .err = error.InvalidStoreRole,
            .message = "rule for //pkg:x requested store //lock:store as role 'Pkgs', but a role is a lowercase letter, then lowercase letters, digits and '_'",
        },
    };
    for (cases) |c| {
        try fx.tmp.dir.writeFile(io, .{ .sub_path = "pkg/BUILD.kdl", .data = c.build });
        try fx.expectError(&.{"//pkg:x"}, c.err, c.message);
    }
}

test "a store definition fails at analysis when its plugin is undeclared or a lock file is not one of its srcs" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(io, gpa, label_plugin_workspace, "base http://127.0.0.1:1\n", consumer_build, plugin_genrule);
    defer fx.deinit(gpa);
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "lock/BUILD.kdl", .data = "store_owner \"store\" {\n    srcs \"registry.lock\"\n    plugin \"nope\"\n    lockfile \"lock/registry.lock\"\n}\n" });
    try fx.expectError(&.{"//lock:store"}, error.UnknownStorePlugin, "//lock:store defines a store served by plugin \"nope\", which WORKSPACE.kdl does not declare");
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "lock/BUILD.kdl", .data = "store_owner \"store\" {\n    srcs \"registry.lock\"\n    plugin \"fixture\"\n    lockfile \"lock/other.lock\"\n}\n" });
    try fx.expectError(&.{"//lock:store"}, error.InvalidRuleOutput, "rule for //lock:store defines a store with lock file lock/other.lock, which is not one of its srcs");
}

test "a label plugin whose own build requests a target-defined store it serves fails, naming the plugin and its label" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(io, gpa, label_plugin_workspace, "base http://127.0.0.1:1\n", consumer_build,
        \\store_consumer "plugin" {
        \\    deps "//lock:store"
        \\    role "pkgs"
        \\    store "//lock:store"
        \\}
        \\
    );
    defer fx.deinit(gpa);
    const message = "rule for //tools:plugin requested store //lock:store as role 'pkgs', but its plugin \"fixture\" is built from //tools:plugin, and building that label needs the store itself; pin the plugin by url=/sha256= or a workspace file path";
    try fx.expectError(&.{"//pkg:x"}, error.ToolchainUnavailableForPlatform, message);
    try testing.expectError(error.FileNotFound, fx.tmp.dir.statFile(io, "sindri-out/pkg/out.txt", .{}));
    try fx.expectError(&.{"//tools:plugin"}, error.ToolchainUnavailableForPlatform, message);
}

test "a store with several lock files reads a pin from the second and is keyed again when that file changes" {
    const gpa = testing.allocator;
    const io = testing.io;
    var reg = try Registry.init(gpa);
    defer reg.deinit(gpa);
    const first_lock = try std.fmt.allocPrint(gpa, "base {s}\n", .{reg.base});
    defer gpa.free(first_lock);
    const second_lock = reg.lock[first_lock.len..];
    var fx = try Fixture.init(io, gpa, label_plugin_workspace, first_lock, consumer_build, plugin_genrule);
    defer fx.deinit(gpa);
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "lock/BUILD.kdl", .data =
        \\store_locks "store" {
        \\    srcs "registry.lock" "deps/second.lock"
        \\    plugin "fixture"
        \\    lockfiles "lock/registry.lock" "lock/deps/second.lock"
        \\}
        \\
    });
    try fx.tmp.dir.createDirPath(io, "lock/deps");
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "lock/deps/second.lock", .data = second_lock });
    const routes = reg.routes();
    const x: []const []const u8 = &.{"//pkg:x"};

    var built: BuildCall = .{ .fx = &fx, .labels = x };
    try testing.expectEqual(@as(usize, 2), try serveWhile(reg.server, 2, &routes, &built));
    const out = try fx.tmp.dir.readFileAlloc(io, "sindri-out/pkg/out.txt", gpa, .limited(256));
    defer gpa.free(out);
    try testing.expectEqualStrings("alpha\n", out);

    var unchanged: BuildCall = .{ .fx = &fx, .labels = x };
    try testing.expectEqual(@as(usize, 0), try serveWhile(reg.server, 0, &routes, &unchanged));
    try testing.expectEqual(@as(usize, 0), unchanged.executed);

    const edited = try std.fmt.allocPrint(gpa, "{s}mode normalize\n", .{second_lock});
    defer gpa.free(edited);
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "lock/deps/second.lock", .data = edited });
    var rekeyed: BuildCall = .{ .fx = &fx, .labels = x };
    try testing.expectEqual(@as(usize, 1), try serveWhile(reg.server, 1, &routes, &rekeyed));
    try testing.expectEqual(@as(usize, 1), rekeyed.executed);
}

test "a label plugin is not built when no action of the build requests a store it serves" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(io, gpa,
        \\workspace "w"
        \\rules_dir "rules"
        \\plugin "fixture" wasm="//tools:plugin" {
        \\    sync { include "pkg/**"; }
        \\}
        \\
    , "", "plain \"x\"\n",
        \\genrule "plugin" {
        \\    outs "plugin.wasm"
        \\    cmd "exit 1"
        \\}
        \\
    );
    defer fx.deinit(gpa);
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "lock/BUILD.kdl", .data = "plain \"plain\"\n" });

    var summary = try fx.build(&.{"//pkg:x"}, null);
    defer summary.deinit();
    try testing.expectEqual(@as(usize, 0), summary.stats.executed);
    try testing.expectError(error.FileNotFound, fx.tmp.dir.statFile(io, "sindri-out/tools/plugin.wasm", .{}));
}

test "with --ci, no action runs twice in one invocation when the label plugin a store needs shares actions with the requested build" {
    const gpa = testing.allocator;
    const io = testing.io;
    var reg = try Registry.init(gpa);
    defer reg.deinit(gpa);
    var fx = try Fixture.init(io, gpa, label_plugin_workspace, reg.lock, consumer_build,
        \\genrule "seed" {
        \\    outs "seed.txt"
        \\    cmd "echo seed > tools/seed.txt"
        \\}
        \\genrule "plugin" {
        \\    srcs "fixture.wasm"
        \\    deps ":seed"
        \\    outs "plugin.wasm"
        \\    cmd "cp tools/fixture.wasm tools/plugin.wasm"
        \\}
        \\
    );
    defer fx.deinit(gpa);
    const routes = reg.routes();

    var invocation: pipeline.InvocationActions = .init(gpa);
    defer invocation.deinit();
    var call: BuildCall = .{ .fx = &fx, .labels = &.{ "//tools:seed", "//tools:plugin", "//pkg:x" }, .ci = true, .invocation = &invocation };
    try testing.expectEqual(@as(usize, 2), try serveWhile(reg.server, 2, &routes, &call));
    try testing.expectEqual(@as(usize, 0), invocation.repeated);
    try testing.expectEqual(@as(usize, 3), invocation.executions);
    try testing.expectEqual(@as(usize, 1), call.executed);
    try testing.expectEqual(@as(usize, 2), call.cache_hits);

    var again: pipeline.InvocationActions = .init(gpa);
    defer again.deinit();
    var rerun: BuildCall = .{ .fx = &fx, .labels = &.{ "//tools:seed", "//tools:plugin", "//pkg:x" }, .ci = true, .invocation = &again };
    _ = try serveWhile(reg.server, 0, &routes, &rerun);
    try testing.expectEqual(@as(usize, 0), again.repeated);
    try testing.expectEqual(@as(usize, 3), again.executions);
}

test "a build of only label plugins builds them once, in the build itself" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(io, gpa, label_plugin_workspace, "base http://127.0.0.1:1\n", consumer_build, plugin_genrule);
    defer fx.deinit(gpa);
    const plugin: []const []const u8 = &.{"//tools:plugin"};

    var first = try fx.build(plugin, null);
    defer first.deinit();
    try testing.expectEqual(@as(usize, 1), first.stats.executed);
    const built = try fx.tmp.dir.readFileAlloc(io, "sindri-out/tools/plugin.wasm", gpa, .limited(1 << 20));
    defer gpa.free(built);
    try testing.expectEqualSlices(u8, store_fixture.wasm, built);

    var second = try fx.build(plugin, null);
    defer second.deinit();
    try testing.expectEqual(@as(usize, 0), second.stats.executed);
    try testing.expectEqual(@as(usize, 1), second.stats.cache_hits);
}

test "a run spec mounts a target-defined store under its role, and rejects a role that names a toolchain" {
    const gpa = testing.allocator;
    const io = testing.io;
    var reg = try Registry.init(gpa);
    defer reg.deinit(gpa);
    var fx = try Fixture.init(io, gpa, label_plugin_workspace, reg.lock, consumer_build, plugin_genrule);
    defer fx.deinit(gpa);
    try fx.tmp.dir.createDirPath(io, "run");
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "run/BUILD.kdl", .data = "store_runner \"r\" {\n    deps \"//lock:store\"\n    role \"pkgs\"\n    store \"//lock:store\"\n}\n" });
    var host_env = std.process.Environ.Map.init(gpa);
    defer host_env.deinit();
    try host_env.put("PATH", "/usr/bin:/bin");
    const Run = struct {
        fx: *Fixture,
        env: *const std.process.Environ.Map,
        diag: *pipeline.Diagnostic,
        stdout: []u8 = &.{},

        fn run(c: *@This()) !void {
            var cfg = select_mod.BuildConfig.init(testing.allocator, "linux", "x86_64");
            defer cfg.deinit();
            var compiler: wat_fixture.TemplateCompiler = .{};
            var warn: Io.Writer.Allocating = .init(testing.allocator);
            defer warn.deinit();
            var summary = try pipeline.runTarget(testing.io, testing.allocator, .{
                .workspace_root = c.fx.root,
                .target_labels = &.{"//run:r"},
                .config = &cfg,
                .host_env = c.env,
                .rule_compiler = compiler.compiler(),
                .diagnostic = c.diag,
                .warn_writer = &warn.writer,
                .capture_output = true,
            });
            defer summary.deinit();
            c.stdout = try testing.allocator.dupe(u8, summary.results[0].stdout);
        }
    };
    var diag = pipeline.Diagnostic.init(gpa);
    defer diag.deinit();
    var run: Run = .{ .fx = &fx, .env = &host_env, .diag = &diag };
    const routes = reg.routes();
    var reg_thread: TestRegistry = .{ .server = reg.server, .io = io, .requests = 2, .routes = &routes };
    const t = try std.Thread.spawn(.{}, TestRegistry.run, .{&reg_thread});
    const result = run.run();
    if (reg_thread.served.load(.monotonic) < 2) {
        const addr = Io.net.IpAddress.parseIp4("127.0.0.1", reg.server.socket.address.getPort()) catch unreachable;
        if (addr.connect(io, .{ .mode = .stream })) |sock| sock.close(io) else |_| {}
    }
    t.join();
    try result;
    defer gpa.free(run.stdout);
    try testing.expectEqualStrings("alpha\n", run.stdout);

    try fx.tmp.dir.writeFile(io, .{ .sub_path = "run/BUILD.kdl", .data = "store_runner \"r\" {\n    deps \"//lock:store\"\n    role \"zig\"\n    store \"//lock:store\"\n}\n" });
    var rejected: Run = .{ .fx = &fx, .env = &host_env, .diag = &diag };
    try testing.expectError(error.InvalidStoreRole, rejected.run());
    try testing.expectEqualStrings("rule for //run:r requested store //lock:store as role 'zig', which is the name of a toolchain; choose another role", diag.get().?);
}

test "analyzeStores returns each target's store definition without building its label plugin" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(io, gpa, label_plugin_workspace, "base http://127.0.0.1:1\n", consumer_build, plugin_genrule);
    defer fx.deinit(gpa);
    var cfg = select_mod.BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    var compiler: wat_fixture.TemplateCompiler = .{};
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var diag = pipeline.Diagnostic.init(gpa);
    defer diag.deinit();
    const defs = pipeline.analyzeStores(io, gpa, arena.allocator(), .{
        .workspace_root = fx.root,
        .target_labels = &.{ "//lock:store", "//lock:plain" },
        .config = &cfg,
        .rule_compiler = compiler.compiler(),
        .diagnostic = &diag,
    }) catch |err| {
        std.debug.print("analysis failed: {s}\n", .{diag.get() orelse @errorName(err)});
        return err;
    };
    try testing.expectEqual(@as(usize, 2), defs.len);
    try testing.expectEqualStrings("fixture", defs[0].?.plugin);
    try testing.expectEqualDeep(@as([]const []const u8, &.{"lock/registry.lock"}), defs[0].?.lockfiles);
    try testing.expect(defs[1] == null);
    try testing.expectError(error.FileNotFound, fx.tmp.dir.statFile(io, "sindri-out/tools/plugin.wasm", .{}));
}
