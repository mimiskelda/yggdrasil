const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const workspace_mod = @import("../loader/workspace.zig");
const local_cas = @import("../cas/local_cas.zig");
const store_dir = @import("../cas/store_dir.zig");
const externals = @import("externals.zig");
const diagnostic = @import("diagnostic.zig");

const Diagnostic = diagnostic.Diagnostic;

pub const override_env = "SINDRI_RULES_DIR";
pub const override_flag = "--rules-dir";
pub const store_subdir = "rules";

pub const Override = struct {
    path: []const u8,
    origin: []const u8,

    pub fn select(flag: ?[]const u8, env_value: ?[]const u8) ?Override {
        if (flag) |p| return .{ .path = p, .origin = override_flag };
        if (env_value) |p| if (p.len > 0) return .{ .path = p, .origin = override_env };
        return null;
    }
};

pub const Root = struct {
    dir: []const u8,
    origin: []const u8,

    pub fn scriptsDir(self: Root, a: Allocator, ws_root: []const u8) Allocator.Error![]u8 {
        return Io.Dir.path.resolve(a, &.{ ws_root, self.dir, "scripts" });
    }
};

pub fn archiveDirRel(gpa: Allocator, sha256: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(gpa, store_subdir ++ "/{s}", .{sha256});
}

pub fn untrackedByAffected(override: ?Override, ws_config: *const workspace_mod.WorkspaceConfig) bool {
    if (override != null) return true;
    const rd = ws_config.rules_dir orelse return false;
    return Io.Dir.path.isAbsolute(rd) or std.mem.eql(u8, rd, "..") or std.mem.startsWith(u8, rd, "../");
}

pub const Resolver = struct {
    arena: std.heap.ArenaAllocator,
    ws_root: []const u8,
    store_root: ?[]const u8,
    override: ?Override,
    notice: ?*Io.Writer = null,
    state: union(enum) { unresolved, none, some: Root } = .unresolved,

    pub fn init(gpa: Allocator, ws_root: []const u8, store_root: ?[]const u8, override: ?Override) Resolver {
        return .{ .arena = .init(gpa), .ws_root = ws_root, .store_root = store_root, .override = override };
    }

    pub fn deinit(self: *Resolver) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn untracked(self: *const Resolver, ws_config: *const workspace_mod.WorkspaceConfig) bool {
        return untrackedByAffected(self.override, ws_config);
    }

    pub fn root(self: *Resolver, io: Io, ws_config: *const workspace_mod.WorkspaceConfig, diag: ?*Diagnostic) !?Root {
        switch (self.state) {
            .none => return null,
            .some => |r| return r,
            .unresolved => {},
        }
        const a = self.arena.allocator();
        const resolved: ?Root = if (self.override) |o| blk: {
            if (o.path.len == 0) return error.InvalidRulesDir;
            const dir = try std.fs.path.resolvePosix(a, &.{o.path});
            self.announce(o, ws_config);
            break :blk .{ .dir = dir, .origin = o.origin };
        } else if (ws_config.rules_dir) |rd|
            .{ .dir = try a.dupe(u8, rd), .origin = "rules_dir from WORKSPACE.kdl" }
        else if (ws_config.rules_archive) |ar|
            .{ .dir = try self.ensureArchive(io, ar, diag), .origin = "the rules archive pinned in WORKSPACE.kdl" }
        else
            null;
        self.state = if (resolved) |r| .{ .some = r } else .none;
        return resolved;
    }

    fn announce(self: *Resolver, o: Override, ws_config: *const workspace_mod.WorkspaceConfig) void {
        const w = self.notice orelse return;
        if (ws_config.rules_archive) |ar|
            w.print("sindri: rules from {s} {s} replace the rules archive pinned in WORKSPACE.kdl ({s})\n", .{ o.origin, o.path, ar.url }) catch return
        else if (ws_config.rules_dir) |rd|
            w.print("sindri: rules from {s} {s} replace rules_dir \"{s}\" from WORKSPACE.kdl\n", .{ o.origin, o.path, rd }) catch return
        else
            w.print("sindri: rules from {s} {s}\n", .{ o.origin, o.path }) catch return;
        w.flush() catch {};
    }

    fn ensureArchive(self: *Resolver, io: Io, ar: workspace_mod.RulesArchive, diag: ?*Diagnostic) ![]const u8 {
        const a = self.arena.allocator();
        const gpa = self.arena.child_allocator;
        const store = self.store_root orelse try store_dir.workspaceStore(a, self.ws_root);
        const rel = try archiveDirRel(a, ar.sha256);
        const abs = try Io.Dir.path.join(a, &.{ store, rel });
        const marker = try Io.Dir.path.join(a, &.{ abs, externals.marker_name });
        if (externals.installState(io, Io.Dir.cwd(), marker, ar.sha256, true) == .complete) return abs;

        var cas = try local_cas.LocalCas.open(io, gpa, store);
        defer cas.deinit(io);
        externals.installArchive(io, gpa, store, &cas, .{
            .what = "rules archive",
            .name = ar.sha256[0..externals.sha_prefix_len],
            .url = ar.url,
            .sha256 = ar.sha256,
            .dest_rel = rel,
            .read_only = true,
        }, diag) catch |err| {
            if (diag) |d| {
                const msg = d.get() orelse @errorName(err);
                const owned = try gpa.dupe(u8, msg);
                defer gpa.free(owned);
                d.set("{s}; the rules come from the archive pinned in WORKSPACE.kdl ({s}): to build with a local rules checkout instead, pass {s}=<dir> or set {s}", .{ owned, ar.url, override_flag, override_env });
            }
            return err;
        };
        Io.Dir.cwd().setTimestampsNow(io, abs, .{}) catch {};
        return abs;
    }
};

test "Override.select prefers the flag, then a non-empty variable" {
    try std.testing.expectEqualStrings("--rules-dir", Override.select("a", "b").?.origin);
    try std.testing.expectEqualStrings("a", Override.select("a", "b").?.path);
    try std.testing.expectEqualStrings("SINDRI_RULES_DIR", Override.select(null, "b").?.origin);
    try std.testing.expect(Override.select(null, "") == null);
    try std.testing.expect(Override.select(null, null) == null);
}

test "untrackedByAffected: an override or a rules_dir outside the workspace" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { src: []const u8, override: bool, want: bool }{
        .{ .src = "rules_dir \"rules\"", .override = false, .want = false },
        .{ .src = "rules_dir \"rules\"", .override = true, .want = true },
        .{ .src = "rules_dir \"../shared/rules\"", .override = false, .want = true },
        .{ .src = "rules_dir \"/abs/rules\"", .override = false, .want = true },
        .{ .src = "rules_dir \"..rules\"", .override = false, .want = false },
        .{ .src = "rules { http_archive url=\"u\" sha256=\"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\"; }", .override = false, .want = false },
        .{ .src = "", .override = false, .want = false },
    };
    for (cases) |c| {
        var ws = try workspace_mod.parse(gpa, c.src);
        defer ws.deinit();
        const o: ?Override = if (c.override) .{ .path = "x", .origin = override_env } else null;
        try std.testing.expectEqual(c.want, untrackedByAffected(o, &ws));
    }
}

test "a tree at the archive's path without a sealed marker is installed again" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const store = try Io.Dir.path.join(gpa, &.{ root, "store" });
    defer gpa.free(store);
    defer externals.deleteTreeForce(io, tmp.dir, "store/" ++ store_subdir);

    const archive = try @import("archive.zig").buildArchive(gpa, .tar_gz, &.{.{ .name = "genrule.roc", .data = "rule" }});
    defer gpa.free(archive);
    var cas = try local_cas.LocalCas.open(io, gpa, store);
    const hex = (try cas.putBytes(io, archive)).toHex();
    cas.deinit(io);

    var rel_buf: [128]u8 = undefined;
    const tree_rel = try std.fmt.bufPrint(&rel_buf, "store/" ++ store_subdir ++ "/{s}", .{&hex});
    try tmp.dir.createDirPath(io, tree_rel);

    const src = try std.fmt.allocPrint(gpa, "rules {{ http_archive url=\"http://127.0.0.1:1/r.tar.gz\" sha256=\"{s}\"; }}", .{&hex});
    defer gpa.free(src);
    var ws = try workspace_mod.parse(gpa, src);
    defer ws.deinit();
    var r = Resolver.init(gpa, root, store, null);
    defer r.deinit();
    const got = (try r.root(io, &ws, null)).?;
    var dir = try Io.Dir.openDirAbsolute(io, got.dir, .{});
    defer dir.close(io);
    _ = try dir.statFile(io, "genrule.roc", .{});
}
