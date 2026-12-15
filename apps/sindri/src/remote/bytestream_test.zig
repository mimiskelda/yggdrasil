const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const cache_client = @import("cache_client.zig");
const diagnostic = @import("../diagnostic/diagnostic.zig");
const executor = @import("executor.zig");
const grpc = @import("grpc.zig");
const proto = @import("proto.zig");
const http_blobs_test = @import("http_blobs_test.zig");

const CasDigest = cache_client.CasDigest;
const CacheClient = cache_client.CacheClient;
const PeakAllocator = http_blobs_test.PeakAllocator;
const TestCas = http_blobs_test.TestCas;

const token = "bytestream-token-0123456789";

const ByteStreamStub = struct {
    server: Io.net.Server,
    io: Io,
    gpa: Allocator,
    dir: Io.Dir,
    plan: []const Reply,
    seen: []Seen,
    stored_hex: [64]u8 = undefined,
    stored_size: u64 = 0,
    has_blob: bool = false,
    stopped: std.atomic.Value(bool) = .init(false),

    const blob_name = "stored-blob";
    const read_chunk: usize = 64 * 1024;

    const Reply = union(enum) {
        store,
        corrupt,
        status: grpc.StatusCode,
    };

    const Seen = struct {
        target: [128]u8 = undefined,
        target_len: usize = 0,
        authorization: [64]u8 = undefined,
        authorization_len: usize = 0,
        content_type: [64]u8 = undefined,
        content_type_len: usize = 0,
        first_resource: [256]u8 = undefined,
        first_resource_len: usize = 0,
        frames: usize = 0,
        data_bytes: u64 = 0,
        finished: bool = false,

        fn targetSlice(self: *const Seen) []const u8 {
            return self.target[0..self.target_len];
        }
    };

    fn copy(dest: []u8, len: *usize, src: []const u8) void {
        len.* = @min(dest.len, src.len);
        @memcpy(dest[0..len.*], src[0..len.*]);
    }

    fn serve(self: *ByteStreamStub) void {
        for (self.plan, self.seen) |reply, *seen| {
            if (self.stopped.load(.acquire)) return;
            self.serveOne(reply, seen) catch {};
        }
    }

    fn wake(self: *ByteStreamStub) void {
        self.stopped.store(true, .release);
        var stream = self.server.socket.address.connect(self.io, .{ .mode = .stream }) catch return;
        stream.close(self.io);
    }

    fn serveOne(self: *ByteStreamStub, reply: Reply, seen: *Seen) !void {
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

        copy(&seen.target, &seen.target_len, req.head.target);
        var it = req.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "authorization")) copy(&seen.authorization, &seen.authorization_len, h.value);
            if (std.ascii.eqlIgnoreCase(h.name, "content-type")) copy(&seen.content_type, &seen.content_type_len, h.value);
        }
        const is_write = std.mem.eql(u8, seen.targetSlice(), cache_client.Methods.bytestream_write);

        var body_buf: [16 * 1024]u8 = undefined;
        const body = req.readerExpectNone(&body_buf);
        const file: ?Io.File = if (is_write and reply == .store)
            try self.dir.createFile(io, blob_name, .{ .truncate = true })
        else
            null;
        defer if (file) |f| f.close(io);
        var read_resource: [256]u8 = undefined;
        var read_resource_len: usize = 0;
        while (true) {
            var header: [grpc.frame_header_len]u8 = undefined;
            body.readSliceAll(&header) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return err,
            };
            const len = std.mem.readInt(u32, header[1..5], .big);
            const payload = try self.gpa.alloc(u8, len);
            defer self.gpa.free(payload);
            try body.readSliceAll(payload);
            if (seen.frames == 0 and !is_write) {
                const rreq = try proto.ReadRequest.decode(payload);
                copy(&read_resource, &read_resource_len, rreq.resource_name);
            }
            if (is_write) {
                const wreq = try proto.WriteRequest.decode(payload);
                if (seen.frames == 0) copy(&seen.first_resource, &seen.first_resource_len, wreq.resource_name);
                if (wreq.write_offset != seen.data_bytes) return error.WriteOffsetMismatch;
                if (file) |f| try f.writePositionalAll(io, wreq.data, @intCast(wreq.write_offset));
                seen.data_bytes += wreq.data.len;
                seen.finished = wreq.finish_write;
            }
            seen.frames += 1;
        }

        var out_buf: [16 * 1024]u8 = undefined;
        var resp = try req.respondStreaming(&out_buf, .{
            .respond_options = .{
                .keep_alive = false,
                .transfer_encoding = .chunked,
                .extra_headers = &.{.{ .name = "content-type", .value = "application/grpc" }},
            },
        });
        const status: grpc.StatusCode = switch (reply) {
            .status => |s| s,
            .store, .corrupt => if (is_write)
                self.recordWrite(seen)
            else
                try self.sendBlob(&resp.writer, read_resource[0..read_resource_len], reply == .corrupt),
        };
        if (is_write and status == .ok) {
            const wresp = try (proto.WriteResponse{ .committed_size = @intCast(seen.data_bytes) }).encode(self.gpa);
            defer self.gpa.free(wresp);
            try writeFrame(&resp.writer, wresp);
        }
        var code_buf: [12]u8 = undefined;
        const code = try std.fmt.bufPrint(&code_buf, "{d}", .{@backingInt(status)});
        try resp.writer.flush();
        try resp.endChunked(.{ .trailers = &.{
            .{ .name = "grpc-status", .value = code },
            .{ .name = "grpc-message", .value = if (status == .ok) "" else "refused%20by%20stub" },
        } });
    }

    fn recordWrite(self: *ByteStreamStub, seen: *const Seen) grpc.StatusCode {
        var parts = std.mem.splitScalar(u8, seen.first_resource[0..seen.first_resource_len], '/');
        _ = parts.next();
        _ = parts.next();
        _ = parts.next();
        const hex = parts.next() orelse return .invalid_argument;
        if (hex.len != 64 or !seen.finished) return .invalid_argument;
        @memcpy(&self.stored_hex, hex);
        self.stored_size = seen.data_bytes;
        self.has_blob = true;
        return .ok;
    }

    fn sendBlob(self: *ByteStreamStub, w: *Io.Writer, resource: []const u8, corrupt: bool) !grpc.StatusCode {
        var parts = std.mem.splitScalar(u8, resource, '/');
        _ = parts.next();
        const hex = parts.next() orelse return .invalid_argument;
        if (!self.has_blob or !std.mem.eql(u8, hex, &self.stored_hex)) return .not_found;

        const io = self.io;
        var file = try self.dir.openFile(io, blob_name, .{});
        defer file.close(io);
        const chunk = try self.gpa.alloc(u8, read_chunk);
        defer self.gpa.free(chunk);
        var offset: u64 = 0;
        while (offset < self.stored_size) {
            const want: usize = @intCast(@min(read_chunk, self.stored_size - offset));
            const n = try file.readPositional(io, &.{chunk[0..want]}, offset);
            if (n == 0) return error.EndOfStream;
            if (corrupt) for (chunk[0..n]) |*b| {
                b.* ^= 0xff;
            };
            const msg = try (proto.ReadResponse{ .data = chunk[0..n] }).encode(self.gpa);
            defer self.gpa.free(msg);
            try writeFrame(w, msg);
            offset += n;
        }
        return .ok;
    }

    fn writeFrame(w: *Io.Writer, payload: []const u8) !void {
        var header: [grpc.frame_header_len]u8 = undefined;
        header[0] = 0;
        std.mem.writeInt(u32, header[1..5], @intCast(payload.len), .big);
        try w.writeAll(&header);
        try w.writeAll(payload);
    }
};

const Harness = struct {
    server: Io.net.Server,
    store_dir: std.testing.TmpDir,
    stub: ByteStreamStub,
    thread: ?std.Thread = null,
    endpoint: []u8,
    grpc_client: grpc.GrpcClient,

    fn start(self: *Harness, gpa: Allocator, plan: []const ByteStreamStub.Reply, seen: []ByteStreamStub.Seen) !void {
        const io = std.testing.io;
        const listen_addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        self.server = try listen_addr.listen(io, .{ .reuse_address = true });
        errdefer self.server.deinit(io);
        self.store_dir = std.testing.tmpDir(.{});
        errdefer self.store_dir.cleanup();
        self.endpoint = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}", .{self.server.socket.address.getPort()});
        errdefer gpa.free(self.endpoint);
        self.grpc_client = try grpc.GrpcClient.initWithOptions(gpa, self.endpoint, .{
            .wire = .grpc,
            .http_version = .negotiate,
            .bearer_token = token,
            .connect_timeout_ms = 5_000,
            .timeout_ms = 60_000,
        });
        errdefer self.grpc_client.deinit();
        self.stub = .{
            .server = self.server,
            .io = io,
            .gpa = std.testing.allocator,
            .dir = self.store_dir.dir,
            .plan = plan,
            .seen = seen,
        };
        self.thread = try std.Thread.spawn(.{}, ByteStreamStub.serve, .{&self.stub});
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
        self.grpc_client.deinit();
        gpa.free(self.endpoint);
        self.store_dir.cleanup();
        self.server.deinit(std.testing.io);
    }
};

test "native gRPC: a 24 MiB blob round-trips through ByteStream without buffering it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const blob_size: u64 = 24 * 1024 * 1024 + 12_345;
    const chunk_size: usize = 256 * 1024;

    var peak: PeakAllocator = .{ .child = gpa };
    const plan = [_]ByteStreamStub.Reply{ .store, .store };
    var seen: [plan.len]ByteStreamStub.Seen = @splat(.{});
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

    var client = try CacheClient.init(peak.allocator(), h.grpc_client.transport(), .{ .bytestream_chunk_size = chunk_size });
    defer client.deinit();

    try client.uploadBlobs(io, peak.allocator(), &local.cas, &.{}, &.{digest});

    var fresh: TestCas = undefined;
    try fresh.init(gpa);
    defer fresh.deinit();
    try client.fetchIntoCas(io, peak.allocator(), &fresh.cas, &.{digest});
    h.join();

    try std.testing.expect(fresh.cas.contains(io, digest));
    try std.testing.expectEqual(@as(usize, 0), try fresh.cas.tmpCount(io));
    try std.testing.expect(peak.peak < 1024 * 1024);

    try std.testing.expectEqual(@as(usize, 1), client.stats.blobs_uploaded_stream.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 1), client.stats.blobs_downloaded.load(.monotonic));
    try std.testing.expectEqual(blob_size, client.stats.bytes_downloaded.load(.monotonic));

    try std.testing.expectEqualStrings(cache_client.Methods.bytestream_write, seen[0].targetSlice());
    try std.testing.expectEqualStrings(cache_client.Methods.bytestream_read, seen[1].targetSlice());
    for (seen) |s| {
        try std.testing.expectEqualStrings("Bearer " ++ token, s.authorization[0..s.authorization_len]);
        try std.testing.expectEqualStrings("application/grpc", s.content_type[0..s.content_type_len]);
    }
    try std.testing.expectEqual(std.math.divCeil(u64, blob_size, chunk_size) catch unreachable, seen[0].frames);
    try std.testing.expectEqual(blob_size, seen[0].data_bytes);
    try std.testing.expect(seen[0].finished);
    const hex = digest.toHex();
    var resource_buf: [128]u8 = undefined;
    const resource_suffix = try std.fmt.bufPrint(&resource_buf, "/blobs/{s}/{d}", .{ &hex, blob_size });
    try std.testing.expect(std.mem.endsWith(u8, seen[0].first_resource[0..seen[0].first_resource_len], resource_suffix));
}

test "native gRPC: ByteStream refusals, absent blobs and corrupt downloads leave nothing behind" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const plan = [_]ByteStreamStub.Reply{
        .{ .status = .permission_denied },
        .{ .status = .resource_exhausted },
        .store,
        .store,
        .corrupt,
    };
    var seen: [plan.len]ByteStreamStub.Seen = @splat(.{});
    var h: Harness = undefined;
    try h.start(gpa, &plan, &seen);
    defer h.deinit(gpa);

    var client = try CacheClient.init(gpa, h.grpc_client.transport(), .{ .batch_blob_threshold = 16, .bytestream_chunk_size = 8 });
    defer client.deinit();

    var local: TestCas = undefined;
    try local.init(gpa);
    defer local.deinit();
    const blob = "a blob above the sixteen byte threshold";
    const digest = try local.cas.putBytes(io, blob);
    const absent = CasDigest.fromBytes("a blob the cache never stored, also long");

    try std.testing.expectError(error.RemotePermissionDenied, client.uploadBlobs(io, gpa, &local.cas, &.{}, &.{digest}));
    try std.testing.expectError(error.RemoteRateLimited, client.uploadBlobs(io, gpa, &local.cas, &.{}, &.{digest}));
    try client.uploadBlobs(io, gpa, &local.cas, &.{}, &.{digest});

    var fresh: TestCas = undefined;
    try fresh.init(gpa);
    defer fresh.deinit();
    try std.testing.expectError(error.RemoteBlobMissing, client.fetchIntoCas(io, gpa, &fresh.cas, &.{absent}));
    try std.testing.expectError(error.DownloadHashMismatch, client.fetchIntoCas(io, gpa, &fresh.cas, &.{digest}));
    h.join();

    try std.testing.expect(!fresh.cas.contains(io, absent));
    try std.testing.expect(!fresh.cas.contains(io, digest));
    try std.testing.expectEqual(@as(usize, 0), try fresh.cas.tmpCount(io));
    for (seen[0..3]) |s| {
        try std.testing.expectEqual(@as(usize, 5), s.frames);
        try std.testing.expectEqual(@as(u64, blob.len), s.data_bytes);
    }
    try std.testing.expectEqual(@as(usize, 1), client.stats.blobs_uploaded_stream.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 0), client.stats.blobs_downloaded.load(.monotonic));
}

test "native gRPC: a local blob changed in place is refused before finish_write and evicted" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const plan = [_]ByteStreamStub.Reply{.store};
    var seen: [plan.len]ByteStreamStub.Seen = @splat(.{});
    var h: Harness = undefined;
    try h.start(gpa, &plan, &seen);
    defer h.deinit(gpa);

    var client = try CacheClient.init(gpa, h.grpc_client.transport(), .{ .batch_blob_threshold = 16, .bytestream_chunk_size = 8 });
    defer client.deinit();

    var local: TestCas = undefined;
    try local.init(gpa);
    defer local.deinit();
    const changed = try local.cas.putBytes(io, "a blob above the sixteen byte threshold");
    {
        const hex = changed.toHex();
        var file = try local.cas.blobs_dir.openFile(io, &hex, .{ .mode = .read_write });
        defer file.close(io);
        try file.writePositionalAll(io, "X", 0);
    }

    try std.testing.expectError(error.CorruptBlob, client.uploadBlobs(io, gpa, &local.cas, &.{}, &.{changed}));
    h.join();

    try std.testing.expect(!local.cas.contains(io, changed));
    try std.testing.expect(!seen[0].finished);
    try std.testing.expect(seen[0].data_bytes < changed.size_bytes);
    try std.testing.expect(!h.stub.has_blob);
    try std.testing.expectEqual(@as(usize, 0), client.stats.blobs_uploaded_stream.load(.monotonic));
}

test "native gRPC: a streamed ByteStream message over the response limit fails the read and keeps nothing" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const plan = [_]ByteStreamStub.Reply{ .store, .store };
    var seen: [plan.len]ByteStreamStub.Seen = @splat(.{});
    var h: Harness = undefined;
    try h.start(gpa, &plan, &seen);
    defer h.deinit(gpa);

    var local: TestCas = undefined;
    try local.init(gpa);
    defer local.deinit();
    const blob: [3 * ByteStreamStub.read_chunk]u8 = @splat('b');
    const digest = try local.cas.putBytes(io, &blob);

    var uploader = try CacheClient.init(gpa, h.grpc_client.transport(), .{ .batch_blob_threshold = 16 });
    defer uploader.deinit();
    try uploader.uploadBlobs(io, gpa, &local.cas, &.{}, &.{digest});

    const limit = ByteStreamStub.read_chunk / 2;
    var tight = try grpc.GrpcClient.initWithOptions(gpa, h.endpoint, .{
        .wire = .grpc,
        .http_version = .negotiate,
        .bearer_token = token,
        .connect_timeout_ms = 5_000,
        .timeout_ms = 60_000,
        .max_response_bytes = limit,
    });
    defer tight.deinit();
    var reader = try CacheClient.init(gpa, tight.transport(), .{ .batch_blob_threshold = 16 });
    defer reader.deinit();

    var fresh: TestCas = undefined;
    try fresh.init(gpa);
    defer fresh.deinit();
    grpc.last_oversize = .{};
    try std.testing.expectError(error.ResponseTooLarge, reader.fetchIntoCas(io, gpa, &fresh.cas, &.{digest}));
    h.join();

    try std.testing.expect(!fresh.cas.contains(io, digest));
    try std.testing.expectEqual(@as(usize, 0), try fresh.cas.tmpCount(io));
    var want_buf: [128]u8 = undefined;
    const want = try std.fmt.bufPrint(&want_buf, "a response from {s} passed the {d}-byte limit", .{ h.endpoint, limit });
    var got_buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings(want, try std.fmt.bufPrint(&got_buf, "{f}", .{&grpc.last_oversize}));
}

test "native gRPC: output downloads over the response limit name the limit and the server in the diagnostic" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const plan = [_]ByteStreamStub.Reply{ .store, .store, .store };
    var seen: [plan.len]ByteStreamStub.Seen = @splat(.{});
    var h: Harness = undefined;
    try h.start(gpa, &plan, &seen);
    defer h.deinit(gpa);

    var local: TestCas = undefined;
    try local.init(gpa);
    defer local.deinit();
    const blob: [3 * ByteStreamStub.read_chunk]u8 = @splat('o');
    const digest = try local.cas.putBytes(io, &blob);

    var uploader = try CacheClient.init(gpa, h.grpc_client.transport(), .{ .batch_blob_threshold = 16 });
    defer uploader.deinit();
    try uploader.uploadBlobs(io, gpa, &local.cas, &.{}, &.{digest});

    const limit = ByteStreamStub.read_chunk / 2;
    var tight = try grpc.GrpcClient.initWithOptions(gpa, h.endpoint, .{
        .wire = .grpc,
        .http_version = .negotiate,
        .bearer_token = token,
        .connect_timeout_ms = 5_000,
        .timeout_ms = 60_000,
        .max_response_bytes = limit,
    });
    defer tight.deinit();

    var fresh: TestCas = undefined;
    try fresh.init(gpa);
    defer fresh.deinit();
    var remote = try executor.RemoteExecutor.init(gpa, tight.transport(), &fresh.cas, .{ .batch_blob_threshold = 16 });
    defer remote.deinit();

    var want_buf: [160]u8 = undefined;
    const want = try std.fmt.bufPrint(&want_buf, "ResponseTooLarge: a response from {s} passed the {d}-byte limit", .{ h.endpoint, limit });

    var prepare_diag = diagnostic.Diagnostic.init(gpa);
    defer prepare_diag.deinit();
    grpc.last_oversize = .{};
    try std.testing.expectError(error.ResponseTooLarge, remote.ensureBlobsInLocalCas(io, gpa, &.{digest}, &prepare_diag));
    try std.testing.expectEqualStrings(want, prepare_diag.get().?);

    var out = std.testing.tmpDir(.{});
    defer out.cleanup();
    var materialize_diag = diagnostic.Diagnostic.init(gpa);
    defer materialize_diag.deinit();
    grpc.last_oversize = .{};
    try std.testing.expectError(error.ResponseTooLarge, remote.downloadBlobToFile(io, gpa, digest, out.dir, "pkg/out.bin", false, &materialize_diag));
    try std.testing.expectEqualStrings(want, materialize_diag.get().?);
    h.join();

    try std.testing.expect(!fresh.cas.contains(io, digest));
    try std.testing.expectError(error.FileNotFound, out.dir.statFile(io, "pkg/out.bin", .{}));
}
