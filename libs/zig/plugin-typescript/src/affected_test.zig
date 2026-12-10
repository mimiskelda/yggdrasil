const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const affected = @import("affected.zig");
const bun_lock = @import("bun_lock.zig");

const Change = affected.Change;
const diffLockfile = affected.diffLockfile;
const diffRootManifest = affected.diffRootManifest;

const lock_base =
    \\{
    \\  "lockfileVersion": 1,
    \\  "workspaces": {
    \\    "": { "name": "root", "devDependencies": { "typescript": "^5", }, },
    \\    "apps/a": { "name": "a", "dependencies": { "@x/lib": "workspace:*", "left-pad": "^1", }, },
    \\    "apps/b": { "name": "b", "dependencies": { "chalk": "^5", }, },
    \\    "libs/lib": { "name": "@x/lib", "dependencies": { "ms": "^2", }, },
    \\  },
    \\  "packages": {
    \\    "@x/lib": ["@x/lib@workspace:libs/lib"],
    \\    "ansi": ["ansi@6.0.0", "", {}, "sha512-ansi6"],
    \\    "chalk": ["chalk@5.0.0", "", { "dependencies": { "ansi": "^6" } }, "sha512-chalk5"],
    \\    "chalk/ansi": ["ansi@5.0.0", "", {}, "sha512-ansi5"],
    \\    "left-pad": ["left-pad@1.3.0", "", {}, "sha512-leftpad"],
    \\    "ms": ["ms@2.1.3", "", {}, "sha512-ms2"],
    \\    "typescript": ["typescript@5.9.3", "", {}, "sha512-ts5"],
    \\  },
    \\}
;

fn lockVariant(a: Allocator, edits: []const [2][]const u8) ![]const u8 {
    var out: []const u8 = lock_base;
    for (edits) |e| {
        if (std.mem.find(u8, out, e[0]) == null) return error.TestEditNotFound;
        out = try std.mem.replaceOwned(u8, a, out, e[0], e[1]);
    }
    return out;
}

fn expectPackages(expected: []const []const u8, change: Change) !void {
    switch (change) {
        .global => |why| {
            std.debug.print("unexpected global change: {s}\n", .{why});
            return error.TestExpectedPackages;
        },
        .packages => |pkgs| try testing.expectEqualDeep(expected, pkgs),
    }
}

fn expectGlobal(needle: []const u8, change: Change) !void {
    switch (change) {
        .packages => return error.TestExpectedGlobal,
        .global => |why| if (std.mem.find(u8, why, needle) == null) {
            std.debug.print("reason \"{s}\" lacks \"{s}\"\n", .{ why, needle });
            return error.TestUnexpectedReason;
        },
    }
}

test "diffLockfile: a dependency added to one package changes that package only" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const added = try lockVariant(a, &.{
        .{ "\"chalk\": \"^5\", }", "\"chalk\": \"^5\", \"zod\": \"^4\", }" },
        .{ "    \"typescript\": [", "    \"zod\": [\"zod@4.0.0\", \"\", {}, \"sha512-zod4\"],\n    \"typescript\": [" },
    });
    try expectPackages(&.{"apps/b"}, try diffLockfile(a, lock_base, added));
    try expectPackages(&.{}, try diffLockfile(a, lock_base, "\n\n" ++ lock_base ++ "\n"));
}

test "diffLockfile: a transitive re-pin changes exactly the packages whose closure reaches it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ansi = try lockVariant(a, &.{.{ "\"ansi@5.0.0\", \"\", {}, \"sha512-ansi5\"", "\"ansi@5.0.1\", \"\", {}, \"sha512-ansi51\"" }});
    try expectPackages(&.{"apps/b"}, try diffLockfile(a, lock_base, ansi));
    const ms = try lockVariant(a, &.{.{ "\"sha512-ms2\"", "\"sha512-ms2-other\"" }});
    try expectPackages(&.{ "apps/a", "libs/lib" }, try diffLockfile(a, lock_base, ms));
    const ts = try lockVariant(a, &.{.{ "typescript@5.9.3", "typescript@5.9.4" }});
    try expectPackages(&.{""}, try diffLockfile(a, lock_base, ts));
    const dep = try lockVariant(a, &.{.{ "\"ms@2.1.3\", \"\", {}", "\"ms@2.1.3\", \"\", { \"dependencies\": { \"ansi\": \"^6\" } }" }});
    try expectPackages(&.{ "apps/a", "libs/lib" }, try diffLockfile(a, lock_base, dep));
}

test "diffLockfile: a changed workspace changes the workspaces that depend on it, by name or by link" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lib_dep: [2][]const u8 = .{ "\"ms\": \"^2\", }, }", "\"ms\": \"^2\", \"left-pad\": \"^1\", }, }" };
    try expectPackages(&.{ "apps/a", "libs/lib" }, try diffLockfile(a, lock_base, try lockVariant(a, &.{lib_dep})));

    const no_link: [2][]const u8 = .{ "    \"@x/lib\": [\"@x/lib@workspace:libs/lib\"],\n", "" };
    try expectPackages(&.{ "apps/a", "libs/lib" }, try diffLockfile(a, try lockVariant(a, &.{no_link}), try lockVariant(a, &.{ no_link, lib_dep })));

    const renamed: [2][]const u8 = .{ "\"name\": \"@x/lib\"", "\"name\": \"@x/renamed\"" };
    try expectPackages(&.{ "apps/a", "libs/lib" }, try diffLockfile(a, try lockVariant(a, &.{renamed}), try lockVariant(a, &.{ renamed, lib_dep })));
}

test "diffLockfile: a dependency cycle between workspaces changes both or neither" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cycle: [2][]const u8 = .{ "\"ms\": \"^2\", }, }", "\"ms\": \"^2\", \"a\": \"workspace:*\", }, }" };
    const base = try lockVariant(a, &.{cycle});
    const ms = try lockVariant(a, &.{ cycle, .{ "\"sha512-ms2\"", "\"sha512-ms2-other\"" } });
    try expectPackages(&.{ "apps/a", "libs/lib" }, try diffLockfile(a, base, ms));
    const left_pad = try lockVariant(a, &.{ cycle, .{ "\"sha512-leftpad\"", "\"sha512-leftpad-other\"" } });
    try expectPackages(&.{ "apps/a", "libs/lib" }, try diffLockfile(a, base, left_pad));
    const ansi = try lockVariant(a, &.{ cycle, .{ "\"sha512-ansi5\"", "\"sha512-ansi5-other\"" } });
    try expectPackages(&.{"apps/b"}, try diffLockfile(a, base, ansi));
}

test "diffLockfile: changes it cannot attribute and lockfiles it cannot read are global" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const overrides = try lockVariant(a, &.{.{ "  \"packages\": {", "  \"overrides\": { \"ms\": \"2.0.0\" },\n  \"packages\": {" }});
    try expectGlobal("\"overrides\" changed", try diffLockfile(a, lock_base, overrides));
    const config = try lockVariant(a, &.{.{ "\"lockfileVersion\": 1,", "\"lockfileVersion\": 1, \"configVersion\": 1," }});
    try expectGlobal("\"configVersion\" changed", try diffLockfile(a, lock_base, config));
    try expectGlobal("unsupported lockfileVersion 9", try diffLockfile(a, lock_base, try lockVariant(a, &.{.{ "\"lockfileVersion\": 1", "\"lockfileVersion\": 9" }})));
    try expectGlobal("not valid JSON", try diffLockfile(a, lock_base, "{ \"lockfileVersion\": 1, "));
    try expectGlobal("missing \"workspaces\"", try diffLockfile(a, lock_base, "{ \"lockfileVersion\": 1, \"packages\": { \"ms\": [\"ms@2.1.3\", \"\", {}, \"sha512-x\"] } }"));
    try expectGlobal("base version", try diffLockfile(a, "<<<<<<< conflict", lock_base));
    try expectGlobal("new", try diffLockfile(a, null, lock_base));
    try expectGlobal("deleted", try diffLockfile(a, lock_base, null));
}

test "diffRootManifest attributes structural changes to the root package" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old = "{ \"name\": \"root\", \"workspaces\": [\"apps/*\"] }";
    try expectPackages(&.{}, try diffRootManifest(a, old, "{\n  \"workspaces\": [\"apps/*\"],\n  \"name\": \"root\"\n}\n"));
    try expectPackages(&.{""}, try diffRootManifest(a, old, "{ \"name\": \"root\", \"workspaces\": [\"apps/*\", \"libs/*\"] }"));
    try expectGlobal("not valid JSON", try diffRootManifest(a, old, "{ \"name\": "));
    try expectGlobal("deleted", try diffRootManifest(a, old, null));
}

test "installedName takes the last, possibly scoped, component of a packages key" {
    try testing.expectEqualStrings("ms", bun_lock.installedName("ms"));
    try testing.expectEqualStrings("@s/a", bun_lock.installedName("@s/a"));
    try testing.expectEqualStrings("ansi", bun_lock.installedName("chalk/ansi"));
    try testing.expectEqualStrings("@t/a", bun_lock.installedName("@s/p/@t/a"));
    try testing.expectEqualStrings("a", bun_lock.installedName("@s/p/a"));
}

fn decide(a: Allocator, changed: []const []const u8, files: []const affected.FileEntry, targets: []const affected.Candidate) !affected.Affected {
    return switch (try affected.decide(a, changed, files, targets)) {
        .global => |why| {
            std.debug.print("unexpected global change: {s}\n", .{why});
            return error.TestExpectedAffected;
        },
        .affected => |r| r,
    };
}

fn expectDecisionGlobal(needle: []const u8, decision: affected.Decision) !void {
    switch (decision) {
        .affected => return error.TestExpectedGlobal,
        .global => |why| if (std.mem.find(u8, why, needle) == null) {
            std.debug.print("reason \"{s}\" lacks \"{s}\"\n", .{ why, needle });
            return error.TestUnexpectedReason;
        },
    }
}

const ansi_repin: [2][]const u8 = .{ "\"ansi@5.0.0\", \"\", {}, \"sha512-ansi5\"", "\"ansi@5.0.1\", \"\", {}, \"sha512-ansi51\"" };

const readers = [_]affected.Candidate{
    .{ .label = "//web:bun-workspace", .package = "web", .reads = &.{ "web/bun.lock", "web/package.json" } },
    .{ .label = "//web/apps/a:a", .package = "web/apps/a", .reads = &.{"web/apps/a/package.json"} },
    .{ .label = "//web/apps/b:test", .package = "web/apps/b", .reads = &.{ "web/bun.lock", "web/package.json" } },
    .{ .label = "//web/docs:docs", .package = "web/docs", .reads = &.{ "web/bunfig.toml", "web/apps/a/package.json" } },
};

test "files asks for the bun.lock beside each changed package.json" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "apps/a/bun.lock", "bun.lock" }), try affected.fileGlobs(a, &.{ "apps/a/package.json", "bun.lock", "package.json", "web/bunfig.toml" }));
    try testing.expectEqualDeep(@as([]const []const u8, &.{}), try affected.fileGlobs(a, &.{"bun.lock"}));
}

test "a lockfile change names the changed workspace packages under the lockfile's directory" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ansi = try lockVariant(a, &.{ansi_repin});
    const got = try decide(a, &.{"web/bun.lock"}, &.{.{ .path = "web/bun.lock", .kind = "modified", .base = lock_base, .head = ansi }}, &readers);
    try testing.expectEqualDeep(@as([]const []const u8, &.{"web/apps/b"}), got.packages);
    try testing.expectEqualDeep(@as([]const []const u8, &.{}), got.targets);

    const ts = try lockVariant(a, &.{.{ "typescript@5.9.3", "typescript@5.9.4" }});
    const root = try decide(a, &.{"bun.lock"}, &.{.{ .path = "bun.lock", .kind = "modified", .base = lock_base, .head = ts }}, &.{});
    try testing.expectEqualDeep(@as([]const []const u8, &.{""}), root.packages);
    const nested = try decide(a, &.{"web/bun.lock"}, &.{.{ .path = "web/bun.lock", .kind = "modified", .base = lock_base, .head = ts }}, &.{});
    try testing.expectEqualDeep(@as([]const []const u8, &.{"web"}), nested.packages);
}

test "a package.json beside a bun.lock is the root manifest, attributed to its directory" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lock: affected.FileEntry = .{ .path = "web/bun.lock", .kind = "unchanged", .head = lock_base };
    const old = "{ \"name\": \"root\", \"workspaces\": [\"apps/*\"] }";
    const reordered = try decide(a, &.{"web/package.json"}, &.{ lock, .{ .path = "web/package.json", .kind = "modified", .base = old, .head = "{\"workspaces\": [\"apps/*\"], \"name\": \"root\"}\n" } }, &readers);
    try testing.expectEqualDeep(@as([]const []const u8, &.{}), reordered.packages);
    try testing.expectEqualDeep(@as([]const []const u8, &.{}), reordered.targets);
    const scripts = try decide(a, &.{"web/package.json"}, &.{ lock, .{ .path = "web/package.json", .kind = "modified", .base = old, .head = "{ \"name\": \"root\", \"workspaces\": [\"apps/*\"], \"scripts\": {} }" } }, &readers);
    try testing.expectEqualDeep(@as([]const []const u8, &.{"web"}), scripts.packages);
    try testing.expectEqualDeep(@as([]const []const u8, &.{}), scripts.targets);
    try expectDecisionGlobal("web/package.json: the root manifest was deleted", try affected.decide(a, &.{"web/package.json"}, &.{ lock, .{ .path = "web/package.json", .kind = "deleted", .base = old } }, &readers));
}

test "a member package.json, or another claimed file, affects every target that reads it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const member: affected.FileEntry = .{ .path = "web/apps/a/package.json", .kind = "modified", .base = "{}", .head = "{\"name\": \"a\"}" };
    const got = try decide(a, &.{"web/apps/a/package.json"}, &.{member}, &readers);
    try testing.expectEqualDeep(@as([]const []const u8, &.{}), got.packages);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "//web/apps/a:a", "//web/docs:docs" }), got.targets);

    const bunfig = try decide(a, &.{"web/bunfig.toml"}, &.{.{ .path = "web/bunfig.toml", .kind = "added", .head = "" }}, &readers);
    try testing.expectEqualDeep(@as([]const []const u8, &.{"//web/docs:docs"}), bunfig.targets);
}

test "answers over several changed files are combined" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ansi = try lockVariant(a, &.{ansi_repin});
    const got = try decide(a, &.{ "web/apps/a/package.json", "web/bun.lock" }, &.{
        .{ .path = "web/apps/a/package.json", .kind = "modified", .base = "{}", .head = "{\"name\": \"a\"}" },
        .{ .path = "web/bun.lock", .kind = "modified", .base = lock_base, .head = ansi },
    }, &readers);
    try testing.expectEqualDeep(@as([]const []const u8, &.{"web/apps/b"}), got.packages);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "//web/apps/a:a", "//web/docs:docs" }), got.targets);
}

test "a lockfile change it cannot attribute is global, naming the lockfile" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectDecisionGlobal("web/bun.lock: the lockfile is new", try affected.decide(a, &.{"web/bun.lock"}, &.{.{ .path = "web/bun.lock", .kind = "added", .head = lock_base }}, &readers));
    const v9 = try lockVariant(a, &.{.{ "\"lockfileVersion\": 1", "\"lockfileVersion\": 9" }});
    try expectDecisionGlobal("bun.lock: cannot read it: unsupported lockfileVersion 9", try affected.decide(a, &.{"bun.lock"}, &.{.{ .path = "bun.lock", .kind = "modified", .base = lock_base, .head = v9 }}, &.{}));
    const outside = try lockVariant(a, &.{.{ "\"apps/b\": { \"name\": \"b\"", "\"../../b\": { \"name\": \"b\"" }});
    try expectDecisionGlobal("workspace \"../../b\" is outside the workspace", try affected.decide(a, &.{"web/bun.lock"}, &.{.{ .path = "web/bun.lock", .kind = "modified", .base = lock_base, .head = outside }}, &.{}));
    try expectDecisionGlobal("bun.lock: Sindri sent no contents", try affected.decide(a, &.{"bun.lock"}, &.{}, &.{}));
}

test "respond speaks affected protocol 3 in one round" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings(
        \\{"protocol":3,"files":["bun.lock"]}
    , try affected.respond(a,
        \\{"protocol": 3, "request": "files", "changed": [{"path": "package.json", "kind": "modified"}]}
    ));
    try testing.expectEqualStrings(
        \\{"protocol":3,"packages":[""],"targets":[]}
    , try affected.respond(a,
        \\{"protocol": 3, "request": "affected", "round": 0,
        \\ "changed": [{"path": "package.json", "kind": "modified"}],
        \\ "files": [{"path": "bun.lock", "kind": "unchanged", "head": "{}"},
        \\           {"path": "package.json", "kind": "modified", "base": "{\"name\": \"r\"}", "head": "{\"name\": \"s\"}"}],
        \\ "stores": [{"label": "//:bun-workspace", "lockfiles": ["bun.lock"]}],
        \\ "targets": [{"label": "//:bun-workspace", "package": "", "rule": "bun_workspace", "srcs": ["package.json", "bun.lock"], "reads": ["package.json"]}]}
    ));
    try testing.expectEqualStrings(
        \\{"protocol":3,"global":"bun.lock: the lockfile was deleted"}
    , try affected.respond(a,
        \\{"protocol": 3, "request": "affected", "round": 0, "changed": [{"path": "bun.lock", "kind": "deleted"}],
        \\ "files": [{"path": "bun.lock", "kind": "deleted", "base": "{}"}], "stores": [], "targets": []}
    ));
    try testing.expectEqualStrings("{\"protocol\":3,\"error\":\"unsupported affected protocol\"}", try affected.respond(a, "{\"protocol\": 2, \"request\": \"files\"}"));
    try testing.expectEqualStrings("{\"protocol\":3,\"error\":\"this plugin reads no store, so it takes 1 round\"}", try affected.respond(a, "{\"protocol\": 3, \"request\": \"affected\", \"round\": 1}"));
}
