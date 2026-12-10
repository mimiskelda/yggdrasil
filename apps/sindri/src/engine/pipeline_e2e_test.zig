const std = @import("std");
const Io = std.Io;
const select_mod = @import("../loader/select.zig");
const pipeline = @import("pipeline.zig");
const wat_fixture = @import("../rule_host/wat_fixture.zig");

const BuildConfig = select_mod.BuildConfig;

test "3-step build pipeline (libs/ts/a -> infra/b -> apps/c), cache hit, partial invalidation, and sandbox isolation" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    try tmp.dir.writeFile(io, .{
        .sub_path = "WORKSPACE.kdl",
        .data =
        \\workspace "pipeline-fixture"
        \\rules_dir "rules"
        \\visibility {
        \\    allow_deps from="libs/**" to="libs/**"
        \\    allow_deps from="infra/**" to="infra/**" "libs/**"
        \\    allow_deps from="apps/**" to="infra/**" "libs/**"
        \\    allow_deps from="stacks/**" to="infra/**" "apps/**" "libs/**"
        \\}
        \\
        ,
    });

    try wat_fixture.writeStubRules(io, tmp.dir, "rules");
    var rules_compiler: wat_fixture.TemplateCompiler = .{};

    try tmp.dir.writeFile(io, .{ .sub_path = "undeclared_secret.txt", .data = "TOP_SECRET" });

    try tmp.dir.createDirPath(io, "libs/ts/a/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "libs/ts/a/src/a.txt", .data = "libA" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "libs/ts/a/BUILD.kdl",
        .data =
        \\genrule "lib" {
        \\    srcs "src/a.txt"
        \\    outs "a.built"
        \\    cmd "printf '[A:%s]' \"$(cat libs/ts/a/src/a.txt)\" > libs/ts/a/a.built"
        \\}
        \\
        ,
    });

    try tmp.dir.createDirPath(io, "infra/b/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "infra/b/src/b.txt", .data = "infraB_v1" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "infra/b/BUILD.kdl",
        .data =
        \\genrule "mod" {
        \\    srcs "src/b.txt"
        \\    deps "//libs/ts/a:lib"
        \\    outs "b.built"
        \\    cmd "printf '%s+[B:%s]' \"$(cat libs/ts/a/a.built)\" \"$(cat infra/b/src/b.txt)\" > infra/b/b.built"
        \\}
        \\
        ,
    });

    try tmp.dir.createDirPath(io, "apps/c/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "apps/c/src/c.txt", .data = "appC" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "apps/c/BUILD.kdl",
        .data =
        \\genrule "out" {
        \\    srcs "src/c.txt"
        \\    deps "//infra/b:mod"
        \\    outs "c.final"
        \\    cmd "printf '%s+[C:%s]' \"$(cat infra/b/b.built)\" \"$(cat apps/c/src/c.txt)\" > apps/c/c.final"
        \\}
        \\genrule "sneaky" {
        \\    srcs "src/c.txt"
        \\    outs "leaked.txt"
        \\    cmd "cat undeclared_secret.txt > apps/c/leaked.txt"
        \\}
        \\
        ,
    });

    var cfg = BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();

    var warn_buf: Io.Writer.Allocating = .init(gpa);
    defer warn_buf.deinit();

    var sum1 = try pipeline.buildTarget(io, gpa, .{
        .workspace_root = root,
        .target_labels = &.{"//apps/c:out"},
        .config = &cfg,
        .rule_compiler = rules_compiler.compiler(),
        .max_jobs = 2,
        .warn_writer = &warn_buf.writer,
    });
    defer sum1.deinit();

    try std.testing.expectEqual(@as(usize, 3), sum1.stats.total_actions);
    try std.testing.expectEqual(@as(usize, 3), sum1.stats.executed);
    try std.testing.expectEqual(@as(usize, 0), sum1.stats.cache_hits);
    try std.testing.expectEqual(@as(usize, 1), sum1.materialized_outputs.len);
    try std.testing.expectEqualStrings("apps/c/c.final", sum1.materialized_outputs[0]);

    const out1 = try tmp.dir.readFileAlloc(io, "sindri-out/apps/c/c.final", gpa, .limited(4096));
    defer gpa.free(out1);
    try std.testing.expectEqualStrings("[A:libA]+[B:infraB_v1]+[C:appC]", out1);

    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "sindri-out/libs/ts/a/a.built", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "sindri-out/infra/b/b.built", .{}));

    var sum2 = try pipeline.buildTarget(io, gpa, .{
        .workspace_root = root,
        .target_labels = &.{"//apps/c:out"},
        .config = &cfg,
        .rule_compiler = rules_compiler.compiler(),
        .max_jobs = 2,
        .warn_writer = &warn_buf.writer,
    });
    defer sum2.deinit();

    try std.testing.expectEqual(@as(usize, 3), sum2.stats.total_actions);
    try std.testing.expectEqual(@as(usize, 0), sum2.stats.executed);
    try std.testing.expectEqual(@as(usize, 3), sum2.stats.cache_hits);

    try tmp.dir.writeFile(io, .{ .sub_path = "infra/b/src/b.txt", .data = "infraB_v2" });

    var sum3 = try pipeline.buildTarget(io, gpa, .{
        .workspace_root = root,
        .target_labels = &.{"//apps/c:out"},
        .config = &cfg,
        .rule_compiler = rules_compiler.compiler(),
        .max_jobs = 2,
        .warn_writer = &warn_buf.writer,
    });
    defer sum3.deinit();

    try std.testing.expectEqual(@as(usize, 3), sum3.stats.total_actions);
    try std.testing.expectEqual(@as(usize, 2), sum3.stats.executed);
    try std.testing.expectEqual(@as(usize, 1), sum3.stats.cache_hits);

    const out3 = try tmp.dir.readFileAlloc(io, "sindri-out/apps/c/c.final", gpa, .limited(4096));
    defer gpa.free(out3);
    try std.testing.expectEqualStrings("[A:libA]+[B:infraB_v2]+[C:appC]", out3);

    var diag = pipeline.Diagnostic.init(gpa);
    defer diag.deinit();
    try std.testing.expectError(error.ActionFailed, pipeline.buildTarget(io, gpa, .{
        .workspace_root = root,
        .target_labels = &.{"//apps/c:sneaky"},
        .config = &cfg,
        .rule_compiler = rules_compiler.compiler(),
        .max_jobs = 1,
        .diagnostic = &diag,
        .warn_writer = &warn_buf.writer,
    }));
    const report = diag.get().?;
    try std.testing.expect(std.mem.startsWith(u8, report, "action //apps/c:sneaky#0 failed (exit code 1)\n"));
    try std.testing.expect(std.mem.find(u8, report, "cat undeclared_secret.txt > apps/c/leaked.txt") != null);
    try std.testing.expect(std.mem.find(u8, report, "  stderr:\n    cat: undeclared_secret.txt:") != null);

    try std.testing.expect(std.mem.find(u8, report, ".sindri/logs/apps_c+sneaky=0.log") != null);
    const log = try tmp.dir.readFileAlloc(io, ".sindri/logs/apps_c+sneaky=0.log", gpa, .limited(64 * 1024));
    defer gpa.free(log);
    try std.testing.expect(std.mem.find(u8, log, "cat: undeclared_secret.txt:") != null);
}

test "sindri run kills a run target at its rule's WORKSPACE.kdl timeout and names it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    try tmp.dir.writeFile(io, .{
        .sub_path = "WORKSPACE.kdl",
        .data =
        \\workspace "timeout-fixture"
        \\rules_dir "rules"
        \\timeout "1h" {
        \\    rule "stack_run" "1s"
        \\}
        \\
        ,
    });
    try wat_fixture.writeStubRules(io, tmp.dir, "rules");
    var rules_compiler: wat_fixture.TemplateCompiler = .{};
    try tmp.dir.createDirPath(io, "stacks/demo");
    try tmp.dir.writeFile(io, .{
        .sub_path = "stacks/demo/BUILD.kdl",
        .data =
        \\stack_run "hang" {
        \\    srcs "hang.sh"
        \\    entrypoint "/bin/sh" "stacks/demo/hang.sh"
        \\    pass_through_env "PATH" "HOME"
        \\}
        \\
        ,
    });

    try tmp.dir.writeFile(io, .{ .sub_path = "stacks/demo/hang.sh", .data = "sleep 300\n" });

    var host_env = std.process.Environ.Map.init(gpa);
    defer host_env.deinit();
    var cfg = BuildConfig.init(gpa, "macos", "aarch64");
    defer cfg.deinit();
    var warn_buf: Io.Writer.Allocating = .init(gpa);
    defer warn_buf.deinit();
    var diag = @import("../diagnostic/diagnostic.zig").Diagnostic.init(gpa);
    defer diag.deinit();

    try std.testing.expectError(error.RunTimedOut, pipeline.runTarget(io, gpa, .{
        .workspace_root = root,
        .target_labels = &.{"//stacks/demo:hang"},
        .config = &cfg,
        .rule_compiler = rules_compiler.compiler(),
        .host_env = &host_env,
        .warn_writer = &warn_buf.writer,
        .diagnostic = &diag,
        .capture_output = true,
    }));
    try std.testing.expect(std.mem.startsWith(u8, diag.get().?, "run target //stacks/demo:hang timed out after 1s"));
}

test "sindri run //stacks/demo:deploy builds apps/ and infra/ hermetically and passes only allowlisted env" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    try tmp.dir.writeFile(io, .{
        .sub_path = "WORKSPACE.kdl",
        .data =
        \\workspace "stacks-fixture"
        \\rules_dir "rules"
        \\visibility {
        \\    allow_deps from="libs/**" to="libs/**"
        \\    allow_deps from="apps/**" to="libs/**"
        \\    allow_deps from="infra/**" to="infra/**" "libs/**"
        \\    allow_deps from="stacks/**" to="infra/**" "apps/**" "libs/**"
        \\}
        \\
        ,
    });

    try wat_fixture.writeStubRules(io, tmp.dir, "rules");
    var rules_compiler: wat_fixture.TemplateCompiler = .{};

    try tmp.dir.createDirPath(io, "apps/svc/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "apps/svc/src/version.txt", .data = "v1.2.3" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "apps/svc/BUILD.kdl",
        .data =
        \\genrule "bin" {
        \\    srcs "src/version.txt"
        \\    outs "svc.bin"
        \\    cmd "printf 'SVC=%s' \"$(cat apps/svc/src/version.txt)\" > apps/svc/svc.bin"
        \\}
        \\
        ,
    });

    try tmp.dir.createDirPath(io, "infra/vpc/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "infra/vpc/src/cidr.txt", .data = "10.0.0.0/16" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "infra/vpc/BUILD.kdl",
        .data =
        \\genrule "mod" {
        \\    srcs "src/cidr.txt"
        \\    outs "vpc.json"
        \\    cmd "printf '{\"cidr\":\"%s\"}' \"$(cat infra/vpc/src/cidr.txt)\" > infra/vpc/vpc.json"
        \\}
        \\
        ,
    });

    try tmp.dir.createDirPath(io, "stacks/demo");
    try tmp.dir.writeFile(io, .{
        .sub_path = "stacks/demo/deploy.sh",
        .data =
        \\#!/bin/sh
        \\set -e
        \\printf 'ARGS=%s|SVC=%s|VPC=%s|PULUMI=%s|AWS_KEY=%s|AWS_REG=%s|BLOCKED=%s' \
        \\  "$*" \
        \\  "$(cat apps/svc/svc.bin)" \
        \\  "$(cat infra/vpc/vpc.json)" \
        \\  "${PULUMI_ACCESS_TOKEN:-unset}" \
        \\  "${AWS_ACCESS_KEY_ID:-unset}" \
        \\  "${AWS_REGION:-unset}" \
        \\  "${SECRET_HOST_VAR:-unset}"
        \\
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "stacks/demo/BUILD.kdl",
        .data =
        \\stack_run "deploy" {
        \\    srcs "deploy.sh"
        \\    deps "//apps/svc:bin" "//infra/vpc:mod"
        \\    entrypoint "/bin/sh" "stacks/demo/deploy.sh"
        \\    pass_through_env "PATH" "PULUMI_ACCESS_TOKEN" "AWS_*"
        \\}
        \\
        ,
    });

    var host_env = std.process.Environ.Map.init(gpa);
    defer host_env.deinit();
    try host_env.put("PATH", "/usr/bin:/bin");
    try host_env.put("PULUMI_ACCESS_TOKEN", "pul-live-token");
    try host_env.put("AWS_ACCESS_KEY_ID", "AKIAEXAMPLE");
    try host_env.put("AWS_REGION", "us-west-2");
    try host_env.put("SECRET_HOST_VAR", "must-not-pass");

    var cfg = BuildConfig.init(gpa, "macos", "aarch64");
    defer cfg.deinit();

    var warn_buf: Io.Writer.Allocating = .init(gpa);
    defer warn_buf.deinit();

    var run1 = try pipeline.runTarget(io, gpa, .{
        .workspace_root = root,
        .target_labels = &.{"//stacks/demo:deploy"},
        .config = &cfg,
        .rule_compiler = rules_compiler.compiler(),
        .extra_args = &.{ "preview", "--diff" },
        .host_env = &host_env,
        .max_jobs = 2,
        .warn_writer = &warn_buf.writer,
        .capture_output = true,
    });
    defer run1.deinit();

    try std.testing.expectEqual(@as(i32, 0), run1.exit_code);
    try std.testing.expectEqual(@as(usize, 2), run1.build_stats.total_actions);
    try std.testing.expectEqual(@as(usize, 2), run1.build_stats.executed);
    try std.testing.expectEqual(@as(usize, 0), run1.build_stats.cache_hits);
    try std.testing.expectEqualStrings(
        "ARGS=preview --diff|SVC=SVC=v1.2.3|VPC={\"cidr\":\"10.0.0.0/16\"}|PULUMI=pul-live-token|AWS_KEY=AKIAEXAMPLE|AWS_REG=us-west-2|BLOCKED=unset",
        run1.results[0].stdout,
    );

    var run2 = try pipeline.runTarget(io, gpa, .{
        .workspace_root = root,
        .target_labels = &.{"//stacks/demo:deploy"},
        .config = &cfg,
        .rule_compiler = rules_compiler.compiler(),
        .extra_args = &.{"up"},
        .host_env = &host_env,
        .max_jobs = 2,
        .warn_writer = &warn_buf.writer,
        .capture_output = true,
    });
    defer run2.deinit();

    try std.testing.expectEqual(@as(i32, 0), run2.exit_code);
    try std.testing.expectEqual(@as(usize, 0), run2.build_stats.executed);
    try std.testing.expectEqual(@as(usize, 2), run2.build_stats.cache_hits);
    try std.testing.expectEqualStrings(
        "ARGS=up|SVC=SVC=v1.2.3|VPC={\"cidr\":\"10.0.0.0/16\"}|PULUMI=pul-live-token|AWS_KEY=AKIAEXAMPLE|AWS_REG=us-west-2|BLOCKED=unset",
        run2.results[0].stdout,
    );
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,

    fn init(io: Io, gpa: std.mem.Allocator, workspace_kdl: []const u8, build_kdl: []const u8) !Fixture {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "WORKSPACE.kdl", .data = workspace_kdl });
        try tmp.dir.createDirPath(io, "pkg");
        try tmp.dir.writeFile(io, .{ .sub_path = "pkg/BUILD.kdl", .data = build_kdl });
        try wat_fixture.writeRuleProtocol(io, tmp.dir, "rules");
        return .{ .tmp = tmp, .root = try tmp.dir.realPathFileAlloc(io, ".", gpa) };
    }

    fn deinit(self: *Fixture, gpa: std.mem.Allocator) void {
        externals_mod.deleteTreeForce(std.testing.io, self.tmp.dir, ".sindri/" ++ toolchains_mod.store_dir);
        gpa.free(self.root);
        self.tmp.cleanup();
    }

    fn writeRule(self: *Fixture, io: Io, name: []const u8, template: []const u8) !void {
        var buf: [256]u8 = undefined;
        const path = try std.fmt.bufPrint(&buf, "rules/{s}.zig", .{name});
        const src = try wat_fixture.withMatchingDeclaration(std.testing.allocator, template);
        defer std.testing.allocator.free(src);
        try self.tmp.dir.writeFile(io, .{ .sub_path = path, .data = src });
    }

    fn expectBuildError(self: *Fixture, io: Io, gpa: std.mem.Allocator, label: []const u8, expected: anyerror, diag: *pipeline.Diagnostic) !void {
        var cfg = BuildConfig.init(gpa, "linux", "x86_64");
        defer cfg.deinit();
        var compiler: wat_fixture.TemplateCompiler = .{};
        try std.testing.expectError(expected, pipeline.buildTarget(io, gpa, .{
            .workspace_root = self.root,
            .target_labels = &.{label},
            .config = &cfg,
            .rule_compiler = compiler.compiler(),
            .diagnostic = diag,
        }));
    }
};

test "unknown rule is a hard error naming the rule and the directory searched" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx = try Fixture.init(io, gpa, "workspace \"w\"\nrules_dir \"rules\"\n", "mystery_rule \"x\" {\n    srcs\n}\n");
    defer fx.deinit(gpa);
    try fx.writeRule(io, "genrule", wat_fixture.genrule_template);

    var diag = pipeline.Diagnostic.init(gpa);
    defer diag.deinit();
    try fx.expectBuildError(io, gpa, "//pkg:x", error.UnknownRule, &diag);
    try std.testing.expectEqualStrings(
        "no rule 'mystery_rule' for target //pkg:x: rules/mystery_rule.zig not found (rules_dir from WORKSPACE.kdl: rules)",
        diag.get().?,
    );
}

test "a source that resolves outside the workspace fails the build, naming it and its target, and never reaches the CAS" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var host = std.testing.tmpDir(.{});
    defer host.cleanup();
    try host.dir.writeFile(io, .{ .sub_path = "secret.txt", .data = "host secret" });
    const host_root = try host.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(host_root);
    const host_file = try std.fmt.allocPrint(gpa, "{s}/secret.txt", .{host_root});
    defer gpa.free(host_file);

    var fx = try Fixture.init(io, gpa, "workspace \"w\"\nrules_dir \"rules\"\n",
        \\genrule "link" {
        \\    srcs "leak.txt"
        \\}
        \\genrule "dir" {
        \\    srcs "host/secret.txt"
        \\}
        \\genrule "dots" {
        \\    srcs "../../secret.txt"
        \\}
        \\
    );
    defer fx.deinit(gpa);
    try fx.writeRule(io, "genrule", wat_fixture.genrule_template);
    try fx.tmp.dir.symLink(io, host_file, "pkg/leak.txt", .{});
    try fx.tmp.dir.symLink(io, host_root, "pkg/host", .{ .is_directory = true });

    var diag = pipeline.Diagnostic.init(gpa);
    defer diag.deinit();
    for ([_][2][]const u8{
        .{ "//pkg:link", "source file pkg/leak.txt of //pkg:link is outside the workspace" },
        .{ "//pkg:dir", "source file pkg/host/secret.txt of //pkg:dir is outside the workspace" },
        .{ "//pkg:dots", "source file pkg/../../secret.txt of //pkg:dots is outside the workspace" },
    }) |case| {
        try fx.expectBuildError(io, gpa, case[0], error.SourceOutsideWorkspace, &diag);
        try std.testing.expectEqualStrings(case[1], diag.get().?);
    }

    var cas = try @import("../cas/local_cas.zig").LocalCas.init(io, gpa, fx.root);
    defer cas.deinit(io);
    try std.testing.expect(!cas.contains(io, @import("../cas/digest.zig").Digest.fromBytes("host secret")));
}

test "rules declaring another protocol fail the build before any rule is read, naming both versions" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx = try Fixture.init(io, gpa, "workspace \"w\"\nrules_dir \"rules\"\n", "genrule \"x\" {\n    srcs\n}\n");
    defer fx.deinit(gpa);
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "rules/sindri-rule/src/protocol.zig", .data = "pub const protocol_version = 6;\n" });

    var diag = pipeline.Diagnostic.init(gpa);
    defer diag.deinit();
    try fx.expectBuildError(io, gpa, "//pkg:x", error.UnsupportedRuleProtocol, &diag);
    try std.testing.expectEqualStrings("rules at rules speak rule protocol 6; this Sindri speaks 5: update Sindri, or pin rules for protocol 5", diag.get().?);
}

test "rules without a protocol declaration fail the build, naming the file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx = try Fixture.init(io, gpa, "workspace \"w\"\nrules_dir \"rules\"\n", "genrule \"x\" {\n    srcs\n}\n");
    defer fx.deinit(gpa);
    try fx.writeRule(io, "genrule", wat_fixture.genrule_template);
    try fx.tmp.dir.deleteFile(io, "rules/sindri-rule/src/protocol.zig");

    var diag = pipeline.Diagnostic.init(gpa);
    defer diag.deinit();
    try fx.expectBuildError(io, gpa, "//pkg:x", error.MissingRuleProtocol, &diag);
    try std.testing.expect(std.mem.startsWith(u8, diag.get().?, "rules at rules declare no rule protocol: rules/sindri-rule/src/protocol.zig not found"));
}

const OutsideRulesFixture = struct {
    tmp: std.testing.TmpDir,
    tmp_root: [:0]u8,
    ws_root: []u8,
    compiler: wat_fixture.TemplateCompiler = .{},

    fn init(io: Io, gpa: std.mem.Allocator) !OutsideRulesFixture {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io, "ws/pkg");
        try tmp.dir.writeFile(io, .{
            .sub_path = "ws/pkg/BUILD.kdl",
            .data =
            \\genrule "x" {
            \\    srcs
            \\    outs "out.txt"
            \\    cmd "printf '%s' \"$PATH\" > pkg/out.txt"
            \\}
            \\mystery_rule "y" {
            \\    srcs
            \\}
            \\
            ,
        });
        const tmp_root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        errdefer gpa.free(tmp_root);
        const ws_root = try Io.Dir.path.join(gpa, &.{ tmp_root, "ws" });
        return .{ .tmp = tmp, .tmp_root = tmp_root, .ws_root = ws_root };
    }

    fn deinit(self: *OutsideRulesFixture, gpa: std.mem.Allocator) void {
        gpa.free(self.ws_root);
        gpa.free(self.tmp_root);
        self.tmp.cleanup();
    }

    fn writeGenrule(self: *OutsideRulesFixture, io: Io, gpa: std.mem.Allocator, dir: []const u8, path_env: []const u8) !void {
        const template = try std.mem.replaceOwned(u8, gpa, wat_fixture.genrule_template, "/usr/bin:/bin", path_env);
        defer gpa.free(template);
        const src = try wat_fixture.withMatchingDeclaration(gpa, template);
        defer gpa.free(src);
        try wat_fixture.writeRuleProtocol(io, self.tmp.dir, dir);
        var buf: [64]u8 = undefined;
        try self.tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&buf, "{s}/genrule.zig", .{dir}), .data = src });
    }

    fn setRulesDir(self: *OutsideRulesFixture, io: Io, gpa: std.mem.Allocator, rules_dir: []const u8) !void {
        const kdl = try std.fmt.allocPrint(gpa, "workspace \"w\"\nrules_dir \"{s}\"\n", .{rules_dir});
        defer gpa.free(kdl);
        try self.tmp.dir.writeFile(io, .{ .sub_path = "ws/WORKSPACE.kdl", .data = kdl });
    }

    fn build(self: *OutsideRulesFixture, io: Io, gpa: std.mem.Allocator, label: []const u8, diag: ?*pipeline.Diagnostic) !pipeline.BuildSummary {
        var cfg = BuildConfig.init(gpa, "linux", "x86_64");
        defer cfg.deinit();
        var warn_buf: Io.Writer.Allocating = .init(gpa);
        defer warn_buf.deinit();
        return pipeline.buildTarget(io, gpa, .{
            .workspace_root = self.ws_root,
            .target_labels = &.{label},
            .config = &cfg,
            .rule_compiler = self.compiler.compiler(),
            .diagnostic = diag,
            .warn_writer = &warn_buf.writer,
        });
    }

    fn expectBuild(self: *OutsideRulesFixture, io: Io, gpa: std.mem.Allocator, compiles: usize, eval_hits: usize, out: []const u8) !void {
        const before = self.compiler.compiles;
        var sum = try self.build(io, gpa, "//pkg:x", null);
        defer sum.deinit();
        try std.testing.expectEqual(compiles, self.compiler.compiles - before);
        try std.testing.expectEqual(compiles, sum.rule_stats.compile_misses);
        try std.testing.expectEqual(eval_hits, sum.rule_stats.eval_hits);
        const got = try self.tmp.dir.readFileAlloc(io, "ws/sindri-out/pkg/out.txt", gpa, .limited(4096));
        defer gpa.free(got);
        try std.testing.expectEqualStrings(out, got);
    }
};

test "rules_dir outside the workspace (`..` or absolute) builds, and rule caches key on contents, not paths" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx = try OutsideRulesFixture.init(io, gpa);
    defer fx.deinit(gpa);
    try fx.writeGenrule(io, gpa, "rules_a", "/usr/bin:/bin");
    try fx.writeGenrule(io, gpa, "rules_b", "/bin:/usr/bin");

    try fx.setRulesDir(io, gpa, "../rules_a/");
    try fx.expectBuild(io, gpa, 1, 0, "/usr/bin:/bin");

    try fx.expectBuild(io, gpa, 0, 1, "/usr/bin:/bin");

    const abs_a = try Io.Dir.path.join(gpa, &.{ fx.tmp_root, "rules_a" });
    defer gpa.free(abs_a);
    try fx.setRulesDir(io, gpa, abs_a);
    try fx.expectBuild(io, gpa, 0, 1, "/usr/bin:/bin");

    try fx.setRulesDir(io, gpa, "../rules_b");
    try fx.expectBuild(io, gpa, 1, 0, "/bin:/usr/bin");

    try fx.writeGenrule(io, gpa, "rules_b", "/bin");
    try fx.expectBuild(io, gpa, 1, 0, "/bin");

    var diag = pipeline.Diagnostic.init(gpa);
    defer diag.deinit();
    try std.testing.expectError(error.UnknownRule, fx.build(io, gpa, "//pkg:y", &diag));
    const expected = try std.fmt.allocPrint(
        gpa,
        "no rule 'mystery_rule' for target //pkg:y: {s}/rules_b/mystery_rule.zig not found (rules_dir from WORKSPACE.kdl: ../rules_b)",
        .{fx.tmp_root},
    );
    defer gpa.free(expected);
    try std.testing.expectEqualStrings(expected, diag.get().?);
}

test "evaluating a target without rules_dir in WORKSPACE.kdl tells the user to add it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx = try Fixture.init(io, gpa, "workspace \"w\"\n", "genrule \"x\" {\n    srcs\n}\n");
    defer fx.deinit(gpa);

    var diag = pipeline.Diagnostic.init(gpa);
    defer diag.deinit();
    try fx.expectBuildError(io, gpa, "//pkg:x", error.MissingRulesDir, &diag);
    try std.testing.expect(std.mem.find(u8, diag.get().?, "rules_dir") != null);
    try std.testing.expect(std.mem.find(u8, diag.get().?, "WORKSPACE.kdl") != null);
}

test "a rule's error output and a rule crash fail the build with the rule's message" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx = try Fixture.init(io, gpa, "workspace \"w\"\nrules_dir \"rules\"\n",
        \\reports_error "a" {
        \\    srcs
        \\}
        \\crashes "b" {
        \\    srcs
        \\}
        \\
    );
    defer fx.deinit(gpa);
    try fx.writeRule(io, "reports_error", "{\"error\":\"attr 'cmd' is required\"}");
    try fx.writeRule(io, "crashes", "crash list index out of bounds");

    var diag = pipeline.Diagnostic.init(gpa);
    defer diag.deinit();
    try fx.expectBuildError(io, gpa, "//pkg:a", error.RuleFailed, &diag);
    try std.testing.expectEqualStrings("rule 'reports_error' failed for //pkg:a: attr 'cmd' is required", diag.get().?);

    try fx.expectBuildError(io, gpa, "//pkg:b", error.RuleFailed, &diag);
    try std.testing.expectEqualStrings("rule 'crashes' failed for //pkg:b: list index out of bounds", diag.get().?);
}

test "a rule result that disagrees with the rule's provider declaration fails, naming the provider" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx = try Fixture.init(io, gpa, "workspace \"w\"\nrules_dir \"rules\"\n", "claims_test \"a\" {\n    srcs\n}\nundeclared \"b\" {\n    srcs\n}\nsilent \"c\" {\n    srcs\n}\n");
    defer fx.deinit(gpa);
    const result = "{\"depsets\":[],\"actions\":[],\"run_spec\":null,\"providers\":[{\"name\":\"ExecutableInfo\",\"fields\":[]}]}";
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "rules/claims_test.zig", .data = "pub const declared_providers = .{\"ExecutableInfo\", \"TestInfo\"};\n" ++ result });
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "rules/undeclared.zig", .data = "pub const declared_providers = .{};\n" ++ result });
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "rules/silent.zig", .data = result });

    var diag = pipeline.Diagnostic.init(gpa);
    defer diag.deinit();
    try fx.expectBuildError(io, gpa, "//pkg:a", error.InvalidRuleOutput, &diag);
    try std.testing.expectEqualStrings("rule 'claims_test' for //pkg:a: its result lacks provider TestInfo, which the rule's `declared_providers` lists", diag.get().?);
    try fx.expectBuildError(io, gpa, "//pkg:b", error.InvalidRuleOutput, &diag);
    try std.testing.expectEqualStrings("rule 'undeclared' for //pkg:b: its result carries provider ExecutableInfo, which the rule's `declared_providers` does not list", diag.get().?);
    try fx.expectBuildError(io, gpa, "//pkg:c", error.InvalidRuleDeclaration, &diag);
    try std.testing.expect(std.mem.startsWith(u8, diag.get().?, "rule 'silent' (rules/silent.zig) must declare its providers"));
}

test "a rule requesting an undeclared external fails with a diagnostic naming it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx = try Fixture.init(io, gpa, "workspace \"w\"\nrules_dir \"rules\"\n", "needs_tool \"x\" {\n    srcs\n}\n");
    defer fx.deinit(gpa);
    try fx.writeRule(io, "needs_tool", "{\"depsets\":[],\"actions\":[],\"run_spec\":null,\"providers\":[],\"externals\":[\"missing_tool\"]}");

    var diag = pipeline.Diagnostic.init(gpa);
    defer diag.deinit();
    try fx.expectBuildError(io, gpa, "//pkg:x", error.UnknownExternal, &diag);
    try std.testing.expect(std.mem.find(u8, diag.get().?, "'missing_tool'") != null);
    try std.testing.expect(std.mem.find(u8, diag.get().?, "//pkg:x") != null);
}

test "sindri run: rule sees the externals table and its requested http_archive is extracted before running" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    try tmp.dir.createDirPath(io, "payload/bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "payload/bin/tool", .data = "TOOL-PAYLOAD" });
    const payload_abs = try Io.Dir.path.join(gpa, &.{ root, "payload" });
    defer gpa.free(payload_abs);
    const archive_abs = try Io.Dir.path.join(gpa, &.{ root, "tool.tar.gz" });
    defer gpa.free(archive_abs);
    const tar = try std.process.run(gpa, io, .{ .argv = &.{ "tar", "-czf", archive_abs, "-C", payload_abs, "bin" } });
    gpa.free(tar.stdout);
    gpa.free(tar.stderr);
    try std.testing.expect(tar.term.success());
    const archive = try tmp.dir.readFileAlloc(io, "tool.tar.gz", gpa, .unlimited);
    defer gpa.free(archive);
    const hex = blk: {
        var cas = try @import("../cas/local_cas.zig").LocalCas.init(io, gpa, root);
        defer cas.deinit(io);
        break :blk (try cas.putBytes(io, archive)).toHex();
    };

    const ws_src = try std.fmt.allocPrint(gpa,
        \\workspace "externals-fixture"
        \\rules_dir "rules"
        \\external {{
        \\    http_archive "tool_a" {{
        \\        url "http://127.0.0.1:1/unreachable.tar.gz"
        \\        sha256 "{s}"
        \\    }}
        \\}}
        \\
    , .{&hex});
    defer gpa.free(ws_src);
    try tmp.dir.writeFile(io, .{ .sub_path = "WORKSPACE.kdl", .data = ws_src });
    try tmp.dir.createDirPath(io, "pkg");
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/BUILD.kdl", .data = "uses_tool \"x\" {\n    srcs\n}\n" });
    try wat_fixture.writeRuleProtocol(io, tmp.dir, "rules");
    try tmp.dir.writeFile(io, .{
        .sub_path = "rules/uses_tool.zig",
        .data = "pub const declared_providers = .{};\n{\"depsets\":[{\"direct\":[],\"generated\":[],\"transitive\":[]}],\"actions\":[]," ++
            "\"run_spec\":{\"entrypoint\":[\"/bin/sh\",\"-c\",\"cat \\\"$SINDRI_WORKSPACE_ROOT/$0/bin/tool\\\"\",\x01\"tool_a\":\x02]," ++
            "\"pass_through_env\":[],\"input_depset\":0},\"providers\":[],\"externals\":[\"tool_a\"]}",
    });

    var host_env = std.process.Environ.Map.init(gpa);
    defer host_env.deinit();
    var cfg = BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    var compiler: wat_fixture.TemplateCompiler = .{};
    var run = try pipeline.runTarget(io, gpa, .{
        .workspace_root = root,
        .target_labels = &.{"//pkg:x"},
        .config = &cfg,
        .host_env = &host_env,
        .rule_compiler = compiler.compiler(),
        .capture_output = true,
    });
    defer run.deinit();
    try std.testing.expectEqual(@as(i32, 0), run.exit_code);
    try std.testing.expectEqualStrings("TOOL-PAYLOAD", run.results[0].stdout);
}

const graph_mod = @import("graph.zig");

const MultiFixture = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    warn: Io.Writer.Allocating,

    fn init(io: Io, gpa: std.mem.Allocator) !MultiFixture {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        const d = tmp.dir;
        try d.writeFile(io, .{ .sub_path = "WORKSPACE.kdl", .data =
            \\workspace "multi"
            \\rules_dir "rules"
            \\visibility {
            \\    allow_deps from="libs/**" to="libs/**"
            \\    allow_deps from="apps/**" to="libs/**"
            \\}
            \\
        });
        try wat_fixture.writeStubRules(io, d, "rules");

        try d.createDirPath(io, "libs/shared");
        try d.writeFile(io, .{ .sub_path = "libs/shared/s.txt", .data = "S" });
        try d.writeFile(io, .{ .sub_path = "libs/shared/BUILD.kdl", .data =
            \\genrule "lib" {
            \\    srcs "s.txt"
            \\    outs "s.built"
            \\    cmd "printf '[%s]' \"$(cat libs/shared/s.txt)\" > libs/shared/s.built"
            \\}
            \\
        });
        inline for (.{ "x", "y" }) |n| {
            try d.createDirPath(io, "apps/" ++ n);
            try d.writeFile(io, .{ .sub_path = "apps/" ++ n ++ "/BUILD.kdl", .data =
                \\genrule "out" {
                \\    srcs
                \\    deps "//libs/shared:lib"
                \\    outs "
            ++ n ++
                \\.out"
                \\    cmd "printf '%s+
            ++ n ++
                \\' \"$(cat libs/shared/s.built)\" > apps/
            ++ n ++ "/" ++ n ++
                \\.out"
                \\}
                \\
            });
        }
        const scripts = .{
            .{ "a", "printf 'A:%s' \"$*\"" },
            .{ "b", "printf 'B:%s' \"$*\"; exit 3" },
            .{ "c", "printf 'C:%s' \"$*\"" },
            .{ "m", "touch \"$SINDRI_WORKSPACE_ROOT/marker\"" },
        };
        inline for (scripts) |sc| {
            try d.createDirPath(io, "stacks/" ++ sc[0]);
            try d.writeFile(io, .{ .sub_path = "stacks/" ++ sc[0] ++ "/run.sh", .data = sc[1] ++ "\n" });
            try d.writeFile(io, .{ .sub_path = "stacks/" ++ sc[0] ++ "/BUILD.kdl", .data =
                \\stack_run "run" {
                \\    srcs "run.sh"
                \\    entrypoint "/bin/sh" "stacks/
            ++ sc[0] ++
                \\/run.sh"
                \\    pass_through_env "PATH" "LANG"
                \\}
                \\
            });
        }
        return .{ .tmp = tmp, .root = try d.realPathFileAlloc(io, ".", gpa), .warn = .init(gpa) };
    }

    fn deinit(self: *MultiFixture, gpa: std.mem.Allocator) void {
        self.warn.deinit();
        gpa.free(self.root);
        self.tmp.cleanup();
    }
};

test "building two roots in one invocation schedules once and materializes both outputs" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx = try MultiFixture.init(io, gpa);
    defer fx.deinit(gpa);
    var cfg = BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    var compiler: wat_fixture.TemplateCompiler = .{};

    var sum = try pipeline.buildTarget(io, gpa, .{
        .workspace_root = fx.root,
        .target_labels = &.{ "//apps/y:out", "//apps/x:out", "//apps/y:out" },
        .config = &cfg,
        .rule_compiler = compiler.compiler(),
        .warn_writer = &fx.warn.writer,
        .max_jobs = 2,
    });
    defer sum.deinit();

    try std.testing.expectEqual(@as(usize, 2), sum.root_labels.len);
    try std.testing.expectEqualStrings("//apps/x:out", sum.root_labels[0]);
    try std.testing.expectEqualStrings("//apps/y:out", sum.root_labels[1]);
    try std.testing.expectEqual(@as(usize, 3), sum.stats.total_actions);
    try std.testing.expectEqual(@as(usize, 3), sum.stats.executed);
    try std.testing.expectEqual(@as(usize, 2), sum.materialized_outputs.len);
    try std.testing.expectEqualStrings("apps/x/x.out", sum.materialized_outputs[0]);
    try std.testing.expectEqualStrings("apps/y/y.out", sum.materialized_outputs[1]);

    const x = try fx.tmp.dir.readFileAlloc(io, "sindri-out/apps/x/x.out", gpa, .limited(4096));
    defer gpa.free(x);
    try std.testing.expectEqualStrings("[S]+x", x);
    const y = try fx.tmp.dir.readFileAlloc(io, "sindri-out/apps/y/y.out", gpa, .limited(4096));
    defer gpa.free(y);
    try std.testing.expectEqualStrings("[S]+y", y);
    try std.testing.expectError(error.FileNotFound, fx.tmp.dir.statFile(io, "sindri-out/libs/shared/s.built", .{}));

    try std.testing.expectError(error.NoTargets, pipeline.buildTarget(io, gpa, .{
        .workspace_root = fx.root,
        .target_labels = &.{},
        .config = &cfg,
        .rule_compiler = compiler.compiler(),
        .warn_writer = &fx.warn.writer,
    }));
}

test "running several roots runs each in sorted order with the same args and fails fast" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx = try MultiFixture.init(io, gpa);
    defer fx.deinit(gpa);
    var cfg = BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    var compiler: wat_fixture.TemplateCompiler = .{};
    var host_env = std.process.Environ.Map.init(gpa);
    defer host_env.deinit();
    try host_env.put("PATH", "/usr/bin:/bin");

    var ok = try pipeline.runTarget(io, gpa, .{
        .workspace_root = fx.root,
        .target_labels = &.{ "//stacks/c:run", "//stacks/a:run" },
        .config = &cfg,
        .rule_compiler = compiler.compiler(),
        .warn_writer = &fx.warn.writer,
        .extra_args = &.{ "go", "now" },
        .host_env = &host_env,
        .capture_output = true,
    });
    defer ok.deinit();
    try std.testing.expectEqual(@as(i32, 0), ok.exit_code);
    try std.testing.expectEqual(@as(usize, 2), ok.results.len);
    try std.testing.expectEqualStrings("//stacks/a:run", ok.results[0].label);
    try std.testing.expectEqualStrings("A:go now", ok.results[0].stdout);
    try std.testing.expectEqualStrings("//stacks/c:run", ok.results[1].label);
    try std.testing.expectEqualStrings("C:go now", ok.results[1].stdout);

    var failed = try pipeline.runTarget(io, gpa, .{
        .workspace_root = fx.root,
        .target_labels = &.{ "//stacks/c:run", "//stacks/b:run", "//stacks/a:run" },
        .config = &cfg,
        .rule_compiler = compiler.compiler(),
        .warn_writer = &fx.warn.writer,
        .host_env = &host_env,
        .capture_output = true,
    });
    defer failed.deinit();
    try std.testing.expectEqual(@as(i32, 3), failed.exit_code);
    try std.testing.expectEqual(@as(usize, 3), failed.root_labels.len);
    try std.testing.expectEqual(@as(usize, 2), failed.results.len);
    try std.testing.expectEqualStrings("A:", failed.results[0].stdout);
    try std.testing.expectEqual(@as(i32, 0), failed.results[0].exit_code);
    try std.testing.expectEqualStrings("//stacks/b:run", failed.results[1].label);
    try std.testing.expectEqual(@as(i32, 3), failed.results[1].exit_code);
}

test "a non-runnable root among several fails before anything runs and lists every such label" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx = try MultiFixture.init(io, gpa);
    defer fx.deinit(gpa);
    var cfg = BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    var compiler: wat_fixture.TemplateCompiler = .{};
    var host_env = std.process.Environ.Map.init(gpa);
    defer host_env.deinit();
    var diag = pipeline.Diagnostic.init(gpa);
    defer diag.deinit();

    try std.testing.expectError(error.NotRunnableTarget, pipeline.runTarget(io, gpa, .{
        .workspace_root = fx.root,
        .target_labels = &.{ "//stacks/m:run", "//apps/x:out", "//libs/shared:lib" },
        .config = &cfg,
        .rule_compiler = compiler.compiler(),
        .warn_writer = &fx.warn.writer,
        .host_env = &host_env,
        .capture_output = true,
        .diagnostic = &diag,
    }));
    const msg = diag.get().?;
    try std.testing.expect(std.mem.find(u8, msg, "//apps/x:out") != null);
    try std.testing.expect(std.mem.find(u8, msg, "//libs/shared:lib") != null);
    try std.testing.expect(std.mem.find(u8, msg, "//stacks/m:run") == null);
    try std.testing.expectError(error.FileNotFound, fx.tmp.dir.statFile(io, "marker", .{}));
}

test "retagging a target leaves rule evaluation and actions fully cached; changing attrs does not" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx = try MultiFixture.init(io, gpa);
    defer fx.deinit(gpa);
    var cfg = BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    var compiler: wat_fixture.TemplateCompiler = .{};

    var graph = try graph_mod.loadTargetGraphRoots(io, gpa, fx.root, &.{"//apps/x:out"}, &cfg);
    defer graph.deinit();

    var first = try pipeline.buildTarget(io, gpa, .{
        .workspace_root = fx.root,
        .target_labels = &.{"//apps/x:out"},
        .config = &cfg,
        .preloaded_graph = &graph,
        .rule_compiler = compiler.compiler(),
        .warn_writer = &fx.warn.writer,
    });
    defer first.deinit();
    try std.testing.expectEqual(@as(usize, 2), first.stats.executed);
    try std.testing.expectEqual(@as(usize, 2), first.rule_stats.eval_misses);

    const retagged_targets = try gpa.dupe(pipeline.Target, graph.targets);
    defer gpa.free(retagged_targets);
    for (retagged_targets) |*t| t.tags = &.{ "retagged", "slow" };
    var retagged = graph;
    retagged.targets = retagged_targets;

    var second = try pipeline.buildTarget(io, gpa, .{
        .workspace_root = fx.root,
        .target_labels = &.{"//apps/x:out"},
        .config = &cfg,
        .preloaded_graph = &retagged,
        .rule_compiler = compiler.compiler(),
        .warn_writer = &fx.warn.writer,
    });
    defer second.deinit();
    try std.testing.expectEqual(@as(usize, 0), second.rule_stats.eval_misses);
    try std.testing.expectEqual(@as(usize, 2), second.rule_stats.eval_hits);
    try std.testing.expectEqual(@as(usize, 0), second.stats.executed);
    try std.testing.expectEqual(@as(usize, 2), second.stats.cache_hits);

    const changed_targets = try gpa.dupe(pipeline.Target, graph.targets);
    defer gpa.free(changed_targets);
    var changed_attrs: std.ArrayList(@import("../loader/build_file.zig").AttrEntry) = .empty;
    defer changed_attrs.deinit(gpa);
    for (changed_targets) |*t| {
        if (!std.mem.eql(u8, t.label, "//apps/x:out")) continue;
        try changed_attrs.appendSlice(gpa, t.attrs);
        try changed_attrs.append(gpa, .{ .key = "extra", .value = .{ .string = "v" } });
        t.attrs = changed_attrs.items;
    }
    var changed = graph;
    changed.targets = changed_targets;

    var third = try pipeline.buildTarget(io, gpa, .{
        .workspace_root = fx.root,
        .target_labels = &.{"//apps/x:out"},
        .config = &cfg,
        .preloaded_graph = &changed,
        .rule_compiler = compiler.compiler(),
        .warn_writer = &fx.warn.writer,
    });
    defer third.deinit();
    try std.testing.expectEqual(@as(usize, 1), third.rule_stats.eval_misses);
    try std.testing.expectEqual(@as(usize, 1), third.rule_stats.eval_hits);
}

test "source stat cache: shared sources are persisted once, and an edit keeping size, inode and mtime is still seen" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx = try Fixture.init(io, gpa, "workspace \"w\"\nrules_dir \"rules\"\n",
        \\genrule "a" {
        \\    srcs "s.txt"
        \\    outs "a.out"
        \\    cmd "cat pkg/s.txt > pkg/a.out"
        \\}
        \\genrule "b" {
        \\    srcs "s.txt"
        \\    deps ":a"
        \\    outs "b.out"
        \\    cmd "cat pkg/a.out pkg/s.txt > pkg/b.out"
        \\}
        \\
    );
    defer fx.deinit(gpa);
    try wat_fixture.writeStubRules(io, fx.tmp.dir, "rules");
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "pkg/s.txt", .data = "one\n" });
    const original = try fx.tmp.dir.statFile(io, "pkg/s.txt", .{});

    try io.sleep(.fromMilliseconds(2100), .real);

    var cfg = BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    var compiler: wat_fixture.TemplateCompiler = .{};
    const opts: pipeline.BuildOptions = .{
        .workspace_root = fx.root,
        .target_labels = &.{"//pkg:b"},
        .config = &cfg,
        .rule_compiler = compiler.compiler(),
    };

    var sum1 = try pipeline.buildTarget(io, gpa, opts);
    defer sum1.deinit();
    const out1 = try fx.tmp.dir.readFileAlloc(io, "sindri-out/pkg/b.out", gpa, .limited(4096));
    defer gpa.free(out1);
    try std.testing.expectEqualStrings("one\none\n", out1);

    const cache_bytes = try fx.tmp.dir.readFileAlloc(io, ".sindri/cache/source-stat", gpa, .limited(1 << 20));
    defer gpa.free(cache_bytes);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, cache_bytes, " pkg/s.txt\n"));

    try fx.tmp.dir.writeFile(io, .{ .sub_path = "pkg/s.txt", .data = "two\n" });
    {
        var f = try fx.tmp.dir.openFile(io, "pkg/s.txt", .{ .mode = .read_write });
        defer f.close(io);
        try f.setTimestamps(io, .{ .modify_timestamp = .{ .new = original.mtime } });
    }
    const edited = try fx.tmp.dir.statFile(io, "pkg/s.txt", .{});
    try std.testing.expectEqual(original.size, edited.size);
    try std.testing.expectEqual(original.inode, edited.inode);
    try std.testing.expectEqual(original.mtime.nanoseconds, edited.mtime.nanoseconds);

    var sum2 = try pipeline.buildTarget(io, gpa, opts);
    defer sum2.deinit();
    try std.testing.expectEqual(@as(usize, 2), sum2.stats.executed);
    const out2 = try fx.tmp.dir.readFileAlloc(io, "sindri-out/pkg/b.out", gpa, .limited(4096));
    defer gpa.free(out2);
    try std.testing.expectEqualStrings("two\ntwo\n", out2);
}

test "a rebuild leaves an unchanged sindri-out output in place and restores an edited one" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx = try Fixture.init(io, gpa, "workspace \"w\"\nrules_dir \"rules\"\n",
        \\genrule "a" {
        \\    srcs "s.txt"
        \\    outs "a.out"
        \\    cmd "cat pkg/s.txt > pkg/a.out"
        \\}
        \\
    );
    defer fx.deinit(gpa);
    try wat_fixture.writeStubRules(io, fx.tmp.dir, "rules");
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "pkg/s.txt", .data = "one\n" });

    var cfg = BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    var compiler: wat_fixture.TemplateCompiler = .{};
    const opts: pipeline.BuildOptions = .{
        .workspace_root = fx.root,
        .target_labels = &.{"//pkg:a"},
        .config = &cfg,
        .rule_compiler = compiler.compiler(),
    };

    var first = try pipeline.buildTarget(io, gpa, opts);
    first.deinit();
    const built = try fx.tmp.dir.statFile(io, "sindri-out/pkg/a.out", .{});

    var second = try pipeline.buildTarget(io, gpa, opts);
    second.deinit();
    const kept = try fx.tmp.dir.statFile(io, "sindri-out/pkg/a.out", .{});
    try std.testing.expectEqual(built.inode, kept.inode);
    try std.testing.expectEqual(built.mtime.nanoseconds, kept.mtime.nanoseconds);

    {
        var f = try fx.tmp.dir.openFile(io, "sindri-out/pkg/a.out", .{ .mode = .read_write });
        defer f.close(io);
        try f.writePositionalAll(io, "two\n", 0);
        try f.setTimestamps(io, .{ .modify_timestamp = .{ .new = kept.mtime } });
    }
    var third = try pipeline.buildTarget(io, gpa, opts);
    third.deinit();
    const restored = try fx.tmp.dir.readFileAlloc(io, "sindri-out/pkg/a.out", gpa, .limited(64));
    defer gpa.free(restored);
    try std.testing.expectEqualStrings("one\n", restored);
}

const RunDepsFixture = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    warn: Io.Writer.Allocating,
    host_env: std.process.Environ.Map,

    fn init(io: Io, gpa: std.mem.Allocator) !RunDepsFixture {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        const d = tmp.dir;
        try d.writeFile(io, .{ .sub_path = "WORKSPACE.kdl", .data = "workspace \"run-deps\"\nrules_dir \"rules\"\n" });
        try wat_fixture.writeStubRules(io, d, "rules");
        try d.writeFile(io, .{
            .sub_path = "rules/filegroup.zig",
            .data = "pub const declared_providers = .{\"DefaultInfo\"};\n{\"depsets\":[{\"direct\":\x01\"src_artifact_ids\":\x02,\"generated\":[],\"transitive\":[\x03]}],\"actions\":[],\"run_spec\":null," ++
                "\"providers\":[{\"name\":\"DefaultInfo\",\"fields\":[{\"key\":\"files\",\"value\":{\"type\":\"depset\",\"value\":0}}]}]}",
        });
        try d.createDirPath(io, "libs/grp");
        try d.writeFile(io, .{ .sub_path = "libs/grp/g.txt", .data = "g" });
        try d.writeFile(io, .{ .sub_path = "libs/grp/BUILD.kdl", .data = "filegroup \"files\" {\n    srcs \"g.txt\"\n    deps \"//stacks/c:run\"\n}\n" });

        const stacks = .{
            .{ "a", "A", "    deps \"//libs/grp:files\"\n", "" },
            .{ "b", "B", "    deps \"//stacks/c:run\"\n", "if [ -n \"$FAIL_B\" ]; then exit 5; fi\n" },
            .{ "c", "C", "", "printf '%s' \"$SINDRI_CACHE_DIR\" > \"$SINDRI_WORKSPACE_ROOT/store.txt\"\n" },
            .{ "r", "R", "    deps \"//stacks/b:run\" \"//stacks/a:run\"\n", "" },
        };
        inline for (stacks) |s| {
            try d.createDirPath(io, "stacks/" ++ s[0]);
            try d.writeFile(io, .{
                .sub_path = "stacks/" ++ s[0] ++ "/run.sh",
                .data = "echo " ++ s[1] ++ " >> \"$SINDRI_WORKSPACE_ROOT/run.log\"\nprintf '" ++ s[1] ++ ":%s' \"$*\"\n" ++ s[3],
            });
            try d.writeFile(io, .{
                .sub_path = "stacks/" ++ s[0] ++ "/BUILD.kdl",
                .data = "stack_run \"run\" {\n    srcs \"run.sh\"\n" ++ s[2] ++
                    "    entrypoint \"/bin/sh\" \"stacks/" ++ s[0] ++ "/run.sh\"\n    pass_through_env \"PATH\" \"FAIL_B\"\n}\n",
            });
        }
        var host_env = std.process.Environ.Map.init(gpa);
        errdefer host_env.deinit();
        try host_env.put("PATH", "/usr/bin:/bin");
        return .{ .tmp = tmp, .root = try d.realPathFileAlloc(io, ".", gpa), .warn = .init(gpa), .host_env = host_env };
    }

    fn deinit(self: *RunDepsFixture, gpa: std.mem.Allocator) void {
        self.host_env.deinit();
        self.warn.deinit();
        gpa.free(self.root);
        self.tmp.cleanup();
    }

    fn run(self: *RunDepsFixture, io: Io, gpa: std.mem.Allocator, labels: []const []const u8, args: []const []const u8) !pipeline.RunSummary {
        var cfg = BuildConfig.init(gpa, "linux", "x86_64");
        defer cfg.deinit();
        var compiler: wat_fixture.TemplateCompiler = .{};
        self.tmp.dir.deleteFile(io, "run.log") catch {};
        return pipeline.runTarget(io, gpa, .{
            .workspace_root = self.root,
            .target_labels = labels,
            .config = &cfg,
            .rule_compiler = compiler.compiler(),
            .warn_writer = &self.warn.writer,
            .extra_args = args,
            .host_env = &self.host_env,
            .capture_output = true,
        });
    }

    fn log(self: *RunDepsFixture, io: Io, gpa: std.mem.Allocator) ![]u8 {
        return self.tmp.dir.readFileAlloc(io, "run.log", gpa, .limited(4096));
    }
};

fn expectRunSteps(sum: *const pipeline.RunSummary, expected: []const [2][]const u8) !void {
    try std.testing.expectEqual(expected.len, sum.results.len);
    for (expected, sum.results) |e, r| {
        try std.testing.expectEqualStrings(e[0], r.label);
        try std.testing.expectEqualStrings(e[1], r.stdout);
    }
}

fn expectOneOf(got: []const u8, allowed: []const []const u8) !void {
    for (allowed) |want| if (std.mem.eql(u8, got, want)) return;
    std.debug.print("unexpected: {s}\n", .{got});
    return error.TestUnexpectedResult;
}

test "sindri run runs runnable dependencies once, each after its own dependencies, reports in run order, and passes args only to the root" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx = try RunDepsFixture.init(io, gpa);
    defer fx.deinit(gpa);

    for (0..2) |_| {
        var sum = try fx.run(io, gpa, &.{"//stacks/r:run"}, &.{ "go", "now" });
        defer sum.deinit();
        try std.testing.expectEqual(@as(i32, 0), sum.exit_code);
        try expectRunSteps(&sum, &.{
            .{ "//stacks/c:run", "C:" },
            .{ "//stacks/a:run", "A:" },
            .{ "//stacks/b:run", "B:" },
            .{ "//stacks/r:run", "R:go now" },
        });
        const log = try fx.log(io, gpa);
        defer gpa.free(log);
        try expectOneOf(log, &.{ "C\nA\nB\nR\n", "C\nB\nA\nR\n" });
        const store = try fx.tmp.dir.readFileAlloc(io, "store.txt", gpa, .limited(4096));
        defer gpa.free(store);
        const want = try std.fmt.allocPrint(gpa, "{s}/.sindri", .{fx.root});
        defer gpa.free(want);
        try std.testing.expectEqualStrings(want, store);
    }
}

test "sindri run --dry-run gives SINDRI_DRY_RUN=1 to publish run steps only" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx = try RunDepsFixture.init(io, gpa);
    defer fx.deinit(gpa);
    const d = fx.tmp.dir;
    try d.writeFile(io, .{
        .sub_path = "rules/stack_publish.zig",
        .data = "pub const declared_providers = .{\"DefaultInfo\", \"PublishInfo\"};\n" ++ wat_fixture.stack_run_template[0 .. wat_fixture.stack_run_template.len - 2] ++ ",{\"name\":\"PublishInfo\",\"fields\":[]}]}",
    });
    try d.createDirPath(io, "stacks/p");
    try d.writeFile(io, .{ .sub_path = "stacks/p/run.sh", .data = "printf 'P:%s' \"${SINDRI_DRY_RUN:-}\"\n" });
    try d.writeFile(io, .{
        .sub_path = "stacks/p/BUILD.kdl",
        .data = "stack_publish \"run\" {\n    srcs \"run.sh\"\n    deps \"//stacks/q:run\"\n    entrypoint \"/bin/sh\" \"stacks/p/run.sh\"\n    pass_through_env \"PATH\" \"HOME\"\n}\n",
    });
    try d.createDirPath(io, "stacks/q");
    try d.writeFile(io, .{ .sub_path = "stacks/q/run.sh", .data = "printf 'Q:%s' \"${SINDRI_DRY_RUN:-}\"\n" });
    try d.writeFile(io, .{
        .sub_path = "stacks/q/BUILD.kdl",
        .data = "stack_run \"run\" {\n    srcs \"run.sh\"\n    entrypoint \"/bin/sh\" \"stacks/q/run.sh\"\n    pass_through_env \"PATH\" \"HOME\"\n}\n",
    });

    var cfg = BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    var compiler: wat_fixture.TemplateCompiler = .{};
    var diag = @import("../diagnostic/diagnostic.zig").Diagnostic.init(gpa);
    defer diag.deinit();
    const opts: pipeline.RunOptions = .{
        .workspace_root = fx.root,
        .target_labels = &.{"//stacks/p:run"},
        .config = &cfg,
        .rule_compiler = compiler.compiler(),
        .warn_writer = &fx.warn.writer,
        .host_env = &fx.host_env,
        .capture_output = true,
        .diagnostic = &diag,
        .dry_run = true,
    };
    var sum = try pipeline.runTarget(io, gpa, opts);
    defer sum.deinit();
    try expectRunSteps(&sum, &.{ .{ "//stacks/q:run", "Q:" }, .{ "//stacks/p:run", "P:1" } });

    var plain = opts;
    plain.dry_run = false;
    var real = try pipeline.runTarget(io, gpa, plain);
    defer real.deinit();
    try expectRunSteps(&real, &.{ .{ "//stacks/q:run", "Q:" }, .{ "//stacks/p:run", "P:" } });

    var not_publish = opts;
    not_publish.target_labels = &.{"//stacks/q:run"};
    try std.testing.expectError(error.NothingToDryRun, pipeline.runTarget(io, gpa, not_publish));
}

test "sindri run stops at a failing dependency and never runs its dependents" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx = try RunDepsFixture.init(io, gpa);
    defer fx.deinit(gpa);
    try fx.host_env.put("FAIL_B", "1");

    var sum = try fx.run(io, gpa, &.{"//stacks/r:run"}, &.{"up"});
    defer sum.deinit();
    try std.testing.expectEqual(@as(i32, 5), sum.exit_code);
    const last = sum.results[sum.results.len - 1];
    try std.testing.expectEqualStrings("//stacks/b:run", last.label);
    try std.testing.expectEqual(@as(i32, 5), last.exit_code);
    const log = try fx.log(io, gpa);
    defer gpa.free(log);
    try expectOneOf(log, &.{ "C\nB\n", "C\nA\nB\n", "C\nB\nA\n" });
}

test "sindri run with two roots sharing a runnable dependency runs it once, without the args" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx = try RunDepsFixture.init(io, gpa);
    defer fx.deinit(gpa);

    var sum = try fx.run(io, gpa, &.{ "//stacks/b:run", "//stacks/a:run" }, &.{"x"});
    defer sum.deinit();
    try std.testing.expectEqual(@as(i32, 0), sum.exit_code);
    try expectRunSteps(&sum, &.{
        .{ "//stacks/c:run", "C:" },
        .{ "//stacks/a:run", "A:x" },
        .{ "//stacks/b:run", "B:x" },
    });

    var both = try fx.run(io, gpa, &.{ "//stacks/b:run", "//stacks/c:run" }, &.{"y"});
    defer both.deinit();
    try expectRunSteps(&both, &.{
        .{ "//stacks/c:run", "C:y" },
        .{ "//stacks/b:run", "B:y" },
    });
}

const archive_mod = @import("archive.zig");
const externals_mod = @import("externals.zig");
const toolchains_mod = @import("toolchains.zig");
const LocalCasT = @import("../cas/local_cas.zig").LocalCas;

fn probeActionRule(comptime name: []const u8) []const u8 {
    return "{\"depsets\":[{\"direct\":\x01\"src_artifact_ids\":\x02,\"generated\":[],\"transitive\":[]}," ++
        "{\"direct\":[],\"generated\":[\"\x04\"package\":\x02/out.txt\"],\"transitive\":[]}]," ++
        "\"actions\":[{\"argv\":[\"sindri-tc-probe\",\"\x04\"package\":\x02/out.txt\"],\"env\":[{\"key\":\"PATH\",\"value\":\"/usr/bin:/bin\"}]," ++
        "\"input_depset\":0,\"outputs\":[\"\x04\"package\":\x02/out.txt\"],\"platform_properties\":[],\"toolchains\":[\"" ++ name ++ "\"]}]," ++
        "\"run_spec\":null,\"providers\":[{\"name\":\"DefaultInfo\",\"fields\":[{\"key\":\"files\",\"value\":{\"type\":\"depset\",\"value\":1}}]}]}";
}

fn probeRunRule(comptime entrypoint_json: []const u8) []const u8 {
    return "{\"depsets\":[{\"direct\":[],\"generated\":[],\"transitive\":[]}],\"actions\":[]," ++
        "\"run_spec\":{\"entrypoint\":" ++ entrypoint_json ++ ",\"pass_through_env\":[\"PATH\"],\"input_depset\":0,\"toolchains\":[\"probe\"]}," ++
        "\"providers\":[]}";
}

fn seedProbeArchive(io: Io, gpa: std.mem.Allocator, root: []const u8, comptime says: []const u8) ![64]u8 {
    const tgz = try archive_mod.buildArchive(gpa, .tar_gz, &.{.{
        .name = "probe-1/bin/sindri-tc-probe",
        .data = "#!/bin/sh\nif [ -n \"$1\" ]; then echo " ++ says ++ " > \"$1\"; else echo " ++ says ++ "; fi\n",
        .mode = 0o755,
    }});
    defer gpa.free(tgz);
    var cas = try LocalCasT.init(io, gpa, root);
    defer cas.deinit(io);
    return (try cas.putBytes(io, tgz)).toHex();
}

fn probeWorkspace(gpa: std.mem.Allocator, version: []const u8, os: []const u8, arch: []const u8, hex: []const u8) ![]u8 {
    return std.fmt.allocPrint(gpa,
        \\workspace "toolchains"
        \\rules_dir "rules"
        \\toolchain "probe" version="{s}" strip_components=1 {{
        \\    path "bin"
        \\    platform os="{s}" arch="{s}" url="http://127.0.0.1:1/probe.tgz" sha256="{s}"
        \\}}
        \\
    , .{ version, os, arch, hex });
}

fn writeProbeWorkspace(io: Io, gpa: std.mem.Allocator, dir: Io.Dir, version: []const u8, os: []const u8, arch: []const u8, hex: []const u8) !void {
    const src = try probeWorkspace(gpa, version, os, arch, hex);
    defer gpa.free(src);
    try dir.writeFile(io, .{ .sub_path = "WORKSPACE.kdl", .data = src });
}

test "a pinned toolchain runs an action's bare argv[0], caches, and re-executes when the toolchain pin changes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const host = toolchains_mod.Platform.host;
    var fx = try Fixture.init(io, gpa, "workspace \"w\"\n", "probe_gen \"x\" {\n    srcs\n}\n");
    defer fx.deinit(gpa);
    try fx.writeRule(io, "probe_gen", probeActionRule("probe"));
    const v1 = try seedProbeArchive(io, gpa, fx.root, "pinned-v1");
    try writeProbeWorkspace(io, gpa, fx.tmp.dir, "1", host.os, host.arch, &v1);

    var cfg = BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    var compiler: wat_fixture.TemplateCompiler = .{};
    var warn: Io.Writer.Allocating = .init(gpa);
    defer warn.deinit();
    const opts: pipeline.BuildOptions = .{
        .workspace_root = fx.root,
        .target_labels = &.{"//pkg:x"},
        .config = &cfg,
        .rule_compiler = compiler.compiler(),
        .warn_writer = &warn.writer,
    };

    var first = try pipeline.buildTarget(io, gpa, opts);
    defer first.deinit();
    try std.testing.expectEqual(@as(usize, 1), first.stats.executed);
    const out1 = try fx.tmp.dir.readFileAlloc(io, "sindri-out/pkg/out.txt", gpa, .limited(256));
    defer gpa.free(out1);
    try std.testing.expectEqualStrings("pinned-v1\n", out1);

    externals_mod.deleteTreeForce(io, fx.tmp.dir, ".sindri/" ++ toolchains_mod.store_dir);
    var blob_buf: [128]u8 = undefined;
    try fx.tmp.dir.deleteFile(io, try std.fmt.bufPrint(&blob_buf, ".sindri/cas/blobs/{s}", .{&v1}));
    var second = try pipeline.buildTarget(io, gpa, opts);
    defer second.deinit();
    try std.testing.expectEqual(@as(usize, 0), second.stats.executed);
    try std.testing.expectEqual(@as(usize, 1), second.stats.cache_hits);
    try std.testing.expectError(error.FileNotFound, fx.tmp.dir.statFile(io, ".sindri/" ++ toolchains_mod.store_dir, .{}));

    const v2 = try seedProbeArchive(io, gpa, fx.root, "pinned-v2");
    try writeProbeWorkspace(io, gpa, fx.tmp.dir, "1", host.os, host.arch, &v2);
    var third = try pipeline.buildTarget(io, gpa, opts);
    defer third.deinit();
    try std.testing.expectEqual(@as(usize, 1), third.stats.executed);
    const out3 = try fx.tmp.dir.readFileAlloc(io, "sindri-out/pkg/out.txt", gpa, .limited(256));
    defer gpa.free(out3);
    try std.testing.expectEqualStrings("pinned-v2\n", out3);

    try writeProbeWorkspace(io, gpa, fx.tmp.dir, "2", host.os, host.arch, &v2);
    var fourth = try pipeline.buildTarget(io, gpa, opts);
    defer fourth.deinit();
    try std.testing.expectEqual(@as(usize, 1), fourth.stats.executed);
    try std.testing.expectEqual(@as(usize, 0), fourth.stats.cache_hits);

    try writeProbeWorkspace(io, gpa, fx.tmp.dir, "1", host.os, host.arch, &v2);
    var fifth = try pipeline.buildTarget(io, gpa, opts);
    defer fifth.deinit();
    try std.testing.expectEqual(@as(usize, 0), fifth.stats.executed);
    try std.testing.expectEqual(@as(usize, 1), fifth.stats.cache_hits);
}

test "an unknown toolchain fails at analysis, naming the toolchain and the target" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const host = toolchains_mod.Platform.host;
    var fx = try Fixture.init(io, gpa, "workspace \"w\"\n", "probe_gen \"x\" {\n    srcs\n}\n");
    defer fx.deinit(gpa);
    try fx.writeRule(io, "probe_gen", probeActionRule("nope"));
    const hex = try seedProbeArchive(io, gpa, fx.root, "unused");
    try writeProbeWorkspace(io, gpa, fx.tmp.dir, "1", host.os, host.arch, &hex);

    var diag = pipeline.Diagnostic.init(gpa);
    defer diag.deinit();
    try fx.expectBuildError(io, gpa, "//pkg:x", error.UnknownToolchain, &diag);
    const msg = diag.get().?;
    try std.testing.expect(std.mem.find(u8, msg, "'nope'") != null);
    try std.testing.expect(std.mem.find(u8, msg, "//pkg:x") != null);
    try std.testing.expectError(error.FileNotFound, fx.tmp.dir.statFile(io, ".sindri/sandbox", .{}));
    try std.testing.expectError(error.FileNotFound, fx.tmp.dir.statFile(io, ".sindri/" ++ toolchains_mod.store_dir, .{}));
}

test "a toolchain pinned only for another platform fails at analysis, naming the host platform" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const host = toolchains_mod.Platform.host;
    var fx = try Fixture.init(io, gpa, "workspace \"w\"\n", "probe_gen \"x\" {\n    srcs\n}\n");
    defer fx.deinit(gpa);
    try fx.writeRule(io, "probe_gen", probeActionRule("probe"));
    const hex = try seedProbeArchive(io, gpa, fx.root, "unused");
    try writeProbeWorkspace(io, gpa, fx.tmp.dir, "1", "plan9", host.arch, &hex);

    var diag = pipeline.Diagnostic.init(gpa);
    defer diag.deinit();
    try fx.expectBuildError(io, gpa, "//pkg:x", error.ToolchainUnavailableForPlatform, &diag);
    const msg = diag.get().?;
    var plat_buf: [64]u8 = undefined;
    const plat = try std.fmt.bufPrint(&plat_buf, "{s}-{s}", .{ host.os, host.arch });
    try std.testing.expect(std.mem.find(u8, msg, plat) != null);
    try std.testing.expect(std.mem.find(u8, msg, "'probe'") != null);
    try std.testing.expect(std.mem.find(u8, msg, "//pkg:x") != null);
}

test "a run target requesting a toolchain finds it first on PATH and sees SINDRI_TOOLCHAIN_PROBE" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const host = toolchains_mod.Platform.host;
    var fx = try Fixture.init(io, gpa, "workspace \"w\"\n",
        \\probe_run_bare "bare" {
        \\}
        \\probe_run "env" {
        \\    entrypoint "/bin/sh" "-c" "sindri-tc-probe; printf '%s\\n' \"$SINDRI_TOOLCHAIN_PROBE\"; [ -x \"$SINDRI_TOOLCHAIN_PROBE/bin/sindri-tc-probe\" ] && echo root-ok; case \"$PATH\" in \"$SINDRI_TOOLCHAIN_PROBE/bin:\"*) echo path-first ;; esac"
        \\}
        \\
    );
    defer fx.deinit(gpa);
    try fx.writeRule(io, "probe_run", probeRunRule("\x01\"entrypoint\":\x02"));
    try fx.writeRule(io, "probe_run_bare", probeRunRule("[\"sindri-tc-probe\"]"));
    const hex = try seedProbeArchive(io, gpa, fx.root, "pinned-run");
    try writeProbeWorkspace(io, gpa, fx.tmp.dir, "1", host.os, host.arch, &hex);

    try fx.tmp.dir.createDirPath(io, "decoy");
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "decoy/sindri-tc-probe", .data = "#!/bin/sh\necho host-decoy\n", .flags = .{ .permissions = .executable_file } });
    const decoy_path = try std.fmt.allocPrint(gpa, "{s}/decoy:/usr/bin:/bin", .{fx.root});
    defer gpa.free(decoy_path);
    var host_env = std.process.Environ.Map.init(gpa);
    defer host_env.deinit();
    try host_env.put("PATH", decoy_path);

    var cfg = BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    var compiler: wat_fixture.TemplateCompiler = .{};
    var sum = try pipeline.runTarget(io, gpa, .{
        .workspace_root = fx.root,
        .target_labels = &.{ "//pkg:env", "//pkg:bare" },
        .config = &cfg,
        .rule_compiler = compiler.compiler(),
        .host_env = &host_env,
        .capture_output = true,
    });
    defer sum.deinit();
    try std.testing.expectEqual(@as(i32, 0), sum.exit_code);
    try std.testing.expectEqual(@as(usize, 2), sum.results.len);
    try std.testing.expectEqualStrings("//pkg:bare", sum.results[0].label);
    try std.testing.expectEqualStrings("pinned-run\n", sum.results[0].stdout);

    var lines = std.mem.splitScalar(u8, sum.results[1].stdout, '\n');
    try std.testing.expectEqualStrings("pinned-run", lines.next().?);
    const tc_root = lines.next().?;
    const store_prefix = try std.fmt.allocPrint(gpa, "{s}/.sindri/" ++ toolchains_mod.store_dir ++ "/", .{fx.root});
    defer gpa.free(store_prefix);
    try std.testing.expect(std.mem.startsWith(u8, tc_root, store_prefix));
    try std.testing.expectEqualStrings("root-ok", lines.next().?);
    try std.testing.expectEqualStrings("path-first", lines.next().?);
}

const scripts_gen_template = blk: {
    const from = "\"platform_properties\":[]}]";
    const at = std.mem.find(u8, wat_fixture.genrule_template, from).?;
    break :blk wat_fixture.genrule_template[0..at] ++ "\"platform_properties\":[],\"toolchains\":[\"rule_scripts\"]}]" ++ wat_fixture.genrule_template[at + from.len ..];
};

const scripts_run_template = "{\"depsets\":[{\"direct\":[],\"generated\":[],\"transitive\":[]}],\"actions\":[]," ++
    "\"run_spec\":{\"entrypoint\":\x01\"entrypoint\":\x02,\"pass_through_env\":[\"PATH\"],\"input_depset\":0,\"toolchains\":[\"rule_scripts\"]}," ++
    "\"providers\":[]}";

const scripts_gen_build =
    \\scripts_gen "uses" {
    \\    srcs
    \\    outs "out.txt"
    \\    cmd "\"$SINDRI_TOOLCHAIN_RULE_SCRIPTS/gen.sh\" > pkg/out.txt; case \"$SINDRI_TOOLCHAIN_RULE_SCRIPTS\" in /*) echo abs >> pkg/out.txt ;; esac"
    \\}
    \\genrule "plain" {
    \\    srcs
    \\    outs "plain.txt"
    \\    cmd "echo plain > pkg/plain.txt"
    \\}
    \\
;

fn writeGenScript(io: Io, dir: Io.Dir, path: []const u8, comptime says: []const u8) !void {
    try dir.writeFile(io, .{ .sub_path = path, .data = "#!/bin/sh\necho " ++ says ++ "\n", .flags = .{ .permissions = .executable_file } });
}

test "rule_scripts: an action runs a script from the rules root, is cached, and re-executes only when scripts/ changes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx = try Fixture.init(io, gpa, "workspace \"w\"\nrules_dir \"rules\"\n", scripts_gen_build);
    defer fx.deinit(gpa);
    try fx.writeRule(io, "scripts_gen", scripts_gen_template);
    try fx.writeRule(io, "genrule", wat_fixture.genrule_template);
    try fx.tmp.dir.createDirPath(io, "rules/scripts");
    try writeGenScript(io, fx.tmp.dir, "rules/scripts/gen.sh", "v1");

    var cfg = BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    var compiler: wat_fixture.TemplateCompiler = .{};
    var warn: Io.Writer.Allocating = .init(gpa);
    defer warn.deinit();
    const opts: pipeline.BuildOptions = .{
        .workspace_root = fx.root,
        .target_labels = &.{ "//pkg:plain", "//pkg:uses" },
        .config = &cfg,
        .rule_compiler = compiler.compiler(),
        .warn_writer = &warn.writer,
    };
    const Check = struct {
        fn build(f: *Fixture, o: pipeline.BuildOptions, executed: usize, hits: usize, out: []const u8) !void {
            var sum = try pipeline.buildTarget(std.testing.io, std.testing.allocator, o);
            defer sum.deinit();
            try std.testing.expectEqual(executed, sum.stats.executed);
            try std.testing.expectEqual(hits, sum.stats.cache_hits);
            const got = try f.tmp.dir.readFileAlloc(std.testing.io, "sindri-out/pkg/out.txt", std.testing.allocator, .limited(256));
            defer std.testing.allocator.free(got);
            try std.testing.expectEqualStrings(out, got);
        }
    };

    try Check.build(&fx, opts, 2, 0, "v1\nabs\n");
    try Check.build(&fx, opts, 0, 2, "v1\nabs\n");
    try writeGenScript(io, fx.tmp.dir, "rules/scripts/gen.sh", "v2");
    try Check.build(&fx, opts, 1, 1, "v2\nabs\n");
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "rules/NOTES.md", .data = "notes\n" });
    try Check.build(&fx, opts, 0, 2, "v2\nabs\n");
}

test "rule_scripts: a run target sees SINDRI_TOOLCHAIN_RULE_SCRIPTS as the rules root's scripts dir" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx = try Fixture.init(io, gpa, "workspace \"w\"\nrules_dir \"rules\"\n",
        \\scripts_run "env" {
        \\    entrypoint "/bin/sh" "-c" "\"$SINDRI_TOOLCHAIN_RULE_SCRIPTS/gen.sh\"; printf '%s\\n' \"$SINDRI_TOOLCHAIN_RULE_SCRIPTS\""
        \\}
        \\
    );
    defer fx.deinit(gpa);
    try fx.writeRule(io, "scripts_run", scripts_run_template);
    try fx.tmp.dir.createDirPath(io, "rules/scripts");
    try writeGenScript(io, fx.tmp.dir, "rules/scripts/gen.sh", "from-run");

    var cfg = BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    var compiler: wat_fixture.TemplateCompiler = .{};
    var host_env = std.process.Environ.Map.init(gpa);
    defer host_env.deinit();
    try host_env.put("PATH", "/usr/bin:/bin");
    var sum = try pipeline.runTarget(io, gpa, .{
        .workspace_root = fx.root,
        .target_labels = &.{"//pkg:env"},
        .config = &cfg,
        .rule_compiler = compiler.compiler(),
        .host_env = &host_env,
        .capture_output = true,
    });
    defer sum.deinit();
    try std.testing.expectEqual(@as(i32, 0), sum.exit_code);
    const expected = try std.fmt.allocPrint(gpa, "from-run\n{s}/rules/scripts\n", .{fx.root});
    defer gpa.free(expected);
    try std.testing.expectEqualStrings(expected, sum.results[0].stdout);
}

test "rule_scripts: requesting it without a scripts/ dir fails at analysis, naming the target and the directory" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx = try Fixture.init(io, gpa, "workspace \"w\"\nrules_dir \"rules\"\n", scripts_gen_build);
    defer fx.deinit(gpa);
    try fx.writeRule(io, "scripts_gen", scripts_gen_template);

    var diag = pipeline.Diagnostic.init(gpa);
    defer diag.deinit();
    try fx.expectBuildError(io, gpa, "//pkg:uses", error.RuleScriptsMissing, &diag);
    const msg = diag.get().?;
    const dir = try std.fmt.allocPrint(gpa, "{s}/rules/scripts", .{fx.root});
    defer gpa.free(dir);
    try std.testing.expect(std.mem.find(u8, msg, "//pkg:uses") != null);
    try std.testing.expect(std.mem.find(u8, msg, dir) != null);
    try std.testing.expectError(error.FileNotFound, fx.tmp.dir.statFile(io, ".sindri/sandbox", .{}));
}

test "rule_scripts: a rules_dir outside the workspace mounts its scripts/ and keys on their contents" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx = try OutsideRulesFixture.init(io, gpa);
    defer fx.deinit(gpa);
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "ws/pkg/BUILD.kdl", .data =
        \\scripts_gen "x" {
        \\    srcs
        \\    outs "out.txt"
        \\    cmd "\"$SINDRI_TOOLCHAIN_RULE_SCRIPTS/gen.sh\" > pkg/out.txt"
        \\}
        \\
    });
    try fx.tmp.dir.createDirPath(io, "rules/scripts");
    try wat_fixture.writeRuleProtocol(io, fx.tmp.dir, "rules");
    const src = try wat_fixture.withMatchingDeclaration(gpa, scripts_gen_template);
    defer gpa.free(src);
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "rules/scripts_gen.zig", .data = src });
    try writeGenScript(io, fx.tmp.dir, "rules/scripts/gen.sh", "outside-v1");
    try fx.setRulesDir(io, gpa, "../rules");

    const steps = [_]struct { edit: bool, executed: usize, out: []const u8 }{
        .{ .edit = false, .executed = 1, .out = "outside-v1\n" },
        .{ .edit = false, .executed = 0, .out = "outside-v1\n" },
        .{ .edit = true, .executed = 1, .out = "outside-v2\n" },
    };
    for (steps) |step| {
        if (step.edit) try writeGenScript(io, fx.tmp.dir, "rules/scripts/gen.sh", "outside-v2");
        var sum = try fx.build(io, gpa, "//pkg:x", null);
        defer sum.deinit();
        try std.testing.expectEqual(step.executed, sum.stats.executed);
        const out = try fx.tmp.dir.readFileAlloc(io, "ws/sindri-out/pkg/out.txt", gpa, .limited(256));
        defer gpa.free(out);
        try std.testing.expectEqualStrings(step.out, out);
    }
}
