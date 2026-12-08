const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const sync = @import("sync.zig");
const plugin = @import("plugin.zig");
const diagnostic = @import("diagnostic.zig");
const workspace_mod = @import("../loader/workspace.zig");
const pattern_mod = @import("../loader/pattern.zig");
const glob_match = @import("../loader/glob_match.zig");
const gitignore = @import("../loader/gitignore.zig");
const fs_mod = @import("../loader/fs.zig");
const wasm_host = @import("../roc_host/wasm_host.zig");
const rule_cache = @import("../roc_host/rule_cache.zig");
const LocalCas = @import("../cas/local_cas.zig").LocalCas;
const fetch_mod = @import("../cas/fetch.zig");
const profile_mod = @import("profile.zig");
const trace_mod = @import("trace.zig");

pub const Diagnostic = diagnostic.Diagnostic;

pub const ModuleBuilder = struct {
    ctx: *anyopaque,
    buildFn: *const fn (ctx: *anyopaque, a: Allocator, labels: []const []const u8, diag: ?*Diagnostic) anyerror![]const []const u8,
};

pub const Options = struct {
    workspace_root: []const u8,
    store_root: ?[]const u8 = null,
    patterns: []const []const u8 = &.{},
    cwd_package: []const u8 = "",
    check: bool = false,
    module_builder: ?ModuleBuilder = null,
    diagnostic: ?*Diagnostic = null,
    out: *Io.Writer,
    profile: profile_mod.Sink = .{},
    build_profile: ?*const profile_mod.Capture = null,
    trace: ?*trace_mod.Trace = null,
};

const Phase = std.meta.FieldEnum(profile_mod.SyncPhases);

const Clock = struct {
    io: Io,
    trace: ?*trace_mod.Trace,
    phases: profile_mod.SyncPhases = .{},
    mark: i96 = 0,
    phase: ?Phase = null,
    plugin: ?[]const u8 = null,

    fn begin(self: *Clock, phase: Phase, plugin_name: ?[]const u8) void {
        self.mark = trace_mod.now(self.io);
        self.phase = phase;
        self.plugin = plugin_name;
    }

    fn next(self: *Clock, phase: Phase, plugin_name: ?[]const u8) void {
        self.end();
        self.begin(phase, plugin_name);
    }

    fn end(self: *Clock) void {
        const phase = self.phase orelse return;
        const t = trace_mod.now(self.io);
        switch (phase) {
            .build => unreachable,
            inline else => |p| @field(self.phases, @tagName(p)) += t - self.mark,
        }
        if (self.trace) |tr| tr.span(@tagName(phase), .phase, self.mark, t, .{ .target = self.plugin });
        self.phase = null;
    }
};

pub const Summary = struct {
    files: usize = 0,
    changes: usize = 0,
};

const max_file_bytes = 16 * 1024 * 1024;

pub fn run(io: Io, gpa: Allocator, opts: Options) !Summary {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const diag = opts.diagnostic;

    var root = try Io.Dir.openDirAbsolute(io, opts.workspace_root, .{ .iterate = true });
    defer root.close(io);

    const ws_src = try root.readFileAlloc(io, fs_mod.workspace_filename, a, .limited(max_file_bytes));
    var ws = workspace_mod.parseReporting(gpa, ws_src, diag) catch |err| {
        if (diag == null or diag.?.get() == null) diagnostic.report(diag, "WORKSPACE.kdl: {s}", .{@errorName(err)});
        return err;
    };
    defer ws.deinit();
    if (ws.sync_resolvers.len == 0) {
        diagnostic.report(diag, "WORKSPACE.kdl declares no plugin with a `sync` capability (`plugin \"<name>\" wasm=\"...\" {{ sync {{ include \"...\" }} }}`)", .{});
        return error.NoResolvers;
    }

    var includes: std.ArrayList(pattern_mod.Pattern) = .empty;
    var excludes: std.ArrayList(pattern_mod.Pattern) = .empty;
    for (opts.patterns) |raw| {
        const p = pattern_mod.parse(a, raw, opts.cwd_package) catch |err| {
            diagnostic.report(diag, "invalid target pattern \"{s}\"", .{raw});
            return err;
        };
        try (if (p.exclude) &excludes else &includes).append(a, p);
    }
    if (includes.items.len == 0) try includes.append(a, try pattern_mod.parse(a, "//...", ""));

    const scopes = try a.alloc(sync.Scope, ws.sync_resolvers.len);
    for (ws.sync_resolvers, scopes) |r, *s| s.* = .{ .include = r.include, .exclude = r.exclude };
    var clock: Clock = .{ .io = io, .trace = opts.trace };
    errdefer clock.end();
    var counters: profile_mod.SyncCounters = .{ .plugins = ws.sync_resolvers.len };
    clock.begin(.walk, null);
    const candidates = try listFiles(io, a, root, scopes);
    clock.end();

    var cas = try LocalCas.openFor(io, gpa, opts.workspace_root, opts.store_root);
    defer cas.deinit(io);
    var host = try wasm_host.WasmHost.init(gpa);
    defer host.deinit();
    var engine = try rule_cache.RuleEngine.init(io, gpa, &cas, &host);
    defer engine.deinit();

    clock.begin(.build_plugins, null);
    const module_paths = try modulePaths(a, ws.sync_resolvers, opts.module_builder, diag);
    clock.end();
    var resolved: std.ArrayList(sync.Resolved) = .empty;
    for (ws.sync_resolvers, scopes, module_paths) |r, scope, module_path| {
        clock.begin(.load_plugins, r.name);
        const module = if (module_path) |path|
            try loadResolver(io, a, root, &cas, &engine, r.name, path, diag)
        else
            try fetchResolver(io, a, &cas, &engine, r.name, r.module.http, diag);
        const caps = try plugin.query(a, &host, module, r.name, diag);
        try plugin.require(caps, r.name, .sync, sync.protocol_version, diag);
        const stores = try ownStores(a, ws.plugin_stores, r.name);
        clock.next(.resolve, r.name);
        const files_json = try callResolver(a, &host, module, r.name, try sync.filesRequestJson(a, stores), diag);
        const globs = try sync.parseFilesResponse(a, r.name, files_json, diag);
        clock.next(.read_sources, r.name);

        var inputs: std.ArrayList(sync.InputFile) = .empty;
        for (candidates) |path| {
            if (!scope.covers(path) or !matchesAny(globs, path)) continue;
            const contents = try root.readFileAlloc(io, path, a, .limited(max_file_bytes));
            if (!std.unicode.utf8ValidateSlice(contents)) {
                diagnostic.report(diag, "{s} is not UTF-8 text (resolver \"{s}\" reads it)", .{ path, r.name });
                return error.InvalidSourceFile;
            }
            try inputs.append(a, .{ .path = path, .contents = contents });
        }
        counters.source_files += inputs.items.len;
        clock.next(.resolve, r.name);
        const out_json = try callResolver(a, &host, module, r.name, try sync.resolveRequestJson(a, inputs.items, stores), diag);
        try resolved.appendSlice(a, try sync.parseResolveResponse(a, r.name, out_json, scope, diag));
        clock.end();
    }

    const Pending = struct { path: []const u8, dir: []const u8, new: bool, result: sync.Rewrite };
    var pending: std.ArrayList(Pending) = .empty;
    clock.begin(.plan, null);
    const packages = try sync.plan(a, resolved.items, diag);
    counters.packages = packages.len;
    for (packages) |pkg| {
        var selected: std.ArrayList(sync.Desired) = .empty;
        for (pkg.targets) |t| {
            if (selects(includes.items, excludes.items, pkg.dir, t.name)) try selected.append(a, t);
        }
        if (selected.items.len == 0) continue;

        const build_path = if (pkg.dir.len == 0)
            fs_mod.build_filename
        else
            try std.fmt.allocPrint(a, "{s}/{s}", .{ pkg.dir, fs_mod.build_filename });
        const current: ?[]const u8 = root.readFileAlloc(io, build_path, a, .limited(max_file_bytes)) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        const result = try sync.rewrite(a, pkg.dir, current, selected.items, diag);
        if (result.changes.len > 0) try pending.append(a, .{ .path = build_path, .dir = pkg.dir, .new = current == null, .result = result });
    }

    clock.next(.write, null);
    var summary: Summary = .{};
    for (pending.items) |p| {
        summary.files += 1;
        summary.changes += p.result.changes.len;
        try opts.out.print("{s}{s}\n", .{ p.path, if (p.new) " (new)" else "" });
        try opts.out.flush();
        for (p.result.changes) |ch| {
            try opts.out.print("  {f}\n", .{ch});
            try opts.out.flush();
        }
        if (!opts.check) try writeAtomically(io, a, root, p.dir, p.path, p.result.source);
    }
    clock.end();
    counters.build_files_changed = summary.files;
    counters.changes = summary.changes;
    if (opts.build_profile) |b| {
        counters.build = b.counters;
        clock.phases.build = b.phases;
    }
    if (opts.profile.enabled()) try profile_mod.emit(opts.profile, counters, clock.phases);
    return summary;
}

fn ownStores(a: Allocator, specs: []const workspace_mod.PluginStoreSpec, plugin_name: []const u8) ![]const sync.StoreInfo {
    var out: std.ArrayList(sync.StoreInfo) = .empty;
    for (specs) |s| {
        if (std.mem.eql(u8, s.plugin, plugin_name)) try out.append(a, .{ .name = s.name, .lockfile = s.lockfile });
    }
    return out.items;
}

fn selects(includes: []const pattern_mod.Pattern, excludes: []const pattern_mod.Pattern, dir: []const u8, name: []const u8) bool {
    for (excludes) |p| if (p.matchesTarget(dir, name, false)) return false;
    for (includes) |p| if (p.matchesTarget(dir, name, false)) return true;
    return false;
}

fn matchesAny(globs: []const []const u8, path: []const u8) bool {
    for (globs) |g| if (glob_match.match(g, path)) return true;
    return false;
}

fn listFiles(io: Io, a: Allocator, root: Io.Dir, scopes: []const sync.Scope) ![]const []const u8 {
    var ignores: std.StringHashMapUnmanaged([]const gitignore.Rule) = .empty;
    try ignores.put(a, "", try ignoreRules(io, a, root, "", &.{}));
    var walker = try root.walkSelectively(a);
    defer walker.deinit();
    var out: std.ArrayList([]const u8) = .empty;
    while (try walker.next(io)) |entry| {
        const is_dir = switch (entry.kind) {
            .directory => true,
            .file => false,
            else => continue,
        };
        if (is_dir and (entry.basename[0] == '.' or glob_match.isSkippedDirName(entry.basename))) continue;
        const rel = try a.dupe(u8, entry.path);
        if (Io.Dir.path.sep != '/') std.mem.replaceScalar(u8, rel, Io.Dir.path.sep, '/');
        const parent = rel[0..rel.len - entry.basename.len -| 1];
        const rules = ignores.get(parent) orelse &.{};
        if (gitignore.isIgnored(rules, rel, is_dir)) continue;
        if (is_dir) {
            try ignores.put(a, rel, try ignoreRules(io, a, root, rel, rules));
            try walker.enter(io, entry);
            continue;
        }
        for (scopes) |s| {
            if (s.covers(rel)) {
                try out.append(a, rel);
                break;
            }
        }
    }
    std.mem.sort([]const u8, out.items, {}, fs_mod.lessThanStr);
    return out.items;
}

fn ignoreRules(io: Io, a: Allocator, root: Io.Dir, dir: []const u8, inherited: []const gitignore.Rule) ![]const gitignore.Rule {
    const path = if (dir.len == 0) ".gitignore" else try std.fmt.allocPrint(a, "{s}/.gitignore", .{dir});
    const source = root.readFileAlloc(io, path, a, .limited(max_file_bytes)) catch |err| switch (err) {
        error.FileNotFound, error.IsDir => return inherited,
        else => return err,
    };
    const own = try gitignore.parse(a, dir, source);
    if (own.len == 0) return inherited;
    return std.mem.concat(a, gitignore.Rule, &.{ inherited, own });
}

fn modulePaths(a: Allocator, specs: []const workspace_mod.SyncResolverSpec, builder: ?ModuleBuilder, diag: ?*Diagnostic) ![]const ?[]const u8 {
    const paths = try a.alloc(?[]const u8, specs.len);
    var labels: std.ArrayList([]const u8) = .empty;
    for (specs, paths) |spec, *path| {
        path.* = switch (spec.module) {
            .path => |p| p,
            .http => null,
            .label => |label| blk: {
                if (builder == null) {
                    diagnostic.report(diag, "plugin \"{s}\": cannot build {s} here", .{ spec.name, label });
                    return error.ResolverModuleMissing;
                }
                try labels.append(a, label);
                break :blk null;
            },
        };
    }
    if (labels.items.len == 0) return paths;
    const b = builder.?;
    const built = try b.buildFn(b.ctx, a, labels.items, diag);
    var next: usize = 0;
    for (specs, paths) |spec, *path| {
        if (spec.module != .label) continue;
        path.* = built[next];
        next += 1;
    }
    return paths;
}

fn fetchResolver(
    io: Io,
    a: Allocator,
    cas: *LocalCas,
    engine: *rule_cache.RuleEngine,
    name: []const u8,
    pin: workspace_mod.RulesArchive,
    diag: ?*Diagnostic,
) !*wasm_host.Module {
    var fetcher = fetch_mod.Fetcher.init(io, a, cas);
    var fetch_log: Io.Writer.Allocating = .init(a);
    fetcher.diag_writer = &fetch_log.writer;
    const fetched = fetcher.fetchHttpArchive(.{ .name = name, .url = pin.url, .sha256 = pin.sha256 }) catch |err| {
        if (err == error.HashMismatch) {
            if (fetcher.mismatch_actual) |actual| {
                diagnostic.report(diag, "plugin \"{s}\": {s} does not match its pinned sha256 (expected {s}, got {s}); the module was not used or cached", .{ name, pin.url, pin.sha256, &std.fmt.bytesToHex(actual, .lower) });
                return err;
            }
        }
        diagnostic.report(diag, "plugin \"{s}\": failed to fetch {s}: {s}{f}", .{ name, pin.url, @errorName(err), fetcher.last_failure });
        return err;
    };
    _ = cas.getBytesByHash(io, a, fetched.digest.hash) catch |err| {
        if (err != error.CorruptBlob) {
            diagnostic.report(diag, "plugin \"{s}\": cannot read the cached module of {s}: {s}", .{ name, pin.url, @errorName(err) });
            return err;
        }
        cas.blobs_dir.deleteFile(io, &std.fmt.bytesToHex(fetched.digest.hash, .lower)) catch {};
        diagnostic.report(diag, "plugin \"{s}\": the cached module of {s} does not match its pinned sha256; removed it from the CAS, rerun to download it again", .{ name, pin.url });
        return error.ResolverModuleCorrupt;
    };
    return engine.loadModule(fetched.digest, diag) catch |err| {
        if (diag) |d| d.set("plugin \"{s}\": {s}", .{ name, d.get() orelse @errorName(err) });
        return err;
    };
}

fn loadResolver(
    io: Io,
    a: Allocator,
    root: Io.Dir,
    cas: *LocalCas,
    engine: *rule_cache.RuleEngine,
    name: []const u8,
    path: []const u8,
    diag: ?*Diagnostic,
) !*wasm_host.Module {
    const bytes = root.readFileAlloc(io, path, a, .unlimited) catch |err| {
        diagnostic.report(diag, "plugin \"{s}\": cannot read {s} ({s})", .{ name, path, @errorName(err) });
        return error.ResolverModuleMissing;
    };
    const digest = try cas.putBytes(io, bytes);
    return engine.loadModule(digest, diag) catch |err| {
        if (diag) |d| d.set("plugin \"{s}\": {s}", .{ name, d.get() orelse @errorName(err) });
        return err;
    };
}

fn callResolver(a: Allocator, host: *wasm_host.WasmHost, module: *wasm_host.Module, name: []const u8, request: []const u8, diag: ?*Diagnostic) ![]const u8 {
    return host.callEntry(a, module, "sindri_resolve", request, diag) catch |err| {
        if (diag) |d| d.set("resolver \"{s}\" failed: {s}", .{ name, d.get() orelse @errorName(err) });
        return switch (err) {
            error.RuleFailed, error.WasmTrap => error.ResolverTrapped,
            else => err,
        };
    };
}

fn writeAtomically(io: Io, a: Allocator, root: Io.Dir, dir: []const u8, path: []const u8, data: []const u8) !void {
    if (dir.len > 0) try root.createDirPath(io, dir);
    const tmp_prefix = try std.fmt.allocPrint(a, "{s}.sync-tmp", .{path});
    try LocalCas.writeFileAtomic(io, root, tmp_prefix, root, path, data, .{});
}

test "writeAtomically leaves no sync temp file behind when the write fails" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "pkg/BUILD.kdl/occupied");

    try std.testing.expect(std.meta.isError(writeAtomically(io, arena.allocator(), tmp.dir, "pkg", "pkg/BUILD.kdl", "data")));

    var pkg = try tmp.dir.openDir(io, "pkg", .{ .iterate = true });
    defer pkg.close(io);
    var it = pkg.iterate();
    while (try it.next(io)) |e| try std.testing.expectEqualStrings("BUILD.kdl", e.name);
}
