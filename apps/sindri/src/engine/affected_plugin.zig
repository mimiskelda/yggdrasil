const std = @import("std");
const Allocator = std.mem.Allocator;
const affected = @import("affected.zig");
const glob_match = @import("../loader/glob_match.zig");
const fs_mod = @import("../loader/fs.zig");
const plugin = @import("plugin.zig");

pub const protocol_version = plugin.affected_protocol_version;
pub const entry = plugin.Capability.affected.entryPoint();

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

pub const Reply = union(enum) {
    files: []const []const u8,
    narrowed: Narrowed,
    fallback: []const u8,
};

pub fn claims(patterns: []const []const u8, path: []const u8) bool {
    for (patterns) |p| if (glob_match.match(p, path)) return true;
    return false;
}

pub fn assign(
    a: Allocator,
    claim_lists: []const []const []const u8,
    changed: []const affected.ChangedFile,
    skip: []const []const u8,
) Allocator.Error![]const []const affected.ChangedFile {
    const lists = try a.alloc(std.ArrayList(affected.ChangedFile), claim_lists.len);
    @memset(lists, .empty);
    outer: for (changed) |cf| {
        for (skip) |sp| if (std.mem.eql(u8, sp, cf.path)) continue :outer;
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
            return fs_mod.lessThanStr({}, x.path, y.path);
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

pub fn affectedRequestJson(
    a: Allocator,
    changed: []const affected.ChangedFile,
    files: []const File,
    candidates: []const Candidate,
) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    var jws: std.json.Stringify = .{ .writer = &out.writer };
    writeAffectedRequest(&jws, changed, files, candidates) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeAffectedRequest(jws: *std.json.Stringify, changed: []const affected.ChangedFile, files: []const File, candidates: []const Candidate) !void {
    try jws.beginObject();
    try jws.objectField("protocol");
    try jws.write(protocol_version);
    try jws.objectField("request");
    try jws.write("affected");
    try writeChanged(jws, changed);
    try jws.objectField("files");
    try jws.beginArray();
    for (files) |f| {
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
    try jws.objectField("targets");
    try jws.write(candidates);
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

pub fn parseAffectedReply(a: Allocator, json: []const u8, candidates: []const Candidate) Allocator.Error!Reply {
    const root = switch (try parseCommon(a, json)) {
        .reply => |r| return r,
        .root => |r| r,
    };
    const packages = strings(a, root.get("packages")) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotStrings => return broke(a, "\"packages\" is not an array of strings", .{}),
    };
    const targets = strings(a, root.get("targets")) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotStrings => return broke(a, "\"targets\" is not an array of strings", .{}),
    };
    for (packages) |p| if (!validDir(p)) return broke(a, "package \"{s}\" is not a normalized workspace-relative directory", .{p});
    for (targets) |t| {
        for (candidates) |c| {
            if (std.mem.eql(u8, c.label, t)) break;
        } else return broke(a, "target \"{s}\" is not one of the targets it was sent", .{t});
    }
    return .{ .narrowed = .{ .packages = packages, .targets = targets } };
}

fn validDir(dir: []const u8) bool {
    if (dir.len == 0) return true;
    if (dir[0] == '/' or dir[dir.len - 1] == '/') return false;
    var it = std.mem.splitScalar(u8, dir, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return false;
        if (std.mem.findAny(u8, seg, ":\\") != null) return false;
    }
    return true;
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

test "assign gives each changed file to the first plugin whose claims match it, skipping engine-handled files" {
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
    const lists = try assign(a, &.{ &.{ "go.work", "**/go.mod", "**/go.sum" }, &.{ "**/go.mod", "**/*.lock" } }, &changed, &.{"bun.lock"});
    try testing.expectEqual(@as(usize, 2), lists[0].len);
    try testing.expectEqualStrings("go.sum", lists[0][0].path);
    try testing.expectEqualStrings("mods/a/go.mod", lists[0][1].path);
    try testing.expectEqual(@as(usize, 1), lists[1].len);
    try testing.expectEqualStrings("mods/a/x.lock", lists[1][0].path);
    try testing.expectEqual(@as(usize, 0), (try assign(a, &.{&.{"**/go.sum"}}, changed[0..2], &.{}))[0].len);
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

test "the requests carry the changed files, base and head contents by kind, and the candidate targets" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const changed = [_]affected.ChangedFile{.{ .path = "go.sum", .kind = .modified }};
    try testing.expectEqualStrings(
        "{\"protocol\":1,\"request\":\"files\",\"changed\":[{\"path\":\"go.sum\",\"kind\":\"modified\"}]}",
        try filesRequestJson(a, &changed),
    );
    const files = [_]File{
        .{ .path = "a/old.go", .kind = .deleted, .base = "package a" },
        .{ .path = "go.mod", .kind = .unchanged, .head = "module m" },
        .{ .path = "go.sum", .kind = .modified, .base = "x v1", .head = "x v2" },
    };
    const candidates = [_]Candidate{.{ .label = "//a:test", .package = "a", .rule = "go_test", .srcs = &.{"a_test.go"}, .reads = &.{"go.sum"} }};
    try testing.expectEqualStrings(
        "{\"protocol\":1,\"request\":\"affected\",\"changed\":[{\"path\":\"go.sum\",\"kind\":\"modified\"}]," ++
            "\"files\":[{\"path\":\"a/old.go\",\"kind\":\"deleted\",\"base\":\"package a\"},{\"path\":\"go.mod\",\"kind\":\"unchanged\",\"head\":\"module m\"},{\"path\":\"go.sum\",\"kind\":\"modified\",\"base\":\"x v1\",\"head\":\"x v2\"}]," ++
            "\"targets\":[{\"label\":\"//a:test\",\"package\":\"a\",\"rule\":\"go_test\",\"srcs\":[\"a_test.go\"],\"reads\":[\"go.sum\"]}]}",
        try affectedRequestJson(a, &changed, &files, &candidates),
    );
}

test "parseFilesReply reads globs, and turns global, error and broken replies into a fallback" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ok = try parseFilesReply(a, "{\"protocol\":1,\"files\":[\"**/go.mod\",\"apps/**/*.go\"]}");
    try testing.expectEqualStrings("apps/**/*.go", ok.files[1]);
    try testing.expectEqual(@as(usize, 0), (try parseFilesReply(a, "{\"protocol\":1,\"files\":[]}")).files.len);
    try expectFallback("go.work changed", try parseFilesReply(a, "{\"protocol\":1,\"global\":\"go.work changed\"}"));
    try expectFallback("the plugin failed: cannot parse go.sum", try parseFilesReply(a, "{\"protocol\":1,\"error\":\"cannot parse go.sum\"}"));
    try expectFallback("not valid JSON", try parseFilesReply(a, "{"));
    try expectFallback("protocol is not 1", try parseFilesReply(a, "{\"protocol\":2,\"files\":[]}"));
    try expectFallback("none of", try parseFilesReply(a, "{\"protocol\":1}"));
    try expectFallback("not workspace-relative", try parseFilesReply(a, "{\"protocol\":1,\"files\":[\"/etc/**\"]}"));
    try expectFallback("array of strings", try parseFilesReply(a, "{\"protocol\":1,\"files\":[1]}"));
}

test "parseAffectedReply accepts packages and candidate labels and refuses anything else" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const candidates = [_]Candidate{.{ .label = "//:go-mod", .package = "", .rule = "go_mod", .srcs = &.{"go.mod"}, .reads = &.{"go.mod"} }};
    const ok = try parseAffectedReply(a, "{\"protocol\":1,\"packages\":[\"\",\"apps/a\"],\"targets\":[\"//:go-mod\"]}", &candidates);
    try testing.expectEqualStrings("apps/a", ok.narrowed.packages[1]);
    try testing.expectEqualStrings("//:go-mod", ok.narrowed.targets[0]);
    const none = try parseAffectedReply(a, "{\"protocol\":1}", &candidates);
    try testing.expectEqual(@as(usize, 0), none.narrowed.packages.len + none.narrowed.targets.len);
    try expectFallback("go.work changed", try parseAffectedReply(a, "{\"protocol\":1,\"global\":\"go.work changed\"}", &candidates));
    try expectFallback("\"//other:x\" is not one of the targets", try parseAffectedReply(a, "{\"protocol\":1,\"targets\":[\"//other:x\"]}", &candidates));
    for ([_][]const u8{ "apps/../x", "/apps", "apps/", "apps//a" }) |bad| {
        const json = try std.fmt.allocPrint(a, "{{\"protocol\":1,\"packages\":[\"{s}\"]}}", .{bad});
        try expectFallback("is not a normalized", try parseAffectedReply(a, json, &candidates));
    }
    try expectFallback("\"packages\" is not an array", try parseAffectedReply(a, "{\"protocol\":1,\"packages\":\"apps\"}", &candidates));
}
