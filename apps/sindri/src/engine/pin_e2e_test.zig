const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const pin = @import("pin.zig");
const archive_mod = @import("archive.zig");
const externals = @import("externals.zig");
const rules_source = @import("rules_source.zig");
const diagnostic = @import("../diagnostic/diagnostic.zig");
const wat_fixture = @import("../rule_host/wat_fixture.zig");

const testing = std.testing;

fn hex64(comptime c: u8) [64]u8 {
    return @splat(c);
}

const Route = struct { path: []const u8, body: []const u8 };

const Server = struct {
    server: Io.net.Server,
    routes: []const Route,
    requests: std.atomic.Value(usize) = .init(0),
    stopping: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,
    port: u16 = 0,

    fn start(self: *Server, routes: []const Route) !void {
        const io = testing.io;
        const addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        self.* = .{ .server = try addr.listen(io, .{ .reuse_address = true }), .routes = routes };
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
            _ = self.requests.fetchAdd(1, .monotonic);
            const target = req.head.target;
            const body = for (self.routes) |r| {
                if (std.mem.eql(u8, r.path, target)) break r.body;
            } else {
                req.respond("not found", .{ .status = .not_found, .keep_alive = false }) catch {};
                continue;
            };
            req.respond(body, .{ .keep_alive = false }) catch {};
        }
    }
};

fn sha256Hex(bytes: []const u8) [64]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &out, .{});
    return std.fmt.bytesToHex(out, .lower);
}

fn rulesArchive(gpa: Allocator, protocol_source: []const u8, readme: []const u8) ![]u8 {
    return archive_mod.buildArchive(gpa, .tar_gz, &.{
        .{ .name = "genrule.zig", .data = "pub const declared_providers = .{\"DefaultInfo\"};\n" },
        .{ .name = "sindri-rule/src/protocol.zig", .data = protocol_source },
        .{ .name = "README.md", .data = readme },
    });
}

const old_rules_url = "https://rules.example/old/sindri-rules-old.tar.gz";
const old_rules_sha = "1111111111111111111111111111111111111111111111111111111111111111";
const old_plugin_url = "https://rules.example/old/plugin-typescript.wasm";
const old_plugin_sha = "2222222222222222222222222222222222222222222222222222222222222222";

const workspace_src = "workspace \"pin-fixture\"\r\n" ++
    "// The rules: keep this comment, the CRLF above and the odd spacing below.\n" ++
    "rules {\n" ++
    "\thttp_archive   sha256=\"" ++ old_rules_sha ++ "\"  url=\"" ++ old_rules_url ++ "\" // trailing\n" ++
    "}\n" ++
    "\n" ++
    "plugin \"typescript\" url=\"" ++ old_plugin_url ++ "\" sha256=\"" ++ old_plugin_sha ++ "\" {\n" ++
    "    sync {\n" ++
    "        include \"apps/**\"\n" ++
    "    }\n" ++
    "}\n" ++
    "plugin \"rust\" url=\"" ++ old_rules_url ++ "\" sha256=\"" ++ old_rules_sha ++ "\" {\n" ++
    "    sync { include \"**\"; }\n" ++
    "}\n" ++
    "/- tags {\n    tag \"x\" url=\"" ++ old_rules_url ++ "\"\n}\n";

const Fixture = struct {
    tmp: testing.TmpDir,
    ws_root: [:0]u8,
    store: [:0]u8,

    fn init(gpa: Allocator, src: []const u8) !Fixture {
        const io = testing.io;
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io, "ws");
        try tmp.dir.createDirPath(io, "store");
        try tmp.dir.writeFile(io, .{ .sub_path = "ws/WORKSPACE.kdl", .data = src });
        const ws_root = try tmp.dir.realPathFileAlloc(io, "ws", gpa);
        errdefer gpa.free(ws_root);
        const store = try tmp.dir.realPathFileAlloc(io, "store", gpa);
        return .{ .tmp = tmp, .ws_root = ws_root, .store = store };
    }

    fn workspace(self: *Fixture, gpa: Allocator) ![]u8 {
        return self.tmp.dir.readFileAlloc(testing.io, "ws/WORKSPACE.kdl", gpa, .unlimited);
    }

    fn deinit(self: *Fixture, gpa: Allocator) void {
        var store_dir = self.tmp.dir.openDir(testing.io, "store", .{}) catch unreachable;
        externals.deleteTreeForce(testing.io, store_dir, rules_source.store_subdir);
        store_dir.close(testing.io);
        gpa.free(self.ws_root);
        gpa.free(self.store);
        self.tmp.cleanup();
    }
};

const Run = struct {
    arena: std.heap.ArenaAllocator,
    out: Io.Writer.Allocating,
    warn: Io.Writer.Allocating,
    diag: diagnostic.Diagnostic,
    result: anyerror!pin.Outcome,

    fn deinit(self: *Run) void {
        self.diag.deinit();
        self.out.deinit();
        self.warn.deinit();
        self.arena.deinit();
    }
};

fn runPin(gpa: Allocator, fx: *Fixture, target: pin.Target, source: []const u8, template: ?[]const u8, run: *Run) void {
    run.* = .{
        .arena = .init(gpa),
        .out = .init(gpa),
        .warn = .init(gpa),
        .diag = .init(gpa),
        .result = undefined,
    };
    run.result = pin.run(testing.io, run.arena.allocator(), .{
        .ws_root = fx.ws_root,
        .store_root = fx.store,
        .target = target,
        .source = source,
        .template = template,
        .retry_delay = .fromMilliseconds(1),
    }, &run.out.writer, &run.warn.writer, &run.diag);
}

fn expectOnlyReplaced(gpa: Allocator, before: []const u8, after: []const u8, pairs: []const [2][]const u8) !void {
    var expected = try gpa.dupe(u8, before);
    defer gpa.free(expected);
    for (pairs) |pair| {
        const at = std.mem.find(u8, expected, pair[0]).?;
        const next = try std.mem.concat(gpa, u8, &.{ expected[0..at], pair[1], expected[at + pair[0].len ..] });
        gpa.free(expected);
        expected = next;
    }
    try testing.expectEqualStrings(expected, after);
}

test "pin rules to a version rewrites only the rules url and sha256, verified against the release's checksum file" {
    const gpa = testing.allocator;
    const archive = try rulesArchive(gpa, wat_fixture.zig_protocol_source, "v2.10.0\n");
    defer gpa.free(archive);
    const sha = sha256Hex(archive);
    const asset = "sindri-rules-" ++ hex64('c') ++ ".tar.gz";
    const pointer = try std.fmt.allocPrint(gpa, "{s}  {s}\n", .{ &sha, asset });
    defer gpa.free(pointer);
    const routes = [_]Route{
        .{ .path = "/build-rules-v2.10.0/sindri-rules.sha256", .body = pointer },
        .{ .path = "/build-rules-v2.10.0/" ++ asset, .body = archive },
    };
    var server: Server = undefined;
    try server.start(&routes);
    defer server.stop();
    const template = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/build-rules-v{{}}/sindri-rules.sha256", .{server.port});
    defer gpa.free(template);

    var fx = try Fixture.init(gpa, workspace_src);
    defer fx.deinit(gpa);
    var run: Run = undefined;
    runPin(gpa, &fx, .rules, "2.10.0", template, &run);
    defer run.deinit();
    const outcome = run.result catch |err| {
        std.debug.print("{s}: {s}\n", .{ @errorName(err), run.diag.get() orelse "" });
        return err;
    };
    try testing.expect(outcome.changed);
    const new_url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/build-rules-v2.10.0/{s}", .{ server.port, asset });
    defer gpa.free(new_url);
    try testing.expectEqualStrings(new_url, outcome.url);

    const after = try fx.workspace(gpa);
    defer gpa.free(after);
    try expectOnlyReplaced(gpa, workspace_src, after, &.{ .{ old_rules_sha, &sha }, .{ old_rules_url, new_url } });

    const report = run.out.written();
    try testing.expect(std.mem.find(u8, report, "rule protocol " ++ std.fmt.comptimePrint("{d}", .{@import("../loader/rule_protocol.zig").supported})) != null);
    try testing.expectEqualStrings("", run.warn.written());

    var again: Run = undefined;
    runPin(gpa, &fx, .rules, "2.10.0", template, &again);
    defer again.deinit();
    try testing.expect(!(try again.result).changed);
    const unchanged = try fx.workspace(gpa);
    defer gpa.free(unchanged);
    try testing.expectEqualStrings(after, unchanged);
}

test "pin fills a rules block or a plugin whose url and sha256 are still placeholders" {
    const gpa = testing.allocator;
    const archive = try rulesArchive(gpa, wat_fixture.zig_protocol_source, "v2.10.0\n");
    defer gpa.free(archive);
    const sha = sha256Hex(archive);
    const sidecar = try std.fmt.allocPrint(gpa, "{s}  sindri-rules.tar.gz\n", .{&sha});
    defer gpa.free(sidecar);
    const module = try wat_fixture.pluginReplyWasm(gpa, "{\"protocol\":1,\"capabilities\":{\"sync\":2}}");
    defer gpa.free(module);
    const module_sha = sha256Hex(module);
    const module_sidecar = try std.fmt.allocPrint(gpa, "{s}  plugin-typescript.wasm\n", .{&module_sha});
    defer gpa.free(module_sidecar);
    const routes = [_]Route{
        .{ .path = "/sindri-rules.tar.gz.sha256", .body = sidecar },
        .{ .path = "/sindri-rules.tar.gz", .body = archive },
        .{ .path = "/plugin-typescript.wasm.sha256", .body = module_sidecar },
        .{ .path = "/plugin-typescript.wasm", .body = module },
    };
    var server: Server = undefined;
    try server.start(&routes);
    defer server.stop();

    const rules_src = "rules {\n    http_archive url=\"...\" sha256=\"...\"\n}\n";
    var fx = try Fixture.init(gpa, rules_src);
    defer fx.deinit(gpa);

    const rules_url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/sindri-rules.tar.gz", .{server.port});
    defer gpa.free(rules_url);
    var rules: Run = undefined;
    runPin(gpa, &fx, .rules, rules_url, null, &rules);
    defer rules.deinit();
    _ = rules.result catch |err| {
        std.debug.print("{s}: {s}\n", .{ @errorName(err), rules.diag.get() orelse "" });
        return err;
    };

    const rules_after = try fx.workspace(gpa);
    defer gpa.free(rules_after);
    const rules_expected = try std.fmt.allocPrint(gpa, "rules {{\n    http_archive url=\"{s}\" sha256=\"{s}\"\n}}\n", .{ rules_url, &sha });
    defer gpa.free(rules_expected);
    try testing.expectEqualStrings(rules_expected, rules_after);

    const plugin_src = "plugin \"typescript\" url=\"\" sha256=\"\" {\n    sync { include \"**\"; }\n}\n";
    var plugin_fx = try Fixture.init(gpa, plugin_src);
    defer plugin_fx.deinit(gpa);
    const plugin_url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/plugin-typescript.wasm", .{server.port});
    defer gpa.free(plugin_url);
    var plugin: Run = undefined;
    runPin(gpa, &plugin_fx, .{ .plugin = "typescript" }, plugin_url, null, &plugin);
    defer plugin.deinit();
    _ = plugin.result catch |err| {
        std.debug.print("{s}: {s}\n", .{ @errorName(err), plugin.diag.get() orelse "" });
        return err;
    };

    const plugin_after = try plugin_fx.workspace(gpa);
    defer gpa.free(plugin_after);
    const plugin_expected = try std.fmt.allocPrint(gpa, "plugin \"typescript\" url=\"{s}\" sha256=\"{s}\" {{\n    sync {{ include \"**\"; }}\n}}\n", .{ plugin_url, &module_sha });
    defer gpa.free(plugin_expected);
    try testing.expectEqualStrings(plugin_expected, plugin_after);
}

test "pin rules to a per-hash digest through the archive's sidecar, warning when this Sindri does not speak the new protocol" {
    const gpa = testing.allocator;
    const archive = try rulesArchive(gpa, "pub const protocol_version = 99;\n", "digest\n");
    defer gpa.free(archive);
    const sha = sha256Hex(archive);
    const digest = hex64('d');
    const asset = "sindri-rules-" ++ digest ++ ".tar.gz";
    const sidecar = try std.fmt.allocPrint(gpa, "{s}  {s}\n", .{ &sha, asset });
    defer gpa.free(sidecar);
    const routes = [_]Route{
        .{ .path = "/sindri-rules-" ++ digest ++ "/" ++ asset ++ ".sha256", .body = sidecar },
        .{ .path = "/sindri-rules-" ++ digest ++ "/" ++ asset, .body = archive },
    };
    var server: Server = undefined;
    try server.start(&routes);
    defer server.stop();
    const template = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/sindri-rules-{{}}/sindri-rules-{{}}.tar.gz", .{server.port});
    defer gpa.free(template);

    var fx = try Fixture.init(gpa, workspace_src);
    defer fx.deinit(gpa);
    var run: Run = undefined;
    runPin(gpa, &fx, .rules, &digest, template, &run);
    defer run.deinit();
    const outcome = try run.result;
    try testing.expect(outcome.changed);
    try testing.expectEqual(pin.Protocol{ .speaks = 99 }, outcome.protocol.?);
    try testing.expect(std.mem.find(u8, run.warn.written(), "rule protocol 99") != null);
    try testing.expect(std.mem.find(u8, run.warn.written(), "update Sindri") != null);

    const after = try fx.workspace(gpa);
    defer gpa.free(after);
    try expectOnlyReplaced(gpa, workspace_src, after, &.{ .{ old_rules_sha, &sha }, .{ old_rules_url, outcome.url } });
}

test "pin rules reports the protocol of the Zig rule library and warns when this Sindri will refuse it" {
    const gpa = testing.allocator;
    const Case = struct { files: []const archive_mod.TestEntry, protocol: pin.Protocol, printed: []const u8, warned: ?[]const u8 };
    const zig_rule: archive_mod.TestEntry = .{ .name = "genrule.zig", .data = "pub const declared_providers = .{\"DefaultInfo\"};\n" };
    const zig_protocol: archive_mod.TestEntry = .{ .name = "sindri-rule/src/protocol.zig", .data = wat_fixture.zig_protocol_source };
    const zig_protocol_99: archive_mod.TestEntry = .{ .name = "sindri-rule/src/protocol.zig", .data = "pub const protocol_version = 99;\n" };
    const zig_protocol_0: archive_mod.TestEntry = .{ .name = "sindri-rule/src/protocol.zig", .data = "pub const protocol_version = 0;\n" };
    const speaks = std.fmt.comptimePrint("{d}", .{@import("../loader/rule_protocol.zig").supported});
    const supported: pin.Protocol = .{ .speaks = @import("../loader/rule_protocol.zig").supported };
    const cases = [_]Case{
        .{ .files = &.{ zig_rule, zig_protocol_99 }, .protocol = .{ .speaks = 99 }, .printed = "  rule protocol 99; this Sindri speaks " ++ speaks ++ "\n", .warned = "warning: the new rules speak rule protocol 99; this Sindri speaks " ++ speaks ++ ": update Sindri before building with these rules\n" },
        .{ .files = &.{ zig_rule, zig_protocol_0 }, .protocol = .{ .speaks = 0 }, .printed = "  rule protocol 0; this Sindri speaks " ++ speaks ++ "\n", .warned = "warning: the new rules speak rule protocol 0; this Sindri speaks " ++ speaks ++ ": these rules are older than this Sindri; pin newer rules\n" },
        .{ .files = &.{zig_rule}, .protocol = .missing, .printed = "  rule protocol: none declared in sindri-rule/src/protocol.zig\n", .warned = "warning: the new rules declare no valid rule protocol in sindri-rule/src/protocol.zig; this Sindri will refuse to load them\n" },
        .{ .files = &.{ zig_rule, zig_protocol }, .protocol = supported, .printed = "  rule protocol " ++ speaks ++ "; this Sindri speaks " ++ speaks ++ "\n", .warned = null },
    };
    for (cases) |c| {
        const archive = try archive_mod.buildArchive(gpa, .tar_gz, c.files);
        defer gpa.free(archive);
        const sha = sha256Hex(archive);
        const pointer = try std.fmt.allocPrint(gpa, "{s}  sindri-rules-x.tar.gz\n", .{&sha});
        defer gpa.free(pointer);
        const routes = [_]Route{
            .{ .path = "/v1/sindri-rules.sha256", .body = pointer },
            .{ .path = "/v1/sindri-rules-x.tar.gz", .body = archive },
        };
        var server: Server = undefined;
        try server.start(&routes);
        defer server.stop();
        const url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/v1/sindri-rules.sha256", .{server.port});
        defer gpa.free(url);

        var fx = try Fixture.init(gpa, workspace_src);
        defer fx.deinit(gpa);
        var run: Run = undefined;
        runPin(gpa, &fx, .rules, url, null, &run);
        defer run.deinit();
        const outcome = try run.result;
        try testing.expectEqual(c.protocol, outcome.protocol.?);
        try testing.expect(std.mem.find(u8, run.out.written(), c.printed) != null);
        try testing.expectEqualStrings(c.warned orelse "", run.warn.written());
    }
}

test "pin rules to an unknown version fails naming the checksum URL and leaves WORKSPACE.kdl untouched" {
    const gpa = testing.allocator;
    var server: Server = undefined;
    try server.start(&.{});
    defer server.stop();
    const template = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/build-rules-v{{}}/sindri-rules.sha256", .{server.port});
    defer gpa.free(template);

    var fx = try Fixture.init(gpa, workspace_src);
    defer fx.deinit(gpa);
    var run: Run = undefined;
    runPin(gpa, &fx, .rules, "9.9.9", template, &run);
    defer run.deinit();
    try testing.expectError(error.HttpFailed, run.result);
    try testing.expect(std.mem.find(u8, run.diag.get().?, "/build-rules-v9.9.9/sindri-rules.sha256") != null);
    const after = try fx.workspace(gpa);
    defer gpa.free(after);
    try testing.expectEqualStrings(workspace_src, after);
}

test "pin refuses an archive that does not match its published checksum" {
    const gpa = testing.allocator;
    const archive = try rulesArchive(gpa, wat_fixture.zig_protocol_source, "tampered\n");
    defer gpa.free(archive);
    const pointer = hex64('e') ++ "  sindri-rules-x.tar.gz\n";
    const routes = [_]Route{
        .{ .path = "/v1/sindri-rules.sha256", .body = pointer },
        .{ .path = "/v1/sindri-rules-x.tar.gz", .body = archive },
    };
    var server: Server = undefined;
    try server.start(&routes);
    defer server.stop();
    const url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/v1/sindri-rules.sha256", .{server.port});
    defer gpa.free(url);

    var fx = try Fixture.init(gpa, workspace_src);
    defer fx.deinit(gpa);
    var run: Run = undefined;
    runPin(gpa, &fx, .rules, url, null, &run);
    defer run.deinit();
    try testing.expectError(error.HashMismatch, run.result);
    const after = try fx.workspace(gpa);
    defer gpa.free(after);
    try testing.expectEqualStrings(workspace_src, after);
}

test "pin plugin rewrites only that plugin's url and sha256 and prints the capabilities its sindri_plugin reports" {
    const gpa = testing.allocator;
    const module = try wat_fixture.pluginReplyWasm(gpa, "{\"protocol\":1,\"capabilities\":{\"sync\":2}}");
    defer gpa.free(module);
    const sha = sha256Hex(module);
    const sidecar = try std.fmt.allocPrint(gpa, "{s}  plugin-typescript.wasm\n", .{&sha});
    defer gpa.free(sidecar);
    const routes = [_]Route{
        .{ .path = "/plugin-typescript-v1.5.0/plugin-typescript.wasm.sha256", .body = sidecar },
        .{ .path = "/plugin-typescript-v1.5.0/plugin-typescript.wasm", .body = module },
    };
    var server: Server = undefined;
    try server.start(&routes);
    defer server.stop();
    const template = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/plugin-typescript-v{{}}/plugin-typescript.wasm", .{server.port});
    defer gpa.free(template);

    var fx = try Fixture.init(gpa, workspace_src);
    defer fx.deinit(gpa);
    var run: Run = undefined;
    runPin(gpa, &fx, .{ .plugin = "typescript" }, "1.5.0", template, &run);
    defer run.deinit();
    const outcome = try run.result;
    try testing.expectEqual(null, outcome.protocol);
    try testing.expect(std.mem.find(u8, run.out.written(), "plugin \"typescript\": http://") != null);
    try testing.expect(std.mem.find(u8, run.out.written(), "\n  capabilities: sync protocol 2\n") != null);
    try testing.expectEqualStrings("", run.warn.written());
    const after = try fx.workspace(gpa);
    defer gpa.free(after);
    try expectOnlyReplaced(gpa, workspace_src, after, &.{ .{ old_plugin_url, outcome.url }, .{ old_plugin_sha, &sha } });
}

test "pin fails before any download when the workspace pins nothing to bump" {
    const gpa = testing.allocator;
    const src = "workspace \"local\"\nrules_dir \"rules\"\n";
    var fx = try Fixture.init(gpa, src);
    defer fx.deinit(gpa);
    var run: Run = undefined;
    runPin(gpa, &fx, .rules, "http://127.0.0.1:1/sindri-rules.sha256", null, &run);
    defer run.deinit();
    try testing.expectError(error.NotPinned, run.result);
    var missing: Run = undefined;
    runPin(gpa, &fx, .{ .plugin = "go" }, "http://127.0.0.1:1/sync-go.wasm", null, &missing);
    defer missing.deinit();
    try testing.expectError(error.NotPinned, missing.result);
}

test "pin plugin fails before any download when the plugin is built from the workspace" {
    const gpa = testing.allocator;
    const src = "plugin \"ts\" wasm=\"//libs/zig/plugin-typescript:wasm\" {\n    sync { include \"**\"; }\n}\n";
    var fx = try Fixture.init(gpa, src);
    defer fx.deinit(gpa);
    var run: Run = undefined;
    runPin(gpa, &fx, .{ .plugin = "ts" }, "http://127.0.0.1:1/plugin-typescript.wasm", null, &run);
    defer run.deinit();
    try testing.expectError(error.NotPinned, run.result);
    try testing.expectEqualStrings("WORKSPACE.kdl pins no plugin \"ts\" by url= and sha256=: declare it as `plugin \"ts\" url=\"...\" sha256=\"...\"` first", run.diag.get().?);
}

test "pin plugin prints each capability's protocol, warns about each one this Sindri does not speak, and still writes the pin" {
    const gpa = testing.allocator;
    const cases = [_]struct { reply: []const u8, printed: []const u8, warned: []const u8 }{
        .{
            .reply = "{\"protocol\":1,\"capabilities\":{\"sync\":2,\"store\":3}}",
            .printed = "  capabilities: sync protocol 2, store protocol 3\n",
            .warned = "",
        },
        .{
            .reply = "{\"protocol\":1,\"capabilities\":{\"store\":1}}",
            .printed = "  capabilities: store protocol 1\n",
            .warned = "warning: the new plugin \"typescript\" offers `store` protocol 1; this Sindri speaks store protocol 3: pin a newer plugin\n",
        },
        .{
            .reply = "{\"protocol\":1,\"capabilities\":{\"sync\":3,\"store\":3}}",
            .printed = "  capabilities: sync protocol 3, store protocol 3\n",
            .warned = "warning: the new plugin \"typescript\" offers `sync` protocol 3; this Sindri speaks sync protocol 2: update Sindri before using it\n",
        },
        .{
            .reply = "{\"protocol\":1,\"capabilities\":{\"later\":1}}",
            .printed = "  capabilities: none\n",
            .warned = "warning: the new plugin \"typescript\" offers no capability this Sindri knows (sync, store, affected)\n",
        },
    };
    for (cases) |case| {
        const module = try wat_fixture.pluginReplyWasm(gpa, case.reply);
        defer gpa.free(module);
        const sha = sha256Hex(module);
        const sidecar = try std.fmt.allocPrint(gpa, "{s}  plugin.wasm\n", .{&sha});
        defer gpa.free(sidecar);
        const routes = [_]Route{
            .{ .path = "/v2/plugin.wasm.sha256", .body = sidecar },
            .{ .path = "/v2/plugin.wasm", .body = module },
        };
        var server: Server = undefined;
        try server.start(&routes);
        defer server.stop();
        const url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/v2/plugin.wasm", .{server.port});
        defer gpa.free(url);

        var fx = try Fixture.init(gpa, workspace_src);
        defer fx.deinit(gpa);
        var run: Run = undefined;
        runPin(gpa, &fx, .{ .plugin = "typescript" }, url, null, &run);
        defer run.deinit();
        const outcome = run.result catch |err| {
            std.debug.print("{s}: {s}\n", .{ @errorName(err), run.diag.get() orelse "" });
            return err;
        };
        try testing.expect(outcome.changed);
        try testing.expect(std.mem.find(u8, run.out.written(), case.printed) != null);
        try testing.expectEqualStrings(case.warned, run.warn.written());
        const after = try fx.workspace(gpa);
        defer gpa.free(after);
        try expectOnlyReplaced(gpa, workspace_src, after, &.{ .{ old_plugin_url, url }, .{ old_plugin_sha, &sha } });
    }
}

test "pin rules keeps the overlay and warns about each override the new rules no longer have" {
    const gpa = testing.allocator;
    const archive = try rulesArchive(gpa, wat_fixture.zig_protocol_source, "v3\n");
    defer gpa.free(archive);
    const sha = sha256Hex(archive);
    const asset = "sindri-rules-" ++ hex64('d') ++ ".tar.gz";
    const pointer = try std.fmt.allocPrint(gpa, "{s}  {s}\n", .{ &sha, asset });
    defer gpa.free(pointer);
    const routes = [_]Route{
        .{ .path = "/build-rules-v3.0.0/sindri-rules.sha256", .body = pointer },
        .{ .path = "/build-rules-v3.0.0/" ++ asset, .body = archive },
    };
    var server: Server = undefined;
    try server.start(&routes);
    defer server.stop();
    const template = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/build-rules-v{{}}/sindri-rules.sha256", .{server.port});
    defer gpa.free(template);

    const src = "rules {\n    http_archive url=\"" ++ old_rules_url ++ "\" sha256=\"" ++ old_rules_sha ++ "\"\n}\n" ++
        "rules_overlay \"overlay\" {\n    override \"genrule\"\n    override \"stack_run\"\n}\n";
    var fx = try Fixture.init(gpa, src);
    defer fx.deinit(gpa);
    var run: Run = undefined;
    runPin(gpa, &fx, .rules, "3.0.0", template, &run);
    defer run.deinit();
    const outcome = run.result catch |err| {
        std.debug.print("{s}: {s}\n", .{ @errorName(err), run.diag.get() orelse "" });
        return err;
    };
    try testing.expect(outcome.changed);
    const after = try fx.workspace(gpa);
    defer gpa.free(after);
    try testing.expect(std.mem.find(u8, after, "rules_overlay \"overlay\" {\n    override \"genrule\"\n    override \"stack_run\"\n}\n") != null);
    try testing.expectEqualStrings(
        "warning: rules_overlay overrides 'stack_run', but the new rules have no rule 'stack_run'; loading fails until the override line is removed from WORKSPACE.kdl\n",
        run.warn.written(),
    );
}
