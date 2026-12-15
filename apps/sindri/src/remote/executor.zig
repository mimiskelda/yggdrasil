const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const digest_mod = @import("../cas/digest.zig");
const local_cas = @import("../cas/local_cas.zig");
const merkle = @import("../cas/merkle.zig");
const action_cache = @import("../cas/action_cache.zig");
const ir = @import("../ir/ir.zig");
const executor_mod = @import("../engine/executor.zig");
const events = @import("../engine/events.zig");
const diagnostic = @import("../diagnostic/diagnostic.zig");
const proto = @import("proto.zig");
const grpc = @import("grpc.zig");

const deadline_exceeded: i32 = @backingInt(grpc.StatusCode.deadline_exceeded);

pub const max_missing_input_reuploads: usize = 2;

const upload_claim_bytes: u64 = 16 * 1024 * 1024;
const cache_client = @import("cache_client.zig");
const UploadTracker = @import("upload_tracker.zig").UploadTracker;

const toolchains_mod = @import("../engine/toolchains.zig");
const workspace_mod = @import("../loader/workspace.zig");
const path_mod = @import("../loader/path.zig");
const execution_platform = @import("../engine/execution_platform.zig");

pub const CasDigest = digest_mod.Digest;
pub const LocalCas = local_cas.LocalCas;
pub const ActionResult = action_cache.ActionResult;
pub const OutputFile = action_cache.OutputFile;
pub const Executor = executor_mod.Executor;
pub const ExecuteRequest = executor_mod.ExecuteRequest;
pub const Transport = grpc.Transport;

pub const CacheClient = cache_client.CacheClient;

pub const default_batch_blob_threshold = cache_client.default_batch_blob_threshold;
pub const default_bytestream_chunk_size = cache_client.default_bytestream_chunk_size;

pub const Methods = cache_client.Methods;

pub const RemoteError = error{
    RemoteRpcFailed,
    RemoteExecutionFailed,
    MissingExecuteResponse,
    InvalidRemoteDigest,
    MissingLocalBlob,
    DownloadHashMismatch,
    UploadSizeMismatch,
    BatchUpdateFailed,
    EmptyArgv,
    ActionFailed,
    PlatformPropertyConflict,
    RemoteInputsMissing,
};

pub const RemoteStats = struct {
    remote_cache_hits: std.atomic.Value(usize) = .init(0),
    remote_executions: std.atomic.Value(usize) = .init(0),
};

pub const RemoteExecutorConfig = struct {
    instance_name: []const u8 = "",
    batch_blob_threshold: usize = default_batch_blob_threshold,
    batch_request_bytes: usize = cache_client.default_batch_request_bytes,
    bytestream_chunk_size: usize = default_bytestream_chunk_size,
    skip_cache_lookup: bool = false,
    directory_memo_bytes: usize = default_directory_memo_bytes,
};

pub const default_directory_memo_bytes: usize = 128 * 1024 * 1024;

const InMemoryBlob = cache_client.InMemoryBlob;

pub const PreparedReapiAction = struct {
    allocator: Allocator,
    action_digest: CasDigest,
    command_digest: CasDigest,
    reapi_input_root_digest: CasDigest,
    mem_blobs: std.ArrayList(InMemoryBlob),
    owned_bytes: std.ArrayList([]u8),
    input_file_digests: std.ArrayList(CasDigest),

    pub fn blobDigests(self: *const PreparedReapiAction, allocator: Allocator) Allocator.Error![]CasDigest {
        const out = try allocator.alloc(CasDigest, self.mem_blobs.items.len + self.input_file_digests.items.len);
        for (self.mem_blobs.items, out[0..self.mem_blobs.items.len]) |b, *d| d.* = b.digest;
        @memcpy(out[self.mem_blobs.items.len..], self.input_file_digests.items);
        return out;
    }

    pub fn deinit(self: *PreparedReapiAction) void {
        for (self.owned_bytes.items) |b| self.allocator.free(b);
        self.owned_bytes.deinit(self.allocator);
        self.mem_blobs.deinit(self.allocator);
        self.input_file_digests.deinit(self.allocator);
        self.* = undefined;
    }
};

pub const formatReadResourceName = cache_client.formatReadResourceName;
pub const formatWriteResourceName = cache_client.formatWriteResourceName;

const ExecuteStream = struct {
    allocator: Allocator,
    stages: ?events.StageReporter,
    done: ?[]u8 = null,

    fn sink(self: *ExecuteStream) grpc.MessageSink {
        return .{ .ptr = self, .messageFn = message };
    }

    fn message(ptr: *anyopaque, payload: []const u8) anyerror!void {
        const self: *ExecuteStream = @ptrCast(@alignCast(ptr));
        const op = proto.Operation.decode(payload) catch return;
        if (op.done) {
            const copy = try self.allocator.dupe(u8, payload);
            if (self.done) |d| self.allocator.free(d);
            self.done = copy;
            return;
        }
        const reporter = self.stages orelse return;
        const meta = (proto.ExecuteOperationMetadata.of(op) catch return) orelse return;
        reporter.report(stageOf(meta.stage) orelse return, meta.worker);
    }
};

pub fn stageOf(stage: proto.ExecutionStage) ?events.Stage {
    return switch (stage) {
        .cache_check => .cache_check,
        .queued => .queued,
        .executing => .executing,
        else => null,
    };
}

pub const RemoteExecutor = struct {
    allocator: Allocator,
    client: CacheClient,
    cas: *LocalCas,
    skip_cache_lookup: bool,
    stats: RemoteStats = .{},
    uploads: UploadTracker,
    platform_properties: []proto.Platform.Property = &.{},
    directories: DirectoryMemo = .{},

    pub fn init(
        allocator: Allocator,
        transport: Transport,
        cas: *LocalCas,
        config: RemoteExecutorConfig,
    ) Allocator.Error!RemoteExecutor {
        return .{
            .allocator = allocator,
            .client = try CacheClient.init(allocator, transport, .{
                .instance_name = config.instance_name,
                .batch_blob_threshold = config.batch_blob_threshold,
                .batch_request_bytes = config.batch_request_bytes,
                .bytestream_chunk_size = config.bytestream_chunk_size,
            }),
            .cas = cas,
            .skip_cache_lookup = config.skip_cache_lookup,
            .uploads = .init(allocator),
            .directories = .init(allocator, config.directory_memo_bytes),
        };
    }

    pub fn deinit(self: *RemoteExecutor) void {
        self.directories.deinit();
        self.freePlatformProperties();
        self.uploads.deinit();
        self.client.deinit();
        self.* = undefined;
    }

    pub fn setPlatformProperties(self: *RemoteExecutor, props: []const workspace_mod.ExecutionProperty) Allocator.Error!void {
        const owned = try self.allocator.alloc(proto.Platform.Property, props.len);
        var n: usize = 0;
        errdefer {
            for (owned[0..n]) |p| {
                self.allocator.free(p.name);
                self.allocator.free(p.value);
            }
            self.allocator.free(owned);
        }
        for (props) |p| {
            const name = try self.allocator.dupe(u8, p.name);
            errdefer self.allocator.free(name);
            owned[n] = .{ .name = name, .value = try self.allocator.dupe(u8, p.value) };
            n += 1;
        }
        std.mem.sort(proto.Platform.Property, owned, {}, propertyLessThan);
        self.freePlatformProperties();
        self.platform_properties = owned;
    }

    fn freePlatformProperties(self: *RemoteExecutor) void {
        for (self.platform_properties) |p| {
            self.allocator.free(p.name);
            self.allocator.free(p.value);
        }
        self.allocator.free(self.platform_properties);
        self.platform_properties = &.{};
    }

    pub fn executor(self: *RemoteExecutor) Executor {
        return .{
            .ptr = self,
            .vtable = &.{
                .execute = executeVtable,
                .check_cache = checkCacheVtable,
            },
        };
    }

    fn checkCacheVtable(
        ptr: *anyopaque,
        io: Io,
        allocator: Allocator,
        req: ExecuteRequest,
    ) anyerror!?ActionResult {
        const self: *RemoteExecutor = @ptrCast(@alignCast(ptr));
        return self.checkCache(io, allocator, req);
    }

    fn executeVtable(
        ptr: *anyopaque,
        io: Io,
        allocator: Allocator,
        req: ExecuteRequest,
    ) anyerror!ActionResult {
        const self: *RemoteExecutor = @ptrCast(@alignCast(ptr));
        return self.execute(io, allocator, req);
    }

    pub fn checkCache(
        self: *RemoteExecutor,
        io: Io,
        allocator: Allocator,
        req: ExecuteRequest,
    ) !?ActionResult {
        return self.checkCacheInner(io, allocator, req) catch |err| return reportOversize(req.diag, err);
    }

    fn checkCacheInner(
        self: *RemoteExecutor,
        io: Io,
        allocator: Allocator,
        req: ExecuteRequest,
    ) !?ActionResult {
        if (self.skip_cache_lookup or req.skip_cache_lookup) return null;
        if (req.action.argv.len == 0) return error.EmptyArgv;
        if (req.stages) |s| s.report(.cache_check, "");

        var prepared = try self.prepareRequest(io, allocator, req);
        defer prepared.deinit();

        if (try self.getActionResult(io, allocator, prepared.action_digest)) |cached| {
            var result = cached;
            errdefer result.deinit();
            if (!usableCachedResult(req, &result)) {
                result.deinit();
                return null;
            }
            try self.localizeStreams(io, allocator, &result);
            _ = self.stats.remote_cache_hits.fetchAdd(1, .monotonic);
            return result;
        }
        return null;
    }

    pub fn execute(
        self: *RemoteExecutor,
        io: Io,
        allocator: Allocator,
        req: ExecuteRequest,
    ) !ActionResult {
        return self.executeInner(io, allocator, req) catch |err| return reportOversize(req.diag, err);
    }

    fn executeInner(
        self: *RemoteExecutor,
        io: Io,
        allocator: Allocator,
        req: ExecuteRequest,
    ) !ActionResult {
        if (req.action.argv.len == 0) return error.EmptyArgv;

        var prepared = try self.prepareRequest(io, allocator, req);
        defer prepared.deinit();

        const skip_cache_lookup = self.skip_cache_lookup or req.skip_cache_lookup;

        if (req.stages) |s| s.report(.uploading, "");
        _ = try self.uploadMissingBlobs(io, allocator, &prepared, false);

        var exec_outcome = try self.submitWithReuploads(io, allocator, &prepared, req, skip_cache_lookup);
        if (exec_outcome.cached_result and !usableCachedResult(req, &exec_outcome.result)) {
            exec_outcome.freeOutput(allocator);
            exec_outcome.result.deinit();
            exec_outcome = try self.submitWithReuploads(io, allocator, &prepared, req, true);
        }
        defer exec_outcome.freeOutput(allocator);
        errdefer exec_outcome.result.deinit();

        if (exec_outcome.cached_result) {
            _ = self.stats.remote_cache_hits.fetchAdd(1, .monotonic);
        } else {
            _ = self.stats.remote_executions.fetchAdd(1, .monotonic);
        }

        if (exec_outcome.timed_out or exec_outcome.result.exit_code != 0) {
            if (req.failure) |f| try self.recordFailure(io, allocator, f, &exec_outcome, req.timeout_s);
            return error.ActionFailed;
        }

        try self.localizeStreams(io, allocator, &exec_outcome.result);
        return exec_outcome.result;
    }

    fn submitWithReuploads(
        self: *RemoteExecutor,
        io: Io,
        allocator: Allocator,
        prepared: *const PreparedReapiAction,
        req: ExecuteRequest,
        skip_cache_lookup: bool,
    ) !ExecuteOutcome {
        var reuploads: usize = 0;
        while (true) {
            const since = self.uploads.lastUpload(io);
            return self.submitExecute(io, allocator, prepared.action_digest, skip_cache_lookup, req.stages, req.diag) catch |err| {
                if (err != error.RemoteInputsMissing or reuploads == max_missing_input_reuploads) return err;
                reuploads += 1;
                if (req.stages) |s| s.report(.uploading, "");
                const missing = self.uploadMissingBlobs(io, allocator, prepared, true) catch |upload_err| {
                    if (req.diag) |d| d.clear();
                    return upload_err;
                };
                if (missing == 0) {
                    const all = try prepared.blobDigests(allocator);
                    defer allocator.free(all);
                    if (!self.uploads.uploadedSince(io, all, since)) return err;
                }
                if (req.diag) |d| d.clear();
                continue;
            };
        }
    }

    fn usableCachedResult(req: ExecuteRequest, result: *const ActionResult) bool {
        return result.exit_code == 0 and action_cache.outputsMatch(req.action.outputs, result.output_files);
    }

    fn localizeStreams(self: *RemoteExecutor, io: Io, allocator: Allocator, result: *ActionResult) error{OutOfMemory}!void {
        const streams = [_]*CasDigest{ &result.stdout_digest, &result.stderr_digest };
        var wanted: [2]CasDigest = undefined;
        var n: usize = 0;
        for (streams) |d| {
            if (d.size_bytes == 0 or self.cas.contains(io, d.*)) continue;
            wanted[n] = d.*;
            n += 1;
        }
        if (n == 0) return;
        self.client.fetchIntoCas(io, allocator, self.cas, wanted[0..n]) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => for (streams) |d| {
                if (d.size_bytes > 0 and !self.cas.contains(io, d.*)) d.* = CasDigest.empty;
            },
        };
    }

    pub fn prepareRequest(self: *RemoteExecutor, io: Io, allocator: Allocator, req: ExecuteRequest) !PreparedReapiAction {
        if (req.toolchains.len == 0) return self.prepareReapiAction(io, allocator, req.action, req.input_root_digest, req.timeout_s);
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const root = try graftToolchains(io, a, self.cas, req.input_root_digest, req.toolchains);

        const launcher = try toolchains_mod.remoteLauncher(a, req.toolchains, req.action.env);
        const argv = try a.alloc([]const u8, req.action.argv.len + 4);
        argv[0] = "/bin/sh";
        argv[1] = "-c";
        argv[2] = launcher;
        argv[3] = toolchains_mod.remote_launcher_name;
        @memcpy(argv[4..], req.action.argv);
        var action = req.action;
        action.argv = argv;
        return self.prepareReapiAction(io, allocator, action, root, req.timeout_s);
    }

    pub fn prepareReapiAction(
        self: *RemoteExecutor,
        io: Io,
        allocator: Allocator,
        action: ir.Action,
        local_input_root_digest: CasDigest,
        timeout_s: ?u64,
    ) !PreparedReapiAction {
        var conversion: Conversion = .{
            .io = io,
            .allocator = allocator,
            .cas = self.cas,
            .memo = &self.directories,
        };
        errdefer conversion.deinitOutput();
        defer conversion.deinitScratch();

        const reapi_root_digest = try conversion.visit(local_input_root_digest);

        const env_sorted = try allocator.alloc(proto.Command.EnvironmentVariable, action.env.len);
        defer allocator.free(env_sorted);
        for (action.env, 0..) |ev, i| {
            env_sorted[i] = .{ .name = ev.key, .value = ev.value };
        }
        std.mem.sort(proto.Command.EnvironmentVariable, env_sorted, {}, struct {
            fn lt(_: void, a: proto.Command.EnvironmentVariable, b: proto.Command.EnvironmentVariable) bool {
                return std.mem.order(u8, a.name, b.name) == .lt;
            }
        }.lt);

        const outs_sorted = try allocator.dupe([]const u8, action.outputs);
        defer allocator.free(outs_sorted);
        std.mem.sort([]const u8, outs_sorted, {}, path_mod.lessThanStr);

        const props_sorted = try mergePlatformProperties(allocator, self.platform_properties, action.platform_properties);
        defer allocator.free(props_sorted);

        const platform: ?proto.Platform = if (props_sorted.len > 0)
            .{ .properties = props_sorted }
        else
            null;

        const reapi_cmd = proto.Command{
            .arguments = action.argv,
            .environment_variables = env_sorted,
            .output_files = outs_sorted,
            .output_paths = outs_sorted,
            .platform = platform,
        };
        const cmd_bytes = try reapi_cmd.encode(allocator);
        const cmd_digest = CasDigest.fromBytes(cmd_bytes);
        try conversion.addOwnedBlob(cmd_digest, cmd_bytes);

        var cmd_hex: [64]u8 = undefined;
        var root_hex: [64]u8 = undefined;
        const reapi_action = proto.Action{
            .command_digest = proto.Digest.fromCas(cmd_digest, &cmd_hex),
            .input_root_digest = proto.Digest.fromCas(reapi_root_digest, &root_hex),
            .timeout = if (timeout_s) |secs| .{ .seconds = std.math.cast(i64, secs) orelse std.math.maxInt(i64) } else null,
            .do_not_cache = false,
            .platform = platform,
        };
        const act_bytes = try reapi_action.encode(allocator);
        const act_digest = CasDigest.fromBytes(act_bytes);
        try conversion.addOwnedBlob(act_digest, act_bytes);

        return .{
            .allocator = allocator,
            .action_digest = act_digest,
            .command_digest = cmd_digest,
            .reapi_input_root_digest = reapi_root_digest,
            .mem_blobs = conversion.mem_blobs,
            .owned_bytes = conversion.owned_bytes,
            .input_file_digests = conversion.input_files,
        };
    }

    pub fn getActionResult(
        self: *const RemoteExecutor,
        io: Io,
        allocator: Allocator,
        action_digest: CasDigest,
    ) !?ActionResult {
        return self.client.getActionResult(io, allocator, self.cas, action_digest);
    }

    pub fn uploadMissingBlobs(
        self: *RemoteExecutor,
        io: Io,
        allocator: Allocator,
        prepared: *const PreparedReapiAction,
        recheck: bool,
    ) !usize {
        const candidates = try prepared.blobDigests(allocator);
        defer allocator.free(candidates);

        const unknown = try self.uploads.unknown(io, allocator, candidates);
        defer allocator.free(unknown.digests);
        const checked = if (recheck) candidates else unknown.digests;
        if (checked.len == 0) return 0;
        const missing = try self.client.findMissingBlobs(allocator, checked);
        defer allocator.free(missing);
        if (!recheck) try self.uploads.markPresent(io, checked, missing, unknown.epoch);

        var pending = try allocator.dupe(CasDigest, missing);
        defer allocator.free(pending);
        var theirs: std.ArrayList(CasDigest) = .empty;
        defer theirs.deinit(allocator);
        var force = recheck;
        while (pending.len > 0) {
            var start: usize = 0;
            while (start < pending.len) {
                var end = start + 1;
                var bytes = pending[start].size_bytes;
                while (end < pending.len and bytes + pending[end].size_bytes <= upload_claim_bytes) : (end += 1) bytes += pending[end].size_bytes;
                var claim = try self.uploads.claim(io, allocator, pending[start..end], force);
                defer claim.deinit(allocator);
                start = end;
                self.client.uploadBlobs(io, allocator, self.cas, prepared.mem_blobs.items, claim.mine) catch |err| {
                    self.uploads.release(io, claim.mine, false);
                    return err;
                };
                self.uploads.release(io, claim.mine, true);
                try theirs.appendSlice(allocator, claim.theirs);
            }
            force = false;
            const failed = try self.uploads.wait(io, allocator, theirs.items);
            theirs.clearRetainingCapacity();
            allocator.free(pending);
            pending = failed;
        }
        return missing.len;
    }

    const ExecuteOutcome = struct {
        result: ActionResult,
        cached_result: bool,
        timed_out: bool = false,
        stdout_raw: []u8 = &.{},
        stderr_raw: []u8 = &.{},

        fn freeOutput(self: *ExecuteOutcome, allocator: Allocator) void {
            allocator.free(self.stdout_raw);
            allocator.free(self.stderr_raw);
            self.stdout_raw = &.{};
            self.stderr_raw = &.{};
        }
    };

    fn recordFailure(
        self: *RemoteExecutor,
        io: Io,
        allocator: Allocator,
        failure: *executor_mod.ActionFailure,
        outcome: *const ExecuteOutcome,
        timeout_s: ?u64,
    ) !void {
        const stdout = try self.failureStream(io, allocator, outcome.stdout_raw, outcome.result.stdout_digest);
        defer allocator.free(stdout);
        const stderr = try self.failureStream(io, allocator, outcome.stderr_raw, outcome.result.stderr_digest);
        defer allocator.free(stderr);
        const term: executor_mod.Termination = if (outcome.timed_out)
            .{ .remote_timed_out = timeout_s }
        else
            .{ .exited = outcome.result.exit_code };
        try failure.record(allocator, term, stdout, stderr);
    }

    fn failureStream(
        self: *RemoteExecutor,
        io: Io,
        allocator: Allocator,
        raw: []const u8,
        digest: CasDigest,
    ) Allocator.Error![]u8 {
        if (raw.len > 0 or digest.size_bytes == 0) return allocator.dupe(u8, raw);
        if (self.cas.contains(io, digest)) {
            if (self.cas.getBytes(io, allocator, digest)) |bytes| return bytes else |_| {}
        }
        return self.downloadBlob(allocator, digest) catch |err| {
            const hex = digest.toHex();
            return std.fmt.allocPrint(allocator, "<could not fetch output blob {s}: {s}>", .{ &hex, @errorName(err) });
        };
    }

    pub fn submitExecute(
        self: *const RemoteExecutor,
        io: Io,
        allocator: Allocator,
        action_digest: CasDigest,
        skip_cache_lookup: bool,
        stages: ?events.StageReporter,
        diag: ?*diagnostic.Diagnostic,
    ) !ExecuteOutcome {
        var hex: [64]u8 = undefined;
        const exec_req = proto.ExecuteRequest{
            .instance_name = self.client.instance_name,
            .skip_cache_lookup = skip_cache_lookup,
            .action_digest = proto.Digest.fromCas(action_digest, &hex),
        };
        const req_bytes = try exec_req.encode(allocator);
        defer allocator.free(req_bytes);

        var request: grpc.SingleMessage = .{ .payload = req_bytes };
        var operations: ExecuteStream = .{ .allocator = allocator, .stages = stages };
        defer if (operations.done) |d| allocator.free(d);
        var resp_rpc = try self.client.transport.stream(allocator, Methods.execute, request.source(), operations.sink());
        defer resp_rpc.deinit();
        if (!resp_rpc.isOk()) {
            const err: anyerror = switch (executeStatusError(resp_rpc.grpc_status)) {
                error.RemoteInputsMissing => error.RemoteInputsMissing,
                else => cache_client.statusError(&resp_rpc),
            };
            reportStatus(diag, err, resp_rpc.grpc_status, resp_rpc.grpc_message);
            return err;
        }

        const op = try proto.Operation.decode(operations.done orelse return error.MissingExecuteResponse);
        if (op.err) |st| {
            if (st.code == deadline_exceeded) return .{ .result = try convertProtoActionResult(allocator, .{}), .cached_result = false, .timed_out = true };
            if (st.code != 0) {
                const err = executeStatusError(st.code);
                reportStatus(diag, err, st.code, st.message);
                return err;
            }
        }
        const any_resp = op.response orelse return error.MissingExecuteResponse;
        const exec_resp = try proto.ExecuteResponse.decode(allocator, any_resp.value);
        defer exec_resp.freeDecoded(allocator);

        const timed_out = if (exec_resp.status) |st| st.code == deadline_exceeded else false;
        if (exec_resp.status) |st| {
            if (st.code != 0 and !timed_out) {
                const err = executeStatusError(st.code);
                reportStatus(diag, err, st.code, st.message);
                return err;
            }
        }
        const proto_ar = exec_resp.result orelse if (timed_out) proto.ActionResult{} else return error.MissingExecuteResponse;
        var ar = try cache_client.convertStoringInlineStreams(io, allocator, self.cas, proto_ar);
        errdefer ar.deinit();
        var outcome: ExecuteOutcome = .{
            .result = ar,
            .cached_result = exec_resp.cached_result,
            .timed_out = timed_out,
        };
        if (timed_out or proto_ar.exit_code != 0) {
            errdefer outcome.freeOutput(allocator);
            outcome.stdout_raw = try allocator.dupe(u8, proto_ar.stdout_raw);
            outcome.stderr_raw = try allocator.dupe(u8, proto_ar.stderr_raw);
        }
        return outcome;
    }

    pub fn downloadBlob(
        self: *RemoteExecutor,
        allocator: Allocator,
        expected_digest: CasDigest,
    ) ![]u8 {
        return self.client.downloadBlob(allocator, expected_digest);
    }

    pub fn ensureBlobsInLocalCas(
        self: *RemoteExecutor,
        io: Io,
        allocator: Allocator,
        digests: []const CasDigest,
        diag: ?*diagnostic.Diagnostic,
    ) !void {
        self.client.fetchIntoCas(io, allocator, self.cas, digests) catch |err| return reportOversize(diag, err);
    }

    pub fn batchable(self: *const RemoteExecutor, digest: CasDigest) bool {
        return self.client.batchable(digest);
    }

    pub fn downloadBlobToFile(
        self: *RemoteExecutor,
        io: Io,
        allocator: Allocator,
        digest: CasDigest,
        dest_dir: Io.Dir,
        rel_path: []const u8,
        is_executable: bool,
        diag: ?*diagnostic.Diagnostic,
    ) !void {
        return self.downloadBlobToFileInner(io, allocator, digest, dest_dir, rel_path, is_executable) catch |err| return reportOversize(diag, err);
    }

    fn downloadBlobToFileInner(
        self: *RemoteExecutor,
        io: Io,
        allocator: Allocator,
        digest: CasDigest,
        dest_dir: Io.Dir,
        rel_path: []const u8,
        is_executable: bool,
    ) !void {
        if (!path_mod.isCleanRelativePath(rel_path)) return error.InvalidOutputPath;
        const slash = std.mem.findScalarLast(u8, rel_path, '/');
        if (slash) |i| try dest_dir.createDirPath(io, rel_path[0..i]);

        var name_buf: [64]u8 = undefined;
        const tmp_name = LocalCas.nextTempName(".sindri-download", &name_buf);
        var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const tmp_path = if (slash) |i|
            std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ rel_path[0..i], tmp_name }) catch return error.NameTooLong
        else
            tmp_name;
        var renamed = false;
        defer if (!renamed) dest_dir.deleteFile(io, tmp_path) catch {};

        if (self.cas.contains(io, digest)) {
            const bytes = try self.cas.getBytes(io, allocator, digest);
            defer allocator.free(bytes);
            try dest_dir.writeFile(io, .{ .sub_path = tmp_path, .data = bytes });
        } else {
            var file = try dest_dir.createFile(io, tmp_path, .{ .truncate = true });
            defer file.close(io);
            try self.client.downloadToFile(io, allocator, digest, file);
        }
        if (is_executable) {
            var f = try dest_dir.openFile(io, tmp_path, .{});
            defer f.close(io);
            f.setPermissions(io, .fromMode(0o755)) catch {};
        }
        try Io.Dir.rename(dest_dir, tmp_path, dest_dir, rel_path, io);
        renamed = true;
    }
};

fn executeStatusError(code: i32) RemoteError {
    return switch (code) {
        @backingInt(grpc.StatusCode.failed_precondition), @backingInt(grpc.StatusCode.not_found) => error.RemoteInputsMissing,
        else => error.RemoteExecutionFailed,
    };
}

fn reportOversize(diag: ?*diagnostic.Diagnostic, err: anytype) @TypeOf(err) {
    if (err == error.ResponseTooLarge) diagnostic.report(diag, "ResponseTooLarge: {f}", .{&grpc.last_oversize});
    return err;
}

fn reportStatus(diag: ?*diagnostic.Diagnostic, err: anyerror, code: i32, message: []const u8) void {
    const name = std.enums.tagName(grpc.StatusCode, @fromBackingInt(@intCast(code))) orelse "unknown code";
    const sep: []const u8 = if (message.len > 0) ": " else "";
    diagnostic.report(diag, "{s}: Execute returned gRPC status {d} ({s}){s}{f}", .{ @errorName(err), code, name, sep, Printable{ .text = message } });
}

const Printable = struct {
    text: []const u8,

    pub fn format(self: Printable, w: *Io.Writer) Io.Writer.Error!void {
        for (self.text) |c| try w.writeByte(if (c < 0x20 or c == 0x7f) '?' else c);
    }
};

fn graftToolchains(io: Io, a: Allocator, cas: *LocalCas, root: CasDigest, mounts: []const toolchains_mod.Mount) !CasDigest {
    const root_bytes = try cas.getBytes(io, a, root);
    const node = try merkle.deserializeDirectoryNode(a, root_bytes);
    for (node.directories) |d| if (std.mem.eql(u8, d.name, toolchains_mod.mount_dir)) return error.ToolchainMountDirInInputs;
    for (node.files) |f| if (std.mem.eql(u8, f.name, toolchains_mod.mount_dir)) return error.ToolchainMountDirInInputs;

    const tc_entries = try a.alloc(merkle.DirectoryEntry, mounts.len);
    for (mounts, tc_entries) |m, *e| e.* = .{ .name = m.name, .digest = try m.treeDigest(io, null) };
    std.mem.sort(merkle.DirectoryEntry, tc_entries, {}, dirEntryLess);
    const tc_bytes = try merkle.serializeDirectoryNode(a, .{ .files = &.{}, .directories = tc_entries });
    const tc_digest = try cas.putBytes(io, tc_bytes);

    const dirs = try a.alloc(merkle.DirectoryEntry, node.directories.len + 1);
    @memcpy(dirs[0..node.directories.len], node.directories);
    dirs[node.directories.len] = .{ .name = toolchains_mod.mount_dir, .digest = tc_digest };
    std.mem.sort(merkle.DirectoryEntry, dirs, {}, dirEntryLess);
    const new_root = try merkle.serializeDirectoryNode(a, .{ .files = node.files, .directories = dirs });
    return cas.putBytes(io, new_root);
}

fn dirEntryLess(_: void, x: merkle.DirectoryEntry, y: merkle.DirectoryEntry) bool {
    return std.mem.order(u8, x.name, y.name) == .lt;
}

const ConvertedDirectory = struct {
    reapi_digest: CasDigest,
    bytes: []const u8,
    files: []const CasDigest,
    children: []const CasDigest,
};

const DirectoryMemo = struct {
    mutex: Io.Mutex = .init,
    arena: ?std.heap.ArenaAllocator = null,
    entries: std.AutoHashMapUnmanaged([32]u8, *const ConvertedDirectory) = .empty,
    used_bytes: usize = 0,
    limit_bytes: usize = 0,

    const entry_overhead = @sizeOf(ConvertedDirectory) + @sizeOf([32]u8) + @sizeOf(*const ConvertedDirectory);

    fn init(gpa: Allocator, limit_bytes: usize) DirectoryMemo {
        return .{ .arena = .init(gpa), .limit_bytes = limit_bytes };
    }

    fn deinit(self: *DirectoryMemo) void {
        if (self.arena) |*arena| {
            self.entries.deinit(arena.child_allocator);
            arena.deinit();
        }
        self.* = undefined;
    }

    fn get(self: *DirectoryMemo, io: Io, local: CasDigest) ?*const ConvertedDirectory {
        if (self.arena == null) return null;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.entries.get(local.hash);
    }

    fn put(
        self: *DirectoryMemo,
        io: Io,
        local: CasDigest,
        reapi_digest: CasDigest,
        bytes: []const u8,
        files: []const CasDigest,
        children: []const CasDigest,
    ) ?*const ConvertedDirectory {
        const arena = if (self.arena) |*a| a else return null;
        const cost = entry_overhead + bytes.len + (files.len + children.len) * @sizeOf(CasDigest);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.entries.get(local.hash)) |existing| return existing;
        if (cost > self.limit_bytes - self.used_bytes) return null;
        self.entries.ensureUnusedCapacity(arena.child_allocator, 1) catch return null;
        const a = arena.allocator();
        const entry = a.create(ConvertedDirectory) catch return null;
        entry.* = .{
            .reapi_digest = reapi_digest,
            .bytes = a.dupe(u8, bytes) catch return null,
            .files = a.dupe(CasDigest, files) catch return null,
            .children = a.dupe(CasDigest, children) catch return null,
        };
        self.entries.putAssumeCapacityNoClobber(local.hash, entry);
        self.used_bytes += cost;
        return entry;
    }
};

const Conversion = struct {
    io: Io,
    allocator: Allocator,
    cas: *const LocalCas,
    memo: *DirectoryMemo,
    mem_blobs: std.ArrayList(InMemoryBlob) = .empty,
    owned_bytes: std.ArrayList([]u8) = .empty,
    input_files: std.ArrayList(CasDigest) = .empty,
    seen_mem: std.AutoHashMapUnmanaged([32]u8, void) = .empty,
    seen_files: std.AutoHashMapUnmanaged([32]u8, void) = .empty,
    seen_dirs: std.AutoHashMapUnmanaged([32]u8, CasDigest) = .empty,

    fn deinitOutput(self: *Conversion) void {
        for (self.owned_bytes.items) |b| self.allocator.free(b);
        self.owned_bytes.deinit(self.allocator);
        self.mem_blobs.deinit(self.allocator);
        self.input_files.deinit(self.allocator);
    }

    fn deinitScratch(self: *Conversion) void {
        self.seen_mem.deinit(self.allocator);
        self.seen_files.deinit(self.allocator);
        self.seen_dirs.deinit(self.allocator);
    }

    fn addOwnedBlob(self: *Conversion, digest: CasDigest, bytes: []u8) Allocator.Error!void {
        errdefer self.allocator.free(bytes);
        if ((try self.seen_mem.getOrPut(self.allocator, digest.hash)).found_existing) {
            self.allocator.free(bytes);
            return;
        }
        try self.owned_bytes.ensureUnusedCapacity(self.allocator, 1);
        try self.mem_blobs.append(self.allocator, .{ .digest = digest, .bytes = bytes });
        self.owned_bytes.appendAssumeCapacity(bytes);
    }

    fn addBorrowedBlob(self: *Conversion, digest: CasDigest, bytes: []const u8) Allocator.Error!void {
        if ((try self.seen_mem.getOrPut(self.allocator, digest.hash)).found_existing) return;
        try self.mem_blobs.append(self.allocator, .{ .digest = digest, .bytes = bytes });
    }

    fn addFile(self: *Conversion, digest: CasDigest) Allocator.Error!void {
        if (!(try self.seen_files.getOrPut(self.allocator, digest.hash)).found_existing) {
            try self.input_files.append(self.allocator, digest);
        }
    }

    fn visit(self: *Conversion, local: CasDigest) anyerror!CasDigest {
        if (self.seen_dirs.get(local.hash)) |reapi_digest| return reapi_digest;
        const reapi_digest = if (self.memo.get(self.io, local)) |entry| blk: {
            for (entry.files) |f| try self.addFile(f);
            for (entry.children) |c| _ = try self.visit(c);
            try self.addBorrowedBlob(entry.reapi_digest, entry.bytes);
            break :blk entry.reapi_digest;
        } else try self.convert(local);
        try self.seen_dirs.put(self.allocator, local.hash, reapi_digest);
        return reapi_digest;
    }

    fn convert(self: *Conversion, local: CasDigest) anyerror!CasDigest {
        const allocator = self.allocator;
        const raw_node = try self.cas.getBytes(self.io, allocator, local);
        defer allocator.free(raw_node);

        const node = try merkle.deserializeDirectoryNode(allocator, raw_node);
        defer {
            allocator.free(node.files);
            allocator.free(node.directories);
        }

        const file_hexes = try allocator.alloc([64]u8, node.files.len);
        defer allocator.free(file_hexes);
        const proto_files = try allocator.alloc(proto.FileNode, node.files.len);
        defer allocator.free(proto_files);
        const file_digests = try allocator.alloc(CasDigest, node.files.len);
        defer allocator.free(file_digests);

        for (node.files, proto_files, file_hexes, file_digests) |f, *pf, *hex, *fd| {
            pf.* = .{
                .name = f.name,
                .digest = proto.Digest.fromCas(f.digest, hex),
                .is_executable = f.is_executable,
            };
            fd.* = f.digest;
            try self.addFile(f.digest);
        }

        const dir_hexes = try allocator.alloc([64]u8, node.directories.len);
        defer allocator.free(dir_hexes);
        const proto_dirs = try allocator.alloc(proto.DirectoryNode, node.directories.len);
        defer allocator.free(proto_dirs);
        const children = try allocator.alloc(CasDigest, node.directories.len);
        defer allocator.free(children);

        for (node.directories, proto_dirs, dir_hexes, children) |sub, *pd, *hex, *child| {
            const sub_reapi_digest = try self.visit(sub.digest);
            pd.* = .{
                .name = sub.name,
                .digest = proto.Digest.fromCas(sub_reapi_digest, hex),
            };
            child.* = sub.digest;
        }

        const proto_dir = proto.Directory{
            .files = proto_files,
            .directories = proto_dirs,
        };
        const dir_bytes = try proto_dir.encode(allocator);
        const dir_digest = CasDigest.fromBytes(dir_bytes);
        if (self.memo.put(self.io, local, dir_digest, dir_bytes, file_digests, children)) |entry| {
            allocator.free(dir_bytes);
            try self.addBorrowedBlob(entry.reapi_digest, entry.bytes);
        } else try self.addOwnedBlob(dir_digest, dir_bytes);
        return dir_digest;
    }
};

const convertProtoActionResult = cache_client.convertProtoActionResult;

fn propertyLessThan(_: void, a: proto.Platform.Property, b: proto.Platform.Property) bool {
    const ord = std.mem.order(u8, a.name, b.name);
    if (ord != .eq) return ord == .lt;
    return std.mem.order(u8, a.value, b.value) == .lt;
}

fn mergePlatformProperties(
    allocator: Allocator,
    platform: []const proto.Platform.Property,
    action: []const ir.Property,
) (Allocator.Error || error{PlatformPropertyConflict})![]proto.Platform.Property {
    const own = try allocator.alloc(proto.Platform.Property, action.len);
    defer allocator.free(own);
    for (action, own) |p, *o| o.* = .{ .name = p.key, .value = p.value };
    std.mem.sort(proto.Platform.Property, own, {}, propertyLessThan);
    if (platform.len == 0) return allocator.dupe(proto.Platform.Property, own);

    const out = try allocator.alloc(proto.Platform.Property, platform.len + own.len);
    errdefer allocator.free(out);
    var i: usize = 0;
    var j: usize = 0;
    var n: usize = 0;
    while (i < platform.len or j < own.len) {
        const from_platform = j == own.len or (i < platform.len and switch (std.mem.order(u8, platform[i].name, own[j].name)) {
            .lt => true,
            .gt => false,
            .eq => {
                if (!std.mem.eql(u8, platform[i].value, own[j].value)) return error.PlatformPropertyConflict;
                j += 1;
                continue;
            },
        });
        if (from_platform) {
            out[n] = platform[i];
            i += 1;
        } else {
            out[n] = own[j];
            j += 1;
        }
        n += 1;
    }
    return allocator.realloc(out, n);
}

fn prepareAndFree(allocator: Allocator, executor: *RemoteExecutor, action: ir.Action, root: CasDigest) !void {
    var prepared = try executor.prepareReapiAction(std.testing.io, allocator, action, root, 60);
    prepared.deinit();
}

test "prepareReapiAction frees each blob once when an allocation fails" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);

    const file_d = try cas.putBytes(io, "data");
    var tree = try merkle.buildTree(gpa, &.{.{ .path = "dir/file.txt", .digest = file_d }});
    defer tree.deinit();
    const root_d = try tree.storeInto(io, &cas);

    var executor: RemoteExecutor = .{ .allocator = gpa, .client = undefined, .cas = &cas, .skip_cache_lookup = false, .uploads = undefined };
    const action: ir.Action = .{
        .argv = &.{ "/bin/sh", "-c", "true" },
        .env = &.{.{ .key = "LANG", .value = "C" }},
        .input_depset = undefined,
        .outputs = &.{"out.txt"},
        .platform_properties = &.{.{ .key = "OSFamily", .value = "Linux" }},
    };
    try std.testing.checkAllAllocationFailures(gpa, prepareAndFree, .{ &executor, action, root_d });
}

test "the execution constraint is not part of the REAPI Command or Action" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var tree = try merkle.buildTree(gpa, &.{.{ .path = "in.txt", .digest = try cas.putBytes(io, "in") }});
    defer tree.deinit();
    const root_d = try tree.storeInto(io, &cas);

    var executor: RemoteExecutor = .{ .allocator = gpa, .client = undefined, .cas = &cas, .skip_cache_lookup = false, .uploads = undefined };
    const anywhere: ir.Action = .{
        .argv = &.{ "/bin/sh", "-c", "true" },
        .env = &.{},
        .input_depset = 0,
        .outputs = &.{"out.txt"},
        .platform_properties = &.{.{ .key = "OSFamily", .value = "Linux" }},
    };
    var native = anywhere;
    native.exec = .target;

    var a = try executor.prepareReapiAction(io, gpa, anywhere, root_d, 60);
    defer a.deinit();
    var b = try executor.prepareReapiAction(io, gpa, native, root_d, 60);
    defer b.deinit();
    try std.testing.expect(a.command_digest.eql(b.command_digest));
    try std.testing.expect(a.action_digest.eql(b.action_digest));
}

fn encodedPlatform(gpa: Allocator, prepared: *const PreparedReapiAction) ![]u8 {
    var cmd_bytes: ?[]const u8 = null;
    var act_bytes: ?[]const u8 = null;
    for (prepared.mem_blobs.items) |b| {
        if (b.digest.eql(prepared.command_digest)) cmd_bytes = b.bytes;
        if (b.digest.eql(prepared.action_digest)) act_bytes = b.bytes;
    }
    const cmd = try proto.Command.decode(gpa, cmd_bytes.?);
    defer cmd.freeDecoded(gpa);
    const act = try proto.Action.decode(gpa, act_bytes.?);
    defer act.freeDecoded(gpa);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const cmd_props = if (cmd.platform) |p| p.properties else &.{};
    const act_props = if (act.platform) |p| p.properties else &.{};
    try std.testing.expectEqual(cmd_props.len, act_props.len);
    for (cmd_props, act_props) |c, a| {
        try std.testing.expectEqualStrings(c.name, a.name);
        try std.testing.expectEqualStrings(c.value, a.value);
        try out.print(gpa, "{s}={s}\n", .{ c.name, c.value });
    }
    return out.toOwnedSlice(gpa);
}

test "the Command and Action carry the execution platform's properties merged with the action's, sorted" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var tree = try merkle.buildTree(gpa, &.{.{ .path = "in.txt", .digest = try cas.putBytes(io, "in") }});
    defer tree.deinit();
    const root_d = try tree.storeInto(io, &cas);

    var executor: RemoteExecutor = .{ .allocator = gpa, .client = undefined, .cas = &cas, .skip_cache_lookup = false, .uploads = undefined };
    defer executor.freePlatformProperties();
    const plain: ir.Action = .{ .argv = &.{ "/bin/sh", "-c", "true" }, .env = &.{}, .input_depset = 0, .outputs = &.{"out.txt"}, .platform_properties = &.{} };
    var networked = plain;
    networked.platform_properties = &.{.{ .key = "requires-network", .value = "true" }};

    var bare = try executor.prepareReapiAction(io, gpa, plain, root_d, 60);
    defer bare.deinit();
    for (bare.mem_blobs.items) |b| {
        if (b.digest.eql(bare.command_digest)) {
            const cmd = try proto.Command.decode(gpa, b.bytes);
            defer cmd.freeDecoded(gpa);
            try std.testing.expect(cmd.platform == null);
        }
        if (b.digest.eql(bare.action_digest)) {
            const act = try proto.Action.decode(gpa, b.bytes);
            defer act.freeDecoded(gpa);
            try std.testing.expect(act.platform == null);
        }
    }
    const bare_props = try encodedPlatform(gpa, &bare);
    defer gpa.free(bare_props);
    try std.testing.expectEqualStrings("", bare_props);
    var bare_net = try executor.prepareReapiAction(io, gpa, networked, root_d, 60);
    defer bare_net.deinit();
    const bare_net_props = try encodedPlatform(gpa, &bare_net);
    defer gpa.free(bare_net_props);
    try std.testing.expectEqualStrings("requires-network=true\n", bare_net_props);

    try executor.setPlatformProperties(&.{ .{ .name = "OSFamily", .value = "linux" }, .{ .name = "ISA", .value = "x86-64" } });
    var with = try executor.prepareReapiAction(io, gpa, plain, root_d, 60);
    defer with.deinit();
    const with_props = try encodedPlatform(gpa, &with);
    defer gpa.free(with_props);
    try std.testing.expectEqualStrings("ISA=x86-64\nOSFamily=linux\n", with_props);
    try std.testing.expect(!with.action_digest.eql(bare.action_digest));

    var with_net = try executor.prepareReapiAction(io, gpa, networked, root_d, 60);
    defer with_net.deinit();
    const with_net_props = try encodedPlatform(gpa, &with_net);
    defer gpa.free(with_net_props);
    try std.testing.expectEqualStrings("ISA=x86-64\nOSFamily=linux\nrequires-network=true\n", with_net_props);

    var repeated = plain;
    repeated.platform_properties = &.{ .{ .key = "ISA", .value = "x86-64" }, .{ .key = "ISA", .value = "x86-64" } };
    var with_repeated = try executor.prepareReapiAction(io, gpa, repeated, root_d, 60);
    defer with_repeated.deinit();
    try std.testing.expect(with_repeated.action_digest.eql(with.action_digest));

    var conflicting = plain;
    conflicting.platform_properties = &.{ .{ .key = "ISA", .value = "aarch64" }, .{ .key = "ISA", .value = "x86-64" } };
    try std.testing.expectError(error.PlatformPropertyConflict, executor.prepareReapiAction(io, gpa, conflicting, root_d, 60));

    try executor.setPlatformProperties(&.{});
    var cleared = try executor.prepareReapiAction(io, gpa, networked, root_d, 60);
    defer cleared.deinit();
    try std.testing.expect(cleared.action_digest.eql(bare_net.action_digest));
}

test "prepareReapiAction with execution platform properties frees each allocation once when one fails" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var tree = try merkle.buildTree(gpa, &.{.{ .path = "in.txt", .digest = try cas.putBytes(io, "in") }});
    defer tree.deinit();
    const root_d = try tree.storeInto(io, &cas);

    var executor: RemoteExecutor = .{ .allocator = gpa, .client = undefined, .cas = &cas, .skip_cache_lookup = false, .uploads = undefined };
    defer executor.freePlatformProperties();
    try executor.setPlatformProperties(&.{ .{ .name = "OSFamily", .value = "linux" }, .{ .name = "ISA", .value = "x86-64" } });
    const action: ir.Action = .{
        .argv = &.{ "/bin/sh", "-c", "true" },
        .env = &.{},
        .input_depset = 0,
        .outputs = &.{"out.txt"},
        .platform_properties = &.{ .{ .key = "ISA", .value = "x86-64" }, .{ .key = "requires-network", .value = "true" } },
    };
    try std.testing.checkAllAllocationFailures(gpa, prepareAndFree, .{ &executor, action, root_d });
}

test "the worker-contract property of the chosen execution platform is in the encoded Command and Action, and the local executor chooses no properties" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var ws = try workspace_mod.parse(gpa,
        \\execution {
        \\    platform os="linux" arch="x86_64" {
        \\        property "OSFamily" "linux"
        \\        property "ISA" "x86-64"
        \\        property "sindri-worker-contract" "1"
        \\    }
        \\}
    );
    defer ws.deinit();

    const target: execution_platform.Platform = .{ .os = "linux", .arch = "x86_64" };
    const local = try execution_platform.select(gpa, .local, target, null);
    defer gpa.free(local.offered);
    try std.testing.expectEqual(@as(usize, 0), local.chosen.?.properties.len);
    const remote = try execution_platform.select(gpa, .{ .remote = .{ .declared = ws.execution_platforms } }, target, null);
    defer gpa.free(remote.offered);

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var tree = try merkle.buildTree(gpa, &.{.{ .path = "in.txt", .digest = try cas.putBytes(io, "in") }});
    defer tree.deinit();
    const root_d = try tree.storeInto(io, &cas);

    var executor: RemoteExecutor = .{ .allocator = gpa, .client = undefined, .cas = &cas, .skip_cache_lookup = false, .uploads = undefined };
    defer executor.freePlatformProperties();
    const action: ir.Action = .{
        .argv = &.{ "/bin/sh", "-c", "true" },
        .env = &.{},
        .input_depset = 0,
        .outputs = &.{"out.txt"},
        .platform_properties = &.{.{ .key = "requires-network", .value = "true" }},
    };

    try executor.setPlatformProperties(local.chosen.?.properties);
    var without = try executor.prepareReapiAction(io, gpa, action, root_d, 60);
    defer without.deinit();
    const without_props = try encodedPlatform(gpa, &without);
    defer gpa.free(without_props);
    try std.testing.expectEqualStrings("requires-network=true\n", without_props);

    try executor.setPlatformProperties(remote.chosen.?.properties);
    var with = try executor.prepareReapiAction(io, gpa, action, root_d, 60);
    defer with.deinit();
    const with_props = try encodedPlatform(gpa, &with);
    defer gpa.free(with_props);
    try std.testing.expectEqualStrings("ISA=x86-64\nOSFamily=linux\nrequires-network=true\nsindri-worker-contract=1\n", with_props);
    try std.testing.expect(!with.action_digest.eql(without.action_digest));
}

test "ByteStream resource name formatting with and without instance_name" {
    const gpa = std.testing.allocator;
    const d = CasDigest.fromBytes("hello");

    const r1 = try formatReadResourceName(gpa, "", d);
    defer gpa.free(r1);
    try std.testing.expect(std.mem.startsWith(u8, r1, "blobs/2cf24dba"));
    try std.testing.expect(std.mem.endsWith(u8, r1, "/5"));

    const r2 = try formatReadResourceName(gpa, "prod-cluster", d);
    defer gpa.free(r2);
    try std.testing.expect(std.mem.startsWith(u8, r2, "prod-cluster/blobs/2cf24dba"));

    const w1 = try formatWriteResourceName(gpa, "ci", "uuid-1", d);
    defer gpa.free(w1);
    try std.testing.expect(std.mem.startsWith(u8, w1, "ci/uploads/uuid-1/blobs/2cf24dba"));
    try std.testing.expect(std.mem.endsWith(u8, w1, "/5"));
}

test "RemoteExecutor uploads >4MB blobs via ByteStream.Write and small blobs via BatchUpdateBlobs" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);

    const small_d = try cas.putBytes(io, "small-data");
    const big_bytes = try gpa.alloc(u8, 300);
    defer gpa.free(big_bytes);
    @memset(big_bytes, 'Z');
    const big_d = try cas.putBytes(io, big_bytes);

    var tree = try merkle.buildTree(gpa, &.{
        .{ .path = "small.txt", .digest = small_d },
        .{ .path = "big.bin", .digest = big_d },
    });
    defer tree.deinit();
    const root_d = try tree.storeInto(io, &cas);

    const MockTransport = struct {
        saw_batch: usize = 0,
        saw_stream_frames: usize = 0,
        saw_execute: usize = 0,

        fn transport(self: *@This()) Transport {
            return .{ .ptr = self, .vtable = &.{ .call = callFn } };
        }

        fn callFn(
            ptr: *anyopaque,
            alloc: Allocator,
            method_path: []const u8,
            request_frames: []const []const u8,
        ) anyerror!grpc.RpcResponse {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (std.mem.eql(u8, method_path, Methods.get_action_result)) {
                return .{
                    .allocator = alloc,
                    .http_status = 200,
                    .grpc_status = @backingInt(grpc.StatusCode.not_found),
                    .grpc_message = try alloc.dupe(u8, "not found"),
                    .messages = try alloc.alloc([]const u8, 0),
                    .raw_body = try alloc.dupe(u8, ""),
                };
            }
            if (std.mem.eql(u8, method_path, Methods.find_missing_blobs)) {
                const req = try proto.FindMissingBlobsRequest.decode(alloc, request_frames[0]);
                defer req.freeDecoded(alloc);
                const resp = proto.FindMissingBlobsResponse{ .missing_blob_digests = req.blob_digests };
                const resp_bytes = try resp.encode(alloc);
                const msgs = try alloc.alloc([]const u8, 1);
                msgs[0] = resp_bytes;
                return .{
                    .allocator = alloc,
                    .http_status = 200,
                    .grpc_status = 0,
                    .grpc_message = try alloc.dupe(u8, ""),
                    .messages = msgs,
                    .raw_body = resp_bytes,
                };
            }
            if (std.mem.eql(u8, method_path, Methods.batch_update_blobs)) {
                self.saw_batch += 1;
                const resp = proto.BatchUpdateBlobsResponse{};
                const resp_bytes = try resp.encode(alloc);
                const msgs = try alloc.alloc([]const u8, 1);
                msgs[0] = resp_bytes;
                return .{
                    .allocator = alloc,
                    .http_status = 200,
                    .grpc_status = 0,
                    .grpc_message = try alloc.dupe(u8, ""),
                    .messages = msgs,
                    .raw_body = resp_bytes,
                };
            }
            if (std.mem.eql(u8, method_path, Methods.bytestream_write)) {
                self.saw_stream_frames += request_frames.len;
                var total: i64 = 0;
                for (request_frames) |f| {
                    const wr = try proto.WriteRequest.decode(f);
                    total += @intCast(wr.data.len);
                }
                const wresp = proto.WriteResponse{ .committed_size = total };
                const resp_bytes = try wresp.encode(alloc);
                const msgs = try alloc.alloc([]const u8, 1);
                msgs[0] = resp_bytes;
                return .{
                    .allocator = alloc,
                    .http_status = 200,
                    .grpc_status = 0,
                    .grpc_message = try alloc.dupe(u8, ""),
                    .messages = msgs,
                    .raw_body = resp_bytes,
                };
            }
            if (std.mem.eql(u8, method_path, Methods.execute)) {
                self.saw_execute += 1;
                const out_d = CasDigest.fromBytes("remote-out");
                var out_hex: [64]u8 = undefined;
                const er = proto.ExecuteResponse{
                    .result = .{
                        .exit_code = 0,
                        .output_files = &.{.{
                            .path = "out.txt",
                            .digest = proto.Digest.fromCas(out_d, &out_hex),
                        }},
                    },
                };
                const er_bytes = try er.encode(alloc);
                defer alloc.free(er_bytes);
                const op = proto.Operation{
                    .name = "op/1",
                    .done = true,
                    .response = .{
                        .type_url = "type.googleapis.com/build.bazel.remote.execution.v2.ExecuteResponse",
                        .value = er_bytes,
                    },
                };
                const op_bytes = try op.encode(alloc);
                const msgs = try alloc.alloc([]const u8, 1);
                msgs[0] = op_bytes;
                return .{
                    .allocator = alloc,
                    .http_status = 200,
                    .grpc_status = 0,
                    .grpc_message = try alloc.dupe(u8, ""),
                    .messages = msgs,
                    .raw_body = op_bytes,
                };
            }
            return error.RemoteRpcFailed;
        }
    };

    var mock = MockTransport{};
    var remote = try RemoteExecutor.init(gpa, mock.transport(), &cas, .{
        .instance_name = "test-inst",
        .batch_blob_threshold = 200,
        .bytestream_chunk_size = 128,
    });
    defer remote.deinit();

    const act = ir.Action{
        .argv = &.{ "/bin/sh", "-c", "true" },
        .env = &.{},
        .input_depset = 0,
        .outputs = &.{"out.txt"},
        .platform_properties = &.{.{ .key = "OSFamily", .value = "Linux" }},
    };

    var res = try remote.execute(io, gpa, .{
        .action = act,
        .action_digest = CasDigest.fromBytes("local-key"),
        .input_root_digest = root_d,
    });
    defer res.deinit();

    try std.testing.expectEqual(@as(i32, 0), res.exit_code);
    try std.testing.expect(mock.saw_batch >= 1);
    try std.testing.expectEqual(@as(usize, 3), mock.saw_stream_frames);
    try std.testing.expectEqual(@as(usize, 1), mock.saw_execute);
    try std.testing.expectEqual(@as(usize, 0), remote.client.stats.blobs_downloaded.load(.monotonic));
    try std.testing.expect(!cas.contains(io, res.output_files[0].digest));
}

const StreamServer = struct {
    blobs: []const []const u8 = &.{},
    cached: ?proto.ActionResult = null,
    executed: proto.ActionResult = .{},
    progress: []const proto.ExecuteOperationMetadata = &.{},
    batch_reads: usize = 0,
    action_lookups: usize = 0,
    execute_rpc_status: ?proto.Status = null,
    execute_op_error: ?proto.Status = null,
    execute_oversize: bool = false,

    fn transport(self: *StreamServer) Transport {
        return .{ .ptr = self, .vtable = &.{ .call = call } };
    }

    fn ok(alloc: Allocator, payload: []u8) !grpc.RpcResponse {
        errdefer alloc.free(payload);
        const msgs = try alloc.alloc([]const u8, 1);
        msgs[0] = payload;
        return .{ .allocator = alloc, .http_status = 200, .grpc_status = 0, .grpc_message = try alloc.dupe(u8, ""), .messages = msgs, .raw_body = payload };
    }

    fn call(ptr: *anyopaque, alloc: Allocator, method: []const u8, frames: []const []const u8) anyerror!grpc.RpcResponse {
        const self: *StreamServer = @ptrCast(@alignCast(ptr));
        if (std.mem.eql(u8, method, Methods.get_action_result)) {
            self.action_lookups += 1;
            const ar = self.cached orelse return .{
                .allocator = alloc,
                .http_status = 200,
                .grpc_status = @backingInt(grpc.StatusCode.not_found),
                .grpc_message = try alloc.dupe(u8, ""),
                .messages = try alloc.alloc([]const u8, 0),
                .raw_body = try alloc.dupe(u8, ""),
            };
            return ok(alloc, try ar.encode(alloc));
        }
        if (std.mem.eql(u8, method, Methods.find_missing_blobs)) {
            const req = try proto.FindMissingBlobsRequest.decode(alloc, frames[0]);
            defer req.freeDecoded(alloc);
            return ok(alloc, try (proto.FindMissingBlobsResponse{ .missing_blob_digests = req.blob_digests }).encode(alloc));
        }
        if (std.mem.eql(u8, method, Methods.batch_update_blobs)) return ok(alloc, try (proto.BatchUpdateBlobsResponse{}).encode(alloc));
        if (std.mem.eql(u8, method, Methods.batch_read_blobs)) {
            self.batch_reads += 1;
            const req = try proto.BatchReadBlobsRequest.decode(alloc, frames[0]);
            defer req.freeDecoded(alloc);
            const resps = try alloc.alloc(proto.BatchReadBlobsResponse.Response, req.digests.len);
            defer alloc.free(resps);
            for (req.digests, resps) |pd, *r| {
                const d = try pd.toCas();
                r.* = .{ .digest = pd, .status = .{ .code = @backingInt(grpc.StatusCode.not_found) } };
                for (self.blobs) |b| {
                    if (CasDigest.fromBytes(b).eql(d)) r.* = .{ .digest = pd, .data = b };
                }
            }
            return ok(alloc, try (proto.BatchReadBlobsResponse{ .responses = resps }).encode(alloc));
        }
        if (std.mem.eql(u8, method, Methods.execute)) {
            if (self.execute_oversize) {
                grpc.Oversize.record(64 << 20, "grpc://executor.test");
                return error.ResponseTooLarge;
            }
            if (self.execute_rpc_status) |st| return .{
                .allocator = alloc,
                .http_status = 200,
                .grpc_status = st.code,
                .grpc_message = try alloc.dupe(u8, st.message),
                .messages = try alloc.alloc([]const u8, 0),
                .raw_body = try alloc.dupe(u8, ""),
            };
            const exec_req = try proto.ExecuteRequest.decode(frames[0]);
            const from_cache = self.cached != null and !exec_req.skip_cache_lookup;
            const response: proto.ExecuteResponse = if (from_cache)
                .{ .result = self.cached, .cached_result = true }
            else
                .{ .result = self.executed };
            const er_bytes = try response.encode(alloc);
            defer alloc.free(er_bytes);
            const op: proto.Operation = if (self.execute_op_error) |st| .{
                .name = "op/1",
                .done = true,
                .err = st,
            } else .{
                .name = "op/1",
                .done = true,
                .response = .{ .type_url = "type.googleapis.com/build.bazel.remote.execution.v2.ExecuteResponse", .value = er_bytes },
            };
            var body: std.ArrayList(u8) = .empty;
            defer body.deinit(alloc);
            var ends: [16]usize = undefined;
            for (self.progress, 0..) |meta, i| {
                const meta_bytes = try meta.encode(alloc);
                defer alloc.free(meta_bytes);
                const progress_op: proto.Operation = .{ .name = "op/1", .metadata = .{ .type_url = proto.ExecuteOperationMetadata.type_url, .value = meta_bytes } };
                const op_bytes = try progress_op.encode(alloc);
                defer alloc.free(op_bytes);
                try body.appendSlice(alloc, op_bytes);
                ends[i] = body.items.len;
            }
            const done_bytes = try op.encode(alloc);
            defer alloc.free(done_bytes);
            try body.appendSlice(alloc, done_bytes);
            ends[self.progress.len] = body.items.len;
            const raw = try body.toOwnedSlice(alloc);
            errdefer alloc.free(raw);
            const msgs = try alloc.alloc([]const u8, self.progress.len + 1);
            var from: usize = 0;
            for (msgs, ends[0..msgs.len]) |*m, to| {
                m.* = raw[from..to];
                from = to;
            }
            return .{ .allocator = alloc, .http_status = 200, .grpc_status = 0, .grpc_message = try alloc.dupe(u8, ""), .messages = msgs, .raw_body = raw };
        }
        return error.RemoteRpcFailed;
    }
};

const StreamFixture = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    cas: LocalCas,
    input_root: CasDigest,

    const action: ir.Action = .{ .argv = &.{ "/bin/sh", "-c", "true" }, .env = &.{}, .input_depset = 0, .outputs = &.{"out.txt"}, .platform_properties = &.{} };

    fn init(self: *StreamFixture, io: Io, gpa: Allocator) !void {
        self.tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer self.tmp.cleanup();
        self.root = try self.tmp.dir.realPathFileAlloc(io, ".", gpa);
        errdefer gpa.free(self.root);
        self.cas = try LocalCas.init(io, gpa, self.root);
        errdefer self.cas.deinit(io);
        const src = try self.cas.putBytes(io, "input");
        var tree = try merkle.buildTree(gpa, &.{.{ .path = "in.txt", .digest = src }});
        defer tree.deinit();
        self.input_root = try tree.storeInto(io, &self.cas);
    }

    fn deinit(self: *StreamFixture, io: Io, gpa: Allocator) void {
        self.cas.deinit(io);
        gpa.free(self.root);
        self.tmp.cleanup();
    }

    fn request(self: *const StreamFixture) ExecuteRequest {
        return .{ .action = action, .action_digest = CasDigest.fromBytes("local-key"), .input_root_digest = self.input_root };
    }
};

test "RemoteExecutor puts a successful execution's stdout and stderr in LocalCas but not its outputs" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx: StreamFixture = undefined;
    try fx.init(io, gpa);
    defer fx.deinit(io, gpa);

    const stderr = "warning: deprecated flag\n";
    var out_hex: [64]u8 = undefined;
    var err_hex: [64]u8 = undefined;
    var server: StreamServer = .{
        .blobs = &.{ "remote-out", stderr },
        .executed = .{
            .output_files = &.{.{ .path = "out.txt", .digest = proto.Digest.fromCas(CasDigest.fromBytes("remote-out"), &out_hex) }},
            .stdout_raw = "ran the build\n",
            .stderr_digest = proto.Digest.fromCas(CasDigest.fromBytes(stderr), &err_hex),
        },
    };
    var remote = try RemoteExecutor.init(gpa, server.transport(), &fx.cas, .{});
    defer remote.deinit();

    var res = try remote.execute(io, gpa, fx.request());
    defer res.deinit();
    try std.testing.expect(res.stdout_digest.eql(CasDigest.fromBytes("ran the build\n")));
    try std.testing.expect(res.stderr_digest.eql(CasDigest.fromBytes(stderr)));
    const stdout = try fx.cas.getBytes(io, gpa, res.stdout_digest);
    defer gpa.free(stdout);
    try std.testing.expectEqualStrings("ran the build\n", stdout);
    try std.testing.expect(fx.cas.contains(io, res.stderr_digest));
    try std.testing.expect(!fx.cas.contains(io, res.output_files[0].digest));
    try std.testing.expectEqual(@as(usize, 1), server.batch_reads);
}

test "RemoteExecutor cache hit fetches its stdout into LocalCas, and an unfetchable stderr becomes empty" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx: StreamFixture = undefined;
    try fx.init(io, gpa);
    defer fx.deinit(io, gpa);

    const stdout = "cached output\n";
    var out_hex: [64]u8 = undefined;
    var out_std_hex: [64]u8 = undefined;
    var err_hex: [64]u8 = undefined;
    var server: StreamServer = .{
        .blobs = &.{stdout},
        .cached = .{
            .output_files = &.{.{ .path = "out.txt", .digest = proto.Digest.fromCas(CasDigest.fromBytes("remote-out"), &out_hex) }},
            .stdout_digest = proto.Digest.fromCas(CasDigest.fromBytes(stdout), &out_std_hex),
            .stderr_digest = proto.Digest.fromCas(CasDigest.fromBytes("evicted\n"), &err_hex),
        },
    };
    var remote = try RemoteExecutor.init(gpa, server.transport(), &fx.cas, .{});
    defer remote.deinit();

    var hit = (try remote.checkCache(io, gpa, fx.request())).?;
    defer hit.deinit();
    try std.testing.expect(hit.stdout_digest.eql(CasDigest.fromBytes(stdout)));
    try std.testing.expect(fx.cas.contains(io, hit.stdout_digest));
    try std.testing.expect(hit.stderr_digest.eql(CasDigest.empty));
    try std.testing.expect(!fx.cas.contains(io, hit.output_files[0].digest));

    var exec_hit = try remote.execute(io, gpa, fx.request());
    defer exec_hit.deinit();
    try std.testing.expect(exec_hit.stdout_digest.eql(CasDigest.fromBytes(stdout)));
    try std.testing.expect(exec_hit.stderr_digest.eql(CasDigest.empty));
}

test "RemoteExecutor treats a cached failed result or one without the declared outputs as a miss, and executes the action" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx: StreamFixture = undefined;
    try fx.init(io, gpa);
    defer fx.deinit(io, gpa);

    var out_hex: [64]u8 = undefined;
    var fresh_hex: [64]u8 = undefined;
    var other_hex: [64]u8 = undefined;
    const out = proto.Digest.fromCas(CasDigest.fromBytes("remote-out"), &out_hex);
    const fresh = CasDigest.fromBytes("fresh-out");
    const other = proto.Digest.fromCas(CasDigest.fromBytes("other"), &other_hex);
    const cases = [_]proto.ActionResult{
        .{ .exit_code = 1, .output_files = &.{.{ .path = "out.txt", .digest = out }} },
        .{ .output_files = &.{} },
        .{ .output_files = &.{.{ .path = "other.txt", .digest = other }} },
        .{ .output_files = &.{ .{ .path = "out.txt", .digest = out }, .{ .path = "other.txt", .digest = other } } },
    };
    for (cases) |cached| {
        var server: StreamServer = .{
            .cached = cached,
            .executed = .{ .output_files = &.{.{ .path = "out.txt", .digest = proto.Digest.fromCas(fresh, &fresh_hex) }} },
        };
        var remote = try RemoteExecutor.init(gpa, server.transport(), &fx.cas, .{});
        defer remote.deinit();
        try std.testing.expectEqual(null, try remote.checkCache(io, gpa, fx.request()));
        try std.testing.expectEqual(1, server.action_lookups);

        var res = try remote.execute(io, gpa, fx.request());
        defer res.deinit();
        try std.testing.expectEqual(1, res.output_files.len);
        try std.testing.expect(res.output_files[0].digest.eql(fresh));
        try std.testing.expectEqual(0, remote.stats.remote_cache_hits.load(.monotonic));
    }
}

const StageRecorder = struct {
    stages: [8]events.Stage = undefined,
    workers: [8][16]u8 = undefined,
    worker_lens: [8]usize = undefined,
    len: usize = 0,

    fn reporter(self: *StageRecorder) events.StageReporter {
        return .{ .listener = .{ .ptr = self, .onActionFn = onAction }, .slot = 1 };
    }

    fn onAction(ptr: *anyopaque, event: events.ActionEvent) void {
        const self: *StageRecorder = @ptrCast(@alignCast(ptr));
        const st = event.stage;
        std.debug.assert(st.slot == 1);
        self.stages[self.len] = st.stage;
        const n = @min(st.worker.len, 16);
        @memcpy(self.workers[self.len][0..n], st.worker[0..n]);
        self.worker_lens[self.len] = n;
        self.len += 1;
    }

    fn worker(self: *const StageRecorder, i: usize) []const u8 {
        return self.workers[i][0..self.worker_lens[i]];
    }
};

test "RemoteExecutor reports its own stages and the ones the server streams, with the worker, and looks a miss up once" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx: StreamFixture = undefined;
    try fx.init(io, gpa);
    defer fx.deinit(io, gpa);

    var server: StreamServer = .{ .progress = &.{
        .{ .stage = .cache_check },
        .{ .stage = .queued },
        .{ .stage = .executing, .worker = "worker-7" },
        .{ .stage = @fromBackingInt(@intCast(9)) },
        .{ .stage = .completed, .worker = "worker-7" },
    } };
    var remote = try RemoteExecutor.init(gpa, server.transport(), &fx.cas, .{});
    defer remote.deinit();

    var recorder: StageRecorder = .{};
    var req = fx.request();
    req.stages = recorder.reporter();
    try std.testing.expectEqual(null, try remote.checkCache(io, gpa, req));
    var res = try remote.execute(io, gpa, req);
    defer res.deinit();

    try std.testing.expectEqualSlices(
        events.Stage,
        &.{ .cache_check, .uploading, .cache_check, .queued, .executing },
        recorder.stages[0..recorder.len],
    );
    try std.testing.expectEqualStrings("", recorder.worker(3));
    try std.testing.expectEqualStrings("worker-7", recorder.worker(4));
    try std.testing.expectEqual(@as(usize, 1), server.action_lookups);
}

test "RemoteExecutor without a stage reporter executes as before" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx: StreamFixture = undefined;
    try fx.init(io, gpa);
    defer fx.deinit(io, gpa);

    var server: StreamServer = .{ .progress = &.{.{ .stage = .executing, .worker = "w" }}, .executed = .{ .exit_code = 0 } };
    var remote = try RemoteExecutor.init(gpa, server.transport(), &fx.cas, .{});
    defer remote.deinit();
    var res = try remote.execute(io, gpa, fx.request());
    defer res.deinit();
    try std.testing.expectEqual(@as(i32, 0), res.exit_code);
}

test "a failed Execute maps its gRPC status to an error and keeps the status and message" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx: StreamFixture = undefined;
    try fx.init(io, gpa);
    defer fx.deinit(io, gpa);

    const Case = struct { server: StreamServer, err: anyerror, diag: []const u8 };
    const cases = [_]Case{
        .{ .server = .{ .execute_rpc_status = .{ .code = @backingInt(grpc.StatusCode.resource_exhausted), .message = "quota" } }, .err = error.RemoteRateLimited, .diag = "RemoteRateLimited: Execute returned gRPC status 8 (resource_exhausted): quota" },
        .{ .server = .{ .execute_rpc_status = .{ .code = @backingInt(grpc.StatusCode.unauthenticated) } }, .err = error.RemoteUnauthenticated, .diag = "RemoteUnauthenticated: Execute returned gRPC status 16 (unauthenticated)" },
        .{ .server = .{ .execute_op_error = .{ .code = @backingInt(grpc.StatusCode.internal), .message = "worker lost\x1b]52;c;x\x07" } }, .err = error.RemoteExecutionFailed, .diag = "RemoteExecutionFailed: Execute returned gRPC status 13 (internal): worker lost?]52;c;x?" },
        .{ .server = .{ .execute_oversize = true }, .err = error.ResponseTooLarge, .diag = "ResponseTooLarge: a response from grpc://executor.test passed the 67108864-byte limit" },
    };
    for (cases) |c| {
        var server = c.server;
        var remote = try RemoteExecutor.init(gpa, server.transport(), &fx.cas, .{});
        defer remote.deinit();
        var diag = diagnostic.Diagnostic.init(gpa);
        defer diag.deinit();
        var req = fx.request();
        req.diag = &diag;
        try std.testing.expectError(c.err, remote.execute(io, gpa, req));
        try std.testing.expectEqualStrings(c.diag, diag.get().?);
    }
}

const EvictingServer = struct {
    mutex: Io.Mutex = .init,
    blobs: std.AutoHashMapUnmanaged([32]u8, void) = .empty,
    uploads: std.AutoHashMapUnmanaged([32]u8, usize) = .empty,
    find_calls: usize = 0,
    find_digests: usize = 0,
    executes: usize = 0,
    evictions: usize = 0,
    victim: ?CasDigest = null,
    spurious_not_found: usize = 0,
    precondition_status: bool = false,
    hold: ?CasDigest = null,
    tracker: ?*UploadTracker = null,

    fn deinit(self: *EvictingServer) void {
        self.blobs.deinit(std.testing.allocator);
        self.uploads.deinit(std.testing.allocator);
    }

    fn transport(self: *EvictingServer) Transport {
        return .{ .ptr = self, .vtable = &.{ .call = call } };
    }

    fn uploadCount(self: *EvictingServer, d: CasDigest) usize {
        return self.uploads.get(d.hash) orelse 0;
    }

    fn store(self: *EvictingServer, d: CasDigest) !void {
        const io = std.testing.io;
        if (self.hold) |h| if (h.eql(d)) {
            const tracker = self.tracker.?;
            while (tracker.waiting(io) == 0) try std.Thread.yield();
        };
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        try self.blobs.put(std.testing.allocator, d.hash, {});
        const gop = try self.uploads.getOrPut(std.testing.allocator, d.hash);
        gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.* + 1 else 1;
    }

    fn call(ptr: *anyopaque, alloc: Allocator, method: []const u8, frames: []const []const u8) anyerror!grpc.RpcResponse {
        const self: *EvictingServer = @ptrCast(@alignCast(ptr));
        const io = std.testing.io;
        if (std.mem.eql(u8, method, Methods.find_missing_blobs)) {
            const req = try proto.FindMissingBlobsRequest.decode(alloc, frames[0]);
            defer req.freeDecoded(alloc);
            var missing: std.ArrayList(proto.Digest) = .empty;
            defer missing.deinit(alloc);
            self.mutex.lockUncancelable(io);
            self.find_calls += 1;
            self.find_digests += req.blob_digests.len;
            for (req.blob_digests) |pd| {
                if (!self.blobs.contains((try pd.toCas()).hash)) try missing.append(alloc, pd);
            }
            self.mutex.unlock(io);
            return StreamServer.ok(alloc, try (proto.FindMissingBlobsResponse{ .missing_blob_digests = missing.items }).encode(alloc));
        }
        if (std.mem.eql(u8, method, Methods.batch_update_blobs)) {
            const req = try proto.BatchUpdateBlobsRequest.decode(alloc, frames[0]);
            defer req.freeDecoded(alloc);
            for (req.requests) |r| try self.store(try r.digest.?.toCas());
            return StreamServer.ok(alloc, try (proto.BatchUpdateBlobsResponse{}).encode(alloc));
        }
        if (std.mem.eql(u8, method, Methods.execute)) {
            self.mutex.lockUncancelable(io);
            self.executes += 1;
            var not_found = false;
            if (self.evictions > 0) {
                self.evictions -= 1;
                _ = self.blobs.remove(self.victim.?.hash);
                not_found = true;
            } else if (self.spurious_not_found > 0) {
                self.spurious_not_found -= 1;
                not_found = true;
            }
            self.mutex.unlock(io);
            if (not_found and self.precondition_status) return .{
                .allocator = alloc,
                .http_status = 200,
                .grpc_status = @backingInt(grpc.StatusCode.failed_precondition),
                .grpc_message = try alloc.dupe(u8, "Action is missing from CAS; client should re-upload it and retry"),
                .messages = try alloc.alloc([]const u8, 0),
                .raw_body = try alloc.dupe(u8, ""),
            };
            const er_bytes = try (proto.ExecuteResponse{ .result = .{} }).encode(alloc);
            defer alloc.free(er_bytes);
            const op: proto.Operation = if (not_found)
                .{ .name = "op/1", .done = true, .err = .{ .code = @backingInt(grpc.StatusCode.not_found), .message = "blob missing in download_to_directory" } }
            else
                .{ .name = "op/1", .done = true, .response = .{ .type_url = "type.googleapis.com/build.bazel.remote.execution.v2.ExecuteResponse", .value = er_bytes } };
            return StreamServer.ok(alloc, try op.encode(alloc));
        }
        return error.UnexpectedMethod;
    }
};

test "an action whose input the server evicted before Execute uploads it again and runs" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx: StreamFixture = undefined;
    try fx.init(io, gpa);
    defer fx.deinit(io, gpa);
    const input = CasDigest.fromBytes("input");

    for ([_]bool{ false, true }) |precondition_status| {
        var server: EvictingServer = .{ .evictions = 1, .victim = input, .precondition_status = precondition_status };
        defer server.deinit();
        var remote = try RemoteExecutor.init(gpa, server.transport(), &fx.cas, .{});
        defer remote.deinit();
        var diag = diagnostic.Diagnostic.init(gpa);
        defer diag.deinit();
        var req = fx.request();
        req.diag = &diag;

        var res = try remote.execute(io, gpa, req);
        defer res.deinit();
        try std.testing.expectEqual(2, server.executes);
        try std.testing.expectEqual(2, server.uploadCount(input));
        try std.testing.expectEqual(null, diag.get());
    }
}

test "a NOT_FOUND from Execute with nothing missing is not retried" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx: StreamFixture = undefined;
    try fx.init(io, gpa);
    defer fx.deinit(io, gpa);

    var server: EvictingServer = .{ .spurious_not_found = 1 };
    defer server.deinit();
    var remote = try RemoteExecutor.init(gpa, server.transport(), &fx.cas, .{});
    defer remote.deinit();
    var diag = diagnostic.Diagnostic.init(gpa);
    defer diag.deinit();
    var req = fx.request();
    req.diag = &diag;

    try std.testing.expectError(error.RemoteInputsMissing, remote.execute(io, gpa, req));
    try std.testing.expectEqual(1, server.executes);
    try std.testing.expectEqualStrings("RemoteInputsMissing: Execute returned gRPC status 5 (not_found): blob missing in download_to_directory", diag.get().?);
}

test "an input the server keeps evicting is uploaded again a bounded number of times" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx: StreamFixture = undefined;
    try fx.init(io, gpa);
    defer fx.deinit(io, gpa);
    const input = CasDigest.fromBytes("input");

    var server: EvictingServer = .{ .evictions = 100, .victim = input };
    defer server.deinit();
    var remote = try RemoteExecutor.init(gpa, server.transport(), &fx.cas, .{});
    defer remote.deinit();

    try std.testing.expectError(error.RemoteInputsMissing, remote.execute(io, gpa, fx.request()));
    try std.testing.expectEqual(1 + max_missing_input_reuploads, server.executes);
    try std.testing.expectEqual(1 + max_missing_input_reuploads, server.uploadCount(input));
}

test "a second action does not ask about or upload blobs the run already put in the remote CAS" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx: StreamFixture = undefined;
    try fx.init(io, gpa);
    defer fx.deinit(io, gpa);
    const input = CasDigest.fromBytes("input");

    var server: EvictingServer = .{};
    defer server.deinit();
    var remote = try RemoteExecutor.init(gpa, server.transport(), &fx.cas, .{});
    defer remote.deinit();

    var first = try remote.execute(io, gpa, fx.request());
    defer first.deinit();
    const asked = server.find_digests;

    var other = fx.request();
    other.action.argv = &.{ "/bin/sh", "-c", "echo other" };
    var second = try remote.execute(io, gpa, other);
    defer second.deinit();
    try std.testing.expectEqual(asked + 2, server.find_digests);
    try std.testing.expectEqual(1, server.uploadCount(input));
}

test "concurrent actions upload a shared blob once; the second waits for the first" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx: StreamFixture = undefined;
    try fx.init(io, gpa);
    defer fx.deinit(io, gpa);
    const input = CasDigest.fromBytes("input");

    var server: EvictingServer = .{ .hold = input };
    defer server.deinit();
    var remote = try RemoteExecutor.init(gpa, server.transport(), &fx.cas, .{});
    defer remote.deinit();
    server.tracker = &remote.uploads;

    const Run = struct {
        fn run(r: *RemoteExecutor, req: ExecuteRequest, out: *?anyerror) void {
            var res = r.execute(std.testing.io, std.testing.allocator, req) catch |err| {
                out.* = err;
                return;
            };
            res.deinit();
        }
    };
    var other = fx.request();
    other.action.argv = &.{ "/bin/sh", "-c", "echo other" };
    var errs: [2]?anyerror = .{ null, null };
    const t1 = try std.Thread.spawn(.{}, Run.run, .{ &remote, fx.request(), &errs[0] });
    const t2 = try std.Thread.spawn(.{}, Run.run, .{ &remote, other, &errs[1] });
    t1.join();
    t2.join();
    try std.testing.expectEqual(null, errs[0]);
    try std.testing.expectEqual(null, errs[1]);
    try std.testing.expectEqual(1, server.uploadCount(input));
    try std.testing.expectEqual(2, server.executes);
}

const StagesSeen = struct {
    queued: std.atomic.Value(bool) = .init(false),
    executing: std.atomic.Value(bool) = .init(false),

    fn reporter(self: *StagesSeen) events.StageReporter {
        return .{ .listener = .{ .ptr = self, .onActionFn = onAction }, .slot = 0 };
    }

    fn onAction(ptr: *anyopaque, event: events.ActionEvent) void {
        const self: *StagesSeen = @ptrCast(@alignCast(ptr));
        switch (event.stage.stage) {
            .queued => self.queued.store(true, .monotonic),
            .executing => self.executing.store(true, .monotonic),
            else => {},
        }
    }
};

test "live REAPI cluster (gated): an action for the worker's platform runs; one asking for an ISA no worker has does not" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const endpoint = std.testing.environ.getPosix("SINDRI_REMOTE_EXECUTOR") orelse return error.SkipZigTest;
    if (endpoint.len == 0) return error.SkipZigTest;
    const instance_name = std.testing.environ.getPosix("SINDRI_REMOTE_INSTANCE_NAME") orelse "main";
    const worker_isa = std.testing.environ.getPosix("SINDRI_REMOTE_ISA") orelse "x86-64";

    var fx: StreamFixture = undefined;
    try fx.init(io, gpa);
    defer fx.deinit(io, gpa);
    var script_buf: [96]u8 = undefined;
    const script = try std.fmt.bufPrint(&script_buf, "echo {d} > out.txt", .{Io.Timestamp.now(io, .real).nanoseconds});
    var req = fx.request();
    req.action.argv = &.{ "/bin/sh", "-c", script };
    req.action.env = &.{.{ .key = "PATH", .value = "/usr/bin:/bin" }};

    {
        var client = try grpc.GrpcClient.initWithOptions(gpa, endpoint, .{ .timeout_ms = 300_000 });
        defer client.deinit();
        var remote = try RemoteExecutor.init(gpa, client.transport(), &fx.cas, .{ .instance_name = instance_name });
        defer remote.deinit();
        try remote.setPlatformProperties(&.{ .{ .name = "OSFamily", .value = "linux" }, .{ .name = "ISA", .value = worker_isa }, .{ .name = "sindri-worker-contract", .value = "1" } });
        var res = try remote.execute(io, gpa, req);
        defer res.deinit();
        try std.testing.expectEqual(@as(i32, 0), res.exit_code);
    }

    var client = try grpc.GrpcClient.initWithOptions(gpa, endpoint, .{ .timeout_ms = 15_000 });
    defer client.deinit();
    var remote = try RemoteExecutor.init(gpa, client.transport(), &fx.cas, .{ .instance_name = instance_name });
    defer remote.deinit();
    try remote.setPlatformProperties(&.{ .{ .name = "OSFamily", .value = "linux" }, .{ .name = "ISA", .value = "unoffered-isa" } });
    var seen: StagesSeen = .{};
    req.stages = seen.reporter();
    if (remote.execute(io, gpa, req)) |res| {
        var r = res;
        r.deinit();
        return error.TestUnexpectedResult;
    } else |_| {}
    try std.testing.expect(seen.queued.load(.monotonic));
    try std.testing.expect(!seen.executing.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 0), remote.stats.remote_executions.load(.monotonic));
}

fn sharedSubtreeRoot(io: Io, gpa: Allocator, cas: *LocalCas, top: []const u8) !CasDigest {
    const x = CasDigest.fromBytes("x");
    const y = CasDigest.fromBytes("y");
    const z = CasDigest.fromBytes("z");
    var tree = try merkle.buildTree(gpa, &.{
        .{ .path = "a/x.txt", .digest = x },
        .{ .path = "a/y.sh", .digest = y, .is_executable = true },
        .{ .path = "a/deep/z", .digest = z },
        .{ .path = "b/x.txt", .digest = x },
        .{ .path = "b/y.sh", .digest = y, .is_executable = true },
        .{ .path = "b/deep/z", .digest = z },
        .{ .path = "c/d/e/f.txt", .digest = x },
        .{ .path = "c/deep/z", .digest = z },
        .{ .path = "top.txt", .digest = CasDigest.fromBytes(top) },
        .{ .path = "_toolchains/zig/bin/zig", .digest = z, .is_executable = true },
        .{ .path = "_toolchains/zig/lib/std.zig", .digest = x },
    });
    defer tree.deinit();
    return tree.storeInto(io, cas);
}

fn preparedFingerprint(prepared: *const PreparedReapiAction) [64]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(&prepared.action_digest.hash);
    h.update(&prepared.reapi_input_root_digest.hash);
    for (prepared.mem_blobs.items) |b| {
        h.update(&b.digest.hash);
        h.update(b.bytes);
    }
    for (prepared.input_file_digests.items) |d| h.update(&d.hash);
    var out: [32]u8 = undefined;
    h.final(&out);
    return std.fmt.bytesToHex(out, .lower);
}

const memo_test_action: ir.Action = .{ .argv = &.{ "/bin/sh", "-c", "true" }, .env = &.{}, .input_depset = 0, .outputs = &.{"out.txt"}, .platform_properties = &.{} };

fn expectPreparedFingerprint(executor: *RemoteExecutor, root: CasDigest, expected_root: []const u8, expected: []const u8) !void {
    var prepared = try executor.prepareReapiAction(std.testing.io, std.testing.allocator, memo_test_action, root, 60);
    defer prepared.deinit();
    try std.testing.expectEqualStrings(expected_root, &prepared.reapi_input_root_digest.toHex());
    try std.testing.expectEqualStrings(expected, &preparedFingerprint(&prepared));
}

test "the REAPI digests and blobs are the same with the directory memo off, cold, warm or full" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    const root_d = try sharedSubtreeRoot(io, gpa, &cas, "y");

    const golden_root = "a4531d50678ed3e98cab8ab290e7c7bf4cdad99f4f3b63778e09c4e726617d32";
    const golden = "83f9e600d3897069eda077ae7db9aee6a9f4f654f2c63413b242e9d9dfefac8e";

    var server: EvictingServer = .{};
    defer server.deinit();

    var off = try RemoteExecutor.init(gpa, server.transport(), &cas, .{ .directory_memo_bytes = 0 });
    defer off.deinit();
    try expectPreparedFingerprint(&off, root_d, golden_root, golden);
    try std.testing.expectEqual(0, off.directories.entries.count());

    var on = try RemoteExecutor.init(gpa, server.transport(), &cas, .{});
    defer on.deinit();
    try expectPreparedFingerprint(&on, root_d, golden_root, golden);
    const converted = on.directories.entries.count();
    try expectPreparedFingerprint(&on, root_d, golden_root, golden);
    try std.testing.expectEqual(converted, on.directories.entries.count());

    var full = try RemoteExecutor.init(gpa, server.transport(), &cas, .{ .directory_memo_bytes = 400 });
    defer full.deinit();
    try expectPreparedFingerprint(&full, root_d, golden_root, golden);
    try std.testing.expect(full.directories.entries.count() > 0);
    try std.testing.expect(full.directories.entries.count() < converted);
    try std.testing.expect(full.directories.used_bytes <= 400);
    try expectPreparedFingerprint(&full, root_d, golden_root, golden);
}

test "actions whose input roots share subtrees convert each directory once" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    const first = try sharedSubtreeRoot(io, gpa, &cas, "first");
    const second = try sharedSubtreeRoot(io, gpa, &cas, "second");

    var off: RemoteExecutor = .{ .allocator = gpa, .client = undefined, .cas = &cas, .skip_cache_lookup = false, .uploads = undefined };
    var unmemoized = try off.prepareReapiAction(io, gpa, memo_test_action, second, 60);
    const want = preparedFingerprint(&unmemoized);
    unmemoized.deinit();

    var executor: RemoteExecutor = .{ .allocator = gpa, .client = undefined, .cas = &cas, .skip_cache_lookup = false, .uploads = undefined, .directories = .init(gpa, default_directory_memo_bytes) };
    defer executor.directories.deinit();
    var a = try executor.prepareReapiAction(io, gpa, memo_test_action, first, 60);
    defer a.deinit();
    const after_first = executor.directories.entries.count();

    const second_root_hex = second.toHex();
    var it = cas.blobs_dir.iterate();
    var stale: std.ArrayList([]u8) = .empty;
    defer {
        for (stale.items) |name| gpa.free(name);
        stale.deinit(gpa);
    }
    while (try it.next(io)) |entry| {
        if (!std.mem.eql(u8, entry.name, &second_root_hex)) try stale.append(gpa, try gpa.dupe(u8, entry.name));
    }
    try std.testing.expect(stale.items.len > 0);
    for (stale.items) |name| try cas.blobs_dir.deleteFile(io, name);

    var b = try executor.prepareReapiAction(io, gpa, memo_test_action, second, 60);
    defer b.deinit();
    try std.testing.expectEqualStrings(&want, &preparedFingerprint(&b));
    try std.testing.expectEqual(after_first + 1, executor.directories.entries.count());
    try std.testing.expect(!a.reapi_input_root_digest.eql(b.reapi_input_root_digest));
}

fn prepareTwiceWithMemoAndFree(allocator: Allocator, cas: *LocalCas, action: ir.Action, root: CasDigest, memo_bytes: usize) !void {
    var executor: RemoteExecutor = .{ .allocator = allocator, .client = undefined, .cas = cas, .skip_cache_lookup = false, .uploads = undefined, .directories = .init(allocator, memo_bytes) };
    defer executor.directories.deinit();
    var cold = try executor.prepareReapiAction(std.testing.io, allocator, action, root, 60);
    defer cold.deinit();
    var warm = try executor.prepareReapiAction(std.testing.io, allocator, action, root, 60);
    defer warm.deinit();
}

test "prepareReapiAction with the directory memo frees owned and borrowed blobs once when an allocation fails" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    const root_d = try sharedSubtreeRoot(io, gpa, &cas, "y");
    try std.testing.checkAllAllocationFailures(gpa, prepareTwiceWithMemoAndFree, .{ &cas, memo_test_action, root_d, default_directory_memo_bytes });
    try std.testing.checkAllAllocationFailures(gpa, prepareTwiceWithMemoAndFree, .{ &cas, memo_test_action, root_d, 400 });
}

test "concurrent actions sharing the directory memo prepare the same blobs as without it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);

    const tops = [_][]const u8{ "one", "two", "three", "four", "five", "six", "seven", "eight" };
    var roots: [tops.len]CasDigest = undefined;
    var want: [tops.len][64]u8 = undefined;
    var off: RemoteExecutor = .{ .allocator = gpa, .client = undefined, .cas = &cas, .skip_cache_lookup = false, .uploads = undefined };
    for (tops, &roots, &want) |top, *r, *w| {
        r.* = try sharedSubtreeRoot(io, gpa, &cas, top);
        var p = try off.prepareReapiAction(io, gpa, memo_test_action, r.*, 60);
        defer p.deinit();
        w.* = preparedFingerprint(&p);
    }

    var shared: RemoteExecutor = .{ .allocator = gpa, .client = undefined, .cas = &cas, .skip_cache_lookup = false, .uploads = undefined, .directories = .init(gpa, default_directory_memo_bytes) };
    defer shared.directories.deinit();
    const Run = struct {
        fn run(e: *RemoteExecutor, r: CasDigest, out: *[64]u8, err: *?anyerror) void {
            var p = e.prepareReapiAction(std.testing.io, std.testing.allocator, memo_test_action, r, 60) catch |e2| {
                err.* = e2;
                return;
            };
            defer p.deinit();
            out.* = preparedFingerprint(&p);
        }
    };
    var got: [tops.len][64]u8 = undefined;
    var errs: [tops.len]?anyerror = @splat(null);
    var threads: [tops.len]std.Thread = undefined;
    for (&threads, roots, &got, &errs) |*t, r, *g, *e| t.* = try std.Thread.spawn(.{}, Run.run, .{ &shared, r, g, e });
    for (threads) |t| t.join();
    for (errs, want, got) |e, w, g| {
        try std.testing.expectEqual(null, e);
        try std.testing.expectEqualStrings(&w, &g);
    }
}

test "downloadBlobToFile refuses an output path that is absolute or leaves the output directory" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    const d = try cas.putBytes(io, "payload");

    try tmp.dir.createDirPath(io, "out/inner");
    var out = try tmp.dir.openDir(io, "out/inner", .{});
    defer out.close(io);
    var executor: RemoteExecutor = .{ .allocator = gpa, .client = undefined, .cas = &cas, .skip_cache_lookup = false, .uploads = undefined };

    const escape = try std.fmt.allocPrint(gpa, "{s}/abs.txt", .{root});
    defer gpa.free(escape);
    for ([_][]const u8{ "../escape.txt", "a/../../escape.txt", escape }) |p| {
        try std.testing.expectError(error.InvalidOutputPath, executor.downloadBlobToFile(io, gpa, d, out, p, false, null));
    }
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "out/escape.txt", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "abs.txt", .{}));

    try executor.downloadBlobToFile(io, gpa, d, out, "pkg/ok.txt", false, null);
    const body = try out.readFileAlloc(io, "pkg/ok.txt", gpa, .unlimited);
    defer gpa.free(body);
    try std.testing.expectEqualStrings("payload", body);
}
