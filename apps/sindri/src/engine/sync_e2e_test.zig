const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const sync_runner = @import("sync_runner.zig");
const fixture = @import("sync_fixture_resolver");
const wat_fixture = @import("../rule_host/wat_fixture.zig");
const profile = @import("profile.zig");
const trace = @import("trace.zig");

const Workspace = struct {
    tmp: testing.TmpDir,
    root: [:0]const u8,

    fn init(files: []const [2][]const u8) !Workspace {
        const io = testing.io;
        var tmp = testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io, "resolvers");
        try tmp.dir.writeFile(io, .{ .sub_path = "resolvers/fixture.wasm", .data = fixture.wasm });
        try tmp.dir.writeFile(io, .{ .sub_path = "WORKSPACE.kdl", .data =
            \\workspace "t"
            \\plugin "fixture" wasm="resolvers/fixture.wasm" {
            \\    sync {
            \\        include "libs/**"
            \\        exclude "libs/vendor/**"
            \\    }
            \\}
            \\
        });
        for (files) |f| try write(tmp.dir, f[0], f[1]);
        return .{ .tmp = tmp, .root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator) };
    }

    fn deinit(self: *Workspace) void {
        testing.allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn sync(self: *Workspace, opts: struct {
        check: bool = false,
        patterns: []const []const u8 = &.{},
        builder: ?sync_runner.ModuleBuilder = null,
        profile: profile.Sink = .{},
        build_profile: ?*const profile.Capture = null,
        trace: ?*trace.Trace = null,
    }, out: *std.Io.Writer, diag: *sync_runner.Diagnostic) !sync_runner.Summary {
        return sync_runner.run(testing.io, testing.allocator, .{
            .workspace_root = self.root,
            .patterns = opts.patterns,
            .check = opts.check,
            .module_builder = opts.builder,
            .diagnostic = diag,
            .out = out,
            .profile = opts.profile,
            .build_profile = opts.build_profile,
            .trace = opts.trace,
        });
    }

    fn read(self: *Workspace, path: []const u8) ![]u8 {
        return self.tmp.dir.readFileAlloc(testing.io, path, testing.allocator, .limited(1 << 20));
    }

    fn expectFile(self: *Workspace, path: []const u8, want: []const u8) !void {
        const got = try self.read(path);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(want, got);
    }
};

fn write(dir: std.Io.Dir, path: []const u8, data: []const u8) !void {
    if (Io.Dir.path.dirname(path)) |parent| try dir.createDirPath(testing.io, parent);
    try dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
}

const b_build =
    \\// Hand-written comment.
    \\fixture_lib "b" {
    \\    srcs "b.fixture"
    \\    deps "//libs/old:old" (keep)"//:kept"
    \\}
    \\
;
const opted_out = "package {\n    sync #false\n}\n";

fn standardFiles() [6][2][]const u8 {
    return .{
        .{ "libs/a/a.fixture", "provides key-a\n" },
        .{ "libs/b/b.fixture", "import key-a\nimport left-pad\nrule fixture_lib\n" },
        .{ "libs/b/BUILD.kdl", b_build },
        .{ "libs/c/c.fixture", "import key-a\n" },
        .{ "libs/c/BUILD.kdl", opted_out },
        .{ "libs/vendor/v/v.fixture", "import key-a\n" },
    };
}

const a_synced =
    \\fixture_lib "a" {
    \\    srcs "a.fixture"
    \\}
    \\
;
const b_synced =
    \\// Hand-written comment.
    \\fixture_lib "b" {
    \\    srcs "b.fixture"
    \\    deps (keep)"//:kept" "//libs/a:a"
    \\}
    \\
;

test "sync --check reports drift and writes nothing; sync fixes it; a second sync changes nothing" {
    const files = standardFiles();
    var ws = try Workspace.init(&files);
    defer ws.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var diag = sync_runner.Diagnostic.init(testing.allocator);
    defer diag.deinit();

    const drift = try ws.sync(.{ .check = true }, &out.writer, &diag);
    try testing.expectEqual(2, drift.files);
    try testing.expectEqualStrings(
        \\libs/a/BUILD.kdl (new)
        \\  //libs/a:a: + fixture_lib target
        \\libs/b/BUILD.kdl
        \\  //libs/b:b: - dep //libs/old:old
        \\  //libs/b:b: + dep //libs/a:a
        \\
    , out.written());
    try testing.expectError(error.FileNotFound, ws.read("libs/a/BUILD.kdl"));
    try ws.expectFile("libs/b/BUILD.kdl", b_build);

    out.clearRetainingCapacity();
    const fixed = try ws.sync(.{}, &out.writer, &diag);
    try testing.expectEqual(2, fixed.files);
    try testing.expectEqual(3, fixed.changes);
    try ws.expectFile("libs/a/BUILD.kdl", a_synced);
    try ws.expectFile("libs/b/BUILD.kdl", b_synced);
    try ws.expectFile("libs/c/BUILD.kdl", opted_out);
    try testing.expectError(error.FileNotFound, ws.read("libs/vendor/v/BUILD.kdl"));

    out.clearRetainingCapacity();
    try testing.expectEqual(0, (try ws.sync(.{}, &out.writer, &diag)).files);
    try testing.expectEqual(0, (try ws.sync(.{ .check = true }, &out.writer, &diag)).files);
    try testing.expectEqualStrings("", out.written());
}

test "sync writes one profile with its own phases and the resolver build's counters, and traces each plugin's phases" {
    const files = standardFiles();
    var ws = try Workspace.init(&files);
    defer ws.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var diag = sync_runner.Diagnostic.init(testing.allocator);
    defer diag.deinit();
    var json: std.Io.Writer.Allocating = .init(testing.allocator);
    defer json.deinit();
    var line: std.Io.Writer.Allocating = .init(testing.allocator);
    defer line.deinit();
    var tr: trace.Trace = .init(testing.allocator, trace.now(testing.io), "sync");
    defer tr.deinit();
    const build_profile: profile.Capture = .{
        .counters = .{ .actions = 3, .remote_cache_hits = 2 },
        .phases = .{ .execute = 4_500_000 },
    };

    const summary = try ws.sync(.{
        .check = true,
        .profile = .{ .line = &line.writer, .json = &json.writer, .command = "sync" },
        .build_profile = &build_profile,
        .trace = &tr,
    }, &out.writer, &diag);
    try testing.expectEqual(2, summary.files);

    try testing.expectEqual(1, std.mem.count(u8, json.written(), "\n"));
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json.written(), .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("sync", parsed.value.object.get("command").?.string);
    const counters = parsed.value.object.get("counters").?.object;
    try testing.expectEqual(1, counters.get("plugins").?.integer);
    try testing.expectEqual(3, counters.get("source_files").?.integer);
    try testing.expectEqual(2, counters.get("build_files_changed").?.integer);
    try testing.expectEqual(3, counters.get("changes").?.integer);
    try testing.expectEqual(3, counters.get("actions").?.integer);
    try testing.expectEqual(2, counters.get("remote_cache_hits").?.integer);
    const phases = parsed.value.object.get("phases_ms").?.object;
    try testing.expectEqual(4.5, phases.get("execute").?.float);
    for ([_][]const u8{ "walk", "build_plugins", "load_plugins", "resolve", "read_sources", "plan", "write" }) |name| {
        try testing.expect(phases.contains(name));
    }
    try testing.expect(std.mem.startsWith(u8, line.written(), "sindri-profile: targets=0 actions=3 "));
    try testing.expect(std.mem.find(u8, line.written(), " plugins=1 source_files=3 packages=") != null);

    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(testing.allocator);
    for (tr.events.items) |e| try names.print(testing.allocator, "{s}{s}{s};", .{ e.name, if (e.args.target != null) "@" else "", e.args.target orelse "" });
    try testing.expectEqualStrings("walk;build_plugins;load_plugins@fixture;resolve@fixture;read_sources@fixture;resolve@fixture;plan;write;", names.items);
}

test "files the workspace's .gitignore files ignore never reach the resolver" {
    const files = standardFiles();
    var ws = try Workspace.init(&files);
    defer ws.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var diag = sync_runner.Diagnostic.init(testing.allocator);
    defer diag.deinit();
    _ = try ws.sync(.{}, &out.writer, &diag);

    try write(ws.tmp.dir, ".gitignore", "# build output\ndist/\n");
    try write(ws.tmp.dir, "libs/b/.gitignore", "*.gen.fixture\n!keep.gen.fixture\n");
    try write(ws.tmp.dir, "libs/a/dist/types.fixture", "import key-a\n");
    try write(ws.tmp.dir, "libs/a/dist/nested/more.fixture", "import key-a\n");
    try write(ws.tmp.dir, "libs/b/out.gen.fixture", "import key-a\n");
    try write(ws.tmp.dir, "libs/b/sub/deep.gen.fixture", "import key-a\n");
    out.clearRetainingCapacity();
    try testing.expectEqual(0, (try ws.sync(.{ .check = true }, &out.writer, &diag)).files);
    try testing.expectEqualStrings("", out.written());

    try write(ws.tmp.dir, "libs/b/keep.gen.fixture", "import key-a\n");
    const drift = try ws.sync(.{ .check = true }, &out.writer, &diag);
    try testing.expectEqual(1, drift.files);
    try testing.expect(std.mem.startsWith(u8, out.written(), "libs/b/BUILD.kdl\n"));
}

test "sync patterns limit which targets are written" {
    const files = standardFiles();
    var ws = try Workspace.init(&files);
    defer ws.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var diag = sync_runner.Diagnostic.init(testing.allocator);
    defer diag.deinit();

    const summary = try ws.sync(.{ .patterns = &.{ "//libs/...", "-//libs/a:all" } }, &out.writer, &diag);
    try testing.expectEqual(1, summary.files);
    try testing.expectError(error.FileNotFound, ws.read("libs/a/BUILD.kdl"));
    try ws.expectFile("libs/b/BUILD.kdl", b_synced);
}

test "a plugin's sync error or trap fails sync with its message and writes nothing" {
    const cases = [_]struct { contents: []const u8, err: anyerror, msg: []const u8 }{
        .{ .contents = "error cannot parse d.fixture\n", .err = error.ResolverFailed, .msg = "resolver \"fixture\" failed: cannot parse d.fixture" },
        .{ .contents = "crash out of cheese\n", .err = error.ResolverTrapped, .msg = "resolver \"fixture\" failed: out of cheese" },
    };
    for (cases) |case| {
        var ws = try Workspace.init(&.{
            .{ "libs/b/b.fixture", "import key-a\n" },
            .{ "libs/b/BUILD.kdl", b_build },
            .{ "libs/d/d.fixture", case.contents },
        });
        defer ws.deinit();
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var diag = sync_runner.Diagnostic.init(testing.allocator);
        defer diag.deinit();

        try testing.expectError(case.err, ws.sync(.{}, &out.writer, &diag));
        try testing.expectEqualStrings(case.msg, diag.get().?);
        try ws.expectFile("libs/b/BUILD.kdl", b_build);
    }
}

test "a later package's error leaves the earlier packages' BUILD.kdl untouched" {
    var ws = try Workspace.init(&.{
        .{ "libs/a/a.fixture", "provides key-a\n" },
        .{ "libs/b/b.fixture", "import key-a\n" },
        .{ "libs/b/BUILD.kdl", b_build },
        .{ "libs/c/c.fixture", "import key-a\n" },
        .{ "libs/c/BUILD.kdl", "fixture_lib \"c\" { deps (kep)\":x\" }\n" },
    });
    defer ws.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var diag = sync_runner.Diagnostic.init(testing.allocator);
    defer diag.deinit();

    try testing.expectError(error.InvalidBuildFile, ws.sync(.{}, &out.writer, &diag));
    try testing.expectEqualStrings("libs/c/BUILD.kdl: target \"c\" has the annotation (kep); sync knows only (keep)", diag.get().?);
    try testing.expectError(error.FileNotFound, ws.read("libs/a/BUILD.kdl"));
    try ws.expectFile("libs/b/BUILD.kdl", b_build);
    try testing.expectEqualStrings("", out.written());
}

test "sync fails without a plugin with a sync capability, and builds every plugin named by a label in one call" {
    var ws = try Workspace.init(&.{.{ "libs/a/a.fixture", "provides key-a\n" }});
    defer ws.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var diag = sync_runner.Diagnostic.init(testing.allocator);
    defer diag.deinit();

    try write(ws.tmp.dir, "WORKSPACE.kdl", "workspace \"t\"\n");
    try testing.expectError(error.NoResolvers, ws.sync(.{}, &out.writer, &diag));
    try testing.expectEqualStrings("WORKSPACE.kdl declares no plugin with a `sync` capability (`plugin \"<name>\" wasm=\"...\" { sync { include \"...\" } }`)", diag.get().?);

    try write(ws.tmp.dir, "WORKSPACE.kdl",
        \\plugin "fixture" wasm="//tools:resolver" {
        \\    sync { include "libs/**"; }
        \\}
        \\plugin "by-path" wasm="resolvers/fixture.wasm" {
        \\    sync { include "apps/**"; }
        \\}
        \\plugin "second" wasm="//tools:second" {
        \\    sync { include "tools/**"; }
        \\}
        \\
    );
    try testing.expectError(error.ResolverModuleMissing, ws.sync(.{}, &out.writer, &diag));
    try testing.expectEqualStrings("plugin \"fixture\": cannot build //tools:resolver here", diag.get().?);

    const Builder = struct {
        calls: usize = 0,
        labels: std.ArrayList(u8) = .empty,
        fn build(ctx: *anyopaque, a: std.mem.Allocator, labels: []const []const u8, _: ?*sync_runner.Diagnostic) anyerror![]const []const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            const paths = try a.alloc([]const u8, labels.len);
            for (labels, paths) |label, *path| {
                try self.labels.print(testing.allocator, "{s};", .{label});
                path.* = "resolvers/fixture.wasm";
            }
            return paths;
        }
    };
    var builder: Builder = .{};
    defer builder.labels.deinit(testing.allocator);
    const summary = try ws.sync(.{ .builder = .{ .ctx = &builder, .buildFn = Builder.build } }, &out.writer, &diag);
    try testing.expectEqual(1, builder.calls);
    try testing.expectEqualStrings("//tools:resolver;//tools:second;", builder.labels.items);
    try testing.expectEqual(1, summary.files);
    try ws.expectFile("libs/a/BUILD.kdl", a_synced);
}

test "the resolve request lists the stores of the resolver's own plugin" {
    var ws = try Workspace.init(&.{
        .{ "libs/a/a.fixture", "" },
        .{ "apps/x/x.fixture", "" },
        .{ "tools/t/t.fixture", "" },
    });
    defer ws.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var diag = sync_runner.Diagnostic.init(testing.allocator);
    defer diag.deinit();

    try write(ws.tmp.dir, "WORKSPACE.kdl",
        \\plugin "fixture" wasm="resolvers/fixture.wasm" {
        \\    sync { include "libs/**"; }
        \\    store "s_live" lockfile="libs/a/a.lock"
        \\    store "s_dns" lockfile="libs/dns/a.lock" {
        \\        lockfile "libs/dns/b.lock" "libs/dns/c.lock"
        \\    }
        \\}
        \\plugin "other" wasm="resolvers/fixture.wasm" {
        \\    sync { include "apps/**"; }
        \\    store "s_other" lockfile="apps/x/x.lock"
        \\}
        \\plugin "plain" wasm="resolvers/fixture.wasm" {
        \\    sync { include "tools/**"; }
        \\}
        \\
    );
    _ = try ws.sync(.{}, &out.writer, &diag);
    try ws.expectFile("libs/a/BUILD.kdl", "fixture_lib \"a\" {\n    srcs \"a.fixture\" \"store:s_live:libs/a/a.lock:libs/a/a.lock\" \"store:s_dns:libs/dns/a.lock:libs/dns/a.lock+libs/dns/b.lock+libs/dns/c.lock\"\n}\n");
    try ws.expectFile("apps/x/BUILD.kdl", "fixture_lib \"x\" {\n    srcs \"x.fixture\" \"store:s_other:apps/x/x.lock:apps/x/x.lock\"\n}\n");
    try ws.expectFile("tools/t/BUILD.kdl", "fixture_lib \"t\" {\n    srcs \"t.fixture\"\n}\n");
}

test "a created target gets the resolver's attrs, and sync leaves them alone afterwards" {
    var ws = try Workspace.init(&.{.{ "libs/a/a.fixture", "attr providers tf_live\nattr mode strict\n" }});
    defer ws.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var diag = sync_runner.Diagnostic.init(testing.allocator);
    defer diag.deinit();

    _ = try ws.sync(.{}, &out.writer, &diag);
    try ws.expectFile("libs/a/BUILD.kdl", "fixture_lib \"a\" {\n    srcs \"a.fixture\"\n    providers \"tf_live\"\n    mode \"strict\"\n}\n");

    const edited = "fixture_lib \"a\" {\n    srcs \"a.fixture\"\n    providers \"other\"\n}\n";
    try write(ws.tmp.dir, "libs/a/BUILD.kdl", edited);
    out.clearRetainingCapacity();
    try testing.expectEqual(0, (try ws.sync(.{}, &out.writer, &diag)).files);
    try ws.expectFile("libs/a/BUILD.kdl", edited);
}

test "a plugin whose sindri_plugin offers no sync or another sync protocol fails sync" {
    const files = standardFiles();
    var ws = try Workspace.init(&files);
    defer ws.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var diag = sync_runner.Diagnostic.init(testing.allocator);
    defer diag.deinit();
    try testing.expectEqual(2, (try ws.sync(.{ .check = true }, &out.writer, &diag)).files);

    const cases = [_]struct { reply: []const u8, msg: []const u8 }{
        .{ .reply = "{\"protocol\":1,\"capabilities\":{\"store\":1}}", .msg = "plugin \"fixture\" has no `sync` capability, which this Sindri needs at protocol 1" },
        .{ .reply = "{\"protocol\":1,\"capabilities\":{\"sync\":2,\"store\":1}}", .msg = "plugin \"fixture\" offers `sync` protocol 2, but this Sindri speaks sync protocol 1; update Sindri" },
    };
    for (cases) |case| {
        const module = try wat_fixture.pluginReplyWasm(testing.allocator, case.reply);
        defer testing.allocator.free(module);
        try write(ws.tmp.dir, "resolvers/fixture.wasm", module);
        out.clearRetainingCapacity();
        try testing.expectError(error.PluginCapabilityMissing, ws.sync(.{}, &out.writer, &diag));
        try testing.expectEqualStrings(case.msg, diag.get().?);
        try testing.expectEqualStrings("", out.written());
        try ws.expectFile("libs/b/BUILD.kdl", b_build);
    }
}

const Server = struct {
    server: std.Io.net.Server,
    payload: []const u8,
    requests: std.atomic.Value(usize) = .init(0),
    stopping: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,
    port: u16 = 0,
    stopped: bool = false,

    fn start(self: *Server, payload: []const u8) !void {
        const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        self.* = .{ .server = try addr.listen(testing.io, .{ .reuse_address = true }), .payload = payload };
        self.port = self.server.socket.address.getPort();
        self.thread = try std.Thread.spawn(.{}, loop, .{self});
    }

    fn url(self: *const Server, buf: []u8) ![]const u8 {
        return std.fmt.bufPrint(buf, "http://127.0.0.1:{d}/sync-fixture.wasm", .{self.port});
    }

    fn stop(self: *Server) void {
        if (self.stopped) return;
        self.stopped = true;
        const io = testing.io;
        self.stopping.store(true, .release);
        if (std.Io.net.IpAddress.parseIp4("127.0.0.1", self.port)) |addr| {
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
            _ = self.requests.fetchAdd(1, .monotonic);
            req.respond(self.payload, .{ .keep_alive = false }) catch {};
        }
    }
};

fn sha256Hex(bytes: []const u8) [64]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &out, .{});
    return std.fmt.bytesToHex(out, .lower);
}

fn pinPlugin(ws: *Workspace, url: []const u8, sha256: []const u8) !void {
    const src = try std.fmt.allocPrint(testing.allocator,
        \\workspace "t"
        \\plugin "fixture" url="{s}" sha256="{s}" {{
        \\    sync {{
        \\        include "libs/**"
        \\        exclude "libs/vendor/**"
        \\    }}
        \\}}
        \\
    , .{ url, sha256 });
    defer testing.allocator.free(src);
    try write(ws.tmp.dir, "WORKSPACE.kdl", src);
}

test "a plugin pinned by url and sha256 is fetched, verified and synced like the same module by path" {
    const files = standardFiles();
    var ws = try Workspace.init(&files);
    defer ws.deinit();
    var server: Server = undefined;
    try server.start(fixture.wasm);
    defer server.stop();
    var url_buf: [128]u8 = undefined;
    try pinPlugin(&ws, try server.url(&url_buf), &sha256Hex(fixture.wasm));
    try ws.tmp.dir.deleteTree(testing.io, "resolvers");
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var diag = sync_runner.Diagnostic.init(testing.allocator);
    defer diag.deinit();

    const fixed = try ws.sync(.{}, &out.writer, &diag);
    try testing.expectEqual(2, fixed.files);
    try testing.expectEqual(3, fixed.changes);
    try ws.expectFile("libs/a/BUILD.kdl", a_synced);
    try ws.expectFile("libs/b/BUILD.kdl", b_synced);
    try ws.expectFile("libs/c/BUILD.kdl", opted_out);
    try testing.expectEqual(1, server.requests.load(.monotonic));
}

test "a pinned plugin is synced offline from the store once fetched" {
    const files = standardFiles();
    var ws = try Workspace.init(&files);
    defer ws.deinit();
    var server: Server = undefined;
    try server.start(fixture.wasm);
    defer server.stop();
    var url_buf: [128]u8 = undefined;
    try pinPlugin(&ws, try server.url(&url_buf), &sha256Hex(fixture.wasm));
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var diag = sync_runner.Diagnostic.init(testing.allocator);
    defer diag.deinit();
    _ = try ws.sync(.{}, &out.writer, &diag);
    try testing.expectEqual(1, server.requests.load(.monotonic));

    server.stop();
    try ws.tmp.dir.deleteFile(testing.io, "libs/a/BUILD.kdl");
    out.clearRetainingCapacity();
    const again = try ws.sync(.{}, &out.writer, &diag);
    try testing.expectEqual(1, again.files);
    try testing.expectEqualStrings("libs/a/BUILD.kdl (new)\n  //libs/a:a: + fixture_lib target\n", out.written());
    try ws.expectFile("libs/a/BUILD.kdl", a_synced);
}

test "a pinned plugin whose download does not match its sha256 is refused, not cached, and writes nothing" {
    const files = standardFiles();
    var ws = try Workspace.init(&files);
    defer ws.deinit();
    var server: Server = undefined;
    try server.start(fixture.wasm);
    defer server.stop();
    var url_buf: [128]u8 = undefined;
    const url = try server.url(&url_buf);
    const pinned = sha256Hex("other bytes");
    try pinPlugin(&ws, url, &pinned);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var diag = sync_runner.Diagnostic.init(testing.allocator);
    defer diag.deinit();

    try testing.expectError(error.HashMismatch, ws.sync(.{}, &out.writer, &diag));
    const want = try std.fmt.allocPrint(testing.allocator, "plugin \"fixture\": {s} does not match its pinned sha256 (expected {s}, got {s}); the module was not used or cached", .{ url, &pinned, &sha256Hex(fixture.wasm) });
    defer testing.allocator.free(want);
    try testing.expectEqualStrings(want, diag.get().?);
    try testing.expectError(error.FileNotFound, ws.read("libs/a/BUILD.kdl"));
    try ws.expectFile("libs/b/BUILD.kdl", b_build);
    try testing.expectEqualStrings("", out.written());
    const blob = try std.fmt.allocPrint(testing.allocator, ".sindri/cas/blobs/{s}", .{&sha256Hex(fixture.wasm)});
    defer testing.allocator.free(blob);
    try testing.expectError(error.FileNotFound, ws.tmp.dir.statFile(testing.io, blob, .{}));
    const pinned_blob = try std.fmt.allocPrint(testing.allocator, ".sindri/cas/blobs/{s}", .{&pinned});
    defer testing.allocator.free(pinned_blob);
    try testing.expectError(error.FileNotFound, ws.tmp.dir.statFile(testing.io, pinned_blob, .{}));
    var tmp_dir = try ws.tmp.dir.openDir(testing.io, ".sindri/cas/tmp", .{ .iterate = true });
    defer tmp_dir.close(testing.io);
    var it = tmp_dir.iterate();
    try testing.expect(try it.next(testing.io) == null);
}

test "a pinned plugin that cannot be fetched fails sync naming the plugin and the url" {
    const files = standardFiles();
    var ws = try Workspace.init(&files);
    defer ws.deinit();
    const url = "http://127.0.0.1:1/sync-fixture.wasm";
    try pinPlugin(&ws, url, &sha256Hex(fixture.wasm));
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var diag = sync_runner.Diagnostic.init(testing.allocator);
    defer diag.deinit();

    try testing.expectError(error.FetchFailed, ws.sync(.{}, &out.writer, &diag));
    try testing.expect(std.mem.startsWith(u8, diag.get().?, "plugin \"fixture\": failed to fetch " ++ url ++ ": FetchFailed"));
    try testing.expectError(error.FileNotFound, ws.read("libs/a/BUILD.kdl"));
    try ws.expectFile("libs/b/BUILD.kdl", b_build);
}

test "a pinned plugin whose cached module is corrupt is removed from the CAS and fails sync with a rerun hint" {
    const files = standardFiles();
    var ws = try Workspace.init(&files);
    defer ws.deinit();
    const url = "http://127.0.0.1:1/sync-fixture.wasm";
    const pinned = sha256Hex(fixture.wasm);
    try pinPlugin(&ws, url, &pinned);
    const blob = try std.fmt.allocPrint(testing.allocator, ".sindri/cas/blobs/{s}", .{&pinned});
    defer testing.allocator.free(blob);
    try write(ws.tmp.dir, blob, "tampered");
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var diag = sync_runner.Diagnostic.init(testing.allocator);
    defer diag.deinit();

    try testing.expectError(error.PluginModuleCorrupt, ws.sync(.{}, &out.writer, &diag));
    try testing.expectEqualStrings("plugin \"fixture\": the cached module of " ++ url ++ " does not match its pinned sha256; removed it from the CAS, rerun to download it again", diag.get().?);
    try testing.expectError(error.FileNotFound, ws.tmp.dir.statFile(testing.io, blob, .{}));
    try testing.expectError(error.FileNotFound, ws.read("libs/a/BUILD.kdl"));
}
