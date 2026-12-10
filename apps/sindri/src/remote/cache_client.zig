const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const digest_mod = @import("../cas/digest.zig");
const local_cas = @import("../cas/local_cas.zig");
const action_cache = @import("../cas/action_cache.zig");
const proto = @import("proto.zig");
const grpc = @import("grpc.zig");
const http_blobs = @import("http_blobs.zig");

pub const CasDigest = digest_mod.Digest;
pub const LocalCas = local_cas.LocalCas;
pub const ActionResult = action_cache.ActionResult;
pub const OutputFile = action_cache.OutputFile;
pub const Transport = grpc.Transport;
pub const BlobStore = http_blobs.BlobStore;

pub const max_find_missing_digests: usize = 500;
pub const max_batch_entries: usize = 500;
pub const max_action_result_blobs: usize = 500;
pub const default_batch_blob_threshold: usize = 4 * 1024 * 1024;
pub const default_batch_request_bytes: usize = 4 * 1024 * 1024;
const batch_read_status_bytes: usize = 16;
pub const grpc_web_batch_request_bytes: usize = 16 * 1024 * 1024;
pub const default_bytestream_chunk_size: usize = 1024 * 1024;

pub const Methods = struct {
    pub const get_action_result = "/build.bazel.remote.execution.v2.ActionCache/GetActionResult";
    pub const update_action_result = "/build.bazel.remote.execution.v2.ActionCache/UpdateActionResult";
    pub const find_missing_blobs = "/build.bazel.remote.execution.v2.ContentAddressableStorage/FindMissingBlobs";
    pub const batch_update_blobs = "/build.bazel.remote.execution.v2.ContentAddressableStorage/BatchUpdateBlobs";
    pub const batch_read_blobs = "/build.bazel.remote.execution.v2.ContentAddressableStorage/BatchReadBlobs";
    pub const execute = "/build.bazel.remote.execution.v2.Execution/Execute";
    pub const bytestream_read = "/google.bytestream.ByteStream/Read";
    pub const bytestream_write = "/google.bytestream.ByteStream/Write";
};

pub const ClientError = error{
    RemoteRpcFailed,
    RemoteUnauthenticated,
    RemotePermissionDenied,
    RemoteBlobMissing,
    InvalidRemoteDigest,
    MissingLocalBlob,
    CorruptBlob,
    DownloadHashMismatch,
    UploadSizeMismatch,
    BatchUpdateFailed,
    RemoteRateLimited,
};

pub const TransferStats = struct {
    blobs_uploaded_batch: std.atomic.Value(usize) = .init(0),
    blobs_uploaded_stream: std.atomic.Value(usize) = .init(0),
    blobs_downloaded: std.atomic.Value(usize) = .init(0),
    bytes_downloaded: std.atomic.Value(u64) = .init(0),

    pub fn blobsUploaded(self: *const TransferStats) usize {
        return self.blobs_uploaded_batch.load(.monotonic) + self.blobs_uploaded_stream.load(.monotonic);
    }
};

pub const Config = struct {
    instance_name: []const u8 = "",
    batch_blob_threshold: usize = default_batch_blob_threshold,
    batch_request_bytes: usize = default_batch_request_bytes,
    bytestream_chunk_size: usize = default_bytestream_chunk_size,
    blob_store: ?BlobStore = null,
};

pub const InMemoryBlob = struct {
    digest: CasDigest,
    bytes: []const u8,
};

pub fn statusError(resp: *const grpc.RpcResponse) ClientError {
    return codeError(resp.grpc_status, error.RemoteRpcFailed);
}

pub fn codeError(code: i32, other: ClientError) ClientError {
    return switch (code) {
        @backingInt(grpc.StatusCode.unauthenticated) => error.RemoteUnauthenticated,
        @backingInt(grpc.StatusCode.permission_denied) => error.RemotePermissionDenied,
        @backingInt(grpc.StatusCode.not_found) => error.RemoteBlobMissing,
        @backingInt(grpc.StatusCode.resource_exhausted) => error.RemoteRateLimited,
        else => other,
    };
}

var global_upload_uuid_counter: std.atomic.Value(u64) = .init(0);

pub fn formatReadResourceName(
    allocator: Allocator,
    instance_name: []const u8,
    digest: CasDigest,
) Allocator.Error![]u8 {
    const hex = digest.toHex();
    if (instance_name.len == 0) {
        return std.fmt.allocPrint(allocator, "blobs/{s}/{d}", .{ &hex, digest.size_bytes });
    }
    return std.fmt.allocPrint(allocator, "{s}/blobs/{s}/{d}", .{ instance_name, &hex, digest.size_bytes });
}

pub fn formatWriteResourceName(
    allocator: Allocator,
    instance_name: []const u8,
    uuid: []const u8,
    digest: CasDigest,
) Allocator.Error![]u8 {
    const hex = digest.toHex();
    if (instance_name.len == 0) {
        return std.fmt.allocPrint(allocator, "uploads/{s}/blobs/{s}/{d}", .{ uuid, &hex, digest.size_bytes });
    }
    return std.fmt.allocPrint(allocator, "{s}/uploads/{s}/blobs/{s}/{d}", .{ instance_name, uuid, &hex, digest.size_bytes });
}

pub fn chunkBySize(allocator: Allocator, sizes: []const u64, limit: u64, max_count: usize) Allocator.Error![]usize {
    std.debug.assert(max_count > 0);
    var ends: std.ArrayList(usize) = .empty;
    errdefer ends.deinit(allocator);
    var total: u64 = 0;
    var start: usize = 0;
    for (sizes, 0..) |size, i| {
        if (i > start and (total + size > limit or i - start == max_count)) {
            try ends.append(allocator, i);
            total = 0;
            start = i;
        }
        total += size;
    }
    if (sizes.len > 0) try ends.append(allocator, sizes.len);
    return ends.toOwnedSlice(allocator);
}

pub fn findMissingCalls(distinct: usize) usize {
    return std.math.divCeil(usize, distinct, max_find_missing_digests) catch unreachable;
}

fn distinctDigests(allocator: Allocator, digests: []const CasDigest) Allocator.Error![]CasDigest {
    var unique: std.ArrayList(CasDigest) = .empty;
    errdefer unique.deinit(allocator);
    var seen = std.AutoHashMapUnmanaged([32]u8, void).empty;
    defer seen.deinit(allocator);
    for (digests) |d| {
        if (!(try seen.getOrPut(allocator, d.hash)).found_existing) try unique.append(allocator, d);
    }
    return unique.toOwnedSlice(allocator);
}

pub const CacheClient = struct {
    allocator: Allocator,
    transport: Transport,
    instance_name: []u8,
    batch_blob_threshold: usize,
    batch_request_bytes: usize,
    bytestream_chunk_size: usize,
    blob_store: ?BlobStore,
    stats: TransferStats = .{},

    pub fn init(allocator: Allocator, transport: Transport, config: Config) Allocator.Error!CacheClient {
        return .{
            .allocator = allocator,
            .transport = transport,
            .instance_name = try allocator.dupe(u8, config.instance_name),
            .batch_blob_threshold = config.batch_blob_threshold,
            .batch_request_bytes = config.batch_request_bytes,
            .bytestream_chunk_size = config.bytestream_chunk_size,
            .blob_store = config.blob_store,
        };
    }

    pub fn deinit(self: *CacheClient) void {
        self.allocator.free(self.instance_name);
        self.* = undefined;
    }

    pub fn batchable(self: *const CacheClient, digest: CasDigest) bool {
        return digest.size_bytes <= self.batch_blob_threshold and
            proto.BatchUpdateBlobsRequest.baseLen(self.instance_name) + batchReadEntryLen(digest) <= self.batch_request_bytes;
    }

    pub fn getActionResult(self: *const CacheClient, io: Io, allocator: Allocator, cas: *LocalCas, action_digest: CasDigest) !?ActionResult {
        var hex: [64]u8 = undefined;
        const req = proto.GetActionResultRequest{
            .instance_name = self.instance_name,
            .action_digest = proto.Digest.fromCas(action_digest, &hex),
        };
        const req_bytes = try req.encode(allocator);
        defer allocator.free(req_bytes);

        var resp = try self.transport.callUnary(allocator, Methods.get_action_result, req_bytes);
        defer resp.deinit();

        if (resp.isNotFound()) return null;
        if (!resp.isOk()) return statusError(&resp);
        if (resp.messages.len == 0) return null;

        const proto_ar = try proto.ActionResult.decode(allocator, resp.messages[0]);
        defer proto_ar.freeDecoded(allocator);

        return try convertStoringInlineStreams(io, allocator, cas, proto_ar);
    }

    pub fn updateActionResult(
        self: *const CacheClient,
        allocator: Allocator,
        action_digest: CasDigest,
        result: *const ActionResult,
    ) !void {
        const hexes = try allocator.alloc([64]u8, result.output_files.len);
        defer allocator.free(hexes);
        const files = try allocator.alloc(proto.OutputFile, result.output_files.len);
        defer allocator.free(files);
        for (result.output_files, files, hexes) |f, *pf, *hex| {
            pf.* = .{ .path = f.path, .digest = proto.Digest.fromCas(f.digest, hex), .is_executable = f.is_executable };
        }

        var key_hex: [64]u8 = undefined;
        var stdout_hex: [64]u8 = undefined;
        var stderr_hex: [64]u8 = undefined;
        const req = proto.UpdateActionResultRequest{
            .instance_name = self.instance_name,
            .action_digest = proto.Digest.fromCas(action_digest, &key_hex),
            .action_result = .{
                .output_files = files,
                .exit_code = result.exit_code,
                .stdout_digest = if (result.stdout_digest.size_bytes > 0) proto.Digest.fromCas(result.stdout_digest, &stdout_hex) else null,
                .stderr_digest = if (result.stderr_digest.size_bytes > 0) proto.Digest.fromCas(result.stderr_digest, &stderr_hex) else null,
            },
        };
        const req_bytes = try req.encode(allocator);
        defer allocator.free(req_bytes);

        var resp = try self.transport.callUnary(allocator, Methods.update_action_result, req_bytes);
        defer resp.deinit();
        if (!resp.isOk()) return statusError(&resp);
    }

    pub fn findMissingBlobs(self: *const CacheClient, allocator: Allocator, digests: []const CasDigest) ![]CasDigest {
        var missing: std.ArrayList(CasDigest) = .empty;
        errdefer missing.deinit(allocator);

        const hexes = try allocator.alloc([64]u8, @min(digests.len, max_find_missing_digests));
        defer allocator.free(hexes);
        const proto_digests = try allocator.alloc(proto.Digest, hexes.len);
        defer allocator.free(proto_digests);

        var asked = std.AutoHashMapUnmanaged(CasDigest, void).empty;
        defer asked.deinit(allocator);

        var start: usize = 0;
        while (start < digests.len) {
            const end = @min(digests.len, start + max_find_missing_digests);
            const chunk = digests[start..end];
            asked.clearRetainingCapacity();
            for (chunk, 0..) |d, i| {
                proto_digests[i] = proto.Digest.fromCas(d, &hexes[i]);
                try asked.put(allocator, d, {});
            }

            const req = proto.FindMissingBlobsRequest{
                .instance_name = self.instance_name,
                .blob_digests = proto_digests[0..chunk.len],
            };
            const req_bytes = try req.encode(allocator);
            defer allocator.free(req_bytes);

            var resp = try self.transport.callUnary(allocator, Methods.find_missing_blobs, req_bytes);
            defer resp.deinit();
            if (!resp.isOk()) return statusError(&resp);
            if (resp.messages.len > 0) {
                const fmb = try proto.FindMissingBlobsResponse.decode(allocator, resp.messages[0]);
                defer fmb.freeDecoded(allocator);
                for (fmb.missing_blob_digests) |pd| {
                    const d = pd.toCas() catch return error.InvalidRemoteDigest;
                    if (asked.remove(d)) try missing.append(allocator, d);
                }
            }
            start = end;
        }
        return missing.toOwnedSlice(allocator);
    }

    pub fn uploadMissingBlobs(
        self: *CacheClient,
        io: Io,
        allocator: Allocator,
        cas: *const LocalCas,
        mem: []const InMemoryBlob,
        candidates: []const CasDigest,
    ) !void {
        const unique = try distinctDigests(allocator, candidates);
        defer allocator.free(unique);
        if (unique.len == 0) return;

        const missing = try self.findMissingBlobs(allocator, unique);
        defer allocator.free(missing);
        try self.uploadBlobs(io, allocator, cas, mem, missing);
    }

    pub fn uploadAllBlobs(
        self: *CacheClient,
        io: Io,
        allocator: Allocator,
        cas: *const LocalCas,
        candidates: []const CasDigest,
    ) !void {
        const unique = try distinctDigests(allocator, candidates);
        defer allocator.free(unique);
        try self.uploadBlobs(io, allocator, cas, &.{}, unique);
    }

    pub fn uploadBlobs(
        self: *CacheClient,
        io: Io,
        allocator: Allocator,
        cas: *const LocalCas,
        mem: []const InMemoryBlob,
        digests: []const CasDigest,
    ) !void {
        var mem_lookup = std.AutoHashMapUnmanaged([32]u8, []const u8).empty;
        defer mem_lookup.deinit(allocator);
        for (mem) |b| try mem_lookup.put(allocator, b.digest.hash, b.bytes);

        var batch_digests: std.ArrayList(CasDigest) = .empty;
        defer batch_digests.deinit(allocator);
        var batch_owned: std.ArrayList([]u8) = .empty;
        defer {
            for (batch_owned.items) |buf| allocator.free(buf);
            batch_owned.deinit(allocator);
        }
        var batch_slices: std.ArrayList([]const u8) = .empty;
        defer batch_slices.deinit(allocator);
        const base_bytes = proto.BatchUpdateBlobsRequest.baseLen(self.instance_name);
        var batch_bytes: usize = base_bytes;

        for (digests) |d| {
            if (!self.batchable(d)) {
                if (mem_lookup.get(d.hash)) |bytes| {
                    try self.uploadViaByteStream(allocator, d, bytes);
                } else {
                    try self.uploadLargeBlob(io, allocator, cas, d);
                }
                continue;
            }
            var owned = false;
            const data: []const u8 = mem_lookup.get(d.hash) orelse blk: {
                owned = true;
                break :blk cas.getBytes(io, allocator, d) catch |err| switch (err) {
                    error.BlobNotFound => return error.MissingLocalBlob,
                    error.CorruptBlob => {
                        cas.evict(io, d);
                        return err;
                    },
                    else => return err,
                };
            };
            if (data.len != d.size_bytes) {
                if (owned) allocator.free(data);
                return error.UploadSizeMismatch;
            }

            const entry_bytes = proto.BatchUpdateBlobsRequest.entryLen(d);
            const full = batch_digests.items.len == max_batch_entries or batch_bytes + entry_bytes > self.batch_request_bytes;
            if (batch_digests.items.len > 0 and full) {
                self.flushBatchUpdate(allocator, batch_digests.items, batch_slices.items) catch |err| {
                    if (owned) allocator.free(data);
                    return err;
                };
                batch_digests.clearRetainingCapacity();
                batch_slices.clearRetainingCapacity();
                for (batch_owned.items) |buf| allocator.free(buf);
                batch_owned.clearRetainingCapacity();
                batch_bytes = base_bytes;
            }
            if (owned) {
                batch_owned.append(allocator, @constCast(data)) catch |err| {
                    allocator.free(data);
                    return err;
                };
            }
            try batch_digests.append(allocator, d);
            try batch_slices.append(allocator, data);
            batch_bytes += entry_bytes;
        }

        if (batch_digests.items.len > 0) {
            try self.flushBatchUpdate(allocator, batch_digests.items, batch_slices.items);
        }
    }

    fn flushBatchUpdate(
        self: *CacheClient,
        allocator: Allocator,
        digests: []const CasDigest,
        datas: []const []const u8,
    ) !void {
        const hex_bufs = try allocator.alloc([64]u8, digests.len);
        defer allocator.free(hex_bufs);
        const reqs = try allocator.alloc(proto.BatchUpdateBlobsRequest.Request, digests.len);
        defer allocator.free(reqs);
        for (digests, datas, 0..) |d, data, i| {
            reqs[i] = .{ .digest = proto.Digest.fromCas(d, &hex_bufs[i]), .data = data };
        }

        const batch_req = proto.BatchUpdateBlobsRequest{ .instance_name = self.instance_name, .requests = reqs };
        const req_bytes = try batch_req.encode(allocator);
        defer allocator.free(req_bytes);

        var resp = try self.transport.callUnary(allocator, Methods.batch_update_blobs, req_bytes);
        defer resp.deinit();
        if (!resp.isOk()) return statusError(&resp);

        if (resp.messages.len > 0) {
            const batch_resp = try proto.BatchUpdateBlobsResponse.decode(allocator, resp.messages[0]);
            defer batch_resp.freeDecoded(allocator);
            for (batch_resp.responses) |r| {
                if (r.status) |st| {
                    if (st.code != 0) return codeError(st.code, error.BatchUpdateFailed);
                }
            }
        }
        _ = self.stats.blobs_uploaded_batch.fetchAdd(digests.len, .monotonic);
    }

    fn uploadLargeBlob(self: *CacheClient, io: Io, allocator: Allocator, cas: *const LocalCas, digest: CasDigest) !void {
        var file = cas.openBlob(io, digest) catch |err| switch (err) {
            error.BlobNotFound => return error.MissingLocalBlob,
            else => return err,
        };
        defer file.close(io);
        self.uploadOpenBlob(io, allocator, digest, file) catch |err| {
            if (err == error.CorruptBlob) cas.evict(io, digest);
            return err;
        };
    }

    fn uploadOpenBlob(self: *CacheClient, io: Io, allocator: Allocator, digest: CasDigest, file: Io.File) !void {
        if (self.blob_store) |store| {
            try store.put(io, digest, file);
            _ = self.stats.blobs_uploaded_stream.fetchAdd(1, .monotonic);
            return;
        }
        try self.writeByteStream(allocator, digest, .{ .file = .{ .io = io, .file = file } });
    }

    pub fn downloadIntoCas(self: *CacheClient, io: Io, allocator: Allocator, cas: *LocalCas, digest: CasDigest) !void {
        var name_buf: [64]u8 = undefined;
        const tmp_name = LocalCas.nextTempName("fetch", &name_buf);
        var file = try cas.tmp_dir.createFile(io, tmp_name, .{ .truncate = true });
        var committed = false;
        defer if (!committed) cas.tmp_dir.deleteFile(io, tmp_name) catch {};
        {
            defer file.close(io);
            try self.downloadToFile(io, allocator, digest, file);
        }
        try cas.commitTempFile(io, tmp_name, digest);
        committed = true;
    }

    pub fn downloadToFile(self: *CacheClient, io: Io, allocator: Allocator, digest: CasDigest, file: Io.File) !void {
        var dl = http_blobs.Download.init(io, file, digest);
        const fetched = if (self.blob_store) |store|
            store.get(io, digest, &dl)
        else
            self.readByteStream(allocator, digest, &dl);
        fetched catch |err| return switch (err) {
            error.DownloadTooLong => error.DownloadHashMismatch,
            else => err,
        };
        if (!dl.verified()) return error.DownloadHashMismatch;
        _ = self.stats.blobs_downloaded.fetchAdd(1, .monotonic);
        _ = self.stats.bytes_downloaded.fetchAdd(digest.size_bytes, .monotonic);
    }

    pub fn uploadViaByteStream(self: *CacheClient, allocator: Allocator, digest: CasDigest, data: []const u8) !void {
        return self.writeByteStream(allocator, digest, .{ .bytes = data });
    }

    fn writeByteStream(self: *CacheClient, allocator: Allocator, digest: CasDigest, blob: WriteSource.Blob) !void {
        const seq = global_upload_uuid_counter.fetchAdd(1, .monotonic);
        var uuid_buf: [48]u8 = undefined;
        const uuid = std.fmt.bufPrint(&uuid_buf, "sindri-upload-{d}", .{seq}) catch unreachable;

        const resource = try formatWriteResourceName(allocator, self.instance_name, uuid, digest);
        defer allocator.free(resource);

        var source: WriteSource = .{
            .allocator = allocator,
            .blob = blob,
            .resource = resource,
            .size = digest.size_bytes,
            .chunk_size = @max(@as(usize, 1), self.bytestream_chunk_size),
            .expected_hash = digest.hash,
        };
        defer source.deinit();
        var sink: WriteResponseSink = .{};

        var resp = try self.transport.stream(allocator, Methods.bytestream_write, source.requestSource(), sink.messageSink());
        defer resp.deinit();
        if (!resp.isOk()) return statusError(&resp);
        const committed = sink.committed_size orelse return error.RemoteRpcFailed;
        if (committed != @as(i64, @intCast(digest.size_bytes))) return error.UploadSizeMismatch;
        _ = self.stats.blobs_uploaded_stream.fetchAdd(1, .monotonic);
    }

    fn readByteStream(self: *CacheClient, allocator: Allocator, digest: CasDigest, dest: *http_blobs.Download) !void {
        const resource = try formatReadResourceName(allocator, self.instance_name, digest);
        defer allocator.free(resource);
        const rreq = proto.ReadRequest{ .resource_name = resource, .read_offset = 0, .read_limit = 0 };
        const req_bytes = try rreq.encode(allocator);
        defer allocator.free(req_bytes);

        var request: grpc.SingleMessage = .{ .payload = req_bytes };
        var sink: ReadResponseSink = .{ .dest = dest };
        var resp = try self.transport.stream(allocator, Methods.bytestream_read, request.source(), sink.messageSink());
        defer resp.deinit();
        if (!resp.isOk()) return statusError(&resp);
    }

    pub fn downloadBlob(self: *CacheClient, allocator: Allocator, expected_digest: CasDigest) ![]u8 {
        const resource = try formatReadResourceName(allocator, self.instance_name, expected_digest);
        defer allocator.free(resource);

        const rreq = proto.ReadRequest{ .resource_name = resource, .read_offset = 0, .read_limit = 0 };
        const req_bytes = try rreq.encode(allocator);
        defer allocator.free(req_bytes);

        var resp = try self.transport.callUnary(allocator, Methods.bytestream_read, req_bytes);
        defer resp.deinit();
        if (!resp.isOk()) return statusError(&resp);

        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(allocator);
        for (resp.messages) |frame| {
            const chunk = try proto.ReadResponse.decode(frame);
            try buf.appendSlice(allocator, chunk.data);
        }

        const bytes = try buf.toOwnedSlice(allocator);
        errdefer allocator.free(bytes);
        if (!CasDigest.fromBytes(bytes).eql(expected_digest)) return error.DownloadHashMismatch;

        _ = self.stats.blobs_downloaded.fetchAdd(1, .monotonic);
        _ = self.stats.bytes_downloaded.fetchAdd(@intCast(bytes.len), .monotonic);
        return bytes;
    }

    pub fn fetchIntoCas(self: *CacheClient, io: Io, allocator: Allocator, cas: *LocalCas, digests: []const CasDigest) !void {
        var batch: std.ArrayList(CasDigest) = .empty;
        defer batch.deinit(allocator);
        var seen = std.AutoHashMapUnmanaged([32]u8, void).empty;
        defer seen.deinit(allocator);

        for (digests) |d| {
            if ((try seen.getOrPut(allocator, d.hash)).found_existing) continue;
            if (cas.contains(io, d)) continue;
            if (!self.batchable(d)) {
                try self.downloadIntoCas(io, allocator, cas, d);
            } else {
                try batch.append(allocator, d);
            }
        }
        if (batch.items.len == 0) return;

        const sizes = try allocator.alloc(u64, batch.items.len);
        defer allocator.free(sizes);
        for (batch.items, sizes) |d, *s| s.* = batchReadEntryLen(d);
        const limit = self.batch_request_bytes - proto.BatchUpdateBlobsRequest.baseLen(self.instance_name);
        const ends = try chunkBySize(allocator, sizes, limit, max_batch_entries);
        defer allocator.free(ends);

        var start: usize = 0;
        for (ends) |end| {
            try self.batchReadIntoCas(io, allocator, cas, batch.items[start..end]);
            start = end;
        }
    }

    fn batchReadIntoCas(self: *CacheClient, io: Io, allocator: Allocator, cas: *LocalCas, digests: []const CasDigest) !void {
        const hexes = try allocator.alloc([64]u8, digests.len);
        defer allocator.free(hexes);
        const proto_digests = try allocator.alloc(proto.Digest, digests.len);
        defer allocator.free(proto_digests);
        for (digests, 0..) |d, i| proto_digests[i] = proto.Digest.fromCas(d, &hexes[i]);

        const req = proto.BatchReadBlobsRequest{ .instance_name = self.instance_name, .digests = proto_digests };
        const req_bytes = try req.encode(allocator);
        defer allocator.free(req_bytes);

        var resp = try self.transport.callUnary(allocator, Methods.batch_read_blobs, req_bytes);
        defer resp.deinit();
        if (!resp.isOk()) return statusError(&resp);
        if (resp.messages.len == 0) return error.RemoteBlobMissing;

        const batch_resp = try proto.BatchReadBlobsResponse.decode(allocator, resp.messages[0]);
        defer batch_resp.freeDecoded(allocator);

        const stored = try allocator.alloc(bool, digests.len);
        defer allocator.free(stored);
        @memset(stored, false);

        for (batch_resp.responses) |r| {
            if (r.status) |st| {
                if (st.code != 0) return codeError(st.code, error.RemoteRpcFailed);
            }
            const pd = r.digest orelse return error.InvalidRemoteDigest;
            const expected = pd.toCas() catch return error.InvalidRemoteDigest;
            if (!CasDigest.fromBytes(r.data).eql(expected)) return error.DownloadHashMismatch;
            const i = indexOfDigest(digests, expected) orelse continue;
            try cas.putBytesWithDigest(io, r.data, expected);
            stored[i] = true;
            _ = self.stats.blobs_downloaded.fetchAdd(1, .monotonic);
            _ = self.stats.bytes_downloaded.fetchAdd(r.data.len, .monotonic);
        }
        for (digests, stored) |d, s| if (!s and !cas.contains(io, d)) return error.RemoteBlobMissing;
    }
};

const WriteSource = struct {
    allocator: Allocator,
    blob: Blob,
    resource: []const u8,
    size: u64,
    chunk_size: usize,
    offset: u64 = 0,
    started: bool = false,
    chunk: []u8 = &.{},
    encoded: []u8 = &.{},
    hasher: Sha256 = .init(.{}),
    expected_hash: [32]u8,

    const Blob = union(enum) {
        bytes: []const u8,
        file: struct { io: Io, file: Io.File },
    };

    fn deinit(self: *WriteSource) void {
        self.allocator.free(self.chunk);
        self.allocator.free(self.encoded);
    }

    fn requestSource(self: *WriteSource) grpc.RequestSource {
        return .{ .ptr = self, .nextFn = next };
    }

    fn next(ptr: *anyopaque) anyerror!?[]const u8 {
        const self: *WriteSource = @ptrCast(@alignCast(ptr));
        self.allocator.free(self.encoded);
        self.encoded = &.{};
        if (self.started and self.offset == self.size) return null;
        const first = !self.started;
        self.started = true;

        const n: usize = @intCast(@min(@as(u64, self.chunk_size), self.size - self.offset));
        const data = switch (self.blob) {
            .bytes => |bytes| bytes[@intCast(self.offset)..][0..n],
            .file => |f| blk: {
                if (self.chunk.len < n) {
                    self.allocator.free(self.chunk);
                    self.chunk = &.{};
                    self.chunk = try self.allocator.alloc(u8, n);
                }
                var filled: usize = 0;
                while (filled < n) {
                    const got = try f.file.readPositional(f.io, &.{self.chunk[filled..n]}, self.offset + filled);
                    if (got == 0) return error.MissingLocalBlob;
                    filled += got;
                }
                self.hasher.update(self.chunk[0..n]);
                if (self.offset + n == self.size) {
                    var hash: [32]u8 = undefined;
                    self.hasher.final(&hash);
                    if (!std.mem.eql(u8, &hash, &self.expected_hash)) return error.CorruptBlob;
                }
                break :blk self.chunk[0..n];
            },
        };
        const wreq = proto.WriteRequest{
            .resource_name = if (first) self.resource else "",
            .write_offset = @intCast(self.offset),
            .finish_write = self.offset + n == self.size,
            .data = data,
        };
        self.encoded = try wreq.encode(self.allocator);
        self.offset += n;
        return self.encoded;
    }
};

const WriteResponseSink = struct {
    committed_size: ?i64 = null,

    fn messageSink(self: *WriteResponseSink) grpc.MessageSink {
        return .{ .ptr = self, .messageFn = message };
    }

    fn message(ptr: *anyopaque, payload: []const u8) anyerror!void {
        const self: *WriteResponseSink = @ptrCast(@alignCast(ptr));
        if (self.committed_size != null) return;
        self.committed_size = (try proto.WriteResponse.decode(payload)).committed_size;
    }
};

const ReadResponseSink = struct {
    dest: *http_blobs.Download,

    fn messageSink(self: *ReadResponseSink) grpc.MessageSink {
        return .{ .ptr = self, .messageFn = message };
    }

    fn message(ptr: *anyopaque, payload: []const u8) anyerror!void {
        const self: *ReadResponseSink = @ptrCast(@alignCast(ptr));
        try self.dest.write((try proto.ReadResponse.decode(payload)).data);
    }
};

fn batchReadEntryLen(digest: CasDigest) usize {
    return proto.BatchUpdateBlobsRequest.entryLen(digest) + batch_read_status_bytes;
}

fn indexOfDigest(digests: []const CasDigest, d: CasDigest) ?usize {
    for (digests, 0..) |x, i| if (x.eql(d)) return i;
    return null;
}

pub fn exceedsActionResultBlobs(allocator: Allocator, result: *const ActionResult) Allocator.Error!bool {
    if (result.output_files.len + 2 <= max_action_result_blobs) return false;
    var seen = std.AutoHashMapUnmanaged([32]u8, void).empty;
    defer seen.deinit(allocator);
    for (result.output_files) |f| try countBlob(allocator, &seen, f.digest);
    try countBlob(allocator, &seen, result.stdout_digest);
    try countBlob(allocator, &seen, result.stderr_digest);
    return seen.count() > max_action_result_blobs;
}

fn countBlob(allocator: Allocator, seen: *std.AutoHashMapUnmanaged([32]u8, void), d: CasDigest) Allocator.Error!void {
    if (d.size_bytes > 0) try seen.put(allocator, d.hash, {});
}

pub fn convertProtoActionResult(allocator: Allocator, pr: proto.ActionResult) !ActionResult {
    const out_files = try allocator.alloc(OutputFile, pr.output_files.len);
    defer allocator.free(out_files);

    for (pr.output_files, 0..) |of, i| {
        const pd = of.digest orelse return error.InvalidRemoteDigest;
        const d = pd.toCas() catch return error.InvalidRemoteDigest;
        out_files[i] = .{ .path = of.path, .digest = d, .is_executable = of.is_executable };
    }

    const stdout_digest = if (pr.stdout_digest) |sd|
        sd.toCas() catch return error.InvalidRemoteDigest
    else
        CasDigest.fromBytes(pr.stdout_raw);

    const stderr_digest = if (pr.stderr_digest) |sd|
        sd.toCas() catch return error.InvalidRemoteDigest
    else
        CasDigest.fromBytes(pr.stderr_raw);

    return ActionResult.create(allocator, out_files, pr.exit_code, stdout_digest, stderr_digest);
}

pub fn convertStoringInlineStreams(io: Io, allocator: Allocator, cas: *LocalCas, pr: proto.ActionResult) !ActionResult {
    var result = try convertProtoActionResult(allocator, pr);
    errdefer result.deinit();
    storeInlineStream(io, cas, pr.stdout_raw, pr.stdout_digest == null, &result.stdout_digest);
    storeInlineStream(io, cas, pr.stderr_raw, pr.stderr_digest == null, &result.stderr_digest);
    return result;
}

fn storeInlineStream(io: Io, cas: *LocalCas, raw: []const u8, raw_only: bool, digest: *CasDigest) void {
    if (raw.len == 0 or !CasDigest.fromBytes(raw).eql(digest.*)) return;
    _ = cas.putBytes(io, raw) catch {
        if (raw_only) digest.* = CasDigest.empty;
    };
}

test "chunkBySize keeps each run within the limit and isolates oversized items" {
    const gpa = std.testing.allocator;
    const ends = try chunkBySize(gpa, &.{ 3, 3, 3, 10, 1, 1 }, 6, max_batch_entries);
    defer gpa.free(ends);
    try std.testing.expectEqualSlices(usize, &.{ 2, 3, 4, 6 }, ends);

    const none = try chunkBySize(gpa, &.{}, 6, max_batch_entries);
    defer gpa.free(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "chunkBySize ends a run at the entry cap or the byte limit, whichever comes first" {
    const gpa = std.testing.allocator;
    const sizes = try gpa.alloc(u64, 2 * max_batch_entries + 1);
    defer gpa.free(sizes);
    @memset(sizes, 1);

    const exact = try chunkBySize(gpa, sizes[0..max_batch_entries], 1 << 20, max_batch_entries);
    defer gpa.free(exact);
    try std.testing.expectEqualSlices(usize, &.{max_batch_entries}, exact);

    const by_count = try chunkBySize(gpa, sizes, 1 << 20, max_batch_entries);
    defer gpa.free(by_count);
    try std.testing.expectEqualSlices(usize, &.{ max_batch_entries, 2 * max_batch_entries, 2 * max_batch_entries + 1 }, by_count);

    const by_bytes = try chunkBySize(gpa, sizes, 300, max_batch_entries);
    defer gpa.free(by_bytes);
    try std.testing.expectEqualSlices(usize, &.{ 300, 600, 900, 1001 }, by_bytes);

    sizes[0] = 200;
    const mixed = try chunkBySize(gpa, sizes, 250, max_batch_entries);
    defer gpa.free(mixed);
    try std.testing.expectEqual(@as(usize, 51), mixed[0]);
    var start: usize = 0;
    for (mixed) |end| {
        try std.testing.expect(end - start <= max_batch_entries);
        start = end;
    }
}

test "exceedsActionResultBlobs counts distinct non-empty output blobs against the cap" {
    const gpa = std.testing.allocator;
    const files = try gpa.alloc(OutputFile, max_action_result_blobs + 2);
    defer gpa.free(files);
    var names: [max_action_result_blobs + 2][16]u8 = undefined;
    for (files, &names, 0..) |*f, *name, i| {
        const path = try std.fmt.bufPrint(name, "out/{d}", .{i});
        f.* = .{ .path = path, .digest = CasDigest.fromBytes(path) };
    }
    const empty = CasDigest.empty;

    const check = struct {
        fn run(out: []const OutputFile) !bool {
            const none = CasDigest.empty;
            var r = try ActionResult.create(std.testing.allocator, out, 0, none, none);
            defer r.deinit();
            return exceedsActionResultBlobs(std.testing.allocator, &r);
        }
    };

    try std.testing.expect(!try check.run(files[0..max_action_result_blobs]));
    try std.testing.expect(try check.run(files[0 .. max_action_result_blobs + 1]));

    files[max_action_result_blobs].digest = files[0].digest;
    try std.testing.expect(!try check.run(files[0 .. max_action_result_blobs + 1]));

    files[max_action_result_blobs].digest = empty;
    files[max_action_result_blobs + 1].digest = empty;
    try std.testing.expect(!try check.run(files));
}

test "exceedsActionResultBlobs counts non-empty stdout and stderr blobs against the cap" {
    const gpa = std.testing.allocator;
    const files = try gpa.alloc(OutputFile, max_action_result_blobs - 1);
    defer gpa.free(files);
    var names: [max_action_result_blobs - 1][16]u8 = undefined;
    for (files, &names, 0..) |*f, *name, i| {
        const path = try std.fmt.bufPrint(name, "out/{d}", .{i});
        f.* = .{ .path = path, .digest = CasDigest.fromBytes(path) };
    }
    const check = struct {
        fn run(out: []const OutputFile, stdout: []const u8, stderr: []const u8) !bool {
            var r = try ActionResult.create(std.testing.allocator, out, 0, CasDigest.fromBytes(stdout), CasDigest.fromBytes(stderr));
            defer r.deinit();
            return exceedsActionResultBlobs(std.testing.allocator, &r);
        }
    };

    try std.testing.expect(!try check.run(files, "warning\n", ""));
    try std.testing.expect(try check.run(files, "warning\n", "error\n"));
    try std.testing.expect(!try check.run(files, "same\n", "same\n"));
    try std.testing.expect(!try check.run(files[0 .. max_action_result_blobs - 2], "warning\n", "error\n"));
}

test "a RESOURCE_EXHAUSTED response is a rate-limit error" {
    var bytes: [0]u8 = .{};
    var msgs: [0][]const u8 = .{};
    const resp: grpc.RpcResponse = .{ .allocator = std.testing.allocator, .http_status = 200, .grpc_status = @backingInt(grpc.StatusCode.resource_exhausted), .grpc_message = &bytes, .messages = &msgs, .raw_body = &bytes };
    try std.testing.expectEqual(error.RemoteRateLimited, statusError(&resp));
}

const CountingCas = struct {
    blobs: std.AutoHashMapUnmanaged([32]u8, []u8) = .empty,
    find_calls: std.ArrayList(usize) = .empty,
    batch_update_calls: std.ArrayList(usize) = .empty,
    batch_read_calls: std.ArrayList(usize) = .empty,
    corrupt: ?[32]u8 = null,
    omit: ?[32]u8 = null,
    max_message_bytes: ?usize = null,
    bytestream_writes: usize = 0,
    entry_status: i32 = 0,
    fail_batch_update: bool = false,
    claim_missing: []const CasDigest = &.{},

    fn deinit(self: *CountingCas, gpa: Allocator) void {
        var it = self.blobs.valueIterator();
        while (it.next()) |v| gpa.free(v.*);
        self.blobs.deinit(gpa);
        self.find_calls.deinit(gpa);
        self.batch_update_calls.deinit(gpa);
        self.batch_read_calls.deinit(gpa);
    }

    fn transport(self: *CountingCas) Transport {
        return .{ .ptr = self, .vtable = &.{ .call = call } };
    }

    fn ok(alloc: Allocator, payload: []u8) !grpc.RpcResponse {
        errdefer alloc.free(payload);
        const msgs = try alloc.alloc([]const u8, 1);
        msgs[0] = payload;
        return .{ .allocator = alloc, .http_status = 200, .grpc_status = 0, .grpc_message = try alloc.dupe(u8, ""), .messages = msgs, .raw_body = payload };
    }

    fn call(ptr: *anyopaque, alloc: Allocator, method: []const u8, frames: []const []const u8) anyerror!grpc.RpcResponse {
        const self: *CountingCas = @ptrCast(@alignCast(ptr));
        const gpa = std.testing.allocator;
        const batch = std.mem.eql(u8, method, Methods.batch_update_blobs) or std.mem.eql(u8, method, Methods.batch_read_blobs);
        if (self.max_message_bytes) |limit| if (batch and frames[0].len > limit) {
            return .{ .allocator = alloc, .http_status = 200, .grpc_status = @backingInt(grpc.StatusCode.resource_exhausted), .grpc_message = try alloc.dupe(u8, "message too large"), .messages = try alloc.alloc([]const u8, 0), .raw_body = try alloc.alloc(u8, 0) };
        };
        if (std.mem.eql(u8, method, Methods.bytestream_write)) {
            var data: std.ArrayList(u8) = .empty;
            defer data.deinit(gpa);
            for (frames) |f| try data.appendSlice(gpa, (try proto.WriteRequest.decode(f)).data);
            const d = CasDigest.fromBytes(data.items);
            const gop = try self.blobs.getOrPut(gpa, d.hash);
            if (!gop.found_existing) gop.value_ptr.* = try data.toOwnedSlice(gpa);
            self.bytestream_writes += 1;
            return ok(alloc, try (proto.WriteResponse{ .committed_size = @intCast(d.size_bytes) }).encode(alloc));
        }
        if (std.mem.eql(u8, method, Methods.find_missing_blobs)) {
            const req = try proto.FindMissingBlobsRequest.decode(alloc, frames[0]);
            defer req.freeDecoded(alloc);
            try self.find_calls.append(gpa, req.blob_digests.len);
            var missing: std.ArrayList(proto.Digest) = .empty;
            defer missing.deinit(alloc);
            for (req.blob_digests) |pd| {
                if (!self.blobs.contains((try pd.toCas()).hash)) try missing.append(alloc, pd);
            }
            const claim_hexes = try alloc.alloc([64]u8, self.claim_missing.len);
            defer alloc.free(claim_hexes);
            for (self.claim_missing, claim_hexes) |d, *hex| try missing.append(alloc, proto.Digest.fromCas(d, hex));
            return ok(alloc, try (proto.FindMissingBlobsResponse{ .missing_blob_digests = missing.items }).encode(alloc));
        }
        if (std.mem.eql(u8, method, Methods.batch_update_blobs)) {
            const req = try proto.BatchUpdateBlobsRequest.decode(alloc, frames[0]);
            defer req.freeDecoded(alloc);
            try self.batch_update_calls.append(gpa, req.requests.len);
            if (self.fail_batch_update) return error.ConnectionResetByPeer;
            if (self.entry_status != 0) {
                const resps = try alloc.alloc(proto.BatchUpdateBlobsResponse.Response, req.requests.len);
                defer alloc.free(resps);
                for (req.requests, resps) |r, *out| out.* = .{ .digest = r.digest, .status = .{ .code = self.entry_status } };
                return ok(alloc, try (proto.BatchUpdateBlobsResponse{ .responses = resps }).encode(alloc));
            }
            for (req.requests) |r| {
                const d = try r.digest.?.toCas();
                const gop = try self.blobs.getOrPut(gpa, d.hash);
                if (!gop.found_existing) gop.value_ptr.* = try gpa.dupe(u8, r.data);
            }
            return ok(alloc, try (proto.BatchUpdateBlobsResponse{}).encode(alloc));
        }
        if (std.mem.eql(u8, method, Methods.batch_read_blobs)) {
            const req = try proto.BatchReadBlobsRequest.decode(alloc, frames[0]);
            defer req.freeDecoded(alloc);
            try self.batch_read_calls.append(gpa, req.digests.len);
            const resps = try alloc.alloc(proto.BatchReadBlobsResponse.Response, req.digests.len);
            defer alloc.free(resps);
            for (req.digests, resps) |pd, *r| {
                const d = try pd.toCas();
                if (self.blobs.get(d.hash)) |data| {
                    const bad = if (self.corrupt) |h| std.mem.eql(u8, &h, &d.hash) else false;
                    r.* = .{ .digest = pd, .data = if (bad) "tampered" else data };
                } else {
                    r.* = .{ .digest = pd, .status = .{ .code = @backingInt(grpc.StatusCode.not_found) } };
                }
                if (self.entry_status != 0) r.* = .{ .digest = pd, .status = .{ .code = self.entry_status } };
            }
            var kept: usize = 0;
            for (resps) |r| {
                if (self.omit) |h| if (std.mem.eql(u8, &h, &(try r.digest.?.toCas()).hash)) continue;
                resps[kept] = r;
                kept += 1;
            }
            const body = try (proto.BatchReadBlobsResponse{ .responses = resps[0..kept] }).encode(alloc);
            if (self.max_message_bytes) |limit| if (body.len > limit) {
                alloc.free(body);
                return error.ResponseOverLimit;
            };
            return ok(alloc, body);
        }
        return error.UnexpectedMethod;
    }
};

test "CacheClient chunks FindMissingBlobs and batch calls to the contract limits and round-trips blobs" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);

    var server: CountingCas = .{ .max_message_bytes = 400 };
    defer server.deinit(gpa);
    var client = try CacheClient.init(gpa, server.transport(), .{ .batch_blob_threshold = 64, .batch_request_bytes = 400 });
    defer client.deinit();

    const n = max_find_missing_digests + 20;
    const digests = try gpa.alloc(CasDigest, n);
    defer gpa.free(digests);
    for (digests, 0..) |*d, i| {
        var buf: [40]u8 = undefined;
        d.* = try cas.putBytes(io, try std.fmt.bufPrint(&buf, "blob-{d:0>30}", .{i}));
    }

    try client.uploadMissingBlobs(io, gpa, &cas, &.{}, digests);
    try std.testing.expectEqualSlices(usize, &.{ max_find_missing_digests, 20 }, server.find_calls.items);
    var uploaded: usize = 0;
    for (server.batch_update_calls.items) |c| uploaded += c;
    try std.testing.expectEqual(n, uploaded);
    try std.testing.expect(server.batch_update_calls.items.len > 1);
    try std.testing.expectEqual(0, server.bytestream_writes);

    var tmp2 = std.testing.tmpDir(.{ .iterate = true });
    defer tmp2.cleanup();
    const root2 = try tmp2.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root2);
    var fresh = try LocalCas.init(io, gpa, root2);
    defer fresh.deinit(io);
    try client.fetchIntoCas(io, gpa, &fresh, digests[0..10]);
    for (digests[0..10]) |d| try std.testing.expect(fresh.contains(io, d));
    try std.testing.expect(server.batch_read_calls.items.len > 1);

    server.corrupt = digests[11].hash;
    try std.testing.expectError(error.DownloadHashMismatch, client.fetchIntoCas(io, gpa, &fresh, digests[11..12]));
    try std.testing.expect(!fresh.contains(io, digests[11]));

    const absent = CasDigest.fromBytes("never uploaded");
    try std.testing.expectError(error.RemoteBlobMissing, client.fetchIntoCas(io, gpa, &fresh, &.{absent}));
}

test "CacheClient splits batch calls of small blobs at max_batch_entries" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);

    var server: CountingCas = .{};
    defer server.deinit(gpa);
    var client = try CacheClient.init(gpa, server.transport(), .{ .batch_request_bytes = grpc_web_batch_request_bytes });
    defer client.deinit();

    const n = 2 * max_batch_entries + 1;
    const digests = try gpa.alloc(CasDigest, n);
    defer gpa.free(digests);
    for (digests, 0..) |*d, i| {
        var buf: [16]u8 = undefined;
        d.* = try cas.putBytes(io, try std.fmt.bufPrint(&buf, "b{d}", .{i}));
    }

    try client.uploadBlobs(io, gpa, &cas, &.{}, digests);
    try std.testing.expectEqualSlices(usize, &.{ max_batch_entries, max_batch_entries, 1 }, server.batch_update_calls.items);

    var tmp2 = std.testing.tmpDir(.{ .iterate = true });
    defer tmp2.cleanup();
    const root2 = try tmp2.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root2);
    var fresh = try LocalCas.init(io, gpa, root2);
    defer fresh.deinit(io);
    try client.fetchIntoCas(io, gpa, &fresh, digests);
    try std.testing.expectEqualSlices(usize, &.{ max_batch_entries, max_batch_entries, 1 }, server.batch_read_calls.items);
    for (digests) |d| try std.testing.expect(fresh.contains(io, d));
}

test "BatchUpdateBlobs requests stay within the server's message limit, framing included" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);

    const limit = 4096;
    var server: CountingCas = .{ .max_message_bytes = limit };
    defer server.deinit(gpa);
    var client = try CacheClient.init(gpa, server.transport(), .{ .instance_name = "main", .batch_blob_threshold = limit, .batch_request_bytes = limit });
    defer client.deinit();

    var digests: [17]CasDigest = undefined;
    var buf: [limit]u8 = undefined;
    for (digests[0..16], 0..) |*d, i| {
        @memset(buf[0 .. limit / 16], @intCast('a' + i));
        d.* = try cas.putBytes(io, buf[0 .. limit / 16]);
    }
    @memset(&buf, 'z');
    digests[16] = try cas.putBytes(io, &buf);

    try client.uploadMissingBlobs(io, gpa, &cas, &.{}, &digests);
    try std.testing.expectEqual(1, server.bytestream_writes);
    for (digests) |d| try std.testing.expect(server.blobs.contains(d.hash));

    var tmp2 = std.testing.tmpDir(.{ .iterate = true });
    defer tmp2.cleanup();
    const root2 = try tmp2.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root2);
    var fresh = try LocalCas.init(io, gpa, root2);
    defer fresh.deinit(io);
    try client.fetchIntoCas(io, gpa, &fresh, digests[0..16]);
    for (digests[0..16]) |d| try std.testing.expect(fresh.contains(io, d));
}

test "a BatchUpdateBlobs entry's status maps to the error of its code" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    const digest = try cas.putBytes(io, "entry");

    const cases = [_]struct { code: grpc.StatusCode, err: ClientError }{
        .{ .code = .resource_exhausted, .err = error.RemoteRateLimited },
        .{ .code = .unauthenticated, .err = error.RemoteUnauthenticated },
        .{ .code = .permission_denied, .err = error.RemotePermissionDenied },
        .{ .code = .invalid_argument, .err = error.BatchUpdateFailed },
    };
    for (cases) |c| {
        var server: CountingCas = .{ .entry_status = @backingInt(c.code) };
        defer server.deinit(gpa);
        var client = try CacheClient.init(gpa, server.transport(), .{});
        defer client.deinit();
        try std.testing.expectError(c.err, client.uploadBlobs(io, gpa, &cas, &.{}, &.{digest}));
    }
}

test "a BatchReadBlobs response that leaves out a requested blob fails with RemoteBlobMissing after storing the rest" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);

    var server: CountingCas = .{};
    defer server.deinit(gpa);
    var client = try CacheClient.init(gpa, server.transport(), .{});
    defer client.deinit();

    const blobs = [_][]const u8{ "first blob", "second blob", "third blob" };
    var digests: [blobs.len]CasDigest = undefined;
    for (blobs, &digests) |b, *d| d.* = try cas.putBytes(io, b);
    try client.uploadBlobs(io, gpa, &cas, &.{}, &digests);

    var tmp2 = std.testing.tmpDir(.{ .iterate = true });
    defer tmp2.cleanup();
    const root2 = try tmp2.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root2);
    var fresh = try LocalCas.init(io, gpa, root2);
    defer fresh.deinit(io);

    server.omit = digests[1].hash;
    try std.testing.expectError(error.RemoteBlobMissing, client.fetchIntoCas(io, gpa, &fresh, &digests));
    try std.testing.expectEqualSlices(usize, &.{3}, server.batch_read_calls.items);
    try std.testing.expect(fresh.contains(io, digests[0]));
    try std.testing.expect(!fresh.contains(io, digests[1]));
    try std.testing.expect(fresh.contains(io, digests[2]));
    try std.testing.expectEqual(2, client.stats.blobs_downloaded.load(.monotonic));

    server.omit = null;
    try client.fetchIntoCas(io, gpa, &fresh, &digests);
    try std.testing.expectEqualSlices(usize, &.{ 3, 1 }, server.batch_read_calls.items);
    for (digests) |d| try std.testing.expect(fresh.contains(io, d));
}

test "a BatchReadBlobs entry's status maps to the error of its code" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    const digest = CasDigest.fromBytes("remote only");

    const cases = [_]struct { code: grpc.StatusCode, err: ClientError }{
        .{ .code = .resource_exhausted, .err = error.RemoteRateLimited },
        .{ .code = .unauthenticated, .err = error.RemoteUnauthenticated },
        .{ .code = .permission_denied, .err = error.RemotePermissionDenied },
        .{ .code = .not_found, .err = error.RemoteBlobMissing },
        .{ .code = .internal, .err = error.RemoteRpcFailed },
    };
    for (cases) |c| {
        var server: CountingCas = .{ .entry_status = @backingInt(c.code) };
        defer server.deinit(gpa);
        var client = try CacheClient.init(gpa, server.transport(), .{});
        defer client.deinit();
        try std.testing.expectError(c.err, client.fetchIntoCas(io, gpa, &cas, &.{digest}));
    }
}

test "BatchReadBlobs requests leave room for a long instance name" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);

    const limit = 400;
    var server: CountingCas = .{ .max_message_bytes = limit };
    defer server.deinit(gpa);
    const instance: [200]u8 = @splat('i');
    var client = try CacheClient.init(gpa, server.transport(), .{ .instance_name = &instance, .batch_request_bytes = limit });
    defer client.deinit();
    var digests: [4]CasDigest = undefined;
    for (&digests, 0..) |*d, i| d.* = try cas.putBytes(io, &.{@intCast('a' + i)});
    try client.uploadBlobs(io, gpa, &cas, &.{}, &digests);

    var tmp2 = std.testing.tmpDir(.{ .iterate = true });
    defer tmp2.cleanup();
    const root2 = try tmp2.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root2);
    var fresh = try LocalCas.init(io, gpa, root2);
    defer fresh.deinit(io);
    try client.fetchIntoCas(io, gpa, &fresh, &digests);
    for (digests) |d| try std.testing.expect(fresh.contains(io, d));
}

test "uploadBlobs frees a blob read for the next batch when flushing the previous batch fails" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);

    var server: CountingCas = .{ .fail_batch_update = true };
    defer server.deinit(gpa);
    var client = try CacheClient.init(gpa, server.transport(), .{ .batch_blob_threshold = 64, .batch_request_bytes = 160 });
    defer client.deinit();

    const first = try cas.putBytes(io, "first blob, thirty bytes long.");
    const second = try cas.putBytes(io, "second blob, thirty bytes long");
    try std.testing.expectError(error.ConnectionResetByPeer, client.uploadBlobs(io, gpa, &cas, &.{}, &.{ first, second }));
    try std.testing.expectEqualSlices(usize, &.{1}, server.batch_update_calls.items);
}

test "uploadMissingBlobs uploads only the blobs it asked about, whatever else the server calls missing" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);

    const asked = try cas.putBytes(io, "blob of this build");
    const unrelated = try cas.putBytes(io, "blob of another workspace");
    const asked_twice = CasDigest.fromBytes("blob of this build");

    var server: CountingCas = .{ .claim_missing = &.{ unrelated, asked_twice } };
    defer server.deinit(gpa);
    var client = try CacheClient.init(gpa, server.transport(), .{});
    defer client.deinit();

    try client.uploadMissingBlobs(io, gpa, &cas, &.{}, &.{asked});
    try std.testing.expect(server.blobs.contains(asked.hash));
    try std.testing.expect(!server.blobs.contains(unrelated.hash));
    try std.testing.expectEqualSlices(usize, &.{1}, server.batch_update_calls.items);
}

fn corruptInPlace(io: Io, cas: *const LocalCas, digest: CasDigest) !void {
    const hex = digest.toHex();
    var file = try cas.blobs_dir.openFile(io, &hex, .{ .mode = .read_write });
    defer file.close(io);
    try file.writePositionalAll(io, "X", digest.size_bytes - 1);
}

test "uploadBlobs refuses and evicts a local blob changed in place, on the batch and the ByteStream path" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);

    const small = try cas.putBytes(io, "small blob");
    const large = try cas.putBytes(io, "a blob above the sixteen byte threshold");
    const intact = try cas.putBytes(io, "another blob above the sixteen byte threshold");
    try corruptInPlace(io, &cas, small);
    try corruptInPlace(io, &cas, large);
    try std.testing.expect(cas.contains(io, small));
    try std.testing.expect(cas.contains(io, large));

    var server: CountingCas = .{};
    defer server.deinit(gpa);
    var client = try CacheClient.init(gpa, server.transport(), .{ .batch_blob_threshold = 16, .bytestream_chunk_size = 8 });
    defer client.deinit();

    try std.testing.expectError(error.CorruptBlob, client.uploadBlobs(io, gpa, &cas, &.{}, &.{small}));
    try std.testing.expectError(error.CorruptBlob, client.uploadBlobs(io, gpa, &cas, &.{}, &.{large}));
    try client.uploadBlobs(io, gpa, &cas, &.{}, &.{intact});

    try std.testing.expect(!cas.contains(io, small));
    try std.testing.expect(!cas.contains(io, large));
    try std.testing.expect(cas.contains(io, intact));
    try std.testing.expect(!server.blobs.contains(small.hash));
    try std.testing.expect(!server.blobs.contains(large.hash));
    try std.testing.expect(server.blobs.contains(intact.hash));
}
