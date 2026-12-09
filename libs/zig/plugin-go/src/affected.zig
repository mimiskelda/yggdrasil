const std = @import("std");
const Allocator = std.mem.Allocator;
const go_mod = @import("go_mod.zig");
const go_sum = @import("go_sum.zig");
const go_root = @import("go_root.zig");
const go_source = @import("go_source.zig");
const module_path = @import("module_path.zig");
const semver = @import("semver.zig");
const sync = @import("sync.zig");
const path = @import("path.zig");

pub const protocol_version = 2;

pub const file_globs = [_][]const u8{ "**/*.go", "**/go.mod", "**/go.sum", "**/go.work", "**/go.work.sum" };

pub const max_paths_per_read = 4096;

const go_rules = [_][]const u8{ "go_library", "go_binary", "go_test", "go_vet" };

pub const Changed = struct {
    path: []const u8,
    kind: []const u8 = "",
};

pub const FileEntry = struct {
    path: []const u8,
    kind: []const u8 = "",
    base: ?[]const u8 = null,
    head: ?[]const u8 = null,
};

pub const Candidate = struct {
    label: []const u8,
    package: []const u8 = "",
    rule: []const u8 = "",
    reads: []const []const u8 = &.{},
};

pub const StoreDecl = struct {
    name: []const u8,
    lockfiles: []const []const u8 = &.{},
};

pub const StoreFile = struct {
    path: []const u8,
    contents: []const u8,
};

pub const StoreReply = struct {
    name: []const u8 = "",
    files: []const StoreFile = &.{},
    missing: []const []const u8 = &.{},
};

const Request = struct {
    protocol: i64,
    request: []const u8,
    round: i64 = 0,
    changed: []const Changed = &.{},
    files: []const FileEntry = &.{},
    stores: []const StoreDecl = &.{},
    targets: []const Candidate = &.{},
    state: ?std.json.Value = null,
    store: ?StoreReply = null,
};

pub const Dir = struct {
    package: bool,
    imports: []const []const u8 = &.{},
};

pub const Fact = union(enum) {
    missing,
    present,
    broken: []const u8,
    mod: go_mod.Summary,
    dir: Dir,
};

pub const Facts = std.StringHashMapUnmanaged(Fact);

pub const Knowledge = struct {
    stores: std.StringHashMapUnmanaged(Facts) = .empty,

    pub fn get(k: *const Knowledge, store: []const u8, pattern: []const u8) ?Fact {
        const facts = k.stores.getPtr(store) orelse return null;
        return facts.get(pattern);
    }

    pub fn put(k: *Knowledge, a: Allocator, store: []const u8, pattern: []const u8, fact: Fact) Allocator.Error!void {
        const entry = try k.stores.getOrPut(a, store);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.put(a, pattern, fact);
    }
};

pub const Read = struct {
    store: []const u8,
    paths: []const []const u8,
};

pub const Decision = union(enum) {
    global: []const u8,
    targets: []const []const u8,
    read: Read,
};

pub const Error = error{OutOfMemory};

pub fn respond(a: Allocator, input: []const u8) Allocator.Error![]const u8 {
    const request = std.json.parseFromSliceLeaky(Request, a, input, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return json(a, .{ .protocol = protocol_version, .@"error" = "malformed affected request" }),
    };
    if (request.protocol != protocol_version) return json(a, .{ .protocol = protocol_version, .@"error" = "unsupported affected protocol" });
    if (std.mem.eql(u8, request.request, "files")) return json(a, .{ .protocol = protocol_version, .files = file_globs });
    if (!std.mem.eql(u8, request.request, "affected")) return json(a, .{ .protocol = protocol_version, .@"error" = "unknown affected request" });

    var knowledge: Knowledge = .{};
    const pending = decodeState(a, request.state, &knowledge) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidInput => return json(a, .{ .protocol = protocol_version, .@"error" = "the state Sindri sent back is not the one this plugin wrote" }),
    };
    if (pending) |p| {
        const reply = request.store orelse return json(a, .{ .protocol = protocol_version, .@"error" = "a read round came back without \"store\"" });
        if (!std.mem.eql(u8, reply.name, p.store)) return json(a, .{ .protocol = protocol_version, .@"error" = "a read round came back for another store" });
        try learn(a, &knowledge, p, reply);
    }

    const changed = try a.alloc([]const u8, request.changed.len);
    for (request.changed, changed) |c, *out| out.* = c.path;
    return switch (try decide(a, changed, request.files, request.stores, request.targets, &knowledge)) {
        .global => |reason| json(a, .{ .protocol = protocol_version, .global = reason }),
        .targets => |labels| json(a, .{ .protocol = protocol_version, .targets = labels }),
        .read => |r| readReply(a, r, &knowledge),
    };
}

fn json(a: Allocator, value: anytype) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    var jws: std.json.Stringify = .{ .writer = &out.writer };
    jws.write(value) catch return error.OutOfMemory;
    return out.written();
}

pub fn learn(a: Allocator, k: *Knowledge, pending: Read, reply: StoreReply) Allocator.Error!void {
    var missing: std.StringHashMapUnmanaged(void) = .empty;
    for (reply.missing) |m| try missing.put(a, m, {});
    var by_dir: std.StringHashMapUnmanaged(std.ArrayList(StoreFile)) = .empty;
    var exact: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (reply.files) |f| {
        try exact.put(a, f.path, f.contents);
        const entry = try by_dir.getOrPut(a, path.dirname(f.path));
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(a, f);
    }
    for (pending.paths) |pattern| {
        const fact: Fact = if (missing.contains(pattern)) .missing else switch (patternKind(pattern)) {
            .mod => if (exact.get(pattern)) |contents| try modFact(a, pattern, contents) else .missing,
            .presence => if (exact.contains(pattern)) .present else .missing,
            .dir => blk: {
                const files = by_dir.get(path.dirname(pattern)) orelse break :blk Fact{ .dir = .{ .package = false } };
                break :blk try dirFact(a, files.items);
            },
        };
        try k.put(a, pending.store, pattern, fact);
    }
}

const PatternKind = enum { mod, presence, dir };

fn patternKind(pattern: []const u8) PatternKind {
    if (std.mem.endsWith(u8, pattern, "/*.go")) return .dir;
    if (std.mem.endsWith(u8, pattern, ".mod")) return .mod;
    return .presence;
}

fn modFact(a: Allocator, p: []const u8, contents: []const u8) Allocator.Error!Fact {
    var message: []const u8 = "";
    const summary = go_mod.summarize(a, p, contents, &message) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidInput => return .{ .broken = message },
    };
    return .{ .mod = summary };
}

pub fn dirFact(a: Allocator, files: []const StoreFile) Allocator.Error!Fact {
    var imports: std.ArrayList([]const u8) = .empty;
    var package = false;
    for (files) |f| {
        const base = path.basename(f.path);
        if (!std.mem.endsWith(u8, base, ".go") or std.mem.endsWith(u8, base, "_test.go") or base[0] == '.' or base[0] == '_') continue;
        var message: []const u8 = "";
        const header = go_source.scanHeader(a, f.path, f.contents, &message) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidInput => return .{ .broken = message },
        };
        if (!header.satisfiable) continue;
        package = true;
        try imports.appendSlice(a, header.imports);
    }
    return .{ .dir = .{ .package = package, .imports = try path.sortedUnique(a, imports.items) } };
}

fn readReply(a: Allocator, r: Read, k: *const Knowledge) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    var jws: std.json.Stringify = .{ .writer = &out.writer };
    writeRead(a, &jws, r, k) catch return error.OutOfMemory;
    return out.written();
}

fn writeRead(a: Allocator, jws: *std.json.Stringify, r: Read, k: *const Knowledge) !void {
    try jws.beginObject();
    try jws.objectField("protocol");
    try jws.write(protocol_version);
    try jws.objectField("read");
    try jws.write(r);
    try jws.objectField("state");
    try jws.beginObject();
    try jws.objectField("pending");
    try jws.write(r);
    try jws.objectField("known");
    try jws.beginObject();
    var stores: std.ArrayList([]const u8) = .empty;
    var it = k.stores.keyIterator();
    while (it.next()) |key| try stores.append(a, key.*);
    for (try path.sortedUnique(a, stores.items)) |store| {
        try jws.objectField(store);
        try jws.beginObject();
        const facts = k.stores.getPtr(store).?;
        var keys: std.ArrayList([]const u8) = .empty;
        var fit = facts.keyIterator();
        while (fit.next()) |key| try keys.append(a, key.*);
        for (try path.sortedUnique(a, keys.items)) |key| {
            try jws.objectField(key);
            try writeFact(jws, facts.get(key).?);
        }
        try jws.endObject();
    }
    try jws.endObject();
    try jws.endObject();
    try jws.endObject();
}

fn writeFact(jws: *std.json.Stringify, fact: Fact) !void {
    switch (fact) {
        .missing => try jws.write(null),
        .present => try jws.write(true),
        .broken => |why| try jws.write(.{ .broken = why }),
        .dir => |d| if (d.package) try jws.write(.{ .imports = d.imports }) else try jws.write(false),
        .mod => |m| {
            try jws.beginObject();
            try jws.objectField("go");
            try jws.write(m.go);
            try jws.objectField("require");
            try jws.beginArray();
            for (m.requires) |r| try jws.write(.{ r.path, r.version });
            try jws.endArray();
            try jws.endObject();
        },
    }
}

fn decodeState(a: Allocator, state: ?std.json.Value, k: *Knowledge) error{ OutOfMemory, InvalidInput }!?Read {
    const value = state orelse return null;
    if (value == .null) return null;
    const obj = switch (value) {
        .object => |o| o,
        else => return error.InvalidInput,
    };
    const known = switch (obj.get("known") orelse return error.InvalidInput) {
        .object => |o| o,
        else => return error.InvalidInput,
    };
    var sit = known.iterator();
    while (sit.next()) |s| {
        const facts = switch (s.value_ptr.*) {
            .object => |o| o,
            else => return error.InvalidInput,
        };
        var fit = facts.iterator();
        while (fit.next()) |f| try k.put(a, s.key_ptr.*, f.key_ptr.*, try decodeFact(a, f.key_ptr.*, f.value_ptr.*));
    }
    const pending = switch (obj.get("pending") orelse return error.InvalidInput) {
        .object => |o| o,
        else => return error.InvalidInput,
    };
    const store = switch (pending.get("store") orelse return error.InvalidInput) {
        .string => |s| s,
        else => return error.InvalidInput,
    };
    return .{ .store = store, .paths = try stringArray(a, pending.get("paths")) };
}

fn stringArray(a: Allocator, value: ?std.json.Value) error{ OutOfMemory, InvalidInput }![]const []const u8 {
    const arr = switch (value orelse return error.InvalidInput) {
        .array => |arr| arr,
        else => return error.InvalidInput,
    };
    const out = try a.alloc([]const u8, arr.items.len);
    for (arr.items, out) |item, *o| o.* = switch (item) {
        .string => |s| s,
        else => return error.InvalidInput,
    };
    return out;
}

fn decodeFact(a: Allocator, pattern: []const u8, value: std.json.Value) error{ OutOfMemory, InvalidInput }!Fact {
    switch (value) {
        .null => return .missing,
        .bool => |b| return if (patternKind(pattern) == .dir) (if (b) error.InvalidInput else Fact{ .dir = .{ .package = false } }) else (if (b) Fact.present else error.InvalidInput),
        .object => |o| {
            if (o.get("broken")) |why| return switch (why) {
                .string => |s| .{ .broken = s },
                else => error.InvalidInput,
            };
            if (o.get("imports")) |imports| return .{ .dir = .{ .package = true, .imports = try stringArray(a, imports) } };
            const go: ?[]const u8 = switch (o.get("go") orelse .null) {
                .null => null,
                .string => |s| s,
                else => return error.InvalidInput,
            };
            const reqs = switch (o.get("require") orelse return error.InvalidInput) {
                .array => |arr| arr,
                else => return error.InvalidInput,
            };
            const requires = try a.alloc(go_mod.Requirement, reqs.items.len);
            for (reqs.items, requires) |item, *r| {
                const pair = try stringArray(a, item);
                if (pair.len != 2) return error.InvalidInput;
                r.* = .{ .path = pair[0], .version = pair[1] };
            }
            return .{ .mod = .{ .go = go, .requires = requires } };
        },
        else => return error.InvalidInput,
    }
}

pub const FileMap = go_root.FileMap;

const GoFile = struct { path: []const u8, contents: []const u8 };

const WsIndex = std.StringHashMapUnmanaged(std.ArrayList(GoFile));

const Side = enum { base, head };

const Versions = std.StringHashMapUnmanaged(std.ArrayList([]const u8));

const Main = struct {
    dir: []const u8,
    module: []const u8,
};

const RootSide = struct {
    root: go_root.Root,
    mains: []const Main,
    locals: []const Main,
    fingerprints: std.StringHashMapUnmanaged([]const u8),
    directives: []const []const u8,
    zips: Versions,
    mods: std.StringHashMapUnmanaged([]const u8),
    requires: Versions,
    replaced: std.StringHashMapUnmanaged(std.ArrayList(Replacement)),
    excluded: std.StringHashMapUnmanaged(void),
    pruned: bool,
    lockfiles: []const []const u8,
};

const Replacement = struct {
    old_version: ?[]const u8,
    target: union(enum) { local: []const u8, module: go_mod.Requirement },
};

const Tri = enum { yes, no, unknown };

const Node = struct {
    path: []const u8,
    version: []const u8,
};

const Analysis = struct {
    a: Allocator,
    dir: []const u8,
    all: ?[]const u8 = null,
    base: ?*RootSide = null,
    head: ?*RootSide = null,
    store: ?[]const u8 = null,
    known: *const Knowledge,
    needs: *Needs,
    global: *?[]const u8,
    selected: std.StringHashMapUnmanaged([]const u8) = .empty,
    graph_complete: bool = true,
    reach: std.StringHashMapUnmanaged(void) = .empty,
    reach_complete: bool = true,
    base_unknown: bool = false,
    known_paths: std.StringHashMapUnmanaged(void) = .empty,
    stable_memo: std.StringHashMapUnmanaged(Tri) = .empty,
    module_changed: std.StringHashMapUnmanaged(void) = .empty,
    ws_imports: std.StringHashMapUnmanaged(?[]const []const u8) = .empty,
    ws: *const WsIndex,
};

const Needs = struct {
    by_store: std.StringArrayHashMapUnmanaged(std.StringArrayHashMapUnmanaged(void)) = .empty,

    fn add(n: *Needs, a: Allocator, store: []const u8, pattern: []const u8) Allocator.Error!void {
        const entry = try n.by_store.getOrPut(a, store);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.put(a, pattern, {});
    }
};

const Look = union(enum) {
    unknown,
    no_store,
    fact: Fact,
};

fn look(an: *Analysis, pattern: []const u8) Allocator.Error!Look {
    const store = an.store orelse return .no_store;
    if (an.known.get(store, pattern)) |f| return .{ .fact = f };
    try an.needs.add(an.a, store, pattern);
    return .unknown;
}

pub fn decide(a: Allocator, changed: []const []const u8, files: []const FileEntry, stores: []const StoreDecl, targets: []const Candidate, known: *const Knowledge) Error!Decision {
    var base: FileMap = .empty;
    var head: FileMap = .empty;
    for (files) |f| {
        if (std.mem.eql(u8, f.kind, "unchanged")) {
            if (f.head) |h| {
                try base.put(a, f.path, h);
                try head.put(a, f.path, h);
            }
            continue;
        }
        if (f.base) |b| try base.put(a, f.path, b);
        if (f.head) |h| try head.put(a, f.path, h);
    }

    var dirs: std.ArrayList([]const u8) = .empty;
    for ([_]*const FileMap{ &base, &head }) |fm| try rootDirs(a, fm, &dirs);
    const root_dirs = try path.sortedUnique(a, dirs.items);

    var ws: WsIndex = .empty;
    var hit = head.iterator();
    while (hit.next()) |e| {
        if (!sync.isGoFile(e.key_ptr.*)) continue;
        const entry = try ws.getOrPut(a, path.dirname(e.key_ptr.*));
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(a, .{ .path = e.key_ptr.*, .contents = e.value_ptr.* });
    }

    var needs: Needs = .{};
    var global: ?[]const u8 = null;
    var covering: std.StringHashMapUnmanaged(std.ArrayList(*Analysis)) = .empty;
    for (root_dirs) |dir| {
        const an = try a.create(Analysis);
        an.* = .{ .a = a, .dir = dir, .known = known, .needs = &needs, .global = &global, .ws = &ws };
        var inputs: std.ArrayList([]const u8) = .empty;
        inline for (.{ Side.base, Side.head }) |side| {
            const fm = if (side == .base) &base else &head;
            var message: []const u8 = "";
            if (try loadSide(a, fm, dir, &message)) |rs| {
                if (side == .base) an.base = rs else an.head = rs;
                for (rs.root.inputs) |input| try inputs.append(a, try path.join(a, dir, input));
            } else if (an.all == null) {
                an.all = if (message.len > 0)
                    try std.fmt.allocPrint(a, "the Go workspace at {s} cannot be read at {s}: {s}", .{ go_root.describe(dir), @tagName(side), message })
                else
                    try std.fmt.allocPrint(a, "the Go workspace at {s} does not exist at {s}", .{ go_root.describe(dir), @tagName(side) });
            }
        }
        for (try path.sortedUnique(a, inputs.items)) |input| {
            const entry = try covering.getOrPut(a, input);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            try entry.value_ptr.append(a, an);
        }
    }

    var relevant: std.ArrayList(*Analysis) = .empty;
    var uncovered: std.StringHashMapUnmanaged(void) = .empty;
    for (changed) |c| {
        const list = covering.get(c) orelse {
            try uncovered.put(a, c, {});
            continue;
        };
        for (list.items) |an| {
            for (relevant.items) |r| {
                if (r == an) break;
            } else try relevant.append(a, an);
        }
    }
    for (relevant.items) |an| try analyze(an, &base, &head, stores);
    if (global) |why| return .{ .global = why };

    var named: std.ArrayList([]const u8) = .empty;
    var pending = false;
    for (targets) |t| {
        if (std.mem.eql(u8, t.rule, "go_workspace")) continue;
        switch (try keeps(a, t, &covering, &uncovered)) {
            .yes => try named.append(a, t.label),
            .no => {},
            .unknown => pending = true,
        }
        if (global) |why| return .{ .global = why };
    }
    if (needs.by_store.count() > 0) {
        const store = needs.by_store.keys()[0];
        const set = needs.by_store.values()[0];
        const all = try path.sortedUnique(a, set.keys());
        return .{ .read = .{ .store = store, .paths = all[0..@min(all.len, max_paths_per_read)] } };
    }
    if (pending) return .{ .global = "the Go plugin could not finish its decision" };
    return .{ .targets = try path.sortedUnique(a, named.items) };
}

fn rootDirs(a: Allocator, fm: *const FileMap, out: *std.ArrayList([]const u8)) Allocator.Error!void {
    var used: std.StringHashMapUnmanaged(void) = .empty;
    var it = fm.keyIterator();
    while (it.next()) |key| {
        const p = key.*;
        if (!std.mem.eql(u8, path.basename(p), "go.work") or path.ignoredDir(path.dirname(p))) continue;
        const dir = path.dirname(p);
        try out.append(a, dir);
        var message: []const u8 = "";
        const r = go_root.root(a, fm, dir, &message) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidInput => continue,
        };
        for (r.modules) |m| try used.put(a, m, {});
    }
    it = fm.keyIterator();
    while (it.next()) |key| {
        const p = key.*;
        if (!std.mem.eql(u8, path.basename(p), "go.mod") or path.ignoredDir(path.dirname(p))) continue;
        if (used.contains(path.dirname(p))) continue;
        try out.append(a, path.dirname(p));
    }
}

fn loadSide(a: Allocator, fm: *const FileMap, dir: []const u8, message: *[]const u8) Allocator.Error!?*RootSide {
    if (!fm.contains(try path.join(a, dir, "go.work")) and !fm.contains(try path.join(a, dir, "go.mod"))) return null;
    return loadSideInner(a, fm, dir, message) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidInput => return null,
    };
}

fn loadSideInner(a: Allocator, fm: *const FileMap, dir: []const u8, message: *[]const u8) go_mod.Error!*RootSide {
    const r = try go_root.root(a, fm, dir, message);
    const rs = try a.create(RootSide);
    rs.* = .{
        .root = r,
        .mains = &.{},
        .locals = &.{},
        .fingerprints = .empty,
        .directives = &.{},
        .zips = .empty,
        .mods = .empty,
        .requires = .empty,
        .replaced = .empty,
        .excluded = .empty,
        .pruned = r.work,
        .lockfiles = &.{},
    };
    var mains: std.ArrayList(Main) = .empty;
    var directives: std.ArrayList([]const u8) = .empty;
    var all_requires: std.ArrayList(go_mod.Requirement) = .empty;
    for (r.modules) |mdir| {
        const mod_path = try path.join(a, mdir, "go.mod");
        const mod = try go_mod.parse(a, mod_path, fm.get(mod_path).?, message);
        try mains.append(a, .{ .dir = mdir, .module = mod.module });
        try rs.fingerprints.put(a, mdir, mod.fingerprint);
        if (!r.work) rs.pruned = semver.atLeast(mod.go, 1, 17);
        try all_requires.appendSlice(a, mod.requires);
        for (mod.excludes) |e| {
            try rs.excluded.put(a, e.path, {});
            try directives.append(a, try std.fmt.allocPrint(a, "exclude {s} {s} {s}", .{ mdir, e.path, e.version }));
        }
        for (mod.replaces) |rep| try addReplace(a, rs, &directives, mdir, mdir, rep);
    }
    if (r.work) {
        const work_path = try path.join(a, dir, "go.work");
        const work = try @import("go_work.zig").parse(a, work_path, fm.get(work_path).?, message);
        for (work.replaces) |rep| try addReplace(a, rs, &directives, "", dir, rep);
    }
    rs.mains = mains.items;
    var locals: std.ArrayList(Main) = .empty;
    var rit = rs.replaced.iterator();
    while (rit.next()) |e| {
        const last = e.value_ptr.items[e.value_ptr.items.len - 1];
        if (last.old_version != null) continue;
        switch (last.target) {
            .local => |d| try locals.append(a, .{ .dir = d, .module = e.key_ptr.* }),
            .module => {},
        }
    }
    rs.locals = locals.items;
    rs.directives = try path.sortedUnique(a, directives.items);
    for (r.replace_dirs) |rd| {
        const p = try path.join(a, rd, "go.mod");
        try rs.fingerprints.put(a, try std.mem.concat(a, u8, &.{ "replace:", rd }), fm.get(p) orelse "");
    }
    for (all_requires.items) |req| {
        if (isMain(rs, req.path)) continue;
        try addVersion(a, &rs.requires, req.path, req.version);
    }
    var locks: std.ArrayList([]const u8) = .empty;
    for (r.inputs) |input| {
        const b = path.basename(input);
        if (!std.mem.eql(u8, b, "go.sum") and !std.mem.eql(u8, b, "go.work.sum")) continue;
        const file = try path.join(a, dir, input);
        try locks.append(a, file);
        for (try go_sum.parse(a, file, fm.get(file).?, message)) |pin| {
            if (pin.kind == .zip) {
                try addVersion(a, &rs.zips, pin.module, try std.mem.concat(a, u8, &.{ pin.version, " ", pin.hash }));
            } else {
                const key = try std.mem.concat(a, u8, &.{ pin.module, " ", pin.version });
                if (rs.mods.get(key)) |prev| {
                    if (!std.mem.eql(u8, prev, pin.hash)) return go_mod.fail(a, message, file, pin.line, "{s} {s}/go.mod is pinned to two hashes", .{ pin.module, pin.version });
                }
                try rs.mods.put(a, key, pin.hash);
            }
        }
    }
    rs.lockfiles = locks.items;
    var vit = rs.zips.valueIterator();
    while (vit.next()) |list| list.* = .fromOwnedSlice(@constCast(try path.sortedUnique(a, list.items)));
    vit = rs.requires.valueIterator();
    while (vit.next()) |list| list.* = .fromOwnedSlice(@constCast(try path.sortedUnique(a, list.items)));
    return rs;
}

fn addReplace(a: Allocator, rs: *RootSide, directives: *std.ArrayList([]const u8), decl: []const u8, base_dir: []const u8, rep: go_mod.Replace) Allocator.Error!void {
    try directives.append(a, try std.fmt.allocPrint(a, "replace {s} {s} {s} => {s} {s}", .{ decl, rep.old_path, rep.old_version orelse "", rep.new_path, rep.new_version orelse "" }));
    const target: @FieldType(Replacement, "target") = if (rep.local) blk: {
        const d = (try path.resolve(a, base_dir, rep.new_path)) orelse rep.new_path;
        break :blk .{ .local = d };
    } else .{ .module = .{ .path = rep.new_path, .version = rep.new_version.? } };
    const entry = try rs.replaced.getOrPut(a, rep.old_path);
    if (!entry.found_existing) entry.value_ptr.* = .empty;
    try entry.value_ptr.append(a, .{ .old_version = rep.old_version, .target = target });
}

fn effectiveReplacement(reps: []const Replacement, version: []const u8) ?Replacement {
    var exact: ?Replacement = null;
    var any: ?Replacement = null;
    for (reps) |r| {
        if (r.old_version) |ov| {
            if (std.mem.eql(u8, ov, version)) exact = r;
        } else any = r;
    }
    return exact orelse any;
}

fn addVersion(a: Allocator, map: *Versions, key: []const u8, value: []const u8) Allocator.Error!void {
    const entry = try map.getOrPut(a, key);
    if (!entry.found_existing) entry.value_ptr.* = .empty;
    try entry.value_ptr.append(a, value);
}

fn isMain(rs: *const RootSide, p: []const u8) bool {
    for (rs.mains) |m| if (std.mem.eql(u8, m.module, p)) return true;
    return false;
}

fn listOf(map: *const Versions, key: []const u8) []const []const u8 {
    return if (map.get(key)) |l| l.items else &.{};
}

fn analyze(an: *Analysis, base: *const FileMap, head: *const FileMap, stores: []const StoreDecl) Error!void {
    const a = an.a;
    if (an.all != null) return;
    const b = an.base.?;
    const h = an.head.?;
    if (b.root.work != h.root.work) {
        an.all = try std.fmt.allocPrint(a, "the Go workspace at {s} switched between go.work and go.mod", .{go_root.describe(an.dir)});
        return;
    }
    if (h.root.work) {
        const work_path = try path.join(a, an.dir, "go.work");
        if (!std.mem.eql(u8, base.get(work_path).?, head.get(work_path).?)) {
            an.all = try std.fmt.allocPrint(a, "{s} changed", .{work_path});
            return;
        }
    }
    if (!path.eqlList(b.directives, h.directives)) {
        an.all = try std.fmt.allocPrint(a, "a replace or exclude directive of the Go workspace at {s} changed", .{go_root.describe(an.dir)});
        return;
    }
    var fit = h.fingerprints.iterator();
    while (fit.next()) |e| {
        const other = b.fingerprints.get(e.key_ptr.*);
        if (other == null or !std.mem.eql(u8, other.?, e.value_ptr.*)) try an.module_changed.put(a, e.key_ptr.*, {});
    }
    fit = b.fingerprints.iterator();
    while (fit.next()) |e| {
        if (!h.fingerprints.contains(e.key_ptr.*)) try an.module_changed.put(a, e.key_ptr.*, {});
    }
    var rit = h.fingerprints.keyIterator();
    while (rit.next()) |k| {
        if (std.mem.startsWith(u8, k.*, "replace:") and an.module_changed.contains(k.*)) {
            an.all = try std.fmt.allocPrint(a, "the go.mod of local replacement {s} changed", .{k.*["replace:".len..]});
            return;
        }
    }
    var mit = h.mods.iterator();
    while (mit.next()) |e| {
        const other = b.mods.get(e.key_ptr.*) orelse continue;
        if (!std.mem.eql(u8, other, e.value_ptr.*)) {
            an.all = try std.fmt.allocPrint(a, "the go.mod hash of {s} changed", .{e.key_ptr.*});
            return;
        }
    }

    for (stores) |s| {
        for (h.lockfiles) |l| {
            if (contains(s.lockfiles, l)) {
                an.store = s.name;
                break;
            }
        }
        if (an.store != null) break;
    }

    for ([_]*RootSide{ b, h }) |rs| {
        inline for (.{ "zips", "requires" }) |field| {
            var kit = @field(rs, field).keyIterator();
            while (kit.next()) |k| try an.known_paths.put(a, k.*, {});
        }
        var it = rs.mods.keyIterator();
        while (it.next()) |k| try an.known_paths.put(a, std.mem.cut(u8, k.*, " ").?[0], {});
        var rp = rs.replaced.keyIterator();
        while (rp.next()) |k| try an.known_paths.put(a, k.*, {});
        var ex = rs.excluded.keyIterator();
        while (ex.next()) |k| try an.known_paths.put(a, k.*, {});
    }
    for (b.mains) |bm| {
        const same = for (h.mains) |hm| {
            if (std.mem.eql(u8, bm.dir, hm.dir) and std.mem.eql(u8, bm.module, hm.module)) break true;
        } else false;
        if (!same) {
            an.all = try std.fmt.allocPrint(a, "the module path of {s} in the Go workspace at {s} changed", .{ bm.dir, go_root.describe(an.dir) });
            return;
        }
    }
    for (h.mains) |m| _ = an.known_paths.remove(m.module);

    try buildGraph(an);
    if (an.all != null) return;
    try changedReach(an);
}

fn modPattern(a: Allocator, n: Node) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "cache/download/{s}/@v/{s}.mod", .{ try module_path.escape(a, n.path), try module_path.escape(a, n.version) });
}

const Loaded = union(enum) {
    unknown,
    summary: go_mod.Summary,
    fail: []const u8,
};

fn loadMod(an: *Analysis, rs: *const RootSide, n: Node, from_base: bool) Error!Loaded {
    const a = an.a;
    var node = n;
    if (rs.replaced.get(n.path)) |reps| {
        const effective = effectiveReplacement(reps.items, n.version);
        if (effective) |rep| switch (rep.target) {
            .local => return .{ .fail = try std.fmt.allocPrint(a, "{s} is replaced by a local directory", .{n.path}) },
            .module => |m| node = .{ .path = m.path, .version = m.version },
        };
    }
    if (from_base) {
        const key = try std.mem.concat(a, u8, &.{ node.path, " ", node.version });
        const bh = an.base.?.mods.get(key);
        const hh = an.head.?.mods.get(key);
        if (bh == null or hh == null or !std.mem.eql(u8, bh.?, hh.?)) return .{ .fail = "" };
    }
    return switch (try look(an, try modPattern(a, node))) {
        .unknown => .unknown,
        .no_store => .{ .fail = try std.fmt.allocPrint(a, "no store declared on the plugin lists the lock files of the Go workspace at {s}", .{go_root.describe(an.dir)}) },
        .fact => |f| switch (f) {
            .mod => |m| .{ .summary = m },
            .broken => |why| .{ .fail = why },
            else => .{ .fail = try std.fmt.allocPrint(a, "the go.mod of {s}@{s} is not in store \"{s}\"", .{ node.path, node.version, an.store.? }) },
        },
    };
}

fn nodeKey(a: Allocator, n: Node) Allocator.Error![]const u8 {
    return std.mem.concat(a, u8, &.{ n.path, " ", n.version });
}

fn noteSelected(an: *Analysis, p: []const u8, v: []const u8) Allocator.Error!void {
    const entry = try an.selected.getOrPut(an.a, p);
    if (!entry.found_existing) {
        entry.value_ptr.* = v;
        return;
    }
    entry.value_ptr.* = semver.max(entry.value_ptr.*, v);
}

const Queued = struct { node: Node, unpruned: bool };

fn buildGraph(an: *Analysis) Error!void {
    const a = an.a;
    const h = an.head.?;
    var queue: std.ArrayList(Queued) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var rit = h.requires.iterator();
    while (rit.next()) |e| for (e.value_ptr.items) |v| {
        try noteSelected(an, e.key_ptr.*, v);
        try queue.append(a, .{ .node = .{ .path = e.key_ptr.*, .version = v }, .unpruned = !h.pruned });
    };
    var i: usize = 0;
    while (i < queue.items.len) : (i += 1) {
        const q = queue.items[i];
        const key = try std.mem.concat(a, u8, &.{ try nodeKey(a, q.node), if (q.unpruned) " u" else " p" });
        if (seen.contains(key)) continue;
        try seen.put(a, key, {});
        switch (try loadMod(an, h, q.node, false)) {
            .unknown => an.graph_complete = false,
            .fail => |why| {
                if (an.all == null) an.all = why;
                return;
            },
            .summary => |s| {
                const unpruned = q.unpruned or !semver.atLeast(s.go, 1, 17);
                for (s.requires) |r| {
                    if (isMain(h, r.path)) continue;
                    try noteSelected(an, r.path, r.version);
                    if (unpruned) try queue.append(a, .{ .node = .{ .path = r.path, .version = r.version }, .unpruned = true });
                }
            },
        }
    }
}

fn changedReach(an: *Analysis) Error!void {
    const a = an.a;
    const b = an.base.?;
    const h = an.head.?;
    var sources: std.ArrayList(struct { node: Node, base: bool }) = .empty;
    var keys: std.StringHashMapUnmanaged(void) = .empty;
    inline for (.{ "base", "head" }) |field| {
        var it = @field(an, field).?.requires.keyIterator();
        while (it.next()) |k| try keys.put(a, k.*, {});
    }
    var kit = keys.keyIterator();
    while (kit.next()) |k| {
        const bv = listOf(&b.requires, k.*);
        const hv = listOf(&h.requires, k.*);
        if (path.eqlList(bv, hv)) continue;
        for (hv) |v| if (!contains(bv, v)) try sources.append(a, .{ .node = .{ .path = k.*, .version = v }, .base = false });
        for (bv) |v| if (!contains(hv, v)) try sources.append(a, .{ .node = .{ .path = k.*, .version = v }, .base = true });
    }
    var queue: std.ArrayList(struct { node: Node, base: bool, unpruned: bool }) = .empty;
    for (sources.items) |s| try queue.append(a, .{ .node = s.node, .base = s.base, .unpruned = !h.pruned });
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var i: usize = 0;
    while (i < queue.items.len) : (i += 1) {
        const q = queue.items[i];
        try an.reach.put(a, q.node.path, {});
        const key = try std.mem.concat(a, u8, &.{ try nodeKey(a, q.node), if (q.base) " b" else " h", if (q.unpruned) " u" else " p" });
        if (seen.contains(key)) continue;
        try seen.put(a, key, {});
        const rs = if (q.base) b else h;
        switch (try loadMod(an, rs, q.node, q.base)) {
            .unknown => an.reach_complete = false,
            .fail => {
                if (q.base) {
                    an.base_unknown = true;
                } else if (an.all == null) {
                    an.all = try std.fmt.allocPrint(a, "the go.mod of {s}@{s} cannot be read from the store", .{ q.node.path, q.node.version });
                }
            },
            .summary => |s| {
                const unpruned = q.unpruned or !semver.atLeast(s.go, 1, 17);
                for (s.requires) |r| {
                    if (isMain(rs, r.path)) continue;
                    try an.reach.put(a, r.path, {});
                    if (unpruned) try queue.append(a, .{ .node = .{ .path = r.path, .version = r.version }, .base = q.base, .unpruned = true });
                }
            },
        }
    }
}

fn contains(list: []const []const u8, item: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, item)) return true;
    return false;
}

fn versionOf(entry: []const u8) []const u8 {
    return std.mem.cut(u8, entry, " ").?[0];
}

fn stable(an: *Analysis, x: []const u8) Allocator.Error!Tri {
    if (an.stable_memo.get(x)) |t| return t;
    const t = try stableInner(an, x);
    if (t != .unknown) try an.stable_memo.put(an.a, x, t);
    return t;
}

fn stableInner(an: *Analysis, x: []const u8) Allocator.Error!Tri {
    const b = an.base.?;
    const h = an.head.?;
    if (h.excluded.contains(x) or b.excluded.contains(x)) return .no;
    if (h.replaced.get(x)) |reps| {
        for (reps.items) |r| if (r.old_version != null or r.target != .local) return .no;
        return .yes;
    }
    if (b.replaced.contains(x)) return .no;
    const zb = listOf(&b.zips, x);
    const zh = listOf(&h.zips, x);
    if (!path.eqlList(zb, zh)) return .no;
    if (zh.len > 1) return .no;
    const graph_side: Tri = if (!an.reach_complete) .unknown else if (an.base_unknown or an.reach.contains(x)) .no else .yes;
    if (zh.len == 0) return graph_side;
    const v = versionOf(zh[0]);
    if (!an.graph_complete) return .unknown;
    const sel = an.selected.get(x) orelse return graph_side;
    if (semver.compare(sel, v) != .eq) return .no;
    const rb = listOf(&b.requires, x);
    const rh = listOf(&h.requires, x);
    if (rh.len > 0 and path.eqlList(rb, rh)) {
        var top = rh[0];
        for (rh[1..]) |r| top = semver.max(top, r);
        if (semver.compare(top, v) == .eq) return .yes;
    }
    return graph_side;
}

fn keeps(a: Allocator, t: Candidate, covering: *const std.StringHashMapUnmanaged(std.ArrayList(*Analysis)), uncovered: *const std.StringHashMapUnmanaged(void)) Error!Tri {
    const go_rule = for (go_rules) |r| {
        if (std.mem.eql(u8, t.rule, r)) break true;
    } else false;
    if (!go_rule) return .yes;
    var result: Tri = .no;
    for (t.reads) |r| {
        if (uncovered.contains(r)) return .yes;
        const list = covering.get(r) orelse continue;
        for (list.items) |an| {
            switch (try keepsIn(a, an, t)) {
                .yes => return .yes,
                .unknown => result = .unknown,
                .no => {},
            }
        }
    }
    return result;
}

fn keepsIn(a: Allocator, an: *Analysis, t: Candidate) Error!Tri {
    if (an.all != null) return .yes;
    const h = an.head.?;
    var module_dir: ?[]const u8 = null;
    for (h.mains) |m| {
        if (path.under(m.dir, t.package) == null) continue;
        if (module_dir == null or m.dir.len > module_dir.?.len) module_dir = m.dir;
    }
    const md = module_dir orelse return .yes;
    if (an.module_changed.contains(md)) return .yes;
    const with_tests = std.mem.eql(u8, t.rule, "go_test") or std.mem.eql(u8, t.rule, "go_vet");
    return closure(a, an, t.package, with_tests);
}

fn wsImports(a: Allocator, an: *Analysis, dir: []const u8, with_tests: bool) Error!?[]const []const u8 {
    if (!with_tests) if (an.ws_imports.get(dir)) |cached| return cached;
    var imports: std.ArrayList([]const u8) = .empty;
    var found = false;
    var broken = false;
    const files: []const GoFile = if (an.ws.get(dir)) |l| l.items else &.{};
    for (files) |f| {
        const p = f.path;
        if (!with_tests and std.mem.endsWith(u8, p, "_test.go")) continue;
        var message: []const u8 = "";
        const header = go_source.scanHeader(a, p, f.contents, &message) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidInput => {
                broken = true;
                continue;
            },
        };
        if (!header.satisfiable) continue;
        found = true;
        try imports.appendSlice(a, header.imports);
    }
    const out: ?[]const []const u8 = if (broken or !found) null else try path.sortedUnique(a, imports.items);
    if (!with_tests) try an.ws_imports.put(a, dir, out);
    return out;
}

fn hasWsPackage(ws: *const WsIndex, dir: []const u8) bool {
    const files = ws.get(dir) orelse return false;
    for (files.items) |f| if (!std.mem.endsWith(u8, f.path, "_test.go")) return true;
    return false;
}

fn closure(a: Allocator, an: *Analysis, package: []const u8, with_tests: bool) Error!Tri {
    const start = try wsImports(a, an, package, with_tests) orelse return .yes;
    var queue: std.ArrayList([]const []const u8) = .empty;
    try queue.append(a, start);
    var visited: std.StringHashMapUnmanaged(void) = .empty;
    try visited.put(a, try std.mem.concat(a, u8, &.{ "ws:", package }), {});
    var result: Tri = .no;
    var i: usize = 0;
    while (i < queue.items.len) : (i += 1) {
        for (queue.items[i]) |imp| {
            if (std.mem.eql(u8, imp, "C")) continue;
            switch (try resolve(a, an, imp, &visited, &queue)) {
                .yes => return .yes,
                .unknown => result = .unknown,
                .no => {},
            }
            if (an.global.* != null) return .yes;
        }
    }
    return result;
}

fn under(prefix: []const u8, p: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, prefix, p)) return "";
    if (p.len > prefix.len and std.mem.startsWith(u8, p, prefix) and p[prefix.len] == '/') return p[prefix.len + 1 ..];
    return null;
}

fn resolve(a: Allocator, an: *Analysis, imp: []const u8, visited: *std.StringHashMapUnmanaged(void), queue: *std.ArrayList([]const []const u8)) Error!Tri {
    const h = an.head.?;
    var best: ?Main = null;
    var best_rest: []const u8 = "";
    for ([_][]const Main{ h.mains, h.locals }) |list| for (list) |m| {
        const rest = under(m.module, imp) orelse continue;
        if (best == null or m.module.len > best.?.module.len) {
            best = m;
            best_rest = rest;
        }
    };
    if (best) |m| {
        const dir = try path.join(a, m.dir, best_rest);
        if (hasWsPackage(an.ws, dir)) {
            const key = try std.mem.concat(a, u8, &.{ "ws:", dir });
            if (!visited.contains(key)) {
                try visited.put(a, key, {});
                if (try wsImports(a, an, dir, false)) |imports| try queue.append(a, imports) else return .yes;
            }
        }
    }

    var result: Tri = .no;
    var prefix = imp;
    while (true) {
        if (an.known_paths.contains(prefix)) {
            switch (try stable(an, prefix)) {
                .no => return .yes,
                .unknown => result = .unknown,
                .yes => {},
            }
            const zh = listOf(&h.zips, prefix);
            if (zh.len == 1) switch (try providerImports(a, an, prefix, versionOf(zh[0]), under(prefix, imp).?)) {
                .keep => return .yes,
                .unknown => result = .unknown,
                .none => {},
                .imports => |pair| if (!visited.contains(pair.key)) {
                    try visited.put(a, pair.key, {});
                    try queue.append(a, pair.imports);
                },
            };
        }
        const slash = std.mem.findScalarLast(u8, prefix, '/') orelse break;
        prefix = prefix[0..slash];
    }
    return result;
}

const Provided = union(enum) {
    keep,
    unknown,
    none,
    imports: struct { key: []const u8, imports: []const []const u8 },
};

fn providerImports(a: Allocator, an: *Analysis, mod: []const u8, version: []const u8, rest: []const u8) Error!Provided {
    const em = try module_path.escape(a, mod);
    const ev = try module_path.escape(a, version);
    const present = try std.fmt.allocPrint(a, "cache/download/{s}/@v/{s}.ziphash", .{ em, ev });
    const dir = try std.fmt.allocPrint(a, "{s}@{s}{s}{s}/*.go", .{ em, ev, if (rest.len > 0) "/" else "", rest });
    const p = try look(an, present);
    const d = try look(an, dir);
    switch (p) {
        .no_store => return .keep,
        .unknown => return .unknown,
        .fact => |f| if (f != .present) {
            if (an.global.* == null) an.global.* = try std.fmt.allocPrint(a, "module {s}@{s} is not in store \"{s}\"", .{ mod, version, an.store.? });
            return .keep;
        },
    }
    return switch (d) {
        .no_store => .keep,
        .unknown => .unknown,
        .fact => |f| switch (f) {
            .missing => .none,
            .broken => .keep,
            .dir => |info| if (info.package) .{ .imports = .{ .key = dir, .imports = info.imports } } else .none,
            else => .keep,
        },
    };
}
