const std = @import("std");
const testing = std.testing;
const sdk = @import("sindri_plugin");
const root = @import("root.zig");
const resolve = @import("resolve.zig");

const File = resolve.File;

fn run(a: std.mem.Allocator, unsorted: []const File) ![]const resolve.Package {
    return runSkipping(a, unsorted, &.{});
}

fn runSkipping(a: std.mem.Allocator, unsorted: []const File, skip: []const sdk.sync.Skip) ![]const resolve.Package {
    var message: []const u8 = "";
    return resolve.resolve(a, try sorted(a, unsorted), .{ .list = skip }, &message);
}

fn sorted(a: std.mem.Allocator, unsorted: []const File) ![]const File {
    const files = try a.dupe(File, unsorted);
    std.mem.sort(File, files, {}, struct {
        fn lt(_: void, x: File, y: File) bool {
            return std.mem.lessThan(u8, x.path, y.path);
        }
    }.lt);
    return files;
}

fn expectFailure(unsorted: []const File, expected: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var message: []const u8 = "";
    try testing.expectError(error.InvalidInput, resolve.resolve(a, try sorted(a, unsorted), .{}, &message));
    try testing.expectEqualStrings(expected, message);
}

fn find(packages: []const resolve.Package, dir: []const u8, name: []const u8) !resolve.Package {
    for (packages) |p| if (std.mem.eql(u8, p.dir, dir) and std.mem.eql(u8, p.name, name)) return p;
    std.debug.print("no target {s}:{s}\n", .{ dir, name });
    return error.TestExpectedPackage;
}

fn expectTargets(a: std.mem.Allocator, packages: []const resolve.Package, expected: []const []const u8) !void {
    var got: std.ArrayList([]const u8) = .empty;
    for (packages) |p| try got.append(a, try std.fmt.allocPrint(a, "{s} {s}:{s}", .{ p.rule, p.dir, p.name }));
    try testing.expectEqualDeep(expected, @as([]const []const u8, got.items));
}

fn expectDeps(a: std.mem.Allocator, p: resolve.Package, expected: []const []const u8) !void {
    var got: std.ArrayList([]const u8) = .empty;
    for (p.deps) |d| try got.append(a, switch (d) {
        .import => |k| try std.fmt.allocPrint(a, "import:{s}", .{k}),
        .target => |t| try std.fmt.allocPrint(a, "{s}:{s}", .{ t.dir, t.name }),
    });
    try testing.expectEqualDeep(expected, @as([]const []const u8, got.items));
}

fn expectStrings(expected: []const []const u8, got: []const []const u8) !void {
    try testing.expectEqualDeep(expected, got);
}

const workspace_manifest =
    \\[workspace]
    \\resolver = "3"
    \\members = ["libs/rust/*"]
    \\
;

fn manifest(a: std.mem.Allocator, name: []const u8, rest: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a,
        \\[package]
        \\name = "{s}"
        \\version = "0.0.0"
        \\edition = "2024"
        \\{s}
    , .{ name, rest });
}

test "a library, a binary over it and a static library: targets, files and deps" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const packages = try run(a, &.{
        .{ .path = "Cargo.toml", .contents = workspace_manifest },
        .{ .path = "BUILD.kdl", .contents = "filegroup \"cargo-workspace\" { srcs \"Cargo.toml\" }\nrust_deps \"cargo-deps-test\" {}\nrust_deps \"cargo-deps-clippy\" {}\nrust_deps \"cargo-deps-release\" {}\n" },
        .{ .path = "libs/rust/lib/Cargo.toml", .contents = try manifest(a, "lib-crate", "[dependencies]\nserde = { version = \"1\", features = [\"derive\"] }\n") },
        .{ .path = "libs/rust/lib/src/lib.rs", .contents = "" },
        .{ .path = "libs/rust/lib/src/inner/mod.rs", .contents = "" },
        .{ .path = "libs/rust/bin/Cargo.toml", .contents = try manifest(a, "bin-crate", "[dependencies]\nlib-crate = { path = \"../lib\" }\nserde_json = \"1\"\n") },
        .{ .path = "libs/rust/bin/build.rs", .contents = "" },
        .{ .path = "libs/rust/bin/src/main.rs", .contents = "" },
        .{ .path = "libs/rust/bin/tests/cli.rs", .contents = "" },
        .{ .path = "libs/rust/bin/README.md", .contents = "" },
        .{ .path = "libs/rust/static/Cargo.toml", .contents = try manifest(a, "static-crate", "[lib]\ncrate-type = [\"staticlib\"]\n") },
        .{ .path = "libs/rust/static/src/lib.rs", .contents = "" },
        .{ .path = "libs/rust/static/BUILD.kdl", .contents =
        \\rust_static_library "static-crate" {}
        \\rust_static_library "static-crate-linux" {
        \\    package "static-crate"
        \\}
        \\rust_fmt "fmt" {}
        \\
        },
    });
    try expectTargets(a, packages, &.{
        "cargo_workspace :cargo-workspace",
        "cargo_lockfile :cargo-lock",
        "rust_deps :cargo-deps-test",
        "rust_deps :cargo-deps-clippy",
        "rust_deps :cargo-deps-release",
        "rust_binary libs/rust/bin:bin-crate",
        "rust_test libs/rust/bin:test",
        "rust_clippy libs/rust/bin:clippy",
        "rust_library libs/rust/lib:lib-crate",
        "rust_test libs/rust/lib:test",
        "rust_clippy libs/rust/lib:clippy",
        "rust_static_library libs/rust/static:static-crate",
        "rust_test libs/rust/static:test",
        "rust_clippy libs/rust/static:clippy",
        "rust_static_library libs/rust/static:static-crate-linux",
    });

    const bin = try find(packages, "libs/rust/bin", "bin-crate");
    try expectDeps(a, bin, &.{ ":cargo-deps-release", ":cargo-workspace", ":zig-cc-runtime", "import:cargo:lib-crate" });
    try expectStrings(&.{ "Cargo.toml", "build.rs", "src/main.rs" }, bin.files);
    try expectStrings(&.{ "Cargo.toml", "build.rs" }, bin.srcs);
    try expectStrings(&.{"src/**/*.rs"}, bin.globs);
    try expectStrings(&.{"cargo:bin-crate"}, bin.provides);

    const bin_test = try find(packages, "libs/rust/bin", "test");
    try expectStrings(&.{ "Cargo.toml", "build.rs", "src/main.rs", "tests/cli.rs" }, bin_test.files);
    try expectStrings(&.{ "src/**/*.rs", "tests/**/*.rs" }, bin_test.globs);
    try expectStrings(&.{}, bin_test.provides);
    try expectDeps(a, bin_test, &.{ ":cargo-deps-test", ":cargo-workspace", ":zig-cc-runtime", "import:cargo:lib-crate" });
    try expectDeps(a, try find(packages, "libs/rust/bin", "clippy"), &.{ ":cargo-deps-clippy", ":cargo-workspace", ":zig-cc-runtime", "import:cargo:lib-crate" });

    const lib = try find(packages, "libs/rust/lib", "lib-crate");
    try expectDeps(a, lib, &.{ ":cargo-workspace", ":zig-cc-runtime" });
    try expectStrings(&.{"cargo:lib-crate"}, lib.provides);
    try expectStrings(&.{ "Cargo.toml", "src/inner/mod.rs", "src/lib.rs" }, lib.files);

    const linux = try find(packages, "libs/rust/static", "static-crate-linux");
    try expectStrings(&.{ "Cargo.toml", "src/lib.rs" }, linux.files);
    try expectStrings(&.{}, linux.provides);
    try expectDeps(a, linux, &.{ ":cargo-deps-release", ":cargo-workspace", ":zig-cc-runtime" });

    const lock = try find(packages, "", "cargo-lock");
    try expectDeps(a, lock, &.{":cargo-workspace"});
    try expectStrings(&.{ "libs/rust/bin/Cargo.toml", "libs/rust/bin/build.rs", "libs/rust/bin/src/main.rs", "libs/rust/lib/Cargo.toml", "libs/rust/lib/src/inner/mod.rs", "libs/rust/lib/src/lib.rs", "libs/rust/static/Cargo.toml", "libs/rust/static/src/lib.rs" }, lock.files);
    try expectStrings(&.{ "libs/rust/bin/Cargo.toml", "libs/rust/bin/build.rs", "libs/rust/lib/Cargo.toml", "libs/rust/static/Cargo.toml" }, lock.srcs);
    try expectStrings(&.{ "libs/rust/bin/src/**/*.rs", "libs/rust/lib/src/**/*.rs", "libs/rust/static/src/**/*.rs" }, lock.globs);
}

test "workspace dependencies, renames, dev and target dependencies" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const packages = try run(a, &.{
        .{ .path = "Cargo.toml", .contents = workspace_manifest ++
            \\[workspace.dependencies]
            \\shared = { path = "libs/rust/shared" }
            \\serde = "1"
            \\
        },
        .{ .path = "libs/rust/shared/Cargo.toml", .contents = try manifest(a, "shared", "") },
        .{ .path = "libs/rust/shared/src/lib.rs", .contents = "" },
        .{ .path = "libs/rust/renamed/Cargo.toml", .contents = try manifest(a, "real-name", "") },
        .{ .path = "libs/rust/renamed/src/lib.rs", .contents = "" },
        .{ .path = "libs/rust/helper/Cargo.toml", .contents = try manifest(a, "helper", "") },
        .{ .path = "libs/rust/helper/src/lib.rs", .contents = "" },
        .{ .path = "libs/rust/unix/Cargo.toml", .contents = try manifest(a, "unix-only", "") },
        .{ .path = "libs/rust/unix/src/lib.rs", .contents = "" },
        .{ .path = "libs/rust/app/Cargo.toml", .contents = try manifest(a, "app",
            \\
            \\[dependencies]
            \\shared.workspace = true
            \\serde = { workspace = true }
            \\alias = { path = "../renamed", package = "real-name" }
            \\
            \\[build-dependencies]
            \\outside = { path = "../../../vendor/outside" }
            \\
            \\[dev-dependencies]
            \\helper = { path = "../helper" }
            \\app = { path = "." }
            \\
            \\[target.'cfg(unix)'.dependencies]
            \\unix-only = { path = "../unix" }
            \\
        ) },
        .{ .path = "libs/rust/app/src/main.rs", .contents = "" },
    });
    try expectDeps(a, try find(packages, "libs/rust/app", "app"), &.{ ":cargo-workspace", ":zig-cc-runtime", "import:cargo:real-name", "import:cargo:shared", "import:cargo:unix-only" });
    try expectDeps(a, try find(packages, "libs/rust/app", "test"), &.{ ":cargo-workspace", ":zig-cc-runtime", "import:cargo:helper", "import:cargo:real-name", "import:cargo:shared", "import:cargo:unix-only" });
}

test "binaries: src/main.rs next to a library, src/bin, [[bin]] and autobins" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const packages = try run(a, &.{
        .{ .path = "Cargo.toml", .contents = workspace_manifest },
        .{ .path = "libs/rust/both/Cargo.toml", .contents = try manifest(a, "both", "[[bin]]\nname = \"extra\"\npath = \"tools/extra.rs\"\n") },
        .{ .path = "libs/rust/both/src/lib.rs", .contents = "" },
        .{ .path = "libs/rust/both/src/main.rs", .contents = "" },
        .{ .path = "libs/rust/both/src/bin/one.rs", .contents = "" },
        .{ .path = "libs/rust/both/src/bin/two/main.rs", .contents = "" },
        .{ .path = "libs/rust/both/src/bin/two/util.rs", .contents = "" },
        .{ .path = "libs/rust/manual/Cargo.toml", .contents = "[package]\nname = \"manual\"\nautobins = false\n\n[[bin]]\nname = \"tool\"\npath = \"src/main.rs\"\n" },
        .{ .path = "libs/rust/manual/src/main.rs", .contents = "" },
    });
    try expectTargets(a, packages, &.{
        "cargo_workspace :cargo-workspace",
        "cargo_lockfile :cargo-lock",
        "rust_library libs/rust/both:both",
        "rust_binary libs/rust/both:both-bin",
        "rust_binary libs/rust/both:extra",
        "rust_binary libs/rust/both:one",
        "rust_binary libs/rust/both:two",
        "rust_test libs/rust/both:test",
        "rust_clippy libs/rust/both:clippy",
        "rust_binary libs/rust/manual:tool",
        "rust_test libs/rust/manual:test",
        "rust_clippy libs/rust/manual:clippy",
    });
    try expectStrings(&.{}, (try find(packages, "libs/rust/both", "both-bin")).provides);
    try expectStrings(&.{}, (try find(packages, "libs/rust/manual", "tool")).provides);
    try expectStrings(&.{ "libs/rust/both/Cargo.toml", "libs/rust/both/src/bin/one.rs", "libs/rust/both/src/bin/two/main.rs", "libs/rust/both/src/bin/two/util.rs", "libs/rust/both/src/lib.rs", "libs/rust/both/src/main.rs", "libs/rust/manual/Cargo.toml", "libs/rust/manual/src/main.rs" }, (try find(packages, "", "cargo-lock")).files);
}

test "only workspace members are crates, and a nested crate's files are its own" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const packages = try run(a, &.{
        .{ .path = "Cargo.toml", .contents = "[workspace]\nmembers = [\"libs/rust/*\", \"tools/cli\"]\nexclude = [\"libs/rust/skipped\"]\n" },
        .{ .path = "BUILD.kdl", .contents = "cargo_lockfile \"lock-a\" {}\ncargo_lockfile \"lock-b\" {}\n" },
        .{ .path = "libs/rust/a/Cargo.toml", .contents = try manifest(a, "a", "") },
        .{ .path = "libs/rust/a/src/lib.rs", .contents = "" },
        .{ .path = "libs/rust/a/fixture/Cargo.toml", .contents = try manifest(a, "fixture", "") },
        .{ .path = "libs/rust/a/fixture/src/lib.rs", .contents = "" },
        .{ .path = "libs/rust/skipped/Cargo.toml", .contents = try manifest(a, "skipped", "") },
        .{ .path = "libs/rust/skipped/src/lib.rs", .contents = "" },
        .{ .path = "tools/cli/Cargo.toml", .contents = try manifest(a, "cli", "") },
        .{ .path = "tools/cli/src/main.rs", .contents = "" },
        .{ .path = "apps/sindri/testdata/cargo-crates/Cargo.toml", .contents = try manifest(a, "store-fixture", "") },
        .{ .path = "apps/sindri/testdata/cargo-crates/src/lib.rs", .contents = "" },
    });
    try expectTargets(a, packages, &.{
        "cargo_workspace :cargo-workspace",
        "cargo_lockfile :lock-a",
        "cargo_lockfile :lock-b",
        "rust_library libs/rust/a:a",
        "rust_test libs/rust/a:test",
        "rust_clippy libs/rust/a:clippy",
        "rust_binary tools/cli:cli",
        "rust_test tools/cli:test",
        "rust_clippy tools/cli:clippy",
    });
    try expectStrings(&.{ "Cargo.toml", "src/lib.rs" }, (try find(packages, "libs/rust/a", "a")).files);
}

test "rust_deps targets in the root BUILD.kdl: every member's manifest, and deps only on the declared ones" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const packages = try run(a, &.{
        .{ .path = "Cargo.toml", .contents = "[workspace]\nmembers = [\"libs/rust/*\", \"apps/tool\"]\n" },
        .{ .path = "BUILD.kdl", .contents = "rust_deps \"cargo-deps-test\" {\n    mode \"test\"\n}\nrust_deps \"cargo-deps-release\" {}\n" },
        .{ .path = "libs/rust/a/Cargo.toml", .contents = try manifest(a, "a", "") },
        .{ .path = "libs/rust/a/src/lib.rs", .contents = "" },
        .{ .path = "apps/tool/Cargo.toml", .contents = try manifest(a, "tool", "") },
        .{ .path = "apps/tool/src/main.rs", .contents = "" },
        .{ .path = "apps/other/Cargo.toml", .contents = try manifest(a, "other", "") },
    });
    try expectTargets(a, packages, &.{
        "cargo_workspace :cargo-workspace",
        "cargo_lockfile :cargo-lock",
        "rust_deps :cargo-deps-test",
        "rust_deps :cargo-deps-release",
        "rust_binary apps/tool:tool",
        "rust_test apps/tool:test",
        "rust_clippy apps/tool:clippy",
        "rust_library libs/rust/a:a",
        "rust_test libs/rust/a:test",
        "rust_clippy libs/rust/a:clippy",
    });
    const deps = try find(packages, "", "cargo-deps-test");
    try expectDeps(a, deps, &.{ ":cargo-workspace", ":zig-cc-runtime" });
    try expectStrings(&.{ "apps/tool/Cargo.toml", "libs/rust/a/Cargo.toml" }, deps.srcs);
    try expectStrings(&.{}, deps.globs);
    try expectStrings(&.{ "apps/tool/Cargo.toml", "libs/rust/a/Cargo.toml" }, deps.files);

    const lock = try find(packages, "", "cargo-lock");
    try expectStrings(&.{ "apps/tool/Cargo.toml", "apps/tool/src/main.rs", "libs/rust/a/Cargo.toml", "libs/rust/a/src/lib.rs" }, lock.files);

    try expectDeps(a, try find(packages, "apps/tool", "tool"), &.{ ":cargo-deps-release", ":cargo-workspace", ":zig-cc-runtime" });
    try expectDeps(a, try find(packages, "apps/tool", "test"), &.{ ":cargo-deps-test", ":cargo-workspace", ":zig-cc-runtime" });
    try expectDeps(a, try find(packages, "apps/tool", "clippy"), &.{ ":cargo-workspace", ":zig-cc-runtime" });
    try expectDeps(a, try find(packages, "libs/rust/a", "a"), &.{ ":cargo-workspace", ":zig-cc-runtime" });
}

test "the cargo_workspace target groups the root Cargo.toml, Cargo.lock and rustfmt.toml that exist" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const crate = [_]File{
        .{ .path = "Cargo.toml", .contents = workspace_manifest },
        .{ .path = "libs/rust/a/Cargo.toml", .contents = try manifest(a, "a", "") },
        .{ .path = "libs/rust/a/src/lib.rs", .contents = "" },
        .{ .path = "libs/rust/a/Cargo.lock", .contents = "version = 4\n" },
        .{ .path = "libs/rust/a/rustfmt.toml", .contents = "" },
    };
    const cases = [_]struct { extra: []const File, srcs: []const []const u8 }{
        .{ .extra = &.{}, .srcs = &.{"Cargo.toml"} },
        .{ .extra = &.{.{ .path = "Cargo.lock", .contents = "version = 4\n" }}, .srcs = &.{ "Cargo.toml", "Cargo.lock" } },
        .{ .extra = &.{.{ .path = "rustfmt.toml", .contents = "edition = \"2024\"\n" }}, .srcs = &.{ "Cargo.toml", "rustfmt.toml" } },
        .{ .extra = &.{ .{ .path = "rustfmt.toml", .contents = "" }, .{ .path = "Cargo.lock", .contents = "version = 4\n" } }, .srcs = &.{ "Cargo.toml", "Cargo.lock", "rustfmt.toml" } },
    };
    for (cases) |c| {
        const packages = try run(a, try std.mem.concat(a, File, &.{ &crate, c.extra }));
        try testing.expectEqualStrings("cargo_workspace", packages[0].rule);
        const ws = try find(packages, "", "cargo-workspace");
        try expectStrings(c.srcs, ws.srcs);
        try expectStrings(c.srcs, ws.files);
        try expectStrings(&.{}, ws.globs);
        try expectStrings(&.{}, ws.provides);
        try expectDeps(a, ws, &.{});
        try expectDeps(a, try find(packages, "libs/rust/a", "a"), &.{ ":cargo-workspace", ":zig-cc-runtime" });
        try expectStrings(&.{ "libs/rust/a/Cargo.toml", "libs/rust/a/src/lib.rs" }, (try find(packages, "", "cargo-lock")).files);
    }
}

test "the cargo_workspace target is returned whether the root BUILD.kdl declares it or not" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "", "cargo_workspace \"cargo-workspace\" {\n    srcs \"Cargo.toml\"\n}\n" }) |build| {
        const packages = try run(a, &.{
            .{ .path = "Cargo.toml", .contents = workspace_manifest },
            .{ .path = "Cargo.lock", .contents = "version = 4\n" },
            .{ .path = "BUILD.kdl", .contents = build },
        });
        try expectTargets(a, packages, &.{ "cargo_workspace :cargo-workspace", "cargo_lockfile :cargo-lock" });
        try expectStrings(&.{ "Cargo.toml", "Cargo.lock" }, (try find(packages, "", "cargo-workspace")).srcs);
    }
}

test "no rust_deps target in the root BUILD.kdl: none is created or depended on" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const packages = try run(a, &.{
        .{ .path = "Cargo.toml", .contents = workspace_manifest },
        .{ .path = "libs/rust/a/Cargo.toml", .contents = try manifest(a, "a", "") },
        .{ .path = "libs/rust/a/src/lib.rs", .contents = "" },
    });
    for (packages) |p| try testing.expect(!std.mem.eql(u8, p.rule, "rust_deps"));
    try expectDeps(a, try find(packages, "libs/rust/a", "test"), &.{ ":cargo-workspace", ":zig-cc-runtime" });
}

test "no root workspace: nothing to sync" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const packages = try run(a, &.{
        .{ .path = "libs/rust/a/Cargo.toml", .contents = try manifest(a, "a", "") },
        .{ .path = "libs/rust/a/src/lib.rs", .contents = "" },
    });
    try testing.expectEqual(0, packages.len);
    const library = try run(a, &.{
        .{ .path = "Cargo.toml", .contents = try manifest(a, "solo", "") },
        .{ .path = "Cargo.lock", .contents = "version = 4\n" },
        .{ .path = "rustfmt.toml", .contents = "" },
        .{ .path = "src/lib.rs", .contents = "" },
    });
    try testing.expectEqual(0, library.len);
}

test "errors name the file" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectFailure(&.{
        .{ .path = "Cargo.toml", .contents = workspace_manifest },
        .{ .path = "libs/rust/a/Cargo.toml", .contents = "[package\nname = \"a\"\n" },
    }, "libs/rust/a/Cargo.toml: not valid TOML");
    try expectFailure(&.{
        .{ .path = "Cargo.toml", .contents = workspace_manifest },
        .{ .path = "libs/rust/a/Cargo.toml", .contents = "[package]\nversion = \"1.0.0\"\n" },
    }, "libs/rust/a/Cargo.toml: [package] has no name");
    try expectFailure(&.{
        .{ .path = "Cargo.toml", .contents = workspace_manifest },
        .{ .path = "libs/rust/a/Cargo.toml", .contents = try manifest(a, "a", "[dependencies]\nb.workspace = true\n") },
        .{ .path = "libs/rust/a/src/lib.rs", .contents = "" },
    }, "libs/rust/a/Cargo.toml: b.workspace = true, but the root Cargo.toml has no [workspace.dependencies]");
    try expectFailure(&.{
        .{ .path = "Cargo.toml", .contents = workspace_manifest },
        .{ .path = "libs/rust/a/Cargo.toml", .contents = try manifest(a, "a", "") },
        .{ .path = "libs/rust/a/src/bin/test.rs", .contents = "" },
    }, "libs/rust/a/Cargo.toml: two targets named \"test\" (rename the binary)");
    try expectFailure(&.{
        .{ .path = "Cargo.toml", .contents = workspace_manifest },
        .{ .path = "libs/rust/a/BUILD.kdl", .contents = "rust_library \"a\" {" },
        .{ .path = "libs/rust/a/Cargo.toml", .contents = try manifest(a, "a", "") },
        .{ .path = "libs/rust/a/src/lib.rs", .contents = "" },
    }, "libs/rust/a/BUILD.kdl: not valid KDL");
}

test "respond: the declare request lists the file globs and every rule sync can emit" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings(
        \\{"protocol":2,"files":["**/Cargo.toml","**/BUILD.kdl","**/*.rs","Cargo.lock","rustfmt.toml"],"rules":[
    ++
        \\{"rule":"cargo_workspace","kind":"required","name":"cargo-workspace","when":"the root Cargo workspace (its Cargo.toml, Cargo.lock and rustfmt.toml)"},
    ++
        \\{"rule":"rust_library","kind":"required","when":"every crate with a library, named after the crate"},
    ++
        \\{"rule":"rust_static_library","kind":"default","when":"every crate whose [lib] crate-type is staticlib, named after the crate"},
    ++
        \\{"rule":"rust_binary","kind":"default","when":"every binary of a crate"},
    ++
        \\{"rule":"rust_test","kind":"default","name":"test","when":"every crate with a library or a binary"},
    ++
        \\{"rule":"rust_clippy","kind":"default","name":"clippy","when":"every crate with a library or a binary"},
    ++
        \\{"rule":"cargo_lockfile","kind":"default","name":"cargo-lock","when":"the root Cargo workspace, or each cargo_lockfile target the root BUILD.kdl declares"},
    ++
        \\{"rule":"rust_deps","kind":"existing","when":"each rust_deps target the root BUILD.kdl declares"}],"options":[]}
    , try root.respond(arena.allocator(), "{\"protocol\":2,\"request\":\"declare\",\"stores\":[]}"));
}

test "respond: a resolve round trip, and errors carry the protocol" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings(
        \\{"protocol":2,"packages":[{"dir":"","targets":[{"rule":"cargo_workspace","name":"cargo-workspace","srcs":["Cargo.toml"],"globs":[],"files":["Cargo.toml"],"provides":[],"deps":[]},{"rule":"cargo_lockfile","name":"cargo-lock","srcs":["a/Cargo.toml"],"globs":["a/src/**/*.rs"],"files":["a/Cargo.toml","a/src/lib.rs"],"provides":[],"deps":[{"dir":"","name":"cargo-workspace"}]}]},{"dir":"a","targets":[{"rule":"rust_library","name":"a","srcs":["Cargo.toml"],"globs":["src/**/*.rs"],"files":["Cargo.toml","src/lib.rs"],"provides":["cargo:a"],"deps":[{"dir":"","name":"cargo-workspace"},{"dir":"","name":"zig-cc-runtime"}]},{"rule":"rust_test","name":"test","srcs":["Cargo.toml"],"globs":["src/**/*.rs"],"files":["Cargo.toml","src/lib.rs"],"provides":[],"deps":[{"dir":"","name":"cargo-workspace"},{"dir":"","name":"zig-cc-runtime"}]},{"rule":"rust_clippy","name":"clippy","srcs":["Cargo.toml"],"globs":["src/**/*.rs"],"files":["Cargo.toml","src/lib.rs"],"provides":[],"deps":[{"dir":"","name":"cargo-workspace"},{"dir":"","name":"zig-cc-runtime"}]}]}]}
    , try root.respond(a,
        \\{"protocol":2,"request":"resolve","stores":[],"skip":[],"options":{},"files":[
        \\{"path":"Cargo.toml","contents":"[workspace]\nmembers = [\"a\"]\n"},
        \\{"path":"a/Cargo.toml","contents":"[package]\nname = \"a\"\n"},
        \\{"path":"a/src/lib.rs","contents":""}]}
    ));
    try testing.expectEqualStrings(
        \\{"protocol":2,"error":"a/Cargo.toml: not valid TOML"}
    , try root.respond(a,
        \\{"protocol":2,"request":"resolve","stores":[],"skip":[],"options":{},"files":[
        \\{"path":"Cargo.toml","contents":"[workspace]\nmembers = [\"a\"]\n"},
        \\{"path":"a/Cargo.toml","contents":"name ="}]}
    ));
}

test "respond: sync protocol 1, the old files request and malformed JSON are refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings(
        \\{"protocol":2,"error":"unsupported sync protocol 1"}
    , try root.respond(a, "{\"protocol\":1,\"request\":\"files\"}"));
    try testing.expectEqualStrings(
        \\{"protocol":2,"error":"unknown request"}
    , try root.respond(a, "{\"protocol\":2,\"request\":\"files\"}"));
    try testing.expectEqualStrings(
        \\{"protocol":2,"error":"malformed request"}
    , try root.respond(a, "{"));
}

test "respond: the skip list reaches the reply" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings(
        \\{"protocol":2,"packages":[{"dir":"","targets":[{"rule":"cargo_workspace","name":"cargo-workspace","srcs":["Cargo.toml"],"globs":[],"files":["Cargo.toml"],"provides":[],"deps":[]}]},{"dir":"a","targets":[{"rule":"rust_library","name":"a","srcs":["Cargo.toml"],"globs":["src/**/*.rs"],"files":["Cargo.toml","src/lib.rs"],"provides":["cargo:a"],"deps":[{"dir":"","name":"cargo-workspace"},{"dir":"","name":"zig-cc-runtime"}]}]}]}
    , try root.respond(arena.allocator(),
        \\{"protocol":2,"request":"resolve","stores":[],"options":{},"files":[
        \\{"path":"Cargo.toml","contents":"[workspace]\nmembers = [\"a\"]\n"},
        \\{"path":"a/Cargo.toml","contents":"[package]\nname = \"a\"\n"},
        \\{"path":"a/src/lib.rs","contents":""}],
        \\"skip":[{"rule":"cargo_lockfile","in":["**"]},{"rule":"rust_test","in":["**"]},{"rule":"rust_clippy","in":["a"]}]}
    ));
}

const skip_files = [_]File{
    .{ .path = "Cargo.toml", .contents = workspace_manifest },
    .{ .path = "BUILD.kdl", .contents = "rust_deps \"cargo-deps-test\" {}\nrust_deps \"cargo-deps-clippy\" {}\nrust_deps \"cargo-deps-release\" {}\n" },
    .{ .path = "libs/rust/app/Cargo.toml", .contents = "[package]\nname = \"app\"\n" },
    .{ .path = "libs/rust/app/src/main.rs", .contents = "" },
    .{ .path = "libs/rust/app/BUILD.kdl", .contents = "rust_binary \"app-linux\" {}\nrust_clippy \"clippy-strict\" {}\n" },
    .{ .path = "libs/rust/lib/Cargo.toml", .contents = "[package]\nname = \"lib\"\n" },
    .{ .path = "libs/rust/lib/src/lib.rs", .contents = "" },
};

test "a default rule skipped in the whole scope drops its targets, the existing ones too" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const packages = try runSkipping(a, &skip_files, &.{
        .{ .rule = "rust_clippy", .in = &.{"**"} },
        .{ .rule = "cargo_lockfile", .in = &.{"**"} },
    });
    try expectTargets(a, packages, &.{
        "cargo_workspace :cargo-workspace",
        "rust_deps :cargo-deps-test",
        "rust_deps :cargo-deps-clippy",
        "rust_deps :cargo-deps-release",
        "rust_binary libs/rust/app:app",
        "rust_test libs/rust/app:test",
        "rust_binary libs/rust/app:app-linux",
        "rust_library libs/rust/lib:lib",
        "rust_test libs/rust/lib:test",
    });
}

test "a default rule skipped in a directory glob is dropped there and kept elsewhere" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const packages = try runSkipping(a, &skip_files, &.{
        .{ .rule = "rust_test", .in = &.{"libs/rust/lib"} },
        .{ .rule = "rust_binary", .in = &.{"libs/rust/app/**"} },
    });
    try expectTargets(a, packages, &.{
        "cargo_workspace :cargo-workspace",
        "cargo_lockfile :cargo-lock",
        "rust_deps :cargo-deps-test",
        "rust_deps :cargo-deps-clippy",
        "rust_deps :cargo-deps-release",
        "rust_test libs/rust/app:test",
        "rust_clippy libs/rust/app:clippy",
        "rust_clippy libs/rust/app:clippy-strict",
        "rust_library libs/rust/lib:lib",
        "rust_clippy libs/rust/lib:clippy",
    });
}

test "rust_deps skipped at the root: no prebuilt target, and no target depends on one" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const packages = try runSkipping(a, &skip_files, &.{.{ .rule = "rust_deps", .in = &.{"**"} }});
    for (packages) |p| try testing.expect(!std.mem.eql(u8, p.rule, "rust_deps"));
    try expectDeps(a, try find(packages, "libs/rust/app", "app"), &.{ ":cargo-workspace", ":zig-cc-runtime" });
    try expectDeps(a, try find(packages, "libs/rust/app", "app-linux"), &.{ ":cargo-workspace", ":zig-cc-runtime" });
    try expectDeps(a, try find(packages, "libs/rust/app", "test"), &.{ ":cargo-workspace", ":zig-cc-runtime" });
    try expectDeps(a, try find(packages, "libs/rust/app", "clippy"), &.{ ":cargo-workspace", ":zig-cc-runtime" });
}
