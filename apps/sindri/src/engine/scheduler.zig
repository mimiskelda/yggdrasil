const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const digest_mod = @import("../cas/digest.zig");
const local_cas = @import("../cas/local_cas.zig");
const merkle = @import("../cas/merkle.zig");
const action_cache = @import("../cas/action_cache.zig");
const depset_mod = @import("../depset/depset.zig");
const ir = @import("ir.zig");
const executor_mod = @import("executor.zig");
const failure_report = @import("failure_report.zig");
const toolchains_mod = @import("toolchains.zig");
const diagnostic = @import("diagnostic.zig");
const trace_mod = @import("trace.zig");
const events = @import("events.zig");
const progress = @import("progress.zig");
const process_group = @import("process_group.zig");
const Stream = @import("captured_stream.zig").Stream;

pub const Digest = digest_mod.Digest;
pub const ActionDigest = action_cache.ActionDigest;
pub const LocalCas = local_cas.LocalCas;
pub const ActionCache = action_cache.ActionCache;
pub const ActionResult = action_cache.ActionResult;
pub const OutputFile = action_cache.OutputFile;
pub const ArtifactId = depset_mod.ArtifactId;
pub const DepsetId = depset_mod.DepsetId;
pub const DepsetStore = depset_mod.DepsetStore;
pub const Action = ir.Action;
pub const Executor = executor_mod.Executor;
pub const ExecuteRequest = executor_mod.ExecuteRequest;

pub const ArtifactEntry = struct {
    exec_path: []const u8,
    digest: ?Digest = null,
    is_executable: bool = false,
};

pub const ArtifactRegistry = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    entries: std.ArrayList(ArtifactEntry),
    by_path: std.StringHashMapUnmanaged(ArtifactId),

    pub fn init(gpa: Allocator) ArtifactRegistry {
        return .{
            .gpa = gpa,
            .arena = std.heap.ArenaAllocator.init(gpa),
            .entries = .empty,
            .by_path = .empty,
        };
    }

    pub fn deinit(self: *ArtifactRegistry) void {
        self.by_path.deinit(self.gpa);
        self.entries.deinit(self.gpa);
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn registerSource(
        self: *ArtifactRegistry,
        exec_path: []const u8,
        digest: Digest,
        is_executable: bool,
    ) Allocator.Error!ArtifactId {
        if (self.by_path.get(exec_path)) |existing_id| {
            self.entries.items[@intCast(existing_id)].digest = digest;
            self.entries.items[@intCast(existing_id)].is_executable = is_executable;
            return existing_id;
        }
        const owned = try self.arena.allocator().dupe(u8, exec_path);
        const id: ArtifactId = @intCast(self.entries.items.len);
        try self.entries.append(self.gpa, .{
            .exec_path = owned,
            .digest = digest,
            .is_executable = is_executable,
        });
        try self.by_path.put(self.gpa, owned, id);
        return id;
    }

    pub fn registerGenerated(self: *ArtifactRegistry, exec_path: []const u8) Allocator.Error!ArtifactId {
        if (self.by_path.get(exec_path)) |existing_id| return existing_id;
        const owned = try self.arena.allocator().dupe(u8, exec_path);
        const id: ArtifactId = @intCast(self.entries.items.len);
        try self.entries.append(self.gpa, .{
            .exec_path = owned,
            .digest = null,
            .is_executable = false,
        });
        try self.by_path.put(self.gpa, owned, id);
        return id;
    }

    pub fn get(self: *const ArtifactRegistry, id: ArtifactId) ?ArtifactEntry {
        if (id >= self.entries.items.len) return null;
        return self.entries.items[@intCast(id)];
    }

    pub fn getByPath(self: *const ArtifactRegistry, exec_path: []const u8) ?ArtifactEntry {
        const id = self.by_path.get(exec_path) orelse return null;
        return self.entries.items[@intCast(id)];
    }

    pub fn setDigest(self: *ArtifactRegistry, id: ArtifactId, digest: Digest, is_executable: bool) void {
        self.entries.items[@intCast(id)].digest = digest;
        self.entries.items[@intCast(id)].is_executable = is_executable;
    }

    pub fn setDigestByPath(self: *ArtifactRegistry, exec_path: []const u8, digest: Digest, is_executable: bool) bool {
        const id = self.by_path.get(exec_path) orelse return false;
        self.setDigest(id, digest, is_executable);
        return true;
    }

    pub fn buildMerkleTreeForDepset(
        self: *const ArtifactRegistry,
        allocator: Allocator,
        depsets: *const DepsetStore,
        depset_id: DepsetId,
    ) !merkle.BuiltTree {
        const artifact_ids = try depsets.flatten(allocator, depset_id);
        defer allocator.free(artifact_ids);
        const tree_entries = try allocator.alloc(merkle.TreeEntry, artifact_ids.len);
        defer allocator.free(tree_entries);
        try self.treeEntries(artifact_ids, tree_entries);
        return merkle.buildTree(allocator, tree_entries);
    }

    pub fn treeEntries(
        self: *const ArtifactRegistry,
        artifact_ids: []const ArtifactId,
        out: []merkle.TreeEntry,
    ) error{ MissingArtifact, UnresolvedArtifactDigest }!void {
        for (artifact_ids, out) |aid, *tree_entry| {
            const entry = self.get(aid) orelse return error.MissingArtifact;
            tree_entry.* = .{
                .path = entry.exec_path,
                .digest = entry.digest orelse return error.UnresolvedArtifactDigest,
                .is_executable = entry.is_executable,
            };
        }
    }
};

pub const ScheduledAction = struct {
    id: []const u8,
    action: Action,
    depends_on: []const usize,
    timeout_s: ?u64 = null,
    attempts: u32 = 1,
    step: bool = false,
    locks: []const []const u8 = &.{},
    alone: bool = false,
};

pub const no_action: Action = .{ .argv = &.{}, .env = &.{}, .input_depset = 0, .outputs = &.{}, .platform_properties = &.{} };

pub const StepVerdict = enum { ok, failed, halt };

pub const StepContext = struct {
    state: *SharedState,

    pub fn outcomes(self: StepContext) []const Outcome {
        return self.state.outcomes;
    }

    pub fn failedAttempts(self: StepContext) []const []const FailedAttempt {
        return self.state.failed_attempts;
    }

    pub fn treeEntries(self: StepContext, artifact_ids: []const ArtifactId, out: []merkle.TreeEntry) !void {
        try self.state.mutex.lock(self.state.pool_io);
        defer self.state.mutex.unlock(self.state.pool_io);
        try self.state.artifacts.treeEntries(artifact_ids, out);
    }
};

pub const StepHook = struct {
    ptr: *anyopaque,
    runFn: *const fn (ptr: *anyopaque, node: usize, slot: usize, ctx: StepContext) StepVerdict,
};

pub const FailedAttempt = struct {
    log_path: ?[]const u8,
};

pub const ScheduleStats = struct {
    total_actions: usize = 0,
    cache_hits: usize = 0,
    executed: usize = 0,
    failed: usize = 0,
    skipped: usize = 0,
    incompatible: usize = 0,
};

pub const Outcome = events.Outcome;

pub const ScheduleReport = struct {
    allocator: Allocator,
    stats: ScheduleStats,
    results: []?ActionResult,
    outcomes: []Outcome,
    failed_attempts: [][]FailedAttempt,
    halted: bool = false,

    pub fn deinit(self: *ScheduleReport) void {
        for (self.results) |*maybe_res| {
            if (maybe_res.*) |*r| r.deinit();
        }
        self.allocator.free(self.results);
        self.allocator.free(self.outcomes);
        freeAttempts(self.allocator, self.failed_attempts);
        self.* = undefined;
    }
};

pub const SchedulerOptions = struct {
    max_jobs: ?usize = null,
    skip_local_action_cache: bool = false,
    local_action_cache_first: bool = false,
    diagnostic: ?*diagnostic.Diagnostic = null,
    log_root: ?[]const u8 = null,
    truncate_failure_output: bool = true,
    toolchains: ?*toolchains_mod.Set = null,
    trace: ?*trace_mod.Trace = null,
    keep_going: bool = false,
    action_output: ?*Io.Writer = null,
    events: ?events.Listener = null,
    remote_execution: bool = false,
    child_progress: ?*progress.Tree = null,
    incompatible: []const usize = &.{},
    steps: ?StepHook = null,
};

const ReadyQueue = struct {
    items: []usize,
    head: usize = 0,
    tail: usize = 0,

    fn len(self: *const ReadyQueue) usize {
        return self.tail - self.head;
    }

    fn push(self: *ReadyQueue, idx: usize) void {
        self.items[self.tail] = idx;
        self.tail += 1;
    }

    fn pop(self: *ReadyQueue) usize {
        const idx = self.items[self.head];
        self.head += 1;
        return idx;
    }

    fn take(self: *ReadyQueue, at: usize) usize {
        const idx = self.items[at];
        var k = at;
        while (k > self.head) : (k -= 1) self.items[k] = self.items[k - 1];
        self.head += 1;
        return idx;
    }
};

const Locks = struct {
    flat: []usize,
    ids: [][]const usize,
    held: []bool,

    fn init(allocator: Allocator, nodes: []const ScheduledAction) !Locks {
        var names: std.StringHashMapUnmanaged(usize) = .empty;
        defer names.deinit(allocator);
        var total: usize = 0;
        for (nodes) |node| total += node.locks.len;
        const flat = try allocator.alloc(usize, total);
        errdefer allocator.free(flat);
        const ids = try allocator.alloc([]const usize, nodes.len);
        errdefer allocator.free(ids);
        var at: usize = 0;
        for (nodes, ids) |node, *dst| {
            for (node.locks, flat[at..][0..node.locks.len]) |name, *id| {
                const gop = try names.getOrPut(allocator, name);
                if (!gop.found_existing) gop.value_ptr.* = names.count() - 1;
                id.* = gop.value_ptr.*;
            }
            dst.* = flat[at..][0..node.locks.len];
            at += node.locks.len;
        }
        const held = try allocator.alloc(bool, names.count());
        @memset(held, false);
        return .{ .flat = flat, .ids = ids, .held = held };
    }

    fn deinit(self: *Locks, allocator: Allocator) void {
        allocator.free(self.held);
        allocator.free(self.ids);
        allocator.free(self.flat);
    }

    fn free(self: *const Locks, idx: usize) bool {
        for (self.ids[idx]) |id| if (self.held[id]) return false;
        return true;
    }

    fn set(self: *Locks, idx: usize, value: bool) void {
        for (self.ids[idx]) |id| self.held[id] = value;
    }
};

pub const Graph = struct {
    offsets: []usize,
    edges: []usize,
    in_degree: []usize,

    pub fn init(allocator: Allocator, nodes: []const ScheduledAction) !Graph {
        const n = nodes.len;
        const in_degree = try allocator.alloc(usize, n);
        errdefer allocator.free(in_degree);
        @memset(in_degree, 0);
        const offsets = try allocator.alloc(usize, n + 1);
        errdefer allocator.free(offsets);
        @memset(offsets, 0);

        for (nodes, 0..) |node, idx| {
            for (node.depends_on) |dep| {
                if (dep >= n or dep == idx) return error.InvalidDependencyIndex;
                in_degree[idx] += 1;
                offsets[dep + 1] += 1;
            }
        }
        for (1..n + 1) |i| offsets[i] += offsets[i - 1];

        const edges = try allocator.alloc(usize, offsets[n]);
        for (nodes, 0..) |node, idx| {
            for (node.depends_on) |dep| {
                edges[offsets[dep]] = idx;
                offsets[dep] += 1;
            }
        }
        var i = n;
        while (i > 0) : (i -= 1) offsets[i] = offsets[i - 1];
        offsets[0] = 0;

        return .{ .offsets = offsets, .edges = edges, .in_degree = in_degree };
    }

    pub fn deinit(self: *Graph, allocator: Allocator) void {
        allocator.free(self.offsets);
        allocator.free(self.edges);
        allocator.free(self.in_degree);
    }

    pub fn dependents(self: *const Graph, idx: usize) []const usize {
        return self.edges[self.offsets[idx]..self.offsets[idx + 1]];
    }

    pub fn checkAcyclic(self: *const Graph, allocator: Allocator) !void {
        const in_degree = try allocator.dupe(usize, self.in_degree);
        defer allocator.free(in_degree);
        var queue: ReadyQueue = .{ .items = try allocator.alloc(usize, in_degree.len) };
        defer allocator.free(queue.items);
        for (in_degree, 0..) |deg, idx| {
            if (deg == 0) queue.push(idx);
        }
        while (queue.len() > 0) {
            for (self.dependents(queue.pop())) |child| {
                in_degree[child] -= 1;
                if (in_degree[child] == 0) queue.push(child);
            }
        }
        if (queue.tail != in_degree.len) return error.ActionCycle;
    }
};

pub const Scheduler = struct {
    allocator: Allocator,
    cas: *LocalCas,
    action_cache: *ActionCache,
    executor: Executor,
    options: SchedulerOptions,

    pub fn init(
        allocator: Allocator,
        cas: *LocalCas,
        ac: *ActionCache,
        executor: Executor,
        options: SchedulerOptions,
    ) Scheduler {
        return .{
            .allocator = allocator,
            .cas = cas,
            .action_cache = ac,
            .executor = executor,
            .options = options,
        };
    }

    pub fn run(
        self: *Scheduler,
        io: Io,
        nodes: []const ScheduledAction,
        depsets: *const DepsetStore,
        artifacts: *ArtifactRegistry,
    ) !ScheduleReport {
        var graph = try Graph.init(self.allocator, nodes);
        defer graph.deinit(self.allocator);
        try graph.checkAcyclic(self.allocator);

        const n = nodes.len;
        var actions: usize = 0;
        for (nodes) |node| {
            if (!node.step) {
                actions += 1;
            } else if (self.options.steps == null) return error.NoStepHook;
        }
        const results = try self.allocator.alloc(?ActionResult, n);
        @memset(results, null);
        errdefer {
            for (results) |*r| {
                if (r.*) |*res| res.deinit();
            }
            self.allocator.free(results);
        }
        const outcomes = try self.allocator.alloc(Outcome, n);
        @memset(outcomes, .succeeded);
        errdefer self.allocator.free(outcomes);
        const failed_attempts = try self.allocator.alloc([]FailedAttempt, n);
        @memset(failed_attempts, &.{});
        errdefer freeAttempts(self.allocator, failed_attempts);

        if (n == 0) {
            return .{
                .allocator = self.allocator,
                .stats = .{},
                .results = results,
                .outcomes = outcomes,
                .failed_attempts = failed_attempts,
            };
        }

        const ready = try self.allocator.alloc(usize, n);
        defer self.allocator.free(ready);
        var locks = try Locks.init(self.allocator, nodes);
        defer locks.deinit(self.allocator);

        const max_jobs = blk: {
            if (self.options.max_jobs) |j| break :blk @max(@as(usize, 1), j);
            const cpus = std.Thread.getCpuCount() catch 4;
            break :blk @max(@as(usize, 1), cpus);
        };

        var pool_threaded: Io.Threaded = .init(self.allocator, .{
            .async_limit = if (max_jobs <= 1) .nothing else .limited(max_jobs),
        });
        defer pool_threaded.deinit();
        const pool_io = pool_threaded.io();

        const ready_at: []i96 = if (self.options.trace != null) try self.allocator.alloc(i96, n) else &.{};
        defer self.allocator.free(ready_at);

        const reports: []?[]u8 = if (self.options.keep_going) try self.allocator.alloc(?[]u8, n) else &.{};
        @memset(reports, null);
        defer {
            for (reports) |r| if (r) |m| self.allocator.free(m);
            self.allocator.free(reports);
        }

        var state = SharedState{
            .scheduler = self,
            .io = io,
            .pool_io = pool_io,
            .nodes = nodes,
            .depsets = depsets,
            .artifacts = artifacts,
            .graph = &graph,
            .results = results,
            .outcomes = outcomes,
            .failed_attempts = failed_attempts,
            .reports = reports,
            .max_jobs = max_jobs,
            .ready_at = ready_at,
            .ready = .{ .items = ready },
            .free_slots = .empty,
            .locks = &locks,
            .stats = .{ .total_actions = actions },
        };
        defer state.free_slots.deinit(self.allocator);
        try state.free_slots.ensureTotalCapacity(self.allocator, @min(max_jobs, n));
        var slot = @min(max_jobs, n);
        while (slot > 0) {
            slot -= 1;
            state.free_slots.appendAssumeCapacity(slot);
        }
        if (actions > 0) events.emit(self.options.events, .{ .begin = .{ .total = actions } });
        for (self.options.incompatible) |idx| {
            if (nodes[idx].step or outcomes[idx] == .incompatible) continue;
            outcomes[idx] = .incompatible;
            events.emit(self.options.events, .{ .finished = .{ .slot = null, .outcome = .incompatible, .label = nodes[idx].id } });
            state.stats.incompatible += 1;
            state.completed += 1;
        }

        const t_seed = if (ready_at.len > 0) trace_mod.now(io) else 0;
        for (graph.in_degree, 0..) |deg, idx| {
            if (deg == 0 and outcomes[idx] != .incompatible) {
                state.ready.push(idx);
                if (ready_at.len > 0) ready_at[idx] = t_seed;
            }
        }
        for (self.options.incompatible) |idx| {
            if (!nodes[idx].step) markDependents(&state, idx, .incompatible);
        }
        if (state.first_error) |err| return err;

        var group: Io.Group = .init;
        errdefer group.cancel(pool_io);

        while (true) {
            try state.mutex.lock(pool_io);
            const next_idx: ?usize = while (state.first_error == null and !state.halted and state.completed < n) {
                if (state.takeReady()) |idx| break idx;
                if (state.in_flight == 0) break null;
                try state.cond.wait(pool_io, &state.mutex);
            } else null;

            const idx = next_idx orelse {
                if (state.first_error == null and !state.halted and state.completed < n) state.first_error = error.ActionCycle;
                state.mutex.unlock(pool_io);
                break;
            };
            state.in_flight += 1;
            if (nodes[idx].alone) state.alone = true;
            locks.set(idx, true);
            const next_slot = state.free_slots.pop().?;
            if (!nodes[idx].step) events.emit(self.options.events, .{ .started = .{ .slot = next_slot, .label = nodes[idx].id } });
            state.mutex.unlock(pool_io);

            group.async(pool_io, workerRunNode, .{ &state, idx, next_slot });
        }

        try group.await(pool_io);

        if (state.first_error) |err| {
            return err;
        }

        if (state.stats.failed > 0) if (self.options.diagnostic) |d| joinReports(self.allocator, d, reports);

        return .{
            .allocator = self.allocator,
            .stats = state.stats,
            .results = results,
            .outcomes = outcomes,
            .failed_attempts = failed_attempts,
            .halted = state.halted,
        };
    }
};

const SharedState = struct {
    scheduler: *Scheduler,
    io: Io,
    pool_io: Io,
    nodes: []const ScheduledAction,
    depsets: *const DepsetStore,
    artifacts: *ArtifactRegistry,
    graph: *Graph,
    results: []?ActionResult,
    outcomes: []Outcome,
    failed_attempts: [][]FailedAttempt,
    reports: []?[]u8,
    max_jobs: usize,
    ready_at: []i96,
    locks: *Locks,

    mutex: Io.Mutex = .init,
    output_mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    ready: ReadyQueue,
    free_slots: std.ArrayList(usize),
    in_flight: usize = 0,
    completed: usize = 0,
    alone: bool = false,
    halted: bool = false,
    first_error: ?anyerror = null,
    stats: ScheduleStats,

    fn takeReady(self: *SharedState) ?usize {
        if (self.in_flight >= self.max_jobs or self.alone) return null;
        var at = self.ready.head;
        while (at < self.ready.tail) : (at += 1) {
            const idx = self.ready.items[at];
            if (self.nodes[idx].alone and self.in_flight > 0) continue;
            if (!self.locks.free(idx)) continue;
            return self.ready.take(at);
        }
        return null;
    }

    fn release(self: *SharedState, idx: usize, t_end: i96) void {
        for (self.graph.dependents(idx)) |child| {
            self.graph.in_degree[child] -= 1;
            if (self.graph.in_degree[child] == 0 and self.outcomes[child] != .incompatible) {
                self.ready.push(child);
                if (self.ready_at.len > 0) self.ready_at[child] = t_end;
            }
        }
    }
};

fn workerRunStep(state: *SharedState, idx: usize, slot: usize) void {
    const hook = state.scheduler.options.steps.?;
    const verdict = hook.runFn(hook.ptr, idx, slot, .{ .state = state });
    const t_end = if (state.ready_at.len > 0) trace_mod.now(state.io) else 0;
    state.mutex.lockUncancelable(state.pool_io);
    defer state.mutex.unlock(state.pool_io);
    state.free_slots.appendAssumeCapacity(slot);
    state.locks.set(idx, false);
    if (state.nodes[idx].alone) state.alone = false;
    state.in_flight -= 1;
    state.completed += 1;
    switch (verdict) {
        .ok => state.release(idx, t_end),
        .failed => {
            state.outcomes[idx] = .failed;
            markDependents(state, idx, .skipped);
        },
        .halt => {
            state.outcomes[idx] = .failed;
            state.halted = true;
        },
    }
    state.cond.broadcast(state.pool_io);
}

fn workerRunNode(state: *SharedState, idx: usize, slot: usize) void {
    if (state.nodes[idx].step) return workerRunStep(state, idx, slot);
    const alloc = state.scheduler.allocator;
    const node = state.nodes[idx];

    var failure: failure_report.ActionFailure = .{};
    defer failure.deinit();
    var local_diag = diagnostic.Diagnostic.init(alloc);
    defer local_diag.deinit();
    const tracing = state.ready_at.len > 0;
    const listening = state.scheduler.options.events != null;
    const t_start = if (tracing or listening) trace_mod.now(state.io) else 0;
    const run_result = executeAttempts(state, alloc, idx, slot, &failure, &local_diag);
    const t_end = if (tracing or listening) trace_mod.now(state.io) else 0;
    var finish: events.Finished = .{ .slot = slot, .outcome = .failed };
    if (listening) {
        finish.label = node.id;
        finish.duration_ns = @intCast(@max(t_end - t_start, 0));
        if (run_result) |outcome| {
            finish.cache = outcome.cache;
            if (outcome.cache == null) finish.executed = if (state.scheduler.options.remote_execution) .remote else .local;
            finish.exit_code = outcome.result.exit_code;
            finish.stdout = outcome.result.stdout_digest;
            finish.stderr = outcome.result.stderr_digest;
        } else |_| if (failure.isRecorded()) {
            finish.executed = if (state.scheduler.options.remote_execution) .remote else .local;
            switch (failure.term) {
                .exited => |code| finish.exit_code = code,
                .signal => |sig| finish.signal = sig,
                else => {},
            }
        }
    }
    var log_path: ?[]u8 = null;
    defer if (log_path) |p| alloc.free(p);

    var block: Io.Writer.Allocating = .init(alloc);
    defer block.deinit();
    var streams: Streams = .{};
    defer streams.deinit(state.io, alloc);
    if (state.scheduler.options.action_output != null) {
        if (run_result) |outcome| {
            streams = Streams.open(state.io, alloc, state.scheduler.cas, &outcome.result);
            if (streams.inMemory()) writeActionOutput(&block.writer, node.id, outcome.cache_hit, streams.stdout.bytes, streams.stderr.bytes) catch {};
        } else |_| {}
    }

    if (state.scheduler.options.action_output) |w| if (run_result) |outcome| {
        if (block.written().len > 0 or !streams.inMemory()) printActionOutput(state, w, node.id, outcome.cache_hit, &block, &streams);
    } else |_| {};

    var finished: events.Outcome = .failed;
    var skip_dependents = false;
    state.mutex.lockUncancelable(state.pool_io);
    defer {
        state.free_slots.appendAssumeCapacity(slot);
        state.locks.set(idx, false);
        if (node.alone) state.alone = false;
        finish.outcome = finished;
        finish.attempt = @intCast(state.failed_attempts[idx].len + 1);
        finish.log = log_path;
        events.emit(state.scheduler.options.events, .{ .finished = finish });
        if (skip_dependents) markDependents(state, idx, .skipped);
        state.in_flight -= 1;
        state.cond.broadcast(state.pool_io);
        state.mutex.unlock(state.pool_io);
    }

    if (run_result) |outcome| {
        if (tracing) state.scheduler.options.trace.?.span(node.id, .action, t_start, t_end, .{
            .target = actionTarget(node.id),
            .cache = if (outcome.cache_hit) .hit else .miss,
            .queue_ns = t_start - state.ready_at[idx],
        });
        finished = if (outcome.cache_hit) .cached else .succeeded;
        if (state.first_error != null) {
            var owned = outcome.result;
            owned.deinit();
            return;
        }
        state.results[idx] = outcome.result;
        if (outcome.cache_hit) {
            state.stats.cache_hits += 1;
            state.outcomes[idx] = .cached;
        } else {
            state.stats.executed += 1;
        }

        for (outcome.result.output_files) |out_file| {
            _ = state.artifacts.setDigestByPath(out_file.path, out_file.digest, out_file.is_executable);
        }

        state.completed += 1;
        state.release(idx, t_end);
    } else |err| {
        if (tracing) state.scheduler.options.trace.?.span(node.id, .action, t_start, t_end, .{
            .target = actionTarget(node.id),
            .queue_ns = t_start - state.ready_at[idx],
        });
        finished = if (timedOut(&failure)) .timed_out else .failed;
        if (state.scheduler.options.keep_going) {
            log_path = recordFailure(state, idx, err, &failure, &local_diag);
            skip_dependents = true;
            return;
        }
        if (state.first_error == null) {
            state.first_error = err;
            if (local_diag.get()) |msg| {
                diagnostic.report(state.scheduler.options.diagnostic, "{s}", .{msg});
            } else if (err == error.ActionFailed and failure.isRecorded()) {
                const opts = state.scheduler.options;
                log_path = failure_report.persist(state.io, alloc, opts.diagnostic, .{
                    .workspace_root = opts.log_root,
                    .truncate = opts.truncate_failure_output,
                    .attempt = lastAttempt(state, idx),
                }, node.id, node.action.argv, &failure);
            }
        } else if (err == error.ActionFailed and failure.isRecorded()) {
            const opts = state.scheduler.options;
            log_path = failure_report.persist(state.io, alloc, null, .{
                .workspace_root = opts.log_root,
                .truncate = opts.truncate_failure_output,
                .attempt = lastAttempt(state, idx),
            }, node.id, node.action.argv, &failure);
        }
    }
}

fn printActionOutput(state: *SharedState, w: *Io.Writer, id: []const u8, cached: bool, block: *Io.Writer.Allocating, streams: *const Streams) void {
    state.output_mutex.lockUncancelable(state.pool_io);
    defer state.output_mutex.unlock(state.pool_io);
    {
        state.mutex.lockUncancelable(state.pool_io);
        defer state.mutex.unlock(state.pool_io);
        if (state.first_error != null) return;
    }
    if (block.written().len > 0) {
        w.writeAll(block.written()) catch {};
        w.flush() catch {};
    } else {
        writeActionOutputStreams(state.io, w, id, cached, streams.stdout, streams.stderr) catch {};
        w.flush() catch {};
    }
}

fn recordFailure(
    state: *SharedState,
    idx: usize,
    err: anyerror,
    failure: *const failure_report.ActionFailure,
    local_diag: *diagnostic.Diagnostic,
) ?[]u8 {
    const alloc = state.scheduler.allocator;
    const node = state.nodes[idx];
    var log_path: ?[]u8 = null;
    if (local_diag.get()) |msg| {
        local_diag.set("action {s} failed: {s}", .{ node.id, msg });
    } else if (err == error.ActionFailed and failure.isRecorded()) {
        const opts = state.scheduler.options;
        log_path = failure_report.persist(state.io, alloc, local_diag, .{
            .workspace_root = opts.log_root,
            .truncate = opts.truncate_failure_output,
            .attempt = lastAttempt(state, idx),
        }, node.id, node.action.argv, failure);
    }
    if (local_diag.get() == null) local_diag.set("action {s} failed: {s}", .{ node.id, @errorName(err) });
    state.reports[idx] = local_diag.message;
    local_diag.message = null;

    state.outcomes[idx] = if (timedOut(failure)) .timed_out else .failed;
    state.stats.failed += 1;
    state.completed += 1;
    return log_path;
}

fn markDependents(state: *SharedState, idx: usize, comptime outcome: Outcome) void {
    comptime std.debug.assert(outcome == .skipped or outcome == .incompatible);
    const alloc = state.scheduler.allocator;
    var stack: std.ArrayList(usize) = .empty;
    defer stack.deinit(alloc);
    stack.append(alloc, idx) catch |e| {
        if (state.first_error == null) state.first_error = e;
        return;
    };
    while (stack.pop()) |cur| {
        for (state.graph.dependents(cur)) |child| {
            if (state.nodes[child].step) {
                state.graph.in_degree[child] -= 1;
                if (state.graph.in_degree[child] == 0) {
                    state.ready.push(child);
                    if (state.ready_at.len > 0) state.ready_at[child] = trace_mod.now(state.io);
                }
                continue;
            }
            if (state.outcomes[child] == .skipped or state.outcomes[child] == .incompatible) continue;
            state.outcomes[child] = outcome;
            events.emit(state.scheduler.options.events, .{ .finished = .{ .slot = null, .outcome = outcome, .label = state.nodes[child].id } });
            @field(state.stats, @tagName(outcome)) += 1;
            state.completed += 1;
            stack.append(alloc, child) catch |e| {
                if (state.first_error == null) state.first_error = e;
                return;
            };
        }
    }
}

fn joinReports(gpa: Allocator, diag: *diagnostic.Diagnostic, reports: []const ?[]u8) void {
    var buf: Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    var first = true;
    for (reports) |maybe| {
        const r = maybe orelse continue;
        if (!first) buf.writer.writeAll("\n\nerror: ") catch return;
        buf.writer.writeAll(r) catch return;
        first = false;
    }
    diag.set("{s}", .{buf.written()});
}

const Streams = struct {
    stdout: Stream = .empty,
    stderr: Stream = .empty,

    const inline_limit = process_group.default_memory_limit;

    fn open(io: Io, allocator: Allocator, cas: *LocalCas, result: *const ActionResult) Streams {
        return .{
            .stdout = openStream(io, allocator, cas, result.stdout_digest),
            .stderr = openStream(io, allocator, cas, result.stderr_digest),
        };
    }

    fn openStream(io: Io, allocator: Allocator, cas: *LocalCas, digest: Digest) Stream {
        if (digest.size_bytes == 0) return .empty;
        if (digest.size_bytes <= inline_limit) return .{ .bytes = cas.getBytes(io, allocator, digest) catch return .empty };
        return .{ .file = .{ .file = cas.openBlob(io, digest) catch return .empty, .digest = digest } };
    }

    fn inMemory(self: *const Streams) bool {
        return self.stdout == .bytes and self.stderr == .bytes;
    }

    fn deinit(self: *Streams, io: Io, allocator: Allocator) void {
        self.stdout.deinit(io, allocator);
        self.stderr.deinit(io, allocator);
    }
};

pub fn writeActionOutput(w: *Io.Writer, id: []const u8, cached: bool, stdout: []const u8, stderr: []const u8) Io.Writer.Error!void {
    if (stdout.len == 0 and stderr.len == 0) return;
    try w.print("From {s}{s}:\n", .{ id, if (cached) " (cached)" else "" });
    for ([_][]const u8{ stdout, stderr }) |stream| {
        if (stream.len == 0) continue;
        try w.writeAll(stream);
        if (stream[stream.len - 1] != '\n') try w.writeByte('\n');
    }
}

pub fn writeActionOutputStreams(io: Io, w: *Io.Writer, id: []const u8, cached: bool, stdout: Stream, stderr: Stream) !void {
    if (stdout.len() == 0 and stderr.len() == 0) return;
    _ = try io.lockStderr(&.{}, null);
    defer io.unlockStderr();
    try w.print("From {s}{s}:\n", .{ id, if (cached) " (cached)" else "" });
    for ([_]Stream{ stdout, stderr }) |stream| {
        if (stream.len() == 0) continue;
        try stream.writeTo(io, w);
        var last: [1]u8 = undefined;
        if ((try stream.readTail(io, &last))[0] != '\n') try w.writeByte('\n');
    }
}

pub const actionTarget = events.actionTarget;

const NodeOutcome = struct {
    result: ActionResult,
    cache_hit: bool,
    cache: ?events.Where = null,
};

fn executeAttempts(
    state: *SharedState,
    allocator: Allocator,
    idx: usize,
    slot: usize,
    failure: *failure_report.ActionFailure,
    diag: *diagnostic.Diagnostic,
) anyerror!NodeOutcome {
    const node = state.nodes[idx];
    var tries: std.ArrayList(FailedAttempt) = .empty;
    defer state.failed_attempts[idx] = tries.toOwnedSlice(allocator) catch blk: {
        for (tries.items) |t| if (t.log_path) |p| allocator.free(p);
        tries.deinit(allocator);
        break :blk &.{};
    };
    var number: u32 = 1;
    while (true) : (number += 1) {
        const stages: ?events.StageReporter = if (state.scheduler.options.events) |l| .{ .listener = l, .slot = slot } else null;
        const result = executeOne(state, allocator, node, slot, number > 1, stages, failure, diag);
        if (result) |ok| return ok else |err| {
            if (number >= node.attempts or err != error.ActionFailed or !failure.isRecorded() or diag.get() != null) return err;
        }
        const opts = state.scheduler.options;
        const log_path = failure_report.persistLog(state.io, allocator, .{
            .workspace_root = opts.log_root,
            .attempt = number,
        }, node.id, node.action.argv, failure);
        tries.append(allocator, .{ .log_path = log_path }) catch |err| {
            if (log_path) |p| allocator.free(p);
            return err;
        };
        failure.deinit();
        events.emit(state.scheduler.options.events, .{ .retrying = .{ .slot = slot, .attempt = number + 1, .attempts = node.attempts, .label = node.id, .log = log_path } });
    }
}

fn lastAttempt(state: *const SharedState, idx: usize) ?u32 {
    if (state.nodes[idx].attempts <= 1) return null;
    return @intCast(state.failed_attempts[idx].len + 1);
}

fn timedOut(failure: *const failure_report.ActionFailure) bool {
    return switch (failure.term) {
        .timed_out, .remote_timed_out => true,
        else => false,
    };
}

fn freeAttempts(allocator: Allocator, per_node: [][]FailedAttempt) void {
    for (per_node) |tries| {
        for (tries) |t| if (t.log_path) |p| allocator.free(p);
        allocator.free(tries);
    }
    allocator.free(per_node);
}

fn executeOne(
    state: *SharedState,
    allocator: Allocator,
    node: ScheduledAction,
    slot: usize,
    retry: bool,
    stages: ?events.StageReporter,
    failure: *failure_report.ActionFailure,
    diag: *diagnostic.Diagnostic,
) anyerror!NodeOutcome {
    const artifact_ids = try state.depsets.flatten(allocator, node.action.input_depset);
    defer allocator.free(artifact_ids);
    const tree_entries = try allocator.alloc(merkle.TreeEntry, artifact_ids.len);
    defer allocator.free(tree_entries);
    {
        try state.mutex.lock(state.pool_io);
        defer state.mutex.unlock(state.pool_io);
        try state.artifacts.treeEntries(artifact_ids, tree_entries);
    }
    var built_tree = try merkle.buildTree(allocator, tree_entries);
    defer built_tree.deinit();

    const input_root_digest = built_tree.root_digest;

    const opts = state.scheduler.options;
    const tc_names = node.action.toolchains;
    const tc_set: ?*toolchains_mod.Set = if (tc_names.len > 0) (opts.toolchains orelse return error.UnknownToolchain) else null;
    const tc_digests: []const [32]u8 = if (tc_set) |set| try set.digests(allocator, tc_names) else &.{};
    defer if (tc_set != null) allocator.free(tc_digests);
    const action_digest = try action_cache.computeActionDigestWithToolchains(allocator, node.action, input_root_digest, tc_digests);

    var mounts: []toolchains_mod.Mount = &.{};
    defer if (mounts.len > 0) allocator.free(mounts);
    const executor_needs_trees = state.scheduler.executor.vtable.check_cache != null and !opts.local_action_cache_first;
    if (tc_set) |set| if (executor_needs_trees) {
        mounts = try set.ensure(state.io, allocator, tc_names, diag);
    };
    var req = ExecuteRequest{
        .action = node.action,
        .action_digest = action_digest,
        .input_root_digest = input_root_digest,
        .failure = failure,
        .toolchains = mounts,
        .timeout_s = node.timeout_s,
        .skip_cache_lookup = retry,
        .stages = stages,
        .diag = diag,
    };

    const local_ok = !opts.skip_local_action_cache and !retry;
    const local_first = opts.local_action_cache_first or state.scheduler.executor.vtable.check_cache == null;
    if (local_ok and local_first) {
        if (try state.scheduler.action_cache.get(state.io, allocator, state.scheduler.cas, action_digest)) |cached| {
            return .{ .result = cached, .cache_hit = true, .cache = .local };
        }
    }
    _ = try built_tree.storeInto(state.io, state.scheduler.cas);
    if (!retry) if (try state.scheduler.executor.checkCache(state.io, allocator, req)) |remote_cached| {
        return .{ .result = remote_cached, .cache_hit = true, .cache = .remote };
    };
    if (local_ok and !local_first) {
        if (try state.scheduler.action_cache.get(state.io, allocator, state.scheduler.cas, action_digest)) |cached| {
            return .{ .result = cached, .cache_hit = true, .cache = .local };
        }
    }

    if (tc_set) |set| if (mounts.len == 0) {
        mounts = try set.ensure(state.io, allocator, tc_names, diag);
        req.toolchains = mounts;
    };
    if (opts.child_progress) |tree| req.progress = tree.childPipe(slot);
    var result = try state.scheduler.executor.execute(state.io, allocator, req);
    errdefer result.deinit();

    return .{
        .result = result,
        .cache_hit = false,
    };
}

test "input tree entries hold each path once when a path is registered again or reached through several depsets" {
    const gpa = std.testing.allocator;

    var depsets = DepsetStore.init(gpa);
    defer depsets.deinit();
    var artifacts = ArtifactRegistry.init(gpa);
    defer artifacts.deinit();

    const shared = try artifacts.registerSource("src/shared.txt", Digest.fromBytes("old"), false);
    const out = try artifacts.registerGenerated("out/x.txt");
    try std.testing.expectEqual(shared, try artifacts.registerSource("src/shared.txt", Digest.fromBytes("new"), true));
    try std.testing.expectEqual(out, try artifacts.registerGenerated("out/x.txt"));
    try std.testing.expectEqual(shared, try artifacts.registerGenerated("src/shared.txt"));
    artifacts.setDigest(out, Digest.fromBytes("x"), false);

    const left = try depsets.create(&.{ shared, out }, &.{});
    const right = try depsets.create(&.{shared}, &.{left});
    const top = try depsets.create(&.{ out, shared }, &.{ left, right });

    const ids = try depsets.flatten(gpa, top);
    defer gpa.free(ids);
    const entries = try gpa.alloc(merkle.TreeEntry, ids.len);
    defer gpa.free(entries);
    try artifacts.treeEntries(ids, entries);

    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expect(!std.mem.eql(u8, entries[0].path, entries[1].path));
    for (entries) |e| {
        if (std.mem.eql(u8, e.path, "src/shared.txt")) {
            try std.testing.expect(e.digest.eql(Digest.fromBytes("new")));
            try std.testing.expect(e.is_executable);
        }
    }

    var built = try artifacts.buildMerkleTreeForDepset(gpa, &depsets, top);
    defer built.deinit();
    var expected = try merkle.buildTree(gpa, &.{
        .{ .path = "out/x.txt", .digest = Digest.fromBytes("x"), .is_executable = false },
        .{ .path = "src/shared.txt", .digest = Digest.fromBytes("new"), .is_executable = true },
    });
    defer expected.deinit();
    try std.testing.expect(built.root_digest.eql(expected.root_digest));
}

test "Scheduler executes diamond DAG topologically, caches results, and respects -j" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var ac = try ActionCache.init(io, gpa, root);
    defer ac.deinit(io);

    var warn_buf: Io.Writer.Allocating = .init(gpa);
    defer warn_buf.deinit();
    var sb = try executor_mod.SandboxExecutor.init(io, gpa, root, &cas, &ac);
    defer sb.deinit(io);
    sb.warn_writer = &warn_buf.writer;

    var depsets = DepsetStore.init(gpa);
    defer depsets.deinit();
    var artifacts = ArtifactRegistry.init(gpa);
    defer artifacts.deinit();

    const src_a_digest = try cas.putBytes(io, "A");
    const id_src_a = try artifacts.registerSource("src/a.txt", src_a_digest, false);
    const id_out_a = try artifacts.registerGenerated("out/a.txt");
    const id_out_b = try artifacts.registerGenerated("out/b.txt");
    const id_out_c = try artifacts.registerGenerated("out/c.txt");
    const id_out_final = try artifacts.registerGenerated("out/final.txt");
    _ = id_out_final;

    const ds_0 = try depsets.create(&.{id_src_a}, &.{});
    const ds_1 = try depsets.create(&.{id_out_a}, &.{});
    const ds_2 = try depsets.create(&.{id_out_a}, &.{});
    const ds_3 = try depsets.create(&.{ id_out_b, id_out_c }, &.{});

    const env = [_]ir.EnvVar{.{ .key = "PATH", .value = "/usr/bin:/bin" }};
    const nodes = [_]ScheduledAction{
        .{
            .id = "//a:a",
            .action = .{
                .argv = &.{ "/bin/sh", "-c", "printf '%s1' \"$(cat src/a.txt)\" > out/a.txt" },
                .env = &env,
                .input_depset = ds_0,
                .outputs = &.{"out/a.txt"},
                .platform_properties = &.{},
            },
            .depends_on = &.{},
        },
        .{
            .id = "//b:b",
            .action = .{
                .argv = &.{ "/bin/sh", "-c", "printf '%sB' \"$(cat out/a.txt)\" > out/b.txt" },
                .env = &env,
                .input_depset = ds_1,
                .outputs = &.{"out/b.txt"},
                .platform_properties = &.{},
            },
            .depends_on = &.{0},
        },
        .{
            .id = "//c:c",
            .action = .{
                .argv = &.{ "/bin/sh", "-c", "printf '%sC' \"$(cat out/a.txt)\" > out/c.txt" },
                .env = &env,
                .input_depset = ds_2,
                .outputs = &.{"out/c.txt"},
                .platform_properties = &.{},
            },
            .depends_on = &.{0},
        },
        .{
            .id = "//d:final",
            .action = .{
                .argv = &.{ "/bin/sh", "-c", "printf '%s+%s' \"$(cat out/b.txt)\" \"$(cat out/c.txt)\" > out/final.txt" },
                .env = &env,
                .input_depset = ds_3,
                .outputs = &.{"out/final.txt"},
                .platform_properties = &.{},
            },
            .depends_on = &.{ 1, 2 },
        },
    };

    var sched = Scheduler.init(gpa, &cas, &ac, sb.executor(), .{ .max_jobs = 2 });

    var rep1 = try sched.run(io, &nodes, &depsets, &artifacts);
    defer rep1.deinit();
    try std.testing.expectEqual(@as(usize, 4), rep1.stats.executed);
    try std.testing.expectEqual(@as(usize, 0), rep1.stats.cache_hits);

    const final_entry = artifacts.getByPath("out/final.txt").?;
    const final_bytes = try cas.getBytes(io, gpa, final_entry.digest.?);
    defer gpa.free(final_bytes);
    try std.testing.expectEqualStrings("A1B+A1C", final_bytes);

    var artifacts2 = ArtifactRegistry.init(gpa);
    defer artifacts2.deinit();
    _ = try artifacts2.registerSource("src/a.txt", src_a_digest, false);
    _ = try artifacts2.registerGenerated("out/a.txt");
    _ = try artifacts2.registerGenerated("out/b.txt");
    _ = try artifacts2.registerGenerated("out/c.txt");
    _ = try artifacts2.registerGenerated("out/final.txt");

    var rep2 = try sched.run(io, &nodes, &depsets, &artifacts2);
    defer rep2.deinit();
    try std.testing.expectEqual(@as(usize, 0), rep2.stats.executed);
    try std.testing.expectEqual(@as(usize, 4), rep2.stats.cache_hits);
}

test "keep_going runs every action not downstream of a failure and reports each failure" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var ac = try ActionCache.init(io, gpa, root);
    defer ac.deinit(io);
    var warn_buf: Io.Writer.Allocating = .init(gpa);
    defer warn_buf.deinit();
    var sb = try executor_mod.SandboxExecutor.init(io, gpa, root, &cas, &ac);
    defer sb.deinit(io);
    sb.warn_writer = &warn_buf.writer;

    var depsets = DepsetStore.init(gpa);
    defer depsets.deinit();
    var artifacts = ArtifactRegistry.init(gpa);
    defer artifacts.deinit();
    const ok_out = try artifacts.registerGenerated("out/ok.txt");
    const bad_a_out = try artifacts.registerGenerated("out/bad_a.txt");
    const mid_out = try artifacts.registerGenerated("out/mid.txt");
    _ = try artifacts.registerGenerated("out/bad_b.txt");
    _ = try artifacts.registerGenerated("out/top.txt");
    const empty = try depsets.create(&.{}, &.{});
    const after_bad_a = try depsets.create(&.{bad_a_out}, &.{});
    const after_mid = try depsets.create(&.{ mid_out, ok_out }, &.{});

    const env = [_]ir.EnvVar{.{ .key = "PATH", .value = "/usr/bin:/bin" }};
    const sh = struct {
        fn action(comptime cmd: []const u8, ds: DepsetId, comptime out: []const u8) Action {
            return .{
                .argv = &.{ "/bin/sh", "-c", cmd },
                .env = &env,
                .input_depset = ds,
                .outputs = &.{out},
                .platform_properties = &.{},
            };
        }
    };
    const nodes = [_]ScheduledAction{
        .{ .id = "//a:bad#0", .action = sh.action("echo broken-a >&2; exit 3", empty, "out/bad_a.txt"), .depends_on = &.{} },
        .{ .id = "//b:bad#0", .action = sh.action("echo broken-b >&2; exit 4", empty, "out/bad_b.txt"), .depends_on = &.{} },
        .{ .id = "//c:mid#0", .action = sh.action("cp out/bad_a.txt out/mid.txt", after_bad_a, "out/mid.txt"), .depends_on = &.{0} },
        .{ .id = "//d:top#0", .action = sh.action("cat out/mid.txt out/ok.txt > out/top.txt", after_mid, "out/top.txt"), .depends_on = &.{ 2, 4 } },
        .{ .id = "//e:ok#0", .action = sh.action("echo ok > out/ok.txt", empty, "out/ok.txt"), .depends_on = &.{} },
    };

    var diag = diagnostic.Diagnostic.init(gpa);
    defer diag.deinit();
    var tree: @import("progress.zig").Tree = .{ .command = "build" };
    var sched = Scheduler.init(gpa, &cas, &ac, sb.executor(), .{
        .max_jobs = 2,
        .diagnostic = &diag,
        .log_root = root,
        .keep_going = true,
        .events = tree.listener(),
    });
    var rep = try sched.run(io, &nodes, &depsets, &artifacts);
    defer rep.deinit();

    const snap = tree.snapshot();
    try std.testing.expectEqual(@as(usize, 5), snap.counts.total);
    try std.testing.expectEqual(@as(usize, 5), snap.counts.completed);
    try std.testing.expectEqual(@as(usize, 2), snap.counts.failed);
    for (snap.slots) |slot| try std.testing.expect(slot == null);

    try std.testing.expectEqualSlices(Outcome, &.{ .failed, .failed, .skipped, .skipped, .succeeded }, rep.outcomes);
    try std.testing.expectEqual(@as(usize, 2), rep.stats.failed);
    try std.testing.expectEqual(@as(usize, 2), rep.stats.skipped);
    try std.testing.expectEqual(@as(usize, 1), rep.stats.executed);
    try std.testing.expect(rep.results[4] != null);
    try std.testing.expect(artifacts.getByPath("out/ok.txt").?.digest != null);

    const msg = diag.get().?;
    const a_at = std.mem.find(u8, msg, "action //a:bad#0 failed (exit code 3)").?;
    const b_at = std.mem.find(u8, msg, "\n\nerror: action //b:bad#0 failed (exit code 4)").?;
    try std.testing.expect(a_at == 0 and a_at < b_at);
    try std.testing.expect(std.mem.find(u8, msg, "broken-a") != null);
    try std.testing.expect(std.mem.find(u8, msg, "broken-b") != null);
    try std.testing.expect(std.mem.find(u8, msg, "//c:mid") == null);
    try tmp.dir.access(io, ".sindri/logs/a+bad=0.log", .{});
    try tmp.dir.access(io, ".sindri/logs/b+bad=0.log", .{});

    var fail_fast = Scheduler.init(gpa, &cas, &ac, sb.executor(), .{ .max_jobs = 1 });
    var artifacts2 = ArtifactRegistry.init(gpa);
    defer artifacts2.deinit();
    for ([_][]const u8{ "out/ok.txt", "out/bad_a.txt", "out/mid.txt", "out/bad_b.txt", "out/top.txt" }) |p| _ = try artifacts2.registerGenerated(p);
    try std.testing.expectError(error.ActionFailed, fail_fast.run(io, &nodes, &depsets, &artifacts2));
}

test "without keep_going an action that fails after the first failure still saves its log" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var ac = try ActionCache.init(io, gpa, root);
    defer ac.deinit(io);
    var warn_buf: Io.Writer.Allocating = .init(gpa);
    defer warn_buf.deinit();
    var sb = try executor_mod.SandboxExecutor.init(io, gpa, root, &cas, &ac);
    defer sb.deinit(io);
    sb.warn_writer = &warn_buf.writer;

    var depsets = DepsetStore.init(gpa);
    defer depsets.deinit();
    var artifacts = ArtifactRegistry.init(gpa);
    defer artifacts.deinit();
    _ = try artifacts.registerGenerated("out/first.txt");
    _ = try artifacts.registerGenerated("out/second.txt");
    const empty = try depsets.create(&.{}, &.{});

    const env = [_]ir.EnvVar{.{ .key = "PATH", .value = "/usr/bin:/bin" }};
    const sh = struct {
        fn action(comptime cmd: []const u8, ds: DepsetId, comptime out: []const u8) Action {
            return .{
                .argv = &.{ "/bin/sh", "-c", cmd },
                .env = &env,
                .input_depset = ds,
                .outputs = &.{out},
                .platform_properties = &.{},
            };
        }
    };
    const nodes = [_]ScheduledAction{
        .{ .id = "//b:second#0", .action = sh.action("sleep 1; echo broken-second >&2; exit 4", empty, "out/second.txt"), .depends_on = &.{} },
        .{ .id = "//a:first#0", .action = sh.action("echo broken-first >&2; exit 3", empty, "out/first.txt"), .depends_on = &.{} },
    };

    var diag = diagnostic.Diagnostic.init(gpa);
    defer diag.deinit();
    var sched = Scheduler.init(gpa, &cas, &ac, sb.executor(), .{
        .max_jobs = 2,
        .diagnostic = &diag,
        .log_root = root,
    });
    try std.testing.expectError(error.ActionFailed, sched.run(io, &nodes, &depsets, &artifacts));

    const msg = diag.get().?;
    try std.testing.expect(std.mem.find(u8, msg, "broken-first") != null);
    try std.testing.expect(std.mem.find(u8, msg, "broken-second") == null);
    const second = try tmp.dir.readFileAlloc(io, ".sindri/logs/b+second=0.log", gpa, .limited(1 << 16));
    defer gpa.free(second);
    try std.testing.expect(std.mem.find(u8, second, "broken-second") != null);
}

test "incompatible actions and their dependents end incompatible without running, and a failure skips nothing twice" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var ac = try ActionCache.init(io, gpa, root);
    defer ac.deinit(io);
    var warn_buf: Io.Writer.Allocating = .init(gpa);
    defer warn_buf.deinit();
    var sb = try executor_mod.SandboxExecutor.init(io, gpa, root, &cas, &ac);
    defer sb.deinit(io);
    sb.warn_writer = &warn_buf.writer;

    var depsets = DepsetStore.init(gpa);
    defer depsets.deinit();
    var artifacts = ArtifactRegistry.init(gpa);
    defer artifacts.deinit();
    for ([_][]const u8{ "out/native.txt", "out/dep.txt", "out/bad.txt", "out/both.txt", "out/ok.txt" }) |p| _ = try artifacts.registerGenerated(p);
    const empty = try depsets.create(&.{}, &.{});

    const env = [_]ir.EnvVar{.{ .key = "PATH", .value = "/usr/bin:/bin" }};
    const sh = struct {
        fn action(comptime cmd: []const u8, ds: DepsetId, comptime out: []const u8) Action {
            return .{ .argv = &.{ "/bin/sh", "-c", cmd }, .env = &env, .input_depset = ds, .outputs = &.{out}, .platform_properties = &.{} };
        }
    };
    const nodes = [_]ScheduledAction{
        .{ .id = "//n:native#0", .action = sh.action("echo native > out/native.txt", empty, "out/native.txt"), .depends_on = &.{4} },
        .{ .id = "//d:dep#0", .action = sh.action("echo dep > out/dep.txt", empty, "out/dep.txt"), .depends_on = &.{0} },
        .{ .id = "//f:bad#0", .action = sh.action("exit 3", empty, "out/bad.txt"), .depends_on = &.{} },
        .{ .id = "//x:both#0", .action = sh.action("echo both > out/both.txt", empty, "out/both.txt"), .depends_on = &.{ 1, 2 } },
        .{ .id = "//e:ok#0", .action = sh.action("echo ok > out/ok.txt", empty, "out/ok.txt"), .depends_on = &.{} },
    };

    var diag = diagnostic.Diagnostic.init(gpa);
    defer diag.deinit();
    var tree: @import("progress.zig").Tree = .{ .command = "build" };
    var sched = Scheduler.init(gpa, &cas, &ac, sb.executor(), .{
        .max_jobs = 2,
        .diagnostic = &diag,
        .log_root = root,
        .keep_going = true,
        .events = tree.listener(),
        .incompatible = &.{ 1, 0 },
    });
    var rep = try sched.run(io, &nodes, &depsets, &artifacts);
    defer rep.deinit();

    const snap = tree.snapshot();
    try std.testing.expectEqual(@as(usize, 5), snap.counts.completed);
    try std.testing.expectEqual(@as(usize, 1), snap.counts.failed);
    for (snap.slots) |slot| try std.testing.expect(slot == null);

    try std.testing.expectEqualSlices(Outcome, &.{ .incompatible, .incompatible, .failed, .incompatible, .succeeded }, rep.outcomes);
    try std.testing.expectEqual(ScheduleStats{ .total_actions = 5, .executed = 1, .failed = 1, .incompatible = 3 }, rep.stats);
    for ([_]usize{ 0, 1, 3 }) |i| try std.testing.expect(rep.results[i] == null);

    var artifacts2 = ArtifactRegistry.init(gpa);
    defer artifacts2.deinit();
    for ([_][]const u8{ "out/native.txt", "out/dep.txt", "out/bad.txt", "out/both.txt", "out/ok.txt" }) |p| _ = try artifacts2.registerGenerated(p);
    const chain = [_]ScheduledAction{
        .{ .id = "//e:ok#0", .action = nodes[4].action, .depends_on = &.{} },
        .{ .id = "//n:native#0", .action = nodes[0].action, .depends_on = &.{0} },
        .{ .id = "//d:dep#0", .action = nodes[1].action, .depends_on = &.{1} },
    };
    var plain = Scheduler.init(gpa, &cas, &ac, sb.executor(), .{ .max_jobs = 1, .incompatible = &.{1} });
    var rep2 = try plain.run(io, &chain, &depsets, &artifacts2);
    defer rep2.deinit();
    try std.testing.expectEqualSlices(Outcome, &.{ .cached, .incompatible, .incompatible }, rep2.outcomes);
    try std.testing.expect(rep2.results[1] == null);
}

test "the scheduler graph lists each action's dependents in action order and rejects cycles and invalid indexes" {
    const gpa = std.testing.allocator;
    const dummy: Action = .{
        .argv = &.{"/bin/true"},
        .env = &.{},
        .input_depset = 0,
        .outputs = &.{},
        .platform_properties = &.{},
    };
    const dag = [_]ScheduledAction{
        .{ .id = "a", .action = dummy, .depends_on = &.{} },
        .{ .id = "b", .action = dummy, .depends_on = &.{} },
        .{ .id = "c", .action = dummy, .depends_on = &.{ 1, 0 } },
        .{ .id = "d", .action = dummy, .depends_on = &.{} },
        .{ .id = "e", .action = dummy, .depends_on = &.{ 0, 2 } },
        .{ .id = "f", .action = dummy, .depends_on = &.{0} },
    };
    var graph = try Graph.init(gpa, &dag);
    defer graph.deinit(gpa);
    try graph.checkAcyclic(gpa);
    try std.testing.expectEqualSlices(usize, &.{ 2, 4, 5 }, graph.dependents(0));
    try std.testing.expectEqualSlices(usize, &.{2}, graph.dependents(1));
    try std.testing.expectEqualSlices(usize, &.{4}, graph.dependents(2));
    try std.testing.expectEqualSlices(usize, &.{}, graph.dependents(3));
    try std.testing.expectEqualSlices(usize, &.{}, graph.dependents(5));
    try std.testing.expectEqualSlices(usize, &.{ 0, 0, 2, 0, 2, 1 }, graph.in_degree);

    const cyclic = [_]ScheduledAction{
        .{ .id = "a", .action = dummy, .depends_on = &.{} },
        .{ .id = "b", .action = dummy, .depends_on = &.{ 0, 2 } },
        .{ .id = "c", .action = dummy, .depends_on = &.{1} },
    };
    var cyclic_graph = try Graph.init(gpa, &cyclic);
    defer cyclic_graph.deinit(gpa);
    try std.testing.expectError(error.ActionCycle, cyclic_graph.checkAcyclic(gpa));

    const self_loop = [_]ScheduledAction{.{ .id = "a", .action = dummy, .depends_on = &.{0} }};
    try std.testing.expectError(error.InvalidDependencyIndex, Graph.init(gpa, &self_loop));
    const out_of_range = [_]ScheduledAction{.{ .id = "a", .action = dummy, .depends_on = &.{1} }};
    try std.testing.expectError(error.InvalidDependencyIndex, Graph.init(gpa, &out_of_range));
}

test "writeActionOutput labels the block, ends each stream with a newline and skips empty ones" {
    var out: Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeActionOutput(&out.writer, "//a:b#0", false, "", "");
    try std.testing.expectEqualStrings("", out.written());
    try writeActionOutput(&out.writer, "//a:b#0", false, "out", "");
    try writeActionOutput(&out.writer, "//a:b#1", true, "", "warn\n");
    try writeActionOutput(&out.writer, "//a:b#2", true, "o\n", "e");
    try std.testing.expectEqualStrings(
        "From //a:b#0:\nout\nFrom //a:b#1 (cached):\nwarn\nFrom //a:b#2 (cached):\no\ne\n",
        out.written(),
    );
}

test "Scheduler prints each action's output in one block when executed and replays it on a cache hit" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var ac = try ActionCache.init(io, gpa, root);
    defer ac.deinit(io);
    var warn_buf: Io.Writer.Allocating = .init(gpa);
    defer warn_buf.deinit();
    var sb = try executor_mod.SandboxExecutor.init(io, gpa, root, &cas, &ac);
    defer sb.deinit(io);
    sb.warn_writer = &warn_buf.writer;

    var depsets = DepsetStore.init(gpa);
    defer depsets.deinit();
    const ds = try depsets.create(&.{}, &.{});

    const env = [_]ir.EnvVar{.{ .key = "PATH", .value = "/usr/bin:/bin" }};
    const noisy = "for i in 1 2 3; do echo \"$0 out $i\"; echo \"$0 err $i\" >&2; sleep 0.05; done; : > o";
    const ids = [_][]const u8{ "//p:a#0", "//p:b#0", "//p:c#0", "//p:quiet#0" };
    const argvs = [ids.len][]const []const u8{
        &.{ "/bin/sh", "-c", noisy, ids[0] },
        &.{ "/bin/sh", "-c", noisy, ids[1] },
        &.{ "/bin/sh", "-c", noisy, ids[2] },
        &.{ "/bin/sh", "-c", ": > o" },
    };
    var nodes: [ids.len]ScheduledAction = undefined;
    for (&nodes, ids, argvs) |*n, id, argv| n.* = .{
        .id = id,
        .action = .{
            .argv = argv,
            .env = &env,
            .input_depset = ds,
            .outputs = &.{"o"},
            .platform_properties = &.{},
        },
        .depends_on = &.{},
    };

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var sched = Scheduler.init(gpa, &cas, &ac, sb.executor(), .{ .max_jobs = 4, .action_output = &out.writer });

    for ([_]bool{ false, true }) |cached| {
        out.clearRetainingCapacity();
        var artifacts = ArtifactRegistry.init(gpa);
        defer artifacts.deinit();
        var rep = try sched.run(io, &nodes, &depsets, &artifacts);
        defer rep.deinit();
        try std.testing.expectEqual(@as(usize, if (cached) 4 else 0), rep.stats.cache_hits);

        for (ids[0..3]) |id| {
            var block: Io.Writer.Allocating = .init(gpa);
            defer block.deinit();
            try block.writer.print("From {s}{s}:\n", .{ id, if (cached) " (cached)" else "" });
            for ([_][]const u8{ "out", "err" }) |stream| {
                for (1..4) |line| try block.writer.print("{s} {s} {d}\n", .{ id, stream, line });
            }
            try std.testing.expect(std.mem.find(u8, out.written(), block.written()) != null);
        }
        try std.testing.expect(std.mem.find(u8, out.written(), "quiet") == null);
        try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, out.written(), "From "));
    }
}

test "Scheduler replays a stream past the in-memory limit whole, executed and on a cache hit" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var ac = try ActionCache.init(io, gpa, root);
    defer ac.deinit(io);
    var warn_buf: Io.Writer.Allocating = .init(gpa);
    defer warn_buf.deinit();
    var sb = try executor_mod.SandboxExecutor.init(io, gpa, root, &cas, &ac);
    defer sb.deinit(io);
    sb.warn_writer = &warn_buf.writer;

    var depsets = DepsetStore.init(gpa);
    defer depsets.deinit();
    const ds = try depsets.create(&.{}, &.{});

    const env = [_]ir.EnvVar{.{ .key = "PATH", .value = "/usr/bin:/bin" }};
    const ids = [_][]const u8{ "//p:big#0", "//p:small#0" };
    const argvs = [ids.len][]const []const u8{
        &.{ "/bin/sh", "-c", "yes 0123456789abcde | head -c 1048576; yes e | head -c 199999 >&2; printf x >&2; : > o" },
        &.{ "/bin/sh", "-c", "echo small; : > o" },
    };
    var nodes: [ids.len]ScheduledAction = undefined;
    for (&nodes, ids, argvs) |*n, id, argv| n.* = .{
        .id = id,
        .action = .{ .argv = argv, .env = &env, .input_depset = ds, .outputs = &.{"o"}, .platform_properties = &.{} },
        .depends_on = &.{},
    };

    var expected: Io.Writer.Allocating = .init(gpa);
    defer expected.deinit();
    for (0..1048576 / 16) |_| try expected.writer.writeAll("0123456789abcde\n");
    for (0..199999 / 2) |_| try expected.writer.writeAll("e\n");
    try expected.writer.writeAll("ex\n");

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var sched = Scheduler.init(gpa, &cas, &ac, sb.executor(), .{ .max_jobs = 2, .action_output = &out.writer });
    for ([_]bool{ false, true }) |cached| {
        out.clearRetainingCapacity();
        var artifacts = ArtifactRegistry.init(gpa);
        defer artifacts.deinit();
        var rep = try sched.run(io, &nodes, &depsets, &artifacts);
        defer rep.deinit();
        try std.testing.expectEqual(@as(usize, if (cached) 2 else 0), rep.stats.cache_hits);

        const suffix = if (cached) " (cached)" else "";
        const header = try std.fmt.allocPrint(gpa, "From //p:big#0{s}:\n", .{suffix});
        defer gpa.free(header);
        const small = try std.fmt.allocPrint(gpa, "From //p:small#0{s}:\nsmall\n", .{suffix});
        defer gpa.free(small);
        const at = std.mem.find(u8, out.written(), header).?;
        try std.testing.expectEqualStrings(expected.written(), out.written()[at + header.len ..][0..expected.written().len]);
        try std.testing.expect(std.mem.find(u8, out.written(), small) != null);
        try std.testing.expectEqual(header.len + expected.written().len + small.len, out.written().len);
    }
}

test "an action with attempts is tried again past the caches until it passes, keeping each failed try's log" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var ac = try ActionCache.init(io, gpa, root);
    defer ac.deinit(io);

    const Flaky = struct {
        calls: std.StringHashMapUnmanaged(u32) = .empty,
        skipped_lookups: std.ArrayList(bool) = .empty,
        cache_checks: usize = 0,

        fn execute(ptr: *anyopaque, _: Io, allocator: Allocator, req: ExecuteRequest) anyerror!ActionResult {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            const gop = try self.calls.getOrPut(std.testing.allocator, req.action.argv[0]);
            if (!gop.found_existing) gop.value_ptr.* = 0;
            gop.value_ptr.* += 1;
            try self.skipped_lookups.append(std.testing.allocator, req.skip_cache_lookup);
            const fail_first = try std.fmt.parseInt(u32, req.action.argv[1], 10);
            if (gop.value_ptr.* <= fail_first) {
                const term: failure_report.Termination = if (gop.value_ptr.* == 1) .{ .timed_out = 5 } else .{ .exited = 1 };
                try req.failure.?.record(allocator, term, "", "flaked\n");
                return error.ActionFailed;
            }
            return ActionResult.create(allocator, &.{}, 0, Digest.empty, Digest.empty);
        }

        fn checkCache(ptr: *anyopaque, _: Io, _: Allocator, _: ExecuteRequest) anyerror!?ActionResult {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.cache_checks += 1;
            return null;
        }

        const vtable: Executor.VTable = .{ .execute = execute, .check_cache = checkCache };
    };
    var flaky: Flaky = .{};
    defer flaky.calls.deinit(gpa);
    defer flaky.skipped_lookups.deinit(gpa);

    var depsets = DepsetStore.init(gpa);
    defer depsets.deinit();
    var artifacts = ArtifactRegistry.init(gpa);
    defer artifacts.deinit();
    const empty = try depsets.create(&.{}, &.{});
    const act = struct {
        fn of(comptime name: []const u8, comptime fail_first: []const u8, ds: DepsetId) Action {
            return .{ .argv = &.{ name, fail_first }, .env = &.{}, .input_depset = ds, .outputs = &.{}, .platform_properties = &.{} };
        }
    };
    const nodes = [_]ScheduledAction{
        .{ .id = "//p:flaky#0", .action = act.of("flaky", "2", empty), .depends_on = &.{}, .attempts = 3 },
        .{ .id = "//p:broken#0", .action = act.of("broken", "9", empty), .depends_on = &.{}, .attempts = 2 },
        .{ .id = "//p:once#0", .action = act.of("once", "1", empty), .depends_on = &.{} },
    };

    var diag = diagnostic.Diagnostic.init(gpa);
    defer diag.deinit();
    var sched = Scheduler.init(gpa, &cas, &ac, .{ .ptr = &flaky, .vtable = &Flaky.vtable }, .{
        .max_jobs = 1,
        .diagnostic = &diag,
        .log_root = root,
        .keep_going = true,
        .skip_local_action_cache = true,
    });
    var rep = try sched.run(io, &nodes, &depsets, &artifacts);
    defer rep.deinit();

    try std.testing.expectEqualSlices(Outcome, &.{ .succeeded, .failed, .timed_out }, rep.outcomes);
    try std.testing.expectEqual(@as(usize, 2), rep.stats.failed);
    try std.testing.expectEqual(@as(usize, 3), flaky.cache_checks);
    try std.testing.expectEqualSlices(bool, &.{ false, true, true, false, true, false }, flaky.skipped_lookups.items);

    const tries = rep.failed_attempts[0];
    try std.testing.expectEqual(@as(usize, 2), tries.len);
    try std.testing.expect(std.mem.endsWith(u8, tries[1].log_path.?, ".sindri/logs/p+flaky=0.attempt-2.log"));
    try tmp.dir.access(io, ".sindri/logs/p+flaky=0.attempt-1.log", .{});

    try std.testing.expectEqual(@as(usize, 1), rep.failed_attempts[1].len);
    try std.testing.expect(std.mem.find(u8, diag.get().?, ".sindri/logs/p+broken=0.attempt-2.log") != null);
    try std.testing.expectEqual(@as(usize, 0), rep.failed_attempts[2].len);
    try tmp.dir.access(io, ".sindri/logs/p+once=0.log", .{});
}

test "a warning written while a large action output is replayed lands after the whole block" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const chunk_size = @import("captured_stream.zig").chunk_size;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const content = try gpa.alloc(u8, 3 * chunk_size);
    defer gpa.free(content);
    @memset(content, 'a');
    content[content.len - 1] = '\n';
    try tmp.dir.writeFile(io, .{ .sub_path = "blob", .data = content });
    var blob = try tmp.dir.openFile(io, "blob", .{});
    defer blob.close(io);
    const stream: Stream = .{ .file = .{ .file = blob, .digest = Digest.fromBytes(content) } };

    const out = try tmp.dir.createFile(io, "out", .{ .read = true });
    defer out.close(io);
    var shared: progress.LockedWriter = .init(io, out, &.{});

    const Gate = struct {
        io: Io,
        shared: *Io.Writer,
        started: std.atomic.Value(bool) = .init(false),
        warned: std.atomic.Value(bool) = .init(false),
        thread: ?std.Thread = null,
        interface: Io.Writer,

        fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
            const self: *@This() = @alignCast(@fieldParentPtr("interface", w));
            const n = try self.shared.writeSplat(data, splat);
            if (self.thread == null) {
                self.thread = std.Thread.spawn(.{}, warn, .{self}) catch return error.WriteFailed;
                while (!self.started.load(.acquire)) std.Thread.yield() catch {};
                for (0..100) |_| {
                    if (self.warned.load(.acquire)) break;
                    self.io.sleep(.fromMilliseconds(1), .awake) catch break;
                }
            }
            return n;
        }

        fn warn(self: *@This()) void {
            self.started.store(true, .release);
            self.shared.writeAll("warning: fallback\n") catch {};
            self.warned.store(true, .release);
        }
    };
    var gate: Gate = .{ .io = io, .shared = &shared.interface, .interface = .{ .vtable = &.{ .drain = Gate.drain }, .buffer = &.{} } };
    defer if (gate.thread) |t| t.join();

    try writeActionOutputStreams(io, &gate.interface, "//p:big#0", false, stream, .empty);
    gate.thread.?.join();
    gate.thread = null;

    const text = try tmp.dir.readFileAlloc(io, "out", gpa, .unlimited);
    defer gpa.free(text);
    const header = "From //p:big#0:\n";
    try std.testing.expectEqual(header.len + content.len + "warning: fallback\n".len, text.len);
    try std.testing.expectEqualStrings(header, text[0..header.len]);
    try std.testing.expectEqualStrings(content, text[header.len..][0..content.len]);
    try std.testing.expectEqualStrings("warning: fallback\n", text[header.len + content.len ..]);
}

test "an action cache hit leaves the input tree's directory blobs out of the CAS, and an executor checking its own cache sees them" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var ac = try ActionCache.init(io, gpa, root);
    defer ac.deinit(io);

    var depsets = DepsetStore.init(gpa);
    defer depsets.deinit();
    var artifacts = ArtifactRegistry.init(gpa);
    defer artifacts.deinit();
    const src = try artifacts.registerSource("pkg/sub/a.txt", try cas.putBytes(io, "A"), false);
    const ds = try depsets.create(&.{src}, &.{});
    const action: Action = .{ .argv = &.{"never-run"}, .env = &.{}, .input_depset = ds, .outputs = &.{}, .platform_properties = &.{} };

    var entries: [1]merkle.TreeEntry = undefined;
    try artifacts.treeEntries(&.{src}, &entries);
    var tree = try merkle.buildTree(gpa, &entries);
    defer tree.deinit();
    var cached = try ActionResult.create(gpa, &.{}, 0, try cas.putBytes(io, ""), Digest.empty);
    defer cached.deinit();
    try ac.put(io, try action_cache.computeActionDigest(gpa, action, tree.root_digest), &cached);

    const Probe = struct {
        cas: *const LocalCas,
        checks: usize = 0,
        tree_stored: bool = false,

        fn execute(_: *anyopaque, _: Io, _: Allocator, _: ExecuteRequest) anyerror!ActionResult {
            return error.ActionFailed;
        }

        fn checkCache(ptr: *anyopaque, probe_io: Io, _: Allocator, req: ExecuteRequest) anyerror!?ActionResult {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.checks += 1;
            self.tree_stored = self.cas.contains(probe_io, req.input_root_digest);
            return null;
        }

        const local_vtable: Executor.VTable = .{ .execute = execute };
        const remote_vtable: Executor.VTable = .{ .execute = execute, .check_cache = checkCache };
    };
    const nodes = [_]ScheduledAction{.{ .id = "//pkg:a#0", .action = action, .depends_on = &.{} }};

    var local: Probe = .{ .cas = &cas };
    var local_sched = Scheduler.init(gpa, &cas, &ac, .{ .ptr = &local, .vtable = &Probe.local_vtable }, .{ .max_jobs = 1 });
    var local_rep = try local_sched.run(io, &nodes, &depsets, &artifacts);
    defer local_rep.deinit();
    try std.testing.expectEqual(@as(usize, 1), local_rep.stats.cache_hits);
    try std.testing.expect(!cas.contains(io, tree.root_digest));

    var remote: Probe = .{ .cas = &cas };
    var remote_sched = Scheduler.init(gpa, &cas, &ac, .{ .ptr = &remote, .vtable = &Probe.remote_vtable }, .{ .max_jobs = 1 });
    var remote_rep = try remote_sched.run(io, &nodes, &depsets, &artifacts);
    defer remote_rep.deinit();
    try std.testing.expectEqual(@as(usize, 1), remote_rep.stats.cache_hits);
    try std.testing.expectEqual(@as(usize, 1), remote.checks);
    try std.testing.expect(remote.tree_stored);
    for (tree.blobs) |blob| try std.testing.expect(cas.contains(io, blob.digest));
}
