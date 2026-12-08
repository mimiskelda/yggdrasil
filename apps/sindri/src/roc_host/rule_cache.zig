const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const digest_mod = @import("../cas/digest.zig");
const local_cas = @import("../cas/local_cas.zig");
const depset_mod = @import("../depset/depset.zig");
const ir = @import("../engine/ir.zig");
const diagnostic = @import("../engine/diagnostic.zig");
const wasm_host = @import("wasm_host.zig");
const eval_pack = @import("eval_pack.zig");
const rule_file = @import("../loader/rule_file.zig");

pub const Digest = digest_mod.Digest;
pub const LocalCas = local_cas.LocalCas;
pub const DepsetStore = depset_mod.DepsetStore;
pub const ArtifactRegistry = wasm_host.ArtifactRegistry;
pub const WasmHost = wasm_host.WasmHost;
pub const RuleInput = wasm_host.RuleInput;
pub const DepProviders = wasm_host.DepProviders;
pub const Diagnostic = diagnostic.Diagnostic;

pub const RuleCacheError = error{
    RocCompileFailed,
    RocNotFound,
    ZigCompileFailed,
    ZigNotFound,
};

pub const CacheStats = struct {
    compile_hits: usize = 0,
    compile_misses: usize = 0,
    compile_remote_hits: usize = 0,
    eval_hits: usize = 0,
    eval_misses: usize = 0,
    module_compiles: usize = 0,
    module_loads: usize = 0,
};

pub const CompileFn = *const fn (
    ctx: *anyopaque,
    io: Io,
    allocator: Allocator,
    roc_source_path: []const u8,
) anyerror![]u8;

pub const RuleCompiler = struct {
    ctx: *anyopaque,
    compileFn: CompileFn,
};

pub const RemoteRules = struct {
    ctx: *anyopaque,
    fetchFn: *const fn (ctx: *anyopaque, io: Io, allocator: Allocator, key: Digest) Allocator.Error!?Digest,
    storeFn: *const fn (ctx: *anyopaque, io: Io, allocator: Allocator, key: Digest, wasm: Digest) void,
};

pub const remote_rule_output = "rule.wasm";

pub fn remoteRuleKey(compile_key: [32]u8) Digest {
    const hex = std.fmt.bytesToHex(compile_key, .lower);
    return Digest.fromBytes("sindri-rule-wasm\x00v1\x00" ++ hex);
}

pub const max_concurrent_remote_fetches = 16;

pub const roc_not_found_message = "roc not found; install the mise-pinned roc or set SINDRI_ROC";

pub const zig_not_found_message = "zig not found; install the mise-pinned zig or set SINDRI_ZIG";

pub const zig_cache_subdir = "zig-rules";

pub const platform_inputs_prefix = "platform/targets/";

pub fn isRuleCompileInput(rel_path: []const u8) bool {
    return std.mem.endsWith(u8, rel_path, ".roc") or std.mem.startsWith(u8, rel_path, platform_inputs_prefix);
}

pub const RulesContextHasher = struct {
    hasher: Sha256 = Sha256.init(.{}),

    pub fn addFile(self: *RulesContextHasher, rel_path: []const u8, contents: []const u8) void {
        self.hasher.update("file\x00");
        updateLenPrefixed(&self.hasher, rel_path);
        updateLenPrefixed(&self.hasher, contents);
    }

    pub fn finish(self: *RulesContextHasher, roc_version: []const u8) [32]u8 {
        self.hasher.update("roc-version\x00");
        updateLenPrefixed(&self.hasher, roc_version);
        var out: [32]u8 = undefined;
        self.hasher.final(&out);
        return out;
    }
};

fn updateLenPrefixed(hasher: *Sha256, bytes: []const u8) void {
    var len_buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &len_buf, @intCast(bytes.len), .little);
    hasher.update(&len_buf);
    hasher.update(bytes);
}

pub fn computeCompileCacheKey(rule_source: []const u8, context_digest: [32]u8) [32]u8 {
    var hasher = Sha256.init(.{});
    hasher.update(rule_source);
    hasher.update(&context_digest);
    var out: [32]u8 = undefined;
    hasher.final(&out);
    return out;
}

pub fn computeEvalCacheKey(rule_wasm_digest: Digest, input_json: []const u8) [32]u8 {
    var hasher = Sha256.init(.{});
    hasher.update("sindri-eval-v3");
    hasher.update(&rule_wasm_digest.hash);
    var size_buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &size_buf, rule_wasm_digest.size_bytes, .little);
    hasher.update(&size_buf);
    hasher.update(input_json);
    var out: [32]u8 = undefined;
    hasher.final(&out);
    return out;
}

pub fn computeModuleCacheKey(wasm_digest: Digest, tag: []const u8) [32]u8 {
    var hasher = Sha256.init(.{});
    hasher.update("sindri-module-v1");
    hasher.update(&wasm_digest.hash);
    var size_buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &size_buf, wasm_digest.size_bytes, .little);
    hasher.update(&size_buf);
    updateLenPrefixed(&hasher, tag);
    var out: [32]u8 = undefined;
    hasher.final(&out);
    return out;
}

pub fn computeRulesContextDigest(
    io: Io,
    allocator: Allocator,
    rules_dir_abs: []const u8,
    roc_version: []const u8,
) ![32]u8 {
    var dir = try Io.Dir.openDirAbsolute(io, rules_dir_abs, .{ .iterate = true });
    defer dir.close(io);

    var paths: std.ArrayList([]u8) = .empty;
    defer {
        for (paths.items) |p| allocator.free(p);
        paths.deinit(allocator);
    }
    try collectCompileInputs(io, allocator, dir, "", &paths);
    std.mem.sort([]u8, paths.items, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);

    var hasher: RulesContextHasher = .{};
    for (paths.items) |rel| {
        const contents = try dir.readFileAlloc(io, rel, allocator, .unlimited);
        defer allocator.free(contents);
        hasher.addFile(rel, contents);
    }
    return hasher.finish(roc_version);
}

pub fn computeZigRulesContextDigest(
    io: Io,
    allocator: Allocator,
    rules_dir_abs: []const u8,
    zig_version: []const u8,
) ![32]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var dir = try Io.Dir.openDirAbsolute(io, rules_dir_abs, .{ .iterate = true });
    defer dir.close(io);

    var paths: std.ArrayList([]u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        const file = rule_file.split(entry.name) orelse continue;
        if (file.lang == .zig) try paths.append(a, try a.dupe(u8, entry.name));
    }
    const library_src = rule_file.zig_library_dir ++ "/src";
    if (dir.openDir(io, library_src, .{ .iterate = true })) |src_dir| {
        var sub = src_dir;
        defer sub.close(io);
        var walker = try sub.walk(a);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file and entry.kind != .sym_link) continue;
            if (!std.mem.endsWith(u8, entry.path, ".zig") or std.mem.startsWith(u8, entry.basename, ".")) continue;
            try paths.append(a, try std.fmt.allocPrint(a, library_src ++ "/{s}", .{entry.path}));
        }
    } else |err| switch (err) {
        error.FileNotFound, error.NotDir => {},
        else => return err,
    }
    std.mem.sort([]u8, paths.items, {}, struct {
        fn lt(_: void, l: []u8, r: []u8) bool {
            return std.mem.order(u8, l, r) == .lt;
        }
    }.lt);

    var hasher = Sha256.init(.{});
    hasher.update("sindri-zig-rules-v1\x00");
    for (paths.items) |rel| {
        const contents = try dir.readFileAlloc(io, rel, a, .unlimited);
        hasher.update("file\x00");
        updateLenPrefixed(&hasher, rel);
        updateLenPrefixed(&hasher, contents);
    }
    hasher.update("zig-version\x00");
    updateLenPrefixed(&hasher, zig_version);
    var out: [32]u8 = undefined;
    hasher.final(&out);
    return out;
}

fn collectCompileInputs(io: Io, allocator: Allocator, dir: Io.Dir, prefix: []const u8, out: *std.ArrayList([]u8)) !void {
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.name.len == 0 or entry.name[0] == '.') continue;
        const rel = if (prefix.len == 0)
            try allocator.dupe(u8, entry.name)
        else
            try std.fmt.allocPrint(allocator, "{s}/{s}", .{ prefix, entry.name });
        switch (entry.kind) {
            .directory => {
                defer allocator.free(rel);
                var sub = try dir.openDir(io, entry.name, .{ .iterate = true });
                defer sub.close(io);
                try collectCompileInputs(io, allocator, sub, rel, out);
            },
            .file, .sym_link => {
                if (!isRuleCompileInput(rel)) {
                    allocator.free(rel);
                    continue;
                }
                out.append(allocator, rel) catch |err| {
                    allocator.free(rel);
                    return err;
                };
            },
            else => allocator.free(rel),
        }
    }
}

pub fn queryRocVersion(io: Io, allocator: Allocator, roc_bin: []const u8, diag: ?*Diagnostic) ![]u8 {
    const res = std.process.run(allocator, io, .{
        .argv = &.{ roc_bin, "version" },
    }) catch |err| switch (err) {
        error.FileNotFound => {
            diagnostic.report(diag, "{s} (tried `{s}`)", .{ roc_not_found_message, roc_bin });
            return error.RocNotFound;
        },
        else => return err,
    };
    defer allocator.free(res.stderr);
    errdefer allocator.free(res.stdout);
    if (!res.term.success()) {
        diagnostic.report(diag, "`{s} version` failed: {s}", .{ roc_bin, std.mem.trim(u8, res.stderr, " \t\r\n") });
        return error.RocCompileFailed;
    }
    return res.stdout;
}

pub fn queryZigVersion(io: Io, allocator: Allocator, zig_bin: []const u8, diag: ?*Diagnostic) ![]u8 {
    const res = std.process.run(allocator, io, .{
        .argv = &.{ zig_bin, "version" },
    }) catch |err| switch (err) {
        error.FileNotFound => {
            diagnostic.report(diag, "{s} (tried `{s}`)", .{ zig_not_found_message, zig_bin });
            return error.ZigNotFound;
        },
        else => return err,
    };
    defer allocator.free(res.stderr);
    errdefer allocator.free(res.stdout);
    if (!res.term.success()) {
        diagnostic.report(diag, "`{s} version` failed: {s}", .{ zig_bin, std.mem.trim(u8, res.stderr, " \t\r\n") });
        return error.ZigCompileFailed;
    }
    return res.stdout;
}

pub const RuleEngine = struct {
    io: Io,
    allocator: Allocator,
    cas: *LocalCas,
    host: *WasmHost,
    rules_cache_dir: Io.Dir,
    eval_cache_dir: Io.Dir,
    modules_cache_dir: Io.Dir,
    compiler: ?RuleCompiler = null,
    remote: ?RemoteRules = null,
    roc_bin: []const u8 = "roc",
    zig_bin: []const u8 = "zig",
    context_digest: [32]u8 = @splat(0),
    overlay_root: ?[]const u8 = null,
    overlay_context_digest: [32]u8 = @splat(0),
    zig_context_digest: [32]u8 = @splat(0),
    zig_overlay_context_digest: [32]u8 = @splat(0),
    stats: CacheStats = .{},
    remote_missed: std.AutoHashMapUnmanaged([32]u8, void) = .empty,
    failed: std.StringHashMapUnmanaged(Failure) = .empty,
    max_jobs: ?usize = null,
    compiled: std.StringHashMapUnmanaged(struct { context_digest: [32]u8, wasm: Digest }) = .empty,
    pack: ?eval_pack.EvalPack = null,

    pub fn init(io: Io, allocator: Allocator, cas: *LocalCas, host: *WasmHost) !RuleEngine {
        const rules_path = try Io.Dir.path.join(allocator, &.{ cas.store_path, "cache", "rules" });
        defer allocator.free(rules_path);
        const eval_path = try Io.Dir.path.join(allocator, &.{ cas.store_path, "cache", "eval" });
        defer allocator.free(eval_path);

        const modules_path = try Io.Dir.path.join(allocator, &.{ cas.store_path, "cache", "modules" });
        defer allocator.free(modules_path);

        try Io.Dir.cwd().createDirPath(io, rules_path);
        try Io.Dir.cwd().createDirPath(io, eval_path);
        try Io.Dir.cwd().createDirPath(io, modules_path);

        var rules_dir = try Io.Dir.openDirAbsolute(io, rules_path, .{ .iterate = true });
        errdefer rules_dir.close(io);
        var eval_dir = try Io.Dir.openDirAbsolute(io, eval_path, .{ .iterate = true });
        errdefer eval_dir.close(io);
        var modules_dir = try Io.Dir.openDirAbsolute(io, modules_path, .{});
        errdefer modules_dir.close(io);

        return .{
            .io = io,
            .allocator = allocator,
            .cas = cas,
            .host = host,
            .rules_cache_dir = rules_dir,
            .eval_cache_dir = eval_dir,
            .modules_cache_dir = modules_dir,
        };
    }

    pub fn deinit(self: *RuleEngine) void {
        self.rules_cache_dir.close(self.io);
        self.eval_cache_dir.close(self.io);
        self.modules_cache_dir.close(self.io);
        var it = self.compiled.keyIterator();
        while (it.next()) |k| self.allocator.free(k.*);
        self.compiled.deinit(self.allocator);
        self.remote_missed.deinit(self.allocator);
        var failures = self.failed.iterator();
        while (failures.next()) |f| {
            self.allocator.free(f.key_ptr.*);
            if (f.value_ptr.message) |m| self.allocator.free(m);
        }
        self.failed.deinit(self.allocator);
        if (self.pack) |*p| p.deinit();
        self.* = undefined;
    }

    pub fn contextFor(self: *const RuleEngine, source_path: []const u8) [32]u8 {
        const lang = rule_file.Lang.ofPath(source_path) orelse .roc;
        const in_overlay = if (self.overlay_root) |root|
            source_path.len > root.len and std.mem.startsWith(u8, source_path, root) and source_path[root.len] == '/'
        else
            false;
        return switch (lang) {
            .roc => if (in_overlay) self.overlay_context_digest else self.context_digest,
            .zig => if (in_overlay) self.zig_overlay_context_digest else self.zig_context_digest,
        };
    }

    pub fn compileRule(self: *RuleEngine, roc_source_path: []const u8, diag: ?*Diagnostic) !Digest {
        const context = self.contextFor(roc_source_path);
        if (self.compiled.get(roc_source_path)) |entry| {
            if (std.mem.eql(u8, &entry.context_digest, &context)) return entry.wasm;
        }
        if (self.failed.get(roc_source_path)) |f| {
            if (std.mem.eql(u8, &f.context_digest, &context)) {
                if (f.message) |m| diagnostic.report(diag, "{s}", .{m});
                return f.err;
            }
        }
        const wasm = try self.compileRuleUncached(roc_source_path, diag);
        try self.remember(roc_source_path, wasm);
        return wasm;
    }

    fn remember(self: *RuleEngine, roc_source_path: []const u8, wasm: Digest) Allocator.Error!void {
        const gop = try self.compiled.getOrPut(self.allocator, roc_source_path);
        if (!gop.found_existing) {
            gop.key_ptr.* = self.allocator.dupe(u8, roc_source_path) catch |err| {
                self.compiled.removeByPtr(gop.key_ptr);
                return err;
            };
        }
        gop.value_ptr.* = .{ .context_digest = self.contextFor(roc_source_path), .wasm = wasm };
    }

    const Prefetch = struct {
        path: []const u8,
        key: [32]u8,
        wasm: ?Digest = null,
        out_of_memory: bool = false,
    };

    pub fn prefetchRemote(self: *RuleEngine, roc_source_paths: []const []const u8) Allocator.Error!void {
        const remote = self.remote orelse return;
        var wanted: std.ArrayList(Prefetch) = .empty;
        defer wanted.deinit(self.allocator);
        for (roc_source_paths) |path| {
            const context = self.contextFor(path);
            if (self.compiled.get(path)) |entry| {
                if (std.mem.eql(u8, &entry.context_digest, &context)) continue;
            }
            const src = Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .unlimited) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            defer self.allocator.free(src);
            const key = computeCompileCacheKey(src, context);
            const key_hex = std.fmt.bytesToHex(key, .lower);
            if (self.readDigestIndex(self.rules_cache_dir, &key_hex)) |local| {
                if (self.cas.contains(self.io, local)) continue;
            }
            if (self.remote_missed.contains(key)) continue;
            for (wanted.items) |w| {
                if (std.mem.eql(u8, &w.key, &key)) break;
            } else try wanted.append(self.allocator, .{ .path = path, .key = key });
        }
        if (wanted.items.len == 0) return;

        var next: std.atomic.Value(usize) = .init(0);
        {
            var group: Io.Group = .init;
            defer group.cancel(self.io);
            const helpers = @min(wanted.items.len, max_concurrent_remote_fetches) - 1;
            for (0..helpers) |_| {
                group.concurrent(self.io, fetchWorker, .{ remote, self.io, self.allocator, wanted.items, &next }) catch break;
            }
            fetchWorker(remote, self.io, self.allocator, wanted.items, &next);
            group.await(self.io) catch {};
        }

        for (wanted.items) |w| {
            if (w.out_of_memory) return error.OutOfMemory;
            if (w.wasm) |wasm| if (try self.validWasm(wasm)) {
                self.stats.compile_remote_hits += 1;
                const key_hex = std.fmt.bytesToHex(w.key, .lower);
                self.writeDigestIndex(self.rules_cache_dir, &key_hex, wasm);
                try self.remember(w.path, wasm);
                continue;
            };
            try self.remote_missed.put(self.allocator, w.key, {});
        }
    }

    fn fetchWorker(remote: RemoteRules, io: Io, allocator: Allocator, items: []Prefetch, next: *std.atomic.Value(usize)) void {
        while (true) {
            const i = next.fetchAdd(1, .monotonic);
            if (i >= items.len) return;
            items[i].wasm = remote.fetchFn(remote.ctx, io, allocator, remoteRuleKey(items[i].key)) catch {
                items[i].out_of_memory = true;
                continue;
            };
        }
    }

    const Failure = struct {
        context_digest: [32]u8,
        err: RuleCacheError,
        message: ?[]u8,
    };

    const Build = struct {
        path: []const u8,
        key: [32]u8,
        wasm: ?Digest = null,
        built: bool = false,
        module: ?*wasm_host.Module = null,
        err: ?anyerror = null,
        message: ?[]u8 = null,
    };

    pub fn compileRules(self: *RuleEngine, roc_source_paths: []const []const u8) Allocator.Error!void {
        var items: std.ArrayList(Build) = .empty;
        defer {
            for (items.items) |b| {
                if (b.message) |m| self.allocator.free(m);
                if (b.module) |m| self.host.deleteModule(m);
            }
            items.deinit(self.allocator);
        }
        for (roc_source_paths) |path| {
            const context = self.contextFor(path);
            if (self.failed.get(path)) |f| {
                if (std.mem.eql(u8, &f.context_digest, &context)) continue;
            }
            if (self.compiled.get(path)) |entry| {
                if (std.mem.eql(u8, &entry.context_digest, &context)) {
                    if (self.needsModule(entry.wasm)) try items.append(self.allocator, .{ .path = path, .key = @splat(0), .wasm = entry.wasm });
                    continue;
                }
            }
            const src = Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .unlimited) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            defer self.allocator.free(src);
            const key = computeCompileCacheKey(src, context);
            const key_hex = std.fmt.bytesToHex(key, .lower);
            if (self.readDigestIndex(self.rules_cache_dir, &key_hex)) |local| {
                if (self.cas.contains(self.io, local)) {
                    self.stats.compile_hits += 1;
                    try self.remember(path, local);
                    if (self.needsModule(local)) try items.append(self.allocator, .{ .path = path, .key = key, .wasm = local });
                    continue;
                }
            }
            for (items.items) |b| {
                if (b.wasm == null and std.mem.eql(u8, &b.key, &key)) break;
            } else try items.append(self.allocator, .{ .path = path, .key = key });
        }
        if (items.items.len == 0) return;

        const jobs = @max(1, @min(items.items.len, self.max_jobs orelse (std.Thread.getCpuCount() catch 4)));
        var next: std.atomic.Value(usize) = .init(0);
        {
            var group: Io.Group = .init;
            defer group.cancel(self.io);
            for (0..jobs - 1) |_| {
                group.concurrent(self.io, buildWorker, .{ self, items.items, &next }) catch break;
            }
            buildWorker(self, items.items, &next);
            group.await(self.io) catch {};
        }

        for (items.items) |*b| {
            if (b.built) {
                const wasm = b.wasm.?;
                self.stats.compile_misses += 1;
                const key_hex = std.fmt.bytesToHex(b.key, .lower);
                self.writeDigestIndex(self.rules_cache_dir, &key_hex, wasm);
                if (self.remote) |remote| remote.storeFn(remote.ctx, self.io, self.allocator, remoteRuleKey(b.key), wasm);
                try self.remember(b.path, wasm);
            } else if (b.err) |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.RocCompileFailed => try self.recordFailure(b, error.RocCompileFailed),
                error.RocNotFound => try self.recordFailure(b, error.RocNotFound),
                error.ZigCompileFailed => try self.recordFailure(b, error.ZigCompileFailed),
                error.ZigNotFound => try self.recordFailure(b, error.ZigNotFound),
                else => {},
            };
            const module = b.module orelse continue;
            b.module = null;
            const wasm = b.wasm.?;
            if (self.host.cachedModule(wasm.hash) != null) {
                self.host.deleteModule(module);
                continue;
            }
            self.stats.module_compiles += 1;
            const added = try self.host.addModule(wasm.hash, module);
            const key_hex = std.fmt.bytesToHex(computeModuleCacheKey(wasm, WasmHost.serialized_module_tag), .lower);
            self.persistModule(added, &key_hex) catch {};
        }
    }

    fn recordFailure(self: *RuleEngine, b: *Build, err: RuleCacheError) Allocator.Error!void {
        self.stats.compile_misses += 1;
        const gop = try self.failed.getOrPut(self.allocator, b.path);
        if (gop.found_existing) {
            if (gop.value_ptr.message) |m| self.allocator.free(m);
        } else {
            gop.key_ptr.* = self.allocator.dupe(u8, b.path) catch |e| {
                self.failed.removeByPtr(gop.key_ptr);
                return e;
            };
        }
        gop.value_ptr.* = .{ .context_digest = self.contextFor(b.path), .err = err, .message = b.message };
        b.message = null;
    }

    fn buildWorker(self: *const RuleEngine, items: []Build, next: *std.atomic.Value(usize)) void {
        while (true) {
            const i = next.fetchAdd(1, .monotonic);
            if (i >= items.len) return;
            self.build(&items[i]);
        }
    }

    fn build(self: *const RuleEngine, b: *Build) void {
        const bytes = if (b.wasm) |wasm|
            self.cas.getBytes(self.io, self.allocator, wasm) catch return
        else blk: {
            var diag = Diagnostic.init(self.allocator);
            defer diag.deinit();
            const wasm_bytes = self.buildWasm(b.path, &diag) catch |err| {
                b.err = err;
                b.message = diag.message;
                diag.message = null;
                return;
            };
            b.wasm = self.cas.putBytes(self.io, wasm_bytes) catch |err| {
                self.allocator.free(wasm_bytes);
                b.err = err;
                return;
            };
            b.built = true;
            if (!self.needsModule(b.wasm.?)) {
                self.allocator.free(wasm_bytes);
                return;
            }
            break :blk wasm_bytes;
        };
        defer self.allocator.free(bytes);
        b.module = self.host.compileModule(bytes, null) catch null;
    }

    fn needsModule(self: *const RuleEngine, wasm: Digest) bool {
        if (self.host.cachedModule(wasm.hash) != null) return false;
        const key_hex = std.fmt.bytesToHex(computeModuleCacheKey(wasm, WasmHost.serialized_module_tag), .lower);
        const serialized = self.readDigestIndex(self.modules_cache_dir, &key_hex) orelse return true;
        return !self.cas.contains(self.io, serialized);
    }

    fn buildWasm(self: *const RuleEngine, source_path: []const u8, diag: ?*Diagnostic) ![]u8 {
        if (self.compiler) |comp| return comp.compileFn(comp.ctx, self.io, self.allocator, source_path);
        return switch (rule_file.Lang.ofPath(source_path) orelse .roc) {
            .roc => self.invokeRocBuildWasm(source_path, diag),
            .zig => self.invokeZigBuildWasm(source_path, diag),
        };
    }

    fn compileRuleUncached(self: *RuleEngine, roc_source_path: []const u8, diag: ?*Diagnostic) !Digest {
        const src_bytes = try Io.Dir.cwd().readFileAlloc(self.io, roc_source_path, self.allocator, .unlimited);
        defer self.allocator.free(src_bytes);
        const key = computeCompileCacheKey(src_bytes, self.contextFor(roc_source_path));
        const key_hex = std.fmt.bytesToHex(key, .lower);

        if (self.readDigestIndex(self.rules_cache_dir, &key_hex)) |cached_wasm_digest| {
            if (self.cas.contains(self.io, cached_wasm_digest)) {
                self.stats.compile_hits += 1;
                return cached_wasm_digest;
            }
        }

        const remote_key = remoteRuleKey(key);
        if (self.remote) |remote| if (!self.remote_missed.contains(key)) {
            if (try remote.fetchFn(remote.ctx, self.io, self.allocator, remote_key)) |wasm_digest| {
                if (try self.validWasm(wasm_digest)) {
                    self.stats.compile_remote_hits += 1;
                    self.writeDigestIndex(self.rules_cache_dir, &key_hex, wasm_digest);
                    return wasm_digest;
                }
            }
        };

        self.stats.compile_misses += 1;
        const wasm_bytes = try self.buildWasm(roc_source_path, diag);
        defer self.allocator.free(wasm_bytes);

        const wasm_digest = try self.cas.putBytes(self.io, wasm_bytes);
        self.writeDigestIndex(self.rules_cache_dir, &key_hex, wasm_digest);
        if (self.remote) |remote| remote.storeFn(remote.ctx, self.io, self.allocator, remote_key, wasm_digest);
        return wasm_digest;
    }

    fn validWasm(self: *RuleEngine, digest: Digest) Allocator.Error!bool {
        const bytes = self.cas.getBytes(self.io, self.allocator, digest) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        defer self.allocator.free(bytes);
        return self.host.validModule(bytes);
    }

    pub fn evaluateRule(
        self: *RuleEngine,
        rule_wasm_digest: Digest,
        input: RuleInput,
        depsets: *DepsetStore,
        artifacts: *ArtifactRegistry,
        diag: ?*Diagnostic,
    ) !ir.RuleOutput {
        var canon_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer canon_arena.deinit();
        const canon = try wasm_host.canonicalizeInput(canon_arena.allocator(), input);
        const input_json = try canon.input.toJsonAlloc(self.allocator);
        defer self.allocator.free(input_json);
        const key = computeEvalCacheKey(rule_wasm_digest, input_json);
        const key_hex = std.fmt.bytesToHex(key, .lower);
        const pack = try self.loadedPack();

        if (try pack.lookup(key)) |cached_json| {
            self.stats.eval_hits += 1;
            return wasm_host.materializeGuestOutput(self.allocator, cached_json, depsets, artifacts, canon.ids, diag);
        }
        if (self.readDigestIndex(self.eval_cache_dir, &key_hex)) |cached_out_digest| {
            if (self.cas.getBytes(self.io, self.allocator, cached_out_digest)) |cached_json| {
                defer self.allocator.free(cached_json);
                self.stats.eval_hits += 1;
                try pack.add(key, cached_json);
                return wasm_host.materializeGuestOutput(self.allocator, cached_json, depsets, artifacts, canon.ids, diag);
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            }
        }

        self.stats.eval_misses += 1;
        const module = try self.loadModule(rule_wasm_digest, diag);
        const raw = try self.host.evaluateModule(self.allocator, module, input_json, diag);
        defer self.allocator.free(raw);

        var output = try wasm_host.materializeGuestOutput(self.allocator, raw, depsets, artifacts, canon.ids, diag);
        errdefer output.deinit();

        const out_digest = try self.cas.putBytes(self.io, raw);
        self.writeDigestIndex(self.eval_cache_dir, &key_hex, out_digest);
        try pack.add(key, raw);
        return output;
    }

    fn loadedPack(self: *RuleEngine) !*eval_pack.EvalPack {
        if (self.pack == null) self.pack = try eval_pack.load(self.io, self.allocator, self.eval_cache_dir);
        return &self.pack.?;
    }

    pub fn persist(self: *RuleEngine) !void {
        const pack = if (self.pack) |*p| p else return;
        var tmp_buf: [64]u8 = undefined;
        try eval_pack.save(self.io, self.eval_cache_dir, pack, LocalCas.nextTempName("pack.tmp", &tmp_buf));
    }

    pub fn loadModule(self: *RuleEngine, wasm_digest: Digest, diag: ?*Diagnostic) !*wasm_host.Module {
        if (self.host.cachedModule(wasm_digest.hash)) |m| return m;

        const key_hex = std.fmt.bytesToHex(computeModuleCacheKey(wasm_digest, WasmHost.serialized_module_tag), .lower);
        if (self.readDigestIndex(self.modules_cache_dir, &key_hex)) |serialized_digest| {
            if (self.cas.getBytes(self.io, self.allocator, serialized_digest)) |serialized| {
                defer self.allocator.free(serialized);
                if (self.host.deserializeModule(serialized)) |m| {
                    self.stats.module_loads += 1;
                    return self.host.addModule(wasm_digest.hash, m);
                } else |_| {}
            } else |_| {}
        }

        const wasm_bytes = try self.cas.getBytes(self.io, self.allocator, wasm_digest);
        defer self.allocator.free(wasm_bytes);
        self.stats.module_compiles += 1;
        const module = try self.host.addModule(wasm_digest.hash, try self.host.compileModule(wasm_bytes, diag));
        self.persistModule(module, &key_hex) catch {};
        return module;
    }

    fn persistModule(self: *RuleEngine, module: *const wasm_host.Module, key_hex: []const u8) !void {
        const serialized = try self.host.serializeModule(self.allocator, module);
        defer self.allocator.free(serialized);
        const digest = try self.cas.putBytes(self.io, serialized);
        self.writeDigestIndex(self.modules_cache_dir, key_hex, digest);
    }

    fn invokeRocBuildWasm(self: *const RuleEngine, roc_source_path: []const u8, diag: ?*Diagnostic) ![]u8 {
        var tmp_name_buf: [64]u8 = undefined;
        const tmp_base = LocalCas.nextTempName("roc-wasm", &tmp_name_buf);
        const tmp_name = try std.fmt.allocPrint(self.allocator, "{s}.wasm", .{tmp_base});
        defer self.allocator.free(tmp_name);
        const tmp_wasm_path = try Io.Dir.path.join(self.allocator, &.{
            self.cas.store_path,
            "cas",
            "tmp",
            tmp_name,
        });
        defer self.allocator.free(tmp_wasm_path);
        defer self.cas.tmp_dir.deleteFile(self.io, tmp_name) catch {};
        const output_arg = try std.fmt.allocPrint(self.allocator, "--output={s}", .{tmp_wasm_path});
        defer self.allocator.free(output_arg);

        const res = std.process.run(self.allocator, self.io, .{
            .argv = &.{ self.roc_bin, "build", "--target=wasm32", output_arg, roc_source_path },
        }) catch |err| switch (err) {
            error.FileNotFound => {
                diagnostic.report(diag, "{s} (tried `{s}`)", .{ roc_not_found_message, self.roc_bin });
                return error.RocNotFound;
            },
            else => return err,
        };
        defer self.allocator.free(res.stdout);
        defer self.allocator.free(res.stderr);
        if (!res.term.success()) {
            const stderr_trimmed = std.mem.trim(u8, res.stderr, " \t\r\n");
            const stdout_trimmed = std.mem.trim(u8, res.stdout, " \t\r\n");
            diagnostic.report(diag, "roc failed to compile {s}:\n{s}", .{
                roc_source_path,
                if (stderr_trimmed.len > 0) stderr_trimmed else stdout_trimmed,
            });
            return error.RocCompileFailed;
        }

        return Io.Dir.cwd().readFileAlloc(self.io, tmp_wasm_path, self.allocator, .unlimited) catch |err| {
            diagnostic.report(diag, "roc reported success but produced no {s}: {s}", .{ tmp_wasm_path, @errorName(err) });
            return error.RocCompileFailed;
        };
    }

    fn invokeZigBuildWasm(self: *const RuleEngine, source_path: []const u8, diag: ?*Diagnostic) ![]u8 {
        const a = self.allocator;
        var tmp_name_buf: [64]u8 = undefined;
        const tmp_base = LocalCas.nextTempName("zig-wasm", &tmp_name_buf);
        const tmp_name = try std.fmt.allocPrint(a, "{s}.wasm", .{tmp_base});
        defer a.free(tmp_name);
        const tmp_wasm_path = try Io.Dir.path.join(a, &.{ self.cas.store_path, "cas", "tmp", tmp_name });
        defer a.free(tmp_wasm_path);
        defer self.cas.tmp_dir.deleteFile(self.io, tmp_name) catch {};
        const dir = Io.Dir.path.dirname(source_path) orelse ".";
        const library_src = try Io.Dir.path.join(a, &.{ dir, rule_file.zig_library_dir, "src" });
        defer a.free(library_src);
        const entry_arg = try std.fmt.allocPrint(a, "-Mroot={s}/entry.zig", .{library_src});
        defer a.free(entry_arg);
        const rule_arg = try std.fmt.allocPrint(a, "-Mrule={s}", .{source_path});
        defer a.free(rule_arg);
        const library_arg = try std.fmt.allocPrint(a, "-Msindri_rule={s}/root.zig", .{library_src});
        defer a.free(library_arg);
        const emit_arg = try std.fmt.allocPrint(a, "-femit-bin={s}", .{tmp_wasm_path});
        defer a.free(emit_arg);
        const cache_dir = try Io.Dir.path.join(a, &.{ self.cas.store_path, "cache", zig_cache_subdir });
        defer a.free(cache_dir);

        const res = std.process.run(a, self.io, .{
            .argv = &.{
                self.zig_bin, "build-exe",   "-target",               "wasm32-freestanding",  "-O",          "ReleaseSmall",
                "-fno-entry", "-fstrip",     "--export=sindri_alloc", "--export=sindri_eval", "--dep",       "rule",
                "--dep",      "sindri_rule", entry_arg,               "--dep",                "sindri_rule", rule_arg,
                library_arg,  emit_arg,      "--cache-dir",           cache_dir,
            },
        }) catch |err| switch (err) {
            error.FileNotFound => {
                diagnostic.report(diag, "{s} (tried `{s}`)", .{ zig_not_found_message, self.zig_bin });
                return error.ZigNotFound;
            },
            else => return err,
        };
        defer a.free(res.stdout);
        defer a.free(res.stderr);
        if (!res.term.success()) {
            const stderr_trimmed = std.mem.trim(u8, res.stderr, " \t\r\n");
            const stdout_trimmed = std.mem.trim(u8, res.stdout, " \t\r\n");
            diagnostic.report(diag, "zig failed to compile {s}:\n{s}", .{
                source_path,
                if (stderr_trimmed.len > 0) stderr_trimmed else stdout_trimmed,
            });
            return error.ZigCompileFailed;
        }

        return Io.Dir.cwd().readFileAlloc(self.io, tmp_wasm_path, a, .unlimited) catch |err| {
            diagnostic.report(diag, "zig reported success but produced no {s}: {s}", .{ tmp_wasm_path, @errorName(err) });
            return error.ZigCompileFailed;
        };
    }

    fn readDigestIndex(self: *const RuleEngine, dir: Io.Dir, key_hex: []const u8) ?Digest {
        const data = dir.readFileAlloc(self.io, key_hex, self.allocator, .limited(256)) catch return null;
        defer self.allocator.free(data);
        const trimmed = std.mem.trim(u8, data, " \t\r\n");
        const colon = std.mem.findScalar(u8, trimmed, ':') orelse return null;
        const hash = Digest.parseHexHash(trimmed[0..colon]) catch return null;
        const size_bytes = std.fmt.parseInt(u64, trimmed[colon + 1 ..], 10) catch return null;
        return .{ .hash = hash, .size_bytes = size_bytes };
    }

    fn writeDigestIndex(self: *RuleEngine, dir: Io.Dir, key_hex: []const u8, value: Digest) void {
        const hex = value.toHex();
        var buf: [96]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "{s}:{d}\n", .{ hex[0..], value.size_bytes }) catch unreachable;
        dir.writeFile(self.io, .{ .sub_path = key_hex, .data = line }) catch {};
    }
};

const wat_fixture = @import("wat_fixture.zig");

test "rules context digest covers .roc sources, the host object and roc version, nothing else" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "rules/platform/targets/wasm32");
    try tmp.dir.writeFile(io, .{ .sub_path = "rules/genrule.roc", .data = "rule" });
    try tmp.dir.writeFile(io, .{ .sub_path = "rules/platform/main.roc", .data = "platform v1" });
    try tmp.dir.writeFile(io, .{ .sub_path = "rules/platform/Rule.roc", .data = "module v1" });
    try tmp.dir.writeFile(io, .{ .sub_path = "rules/platform/targets/wasm32/host.wasm", .data = "host v1" });
    const rules_abs = try tmp.dir.realPathFileAlloc(io, "rules", gpa);
    defer gpa.free(rules_abs);

    const base = try computeRulesContextDigest(io, gpa, rules_abs, "roc 1");

    try tmp.dir.createDirPath(io, "rules/.cache");
    try tmp.dir.createDirPath(io, "rules/scripts");
    const non_inputs = [_][]const u8{
        "rules/genrule.test.mjs",                              "rules/routing.test.ts",
        "rules/README.md",                                     "rules/CHANGELOG.md",
        "rules/BUILD.kdl",                                     "rules/rule-script.mjs",
        "rules/scripts/helper.ts",                             "rules/platform/host.zig",
        "rules/.cache/junk.roc",                               "rules/.genrule.roc.swp",
        "rules/platform/targets/wasm32/.host.wasm.tmp.1.wasm",
    };
    for (non_inputs) |path| try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "x" });
    try std.testing.expectEqualSlices(u8, &base, &(try computeRulesContextDigest(io, gpa, rules_abs, "roc 1")));
    try tmp.dir.writeFile(io, .{ .sub_path = "rules/README.md", .data = "edited" });
    try tmp.dir.writeFile(io, .{ .sub_path = "rules/CHANGELOG.md", .data = "edited" });
    try std.testing.expectEqualSlices(u8, &base, &(try computeRulesContextDigest(io, gpa, rules_abs, "roc 1")));

    try std.testing.expect(!std.mem.eql(u8, &base, &(try computeRulesContextDigest(io, gpa, rules_abs, "roc 2"))));

    const inputs = [_][]const u8{
        "rules/genrule.roc",
        "rules/platform/main.roc",
        "rules/platform/Rule.roc",
        "rules/platform/targets/wasm32/host.wasm",
    };
    for (inputs) |path| {
        const original = try tmp.dir.readFileAlloc(io, path, gpa, .unlimited);
        defer gpa.free(original);
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "edited" });
        try std.testing.expect(!std.mem.eql(u8, &base, &(try computeRulesContextDigest(io, gpa, rules_abs, "roc 1"))));
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = original });
    }
    try std.testing.expectEqualSlices(u8, &base, &(try computeRulesContextDigest(io, gpa, rules_abs, "roc 1")));
    try tmp.dir.writeFile(io, .{ .sub_path = "rules/platform/Extra.roc", .data = "" });
    try std.testing.expect(!std.mem.eql(u8, &base, &(try computeRulesContextDigest(io, gpa, rules_abs, "roc 1"))));
    try tmp.dir.deleteFile(io, "rules/platform/Extra.roc");
    try tmp.dir.deleteFile(io, "rules/platform/targets/wasm32/host.wasm");
    try std.testing.expect(!std.mem.eql(u8, &base, &(try computeRulesContextDigest(io, gpa, rules_abs, "roc 1"))));
}

test "rules context digest is independent of where the rules tree lives" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for ([_][]const u8{ "local", "archive/extracted" }) |root| {
        const platform_dir = try std.fmt.allocPrint(gpa, "{s}/platform/targets/wasm32", .{root});
        defer gpa.free(platform_dir);
        try tmp.dir.createDirPath(io, platform_dir);
        const rule = try std.fmt.allocPrint(gpa, "{s}/genrule.roc", .{root});
        defer gpa.free(rule);
        try tmp.dir.writeFile(io, .{ .sub_path = rule, .data = "rule" });
        const host = try std.fmt.allocPrint(gpa, "{s}/platform/targets/wasm32/host.wasm", .{root});
        defer gpa.free(host);
        try tmp.dir.writeFile(io, .{ .sub_path = host, .data = "host" });
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "local/genrule.test.mjs", .data = "test" });
    const local_abs = try tmp.dir.realPathFileAlloc(io, "local", gpa);
    defer gpa.free(local_abs);
    const archive_abs = try tmp.dir.realPathFileAlloc(io, "archive/extracted", gpa);
    defer gpa.free(archive_abs);
    try std.testing.expectEqualSlices(
        u8,
        &(try computeRulesContextDigest(io, gpa, local_abs, "roc 1")),
        &(try computeRulesContextDigest(io, gpa, archive_abs, "roc 1")),
    );
}

test "RuleEngine recompiles when the context digest changes and memoizes evaluation with re-materialization" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    try tmp.dir.writeFile(io, .{
        .sub_path = "sample.roc",
        .data = "{\"depsets\":[{\"direct\":\x01\"src_artifact_ids\":\x02,\"generated\":[\"demo/out.txt\"],\"transitive\":[]}]," ++
            "\"actions\":[{\"argv\":[\"echo\",\"ok\"],\"env\":[],\"input_depset\":0,\"outputs\":[\"demo/out.txt\"],\"platform_properties\":[]}]," ++
            "\"run_spec\":null,\"providers\":[{\"name\":\"DefaultInfo\",\"fields\":[{\"key\":\"files\",\"value\":{\"type\":\"depset\",\"value\":0}}]}]}",
    });
    const rule_path = try Io.Dir.path.join(gpa, &.{ root, "sample.roc" });
    defer gpa.free(rule_path);

    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var host = try WasmHost.init(gpa);
    defer host.deinit();
    var engine = try RuleEngine.init(io, gpa, &cas, &host);
    defer engine.deinit();
    var stub: wat_fixture.TemplateCompiler = .{};
    engine.compiler = stub.compiler();

    const d1 = try engine.compileRule(rule_path, null);
    const d2 = try engine.compileRule(rule_path, null);
    try std.testing.expect(d1.eql(d2));
    try std.testing.expectEqual(@as(usize, 1), stub.compiles);
    engine.context_digest = @splat(7);
    _ = try engine.compileRule(rule_path, null);
    try std.testing.expectEqual(@as(usize, 2), stub.compiles);

    const input: RuleInput = .{
        .label = "//demo:demo",
        .package = "demo",
        .name = "demo",
        .rule = "sample",
        .srcs = &.{"a.txt"},
        .src_artifact_ids = &.{0},
        .deps = &.{},
        .attrs = &.{},
    };

    {
        var depsets = DepsetStore.init(gpa);
        defer depsets.deinit();
        var artifacts = ArtifactRegistry.init(gpa);
        defer artifacts.deinit();
        _ = try artifacts.registerSource("demo/a.txt", Digest.fromBytes("a"), false);
        var out1 = try engine.evaluateRule(d1, input, &depsets, &artifacts, null);
        defer out1.deinit();
        try std.testing.expectEqual(@as(usize, 1), engine.stats.eval_misses);
        try std.testing.expectEqual(@as(usize, 1), depsets.count());
    }

    {
        const blob_path = try Io.Dir.path.join(gpa, &.{ ".sindri", "cas", "blobs", &d1.toHex() });
        defer gpa.free(blob_path);
        try tmp.dir.deleteFile(io, blob_path);
    }

    var depsets = DepsetStore.init(gpa);
    defer depsets.deinit();
    var artifacts = ArtifactRegistry.init(gpa);
    defer artifacts.deinit();
    _ = try artifacts.registerSource("demo/a.txt", Digest.fromBytes("a"), false);
    var out2 = try engine.evaluateRule(d1, input, &depsets, &artifacts, null);
    defer out2.deinit();
    try std.testing.expectEqual(@as(usize, 1), engine.stats.eval_misses);
    try std.testing.expectEqual(@as(usize, 1), engine.stats.eval_hits);
    try std.testing.expectEqual(@as(usize, 1), depsets.count());
    const flat = try depsets.flatten(gpa, out2.actions[0].input_depset);
    defer gpa.free(flat);
    try std.testing.expectEqual(@as(usize, 2), flat.len);
    try std.testing.expectEqualStrings("demo/out.txt", artifacts.get(flat[1]).?.exec_path);
}

test "RuleEngine never memoizes rule errors" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.roc", .data = "{\"error\":\"nope\"}" });
    const rule_path = try Io.Dir.path.join(gpa, &.{ root, "bad.roc" });
    defer gpa.free(rule_path);

    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var host = try WasmHost.init(gpa);
    defer host.deinit();
    var engine = try RuleEngine.init(io, gpa, &cas, &host);
    defer engine.deinit();
    var stub: wat_fixture.TemplateCompiler = .{};
    engine.compiler = stub.compiler();
    const wasm = try engine.compileRule(rule_path, null);

    var depsets = DepsetStore.init(gpa);
    defer depsets.deinit();
    var artifacts = ArtifactRegistry.init(gpa);
    defer artifacts.deinit();
    const input: RuleInput = .{
        .label = "//:x",
        .package = "",
        .name = "x",
        .rule = "bad",
        .srcs = &.{},
        .src_artifact_ids = &.{},
        .deps = &.{},
        .attrs = &.{},
    };
    for (0..2) |_| {
        var diag = Diagnostic.init(gpa);
        defer diag.deinit();
        try std.testing.expectError(error.RuleFailed, engine.evaluateRule(wasm, input, &depsets, &artifacts, &diag));
        try std.testing.expectEqualStrings("nope", diag.get().?);
    }
    try std.testing.expectEqual(@as(usize, 2), engine.stats.eval_misses);
    try std.testing.expectEqual(@as(usize, 0), engine.stats.eval_hits);
}

test "RuleEngine compiles each rule module once per process, even when its .wasm blob is gone" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "a.roc", .data = "{\"actions\":[],\"run_spec\":null,\"providers\":[]}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.roc", .data = "{\"actions\":[],\"run_spec\":null,\"providers\":[],\"externals\":[]}" });
    const a_path = try Io.Dir.path.join(gpa, &.{ root, "a.roc" });
    defer gpa.free(a_path);
    const b_path = try Io.Dir.path.join(gpa, &.{ root, "b.roc" });
    defer gpa.free(b_path);

    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var host = try WasmHost.init(gpa);
    defer host.deinit();
    var engine = try RuleEngine.init(io, gpa, &cas, &host);
    defer engine.deinit();
    var stub: wat_fixture.TemplateCompiler = .{};
    engine.compiler = stub.compiler();
    const wasm_a = try engine.compileRule(a_path, null);
    const wasm_b = try engine.compileRule(b_path, null);

    var depsets = DepsetStore.init(gpa);
    defer depsets.deinit();
    var artifacts = ArtifactRegistry.init(gpa);
    defer artifacts.deinit();
    const names = [_][]const u8{ "t1", "t2", "t3" };
    for (names, 0..) |name, i| {
        const input: RuleInput = .{
            .label = name,
            .package = "",
            .name = name,
            .rule = "a",
            .srcs = &.{},
            .src_artifact_ids = &.{},
            .deps = &.{},
            .attrs = &.{},
        };
        var out = try engine.evaluateRule(wasm_a, input, &depsets, &artifacts, null);
        out.deinit();
        if (i == 0) {
            const blob_path = try Io.Dir.path.join(gpa, &.{ ".sindri", "cas", "blobs", &wasm_a.toHex() });
            defer gpa.free(blob_path);
            try tmp.dir.deleteFile(io, blob_path);
        }
        var out_b = try engine.evaluateRule(wasm_b, input, &depsets, &artifacts, null);
        out_b.deinit();
    }
    try std.testing.expectEqual(@as(usize, 6), engine.stats.eval_misses);
    try std.testing.expectEqual(@as(usize, 2), engine.stats.module_compiles);
}

test "RuleEngine reports a missing roc binary with an actionable diagnostic" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "r.roc", .data = "app" });
    const rule_path = try Io.Dir.path.join(gpa, &.{ root, "r.roc" });
    defer gpa.free(rule_path);

    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var host = try WasmHost.init(gpa);
    defer host.deinit();
    var engine = try RuleEngine.init(io, gpa, &cas, &host);
    defer engine.deinit();
    engine.roc_bin = "/nonexistent/sindri-test/roc";

    var diag = Diagnostic.init(gpa);
    defer diag.deinit();
    try std.testing.expectError(error.RocNotFound, engine.compileRule(rule_path, &diag));
    try std.testing.expect(std.mem.startsWith(u8, diag.get().?, roc_not_found_message));

    var diag2 = Diagnostic.init(gpa);
    defer diag2.deinit();
    try std.testing.expectError(error.RocNotFound, queryRocVersion(io, gpa, engine.roc_bin, &diag2));
    try std.testing.expect(std.mem.startsWith(u8, diag2.get().?, roc_not_found_message));
}

test "RuleEngine surfaces roc's stderr when compilation fails" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "r.roc", .data = "app" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "fake-roc",
        .data = "#!/bin/sh\necho 'TYPE MISMATCH in r.roc' >&2\nexit 1\n",
        .flags = .{ .permissions = .executable_file },
    });
    const rule_path = try Io.Dir.path.join(gpa, &.{ root, "r.roc" });
    defer gpa.free(rule_path);
    const fake_roc = try Io.Dir.path.join(gpa, &.{ root, "fake-roc" });
    defer gpa.free(fake_roc);

    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var host = try WasmHost.init(gpa);
    defer host.deinit();
    var engine = try RuleEngine.init(io, gpa, &cas, &host);
    defer engine.deinit();
    engine.roc_bin = fake_roc;

    var diag = Diagnostic.init(gpa);
    defer diag.deinit();
    try std.testing.expectError(error.RocCompileFailed, engine.compileRule(rule_path, &diag));
    try std.testing.expect(std.mem.find(u8, diag.get().?, "TYPE MISMATCH in r.roc") != null);
}

test "RuleEngine reuses compiled modules across processes and recompiles a corrupt or incompatible one" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "a.roc", .data = "{\"actions\":[],\"run_spec\":null,\"providers\":[]}" });
    const a_path = try Io.Dir.path.join(gpa, &.{ root, "a.roc" });
    defer gpa.free(a_path);

    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var stub: wat_fixture.TemplateCompiler = .{};

    const Run = struct {
        fn evaluate(engine: *RuleEngine, wasm: Digest, name: []const u8) !void {
            var depsets = DepsetStore.init(std.testing.allocator);
            defer depsets.deinit();
            var artifacts = ArtifactRegistry.init(std.testing.allocator);
            defer artifacts.deinit();
            var out = try engine.evaluateRule(wasm, .{
                .label = name,
                .package = "",
                .name = name,
                .rule = "a",
                .srcs = &.{},
                .src_artifact_ids = &.{},
                .deps = &.{},
                .attrs = &.{},
            }, &depsets, &artifacts, null);
            out.deinit();
        }
    };

    var wasm: Digest = undefined;
    var serialized: Digest = undefined;
    {
        var host = try WasmHost.init(gpa);
        defer host.deinit();
        var engine = try RuleEngine.init(io, gpa, &cas, &host);
        defer engine.deinit();
        engine.compiler = stub.compiler();
        wasm = try engine.compileRule(a_path, null);
        try Run.evaluate(&engine, wasm, "t1");
        try std.testing.expectEqual(@as(usize, 1), engine.stats.module_compiles);
        const key_hex = std.fmt.bytesToHex(computeModuleCacheKey(wasm, WasmHost.serialized_module_tag), .lower);
        serialized = engine.readDigestIndex(engine.modules_cache_dir, &key_hex).?;
    }
    {
        var host = try WasmHost.init(gpa);
        defer host.deinit();
        var engine = try RuleEngine.init(io, gpa, &cas, &host);
        defer engine.deinit();
        try Run.evaluate(&engine, wasm, "t2");
        try std.testing.expectEqual(@as(usize, 0), engine.stats.module_compiles);
        try std.testing.expectEqual(@as(usize, 1), engine.stats.module_loads);
    }

    const blob_path = try Io.Dir.path.join(gpa, &.{ ".sindri", "cas", "blobs", &serialized.toHex() });
    defer gpa.free(blob_path);
    try tmp.dir.writeFile(io, .{ .sub_path = blob_path, .data = "not a module" });
    {
        var host = try WasmHost.init(gpa);
        defer host.deinit();
        var engine = try RuleEngine.init(io, gpa, &cas, &host);
        defer engine.deinit();
        const key_hex = std.fmt.bytesToHex(computeModuleCacheKey(wasm, WasmHost.serialized_module_tag), .lower);
        try Run.evaluate(&engine, wasm, "t3");
        try std.testing.expectEqual(@as(usize, 1), engine.stats.module_compiles);
        try std.testing.expectEqual(@as(usize, 0), engine.stats.module_loads);

        const bogus = try cas.putBytes(io, "a valid blob that is not a Wasmtime artifact");
        engine.writeDigestIndex(engine.modules_cache_dir, &key_hex, bogus);
    }
    {
        var host = try WasmHost.init(gpa);
        defer host.deinit();
        var engine = try RuleEngine.init(io, gpa, &cas, &host);
        defer engine.deinit();
        try Run.evaluate(&engine, wasm, "t4");
        try std.testing.expectEqual(@as(usize, 1), engine.stats.module_compiles);
    }
}

test "RuleEngine memo hits when process-local artifact and depset ids differ (another root, added targets)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.writeFile(io, .{
        .sub_path = "lib.roc",
        .data = "{\"depsets\":[{\"direct\":\x01\"src_artifact_ids\":\x02,\"generated\":[],\"transitive\":[\x03]}],\"actions\":[]," ++
            "\"run_spec\":null,\"providers\":[{\"name\":\"DefaultInfo\",\"fields\":[{\"key\":\"files\",\"value\":{\"type\":\"depset\",\"value\":0}}]}]}",
    });
    const rule_path = try Io.Dir.path.join(gpa, &.{ root, "lib.roc" });
    defer gpa.free(rule_path);

    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var host = try WasmHost.init(gpa);
    defer host.deinit();
    var engine = try RuleEngine.init(io, gpa, &cas, &host);
    defer engine.deinit();
    var stub: wat_fixture.TemplateCompiler = .{};
    engine.compiler = stub.compiler();
    const wasm = try engine.compileRule(rule_path, null);

    const Process = struct {
        fn run(e: *RuleEngine, digest: Digest, shift: usize) !void {
            const a = std.testing.allocator;
            var depsets = DepsetStore.init(a);
            defer depsets.deinit();
            var artifacts = ArtifactRegistry.init(a);
            defer artifacts.deinit();
            for (0..shift) |i| {
                var buf: [32]u8 = undefined;
                const junk = try artifacts.registerSource(try std.fmt.bufPrint(&buf, "junk/{d}", .{i}), Digest.fromBytes("j"), false);
                _ = try depsets.create(&.{junk}, &.{});
            }
            const src = try artifacts.registerSource("p/a.txt", Digest.fromBytes("a"), false);
            const dep_file = try artifacts.registerSource("q/b.txt", Digest.fromBytes("b"), false);
            const dep_set = try depsets.create(&.{dep_file}, &.{});
            const dep_fields = [_]ir.ProviderField{.{ .key = "files", .value = .{ .depset = dep_set } }};
            const dep_providers = [_]ir.Provider{.{ .name = "DefaultInfo", .fields = &dep_fields }};
            var out = try e.evaluateRule(digest, .{
                .label = "//p:lib",
                .package = "p",
                .name = "lib",
                .rule = "lib",
                .srcs = &.{"a.txt"},
                .src_artifact_ids = &.{src},
                .deps = &.{.{ .label = "//q:dep", .providers = &dep_providers }},
                .attrs = &.{},
                .depset_files = &.{.{ .id = dep_set, .paths = &.{"q/b.txt"} }},
            }, &depsets, &artifacts, null);
            defer out.deinit();

            const files = out.providers[0].getField("files").?.depset;
            const flat = try depsets.flatten(a, files);
            defer a.free(flat);
            try std.testing.expectEqual(@as(usize, 2), flat.len);
            try std.testing.expectEqualStrings("q/b.txt", artifacts.get(flat[0]).?.exec_path);
            try std.testing.expectEqualStrings("p/a.txt", artifacts.get(flat[1]).?.exec_path);
        }
    };

    try Process.run(&engine, wasm, 0);
    try std.testing.expectEqual(@as(usize, 1), engine.stats.eval_misses);
    try Process.run(&engine, wasm, 7);
    try Process.run(&engine, wasm, 2);
    try std.testing.expectEqual(@as(usize, 1), engine.stats.eval_misses);
    try std.testing.expectEqual(@as(usize, 2), engine.stats.eval_hits);
}

test "RuleEngine reads and looks up each rule source once per process" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "r.roc", .data = "{\"actions\":[],\"run_spec\":null,\"providers\":[]}" });
    const rule_path = try Io.Dir.path.join(gpa, &.{ root, "r.roc" });
    defer gpa.free(rule_path);

    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var host = try WasmHost.init(gpa);
    defer host.deinit();
    var stub: wat_fixture.TemplateCompiler = .{};

    var engine = try RuleEngine.init(io, gpa, &cas, &host);
    defer engine.deinit();
    engine.compiler = stub.compiler();
    const first = try engine.compileRule(rule_path, null);
    try tmp.dir.writeFile(io, .{ .sub_path = "r.roc", .data = "{\"actions\":[],\"run_spec\":null,\"providers\":[],\"externals\":[]}" });
    try std.testing.expect(first.eql(try engine.compileRule(rule_path, null)));
    try std.testing.expectEqual(@as(usize, 1), stub.compiles);

    var next = try RuleEngine.init(io, gpa, &cas, &host);
    defer next.deinit();
    next.compiler = stub.compiler();
    try std.testing.expect(!first.eql(try next.compileRule(rule_path, null)));
    try std.testing.expectEqual(@as(usize, 2), stub.compiles);
}

test "RuleEngine serves memo hits from the persisted pack without per-target index or blob reads" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "r.roc", .data = "{\"actions\":[],\"run_spec\":null,\"providers\":[]}" });
    const rule_path = try Io.Dir.path.join(gpa, &.{ root, "r.roc" });
    defer gpa.free(rule_path);

    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var host = try WasmHost.init(gpa);
    defer host.deinit();
    var stub: wat_fixture.TemplateCompiler = .{};
    const input: RuleInput = .{
        .label = "//:t",
        .package = "",
        .name = "t",
        .rule = "r",
        .srcs = &.{},
        .src_artifact_ids = &.{},
        .deps = &.{},
        .attrs = &.{},
    };

    var wasm: Digest = undefined;
    {
        var engine = try RuleEngine.init(io, gpa, &cas, &host);
        defer engine.deinit();
        engine.compiler = stub.compiler();
        wasm = try engine.compileRule(rule_path, null);
        var depsets = DepsetStore.init(gpa);
        defer depsets.deinit();
        var artifacts = ArtifactRegistry.init(gpa);
        defer artifacts.deinit();
        var out = try engine.evaluateRule(wasm, input, &depsets, &artifacts, null);
        out.deinit();
        try engine.persist();
    }

    {
        var dir = try tmp.dir.openDir(io, ".sindri/cache/eval", .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (!std.mem.eql(u8, entry.name, eval_pack.file_name)) try dir.deleteFile(io, entry.name);
        }
    }
    var engine = try RuleEngine.init(io, gpa, &cas, &host);
    defer engine.deinit();
    var depsets = DepsetStore.init(gpa);
    defer depsets.deinit();
    var artifacts = ArtifactRegistry.init(gpa);
    defer artifacts.deinit();
    var out = try engine.evaluateRule(wasm, input, &depsets, &artifacts, null);
    out.deinit();
    try std.testing.expectEqual(@as(usize, 1), engine.stats.eval_hits);
    try std.testing.expectEqual(@as(usize, 0), engine.stats.eval_misses);
    try std.testing.expect(!engine.pack.?.dirty);
}

const FakeRemoteRules = struct {
    gpa: Allocator,
    cas: *LocalCas,
    entries: std.AutoHashMapUnmanaged([32]u8, Digest) = .empty,
    blobs: std.AutoHashMapUnmanaged([32]u8, []u8) = .empty,
    fetches: std.atomic.Value(usize) = .init(0),
    stores: usize = 0,
    broken: bool = false,
    rendezvous: usize = 0,
    in_flight: std.atomic.Value(usize) = .init(0),
    max_in_flight: std.atomic.Value(usize) = .init(0),

    fn deinit(self: *FakeRemoteRules) void {
        var it = self.blobs.valueIterator();
        while (it.next()) |b| self.gpa.free(b.*);
        self.blobs.deinit(self.gpa);
        self.entries.deinit(self.gpa);
    }

    fn remote(self: *FakeRemoteRules) RemoteRules {
        return .{ .ctx = self, .fetchFn = fetch, .storeFn = store };
    }

    fn fetch(ctx: *anyopaque, io: Io, _: Allocator, key: Digest) Allocator.Error!?Digest {
        const self: *FakeRemoteRules = @ptrCast(@alignCast(ctx));
        _ = self.fetches.fetchAdd(1, .monotonic);
        const flying = self.in_flight.fetchAdd(1, .acq_rel) + 1;
        defer _ = self.in_flight.fetchSub(1, .acq_rel);
        _ = self.max_in_flight.fetchMax(flying, .acq_rel);
        var waited: usize = 0;
        while (self.in_flight.load(.acquire) < self.rendezvous and waited < 5000) : (waited += 1) {
            io.sleep(.fromMilliseconds(1), .awake) catch break;
        }
        _ = self.max_in_flight.fetchMax(self.in_flight.load(.acquire), .acq_rel);
        if (self.broken) return null;
        const wasm = self.entries.get(key.hash) orelse return null;
        _ = self.cas.putBytes(io, self.blobs.get(wasm.hash).?) catch return null;
        return wasm;
    }

    fn store(ctx: *anyopaque, io: Io, allocator: Allocator, key: Digest, wasm: Digest) void {
        const self: *FakeRemoteRules = @ptrCast(@alignCast(ctx));
        self.stores += 1;
        const bytes = self.cas.getBytes(io, allocator, wasm) catch return;
        defer allocator.free(bytes);
        const owned = self.gpa.dupe(u8, bytes) catch return;
        const gop = self.blobs.getOrPut(self.gpa, wasm.hash) catch return self.gpa.free(owned);
        if (gop.found_existing) self.gpa.free(owned) else gop.value_ptr.* = owned;
        self.entries.put(self.gpa, key.hash, wasm) catch {};
    }
};

test "RuleEngine takes a rule's Wasm from the remote cache on a cold local cache and compiles nothing" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "r.roc", .data = "{\"actions\":[],\"run_spec\":null,\"providers\":[]}" });
    const rule_path = try Io.Dir.path.join(gpa, &.{ root, "r.roc" });
    defer gpa.free(rule_path);
    for ([_][]const u8{ "a", "b", "c" }) |store| try tmp.dir.createDirPath(io, store);
    const store_a = try Io.Dir.path.join(gpa, &.{ root, "a" });
    defer gpa.free(store_a);
    const store_b = try Io.Dir.path.join(gpa, &.{ root, "b" });
    defer gpa.free(store_b);
    const store_c = try Io.Dir.path.join(gpa, &.{ root, "c" });
    defer gpa.free(store_c);

    var host = try WasmHost.init(gpa);
    defer host.deinit();
    var stub: wat_fixture.TemplateCompiler = .{};
    var cas_a = try LocalCas.init(io, gpa, store_a);
    defer cas_a.deinit(io);
    var remote: FakeRemoteRules = .{ .gpa = gpa, .cas = &cas_a };
    defer remote.deinit();

    var wasm: Digest = undefined;
    {
        var engine = try RuleEngine.init(io, gpa, &cas_a, &host);
        defer engine.deinit();
        engine.compiler = stub.compiler();
        engine.remote = remote.remote();
        wasm = try engine.compileRule(rule_path, null);
        try std.testing.expectEqual(@as(usize, 1), engine.stats.compile_misses);
        try std.testing.expectEqual(@as(usize, 0), engine.stats.compile_remote_hits);
    }
    try std.testing.expectEqual(@as(usize, 1), stub.compiles);
    try std.testing.expectEqual(@as(usize, 1), remote.stores);

    var cas_b = try LocalCas.init(io, gpa, store_b);
    defer cas_b.deinit(io);
    remote.cas = &cas_b;
    var host_b = try WasmHost.init(gpa);
    defer host_b.deinit();
    for (0..2) |run| {
        var engine = try RuleEngine.init(io, gpa, &cas_b, &host_b);
        defer engine.deinit();
        engine.compiler = stub.compiler();
        engine.remote = remote.remote();
        try std.testing.expect(wasm.eql(try engine.compileRule(rule_path, null)));
        try std.testing.expectEqual(@as(usize, 0), engine.stats.compile_misses);
        try std.testing.expectEqual(@as(usize, 1 - run), engine.stats.compile_remote_hits);
        try std.testing.expectEqual(@as(usize, run), engine.stats.compile_hits);
        _ = try engine.loadModule(wasm, null);
    }
    try std.testing.expectEqual(@as(usize, 1), stub.compiles);
    try std.testing.expectEqual(@as(usize, 2), remote.fetches.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 1), remote.stores);

    var cas_c = try LocalCas.init(io, gpa, store_c);
    defer cas_c.deinit(io);
    var engine = try RuleEngine.init(io, gpa, &cas_c, &host);
    defer engine.deinit();
    engine.compiler = stub.compiler();
    try std.testing.expect(wasm.eql(try engine.compileRule(rule_path, null)));
    try std.testing.expectEqual(@as(usize, 2), stub.compiles);
    try std.testing.expectEqual(@as(usize, 2), remote.fetches.load(.monotonic));
}

test "RuleEngine compiles a rule whose remote entry is not Wasm, and does not index it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const src = "{\"actions\":[],\"run_spec\":null,\"providers\":[]}";
    try tmp.dir.writeFile(io, .{ .sub_path = "r.roc", .data = src });
    const rule_path = try Io.Dir.path.join(gpa, &.{ root, "r.roc" });
    defer gpa.free(rule_path);

    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var host = try WasmHost.init(gpa);
    defer host.deinit();
    var stub: wat_fixture.TemplateCompiler = .{};
    var remote: FakeRemoteRules = .{ .gpa = gpa, .cas = &cas };
    defer remote.deinit();
    const junk = "not a wasm module";
    const junk_digest = Digest.fromBytes(junk);
    try remote.blobs.put(gpa, junk_digest.hash, try gpa.dupe(u8, junk));
    try remote.entries.put(gpa, remoteRuleKey(computeCompileCacheKey(src, @splat(0))).hash, junk_digest);

    var engine = try RuleEngine.init(io, gpa, &cas, &host);
    defer engine.deinit();
    engine.compiler = stub.compiler();
    engine.remote = remote.remote();
    const wasm = try engine.compileRule(rule_path, null);
    try std.testing.expect(!wasm.eql(junk_digest));
    try std.testing.expectEqual(@as(usize, 1), stub.compiles);
    try std.testing.expectEqual(@as(usize, 0), engine.stats.compile_remote_hits);
    _ = try engine.loadModule(wasm, null);

    var next = try RuleEngine.init(io, gpa, &cas, &host);
    defer next.deinit();
    next.compiler = stub.compiler();
    try std.testing.expect(wasm.eql(try next.compileRule(rule_path, null)));
    try std.testing.expectEqual(@as(usize, 1), next.stats.compile_hits);
}

fn writeRules(io: Io, gpa: Allocator, dir: Io.Dir, root: []const u8, paths: [][]const u8) !void {
    for (paths, 0..) |*path, i| {
        var name_buf: [16]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "r{d}.roc", .{i});
        var src_buf: [96]u8 = undefined;
        const src = try std.fmt.bufPrint(&src_buf, "{{\"actions\":[],\"run_spec\":null,\"providers\":[],\"n\":{d}}}", .{i});
        try dir.writeFile(io, .{ .sub_path = name, .data = src });
        path.* = try Io.Dir.path.join(gpa, &.{ root, name });
    }
}

test "RuleEngine.prefetchRemote fetches the remote's rules, asks once for the rest, and compiles only those" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var paths: [20][]const u8 = undefined;
    try writeRules(io, gpa, tmp.dir, root, &paths);
    defer for (paths) |p| gpa.free(p);
    for ([_][]const u8{ "a", "b" }) |store| try tmp.dir.createDirPath(io, store);
    const store_a = try Io.Dir.path.join(gpa, &.{ root, "a" });
    defer gpa.free(store_a);
    const store_b = try Io.Dir.path.join(gpa, &.{ root, "b" });
    defer gpa.free(store_b);

    var host = try WasmHost.init(gpa);
    defer host.deinit();
    var stub: wat_fixture.TemplateCompiler = .{};
    var cas_a = try LocalCas.init(io, gpa, store_a);
    defer cas_a.deinit(io);
    var remote: FakeRemoteRules = .{ .gpa = gpa, .cas = &cas_a };
    defer remote.deinit();

    var wasms: [paths.len]Digest = undefined;
    {
        var engine = try RuleEngine.init(io, gpa, &cas_a, &host);
        defer engine.deinit();
        engine.compiler = stub.compiler();
        engine.remote = remote.remote();
        for (paths, &wasms, 0..) |p, *w, i| {
            if (i % 2 == 0) w.* = try engine.compileRule(p, null);
        }
    }
    try std.testing.expectEqual(@as(usize, paths.len / 2), remote.stores);

    var cas_b = try LocalCas.init(io, gpa, store_b);
    defer cas_b.deinit(io);
    remote.cas = &cas_b;
    remote.fetches = .init(0);
    stub.compiles = 0;
    var engine = try RuleEngine.init(io, gpa, &cas_b, &host);
    defer engine.deinit();
    engine.compiler = stub.compiler();
    engine.remote = remote.remote();
    try engine.prefetchRemote(&paths);
    try std.testing.expectEqual(@as(usize, paths.len), remote.fetches.load(.monotonic));
    try std.testing.expectEqual(@as(usize, paths.len / 2), engine.stats.compile_remote_hits);
    try std.testing.expectEqual(@as(usize, 0), stub.compiles);

    for (paths, wasms, 0..) |p, w, i| {
        const got = try engine.compileRule(p, null);
        if (i % 2 == 0) try std.testing.expect(got.eql(w));
    }
    try std.testing.expectEqual(@as(usize, paths.len), remote.fetches.load(.monotonic));
    try std.testing.expectEqual(@as(usize, paths.len / 2), stub.compiles);
    try std.testing.expectEqual(@as(usize, paths.len / 2), engine.stats.compile_misses);
    try std.testing.expectEqual(@as(usize, paths.len / 2), engine.stats.compile_remote_hits);
    try std.testing.expectEqual(@as(usize, paths.len), remote.stores);

    try engine.prefetchRemote(&paths);
    try std.testing.expectEqual(@as(usize, paths.len), remote.fetches.load(.monotonic));
}

test "RuleEngine.prefetchRemote asks for every rule at once, and against a failing remote compiles each locally, asking once" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var paths: [5][]const u8 = undefined;
    try writeRules(io, gpa, tmp.dir, root, &paths);
    defer for (paths) |p| gpa.free(p);
    const missing = try Io.Dir.path.join(gpa, &.{ root, "missing.roc" });
    defer gpa.free(missing);

    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var host = try WasmHost.init(gpa);
    defer host.deinit();
    var stub: wat_fixture.TemplateCompiler = .{};
    var remote: FakeRemoteRules = .{ .gpa = gpa, .cas = &cas, .broken = true };
    defer remote.deinit();

    var engine = try RuleEngine.init(io, gpa, &cas, &host);
    defer engine.deinit();
    engine.compiler = stub.compiler();
    engine.remote = remote.remote();
    remote.rendezvous = paths.len;
    try engine.prefetchRemote(&(paths ++ [_][]const u8{missing}));
    try std.testing.expectEqual(@as(usize, paths.len), remote.fetches.load(.monotonic));
    try std.testing.expectEqual(@as(usize, paths.len), remote.max_in_flight.load(.acquire));
    for (paths) |p| _ = try engine.compileRule(p, null);
    try std.testing.expectEqual(@as(usize, paths.len), remote.fetches.load(.monotonic));
    try std.testing.expectEqual(@as(usize, paths.len), stub.compiles);
    try std.testing.expectEqual(@as(usize, 0), engine.stats.compile_remote_hits);
}

fn indexListing(io: Io, gpa: Allocator, dir: Io.Dir) ![]u8 {
    var lines: std.ArrayList([]u8) = .empty;
    defer {
        for (lines.items) |l| gpa.free(l);
        lines.deinit(gpa);
    }
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const data = try dir.readFileAlloc(io, entry.name, gpa, .limited(256));
        defer gpa.free(data);
        try lines.append(gpa, try std.fmt.allocPrint(gpa, "{s}={s}", .{ entry.name, data }));
    }
    std.mem.sort([]u8, lines.items, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    return std.mem.join(gpa, "", lines.items);
}

test "RuleEngine.compileRules matches serial compiles: same Wasm, index entries and roc diagnostic" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var good: [8][]const u8 = undefined;
    try writeRules(io, gpa, tmp.dir, root, &good);
    defer for (good) |p| gpa.free(p);
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.roc", .data = "app" });
    const bad = try Io.Dir.path.join(gpa, &.{ root, "bad.roc" });
    defer gpa.free(bad);
    var stub: wat_fixture.TemplateCompiler = .{};
    for (good) |p| {
        const wasm = try stub.compiler().compileFn(&stub, io, gpa, p);
        defer gpa.free(wasm);
        const wasm_path = try std.fmt.allocPrint(gpa, "{s}.wasm", .{p});
        defer gpa.free(wasm_path);
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = wasm_path, .data = wasm });
    }
    try tmp.dir.writeFile(io, .{
        .sub_path = "fake-roc",
        .data = "#!/bin/sh\necho run >> \"$(dirname \"$4\")/runs\"\n" ++
            "[ -f \"$4.wasm\" ] || { echo \"TYPE MISMATCH in $4\" >&2; exit 1; }\n" ++
            "cp \"$4.wasm\" \"${3#--output=}\"\n",
        .flags = .{ .permissions = .executable_file },
    });
    const fake_roc = try Io.Dir.path.join(gpa, &.{ root, "fake-roc" });
    defer gpa.free(fake_roc);
    var paths: [good.len + 1][]const u8 = undefined;
    @memcpy(paths[0..4], good[0..4]);
    paths[4] = bad;
    @memcpy(paths[5..], good[4..]);
    for ([_][]const u8{ "serial", "concurrent" }) |store| try tmp.dir.createDirPath(io, store);

    const store_s = try Io.Dir.path.join(gpa, &.{ root, "serial" });
    defer gpa.free(store_s);
    var cas_s = try LocalCas.init(io, gpa, store_s);
    defer cas_s.deinit(io);
    var host_s = try WasmHost.init(gpa);
    defer host_s.deinit();
    var serial = try RuleEngine.init(io, gpa, &cas_s, &host_s);
    defer serial.deinit();
    serial.roc_bin = fake_roc;
    var wasms: [paths.len]?Digest = undefined;
    var serial_diag = Diagnostic.init(gpa);
    defer serial_diag.deinit();
    for (paths, &wasms) |p, *w| {
        w.* = serial.compileRule(p, &serial_diag) catch |err| blk: {
            try std.testing.expectEqual(error.RocCompileFailed, err);
            break :blk null;
        };
    }
    try tmp.dir.deleteFile(io, "runs");

    const store_c = try Io.Dir.path.join(gpa, &.{ root, "concurrent" });
    defer gpa.free(store_c);
    var cas_c = try LocalCas.init(io, gpa, store_c);
    defer cas_c.deinit(io);
    var host_c = try WasmHost.init(gpa);
    defer host_c.deinit();
    var concurrent = try RuleEngine.init(io, gpa, &cas_c, &host_c);
    defer concurrent.deinit();
    concurrent.roc_bin = fake_roc;
    concurrent.max_jobs = 4;
    try concurrent.compileRules(&paths);
    try std.testing.expectEqual(@as(usize, paths.len), concurrent.stats.compile_misses);
    try std.testing.expectEqual(@as(usize, good.len), concurrent.stats.module_compiles);

    for (paths, wasms) |p, want| {
        var diag = Diagnostic.init(gpa);
        defer diag.deinit();
        if (want) |w| {
            const got = try concurrent.compileRule(p, &diag);
            try std.testing.expect(got.eql(w));
            _ = try concurrent.loadModule(got, null);
        } else {
            try std.testing.expectError(error.RocCompileFailed, concurrent.compileRule(p, &diag));
            try std.testing.expectEqualStrings(serial_diag.get().?, diag.get().?);
        }
    }
    const runs = try tmp.dir.readFileAlloc(io, "runs", gpa, .unlimited);
    defer gpa.free(runs);
    try std.testing.expectEqual(paths.len, std.mem.count(u8, runs, "run\n"));
    try std.testing.expectEqual(@as(usize, paths.len), concurrent.stats.compile_misses);
    try std.testing.expectEqual(@as(usize, good.len), concurrent.stats.module_compiles);
    try std.testing.expectEqual(serial.stats.compile_misses, concurrent.stats.compile_misses);

    const listing_s = try indexListing(io, gpa, serial.rules_cache_dir);
    defer gpa.free(listing_s);
    const listing_c = try indexListing(io, gpa, concurrent.rules_cache_dir);
    defer gpa.free(listing_c);
    try std.testing.expectEqualStrings(listing_s, listing_c);
    try std.testing.expectEqual(good.len, std.mem.count(u8, listing_c, "\n"));
}

const RendezvousCompiler = struct {
    inner: wat_fixture.TemplateCompiler = .{},
    rendezvous: usize,
    in_flight: std.atomic.Value(usize) = .init(0),
    max_in_flight: std.atomic.Value(usize) = .init(0),

    fn compiler(self: *RendezvousCompiler) RuleCompiler {
        return .{ .ctx = self, .compileFn = compile };
    }

    fn compile(ctx: *anyopaque, io: Io, allocator: Allocator, path: []const u8) anyerror![]u8 {
        const self: *RendezvousCompiler = @ptrCast(@alignCast(ctx));
        const flying = self.in_flight.fetchAdd(1, .acq_rel) + 1;
        defer _ = self.in_flight.fetchSub(1, .acq_rel);
        _ = self.max_in_flight.fetchMax(flying, .acq_rel);
        var waited: usize = 0;
        while (self.in_flight.load(.acquire) < self.rendezvous and waited < 5000) : (waited += 1) {
            io.sleep(.fromMilliseconds(1), .awake) catch break;
        }
        _ = self.max_in_flight.fetchMax(self.in_flight.load(.acquire), .acq_rel);
        return self.inner.compiler().compileFn(&self.inner, io, allocator, path);
    }
};

test "RuleEngine.compileRules runs up to max_jobs compiles at once, and nothing when every rule is cached" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var paths: [12][]const u8 = undefined;
    try writeRules(io, gpa, tmp.dir, root, &paths);
    defer for (paths) |p| gpa.free(p);

    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var host = try WasmHost.init(gpa);
    defer host.deinit();
    var rendezvous: RendezvousCompiler = .{ .rendezvous = 3 };
    {
        var engine = try RuleEngine.init(io, gpa, &cas, &host);
        defer engine.deinit();
        engine.compiler = rendezvous.compiler();
        engine.max_jobs = 3;
        try engine.compileRules(&paths);
        try std.testing.expectEqual(@as(usize, 3), rendezvous.max_in_flight.load(.monotonic));
        try std.testing.expectEqual(paths.len, rendezvous.inner.compiles);
    }

    var later_host = try WasmHost.init(gpa);
    defer later_host.deinit();
    var engine = try RuleEngine.init(io, gpa, &cas, &later_host);
    defer engine.deinit();
    engine.compiler = rendezvous.compiler();
    try engine.compileRules(&paths);
    for (paths) |p| _ = try engine.compileRule(p, null);
    try std.testing.expectEqual(paths.len, rendezvous.inner.compiles);
    try std.testing.expectEqual(paths.len, engine.stats.compile_hits);
    try std.testing.expectEqual(@as(usize, 0), engine.stats.module_compiles);
}

test "per-language rules context digests: Zig sources and the Zig rule library leave the Roc digest alone and vice versa" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for ([_][2][]const u8{
        .{ "rules/lib.roc", "roc rule" },
        .{ "rules/platform/Rule.roc", "protocol_version = 3" },
        .{ "rules/genrule.zig", "zig rule" },
        .{ "rules/testdata/fixture.zig", "fixture" },
        .{ "library/src/root.zig", "root v1" },
        .{ "library/src/sub/attr.zig", "attr v1" },
        .{ "library/build.zig", "build v1" },
    }) |f| {
        if (Io.Dir.path.dirname(f[0])) |d| try tmp.dir.createDirPath(io, d);
        try tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
    }
    try tmp.dir.symLink(io, "../library", "rules/sindri-rule", .{ .is_directory = true });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const rules_abs = try Io.Dir.path.join(gpa, &.{ root, "rules" });
    defer gpa.free(rules_abs);

    const Digests = struct {
        roc: [32]u8,
        zig: [32]u8,
        fn of(dir: []const u8, zig_version: []const u8) !@This() {
            return .{
                .roc = try computeRulesContextDigest(std.testing.io, std.testing.allocator, dir, "roc 1"),
                .zig = try computeZigRulesContextDigest(std.testing.io, std.testing.allocator, dir, zig_version),
            };
        }
    };
    const base = try Digests.of(rules_abs, "0.17.1");
    try std.testing.expect(!std.mem.eql(u8, &base.zig, &(try Digests.of(rules_abs, "0.18.0")).zig));

    const zig_inputs = [_][]const u8{ "rules/genrule.zig", "library/src/root.zig", "library/src/sub/attr.zig" };
    for (zig_inputs) |path| {
        const original = try tmp.dir.readFileAlloc(io, path, gpa, .limited(4096));
        defer gpa.free(original);
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "changed" });
        const changed = try Digests.of(rules_abs, "0.17.1");
        try std.testing.expectEqualSlices(u8, &base.roc, &changed.roc);
        try std.testing.expect(!std.mem.eql(u8, &base.zig, &changed.zig));
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = original });
    }
    for ([_][]const u8{ "rules/testdata/fixture.zig", "library/build.zig" }) |path| {
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "changed" });
        const changed = try Digests.of(rules_abs, "0.17.1");
        try std.testing.expectEqualSlices(u8, &base.roc, &changed.roc);
        try std.testing.expectEqualSlices(u8, &base.zig, &changed.zig);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "rules/lib.roc", .data = "changed" });
    const roc_changed = try Digests.of(rules_abs, "0.17.1");
    try std.testing.expect(!std.mem.eql(u8, &base.roc, &roc_changed.roc));
    try std.testing.expectEqualSlices(u8, &base.zig, &roc_changed.zig);
}

test "RuleEngine.contextFor picks the context of the rule's language, in the base rules or the overlay" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var host = try WasmHost.init(gpa);
    defer host.deinit();
    var engine = try RuleEngine.init(io, gpa, &cas, &host);
    defer engine.deinit();
    engine.context_digest = @splat(1);
    engine.overlay_context_digest = @splat(2);
    engine.zig_context_digest = @splat(3);
    engine.zig_overlay_context_digest = @splat(4);
    engine.overlay_root = "/s/rules/overlay-ab";
    const cases = [_]struct { path: []const u8, want: u8 }{
        .{ .path = "/ws/rules/lib.roc", .want = 1 },
        .{ .path = "/s/rules/overlay-ab/lib.roc", .want = 2 },
        .{ .path = "/ws/rules/genrule.zig", .want = 3 },
        .{ .path = "/s/rules/overlay-ab/genrule.zig", .want = 4 },
        .{ .path = "/s/rules/overlay-abc/genrule.zig", .want = 3 },
    };
    for (cases) |c| try std.testing.expectEqual(@as([32]u8, @splat(c.want)), engine.contextFor(c.path));
}

test "RuleEngine compiles a Zig rule with zig, surfacing its stderr, and reports a missing zig" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "r.zig", .data = "pub const declared_providers = .{};\n" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "fake-zig",
        .data = "#!/bin/sh\necho 'r.zig:1:1: error: expected type' >&2\nexit 1\n",
        .flags = .{ .permissions = .executable_file },
    });
    const rule_path = try Io.Dir.path.join(gpa, &.{ root, "r.zig" });
    defer gpa.free(rule_path);
    const fake_zig = try Io.Dir.path.join(gpa, &.{ root, "fake-zig" });
    defer gpa.free(fake_zig);

    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var host = try WasmHost.init(gpa);
    defer host.deinit();
    var engine = try RuleEngine.init(io, gpa, &cas, &host);
    defer engine.deinit();
    engine.zig_bin = fake_zig;
    engine.roc_bin = "/nonexistent/sindri-test/roc";

    var diag = Diagnostic.init(gpa);
    defer diag.deinit();
    try std.testing.expectError(error.ZigCompileFailed, engine.compileRule(rule_path, &diag));
    const want = try std.fmt.allocPrint(gpa, "zig failed to compile {s}:\nr.zig:1:1: error: expected type", .{rule_path});
    defer gpa.free(want);
    try std.testing.expectEqualStrings(want, diag.get().?);

    var other_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer other_tmp.cleanup();
    try other_tmp.dir.writeFile(io, .{ .sub_path = "r.zig", .data = "pub const declared_providers = .{};\n" });
    const other_root = try other_tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(other_root);
    const other_rule = try Io.Dir.path.join(gpa, &.{ other_root, "r.zig" });
    defer gpa.free(other_rule);
    engine.zig_bin = "/nonexistent/sindri-test/zig";
    var diag2 = Diagnostic.init(gpa);
    defer diag2.deinit();
    try std.testing.expectError(error.ZigNotFound, engine.compileRule(other_rule, &diag2));
    try std.testing.expectEqualStrings(zig_not_found_message ++ " (tried `/nonexistent/sindri-test/zig`)", diag2.get().?);
    var diag3 = Diagnostic.init(gpa);
    defer diag3.deinit();
    try std.testing.expectError(error.ZigNotFound, queryZigVersion(io, gpa, engine.zig_bin, &diag3));
}
