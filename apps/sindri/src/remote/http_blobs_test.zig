const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const http_blobs = @import("http_blobs.zig");
const cache_client = @import("cache_client.zig");
const grpc = @import("grpc.zig");
const local_cas = @import("../cas/local_cas.zig");

const CasDigest = http_blobs.CasDigest;
const HttpBlobClient = http_blobs.HttpBlobClient;
const CacheClient = cache_client.CacheClient;
const LocalCas = local_cas.LocalCas;

const token = "blob-token-0123456789";

const BlobStub = struct {
    server: Io.net.Server,
    io: Io,
    dir: Io.Dir,
    plan: []const Reply,
    seen: []Seen,
    stored_target: [128]u8 = undefined,
    stored_target_len: usize = 0,
    stopped: std.atomic.Value(bool) = .init(false),

    const blob_name = "stored-blob";

    const Reply = union(enum) {
        store,
        status: std.http.Status,
        body: []const u8,
    };

    const Seen = struct {
        method: ?std.http.Method = null,
        target: [128]u8 = undefined,
        target_len: usize = 0,
        authorization: [64]u8 = undefined,
        authorization_len: usize = 0,
        content_length: ?u64 = null,
        body_len: u64 = 0,

        fn targetSlice(self: *const Seen) []const u8 {
            return self.target[0..self.target_len];
        }

        fn authorizationSlice(self: *const Seen) []const u8 {
            return self.authorization[0..self.authorization_len];
        }
    };

    fn copy(dest: []u8, len: *usize, src: []const u8) void {
        len.* = @min(dest.len, src.len);
        @memcpy(dest[0..len.*], src[0..len.*]);
    }

    fn serve(self: *BlobStub) void {
        for (self.plan, self.seen) |reply, *seen| {
            if (self.stopped.load(.acquire)) return;
            self.serveOne(reply, seen) catch {};
        }
    }

    fn wake(self: *BlobStub) void {
        self.stopped.store(true, .release);
        var stream = self.server.socket.address.connect(self.io, .{ .mode = .stream }) catch return;
        stream.close(self.io);
    }

    fn serveOne(self: *BlobStub, reply: Reply, seen: *Seen) !void {
        const io = self.io;
        var stream = try self.server.accept(io);
        defer stream.close(io);
        const read_deadline: std.posix.timeval = .{ .sec = 10, .usec = 0 };
        try std.posix.setsockopt(stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&read_deadline));

        var recv_buf: [16 * 1024]u8 = undefined;
        var send_buf: [16 * 1024]u8 = undefined;
        var net_reader = stream.reader(io, &recv_buf);
        var net_writer = stream.writer(io, &send_buf);
        var http_server = std.http.Server.init(&net_reader.interface, &net_writer.interface);
        var req = try http_server.receiveHead();

        seen.method = req.head.method;
        seen.content_length = req.head.content_length;
        copy(&seen.target, &seen.target_len, req.head.target);
        var it = req.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "authorization")) copy(&seen.authorization, &seen.authorization_len, h.value);
        }

        var body_buf: [16 * 1024]u8 = undefined;
        const body_reader = req.readerExpectNone(&body_buf);
        const stores = reply == .store and req.head.method == .PUT;
        if (stores) {
            var file = try self.dir.createFile(io, blob_name, .{ .truncate = true });
            defer file.close(io);
            var file_buf: [16 * 1024]u8 = undefined;
            var file_writer = file.writer(io, &file_buf);
            seen.body_len = try body_reader.streamRemaining(&file_writer.interface);
            try file_writer.interface.flush();
            copy(&self.stored_target, &self.stored_target_len, seen.targetSlice());
        } else if (body_reader != Io.Reader.ending) {
            seen.body_len = try body_reader.discardRemaining();
        }

        switch (reply) {
            .status => |status| try req.respond("", .{ .status = status, .keep_alive = false }),
            .body => |bytes| try req.respond(bytes, .{ .keep_alive = false }),
            .store => {
                if (stores) return req.respond("", .{ .status = .created, .keep_alive = false });
                const present = std.mem.eql(u8, seen.targetSlice(), self.stored_target[0..self.stored_target_len]);
                if (!present) return req.respond("", .{ .status = .not_found, .keep_alive = false });
                var file = try self.dir.openFile(io, blob_name, .{});
                defer file.close(io);
                const size = try file.length(io);
                var out_buf: [16 * 1024]u8 = undefined;
                var body = try req.respondStreaming(&out_buf, .{
                    .content_length = size,
                    .respond_options = .{ .keep_alive = false },
                });
                var chunk: [64 * 1024]u8 = undefined;
                var offset: u64 = 0;
                while (offset < size) {
                    const n = try file.readPositional(io, &.{&chunk}, offset);
                    if (n == 0) return error.EndOfStream;
                    try body.writer.writeAll(chunk[0..n]);
                    offset += n;
                }
                try body.end();
            },
        }
    }
};

pub const PeakAllocator = struct {
    child: Allocator,
    live: usize = 0,
    peak: usize = 0,

    pub fn allocator(self: *PeakAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn grow(self: *PeakAllocator, old_len: usize, new_len: usize) void {
        self.live = self.live - old_len + new_len;
        self.peak = @max(self.peak, self.live);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.grow(0, len);
        return ptr;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.grow(memory.len, new_len);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.grow(memory.len, new_len);
        return ptr;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
        self.live -= memory.len;
    }
};

const RefusingTransport = struct {
    calls: usize = 0,

    fn transport(self: *RefusingTransport) grpc.Transport {
        return .{ .ptr = self, .vtable = &.{ .call = call } };
    }

    fn call(ptr: *anyopaque, _: Allocator, _: []const u8, _: []const []const u8) anyerror!grpc.RpcResponse {
        const self: *RefusingTransport = @ptrCast(@alignCast(ptr));
        self.calls += 1;
        return error.UnexpectedGrpcCall;
    }
};

const Harness = struct {
    server: Io.net.Server,
    store_dir: std.testing.TmpDir,
    stub: BlobStub,
    thread: ?std.Thread = null,
    endpoint: []u8,
    http: HttpBlobClient,

    fn start(self: *Harness, gpa: Allocator, plan: []const BlobStub.Reply, seen: []BlobStub.Seen) !void {
        const io = std.testing.io;
        const listen_addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        self.server = try listen_addr.listen(io, .{ .reuse_address = true });
        errdefer self.server.deinit(io);
        self.store_dir = std.testing.tmpDir(.{});
        errdefer self.store_dir.cleanup();
        self.endpoint = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/cas/", .{self.server.socket.address.getPort()});
        errdefer gpa.free(self.endpoint);
        self.http = try HttpBlobClient.init(gpa, self.endpoint, .{ .bearer_token = token, .connect_timeout_ms = 5_000, .low_speed_time_s = 10 });
        errdefer self.http.deinit();
        self.stub = .{ .server = self.server, .io = io, .dir = self.store_dir.dir, .plan = plan, .seen = seen };
        self.thread = try std.Thread.spawn(.{}, BlobStub.serve, .{&self.stub});
    }

    fn join(self: *Harness) void {
        if (self.thread) |t| t.join();
        self.thread = null;
    }

    fn deinit(self: *Harness, gpa: Allocator) void {
        if (self.thread) |t| {
            self.stub.wake();
            t.join();
        }
        self.http.deinit();
        gpa.free(self.endpoint);
        self.store_dir.cleanup();
        self.server.deinit(std.testing.io);
    }
};

pub const TestCas = struct {
    tmp: std.testing.TmpDir,
    cas: LocalCas,

    pub fn init(self: *TestCas, gpa: Allocator) !void {
        const io = std.testing.io;
        self.tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer self.tmp.cleanup();
        const root = try self.tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);
        self.cas = try LocalCas.init(io, gpa, root);
    }

    pub fn deinit(self: *TestCas) void {
        self.cas.deinit(std.testing.io);
        self.tmp.cleanup();
    }
};

fn expectedTarget(buf: []u8, digest: CasDigest) ![]const u8 {
    const hex = digest.toHex();
    return std.fmt.bufPrint(buf, "/cas/blobs/sha256/{s}", .{&hex});
}

test "HttpBlobClient round-trips a 24 MiB blob through CacheClient without buffering it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const blob_size: u64 = 24 * 1024 * 1024 + 12_345;

    var peak: PeakAllocator = .{ .child = gpa };
    const plan = [_]BlobStub.Reply{ .store, .store };
    var seen: [plan.len]BlobStub.Seen = @splat(.{});
    var h: Harness = undefined;
    try h.start(peak.allocator(), &plan, &seen);
    defer h.deinit(peak.allocator());

    var src_dir = std.testing.tmpDir(.{});
    defer src_dir.cleanup();
    {
        var file = try src_dir.dir.createFile(io, "large", .{});
        defer file.close(io);
        var prng: std.Random.DefaultPrng = .init(0x5eed_b10b);
        var chunk: [64 * 1024]u8 = undefined;
        var offset: u64 = 0;
        while (offset < blob_size) {
            const n: usize = @intCast(@min(chunk.len, blob_size - offset));
            prng.fill(chunk[0..n]);
            try file.writePositionalAll(io, chunk[0..n], offset);
            offset += n;
        }
    }

    var local: TestCas = undefined;
    try local.init(gpa);
    defer local.deinit();
    const digest = try local.cas.putFile(io, src_dir.dir, "large");
    try std.testing.expectEqual(blob_size, digest.size_bytes);

    var refusing: RefusingTransport = .{};
    var client = try CacheClient.init(peak.allocator(), refusing.transport(), .{ .blob_store = h.http.store() });
    defer client.deinit();

    try client.uploadBlobs(io, peak.allocator(), &local.cas, &.{}, &.{digest});

    var fresh: TestCas = undefined;
    try fresh.init(gpa);
    defer fresh.deinit();
    try client.fetchIntoCas(io, peak.allocator(), &fresh.cas, &.{digest});
    h.join();

    try std.testing.expect(fresh.cas.contains(io, digest));
    try std.testing.expectEqual(@as(usize, 0), try fresh.cas.tmpCount(io));
    try std.testing.expectEqual(@as(usize, 0), refusing.calls);
    try std.testing.expect(peak.peak < 1024 * 1024);

    try std.testing.expectEqual(@as(usize, 1), client.stats.blobs_uploaded_stream.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 1), client.stats.blobsUploaded());
    try std.testing.expectEqual(@as(usize, 1), client.stats.blobs_downloaded.load(.monotonic));
    try std.testing.expectEqual(blob_size, client.stats.bytes_downloaded.load(.monotonic));

    var target_buf: [128]u8 = undefined;
    const target = try expectedTarget(&target_buf, digest);
    const methods = [_]std.http.Method{ .PUT, .GET };
    for (seen, methods) |s, method| {
        try std.testing.expectEqual(method, s.method.?);
        try std.testing.expectEqualStrings(target, s.targetSlice());
        try std.testing.expectEqualStrings("Bearer " ++ token, s.authorizationSlice());
    }
    try std.testing.expectEqual(blob_size, seen[0].content_length.?);
    try std.testing.expectEqual(blob_size, seen[0].body_len);
}

test "HttpBlobClient downloads that do not match the digest leave nothing in the CAS" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const blob = "the blob the cache was asked for, longer than the threshold";
    const digest = CasDigest.fromBytes(blob);

    const same_length: [blob.len]u8 = @splat('x');
    const too_long = blob ++ " and then some";
    const plan = [_]BlobStub.Reply{ .{ .body = &same_length }, .{ .body = too_long } };
    var seen: [plan.len]BlobStub.Seen = @splat(.{});
    var h: Harness = undefined;
    try h.start(gpa, &plan, &seen);
    defer h.deinit(gpa);

    var refusing: RefusingTransport = .{};
    var client = try CacheClient.init(gpa, refusing.transport(), .{ .batch_blob_threshold = 16, .blob_store = h.http.store() });
    defer client.deinit();

    var local: TestCas = undefined;
    try local.init(gpa);
    defer local.deinit();
    for (plan) |_| {
        try std.testing.expectError(error.DownloadHashMismatch, client.fetchIntoCas(io, gpa, &local.cas, &.{digest}));
        try std.testing.expect(!local.cas.contains(io, digest));
        try std.testing.expectEqual(@as(usize, 0), try local.cas.tmpCount(io));
    }
    h.join();

    for (seen) |s| try std.testing.expectEqual(std.http.Method.GET, s.method.?);
    try std.testing.expectEqual(@as(usize, 0), client.stats.blobs_downloaded.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 0), refusing.calls);
}

test "HttpBlobClient maps refusals and absent blobs to their errors" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const plan = [_]BlobStub.Reply{
        .{ .status = .forbidden },
        .{ .status = .payload_too_large },
        .{ .status = .unauthorized },
        .{ .status = .not_found },
    };
    var seen: [plan.len]BlobStub.Seen = @splat(.{});
    var h: Harness = undefined;
    try h.start(gpa, &plan, &seen);
    defer h.deinit(gpa);

    var refusing: RefusingTransport = .{};
    var client = try CacheClient.init(gpa, refusing.transport(), .{ .batch_blob_threshold = 16, .blob_store = h.http.store() });
    defer client.deinit();

    var local: TestCas = undefined;
    try local.init(gpa);
    defer local.deinit();
    const blob = "a blob above the sixteen byte threshold";
    const digest = try local.cas.putBytes(io, blob);

    try std.testing.expectError(error.RemotePermissionDenied, client.uploadBlobs(io, gpa, &local.cas, &.{}, &.{digest}));
    try std.testing.expectError(error.RemoteBlobTooLarge, client.uploadBlobs(io, gpa, &local.cas, &.{}, &.{digest}));
    try std.testing.expectError(error.RemoteUnauthenticated, client.uploadBlobs(io, gpa, &local.cas, &.{}, &.{digest}));

    var fresh: TestCas = undefined;
    try fresh.init(gpa);
    defer fresh.deinit();
    try std.testing.expectError(error.RemoteBlobMissing, client.fetchIntoCas(io, gpa, &fresh.cas, &.{digest}));
    try std.testing.expect(!fresh.cas.contains(io, digest));
    try std.testing.expectEqual(@as(usize, 0), try fresh.cas.tmpCount(io));

    h.join();

    const methods = [_]std.http.Method{ .PUT, .PUT, .PUT, .GET };
    for (seen, methods) |s, method| try std.testing.expectEqual(method, s.method.?);
    for (seen[0..3]) |s| try std.testing.expectEqual(@as(u64, blob.len), s.body_len);
    try std.testing.expectEqual(@as(usize, 0), client.stats.blobsUploaded());
    try std.testing.expectEqual(@as(usize, 0), refusing.calls);
}

test "HttpBlobClient reuses the connection an earlier request left open" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const curl_pool = @import("../http/curl_pool.zig");

    const listen_addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const endpoint = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}", .{server.socket.address.getPort()});
    defer gpa.free(endpoint);
    var stub: curl_pool.KeepAliveStub = .{ .server = server, .io = io, .body = "blob", .requests = 2 };
    try stub.start();
    errdefer stub.abort();

    var client = try HttpBlobClient.init(gpa, endpoint, .{ .bearer_token = token, .connect_timeout_ms = 5_000, .low_speed_time_s = 5 });
    defer client.deinit();
    const digest = CasDigest.fromBytes("blob");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for (0..2) |_| {
        const file = try tmp.dir.createFile(io, "blob", .{ .read = true });
        defer file.close(io);
        var dl = http_blobs.Download.init(io, file, digest);
        try client.get(digest, &dl);
        try std.testing.expect(dl.verified());
    }
    stub.join();
    try std.testing.expectEqualSlices(bool, &.{ true, true }, stub.authorized[0..2]);
}

test "HttpBlobClient refuses to upload a local blob changed in place and evicts it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const plan = [_]BlobStub.Reply{ .store, .store };
    var seen: [plan.len]BlobStub.Seen = @splat(.{});
    var h: Harness = undefined;
    try h.start(gpa, &plan, &seen);
    defer h.deinit(gpa);

    var refusing: RefusingTransport = .{};
    var client = try CacheClient.init(gpa, refusing.transport(), .{ .batch_blob_threshold = 16, .blob_store = h.http.store() });
    defer client.deinit();

    var local: TestCas = undefined;
    try local.init(gpa);
    defer local.deinit();
    const changed = try local.cas.putBytes(io, "a blob above the threshold that changes in place");
    const intact = try local.cas.putBytes(io, "a blob above the threshold that stays as written");
    {
        const hex = changed.toHex();
        var file = try local.cas.blobs_dir.openFile(io, &hex, .{ .mode = .read_write });
        defer file.close(io);
        try file.writePositionalAll(io, "X", 0);
    }

    try std.testing.expectError(error.CorruptBlob, client.uploadBlobs(io, gpa, &local.cas, &.{}, &.{changed}));
    try client.uploadBlobs(io, gpa, &local.cas, &.{}, &.{intact});
    h.join();

    try std.testing.expect(!local.cas.contains(io, changed));
    try std.testing.expect(local.cas.contains(io, intact));
    try std.testing.expect(seen[0].body_len < changed.size_bytes);
    var target_buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings(try expectedTarget(&target_buf, intact), h.stub.stored_target[0..h.stub.stored_target_len]);
    try std.testing.expectEqual(@as(usize, 1), client.stats.blobs_uploaded_stream.load(.monotonic));
}
