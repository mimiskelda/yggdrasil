const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const workspace_mod = @import("../loader/workspace.zig");
const fs_mod = @import("../loader/fs.zig");
const rule_file = @import("../loader/rule_file.zig");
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

pub const RuleSource = enum {
    base,
    overlay,
    override,

    pub fn describe(self: RuleSource) []const u8 {
        return switch (self) {
            .base => "base",
            .overlay => "overlay (added)",
            .override => "overlay (overrides base)",
        };
    }
};

pub const Overlay = struct {
    dir: []const u8,
    dir_abs: []const u8,
    rules: []const []const u8,
    modules: []const []const u8,
    overrides: []const []const u8,
    zig_rules: []const []const u8 = &.{},

    pub fn has(self: Overlay, rule: []const u8) bool {
        return fs_mod.containsStr(self.rules, rule);
    }

    pub fn langOf(self: Overlay, rule: []const u8) rule_file.Lang {
        return if (fs_mod.containsStr(self.zig_rules, rule)) .zig else .roc;
    }

    pub fn uses(self: Overlay, lang: rule_file.Lang) bool {
        return switch (lang) {
            .zig => self.zig_rules.len > 0,
            .roc => self.rules.len > self.zig_rules.len,
        };
    }

    pub fn source(self: Overlay, rule: []const u8) ?RuleSource {
        if (!self.has(rule)) return null;
        return if (fs_mod.containsStr(self.overrides, rule)) .override else .overlay;
    }
};

pub const Root = struct {
    dir: []const u8,
    origin: []const u8,
    overlay: ?Overlay = null,
    base_rules: []const rule_file.Entry = &.{},

    pub fn langOf(self: Root, rule: []const u8) rule_file.Lang {
        if (self.overlay) |o| if (o.has(rule)) return o.langOf(rule);
        return rule_file.langOf(self.base_rules, rule) orelse .roc;
    }

    pub fn uses(self: Root, lang: rule_file.Lang) bool {
        if (self.overlay) |o| if (o.uses(lang)) return true;
        return rule_file.uses(self.base_rules, lang);
    }

    pub fn scriptsDir(self: Root, a: Allocator, ws_root: []const u8) Allocator.Error![]u8 {
        return Io.Dir.path.resolve(a, &.{ ws_root, self.dir, "scripts" });
    }

    pub fn source(self: Root, rule: []const u8) RuleSource {
        const o = self.overlay orelse return .base;
        return o.source(rule) orelse .base;
    }

    pub fn fromOverlay(self: Root, rule: []const u8) bool {
        return self.source(rule) != .base;
    }

    pub fn ruleFileAbs(self: Root, a: Allocator, ws_root: []const u8, rule: []const u8) Allocator.Error![]u8 {
        const file = try rule_file.fileNameOf(a, rule, self.langOf(rule));
        defer a.free(file);
        if (self.overlay) |o| if (o.has(rule)) return Io.Dir.path.join(a, &.{ o.dir_abs, file });
        return Io.Dir.path.resolve(a, &.{ ws_root, self.dir, file });
    }

    pub fn ruleFileShown(self: Root, a: Allocator, rule: []const u8) Allocator.Error![]u8 {
        const ext = self.langOf(rule).extension();
        if (self.overlay) |o| if (o.has(rule)) return std.fmt.allocPrint(a, "{s}/{s}{s}", .{ o.dir, rule, ext });
        return std.fmt.allocPrint(a, "{s}/{s}{s}", .{ self.dir, rule, ext });
    }
};

pub const RuleListing = struct {
    name: []const u8,
    source: RuleSource,
    file: []const u8,
};

pub fn listRules(io: Io, a: Allocator, ws_root: []const u8, root: Root) ![]RuleListing {
    const base_abs = try Io.Dir.path.resolve(a, &.{ ws_root, root.dir });
    var listed = root;
    listed.base_rules = try rule_file.listAbs(io, a, base_abs);
    const base = try rule_file.names(a, listed.base_rules);
    var names: std.ArrayList([]const u8) = .empty;
    try names.appendSlice(a, base);
    if (root.overlay) |o| for (o.rules) |r| if (!fs_mod.containsStr(base, r)) try names.append(a, r);
    std.mem.sort([]const u8, names.items, {}, fs_mod.lessThanStr);
    const out = try a.alloc(RuleListing, names.items.len);
    for (out, names.items) |*l, n| l.* = .{ .name = n, .source = root.source(n), .file = try listed.ruleFileShown(a, n) };
    return out;
}

pub fn ruleNamesIn(io: Io, a: Allocator, dir_abs: []const u8) ![]const []const u8 {
    return rule_file.names(a, try rule_file.listAbs(io, a, dir_abs));
}

pub fn reportBothLanguages(diag: ?*Diagnostic, dir_shown: []const u8, rule: []const u8) void {
    diagnostic.report(diag, "rule '{s}' is defined twice, as {s}/{s}.roc and {s}/{s}.zig; a rule is written in one language: remove one of the files", .{ rule, dir_shown, rule, dir_shown, rule });
}

pub fn listBaseRules(io: Io, a: Allocator, base_abs: []const u8, base_shown: []const u8, diag: ?*Diagnostic) ![]const rule_file.Entry {
    const entries = rule_file.listAbs(io, a, base_abs) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return &.{},
        else => return err,
    };
    if (rule_file.firstInBothLanguages(entries)) |name| {
        reportBothLanguages(diag, base_shown, name);
        return error.RuleInBothLanguages;
    }
    return entries;
}

pub fn missingOverrides(io: Io, a: Allocator, base_abs: []const u8, overrides: []const []const u8) ![]const []const u8 {
    const base = try ruleNamesIn(io, a, base_abs);
    var out: std.ArrayList([]const u8) = .empty;
    for (overrides) |o| if (!fs_mod.containsStr(base, o)) try out.append(a, o);
    return out.items;
}

fn within(path: []const u8, dir: []const u8) bool {
    if (std.mem.eql(u8, path, dir)) return true;
    if (std.mem.eql(u8, dir, "/")) return true;
    return path.len > dir.len and std.mem.startsWith(u8, path, dir) and path[dir.len] == '/';
}

fn isModuleFile(stem: []const u8) bool {
    return stem.len > 0 and std.ascii.isUpper(stem[0]);
}

pub fn loadOverlay(
    io: Io,
    a: Allocator,
    ws_root: []const u8,
    base: Root,
    spec: workspace_mod.RulesOverlay,
    diag: ?*Diagnostic,
) !Overlay {
    const dir_abs = try Io.Dir.path.resolve(a, &.{ ws_root, spec.dir });
    var dir = Io.Dir.openDirAbsolute(io, dir_abs, .{ .iterate = true }) catch |err| {
        diagnostic.report(diag, "rules_overlay \"{s}\" from WORKSPACE.kdl is not a directory ({s})", .{ spec.dir, @errorName(err) });
        return error.InvalidRulesOverlay;
    };
    defer dir.close(io);
    const base_abs = try Io.Dir.path.resolve(a, &.{ ws_root, base.dir });
    {
        const real_ws = try Io.Dir.cwd().realPathFileAlloc(io, ws_root, a);
        const real_overlay = try dir.realPathFileAlloc(io, ".", a);
        const lexical = try Io.Dir.path.resolve(a, &.{ real_ws, spec.dir });
        if (!std.mem.eql(u8, real_overlay, lexical)) {
            diagnostic.report(diag, "rules_overlay \"{s}\" from WORKSPACE.kdl reaches {s} through a symlink; name the directory itself, so --affected sees its changes", .{ spec.dir, real_overlay });
            return error.InvalidRulesOverlay;
        }
        if (within(dir_abs, base_abs) or within(base_abs, dir_abs)) {
            diagnostic.report(diag, "rules_overlay \"{s}\" overlaps the base rules at {s} ({s}); keep the overlay in a directory of its own", .{ spec.dir, base.dir, base.origin });
            return error.InvalidRulesOverlay;
        }
    }
    var rules: std.ArrayList([]const u8) = .empty;
    var zig_rules: std.ArrayList([]const u8) = .empty;
    var modules: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.startsWith(u8, entry.name, ".")) continue;
        if (std.mem.eql(u8, entry.name, "platform")) {
            diagnostic.report(diag, "rules_overlay \"{s}\" contains platform/: an overlay adds or replaces rules and always compiles against the base rules' platform ({s}); remove it", .{ spec.dir, base.origin });
            return error.InvalidRulesOverlay;
        }
        if (std.mem.eql(u8, entry.name, rule_file.zig_library_dir)) {
            diagnostic.report(diag, "rules_overlay \"{s}\" contains {s}: an overlay adds or replaces rules and always compiles against the base rules' Zig rule library ({s}); remove it", .{ spec.dir, rule_file.zig_library_dir, base.origin });
            return error.InvalidRulesOverlay;
        }
        const file = rule_file.split(entry.name) orelse continue;
        if (entry.kind == .sym_link) {
            diagnostic.report(diag, "rules_overlay \"{s}\": {s} is a symlink; overlay rules and modules must be regular files, so --affected sees their changes", .{ spec.dir, entry.name });
            return error.InvalidRulesOverlay;
        }
        if (entry.kind != .file) continue;
        if (isModuleFile(file.name)) {
            try modules.append(a, try a.dupe(u8, entry.name));
            continue;
        }
        if (fs_mod.containsStr(rules.items, file.name)) {
            reportBothLanguages(diag, spec.dir, file.name);
            return error.RuleInBothLanguages;
        }
        const name = try a.dupe(u8, file.name);
        try rules.append(a, name);
        if (file.lang == .zig) try zig_rules.append(a, name);
    }
    std.mem.sort([]const u8, rules.items, {}, fs_mod.lessThanStr);
    std.mem.sort([]const u8, zig_rules.items, {}, fs_mod.lessThanStr);
    std.mem.sort([]const u8, modules.items, {}, fs_mod.lessThanStr);
    const listed: Overlay = .{ .dir = spec.dir, .dir_abs = dir_abs, .rules = rules.items, .modules = &.{}, .overrides = &.{}, .zig_rules = zig_rules.items };

    const base_rules = ruleNamesIn(io, a, base_abs) catch |err| {
        diagnostic.report(diag, "rules directory '{s}' ({s}) is not a directory ({s})", .{ base.dir, base.origin, @errorName(err) });
        return error.MissingRulesDir;
    };
    for (rules.items) |r| {
        if (fs_mod.containsStr(base_rules, r) and !fs_mod.containsStr(spec.overrides, r)) {
            diagnostic.report(diag, "overlay rule '{s}' ({s}/{s}{s}) has the name of a base rule ({s}); add `override \"{s}\"` to the rules_overlay block in WORKSPACE.kdl to replace the base rule, or rename the file", .{ r, spec.dir, r, listed.langOf(r).extension(), base.origin, r });
            return error.InvalidRulesOverlay;
        }
    }
    for (spec.overrides) |o| {
        if (!fs_mod.containsStr(rules.items, o)) {
            diagnostic.report(diag, "rules_overlay in WORKSPACE.kdl overrides rule '{s}', but neither {s}/{s}.roc nor {s}/{s}.zig exists", .{ o, spec.dir, o, spec.dir, o });
            return error.InvalidRulesOverlay;
        }
        if (!fs_mod.containsStr(base_rules, o)) {
            diagnostic.report(diag, "rules_overlay in WORKSPACE.kdl overrides rule '{s}', but the base rules ({s}) have no rule '{s}'; remove the override line to add {s}/{s}{s} as a new rule", .{ o, base.origin, o, spec.dir, o, listed.langOf(o).extension() });
            return error.InvalidRulesOverlay;
        }
    }
    const overrides = try a.alloc([]const u8, spec.overrides.len);
    for (overrides, spec.overrides) |*o, name| o.* = try a.dupe(u8, name);
    return .{
        .dir = try a.dupe(u8, spec.dir),
        .dir_abs = dir_abs,
        .rules = rules.items,
        .modules = modules.items,
        .overrides = overrides,
        .zig_rules = zig_rules.items,
    };
}

pub const overlay_tree_prefix = "overlay-";
const overlay_tree_marker = ".composed";

pub fn overlayContextDigest(io: Io, gpa: Allocator, overlay: Overlay, lang: rule_file.Lang, base_context: [32]u8) ![32]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(switch (lang) {
        .roc => "sindri-rules-overlay-v1\x00",
        .zig => "sindri-rules-overlay-zig-v1\x00",
    });
    hasher.update(&base_context);
    var dir = try Io.Dir.openDirAbsolute(io, overlay.dir_abs, .{});
    defer dir.close(io);
    for (overlay.modules) |m| {
        if (rule_file.Lang.ofPath(m) != lang) continue;
        const contents = try dir.readFileAlloc(io, m, gpa, .unlimited);
        defer gpa.free(contents);
        updateLenPrefixed(&hasher, m);
        updateLenPrefixed(&hasher, contents);
    }
    var out: [32]u8 = undefined;
    hasher.final(&out);
    return out;
}

fn updateLenPrefixed(hasher: *std.crypto.hash.sha2.Sha256, bytes: []const u8) void {
    var len_buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &len_buf, @intCast(bytes.len), .little);
    hasher.update(&len_buf);
    hasher.update(bytes);
}

pub fn composeOverlayTree(io: Io, gpa: Allocator, store_root: []const u8, base_abs: []const u8, overlay: Overlay) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var src = try Io.Dir.openDirAbsolute(io, overlay.dir_abs, .{});
    defer src.close(io);

    var files: std.ArrayList([]const u8) = .empty;
    for (overlay.rules) |r| try files.append(a, try rule_file.fileNameOf(a, r, overlay.langOf(r)));
    try files.appendSlice(a, overlay.modules);
    std.mem.sort([]const u8, files.items, {}, fs_mod.lessThanStr);
    const contents = try a.alloc([]const u8, files.items.len);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update("sindri-rules-overlay-tree-v1\x00");
    updateLenPrefixed(&hasher, base_abs);
    for (files.items, contents) |f, *c| {
        c.* = try src.readFileAlloc(io, f, a, .unlimited);
        updateLenPrefixed(&hasher, f);
        updateLenPrefixed(&hasher, c.*);
    }
    var key: [32]u8 = undefined;
    hasher.final(&key);
    const name = try std.fmt.allocPrint(a, overlay_tree_prefix ++ "{s}", .{&std.fmt.bytesToHex(key, .lower)});
    const parent_abs = try Io.Dir.path.join(a, &.{ store_root, store_subdir });
    const final_abs = try Io.Dir.path.join(gpa, &.{ parent_abs, name });
    errdefer gpa.free(final_abs);

    try Io.Dir.cwd().createDirPath(io, parent_abs);
    var parent = try Io.Dir.openDirAbsolute(io, parent_abs, .{});
    defer parent.close(io);
    const marker_rel = try Io.Dir.path.join(a, &.{ name, overlay_tree_marker });
    if (parent.access(io, marker_rel, .{})) |_| {
        parent.setTimestampsNow(io, name, .{}) catch {};
        return final_abs;
    } else |_| {}

    var tmp_buf: [64]u8 = undefined;
    const tmp_name = try std.fmt.allocPrint(a, ".tmp-{s}", .{local_cas.LocalCas.nextTempName("overlay", &tmp_buf)});
    try parent.createDirPath(io, tmp_name);
    errdefer externals.deleteTreeForce(io, parent, tmp_name);
    var tmp = try parent.openDir(io, tmp_name, .{});
    defer tmp.close(io);
    for (files.items, contents) |f, c| try tmp.writeFile(io, .{ .sub_path = f, .data = c });
    const platform_abs = try Io.Dir.path.join(a, &.{ base_abs, "platform" });
    try tmp.symLink(io, platform_abs, "platform", .{ .is_directory = true });
    const library_abs = try Io.Dir.path.join(a, &.{ base_abs, rule_file.zig_library_dir });
    try tmp.symLink(io, library_abs, rule_file.zig_library_dir, .{ .is_directory = true });
    try tmp.writeFile(io, .{ .sub_path = overlay_tree_marker, .data = "" });
    Io.Dir.rename(parent, tmp_name, parent, name, io) catch {
        externals.deleteTreeForce(io, parent, tmp_name);
        parent.access(io, marker_rel, .{}) catch return error.OverlayTreeUnavailable;
    };
    return final_abs;
}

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
        var resolved: ?Root = if (self.override) |o| blk: {
            if (o.path.len == 0) return error.InvalidRulesDir;
            const dir = try Io.Dir.path.resolvePosix(a, &.{o.path});
            self.announce(o, ws_config);
            break :blk .{ .dir = dir, .origin = o.origin };
        } else if (ws_config.rules_dir) |rd|
            .{ .dir = try a.dupe(u8, rd), .origin = "rules_dir from WORKSPACE.kdl" }
        else if (ws_config.rules_archive) |ar|
            .{ .dir = try self.ensureArchive(io, ar, diag), .origin = "the rules archive pinned in WORKSPACE.kdl" }
        else
            null;
        if (resolved) |*r| {
            const base_abs = try Io.Dir.path.resolve(a, &.{ self.ws_root, r.dir });
            r.base_rules = try listBaseRules(io, a, base_abs, r.dir, diag);
        }
        if (ws_config.rules_overlay) |spec| {
            const r = if (resolved) |*r| r else {
                diagnostic.report(diag, "WORKSPACE.kdl names a `rules_overlay` but no base rules: add `rules_dir \"<path>\"` or a `rules {{ http_archive ... }}` block, or pass {s}=<dir>; overlay rules compile against the base rules' platform", .{override_flag});
                return error.InvalidRulesOverlay;
            };
            r.overlay = try loadOverlay(io, a, self.ws_root, r.*, spec, diag);
        }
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

test "an overlay helper module changes only the context digest of its own language" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "Helper.roc", .data = "module []\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "Helper.zig", .data = "pub const x = 1;\n" });
    const dir_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_abs);
    const overlay: Overlay = .{ .dir = "overlay", .dir_abs = dir_abs, .rules = &.{}, .modules = &.{ "Helper.roc", "Helper.zig" }, .overrides = &.{} };
    const base: [32]u8 = @splat(7);
    const roc_before = try overlayContextDigest(io, gpa, overlay, .roc, base);
    const zig_before = try overlayContextDigest(io, gpa, overlay, .zig, base);
    try std.testing.expect(!std.mem.eql(u8, &roc_before, &zig_before));

    try tmp.dir.writeFile(io, .{ .sub_path = "Helper.zig", .data = "pub const x = 2;\n" });
    const zig_after = try overlayContextDigest(io, gpa, overlay, .zig, base);
    try std.testing.expect(!std.mem.eql(u8, &zig_before, &zig_after));
    try std.testing.expectEqual(roc_before, try overlayContextDigest(io, gpa, overlay, .roc, base));

    try tmp.dir.writeFile(io, .{ .sub_path = "Helper.roc", .data = "module [y]\n" });
    try std.testing.expect(!std.mem.eql(u8, &roc_before, &try overlayContextDigest(io, gpa, overlay, .roc, base)));
    try std.testing.expectEqual(zig_after, try overlayContextDigest(io, gpa, overlay, .zig, base));
}
