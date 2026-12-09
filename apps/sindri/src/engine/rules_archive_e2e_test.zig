const std = @import("std");
const Io = std.Io;
const select_mod = @import("../loader/select.zig");
const pipeline = @import("pipeline.zig");
const archive_mod = @import("archive.zig");
const rules_source = @import("rules_source.zig");
const externals = @import("externals.zig");
const diagnostic = @import("diagnostic.zig");
const wat_fixture = @import("../rule_host/wat_fixture.zig");

const BuildConfig = select_mod.BuildConfig;
const testing = std.testing;

const expected_out = "[A:libA]";

fn sha256Of(bytes: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &out, .{});
    return out;
}

fn rulesArchive(io: Io, gpa: std.mem.Allocator) ![]u8 {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try wat_fixture.writeStubRules(io, tmp.dir, "r");
    const genrule = try tmp.dir.readFileAlloc(io, "r/genrule.zig", gpa, .unlimited);
    defer gpa.free(genrule);
    const stack_run = try tmp.dir.readFileAlloc(io, "r/stack_run.zig", gpa, .unlimited);
    defer gpa.free(stack_run);
    return archive_mod.buildArchive(gpa, .tar_gz, &.{
        .{ .name = "genrule.zig", .data = genrule },
        .{ .name = "stack_run.zig", .data = stack_run },
        .{ .name = "sindri-rule/src/protocol.zig", .data = wat_fixture.zig_protocol_source },
        .{ .name = "scripts/helper.ts", .data = "export {};\n" },
        .{ .name = "README.md", .data = "stub rules\n" },
    });
}

fn makeRoot(io: Io, gpa: std.mem.Allocator, parent: Io.Dir, name: []const u8, url: []const u8, sha256: []const u8) ![:0]u8 {
    try parent.createDirPath(io, name);
    var dir = try parent.openDir(io, name, .{});
    defer dir.close(io);
    const ws = try std.fmt.allocPrint(gpa, "workspace \"rules-archive-fixture\"\nrules {{\n    http_archive url=\"{s}\" sha256=\"{s}\"\n}}\n", .{ url, sha256 });
    defer gpa.free(ws);
    try dir.writeFile(io, .{ .sub_path = "WORKSPACE.kdl", .data = ws });
    try dir.createDirPath(io, "libs/a/src");
    try dir.writeFile(io, .{ .sub_path = "libs/a/src/a.txt", .data = "libA" });
    try dir.writeFile(io, .{
        .sub_path = "libs/a/BUILD.kdl",
        .data =
        \\genrule "lib" {
        \\    srcs "src/a.txt"
        \\    outs "a.built"
        \\    cmd "printf '[A:%s]' \"$(cat libs/a/src/a.txt)\" > libs/a/a.built"
        \\}
        \\
        ,
    });
    return dir.realPathFileAlloc(io, ".", gpa);
}

fn build(io: Io, gpa: std.mem.Allocator, root: []const u8, store: []const u8, rules: ?*rules_source.Resolver, diag: ?*diagnostic.Diagnostic) !pipeline.BuildSummary {
    var cfg = BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    var rules_compiler: wat_fixture.TemplateCompiler = .{};
    var warn_buf: Io.Writer.Allocating = .init(gpa);
    defer warn_buf.deinit();
    return pipeline.buildTarget(io, gpa, .{
        .workspace_root = root,
        .store_root = store,
        .rules = rules,
        .target_labels = &.{"//libs/a:lib"},
        .config = &cfg,
        .rule_compiler = rules_compiler.compiler(),
        .max_jobs = 2,
        .diagnostic = diag,
        .warn_writer = &warn_buf.writer,
    });
}

fn expectOutput(io: Io, gpa: std.mem.Allocator, root: []const u8) !void {
    var dir = try Io.Dir.openDirAbsolute(io, root, .{});
    defer dir.close(io);
    const out = try dir.readFileAlloc(io, "sindri-out/libs/a/a.built", gpa, .limited(4096));
    defer gpa.free(out);
    try testing.expectEqualStrings(expected_out, out);
}

fn rulesTrees(io: Io, store: Io.Dir) !usize {
    var dir = store.openDir(io, rules_source.store_subdir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => return err,
    };
    defer dir.close(io);
    var n: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        if (!std.mem.startsWith(u8, e.name, externals.lock_prefix)) n += 1;
    }
    return n;
}

const Server = struct {
    server: Io.net.Server,
    payload: []const u8,
    requests: std.atomic.Value(usize) = .init(0),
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

    fn url(self: *const Server, buf: []u8) ![]const u8 {
        return std.fmt.bufPrint(buf, "http://127.0.0.1:{d}/sindri-rules.tar.gz", .{self.port});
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
            req.respond(self.payload, .{ .keep_alive = false }) catch {};
        }
    }
};

test "worktrees build from a pinned rules archive extracted once, then offline from the tree or the CAS blob" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "store");
    const store = try tmp.dir.realPathFileAlloc(io, "store", gpa);
    defer gpa.free(store);
    var store_dir = try Io.Dir.openDirAbsolute(io, store, .{});
    defer store_dir.close(io);
    defer externals.deleteTreeForce(io, store_dir, rules_source.store_subdir);

    const archive = try rulesArchive(io, gpa);
    defer gpa.free(archive);
    const sha = std.fmt.bytesToHex(sha256Of(archive), .lower);
    var server: Server = undefined;
    try server.start(archive);
    var stopped = false;
    defer if (!stopped) server.stop();
    var url_buf: [128]u8 = undefined;
    const url = try server.url(&url_buf);

    var roots: [2][:0]u8 = undefined;
    roots[0] = try makeRoot(io, gpa, tmp.dir, "main", url, &sha);
    defer gpa.free(roots[0]);
    roots[1] = try makeRoot(io, gpa, tmp.dir, "worktrees/feature", url, &sha);
    defer gpa.free(roots[1]);
    const Worker = struct {
        root: []const u8,
        store: []const u8,
        err: ?anyerror = null,
        fn run(w: *@This()) void {
            var s = build(testing.io, testing.allocator, w.root, w.store, null, null) catch |e| {
                w.err = e;
                return;
            };
            s.deinit();
        }
    };
    var workers: [2]Worker = undefined;
    var threads: [2]std.Thread = undefined;
    for (&workers, &threads, roots) |*w, *t, r| {
        w.* = .{ .root = r, .store = store };
        t.* = try std.Thread.spawn(.{}, Worker.run, .{w});
    }
    for (threads) |t| t.join();
    for (workers) |w| if (w.err) |e| return e;
    for (roots) |r| try expectOutput(io, gpa, r);
    try testing.expectEqual(@as(usize, 1), server.requests.load(.monotonic));
    try testing.expectEqual(@as(usize, 1), try rulesTrees(io, store_dir));

    const tree_rel = try rules_source.archiveDirRel(gpa, &sha);
    defer gpa.free(tree_rel);
    var tree = try store_dir.openDir(io, tree_rel, .{});
    defer tree.close(io);
    _ = try tree.statFile(io, "scripts/helper.ts", .{});
    if (Io.File.Permissions.has_executable_bit) {
        const st = try tree.statFile(io, "genrule.zig", .{});
        try testing.expect(st.permissions.toMode() & 0o222 == 0);
    }
    var main_dir = try Io.Dir.openDirAbsolute(io, roots[0], .{});
    defer main_dir.close(io);
    try testing.expectError(error.FileNotFound, main_dir.statFile(io, ".sindri/rules", .{}));

    server.stop();
    stopped = true;
    const offline = try makeRoot(io, gpa, tmp.dir, "offline", url, &sha);
    defer gpa.free(offline);
    {
        var s = try build(io, gpa, offline, store, null, null);
        s.deinit();
    }
    try expectOutput(io, gpa, offline);

    externals.deleteTreeForce(io, store_dir, tree_rel);
    try main_dir.deleteTree(io, "sindri-out");
    {
        var s = try build(io, gpa, roots[0], store, null, null);
        s.deinit();
    }
    try expectOutput(io, gpa, roots[0]);
    _ = try store_dir.statFile(io, tree_rel, .{});

    externals.deleteTreeForce(io, store_dir, tree_rel);
    const blob_rel = try std.fmt.allocPrint(gpa, "cas/blobs/{s}", .{&sha});
    defer gpa.free(blob_rel);
    try store_dir.deleteFile(io, blob_rel);
    var diag = diagnostic.Diagnostic.init(gpa);
    defer diag.deinit();
    try testing.expectError(error.FetchFailed, build(io, gpa, roots[0], store, null, &diag));
    const msg = diag.get().?;
    try testing.expect(std.mem.find(u8, msg, url) != null);
    try testing.expect(std.mem.find(u8, msg, rules_source.override_env) != null);
    try testing.expect(std.mem.find(u8, msg, rules_source.override_flag) != null);
}

test "a rules archive that does not match its pin fails before anything is extracted" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "store");
    const store = try tmp.dir.realPathFileAlloc(io, "store", gpa);
    defer gpa.free(store);
    var store_dir = try Io.Dir.openDirAbsolute(io, store, .{});
    defer store_dir.close(io);

    const archive = try rulesArchive(io, gpa);
    defer gpa.free(archive);
    var server: Server = undefined;
    try server.start(archive);
    defer server.stop();
    var url_buf: [128]u8 = undefined;
    const pinned = std.fmt.bytesToHex(sha256Of("other bytes"), .lower);
    const root = try makeRoot(io, gpa, tmp.dir, "ws", try server.url(&url_buf), &pinned);
    defer gpa.free(root);

    var diag = diagnostic.Diagnostic.init(gpa);
    defer diag.deinit();
    try testing.expectError(error.HashMismatch, build(io, gpa, root, store, null, &diag));
    try testing.expect(std.mem.find(u8, diag.get().?, rules_source.override_env) != null);
    try testing.expectEqual(@as(usize, 0), try rulesTrees(io, store_dir));
    var blobs = try store_dir.openDir(io, "cas/blobs", .{ .iterate = true });
    defer blobs.close(io);
    var it = blobs.iterate();
    try testing.expect(try it.next(io) == null);
}

test "the override builds with a local rules checkout instead of the pinned archive" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "store");
    const store = try tmp.dir.realPathFileAlloc(io, "store", gpa);
    defer gpa.free(store);
    var store_dir = try Io.Dir.openDirAbsolute(io, store, .{});
    defer store_dir.close(io);

    const url = "http://127.0.0.1:1/sindri-rules.tar.gz";
    const root = try makeRoot(io, gpa, tmp.dir, "ws", url, &@as([64]u8, @splat('c')));
    defer gpa.free(root);
    try wat_fixture.writeStubRules(io, tmp.dir, "checkout/rules");

    var notice: Io.Writer.Allocating = .init(gpa);
    defer notice.deinit();
    var rules = rules_source.Resolver.init(gpa, root, store, rules_source.Override.select(null, "../checkout/rules"));
    defer rules.deinit();
    rules.notice = &notice.writer;
    var s = try build(io, gpa, root, store, &rules, null);
    s.deinit();
    try expectOutput(io, gpa, root);
    try testing.expectEqual(@as(usize, 0), try rulesTrees(io, store_dir));
    const line = notice.written();
    try testing.expect(std.mem.find(u8, line, "SINDRI_RULES_DIR ../checkout/rules") != null);
    try testing.expect(std.mem.find(u8, line, url) != null);
}

test "a pinned rules archive or a rules override with Roc rules fails naming the Roc file and the fix" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "store");
    const store = try tmp.dir.realPathFileAlloc(io, "store", gpa);
    defer gpa.free(store);
    defer externals.deleteTreeForce(io, tmp.dir, "store/" ++ rules_source.store_subdir);

    const archive = try archive_mod.buildArchive(gpa, .tar_gz, &.{
        .{ .name = "genrule.zig", .data = comptime wat_fixture.declared("\"DefaultInfo\"", wat_fixture.genrule_template) },
        .{ .name = "zig_test.roc", .data = "app [rule] {}\n" },
        .{ .name = "bun_build.roc", .data = "app [rule] {}\n" },
        .{ .name = "platform/Rule.roc", .data = "Rule :: [].{\n\tprotocol_version = 4\n}\n" },
    });
    defer gpa.free(archive);
    var server: Server = undefined;
    try server.start(archive);
    defer server.stop();
    var url_buf: [128]u8 = undefined;
    const pinned = std.fmt.bytesToHex(sha256Of(archive), .lower);
    const root = try makeRoot(io, gpa, tmp.dir, "ws", try server.url(&url_buf), &pinned);
    defer gpa.free(root);

    const tail = "/bun_build.roc; this Sindri runs Zig rules only (bun_build.zig): update the rules pin to a build-rules release without Roc rules (build-rules 7.0.0 or later; `sindri pin rules <url>`), or port the rule to Zig";
    {
        var diag = diagnostic.Diagnostic.init(gpa);
        defer diag.deinit();
        try testing.expectError(error.RocRules, build(io, gpa, root, store, null, &diag));
        const msg = diag.get().?;
        const tree = try std.fmt.allocPrint(gpa, "{s}/" ++ rules_source.store_subdir ++ "/{s}", .{ store, &pinned });
        defer gpa.free(tree);
        const want = try std.fmt.allocPrint(gpa, "rules at {s} (the rules archive pinned in WORKSPACE.kdl) contain a Roc rule, {s}" ++ tail, .{ tree, tree });
        defer gpa.free(want);
        try testing.expectEqualStrings(want, msg);
    }

    try tmp.dir.createDirPath(io, "checkout/rules");
    try tmp.dir.writeFile(io, .{ .sub_path = "checkout/rules/bun_build.roc", .data = "app [rule] {}\n" });
    var rules = rules_source.Resolver.init(gpa, root, store, rules_source.Override.select(null, "../checkout/rules"));
    defer rules.deinit();
    var diag = diagnostic.Diagnostic.init(gpa);
    defer diag.deinit();
    try testing.expectError(error.RocRules, build(io, gpa, root, store, &rules, &diag));
    try testing.expectEqualStrings("rules at ../checkout/rules (SINDRI_RULES_DIR) contain a Roc rule, ../checkout/rules" ++ tail, diag.get().?);
}
