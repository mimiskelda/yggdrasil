const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const workspace_mod = @import("../loader/workspace.zig");
const path_mod = @import("../loader/path.zig");
const ir = @import("../ir/ir.zig");
const local_cas = @import("../cas/local_cas.zig");
const merkle = @import("../cas/merkle.zig");
const digest_mod = @import("../cas/digest.zig");
const diagnostic = @import("../diagnostic/diagnostic.zig");
const externals = @import("externals.zig");
const plugin_store = @import("plugin_store.zig");
const package_store = @import("package_store.zig");
const source_cache = @import("../cas/source_cache.zig");
const toolchain_key = @import("toolchain_key.zig");

const Diagnostic = diagnostic.Diagnostic;
const Digest = digest_mod.Digest;

pub const ToolchainError = error{
    UnknownToolchain,
    ToolchainUnavailableForPlatform,
    ToolchainHasSymlinks,
    RuleScriptsMissing,
    InvalidStoreRole,
    UnknownStore,
};

pub const mount_dir = toolchain_key.mount_dir;
pub const sandbox_mount_root = toolchain_key.sandbox_mount_root;
pub const store_dir = toolchain_key.store_dir;
pub const Platform = toolchain_key.Platform;
pub const keyDigest = toolchain_key.keyDigest;
pub const pluginStoreDigest = toolchain_key.pluginStoreDigest;
pub const targetStoreDigest = toolchain_key.targetStoreDigest;
pub const lockfilesDigest = toolchain_key.lockfilesDigest;
pub const pluginModuleSha256 = toolchain_key.pluginModuleSha256;
pub const ruleScriptsDigest = toolchain_key.ruleScriptsDigest;
pub const envVarName = toolchain_key.envVarName;

pub const rule_scripts = workspace_mod.rule_scripts_mount;

pub const RuleScripts = struct {
    dir_abs: ?[]const u8 = null,
    cache_prefix: []const u8 = "",
    tree: ?Digest = null,

    pub fn init(gpa: Allocator, ws_root: []const u8, scripts_abs: ?[]const u8) !RuleScripts {
        const dir_abs = try gpa.dupe(u8, scripts_abs orelse return .{});
        errdefer gpa.free(dir_abs);
        const ws = std.mem.trimEnd(u8, ws_root, "/");
        const inside = ws.len > 0 and dir_abs.len > ws.len + 1 and std.mem.startsWith(u8, dir_abs, ws) and dir_abs[ws.len] == '/';
        return .{ .dir_abs = dir_abs, .cache_prefix = if (inside) dir_abs[ws.len + 1 ..] else dir_abs };
    }

    pub fn deinit(self: *RuleScripts, gpa: Allocator) void {
        if (self.dir_abs) |d| gpa.free(d);
        self.* = undefined;
    }

    pub fn resolve(
        self: *RuleScripts,
        io: Io,
        gpa: Allocator,
        cas: *local_cas.LocalCas,
        sources: *source_cache.SourceCache,
        ws_dir: Io.Dir,
        requested_by: []const u8,
        diag: ?*Diagnostic,
    ) !Digest {
        if (self.tree) |t| return t;
        const dir_abs = self.dir_abs orelse {
            diagnostic.report(diag, "rule for {s} requested toolchain '{s}', but the workspace has no rules root", .{ requested_by, rule_scripts });
            return error.RuleScriptsMissing;
        };
        var dir = Io.Dir.openDirAbsolute(io, dir_abs, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => {
                diagnostic.report(diag, "rule for {s} requested toolchain '{s}', but the rules root has no scripts directory {s}", .{ requested_by, rule_scripts, dir_abs });
                return error.RuleScriptsMissing;
            },
            else => return err,
        };
        defer dir.close(io);
        var walker = try dir.walk(gpa);
        defer walker.deinit();
        var entries: std.ArrayList(merkle.TreeEntry) = .empty;
        defer {
            for (entries.items) |e| gpa.free(e.path);
            entries.deinit(gpa);
        }
        while (try walker.next(io)) |entry| switch (entry.kind) {
            .directory => {},
            .file => {
                const key = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ self.cache_prefix, entry.path });
                defer gpa.free(key);
                const src = try sources.ingest(io, cas, ws_dir, key);
                const path = try gpa.dupe(u8, entry.path);
                errdefer gpa.free(path);
                try entries.append(gpa, .{
                    .path = path,
                    .digest = src.digest,
                    .is_executable = path_mod.isExecutableMode(src.permissions),
                });
            },
            else => {
                diagnostic.report(diag, "{s} (toolchain '{s}', requested by {s}) contains '{s}', which is not a regular file or directory; symlinks and special files are not supported", .{ dir_abs, rule_scripts, requested_by, entry.path });
                return error.ToolchainHasSymlinks;
            },
        };
        const tree = try merkle.buildAndStoreTree(io, gpa, cas, entries.items);
        self.tree = tree;
        return tree;
    }
};

pub const Lockfiles = struct {
    plugin_stores: []const []const ?[32]u8 = &.{},
    plugin_modules: []const ?[32]u8 = &.{},
    plugin_module_paths: []const ?[]const u8 = &.{},
    plugins: []const ?PluginModule = &.{},
};

pub const PluginModule = struct {
    module: workspace_mod.PluginModule,
    sha256: [32]u8,
};

pub const StoreDefinition = struct {
    plugin: []const u8,
    lockfiles: []const []const u8,
    lockfile_sha256s: []const [32]u8,
};

pub const TargetStore = struct {
    label: []const u8,
    resolved: ?Resolved,
    unavailable: []const u8 = "",
    root: ?[]const u8 = null,
    tree: ?Digest = null,
    lock: Io.Mutex = .init,
};

pub const PluginStoreResolved = struct {
    spec: workspace_mod.PluginStoreSpec,
    module: workspace_mod.PluginModule,
    lockfile_sha256s: []const [32]u8,
    module_sha256: [32]u8,
    os: []const u8,
    arch: []const u8,
};

pub const ToolchainResolved = struct {
    spec: workspace_mod.ToolchainSpec,
    platform: workspace_mod.ToolchainPlatform,
};

pub const Resolved = struct {
    digest: [32]u8,
    dir_rel: []const u8,
    source: Source,

    pub const Source = union(enum) {
        toolchain: ToolchainResolved,
        plugin_store: PluginStoreResolved,
    };

    pub fn name(self: *const Resolved) []const u8 {
        return switch (self.source) {
            .toolchain => |t| t.spec.name,
            .plugin_store => |p| p.spec.name,
        };
    }

    pub fn paths(self: *const Resolved) []const []const u8 {
        return switch (self.source) {
            .toolchain => |t| t.spec.paths,
            .plugin_store => &.{},
        };
    }

    pub fn digestHex(self: *const Resolved) [64]u8 {
        return std.fmt.bytesToHex(self.digest, .lower);
    }
};

pub fn resolvePluginStore(
    a: Allocator,
    spec: workspace_mod.PluginStoreSpec,
    module: workspace_mod.PluginModule,
    module_sha256: [32]u8,
    lockfile_sha256s: []const [32]u8,
    os: []const u8,
    arch: []const u8,
) Allocator.Error!Resolved {
    const digest = pluginStoreDigest(module_sha256, spec.name, lockfilesDigest(spec.lockfiles, lockfile_sha256s), os, arch);
    const hex = std.fmt.bytesToHex(digest, .lower);
    return .{
        .digest = digest,
        .dir_rel = try std.fmt.allocPrint(a, store_dir ++ "/{s}", .{&hex}),
        .source = .{ .plugin_store = .{ .spec = spec, .module = module, .lockfile_sha256s = lockfile_sha256s, .module_sha256 = module_sha256, .os = os, .arch = arch } },
    };
}

pub fn resolveTargetStore(
    a: Allocator,
    label: []const u8,
    spec: workspace_mod.PluginSpec,
    pm: PluginModule,
    lockfiles: []const []const u8,
    lockfile_sha256s: []const [32]u8,
    platform: Platform,
) Allocator.Error!Resolved {
    const digest = targetStoreDigest(pm.sha256, lockfiles, lockfile_sha256s, platform.os, platform.arch);
    const hex = std.fmt.bytesToHex(digest, .lower);
    return .{
        .digest = digest,
        .dir_rel = try std.fmt.allocPrint(a, store_dir ++ "/{s}", .{&hex}),
        .source = .{ .plugin_store = .{
            .spec = .{ .name = label, .plugin = spec.name, .module = spec.module, .lockfile = lockfiles[0], .lockfiles = lockfiles },
            .module = pm.module,
            .lockfile_sha256s = lockfile_sha256s,
            .module_sha256 = pm.sha256,
            .os = platform.os,
            .arch = platform.arch,
        } },
    };
}

pub fn install(io: Io, gpa: Allocator, root_allocator: Allocator, ws_root: []const u8, cas: *local_cas.LocalCas, r: *const Resolved, diag: ?*Diagnostic) ![]const u8 {
    const hex = r.digestHex();
    switch (r.source) {
        .plugin_store => |p| {
            const lockfiles = try gpa.alloc(plugin_store.Lockfile, p.spec.lockfiles.len);
            defer gpa.free(lockfiles);
            for (lockfiles, p.spec.lockfiles, p.lockfile_sha256s) |*lf, path, sum| lf.* = .{ .path = path, .sha256 = sum };
            try plugin_store.install(io, gpa, ws_root, cas, .{
                .name = p.spec.name,
                .plugin = p.spec.plugin,
                .module = p.module,
                .module_sha256 = p.module_sha256,
                .lockfiles = lockfiles,
                .os = p.os,
                .arch = p.arch,
                .dest_rel = r.dir_rel,
                .marker = &hex,
            }, diag);
        },
        .toolchain => |t| {
            const sources = try gpa.alloc(externals.ArchiveSource, t.platform.archives.len);
            defer gpa.free(sources);
            for (t.platform.archives, sources) |ar, *src| src.* = .{ .url = ar.url, .sha256 = ar.sha256, .exclude = ar.excludes };
            const single = sources.len == 1 and sources[0].exclude.len == 0;
            try externals.installArchive(io, gpa, cas.store_path, cas, .{
                .what = "toolchain",
                .name = t.spec.name,
                .archives = sources,
                .marker = if (single) null else &hex,
                .dest_rel = r.dir_rel,
                .strip_components = t.spec.strip_components,
                .read_only = true,
            }, diag);
        },
    }
    if (Io.Dir.openDirAbsolute(io, cas.store_path, .{})) |store_val| {
        var store = store_val;
        defer store.close(io);
        store.setTimestampsNow(io, r.dir_rel, .{}) catch {};
    } else |_| {}
    return Io.Dir.path.join(root_allocator, &.{ cas.store_path, r.dir_rel });
}

pub const MountSource = union(enum) {
    resolved: usize,
    target_store: *TargetStore,
    rule_scripts,
};

pub const Mount = struct {
    name: []const u8,
    digest: [32]u8,
    paths: []const []const u8,
    root_abs: []const u8,
    set: *Set,
    source: MountSource,

    pub fn treeDigest(self: Mount, io: Io, diag: ?*Diagnostic) !Digest {
        return switch (self.source) {
            .resolved => |i| self.set.treeDigest(io, i, diag),
            .target_store => |t| self.set.slotTree(io, .{ .resolved = &t.resolved.?, .root = &t.root, .tree = &t.tree, .lock = &t.lock }, diag),
            .rule_scripts => self.set.ruleScriptsTree(),
        };
    }
};

pub fn applyEnv(
    gpa: Allocator,
    env: *std.process.Environ.Map,
    mounts: []const Mount,
    ctx: anytype,
    comptime root_of: fn (@TypeOf(ctx), Mount, []u8) []const u8,
) !void {
    if (mounts.len == 0) return;
    var path: std.ArrayList(u8) = .empty;
    defer path.deinit(gpa);
    var root_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    for (mounts) |m| {
        const root = root_of(ctx, m, &root_buf);
        for (m.paths) |p| {
            if (path.items.len > 0) try path.append(gpa, ':');
            try path.appendSlice(gpa, root);
            if (!std.mem.eql(u8, p, ".")) {
                try path.append(gpa, '/');
                try path.appendSlice(gpa, p);
            }
        }
        var var_buf: [128]u8 = undefined;
        try env.put(try envVarName(&var_buf, m.name), root);
    }
    if (path.items.len == 0) return;
    if (env.get("PATH")) |old| {
        if (old.len > 0) {
            try path.append(gpa, ':');
            try path.appendSlice(gpa, old);
        }
    }
    try env.put("PATH", path.items);
}

pub const remote_launcher_name = "sindri-toolchains";

pub fn remoteLauncher(gpa: Allocator, mounts: []const Mount, env: []const ir.EnvVar) ![]u8 {
    var inherit_path = false;
    for (env) |kv| {
        if (std.mem.eql(u8, kv.key, "PATH")) inherit_path = true;
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var path: std.ArrayList(u8) = .empty;
    defer path.deinit(gpa);
    var var_buf: [128]u8 = undefined;
    for (mounts) |m| {
        try out.print(gpa, "export {s}=\"$PWD\"/", .{try envVarName(&var_buf, m.name)});
        try appendShellQuoted(gpa, &out, &.{ mount_dir, "/", m.name });
        try out.append(gpa, '\n');
        for (m.paths) |p| {
            if (path.items.len > 0) try path.append(gpa, ':');
            try path.appendSlice(gpa, "\"$PWD\"/");
            const sub: []const u8 = if (std.mem.eql(u8, p, ".")) "" else p;
            try appendShellQuoted(gpa, &path, &.{ mount_dir, "/", m.name, if (sub.len > 0) "/" else "", sub });
        }
    }
    if (path.items.len > 0) {
        try out.print(gpa, "export PATH={s}{s}\n", .{ path.items, if (inherit_path) "${PATH:+:\"$PATH\"}" else "" });
    }
    try out.appendSlice(gpa, "exec");
    var via_env = false;
    for (env) |kv| {
        if (isShellName(kv.key)) continue;
        if (!via_env) try out.appendSlice(gpa, " /usr/bin/env");
        via_env = true;
        try out.append(gpa, ' ');
        try appendShellQuoted(gpa, &out, &.{ kv.key, "=", kv.value });
    }
    try out.appendSlice(gpa, " \"$@\"");
    return out.toOwnedSlice(gpa);
}

fn isShellName(name: []const u8) bool {
    if (name.len == 0 or std.ascii.isDigit(name[0])) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}

fn appendShellQuoted(gpa: Allocator, out: *std.ArrayList(u8), parts: []const []const u8) !void {
    try out.append(gpa, '\'');
    for (parts) |part| for (part) |c| {
        if (c == '\'') try out.appendSlice(gpa, "'\\''") else try out.append(gpa, c);
    };
    try out.append(gpa, '\'');
}

pub fn resolveArgv0(io: Io, gpa: Allocator, env: *const std.process.Environ.Map, cwd_abs: []const u8, argv0: []const u8) !?[]u8 {
    if (argv0.len == 0 or std.mem.findScalar(u8, argv0, '/') != null) return null;
    const path = env.get("PATH") orelse return null;
    var it = std.mem.splitScalar(u8, path, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const cand = if (dir[0] == '/')
            try Io.Dir.path.join(gpa, &.{ dir, argv0 })
        else
            try Io.Dir.path.join(gpa, &.{ cwd_abs, dir, argv0 });
        const st = Io.Dir.cwd().statFile(io, cand, .{}) catch {
            gpa.free(cand);
            continue;
        };
        if (st.kind == .file and (!Io.File.Permissions.has_executable_bit or st.permissions.toMode() & 0o111 != 0)) return cand;
        gpa.free(cand);
    }
    return null;
}

pub const Set = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    ws_config: *const workspace_mod.WorkspaceConfig,
    platform: ?Platform,
    resolved: []Resolved,
    roots: []?[]const u8,
    trees: []?Digest,
    ws_root: []const u8 = "",
    cas: ?*local_cas.LocalCas = null,
    rule_scripts: ?*RuleScripts = null,
    locks: []Io.Mutex,
    plugin_module_paths: []const ?[]const u8 = &.{},
    unreadable_lockfiles: []const ?[]const u8 = &.{},
    plugins: []const ?PluginModule = &.{},
    target_stores: std.StringHashMapUnmanaged(*TargetStore) = .empty,
    target_stores_lock: Io.Mutex = .init,

    pub fn initWithLockfiles(gpa: Allocator, ws_config: *const workspace_mod.WorkspaceConfig, platform_in: ?Platform, lockfiles: Lockfiles) !Set {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const platform: ?Platform = if (platform_in) |p| .{ .os = try a.dupe(u8, p.os), .arch = try a.dupe(u8, p.arch) } else null;
        var list: std.ArrayList(Resolved) = .empty;
        if (platform) |pl| for (ws_config.toolchains) |tc| {
            const plat = tc.platformFor(pl.os, pl.arch) orelse continue;
            const digest = keyDigest(tc, plat);
            const hex = std.fmt.bytesToHex(digest, .lower);
            try list.append(a, .{
                .digest = digest,
                .dir_rel = try std.fmt.allocPrint(a, store_dir ++ "/{s}", .{&hex}),
                .source = .{ .toolchain = .{ .spec = tc, .platform = plat } },
            });
        };
        const unreadable = try a.alloc(?[]const u8, ws_config.plugin_stores.len);
        for (ws_config.plugin_stores, unreadable, 0..) |ps, *u, i| {
            const hashes: []const ?[32]u8 = if (i < lockfiles.plugin_stores.len) lockfiles.plugin_stores[i] else &.{};
            u.* = for (ps.lockfiles, 0..) |path, j| {
                if (j >= hashes.len or hashes[j] == null) break path;
            } else null;
        }
        if (platform) |pl| for (ws_config.plugin_stores, 0..) |ps, i| {
            if (unreadable[i] != null) continue;
            const lock = try a.alloc([32]u8, ps.lockfiles.len);
            for (lock, lockfiles.plugin_stores[i][0..lock.len]) |*dst, src| dst.* = src.?;
            const module_file = if (i < lockfiles.plugin_modules.len) lockfiles.plugin_modules[i] else null;
            const module = pluginModuleSha256(ps.module, module_file) orelse continue;
            const source: workspace_mod.PluginModule = switch (ps.module) {
                .label => .{ .path = try a.dupe(u8, builtModulePath(lockfiles.plugin_module_paths, i) orelse continue) },
                else => ps.module,
            };
            try list.append(a, try resolvePluginStore(a, ps, source, module, lock, pl.os, pl.arch));
        };
        const resolved = try list.toOwnedSlice(a);
        const roots = try a.alloc(?[]const u8, resolved.len);
        @memset(roots, null);
        const trees = try a.alloc(?Digest, resolved.len);
        @memset(trees, null);
        const locks = try a.alloc(Io.Mutex, resolved.len);
        @memset(locks, .init);
        const module_paths = try a.alloc(?[]const u8, lockfiles.plugin_module_paths.len);
        for (lockfiles.plugin_module_paths, module_paths) |src, *dst| dst.* = if (src) |path| try a.dupe(u8, path) else null;
        const plugins = try a.alloc(?PluginModule, lockfiles.plugins.len);
        for (lockfiles.plugins, plugins) |src, *dst| dst.* = if (src) |pm| .{ .module = switch (pm.module) {
            .path => |path| .{ .path = try a.dupe(u8, path) },
            else => pm.module,
        }, .sha256 = pm.sha256 } else null;
        return .{
            .gpa = gpa,
            .arena = arena,
            .ws_config = ws_config,
            .platform = platform,
            .resolved = resolved,
            .roots = roots,
            .trees = trees,
            .locks = locks,
            .plugin_module_paths = module_paths,
            .unreadable_lockfiles = unreadable,
            .plugins = plugins,
        };
    }

    pub fn registerStore(self: *Set, io: Io, label: []const u8, def: StoreDefinition, diag: ?*Diagnostic) !void {
        std.debug.assert(def.lockfiles.len == def.lockfile_sha256s.len and def.lockfiles.len > 0);
        const index = for (self.ws_config.plugins, 0..) |p, i| {
            if (std.mem.eql(u8, p.name, def.plugin)) break i;
        } else {
            diagnostic.report(diag, "{s} defines a store served by plugin \"{s}\", which WORKSPACE.kdl does not declare", .{ label, def.plugin });
            return error.UnknownStorePlugin;
        };
        try self.target_stores_lock.lock(io);
        defer self.target_stores_lock.unlock(io);
        const a = self.arena.allocator();
        const gop = try self.target_stores.getOrPut(a, label);
        if (gop.found_existing) return;
        errdefer _ = self.target_stores.remove(label);
        const owned_label = try a.dupe(u8, label);
        gop.key_ptr.* = owned_label;
        const entry = try a.create(TargetStore);
        entry.* = .{ .label = owned_label, .resolved = null };
        gop.value_ptr.* = entry;
        const spec = self.ws_config.plugins[index];
        const pl = self.platform orelse {
            entry.unavailable = "the remote executor offers no execution platform; declare one in a WORKSPACE.kdl execution block or pass --remote-platform=<os>-<arch>";
            return;
        };
        const pm = (if (index < self.plugins.len) self.plugins[index] else null) orelse {
            entry.unavailable = switch (spec.module) {
                .label => |l| try std.fmt.allocPrint(a, "its plugin \"{s}\" is built from {s}, and building that label needs the store itself; pin the plugin by url=/sha256= or a workspace file path", .{ spec.name, l }),
                .path => |path| try std.fmt.allocPrint(a, "its plugin module {s} cannot be read", .{path}),
                .http => |pin| try std.fmt.allocPrint(a, "its plugin \"{s}\" has an invalid sha256 {s}", .{ spec.name, pin.sha256 }),
            };
            return;
        };
        const lockfiles = try a.alloc([]const u8, def.lockfiles.len);
        for (def.lockfiles, lockfiles) |src, *dst| dst.* = try a.dupe(u8, src);
        entry.resolved = try resolveTargetStore(a, owned_label, spec, pm, lockfiles, try a.dupe([32]u8, def.lockfile_sha256s), pl);
    }

    pub fn targetStore(self: *Set, io: Io, label: []const u8) ?*TargetStore {
        self.target_stores_lock.lockUncancelable(io);
        defer self.target_stores_lock.unlock(io);
        return self.target_stores.get(label);
    }

    pub fn checkStores(self: *Set, io: Io, stores: []const ir.StoreRequest, toolchain_names: []const []const u8, requested_by: []const u8, diag: ?*Diagnostic) ToolchainError!void {
        for (stores, 0..) |req, i| {
            if (!workspace_mod.isToolchainName(req.role)) {
                diagnostic.report(diag, "rule for {s} requested store {s} as role '{s}', but a role is a lowercase letter, then lowercase letters, digits and '_'", .{ requested_by, req.label, req.role });
                return error.InvalidStoreRole;
            }
            for (stores[0..i]) |prev| if (std.mem.eql(u8, prev.role, req.role)) {
                diagnostic.report(diag, "rule for {s} requested stores {s} and {s} both as role '{s}'; give each store of an action its own role", .{ requested_by, prev.label, req.label, req.role });
                return error.InvalidStoreRole;
            };
            const taken = std.mem.eql(u8, req.role, rule_scripts) or self.ws_config.findToolchain(req.role) != null or self.ws_config.findPluginStore(req.role) != null or for (toolchain_names) |n| {
                if (std.mem.eql(u8, n, req.role)) break true;
            } else false;
            if (taken) {
                diagnostic.report(diag, "rule for {s} requested store {s} as role '{s}', which is the name of a toolchain or WORKSPACE.kdl store; choose another role", .{ requested_by, req.label, req.role });
                return error.InvalidStoreRole;
            }
            const entry = self.targetStore(io, req.label) orelse {
                diagnostic.report(diag, "rule for {s} requested store {s} as role '{s}', but {s} defines no store", .{ requested_by, req.label, req.role, req.label });
                return error.UnknownStore;
            };
            if (entry.resolved == null) {
                diagnostic.report(diag, "rule for {s} requested store {s} as role '{s}', but {s}", .{ requested_by, req.label, req.role, entry.unavailable });
                return error.ToolchainUnavailableForPlatform;
            }
        }
    }

    fn builtModulePath(paths: []const ?[]const u8, i: usize) ?[]const u8 {
        return if (i < paths.len) paths[i] else null;
    }

    fn unreadableLockfile(self: *const Set, name: []const u8) ?[]const u8 {
        for (self.ws_config.plugin_stores, 0..) |ps, i| {
            if (std.mem.eql(u8, ps.name, name)) return if (i < self.unreadable_lockfiles.len) self.unreadable_lockfiles[i] else null;
        }
        return null;
    }

    fn storeModuleBuilt(self: *const Set, name: []const u8) bool {
        for (self.ws_config.plugin_stores, 0..) |ps, i| {
            if (std.mem.eql(u8, ps.name, name)) return builtModulePath(self.plugin_module_paths, i) != null;
        }
        return false;
    }

    pub fn deinit(self: *Set) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn attach(self: *Set, ws_root: []const u8, cas: *local_cas.LocalCas) void {
        self.ws_root = ws_root;
        self.cas = cas;
    }

    pub fn attachRuleScripts(self: *Set, rs: *RuleScripts) void {
        self.rule_scripts = rs;
    }

    pub fn indexOf(self: *const Set, name: []const u8) ?usize {
        for (self.resolved, 0..) |r, i| {
            if (std.mem.eql(u8, r.name(), name)) return i;
        }
        return null;
    }

    pub fn check(self: *const Set, names: []const []const u8, requested_by: []const u8, diag: ?*Diagnostic) ToolchainError!void {
        for (names) |name| {
            if (self.indexOf(name) != null) continue;
            if (std.mem.eql(u8, name, rule_scripts)) {
                const rs = self.rule_scripts;
                if (rs != null and rs.?.dir_abs != null) continue;
                diagnostic.report(diag, "rule for {s} requested toolchain '{s}', but the workspace has no rules root", .{ requested_by, rule_scripts });
                return error.RuleScriptsMissing;
            }
            if (self.ws_config.findToolchain(name)) |_| {
                const pl = self.platform orelse {
                    diagnostic.report(diag, "rule for {s} requested toolchain '{s}', but the remote executor offers no execution platform; declare one in a WORKSPACE.kdl execution block or pass --remote-platform=<os>-<arch> (Sindri never sends the host's binary instead)", .{ requested_by, name });
                    return error.ToolchainUnavailableForPlatform;
                };
                diagnostic.report(diag, "rule for {s} requested toolchain '{s}', which WORKSPACE.kdl does not pin for execution platform {s}-{s}", .{ requested_by, name, pl.os, pl.arch });
                return error.ToolchainUnavailableForPlatform;
            }
            if (self.ws_config.findPluginStore(name)) |ps| {
                const lockfile = self.unreadableLockfile(name) orelse ps.lockfile;
                if (ps.module == .label and !self.storeModuleBuilt(name))
                    diagnostic.report(diag, "rule for {s} requested store '{s}', but its plugin \"{s}\" is built from {s}, and building that label needs the store itself; pin the plugin by url=/sha256= or a workspace file path", .{ requested_by, name, ps.plugin, ps.module.label })
                else if (self.platform == null)
                    diagnostic.report(diag, "rule for {s} requested store '{s}', but the remote executor offers no execution platform; declare one in a WORKSPACE.kdl execution block or pass --remote-platform=<os>-<arch>", .{ requested_by, name })
                else if (ps.module == .path)
                    diagnostic.report(diag, "rule for {s} requested store '{s}', but its lockfile {s} or its plugin module {s} cannot be read", .{ requested_by, name, lockfile, ps.module.path })
                else
                    diagnostic.report(diag, "rule for {s} requested store '{s}', but its lockfile {s} cannot be read", .{ requested_by, name, lockfile });
                return error.ToolchainUnavailableForPlatform;
            }
            diagnostic.report(diag, "rule for {s} requested unknown toolchain '{s}' (not declared in WORKSPACE.kdl)", .{ requested_by, name });
            return error.UnknownToolchain;
        }
    }

    pub fn resolveRequested(
        self: *const Set,
        io: Io,
        sources: *source_cache.SourceCache,
        ws_dir: Io.Dir,
        names: []const []const u8,
        requested_by: []const u8,
        diag: ?*Diagnostic,
    ) !void {
        for (names) |name| {
            if (!std.mem.eql(u8, name, rule_scripts)) continue;
            const rs = self.rule_scripts orelse return error.RuleScriptsMissing;
            _ = try rs.resolve(io, self.gpa, self.cas orelse return error.ToolchainStoreNotAttached, sources, ws_dir, requested_by, diag);
        }
    }

    pub fn ruleScriptsTree(self: *const Set) !Digest {
        const rs = self.rule_scripts orelse return error.RuleScriptsMissing;
        return rs.tree orelse error.RuleScriptsUnresolved;
    }

    pub fn digests(self: *Set, gpa: Allocator, names: []const []const u8) ![]const [32]u8 {
        return self.mountDigests(null, gpa, names, &.{});
    }

    pub fn mountDigests(self: *Set, io: ?Io, gpa: Allocator, names: []const []const u8, stores: []const ir.StoreRequest) ![]const [32]u8 {
        const out = try gpa.alloc([32]u8, names.len + stores.len);
        errdefer gpa.free(out);
        for (names, out[0..names.len]) |name, *d| {
            if (std.mem.eql(u8, name, rule_scripts)) {
                d.* = ruleScriptsDigest(try self.ruleScriptsTree());
                continue;
            }
            d.* = self.resolved[self.indexOf(name) orelse return error.UnknownToolchain].digest;
        }
        for (stores, out[names.len..]) |req, *d| {
            const entry = self.targetStore(io.?, req.label) orelse return error.UnknownStore;
            d.* = (entry.resolved orelse return error.ToolchainUnavailableForPlatform).digest;
        }
        return out;
    }

    pub fn ensure(self: *Set, io: Io, gpa: Allocator, names: []const []const u8, diag: ?*Diagnostic) ![]Mount {
        return self.ensureMounts(io, gpa, names, &.{}, diag);
    }

    pub fn ensureMounts(self: *Set, io: Io, gpa: Allocator, names: []const []const u8, stores: []const ir.StoreRequest, diag: ?*Diagnostic) ![]Mount {
        const out = try gpa.alloc(Mount, names.len + stores.len);
        errdefer gpa.free(out);
        for (names, out[0..names.len]) |name, *m| {
            if (std.mem.eql(u8, name, rule_scripts)) {
                m.* = .{
                    .name = rule_scripts,
                    .digest = ruleScriptsDigest(try self.ruleScriptsTree()),
                    .paths = &.{},
                    .root_abs = self.rule_scripts.?.dir_abs.?,
                    .set = self,
                    .source = .rule_scripts,
                };
                continue;
            }
            const i = self.indexOf(name) orelse return error.UnknownToolchain;
            m.* = .{
                .name = self.resolved[i].name(),
                .digest = self.resolved[i].digest,
                .paths = self.resolved[i].paths(),
                .root_abs = try self.ensureOne(io, i, diag),
                .set = self,
                .source = .{ .resolved = i },
            };
        }
        for (stores, out[names.len..]) |req, *m| {
            const entry = self.targetStore(io, req.label) orelse return error.UnknownStore;
            const r = &(entry.resolved orelse return error.ToolchainUnavailableForPlatform);
            m.* = .{
                .name = req.role,
                .digest = r.digest,
                .paths = &.{},
                .root_abs = try self.slotRoot(io, .{ .resolved = r, .root = &entry.root, .tree = &entry.tree, .lock = &entry.lock }, diag),
                .set = self,
                .source = .{ .target_store = entry },
            };
        }
        return out;
    }

    const Slot = struct {
        resolved: *const Resolved,
        root: *?[]const u8,
        tree: *?Digest,
        lock: *Io.Mutex,
    };

    fn slotOf(self: *Set, i: usize) Slot {
        return .{ .resolved = &self.resolved[i], .root = &self.roots[i], .tree = &self.trees[i], .lock = &self.locks[i] };
    }

    fn ensureOne(self: *Set, io: Io, i: usize, diag: ?*Diagnostic) ![]const u8 {
        return self.slotRoot(io, self.slotOf(i), diag);
    }

    fn slotRoot(self: *Set, io: Io, slot: Slot, diag: ?*Diagnostic) ![]const u8 {
        try slot.lock.lock(io);
        defer slot.lock.unlock(io);
        if (slot.root.*) |root| return root;
        const cas = self.cas orelse return error.ToolchainStoreNotAttached;
        const root = try install(io, self.gpa, self.arena.allocator(), self.ws_root, cas, slot.resolved, diag);
        slot.root.* = root;
        return root;
    }

    pub fn treeDigest(self: *Set, io: Io, i: usize, diag: ?*Diagnostic) !Digest {
        return self.slotTree(io, self.slotOf(i), diag);
    }

    fn slotTree(self: *Set, io: Io, slot: Slot, diag: ?*Diagnostic) !Digest {
        _ = try self.slotRoot(io, slot, diag);
        try slot.lock.lock(io);
        defer slot.lock.unlock(io);
        if (slot.tree.*) |t| return t;
        const cas = self.cas.?;
        const r = slot.resolved;
        var store = try Io.Dir.openDirAbsolute(io, cas.store_path, .{});
        defer store.close(io);
        const cache_rel = try std.fmt.allocPrint(self.gpa, "{s}.tree", .{r.dir_rel});
        defer self.gpa.free(cache_rel);

        if (store.readFileAlloc(io, cache_rel, self.gpa, .limited(256))) |cached| {
            defer self.gpa.free(cached);
            if (Digest.parseLine(cached)) |d| {
                if (cas.contains(io, d)) {
                    slot.tree.* = d;
                    return d;
                }
            }
        } else |_| {}

        var dir = try store.openDir(io, r.dir_rel, .{ .iterate = true });
        defer dir.close(io);
        const d = try ingestTree(io, self.gpa, cas, dir, r.name(), diag);
        var line_buf: [Digest.line_max_len]u8 = undefined;
        const line = d.formatLine(&line_buf);
        local_cas.LocalCas.writeFileAtomic(io, cas.tmp_dir, "tree", store, cache_rel, line, .{}) catch {};
        slot.tree.* = d;
        return d;
    }
};

const IngestJob = struct {
    entry: merkle.TreeEntry,
    err: ?anyerror = null,
};

const Ingest = struct {
    io: Io,
    cas: *local_cas.LocalCas,
    dir: Io.Dir,

    fn one(in: *const Ingest, job: *IngestJob) !void {
        const st = try in.dir.statFile(in.io, job.entry.path, .{});
        job.entry.is_executable = path_mod.isExecutableMode(st.permissions);
        job.entry.digest = try in.cas.putFile(in.io, in.dir, job.entry.path);
    }
};

fn ingestTree(io: Io, gpa: Allocator, cas: *local_cas.LocalCas, dir: Io.Dir, name: []const u8, diag: ?*Diagnostic) !Digest {
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    var jobs: std.ArrayList(IngestJob) = .empty;
    defer {
        for (jobs.items) |j| gpa.free(j.entry.path);
        jobs.deinit(gpa);
    }
    while (try walker.next(io)) |entry| switch (entry.kind) {
        .directory => {},
        .file => {
            if (std.mem.eql(u8, entry.path, externals.marker_name)) continue;
            const path = try gpa.dupe(u8, entry.path);
            errdefer gpa.free(path);
            try jobs.append(gpa, .{ .entry = .{ .path = path, .digest = undefined } });
        },
        else => {
            diagnostic.report(diag, "toolchain '{s}' contains '{s}', which is not a regular file or directory; remote execution supports neither symlinks nor special files in toolchains yet", .{ name, entry.path });
            return error.ToolchainHasSymlinks;
        },
    };
    const ctx: Ingest = .{ .io = io, .cas = cas, .dir = dir };
    try package_store.forEachParallel(IngestJob, jobs.items, &ctx, Ingest.one);
    const entries = try gpa.alloc(merkle.TreeEntry, jobs.items.len);
    defer gpa.free(entries);
    for (jobs.items, entries) |j, *e| {
        if (j.err) |err| return err;
        e.* = j.entry;
    }
    return merkle.buildAndStoreTree(io, gpa, cas, entries);
}

const testing = std.testing;
const two_platforms = toolchain_key.two_platforms;

test "Set.check rejects unknown toolchains and toolchains without a host platform" {
    var ws = try workspace_mod.parse(testing.allocator, two_platforms);
    defer ws.deinit();
    var set = try Set.initWithLockfiles(testing.allocator, &ws, .{ .os = "macos", .arch = "aarch64" }, .{});
    defer set.deinit();
    var diag = Diagnostic.init(testing.allocator);
    defer diag.deinit();

    try set.check(&.{"bun"}, "//a:b", &diag);
    try testing.expectError(error.UnknownToolchain, set.check(&.{ "bun", "node" }, "//a:b", &diag));
    try testing.expect(std.mem.find(u8, diag.get().?, "unknown toolchain 'node'") != null);
    try testing.expectError(error.ToolchainUnavailableForPlatform, set.check(&.{"zig"}, "//a:b", &diag));
    try testing.expect(std.mem.find(u8, diag.get().?, "macos-aarch64") != null);

    var unknown = try Set.initWithLockfiles(testing.allocator, &ws, null, .{});
    defer unknown.deinit();
    try testing.expectError(error.ToolchainUnavailableForPlatform, unknown.check(&.{"bun"}, "//a:b", &diag));
    try testing.expect(std.mem.find(u8, diag.get().?, "--remote-platform") != null);
    try testing.expectError(error.UnknownToolchain, unknown.check(&.{"node"}, "//a:b", &diag));
}

test "plugin stores key on the plugin module's sha256, the lockfile and the platform, and a label plugin needs its built module" {
    const gpa = testing.allocator;
    const pinned = "1111111111111111111111111111111111111111111111111111111111111111";
    const src = "plugin \"reg\" url=\"https://example.invalid/reg.wasm\" sha256=\"" ++ pinned ++ "\" {\n    store \"pkgs\" { lockfile \"reg.lock\" }\n}\n" ++
        "plugin \"local\" wasm=\"tools/local.wasm\" {\n    store \"local_pkgs\" { lockfile \"local.lock\" }\n}\n" ++
        "plugin \"built\" wasm=\"//tools:plugin\" {\n    store \"built_pkgs\" { lockfile \"built.lock\" }\n}\n";
    var ws = try workspace_mod.parse(gpa, src);
    defer ws.deinit();
    const lock_a: [32]u8 = @splat(1);
    const lock_b: [32]u8 = @splat(2);
    const module_a: [32]u8 = @splat(3);
    const module_b: [32]u8 = @splat(4);
    const mac: Platform = .{ .os = "macos", .arch = "aarch64" };
    const Keys = struct { pkgs: [32]u8, local: [32]u8 };
    const keys = struct {
        fn of(w: *const workspace_mod.WorkspaceConfig, platform: ?Platform, locks: []const []const ?[32]u8, modules: []const ?[32]u8) !Keys {
            var set = try Set.initWithLockfiles(testing.allocator, w, platform, .{ .plugin_stores = locks, .plugin_modules = modules });
            defer set.deinit();
            try testing.expect(set.indexOf("built_pkgs") == null);
            const pkgs = set.resolved[set.indexOf("pkgs").?];
            try testing.expectEqual(@as(usize, 0), pkgs.paths().len);
            try testing.expectEqualStrings("reg.lock", pkgs.source.plugin_store.spec.lockfile);
            return .{ .pkgs = pkgs.digest, .local = set.resolved[set.indexOf("local_pkgs").?].digest };
        }
    }.of;

    const base = try keys(&ws, mac, &.{ &.{lock_a}, &.{lock_a}, &.{lock_a} }, &.{ null, module_a, null });
    var pinned_bytes: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&pinned_bytes, pinned);
    try testing.expectEqualSlices(u8, &pluginStoreDigest(pinned_bytes, "pkgs", lock_a, "macos", "aarch64"), &base.pkgs);
    try testing.expectEqualSlices(u8, &pluginStoreDigest(module_a, "local_pkgs", lock_a, "macos", "aarch64"), &base.local);
    const variants = [_]Keys{
        base,
        try keys(&ws, mac, &.{ &.{lock_b}, &.{lock_b}, &.{lock_a} }, &.{ null, module_a, null }),
        try keys(&ws, mac, &.{ &.{lock_a}, &.{lock_a}, &.{lock_a} }, &.{ null, module_b, null }),
        try keys(&ws, .{ .os = "linux", .arch = "aarch64" }, &.{ &.{lock_a}, &.{lock_a}, &.{lock_a} }, &.{ null, module_a, null }),
        try keys(&ws, .{ .os = "macos", .arch = "x86_64" }, &.{ &.{lock_a}, &.{lock_a}, &.{lock_a} }, &.{ null, module_a, null }),
    };
    for (variants, 0..) |x, i| for (variants[0..i]) |y| try testing.expect(!std.mem.eql(u8, &x.local, &y.local));
    try testing.expectEqualSlices(u8, &base.pkgs, &variants[2].pkgs);
    try testing.expect(!std.mem.eql(u8, &base.pkgs, &variants[1].pkgs));
    try testing.expect(!std.mem.eql(u8, &pluginStoreDigest(module_a, "a", lock_a, "linux", "x86_64"), &pluginStoreDigest(module_a, "b", lock_a, "linux", "x86_64")));

    var diag = Diagnostic.init(gpa);
    defer diag.deinit();
    var set = try Set.initWithLockfiles(gpa, &ws, mac, .{ .plugin_stores = &.{ &.{null}, &.{lock_a}, &.{lock_a} }, .plugin_modules = &.{ null, null, null } });
    defer set.deinit();
    try testing.expectError(error.ToolchainUnavailableForPlatform, set.check(&.{"built_pkgs"}, "//a:b", &diag));
    try testing.expectEqualStrings("rule for //a:b requested store 'built_pkgs', but its plugin \"built\" is built from //tools:plugin, and building that label needs the store itself; pin the plugin by url=/sha256= or a workspace file path", diag.get().?);
    try testing.expectError(error.ToolchainUnavailableForPlatform, set.check(&.{"pkgs"}, "//a:b", &diag));
    try testing.expectEqualStrings("rule for //a:b requested store 'pkgs', but its lockfile reg.lock cannot be read", diag.get().?);
    try testing.expectError(error.ToolchainUnavailableForPlatform, set.check(&.{"local_pkgs"}, "//a:b", &diag));
    try testing.expectEqualStrings("rule for //a:b requested store 'local_pkgs', but its lockfile local.lock or its plugin module tools/local.wasm cannot be read", diag.get().?);
    var remote = try Set.initWithLockfiles(gpa, &ws, null, .{ .plugin_stores = &.{ &.{lock_a}, &.{lock_a}, &.{lock_a} }, .plugin_modules = &.{ null, module_a, null } });
    defer remote.deinit();
    try testing.expectError(error.ToolchainUnavailableForPlatform, remote.check(&.{"pkgs"}, "//a:b", &diag));
    try testing.expect(std.mem.find(u8, diag.get().?, "--remote-platform") != null);

    const built_paths: []const ?[]const u8 = &.{ null, null, "sindri-out/tools/plugin.wasm" };
    var built = try Set.initWithLockfiles(gpa, &ws, mac, .{ .plugin_stores = &.{ &.{lock_a}, &.{lock_a}, &.{lock_a} }, .plugin_modules = &.{ null, module_a, module_b }, .plugin_module_paths = built_paths });
    defer built.deinit();
    try built.check(&.{"built_pkgs"}, "//a:b", &diag);
    const b = built.resolved[built.indexOf("built_pkgs").?];
    try testing.expectEqualSlices(u8, &pluginStoreDigest(module_b, "built_pkgs", lock_a, "macos", "aarch64"), &b.digest);
    try testing.expectEqualStrings("sindri-out/tools/plugin.wasm", b.source.plugin_store.module.path);
    var unlocked = try Set.initWithLockfiles(gpa, &ws, mac, .{ .plugin_stores = &.{ &.{lock_a}, &.{lock_a}, &.{null} }, .plugin_modules = &.{ null, module_a, module_b }, .plugin_module_paths = built_paths });
    defer unlocked.deinit();
    try testing.expectError(error.ToolchainUnavailableForPlatform, unlocked.check(&.{"built_pkgs"}, "//a:b", &diag));
    try testing.expectEqualStrings("rule for //a:b requested store 'built_pkgs', but its lockfile built.lock cannot be read", diag.get().?);
}

test "a store with several lock files keys on every path and sha256 in order, a single lock file keys on its sha256 alone, and an unreadable one is named" {
    const gpa = testing.allocator;
    const src = "plugin \"go\" wasm=\"go.wasm\" {\n    store \"single\" { lockfile \"go.work.sum\" }\n" ++
        "    store \"multi\" {\n        lockfile \"go.work.sum\" \"app/go.sum\"\n    }\n" ++
        "    store \"swapped\" {\n        lockfile \"app/go.sum\" \"go.work.sum\"\n    }\n}\n";
    var ws = try workspace_mod.parse(gpa, src);
    defer ws.deinit();
    const module: [32]u8 = @splat(3);
    const work: [32]u8 = @splat(1);
    const app: [32]u8 = @splat(2);
    const changed: [32]u8 = @splat(9);
    const linux: Platform = .{ .os = "linux", .arch = "x86_64" };
    const Keys = struct { single: [32]u8, multi: [32]u8, swapped: [32]u8 };
    const keys = struct {
        fn of(w: *const workspace_mod.WorkspaceConfig, first: [32]u8, second: [32]u8) !Keys {
            var set = try Set.initWithLockfiles(testing.allocator, w, linux, .{
                .plugin_stores = &.{ &.{first}, &.{ first, second }, &.{ second, first } },
                .plugin_modules = &.{ @as([32]u8, @splat(3)), @as([32]u8, @splat(3)), @as([32]u8, @splat(3)) },
            });
            defer set.deinit();
            const multi = set.resolved[set.indexOf("multi").?];
            try testing.expectEqual(@as(usize, 2), multi.source.plugin_store.lockfile_sha256s.len);
            try testing.expectEqualSlices(u8, &second, &multi.source.plugin_store.lockfile_sha256s[1]);
            return .{ .single = set.resolved[set.indexOf("single").?].digest, .multi = multi.digest, .swapped = set.resolved[set.indexOf("swapped").?].digest };
        }
    }.of;

    const base = try keys(&ws, work, app);
    try testing.expectEqualSlices(u8, &pluginStoreDigest(module, "single", work, "linux", "x86_64"), &base.single);
    try testing.expect(!std.mem.eql(u8, &pluginStoreDigest(module, "multi", work, "linux", "x86_64"), &base.multi));
    const first_changed = try keys(&ws, changed, app);
    const second_changed = try keys(&ws, work, changed);
    try testing.expect(!std.mem.eql(u8, &base.multi, &first_changed.multi));
    try testing.expect(!std.mem.eql(u8, &base.multi, &second_changed.multi));
    try testing.expect(!std.mem.eql(u8, &first_changed.multi, &second_changed.multi));
    try testing.expectEqualSlices(u8, &base.single, &second_changed.single);
    try testing.expect(!std.mem.eql(u8, &lockfilesDigest(&.{ "a", "b" }, &.{ work, app }), &lockfilesDigest(&.{ "b", "a" }, &.{ app, work })));

    var set = try Set.initWithLockfiles(gpa, &ws, linux, .{ .plugin_stores = &.{ &.{work}, &.{ work, null }, &.{} }, .plugin_modules = &.{ module, module, module } });
    defer set.deinit();
    try testing.expect(set.indexOf("single") != null);
    var diag = Diagnostic.init(gpa);
    defer diag.deinit();
    try testing.expectError(error.ToolchainUnavailableForPlatform, set.check(&.{"multi"}, "//a:b", &diag));
    try testing.expectEqualStrings("rule for //a:b requested store 'multi', but its lockfile app/go.sum or its plugin module go.wasm cannot be read", diag.get().?);
    try testing.expectError(error.ToolchainUnavailableForPlatform, set.check(&.{"swapped"}, "//a:b", &diag));
    try testing.expectEqualStrings("rule for //a:b requested store 'swapped', but its lockfile app/go.sum or its plugin module go.wasm cannot be read", diag.get().?);
}

test "applyEnv prepends toolchain path dirs in request order and sets SINDRI_TOOLCHAIN_<NAME>" {
    const gpa = testing.allocator;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    var dummy: Set = undefined;
    const mounts = [_]Mount{
        .{ .name = "bun", .digest = undefined, .paths = &.{"bin"}, .root_abs = "/ws/.sindri/toolchains/aa", .set = &dummy, .source = .{ .resolved = 0 } },
        .{ .name = "zig", .digest = undefined, .paths = &.{ ".", "tools" }, .root_abs = "/ws/.sindri/toolchains/bb", .set = &dummy, .source = .{ .resolved = 1 } },
    };
    const Ctx = struct {
        fn root(_: void, m: Mount, _: []u8) []const u8 {
            return m.root_abs;
        }
    };
    try applyEnv(gpa, &env, &mounts, {}, Ctx.root);
    try testing.expectEqualStrings("/ws/.sindri/toolchains/aa/bin:/ws/.sindri/toolchains/bb:/ws/.sindri/toolchains/bb/tools:/usr/bin:/bin", env.get("PATH").?);
    try testing.expectEqualStrings("/ws/.sindri/toolchains/bb", env.get("SINDRI_TOOLCHAIN_ZIG").?);
}

test "applyEnv leaves PATH without an empty component when the mounts have no path dirs" {
    const gpa = testing.allocator;
    var dummy: Set = undefined;
    const stores = [_]Mount{
        .{ .name = "pkgs", .digest = undefined, .paths = &.{}, .root_abs = "/ws/.sindri/toolchains/cc", .set = &dummy, .source = .{ .resolved = 0 } },
    };
    const Ctx = struct {
        fn root(_: void, m: Mount, _: []u8) []const u8 {
            return m.root_abs;
        }
    };

    var with_path = std.process.Environ.Map.init(gpa);
    defer with_path.deinit();
    try with_path.put("PATH", "/usr/bin:/bin");
    try applyEnv(gpa, &with_path, &stores, {}, Ctx.root);
    try testing.expectEqualStrings("/usr/bin:/bin", with_path.get("PATH").?);
    try testing.expectEqualStrings("/ws/.sindri/toolchains/cc", with_path.get("SINDRI_TOOLCHAIN_PKGS").?);

    var without_path = std.process.Environ.Map.init(gpa);
    defer without_path.deinit();
    try applyEnv(gpa, &without_path, &stores, {}, Ctx.root);
    try testing.expect(without_path.get("PATH") == null);
}

test "Set.ensure installs a toolchain read-only into its content-addressed dir once, and ingests its tree" {
    const gpa = testing.allocator;
    const io = testing.io;
    const archive_mod = @import("archive.zig");
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    defer externals.deleteTreeForce(io, tmp.dir, ".sindri/" ++ store_dir);
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const tgz = try archive_mod.buildArchive(gpa, .tar_gz, &.{
        .{ .name = "package/bin/tool", .data = "#!/bin/sh\necho tool\n", .mode = 0o755 },
        .{ .name = "package/README", .data = "hi\n" },
    });
    defer gpa.free(tgz);
    var cas = try local_cas.LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    const hex = (try cas.putBytes(io, tgz)).toHex();
    const src = try std.fmt.allocPrint(gpa,
        \\toolchain "tool" version="1" strip_components=1 {{
        \\    path "bin"
        \\    platform os="linux" arch="x86_64" url="http://127.0.0.1:1/tool.tgz" sha256="{s}"
        \\}}
    , .{&hex});
    defer gpa.free(src);
    var ws = try workspace_mod.parse(gpa, src);
    defer ws.deinit();
    var set = try Set.initWithLockfiles(gpa, &ws, .{ .os = "linux", .arch = "x86_64" }, .{});
    defer set.deinit();
    set.attach(root, &cas);

    const mounts = try set.ensure(io, gpa, &.{"tool"}, null);
    defer gpa.free(mounts);
    const dhex = set.resolved[0].digestHex();
    const expect_root = try std.fmt.allocPrint(gpa, "{s}/.sindri/toolchains/{s}", .{ root, &dhex });
    defer gpa.free(expect_root);
    try testing.expectEqualStrings(expect_root, mounts[0].root_abs);

    var tc_dir = try Io.Dir.openDirAbsolute(io, mounts[0].root_abs, .{});
    defer tc_dir.close(io);
    const tool = try tc_dir.readFileAlloc(io, "bin/tool", gpa, .limited(64));
    defer gpa.free(tool);
    try testing.expectEqualStrings("#!/bin/sh\necho tool\n", tool);
    if (Io.File.Permissions.has_executable_bit) {
        try testing.expectEqual(@as(std.posix.mode_t, 0o555), (try tc_dir.statFile(io, "bin/tool", .{})).permissions.toMode() & 0o777);
        try testing.expectEqual(@as(std.posix.mode_t, 0o444), (try tc_dir.statFile(io, "README", .{})).permissions.toMode() & 0o777);
        try testing.expectEqual(@as(std.posix.mode_t, 0o555), (try tc_dir.statFile(io, "bin", .{})).permissions.toMode() & 0o777);
    }

    const tree = try set.treeDigest(io, 0, null);
    const tool_d = Digest.fromBytes("#!/bin/sh\necho tool\n");
    const readme_d = Digest.fromBytes("hi\n");
    var expected = try merkle.buildTree(gpa, &.{
        .{ .path = "bin/tool", .digest = tool_d, .is_executable = Io.File.Permissions.has_executable_bit },
        .{ .path = "README", .digest = readme_d },
    });
    defer expected.deinit();
    try testing.expect(tree.eql(expected.root_digest));
    try testing.expect(cas.contains(io, tool_d));

    var blob_buf: [128]u8 = undefined;
    try tmp.dir.deleteFile(io, try std.fmt.bufPrint(&blob_buf, ".sindri/cas/blobs/{s}", .{&hex}));
    var set2 = try Set.initWithLockfiles(gpa, &ws, .{ .os = "linux", .arch = "x86_64" }, .{});
    defer set2.deinit();
    set2.attach(root, &cas);
    const m2 = try set2.ensure(io, gpa, &.{"tool"}, null);
    defer gpa.free(m2);
    try testing.expect((try set2.treeDigest(io, 0, null)).eql(tree));

    externals.deleteTreeForce(io, tmp.dir, ".sindri/toolchains");
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, ".sindri/toolchains", .{}));
}

test "Set.ensure from several processes sharing a store installs one complete tree" {
    const gpa = testing.allocator;
    const io = testing.io;
    const archive_mod = @import("archive.zig");
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    defer externals.deleteTreeForce(io, tmp.dir, ".sindri/" ++ store_dir);
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var files: [64]archive_mod.TestEntry = undefined;
    var names: [64][16]u8 = undefined;
    for (&files, &names, 0..) |*f, *nb, i| f.* = .{ .name = try std.fmt.bufPrint(nb, "package/f{d}", .{i}), .data = "x" };
    const tgz = try archive_mod.buildArchive(gpa, .tar_gz, &files);
    defer gpa.free(tgz);
    const hex = blk: {
        var cas = try local_cas.LocalCas.init(io, gpa, root);
        defer cas.deinit(io);
        break :blk (try cas.putBytes(io, tgz)).toHex();
    };
    const src = try std.fmt.allocPrint(gpa,
        \\toolchain "tool" version="1" strip_components=1 {{
        \\    platform os="linux" arch="x86_64" url="http://127.0.0.1:1/tool.tgz" sha256="{s}"
        \\}}
    , .{&hex});
    defer gpa.free(src);
    var ws = try workspace_mod.parse(gpa, src);
    defer ws.deinit();

    const Worker = struct {
        root: []const u8,
        ws: *const workspace_mod.WorkspaceConfig,
        count: usize = 0,
        err: ?anyerror = null,
        fn run(w: *@This()) void {
            w.install() catch |e| {
                w.err = e;
            };
        }
        fn install(w: *@This()) !void {
            var cas = try local_cas.LocalCas.init(testing.io, testing.allocator, w.root);
            defer cas.deinit(testing.io);
            var set = try Set.initWithLockfiles(testing.allocator, w.ws, .{ .os = "linux", .arch = "x86_64" }, .{});
            defer set.deinit();
            set.attach(w.root, &cas);
            const mounts = try set.ensure(testing.io, testing.allocator, &.{"tool"}, null);
            defer testing.allocator.free(mounts);
            var dir = try Io.Dir.openDirAbsolute(testing.io, mounts[0].root_abs, .{ .iterate = true });
            defer dir.close(testing.io);
            var it = dir.iterate();
            while (try it.next(testing.io)) |_| w.count += 1;
        }
    };
    const n = 6;
    var workers: [n]Worker = undefined;
    var threads: [n]std.Thread = undefined;
    for (&workers, &threads) |*w, *t| {
        w.* = .{ .root = root, .ws = &ws };
        t.* = try std.Thread.spawn(.{}, Worker.run, .{w});
    }
    for (threads) |t| t.join();
    for (workers) |w| {
        if (w.err) |e| return e;
        try testing.expectEqual(@as(usize, files.len + 1), w.count);
    }

    var tc = try tmp.dir.openDir(io, ".sindri/" ++ store_dir, .{ .iterate = true });
    defer tc.close(io);
    var it = tc.iterate();
    var entries: usize = 0;
    while (try it.next(io)) |e| {
        entries += 1;
        try testing.expect(!std.mem.startsWith(u8, e.name, ".tmp-"));
    }
    try testing.expectEqual(@as(usize, 2), entries);
}

test "Set.ensure installs a toolchain while another toolchain's install holds its lock" {
    const gpa = testing.allocator;
    const io = testing.io;
    const archive_mod = @import("archive.zig");
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    defer externals.deleteTreeForce(io, tmp.dir, ".sindri/" ++ store_dir);
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var cas = try local_cas.LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    const tgz_a = try archive_mod.buildArchive(gpa, .tar_gz, &.{.{ .name = "package/a", .data = "a" }});
    defer gpa.free(tgz_a);
    const tgz_b = try archive_mod.buildArchive(gpa, .tar_gz, &.{.{ .name = "package/b", .data = "b" }});
    defer gpa.free(tgz_b);
    const hex_a = (try cas.putBytes(io, tgz_a)).toHex();
    const hex_b = (try cas.putBytes(io, tgz_b)).toHex();
    const src = try std.fmt.allocPrint(gpa,
        \\toolchain "a" version="1" strip_components=1 {{
        \\    platform os="linux" arch="x86_64" url="http://127.0.0.1:1/a.tgz" sha256="{s}"
        \\}}
        \\toolchain "b" version="1" strip_components=1 {{
        \\    platform os="linux" arch="x86_64" url="http://127.0.0.1:1/b.tgz" sha256="{s}"
        \\}}
    , .{ &hex_a, &hex_b });
    defer gpa.free(src);
    var ws = try workspace_mod.parse(gpa, src);
    defer ws.deinit();

    var set = try Set.initWithLockfiles(gpa, &ws, .{ .os = "linux", .arch = "x86_64" }, .{});
    defer set.deinit();
    set.attach(root, &cas);
    const a = set.indexOf("a").?;
    const b = set.indexOf("b").?;

    try set.locks[a].lock(io);
    const mounts_b = set.ensure(io, gpa, &.{"b"}, null) catch |err| {
        set.locks[a].unlock(io);
        return err;
    };
    defer gpa.free(mounts_b);
    const tree_b = set.treeDigest(io, b, null);
    set.locks[a].unlock(io);
    _ = try tree_b;
    try testing.expectEqual(@as(?[]const u8, null), set.roots[a]);
    var dir_b = try Io.Dir.openDirAbsolute(io, mounts_b[0].root_abs, .{});
    defer dir_b.close(io);
    try dir_b.access(io, "b", .{});

    const mounts_a = try set.ensure(io, gpa, &.{"a"}, null);
    defer gpa.free(mounts_a);
    try testing.expect(set.roots[a] != null);
}

test "Set.ensure merges a toolchain platform's archives into one read-only tree and refuses collisions" {
    const gpa = testing.allocator;
    const io = testing.io;
    const archive_mod = @import("archive.zig");
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    defer externals.deleteTreeForce(io, tmp.dir, ".sindri/" ++ store_dir);
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var cas = try local_cas.LocalCas.init(io, gpa, root);
    defer cas.deinit(io);

    const rustc = try archive_mod.buildArchive(gpa, .tar_xz, &.{
        .{ .name = "rustc-1-x/rustc/bin/rustc", .data = "rustc", .mode = 0o755 },
        .{ .name = "rustc-1-x/rustc/lib/rustlib/x/lib/librustc.so", .data = "so" },
        .{ .name = "rustc-1-x/rustc/manifest.in", .data = "file:bin/rustc" },
        .{ .name = "rustc-1-x/install.sh", .data = "#!/bin/sh" },
    });
    defer gpa.free(rustc);
    const std_y = try archive_mod.buildArchive(gpa, .tar_xz, &.{
        .{ .name = "rust-std-1-y/rust-std-y/lib/rustlib/y/lib/libstd.rlib", .data = "std" },
        .{ .name = "rust-std-1-y/rust-std-y/manifest.in", .data = "file:lib/rustlib/y/lib/libstd.rlib" },
    });
    defer gpa.free(std_y);
    const rustc_hex = (try cas.putBytes(io, rustc)).toHex();
    const std_hex = (try cas.putBytes(io, std_y)).toHex();

    const Case = struct { exclude: []const u8, ok: bool };
    for ([_]Case{ .{ .exclude = "exclude \"manifest.in\"", .ok = true }, .{ .exclude = "", .ok = false } }) |c| {
        const src = try std.fmt.allocPrint(gpa,
            \\toolchain "rust" version="1" strip_components=2 {{
            \\    path "bin"
            \\    platform os="linux" arch="x86_64" {{
            \\        archive url="http://127.0.0.1:1/rustc.tar.xz" sha256="{s}" {{ {s} }}
            \\        archive url="http://127.0.0.1:1/rust-std.tar.xz" sha256="{s}" {{ {s} }}
            \\    }}
            \\}}
        , .{ &rustc_hex, c.exclude, &std_hex, c.exclude });
        defer gpa.free(src);
        var ws = try workspace_mod.parse(gpa, src);
        defer ws.deinit();
        var set = try Set.initWithLockfiles(gpa, &ws, .{ .os = "linux", .arch = "x86_64" }, .{});
        defer set.deinit();
        set.attach(root, &cas);
        var diag = Diagnostic.init(gpa);
        defer diag.deinit();

        if (!c.ok) {
            try testing.expectError(error.ArchiveEntryExists, set.ensure(io, gpa, &.{"rust"}, &diag));
            const msg = diag.get().?;
            try testing.expect(std.mem.find(u8, msg, "rust-std.tar.xz writes 'rust-std-1-y/rust-std-y/manifest.in'") != null);
            var store = try Io.Dir.openDirAbsolute(io, cas.store_path, .{});
            defer store.close(io);
            try testing.expectError(error.FileNotFound, store.statFile(io, set.resolved[0].dir_rel, .{}));
            continue;
        }
        const mounts = try set.ensure(io, gpa, &.{"rust"}, &diag);
        defer gpa.free(mounts);
        var tc_dir = try Io.Dir.openDirAbsolute(io, mounts[0].root_abs, .{});
        defer tc_dir.close(io);
        for ([_][]const u8{ "bin/rustc", "lib/rustlib/x/lib/librustc.so", "lib/rustlib/y/lib/libstd.rlib" }) |path| _ = try tc_dir.statFile(io, path, .{});
        try testing.expectError(error.FileNotFound, tc_dir.statFile(io, "manifest.in", .{}));
        try testing.expectError(error.FileNotFound, tc_dir.statFile(io, "install.sh", .{}));
        if (Io.File.Permissions.has_executable_bit)
            try testing.expectEqual(@as(std.posix.mode_t, 0o444), (try tc_dir.statFile(io, "lib/rustlib/y/lib/libstd.rlib", .{})).permissions.toMode() & 0o777);

        const marker = try tc_dir.readFileAlloc(io, externals.marker_name, gpa, .limited(128));
        defer gpa.free(marker);
        try testing.expectEqualStrings(&set.resolved[0].digestHex(), marker);
        const tree = try set.treeDigest(io, 0, null);
        var expected = try merkle.buildTree(gpa, &.{
            .{ .path = "bin/rustc", .digest = Digest.fromBytes("rustc"), .is_executable = Io.File.Permissions.has_executable_bit },
            .{ .path = "lib/rustlib/x/lib/librustc.so", .digest = Digest.fromBytes("so") },
            .{ .path = "lib/rustlib/y/lib/libstd.rlib", .digest = Digest.fromBytes("std") },
        });
        defer expected.deinit();
        try testing.expect(tree.eql(expected.root_digest));
    }
}

test "Set.ensure downloads every archive of a platform into one tree and names the archive that does not match its pin" {
    const gpa = testing.allocator;
    const io = testing.io;
    const archive_mod = @import("archive.zig");

    const parts = [_][]const u8{ "rustc", "cargo", "rust-std" };
    var bodies: [parts.len][]u8 = undefined;
    var hexes: [parts.len][64]u8 = undefined;
    for (parts, &bodies, &hexes) |p, *b, *h| {
        const name = try std.fmt.allocPrint(gpa, "{s}-1/bin/{s}", .{ p, p });
        defer gpa.free(name);
        b.* = try archive_mod.buildArchive(gpa, .tar_gz, &.{.{ .name = name, .data = p, .mode = 0o755 }});
        var d: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(b.*, &d, .{});
        h.* = std.fmt.bytesToHex(d, .lower);
    }
    defer for (bodies) |b| gpa.free(b);

    for ([_]bool{ true, false }) |intact| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        defer externals.deleteTreeForce(io, tmp.dir, ".sindri/" ++ store_dir);
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);
        var cas = try local_cas.LocalCas.init(io, gpa, root);
        defer cas.deinit(io);

        const addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        var server = try addr.listen(io, .{ .reuse_address = true });
        defer server.deinit(io);
        const port = server.socket.address.getPort();
        const routes = [_]package_store.TestRegistry.Route{
            .{ .path = "/rustc.tgz", .body = bodies[0] },
            .{ .path = "/cargo.tgz", .body = bodies[1] },
            .{ .path = "/rust-std.tgz", .body = if (intact) bodies[2] else bodies[0] },
        };
        var reg: package_store.TestRegistry = .{ .server = server, .io = io, .requests = parts.len, .routes = &routes };
        const t = try std.Thread.spawn(.{}, package_store.TestRegistry.run, .{&reg});

        const src = try std.fmt.allocPrint(gpa,
            \\toolchain "rust" version="1" strip_components=1 {{
            \\    path "bin"
            \\    platform os="linux" arch="x86_64" {{
            \\        archive url="http://127.0.0.1:{d}/rustc.tgz" sha256="{s}"
            \\        archive url="http://127.0.0.1:{d}/cargo.tgz" sha256="{s}"
            \\        archive url="http://127.0.0.1:{d}/rust-std.tgz" sha256="{s}"
            \\    }}
            \\}}
        , .{ port, &hexes[0], port, &hexes[1], port, &hexes[2] });
        defer gpa.free(src);
        var ws = try workspace_mod.parse(gpa, src);
        defer ws.deinit();
        var set = try Set.initWithLockfiles(gpa, &ws, .{ .os = "linux", .arch = "x86_64" }, .{});
        defer set.deinit();
        set.attach(root, &cas);
        var diag = Diagnostic.init(gpa);
        defer diag.deinit();

        const result = set.ensure(io, gpa, &.{"rust"}, &diag);
        if (reg.served.load(.monotonic) < parts.len) {
            const wake = try Io.net.IpAddress.parseIp4("127.0.0.1", port);
            if (wake.connect(io, .{ .mode = .stream })) |s| s.close(io) else |_| {}
        }
        t.join();

        if (!intact) {
            try testing.expectError(error.HashMismatch, result);
            try testing.expect(std.mem.find(u8, diag.get().?, "/rust-std.tgz") != null);
            try testing.expect(std.mem.find(u8, diag.get().?, &hexes[0]) != null);
            var store = try Io.Dir.openDirAbsolute(io, cas.store_path, .{});
            defer store.close(io);
            try testing.expectError(error.FileNotFound, store.statFile(io, set.resolved[0].dir_rel, .{}));
            continue;
        }
        const mounts = try result;
        defer gpa.free(mounts);
        var tc_dir = try Io.Dir.openDirAbsolute(io, mounts[0].root_abs, .{});
        defer tc_dir.close(io);
        for (parts) |p| {
            const path = try std.fmt.allocPrint(gpa, "bin/{s}", .{p});
            defer gpa.free(path);
            const got = try tc_dir.readFileAlloc(io, path, gpa, .limited(64));
            defer gpa.free(got);
            try testing.expectEqualStrings(p, got);
        }
    }
}

test "resolveArgv0 searches the action PATH, not Sindri's" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.createDirPath(io, "tc/bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "tc/bin/mytool", .data = "#!/bin/sh\n", .flags = .{ .permissions = .executable_file } });
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("PATH", "/nonexistent:tc/bin");
    const found = (try resolveArgv0(io, gpa, &env, root, "mytool")).?;
    defer gpa.free(found);
    try testing.expect(std.mem.endsWith(u8, found, "/tc/bin/mytool"));
    try testing.expect(try resolveArgv0(io, gpa, &env, root, "missing") == null);
    try testing.expect(try resolveArgv0(io, gpa, &env, root, "./mytool") == null);
}

test "Set.digests frees its result when a toolchain is unknown" {
    var ws = try workspace_mod.parse(testing.allocator, two_platforms);
    defer ws.deinit();
    var set = try Set.initWithLockfiles(testing.allocator, &ws, .{ .os = "macos", .arch = "aarch64" }, .{});
    defer set.deinit();
    try testing.expectError(error.UnknownToolchain, set.digests(testing.allocator, &.{ "bun", "node" }));
}

const RuleScriptsFixture = struct {
    tmp: testing.TmpDir,
    ws_root: []u8,
    ws_dir: Io.Dir,
    cas: local_cas.LocalCas,
    ws: workspace_mod.WorkspaceConfig,

    fn init(io: Io, gpa: Allocator) !RuleScriptsFixture {
        var tmp = testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        for ([_][]const u8{ "ws/rules", "rules" }) |root| {
            var buf: [64]u8 = undefined;
            try tmp.dir.createDirPath(io, try std.fmt.bufPrint(&buf, "{s}/scripts/lib", .{root}));
            try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&buf, "{s}/scripts/gen.sh", .{root}), .data = "#!/bin/sh\necho gen\n", .flags = .{ .permissions = .executable_file } });
            try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&buf, "{s}/scripts/lib/util.ts", .{root}), .data = "export {};\n" });
            try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&buf, "{s}/genrule.zig", .{root}), .data = "rule\n" });
        }
        const tmp_root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(tmp_root);
        const ws_root = try Io.Dir.path.join(gpa, &.{ tmp_root, "ws" });
        errdefer gpa.free(ws_root);
        var ws_dir = try Io.Dir.openDirAbsolute(io, ws_root, .{});
        errdefer ws_dir.close(io);
        var cas = try local_cas.LocalCas.init(io, gpa, ws_root);
        errdefer cas.deinit(io);
        return .{ .tmp = tmp, .ws_root = ws_root, .ws_dir = ws_dir, .cas = cas, .ws = try workspace_mod.parse(gpa, "") };
    }

    fn deinit(self: *RuleScriptsFixture, io: Io, gpa: Allocator) void {
        self.ws.deinit();
        self.cas.deinit(io);
        self.ws_dir.close(io);
        gpa.free(self.ws_root);
        self.tmp.cleanup();
    }

    const Mounted = struct { digest: [32]u8, tree: Digest, root_abs: []u8, paths: usize };

    fn mount(self: *RuleScriptsFixture, io: Io, gpa: Allocator, rules_root: ?[]const u8, platform: ?Platform, diag: ?*Diagnostic) !Mounted {
        const scripts_abs = if (rules_root) |r| try Io.Dir.path.resolve(gpa, &.{ self.ws_root, r, "scripts" }) else null;
        defer if (scripts_abs) |d| gpa.free(d);
        var rs = try RuleScripts.init(gpa, self.ws_root, scripts_abs);
        defer rs.deinit(gpa);
        var set = try Set.initWithLockfiles(gpa, &self.ws, platform, .{});
        defer set.deinit();
        set.attach(self.ws_root, &self.cas);
        set.attachRuleScripts(&rs);
        var sources = source_cache.SourceCache.initEmpty(gpa, Io.Timestamp.now(io, .real).nanoseconds);
        defer sources.deinit();
        const names: []const []const u8 = &.{rule_scripts};
        try set.check(names, "//pkg:x", diag);
        try set.resolveRequested(io, &sources, self.ws_dir, names, "//pkg:x", diag);
        const digests = try set.digests(gpa, names);
        defer gpa.free(digests);
        const mounts = try set.ensure(io, gpa, names, diag);
        defer gpa.free(mounts);
        try testing.expectEqualSlices(u8, &digests[0], &mounts[0].digest);
        return .{ .digest = digests[0], .tree = try mounts[0].treeDigest(io, diag), .root_abs = try gpa.dupe(u8, mounts[0].root_abs), .paths = mounts[0].paths.len };
    }

    fn key(self: *RuleScriptsFixture) ![32]u8 {
        const m = try self.mount(testing.io, testing.allocator, "rules", Platform.host, null);
        testing.allocator.free(m.root_abs);
        return m.digest;
    }
};

test "rule_scripts mounts the rules root's scripts dir in place, keyed by its Merkle root, on any platform" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try RuleScriptsFixture.init(io, gpa);
    defer fx.deinit(io, gpa);

    const m = try fx.mount(io, gpa, "rules", .{ .os = "linux", .arch = "x86_64" }, null);
    defer gpa.free(m.root_abs);
    const expect_root = try Io.Dir.path.join(gpa, &.{ fx.ws_root, "rules", "scripts" });
    defer gpa.free(expect_root);
    try testing.expectEqualStrings(expect_root, m.root_abs);
    try testing.expectEqual(@as(usize, 0), m.paths);

    var expected = try merkle.buildTree(gpa, &.{
        .{ .path = "gen.sh", .digest = Digest.fromBytes("#!/bin/sh\necho gen\n"), .is_executable = Io.File.Permissions.has_executable_bit },
        .{ .path = "lib/util.ts", .digest = Digest.fromBytes("export {};\n") },
    });
    defer expected.deinit();
    try testing.expect(m.tree.eql(expected.root_digest));
    try testing.expectEqualSlices(u8, &ruleScriptsDigest(expected.root_digest), &m.digest);
    try testing.expect(fx.cas.contains(io, expected.root_digest));
    try testing.expect(fx.cas.contains(io, Digest.fromBytes("export {};\n")));

    const unknown = try fx.mount(io, gpa, "rules", null, null);
    defer gpa.free(unknown.root_abs);
    try testing.expectEqualSlices(u8, &m.digest, &unknown.digest);
    const outside = try fx.mount(io, gpa, "../rules", Platform.host, null);
    defer gpa.free(outside.root_abs);
    try testing.expectEqualSlices(u8, &m.digest, &outside.digest);
    try testing.expect(!std.mem.startsWith(u8, outside.root_abs, fx.ws_root));
}

test "the rule_scripts key changes with a script's content or executable bit, not with files beside scripts/" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try RuleScriptsFixture.init(io, gpa);
    defer fx.deinit(io, gpa);
    const base = try fx.key();

    try fx.ws_dir.writeFile(io, .{ .sub_path = "rules/genrule.zig", .data = "changed rule\n" });
    try fx.ws_dir.writeFile(io, .{ .sub_path = "rules/README.md", .data = "new\n" });
    try testing.expectEqualSlices(u8, &base, &(try fx.key()));

    try fx.ws_dir.writeFile(io, .{ .sub_path = "rules/scripts/lib/util.ts", .data = "export const x = 1;\n" });
    try testing.expect(!std.mem.eql(u8, &base, &(try fx.key())));
    try fx.ws_dir.writeFile(io, .{ .sub_path = "rules/scripts/lib/util.ts", .data = "export {};\n" });
    try testing.expectEqualSlices(u8, &base, &(try fx.key()));

    if (Io.File.Permissions.has_executable_bit) {
        try fx.ws_dir.setFilePermissions(io, "rules/scripts/gen.sh", Io.File.Permissions.fromMode(0o644), .{});
        try testing.expect(!std.mem.eql(u8, &base, &(try fx.key())));
        try fx.ws_dir.setFilePermissions(io, "rules/scripts/gen.sh", Io.File.Permissions.fromMode(0o755), .{});
    }

    try fx.ws_dir.writeFile(io, .{ .sub_path = "rules/scripts/new.ts", .data = "" });
    try testing.expect(!std.mem.eql(u8, &base, &(try fx.key())));
}

test "rule_scripts without a rules root, without scripts/, or with a symlink in it fails naming the target" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try RuleScriptsFixture.init(io, gpa);
    defer fx.deinit(io, gpa);
    var diag = Diagnostic.init(gpa);
    defer diag.deinit();

    try testing.expectError(error.RuleScriptsMissing, fx.mount(io, gpa, null, Platform.host, &diag));
    try testing.expect(std.mem.find(u8, diag.get().?, "//pkg:x") != null);
    try testing.expect(std.mem.find(u8, diag.get().?, "no rules root") != null);

    try fx.ws_dir.createDirPath(io, "bare");
    try testing.expectError(error.RuleScriptsMissing, fx.mount(io, gpa, "bare", Platform.host, &diag));
    const missing = try Io.Dir.path.join(gpa, &.{ fx.ws_root, "bare", "scripts" });
    defer gpa.free(missing);
    try testing.expect(std.mem.find(u8, diag.get().?, "//pkg:x") != null);
    try testing.expect(std.mem.find(u8, diag.get().?, missing) != null);

    try fx.ws_dir.symLink(io, "gen.sh", "rules/scripts/link.sh", .{});
    try testing.expectError(error.ToolchainHasSymlinks, fx.mount(io, gpa, "rules", Platform.host, &diag));
    try testing.expect(std.mem.find(u8, diag.get().?, "link.sh") != null);
}

test "a target-defined store is keyed when registered, once per label, and a request names what makes it unusable" {
    const gpa = testing.allocator;
    const io = testing.io;
    const src = "plugin \"go\" wasm=\"go.wasm\"\nplugin \"local\" wasm=\"local.wasm\"\nplugin \"built\" wasm=\"//tools:plugin\"\n" ++
        "plugin \"legacy\" wasm=\"go.wasm\" {\n    store \"legacy_modules\" { lockfile \"go.sum\" }\n}\n";
    var ws = try workspace_mod.parse(gpa, src);
    defer ws.deinit();
    const module: [32]u8 = @splat(3);
    const sum: [32]u8 = @splat(1);
    const changed: [32]u8 = @splat(2);
    const linux: Platform = .{ .os = "linux", .arch = "x86_64" };
    const plugins: []const ?PluginModule = &.{ .{ .module = .{ .path = "go.wasm" }, .sha256 = module }, null, null, .{ .module = .{ .path = "go.wasm" }, .sha256 = module } };
    var set = try Set.initWithLockfiles(gpa, &ws, linux, .{ .plugins = plugins });
    defer set.deinit();
    const def: StoreDefinition = .{ .plugin = "go", .lockfiles = &.{"app/go.sum"}, .lockfile_sha256s = &.{sum} };
    try set.registerStore(io, "//app:go-workspace", def, null);
    try set.registerStore(io, "//app:go-workspace", .{ .plugin = "go", .lockfiles = &.{"app/go.sum"}, .lockfile_sha256s = &.{changed} }, null);
    try set.registerStore(io, "//other:store", def, null);
    try set.registerStore(io, "//local:store", .{ .plugin = "local", .lockfiles = &.{"local/go.sum"}, .lockfile_sha256s = &.{sum} }, null);
    try set.registerStore(io, "//built:store", .{ .plugin = "built", .lockfiles = &.{"built/go.sum"}, .lockfile_sha256s = &.{sum} }, null);
    var diag = Diagnostic.init(gpa);
    defer diag.deinit();
    try testing.expectError(error.UnknownStorePlugin, set.registerStore(io, "//x:y", .{ .plugin = "nope", .lockfiles = &.{"go.sum"}, .lockfile_sha256s = &.{sum} }, &diag));
    try testing.expectEqualStrings("//x:y defines a store served by plugin \"nope\", which WORKSPACE.kdl does not declare", diag.get().?);

    const store = set.targetStore(io, "//app:go-workspace").?;
    try testing.expectEqualSlices(u8, &targetStoreDigest(module, &.{"app/go.sum"}, &.{sum}, "linux", "x86_64"), &store.resolved.?.digest);
    try testing.expectEqualSlices(u8, &store.resolved.?.digest, &set.targetStore(io, "//other:store").?.resolved.?.digest);
    try testing.expectEqualStrings("go.wasm", store.resolved.?.source.plugin_store.module.path);

    const requests: []const ir.StoreRequest = &.{ .{ .role = "go_modules", .label = "//app:go-workspace" }, .{ .role = "other_modules", .label = "//other:store" } };
    try set.checkStores(io, requests, &.{"go"}, "//a:b", &diag);
    const digests = try set.mountDigests(io, gpa, &.{}, requests);
    defer gpa.free(digests);
    try testing.expectEqualSlices(u8, &store.resolved.?.digest, &digests[0]);

    const Case = struct { stores: []const ir.StoreRequest, toolchains: []const []const u8 = &.{}, err: anyerror, message: []const u8 };
    const cases = [_]Case{
        .{ .stores = &.{ .{ .role = "mods", .label = "//app:go-workspace" }, .{ .role = "mods", .label = "//other:store" } }, .err = error.InvalidStoreRole, .message = "rule for //a:b requested stores //app:go-workspace and //other:store both as role 'mods'; give each store of an action its own role" },
        .{ .stores = &.{.{ .role = "go", .label = "//app:go-workspace" }}, .toolchains = &.{"go"}, .err = error.InvalidStoreRole, .message = "rule for //a:b requested store //app:go-workspace as role 'go', which is the name of a toolchain or WORKSPACE.kdl store; choose another role" },
        .{ .stores = &.{.{ .role = "legacy_modules", .label = "//app:go-workspace" }}, .err = error.InvalidStoreRole, .message = "rule for //a:b requested store //app:go-workspace as role 'legacy_modules', which is the name of a toolchain or WORKSPACE.kdl store; choose another role" },
        .{ .stores = &.{.{ .role = "rule_scripts", .label = "//app:go-workspace" }}, .err = error.InvalidStoreRole, .message = "rule for //a:b requested store //app:go-workspace as role 'rule_scripts', which is the name of a toolchain or WORKSPACE.kdl store; choose another role" },
        .{ .stores = &.{.{ .role = "mods", .label = "//nowhere:store" }}, .err = error.UnknownStore, .message = "rule for //a:b requested store //nowhere:store as role 'mods', but //nowhere:store defines no store" },
        .{ .stores = &.{.{ .role = "mods", .label = "//local:store" }}, .err = error.ToolchainUnavailableForPlatform, .message = "rule for //a:b requested store //local:store as role 'mods', but its plugin module local.wasm cannot be read" },
        .{ .stores = &.{.{ .role = "mods", .label = "//built:store" }}, .err = error.ToolchainUnavailableForPlatform, .message = "rule for //a:b requested store //built:store as role 'mods', but its plugin \"built\" is built from //tools:plugin, and building that label needs the store itself; pin the plugin by url=/sha256= or a workspace file path" },
    };
    for (cases) |c| {
        try testing.expectError(c.err, set.checkStores(io, c.stores, c.toolchains, "//a:b", &diag));
        try testing.expectEqualStrings(c.message, diag.get().?);
    }

    var remote = try Set.initWithLockfiles(gpa, &ws, null, .{ .plugins = plugins });
    defer remote.deinit();
    try remote.registerStore(io, "//app:go-workspace", def, null);
    try testing.expectError(error.ToolchainUnavailableForPlatform, remote.checkStores(io, requests[0..1], &.{}, "//a:b", &diag));
    try testing.expect(std.mem.find(u8, diag.get().?, "--remote-platform") != null);
}
