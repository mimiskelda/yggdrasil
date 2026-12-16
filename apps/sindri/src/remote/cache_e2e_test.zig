const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const select_mod = @import("../loader/select.zig");
const digest_mod = @import("../cas/digest.zig");
const local_cas = @import("../cas/local_cas.zig");
const executor_mod = @import("../engine/executor.zig");
const pipeline = @import("../engine/pipeline.zig");
const wat_fixture = @import("../rule_host/wat_fixture.zig");
const proto = @import("proto.zig");
const grpc = @import("grpc.zig");
const cache_client = @import("cache_client.zig");
const http_blobs = @import("http_blobs.zig");
const executor_e2e = @import("executor_e2e_test.zig");
const action_cache = @import("../cas/action_cache.zig");
const caching_executor = @import("caching_executor.zig");
const action_key = @import("../ir/action_key.zig");
const ir = @import("../ir/ir.zig");
const sindri_diag = @import("../diagnostic/diagnostic.zig");

const CasDigest = digest_mod.Digest;
const BuildConfig = select_mod.BuildConfig;
const Methods = cache_client.Methods;

const final_output = "[A:libA]+[B:infraB]+[C:appC]";

const InProcessCache = struct {
    gpa: Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    blobs: std.AutoHashMapUnmanaged([32]u8, []u8) = .empty,
    results: std.AutoHashMapUnmanaged([32]u8, []u8) = .empty,
    lookups: usize = 0,
    result_updates: usize = 0,
    blob_uploads: usize = 0,
    batch_reads: usize = 0,
    broken: bool = false,
    rate_limited: bool = false,
    calls: usize = 0,
    http_puts: usize = 0,
    http_gets: usize = 0,
    corrupt: ?[32]u8 = null,
    put_limit: ?u64 = null,
    find_missing_limit: ?usize = null,
    find_missing_times: std.ArrayList(i96) = .empty,
    refused_calls: usize = 0,

    fn init(io: Io, gpa: Allocator) InProcessCache {
        return .{ .gpa = gpa, .io = io };
    }

    fn deinit(self: *InProcessCache) void {
        inline for (.{ &self.blobs, &self.results }) |m| {
            var it = m.valueIterator();
            while (it.next()) |v| self.gpa.free(v.*);
            m.deinit(self.gpa);
        }
        self.find_missing_times.deinit(self.gpa);
    }

    fn transport(self: *InProcessCache) grpc.Transport {
        return .{ .ptr = self, .vtable = &.{ .call = call } };
    }

    fn blobStore(self: *InProcessCache) http_blobs.BlobStore {
        return .{ .ptr = self, .vtable = &.{ .put = httpPut, .get = httpGet } };
    }

    fn httpPut(ptr: *anyopaque, io: Io, digest: CasDigest, src: Io.File) anyerror!void {
        const self: *InProcessCache = @ptrCast(@alignCast(ptr));
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        if (self.rate_limited) return error.RemoteRateLimited;
        if (self.put_limit) |limit| if (digest.size_bytes > limit) return error.RemoteBlobTooLarge;
        const data = try self.gpa.alloc(u8, @intCast(digest.size_bytes));
        defer self.gpa.free(data);
        if (try src.readPositionalAll(io, data, 0) != data.len) return error.RemoteBlobRejected;
        if (!CasDigest.fromBytes(data).eql(digest)) return error.RemoteBlobRejected;
        try self.putBlob(data);
        self.http_puts += 1;
    }

    fn httpGet(ptr: *anyopaque, io: Io, digest: CasDigest, dest: *http_blobs.Download) anyerror!void {
        const self: *InProcessCache = @ptrCast(@alignCast(ptr));
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        self.http_gets += 1;
        const data = self.blobs.get(digest.hash) orelse return error.RemoteBlobMissing;
        if (self.corrupt) |h| if (std.mem.eql(u8, &h, &digest.hash)) {
            const tampered = try self.gpa.dupe(u8, data);
            defer self.gpa.free(tampered);
            tampered[0] ^= 0xff;
            return dest.write(tampered);
        };
        try dest.write(data);
    }

    fn grpcWeb(self: *InProcessCache) pipeline.RemoteCacheConfig {
        return .{ .transport = self.transport(), .blob_store = self.blobStore(), .wire = .grpc_web, .batch_blob_threshold = 10, .upload = true };
    }

    fn dropBlob(self: *InProcessCache, d: CasDigest) void {
        if (self.blobs.fetchRemove(d.hash)) |kv| self.gpa.free(kv.value);
    }

    fn putBlob(self: *InProcessCache, data: []const u8) !void {
        const gop = try self.blobs.getOrPut(self.gpa, CasDigest.fromBytes(data).hash);
        if (!gop.found_existing) gop.value_ptr.* = try self.gpa.dupe(u8, data);
    }

    fn call(ptr: *anyopaque, alloc: Allocator, method: []const u8, frames: []const []const u8) anyerror!grpc.RpcResponse {
        const self: *InProcessCache = @ptrCast(@alignCast(ptr));
        self.mutex.lock(self.io) catch return error.RemoteRpcFailed;
        defer self.mutex.unlock(self.io);
        self.calls += 1;
        if (self.broken) return status(alloc, .unavailable);
        if (self.rate_limited) return status(alloc, .resource_exhausted);

        if (std.mem.eql(u8, method, Methods.get_action_result)) {
            self.lookups += 1;
            const req = try proto.GetActionResultRequest.decode(alloc, frames[0]);
            defer req.freeDecoded(alloc);
            const key = try req.action_digest.?.toCas();
            const bytes = self.results.get(key.hash) orelse return status(alloc, .not_found);
            return ok(alloc, try alloc.dupe(u8, bytes));
        }
        if (std.mem.eql(u8, method, Methods.update_action_result)) {
            self.result_updates += 1;
            const req = try proto.UpdateActionResultRequest.decode(alloc, frames[0]);
            defer req.freeDecoded(alloc);
            const ar = req.action_result.?;
            if (ar.exit_code != 0) return status(alloc, .invalid_argument);
            if (ar.output_files.len > cache_client.max_action_result_blobs) return status(alloc, .invalid_argument);
            for (ar.output_files) |f| {
                if (!self.blobs.contains((try f.digest.?.toCas()).hash)) return status(alloc, .failed_precondition);
            }
            for ([_]?proto.Digest{ ar.stdout_digest, ar.stderr_digest }) |sd| {
                const d = try (sd orelse continue).toCas();
                if (d.size_bytes > 0 and !self.blobs.contains(d.hash)) return status(alloc, .failed_precondition);
            }
            const encoded = try ar.encode(self.gpa);
            const gop = try self.results.getOrPut(self.gpa, (try req.action_digest.?.toCas()).hash);
            if (gop.found_existing) self.gpa.free(gop.value_ptr.*);
            gop.value_ptr.* = encoded;
            return ok(alloc, try alloc.dupe(u8, ""));
        }
        if (std.mem.eql(u8, method, Methods.find_missing_blobs)) {
            const t = Io.Timestamp.now(self.io, .awake).nanoseconds;
            if (self.find_missing_limit) |limit| {
                var recent: usize = 0;
                for (self.find_missing_times.items) |prev| {
                    if (t - prev < 10 * std.time.ns_per_s) recent += 1;
                }
                if (recent >= limit) {
                    self.refused_calls += 1;
                    return status(alloc, .resource_exhausted);
                }
            }
            try self.find_missing_times.append(self.gpa, t);
            const req = try proto.FindMissingBlobsRequest.decode(alloc, frames[0]);
            defer req.freeDecoded(alloc);
            var missing: std.ArrayList(proto.Digest) = .empty;
            defer missing.deinit(alloc);
            for (req.blob_digests) |pd| {
                if (!self.blobs.contains((try pd.toCas()).hash)) try missing.append(alloc, pd);
            }
            return ok(alloc, try (proto.FindMissingBlobsResponse{ .missing_blob_digests = missing.items }).encode(alloc));
        }
        if (std.mem.eql(u8, method, Methods.batch_update_blobs)) {
            const req = try proto.BatchUpdateBlobsRequest.decode(alloc, frames[0]);
            defer req.freeDecoded(alloc);
            if (req.requests.len > cache_client.max_batch_entries) return status(alloc, .invalid_argument);
            for (req.requests) |r| {
                if (!CasDigest.fromBytes(r.data).eql(try r.digest.?.toCas())) return status(alloc, .invalid_argument);
                try self.putBlob(r.data);
                self.blob_uploads += 1;
            }
            return ok(alloc, try (proto.BatchUpdateBlobsResponse{}).encode(alloc));
        }
        if (std.mem.eql(u8, method, Methods.batch_read_blobs)) {
            self.batch_reads += 1;
            const req = try proto.BatchReadBlobsRequest.decode(alloc, frames[0]);
            defer req.freeDecoded(alloc);
            if (req.digests.len > cache_client.max_batch_entries) return status(alloc, .invalid_argument);
            const resps = try alloc.alloc(proto.BatchReadBlobsResponse.Response, req.digests.len);
            defer alloc.free(resps);
            for (req.digests, resps) |pd, *r| {
                r.* = if (self.blobs.get((try pd.toCas()).hash)) |data|
                    .{ .digest = pd, .data = data }
                else
                    .{ .digest = pd, .status = .{ .code = @backingInt(grpc.StatusCode.not_found) } };
            }
            return ok(alloc, try (proto.BatchReadBlobsResponse{ .responses = resps }).encode(alloc));
        }
        return status(alloc, .unimplemented);
    }

    fn ok(alloc: Allocator, payload: []u8) !grpc.RpcResponse {
        errdefer alloc.free(payload);
        const msgs = try alloc.alloc([]const u8, 1);
        msgs[0] = payload;
        return .{ .allocator = alloc, .http_status = 200, .grpc_status = 0, .grpc_message = try alloc.dupe(u8, ""), .messages = msgs, .raw_body = payload };
    }

    fn status(alloc: Allocator, code: grpc.StatusCode) !grpc.RpcResponse {
        return .{
            .allocator = alloc,
            .http_status = 200,
            .grpc_status = @backingInt(code),
            .grpc_message = try alloc.dupe(u8, @tagName(code)),
            .messages = try alloc.alloc([]const u8, 0),
            .raw_body = try alloc.dupe(u8, ""),
        };
    }
};

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    cfg: BuildConfig,
    rules: wat_fixture.TemplateCompiler = .{},
    warnings: Io.Writer.Allocating,

    fn init(io: Io, gpa: Allocator) !*Fixture {
        const f = try gpa.create(Fixture);
        errdefer gpa.destroy(f);
        f.* = .{
            .tmp = std.testing.tmpDir(.{ .iterate = true }),
            .root = undefined,
            .cfg = BuildConfig.init(gpa, "linux", "x86_64"),
            .warnings = .init(gpa),
        };
        f.root = try f.tmp.dir.realPathFileAlloc(io, ".", gpa);
        try executor_e2e.createThreeStepFixture(io, f.tmp.dir);
        return f;
    }

    fn deinit(self: *Fixture, gpa: Allocator) void {
        self.warnings.deinit();
        self.cfg.deinit();
        gpa.free(self.root);
        self.tmp.cleanup();
        gpa.destroy(self);
    }

    fn wipe(self: *Fixture, io: Io) void {
        executor_mod.cleanupSandboxDir(io, self.tmp.dir, ".sindri");
        executor_mod.cleanupSandboxDir(io, self.tmp.dir, "sindri-out");
    }

    fn build(self: *Fixture, io: Io, gpa: Allocator, cache: pipeline.RemoteCacheConfig) !pipeline.BuildSummary {
        return self.buildLabels(io, gpa, cache, &.{"//apps/c:out"});
    }

    fn buildLabels(self: *Fixture, io: Io, gpa: Allocator, cache: pipeline.RemoteCacheConfig, labels: []const []const u8) !pipeline.BuildSummary {
        return pipeline.buildTarget(io, gpa, .{
            .workspace_root = self.root,
            .target_labels = labels,
            .config = &self.cfg,
            .rule_compiler = self.rules.compiler(),
            .max_jobs = 2,
            .warn_writer = &self.warnings.writer,
            .remote = .{ .instance_name = "main", .cache = cache },
        });
    }

    fn expectOutput(self: *Fixture, io: Io, gpa: Allocator) !void {
        const out = try self.tmp.dir.readFileAlloc(io, "sindri-out/apps/c/c.final", gpa, .limited(4096));
        defer gpa.free(out);
        try std.testing.expectEqualStrings(final_output, out);
    }

    fn cacheWarnings(self: *Fixture) usize {
        return std.mem.count(u8, self.warnings.written(), "warning: remote cache");
    }

    fn casTmpEntries(self: *Fixture, io: Io) !usize {
        var dir = try self.tmp.dir.openDir(io, ".sindri/cas/tmp", .{ .iterate = true });
        defer dir.close(io);
        var n: usize = 0;
        var it = dir.iterate();
        while (try it.next(io)) |_| n += 1;
        return n;
    }
};

const fixture_rules = 1;

const output_a = "[A:libA]";
const output_b = "[A:libA]+[B:infraB]";

test "remote cache: build, wipe .sindri/, rebuild executes nothing and downloads every output" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const f = try Fixture.init(io, gpa);
    defer f.deinit(gpa);
    var server = InProcessCache.init(io, gpa);
    defer server.deinit();
    const cache: pipeline.RemoteCacheConfig = .{ .transport = server.transport(), .upload = true };

    var cold = try f.build(io, gpa, cache);
    defer cold.deinit();
    try std.testing.expectEqual(@as(usize, 3), cold.stats.executed);
    try std.testing.expectEqual(@as(usize, 3), cold.remote_cache_uploads);
    try std.testing.expectEqual(@as(usize, 3 + fixture_rules), server.result_updates);
    try std.testing.expectEqual(@as(usize, 3 + fixture_rules), cold.remote_blobs_uploaded);

    f.wipe(io);
    var warm = try f.build(io, gpa, cache);
    defer warm.deinit();
    try std.testing.expectEqual(@as(usize, 0), warm.stats.executed);
    try std.testing.expectEqual(@as(usize, 3), warm.stats.cache_hits);
    try std.testing.expectEqual(@as(usize, 3), warm.remote_cache_hits);
    try std.testing.expectEqual(@as(usize, 3 + fixture_rules), warm.remote_blobs_downloaded);
    try std.testing.expectEqual(@as(usize, 3 + fixture_rules), server.result_updates);
    try f.expectOutput(io, gpa);

    const lookups = server.lookups;
    var local = try f.build(io, gpa, cache);
    defer local.deinit();
    try std.testing.expectEqual(@as(usize, 3), local.stats.cache_hits);
    try std.testing.expectEqual(@as(usize, 0), local.remote_cache_hits);
    try std.testing.expectEqual(lookups, server.lookups);
    try std.testing.expectEqual(@as(usize, 0), f.cacheWarnings());
}

test "remote cache: a cold local store takes every compiled rule from the cache and compiles none" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const f = try Fixture.init(io, gpa);
    defer f.deinit(gpa);
    var server = InProcessCache.init(io, gpa);
    defer server.deinit();

    var cold = try f.build(io, gpa, .{ .transport = server.transport(), .upload = true });
    defer cold.deinit();
    const rules = cold.rule_stats.compile_misses;
    try std.testing.expect(rules > 0);
    try std.testing.expectEqual(rules, f.rules.compiles);

    f.wipe(io);
    const updates = server.result_updates;
    var warm = try f.build(io, gpa, .{ .transport = server.transport(), .upload = false });
    defer warm.deinit();
    try std.testing.expectEqual(@as(usize, 0), warm.rule_stats.compile_misses);
    try std.testing.expectEqual(rules, warm.rule_stats.compile_remote_hits);
    try std.testing.expectEqual(rules, f.rules.compiles);
    try std.testing.expectEqual(updates, server.result_updates);
    try f.expectOutput(io, gpa);
    try std.testing.expectEqual(@as(usize, 0), f.cacheWarnings());
}

test "remote cache: a rule entry whose Wasm blob is gone compiles the rule and stores it again" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const f = try Fixture.init(io, gpa);
    defer f.deinit(gpa);
    var server = InProcessCache.init(io, gpa);
    defer server.deinit();
    const cache: pipeline.RemoteCacheConfig = .{ .transport = server.transport(), .upload = true };

    var cold = try f.build(io, gpa, cache);
    defer cold.deinit();
    var hashes: std.ArrayList([32]u8) = .empty;
    defer hashes.deinit(gpa);
    var blobs = server.blobs.keyIterator();
    while (blobs.next()) |hash| try hashes.append(gpa, hash.*);
    for (hashes.items) |hash| server.dropBlob(.{ .hash = hash, .size_bytes = 0 });
    f.wipe(io);
    var warm = try f.build(io, gpa, cache);
    defer warm.deinit();
    try std.testing.expectEqual(@as(usize, 0), warm.rule_stats.compile_remote_hits);
    try std.testing.expectEqual(cold.rule_stats.compile_misses, warm.rule_stats.compile_misses);
    try f.expectOutput(io, gpa);

    f.wipe(io);
    var again = try f.build(io, gpa, cache);
    defer again.deinit();
    try std.testing.expectEqual(@as(usize, 0), again.rule_stats.compile_misses);
    try std.testing.expectEqual(cold.rule_stats.compile_misses, again.rule_stats.compile_remote_hits);
}

test "remote cache: a hit whose output blob is gone re-executes the action and the build succeeds" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const f = try Fixture.init(io, gpa);
    defer f.deinit(gpa);
    var server = InProcessCache.init(io, gpa);
    defer server.deinit();
    const cache: pipeline.RemoteCacheConfig = .{ .transport = server.transport(), .upload = true };

    var cold = try f.build(io, gpa, cache);
    defer cold.deinit();

    server.dropBlob(CasDigest.fromBytes("[A:libA]+[B:infraB]"));
    f.wipe(io);
    var warm = try f.build(io, gpa, cache);
    defer warm.deinit();
    try std.testing.expectEqual(@as(usize, 1), warm.stats.executed);
    try std.testing.expectEqual(@as(usize, 2), warm.remote_cache_hits);
    try f.expectOutput(io, gpa);
    try std.testing.expectEqual(@as(usize, 0), f.cacheWarnings());
}

test "remote cache: a cache that fails every call still builds, with one warning" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const f = try Fixture.init(io, gpa);
    defer f.deinit(gpa);
    var server = InProcessCache.init(io, gpa);
    defer server.deinit();
    server.broken = true;

    var sum = try f.build(io, gpa, .{ .transport = server.transport(), .upload = true });
    defer sum.deinit();
    try std.testing.expectEqual(@as(usize, 3), sum.stats.executed);
    try std.testing.expectEqual(@as(usize, 0), sum.remote_cache_uploads);
    try f.expectOutput(io, gpa);
    try std.testing.expectEqual(@as(usize, 1), f.cacheWarnings());
}

test "remote cache: an unreachable cache warns with the CURLcode and libcurl's text, never the token" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const f = try Fixture.init(io, gpa);
    defer f.deinit(gpa);
    const token = "s3cr3t-token-value";

    const listen_addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var closed = try listen_addr.listen(io, .{ .reuse_address = true });
    const endpoint = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}", .{closed.socket.address.getPort()});
    defer gpa.free(endpoint);
    closed.deinit(io);

    var sum = try f.build(io, gpa, .{ .endpoint = endpoint, .wire = .grpc_web, .token = token, .upload = true });
    defer sum.deinit();
    try f.expectOutput(io, gpa);
    try std.testing.expectEqual(@as(usize, 1), f.cacheWarnings());

    const prefix = "warning: remote cache lookup failed (CurlPerformFailed: curl 7, ";
    const out = f.warnings.written();
    const start = std.mem.find(u8, out, prefix) orelse return error.TestUnexpectedResult;
    const line = out[start..][0 .. std.mem.findScalar(u8, out[start..], '\n') orelse return error.TestUnexpectedResult];
    try std.testing.expect(std.mem.endsWith(u8, line, "); building locally"));
    try std.testing.expect(line.len > prefix.len + "); building locally".len);
    try std.testing.expect(std.mem.find(u8, out, token) == null);
    try std.testing.expect(std.ascii.findIgnoreCase(out, "authorization") == null);
    try std.testing.expect(std.ascii.findIgnoreCase(out, "bearer") == null);
}

test "remote cache: without uploads a build reads the cache but writes nothing" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const f = try Fixture.init(io, gpa);
    defer f.deinit(gpa);
    var server = InProcessCache.init(io, gpa);
    defer server.deinit();

    var sum = try f.build(io, gpa, .{ .transport = server.transport(), .upload = false });
    defer sum.deinit();
    try std.testing.expectEqual(@as(usize, 3), sum.stats.executed);
    try std.testing.expectEqual(@as(usize, 3 + fixture_rules), server.lookups);
    try std.testing.expectEqual(@as(usize, 0), server.result_updates);
    try std.testing.expectEqual(@as(usize, 0), server.blob_uploads);
    try std.testing.expectEqual(@as(usize, 0), sum.remote_cache_uploads);
}

test "remote cache: an action killed at its target's timeout fails with its label and is never uploaded" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const f = try Fixture.init(io, gpa);
    defer f.deinit(gpa);
    var server = InProcessCache.init(io, gpa);
    defer server.deinit();

    try f.tmp.dir.writeFile(io, .{
        .sub_path = "apps/c/BUILD.kdl",
        .data =
        \\genrule "out" {
        \\    srcs "src/c.txt"
        \\    deps "//infra/b:mod"
        \\    outs "c.final"
        \\    cmd "echo before-hang; : > apps/c/c.final; sleep 300"
        \\    timeout "1s"
        \\}
        \\
        ,
    });
    var diag = sindri_diag.Diagnostic.init(gpa);
    defer diag.deinit();
    const result = pipeline.buildTarget(io, gpa, .{
        .workspace_root = f.root,
        .target_labels = &.{"//apps/c:out"},
        .config = &f.cfg,
        .rule_compiler = f.rules.compiler(),
        .max_jobs = 2,
        .warn_writer = &f.warnings.writer,
        .diagnostic = &diag,
        .remote = .{ .instance_name = "main", .cache = .{ .transport = server.transport(), .upload = true } },
    });
    if (result) |summary| {
        var s = summary;
        s.deinit();
        return error.TestUnexpectedResult;
    } else |_| {}
    const msg = diag.get().?;
    try std.testing.expect(std.mem.startsWith(u8, msg, "action //apps/c:out#0 failed (timed out after 1s; killed with its process group)"));
    try std.testing.expect(std.mem.find(u8, msg, "before-hang") != null);
    try std.testing.expectEqual(@as(usize, 2 + fixture_rules), server.result_updates);
}

test "remote cache: an execution block with properties changes neither local action keys nor remote-cache keys" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const f = try Fixture.init(io, gpa);
    defer f.deinit(gpa);
    var server = InProcessCache.init(io, gpa);
    defer server.deinit();
    const cache: pipeline.RemoteCacheConfig = .{ .transport = server.transport(), .upload = true };

    var cold = try f.build(io, gpa, cache);
    defer cold.deinit();
    try std.testing.expectEqual(@as(usize, 3), cold.stats.executed);

    const ws = try f.tmp.dir.readFileAlloc(io, "WORKSPACE.kdl", gpa, .limited(64 * 1024));
    defer gpa.free(ws);
    const with_block = try std.mem.concat(gpa, u8, &.{
        ws,
        \\execution {
        \\    platform os="linux" arch="x86_64" {
        \\        property "OSFamily" "linux"
        \\        property "ISA" "x86-64"
        \\    }
        \\}
        \\
    });
    defer gpa.free(with_block);
    try f.tmp.dir.writeFile(io, .{ .sub_path = "WORKSPACE.kdl", .data = with_block });

    var local = try f.build(io, gpa, cache);
    defer local.deinit();
    try std.testing.expectEqual(@as(usize, 0), local.stats.executed);
    try std.testing.expectEqual(@as(usize, 3), local.stats.cache_hits);

    f.wipe(io);
    var remote = try f.build(io, gpa, cache);
    defer remote.deinit();
    try std.testing.expectEqual(@as(usize, 0), remote.stats.executed);
    try std.testing.expectEqual(@as(usize, 3), remote.remote_cache_hits);
    try f.expectOutput(io, gpa);
}

test "remote cache: results uploaded from one host platform are not served to another" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const f = try Fixture.init(io, gpa);
    defer f.deinit(gpa);
    var server = InProcessCache.init(io, gpa);
    defer server.deinit();

    var mac = try f.build(io, gpa, .{ .transport = server.transport(), .upload = true, .platform = .{ .os = "macos", .arch = "aarch64" } });
    defer mac.deinit();
    f.wipe(io);
    var linux = try f.build(io, gpa, .{ .transport = server.transport(), .upload = true, .platform = .{ .os = "linux", .arch = "x86_64" } });
    defer linux.deinit();
    try std.testing.expectEqual(@as(usize, 3), linux.stats.executed);
    try std.testing.expectEqual(@as(usize, 0), linux.remote_cache_hits);
    try std.testing.expectEqual(@as(usize, fixture_rules), linux.rule_stats.compile_remote_hits);
    try std.testing.expectEqual(@as(usize, 6 + fixture_rules), server.result_updates);
}

test "a remote-cache hit made for another platform is never served to a host build from the local action cache" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const f = try Fixture.init(io, gpa);
    defer f.deinit(gpa);
    var server = InProcessCache.init(io, gpa);
    defer server.deinit();
    const other: caching_executor.Platform = .{ .os = "other", .arch = "other" };

    var seeded = try f.build(io, gpa, .{ .transport = server.transport(), .upload = true, .platform = other });
    seeded.deinit();
    f.wipe(io);
    var fetched = try f.build(io, gpa, .{ .transport = server.transport(), .platform = other });
    defer fetched.deinit();
    try std.testing.expectEqual(@as(usize, 0), fetched.stats.executed);
    try std.testing.expectEqual(@as(usize, 3), fetched.remote_cache_hits);

    var host = try f.build(io, gpa, .{});
    defer host.deinit();
    try std.testing.expectEqual(@as(usize, 3), host.stats.executed);
    try f.expectOutput(io, gpa);
}

test "the local action key of a toolchain-less action names the execution platform, not the target platform" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const f = try Fixture.init(io, gpa);
    defer f.deinit(gpa);

    var cold = try f.build(io, gpa, .{});
    defer cold.deinit();
    try std.testing.expectEqual(@as(usize, 3), cold.stats.executed);

    f.cfg.deinit();
    f.cfg = BuildConfig.init(gpa, "other", "other");
    var other_target = try f.build(io, gpa, .{});
    defer other_target.deinit();
    try std.testing.expectEqual(@as(usize, 0), other_target.stats.executed);
    try std.testing.expectEqual(@as(usize, 3), other_target.stats.cache_hits);
}

test "remote cache over gRPC-web: blobs above the batch threshold round-trip through the HTTP blob path" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const f = try Fixture.init(io, gpa);
    defer f.deinit(gpa);
    var server = InProcessCache.init(io, gpa);
    defer server.deinit();

    var cold = try f.build(io, gpa, server.grpcWeb());
    defer cold.deinit();
    try std.testing.expectEqual(@as(usize, 3), cold.remote_cache_uploads);
    try std.testing.expectEqual(@as(usize, 2 + fixture_rules), server.http_puts);
    try std.testing.expectEqual(@as(usize, 1), server.blob_uploads);

    f.wipe(io);
    var warm = try f.build(io, gpa, server.grpcWeb());
    defer warm.deinit();
    try std.testing.expectEqual(@as(usize, 0), warm.stats.executed);
    try std.testing.expectEqual(@as(usize, 3), warm.remote_cache_hits);
    try std.testing.expectEqual(@as(usize, 2 + fixture_rules), server.http_gets);
    try f.expectOutput(io, gpa);
    try std.testing.expectEqual(@as(usize, 0), f.cacheWarnings());
}

test "remote cache over gRPC-web: an HTTP download with the wrong digest is discarded and the action re-executes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const f = try Fixture.init(io, gpa);
    defer f.deinit(gpa);
    var server = InProcessCache.init(io, gpa);
    defer server.deinit();

    var cold = try f.build(io, gpa, server.grpcWeb());
    defer cold.deinit();

    server.corrupt = CasDigest.fromBytes(final_output).hash;
    f.wipe(io);
    var warm = try f.build(io, gpa, server.grpcWeb());
    defer warm.deinit();
    try std.testing.expectEqual(@as(usize, 1), warm.stats.executed);
    try std.testing.expectEqual(@as(usize, 2), warm.remote_cache_hits);
    try f.expectOutput(io, gpa);
    try std.testing.expectEqual(@as(usize, 0), try f.casTmpEntries(io));
    try std.testing.expectEqual(@as(usize, 0), f.cacheWarnings());
}

test "remote cache: an action with an output over the upload limit is not uploaded and the build succeeds" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const f = try Fixture.init(io, gpa);
    defer f.deinit(gpa);
    var server = InProcessCache.init(io, gpa);
    defer server.deinit();

    var config = server.grpcWeb();
    config.max_upload_blob_bytes = output_a.len;
    var cold = try f.build(io, gpa, config);
    defer cold.deinit();
    try std.testing.expectEqual(@as(usize, 3), cold.stats.executed);
    try std.testing.expectEqual(@as(usize, 1), cold.remote_cache_uploads);
    try std.testing.expectEqual(@as(usize, 1), server.result_updates);
    try std.testing.expectEqual(@as(usize, 0), server.http_puts);
    try f.expectOutput(io, gpa);
    try std.testing.expectEqual(@as(usize, 1), f.cacheWarnings());

    f.wipe(io);
    var warm = try f.build(io, gpa, config);
    defer warm.deinit();
    try std.testing.expectEqual(@as(usize, 2), warm.stats.executed);
    try std.testing.expectEqual(@as(usize, 1), warm.remote_cache_hits);
}

test "remote cache over gRPC-web: a blob the cache refuses as too large skips that action's upload" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const f = try Fixture.init(io, gpa);
    defer f.deinit(gpa);
    var server = InProcessCache.init(io, gpa);
    defer server.deinit();
    server.put_limit = output_b.len;

    var cold = try f.build(io, gpa, server.grpcWeb());
    defer cold.deinit();
    try std.testing.expectEqual(@as(usize, 3), cold.stats.executed);
    try std.testing.expectEqual(@as(usize, 2), cold.remote_cache_uploads);
    try std.testing.expectEqual(@as(usize, 2), server.result_updates);
    try f.expectOutput(io, gpa);
    try std.testing.expectEqual(@as(usize, 1), f.cacheWarnings());
}

test "remote cache: a rate-limited cache pauses instead of turning off, and the build succeeds" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const f = try Fixture.init(io, gpa);
    defer f.deinit(gpa);
    var server = InProcessCache.init(io, gpa);
    defer server.deinit();
    server.rate_limited = true;

    var sum = try f.build(io, gpa, .{ .transport = server.transport(), .upload = true });
    defer sum.deinit();
    try std.testing.expectEqual(@as(usize, 3), sum.stats.executed);
    try std.testing.expectEqual(@as(usize, 0), sum.remote_cache_uploads);
    try f.expectOutput(io, gpa);
    try std.testing.expectEqual(@as(usize, 1), f.cacheWarnings());
    try std.testing.expectEqual(@as(usize, 1), server.calls);
}

test "remote cache over gRPC-web: an HTTP 429 on an upload skips it and the build succeeds" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const f = try Fixture.init(io, gpa);
    defer f.deinit(gpa);
    var server = InProcessCache.init(io, gpa);
    defer server.deinit();

    var other = server.grpcWeb();
    other.platform = .{ .os = "other", .arch = "other" };
    var seeded = try f.build(io, gpa, other);
    seeded.deinit();
    f.wipe(io);

    var config = server.grpcWeb();
    config.blob_store = .{ .ptr = &server, .vtable = &.{ .put = rateLimitedPut, .get = InProcessCache.httpGet } };
    var sum = try f.build(io, gpa, config);
    defer sum.deinit();
    try std.testing.expectEqual(@as(usize, 3), sum.stats.executed);
    try std.testing.expectEqual(@as(usize, 1), sum.remote_cache_uploads);
    try f.expectOutput(io, gpa);
    try std.testing.expectEqual(@as(usize, 1), f.cacheWarnings());
}

fn rateLimitedPut(_: *anyopaque, _: Io, _: CasDigest, _: Io.File) anyerror!void {
    return error.RemoteRateLimited;
}

fn writeManyOutputsRule(io: Io, gpa: Allocator, dir: Io.Dir, name: []const u8, count: usize, pad: usize) !void {
    var outs: Io.Writer.Allocating = .init(gpa);
    defer outs.deinit();
    for (0..count) |i| try outs.writer.print("{s}\"libs/m/{s}/{d}\"", .{ if (i == 0) "" else ",", name, i });

    const template = try std.fmt.allocPrint(gpa,
        \\{{"depsets":[{{"direct":[],"generated":[],"transitive":[]}},{{"direct":[],"generated":[{s}],"transitive":[]}}],
    ++
        \\"actions":[{{"argv":["/bin/sh","-c","mkdir -p libs/m/{s} && i=0; while [ $i -lt {d} ]; do printf '{s}-%s' $i > libs/m/{s}/$i; [ {d} -eq 0 ] || head -c {d} /dev/zero >> libs/m/{s}/$i; i=$((i+1)); done"],
    ++
        \\"env":[{{"key":"PATH","value":"/usr/bin:/bin"}}],"input_depset":0,"outputs":[{s}],"platform_properties":[]}}],
    ++
        \\"run_spec":null,"providers":[{{"name":"DefaultInfo","fields":[{{"key":"files","value":{{"type":"depset","value":1}}}}]}}]}}
    , .{ outs.written(), name, count, name, name, pad, pad, name, outs.written() });
    defer gpa.free(template);
    const rule_path = try std.fmt.allocPrint(gpa, "rules/{s}.zig", .{name});
    defer gpa.free(rule_path);
    const src = try wat_fixture.withMatchingDeclaration(gpa, template);
    defer gpa.free(src);
    try dir.writeFile(io, .{ .sub_path = rule_path, .data = src });

    try dir.createDirPath(io, "libs/m");
    const existing = dir.readFileAlloc(io, "libs/m/BUILD.kdl", gpa, .unlimited) catch |err| switch (err) {
        error.FileNotFound => try gpa.dupe(u8, ""),
        else => return err,
    };
    defer gpa.free(existing);
    const all = try std.fmt.allocPrint(gpa, "{s}{s} \"{s}\" {{\n}}\n", .{ existing, name, name });
    defer gpa.free(all);
    try dir.writeFile(io, .{ .sub_path = "libs/m/BUILD.kdl", .data = all });
}

test "remote cache: an action referencing more than 500 blobs is not uploaded; one with 500 round-trips" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const f = try Fixture.init(io, gpa);
    defer f.deinit(gpa);
    const at_cap = cache_client.max_action_result_blobs;
    try writeManyOutputsRule(io, gpa, f.tmp.dir, "fits", at_cap, 0);
    try writeManyOutputsRule(io, gpa, f.tmp.dir, "over", at_cap + 1, 0);
    var server = InProcessCache.init(io, gpa);
    defer server.deinit();
    const cache: pipeline.RemoteCacheConfig = .{ .transport = server.transport(), .upload = true };
    const labels: []const []const u8 = &.{ "//libs/m:fits", "//libs/m:over" };

    var cold = try f.buildLabels(io, gpa, cache, labels);
    defer cold.deinit();
    try std.testing.expectEqual(@as(usize, 2), cold.stats.executed);
    try std.testing.expectEqual(@as(usize, 1), cold.remote_cache_uploads);
    try std.testing.expectEqual(@as(usize, 3), server.result_updates);
    try std.testing.expectEqual(at_cap + 2, server.blob_uploads);
    try std.testing.expectEqual(@as(usize, 1), f.cacheWarnings());

    f.wipe(io);
    var warm = try f.buildLabels(io, gpa, cache, labels);
    defer warm.deinit();
    try std.testing.expectEqual(@as(usize, 1), warm.stats.executed);
    try std.testing.expectEqual(@as(usize, 1), warm.remote_cache_hits);
    try std.testing.expectEqual(at_cap + 2, warm.remote_blobs_downloaded);
}

test "remote cache: a build finishing many actions at once stays within the FindMissingBlobs rate limit" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const f = try Fixture.init(io, gpa);
    defer f.deinit(gpa);
    const small = 40;
    const large = 30;
    var labels: std.ArrayList([]const u8) = .empty;
    defer {
        for (labels.items) |l| gpa.free(l);
        labels.deinit(gpa);
    }
    for (0..small + large) |i| {
        const name = try std.fmt.allocPrint(gpa, "{s}{d}", .{ if (i < small) "small" else "large", i });
        defer gpa.free(name);
        try writeManyOutputsRule(io, gpa, f.tmp.dir, name, 2, if (i < small) 0 else 64 * 1024);
        try labels.append(gpa, try std.fmt.allocPrint(gpa, "//libs/m:{s}", .{name}));
    }
    var server = InProcessCache.init(io, gpa);
    defer server.deinit();
    server.find_missing_limit = 20;
    const cache: pipeline.RemoteCacheConfig = .{ .transport = server.transport(), .upload = true };

    var cold = try f.buildLabels(io, gpa, cache, labels.items);
    defer cold.deinit();
    try std.testing.expectEqual(@as(usize, small + large), cold.stats.executed);
    try std.testing.expectEqual(@as(usize, small + large), cold.remote_cache_uploads);
    try std.testing.expectEqual(@as(usize, 0), server.refused_calls);
    try std.testing.expectEqual(@as(usize, 0), f.cacheWarnings());
    try std.testing.expect(server.find_missing_times.items.len > 0);

    f.wipe(io);
    var warm = try f.buildLabels(io, gpa, cache, labels.items);
    defer warm.deinit();
    try std.testing.expectEqual(@as(usize, 0), warm.stats.executed);
    try std.testing.expectEqual(@as(usize, small + large), warm.remote_cache_hits);
}

test "remote cache (gated): live REAPI server via SINDRI_TEST_REMOTE_CACHE" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const endpoint = std.testing.environ.getPosix("SINDRI_TEST_REMOTE_CACHE") orelse return error.SkipZigTest;
    if (endpoint.len == 0) return error.SkipZigTest;

    const f = try Fixture.init(io, gpa);
    defer f.deinit(gpa);
    var cold = try f.build(io, gpa, .{ .endpoint = endpoint, .upload = true });
    defer cold.deinit();
    try std.testing.expectEqual(@as(usize, 0), f.cacheWarnings());
    try std.testing.expectEqual(@as(usize, 3), cold.stats.executed + cold.remote_cache_hits);

    f.wipe(io);
    var warm = try f.build(io, gpa, .{ .endpoint = endpoint, .upload = true });
    defer warm.deinit();
    try std.testing.expectEqual(@as(usize, 0), f.cacheWarnings());
    try std.testing.expectEqual(@as(usize, 0), warm.stats.executed);
    try std.testing.expectEqual(@as(usize, 3), warm.remote_cache_hits);
    try f.expectOutput(io, gpa);
}

const StreamHost = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    cas: local_cas.LocalCas,
    ac: action_cache.ActionCache,
    client: cache_client.CacheClient,
    caching: caching_executor.CachingExecutor,
    layered: caching_executor.Layered,
    stdout: []const u8 = "",
    stderr: []const u8 = "",

    const output = "built";
    const action: ir.Action = .{ .argv = &.{"build"}, .env = &.{}, .input_depset = 0, .outputs = &.{"out.txt"}, .platform_properties = &.{} };

    fn localDigest() CasDigest {
        return CasDigest.fromBytes("stream-action");
    }

    fn request() executor_mod.ExecuteRequest {
        return .{ .action = action, .action_digest = localDigest(), .input_root_digest = CasDigest.empty };
    }

    fn init(io: Io, gpa: Allocator, server: *InProcessCache, config: caching_executor.Config) !*StreamHost {
        const h = try gpa.create(StreamHost);
        errdefer gpa.destroy(h);
        h.tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer h.tmp.cleanup();
        h.root = try h.tmp.dir.realPathFileAlloc(io, ".", gpa);
        errdefer gpa.free(h.root);
        h.cas = try local_cas.LocalCas.init(io, gpa, h.root);
        errdefer h.cas.deinit(io);
        h.ac = try action_cache.ActionCache.init(io, gpa, h.root);
        errdefer h.ac.deinit(io);
        h.client = try cache_client.CacheClient.init(gpa, server.transport(), .{});
        h.stdout = "";
        h.stderr = "";
        h.caching = caching_executor.CachingExecutor.init(&h.client, &h.cas, &h.ac, config);
        h.layered = h.caching.over(.{ .ptr = h, .vtable = &.{ .execute = run } });
        return h;
    }

    fn deinit(self: *StreamHost, io: Io, gpa: Allocator) void {
        self.client.deinit();
        self.ac.deinit(io);
        self.cas.deinit(io);
        gpa.free(self.root);
        self.tmp.cleanup();
        gpa.destroy(self);
    }

    fn run(ptr: *anyopaque, io: Io, allocator: Allocator, _: executor_mod.ExecuteRequest) anyerror!action_cache.ActionResult {
        const self: *StreamHost = @ptrCast(@alignCast(ptr));
        const out = try self.cas.putBytes(io, output);
        const stdout = try self.cas.putBytes(io, self.stdout);
        const stderr = try self.cas.putBytes(io, self.stderr);
        return action_cache.ActionResult.create(allocator, &.{.{ .path = "out.txt", .digest = out }}, 0, stdout, stderr);
    }

    fn execute(self: *StreamHost, io: Io, gpa: Allocator) !void {
        var r = try self.layered.execute(io, gpa, request());
        r.deinit();
    }

    fn lookup(self: *StreamHost, io: Io, gpa: Allocator) !?action_cache.ActionResult {
        return self.caching.checkCache(io, gpa, request());
    }

    fn localEntry(self: *StreamHost, io: Io, gpa: Allocator) !?action_cache.ActionResult {
        return self.ac.get(io, gpa, &self.cas, action_key.localActionKey(action, localDigest(), .{ .os = caching_executor.Platform.host.os, .arch = caching_executor.Platform.host.arch }));
    }
};

fn seedResult(server: *InProcessCache, ar: proto.ActionResult) !void {
    const key = caching_executor.cacheKey(StreamHost.localDigest(), .host);
    const gop = try server.results.getOrPut(server.gpa, key.hash);
    if (gop.found_existing) server.gpa.free(gop.value_ptr.*);
    gop.value_ptr.* = try ar.encode(server.gpa);
}

fn storedResult(server: *InProcessCache, gpa: Allocator) !proto.ActionResult {
    const key = caching_executor.cacheKey(StreamHost.localDigest(), .host);
    return proto.ActionResult.decode(gpa, server.results.get(key.hash).?);
}

test "remote cache: an upload carries the stdout and stderr blobs and digests, and a hit fetches them in the same batch" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var server = InProcessCache.init(io, gpa);
    defer server.deinit();

    const writer = try StreamHost.init(io, gpa, &server, .{ .upload = true });
    defer writer.deinit(io, gpa);
    writer.stdout = "compiled 3 files\n";
    writer.stderr = "warning: unused variable\n";
    try writer.execute(io, gpa);
    try std.testing.expectEqual(@as(usize, 1), server.result_updates);
    try std.testing.expectEqual(@as(usize, 3), server.blob_uploads);

    const stored = try storedResult(&server, gpa);
    defer stored.freeDecoded(gpa);
    const stdout_d = CasDigest.fromBytes(writer.stdout);
    const stderr_d = CasDigest.fromBytes(writer.stderr);
    try std.testing.expect((try stored.stdout_digest.?.toCas()).eql(stdout_d));
    try std.testing.expect((try stored.stderr_digest.?.toCas()).eql(stderr_d));

    const reader = try StreamHost.init(io, gpa, &server, .{});
    defer reader.deinit(io, gpa);
    var hit = (try reader.lookup(io, gpa)).?;
    defer hit.deinit();
    try std.testing.expectEqual(@as(usize, 1), server.batch_reads);
    try std.testing.expect(hit.stdout_digest.eql(stdout_d));
    try std.testing.expect(hit.stderr_digest.eql(stderr_d));
    const replayed = try reader.cas.getBytes(io, gpa, stdout_d);
    defer gpa.free(replayed);
    try std.testing.expectEqualStrings(writer.stdout, replayed);
    try std.testing.expect(reader.cas.contains(io, stderr_d));

    var local = (try reader.localEntry(io, gpa)).?;
    defer local.deinit();
    try std.testing.expect(local.stdout_digest.eql(stdout_d));
    try std.testing.expect(local.stderr_digest.eql(stderr_d));
}

test "remote cache: empty stdout and stderr are neither uploaded nor fetched, and the hit records empty ones" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var server = InProcessCache.init(io, gpa);
    defer server.deinit();

    const writer = try StreamHost.init(io, gpa, &server, .{ .upload = true });
    defer writer.deinit(io, gpa);
    try writer.execute(io, gpa);
    try std.testing.expectEqual(@as(usize, 1), server.blob_uploads);
    const stored = try storedResult(&server, gpa);
    defer stored.freeDecoded(gpa);
    try std.testing.expect(stored.stdout_digest == null and stored.stderr_digest == null);

    const reader = try StreamHost.init(io, gpa, &server, .{});
    defer reader.deinit(io, gpa);
    var hit = (try reader.lookup(io, gpa)).?;
    defer hit.deinit();
    const empty = CasDigest.empty;
    try std.testing.expect(hit.stdout_digest.eql(empty) and hit.stderr_digest.eql(empty));
    try std.testing.expectEqual(@as(usize, 1), reader.client.stats.blobs_downloaded.load(.monotonic));
    var local = (try reader.localEntry(io, gpa)).?;
    local.deinit();
}

test "remote cache: a stdout over the upload limit is left out of the uploaded result, which is still cached" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var server = InProcessCache.init(io, gpa);
    defer server.deinit();

    const writer = try StreamHost.init(io, gpa, &server, .{ .upload = true, .max_upload_blob_bytes = 16 });
    defer writer.deinit(io, gpa);
    writer.stdout = "a line of output longer than the limit\n";
    writer.stderr = "short\n";
    try writer.execute(io, gpa);
    try std.testing.expectEqual(@as(usize, 1), server.result_updates);
    try std.testing.expect(!server.blobs.contains(CasDigest.fromBytes(writer.stdout).hash));
    const stored = try storedResult(&server, gpa);
    defer stored.freeDecoded(gpa);
    try std.testing.expect(stored.stdout_digest == null);
    try std.testing.expect((try stored.stderr_digest.?.toCas()).eql(CasDigest.fromBytes(writer.stderr)));
    try std.testing.expect(!writer.caching.warned_oversize.load(.monotonic));
}

test "remote cache: a result without stdout and stderr is a hit with empty ones" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var server = InProcessCache.init(io, gpa);
    defer server.deinit();
    try server.putBlob(StreamHost.output);
    var out_hex: [64]u8 = undefined;
    try seedResult(&server, .{ .output_files = &.{.{ .path = "out.txt", .digest = proto.Digest.fromCas(CasDigest.fromBytes(StreamHost.output), &out_hex) }} });

    const reader = try StreamHost.init(io, gpa, &server, .{});
    defer reader.deinit(io, gpa);
    var hit = (try reader.lookup(io, gpa)).?;
    defer hit.deinit();
    const empty = CasDigest.empty;
    try std.testing.expect(hit.stdout_digest.eql(empty) and hit.stderr_digest.eql(empty));
    var local = (try reader.localEntry(io, gpa)).?;
    defer local.deinit();
    try std.testing.expect(local.stdout_digest.eql(empty) and local.stderr_digest.eql(empty));
}

test "remote cache: inline stdout bytes of a hit land in LocalCas and its stderr blob is fetched" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var server = InProcessCache.init(io, gpa);
    defer server.deinit();
    const stderr = "from the cas\n";
    try server.putBlob(StreamHost.output);
    try server.putBlob(stderr);
    var out_hex: [64]u8 = undefined;
    var err_hex: [64]u8 = undefined;
    try seedResult(&server, .{
        .output_files = &.{.{ .path = "out.txt", .digest = proto.Digest.fromCas(CasDigest.fromBytes(StreamHost.output), &out_hex) }},
        .stdout_raw = "inline output\n",
        .stderr_digest = proto.Digest.fromCas(CasDigest.fromBytes(stderr), &err_hex),
    });

    const reader = try StreamHost.init(io, gpa, &server, .{});
    defer reader.deinit(io, gpa);
    var hit = (try reader.lookup(io, gpa)).?;
    defer hit.deinit();
    try std.testing.expect(hit.stdout_digest.eql(CasDigest.fromBytes("inline output\n")));
    const inline_bytes = try reader.cas.getBytes(io, gpa, hit.stdout_digest);
    defer gpa.free(inline_bytes);
    try std.testing.expectEqualStrings("inline output\n", inline_bytes);
    try std.testing.expect(reader.cas.contains(io, CasDigest.fromBytes(stderr)));
    var local = (try reader.localEntry(io, gpa)).?;
    defer local.deinit();
    try std.testing.expect(local.stdout_digest.eql(hit.stdout_digest));
}

test "remote cache: a hit whose stdout blob is gone is a miss, and re-running uploads it again" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var server = InProcessCache.init(io, gpa);
    defer server.deinit();

    const writer = try StreamHost.init(io, gpa, &server, .{ .upload = true });
    defer writer.deinit(io, gpa);
    writer.stdout = "compiled\n";
    try writer.execute(io, gpa);
    server.dropBlob(CasDigest.fromBytes(writer.stdout));

    const reader = try StreamHost.init(io, gpa, &server, .{ .upload = true });
    defer reader.deinit(io, gpa);
    reader.stdout = writer.stdout;
    try std.testing.expect((try reader.lookup(io, gpa)) == null);
    try std.testing.expect((try reader.localEntry(io, gpa)) == null);
    try reader.execute(io, gpa);
    try std.testing.expect(server.blobs.contains(CasDigest.fromBytes(writer.stdout).hash));
}
