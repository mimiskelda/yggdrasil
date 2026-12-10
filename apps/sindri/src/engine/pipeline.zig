const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const label_mod = @import("../loader/label.zig");
const workspace_mod = @import("../loader/workspace.zig");
const select_mod = @import("../loader/select.zig");
const build_file = @import("../loader/build_file.zig");
const path_mod = @import("../loader/path.zig");
const glob_match = @import("../loader/glob_match.zig");
const graph_mod = @import("graph.zig");
const ir = @import("../ir/ir.zig");
const executor_mod = @import("executor.zig");
const scheduler_mod = @import("scheduler.zig");
const keep_going_mod = @import("keep_going.zig");
const test_report = @import("test_report.zig");
const failure_report = @import("failure_report.zig");
const digest_mod = @import("../cas/digest.zig");
const local_cas = @import("../cas/local_cas.zig");
const CasDigest = digest_mod.Digest;
const source_cache = @import("../cas/source_cache.zig");
const out_stat_mod = @import("out_stat.zig");
const merkle = @import("../cas/merkle.zig");
const action_cache = @import("../cas/action_cache.zig");
const store_dir = @import("../cas/store_dir.zig");
const depset_mod = @import("../depset/depset.zig");
const rule_cache = @import("../rule_host/rule_cache.zig");
const zig_version_mod = @import("../rule_host/zig_version.zig");
const wasm_host = @import("../rule_host/wasm_host.zig");
const grpc_mod = @import("../remote/grpc.zig");
const remote_exec = @import("../remote/executor.zig");
const cache_client = @import("../remote/cache_client.zig");
const caching_exec = @import("../remote/caching_executor.zig");
const http_blobs = @import("../remote/http_blobs.zig");
const externals_mod = @import("externals.zig");
const toolchains_mod = @import("toolchains.zig");
const execution_platform = @import("execution_platform.zig");
const diagnostic = @import("../diagnostic/diagnostic.zig");
const rule_decl = @import("../loader/rule_decl.zig");
const rule_decls = @import("rule_decls.zig");
const rules_source = @import("rules_source.zig");
const rule_file = @import("../loader/rule_file.zig");
const process_group = @import("process_group.zig");
const Stream = @import("captured_stream.zig").Stream;
const timeout_mod = @import("../loader/timeout.zig");
const profile_mod = @import("profile.zig");
const trace_mod = @import("trace.zig");
const progress_mod = @import("progress.zig");
const build_events = @import("build_events.zig");
const events_mod = @import("events.zig");
pub const DownloadOutputs = enum {
    toplevel,
    all,
    minimal,
};

pub const RemoteConfig = struct {
    endpoint: ?[]const u8 = null,
    transport: ?grpc_mod.Transport = null,
    instance_name: []const u8 = "",
    download_outputs: DownloadOutputs = .toplevel,
    ci_mode: bool = false,
    require_sandbox: bool = false,
    platform: ?toolchains_mod.Platform = null,
    cache: RemoteCacheConfig = .{},
};

pub const RemoteCacheConfig = struct {
    endpoint: ?[]const u8 = null,
    wire: grpc_mod.Wire = .grpc,
    token: ?[]const u8 = null,
    transport: ?grpc_mod.Transport = null,
    blob_store: ?http_blobs.BlobStore = null,
    batch_blob_threshold: ?usize = null,
    max_upload_blob_bytes: ?u64 = null,
    upload: bool = false,
    platform: ?toolchains_mod.Platform = null,

    pub fn enabled(self: RemoteCacheConfig) bool {
        return self.endpoint != null or self.transport != null;
    }
};

const remote_cache_timeout_ms = 120_000;
const remote_cache_connect_timeout_ms = 10_000;

pub const grpc_web_max_upload_bytes: u64 = 95 * 1024 * 1024;

pub fn maxUploadBlobBytes(cache: RemoteCacheConfig) ?u64 {
    return cache.max_upload_blob_bytes orelse switch (cache.wire) {
        .grpc => null,
        .grpc_web => grpc_web_max_upload_bytes,
    };
}

const RemoteBackend = struct {
    grpc: ?grpc_mod.GrpcClient = null,
    http: ?http_blobs.HttpBlobClient = null,
    executor: ?remote_exec.RemoteExecutor = null,
    cache: ?cache_client.CacheClient = null,

    fn init(self: *RemoteBackend, gpa: Allocator, remote: RemoteConfig, cas: *LocalCas) !void {
        self.* = .{};
        errdefer self.deinit();
        const executor_mode = remote.endpoint != null or remote.transport != null;
        if (executor_mode and remote.cache.enabled()) return error.ConflictingRemoteModes;
        if (executor_mode) {
            const tr = remote.transport orelse blk: {
                self.grpc = try grpc_mod.GrpcClient.init(gpa, remote.endpoint.?);
                break :blk self.grpc.?.transport();
            };
            self.executor = try remote_exec.RemoteExecutor.init(gpa, tr, cas, .{ .instance_name = remote.instance_name });
        } else if (remote.cache.enabled()) {
            const c = remote.cache;
            const tr = c.transport orelse blk: {
                self.grpc = try grpc_mod.GrpcClient.initWithOptions(gpa, c.endpoint.?, .{
                    .wire = c.wire,
                    .bearer_token = c.token,
                    .connect_timeout_ms = remote_cache_connect_timeout_ms,
                    .timeout_ms = remote_cache_timeout_ms,
                });
                break :blk self.grpc.?.transport();
            };
            var config: cache_client.Config = .{
                .instance_name = remote.instance_name,
                .batch_blob_threshold = c.batch_blob_threshold orelse cache_client.default_batch_blob_threshold,
            };
            if (c.wire == .grpc_web) {
                config.batch_request_bytes = cache_client.grpc_web_batch_request_bytes;
                config.blob_store = c.blob_store orelse if (c.endpoint) |endpoint| blk: {
                    self.http = try http_blobs.HttpBlobClient.init(gpa, endpoint, .{
                        .bearer_token = c.token,
                        .connect_timeout_ms = remote_cache_connect_timeout_ms,
                    });
                    break :blk self.http.?.store();
                } else null;
            }
            self.cache = try cache_client.CacheClient.init(gpa, tr, config);
        }
    }

    fn deinit(self: *RemoteBackend) void {
        if (self.executor) |*e| e.deinit();
        if (self.cache) |*c| c.deinit();
        if (self.grpc) |*g| g.deinit();
        if (self.http) |*h| h.deinit();
        self.* = .{};
    }

    fn executorPtr(self: *RemoteBackend) ?*remote_exec.RemoteExecutor {
        return if (self.executor) |*e| e else null;
    }

    fn cachePtr(self: *RemoteBackend) ?*cache_client.CacheClient {
        return if (self.cache) |*c| c else null;
    }
};

const RemoteCacheCounters = struct {
    hits: usize = 0,
    uploads: usize = 0,
    blobs_downloaded: usize = 0,
    blobs_uploaded: usize = 0,
};
pub const LocalCas = local_cas.LocalCas;
pub const ActionCache = action_cache.ActionCache;
pub const DepsetStore = depset_mod.DepsetStore;
pub const DepsetId = depset_mod.DepsetId;
pub const ArtifactId = depset_mod.ArtifactId;
pub const ArtifactRegistry = scheduler_mod.ArtifactRegistry;
pub const ScheduleStats = scheduler_mod.ScheduleStats;
pub const BuildConfig = select_mod.BuildConfig;
pub const Target = build_file.Target;
pub const Diagnostic = diagnostic.Diagnostic;

pub const BuildOptions = struct {
    workspace_root: []const u8,
    store_root: ?[]const u8 = null,
    rules: ?*rules_source.Resolver = null,
    target_labels: []const []const u8,
    config: *const BuildConfig,
    preloaded_graph: ?*const graph_mod.ResolvedGraph = null,
    max_jobs: ?usize = null,
    zig_bin: []const u8 = "zig",
    zig_search_path: ?[]const u8 = null,
    rule_compiler: ?rule_cache.RuleCompiler = null,
    diagnostic: ?*Diagnostic = null,
    warn_writer: ?*Io.Writer = null,
    action_output: ?*Io.Writer = null,
    remote: RemoteConfig = .{},
    profile: profile_mod.Sink = .{},
    trace: ?*trace_mod.Trace = null,
    progress: ?*progress_mod.Tree = null,
    build_events: ?*build_events.Log = null,
    keep_going: bool = false,
    tests_only: bool = false,
    flaky_attempts: ?u32 = null,
    skip_incompatible: bool = false,
    run_steps: bool = false,
    all_rules: bool = false,
    building_store_plugins: bool = false,
    analysis_only: bool = false,
};

pub const BuildSummary = struct {
    arena: std.heap.ArenaAllocator,
    root_labels: []const []const u8,
    stats: ScheduleStats,
    rule_stats: rule_cache.CacheStats = .{},
    rules_compiled: usize = 0,
    materialized_outputs: []const []const u8,
    root_outputs: []const []const []const u8,
    incompatible_roots: []const []const u8 = &.{},
    remote_blobs_downloaded: usize = 0,
    remote_cache_hits: usize = 0,
    remote_cache_uploads: usize = 0,
    remote_blobs_uploaded: usize = 0,
    remote_executions: usize = 0,

    pub fn deinit(self: *BuildSummary) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const RunOptions = struct {
    workspace_root: []const u8,
    store_root: ?[]const u8 = null,
    rules: ?*rules_source.Resolver = null,
    target_labels: []const []const u8,
    config: *const BuildConfig,
    preloaded_graph: ?*const graph_mod.ResolvedGraph = null,
    extra_args: []const []const u8 = &.{},
    host_env: *const std.process.Environ.Map,
    max_jobs: ?usize = null,
    zig_bin: []const u8 = "zig",
    zig_search_path: ?[]const u8 = null,
    rule_compiler: ?rule_cache.RuleCompiler = null,
    diagnostic: ?*Diagnostic = null,
    warn_writer: ?*Io.Writer = null,
    action_output: ?*Io.Writer = null,
    capture_output: bool = false,
    run_output: ?*Io.Writer = null,
    step_output: ?[2]Io.File = null,
    remote: RemoteConfig = .{},
    profile: profile_mod.Sink = .{},
    trace: ?*trace_mod.Trace = null,
    progress: ?*progress_mod.Tree = null,
    build_events: ?*build_events.Log = null,
    keep_going: bool = false,
    flaky_attempts: ?u32 = null,
    dry_run: bool = false,
    skip_incompatible: bool = false,
};

pub const RunResult = struct {
    label: []u8,
    exit_code: i32,
    stdout: []u8,
    stderr: []u8,
    timed_out: bool = false,
    log: ?[]u8 = null,

    fn deinit(self: *RunResult, allocator: Allocator) void {
        allocator.free(self.label);
        allocator.free(self.stdout);
        allocator.free(self.stderr);
        if (self.log) |l| allocator.free(l);
        self.* = undefined;
    }
};

pub const RunSummary = struct {
    allocator: Allocator,
    root_labels: [][]u8,
    build_stats: ScheduleStats,
    results: []RunResult,
    exit_code: i32,

    pub fn deinit(self: *RunSummary) void {
        for (self.results) |*r| r.deinit(self.allocator);
        self.allocator.free(self.results);
        for (self.root_labels) |l| self.allocator.free(l);
        self.allocator.free(self.root_labels);
        self.* = undefined;
    }
};

pub fn filterPassThroughEnv(
    allocator: Allocator,
    host_env: *const std.process.Environ.Map,
    pass_through_env: []const []const u8,
) Allocator.Error!std.process.Environ.Map {
    var filtered = std.process.Environ.Map.init(allocator);
    errdefer filtered.deinit();

    const keys = host_env.keys();
    const vals = host_env.values();
    for (keys, vals) |k, v| {
        if (std.mem.eql(u8, k, rules_source.override_env)) continue;
        const passes = if (std.mem.eql(u8, k, remote_cache_token_env)) path_mod.containsStr(pass_through_env, k) else matchesAnyEnvPattern(k, pass_through_env);
        if (passes) try filtered.put(k, v);
    }
    return filtered;
}

pub const remote_cache_token_env = "SINDRI_REMOTE_CACHE_TOKEN";

pub fn matchesAnyEnvPattern(key: []const u8, patterns: []const []const u8) bool {
    for (patterns) |pat| {
        if (glob_match.matchSegment(pat, key)) return true;
    }
    return false;
}

const StaleOutput = struct {
    path: []const u8,
    digest: CasDigest,
    is_executable: bool,
};

pub fn buildTarget(io: Io, gpa: Allocator, opts: BuildOptions) !BuildSummary {
    defer if (opts.progress) |p| p.stop();
    var cas = try LocalCas.openFor(io, gpa, opts.workspace_root, opts.store_root);
    defer cas.deinit(io);
    var ac = try ActionCache.open(io, gpa, cas.store_path);
    defer ac.deinit(io);

    var backend: RemoteBackend = undefined;
    try backend.init(gpa, opts.remote, &cas);
    defer backend.deinit();
    const remote_ptr = backend.executorPtr();

    var state = try executeHermeticPhase(io, gpa, opts, &cas, &ac, remote_ptr, backend.cachePtr());
    defer state.deinit();

    if (remote_ptr) |re| {
        if (opts.remote.download_outputs == .all) {
            var wanted: std.ArrayList(CasDigest) = .empty;
            defer wanted.deinit(gpa);
            var it = state.rule_outputs.valueIterator();
            while (it.next()) |ro| {
                for (ro.actions) |act| {
                    for (act.outputs) |out_path| {
                        if (state.artifacts.getByPath(out_path)) |entry| {
                            if (entry.digest) |d| try wanted.append(gpa, d);
                        }
                    }
                }
            }
            try re.ensureBlobsInLocalCas(io, gpa, wanted.items);
        }
    }

    const t_materialize = if (opts.trace != null) trace_mod.now(io) else 0;
    var materialize_traced = false;
    errdefer if (!materialize_traced) if (opts.trace) |t| t.span("materialize", .phase, t_materialize, trace_mod.now(io), .{});
    var ws_dir = try Io.Dir.openDirAbsolute(io, opts.workspace_root, .{});
    defer ws_dir.close(io);
    try ws_dir.createDirPath(io, "sindri-out");
    var out_dir = try ws_dir.openDir(io, "sindri-out", .{ .iterate = true });
    defer out_dir.close(io);

    var summary_arena = std.heap.ArenaAllocator.init(gpa);
    errdefer summary_arena.deinit();
    const a = summary_arena.allocator();

    var out_stat = try out_stat_mod.OutStat.load(io, gpa, ws_dir);
    defer out_stat.deinit();
    defer out_stat.save(io, ws_dir) catch {};

    var materialized: std.ArrayList([]const u8) = .empty;
    var stale: std.ArrayList(StaleOutput) = .empty;
    var seen_outputs: std.StringHashMapUnmanaged(void) = .empty;
    const skip_download = remote_ptr != null and opts.remote.download_outputs == .minimal;
    const root_outputs = try a.alloc([]const []const u8, state.root_labels.len);
    for (state.root_labels, root_outputs) |root_label, *root_out| {
        root_out.* = &.{};
        const root_rule_out = state.rule_outputs.get(root_label) orelse return error.MissingBuiltOutput;
        if (skip_download or state.broken.contains(root_label) or state.incompatible.contains(root_label)) continue;
        var own: std.ArrayList([]const u8) = .empty;
        defer root_out.* = own.items;
        for (root_rule_out.actions) |act| {
            for (act.outputs) |out_path| {
                const gop = try seen_outputs.getOrPut(a, out_path);
                if (gop.found_existing) {
                    try own.append(a, gop.key_ptr.*);
                    continue;
                }
                const entry = state.artifacts.getByPath(out_path) orelse return error.MissingBuiltOutput;
                const digest = entry.digest orelse return error.MissingBuiltOutput;
                const owned = try a.dupe(u8, out_path);
                gop.key_ptr.* = owned;
                if (!try out_stat.isCurrent(io, out_dir, out_path, digest, entry.is_executable))
                    try stale.append(a, .{ .path = owned, .digest = digest, .is_executable = entry.is_executable });
                try materialized.append(a, owned);
                try own.append(a, owned);
            }
        }
    }

    if (remote_ptr) |re| {
        var small: std.ArrayList(CasDigest) = .empty;
        defer small.deinit(gpa);
        for (stale.items) |o| if (re.batchable(o.digest)) try small.append(gpa, o.digest);
        try re.ensureBlobsInLocalCas(io, gpa, small.items);
    }
    for (stale.items) |o| {
        if (remote_ptr) |re| {
            try re.downloadBlobToFile(io, gpa, o.digest, out_dir, o.path, o.is_executable);
        } else {
            try executor_mod.materializeFile(io, &cas, out_dir, o.path, o.digest, o.is_executable, .{
                .read_only = false,
            });
        }
    }

    if (opts.trace) |t| t.span("materialize", .phase, t_materialize, trace_mod.now(io), .{});
    materialize_traced = true;

    if (state.summary.failed()) {
        reportSummary(gpa, opts.diagnostic, state.summary);
        return error.BuildFailed;
    }

    const root_labels = try a.alloc([]const u8, state.root_labels.len);
    for (state.root_labels, root_labels) |src, *dst| dst.* = try a.dupe(u8, src);
    const materialized_outputs = try materialized.toOwnedSlice(a);
    var incompatible_roots: std.ArrayList([]const u8) = .empty;
    if (state.incompatible.count() > 0) {
        var memo: BlockedMemo = .empty;
        defer memo.deinit(gpa);
        var blocked: RunBlocked = .{ .gpa = gpa, .state = &state, .live = null, .memo = &memo };
        for (root_labels) |label| {
            if (try blocked.depsBad(label) == .incompatible) try incompatible_roots.append(a, label);
        }
    }
    return .{
        .arena = summary_arena,
        .root_labels = root_labels,
        .incompatible_roots = incompatible_roots.items,
        .stats = state.stats,
        .rule_stats = state.rule_stats,
        .rules_compiled = state.rules_compiled,
        .materialized_outputs = materialized_outputs,
        .root_outputs = root_outputs,
        .remote_blobs_downloaded = if (remote_ptr) |re| re.client.stats.blobs_downloaded.load(.monotonic) else state.remote_cache.blobs_downloaded,
        .remote_cache_hits = if (remote_ptr) |re| re.stats.remote_cache_hits.load(.monotonic) else state.remote_cache.hits,
        .remote_cache_uploads = state.remote_cache.uploads,
        .remote_blobs_uploaded = state.remote_cache.blobs_uploaded,
        .remote_executions = if (remote_ptr) |re| re.stats.remote_executions.load(.monotonic) else 0,
    };
}

pub fn runTarget(io: Io, gpa: Allocator, opts: RunOptions) !RunSummary {
    defer if (opts.progress) |p| p.stop();
    var cas = try LocalCas.openFor(io, gpa, opts.workspace_root, opts.store_root);
    defer cas.deinit(io);
    var ac = try ActionCache.open(io, gpa, cas.store_path);
    defer ac.deinit(io);

    var backend: RemoteBackend = undefined;
    try backend.init(gpa, opts.remote, &cas);
    defer backend.deinit();
    const remote_ptr = backend.executorPtr();

    var steps: Steps = .init(io, gpa, &opts, .run, &cas, remote_ptr);
    defer steps.deinit();
    var state: HermeticState = undefined;
    try executeHermeticPhaseWith(io, gpa, .{
        .workspace_root = opts.workspace_root,
        .rules = opts.rules,
        .target_labels = opts.target_labels,
        .config = opts.config,
        .preloaded_graph = opts.preloaded_graph,
        .max_jobs = opts.max_jobs,
        .zig_bin = opts.zig_bin,
        .zig_search_path = opts.zig_search_path,
        .rule_compiler = opts.rule_compiler,
        .diagnostic = opts.diagnostic,
        .warn_writer = opts.warn_writer,
        .action_output = opts.action_output,
        .remote = opts.remote,
        .profile = opts.profile,
        .trace = opts.trace,
        .progress = opts.progress,
        .build_events = opts.build_events,
        .keep_going = opts.keep_going,
        .skip_incompatible = opts.skip_incompatible,
        .run_steps = true,
    }, &cas, &ac, remote_ptr, backend.cachePtr(), &steps, &state);
    defer state.deinit();

    const root_labels = try gpa.alloc([]u8, state.root_labels.len);
    var labels_done: usize = 0;
    errdefer {
        for (root_labels[0..labels_done]) |l| gpa.free(l);
        gpa.free(root_labels);
    }
    for (state.root_labels) |label| {
        root_labels[labels_done] = try gpa.dupe(u8, label);
        labels_done += 1;
    }

    try steps.firstError();
    var book: RunBook = .{ .gpa = gpa, .opts = &opts, .steps = steps.slots.len };
    defer book.deinit();
    for (steps.slots) |*slot| {
        switch (slot.blocked) {
            .no => {},
            .failed => try book.skipped_runs.append(gpa, slot.step.label),
            .incompatible => try book.incompatible_runs.append(gpa, slot.step.label),
        }
        const outcome = slot.outcome orelse continue;
        slot.outcome = null;
        const res = outcome catch unreachable;
        if (try book.record(slot.step.label, res, state.target_timeouts.get(slot.step.label).?)) break;
    }

    if (opts.keep_going) {
        var summary = state.summary;
        summary.failed_runs = book.failed_runs.items;
        summary.skipped_runs = book.skipped_runs.items;
        summary.incompatible_runs = book.incompatible_runs.items;
        if (summary.failed()) {
            reportSummary(gpa, opts.diagnostic, summary);
            if (book.first_failure == 0) book.first_failure = 1;
        }
    }

    const owned_results = try book.results.toOwnedSlice(gpa);
    return .{
        .allocator = gpa,
        .root_labels = root_labels,
        .build_stats = state.stats,
        .results = owned_results,
        .exit_code = book.first_failure,
    };
}

fn runStepEvent(label: []const u8, exit_code: i32, timed_out: bool, elapsed_ns: i96, log: ?[]const u8) build_events.RunStepFinished {
    return .{
        .target = label,
        .attempt = 1,
        .exit_code = if (timed_out) null else exit_code,
        .timed_out = timed_out,
        .duration_ms = build_events.millis(elapsed_ns),
        .log = log,
    };
}

fn stepOptions(opts: RunOptions, state: *HermeticState, step: RunStep) RunOptions {
    var step_opts = opts;
    if (!step.is_root) step_opts.extra_args = &.{};
    step_opts.dry_run = opts.dry_run and behaviourOfOutput(state.rule_outputs.getPtr(step.label).?) == .publish;
    return step_opts;
}

const RunBook = struct {
    gpa: Allocator,
    opts: *const RunOptions,
    steps: usize,
    results: std.ArrayList(RunResult) = .empty,
    first_failure: i32 = 0,
    failed_runs: std.ArrayList(keep_going_mod.RunFailure) = .empty,
    skipped_runs: std.ArrayList([]const u8) = .empty,
    incompatible_runs: std.ArrayList([]const u8) = .empty,

    fn deinit(self: *RunBook) void {
        for (self.results.items) |*r| r.deinit(self.gpa);
        self.results.deinit(self.gpa);
        self.failed_runs.deinit(self.gpa);
        self.skipped_runs.deinit(self.gpa);
        self.incompatible_runs.deinit(self.gpa);
    }

    fn record(self: *RunBook, label: []const u8, res: RunResult, timeout_s: ?u64) !bool {
        var owned = res;
        self.results.ensureUnusedCapacity(self.gpa, 1) catch |err| {
            owned.deinit(self.gpa);
            return err;
        };
        if (owned.timed_out and !self.opts.keep_going) {
            owned.deinit(self.gpa);
            diagnostic.report(self.opts.diagnostic, "run target {s} timed out after {f} and was killed (its output is above; `timeout` on the target or in WORKSPACE.kdl sets the limit)", .{ label, timeout_mod.fmt(timeout_s.?) });
            return error.RunTimedOut;
        }
        self.results.appendAssumeCapacity(owned);
        if (owned.timed_out) {
            try self.failed_runs.append(self.gpa, .{ .label = label, .exit_code = null });
            if (self.first_failure == 0) self.first_failure = 1;
            return false;
        }
        if (owned.exit_code != 0) {
            if (self.first_failure == 0) self.first_failure = owned.exit_code;
            if (!self.opts.keep_going) {
                if (owned.exit_code < 0) {
                    diagnostic.report(self.opts.diagnostic, "run target {s} was killed by signal {d}", .{ label, -owned.exit_code });
                } else if (self.steps > 1) {
                    diagnostic.report(self.opts.diagnostic, "run target {s} exited with code {d}", .{ label, owned.exit_code });
                }
                return true;
            }
            try self.failed_runs.append(self.gpa, .{ .label = label, .exit_code = owned.exit_code });
        }
        return false;
    }
};

fn worksOnWorkspace(state: *const HermeticState, label: []const u8) bool {
    for (state.rule_outputs.getPtr(label).?.providers) |p| {
        if (std.mem.eql(u8, p.name, rule_decl.Marker.workspace.provider())) return true;
    }
    return false;
}

pub const workspace_lock = "workspace";

const StepMode = enum { run, @"test" };

const StepSlot = struct {
    step: RunStep,
    alone: bool = false,
    terminal: bool = false,
    locks: []const []const u8 = &.{},
    blocked: test_report.Blocked = .no,
    outcome: ?anyerror!RunResult = null,
    err: ?anyerror = null,
    dependency_failure: ?test_report.Result = null,
};

const TestRun = struct {
    arena: Allocator,
    results: []test_report.Result = &.{},
    index: std.StringHashMapUnmanaged(usize) = .empty,

    fn prepare(self: *TestRun, gpa: Allocator, labels: []const []const u8) !void {
        self.results = try self.arena.alloc(test_report.Result, labels.len);
        for (labels, self.results, 0..) |label, *r, i| {
            r.* = .{ .label = try self.arena.dupe(u8, label), .status = .passed };
            try self.index.put(gpa, label, i);
        }
    }
};

const Steps = struct {
    io: Io,
    gpa: Allocator,
    opts: *const RunOptions,
    mode: StepMode,
    cas: *LocalCas,
    remote_ptr: ?*remote_exec.RemoteExecutor,
    state: *HermeticState = undefined,
    order: []RunStep = &.{},
    slots: []StepSlot = &.{},
    first: usize = 0,
    blocked: BlockedMemo = .empty,
    mutex: Io.Mutex = .init,
    tests: ?*TestRun = null,

    fn init(io: Io, gpa: Allocator, opts: *const RunOptions, mode: StepMode, cas: *LocalCas, remote_ptr: ?*remote_exec.RemoteExecutor) Steps {
        return .{ .io = io, .gpa = gpa, .opts = opts, .mode = mode, .cas = cas, .remote_ptr = remote_ptr };
    }

    fn deinit(self: *Steps) void {
        for (self.slots) |*slot| if (slot.outcome) |outcome| if (outcome) |r| {
            var owned = r;
            owned.deinit(self.gpa);
        } else |_| {};
        self.gpa.free(self.slots);
        self.gpa.free(self.order);
        self.blocked.deinit(self.gpa);
    }

    fn blockedView(self: *Steps, live: ?[]const scheduler_mod.Outcome) RunBlocked {
        return .{ .gpa = self.gpa, .state = self.state, .live = live, .memo = &self.blocked };
    }

    fn blockedAfterRun(self: *Steps, label: []const u8) Allocator.Error!test_report.Blocked {
        var view = self.blockedView(null);
        return view.depsBad(label);
    }

    fn firstError(self: *const Steps) !void {
        for (self.slots) |slot| {
            if (slot.err) |err| return err;
            if (slot.outcome) |outcome| _ = outcome catch |err| return err;
        }
    }

    fn hook(self: *Steps) scheduler_mod.StepHook {
        return .{ .ptr = self, .runFn = runNode };
    }

    fn plan(
        self: *Steps,
        state: *HermeticState,
        nodes: *std.ArrayList(scheduler_mod.ScheduledAction),
        producing: *const std.StringHashMapUnmanaged([]const usize),
    ) !void {
        const gpa = self.gpa;
        self.state = state;
        if (self.mode == .run) try checkRunnable(gpa, state, self.opts.diagnostic);
        if (self.tests) |tr| try tr.prepare(gpa, state.root_labels);
        self.order = try runOrder(gpa, state.root_labels, &state.target_deps, &state.rule_outputs);
        if (self.mode == .run) {
            const running = try stepsToRun(gpa, state, self.order);
            defer if (running.ptr != self.order.ptr) gpa.free(running);
            try checkBehaviours(gpa, self.order, running, &state.rule_outputs, self.opts.dry_run, self.opts.diagnostic);
        }
        self.slots = try gpa.alloc(StepSlot, self.order.len);
        for (self.order, self.slots) |step, *slot| slot.* = .{ .step = step };
        const a = state.arena.allocator();
        self.first = nodes.items.len;
        var index: std.StringHashMapUnmanaged(usize) = .empty;
        defer index.deinit(gpa);
        for (self.order, 0..) |step, i| try index.put(gpa, step.label, i);
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(gpa);
        var stack: std.ArrayList([]const u8) = .empty;
        defer stack.deinit(gpa);
        var deps: std.ArrayList(usize) = .empty;
        defer deps.deinit(gpa);
        for (self.slots) |*slot| {
            try self.decide(a, slot);
            const label = slot.step.label;
            deps.clearRetainingCapacity();
            try deps.appendSlice(gpa, producing.get(label) orelse &.{});
            seen.clearRetainingCapacity();
            stack.clearRetainingCapacity();
            try stack.appendSlice(gpa, state.target_deps.get(label) orelse &.{});
            while (stack.pop()) |d| {
                if ((try seen.getOrPut(gpa, d)).found_existing) continue;
                if (index.get(d)) |j| {
                    try deps.append(gpa, self.first + j);
                    continue;
                }
                try stack.appendSlice(gpa, state.target_deps.get(d) orelse &.{});
            }
            try nodes.append(gpa, .{
                .id = label,
                .action = scheduler_mod.no_action,
                .depends_on = try a.dupe(usize, deps.items),
                .step = true,
                .locks = slot.locks,
                .alone = slot.alone,
            });
        }
    }

    fn decide(self: *Steps, a: Allocator, slot: *StepSlot) !void {
        const out = self.state.rule_outputs.getPtr(slot.step.label).?;
        const b = behaviourOfOutput(out);
        const with_args = slot.step.is_root and self.opts.extra_args.len > 0;
        const solo = b == .fix or b == .publish or b == .serve or with_args;
        switch (self.mode) {
            .@"test" => slot.alone = solo,
            .run => {
                const captures = self.opts.run_output != null or self.opts.capture_output;
                const root_runnable = slot.step.is_root and b != .check and b != .@"test";
                slot.terminal = !captures or solo or root_runnable or self.order.len == 1;
                slot.alone = slot.terminal;
            },
        }
        const declared = out.run_spec.?.locks;
        if (!worksOnWorkspace(self.state, slot.step.label)) {
            slot.locks = declared;
            return;
        }
        for (declared) |l| if (std.mem.eql(u8, l, workspace_lock)) {
            slot.locks = declared;
            return;
        };
        const locks = try a.alloc([]const u8, declared.len + 1);
        @memcpy(locks[0..declared.len], declared);
        locks[declared.len] = workspace_lock;
        slot.locks = locks;
    }

    fn runNode(ptr: *anyopaque, node: usize, slot_no: usize, ctx: scheduler_mod.StepContext) scheduler_mod.StepVerdict {
        const self: *Steps = @ptrCast(@alignCast(ptr));
        const slot = &self.slots[node - self.first];
        const blocked = self.blockedBy(slot.step.label, ctx) catch |err| {
            slot.err = err;
            return .halt;
        };
        if (blocked != .no) {
            slot.blocked = blocked;
            if (self.opts.build_events) |e| e.runStepSkipped(slot.step.label, if (blocked == .failed) .dependency_failed else .incompatible);
            if (self.mode == .@"test") self.testSkipped(slot, blocked, ctx) catch |err| {
                slot.err = err;
                return .halt;
            };
            return .ok;
        }
        const ok = switch (self.mode) {
            .run => self.runStep(slot, slot_no, ctx),
            .@"test" => self.testStep(slot, slot_no, ctx),
        } catch |err| {
            slot.err = err;
            return .halt;
        };
        self.markDone(slot.step.label, ok) catch |err| {
            slot.err = err;
            return .halt;
        };
        if (ok) return .ok;
        return if (self.mode == .run and !self.opts.keep_going) .halt else .failed;
    }

    fn blockedBy(self: *Steps, label: []const u8, ctx: scheduler_mod.StepContext) Allocator.Error!test_report.Blocked {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var view = self.blockedView(ctx.outcomes());
        const b = try view.depsBad(label);
        if (b != .no) try self.blocked.put(self.gpa, label, b);
        return b;
    }

    fn markDone(self: *Steps, label: []const u8, ok: bool) Allocator.Error!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.blocked.put(self.gpa, label, if (ok) .no else .failed);
    }

    fn runStep(self: *Steps, slot: *StepSlot, slot_no: usize, ctx: scheduler_mod.StepContext) !bool {
        const io = self.io;
        const opts = self.opts;
        const label = slot.step.label;
        const run_spec = self.state.rule_outputs.get(label).?.run_spec.?;
        const step_opts = stepOptions(opts.*, self.state, slot.step);
        const timeout_s = self.state.target_timeouts.get(label).?;
        const timed = opts.trace != null or opts.build_events != null;
        if (slot.terminal) {
            if (opts.progress) |p| p.stop();
        } else if (opts.progress) |p| p.stepStarted(slot_no, label);
        defer if (!slot.terminal) if (opts.progress) |p| p.stepFinished(slot_no);
        const t_run = if (timed) trace_mod.now(io) else 0;
        if (opts.build_events) |e| e.runStepStarted(label, 1);
        const res = if (slot.terminal)
            try runTargetStep(io, self.gpa, step_opts, self.state, self.cas, self.remote_ptr, label, run_spec, timeout_s, ctx)
        else
            try self.runCaptured(step_opts, label, run_spec, timeout_s, ctx);
        slot.outcome = res;
        const t_ran = if (timed) trace_mod.now(io) else 0;
        if (opts.trace) |t| t.span(label, .run, t_run, t_ran, .{ .target = label });
        if (opts.build_events) |e| e.runStepFinished(runStepEvent(label, res.exit_code, res.timed_out, t_ran - t_run, res.log));
        return !res.timed_out and res.exit_code == 0;
    }

    fn runCaptured(self: *Steps, opts: RunOptions, label: []const u8, run_spec: ir.RunSpec, timeout_s: ?u64, ctx: scheduler_mod.StepContext) !RunResult {
        const io = self.io;
        const gpa = self.gpa;
        const capture = opts.capture_output;
        var run_parent = try openRunParent(io, opts.workspace_root);
        defer run_parent.close(io);
        var prep = try prepareRun(io, gpa, opts, self.state, self.cas, self.remote_ptr, run_spec, run_parent, ctx);
        defer prep.deinit(io, gpa);
        var res = try prep.exec(io, gpa, .capture, timeout_s, !capture);
        defer res.deinit(io, gpa);
        if (opts.run_output) |w| {
            scheduler_mod.writeActionOutputStreams(io, w, label, false, res.stdout, res.stderr) catch {};
            w.flush() catch {};
        }
        const exit_code = exitCodeOf(res.term);
        const log = if (opts.build_events != null and (res.timed_out or exit_code != 0))
            try saveRunOutput(io, gpa, opts.workspace_root, label, res.stdout, res.stderr)
        else
            null;
        errdefer if (log) |l| gpa.free(l);
        const label_copy = try gpa.dupe(u8, label);
        errdefer gpa.free(label_copy);
        const stdout: []u8 = if (capture) @constCast(res.stdout.take().bytes) else &.{};
        errdefer gpa.free(stdout);
        const stderr: []u8 = if (capture) @constCast(res.stderr.take().bytes) else &.{};
        return .{
            .label = label_copy,
            .exit_code = exit_code,
            .stdout = stdout,
            .stderr = stderr,
            .timed_out = res.timed_out,
            .log = log,
        };
    }

    fn testSkipped(self: *Steps, slot: *StepSlot, blocked: test_report.Blocked, ctx: scheduler_mod.StepContext) !void {
        const tr = self.tests.?;
        const k = tr.index.get(slot.step.label) orelse return;
        const r = &tr.results[k];
        const own = try liveBuildState(tr.arena, self.state, slot.step.label, ctx);
        r.status = own.status(blocked).?;
        r.failed_attempts = own.failed_attempts;
        try emitTestResult(self.opts.build_events, tr.arena, r, null);
    }

    fn testStep(self: *Steps, slot: *StepSlot, slot_no: usize, ctx: scheduler_mod.StepContext) !bool {
        const io = self.io;
        const gpa = self.gpa;
        const opts = self.opts;
        const tr = self.tests.?;
        const a = tr.arena;
        const step = slot.step;
        const state = self.state;
        const own = try liveBuildState(a, state, step.label, ctx);
        const result: ?*test_report.Result = if (tr.index.get(step.label)) |k| &tr.results[k] else null;
        const run_spec = state.rule_outputs.get(step.label).?.run_spec.?;
        var step_opts = opts.*;
        step_opts.capture_output = true;
        if (!step.is_root) step_opts.extra_args = &.{};
        const attempts = if (result != null) state.test_attempts.get(step.label) orelse 1 else 1;
        if (opts.progress) |p| p.stepStarted(slot_no, step.label);
        defer if (opts.progress) |p| p.stepFinished(slot_no);
        var tries: std.ArrayList(test_report.Attempt) = .empty;
        try tries.appendSlice(a, own.failed_attempts);
        var number: u32 = 1;
        var last_log: ?[]const u8 = null;
        const outcome: test_report.Result = while (true) : (number += 1) {
            const t_run = if (opts.trace != null or opts.build_events != null) trace_mod.now(io) else 0;
            if (opts.build_events) |e| e.runStepStarted(step.label, number);
            var res = try runOne(io, gpa, step_opts, state, self.cas, self.remote_ptr, run_spec, state.target_timeouts.get(step.label).?, true, null, ctx);
            defer res.deinit(io, gpa);
            const t_ran = trace_mod.now(io);
            if (opts.trace) |t| t.span(step.label, .run, t_run, t_ran, .{ .target = step.label });
            const exit_code = exitCodeOf(res.term);
            var step_event: build_events.RunStepFinished = .{
                .target = step.label,
                .attempt = number,
                .exit_code = if (res.timed_out) null else exit_code,
                .timed_out = res.timed_out,
                .duration_ms = build_events.millis(t_ran - t_run),
            };
            defer if (opts.build_events) |e| e.runStepFinished(step_event);
            if (!res.timed_out and exit_code == 0) break .{
                .label = step.label,
                .status = if (tries.items.len > 0) .flaky else .passed,
                .cached = own.allCached() and step_opts.extra_args.len == 0 and tries.items.len == 0,
            };
            var failed: test_report.Result = .{
                .label = try a.dupe(u8, step.label),
                .status = if (res.timed_out) .timed_out else .failed,
                .ran = true,
                .exit_code = if (res.timed_out) null else exit_code,
                .output = .{ .captured = .{ res.stdout, res.stderr } },
            };
            if (number >= attempts) {
                const captured = failed;
                failed.output = try keepRunOutput(io, a, opts.workspace_root, failed.label, res.stdout, res.stderr);
                if (failed.output == .saved) {
                    step_event.log = failed.output.saved.path;
                } else if (opts.build_events != null) {
                    step_event.log = try writeRunAttemptLog(io, a, opts.workspace_root, captured, number);
                    last_log = step_event.log;
                }
                break failed;
            }
            const attempt_log = try writeRunAttemptLog(io, a, opts.workspace_root, failed, number);
            step_event.log = attempt_log;
            try tries.append(a, .{ .log_path = attempt_log });
        };
        if (result) |r| {
            r.status = outcome.status;
            r.cached = outcome.cached;
            r.ran = outcome.ran;
            r.exit_code = outcome.exit_code;
            r.output = outcome.output;
            r.failed_attempts = tries.items;
            try emitTestResult(opts.build_events, a, r, last_log);
        } else if (!outcome.ok()) slot.dependency_failure = outcome;
        return outcome.ok();
    }
};

fn liveBuildState(arena: Allocator, state: *const HermeticState, label: []const u8, ctx: scheduler_mod.StepContext) Allocator.Error!test_report.BuildState {
    var s: test_report.BuildState = .{};
    const outcomes = ctx.outcomes();
    const tries = ctx.failedAttempts();
    for (state.own_actions.get(label) orelse &.{}) |idx| try test_report.addAction(arena, &s, outcomes[idx], tries[idx]);
    return s;
}

fn checkRunnable(gpa: Allocator, state: *const HermeticState, diag: ?*Diagnostic) !void {
    var not_runnable: std.ArrayList([]const u8) = .empty;
    defer not_runnable.deinit(gpa);
    for (state.root_labels) |label| {
        const ro = state.rule_outputs.get(label) orelse return error.MissingBuiltOutput;
        const rs = ro.run_spec orelse {
            try not_runnable.append(gpa, label);
            continue;
        };
        if (rs.entrypoint.len == 0) try not_runnable.append(gpa, label);
    }
    if (not_runnable.items.len == 0) return;
    const joined = try std.mem.join(gpa, ", ", not_runnable.items);
    defer gpa.free(joined);
    if (not_runnable.items.len == 1) {
        diagnostic.report(diag, "target {s} is not runnable: its rule returned no run_spec with an entrypoint", .{joined});
    } else {
        diagnostic.report(diag, "{d} targets are not runnable (their rules returned no run_spec with an entrypoint): {s}", .{ not_runnable.items.len, joined });
    }
    return error.NotRunnableTarget;
}

const BlockedMemo = std.StringHashMapUnmanaged(test_report.Blocked);

const RunBlocked = struct {
    gpa: Allocator,
    state: *const HermeticState,
    live: ?[]const scheduler_mod.Outcome,
    memo: *BlockedMemo,

    fn own(self: *const RunBlocked, label: []const u8) test_report.Blocked {
        const outcomes = self.live orelse {
            if (self.state.broken.contains(label)) return .failed;
            return if (self.state.incompatible.contains(label)) .incompatible else .no;
        };
        var worst: test_report.Blocked = if (self.state.incompatible.contains(label)) .incompatible else .no;
        for (self.state.own_actions.get(label) orelse &.{}) |idx| switch (outcomes[idx]) {
            .failed, .timed_out, .skipped => return .failed,
            .incompatible => worst = .incompatible,
            .succeeded, .cached => {},
        };
        return worst;
    }

    fn depsBad(self: *RunBlocked, label: []const u8) Allocator.Error!test_report.Blocked {
        var worst = self.own(label);
        if (worst == .failed) return .failed;
        const ds = self.state.target_deps.get(label) orelse return worst;
        for (ds) |d| switch (try self.isBad(d)) {
            .no => {},
            .failed => return .failed,
            .incompatible => worst = .incompatible,
        };
        return worst;
    }

    fn isBad(self: *RunBlocked, label: []const u8) Allocator.Error!test_report.Blocked {
        if (self.memo.get(label)) |b| return b;
        const b = try self.depsBad(label);
        try self.memo.put(self.gpa, label, b);
        return b;
    }
};

fn reportSummary(gpa: Allocator, diag: ?*Diagnostic, summary: keep_going_mod.Summary) void {
    const d = diag orelse return;
    var buf: Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    keep_going_mod.writeSummary(&buf.writer, summary) catch return;
    const text = std.mem.trimEnd(u8, buf.written(), "\n");
    if (summary.failed_actions > 0) if (d.get()) |reports| {
        d.set("{s}\n\nerror: {s}", .{ reports, text });
        return;
    };
    d.set("{s}", .{text});
}

pub const TestSummary = struct {
    arena: std.heap.ArenaAllocator,
    results: []const test_report.Result,
    dependency_failures: []const test_report.Result,
    build_stats: ScheduleStats,

    pub fn failed(self: *const TestSummary) bool {
        if (self.dependency_failures.len > 0) return true;
        for (self.results) |r| if (r.fails()) return true;
        return false;
    }

    pub fn deinit(self: *TestSummary) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub fn runTests(io: Io, gpa: Allocator, opts: RunOptions) !TestSummary {
    defer if (opts.progress) |p| p.stop();
    var cas = try LocalCas.openFor(io, gpa, opts.workspace_root, opts.store_root);
    defer cas.deinit(io);
    var ac = try ActionCache.open(io, gpa, cas.store_path);
    defer ac.deinit(io);

    var backend: RemoteBackend = undefined;
    try backend.init(gpa, opts.remote, &cas);
    defer backend.deinit();
    const remote_ptr = backend.executorPtr();

    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    var tests: TestRun = .{ .arena = a };
    defer tests.index.deinit(gpa);
    var steps: Steps = .init(io, gpa, &opts, .@"test", &cas, remote_ptr);
    defer steps.deinit();
    steps.tests = &tests;

    var state: HermeticState = undefined;
    try executeHermeticPhaseWith(io, gpa, .{
        .workspace_root = opts.workspace_root,
        .rules = opts.rules,
        .target_labels = opts.target_labels,
        .config = opts.config,
        .preloaded_graph = opts.preloaded_graph,
        .max_jobs = opts.max_jobs,
        .zig_bin = opts.zig_bin,
        .zig_search_path = opts.zig_search_path,
        .rule_compiler = opts.rule_compiler,
        .diagnostic = opts.diagnostic,
        .warn_writer = opts.warn_writer,
        .remote = opts.remote,
        .profile = opts.profile,
        .trace = opts.trace,
        .progress = opts.progress,
        .build_events = opts.build_events,
        .keep_going = true,
        .tests_only = true,
        .flaky_attempts = opts.flaky_attempts,
        .skip_incompatible = opts.skip_incompatible,
        .run_steps = true,
        .action_output = opts.action_output,
    }, &cas, &ac, remote_ptr, backend.cachePtr(), &steps, &state);
    defer state.deinit();
    try steps.firstError();

    var dependency_failures: std.ArrayList(test_report.Result) = .empty;
    var decided: std.StringHashMapUnmanaged(void) = .empty;
    defer decided.deinit(gpa);
    for (steps.slots) |slot| {
        try decided.put(gpa, slot.step.label, {});
        if (slot.dependency_failure) |f| try dependency_failures.append(a, f);
    }
    for (state.root_labels, tests.results) |label, *r| {
        if (decided.contains(label)) continue;
        const own = state.build_states.get(label) orelse test_report.BuildState{};
        r.failed_attempts = try dupeAttempts(a, own.failed_attempts);
        if (own.status(try steps.blockedAfterRun(label))) |st| {
            r.status = st;
        } else if (own.failed_attempts.len > 0) {
            r.status = .flaky;
        } else {
            r.cached = own.allCached();
        }
        try emitTestResult(opts.build_events, a, r, null);
    }

    return .{
        .arena = arena,
        .results = tests.results,
        .dependency_failures = try dependency_failures.toOwnedSlice(a),
        .build_stats = state.stats,
    };
}

fn emitTestResult(log: ?*build_events.Log, arena: Allocator, r: *const test_report.Result, last_log: ?[]const u8) Allocator.Error!void {
    const e = log orelse return;
    const attempt_logs = try arena.alloc(?[]const u8, r.failed_attempts.len);
    for (r.failed_attempts, attempt_logs) |t, *dst| dst.* = t.log_path;
    e.testResult(.{
        .target = r.label,
        .status = @tagName(r.status),
        .cached = r.cached,
        .exit_code = r.exit_code,
        .log = if (r.output == .saved) r.output.saved.path else last_log,
        .attempt_logs = attempt_logs,
    });
}

fn dupeAttempts(arena: Allocator, attempts: []const test_report.Attempt) Allocator.Error![]const test_report.Attempt {
    const copy = try arena.alloc(test_report.Attempt, attempts.len);
    for (attempts, copy) |t, *dst| dst.* = .{
        .log_path = if (t.log_path) |p| try arena.dupe(u8, p) else null,
    };
    return copy;
}

fn writeRunAttemptLog(io: Io, arena: Allocator, ws_root: []const u8, failed: test_report.Result, number: u32) Allocator.Error!?[]const u8 {
    const Log = struct {
        fn write(i: Io, w: *Io.Writer, args: struct { test_report.Result, u32 }) Io.Writer.Error!void {
            try test_report.writeRunAttemptLog(i, w, args[0], args[1]);
        }
    };
    return writeRunLog(io, arena, ws_root, failed.label, number, Log.write, .{ failed, number }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
}

fn writeRawStreams(io: Io, w: *Io.Writer, streams: [2]Stream) Io.Writer.Error!void {
    try test_report.writeRawOutput(io, w, .{ .captured = streams });
}

fn saveRunOutput(io: Io, gpa: Allocator, ws_root: []const u8, label: []const u8, stdout: Stream, stderr: Stream) Allocator.Error!?[]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const path = writeRunLog(io, arena_state.allocator(), ws_root, label, null, writeRawStreams, [2]Stream{ stdout, stderr }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return try gpa.dupe(u8, path);
}

fn keepRunOutput(io: Io, arena: Allocator, ws_root: []const u8, label: []const u8, stdout: Stream, stderr: Stream) Allocator.Error!test_report.Output {
    if (stdout == .bytes and stderr == .bytes) return .{ .bytes = try std.mem.concat(arena, u8, &.{ stdout.bytes, stderr.bytes }) };
    const streams: [2]Stream = .{ stdout, stderr };
    if (writeRunLog(io, arena, ws_root, label, null, writeRawStreams, streams)) |path| {
        return .{ .saved = .{ .path = path, .len = stdout.len() + stderr.len() } };
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    }
    var parts: [2][]const u8 = undefined;
    for ([_]Stream{ stdout, stderr }, &parts) |s, *part| {
        part.* = s.readAlloc(io, arena) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => try std.fmt.allocPrint(arena, "(output cannot be read: {s})\n", .{@errorName(err)}),
        };
    }
    return .{ .bytes = try std.mem.concat(arena, u8, &parts) };
}

fn writeRunLog(
    io: Io,
    arena: Allocator,
    ws_root: []const u8,
    label: []const u8,
    attempt: ?u32,
    comptime writeFn: anytype,
    args: anytype,
) ![]const u8 {
    const rel = try runLogRel(arena, label, attempt);
    var file = try createRunLog(io, ws_root, rel);
    defer file.close(io);
    var buf: [16 * 1024]u8 = undefined;
    var fw = file.writer(io, &buf);
    writeFn(io, &fw.interface, args) catch return fw.err orelse error.WriteFailed;
    fw.interface.flush() catch return fw.err orelse error.WriteFailed;
    return try Io.Dir.path.join(arena, &.{ ws_root, rel });
}

fn runLogRel(arena: Allocator, label: []const u8, attempt: ?u32) Allocator.Error![]const u8 {
    const run_label = try std.fmt.allocPrint(arena, "{s}#run", .{label});
    const name = try failure_report.attemptLogFileName(arena, run_label, attempt);
    return Io.Dir.path.join(arena, &.{ ".sindri", "logs", name });
}

fn createRunLog(io: Io, ws_root: []const u8, rel: []const u8) !Io.File {
    var ws_dir = try Io.Dir.openDirAbsolute(io, ws_root, .{});
    defer ws_dir.close(io);
    try ws_dir.createDirPath(io, ".sindri/logs");
    return ws_dir.createFile(io, rel, .{ .truncate = true });
}

const TeeLog = struct {
    file: Io.File,
    path: []u8,

    fn open(io: Io, gpa: Allocator, ws_root: []const u8, label: []const u8, output: [2]Io.File) Allocator.Error!?TeeLog {
        for (output) |f| if (f.isTty(io) catch true) return null;
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const rel = try runLogRel(arena_state.allocator(), label, null);
        const path = try Io.Dir.path.join(gpa, &.{ ws_root, rel });
        errdefer gpa.free(path);
        const file = createRunLog(io, ws_root, rel) catch {
            gpa.free(path);
            return null;
        };
        return .{ .file = file, .path = path };
    }

    fn finish(self: *TeeLog, io: Io, gpa: Allocator, failed: bool) ?[]u8 {
        self.file.close(io);
        if (failed) return self.path;
        Io.Dir.deleteFileAbsolute(io, self.path) catch {};
        gpa.free(self.path);
        return null;
    }
};

fn unionIndices(arena: Allocator, scratch: Allocator, lists: []const []const usize) Allocator.Error![]const usize {
    if (lists.len == 0) return &.{};
    var longest = lists[0];
    for (lists[1..]) |l| if (l.len > longest.len) {
        longest = l;
    };
    var merged: std.ArrayList(usize) = .empty;
    defer merged.deinit(scratch);
    var next: std.ArrayList(usize) = .empty;
    defer next.deinit(scratch);
    try merged.appendSlice(scratch, longest);
    for (lists) |l| {
        if (l.ptr == longest.ptr and l.len == longest.len) continue;
        next.clearRetainingCapacity();
        try next.ensureTotalCapacity(scratch, merged.items.len + l.len);
        var i: usize = 0;
        var j: usize = 0;
        while (i < merged.items.len or j < l.len) {
            if (j == l.len or (i < merged.items.len and merged.items[i] < l[j])) {
                next.appendAssumeCapacity(merged.items[i]);
                i += 1;
            } else {
                if (i < merged.items.len and merged.items[i] == l[j]) i += 1;
                next.appendAssumeCapacity(l[j]);
                j += 1;
            }
        }
        std.mem.swap(std.ArrayList(usize), &merged, &next);
    }
    if (merged.items.len == longest.len) return longest;
    return arena.dupe(usize, merged.items);
}

pub fn behaviourOfOutput(out: *const ir.RuleOutput) ?rule_decl.Behaviour {
    for (out.providers) |p| if (rule_decl.Behaviour.fromProvider(p.name)) |b| return b;
    return null;
}

fn stepsToRun(gpa: Allocator, state: *const HermeticState, order: []const RunStep) ![]const RunStep {
    if (state.incompatible.count() == 0) return order;
    var memo: BlockedMemo = .empty;
    defer memo.deinit(gpa);
    var blocked: RunBlocked = .{ .gpa = gpa, .state = state, .live = null, .memo = &memo };
    var out: std.ArrayList(RunStep) = .empty;
    errdefer out.deinit(gpa);
    for (order) |step| if (try blocked.depsBad(step.label) != .incompatible) try out.append(gpa, step);
    return out.toOwnedSlice(gpa);
}

fn checkBehaviours(
    gpa: Allocator,
    order: []const RunStep,
    running: []const RunStep,
    outputs: *const std.StringHashMapUnmanaged(ir.RuleOutput),
    dry_run: bool,
    diag: ?*Diagnostic,
) !void {
    var publishes = false;
    for (order) |step| {
        const b = behaviourOfOutput(outputs.getPtr(step.label).?) orelse continue;
        if (b == .publish and step.is_root) publishes = true;
    }
    for (running) |step| {
        const b = behaviourOfOutput(outputs.getPtr(step.label).?) orelse continue;
        if (b == .serve and running.len > 1) {
            var others: std.ArrayList([]const u8) = .empty;
            defer others.deinit(gpa);
            for (running) |o| if (o.label.ptr != step.label.ptr) try others.append(gpa, o.label);
            const joined = try std.mem.join(gpa, ", ", others.items);
            defer gpa.free(joined);
            diagnostic.report(diag, "{s} serves (its rule declares ServeInfo) and never finishes, so it runs alone; this run also has {s}", .{ step.label, joined });
            return error.ServeRunsAlone;
        }
    }
    if (dry_run and !publishes) {
        diagnostic.report(diag, "--dry-run applies to publish targets (their rule declares PublishInfo), and none of the selected targets is one", .{});
        return error.NothingToDryRun;
    }
}

pub const RunStep = struct {
    label: []const u8,
    is_root: bool,
};

pub fn runOrder(
    gpa: Allocator,
    roots: []const []const u8,
    deps: *const std.StringHashMapUnmanaged([]const []const u8),
    outputs: *const std.StringHashMapUnmanaged(ir.RuleOutput),
) ![]RunStep {
    var out: std.ArrayList(RunStep) = .empty;
    errdefer out.deinit(gpa);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(gpa);
    var root_set: std.StringHashMapUnmanaged(void) = .empty;
    defer root_set.deinit(gpa);
    for (roots) |r| try root_set.put(gpa, r, {});

    const Walk = struct {
        gpa: Allocator,
        deps: *const std.StringHashMapUnmanaged([]const []const u8),
        outputs: *const std.StringHashMapUnmanaged(ir.RuleOutput),
        seen: *std.StringHashMapUnmanaged(void),
        roots: *const std.StringHashMapUnmanaged(void),
        out: *std.ArrayList(RunStep),

        fn visit(w: *@This(), label: []const u8) !void {
            if ((try w.seen.getOrPut(w.gpa, label)).found_existing) return;
            if (w.deps.get(label)) |ds| {
                const sorted = try w.gpa.dupe([]const u8, ds);
                defer w.gpa.free(sorted);
                std.mem.sort([]const u8, sorted, {}, path_mod.lessThanStr);
                for (sorted) |d| try w.visit(d);
            }
            const ro = w.outputs.get(label) orelse return;
            const rs = ro.run_spec orelse return;
            if (rs.entrypoint.len == 0) return;
            try w.out.append(w.gpa, .{ .label = label, .is_root = w.roots.contains(label) });
        }
    };
    var w: Walk = .{ .gpa = gpa, .deps = deps, .outputs = outputs, .seen = &seen, .roots = &root_set, .out = &out };
    for (roots) |r| try w.visit(r);
    return out.toOwnedSlice(gpa);
}

fn runTargetStep(
    io: Io,
    gpa: Allocator,
    opts: RunOptions,
    state: *HermeticState,
    cas: *LocalCas,
    remote_ptr: ?*remote_exec.RemoteExecutor,
    label: []const u8,
    run_spec: ir.RunSpec,
    timeout_s: ?u64,
    ctx: ?scheduler_mod.StepContext,
) !RunResult {
    const label_copy = try gpa.dupe(u8, label);
    errdefer gpa.free(label_copy);
    const output = opts.step_output orelse .{ Io.File.stdout(), Io.File.stderr() };
    var tee = if (opts.build_events != null and !opts.capture_output) try TeeLog.open(io, gpa, opts.workspace_root, label, output) else null;
    errdefer if (tee) |*t| {
        _ = t.finish(io, gpa, false);
    };
    const tee_files: ?process_group.Tee = if (tee) |t| .{ .stdout = output[0], .stderr = output[1], .log = t.file } else null;
    var res = try runOne(io, gpa, opts, state, cas, remote_ptr, run_spec, timeout_s, false, tee_files, ctx);
    errdefer res.deinit(io, gpa);
    const exit_code = exitCodeOf(res.term);
    const failed = res.timed_out or exit_code != 0;
    const log = if (tee) |*t|
        t.finish(io, gpa, failed)
    else if (opts.capture_output and opts.build_events != null and failed)
        try saveRunOutput(io, gpa, opts.workspace_root, label, res.stdout, res.stderr)
    else
        null;
    tee = null;
    return .{
        .label = label_copy,
        .exit_code = exit_code,
        .stdout = @constCast(res.stdout.take().bytes),
        .stderr = @constCast(res.stderr.take().bytes),
        .timed_out = res.timed_out,
        .log = log,
    };
}

fn runOne(
    io: Io,
    gpa: Allocator,
    opts: RunOptions,
    state: *HermeticState,
    cas: *LocalCas,
    remote_ptr: ?*remote_exec.RemoteExecutor,
    run_spec: ir.RunSpec,
    timeout_s: ?u64,
    spool: bool,
    tee: ?process_group.Tee,
    ctx: ?scheduler_mod.StepContext,
) !process_group.CapturedResult {
    var run_parent = try openRunParent(io, opts.workspace_root);
    defer run_parent.close(io);
    var prep = try prepareRun(io, gpa, opts, state, cas, remote_ptr, run_spec, run_parent, ctx);
    defer prep.deinit(io, gpa);
    const stdio: process_group.Stdio = if (opts.capture_output) .capture else if (tee) |t| .{ .tee = t } else .inherit;
    return prep.exec(io, gpa, stdio, timeout_s, spool);
}

fn openRunParent(io: Io, ws_root: []const u8) !Io.Dir {
    var ws_dir = try Io.Dir.openDirAbsolute(io, ws_root, .{});
    defer ws_dir.close(io);
    try ws_dir.createDirPath(io, ".sindri/run");
    return ws_dir.openDir(io, ".sindri/run", .{ .iterate = true });
}

const PreparedRun = struct {
    run_parent: Io.Dir,
    name_buf: [64]u8,
    name_len: usize,
    run_abs: []u8,
    env: std.process.Environ.Map,
    argv: []const []const u8,
    argv0: ?[]u8,

    fn name(self: *const PreparedRun) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    fn exec(self: *PreparedRun, io: Io, gpa: Allocator, stdio: process_group.Stdio, timeout_s: ?u64, spool: bool) !process_group.CapturedResult {
        return process_group.runCaptured(io, gpa, .{
            .argv = self.argv,
            .cwd = self.run_abs,
            .environ_map = &self.env,
            .stdio = stdio,
            .timeout_s = timeout_s,
        }, if (spool) .{ .dir = self.run_parent } else null);
    }

    fn deinit(self: *PreparedRun, io: Io, gpa: Allocator) void {
        if (self.argv0) |p| gpa.free(p);
        gpa.free(self.argv);
        self.env.deinit();
        gpa.free(self.run_abs);
        executor_mod.cleanupSandboxDir(io, self.run_parent, self.name());
        self.* = undefined;
    }
};

fn prepareRun(
    io: Io,
    gpa: Allocator,
    opts: RunOptions,
    state: *HermeticState,
    cas: *LocalCas,
    remote_ptr: ?*remote_exec.RemoteExecutor,
    run_spec: ir.RunSpec,
    run_parent: Io.Dir,
    ctx: ?scheduler_mod.StepContext,
) !PreparedRun {
    const run_ids = try state.depsets.flatten(gpa, run_spec.input_depset);
    defer gpa.free(run_ids);
    const entries = try gpa.alloc(merkle.TreeEntry, run_ids.len);
    defer gpa.free(entries);
    if (ctx) |c| try c.treeEntries(run_ids, entries) else try state.artifacts.treeEntries(run_ids, entries);
    if (remote_ptr) |re| {
        const digests = try gpa.alloc(CasDigest, entries.len);
        defer gpa.free(digests);
        for (digests, entries) |*d, e| d.* = e.digest;
        try re.ensureBlobsInLocalCas(io, gpa, digests);
    }

    var run_tree = try merkle.buildTree(gpa, entries);
    defer run_tree.deinit();
    const run_root_digest = try run_tree.storeInto(io, cas);

    var name_buf: [64]u8 = undefined;
    const run_dir_name = LocalCas.nextTempName("run", &name_buf);
    try run_parent.createDir(io, run_dir_name, .default_dir);
    errdefer executor_mod.cleanupSandboxDir(io, run_parent, run_dir_name);

    {
        var run_dir = try run_parent.openDir(io, run_dir_name, .{ .iterate = true });
        defer run_dir.close(io);
        try executor_mod.materializeTree(io, gpa, cas, run_root_digest, run_dir, .{
            .read_only = false,
            .fresh_dest = true,
        });
    }

    const run_abs = try Io.Dir.path.join(gpa, &.{ opts.workspace_root, ".sindri", "run", run_dir_name });
    errdefer gpa.free(run_abs);
    var filtered_env = try filterPassThroughEnv(gpa, opts.host_env, run_spec.pass_through_env);
    errdefer filtered_env.deinit();
    try filtered_env.put("SINDRI_WORKSPACE_ROOT", opts.workspace_root);
    try filtered_env.put(store_dir.env_var, cas.store_path);
    if (opts.dry_run) try filtered_env.put("SINDRI_DRY_RUN", "1");
    const mounts = try state.toolchains.host.ensureMounts(io, gpa, run_spec.toolchains, run_spec.stores, opts.diagnostic);
    defer gpa.free(mounts);
    try toolchains_mod.applyEnv(gpa, &filtered_env, mounts, {}, struct {
        fn root(_: void, m: toolchains_mod.Mount, _: []u8) []const u8 {
            return m.root_abs;
        }
    }.root);
    const argv = try std.mem.concat(gpa, []const u8, &.{ run_spec.entrypoint, opts.extra_args });
    errdefer gpa.free(argv);
    const argv0 = try toolchains_mod.resolveArgv0(io, gpa, &filtered_env, run_abs, argv[0]);
    if (argv0) |p| argv[0] = p;

    var prep: PreparedRun = .{
        .run_parent = run_parent,
        .name_buf = undefined,
        .name_len = run_dir_name.len,
        .run_abs = run_abs,
        .env = filtered_env,
        .argv = argv,
        .argv0 = argv0,
    };
    @memcpy(prep.name_buf[0..run_dir_name.len], run_dir_name);
    return prep;
}

fn exitCodeOf(term: std.process.Child.Term) i32 {
    return switch (term) {
        .exited => |code| @intCast(code),
        .signal => |sig| -@as(i32, @intCast(@backingInt(sig))),
        else => -1,
    };
}

const PhaseProfile = profile_mod.BuildPhases;

fn profileSink(sink: profile_mod.Sink, execution: execution_platform.Selection) profile_mod.Sink {
    var out = sink;
    if (execution.platform()) |p| out.execution_platform = .{ .os = p.os, .arch = p.arch };
    return out;
}

const ToolchainSets = struct {
    gpa: Allocator,
    ws_config: *workspace_mod.WorkspaceConfig,
    host: *toolchains_mod.Set,
    remote: ?*toolchains_mod.Set,
    rule_scripts: *toolchains_mod.RuleScripts,
    execution: execution_platform.Selection,

    fn parseWorkspace(gpa: Allocator, ws_source: []const u8, diag: ?*Diagnostic) !*workspace_mod.WorkspaceConfig {
        const own = try gpa.create(workspace_mod.WorkspaceConfig);
        errdefer gpa.destroy(own);
        own.* = try workspace_mod.parseReporting(gpa, ws_source, diag);
        return own;
    }

    fn destroyWorkspace(gpa: Allocator, own: *workspace_mod.WorkspaceConfig) void {
        own.deinit();
        gpa.destroy(own);
    }

    fn init(
        io: Io,
        gpa: Allocator,
        ws_root: []const u8,
        cas: *LocalCas,
        own: *workspace_mod.WorkspaceConfig,
        store_plugin_paths: StorePluginPaths,
        is_remote: bool,
        remote_platform: ?toolchains_mod.Platform,
        target: toolchains_mod.Platform,
        diag: ?*Diagnostic,
    ) !ToolchainSets {
        errdefer destroyWorkspace(gpa, own);
        const executor: execution_platform.Executor = if (is_remote)
            .{ .remote = .{ .declared = own.execution_platforms, .flag = remote_platform } }
        else
            .local;
        const execution = try execution_platform.select(own.arena.allocator(), executor, target, diag);
        const plugin_module_paths = store_plugin_paths.stores;
        const plugins = try gpa.alloc(?toolchains_mod.PluginModule, own.plugins.len);
        defer gpa.free(plugins);
        for (own.plugins, plugins, 0..) |p, *dst, i| {
            const built: ?[]const u8 = if (i < store_plugin_paths.plugins.len) store_plugin_paths.plugins[i] else null;
            const file_path: ?[]const u8 = switch (p.module) {
                .path => |path| path,
                .label => built,
                .http => null,
            };
            const file_sha = if (file_path) |path| lockfileSha256(io, gpa, ws_root, path) else null;
            const sha = toolchains_mod.pluginModuleSha256(p.module, file_sha) orelse {
                dst.* = null;
                continue;
            };
            dst.* = .{ .module = if (p.module == .label) .{ .path = built.? } else p.module, .sha256 = sha };
        }
        const store_locks = try gpa.alloc([]const ?[32]u8, own.plugin_stores.len);
        @memset(store_locks, &.{});
        defer {
            for (store_locks) |l| gpa.free(l);
            gpa.free(store_locks);
        }
        const store_modules = try gpa.alloc(?[32]u8, own.plugin_stores.len);
        defer gpa.free(store_modules);
        for (own.plugin_stores, store_locks, store_modules, 0..) |ps, *l, *m, i| {
            const sums = try gpa.alloc(?[32]u8, ps.lockfiles.len);
            for (ps.lockfiles, sums) |path, *sum| sum.* = lockfileSha256(io, gpa, ws_root, path);
            l.* = sums;
            const module_path: ?[]const u8 = switch (ps.module) {
                .path => |path| path,
                .label => if (i < plugin_module_paths.len) plugin_module_paths[i] else null,
                .http => null,
            };
            m.* = if (module_path) |path| lockfileSha256(io, gpa, ws_root, path) else null;
        }
        const lockfiles: toolchains_mod.Lockfiles = .{
            .plugin_stores = store_locks,
            .plugin_modules = store_modules,
            .plugin_module_paths = plugin_module_paths,
            .plugins = plugins,
        };
        const rs = try gpa.create(toolchains_mod.RuleScripts);
        errdefer gpa.destroy(rs);
        rs.* = .{};
        const host = try gpa.create(toolchains_mod.Set);
        errdefer gpa.destroy(host);
        host.* = try toolchains_mod.Set.initWithLockfiles(gpa, own, toolchains_mod.Platform.host, lockfiles);
        errdefer host.deinit();
        var remote: ?*toolchains_mod.Set = null;
        if (is_remote) {
            const r = try gpa.create(toolchains_mod.Set);
            errdefer gpa.destroy(r);
            r.* = try toolchains_mod.Set.initWithLockfiles(gpa, own, execution.platform(), lockfiles);
            remote = r;
        }
        host.attach(ws_root, cas);
        host.attachRuleScripts(rs);
        if (remote) |r| {
            r.attach(ws_root, cas);
            r.attachRuleScripts(rs);
        }
        return .{ .gpa = gpa, .ws_config = own, .host = host, .remote = remote, .rule_scripts = rs, .execution = execution };
    }

    fn setRulesScripts(self: *ToolchainSets, ws_root: []const u8, scripts_abs: []const u8) !void {
        const next: toolchains_mod.RuleScripts = try .init(self.gpa, ws_root, scripts_abs);
        self.rule_scripts.deinit(self.gpa);
        self.rule_scripts.* = next;
    }

    fn lockfileSha256(io: Io, gpa: Allocator, ws_root: []const u8, rel: []const u8) ?[32]u8 {
        var dir = Io.Dir.openDirAbsolute(io, ws_root, .{}) catch return null;
        defer dir.close(io);
        const bytes = dir.readFileAlloc(io, rel, gpa, .limited(64 * 1024 * 1024)) catch return null;
        defer gpa.free(bytes);
        var h: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &h, .{});
        return h;
    }

    fn exec(self: *const ToolchainSets) *toolchains_mod.Set {
        return self.remote orelse self.host;
    }

    fn deinit(self: *ToolchainSets) void {
        self.rule_scripts.deinit(self.gpa);
        self.gpa.destroy(self.rule_scripts);
        if (self.remote) |r| {
            r.deinit();
            self.gpa.destroy(r);
        }
        self.host.deinit();
        self.gpa.destroy(self.host);
        destroyWorkspace(self.gpa, self.ws_config);
        self.* = undefined;
    }
};

fn sourcePath(a: Allocator, package: []const u8, src: []const u8) Allocator.Error![]u8 {
    return if (package.len == 0) a.dupe(u8, src) else std.fmt.allocPrint(a, "{s}/{s}", .{ package, src });
}

fn reachableSourcePaths(a: Allocator, target_map: *const std.StringHashMapUnmanaged(*const Target), roots: []const []const u8) Allocator.Error![]const []const u8 {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var stack: std.ArrayList([]const u8) = .empty;
    var paths: std.ArrayList([]const u8) = .empty;
    try stack.appendSlice(a, roots);
    while (stack.pop()) |label| {
        const gop = try seen.getOrPut(a, label);
        if (gop.found_existing) continue;
        const target = target_map.get(label) orelse continue;
        for (target.srcs) |src| try paths.append(a, try sourcePath(a, target.package, src));
        try stack.appendSlice(a, target.deps);
    }
    return paths.items;
}

const StorePluginPaths = struct {
    plugins: []const ?[]const u8 = &.{},
    stores: []const ?[]const u8 = &.{},
};

fn buildStorePlugins(io: Io, gpa: Allocator, a: Allocator, opts: BuildOptions, ws: *const workspace_mod.WorkspaceConfig) !StorePluginPaths {
    if (opts.building_store_plugins) return .{};
    var labels: std.ArrayList([]const u8) = .empty;
    for (ws.plugins) |p| {
        if (p.module != .label) continue;
        for (labels.items) |l| {
            if (std.mem.eql(u8, l, p.module.label)) break;
        } else try labels.append(a, p.module.label);
    }
    if (labels.items.len == 0) return .{};
    if (!opts.all_rules and onlyStorePluginLabels(opts.target_labels, labels.items)) return .{};
    var remote = opts.remote;
    if (remote.download_outputs == .minimal) remote.download_outputs = .toplevel;
    const built = try buildWasmModules(io, gpa, a, .{
        .workspace_root = opts.workspace_root,
        .store_root = opts.store_root,
        .rules = opts.rules,
        .target_labels = labels.items,
        .config = opts.config,
        .max_jobs = opts.max_jobs,
        .zig_bin = opts.zig_bin,
        .zig_search_path = opts.zig_search_path,
        .rule_compiler = opts.rule_compiler,
        .diagnostic = opts.diagnostic,
        .warn_writer = opts.warn_writer,
        .action_output = opts.action_output,
        .remote = remote,
        .trace = opts.trace,
        .building_store_plugins = true,
    });
    const builtPath = struct {
        fn of(ls: []const []const u8, bs: []const []const u8, module: workspace_mod.PluginModule) ?[]const u8 {
            if (module != .label) return null;
            for (ls, bs) |l, p| {
                if (std.mem.eql(u8, l, module.label)) return p;
            }
            return null;
        }
    }.of;
    const plugins = try a.alloc(?[]const u8, ws.plugins.len);
    for (ws.plugins, plugins) |p, *path| path.* = builtPath(labels.items, built, p.module);
    const stores = try a.alloc(?[]const u8, ws.plugin_stores.len);
    for (ws.plugin_stores, stores) |ps, *path| path.* = builtPath(labels.items, built, ps.module);
    return .{ .plugins = plugins, .stores = stores };
}

fn onlyStorePluginLabels(targets: []const []const u8, plugin_labels: []const []const u8) bool {
    if (targets.len == 0) return false;
    for (targets) |t| {
        const target = label_mod.Label.parseCanonical(t) catch return false;
        for (plugin_labels) |l| {
            const plugin_label = label_mod.Label.parseCanonical(l) catch continue;
            if (target.eql(plugin_label)) break;
        } else return false;
    }
    return true;
}

pub fn analyzeStores(io: Io, gpa: Allocator, a: Allocator, opts: BuildOptions) anyerror![]const ?ir.StoreDef {
    var cas = try LocalCas.openFor(io, gpa, opts.workspace_root, opts.store_root);
    defer cas.deinit(io);
    var ac = try ActionCache.open(io, gpa, cas.store_path);
    defer ac.deinit(io);
    var analysis = opts;
    analysis.analysis_only = true;
    analysis.building_store_plugins = true;
    analysis.tests_only = false;
    analysis.all_rules = false;
    analysis.remote = .{};
    analysis.run_steps = false;
    analysis.build_events = null;
    analysis.progress = null;
    analysis.profile = .{};
    var state = try executeHermeticPhase(io, gpa, analysis, &cas, &ac, null, null);
    defer state.deinit();
    const out = try a.alloc(?ir.StoreDef, opts.target_labels.len);
    for (opts.target_labels, out) |label, *def| {
        const canonical = try canonicalRootLabels(a, &.{label});
        const ro = state.rule_outputs.getPtr(canonical[0]) orelse return error.TargetNotFound;
        def.* = if (ro.store) |sd| .{ .plugin = try a.dupe(u8, sd.plugin), .lockfiles = try dupeStrings(a, sd.lockfiles) } else null;
    }
    return out;
}

fn dupeStrings(a: Allocator, items: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try a.alloc([]const u8, items.len);
    for (out, items) |*o, i| o.* = try a.dupe(u8, i);
    return out;
}

pub fn buildWasmModules(io: Io, gpa: Allocator, a: Allocator, opts: BuildOptions) anyerror![]const []const u8 {
    var summary = try buildTarget(io, gpa, opts);
    defer summary.deinit();
    const paths = try a.alloc([]const u8, opts.target_labels.len);
    for (opts.target_labels, paths) |l, *path| {
        const canonical = try label_mod.Label.parseCanonical(l);
        const root = for (summary.root_labels, 0..) |root_label, i| {
            if (canonical.eql(try label_mod.Label.parseCanonical(root_label))) break i;
        } else {
            diagnostic.report(opts.diagnostic, "{s} was not built", .{l});
            return error.PluginModuleMissing;
        };
        path.* = try wasmOutput(a, l, summary.root_outputs[root], opts.diagnostic);
    }
    return paths;
}

fn wasmOutput(a: Allocator, l: []const u8, outputs: []const []const u8, diag: ?*Diagnostic) ![]const u8 {
    var wasm: ?[]const u8 = null;
    for (outputs) |out| {
        if (!std.mem.endsWith(u8, out, ".wasm")) continue;
        if (wasm != null) {
            diagnostic.report(diag, "{s} has more than one .wasm output", .{l});
            return error.PluginModuleMissing;
        }
        wasm = out;
    }
    const out = wasm orelse {
        diagnostic.report(diag, "{s} has no .wasm output", .{l});
        return error.PluginModuleMissing;
    };
    return std.fmt.allocPrint(a, "sindri-out/{s}", .{out});
}

const HermeticState = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    root_labels: []const []const u8,
    depsets: DepsetStore,
    artifacts: ArtifactRegistry,
    rule_outputs: std.StringHashMapUnmanaged(ir.RuleOutput),
    stats: ScheduleStats,
    rule_stats: rule_cache.CacheStats,
    rules_compiled: usize = 0,
    toolchains: ToolchainSets,
    remote_cache: RemoteCacheCounters,
    target_deps: std.StringHashMapUnmanaged([]const []const u8),
    target_timeouts: std.StringHashMapUnmanaged(?u64),
    summary: keep_going_mod.Summary = .{},
    broken: std.StringHashMapUnmanaged(void) = .empty,
    incompatible: std.StringHashMapUnmanaged(void) = .empty,
    build_states: std.StringHashMapUnmanaged(test_report.BuildState) = .empty,
    test_attempts: std.StringHashMapUnmanaged(u32) = .empty,
    own_actions: std.StringHashMapUnmanaged([]const usize) = .empty,
    incompatible_steps: std.StringHashMapUnmanaged(void) = .empty,

    fn deinit(self: *HermeticState) void {
        self.own_actions.deinit(self.gpa);
        self.broken.deinit(self.gpa);
        self.incompatible.deinit(self.gpa);
        self.toolchains.deinit();
        self.target_deps.deinit(self.gpa);
        self.target_timeouts.deinit(self.gpa);
        var it = self.rule_outputs.valueIterator();
        while (it.next()) |ro| ro.deinit();
        self.rule_outputs.deinit(self.gpa);
        self.artifacts.deinit();
        self.depsets.deinit();
        self.arena.deinit();
        self.* = undefined;
    }
};

fn executeHermeticPhase(
    io: Io,
    gpa: Allocator,
    opts: BuildOptions,
    cas: *LocalCas,
    ac: *ActionCache,
    remote_ptr: ?*remote_exec.RemoteExecutor,
    cache: ?*cache_client.CacheClient,
) !HermeticState {
    var state: HermeticState = undefined;
    try executeHermeticPhaseWith(io, gpa, opts, cas, ac, remote_ptr, cache, null, &state);
    return state;
}

fn executeHermeticPhaseWith(
    io: Io,
    gpa: Allocator,
    opts: BuildOptions,
    cas: *LocalCas,
    ac: *ActionCache,
    remote_ptr: ?*remote_exec.RemoteExecutor,
    cache: ?*cache_client.CacheClient,
    steps: ?*Steps,
    out: *HermeticState,
) !void {
    var handed_over = false;
    const ws_path = try Io.Dir.path.join(gpa, &.{ opts.workspace_root, path_mod.workspace_filename });
    defer gpa.free(ws_path);
    const ws_source = try Io.Dir.cwd().readFileAlloc(io, ws_path, gpa, .limited(path_mod.max_kdl_bytes));
    defer gpa.free(ws_source);

    const own_ws = try ToolchainSets.parseWorkspace(gpa, ws_source, opts.diagnostic);
    var store_plugins_arena = std.heap.ArenaAllocator.init(gpa);
    defer store_plugins_arena.deinit();
    const store_plugin_paths = buildStorePlugins(io, gpa, store_plugins_arena.allocator(), opts, own_ws) catch |err| {
        ToolchainSets.destroyWorkspace(gpa, own_ws);
        return err;
    };
    var toolchains = try ToolchainSets.init(
        io,
        gpa,
        opts.workspace_root,
        cas,
        own_ws,
        store_plugin_paths,
        remote_ptr != null,
        opts.remote.platform,
        .{ .os = opts.config.os, .arch = opts.config.arch },
        opts.diagnostic,
    );
    errdefer if (!handed_over) toolchains.deinit();
    if (remote_ptr) |r| try r.setPlatformProperties(if (toolchains.execution.chosen) |c| c.properties else &.{});
    const ws_config: *const workspace_mod.WorkspaceConfig = toolchains.ws_config;

    if (opts.target_labels.len == 0 and !opts.all_rules) {
        diagnostic.report(opts.diagnostic, "no targets to build", .{});
        return error.NoTargets;
    }

    var prof: PhaseProfile = .{};
    if (opts.progress) |p| p.setPhase(.load, 0);
    const t_load = trace_mod.now(io);
    var loaded: ?graph_mod.ResolvedGraph = null;
    defer if (loaded) |*g| g.deinit();
    const resolved: *const graph_mod.ResolvedGraph = if (opts.preloaded_graph) |g| g else if (opts.target_labels.len == 0) blk: {
        loaded = .{ .arena = .init(gpa), .root = "", .roots = &.{}, .workspace_root = opts.workspace_root, .targets = &.{}, .parsed_packages = &.{} };
        break :blk &loaded.?;
    } else blk: {
        loaded = graph_mod.loadTargetGraphRootsWith(io, gpa, opts.workspace_root, opts.target_labels, opts.config, .{ .diagnostic = opts.diagnostic }) catch |err| {
            if (opts.trace) |t| t.span("load_graph", .phase, t_load, trace_mod.now(io), .{});
            return err;
        };
        break :blk &loaded.?;
    };
    prof.load_graph = trace_mod.now(io) - t_load;
    const t_analysis = trace_mod.now(io);
    if (opts.trace) |t| t.span("load_graph", .phase, t_load, t_analysis, .{});
    if (opts.progress) |p| p.setPhase(.analysis, 0);
    var analysis_traced = false;
    errdefer if (!analysis_traced) if (opts.trace) |t| t.span("analysis", .phase, t_analysis, trace_mod.now(io), .{});

    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer if (!handed_over) arena.deinit();
    const a = arena.allocator();

    const root_labels = try canonicalRootLabels(a, opts.target_labels);
    if (opts.build_events) |e| e.targetsSelected(root_labels);

    var depsets = DepsetStore.init(gpa);
    errdefer if (!handed_over) depsets.deinit();

    var artifacts = ArtifactRegistry.init(gpa);
    errdefer if (!handed_over) artifacts.deinit();

    var rule_outputs: std.StringHashMapUnmanaged(ir.RuleOutput) = .empty;
    errdefer if (!handed_over) {
        var it = rule_outputs.valueIterator();
        while (it.next()) |ro| ro.deinit();
        rule_outputs.deinit(gpa);
    };

    var target_map: std.StringHashMapUnmanaged(*const Target) = .empty;
    defer target_map.deinit(gpa);
    for (resolved.targets) |*t| {
        try target_map.put(gpa, t.label, t);
    }
    for (root_labels) |label| {
        if (!target_map.contains(label)) {
            diagnostic.report(opts.diagnostic, "target {s} not found", .{label});
            return error.TargetNotFound;
        }
    }

    var ws_dir = try Io.Dir.openDirAbsolute(io, opts.workspace_root, .{});
    defer ws_dir.close(io);
    var sources = try source_cache.SourceCache.load(io, gpa, ws_dir);
    defer sources.deinit();

    var own_rules = rules_source.Resolver.init(gpa, opts.workspace_root, cas.store_path, null);
    defer own_rules.deinit();
    const rules_root = try (opts.rules orelse &own_rules).root(io, ws_config, opts.diagnostic) orelse {
        diagnostic.report(
            opts.diagnostic,
            "WORKSPACE.kdl names no rules source; add a top-level `rules_dir \"<path>\"` node (the directory containing <rule>.zig files, relative to the workspace root or absolute) or a `rules {{ http_archive url=\"<url>\" sha256=\"<sha256>\" }}` block to {s}",
            .{ws_path},
        );
        return error.MissingRulesDir;
    };
    const rules_dir = rules_root.dir;
    const rules_dir_abs = try Io.Dir.path.resolve(gpa, &.{ opts.workspace_root, rules_dir });
    defer gpa.free(rules_dir_abs);
    const rule_scripts_abs = try rules_root.scriptsDir(gpa, opts.workspace_root);
    defer gpa.free(rule_scripts_abs);
    try toolchains.setRulesScripts(opts.workspace_root, rule_scripts_abs);
    var decls = try rule_decls.Cache.openRoot(io, gpa, opts.workspace_root, rules_root, opts.diagnostic);
    defer decls.deinit();

    var maybe_caching: ?caching_exec.CachingExecutor = null;
    if (remote_ptr == null) {
        if (cache) |client| {
            maybe_caching = .init(client, cas, ac, .{
                .upload = opts.remote.cache.upload,
                .platform = opts.remote.cache.platform orelse .host,
                .max_upload_blob_bytes = maxUploadBlobBytes(opts.remote.cache),
                .warn_writer = opts.warn_writer,
            });
        }
    }

    var host = try wasm_host.WasmHost.init(gpa);
    defer host.deinit();
    var engine = try rule_cache.RuleEngine.init(io, gpa, cas, &host);
    defer engine.deinit();
    engine.compiler = opts.rule_compiler;
    if (maybe_caching) |*c| engine.remote = remoteRules(c);
    engine.zig_bin = opts.zig_bin;
    engine.max_jobs = opts.max_jobs;
    engine.context_digest = try computeRuleContextDigest(io, gpa, opts, engine.rules_cache_dir, rules_root, rules_dir_abs);
    var overlay_tree: ?[]u8 = null;
    defer if (overlay_tree) |t| gpa.free(t);
    if (rules_root.overlay) |overlay| {
        overlay_tree = rules_source.composeOverlayTree(io, gpa, cas.store_path, rules_dir_abs, overlay) catch |err| {
            diagnostic.report(opts.diagnostic, "cannot compose the rules overlay {s} over the base rules in the store ({s})", .{ overlay.dir, @errorName(err) });
            return err;
        };
        engine.overlay_root = overlay_tree;
        engine.overlay_context_digest = try rules_source.overlayContextDigest(io, gpa, overlay, engine.context_digest);
    }
    const rule_paths_of: RulePaths = .{ .ws_root = opts.workspace_root, .rules_dir = rules_dir, .overlay = rules_root.overlay, .overlay_tree = overlay_tree };

    const external_dirs = try externals_mod.buildExternalDirs(a, ws_config);
    const target_platform: toolchains_mod.Platform = .{ .os = opts.config.os, .arch = opts.config.arch };

    var scheduled_nodes: std.ArrayList(scheduler_mod.ScheduledAction) = .empty;
    defer scheduled_nodes.deinit(gpa);

    var target_action_indices: std.StringHashMapUnmanaged([]const usize) = .empty;
    defer target_action_indices.deinit(gpa);
    var target_deps: std.StringHashMapUnmanaged([]const []const u8) = .empty;
    errdefer if (!handed_over) target_deps.deinit(gpa);
    var target_timeouts: std.StringHashMapUnmanaged(?u64) = .empty;
    errdefer if (!handed_over) target_timeouts.deinit(gpa);
    var own_actions: std.StringHashMapUnmanaged([]const usize) = .empty;
    errdefer if (!handed_over) own_actions.deinit(gpa);

    const EvalCtx = struct {
        io: Io,
        gpa: Allocator,
        arena: Allocator,
        ws_dir: Io.Dir,
        ws_root: []const u8,
        ws_config: *const workspace_mod.WorkspaceConfig,
        rules_dir: []const u8,
        rules_origin: []const u8,
        rule_paths: RulePaths,
        external_dirs: []const wasm_host.ExternalDir,
        cas: *LocalCas,
        sources: *source_cache.SourceCache,
        depsets: *DepsetStore,
        artifacts: *ArtifactRegistry,
        target_map: *const std.StringHashMapUnmanaged(*const Target),
        rule_outputs: *std.StringHashMapUnmanaged(ir.RuleOutput),
        scheduled: *std.ArrayList(scheduler_mod.ScheduledAction),
        target_action_indices: *std.StringHashMapUnmanaged([]const usize),
        engine: *rule_cache.RuleEngine,
        diag: ?*Diagnostic,
        prof: *PhaseProfile,
        trace: ?*trace_mod.Trace,
        progress: ?*progress_mod.Tree,
        toolchains: *ToolchainSets,
        target_deps: *std.StringHashMapUnmanaged([]const []const u8),
        target_timeouts: *std.StringHashMapUnmanaged(?u64),
        own_actions: *std.StringHashMapUnmanaged([]const usize),
        decls: *rule_decls.Cache,
        runs_target: bool,
        target_is_host: bool,

        fn registerStore(ctx: *@This(), target: *const Target, def: ir.StoreDef, src_digests: []const [32]u8) !void {
            const sums = try ctx.gpa.alloc([32]u8, def.lockfiles.len);
            defer ctx.gpa.free(sums);
            for (def.lockfiles, sums) |lockfile, *sum| {
                const i = for (target.srcs, 0..) |src, i| {
                    const rel = try sourcePath(ctx.gpa, target.package, src);
                    defer ctx.gpa.free(rel);
                    if (std.mem.eql(u8, rel, lockfile)) break i;
                } else {
                    diagnostic.report(ctx.diag, "rule for {s} defines a store with lock file {s}, which is not one of its srcs", .{ target.label, lockfile });
                    return error.InvalidRuleOutput;
                };
                sum.* = src_digests[i];
            }
            const store_def: toolchains_mod.StoreDefinition = .{ .plugin = def.plugin, .lockfiles = def.lockfiles, .lockfile_sha256s = sums };
            try ctx.toolchains.host.registerStore(ctx.io, target.label, store_def, ctx.diag);
            if (ctx.toolchains.remote) |r| try r.registerStore(ctx.io, target.label, store_def, ctx.diag);
        }

        fn checkStoreRequests(ctx: *@This(), target: *const Target, set: *toolchains_mod.Set, stores: []const ir.StoreRequest, toolchain_names: []const []const u8) !void {
            for (stores) |req| {
                var seen: std.StringHashMapUnmanaged(void) = .empty;
                defer seen.deinit(ctx.gpa);
                if (try ctx.reaches(&seen, target, req.label)) continue;
                diagnostic.report(ctx.diag, "rule for {s} requested store {s} as role '{s}', but {s} is not among its deps; a store comes through deps", .{ target.label, req.label, req.role, req.label });
                return error.UnknownStore;
            }
            try set.checkStores(ctx.io, stores, toolchain_names, target.label, ctx.diag);
        }

        fn reaches(ctx: *@This(), seen: *std.StringHashMapUnmanaged(void), from: *const Target, label: []const u8) Allocator.Error!bool {
            if (std.mem.eql(u8, from.label, label)) return true;
            for (from.deps) |dep| {
                if ((try seen.getOrPut(ctx.gpa, dep)).found_existing) continue;
                const t = ctx.target_map.get(dep) orelse continue;
                if (try ctx.reaches(seen, t, label)) return true;
            }
            return false;
        }

        fn evalTarget(ctx: *@This(), label: []const u8) anyerror!void {
            if (ctx.rule_outputs.contains(label)) return;
            const target = ctx.target_map.get(label) orelse return error.TargetNotFound;

            var dep_action_indices: std.ArrayList([]const usize) = .empty;
            defer dep_action_indices.deinit(ctx.gpa);
            var dep_providers: std.ArrayList(wasm_host.DepProviders) = .empty;
            defer dep_providers.deinit(ctx.gpa);

            for (target.deps) |dep_label| {
                try ctx.evalTarget(dep_label);
                if (ctx.target_action_indices.get(dep_label)) |idxs| {
                    if (idxs.len > 0) try dep_action_indices.append(ctx.gpa, idxs);
                }
                const dep_ro = ctx.rule_outputs.getPtr(dep_label).?;
                try dep_providers.append(ctx.gpa, .{
                    .label = dep_label,
                    .providers = dep_ro.providers,
                });
            }

            const t_ingest = trace_mod.now(ctx.io);
            const src_ids = try ctx.gpa.alloc(ArtifactId, target.srcs.len);
            defer ctx.gpa.free(src_ids);
            const src_digests = try ctx.gpa.alloc([32]u8, target.srcs.len);
            defer ctx.gpa.free(src_digests);
            for (target.srcs, 0..) |src, i| {
                const rel_path = try sourcePath(ctx.gpa, target.package, src);
                defer ctx.gpa.free(rel_path);

                const src_file = ctx.sources.ingestWithin(ctx.io, ctx.cas, ctx.ws_dir, rel_path) catch |err| switch (err) {
                    error.FileNotFound => {
                        diagnostic.report(ctx.diag, "source file {s} of {s} not found", .{ rel_path, target.label });
                        return error.SourceFileNotFound;
                    },
                    error.SourceOutsideWorkspace => {
                        diagnostic.report(ctx.diag, "source file {s} of {s} is outside the workspace", .{ rel_path, target.label });
                        return err;
                    },
                    else => return err,
                };
                const is_exec = path_mod.isExecutableMode(src_file.permissions);
                src_ids[i] = try ctx.artifacts.registerSource(rel_path, src_file.digest, is_exec);
                src_digests[i] = src_file.digest.hash;
            }
            const t_ingested = trace_mod.now(ctx.io);
            ctx.prof.ingest_srcs += t_ingested - t_ingest;
            if (ctx.trace) |t| t.span("ingest_srcs", .target, t_ingest, t_ingested, .{ .target = target.label });
            defer if (ctx.trace) |t| t.span(target.label, .target, t_ingest, trace_mod.now(ctx.io), .{ .target = target.label });

            var rule_out = try evaluateTargetRule(ctx, target, src_ids, dep_providers.items);
            errdefer rule_out.deinit();
            if (target.runs_on) |runs_on| rule_out.overrideExec(runs_on);
            const t_ext = trace_mod.now(ctx.io);
            defer {
                const t_ext_end = trace_mod.now(ctx.io);
                ctx.prof.externals += t_ext_end - t_ext;
                if (ctx.trace) |t| t.span("externals", .target, t_ext, t_ext_end, .{ .target = target.label });
            }
            try externals_mod.ensureRequested(
                ctx.io,
                ctx.gpa,
                ctx.ws_root,
                ctx.ws_config,
                ctx.cas,
                rule_out.externals,
                target.label,
                ctx.diag,
            );
            if (rule_out.store) |def| try ctx.registerStore(target, def, src_digests);
            for (rule_out.actions) |act| {
                if (act.exec == .target and !ctx.runs_target) continue;
                if (ctx.toolchains.remote != null) if (ctx.toolchains.execution.chosen) |c| {
                    try execution_platform.checkProperties(c, act.platform_properties, target.label, ctx.diag);
                };
                try ctx.toolchains.exec().check(act.toolchains, target.label, ctx.diag);
                try ctx.toolchains.exec().resolveRequested(ctx.io, ctx.sources, ctx.ws_dir, act.toolchains, target.label, ctx.diag);
                try ctx.checkStoreRequests(target, ctx.toolchains.exec(), act.stores, act.toolchains);
            }
            if (rule_out.run_spec) |rs| {
                if (rs.exec == .any or ctx.target_is_host) {
                    try ctx.toolchains.host.check(rs.toolchains, target.label, ctx.diag);
                    try ctx.toolchains.host.resolveRequested(ctx.io, ctx.sources, ctx.ws_dir, rs.toolchains, target.label, ctx.diag);
                    try ctx.checkStoreRequests(target, ctx.toolchains.host, rs.stores, rs.toolchains);
                }
            }

            const label_copy = try ctx.arena.dupe(u8, target.label);
            var my_indices: std.ArrayList(usize) = .empty;
            defer my_indices.deinit(ctx.gpa);

            const base_deps = try unionIndices(ctx.arena, ctx.gpa, dep_action_indices.items);
            const timeout_s = if (behaviourOfOutput(&rule_out) == .serve)
                ctx.ws_config.timeouts.resolveExplicit(target.rule, target.timeout)
            else
                ctx.ws_config.timeouts.resolve(target.rule, target.timeout);

            for (rule_out.actions, 0..) |act, act_i| {
                for (act.outputs) |out_path| {
                    _ = try ctx.artifacts.registerGenerated(out_path);
                }

                var act_deps: std.ArrayList(usize) = .empty;
                defer act_deps.deinit(ctx.gpa);
                try act_deps.appendSlice(ctx.gpa, base_deps);
                if (act_i > 0) {
                    try act_deps.append(ctx.gpa, my_indices.items[act_i - 1]);
                }
                const act_deps_owned = try ctx.arena.dupe(usize, act_deps.items);

                const node_id = try std.fmt.allocPrint(ctx.arena, "{s}#{d}", .{ label_copy, act_i });
                const idx = ctx.scheduled.items.len;
                try ctx.scheduled.append(ctx.gpa, .{
                    .id = node_id,
                    .action = act,
                    .depends_on = act_deps_owned,
                    .timeout_s = timeout_s,
                });
                try my_indices.append(ctx.gpa, idx);
            }

            const deps_copy = try ctx.arena.alloc([]const u8, target.deps.len);
            for (target.deps, deps_copy) |d, *dst| dst.* = try ctx.arena.dupe(u8, d);
            try ctx.target_deps.put(ctx.gpa, label_copy, deps_copy);
            try ctx.target_timeouts.put(ctx.gpa, label_copy, timeout_s);
            try ctx.own_actions.put(ctx.gpa, label_copy, try ctx.arena.dupe(usize, my_indices.items));
            const producing = if (my_indices.items.len == 0) base_deps else try ctx.arena.dupe(usize, my_indices.items);
            try ctx.target_action_indices.put(ctx.gpa, label_copy, producing);
            try ctx.rule_outputs.put(ctx.gpa, label_copy, rule_out);
            if (ctx.progress) |p| p.phaseStep();
        }
    };

    var eval_ctx = EvalCtx{
        .io = io,
        .gpa = gpa,
        .arena = a,
        .ws_dir = ws_dir,
        .ws_root = opts.workspace_root,
        .ws_config = ws_config,
        .rules_dir = rules_dir,
        .rules_origin = rules_root.origin,
        .rule_paths = rule_paths_of,
        .external_dirs = external_dirs,
        .cas = cas,
        .sources = &sources,
        .depsets = &depsets,
        .artifacts = &artifacts,
        .target_map = &target_map,
        .rule_outputs = &rule_outputs,
        .scheduled = &scheduled_nodes,
        .target_action_indices = &target_action_indices,
        .engine = &engine,
        .diag = opts.diagnostic,
        .prof = &prof,
        .trace = opts.trace,
        .progress = opts.progress,
        .toolchains = &toolchains,
        .target_deps = &target_deps,
        .target_timeouts = &target_timeouts,
        .own_actions = &own_actions,
        .decls = &decls,
        .runs_target = execution_platform.runsTarget(toolchains.execution, target_platform),
        .target_is_host = isHost(target_platform),
    };
    var built_roots = root_labels;
    if (opts.tests_only) {
        var tests: std.ArrayList([]const u8) = .empty;
        for (root_labels) |label| {
            const t = target_map.get(label) orelse return error.TargetNotFound;
            if (rule_decl.declares(try decls.get(io, t.rule, label, opts.diagnostic), rule_decl.test_info)) try tests.append(a, label);
        }
        built_roots = tests.items;
    }
    var rules_compiled: usize = 0;
    {
        const t_prefetch = trace_mod.now(io);
        const used_paths = try usedRulePaths(a, &target_map, built_roots, rule_paths_of);
        const rule_paths = if (opts.all_rules) try withAllRules(io, a, used_paths, rule_paths_of, rules_dir_abs, opts.diagnostic) else used_paths;
        try engine.prefetchRemote(rule_paths);
        const t_compile = trace_mod.now(io);
        if (opts.trace) |t| if (engine.remote != null) t.span("rule_prefetch", .phase, t_prefetch, t_compile, .{});
        try engine.compileRules(rule_paths);
        if (opts.all_rules) {
            for (rule_paths) |path| _ = engine.compileRule(path, opts.diagnostic) catch |err| {
                if (isCompileFailure(err)) if (rule_paths_of.overlayRuleOfPath(path)) |rule|
                    try wrapOverlayCompileDiagnostic(gpa, opts.diagnostic, rule_paths_of, rules_root.origin, &decls, rule, null);
                return err;
            };
            rules_compiled = rule_paths.len;
        }
        const t_done = trace_mod.now(io);
        if (opts.trace) |t| t.span("rule_compile_all", .phase, t_compile, t_done, .{});
        prof.rule_compile += t_done - t_prefetch;
    }
    {
        const t_prefetch = trace_mod.now(io);
        const src_paths = try reachableSourcePaths(a, &target_map, built_roots);
        try sources.prefetchWithin(io, cas, ws_dir, src_paths, opts.max_jobs orelse (std.Thread.getCpuCount() catch 4));
        const t_done = trace_mod.now(io);
        prof.ingest_srcs += t_done - t_prefetch;
        if (opts.trace) |t| t.span("ingest_srcs_all", .phase, t_prefetch, t_done, .{});
    }
    for (built_roots) |label| try eval_ctx.evalTarget(label);
    const nodes: []const scheduler_mod.ScheduledAction = scheduled_nodes.items;
    var test_attempts: std.StringHashMapUnmanaged(u32) = .empty;
    if (opts.tests_only) {
        for (built_roots) |label| {
            const t = target_map.get(label).?;
            try test_attempts.put(a, label, opts.flaky_attempts orelse ws_config.flaky_attempts.resolve(t.rule, t.flaky_attempts));
        }
        for (scheduled_nodes.items) |*node| node.attempts = test_attempts.get(scheduler_mod.actionTarget(node.id)) orelse 1;
    }
    engine.persist() catch {};
    sources.save(io, ws_dir) catch {};
    prof.analysis = trace_mod.now(io) - t_analysis;
    if (opts.trace) |t| t.span("analysis", .phase, t_analysis, t_analysis + prof.analysis, .{});
    analysis_traced = true;

    var incompatible_nodes: []const usize = &.{};
    var incompatible: execution_platform.Incompatible = .{};
    if (!eval_ctx.runs_target and !opts.analysis_only) {
        incompatible_nodes = try targetActions(a, nodes);
        if (incompatible_nodes.len > 0) incompatible.actions = try ownerTargets(a, nodes, incompatible_nodes);
    }
    if (opts.run_steps and !eval_ctx.target_is_host) {
        const order = try runOrder(gpa, built_roots, &target_deps, &rule_outputs);
        defer gpa.free(order);
        incompatible.run_steps = try targetRunSteps(a, order, &rule_outputs, incompatible.actions);
    }
    if (incompatible.any()) {
        if (!opts.skip_incompatible) {
            if (opts.diagnostic) |d| {
                var buf: Io.Writer.Allocating = .init(gpa);
                defer buf.deinit();
                try execution_platform.writeIncompatible(&buf.writer, incompatible, target_platform, toolchains.execution, toolchains_mod.Platform.host);
                d.set("{s}", .{buf.written()});
            }
            return error.IncompatibleActions;
        }
        if (opts.warn_writer) |w| {
            w.writeAll("warning: ") catch {};
            execution_platform.writeSkipNotice(w, incompatible, target_platform, toolchains.execution, toolchains_mod.Platform.host) catch {};
            w.flush() catch {};
        }
    }

    var incompatible_steps: std.StringHashMapUnmanaged(void) = .empty;
    for (incompatible.run_steps) |t| try incompatible_steps.put(a, t, {});

    out.* = .{
        .gpa = gpa,
        .arena = arena,
        .root_labels = built_roots,
        .depsets = depsets,
        .artifacts = artifacts,
        .rule_outputs = rule_outputs,
        .stats = .{},
        .rule_stats = engine.stats,
        .rules_compiled = rules_compiled,
        .toolchains = toolchains,
        .remote_cache = .{},
        .target_deps = target_deps,
        .target_timeouts = target_timeouts,
        .test_attempts = test_attempts,
        .own_actions = own_actions,
        .incompatible_steps = incompatible_steps,
    };
    handed_over = true;
    errdefer out.deinit();
    const sa = out.arena.allocator();

    for (incompatible.run_steps) |t| try out.incompatible.put(gpa, t, {});
    for (incompatible.actions) |t| try out.incompatible.put(gpa, t, {});
    if (opts.analysis_only) return;
    const action_count = scheduled_nodes.items.len;
    if (steps) |st| try st.plan(out, &scheduled_nodes, &target_action_indices);
    const all_nodes: []const scheduler_mod.ScheduledAction = scheduled_nodes.items;
    const action_nodes = all_nodes[0..action_count];

    var maybe_sb: ?executor_mod.SandboxExecutor = null;
    defer if (maybe_sb) |*sb| sb.deinit(io);
    var layered: ?caching_exec.Layered = null;

    const exec_iface: executor_mod.Executor = if (remote_ptr) |re|
        re.executor()
    else blk: {
        maybe_sb = try executor_mod.SandboxExecutor.init(io, gpa, opts.workspace_root, cas, ac);
        maybe_sb.?.warn_writer = opts.warn_writer;
        if (opts.remote.require_sandbox and action_count > 0) if (try maybe_sb.?.unsandboxedReason(io)) |reason| {
            if (opts.diagnostic) |d| d.set("SINDRI_REQUIRE_SANDBOX is set, but actions cannot run in the sandbox: {s}", .{reason});
            return error.SandboxUnavailable;
        };
        if (maybe_caching) |*c| {
            layered = c.over(maybe_sb.?.executor());
            break :blk layered.?.executor();
        }
        break :blk maybe_sb.?.executor();
    };

    var fanout: events_mod.Fanout = undefined;
    var sched = scheduler_mod.Scheduler.init(gpa, cas, ac, exec_iface, .{
        .max_jobs = opts.max_jobs,
        .skip_local_action_cache = (remote_ptr != null) or opts.remote.ci_mode,
        .local_action_cache_first = maybe_caching != null,
        .diagnostic = opts.diagnostic,
        .log_root = opts.workspace_root,
        .truncate_failure_output = !opts.remote.ci_mode,
        .toolchains = out.toolchains.exec(),
        .trace = opts.trace,
        .keep_going = opts.keep_going,
        .action_output = opts.action_output,
        .events = events_mod.combine(&fanout, if (opts.progress) |p| p.listener() else null, if (opts.build_events) |e| e.listener() else null),
        .remote_execution = remote_ptr != null,
        .child_progress = opts.progress,
        .incompatible = incompatible_nodes,
        .steps = if (steps) |st| st.hook() else null,
    });
    if (opts.progress) |p| p.setPhase(.execute, 0);
    const t_exec = trace_mod.now(io);
    var report = sched.run(io, all_nodes, &out.depsets, &out.artifacts) catch |err| {
        if (opts.trace) |t| t.span("execute", .phase, t_exec, trace_mod.now(io), .{});
        return err;
    };
    defer report.deinit();
    const outcomes = report.outcomes[0..action_count];
    prof.execute = trace_mod.now(io) - t_exec;
    const remote_cache: RemoteCacheCounters = if (maybe_caching) |*c| .{
        .hits = c.stats.remote_hits.load(.monotonic),
        .uploads = c.stats.uploads.load(.monotonic),
        .blobs_downloaded = c.client.stats.blobs_downloaded.load(.monotonic),
        .blobs_uploaded = c.client.stats.blobsUploaded(),
    } else .{};
    if (opts.trace) |t| t.span("execute", .phase, t_exec, t_exec + prof.execute, .{});
    if (opts.profile.enabled()) try profile_mod.emit(profileSink(opts.profile, out.toolchains.execution), profile_mod.BuildCounters{
        .targets = resolved.targets.len,
        .actions = action_count,
        .actions_executed = report.stats.executed,
        .action_cache_hits = report.stats.cache_hits,
        .actions_incompatible = report.stats.incompatible,
        .files_ingested = sources.ingested.count(),
        .files_hashed = sources.files_hashed,
        .rule_compile_hits = engine.stats.compile_hits,
        .rule_compile_misses = engine.stats.compile_misses,
        .rule_compile_remote_hits = engine.stats.compile_remote_hits,
        .rule_eval_hits = engine.stats.eval_hits,
        .rule_eval_misses = engine.stats.eval_misses,
        .module_compiles = engine.stats.module_compiles,
        .module_loads = engine.stats.module_loads,
        .remote_cache_hits = remote_cache.hits,
        .remote_cache_uploads = remote_cache.uploads,
        .remote_blobs_downloaded = remote_cache.blobs_downloaded,
        .remote_blobs_uploaded = remote_cache.blobs_uploaded,
    }, prof);

    if (report.stats.failed > 0 or report.stats.incompatible > 0) {
        const targets = try keep_going_mod.failedTargets(sa, action_nodes, outcomes);
        out.summary = .{
            .failed_actions = report.stats.failed,
            .skipped_actions = report.stats.skipped,
            .failed_targets = targets.failed,
            .skipped_targets = targets.skipped,
            .incompatible_actions = report.stats.incompatible,
            .incompatible_targets = targets.incompatible,
        };
        for (targets.failed) |t| try out.broken.put(gpa, t, {});
        for (targets.skipped) |t| try out.broken.put(gpa, t, {});
        for (targets.incompatible) |t| try out.incompatible.put(gpa, t, {});
    }

    if (opts.tests_only) out.build_states = try test_report.buildStates(sa, action_nodes, outcomes, report.failed_attempts[0..action_count]);
    out.stats = report.stats;
    out.rule_stats = engine.stats;
    out.remote_cache = remote_cache;
}

fn targetActions(arena: Allocator, nodes: []const scheduler_mod.ScheduledAction) Allocator.Error![]const usize {
    var out: std.ArrayList(usize) = .empty;
    for (nodes, 0..) |node, i| if (node.action.exec == .target) try out.append(arena, i);
    return out.items;
}

fn targetRunSteps(
    arena: Allocator,
    order: []const RunStep,
    outputs: *const std.StringHashMapUnmanaged(ir.RuleOutput),
    actions: []const []const u8,
) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (order) |step| {
        if (outputs.get(step.label).?.run_spec.?.exec != .target) continue;
        if (std.sort.binarySearch([]const u8, actions, step.label, orderStr) != null) continue;
        try out.append(arena, step.label);
    }
    std.mem.sort([]const u8, out.items, {}, path_mod.lessThanStr);
    return out.items;
}

fn orderStr(key: []const u8, item: []const u8) std.math.Order {
    return std.mem.order(u8, key, item);
}

fn isHost(p: toolchains_mod.Platform) bool {
    const host = toolchains_mod.Platform.host;
    return std.mem.eql(u8, p.os, host.os) and std.mem.eql(u8, p.arch, host.arch);
}

fn ownerTargets(arena: Allocator, nodes: []const scheduler_mod.ScheduledAction, indices: []const usize) Allocator.Error![]const []const u8 {
    var seen: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (indices) |i| try seen.put(arena, scheduler_mod.actionTarget(nodes[i].id), {});
    const labels = try arena.dupe([]const u8, seen.keys());
    std.mem.sort([]const u8, labels, {}, path_mod.lessThanStr);
    return labels;
}

fn canonicalRootLabels(arena: Allocator, raw_labels: []const []const u8) ![]const []const u8 {
    const out = try arena.alloc([]const u8, raw_labels.len);
    for (raw_labels, out) |raw, *dst| {
        const lbl = try label_mod.Label.parseCanonical(raw);
        dst.* = try lbl.formatAlloc(arena);
    }
    std.mem.sort([]const u8, out, {}, path_mod.lessThanStr);
    var unique: usize = 0;
    for (out) |l| {
        if (unique > 0 and std.mem.eql(u8, out[unique - 1], l)) continue;
        out[unique] = l;
        unique += 1;
    }
    return out[0..unique];
}

fn remoteRules(caching: *caching_exec.CachingExecutor) rule_cache.RemoteRules {
    const Adapter = struct {
        fn fetch(ctx: *anyopaque, io: Io, allocator: Allocator, key: rule_cache.Digest) Allocator.Error!?rule_cache.Digest {
            const c: *caching_exec.CachingExecutor = @ptrCast(@alignCast(ctx));
            return c.fetchOutput(io, allocator, key, rule_cache.remote_rule_output);
        }
        fn store(ctx: *anyopaque, io: Io, allocator: Allocator, key: rule_cache.Digest, wasm: rule_cache.Digest) void {
            const c: *caching_exec.CachingExecutor = @ptrCast(@alignCast(ctx));
            c.storeOutput(io, allocator, key, rule_cache.remote_rule_output, wasm);
        }
    };
    return .{ .ctx = caching, .fetchFn = Adapter.fetch, .storeFn = Adapter.store };
}

fn computeRuleContextDigest(
    io: Io,
    gpa: Allocator,
    opts: BuildOptions,
    version_cache: Io.Dir,
    rules_root: rules_source.Root,
    rules_dir_abs: []const u8,
) ![32]u8 {
    const zig_version = if (opts.rule_compiler != null)
        try gpa.dupe(u8, "")
    else
        try zig_version_mod.get(io, gpa, version_cache, opts.zig_bin, opts.zig_search_path, opts.diagnostic);
    defer gpa.free(zig_version);
    return rule_cache.computeRulesContextDigest(io, gpa, rules_dir_abs, zig_version) catch |err|
        return missingRulesDir(opts.diagnostic, rules_root, rules_dir_abs, err);
}

fn missingRulesDir(diag: ?*Diagnostic, rules_root: rules_source.Root, rules_dir_abs: []const u8, err: anyerror) anyerror {
    switch (err) {
        error.FileNotFound, error.NotDir => {
            diagnostic.report(diag, "rules directory '{s}' ({s}) is not a directory ({s})", .{ rules_root.dir, rules_root.origin, rules_dir_abs });
            return error.MissingRulesDir;
        },
        else => return err,
    }
}

fn isCompileFailure(err: anyerror) bool {
    return err == error.ZigCompileFailed;
}

fn isCompilerMissing(err: anyerror) bool {
    return err == error.ZigNotFound;
}

fn usedRulePaths(
    a: Allocator,
    target_map: *const std.StringHashMapUnmanaged(*const Target),
    roots: []const []const u8,
    paths_of: RulePaths,
) Allocator.Error![]const []const u8 {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var rules: std.StringArrayHashMapUnmanaged(void) = .empty;
    var stack: std.ArrayList([]const u8) = .empty;
    try stack.appendSlice(a, roots);
    while (stack.pop()) |label| {
        if ((try seen.getOrPut(a, label)).found_existing) continue;
        const target = target_map.get(label) orelse continue;
        try rules.put(a, target.rule, {});
        try stack.appendSlice(a, target.deps);
    }
    const paths = try a.alloc([]const u8, rules.count());
    for (rules.keys(), paths) |rule, *path| {
        path.* = try paths_of.abs(a, rule);
    }
    return paths;
}

fn withAllRules(
    io: Io,
    a: Allocator,
    used: []const []const u8,
    paths_of: RulePaths,
    rules_dir_abs: []const u8,
    diag: ?*Diagnostic,
) ![]const []const u8 {
    var dir = Io.Dir.openDirAbsolute(io, rules_dir_abs, .{ .iterate = true }) catch |err| {
        diagnostic.report(diag, "--all-rules: cannot list the rules directory {s}: {s}", .{ rules_dir_abs, @errorName(err) });
        return err;
    };
    defer dir.close(io);
    var paths: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (used) |path| try paths.put(a, path, {});
    for (try rules_source.ruleNames(io, a, dir)) |rule| try paths.put(a, try paths_of.abs(a, rule), {});
    if (paths_of.overlay) |o| for (o.rules) |rule| try paths.put(a, try paths_of.abs(a, rule), {});
    const sorted = try a.dupe([]const u8, paths.keys());
    std.mem.sort([]const u8, sorted, {}, path_mod.lessThanStr);
    return sorted;
}

const RulePaths = struct {
    ws_root: []const u8,
    rules_dir: []const u8,
    overlay: ?rules_source.Overlay = null,
    overlay_tree: ?[]const u8 = null,

    fn overlayRule(self: RulePaths, rule: []const u8) bool {
        const o = self.overlay orelse return false;
        return self.overlay_tree != null and o.has(rule);
    }

    fn overlayRuleOfPath(self: RulePaths, path: []const u8) ?[]const u8 {
        const tree = self.overlay_tree orelse return null;
        if (path.len <= tree.len + 1 or !std.mem.startsWith(u8, path, tree) or path[tree.len] != '/') return null;
        return rule_file.split(path[tree.len + 1 ..]);
    }

    fn abs(self: RulePaths, a: Allocator, rule: []const u8) Allocator.Error![]u8 {
        if (self.overlayRule(rule)) return std.fmt.allocPrint(a, "{s}/{s}{s}", .{ self.overlay_tree.?, rule, rule_file.extension });
        const rel = try ruleSourceRel(a, self.rules_dir, rule);
        defer a.free(rel);
        return Io.Dir.path.resolve(a, &.{ self.ws_root, rel });
    }
};

pub fn ruleSourceRel(allocator: Allocator, rules_dir: []const u8, rule: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(allocator, "{s}/{s}{s}", .{ rules_dir, rule, rule_file.extension });
}

fn collectDepDepsetIds(allocator: Allocator, deps: []const wasm_host.DepProviders) ![]DepsetId {
    var ids: std.ArrayList(DepsetId) = .empty;
    errdefer ids.deinit(allocator);
    for (deps) |dep| {
        for (dep.providers) |p| {
            for (p.fields) |f| switch (f.value) {
                .depset => |id| try ids.append(allocator, id),
                else => {},
            };
        }
    }
    std.mem.sort(DepsetId, ids.items, {}, std.sort.asc(DepsetId));
    var unique: usize = 0;
    for (ids.items) |id| {
        if (unique > 0 and ids.items[unique - 1] == id) continue;
        ids.items[unique] = id;
        unique += 1;
    }
    ids.shrinkRetainingCapacity(unique);
    return ids.toOwnedSlice(allocator);
}

fn buildDepsetFiles(
    arena: Allocator,
    depsets: *const DepsetStore,
    artifacts: *const ArtifactRegistry,
    deps: []const wasm_host.DepProviders,
) ![]wasm_host.DepsetFiles {
    const ids = try collectDepDepsetIds(arena, deps);
    const out = try arena.alloc(wasm_host.DepsetFiles, ids.len);
    for (ids, 0..) |id, i| {
        const flat = try depsets.flatten(arena, id);
        const paths = try arena.alloc([]const u8, flat.len);
        for (flat, 0..) |aid, j| {
            const entry = artifacts.get(aid) orelse return error.MissingArtifact;
            paths[j] = entry.exec_path;
        }
        out[i] = .{ .id = id, .paths = paths };
    }
    return out;
}

pub fn ruleInputFor(
    target: *const Target,
    src_ids: []const ArtifactId,
    dep_providers: []const wasm_host.DepProviders,
    external_dirs: []const wasm_host.ExternalDir,
    depset_files: []const wasm_host.DepsetFiles,
) wasm_host.RuleInput {
    return .{
        .label = target.label,
        .package = target.package,
        .name = target.name,
        .rule = target.rule,
        .srcs = target.srcs,
        .src_artifact_ids = src_ids,
        .deps = dep_providers,
        .attrs = target.attrs,
        .externals = external_dirs,
        .depset_files = depset_files,
    };
}

fn evaluateTargetRule(
    ctx: anytype,
    target: *const Target,
    src_ids: []const ArtifactId,
    dep_providers: []const wasm_host.DepProviders,
) !ir.RuleOutput {
    const source_rel = try ruleSourceRel(ctx.gpa, ctx.rules_dir, target.rule);
    defer ctx.gpa.free(source_rel);
    const source_abs = try ctx.rule_paths.abs(ctx.gpa, target.rule);
    defer ctx.gpa.free(source_abs);
    Io.Dir.accessAbsolute(ctx.io, source_abs, .{}) catch {
        const shown = if (std.mem.startsWith(u8, ctx.rules_dir, "..")) source_abs else source_rel;
        diagnostic.report(
            ctx.diag,
            "no rule '{s}' for target {s}: {s} not found ({s}: {s})",
            .{ target.rule, target.label, shown, ctx.rules_origin, ctx.rules_dir },
        );
        return error.UnknownRule;
    };

    var input_arena = std.heap.ArenaAllocator.init(ctx.gpa);
    defer input_arena.deinit();
    const t_depsets = trace_mod.now(ctx.io);
    const depset_files = try buildDepsetFiles(input_arena.allocator(), ctx.depsets, ctx.artifacts, dep_providers);
    const t_compile = trace_mod.now(ctx.io);
    ctx.prof.depset_files += t_compile - t_depsets;
    if (ctx.trace) |t| t.span("depset_files", .target, t_depsets, t_compile, .{ .target = target.label });

    const wasm_digest = ctx.engine.compileRule(source_abs, ctx.diag) catch |err| {
        if (isCompileFailure(err) and ctx.rule_paths.overlayRule(target.rule)) {
            try wrapOverlayCompileDiagnostic(ctx.gpa, ctx.diag, ctx.rule_paths, ctx.rules_origin, ctx.decls, target.rule, target.label);
        } else if (!isCompilerMissing(err)) wrapRuleDiagnostic(ctx.diag, err, target);
        return err;
    };
    const t_eval = trace_mod.now(ctx.io);
    ctx.prof.rule_compile += t_eval - t_compile;
    if (ctx.trace) |t| t.span("rule_compile", .target, t_compile, t_eval, .{ .target = target.label });
    defer {
        const t_evaluated = trace_mod.now(ctx.io);
        ctx.prof.rule_eval += t_evaluated - t_eval;
        if (ctx.trace) |t| t.span("rule_eval", .target, t_eval, t_evaluated, .{ .target = target.label });
    }
    const input = ruleInputFor(target, src_ids, dep_providers, ctx.external_dirs, depset_files);
    var out = ctx.engine.evaluateRule(wasm_digest, input, ctx.depsets, ctx.artifacts, ctx.diag) catch |err| {
        wrapRuleDiagnostic(ctx.diag, err, target);
        return err;
    };
    errdefer out.deinit();
    try checkDeclaredProviders(ctx, target, &out);
    return out;
}

fn checkDeclaredProviders(ctx: anytype, target: *const Target, out: *const ir.RuleOutput) !void {
    const declared = try ctx.decls.get(ctx.io, target.rule, target.label, ctx.diag);
    const diff = rule_decl.firstDifference(ir.Provider, declared, out.providers) orelse return;
    diagnostic.report(
        ctx.diag,
        "rule '{s}' for {s}: its result {s} provider {s}, which the rule's `" ++ rule_decl.declaration ++ "` {s}",
        .{ target.rule, target.label, if (diff.declared) "lacks" else "carries", diff.name, if (diff.declared) "lists" else "does not list" },
    );
    return error.InvalidRuleOutput;
}

fn wrapOverlayCompileDiagnostic(
    gpa: Allocator,
    diag: ?*Diagnostic,
    paths_of: RulePaths,
    origin: []const u8,
    decls: *const rule_decls.Cache,
    rule: []const u8,
    label: ?[]const u8,
) Allocator.Error!void {
    const d = diag orelse return;
    const overlay = paths_of.overlay.?;
    const protocol = decls.protocol;
    const inner = try overlayPathsShown(gpa, d.get() orelse "zig failed", paths_of.overlay_tree.?, overlay.dir);
    defer gpa.free(inner);
    var protocol_buf: [32]u8 = undefined;
    const speaks = if (protocol) |p| std.fmt.bufPrint(&protocol_buf, ", rule protocol {d}", .{p}) catch "" else "";
    var for_buf: [512]u8 = undefined;
    const for_label = if (label) |l| std.fmt.bufPrint(&for_buf, " for {s}", .{l}) catch "" else "";
    d.set("overlay rule '{s}' ({s}/{s}.zig){s} does not compile against the Zig rule library of the base rules ({s}{s}): update the overlay rule for the base, or pin base rules it supports\n{s}", .{ rule, overlay.dir, rule, for_label, origin, speaks, inner });
}

fn overlayPathsShown(gpa: Allocator, message: []const u8, tree: []const u8, shown: []const u8) Allocator.Error![]u8 {
    const tree_name = Io.Dir.path.basenamePosix(tree);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var rest = message;
    while (std.mem.find(u8, rest, tree_name)) |at| {
        var start = at;
        while (start > 0 and !std.ascii.isWhitespace(rest[start - 1])) start -= 1;
        try out.appendSlice(gpa, rest[0..start]);
        try out.appendSlice(gpa, shown);
        rest = rest[at + tree_name.len ..];
    }
    try out.appendSlice(gpa, rest);
    return out.toOwnedSlice(gpa);
}

test "overlayPathsShown rewrites absolute and relative paths into the composed tree to the overlay directory" {
    const gpa = std.testing.allocator;
    const got = try overlayPathsShown(gpa, "zig failed to compile /s/rules/overlay-ab/x.zig:\n../../s/rules/overlay-ab/x.zig:2:3: error: expected type\nok", "/s/rules/overlay-ab", "tools/rules");
    defer gpa.free(got);
    try std.testing.expectEqualStrings("zig failed to compile tools/rules/x.zig:\ntools/rules/x.zig:2:3: error: expected type\nok", got);
}

fn wrapRuleDiagnostic(diag: ?*Diagnostic, err: anyerror, target: *const Target) void {
    const d = diag orelse return;
    const inner = d.get() orelse @errorName(err);
    if (err == error.RuleFailed) {
        d.set("rule '{s}' failed for {s}: {s}", .{ target.rule, target.label, inner });
    } else {
        d.set("rule '{s}' for {s}: {s}", .{ target.rule, target.label, inner });
    }
}

test "checkBehaviours: a serve target runs alone and --dry-run needs a publish target" {
    const gpa = std.testing.allocator;
    var outputs: std.StringHashMapUnmanaged(ir.RuleOutput) = .empty;
    defer outputs.deinit(gpa);
    const out = struct {
        fn f(providers: []const ir.Provider) ir.RuleOutput {
            return .{ .arena = undefined, .actions = &.{}, .run_spec = null, .providers = providers };
        }
    }.f;
    try outputs.put(gpa, "//a:dev", out(&.{ .{ .name = "DefaultInfo", .fields = &.{} }, .{ .name = "ServeInfo", .fields = &.{} } }));
    try outputs.put(gpa, "//a:publish", out(&.{ .{ .name = "DefaultInfo", .fields = &.{} }, .{ .name = "PublishInfo", .fields = &.{} } }));
    try outputs.put(gpa, "//a:gen", out(&.{.{ .name = "DefaultInfo", .fields = &.{} }}));
    var diag = Diagnostic.init(gpa);
    defer diag.deinit();

    const dev_alone = [_]RunStep{.{ .label = "//a:dev", .is_root = true }};
    try checkBehaviours(gpa, &dev_alone, &dev_alone, &outputs, false, &diag);
    const gen_dev = [_]RunStep{ .{ .label = "//a:gen", .is_root = false }, .{ .label = "//a:dev", .is_root = true } };
    try std.testing.expectError(error.ServeRunsAlone, checkBehaviours(gpa, &gen_dev, &gen_dev, &outputs, false, &diag));
    try std.testing.expectEqualStrings("//a:dev serves (its rule declares ServeInfo) and never finishes, so it runs alone; this run also has //a:gen", diag.get().?);
    try checkBehaviours(gpa, &gen_dev, gen_dev[1..], &outputs, false, &diag);

    const gen_publish = [_]RunStep{ .{ .label = "//a:gen", .is_root = true }, .{ .label = "//a:publish", .is_root = true } };
    try checkBehaviours(gpa, &gen_publish, &gen_publish, &outputs, true, &diag);
    try checkBehaviours(gpa, &gen_publish, gen_publish[0..1], &outputs, true, &diag);
    const publish_gen = [_]RunStep{ .{ .label = "//a:publish", .is_root = false }, .{ .label = "//a:gen", .is_root = true } };
    try std.testing.expectError(error.NothingToDryRun, checkBehaviours(gpa, &publish_gen, &publish_gen, &outputs, true, &diag));
    try std.testing.expectError(error.NothingToDryRun, checkBehaviours(gpa, publish_gen[1..], publish_gen[1..], &outputs, true, &diag));
}

test "filterPassThroughEnv allows exact names and AWS_* wildcards while blocking others" {
    const gpa = std.testing.allocator;
    var host = std.process.Environ.Map.init(gpa);
    defer host.deinit();

    try host.put("PULUMI_ACCESS_TOKEN", "pul-secret");
    try host.put("AWS_ACCESS_KEY_ID", "AKIA123");
    try host.put("AWS_REGION", "us-east-1");
    try host.put("UNRELATED_SECRET", "must-not-leak");
    try host.put("HOME", "/Users/dev");

    var filtered = try filterPassThroughEnv(gpa, &host, &.{ "PULUMI_ACCESS_TOKEN", "AWS_*" });
    defer filtered.deinit();

    try std.testing.expectEqualStrings("pul-secret", filtered.get("PULUMI_ACCESS_TOKEN").?);
    try std.testing.expectEqualStrings("AKIA123", filtered.get("AWS_ACCESS_KEY_ID").?);
    try std.testing.expectEqualStrings("us-east-1", filtered.get("AWS_REGION").?);
    try std.testing.expect(filtered.get("UNRELATED_SECRET") == null);
    try std.testing.expect(filtered.get("HOME") == null);
}

test "filterPassThroughEnv passes the remote cache token only to a step that names it" {
    const gpa = std.testing.allocator;
    var host = std.process.Environ.Map.init(gpa);
    defer host.deinit();

    try host.put("SINDRI_REMOTE_CACHE_TOKEN", "drp-secret");
    try host.put("SINDRI_REMOTE_CACHE", "https://cache.example");
    try host.put("ZIG_GLOBAL_CACHE_DIR", "/cache/zig");

    var wildcard = try filterPassThroughEnv(gpa, &host, &.{ "SINDRI_*", "ZIG_*", "*" });
    defer wildcard.deinit();
    try std.testing.expect(wildcard.get("SINDRI_REMOTE_CACHE_TOKEN") == null);
    try std.testing.expectEqualStrings("https://cache.example", wildcard.get("SINDRI_REMOTE_CACHE").?);
    try std.testing.expectEqualStrings("/cache/zig", wildcard.get("ZIG_GLOBAL_CACHE_DIR").?);

    var single_char = try filterPassThroughEnv(gpa, &host, &.{"SINDRI_REMOTE_CACHE_TOKE?"});
    defer single_char.deinit();
    try std.testing.expect(single_char.get("SINDRI_REMOTE_CACHE_TOKEN") == null);

    var named = try filterPassThroughEnv(gpa, &host, &.{ "SINDRI_*", "SINDRI_REMOTE_CACHE_TOKEN" });
    defer named.deinit();
    try std.testing.expectEqualStrings("drp-secret", named.get("SINDRI_REMOTE_CACHE_TOKEN").?);
}

test "pass_through_env patterns match names containing * the way build globs do" {
    try std.testing.expect(matchesAnyEnvPattern("*ax", &.{"*x"}));
    try std.testing.expect(matchesAnyEnvPattern("A*B", &.{"A?B"}));
    try std.testing.expect(!matchesAnyEnvPattern("*ay", &.{"*x"}));
}

test "target tags and runs_on never reach the rule input JSON nor the eval memoization key" {
    const gpa = std.testing.allocator;
    const attrs = [_]build_file.AttrEntry{.{ .key = "cmd", .value = .{ .string = "echo hi" } }};
    const base: Target = .{
        .label = "//pkg:x",
        .package = "pkg",
        .name = "x",
        .rule = "genrule",
        .srcs = &.{"a.txt"},
        .deps = &.{},
        .attrs = &attrs,
        .tags = &.{"fast"},
    };
    var retagged = base;
    retagged.tags = &.{ "slow", "integration" };
    var untagged = base;
    untagged.tags = &.{};
    var native = base;
    native.runs_on = .target;

    const ids = [_]ArtifactId{7};
    const exts = [_]wasm_host.ExternalDir{.{ .name = "tool", .dir = ".sindri/ext/tool" }};
    var jsons: [4][]u8 = undefined;
    for ([_]*const Target{ &base, &retagged, &untagged, &native }, &jsons) |t, *j| {
        j.* = try ruleInputFor(t, &ids, &.{}, &exts, &.{}).toJsonAlloc(gpa);
    }
    defer for (jsons) |j| gpa.free(j);

    try std.testing.expectEqualStrings(jsons[0], jsons[1]);
    try std.testing.expectEqualStrings(jsons[0], jsons[2]);
    try std.testing.expectEqualStrings(jsons[0], jsons[3]);
    try std.testing.expect(std.mem.find(u8, jsons[0], "fast") == null);
    try std.testing.expect(std.mem.find(u8, jsons[0], "echo hi") != null);
    const wasm_digest = digest_mod.Digest.fromBytes("rule.wasm");
    try std.testing.expectEqualSlices(
        u8,
        &rule_cache.computeEvalCacheKey(wasm_digest, jsons[0]),
        &rule_cache.computeEvalCacheKey(wasm_digest, jsons[1]),
    );
}

test "unionIndices merges sorted lists without duplicates, reusing a list that covers the union" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const gpa = std.testing.allocator;
    try std.testing.expectEqualSlices(usize, &.{}, try unionIndices(arena, gpa, &.{}));
    const one: []const usize = &.{ 2, 5 };
    try std.testing.expectEqual(one.ptr, (try unionIndices(arena, gpa, &.{one})).ptr);
    try std.testing.expectEqual(one.ptr, (try unionIndices(arena, gpa, &.{ &.{5}, one, one, &.{2} })).ptr);
    try std.testing.expectEqualSlices(usize, &.{ 1, 2, 3, 5, 8 }, try unionIndices(arena, gpa, &.{ &.{ 3, 8 }, one, &.{ 1, 2, 5 } }));
}

test "analysis gives every action and the run spec the target's runs_on, else the rule's exec" {
    const wat_fixture = @import("../rule_host/wat_fixture.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    try tmp.dir.writeFile(io, .{ .sub_path = "WORKSPACE.kdl", .data = "workspace \"exec-fixture\"\nrules_dir \"rules\"\n" });
    try wat_fixture.writeRuleProtocol(io, tmp.dir, "rules");
    try tmp.dir.writeFile(io, .{ .sub_path = "rules/native.zig", .data = comptime wat_fixture.declared("\"DefaultInfo\"", "{\"depsets\":[{\"direct\":[],\"generated\":[],\"transitive\":[]}]," ++
        "\"actions\":[{\"argv\":[\"/bin/sh\",\"-c\",\"true\"],\"env\":[{\"key\":\"PATH\",\"value\":\"/usr/bin:/bin\"}],\"input_depset\":0,\"outputs\":[],\"exec\":\"target\"}]," ++
        "\"run_spec\":{\"entrypoint\":[\"true\"],\"input_depset\":0,\"exec\":\"target\"}," ++
        "\"providers\":[{\"name\":\"DefaultInfo\",\"fields\":[]}]}") });
    try tmp.dir.createDirPath(io, "pkg");
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/BUILD.kdl", .data =
        \\native "from_rule"
        \\native "overridden" {
        \\    runs_on "any"
        \\}
        \\
    });

    var cfg = BuildConfig.init(gpa, toolchains_mod.Platform.host.os, toolchains_mod.Platform.host.arch);
    defer cfg.deinit();
    var rules_compiler: wat_fixture.TemplateCompiler = .{};
    var warn_buf: Io.Writer.Allocating = .init(gpa);
    defer warn_buf.deinit();

    var cas = try LocalCas.openFor(io, gpa, root, null);
    defer cas.deinit(io);
    var ac = try ActionCache.open(io, gpa, cas.store_path);
    defer ac.deinit(io);
    var state = try executeHermeticPhase(io, gpa, .{
        .workspace_root = root,
        .target_labels = &.{ "//pkg:from_rule", "//pkg:overridden" },
        .config = &cfg,
        .rule_compiler = rules_compiler.compiler(),
        .warn_writer = &warn_buf.writer,
    }, &cas, &ac, null, null);
    defer state.deinit();

    const from_rule = state.rule_outputs.get("//pkg:from_rule").?;
    try std.testing.expectEqual(ir.Exec.target, from_rule.actions[0].exec);
    try std.testing.expectEqual(ir.Exec.target, from_rule.run_spec.?.exec);
    const overridden = state.rule_outputs.get("//pkg:overridden").?;
    try std.testing.expectEqual(ir.Exec.any, overridden.actions[0].exec);
    try std.testing.expectEqual(ir.Exec.any, overridden.run_spec.?.exec);
}

test "computeRuleContextDigest asks zig for its version and reports a missing zig" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "rules");
    try tmp.dir.writeFile(io, .{ .sub_path = "fake-zig", .data = "#!/bin/sh\necho 1.0\n", .flags = .{ .permissions = .executable_file } });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const rules_abs = try Io.Dir.path.join(gpa, &.{ root, "rules" });
    defer gpa.free(rules_abs);
    const fake = try Io.Dir.path.join(gpa, &.{ root, "fake-zig" });
    defer gpa.free(fake);
    var diag = Diagnostic.init(gpa);
    defer diag.deinit();
    const ok: BuildOptions = .{ .workspace_root = root, .target_labels = &.{}, .config = undefined, .zig_bin = fake, .diagnostic = &diag };
    _ = try computeRuleContextDigest(io, gpa, ok, tmp.dir, .{ .dir = "rules", .origin = "test" }, rules_abs);
    var missing = ok;
    missing.zig_bin = "/nonexistent/sindri-test/zig";
    try std.testing.expectError(error.ZigNotFound, computeRuleContextDigest(io, gpa, missing, tmp.dir, .{ .dir = "rules", .origin = "test" }, rules_abs));
    try std.testing.expectEqualStrings(rule_cache.zig_not_found_message ++ " (tried `/nonexistent/sindri-test/zig`)", diag.get().?);
}

test "onlyStorePluginLabels holds only when every target is one of the store plugins' labels" {
    const plugins = [_][]const u8{ "//tools/go:wasm", "//tools/rust" };
    try std.testing.expect(onlyStorePluginLabels(&.{"//tools/go:wasm"}, &plugins));
    try std.testing.expect(onlyStorePluginLabels(&.{ "//tools/rust:rust", "//tools/go:wasm" }, &plugins));
    try std.testing.expect(!onlyStorePluginLabels(&.{ "//tools/go:wasm", "//app:bin" }, &plugins));
    try std.testing.expect(!onlyStorePluginLabels(&.{"//tools/..."}, &plugins));
    try std.testing.expect(!onlyStorePluginLabels(&.{}, &plugins));
}
