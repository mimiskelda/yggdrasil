const std = @import("std");
const testing = std.testing;
const root = @import("root.zig");
const resolve = @import("resolve.zig");

const File = resolve.File;
const Skips = @import("sindri_plugin").sync.Skips;

fn run(a: std.mem.Allocator, unsorted: []const File) ![]const resolve.Package {
    return runSkipping(a, unsorted, .{});
}

fn runSkipping(a: std.mem.Allocator, unsorted: []const File, skips: Skips) ![]const resolve.Package {
    const files = try a.dupe(File, unsorted);
    std.mem.sort(File, files, {}, struct {
        fn lt(_: void, x: File, y: File) bool {
            return std.mem.lessThan(u8, x.path, y.path);
        }
    }.lt);
    var message: []const u8 = "";
    return resolve.resolve(a, files, skips, &message);
}

fn find(packages: []const resolve.Package, dir: []const u8) !resolve.Package {
    for (packages) |p| if (std.mem.eql(u8, p.dir, dir)) return p;
    std.debug.print("no package {s}\n", .{dir});
    return error.TestExpectedPackage;
}

fn findTarget(packages: []const resolve.Package, dir: []const u8, name: []const u8) !resolve.Package {
    for (packages) |p| if (std.mem.eql(u8, p.dir, dir) and std.mem.eql(u8, p.name, name)) return p;
    return error.TestExpectedPackage;
}

fn expectDeps(a: std.mem.Allocator, p: resolve.Package, expected: []const []const u8) !void {
    var got: std.ArrayList([]const u8) = .empty;
    for (p.deps) |d| try got.append(a, switch (d) {
        .import => |k| try std.fmt.allocPrint(a, "import:{s}", .{k}),
        .target => |t| try std.fmt.allocPrint(a, "{s}:{s}", .{ t.dir, t.name }),
    });
    try testing.expectEqualDeep(expected, @as([]const []const u8, got.items));
}

const lib_build =
    \\ts_library "a" {
    \\    srcs "package.json" {
    \\        glob "*.ts"
    \\    }
    \\}
;

test "a workspace package import becomes an import of that package's name" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const packages = try run(a, &.{
        .{ .path = "package.json", .contents = "{\"name\": \"root\", \"workspaces\": [\"libs/ts/*\"]}" },
        .{ .path = "libs/ts/a/package.json", .contents = "{\"name\": \"@mimiskelda/a\"}" },
        .{ .path = "libs/ts/a/BUILD.kdl", .contents = lib_build },
        .{ .path = "libs/ts/a/index.ts", .contents =
        \\import { ok } from "@mimiskelda/result";
        \\import type { V1 } from "@mimiskelda/tracker-proto/v1";
        \\import { readFile } from "node:fs/promises";
        \\import { $ } from "bun";
        \\import { test } from "bun:test";
        \\import * as pulumi from "@pulumi/pulumi";
        },
        .{ .path = "libs/ts/a/index.test.ts", .contents = "import { a } from './index.ts';\nimport { b } from \"zod\";" },
    });
    try testing.expectEqual(1, packages.len);
    const p = try find(packages, "libs/ts/a");
    try testing.expectEqualStrings("a", p.name);
    try testing.expectEqualDeep(@as([]const []const u8, &.{"@mimiskelda/a"}), p.provides);
    try expectDeps(a, p, &.{ "import:@mimiskelda/result", "import:@mimiskelda/tracker-proto", "import:@pulumi/pulumi", "import:zod" });
}

test "a relative import that leaves the package depends on the target that owns the file" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const packages = try run(a, &.{
        .{ .path = "scripts/BUILD.kdl", .contents = "ts_library \"scripts\" {\n    srcs \"tsconfig.json\" {\n        glob \"*.ts\"\n    }\n}\n" },
        .{ .path = "scripts/stacks.ts", .contents = "export const x = 1;" },
        .{ .path = "apps/guest/BUILD.kdl", .contents = "ts_library \"srcs\" {\n    srcs \"pins.ts\" {\n        glob \"lib/*.ts\"\n    }\n}\nbun_run \"build\" {\n    entry_point \"build.ts\"\n}\n" },
        .{ .path = "apps/guest/pins.ts", .contents = "" },
        .{ .path = "apps/guest/build.ts", .contents = "import '../../stacks/platform/s/owner.ts';" },
        .{ .path = "apps/guest/lib/archive.ts", .contents = "import { pins } from '../pins.js';" },
        .{ .path = "stacks/platform/s/package.json", .contents = "{\"name\": \"@mimiskelda/stack-platform-s\"}" },
        .{ .path = "stacks/platform/s/BUILD.kdl", .contents = "ts_library \"s\" {\n    srcs \"package.json\" {\n        glob \"*.ts\"\n    }\n}\n" },
        .{ .path = "stacks/platform/s/index.ts", .contents =
        \\import { stackName } from "../../../scripts/stacks.ts";
        \\import { owner } from "./owner";
        \\import { archive } from "../../../apps/guest/lib/archive";
        \\import { build } from "../../../apps/guest/build.ts";
        \\import { outside } from "../../../../outside.ts";
        },
        .{ .path = "stacks/platform/s/owner.ts", .contents = "" },
    });
    try expectDeps(a, try find(packages, "stacks/platform/s"), &.{ "apps/guest:srcs", "scripts:scripts" });
    try expectDeps(a, try find(packages, "apps/guest"), &.{});
    try testing.expectEqualStrings("srcs", (try find(packages, "apps/guest")).name);
    try expectDeps(a, try findTarget(packages, "apps/guest", "build"), &.{"stacks/platform/s:s"});
}

test "sources no library owns are the deps of the targets whose srcs or entry_point name them" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const packages = try run(a, &.{
        .{ .path = "libs/ts/a/package.json", .contents = "{\"name\": \"@mimiskelda/a\"}" },
        .{ .path = "libs/ts/a/BUILD.kdl", .contents = lib_build },
        .{ .path = "libs/ts/a/index.ts", .contents = "" },
        .{ .path = "apps/guest/BUILD.kdl", .contents =
        \\ts_library "srcs" {
        \\    srcs "pins.ts" {
        \\        glob "lib/*.ts"
        \\    }
        \\}
        \\bun_run "build" {
        \\    entry_point "build.ts"
        \\}
        \\bun_test "test" {
        \\    paths "apps/guest/lib"
        \\}
        },
        .{ .path = "apps/guest/pins.ts", .contents = "" },
        .{ .path = "apps/guest/lib/debian.ts", .contents = "" },
        .{ .path = "apps/guest/build.ts", .contents = "import './lib/debian.ts';\nimport './pins.ts';\nimport 'node:fs';" },
        .{ .path = "apps/bench/BUILD.kdl", .contents =
        \\zig_test "test" {
        \\    srcs "src/root.zig"
        \\}
        \\bun_run "bench" {
        \\    srcs {
        \\        glob "bench/*.ts" {
        \\            exclude "bench/*.test.ts"
        \\        }
        \\    }
        \\    entry_point "bench/main.ts"
        \\}
        \\bun_test "bench-test" {
        \\    srcs "bench/tsconfig.json" "bench/compare.test.ts" {
        \\        glob "bench/compare.ts"
        \\    }
        \\}
        },
        .{ .path = "apps/bench/bench/main.ts", .contents = "import './compare.ts';\nimport '@mimiskelda/a';" },
        .{ .path = "apps/bench/bench/compare.ts", .contents = "import '../../guest/pins.ts';" },
        .{ .path = "apps/bench/bench/compare.test.ts", .contents = "import 'zod';" },
        .{ .path = "apps/vm/BUILD.kdl", .contents = "bun_run \"vm-test\" {\n    entry_point \"vm-test.ts\"\n}\n" },
        .{ .path = "apps/vm/vm-test.ts", .contents = "import '../guest/build.ts';" },
    });
    try expectDeps(a, try findTarget(packages, "apps/guest", "build"), &.{"apps/guest:srcs"});
    try expectDeps(a, try findTarget(packages, "apps/bench", "bench"), &.{ "import:@mimiskelda/a", "apps/guest:srcs" });
    try expectDeps(a, try findTarget(packages, "apps/bench", "bench-test"), &.{ "import:zod", "apps/guest:srcs" });
    try expectDeps(a, try findTarget(packages, "apps/vm", "vm-test"), &.{});
    const bench = try findTarget(packages, "apps/bench", "bench");
    try testing.expectEqualStrings("bun_run", bench.rule);
    try testing.expectEqual(null, bench.files);
    try testing.expectError(error.TestExpectedPackage, findTarget(packages, "apps/guest", "test"));
    try testing.expectError(error.TestExpectedPackage, findTarget(packages, "apps/bench", "test"));
    var order: std.ArrayList([]const u8) = .empty;
    for (packages) |p| try order.append(a, try std.fmt.allocPrint(a, "{s}:{s}", .{ p.dir, p.name }));
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "apps/bench:bench", "apps/bench:bench-test", "apps/guest:srcs", "apps/guest:build", "apps/vm:vm-test", "libs/ts/a:a" }), @as([]const []const u8, order.items));
}

test "a package without a ts_library gets one created with its sources" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const packages = try run(a, &.{
        .{ .path = "stacks/examples/hello/package.json", .contents = "{\"name\": \"@mimiskelda/stack-examples-hello\"}" },
        .{ .path = "stacks/examples/hello/BUILD.kdl", .contents = "bun_run \"pulumi\" {\n    script \"pulumi\"\n}\n" },
        .{ .path = "stacks/examples/hello/tsconfig.json", .contents = "{}" },
        .{ .path = "stacks/examples/hello/tsconfig.test.json", .contents = "{}" },
        .{ .path = "stacks/examples/hello/index.ts", .contents = "import * as pulumi from '@pulumi/pulumi';" },
        .{ .path = "stacks/examples/hello/src/web/app.tsx", .contents = "" },
        .{ .path = "stacks/examples/hello/src/main.ts", .contents = "" },
    });
    const p = try find(packages, "stacks/examples/hello");
    try testing.expectEqualStrings("hello", p.name);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "package.json", "tsconfig.json", "tsconfig.test.json" }), p.srcs);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "*.ts", "src/**/*.ts", "src/**/*.tsx" }), p.globs);
    try expectDeps(a, p, &.{"import:@pulumi/pulumi"});
}

test "an existing library owns every source under its package, except an unlisted entry_point" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const packages = try run(a, &.{
        .{ .path = "libs/ts/a/package.json", .contents = "{\"name\": \"@mimiskelda/a\"}" },
        .{ .path = "libs/ts/a/BUILD.kdl", .contents = lib_build ++ "\nbun_run \"gen\" {\n    entry_point \"tools/gen.ts\"\n}\n" },
        .{ .path = "libs/ts/a/tsconfig.json", .contents = "{}" },
        .{ .path = "libs/ts/a/native/tsconfig.json", .contents = "{}" },
        .{ .path = "libs/ts/a/index.ts", .contents = "import 'listed';" },
        .{ .path = "libs/ts/a/bench/run.ts", .contents = "import 'unlisted';" },
        .{ .path = "libs/ts/a/tools/gen.ts", .contents = "import 'entry';" },
    });
    const p = try find(packages, "libs/ts/a");
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "package.json", "native/tsconfig.json", "tsconfig.json" }), p.srcs);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "*.ts", "bench/**/*.ts" }), p.globs);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "bench/run.ts", "index.ts", "native/tsconfig.json", "package.json", "tsconfig.json" }), p.files.?);
    try expectDeps(a, p, &.{ "import:listed", "import:unlisted" });
}

test "a gap-filling glob never takes in an entry_point the library leaves out" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const packages = try run(a, &.{
        .{ .path = "apps/guest/BUILD.kdl", .contents = "ts_library \"srcs\" {\n    srcs \"pins.ts\" {\n        glob \"lib/*.ts\"\n    }\n}\nbun_run \"build\" {\n    entry_point \"build.ts\"\n}\n" },
        .{ .path = "apps/guest/pins.ts", .contents = "" },
        .{ .path = "apps/guest/fetch.ts", .contents = "" },
        .{ .path = "apps/guest/build.ts", .contents = "" },
        .{ .path = "apps/guest/lib/debian.ts", .contents = "" },
    });
    const p = try find(packages, "apps/guest");
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "fetch.ts", "lib/debian.ts", "pins.ts" }), p.files.?);
    try testing.expectEqualDeep(@as([]const []const u8, &.{"lib/**/*.ts"}), p.globs);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "fetch.ts", "pins.ts" }), p.srcs);
}

test "files a glob's exclude children match add no deps" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const packages = try run(a, &.{
        .{ .path = "libs/ts/a/package.json", .contents = "{\"name\": \"@mimiskelda/a\"}" },
        .{ .path = "libs/ts/a/BUILD.kdl", .contents =
        \\ts_library "a" {
        \\    srcs {
        \\        glob "**/*.ts" {
        \\            exclude "dist/**"
        \\        }
        \\    }
        \\}
        },
        .{ .path = "libs/ts/a/index.ts", .contents = "import 'listed';" },
        .{ .path = "libs/ts/a/dist/index.d.ts", .contents = "import 'excluded';" },
    });
    const p = try find(packages, "libs/ts/a");
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "index.ts", "package.json" }), p.files.?);
    try expectDeps(a, p, &.{"import:listed"});
}

test "a created library leaves out the entry_point of a target already in the BUILD.kdl" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const packages = try run(a, &.{
        .{ .path = "libs/ts/a/package.json", .contents = "{\"name\": \"@mimiskelda/a\"}" },
        .{ .path = "libs/ts/a/BUILD.kdl", .contents = "bun_run \"gen\" {\n    entry_point \"gen.ts\"\n}\n" },
        .{ .path = "libs/ts/a/index.ts", .contents = "" },
        .{ .path = "libs/ts/a/gen.ts", .contents = "import 'entry';" },
    });
    const p = try find(packages, "libs/ts/a");
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "index.ts", "package.json" }), p.files.?);
    try expectDeps(a, p, &.{});
}

test "a BUILD.kdl library that owns no sources of its own is not a package" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const packages = try run(a, &.{
        .{ .path = "gen/BUILD.kdl", .contents = "ts_library \"tree\" {\n    srcs {\n        glob \"ts/*/v*/*.ts\"\n    }\n    deps \"//gen/ts/p:p\"\n}\n" },
        .{ .path = "gen/ts/p/package.json", .contents = "{\"name\": \"@mimiskelda/p\"}" },
        .{ .path = "gen/ts/p/v1/p_pb.ts", .contents = "import { x } from '@bufbuild/protobuf';" },
    });
    try testing.expectEqual(1, packages.len);
    const p = try find(packages, "gen/ts/p");
    try testing.expectEqualDeep(@as([]const []const u8, &.{"v1/**/*.ts"}), p.globs);
}

test "an invalid package.json fails with its path" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var message: []const u8 = "";
    try testing.expectError(error.InvalidInput, resolve.resolve(a, &.{.{ .path = "libs/ts/a/package.json", .contents = "{" }}, .{}, &message));
    try testing.expectEqualStrings("libs/ts/a/package.json: not a valid package.json", message);
}

test "every directory with a bun.lock gets a bun_workspace over the workspace files it has" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const packages = try run(a, &.{
        .{ .path = "package.json", .contents = "{\"name\": \"root\", \"workspaces\": [\"apps/*\"]}" },
        .{ .path = "bun.lock", .contents = "{}" },
        .{ .path = "bunfig.toml", .contents = "" },
        .{ .path = "apps/a/package.json", .contents = "{\"name\": \"a\"}" },
        .{ .path = "apps/a/index.ts", .contents = "" },
        .{ .path = "tools/bun.lock", .contents = "{}" },
        .{ .path = "tools/BUILD.kdl", .contents = "" },
        .{ .path = "other/bunfig.toml", .contents = "" },
        .{ .path = "other/package.json", .contents = "{\"name\": \"other\", \"workspaces\": []}" },
    });
    var got: std.ArrayList([]const u8) = .empty;
    for (packages) |p| {
        try got.append(a, try std.fmt.allocPrint(a, "{s}:{s} {s} srcs={s} files={s} deps={d}", .{
            p.dir,
            p.name,
            p.rule,
            try std.mem.join(a, ",", p.srcs),
            try std.mem.join(a, ",", p.files orelse &.{}),
            p.deps.len,
        }));
    }
    try testing.expectEqualDeep(@as([]const []const u8, &.{
        ":bun-workspace bun_workspace srcs=package.json,bun.lock,bunfig.toml files=package.json,bun.lock,bunfig.toml deps=0",
        "apps/a:a ts_library srcs=package.json files=index.ts,package.json deps=0",
        "tools:bun-workspace bun_workspace srcs=bun.lock files=bun.lock deps=0",
    }), got.items);
}

test "a package.json beside a bun.lock is the workspace root, not a package, even without workspaces" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const packages = try run(a, &.{
        .{ .path = "package.json", .contents = "{\"name\": \"root\"}" },
        .{ .path = "bun.lock", .contents = "{}" },
        .{ .path = "apps/a/package.json", .contents = "{\"name\": \"a\"}" },
        .{ .path = "apps/a/index.ts", .contents = "" },
    });
    var got: std.ArrayList([]const u8) = .empty;
    for (packages) |p| try got.append(a, try std.fmt.allocPrint(a, "{s}:{s} {s}", .{ p.dir, p.name, p.rule }));
    try testing.expectEqualDeep(@as([]const []const u8, &.{ ":bun-workspace bun_workspace", "apps/a:a ts_library" }), got.items);
}

test "bare specifiers map to package names" {
    try testing.expectEqualStrings("@mimiskelda/a", resolve.packageName("@mimiskelda/a/v1/x").?);
    try testing.expectEqualStrings("zod", resolve.packageName("zod/mini").?);
    for ([_][]const u8{ "node:fs", "bun:test", "bun", "#internal", "/abs.ts", "https://x.test/m.ts", "@scope" }) |spec| {
        try testing.expectEqual(null, resolve.packageName(spec));
    }
}

test "a target of a skipped rule is not returned, in the directories the skip covers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const build =
        \\bun_test "test" {
        \\    srcs "main.test.ts"
        \\}
        \\bun_run "run" {
        \\    entry_point "main.ts"
        \\}
    ;
    const files = [_]File{
        .{ .path = "apps/x/BUILD.kdl", .contents = build },
        .{ .path = "apps/x/main.ts", .contents = "import 'zod';" },
        .{ .path = "apps/x/main.test.ts", .contents = "import 'zod';" },
        .{ .path = "apps/y/BUILD.kdl", .contents = build },
        .{ .path = "apps/y/main.ts", .contents = "import 'zod';" },
        .{ .path = "apps/y/main.test.ts", .contents = "import 'zod';" },
        .{ .path = "libs/ts/a/package.json", .contents = "{\"name\": \"@mimiskelda/a\"}" },
        .{ .path = "libs/ts/a/index.ts", .contents = "" },
    };
    var got: std.ArrayList([]const u8) = .empty;
    for (try runSkipping(a, &files, .{ .list = &.{
        .{ .rule = "bun_test", .in = &.{"**"} },
        .{ .rule = "bun_run", .in = &.{"apps/y"} },
    } })) |p| try got.append(a, try std.fmt.allocPrint(a, "{s}:{s} {s}", .{ p.dir, p.name, p.rule }));
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "apps/x:run bun_run", "libs/ts/a:a ts_library" }), got.items);
}

test "declare lists bun_workspace and ts_library as required and any existing target as maintained" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Declared = struct {
        protocol: i64,
        files: []const []const u8,
        rules: []const struct { rule: []const u8, kind: []const u8, name: ?[]const u8 = null, when: []const u8 },
        options: []const std.json.Value,
    };
    const got = try std.json.parseFromSliceLeaky(Declared, a, try root.respond(a, "{\"protocol\":2,\"request\":\"declare\",\"stores\":[]}"), .{});
    try testing.expectEqual(2, got.protocol);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "**/package.json", "**/bun.lock", "**/bunfig.toml", "**/BUILD.kdl", "**/tsconfig*.json", "**/*.ts", "**/*.tsx", "**/*.mts", "**/*.cts" }), got.files);
    try testing.expectEqual(0, got.options.len);
    try testing.expectEqual(3, got.rules.len);
    try testing.expectEqualStrings("bun_workspace", got.rules[0].rule);
    try testing.expectEqualStrings("required", got.rules[0].kind);
    try testing.expectEqualStrings("bun-workspace", got.rules[0].name.?);
    try testing.expectEqualStrings("ts_library", got.rules[1].rule);
    try testing.expectEqualStrings("required", got.rules[1].kind);
    try testing.expectEqual(null, got.rules[1].name);
    try testing.expectEqualStrings("*", got.rules[2].rule);
    try testing.expectEqualStrings("existing", got.rules[2].kind);
}

test "respond answers a resolve request over JSON, applying its skips" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const resolved = try root.respond(a,
        \\{"protocol": 2, "request": "resolve", "stores": [], "skip": [], "options": {}, "files": [
        \\  {"path": "libs/ts/a/index.ts", "contents": "import '@mimiskelda/b';"},
        \\  {"path": "libs/ts/a/package.json", "contents": "{\"name\": \"@mimiskelda/a\"}"}
        \\]}
    );
    try testing.expectEqualStrings(
        \\{"protocol":2,"packages":[{"dir":"libs/ts/a","targets":[{"rule":"ts_library","name":"a","srcs":["package.json"],"globs":["*.ts"],"files":["index.ts","package.json"],"provides":["@mimiskelda/a"],"deps":[{"import":"@mimiskelda/b"}]}]}]}
    , resolved);

    const target_files =
        \\  {"path": "apps/x/BUILD.kdl", "contents": "bun_run \"run\" { entry_point \"run.ts\"; }"},
        \\  {"path": "apps/x/run.ts", "contents": "import '@mimiskelda/b';"}
    ;
    const with_target = try root.respond(a, "{\"protocol\": 2, \"request\": \"resolve\", \"skip\": [], \"options\": {}, \"files\": [\n" ++ target_files ++ "\n]}");
    try testing.expectEqualStrings(
        \\{"protocol":2,"packages":[{"dir":"apps/x","targets":[{"rule":"bun_run","name":"run","srcs":[],"globs":[],"provides":[],"deps":[{"import":"@mimiskelda/b"}]}]}]}
    , with_target);

    const skipped = try root.respond(a, "{\"protocol\": 2, \"request\": \"resolve\", \"skip\": [{\"rule\": \"bun_run\", \"in\": [\"apps/**\"]}], \"options\": {}, \"files\": [\n" ++ target_files ++ "\n]}");
    try testing.expectEqualStrings("{\"protocol\":2,\"packages\":[]}", skipped);
}

test "respond refuses another sync protocol, the protocol 1 files request and an unknown request" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("{\"protocol\":2,\"error\":\"unsupported sync protocol 1\"}", try root.respond(a, "{\"protocol\": 1, \"request\": \"files\"}"));
    try testing.expectEqualStrings("{\"protocol\":2,\"error\":\"unknown request\"}", try root.respond(a, "{\"protocol\": 2, \"request\": \"files\"}"));
}
