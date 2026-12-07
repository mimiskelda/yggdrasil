const std = @import("std");
const kdl = @import("kdl");
const glob_match = @import("glob_match.zig");
const tags_mod = @import("target_tags.zig");
const timeout_mod = @import("timeout.zig");
const attempts_mod = @import("attempts.zig");
const diagnostic = @import("../engine/diagnostic.zig");
const Allocator = std.mem.Allocator;

pub const rule_scripts_mount = "rule_scripts";

pub const WorkspaceError = error{
    InvalidWorkspace,
    VisibilityViolation,
} || kdl.ParseError;

pub const AllowDepsRule = struct {
    from: []const u8,
    to: []const []const u8,
};

pub const HttpArchiveSpec = struct {
    name: []const u8,
    url: []const u8,
    sha256: []const u8,
};

pub const GitRepoSpec = struct {
    name: []const u8,
    url: []const u8,
    rev: []const u8,
    tree_sha256: []const u8,
};

pub const ToolchainArchive = struct {
    url: []const u8,
    sha256: []const u8,
    excludes: []const []const u8 = &.{},
};

pub const ToolchainPlatform = struct {
    os: []const u8,
    arch: []const u8,
    archives: []const ToolchainArchive,
};

pub const ExecutionProperty = struct {
    name: []const u8,
    value: []const u8,
};

pub const ExecutionPlatform = struct {
    os: []const u8,
    arch: []const u8,
    properties: []const ExecutionProperty = &.{},
};

pub const ToolchainSpec = struct {
    name: []const u8,
    version: []const u8,
    strip_components: u32 = 0,
    paths: []const []const u8,
    platforms: []const ToolchainPlatform,

    pub fn platformFor(self: ToolchainSpec, os: []const u8, arch: []const u8) ?ToolchainPlatform {
        for (self.platforms) |p| {
            if (std.mem.eql(u8, p.os, os) and std.mem.eql(u8, p.arch, arch)) return p;
        }
        return null;
    }
};

pub const BunPackagesSpec = struct {
    name: []const u8,
    lockfile: []const u8,
    registry: []const u8 = default_npm_registry,
};

pub const default_npm_registry = "https://registry.npmjs.org";

pub const CargoCratesSpec = struct {
    name: []const u8,
    lockfile: []const u8,
};

pub const ExternalSpec = union(enum) {
    http_archive: HttpArchiveSpec,
    git_repo: GitRepoSpec,

    pub fn name(self: ExternalSpec) []const u8 {
        return switch (self) {
            .http_archive => |h| h.name,
            .git_repo => |g| g.name,
        };
    }
};

pub const SyncResolverModule = union(enum) {
    path: []const u8,
    label: []const u8,
    http: RulesArchive,
};

pub const SyncResolverSpec = struct {
    name: []const u8,
    module: SyncResolverModule,
    include: []const []const u8,
    exclude: []const []const u8 = &.{},
};

pub const WorkspaceConfig = struct {
    arena: std.heap.ArenaAllocator,
    name: ?[]const u8,
    visibility_rules: []const AllowDepsRule,
    has_visibility_block: bool,
    externals: []const ExternalSpec,
    toolchains: []const ToolchainSpec = &.{},
    bun_packages: []const BunPackagesSpec = &.{},
    cargo_crates: []const CargoCratesSpec = &.{},
    rules_dir: ?[]const u8 = null,
    rules_archive: ?RulesArchive = null,
    rules_overlay: ?RulesOverlay = null,
    tags: tags_mod.Vocabulary = .{},
    global_inputs: []const []const u8 = &.{},
    timeouts: timeout_mod.Timeouts = .{},
    flaky_attempts: attempts_mod.Attempts = .{},
    sync_resolvers: []const SyncResolverSpec = &.{},
    execution_platforms: []const ExecutionPlatform = &.{},

    pub fn deinit(self: *WorkspaceConfig) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn findToolchain(self: *const WorkspaceConfig, tc_name: []const u8) ?ToolchainSpec {
        for (self.toolchains) |tc| {
            if (std.mem.eql(u8, tc.name, tc_name)) return tc;
        }
        return null;
    }

    pub fn findBunPackages(self: *const WorkspaceConfig, store_name: []const u8) ?BunPackagesSpec {
        for (self.bun_packages) |b| {
            if (std.mem.eql(u8, b.name, store_name)) return b;
        }
        return null;
    }

    pub fn findCargoCrates(self: *const WorkspaceConfig, store_name: []const u8) ?CargoCratesSpec {
        for (self.cargo_crates) |c| {
            if (std.mem.eql(u8, c.name, store_name)) return c;
        }
        return null;
    }

    pub fn findExternal(self: *const WorkspaceConfig, ext_name: []const u8) ?ExternalSpec {
        for (self.externals) |ext| {
            if (std.mem.eql(u8, ext.name(), ext_name)) return ext;
        }
        return null;
    }
    pub fn checkDependency(self: *const WorkspaceConfig, from_pkg: []const u8, to_pkg: []const u8) error{VisibilityViolation}!void {
        if (std.mem.eql(u8, from_pkg, to_pkg)) return;
        if (!self.has_visibility_block) return;

        for (self.visibility_rules) |rule| {
            if (!glob_match.match(rule.from, from_pkg)) continue;
            for (rule.to) |to_pattern| {
                if (glob_match.match(to_pattern, to_pkg)) return;
            }
        }
        return error.VisibilityViolation;
    }
};

pub const RulesArchive = struct {
    url: []const u8,
    sha256: []const u8,
};

pub const RulesOverlay = struct {
    dir: []const u8,
    overrides: []const []const u8 = &.{},

    pub fn replaces(self: RulesOverlay, rule: []const u8) bool {
        for (self.overrides) |o| if (std.mem.eql(u8, o, rule)) return true;
        return false;
    }
};

pub fn parse(allocator: Allocator, source: []const u8) WorkspaceError!WorkspaceConfig {
    return parseReporting(allocator, source, null);
}

pub fn parseReporting(allocator: Allocator, source: []const u8, diag: ?*diagnostic.Diagnostic) WorkspaceError!WorkspaceConfig {
    var doc = try kdl.parse(allocator, source);
    defer doc.deinit();

    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    var name: ?[]const u8 = null;
    var rules: std.ArrayList(AllowDepsRule) = .empty;
    var externals: std.ArrayList(ExternalSpec) = .empty;
    var toolchains: std.ArrayList(ToolchainSpec) = .empty;
    var bun_packages: std.ArrayList(BunPackagesSpec) = .empty;
    var cargo_crates: std.ArrayList(CargoCratesSpec) = .empty;
    var ext_names = std.StringHashMapUnmanaged(void).empty;
    defer ext_names.deinit(allocator);
    var has_visibility_block = false;
    var rules_dir: ?[]const u8 = null;
    var rules_archive: ?RulesArchive = null;
    var rules_overlay: ?RulesOverlay = null;
    var vocab: ?tags_mod.Vocabulary = null;
    var global_inputs: ?[]const []const u8 = null;
    var timeouts: ?timeout_mod.Timeouts = null;
    var flaky_attempts: ?attempts_mod.Attempts = null;
    var sync_resolvers: ?[]const SyncResolverSpec = null;
    var execution_platforms: ?[]const ExecutionPlatform = null;

    for (doc.nodes) |node| {
        if (std.mem.eql(u8, node.name, "workspace")) {
            if (node.args.len > 0) {
                if (node.args[0].asString()) |s| {
                    name = try a.dupe(u8, s);
                }
            } else if (node.getStringProperty("name")) |s| {
                name = try a.dupe(u8, s);
            }
        } else if (std.mem.eql(u8, node.name, "rules_dir")) {
            if (rules_dir != null or node.args.len != 1) return error.InvalidWorkspace;
            const raw = node.args[0].asString() orelse return error.InvalidWorkspace;
            rules_dir = try normalizeRulesDir(a, raw);
        } else if (std.mem.eql(u8, node.name, "rules")) {
            if (rules_archive != null) return error.InvalidWorkspace;
            rules_archive = try parseRulesBlock(a, node, diag);
        } else if (std.mem.eql(u8, node.name, "rules_overlay")) {
            if (rules_overlay != null) {
                diagnostic.report(diag, "WORKSPACE.kdl names more than one `rules_overlay`; a workspace has at most one overlay directory", .{});
                return error.InvalidWorkspace;
            }
            rules_overlay = try parseRulesOverlay(a, node, diag);
        } else if (std.mem.eql(u8, node.name, "tags")) {
            if (vocab != null) return error.InvalidWorkspace;
            vocab = try parseTagsBlock(a, node);
        } else if (std.mem.eql(u8, node.name, "sync")) {
            if (sync_resolvers != null) return error.InvalidWorkspace;
            sync_resolvers = try parseSyncBlock(a, node, diag);
        } else if (std.mem.eql(u8, node.name, "affected")) {
            if (global_inputs != null) return error.InvalidWorkspace;
            global_inputs = try parseAffectedBlock(a, node);
        } else if (std.mem.eql(u8, node.name, "timeout")) {
            if (timeouts != null) return error.InvalidWorkspace;
            timeouts = try parseTimeoutBlock(a, node);
        } else if (std.mem.eql(u8, node.name, "flaky_attempts")) {
            if (flaky_attempts != null) return error.InvalidWorkspace;
            flaky_attempts = try parseAttemptsBlock(a, node);
        } else if (std.mem.eql(u8, node.name, "visibility")) {
            has_visibility_block = true;
            for (node.children) |child| {
                if (!std.mem.eql(u8, child.name, "allow_deps")) {
                    return error.InvalidWorkspace;
                }
                const from_raw = child.getStringProperty("from") orelse return error.InvalidWorkspace;

                var to_list: std.ArrayList([]const u8) = .empty;
                for (child.properties) |prop| {
                    if (std.mem.eql(u8, prop.key, "to")) {
                        const s = prop.value.asString() orelse return error.InvalidWorkspace;
                        try to_list.append(a, try a.dupe(u8, s));
                    }
                }
                for (child.args) |arg| {
                    const s = arg.asString() orelse return error.InvalidWorkspace;
                    try to_list.append(a, try a.dupe(u8, s));
                }
                if (to_list.items.len == 0) return error.InvalidWorkspace;

                try rules.append(a, .{
                    .from = try a.dupe(u8, from_raw),
                    .to = try to_list.toOwnedSlice(a),
                });
            }
        } else if (std.mem.eql(u8, node.name, "execution")) {
            if (execution_platforms != null) {
                diagnostic.report(diag, "WORKSPACE.kdl declares more than one `execution` block", .{});
                return error.InvalidWorkspace;
            }
            execution_platforms = try parseExecutionBlock(a, node, diag);
        } else if (std.mem.eql(u8, node.name, "toolchain")) {
            const spec = try parseToolchain(a, node, diag);
            for (toolchains.items) |tc| {
                if (std.mem.eql(u8, tc.name, spec.name)) return error.InvalidWorkspace;
            }
            try toolchains.append(a, spec);
        } else if (std.mem.eql(u8, node.name, "bun_packages")) {
            const spec = try parseBunPackages(a, node, diag);
            for (bun_packages.items) |b| {
                if (std.mem.eql(u8, b.name, spec.name)) return error.InvalidWorkspace;
            }
            try bun_packages.append(a, spec);
        } else if (std.mem.eql(u8, node.name, "cargo_crates")) {
            try cargo_crates.append(a, try parseCargoCrates(a, node, diag));
        } else if (std.mem.eql(u8, node.name, "external")) {
            for (node.children) |child| {
                if (std.mem.eql(u8, child.name, "http_archive")) {
                    const spec = try parseHttpArchive(a, child, diag);
                    const gop = try ext_names.getOrPut(allocator, spec.name);
                    if (gop.found_existing) return error.InvalidWorkspace;
                    try externals.append(a, .{ .http_archive = spec });
                } else if (std.mem.eql(u8, child.name, "git_repo")) {
                    const spec = try parseGitRepo(a, child, diag);
                    const gop = try ext_names.getOrPut(allocator, spec.name);
                    if (gop.found_existing) return error.InvalidWorkspace;
                    try externals.append(a, .{ .git_repo = spec });
                } else {
                    return error.InvalidWorkspace;
                }
            }
        }
    }
    if (rules_dir != null and rules_archive != null) {
        diagnostic.report(diag, "WORKSPACE.kdl names two rules sources: keep either `rules_dir` or the `rules` block", .{});
        return error.InvalidWorkspace;
    }
    if (rules_overlay != null and rules_dir == null and rules_archive == null) {
        diagnostic.report(diag, "WORKSPACE.kdl names a `rules_overlay` but no base rules: add `rules_dir \"<path>\"` or a `rules {{ http_archive ... }}` block; overlay rules compile against the base rules' platform", .{});
        return error.InvalidWorkspace;
    }
    {
        var names = std.StringHashMapUnmanaged(void).empty;
        defer names.deinit(allocator);
        for (toolchains.items) |tc| try names.put(allocator, tc.name, {});
        for (bun_packages.items) |b| {
            if ((try names.getOrPut(allocator, b.name)).found_existing) return error.InvalidWorkspace;
        }
        for (cargo_crates.items) |c| {
            if ((try names.getOrPut(allocator, c.name)).found_existing) return error.InvalidWorkspace;
        }
        if (names.contains(rule_scripts_mount)) {
            diagnostic.report(diag, "WORKSPACE.kdl: '{s}' is reserved for the rules root's scripts/ mount; no toolchain, bun_packages or cargo_crates may take that name", .{rule_scripts_mount});
            return error.InvalidWorkspace;
        }
    }

    return .{
        .arena = arena,
        .name = name,
        .visibility_rules = try rules.toOwnedSlice(a),
        .has_visibility_block = has_visibility_block,
        .externals = try externals.toOwnedSlice(a),
        .toolchains = try toolchains.toOwnedSlice(a),
        .bun_packages = try bun_packages.toOwnedSlice(a),
        .cargo_crates = try cargo_crates.toOwnedSlice(a),
        .rules_dir = rules_dir,
        .rules_archive = rules_archive,
        .rules_overlay = rules_overlay,
        .tags = vocab orelse .{},
        .global_inputs = global_inputs orelse &.{},
        .timeouts = timeouts orelse .{},
        .flaky_attempts = flaky_attempts orelse .{},
        .sync_resolvers = sync_resolvers orelse &.{},
        .execution_platforms = execution_platforms orelse &.{},
    };
}

fn parseExecutionBlock(a: Allocator, node: kdl.Node, diag: ?*diagnostic.Diagnostic) WorkspaceError![]const ExecutionPlatform {
    if (node.args.len != 0 or node.properties.len != 0) {
        diagnostic.report(diag, "WORKSPACE.kdl: `execution` takes no arguments or properties; declare each platform as a `platform` child", .{});
        return error.InvalidWorkspace;
    }
    var platforms: std.ArrayList(ExecutionPlatform) = .empty;
    for (node.children) |child| {
        if (!std.mem.eql(u8, child.name, "platform")) {
            diagnostic.report(diag, "WORKSPACE.kdl: unknown node \"{f}\" in `execution` (expected `platform`)", .{std.zig.fmtString(child.name)});
            return error.InvalidWorkspace;
        }
        const plat = try parseExecutionPlatform(a, child, diag);
        for (platforms.items) |p| {
            if (std.mem.eql(u8, p.os, plat.os) and std.mem.eql(u8, p.arch, plat.arch)) {
                diagnostic.report(diag, "WORKSPACE.kdl: `execution` declares platform os=\"{s}\" arch=\"{s}\" more than once", .{ plat.os, plat.arch });
                return error.InvalidWorkspace;
            }
        }
        try platforms.append(a, plat);
    }
    if (platforms.items.len == 0) {
        diagnostic.report(diag, "WORKSPACE.kdl: `execution` declares no platform", .{});
        return error.InvalidWorkspace;
    }
    return platforms.toOwnedSlice(a);
}

fn parseExecutionPlatform(a: Allocator, node: kdl.Node, diag: ?*diagnostic.Diagnostic) WorkspaceError!ExecutionPlatform {
    if (node.args.len != 0) {
        diagnostic.report(diag, "WORKSPACE.kdl: an `execution` platform takes only os= and arch=", .{});
        return error.InvalidWorkspace;
    }
    var os: ?[]const u8 = null;
    var arch: ?[]const u8 = null;
    for (node.properties) |prop| {
        const slot: *?[]const u8 = if (std.mem.eql(u8, prop.key, "os"))
            &os
        else if (std.mem.eql(u8, prop.key, "arch"))
            &arch
        else {
            diagnostic.report(diag, "WORKSPACE.kdl: unknown property \"{f}\" on an `execution` platform (expected os= and arch=)", .{std.zig.fmtString(prop.key)});
            return error.InvalidWorkspace;
        };
        const v = prop.value.asString() orelse {
            diagnostic.report(diag, "WORKSPACE.kdl: an `execution` platform's {s}= must be a string", .{prop.key});
            return error.InvalidWorkspace;
        };
        if (slot.* != null) {
            diagnostic.report(diag, "WORKSPACE.kdl: an `execution` platform sets {s}= more than once", .{prop.key});
            return error.InvalidWorkspace;
        }
        slot.* = try a.dupe(u8, v);
    }
    const os_v = os orelse {
        diagnostic.report(diag, "WORKSPACE.kdl: an `execution` platform needs os= and arch=", .{});
        return error.InvalidWorkspace;
    };
    const arch_v = arch orelse {
        diagnostic.report(diag, "WORKSPACE.kdl: an `execution` platform needs os= and arch=", .{});
        return error.InvalidWorkspace;
    };
    if (std.meta.stringToEnum(std.Target.Os.Tag, os_v) == null) {
        diagnostic.report(diag, "WORKSPACE.kdl: `execution` platform os \"{f}\" is not a known os (Zig's names, such as linux or macos)", .{std.zig.fmtString(os_v)});
        return error.InvalidWorkspace;
    }
    if (std.meta.stringToEnum(std.Target.Cpu.Arch, arch_v) == null) {
        diagnostic.report(diag, "WORKSPACE.kdl: `execution` platform arch \"{f}\" is not a known arch (Zig's names, such as x86_64 or aarch64)", .{std.zig.fmtString(arch_v)});
        return error.InvalidWorkspace;
    }

    var properties: std.ArrayList(ExecutionProperty) = .empty;
    for (node.children) |child| {
        if (!std.mem.eql(u8, child.name, "property")) {
            diagnostic.report(diag, "WORKSPACE.kdl: unknown node \"{f}\" in `execution` platform {s}-{s} (expected `property`)", .{ std.zig.fmtString(child.name), os_v, arch_v });
            return error.InvalidWorkspace;
        }
        if (child.args.len != 2 or child.properties.len != 0 or child.children.len != 0) {
            diagnostic.report(diag, "WORKSPACE.kdl: a `property` of `execution` platform {s}-{s} takes exactly a name and a value: property \"<name>\" \"<value>\"", .{ os_v, arch_v });
            return error.InvalidWorkspace;
        }
        const key = child.args[0].asString();
        const value = child.args[1].asString();
        if (key == null or value == null) {
            diagnostic.report(diag, "WORKSPACE.kdl: a `property` name and value of `execution` platform {s}-{s} must be strings", .{ os_v, arch_v });
            return error.InvalidWorkspace;
        }
        if (key.?.len == 0) {
            diagnostic.report(diag, "WORKSPACE.kdl: `execution` platform {s}-{s} has a `property` with an empty name", .{ os_v, arch_v });
            return error.InvalidWorkspace;
        }
        for (properties.items) |p| {
            if (std.mem.eql(u8, p.name, key.?)) {
                diagnostic.report(diag, "WORKSPACE.kdl: `execution` platform {s}-{s} sets property \"{f}\" more than once", .{ os_v, arch_v, std.zig.fmtString(key.?) });
                return error.InvalidWorkspace;
            }
        }
        try properties.append(a, .{ .name = try a.dupe(u8, key.?), .value = try a.dupe(u8, value.?) });
    }
    return .{ .os = os_v, .arch = arch_v, .properties = try properties.toOwnedSlice(a) };
}

fn parseTimeoutBlock(a: Allocator, node: kdl.Node) WorkspaceError!timeout_mod.Timeouts {
    if (node.args.len > 1 or node.properties.len != 0) return error.InvalidWorkspace;
    var out: timeout_mod.Timeouts = .{};
    if (node.args.len == 1) {
        const text = node.args[0].asString() orelse return error.InvalidWorkspace;
        out.default = timeout_mod.parse(text) catch return error.InvalidWorkspace;
    }
    var rules: std.ArrayList(timeout_mod.RuleTimeout) = .empty;
    for (node.children) |child| {
        if (!std.mem.eql(u8, child.name, "rule")) return error.InvalidWorkspace;
        const args = try stringArgs(a, child);
        if (args.len != 2) return error.InvalidWorkspace;
        for (rules.items) |r| {
            if (std.mem.eql(u8, r.rule, args[0])) return error.InvalidWorkspace;
        }
        const limit = timeout_mod.parse(args[1]) catch return error.InvalidWorkspace;
        try rules.append(a, .{ .rule = args[0], .limit = limit });
    }
    out.rules = try rules.toOwnedSlice(a);
    return out;
}

fn parseAttemptsBlock(a: Allocator, node: kdl.Node) WorkspaceError!attempts_mod.Attempts {
    if (node.args.len > 1 or node.properties.len != 0) return error.InvalidWorkspace;
    var out: attempts_mod.Attempts = .{};
    if (node.args.len == 1) out.default = try attemptsOf(node.args[0]);
    var rules: std.ArrayList(attempts_mod.RuleAttempts) = .empty;
    for (node.children) |child| {
        if (!std.mem.eql(u8, child.name, "rule")) return error.InvalidWorkspace;
        if (child.args.len != 2 or child.properties.len != 0 or child.children.len != 0) return error.InvalidWorkspace;
        const rule = child.args[0].asString() orelse return error.InvalidWorkspace;
        for (rules.items) |r| {
            if (std.mem.eql(u8, r.rule, rule)) return error.InvalidWorkspace;
        }
        try rules.append(a, .{ .rule = try a.dupe(u8, rule), .count = try attemptsOf(child.args[1]) });
    }
    out.rules = try rules.toOwnedSlice(a);
    return out;
}

fn attemptsOf(value: kdl.Value) WorkspaceError!u32 {
    return switch (value) {
        .integer => |n| attempts_mod.fromInt(n),
        .string => |s| attempts_mod.parse(s),
        else => error.InvalidAttempts,
    } catch error.InvalidWorkspace;
}

fn stringArgs(a: Allocator, node: kdl.Node) WorkspaceError![]const []const u8 {
    if (node.args.len == 0 or node.properties.len != 0 or node.children.len != 0) return error.InvalidWorkspace;
    const out = try a.alloc([]const u8, node.args.len);
    for (node.args, 0..) |arg, i| {
        out[i] = try a.dupe(u8, arg.asString() orelse return error.InvalidWorkspace);
    }
    return out;
}

fn hasDuplicate(items: []const []const u8) bool {
    for (items, 0..) |x, i| {
        for (items[0..i]) |y| {
            if (std.mem.eql(u8, x, y)) return true;
        }
    }
    return false;
}

fn parseTagsBlock(a: Allocator, node: kdl.Node) WorkspaceError!tags_mod.Vocabulary {
    if (node.args.len != 0 or node.properties.len != 0) return error.InvalidWorkspace;

    var plain: std.ArrayList([]const u8) = .empty;
    var keys: std.ArrayList(tags_mod.KeyDecl) = .empty;
    var derive: std.ArrayList([]const u8) = .empty;

    for (node.children) |child| {
        const args = try stringArgs(a, child);
        if (std.mem.eql(u8, child.name, "tag")) {
            for (args) |t| {
                if (!tags_mod.isValidName(t)) return error.InvalidWorkspace;
                try plain.append(a, t);
            }
        } else if (std.mem.eql(u8, child.name, "key")) {
            for (args) |t| {
                if (!tags_mod.isValidName(t)) return error.InvalidWorkspace;
            }
            for (keys.items) |k| {
                if (std.mem.eql(u8, k.key, args[0])) return error.InvalidWorkspace;
            }
            const values = args[1..];
            if (hasDuplicate(values)) return error.InvalidWorkspace;
            try keys.append(a, .{ .key = args[0], .values = values });
        } else if (std.mem.eql(u8, child.name, "derive")) {
            for (args) |tpl| {
                tags_mod.validateTemplate(tpl) catch return error.InvalidWorkspace;
                try derive.append(a, tpl);
            }
        } else {
            return error.InvalidWorkspace;
        }
    }
    if (hasDuplicate(plain.items) or hasDuplicate(derive.items)) return error.InvalidWorkspace;

    const vocab: tags_mod.Vocabulary = .{
        .declared = true,
        .plain = try plain.toOwnedSlice(a),
        .keys = try keys.toOwnedSlice(a),
        .derive = try derive.toOwnedSlice(a),
    };
    vocab.checkDerive(null) catch return error.InvalidWorkspace;
    return vocab;
}

fn parseAffectedBlock(a: Allocator, node: kdl.Node) WorkspaceError![]const []const u8 {
    if (node.args.len != 0 or node.properties.len != 0) return error.InvalidWorkspace;
    var inputs: std.ArrayList([]const u8) = .empty;
    for (node.children) |child| {
        if (!std.mem.eql(u8, child.name, "global_inputs")) return error.InvalidWorkspace;
        for (try stringArgs(a, child)) |pattern| {
            if (pattern.len == 0 or pattern[0] == '/') return error.InvalidWorkspace;
            try inputs.append(a, pattern);
        }
    }
    return inputs.toOwnedSlice(a);
}

fn parseSyncBlock(a: Allocator, node: kdl.Node, diag: ?*diagnostic.Diagnostic) WorkspaceError![]const SyncResolverSpec {
    if (node.args.len != 0 or node.properties.len != 0) return error.InvalidWorkspace;
    var out: std.ArrayList(SyncResolverSpec) = .empty;
    for (node.children) |child| {
        if (!std.mem.eql(u8, child.name, "resolver") or child.args.len != 1) return error.InvalidWorkspace;
        const name = child.args[0].asString() orelse return error.InvalidWorkspace;
        if (name.len == 0) return error.InvalidWorkspace;
        const module = try parseResolverModule(a, name, child, diag);
        for (out.items) |r| if (std.mem.eql(u8, r.name, name)) return error.InvalidWorkspace;
        var include: std.ArrayList([]const u8) = .empty;
        var exclude: std.ArrayList([]const u8) = .empty;
        for (child.children) |list| {
            const dest = if (std.mem.eql(u8, list.name, "include"))
                &include
            else if (std.mem.eql(u8, list.name, "exclude"))
                &exclude
            else
                return error.InvalidWorkspace;
            for (try stringArgs(a, list)) |pattern| {
                if (pattern.len == 0 or pattern[0] == '/') return error.InvalidWorkspace;
                try dest.append(a, pattern);
            }
        }
        if (include.items.len == 0) return error.InvalidWorkspace;
        try out.append(a, .{
            .name = try a.dupe(u8, name),
            .module = module,
            .include = include.items,
            .exclude = exclude.items,
        });
    }
    return out.toOwnedSlice(a);
}

fn parseResolverModule(a: Allocator, name: []const u8, node: kdl.Node, diag: ?*diagnostic.Diagnostic) WorkspaceError!SyncResolverModule {
    const usage = "takes either `wasm=\"<path or //label>\"` or `url=\"<url>\" sha256=\"<64 lowercase hex>\"`";
    var wasm: ?[]const u8 = null;
    var url: ?[]const u8 = null;
    var sha256: ?[]const u8 = null;
    for (node.properties) |prop| {
        const slot = if (std.mem.eql(u8, prop.key, "wasm"))
            &wasm
        else if (std.mem.eql(u8, prop.key, "url"))
            &url
        else if (std.mem.eql(u8, prop.key, "sha256"))
            &sha256
        else {
            diagnostic.report(diag, "sync resolver \"{s}\" {s}; '{s}' is not one of its properties", .{ name, usage, prop.key });
            return error.InvalidWorkspace;
        };
        if (slot.* != null) return error.InvalidWorkspace;
        slot.* = prop.value.asString() orelse return error.InvalidWorkspace;
    }
    if (wasm) |w| {
        if (url != null or sha256 != null) {
            diagnostic.report(diag, "sync resolver \"{s}\" {s}, not both", .{ name, usage });
            return error.InvalidWorkspace;
        }
        if (w.len == 0 or (w[0] == '/' and !std.mem.startsWith(u8, w, "//"))) return error.InvalidWorkspace;
        const owned = try a.dupe(u8, w);
        return if (std.mem.startsWith(u8, w, "//")) .{ .label = owned } else .{ .path = owned };
    }
    const u = url orelse "";
    const sha = sha256 orelse "";
    if (u.len == 0 or !isLowerHexSha256(sha)) {
        diagnostic.report(diag, "sync resolver \"{s}\" {s}", .{ name, usage });
        return error.InvalidWorkspace;
    }
    return .{ .http = .{ .url = try a.dupe(u8, u), .sha256 = try a.dupe(u8, sha) } };
}

fn normalizeRulesDir(a: Allocator, raw: []const u8) (error{InvalidWorkspace} || Allocator.Error)![]const u8 {
    if (raw.len == 0) return error.InvalidWorkspace;
    return std.fs.path.resolvePosix(a, &.{raw});
}

fn parseRulesBlock(a: Allocator, node: kdl.Node, diag: ?*diagnostic.Diagnostic) WorkspaceError!RulesArchive {
    const usage = "the `rules` block takes one `http_archive url=\"<url>\" sha256=\"<64 lowercase hex>\"` child";
    if (node.args.len != 0 or node.properties.len != 0 or node.children.len != 1) {
        diagnostic.report(diag, "{s}", .{usage});
        return error.InvalidWorkspace;
    }
    const child = node.children[0];
    if (!std.mem.eql(u8, child.name, "http_archive") or child.args.len != 0 or child.children.len != 0) {
        diagnostic.report(diag, "{s}", .{usage});
        return error.InvalidWorkspace;
    }
    var url: ?[]const u8 = null;
    var sha256: ?[]const u8 = null;
    for (child.properties) |prop| {
        const slot = if (std.mem.eql(u8, prop.key, "url")) &url else if (std.mem.eql(u8, prop.key, "sha256")) &sha256 else {
            diagnostic.report(diag, "{s}; '{s}' is not one of its properties", .{ usage, prop.key });
            return error.InvalidWorkspace;
        };
        if (slot.* != null) return error.InvalidWorkspace;
        slot.* = prop.value.asString() orelse return error.InvalidWorkspace;
    }
    const u = url orelse "";
    const sha = sha256 orelse "";
    if (u.len == 0 or !isLowerHexSha256(sha)) {
        diagnostic.report(diag, "{s}", .{usage});
        return error.InvalidWorkspace;
    }
    return .{ .url = try a.dupe(u8, u), .sha256 = try a.dupe(u8, sha) };
}

fn parseRulesOverlay(a: Allocator, node: kdl.Node, diag: ?*diagnostic.Diagnostic) WorkspaceError!RulesOverlay {
    const usage = "`rules_overlay \"<directory in the workspace>\"` takes an optional block of `override \"<rule>\"` lines";
    if (node.args.len != 1 or node.properties.len != 0) {
        diagnostic.report(diag, "{s}", .{usage});
        return error.InvalidWorkspace;
    }
    const raw = node.args[0].asString() orelse {
        diagnostic.report(diag, "{s}", .{usage});
        return error.InvalidWorkspace;
    };
    const dir = if (raw.len == 0) "" else try std.fs.path.resolvePosix(a, &.{raw});
    if (dir.len == 0 or std.mem.eql(u8, dir, ".") or dir[0] == '/' or std.mem.eql(u8, dir, "..") or std.mem.startsWith(u8, dir, "../") or std.mem.findAny(u8, dir, ":\\\x00") != null) {
        diagnostic.report(diag, "WORKSPACE.kdl: rules_overlay \"{f}\" must be a directory inside the workspace, relative to its root", .{std.zig.fmtString(raw)});
        return error.InvalidWorkspace;
    }
    var overrides: std.ArrayList([]const u8) = .empty;
    for (node.children) |child| {
        if (!std.mem.eql(u8, child.name, "override") or child.args.len != 1 or child.properties.len != 0 or child.children.len != 0) {
            diagnostic.report(diag, "{s}; '{s}' is not one", .{ usage, child.name });
            return error.InvalidWorkspace;
        }
        const rule = child.args[0].asString() orelse {
            diagnostic.report(diag, "{s}", .{usage});
            return error.InvalidWorkspace;
        };
        if (!isRuleName(rule)) {
            diagnostic.report(diag, "WORKSPACE.kdl: rules_overlay override \"{f}\" is not a rule name (lowercase letters, digits and '_', starting with a letter)", .{std.zig.fmtString(rule)});
            return error.InvalidWorkspace;
        }
        for (overrides.items) |o| if (std.mem.eql(u8, o, rule)) {
            diagnostic.report(diag, "WORKSPACE.kdl: rules_overlay overrides rule '{s}' twice", .{rule});
            return error.InvalidWorkspace;
        };
        try overrides.append(a, try a.dupe(u8, rule));
    }
    return .{ .dir = dir, .overrides = try overrides.toOwnedSlice(a) };
}

pub fn isRuleName(name: []const u8) bool {
    return isToolchainName(name);
}

fn parseBunPackages(a: Allocator, node: kdl.Node, diag: ?*diagnostic.Diagnostic) WorkspaceError!BunPackagesSpec {
    if (node.args.len != 1 or node.children.len != 0) return error.InvalidWorkspace;
    const name = node.args[0].asString() orelse return error.InvalidWorkspace;
    if (!isToolchainName(name)) return error.InvalidWorkspace;
    var lockfile: ?[]const u8 = null;
    var registry: []const u8 = default_npm_registry;
    for (node.properties) |prop| {
        const v = prop.value.asString() orelse return error.InvalidWorkspace;
        if (std.mem.eql(u8, prop.key, "lockfile")) {
            if (lockfile != null or std.mem.eql(u8, v, ".")) return error.InvalidWorkspace;
            try requireSafePath(diag, "bun_packages", name, "lockfile", v);
            lockfile = v;
        } else if (std.mem.eql(u8, prop.key, "registry")) {
            if (!std.mem.startsWith(u8, v, "https://") and !std.mem.startsWith(u8, v, "http://")) return error.InvalidWorkspace;
            registry = v;
        } else return error.InvalidWorkspace;
    }
    return .{
        .name = try a.dupe(u8, name),
        .lockfile = try a.dupe(u8, lockfile orelse return error.InvalidWorkspace),
        .registry = try a.dupe(u8, registry),
    };
}

fn parseCargoCrates(a: Allocator, node: kdl.Node, diag: ?*diagnostic.Diagnostic) WorkspaceError!CargoCratesSpec {
    if (node.args.len != 1 or node.children.len != 0) return error.InvalidWorkspace;
    const name = node.args[0].asString() orelse return error.InvalidWorkspace;
    if (!isToolchainName(name)) return error.InvalidWorkspace;
    var lockfile: ?[]const u8 = null;
    for (node.properties) |prop| {
        const v = prop.value.asString() orelse return error.InvalidWorkspace;
        if (!std.mem.eql(u8, prop.key, "lockfile") or lockfile != null or std.mem.eql(u8, v, ".")) return error.InvalidWorkspace;
        try requireSafePath(diag, "cargo_crates", name, "lockfile", v);
        lockfile = v;
    }
    return .{
        .name = try a.dupe(u8, name),
        .lockfile = try a.dupe(u8, lockfile orelse return error.InvalidWorkspace),
    };
}

fn parseToolchain(a: Allocator, node: kdl.Node, diag: ?*diagnostic.Diagnostic) WorkspaceError!ToolchainSpec {
    if (node.args.len != 1) return error.InvalidWorkspace;
    const name = node.args[0].asString() orelse return error.InvalidWorkspace;
    if (!isToolchainName(name)) return error.InvalidWorkspace;
    var version: ?[]const u8 = null;
    var strip: u32 = 0;
    for (node.properties) |prop| {
        if (std.mem.eql(u8, prop.key, "version")) {
            version = prop.value.asString() orelse return error.InvalidWorkspace;
        } else if (std.mem.eql(u8, prop.key, "strip_components")) {
            const n = prop.value.asInt() orelse return error.InvalidWorkspace;
            if (n < 0 or n > 16) return error.InvalidWorkspace;
            strip = @intCast(n);
        } else return error.InvalidWorkspace;
    }
    const ver = version orelse return error.InvalidWorkspace;
    if (ver.len == 0) return error.InvalidWorkspace;

    var paths: std.ArrayList([]const u8) = .empty;
    var platforms: std.ArrayList(ToolchainPlatform) = .empty;
    for (node.children) |child| {
        if (std.mem.eql(u8, child.name, "path")) {
            for (try stringArgs(a, child)) |p| {
                try requireSafePath(diag, "toolchain", name, "path", p);
                try paths.append(a, p);
            }
        } else if (std.mem.eql(u8, child.name, "platform")) {
            const plat = try parseToolchainPlatform(a, child);
            for (platforms.items) |p| {
                if (std.mem.eql(u8, p.os, plat.os) and std.mem.eql(u8, p.arch, plat.arch)) return error.InvalidWorkspace;
            }
            try platforms.append(a, plat);
        } else return error.InvalidWorkspace;
    }
    if (platforms.items.len == 0) return error.InvalidWorkspace;
    if (paths.items.len == 0) try paths.append(a, ".");
    if (hasDuplicate(paths.items)) return error.InvalidWorkspace;
    return .{
        .name = try a.dupe(u8, name),
        .version = try a.dupe(u8, ver),
        .strip_components = strip,
        .paths = try paths.toOwnedSlice(a),
        .platforms = try platforms.toOwnedSlice(a),
    };
}

fn parseToolchainPlatform(a: Allocator, node: kdl.Node) WorkspaceError!ToolchainPlatform {
    if (node.args.len != 0) return error.InvalidWorkspace;
    var os: ?[]const u8 = null;
    var arch: ?[]const u8 = null;
    var url: ?[]const u8 = null;
    var sha: ?[]const u8 = null;
    for (node.properties) |prop| {
        const slot: *?[]const u8 = if (std.mem.eql(u8, prop.key, "os"))
            &os
        else if (std.mem.eql(u8, prop.key, "arch"))
            &arch
        else if (std.mem.eql(u8, prop.key, "url"))
            &url
        else if (std.mem.eql(u8, prop.key, "sha256"))
            &sha
        else
            return error.InvalidWorkspace;
        try setOnce(a, slot, prop.value);
    }
    var archives: std.ArrayList(ToolchainArchive) = .empty;
    if (url != null or sha != null) {
        if (node.children.len != 0) return error.InvalidWorkspace;
        try archives.append(a, .{
            .url = url orelse return error.InvalidWorkspace,
            .sha256 = sha orelse return error.InvalidWorkspace,
        });
    }
    for (node.children) |child| {
        if (!std.mem.eql(u8, child.name, "archive") or child.args.len != 0) return error.InvalidWorkspace;
        var a_url: ?[]const u8 = null;
        var a_sha: ?[]const u8 = null;
        for (child.properties) |prop| {
            const slot: *?[]const u8 = if (std.mem.eql(u8, prop.key, "url"))
                &a_url
            else if (std.mem.eql(u8, prop.key, "sha256"))
                &a_sha
            else
                return error.InvalidWorkspace;
            try setOnce(a, slot, prop.value);
        }
        var excludes: std.ArrayList([]const u8) = .empty;
        for (child.children) |ex| {
            if (!std.mem.eql(u8, ex.name, "exclude")) return error.InvalidWorkspace;
            for (try stringArgs(a, ex)) |g| {
                if (g.len == 0 or g[0] == '/') return error.InvalidWorkspace;
                try excludes.append(a, g);
            }
        }
        try archives.append(a, .{
            .url = a_url orelse return error.InvalidWorkspace,
            .sha256 = a_sha orelse return error.InvalidWorkspace,
            .excludes = try excludes.toOwnedSlice(a),
        });
    }
    if (archives.items.len == 0) return error.InvalidWorkspace;
    for (archives.items) |ar| {
        if (!isLowerHexSha256(ar.sha256)) return error.InvalidWorkspace;
    }
    return .{
        .os = os orelse return error.InvalidWorkspace,
        .arch = arch orelse return error.InvalidWorkspace,
        .archives = try archives.toOwnedSlice(a),
    };
}

fn setOnce(a: Allocator, slot: *?[]const u8, value: kdl.Value) WorkspaceError!void {
    const v = value.asString() orelse return error.InvalidWorkspace;
    if (slot.* != null or v.len == 0) return error.InvalidWorkspace;
    slot.* = try a.dupe(u8, v);
}

pub fn isToolchainName(name: []const u8) bool {
    if (name.len == 0 or !std.ascii.isLower(name[0])) return false;
    for (name) |c| {
        if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '_')) return false;
    }
    return true;
}

fn isSafeToolchainPath(p: []const u8) bool {
    if (std.mem.eql(u8, p, ".")) return true;
    if (p.len == 0 or p[0] == '/') return false;
    if (std.mem.findAny(u8, p, ":\\\x00") != null) return false;
    var it = std.mem.splitScalar(u8, p, '/');
    while (it.next()) |c| {
        if (c.len == 0 or std.mem.eql(u8, c, ".") or std.mem.eql(u8, c, "..")) return false;
    }
    return true;
}

fn requireSafePath(diag: ?*diagnostic.Diagnostic, kind: []const u8, name: []const u8, key: []const u8, value: []const u8) error{InvalidWorkspace}!void {
    if (isSafeToolchainPath(value)) return;
    diagnostic.report(diag, "WORKSPACE.kdl: {s} '{s}' {s} \"{f}\" must be \".\" or a relative path without empty, \".\" or \"..\" components, ':', '\\' or NUL", .{ kind, name, key, std.zig.fmtString(value) });
    return error.InvalidWorkspace;
}

pub fn isExternalName(name: []const u8) bool {
    if (name.len == 0 or name[0] == '.' or name[0] == '-') return false;
    for (name) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '-')) return false;
    }
    return true;
}

fn requireExternalName(diag: ?*diagnostic.Diagnostic, kind: []const u8, name: []const u8) error{InvalidWorkspace}!void {
    if (isExternalName(name)) return;
    diagnostic.report(diag, "WORKSPACE.kdl: {s} name \"{f}\" must be one path component of letters, digits, '_', '.' and '-', not starting with '.' or '-'", .{ kind, std.zig.fmtString(name) });
    return error.InvalidWorkspace;
}

fn isLowerHexSha256(s: []const u8) bool {
    if (s.len != 64) return false;
    for (s) |c| {
        if (!(std.ascii.isDigit(c) or (c >= 'a' and c <= 'f'))) return false;
    }
    return true;
}

fn parseHttpArchive(a: Allocator, node: kdl.Node, diag: ?*diagnostic.Diagnostic) WorkspaceError!HttpArchiveSpec {
    if (node.args.len != 1) return error.InvalidWorkspace;
    const name = node.args[0].asString() orelse return error.InvalidWorkspace;
    try requireExternalName(diag, "http_archive", name);

    var url: ?[]const u8 = node.getStringProperty("url");
    var sha256: ?[]const u8 = node.getStringProperty("sha256");

    for (node.children) |child| {
        if (std.mem.eql(u8, child.name, "url")) {
            if (child.args.len != 1) return error.InvalidWorkspace;
            url = child.args[0].asString() orelse return error.InvalidWorkspace;
        } else if (std.mem.eql(u8, child.name, "sha256")) {
            if (child.args.len != 1) return error.InvalidWorkspace;
            sha256 = child.args[0].asString() orelse return error.InvalidWorkspace;
        } else {
            return error.InvalidWorkspace;
        }
    }

    return .{
        .name = try a.dupe(u8, name),
        .url = try a.dupe(u8, url orelse return error.InvalidWorkspace),
        .sha256 = try a.dupe(u8, sha256 orelse return error.InvalidWorkspace),
    };
}

fn parseGitRepo(a: Allocator, node: kdl.Node, diag: ?*diagnostic.Diagnostic) WorkspaceError!GitRepoSpec {
    if (node.args.len != 1) return error.InvalidWorkspace;
    const name = node.args[0].asString() orelse return error.InvalidWorkspace;
    try requireExternalName(diag, "git_repo", name);

    var url: ?[]const u8 = node.getStringProperty("url");
    var rev: ?[]const u8 = node.getStringProperty("rev");
    var tree_sha256: ?[]const u8 = node.getStringProperty("tree_sha256");

    for (node.children) |child| {
        if (std.mem.eql(u8, child.name, "url")) {
            if (child.args.len != 1) return error.InvalidWorkspace;
            url = child.args[0].asString() orelse return error.InvalidWorkspace;
        } else if (std.mem.eql(u8, child.name, "rev")) {
            if (child.args.len != 1) return error.InvalidWorkspace;
            rev = child.args[0].asString() orelse return error.InvalidWorkspace;
        } else if (std.mem.eql(u8, child.name, "tree_sha256")) {
            if (child.args.len != 1) return error.InvalidWorkspace;
            tree_sha256 = child.args[0].asString() orelse return error.InvalidWorkspace;
        } else {
            return error.InvalidWorkspace;
        }
    }

    const url_v = url orelse return error.InvalidWorkspace;
    const rev_v = rev orelse return error.InvalidWorkspace;
    for ([_][2][]const u8{ .{ "url", url_v }, .{ "rev", rev_v } }) |kv| {
        if (kv[1].len == 0 or kv[1][0] == '-') {
            diagnostic.report(diag, "WORKSPACE.kdl: git_repo '{s}' {s} \"{f}\" must be non-empty and must not start with '-'", .{ name, kv[0], std.zig.fmtString(kv[1]) });
            return error.InvalidWorkspace;
        }
    }
    return .{
        .name = try a.dupe(u8, name),
        .url = try a.dupe(u8, url_v),
        .rev = try a.dupe(u8, rev_v),
        .tree_sha256 = try a.dupe(u8, tree_sha256 orelse return error.InvalidWorkspace),
    };
}

test "parse WORKSPACE.kdl visibility rules and enforce layer boundaries" {
    const src =
        \\workspace "hoddmimir"
        \\visibility {
        \\    allow_deps from="libs/**" to="libs/**"
        \\    allow_deps from="apps/**" to="libs/**"
        \\    allow_deps from="infra/**" to="infra/**" "libs/**"
        \\    allow_deps from="stacks/**" to="infra/**" "apps/**" "libs/**"
        \\}
    ;

    var ws = try parse(std.testing.allocator, src);
    defer ws.deinit();

    try std.testing.expectEqualStrings("hoddmimir", ws.name.?);
    try std.testing.expectEqual(@as(usize, 4), ws.visibility_rules.len);

    try ws.checkDependency("libs/zig/foo", "libs/zig/kdl");
    try ws.checkDependency("apps/sindri", "libs/zig/kdl");
    try ws.checkDependency("infra/vpc", "infra/iam");
    try ws.checkDependency("infra/vpc", "libs/ts/result");
    try ws.checkDependency("stacks/prod", "infra/vpc");
    try ws.checkDependency("stacks/prod", "apps/sindri");
    try ws.checkDependency("stacks/prod", "libs/zig/kdl");
    try ws.checkDependency("apps/sindri", "apps/sindri");

    try std.testing.expectError(error.VisibilityViolation, ws.checkDependency("libs/zig/kdl", "apps/sindri"));
    try std.testing.expectError(error.VisibilityViolation, ws.checkDependency("libs/zig/kdl", "infra/vpc"));
    try std.testing.expectError(error.VisibilityViolation, ws.checkDependency("apps/api", "apps/sindri"));
    try std.testing.expectError(error.VisibilityViolation, ws.checkDependency("apps/api", "stacks/prod"));
    try std.testing.expectError(error.VisibilityViolation, ws.checkDependency("infra/vpc", "apps/api"));
}

test "parse WORKSPACE.kdl external http_archive and git_repo blocks" {
    const src =
        \\workspace "hoddmimir"
        \\external {
        \\    http_archive "zig_toolchain" {
        \\        url "https://ziglang.org/download/0.14.0/zig-linux-x86_64-0.14.0.tar.xz"
        \\        sha256 "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        \\    }
        \\    git_repo "some_lib" {
        \\        url "https://github.com/org/repo.git"
        \\        rev "a1b2c3d4e5f6"
        \\        tree_sha256 "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"
        \\    }
        \\}
    ;

    var ws = try parse(std.testing.allocator, src);
    defer ws.deinit();

    try std.testing.expectEqual(@as(usize, 2), ws.externals.len);

    const zig_tc = ws.findExternal("zig_toolchain").?.http_archive;
    try std.testing.expectEqualStrings("zig_toolchain", zig_tc.name);
    try std.testing.expectEqualStrings("https://ziglang.org/download/0.14.0/zig-linux-x86_64-0.14.0.tar.xz", zig_tc.url);
    try std.testing.expectEqualStrings("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", zig_tc.sha256);

    const some_lib = ws.findExternal("some_lib").?.git_repo;
    try std.testing.expectEqualStrings("some_lib", some_lib.name);
    try std.testing.expectEqualStrings("https://github.com/org/repo.git", some_lib.url);
    try std.testing.expectEqualStrings("a1b2c3d4e5f6", some_lib.rev);
    try std.testing.expectEqualStrings("9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08", some_lib.tree_sha256);

    try std.testing.expect(ws.findExternal("missing") == null);
}

test "parse WORKSPACE.kdl toolchains and pick the host platform" {
    const gpa = std.testing.allocator;
    var ws = try parse(gpa,
        \\toolchain "bun" version="1.2.3" strip_components=1 {
        \\    path "bin"
        \\    platform os="linux" arch="x86_64" url="https://example.invalid/linux.tgz" sha256="0000000000000000000000000000000000000000000000000000000000000001"
        \\    platform os="macos" arch="aarch64" url="https://example.invalid/mac.tgz" sha256="0000000000000000000000000000000000000000000000000000000000000002"
        \\}
        \\toolchain "zig" version="0.17.1" {
        \\    platform os="linux" arch="x86_64" url="https://example.invalid/zig.tar.xz" sha256="0000000000000000000000000000000000000000000000000000000000000003"
        \\}
    );
    defer ws.deinit();
    try std.testing.expectEqual(@as(usize, 2), ws.toolchains.len);
    const bun = ws.findToolchain("bun").?;
    try std.testing.expectEqual(@as(u32, 1), bun.strip_components);
    try std.testing.expectEqualStrings("bin", bun.paths[0]);
    try std.testing.expectEqualStrings("https://example.invalid/mac.tgz", bun.platformFor("macos", "aarch64").?.archives[0].url);
    try std.testing.expect(bun.platformFor("macos", "x86_64") == null);
    try std.testing.expectEqualStrings(".", ws.findToolchain("zig").?.paths[0]);
    try std.testing.expect(ws.findToolchain("roc") == null);
}

test "parse WORKSPACE.kdl multi-archive toolchain platforms" {
    const gpa = std.testing.allocator;
    var ws = try parse(gpa,
        \\toolchain "rust" version="1.100.0" strip_components=2 {
        \\    path "bin"
        \\    platform os="linux" arch="x86_64" {
        \\        archive url="https://example.invalid/rustc.tar.xz" sha256="0000000000000000000000000000000000000000000000000000000000000001" {
        \\            exclude "manifest.in" "share/**"
        \\        }
        \\        archive url="https://example.invalid/cargo.tar.xz" sha256="0000000000000000000000000000000000000000000000000000000000000002"
        \\    }
        \\    platform os="macos" arch="aarch64" url="https://example.invalid/one.tar.xz" sha256="0000000000000000000000000000000000000000000000000000000000000003"
        \\}
    );
    defer ws.deinit();
    const rust = ws.findToolchain("rust").?;
    const linux = rust.platformFor("linux", "x86_64").?;
    try std.testing.expectEqual(@as(usize, 2), linux.archives.len);
    try std.testing.expectEqualStrings("https://example.invalid/rustc.tar.xz", linux.archives[0].url);
    try std.testing.expectEqual(@as(usize, 2), linux.archives[0].excludes.len);
    try std.testing.expectEqualStrings("share/**", linux.archives[0].excludes[1]);
    try std.testing.expectEqualStrings("0000000000000000000000000000000000000000000000000000000000000002", linux.archives[1].sha256);
    try std.testing.expectEqual(@as(usize, 0), linux.archives[1].excludes.len);
    const mac = rust.platformFor("macos", "aarch64").?;
    try std.testing.expectEqual(@as(usize, 1), mac.archives.len);
    try std.testing.expectEqualStrings("https://example.invalid/one.tar.xz", mac.archives[0].url);
}

test "parse WORKSPACE.kdl bun_packages" {
    const gpa = std.testing.allocator;
    var ws = try parse(gpa,
        \\bun_packages "bun_packages" lockfile="bun.lock"
        \\bun_packages "mirror" lockfile="tools/bun.lock" registry="https://npm.example.invalid/"
    );
    defer ws.deinit();
    const main = ws.findBunPackages("bun_packages").?;
    try std.testing.expectEqualStrings("bun.lock", main.lockfile);
    try std.testing.expectEqualStrings(default_npm_registry, main.registry);
    try std.testing.expectEqualStrings("https://npm.example.invalid/", ws.findBunPackages("mirror").?.registry);
    try std.testing.expect(ws.findBunPackages("bun") == null);

    const plat = "platform os=\"linux\" arch=\"x86_64\" url=\"u\" sha256=\"0000000000000000000000000000000000000000000000000000000000000001\"";
    const bad = [_][]const u8{
        "bun_packages \"p\"",
        "bun_packages \"p\" lockfile=\"/abs/bun.lock\"",
        "bun_packages \"p\" lockfile=\"../bun.lock\"",
        "bun_packages \"p\" lockfile=\"bun.lock\" registry=\"ftp://x\"",
        "bun_packages \"p\" lockfile=\"bun.lock\" extra=\"1\"",
        "bun_packages \"P\" lockfile=\"bun.lock\"",
        "bun_packages \"p\" lockfile=\"bun.lock\"\nbun_packages \"p\" lockfile=\"b.lock\"",
        "toolchain \"p\" version=\"1\" { " ++ plat ++ " }\nbun_packages \"p\" lockfile=\"bun.lock\"",
    };
    for (bad) |src| try std.testing.expectError(error.InvalidWorkspace, parse(gpa, src));
}

test "parse WORKSPACE.kdl cargo_crates" {
    const gpa = std.testing.allocator;
    var ws = try parse(gpa,
        \\cargo_crates "cargo_crates" lockfile="Cargo.lock"
        \\cargo_crates "fixture" lockfile="tests/fixture/Cargo.lock"
    );
    defer ws.deinit();
    try std.testing.expectEqualStrings("Cargo.lock", ws.findCargoCrates("cargo_crates").?.lockfile);
    try std.testing.expectEqualStrings("tests/fixture/Cargo.lock", ws.findCargoCrates("fixture").?.lockfile);
    try std.testing.expect(ws.findCargoCrates("rust") == null);

    const plat = "platform os=\"linux\" arch=\"x86_64\" url=\"u\" sha256=\"0000000000000000000000000000000000000000000000000000000000000001\"";
    const bad = [_][]const u8{
        "cargo_crates \"c\"",
        "cargo_crates \"c\" lockfile=\"/abs/Cargo.lock\"",
        "cargo_crates \"c\" lockfile=\"../Cargo.lock\"",
        "cargo_crates \"c\" lockfile=\"Cargo.lock\" registry=\"https://x\"",
        "cargo_crates \"c\" lockfile=\"Cargo.lock\" { x }",
        "cargo_crates \"C\" lockfile=\"Cargo.lock\"",
        "cargo_crates \"c\" lockfile=\"Cargo.lock\"\ncargo_crates \"c\" lockfile=\"b.lock\"",
        "toolchain \"c\" version=\"1\" { " ++ plat ++ " }\ncargo_crates \"c\" lockfile=\"Cargo.lock\"",
        "bun_packages \"c\" lockfile=\"bun.lock\"\ncargo_crates \"c\" lockfile=\"Cargo.lock\"",
    };
    for (bad) |src| try std.testing.expectError(error.InvalidWorkspace, parse(gpa, src));
}

test "parse WORKSPACE.kdl timeout block" {
    const gpa = std.testing.allocator;
    var ws = try parse(gpa,
        \\timeout "20m" {
        \\    rule "bun_run" "none"
        \\    rule "zig_test" "1h"
        \\}
    );
    defer ws.deinit();
    try std.testing.expectEqual(@as(?u64, 1200), ws.timeouts.resolve("bun_test", null));
    try std.testing.expectEqual(@as(?u64, null), ws.timeouts.resolve("bun_run", null));
    try std.testing.expectEqual(@as(?u64, 3600), ws.timeouts.resolve("zig_test", null));

    var rules_only = try parse(gpa, "timeout { rule \"bun_run\" \"none\"; }");
    defer rules_only.deinit();
    try std.testing.expectEqual(@as(?u64, timeout_mod.default_seconds), rules_only.timeouts.resolve("bun_test", null));

    var unset = try parse(gpa, "workspace \"w\"");
    defer unset.deinit();
    try std.testing.expectEqual(@as(?u64, timeout_mod.default_seconds), unset.timeouts.resolve("bun_test", null));

    const bad = [_][]const u8{
        "timeout \"10\"",
        "timeout \"10m\" \"20m\"",
        "timeout limit=\"10m\"",
        "timeout \"10m\"\ntimeout \"20m\"",
        "timeout { rule \"bun_run\"; }",
        "timeout { rule \"bun_run\" \"soon\"; }",
        "timeout { rule \"a\" \"1m\"; rule \"a\" \"2m\"; }",
        "timeout { target \"a\" \"1m\"; }",
    };
    for (bad) |src| try std.testing.expectError(error.InvalidWorkspace, parse(gpa, src));
}

test "parse WORKSPACE.kdl flaky_attempts block" {
    const gpa = std.testing.allocator;
    var ws = try parse(gpa,
        \\flaky_attempts 2 {
        \\    rule "bun_test" 3
        \\    rule "zig_test" "1"
        \\}
    );
    defer ws.deinit();
    try std.testing.expectEqual(@as(u32, 2), ws.flaky_attempts.resolve("go_test", null));
    try std.testing.expectEqual(@as(u32, 3), ws.flaky_attempts.resolve("bun_test", null));
    try std.testing.expectEqual(@as(u32, 1), ws.flaky_attempts.resolve("zig_test", null));
    try std.testing.expectEqual(@as(u32, 4), ws.flaky_attempts.resolve("zig_test", 4));

    var rules_only = try parse(gpa, "flaky_attempts { rule \"bun_test\" 3; }");
    defer rules_only.deinit();
    try std.testing.expectEqual(@as(u32, 1), rules_only.flaky_attempts.resolve("zig_test", null));
    try std.testing.expectEqual(@as(u32, 3), rules_only.flaky_attempts.resolve("bun_test", null));

    var string_default = try parse(gpa, "flaky_attempts \"5\"");
    defer string_default.deinit();
    try std.testing.expectEqual(@as(u32, 5), string_default.flaky_attempts.resolve("bun_test", null));

    var unset = try parse(gpa, "workspace \"w\"");
    defer unset.deinit();
    try std.testing.expectEqual(@as(u32, 1), unset.flaky_attempts.resolve("bun_test", null));

    const bad = [_][]const u8{
        "flaky_attempts 0",
        "flaky_attempts 101",
        "flaky_attempts -1",
        "flaky_attempts 1.5",
        "flaky_attempts true",
        "flaky_attempts \"three\"",
        "flaky_attempts 2 3",
        "flaky_attempts count=2",
        "flaky_attempts 2\nflaky_attempts 3",
        "flaky_attempts { rule \"bun_test\"; }",
        "flaky_attempts { rule \"bun_test\" 0; }",
        "flaky_attempts { rule 3 3; }",
        "flaky_attempts { rule \"a\" 2; rule \"a\" 3; }",
        "flaky_attempts { target \"a\" 2; }",
    };
    for (bad) |src| try std.testing.expectError(error.InvalidWorkspace, parse(gpa, src));
}

test "parse WORKSPACE.kdl rejects malformed toolchains" {
    const gpa = std.testing.allocator;
    const plat = "platform os=\"linux\" arch=\"x86_64\" url=\"u\" sha256=\"0000000000000000000000000000000000000000000000000000000000000001\"";
    const sha = "0000000000000000000000000000000000000000000000000000000000000001";
    const arch_ok = "archive url=\"u\" sha256=\"" ++ sha ++ "\"";
    const bad = [_][]const u8{
        "toolchain \"a\" { " ++ plat ++ " }",
        "toolchain \"a\" version=\"1\"",
        "toolchain \"Bun\" version=\"1\" { " ++ plat ++ " }",
        "toolchain \"a/b\" version=\"1\" { " ++ plat ++ " }",
        "toolchain \"a\" version=\"1\" { " ++ plat ++ " }\ntoolchain \"a\" version=\"2\" { " ++ plat ++ " }",
        "toolchain \"a\" version=\"1\" { " ++ plat ++ "; " ++ plat ++ " }",
        "toolchain \"a\" version=\"1\" { platform os=\"linux\" arch=\"x86_64\" url=\"u\" sha256=\"abc\" }",
        "toolchain \"a\" version=\"1\" { platform os=\"linux\" arch=\"x86_64\" url=\"u\" sha256=\"000000000000000000000000000000000000000000000000000000000000000A\" }",
        "toolchain \"a\" version=\"1\" { platform os=\"linux\" arch=\"x86_64\" sha256=\"0000000000000000000000000000000000000000000000000000000000000001\" }",
        "toolchain \"a\" version=\"1\" { path \"../bin\"; " ++ plat ++ " }",
        "toolchain \"a\" version=\"1\" { path \"/usr/bin\"; " ++ plat ++ " }",
        "toolchain \"a\" version=\"1\" sha256=\"x\" { " ++ plat ++ " }",
        "toolchain \"a\" version=\"1\" { bin \"x\"; " ++ plat ++ " }",
        "toolchain \"a\" version=\"1\" strip_components=-1 { " ++ plat ++ " }",
        "toolchain \"a\" version=\"1\" { platform os=\"linux\" arch=\"x86_64\" }",
        "toolchain \"a\" version=\"1\" { platform os=\"linux\" arch=\"x86_64\" url=\"u\" sha256=\"" ++ sha ++ "\" { " ++ arch_ok ++ " } }",
        "toolchain \"a\" version=\"1\" { platform os=\"linux\" arch=\"x86_64\" { archive url=\"u\" } }",
        "toolchain \"a\" version=\"1\" { platform os=\"linux\" arch=\"x86_64\" { archive url=\"u\" sha256=\"abc\" } }",
        "toolchain \"a\" version=\"1\" { platform os=\"linux\" arch=\"x86_64\" { archive url=\"u\" sha256=\"" ++ sha ++ "\" strip_components=1 } }",
        "toolchain \"a\" version=\"1\" { platform os=\"linux\" arch=\"x86_64\" { archive url=\"u\" sha256=\"" ++ sha ++ "\" { include \"x\" } } }",
        "toolchain \"a\" version=\"1\" { platform os=\"linux\" arch=\"x86_64\" { file url=\"u\" sha256=\"" ++ sha ++ "\" } }",
        "toolchain \"a\" version=\"1\" { platform os=\"linux\" arch=\"x86_64\" { archive url=\"u\" sha256=\"" ++ sha ++ "\" { exclude } } }",
        "toolchain \"a\" version=\"1\" { platform os=\"linux\" arch=\"x86_64\" { archive url=\"u\" sha256=\"" ++ sha ++ "\" { exclude \"/etc\" } } }",
        "toolchain \"rule_scripts\" version=\"1\" { " ++ plat ++ " }",
        "bun_packages \"rule_scripts\" lockfile=\"bun.lock\"",
        "cargo_crates \"rule_scripts\" lockfile=\"Cargo.lock\"",
    };
    for (bad) |src| {
        if (parse(gpa, src)) |ws_ok| {
            var ws = ws_ok;
            ws.deinit();
            std.debug.print("accepted: {s}\n", .{src});
            return error.TestUnexpectedResult;
        } else |_| {}
    }
}

test "parse WORKSPACE.kdl rejects unsafe toolchain paths, lockfiles and external names, naming the value" {
    const gpa = std.testing.allocator;
    const plat = "platform os=\"linux\" arch=\"x86_64\" url=\"u\" sha256=\"0000000000000000000000000000000000000000000000000000000000000001\"";
    const sha = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";
    const cases = [_]struct { src: []const u8, message: []const u8 }{
        .{ .src = "toolchain \"a\" version=\"1\" { path \"bin:/tmp/evil\"; " ++ plat ++ " }", .message = "toolchain 'a' path \"bin:/tmp/evil\"" },
        .{ .src = "toolchain \"a\" version=\"1\" { path \"bin\\\\x\"; " ++ plat ++ " }", .message = "toolchain 'a' path \"bin\\\\x\"" },
        .{ .src = "toolchain \"a\" version=\"1\" { path \"bin\\u{0}x\"; " ++ plat ++ " }", .message = "toolchain 'a' path \"bin\\x00x\"" },
        .{ .src = "toolchain \"a\" version=\"1\" { path \":\"; " ++ plat ++ " }", .message = "toolchain 'a' path \":\"" },
        .{ .src = "bun_packages \"p\" lockfile=\"a:b.lock\"", .message = "bun_packages 'p' lockfile \"a:b.lock\"" },
        .{ .src = "cargo_crates \"c\" lockfile=\"../Cargo.lock\"", .message = "cargo_crates 'c' lockfile \"../Cargo.lock\"" },
        .{ .src = "external { http_archive \"../../etc\" url=\"u\" sha256=\"" ++ sha ++ "\"; }", .message = "http_archive name \"../../etc\"" },
        .{ .src = "external { http_archive \"a/b\" url=\"u\" sha256=\"" ++ sha ++ "\"; }", .message = "http_archive name \"a/b\"" },
        .{ .src = "external { http_archive \"..\" url=\"u\" sha256=\"" ++ sha ++ "\"; }", .message = "http_archive name \"..\"" },
        .{ .src = "external { http_archive \"a\\u{0}b\" url=\"u\" sha256=\"" ++ sha ++ "\"; }", .message = "http_archive name \"a\\x00b\"" },
        .{ .src = "external { http_archive \"\" url=\"u\" sha256=\"" ++ sha ++ "\"; }", .message = "http_archive name \"\"" },
        .{ .src = "external { git_repo \"../x\" url=\"u\" rev=\"r\" tree_sha256=\"" ++ sha ++ "\"; }", .message = "git_repo name \"../x\"" },
        .{ .src = "external { git_repo \"x\" url=\"u\" rev=\"--upload-pack=touch /tmp/p\" tree_sha256=\"" ++ sha ++ "\"; }", .message = "git_repo 'x' rev \"--upload-pack=touch /tmp/p\"" },
        .{ .src = "external { git_repo \"x\" url=\"--config=core.x=y\" rev=\"r\" tree_sha256=\"" ++ sha ++ "\"; }", .message = "git_repo 'x' url \"--config=core.x=y\"" },
    };
    for (cases) |c| {
        var diag = diagnostic.Diagnostic.init(gpa);
        defer diag.deinit();
        if (parseReporting(gpa, c.src, &diag)) |ws_ok| {
            var ws = ws_ok;
            ws.deinit();
            std.debug.print("accepted: {s}\n", .{c.src});
            return error.TestUnexpectedResult;
        } else |err| try std.testing.expectEqual(error.InvalidWorkspace, err);
        const msg = diag.get() orelse {
            std.debug.print("no message for: {s}\n", .{c.src});
            return error.TestUnexpectedResult;
        };
        if (std.mem.indexOf(u8, msg, c.message) == null) {
            std.debug.print("message {s} does not name {s}\n", .{ msg, c.message });
            return error.TestUnexpectedResult;
        }
    }

    var ws = try parse(gpa, "toolchain \"a\" version=\"1\" { path \"bin\" \"lib/x\" \".\"; " ++ plat ++ " }\nexternal { http_archive \"tool-a_1.2\" url=\"u\" sha256=\"" ++ sha ++ "\"; }");
    defer ws.deinit();
    try std.testing.expectEqualStrings("tool-a_1.2", ws.externals[0].name());
}

test "parse WORKSPACE.kdl execution block keeps platforms and properties in declaration order" {
    var ws = try parse(std.testing.allocator,
        \\execution {
        \\    platform os="linux" arch="x86_64" {
        \\        property "OSFamily" "linux"
        \\        property "ISA" "x86-64"
        \\    }
        \\    platform os="linux" arch="aarch64" {
        \\        property "ISA" "aarch64"
        \\        property "container-image" ""
        \\    }
        \\    platform os="macos" arch="aarch64"
        \\}
    );
    defer ws.deinit();
    const ps = ws.execution_platforms;
    try std.testing.expectEqual(@as(usize, 3), ps.len);
    try std.testing.expectEqualStrings("linux", ps[0].os);
    try std.testing.expectEqualStrings("x86_64", ps[0].arch);
    try std.testing.expectEqual(@as(usize, 2), ps[0].properties.len);
    try std.testing.expectEqualStrings("OSFamily", ps[0].properties[0].name);
    try std.testing.expectEqualStrings("linux", ps[0].properties[0].value);
    try std.testing.expectEqualStrings("ISA", ps[0].properties[1].name);
    try std.testing.expectEqualStrings("x86-64", ps[0].properties[1].value);
    try std.testing.expectEqualStrings("aarch64", ps[1].arch);
    try std.testing.expectEqualStrings("ISA", ps[1].properties[0].name);
    try std.testing.expectEqualStrings("container-image", ps[1].properties[1].name);
    try std.testing.expectEqualStrings("", ps[1].properties[1].value);
    try std.testing.expectEqualStrings("macos", ps[2].os);
    try std.testing.expectEqual(@as(usize, 0), ps[2].properties.len);

    var none = try parse(std.testing.allocator, "workspace \"x\"\n");
    defer none.deinit();
    try std.testing.expectEqual(@as(usize, 0), none.execution_platforms.len);
}

test "parse WORKSPACE.kdl rejects malformed execution blocks, naming the fault" {
    const gpa = std.testing.allocator;
    const lx = "platform os=\"linux\" arch=\"x86_64\"";
    const cases = [_]struct { src: []const u8, message: []const u8 }{
        .{ .src = "execution { platform os=\"windoze\" arch=\"x86_64\"; }", .message = "os \"windoze\" is not a known os" },
        .{ .src = "execution { platform os=\"linux\" arch=\"amd64\"; }", .message = "arch \"amd64\" is not a known arch" },
        .{ .src = "execution { " ++ lx ++ "; platform os=\"macos\" arch=\"x86_64\"; " ++ lx ++ " { property \"ISA\" \"x86-64\"; }; }", .message = "platform os=\"linux\" arch=\"x86_64\" more than once" },
        .{ .src = "execution { " ++ lx ++ " { property \"\" \"v\"; }; }", .message = "linux-x86_64 has a `property` with an empty name" },
        .{ .src = "execution { " ++ lx ++ " { property \"ISA\" \"a\"; property \"ISA\" \"b\"; }; }", .message = "sets property \"ISA\" more than once" },
        .{ .src = "execution { " ++ lx ++ " { property \"ISA\"; }; }", .message = "takes exactly a name and a value" },
        .{ .src = "execution { " ++ lx ++ " { property \"ISA\" \"a\" \"b\"; }; }", .message = "takes exactly a name and a value" },
        .{ .src = "execution { " ++ lx ++ " { property \"cpus\" 4; }; }", .message = "must be strings" },
        .{ .src = "execution { " ++ lx ++ " { exec_property \"ISA\" \"a\"; }; }", .message = "unknown node \"exec_property\"" },
        .{ .src = "execution { " ++ lx ++ " { property \"ISA\" \"a\" scope=\"x\"; }; }", .message = "takes exactly a name and a value" },
        .{ .src = "execution { " ++ lx ++ " { property \"ISA\" \"a\" { x; }; }; }", .message = "takes exactly a name and a value" },
        .{ .src = "execution { platform os=4 arch=\"x86_64\"; }", .message = "os= must be a string" },
        .{ .src = "execution { platform os=\"linux\" arch=#true; }", .message = "arch= must be a string" },
        .{ .src = "execution { \"\\u{1b}]0;x\\u{7}\" os=\"linux\" arch=\"x86_64\"; }", .message = "unknown node \"\\x1b]0;x\\x07\"" },
        .{ .src = "execution { worker os=\"linux\" arch=\"x86_64\"; }", .message = "unknown node \"worker\"" },
        .{ .src = "execution { platform os=\"linux\" arch=\"x86_64\" cpu=\"x\"; }", .message = "unknown property \"cpu\"" },
        .{ .src = "execution { platform os=\"linux\"; }", .message = "needs os= and arch=" },
        .{ .src = "execution { platform os=\"linux\" os=\"macos\" arch=\"x86_64\"; }", .message = "sets os= more than once" },
        .{ .src = "execution { platform \"linux-x86_64\"; }", .message = "takes only os= and arch=" },
        .{ .src = "execution { }", .message = "declares no platform" },
        .{ .src = "execution \"remote\" { " ++ lx ++ "; }", .message = "`execution` takes no arguments" },
        .{ .src = "execution { " ++ lx ++ "; }\nexecution { platform os=\"linux\" arch=\"aarch64\"; }", .message = "more than one `execution` block" },
    };
    for (cases) |c| {
        var diag = diagnostic.Diagnostic.init(gpa);
        defer diag.deinit();
        if (parseReporting(gpa, c.src, &diag)) |ws_ok| {
            var ws = ws_ok;
            ws.deinit();
            std.debug.print("accepted: {s}\n", .{c.src});
            return error.TestUnexpectedResult;
        } else |err| try std.testing.expectEqual(error.InvalidWorkspace, err);
        const msg = diag.get() orelse {
            std.debug.print("no message for: {s}\n", .{c.src});
            return error.TestUnexpectedResult;
        };
        if (std.mem.indexOf(u8, msg, c.message) == null) {
            std.debug.print("message {s} does not name {s}\n", .{ msg, c.message });
            return error.TestUnexpectedResult;
        }
    }
}

test "parse WORKSPACE.kdl rules block naming a pinned archive" {
    const gpa = std.testing.allocator;
    const sha = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    var ws = try parse(gpa, "rules {\n    http_archive url=\"https://example.invalid/r.tar.gz\" sha256=\"" ++ sha ++ "\"\n}\n");
    defer ws.deinit();
    try std.testing.expectEqualStrings("https://example.invalid/r.tar.gz", ws.rules_archive.?.url);
    try std.testing.expectEqualStrings(sha, ws.rules_archive.?.sha256);
    try std.testing.expect(ws.rules_dir == null);

    const archive = "rules { http_archive url=\"u\" sha256=\"" ++ sha ++ "\"; }";
    const invalid = [_][]const u8{
        "rules_dir \"r\"\n" ++ archive,
        archive ++ "\n" ++ archive,
        "rules { }",
        "rules { http_archive url=\"u\"; }",
        "rules { http_archive sha256=\"" ++ sha ++ "\"; }",
        "rules { http_archive url=\"u\" sha256=\"" ++ sha[0..63] ++ "\"; }",
        "rules { http_archive url=\"u\" sha256=\"0123456789ABCDEF0123456789abcdef0123456789abcdef0123456789abcdef\"; }",
        "rules { http_archive url=\"u\" sha256=\"" ++ sha ++ "\" strip_prefix=\"x\"; }",
        "rules { http_archive \"name\" url=\"u\" sha256=\"" ++ sha ++ "\"; }",
        "rules { git_repo url=\"u\" rev=\"r\"; }",
        "rules { http_archive url=\"u\" sha256=\"" ++ sha ++ "\"; http_archive url=\"v\" sha256=\"" ++ sha ++ "\"; }",
        "rules { http_archive { url \"u\"; sha256 \"" ++ sha ++ "\"; }; }",
        "rules \"x\" { http_archive url=\"u\" sha256=\"" ++ sha ++ "\"; }",
    };
    for (invalid) |src| {
        var diag = diagnostic.Diagnostic.init(gpa);
        defer diag.deinit();
        if (parseReporting(gpa, src, &diag)) |ok| {
            var cfg = ok;
            cfg.deinit();
            std.debug.print("accepted: {s}\n", .{src});
            return error.TestUnexpectedResult;
        } else |err| try std.testing.expectEqual(error.InvalidWorkspace, err);
    }
}

test "parse WORKSPACE.kdl rules_dir" {
    var ws = try parse(std.testing.allocator,
        \\workspace "x"
        \\rules_dir "tools/rules/"
    );
    defer ws.deinit();
    try std.testing.expectEqualStrings("tools/rules", ws.rules_dir.?);

    var none = try parse(std.testing.allocator, "workspace \"x\"\n");
    defer none.deinit();
    try std.testing.expect(none.rules_dir == null);

    const outside = [_][2][]const u8{
        .{ "rules_dir \"/abs//rules/\"", "/abs/rules" },
        .{ "rules_dir \"../outside/\"", "../outside" },
        .{ "rules_dir \"../../libs/./roc/../roc/build-rules\"", "../../libs/roc/build-rules" },
        .{ "rules_dir \"tools/../../shared\"", "../shared" },
        .{ "rules_dir \"./tools//rules\"", "tools/rules" },
    };
    for (outside) |case| {
        var cfg = try parse(std.testing.allocator, case[0]);
        defer cfg.deinit();
        try std.testing.expectEqualStrings(case[1], cfg.rules_dir.?);
    }

    const invalid = [_][]const u8{
        "rules_dir \"\"",
        "rules_dir \"a\"\nrules_dir \"b\"",
        "rules_dir 1",
        "rules_dir",
    };
    for (invalid) |src| {
        try std.testing.expectError(error.InvalidWorkspace, parse(std.testing.allocator, src));
    }
}

test "parse WORKSPACE.kdl tags vocabulary and affected global_inputs" {
    var ws = try parse(std.testing.allocator,
        \\workspace "x"
        \\tags {
        \\    tag "slow" "flaky"
        \\    key "owner"
        \\    key "env" "dev" "staging" "prod"
        \\    derive "stacks/projects/{project}/aws/{env}/{region}"
        \\    key "project"
        \\    key "region"
        \\}
        \\affected {
        \\    global_inputs "sindri" "apps/sindri/**"
        \\    global_inputs "mise.toml"
        \\}
    );
    defer ws.deinit();

    try std.testing.expect(ws.tags.declared);
    try ws.tags.validateTag("flaky");
    try ws.tags.validateTag("owner=alice");
    try ws.tags.validateTag("env=staging");
    try std.testing.expectError(error.UndeclaredTag, ws.tags.validateTag("env=qa"));
    try std.testing.expectError(error.UndeclaredTag, ws.tags.validateTag("fast"));
    try std.testing.expectEqual(@as(usize, 1), ws.tags.derive.len);

    try std.testing.expectEqual(@as(usize, 3), ws.global_inputs.len);
    try std.testing.expectEqualStrings("apps/sindri/**", ws.global_inputs[1]);
    try std.testing.expectEqualStrings("mise.toml", ws.global_inputs[2]);

    var none = try parse(std.testing.allocator, "workspace \"x\"\n");
    defer none.deinit();
    try std.testing.expect(!none.tags.declared);
    try std.testing.expectError(error.UndeclaredTag, none.tags.validateTag("slow"));
    try std.testing.expectEqual(@as(usize, 0), none.global_inputs.len);

    var empty = try parse(std.testing.allocator, "tags {\n}\n");
    defer empty.deinit();
    try std.testing.expect(empty.tags.declared);
}

test "parse WORKSPACE.kdl sync resolvers" {
    var ws = try parse(std.testing.allocator,
        \\sync {
        \\    resolver "typescript" wasm="//libs/zig/sync-ts:wasm" {
        \\        include "apps/**" "libs/ts/**"
        \\        exclude "apps/legacy/**"
        \\    }
        \\    resolver "fixture" wasm="tools/fixture.wasm" {
        \\        include "**"
        \\    }
        \\    resolver "pinned" url="https://example.com/sync-ts.wasm" sha256="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef" {
        \\        include "tools/**"
        \\    }
        \\}
    );
    defer ws.deinit();
    try std.testing.expectEqual(3, ws.sync_resolvers.len);
    const ts = ws.sync_resolvers[0];
    try std.testing.expectEqualStrings("typescript", ts.name);
    try std.testing.expectEqualStrings("//libs/zig/sync-ts:wasm", ts.module.label);
    try std.testing.expectEqualStrings("libs/ts/**", ts.include[1]);
    try std.testing.expectEqualStrings("apps/legacy/**", ts.exclude[0]);
    try std.testing.expectEqualStrings("tools/fixture.wasm", ws.sync_resolvers[1].module.path);
    const pinned = ws.sync_resolvers[2].module.http;
    try std.testing.expectEqualStrings("https://example.com/sync-ts.wasm", pinned.url);
    try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef", pinned.sha256);
    try std.testing.expectEqualStrings("tools/**", ws.sync_resolvers[2].include[0]);

    const invalid = [_][]const u8{
        "sync {\n    resolver \"a\" wasm=\"a.wasm\"\n}",
        "sync {\n    resolver \"a\" { include \"**\" }\n}",
        "sync {\n    resolver \"a\" wasm=\"/abs.wasm\" { include \"**\" }\n}",
        "sync {\n    resolver \"a\" wasm=\"a.wasm\" { include \"/abs/**\" }\n}",
        "sync {\n    resolver \"a\" wasm=\"a.wasm\" { only \"**\" }\n}",
        "sync {\n    resolver \"a\" wasm=\"a.wasm\" { include \"**\" }\n    resolver \"a\" wasm=\"b.wasm\" { include \"**\" }\n}",
        "sync {\n    other \"x\"\n}",
        "sync {\n}\nsync {\n}",
    };
    for (invalid) |src| {
        try std.testing.expectError(error.InvalidWorkspace, parse(std.testing.allocator, src));
    }
}

test "parse WORKSPACE.kdl refuses a sync resolver without exactly one well-formed module source" {
    const sha = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const cases = [_]struct { props: []const u8, msg: ?[]const u8 }{
        .{ .props = "url=\"https://x/r.wasm\"", .msg = "sync resolver \"r\" takes either `wasm=\"<path or //label>\"` or `url=\"<url>\" sha256=\"<64 lowercase hex>\"`" },
        .{ .props = "sha256=\"" ++ sha ++ "\"", .msg = "sync resolver \"r\" takes either `wasm=\"<path or //label>\"` or `url=\"<url>\" sha256=\"<64 lowercase hex>\"`" },
        .{ .props = "url=\"\" sha256=\"" ++ sha ++ "\"", .msg = "sync resolver \"r\" takes either `wasm=\"<path or //label>\"` or `url=\"<url>\" sha256=\"<64 lowercase hex>\"`" },
        .{ .props = "url=\"https://x/r.wasm\" sha256=\"0123456789ABCDEF0123456789abcdef0123456789abcdef0123456789abcdef\"", .msg = "sync resolver \"r\" takes either `wasm=\"<path or //label>\"` or `url=\"<url>\" sha256=\"<64 lowercase hex>\"`" },
        .{ .props = "url=\"https://x/r.wasm\" sha256=\"0123\"", .msg = "sync resolver \"r\" takes either `wasm=\"<path or //label>\"` or `url=\"<url>\" sha256=\"<64 lowercase hex>\"`" },
        .{ .props = "wasm=\"r.wasm\" url=\"https://x/r.wasm\" sha256=\"" ++ sha ++ "\"", .msg = "sync resolver \"r\" takes either `wasm=\"<path or //label>\"` or `url=\"<url>\" sha256=\"<64 lowercase hex>\"`, not both" },
        .{ .props = "wasm=\"r.wasm\" sha256=\"" ++ sha ++ "\"", .msg = "sync resolver \"r\" takes either `wasm=\"<path or //label>\"` or `url=\"<url>\" sha256=\"<64 lowercase hex>\"`, not both" },
        .{ .props = "url=\"https://x/r.wasm\" sha256=\"" ++ sha ++ "\" checksum=\"x\"", .msg = "sync resolver \"r\" takes either `wasm=\"<path or //label>\"` or `url=\"<url>\" sha256=\"<64 lowercase hex>\"`; 'checksum' is not one of its properties" },
        .{ .props = "url=\"https://x/r.wasm\" url=\"https://y/r.wasm\" sha256=\"" ++ sha ++ "\"", .msg = null },
        .{ .props = "url=1 sha256=\"" ++ sha ++ "\"", .msg = null },
    };
    for (cases) |c| {
        const src = try std.fmt.allocPrint(std.testing.allocator, "sync {{\n    resolver \"r\" {s} {{ include \"**\" }}\n}}", .{c.props});
        defer std.testing.allocator.free(src);
        var diag = diagnostic.Diagnostic.init(std.testing.allocator);
        defer diag.deinit();
        try std.testing.expectError(error.InvalidWorkspace, parseReporting(std.testing.allocator, src, &diag));
        if (c.msg) |m| try std.testing.expectEqualStrings(m, diag.get().?);
    }
}

test "parse WORKSPACE.kdl rejects malformed tags and affected blocks" {
    const invalid = [_][]const u8{
        "tags {\n    bogus \"x\"\n}",
        "tags {\n    tag 1\n}",
        "tags {\n    tag\n}",
        "tags {\n    tag \"env=prod\"\n}",
        "tags {\n    tag \"has space\"\n}",
        "tags {\n    tag \"slow\" \"slow\"\n}",
        "tags {\n    key \"env\"\n    key \"env\" \"prod\"\n}",
        "tags {\n    key \"env\" \"a|b\"\n}",
        "tags {\n    derive \"stacks/{}\"\n}",
        "tags {\n    derive \"stacks/{env}\"\n}",
        "tags \"x\" {\n}",
        "tags {\n}\ntags {\n}",
        "affected {\n    global_inputs\n}",
        "affected {\n    global_inputs true\n}",
        "affected {\n    global_inputs \"/abs/**\"\n}",
        "affected {\n    other \"x\"\n}",
        "affected {\n}\naffected {\n}",
    };
    for (invalid) |src| {
        try std.testing.expectError(error.InvalidWorkspace, parse(std.testing.allocator, src));
    }
}

test "parse WORKSPACE.kdl rules_overlay over either base" {
    const gpa = std.testing.allocator;
    const sha = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    var ws = try parse(gpa, "rules_dir \"rules\"\nrules_overlay \"./tools//rules/\" {\n    override \"terraform_plan\"\n    override \"zig_test\"\n}\n");
    defer ws.deinit();
    const overlay = ws.rules_overlay.?;
    try std.testing.expectEqualStrings("tools/rules", overlay.dir);
    try std.testing.expectEqual(@as(usize, 2), overlay.overrides.len);
    try std.testing.expect(overlay.replaces("terraform_plan") and overlay.replaces("zig_test") and !overlay.replaces("genrule"));

    var archive = try parse(gpa, "rules { http_archive url=\"u\" sha256=\"" ++ sha ++ "\"; }\nrules_overlay \"overlay\"\n");
    defer archive.deinit();
    try std.testing.expectEqualStrings("overlay", archive.rules_overlay.?.dir);
    try std.testing.expectEqual(@as(usize, 0), archive.rules_overlay.?.overrides.len);

    const invalid = [_]struct { src: []const u8, message: []const u8 }{
        .{ .src = "rules_overlay \"overlay\"", .message = "no base rules" },
        .{ .src = "rules_dir \"r\"\nrules_overlay \"a\"\nrules_overlay \"b\"", .message = "more than one `rules_overlay`" },
        .{ .src = "rules_dir \"r\"\nrules_overlay \"../outside\"", .message = "must be a directory inside the workspace" },
        .{ .src = "rules_dir \"r\"\nrules_overlay \"/abs\"", .message = "must be a directory inside the workspace" },
        .{ .src = "rules_dir \"r\"\nrules_overlay \".\"", .message = "must be a directory inside the workspace" },
        .{ .src = "rules_dir \"r\"\nrules_overlay \"\"", .message = "must be a directory inside the workspace" },
        .{ .src = "rules_dir \"r\"\nrules_overlay \"a/../..\"", .message = "must be a directory inside the workspace" },
        .{ .src = "rules_dir \"r\"\nrules_overlay", .message = "takes an optional block" },
        .{ .src = "rules_dir \"r\"\nrules_overlay \"o\" path=\"x\"", .message = "takes an optional block" },
        .{ .src = "rules_dir \"r\"\nrules_overlay \"o\" { replace \"x\"; }", .message = "'replace' is not one" },
        .{ .src = "rules_dir \"r\"\nrules_overlay \"o\" { override \"a\" \"b\"; }", .message = "'override' is not one" },
        .{ .src = "rules_dir \"r\"\nrules_overlay \"o\" { override \"Bad-name\"; }", .message = "is not a rule name" },
        .{ .src = "rules_dir \"r\"\nrules_overlay \"o\" { override \"x\"; override \"x\"; }", .message = "overrides rule 'x' twice" },
    };
    for (invalid) |c| {
        var diag = diagnostic.Diagnostic.init(gpa);
        defer diag.deinit();
        try std.testing.expectError(error.InvalidWorkspace, parseReporting(gpa, c.src, &diag));
        const got = diag.get() orelse "";
        if (std.mem.indexOf(u8, got, c.message) == null) {
            std.debug.print("source: {s}\nmessage: {s}\n", .{ c.src, got });
            return error.TestUnexpectedResult;
        }
    }
}
