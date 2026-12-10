const std = @import("std");
const Allocator = std.mem.Allocator;
const affected = @import("affected.zig");
const glob_match = @import("../loader/glob_match.zig");
const path_mod = @import("../loader/path.zig");
const plugin = @import("plugin.zig");

pub const protocol_version = plugin.affected_protocol_version;
pub const entry = plugin.Capability.affected.entryPoint();
pub const max_read_rounds = 64;
pub const max_read_patterns = 4096;
pub const max_store_files = 100_000;
pub const max_store_bytes = 256 * 1024 * 1024;
pub const max_file_bytes = 16 * 1024 * 1024;
pub const max_state_bytes = 64 * 1024 * 1024;

pub const FileKind = enum { unchanged, added, modified, deleted };

pub const FileRef = struct {
    path: []const u8,
    kind: FileKind,
};

pub const File = struct {
    path: []const u8,
    kind: FileKind,
    base: ?[]const u8 = null,
    head: ?[]const u8 = null,
};

pub const Candidate = struct {
    label: []const u8,
    package: []const u8,
    rule: []const u8,
    srcs: []const []const u8,
    reads: []const []const u8,
};

pub const Narrowed = struct {
    packages: []const []const u8 = &.{},
    targets: []const []const u8 = &.{},
};

pub const Read = struct {
    store: []const u8,
    paths: []const []const u8,
    state: []const u8,
};

pub const Reply = union(enum) {
    files: []const []const u8,
    narrowed: Narrowed,
    read: Read,
    fallback: []const u8,
};

pub const Pattern = struct {
    dir: []const u8,
    name: []const u8,
    wildcard: bool,
};

fn hasWildcard(segment: []const u8) bool {
    return std.mem.findAny(u8, segment, "*?[") != null;
}

pub fn patternProblem(pattern: []const u8) ?[]const u8 {
    if (pattern.len == 0) return "is empty";
    if (pattern[0] == '/') return "is absolute";
    if (std.mem.findAny(u8, pattern, "\\\x00") != null) return "contains '\\' or NUL";
    if (std.mem.find(u8, pattern, "**") != null) return "uses **";
    var it = std.mem.splitScalar(u8, pattern, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return "has an empty, \".\" or \"..\" segment";
        if (it.peek() != null and hasWildcard(seg)) return "has a wildcard outside its last segment";
    }
    return null;
}

pub fn splitPattern(pattern: []const u8) Pattern {
    const slash = std.mem.findScalarLast(u8, pattern, '/');
    const name = if (slash) |i| pattern[i + 1 ..] else pattern;
    return .{ .dir = if (slash) |i| pattern[0..i] else "", .name = name, .wildcard = hasWildcard(name) };
}

pub fn nameMatches(pattern: Pattern, name: []const u8) bool {
    if (!pattern.wildcard) return std.mem.eql(u8, pattern.name, name);
    return glob_match.matchSegment(pattern.name, name);
}

pub fn sortStoreFiles(files: []StoreFile) void {
    std.mem.sort(StoreFile, files, {}, struct {
        fn lessThan(_: void, x: StoreFile, y: StoreFile) bool {
            return std.mem.lessThan(u8, x.path, y.path);
        }
    }.lessThan);
}

pub fn claims(patterns: []const []const u8, path: []const u8) bool {
    for (patterns) |p| if (glob_match.match(p, path)) return true;
    return false;
}

pub fn assign(
    a: Allocator,
    claim_lists: []const []const []const u8,
    changed: []const affected.ChangedFile,
) Allocator.Error![]const []const affected.ChangedFile {
    const lists = try a.alloc(std.ArrayList(affected.ChangedFile), claim_lists.len);
    @memset(lists, .empty);
    outer: for (changed) |cf| {
        for (claim_lists, lists) |patterns, *list| {
            if (!claims(patterns, cf.path)) continue;
            try list.append(a, cf);
            continue :outer;
        }
    }
    const out = try a.alloc([]const affected.ChangedFile, lists.len);
    for (out, lists) |*o, *l| o.* = try l.toOwnedSlice(a);
    return out;
}

fn kindOf(kind: affected.ChangeKind) FileKind {
    return switch (kind) {
        .added => .added,
        .modified => .modified,
        .deleted => .deleted,
    };
}

pub fn fileRefs(
    a: Allocator,
    globs: []const []const u8,
    head_paths: []const []const u8,
    changed: []const affected.ChangedFile,
    claimed: []const affected.ChangedFile,
) Allocator.Error![]const FileRef {
    var kinds: std.StringHashMapUnmanaged(FileKind) = .empty;
    for (changed) |cf| try kinds.put(a, cf.path, kindOf(cf.kind));
    var seen: std.StringArrayHashMapUnmanaged(FileKind) = .empty;
    for (claimed) |cf| try seen.put(a, cf.path, kindOf(cf.kind));
    if (globs.len > 0) {
        for (head_paths) |p| if (claims(globs, p)) try seen.put(a, p, kinds.get(p) orelse .unchanged);
        for (changed) |cf| if (cf.kind == .deleted and claims(globs, cf.path)) try seen.put(a, cf.path, .deleted);
    }
    const out = try a.alloc(FileRef, seen.count());
    for (out, seen.keys(), seen.values()) |*o, p, k| o.* = .{ .path = p, .kind = k };
    std.mem.sort(FileRef, out, {}, struct {
        fn lessThan(_: void, x: FileRef, y: FileRef) bool {
            return path_mod.lessThanStr({}, x.path, y.path);
        }
    }.lessThan);
    return out;
}

fn writeChanged(jws: *std.json.Stringify, changed: []const affected.ChangedFile) !void {
    try jws.objectField("changed");
    try jws.beginArray();
    for (changed) |cf| {
        try jws.beginObject();
        try jws.objectField("path");
        try jws.write(cf.path);
        try jws.objectField("kind");
        try jws.write(@tagName(cf.kind));
        try jws.endObject();
    }
    try jws.endArray();
}

pub fn filesRequestJson(a: Allocator, changed: []const affected.ChangedFile) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    var jws: std.json.Stringify = .{ .writer = &out.writer };
    writeFilesRequest(&jws, changed) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeFilesRequest(jws: *std.json.Stringify, changed: []const affected.ChangedFile) !void {
    try jws.beginObject();
    try jws.objectField("protocol");
    try jws.write(protocol_version);
    try jws.objectField("request");
    try jws.write("files");
    try writeChanged(jws, changed);
    try jws.endObject();
}

pub const StoreDecl = struct {
    label: []const u8,
    lockfiles: []const []const u8,
};

pub const StoreFile = struct {
    path: []const u8,
    contents: []const u8,
};

pub const StoreAnswer = struct {
    label: []const u8,
    files: []const StoreFile,
    missing: []const []const u8,
};

pub const AffectedRequest = struct {
    changed: []const affected.ChangedFile,
    files: []const File,
    stores: []const StoreDecl = &.{},
    candidates: []const Candidate,
    round: u32 = 0,
    state: ?[]const u8 = null,
    store: ?StoreAnswer = null,
};

pub fn affectedRequestJson(a: Allocator, req: AffectedRequest) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    var jws: std.json.Stringify = .{ .writer = &out.writer };
    writeAffectedRequest(&jws, req) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeAffectedRequest(jws: *std.json.Stringify, req: AffectedRequest) !void {
    try jws.beginObject();
    try jws.objectField("protocol");
    try jws.write(protocol_version);
    try jws.objectField("request");
    try jws.write("affected");
    try jws.objectField("round");
    try jws.write(req.round);
    try writeChanged(jws, req.changed);
    try jws.objectField("files");
    try jws.beginArray();
    for (req.files) |f| {
        try jws.beginObject();
        try jws.objectField("path");
        try jws.write(f.path);
        try jws.objectField("kind");
        try jws.write(@tagName(f.kind));
        if (f.base) |b| {
            try jws.objectField("base");
            try jws.write(b);
        }
        if (f.head) |h| {
            try jws.objectField("head");
            try jws.write(h);
        }
        try jws.endObject();
    }
    try jws.endArray();
    try jws.objectField("stores");
    try jws.write(req.stores);
    try jws.objectField("targets");
    try jws.write(req.candidates);
    if (req.store) |store| {
        try jws.objectField("state");
        try jws.print("{s}", .{req.state orelse "null"});
        try jws.objectField("store");
        try jws.write(store);
    }
    try jws.endObject();
}

const Parsed = union(enum) {
    root: std.json.ObjectMap,
    reply: Reply,
};

fn broke(a: Allocator, comptime fmt: []const u8, args: anytype) Allocator.Error!Reply {
    const detail = try std.fmt.allocPrint(a, fmt, args);
    return .{ .fallback = try std.fmt.allocPrint(a, "broke the affected protocol {d}: {s}", .{ protocol_version, detail }) };
}

fn parseCommon(a: Allocator, json: []const u8) Allocator.Error!Parsed {
    const value = std.json.parseFromSliceLeaky(std.json.Value, a, json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .reply = try broke(a, "the reply is not valid JSON", .{}) },
    };
    if (value != .object) return .{ .reply = try broke(a, "the reply is not a JSON object", .{}) };
    const root = value.object;
    const version = root.get("protocol") orelse return .{ .reply = try broke(a, "the reply has no \"protocol\"", .{}) };
    if (version != .integer or version.integer != protocol_version) return .{ .reply = try broke(a, "the reply protocol is not {d}", .{protocol_version}) };
    if (root.get("error")) |msg| {
        if (msg != .string) return .{ .reply = try broke(a, "\"error\" is not a string", .{}) };
        return .{ .reply = .{ .fallback = try std.fmt.allocPrint(a, "the plugin failed: {s}", .{msg.string}) } };
    }
    if (root.get("global")) |why| {
        if (why != .string) return .{ .reply = try broke(a, "\"global\" is not a string", .{}) };
        return .{ .reply = .{ .fallback = why.string } };
    }
    return .{ .root = root };
}

fn strings(a: Allocator, v: ?std.json.Value) error{ OutOfMemory, NotStrings }![]const []const u8 {
    const val = v orelse return &.{};
    if (val != .array) return error.NotStrings;
    const out = try a.alloc([]const u8, val.array.items.len);
    for (val.array.items, out) |item, *o| {
        if (item != .string) return error.NotStrings;
        o.* = item.string;
    }
    return out;
}

pub fn parseFilesReply(a: Allocator, json: []const u8) Allocator.Error!Reply {
    const root = switch (try parseCommon(a, json)) {
        .reply => |r| return r,
        .root => |r| r,
    };
    if (root.get("files") == null) return broke(a, "the files reply has none of \"files\", \"global\" or \"error\"", .{});
    const globs = strings(a, root.get("files")) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotStrings => return broke(a, "\"files\" is not an array of strings", .{}),
    };
    for (globs) |g| if (g.len == 0 or g[0] == '/') return broke(a, "file glob \"{s}\" is not workspace-relative", .{g});
    return .{ .files = globs };
}

pub fn parseAffectedReply(a: Allocator, json: []const u8, candidates: []const Candidate, stores: []const StoreDecl) Allocator.Error!Reply {
    const root = switch (try parseCommon(a, json)) {
        .reply => |r| return r,
        .root => |r| r,
    };
    if (root.get("read")) |read| {
        if (root.contains("packages") or root.contains("targets")) return broke(a, "the reply has both \"read\" and \"packages\" or \"targets\"", .{});
        return parseRead(a, json, read, stores);
    }
    const packages = strings(a, root.get("packages")) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotStrings => return broke(a, "\"packages\" is not an array of strings", .{}),
    };
    const targets = strings(a, root.get("targets")) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotStrings => return broke(a, "\"targets\" is not an array of strings", .{}),
    };
    for (packages) |p| if (!path_mod.isNormalizedDir(p)) return broke(a, "package \"{s}\" is not a normalized workspace-relative directory", .{p});
    for (targets) |t| {
        for (candidates) |c| {
            if (std.mem.eql(u8, c.label, t)) break;
        } else return broke(a, "target \"{s}\" is not one of the targets it was sent", .{t});
    }
    return .{ .narrowed = .{ .packages = packages, .targets = targets } };
}

fn parseRead(a: Allocator, json: []const u8, read: std.json.Value, stores: []const StoreDecl) Allocator.Error!Reply {
    if (read != .object) return broke(a, "\"read\" is not an object", .{});
    const store = read.object.get("store") orelse return broke(a, "\"read\" has no \"store\"", .{});
    if (store != .string) return broke(a, "\"read\".\"store\" is not a string", .{});
    for (stores) |sd| {
        if (std.mem.eql(u8, sd.label, store.string)) break;
    } else return broke(a, "store \"{s}\" is not one of the stores it was sent", .{store.string});
    const paths_v = read.object.get("paths") orelse return broke(a, "\"read\" has no \"paths\"", .{});
    const paths = strings(a, paths_v) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotStrings => return broke(a, "\"read\".\"paths\" is not an array of strings", .{}),
    };
    if (paths.len > max_read_patterns)
        return .{ .fallback = try std.fmt.allocPrint(a, "the plugin asked to read {d} store patterns at once; at most {d} are allowed", .{ paths.len, max_read_patterns }) };
    for (paths) |p| if (patternProblem(p)) |why| return broke(a, "read pattern \"{f}\" {s}", .{ std.zig.fmtString(p), why });
    const state = stateJson(a, json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidState => return broke(a, "the reply is not valid JSON", .{}),
    };
    if (state.len > max_state_bytes)
        return .{ .fallback = try std.fmt.allocPrint(a, "the plugin's state is {d} bytes; at most {d} (64 MiB) are allowed", .{ state.len, max_state_bytes }) };
    return .{ .read = .{ .store = store.string, .paths = paths, .state = state } };
}

fn stateJson(a: Allocator, json: []const u8) error{ OutOfMemory, InvalidState }![]const u8 {
    const exact = std.json.parseFromSliceLeaky(std.json.Value, a, json, .{ .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidState,
    };
    if (exact != .object) return error.InvalidState;
    const state = exact.object.get("state") orelse return "null";
    return std.json.Stringify.valueAlloc(a, state, .{});
}

const testing = std.testing;

fn expectFallback(needle: []const u8, reply: Reply) !void {
    switch (reply) {
        .fallback => |why| if (std.mem.find(u8, why, needle) == null) {
            std.debug.print("fallback \"{s}\" lacks \"{s}\"\n", .{ why, needle });
            return error.TestUnexpectedResult;
        },
        else => return error.TestUnexpectedResult,
    }
}

test "assign gives each changed file to the first plugin whose claims match it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const changed = [_]affected.ChangedFile{
        .{ .path = "apps/a/main.go", .kind = .modified },
        .{ .path = "bun.lock", .kind = .modified },
        .{ .path = "go.sum", .kind = .modified },
        .{ .path = "mods/a/go.mod", .kind = .added },
        .{ .path = "mods/a/x.lock", .kind = .deleted },
    };
    const lists = try assign(a, &.{ &.{ "go.work", "**/go.mod", "**/go.sum" }, &.{ "**/go.mod", "**/*.lock" } }, &changed);
    try testing.expectEqual(@as(usize, 2), lists[0].len);
    try testing.expectEqualStrings("go.sum", lists[0][0].path);
    try testing.expectEqualStrings("mods/a/go.mod", lists[0][1].path);
    try testing.expectEqual(@as(usize, 2), lists[1].len);
    try testing.expectEqualStrings("bun.lock", lists[1][0].path);
    try testing.expectEqualStrings("mods/a/x.lock", lists[1][1].path);
    try testing.expectEqual(@as(usize, 0), (try assign(a, &.{&.{"**/go.sum"}}, changed[0..2]))[0].len);
}

test "fileRefs adds the requested files at both revisions, with their change kind, sorted and once each" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const changed = [_]affected.ChangedFile{
        .{ .path = "go.sum", .kind = .modified },
        .{ .path = "apps/b/new.go", .kind = .added },
        .{ .path = "apps/c/old.go", .kind = .deleted },
        .{ .path = "README.md", .kind = .modified },
    };
    const refs = try fileRefs(a, &.{ "**/*.go", "**/go.mod" }, &.{ "apps/a/main.go", "apps/b/new.go", "apps/c/old.go", "go.mod", "go.sum", "README.md" }, &changed, changed[0..1]);
    const want = [_]FileRef{
        .{ .path = "apps/a/main.go", .kind = .unchanged },
        .{ .path = "apps/b/new.go", .kind = .added },
        .{ .path = "apps/c/old.go", .kind = .deleted },
        .{ .path = "go.mod", .kind = .unchanged },
        .{ .path = "go.sum", .kind = .modified },
    };
    try testing.expectEqual(want.len, refs.len);
    for (want, refs) |w, r| {
        try testing.expectEqualStrings(w.path, r.path);
        try testing.expectEqual(w.kind, r.kind);
    }
    try testing.expectEqual(@as(usize, 1), (try fileRefs(a, &.{}, &.{"go.mod"}, &changed, changed[0..1])).len);
}

test "the requests carry the changed files, base and head contents by kind, the plugin's stores and the candidate targets" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const changed = [_]affected.ChangedFile{.{ .path = "go.sum", .kind = .modified }};
    try testing.expectEqualStrings(
        "{\"protocol\":3,\"request\":\"files\",\"changed\":[{\"path\":\"go.sum\",\"kind\":\"modified\"}]}",
        try filesRequestJson(a, &changed),
    );
    const files = [_]File{
        .{ .path = "a/old.go", .kind = .deleted, .base = "package a" },
        .{ .path = "go.mod", .kind = .unchanged, .head = "module m" },
        .{ .path = "go.sum", .kind = .modified, .base = "x v1", .head = "x v2" },
    };
    const candidates = [_]Candidate{.{ .label = "//a:test", .package = "a", .rule = "go_test", .srcs = &.{"a_test.go"}, .reads = &.{"go.sum"} }};
    const stores = [_]StoreDecl{.{ .label = "//:go-workspace", .lockfiles = &.{ "go.sum", "a/go.sum" } }};
    const body = "\"changed\":[{\"path\":\"go.sum\",\"kind\":\"modified\"}]," ++
        "\"files\":[{\"path\":\"a/old.go\",\"kind\":\"deleted\",\"base\":\"package a\"},{\"path\":\"go.mod\",\"kind\":\"unchanged\",\"head\":\"module m\"},{\"path\":\"go.sum\",\"kind\":\"modified\",\"base\":\"x v1\",\"head\":\"x v2\"}]," ++
        "\"stores\":[{\"label\":\"//:go-workspace\",\"lockfiles\":[\"go.sum\",\"a/go.sum\"]}]," ++
        "\"targets\":[{\"label\":\"//a:test\",\"package\":\"a\",\"rule\":\"go_test\",\"srcs\":[\"a_test.go\"],\"reads\":[\"go.sum\"]}]";
    try testing.expectEqualStrings(
        "{\"protocol\":3,\"request\":\"affected\",\"round\":0," ++ body ++ "}",
        try affectedRequestJson(a, .{ .changed = &changed, .files = &files, .stores = &stores, .candidates = &candidates }),
    );
    const store: StoreAnswer = .{ .label = "//:go-workspace", .files = &.{.{ .path = "m@v1/go.mod", .contents = "module m" }}, .missing = &.{"n@v2/*.go"} };
    try testing.expectEqualStrings(
        "{\"protocol\":3,\"request\":\"affected\",\"round\":3," ++ body ++
            ",\"state\":{\"seen\":[1.50]},\"store\":{\"label\":\"//:go-workspace\",\"files\":[{\"path\":\"m@v1/go.mod\",\"contents\":\"module m\"}],\"missing\":[\"n@v2/*.go\"]}}",
        try affectedRequestJson(a, .{ .changed = &changed, .files = &files, .stores = &stores, .candidates = &candidates, .round = 3, .state = "{\"seen\":[1.50]}", .store = store }),
    );
    try testing.expect(std.mem.endsWith(u8, try affectedRequestJson(a, .{ .changed = &changed, .files = &.{}, .candidates = &.{}, .round = 1, .store = store }), ",\"state\":null,\"store\":{\"label\":\"//:go-workspace\",\"files\":[{\"path\":\"m@v1/go.mod\",\"contents\":\"module m\"}],\"missing\":[\"n@v2/*.go\"]}}"));
}

test "parseFilesReply reads globs, and turns global, error and broken replies into a fallback" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ok = try parseFilesReply(a, "{\"protocol\":3,\"files\":[\"**/go.mod\",\"apps/**/*.go\"]}");
    try testing.expectEqualStrings("apps/**/*.go", ok.files[1]);
    try testing.expectEqual(@as(usize, 0), (try parseFilesReply(a, "{\"protocol\":3,\"files\":[]}")).files.len);
    try expectFallback("go.work changed", try parseFilesReply(a, "{\"protocol\":3,\"global\":\"go.work changed\"}"));
    try expectFallback("the plugin failed: cannot parse go.sum", try parseFilesReply(a, "{\"protocol\":3,\"error\":\"cannot parse go.sum\"}"));
    try expectFallback("not valid JSON", try parseFilesReply(a, "{"));
    try expectFallback("broke the affected protocol 3: the reply protocol is not 3", try parseFilesReply(a, "{\"protocol\":1,\"files\":[]}"));
    try expectFallback("none of", try parseFilesReply(a, "{\"protocol\":3}"));
    try expectFallback("not workspace-relative", try parseFilesReply(a, "{\"protocol\":3,\"files\":[\"/etc/**\"]}"));
    try expectFallback("array of strings", try parseFilesReply(a, "{\"protocol\":3,\"files\":[1]}"));
}

test "parseAffectedReply accepts packages and candidate labels and refuses anything else" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const candidates = [_]Candidate{.{ .label = "//:go-mod", .package = "", .rule = "go_mod", .srcs = &.{"go.mod"}, .reads = &.{"go.mod"} }};
    const ok = try parseAffectedReply(a, "{\"protocol\":3,\"packages\":[\"\",\"apps/a\"],\"targets\":[\"//:go-mod\"]}", &candidates, &.{});
    try testing.expectEqualStrings("apps/a", ok.narrowed.packages[1]);
    try testing.expectEqualStrings("//:go-mod", ok.narrowed.targets[0]);
    const none = try parseAffectedReply(a, "{\"protocol\":3}", &candidates, &.{});
    try testing.expectEqual(@as(usize, 0), none.narrowed.packages.len + none.narrowed.targets.len);
    try expectFallback("go.work changed", try parseAffectedReply(a, "{\"protocol\":3,\"global\":\"go.work changed\"}", &candidates, &.{}));
    try expectFallback("\"//other:x\" is not one of the targets", try parseAffectedReply(a, "{\"protocol\":3,\"targets\":[\"//other:x\"]}", &candidates, &.{}));
    for ([_][]const u8{ "apps/../x", "/apps", "apps/", "apps//a" }) |bad| {
        const json = try std.fmt.allocPrint(a, "{{\"protocol\":3,\"packages\":[\"{s}\"]}}", .{bad});
        try expectFallback("is not a normalized", try parseAffectedReply(a, json, &candidates, &.{}));
    }
    try expectFallback("\"packages\" is not an array", try parseAffectedReply(a, "{\"protocol\":3,\"packages\":\"apps\"}", &candidates, &.{}));
    try expectFallback("the reply protocol is not 3", try parseAffectedReply(a, "{\"protocol\":1,\"packages\":[]}", &candidates, &.{}));
}

test "parseAffectedReply reads a store read with its state verbatim, and refuses an unknown store or a malformed pattern" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const stores = [_]StoreDecl{.{ .label = "//:go-workspace", .lockfiles = &.{"go.sum"} }};
    const read = (try parseAffectedReply(a, "{\"protocol\":3,\"read\":{\"store\":\"//:go-workspace\",\"paths\":[\"m@v1/go.mod\",\"m@v1/sub/*.go\",\"top.txt\",\"m@v1/[ab]?.go\"]},\"state\":{\"n\": 1.50, \"big\": 123456789012345678901234567890, \"s\":[\"x\"]}}", &.{}, &stores)).read;
    try testing.expectEqualStrings("//:go-workspace", read.store);
    try testing.expectEqual(@as(usize, 4), read.paths.len);
    try testing.expectEqualStrings("{\"n\":1.50,\"big\":123456789012345678901234567890,\"s\":[\"x\"]}", read.state);
    try testing.expectEqualStrings("null", (try parseAffectedReply(a, "{\"protocol\":3,\"read\":{\"store\":\"//:go-workspace\",\"paths\":[]}}", &.{}, &stores)).read.state);

    const cases = [_]struct { json: []const u8, why: []const u8 }{
        .{ .json = "{\"protocol\":3,\"read\":{\"store\":\"other\",\"paths\":[\"a\"]}}", .why = "store \"other\" is not one of the stores it was sent" },
        .{ .json = "{\"protocol\":3,\"read\":{\"store\":\"//:go-workspace\",\"paths\":[\"m/**/*.go\"]}}", .why = "read pattern \"m/**/*.go\" uses **" },
        .{ .json = "{\"protocol\":3,\"read\":{\"store\":\"//:go-workspace\",\"paths\":[\"m/../x\"]}}", .why = "read pattern \"m/../x\" has an empty" },
        .{ .json = "{\"protocol\":3,\"read\":{\"store\":\"//:go-workspace\",\"paths\":[\"/etc/passwd\"]}}", .why = "read pattern \"/etc/passwd\" is absolute" },
        .{ .json = "{\"protocol\":3,\"read\":{\"store\":\"//:go-workspace\",\"paths\":[\"*/go.mod\"]}}", .why = "has a wildcard outside its last segment" },
        .{ .json = "{\"protocol\":3,\"read\":{\"store\":\"//:go-workspace\",\"paths\":[\"\"]}}", .why = "read pattern \"\" is empty" },
        .{ .json = "{\"protocol\":3,\"read\":{\"store\":\"//:go-workspace\",\"paths\":[\"a\\\\b\"]}}", .why = "contains '\\' or NUL" },
        .{ .json = "{\"protocol\":3,\"read\":{\"store\":\"//:go-workspace\",\"paths\":\"a\"}}", .why = "\"read\".\"paths\" is not an array of strings" },
        .{ .json = "{\"protocol\":3,\"read\":{\"paths\":[]}}", .why = "\"read\" has no \"store\"" },
        .{ .json = "{\"protocol\":3,\"read\":{\"store\":\"//:go-workspace\",\"paths\":[]},\"packages\":[]}", .why = "both \"read\" and" },
    };
    for (cases) |c| try expectFallback(c.why, try parseAffectedReply(a, c.json, &.{}, &stores));
    try expectFallback("broke the affected protocol 3", try parseAffectedReply(a, cases[0].json, &.{}, &stores));

    var wide: std.Io.Writer.Allocating = .init(a);
    try wide.writer.writeAll("{\"protocol\":3,\"read\":{\"store\":\"//:go-workspace\",\"paths\":[");
    for (0..max_read_patterns + 1) |i| try wide.writer.print("{s}\"p{d}\"", .{ if (i == 0) "" else ",", i });
    try wide.writer.writeAll("]}}");
    try expectFallback("asked to read 4097 store patterns at once; at most 4096 are allowed", try parseAffectedReply(a, wide.written(), &.{}, &stores));
}

test "a store pattern names one file or lists its directory by the last segment's wildcards" {
    const exact = splitPattern("m@v1/go.mod");
    try testing.expectEqualStrings("m@v1", exact.dir);
    try testing.expect(!exact.wildcard);
    try testing.expect(nameMatches(exact, "go.mod"));
    try testing.expect(!nameMatches(exact, "go.sum"));
    const top = splitPattern("*.txt");
    try testing.expectEqualStrings("", top.dir);
    try testing.expect(top.wildcard and nameMatches(top, "a.txt") and !nameMatches(top, "a.go"));
    const one = splitPattern("a/b/?.go");
    try testing.expectEqualStrings("a/b", one.dir);
    try testing.expect(nameMatches(one, "x.go") and !nameMatches(one, "xy.go"));
    try testing.expect(splitPattern("a/[x].go").wildcard);
    try testing.expect(patternProblem("a/b/c.go") == null);
    try testing.expect(patternProblem("a/b/*_test.go") == null);
    try testing.expectEqualStrings("uses **", patternProblem("**").?);
    try testing.expectEqualStrings("has a wildcard outside its last segment", patternProblem("a?/b").?);

    var files = [_]StoreFile{ .{ .path = "b/x", .contents = "" }, .{ .path = "a/y", .contents = "" }, .{ .path = "a/x", .contents = "" } };
    sortStoreFiles(&files);
    for ([_][]const u8{ "a/x", "a/y", "b/x" }, files) |want, got| try testing.expectEqualStrings(want, got.path);
}
