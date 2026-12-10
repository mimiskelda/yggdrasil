const std = @import("std");
const Io = std.Io;
const kdl = @import("kdl");
const glob_match = @import("glob_match.zig");
const tags_mod = @import("target_tags.zig");
const timeout_mod = @import("timeout.zig");
const attempts_mod = @import("attempts.zig");
const diagnostic = @import("../diagnostic/diagnostic.zig");
const kdl_report = @import("kdl_report.zig");
const validate = @import("validate.zig");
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

pub const PluginModule = union(enum) {
    path: []const u8,
    label: []const u8,
    http: RulesArchive,
};

pub const SyncSkip = struct {
    rules: []const []const u8,
    in: ?[]const u8 = null,
};

pub const SyncOptionValue = union(enum) {
    string: []const u8,
    bool: bool,
};

pub const SyncOption = struct {
    name: []const u8,
    values: []const SyncOptionValue,
};

pub const SyncResolverSpec = struct {
    name: []const u8,
    module: PluginModule,
    include: []const []const u8,
    exclude: []const []const u8 = &.{},
    skips: []const SyncSkip = &.{},
    options: []const SyncOption = &.{},
};

pub const PluginStoreSpec = struct {
    name: []const u8,
    plugin: []const u8,
    module: PluginModule,
    lockfile: []const u8,
    lockfiles: []const []const u8,
};

pub const PluginSpec = struct {
    name: []const u8,
    module: PluginModule,
};

pub const AffectedPluginSpec = struct {
    name: []const u8,
    module: PluginModule,
    claims: []const []const u8,
};

pub const WorkspaceConfig = struct {
    arena: std.heap.ArenaAllocator,
    name: ?[]const u8,
    visibility_rules: []const AllowDepsRule,
    has_visibility_block: bool,
    externals: []const HttpArchiveSpec,
    toolchains: []const ToolchainSpec = &.{},
    rules_dir: ?[]const u8 = null,
    rules_archive: ?RulesArchive = null,
    rules_overlay: ?RulesOverlay = null,
    tags: tags_mod.Vocabulary = .{},
    global_inputs: []const []const u8 = &.{},
    timeouts: timeout_mod.Timeouts = .{},
    flaky_attempts: attempts_mod.Attempts = .{},
    sync_resolvers: []const SyncResolverSpec = &.{},
    plugin_stores: []const PluginStoreSpec = &.{},
    affected_plugins: []const AffectedPluginSpec = &.{},
    plugins: []const PluginSpec = &.{},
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

    pub fn findPlugin(self: *const WorkspaceConfig, plugin_name: []const u8) ?PluginSpec {
        for (self.plugins) |p| {
            if (std.mem.eql(u8, p.name, plugin_name)) return p;
        }
        return null;
    }

    pub fn findPluginStore(self: *const WorkspaceConfig, store_name: []const u8) ?PluginStoreSpec {
        for (self.plugin_stores) |s| {
            if (std.mem.eql(u8, s.name, store_name)) return s;
        }
        return null;
    }

    pub fn findExternal(self: *const WorkspaceConfig, ext_name: []const u8) ?HttpArchiveSpec {
        for (self.externals) |ext| {
            if (std.mem.eql(u8, ext.name, ext_name)) return ext;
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

const workspace_file = "WORKSPACE.kdl";

const top_level_nodes = "`workspace`, `rules_dir`, `rules`, `rules_overlay`, `tags`, `plugin`, `affected`, `timeout`, `flaky_attempts`, `visibility`, `execution`, `toolchain` and `external`";

fn reportNodeError(d: *diagnostic.Diagnostic, source: []const u8, node: kdl.Node, before: ?[]const u8) void {
    const now = d.get();
    if (now != null and now.?.ptr != if (before) |b| b.ptr else null) {
        const msg = now.?;
        const unlocated = workspace_file ++ ": ";
        if (std.mem.startsWith(u8, msg, workspace_file ++ ":") and !std.mem.startsWith(u8, msg, unlocated)) return;
        const text = if (std.mem.startsWith(u8, msg, unlocated)) msg[unlocated.len..] else msg;
        kdl_report.at(d, workspace_file, source, node.name_span.start, "{s}", .{text});
    } else {
        kdl_report.at(d, workspace_file, source, node.name_span.start, "invalid `{f}` node", .{std.zig.fmtString(node.name)});
    }
}

fn reject(diag: ?*diagnostic.Diagnostic, comptime fmt: []const u8, args: anytype) error{InvalidWorkspace} {
    diagnostic.report(diag, workspace_file ++ ": " ++ fmt, args);
    return error.InvalidWorkspace;
}

fn once(diag: ?*diagnostic.Diagnostic, seen: bool, comptime node_name: []const u8) error{InvalidWorkspace}!void {
    if (seen) return reject(diag, "`" ++ node_name ++ "` appears more than once; a workspace has at most one", .{});
}

pub fn parse(allocator: Allocator, source: []const u8) WorkspaceError!WorkspaceConfig {
    return parseReporting(allocator, source, null);
}

pub fn parseReporting(allocator: Allocator, source: []const u8, diag: ?*diagnostic.Diagnostic) WorkspaceError!WorkspaceConfig {
    var doc = try kdl_report.parse(allocator, workspace_file, source, diag);
    defer doc.deinit();

    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    var name: ?[]const u8 = null;
    var rules: std.ArrayList(AllowDepsRule) = .empty;
    var externals: std.ArrayList(HttpArchiveSpec) = .empty;
    var toolchains: std.ArrayList(ToolchainSpec) = .empty;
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
    var sync_resolvers: std.ArrayList(SyncResolverSpec) = .empty;
    var plugin_stores: std.ArrayList(PluginStoreSpec) = .empty;
    var affected_plugins: std.ArrayList(AffectedPluginSpec) = .empty;
    var plugin_names: std.ArrayList([]const u8) = .empty;
    var plugins: std.ArrayList(PluginSpec) = .empty;
    var execution_platforms: ?[]const ExecutionPlatform = null;

    for (doc.nodes) |node| {
        const before = if (diag) |d| d.get() else null;
        errdefer if (diag) |d| reportNodeError(d, source, node, before);
        if (std.mem.eql(u8, node.name, "workspace")) {
            if (node.args.len > 0) {
                if (node.args[0].asString()) |s| {
                    name = try a.dupe(u8, s);
                }
            } else if (node.getStringProperty("name")) |s| {
                name = try a.dupe(u8, s);
            }
        } else if (std.mem.eql(u8, node.name, "rules_dir")) {
            try once(diag, rules_dir != null, "rules_dir");
            rules_dir = try parseRulesDir(a, node, diag);
        } else if (std.mem.eql(u8, node.name, "rules")) {
            try once(diag, rules_archive != null, "rules");
            rules_archive = try parseRulesBlock(a, node, diag);
        } else if (std.mem.eql(u8, node.name, "rules_overlay")) {
            if (rules_overlay != null) {
                diagnostic.report(diag, "WORKSPACE.kdl names more than one `rules_overlay`; a workspace has at most one overlay directory", .{});
                return error.InvalidWorkspace;
            }
            rules_overlay = try parseRulesOverlay(a, node, diag);
        } else if (std.mem.eql(u8, node.name, "tags")) {
            try once(diag, vocab != null, "tags");
            vocab = try parseTagsBlock(a, node, diag);
        } else if (std.mem.eql(u8, node.name, "plugin")) {
            try plugins.append(a, try parsePlugin(a, node, &plugin_names, &sync_resolvers, &plugin_stores, &affected_plugins, diag));
        } else if (std.mem.eql(u8, node.name, "affected")) {
            try once(diag, global_inputs != null, "affected");
            global_inputs = try parseAffectedBlock(a, node, diag);
        } else if (std.mem.eql(u8, node.name, "timeout")) {
            try once(diag, timeouts != null, "timeout");
            timeouts = try parseTimeoutBlock(a, node, diag);
        } else if (std.mem.eql(u8, node.name, "flaky_attempts")) {
            try once(diag, flaky_attempts != null, "flaky_attempts");
            flaky_attempts = try parseAttemptsBlock(a, node, diag);
        } else if (std.mem.eql(u8, node.name, "visibility")) {
            has_visibility_block = true;
            try parseVisibilityBlock(a, node, &rules, diag);
        } else if (std.mem.eql(u8, node.name, "execution")) {
            if (execution_platforms != null) {
                diagnostic.report(diag, "WORKSPACE.kdl declares more than one `execution` block", .{});
                return error.InvalidWorkspace;
            }
            execution_platforms = try parseExecutionBlock(a, node, diag);
        } else if (std.mem.eql(u8, node.name, "toolchain")) {
            const spec = try parseToolchain(a, node, diag);
            for (toolchains.items) |tc| {
                if (std.mem.eql(u8, tc.name, spec.name)) return reject(diag, "toolchain \"{s}\" is declared more than once", .{spec.name});
            }
            try toolchains.append(a, spec);
        } else if (std.mem.eql(u8, node.name, "external")) {
            if (node.args.len != 0 or node.properties.len != 0) return reject(diag, "`external` takes no arguments or properties; declare each archive as an `http_archive` child", .{});
            for (node.children) |child| {
                if (std.mem.eql(u8, child.name, "http_archive")) {
                    const spec = try parseHttpArchive(a, child, diag);
                    const gop = try ext_names.getOrPut(allocator, spec.name);
                    if (gop.found_existing) return reject(diag, "external \"{s}\" is declared more than once", .{spec.name});
                    try externals.append(a, spec);
                } else if (std.mem.eql(u8, child.name, "git_repo")) {
                    const git_name = if (child.args.len > 0) child.args[0].asString() orelse "" else "";
                    diagnostic.report(diag, "WORKSPACE.kdl: external git_repo \"{f}\" is no longer supported; remove it (only http_archive externals remain)", .{std.zig.fmtString(git_name)});
                    return error.InvalidWorkspace;
                } else {
                    return reject(diag, "unknown node \"{f}\" in `external` (expected `http_archive`)", .{std.zig.fmtString(child.name)});
                }
            }
        } else {
            if (diag) |d| kdl_report.at(d, workspace_file, source, node.name_span.start, "unknown node \"{f}\" is not read: remove it or correct its name (WORKSPACE.kdl accepts {s})", .{ std.zig.fmtString(node.name), top_level_nodes });
            return error.InvalidWorkspace;
        }
    }
    if (rules_dir != null and rules_archive != null) {
        diagnostic.report(diag, "WORKSPACE.kdl names two rules sources: keep either `rules_dir` or the `rules` block", .{});
        return error.InvalidWorkspace;
    }
    {
        var names = std.StringHashMapUnmanaged(void).empty;
        defer names.deinit(allocator);
        for (toolchains.items) |tc| try names.put(allocator, tc.name, {});
        for (plugin_stores.items) |ps| {
            if ((try names.getOrPut(allocator, ps.name)).found_existing) {
                diagnostic.report(diag, "WORKSPACE.kdl: store \"{s}\" (plugin \"{s}\") takes a name a toolchain or another store already has", .{ ps.name, ps.plugin });
                return error.InvalidWorkspace;
            }
        }
        if (names.contains(rule_scripts_mount)) {
            diagnostic.report(diag, "WORKSPACE.kdl: '{s}' is reserved for the rules root's scripts/ mount; no toolchain or plugin store may take that name", .{rule_scripts_mount});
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
        .rules_dir = rules_dir,
        .rules_archive = rules_archive,
        .rules_overlay = rules_overlay,
        .tags = vocab orelse .{},
        .global_inputs = global_inputs orelse &.{},
        .timeouts = timeouts orelse .{},
        .flaky_attempts = flaky_attempts orelse .{},
        .sync_resolvers = try sync_resolvers.toOwnedSlice(a),
        .plugin_stores = try plugin_stores.toOwnedSlice(a),
        .affected_plugins = try affected_plugins.toOwnedSlice(a),
        .plugins = try plugins.toOwnedSlice(a),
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
    try requireKnownPlatform(diag, "execution", os_v, arch_v);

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

fn parseTimeoutBlock(a: Allocator, node: kdl.Node, diag: ?*diagnostic.Diagnostic) WorkspaceError!timeout_mod.Timeouts {
    const usage = "`timeout [\"<default>\"]` takes at most one duration and `rule \"<rule>\" \"<duration>\"` children";
    if (node.args.len > 1 or node.properties.len != 0) return reject(diag, "{s}", .{usage});
    var out: timeout_mod.Timeouts = .{};
    if (node.args.len == 1) {
        const text = node.args[0].asString() orelse return reject(diag, "{s}", .{usage});
        out.default = try durationOf(diag, text);
    }
    var rules: std.ArrayList(timeout_mod.RuleTimeout) = .empty;
    for (node.children) |child| {
        if (!std.mem.eql(u8, child.name, "rule")) return reject(diag, "unknown node \"{f}\" in `timeout` (expected `rule`)", .{std.zig.fmtString(child.name)});
        const args = try stringArgs(a, child, diag);
        if (args.len != 2) return reject(diag, "{s}", .{usage});
        for (rules.items) |r| {
            if (std.mem.eql(u8, r.rule, args[0])) return reject(diag, "`timeout` sets rule \"{f}\" more than once", .{std.zig.fmtString(args[0])});
        }
        try rules.append(a, .{ .rule = args[0], .limit = try durationOf(diag, args[1]) });
    }
    out.rules = try rules.toOwnedSlice(a);
    return out;
}

fn durationOf(diag: ?*diagnostic.Diagnostic, text: []const u8) error{InvalidWorkspace}!timeout_mod.Limit {
    return timeout_mod.parse(text) catch reject(diag, "timeout \"{f}\" is not a duration: a positive whole number of s, m or h (such as 90s, 20m or 1h), or none", .{std.zig.fmtString(text)});
}

fn parseAttemptsBlock(a: Allocator, node: kdl.Node, diag: ?*diagnostic.Diagnostic) WorkspaceError!attempts_mod.Attempts {
    const usage = "`flaky_attempts [<default>]` takes at most one count and `rule \"<rule>\" <count>` children";
    if (node.args.len > 1 or node.properties.len != 0) return reject(diag, "{s}", .{usage});
    var out: attempts_mod.Attempts = .{};
    if (node.args.len == 1) out.default = try attemptsOf(diag, node.args[0]);
    var rules: std.ArrayList(attempts_mod.RuleAttempts) = .empty;
    for (node.children) |child| {
        if (!std.mem.eql(u8, child.name, "rule")) return reject(diag, "unknown node \"{f}\" in `flaky_attempts` (expected `rule`)", .{std.zig.fmtString(child.name)});
        if (child.args.len != 2 or child.properties.len != 0 or child.children.len != 0) return reject(diag, "{s}", .{usage});
        const rule = child.args[0].asString() orelse return reject(diag, "{s}", .{usage});
        for (rules.items) |r| {
            if (std.mem.eql(u8, r.rule, rule)) return reject(diag, "`flaky_attempts` sets rule \"{f}\" more than once", .{std.zig.fmtString(rule)});
        }
        try rules.append(a, .{ .rule = try a.dupe(u8, rule), .count = try attemptsOf(diag, child.args[1]) });
    }
    out.rules = try rules.toOwnedSlice(a);
    return out;
}

fn attemptsOf(diag: ?*diagnostic.Diagnostic, value: kdl.Value) error{InvalidWorkspace}!u32 {
    return switch (value) {
        .integer => |n| attempts_mod.fromInt(n),
        .string => |s| attempts_mod.parse(s),
        else => error.InvalidAttempts,
    } catch reject(diag, "`flaky_attempts` counts are whole numbers from 1 to {d}", .{attempts_mod.max_count});
}

fn stringArgs(a: Allocator, node: kdl.Node, diag: ?*diagnostic.Diagnostic) WorkspaceError![]const []const u8 {
    if (node.args.len == 0 or node.properties.len != 0 or node.children.len != 0) return reject(diag, "`{f}` takes one or more strings and no properties or children", .{std.zig.fmtString(node.name)});
    const out = try a.alloc([]const u8, node.args.len);
    for (node.args, 0..) |arg, i| {
        out[i] = try a.dupe(u8, arg.asString() orelse return reject(diag, "`{f}` takes only strings", .{std.zig.fmtString(node.name)}));
    }
    return out;
}

fn requireRelativeGlobs(diag: ?*diagnostic.Diagnostic, node_name: []const u8, patterns: []const []const u8) error{InvalidWorkspace}!void {
    for (patterns) |pattern| {
        if (pattern.len == 0 or pattern[0] == '/') return reject(diag, "`{f}` pattern \"{f}\" must be a non-empty workspace-relative glob", .{ std.zig.fmtString(node_name), std.zig.fmtString(pattern) });
    }
}

fn hasDuplicate(items: []const []const u8) bool {
    for (items, 0..) |x, i| {
        for (items[0..i]) |y| {
            if (std.mem.eql(u8, x, y)) return true;
        }
    }
    return false;
}

fn parseTagsBlock(a: Allocator, node: kdl.Node, diag: ?*diagnostic.Diagnostic) WorkspaceError!tags_mod.Vocabulary {
    if (node.args.len != 0 or node.properties.len != 0) return reject(diag, "`tags` takes no arguments or properties; declare `tag`, `key` and `derive` children", .{});

    var plain: std.ArrayList([]const u8) = .empty;
    var keys: std.ArrayList(tags_mod.KeyDecl) = .empty;
    var derive: std.ArrayList([]const u8) = .empty;

    for (node.children) |child| {
        const is_tag = std.mem.eql(u8, child.name, "tag");
        const is_key = std.mem.eql(u8, child.name, "key");
        if (!is_tag and !is_key and !std.mem.eql(u8, child.name, "derive")) return reject(diag, "unknown node \"{f}\" in `tags` (expected `tag`, `key` or `derive`)", .{std.zig.fmtString(child.name)});
        const args = try stringArgs(a, child, diag);
        if (is_tag or is_key) {
            for (args) |t| {
                if (!tags_mod.isValidName(t)) return reject(diag, "tag name \"{f}\" must be letters, digits, '_', '-', '.', '/' or ':'", .{std.zig.fmtString(t)});
            }
        }
        if (is_tag) {
            try plain.appendSlice(a, args);
        } else if (is_key) {
            for (keys.items) |k| {
                if (std.mem.eql(u8, k.key, args[0])) return reject(diag, "`tags` declares key \"{s}\" more than once", .{args[0]});
            }
            const values = args[1..];
            if (hasDuplicate(values)) return reject(diag, "`tags` key \"{s}\" lists a value more than once", .{args[0]});
            try keys.append(a, .{ .key = args[0], .values = values });
        } else {
            for (args) |tpl| {
                tags_mod.validateTemplate(tpl) catch return reject(diag, "`derive` template \"{f}\" must be non-empty '/'-separated segments, each `{{key}}` at most once", .{std.zig.fmtString(tpl)});
                try derive.append(a, tpl);
            }
        }
    }
    if (hasDuplicate(plain.items)) return reject(diag, "`tags` declares a tag more than once", .{});
    if (hasDuplicate(derive.items)) return reject(diag, "`tags` declares a `derive` template more than once", .{});

    const vocab: tags_mod.Vocabulary = .{
        .declared = true,
        .plain = try plain.toOwnedSlice(a),
        .keys = try keys.toOwnedSlice(a),
        .derive = try derive.toOwnedSlice(a),
    };
    var culprit: []const u8 = "";
    vocab.checkDerive(&culprit) catch return reject(diag, "`derive` names \"{f}\", which is not a declared `key`", .{std.zig.fmtString(culprit)});
    return vocab;
}

fn parseAffectedBlock(a: Allocator, node: kdl.Node, diag: ?*diagnostic.Diagnostic) WorkspaceError![]const []const u8 {
    if (node.args.len != 0 or node.properties.len != 0) return reject(diag, "`affected` takes no arguments or properties; declare `global_inputs` children", .{});
    var inputs: std.ArrayList([]const u8) = .empty;
    for (node.children) |child| {
        if (!std.mem.eql(u8, child.name, "global_inputs")) return reject(diag, "unknown node \"{f}\" in `affected` (expected `global_inputs`)", .{std.zig.fmtString(child.name)});
        const patterns = try stringArgs(a, child, diag);
        try requireRelativeGlobs(diag, child.name, patterns);
        try inputs.appendSlice(a, patterns);
    }
    return inputs.toOwnedSlice(a);
}

fn parseVisibilityBlock(a: Allocator, node: kdl.Node, rules: *std.ArrayList(AllowDepsRule), diag: ?*diagnostic.Diagnostic) WorkspaceError!void {
    const usage = "`allow_deps from=\"<glob>\" to=\"<glob>\" [\"<glob>\" ...]`";
    if (node.args.len != 0 or node.properties.len != 0) return reject(diag, "`visibility` takes no arguments or properties; declare {s} children", .{usage});
    for (node.children) |child| {
        if (!std.mem.eql(u8, child.name, "allow_deps")) return reject(diag, "unknown node \"{f}\" in `visibility` (expected {s})", .{ std.zig.fmtString(child.name), usage });
        if (child.children.len != 0) return reject(diag, "`allow_deps` takes no children: {s}", .{usage});
        var from: ?[]const u8 = null;
        var to_list: std.ArrayList([]const u8) = .empty;
        for (child.properties) |prop| {
            const v = prop.value.asString() orelse return reject(diag, "`allow_deps` {s}= must be a string", .{prop.key});
            if (std.mem.eql(u8, prop.key, "to")) {
                try to_list.append(a, try a.dupe(u8, v));
            } else if (std.mem.eql(u8, prop.key, "from") and from == null) {
                from = try a.dupe(u8, v);
            } else return reject(diag, "`allow_deps` takes one from= and to= globs, not {s}=: {s}", .{ prop.key, usage });
        }
        for (child.args) |arg| {
            const v = arg.asString() orelse return reject(diag, "`allow_deps` globs must be strings: {s}", .{usage});
            try to_list.append(a, try a.dupe(u8, v));
        }
        const from_v = from orelse return reject(diag, "`allow_deps` needs from=: {s}", .{usage});
        if (to_list.items.len == 0) return reject(diag, "`allow_deps from=\"{f}\"` needs at least one to= glob", .{std.zig.fmtString(from_v)});
        try rules.append(a, .{ .from = from_v, .to = try to_list.toOwnedSlice(a) });
    }
}

fn parsePlugin(
    a: Allocator,
    node: kdl.Node,
    names: *std.ArrayList([]const u8),
    resolvers: *std.ArrayList(SyncResolverSpec),
    stores: *std.ArrayList(PluginStoreSpec),
    affected: *std.ArrayList(AffectedPluginSpec),
    diag: ?*diagnostic.Diagnostic,
) WorkspaceError!PluginSpec {
    const name_usage = "`plugin \"<name>\"` takes one non-empty string name";
    if (node.args.len != 1) return reject(diag, "{s}", .{name_usage});
    const raw_name = node.args[0].asString() orelse return reject(diag, "{s}", .{name_usage});
    if (raw_name.len == 0) return reject(diag, "{s}", .{name_usage});
    for (names.items) |n| {
        if (std.mem.eql(u8, n, raw_name)) {
            diagnostic.report(diag, "WORKSPACE.kdl declares plugin \"{s}\" twice", .{raw_name});
            return error.InvalidWorkspace;
        }
    }
    const name = try a.dupe(u8, raw_name);
    try names.append(a, name);
    const module = try parsePluginModule(a, name, node, diag);
    var has_sync = false;
    var has_affected = false;
    for (node.children) |child| {
        if (std.mem.eql(u8, child.name, "sync")) {
            if (has_sync or child.args.len != 0 or child.properties.len != 0) return reject(diag, "plugin \"{s}\": `sync` appears once, with only `include`, `exclude`, `skip` and `option` children", .{name});
            has_sync = true;
            var include: std.ArrayList([]const u8) = .empty;
            var exclude: std.ArrayList([]const u8) = .empty;
            var skips: std.ArrayList(SyncSkip) = .empty;
            var options: std.ArrayList(SyncOption) = .empty;
            for (child.children) |list| {
                if (std.mem.eql(u8, list.name, "skip")) {
                    try skips.append(a, try parseSyncSkip(a, name, list, diag));
                    continue;
                }
                if (std.mem.eql(u8, list.name, "option")) {
                    try options.append(a, try parseSyncOption(a, name, list, diag));
                    continue;
                }
                const dest = if (std.mem.eql(u8, list.name, "include"))
                    &include
                else if (std.mem.eql(u8, list.name, "exclude"))
                    &exclude
                else
                    return reject(diag, "plugin \"{s}\": unknown node \"{f}\" in `sync` (expected `include`, `exclude`, `skip` or `option`)", .{ name, std.zig.fmtString(list.name) });
                const patterns = try stringArgs(a, list, diag);
                try requireRelativeGlobs(diag, list.name, patterns);
                try dest.appendSlice(a, patterns);
            }
            if (include.items.len == 0) {
                diagnostic.report(diag, "plugin \"{s}\": `sync` needs at least one `include` pattern", .{name});
                return error.InvalidWorkspace;
            }
            try resolvers.append(a, .{ .name = name, .module = module, .include = include.items, .exclude = exclude.items, .skips = skips.items, .options = options.items });
        } else if (std.mem.eql(u8, child.name, "store")) {
            try stores.append(a, try parsePluginStore(a, name, module, child, diag));
        } else if (std.mem.eql(u8, child.name, "affected")) {
            const usage = "`affected` takes one or more workspace-relative globs of the files the plugin narrows, e.g. `affected \"**/go.mod\" \"**/go.sum\"`, once";
            if (has_affected or child.args.len == 0 or child.properties.len != 0 or child.children.len != 0) {
                diagnostic.report(diag, "plugin \"{s}\": {s}", .{ name, usage });
                return error.InvalidWorkspace;
            }
            has_affected = true;
            const claims = try stringArgs(a, child, diag);
            for (claims) |pattern| if (pattern.len == 0 or pattern[0] == '/') {
                diagnostic.report(diag, "plugin \"{s}\": {s}", .{ name, usage });
                return error.InvalidWorkspace;
            };
            try affected.append(a, .{ .name = name, .module = module, .claims = claims });
        } else {
            diagnostic.report(diag, "plugin \"{s}\": '{s}' is not `sync`, `store` or `affected`", .{ name, child.name });
            return error.InvalidWorkspace;
        }
    }
    return .{ .name = name, .module = module };
}

fn parseSyncSkip(a: Allocator, plugin: []const u8, node: kdl.Node, diag: ?*diagnostic.Diagnostic) WorkspaceError!SyncSkip {
    const usage = "`skip` takes one or more rule names and an optional in=\"<glob>\" of package directories, e.g. `skip \"terraform_apply\" in=\"infra/modules/**\"`";
    if (node.args.len == 0 or node.children.len != 0) return reject(diag, "plugin \"{s}\": {s}", .{ plugin, usage });
    const rules = try a.alloc([]const u8, node.args.len);
    for (node.args, rules) |arg, *r| {
        const rule = arg.asString() orelse return reject(diag, "plugin \"{s}\": {s}", .{ plugin, usage });
        if (rule.len == 0) return reject(diag, "plugin \"{s}\": {s}", .{ plugin, usage });
        r.* = try a.dupe(u8, rule);
    }
    var in: ?[]const u8 = null;
    for (node.properties) |prop| {
        if (!std.mem.eql(u8, prop.key, "in") or in != null) return reject(diag, "plugin \"{s}\": {s}", .{ plugin, usage });
        const glob = prop.value.asString() orelse return reject(diag, "plugin \"{s}\": {s}", .{ plugin, usage });
        try requireRelativeGlobs(diag, "skip", &.{glob});
        in = try a.dupe(u8, glob);
    }
    return .{ .rules = rules, .in = in };
}

fn parseSyncOption(a: Allocator, plugin: []const u8, node: kdl.Node, diag: ?*diagnostic.Diagnostic) WorkspaceError!SyncOption {
    const usage = "`option` takes the option's name and one or more string or boolean values, e.g. `option \"mode\" \"strict\"`";
    if (node.args.len < 2 or node.properties.len != 0 or node.children.len != 0) return reject(diag, "plugin \"{s}\": {s}", .{ plugin, usage });
    const name = node.args[0].asString() orelse return reject(diag, "plugin \"{s}\": {s}", .{ plugin, usage });
    if (name.len == 0) return reject(diag, "plugin \"{s}\": {s}", .{ plugin, usage });
    const values = try a.alloc(SyncOptionValue, node.args.len - 1);
    for (node.args[1..], values) |arg, *v| {
        v.* = switch (arg) {
            .string => |str| .{ .string = try a.dupe(u8, str) },
            .boolean => |b| .{ .bool = b },
            else => return reject(diag, "plugin \"{s}\": {s}", .{ plugin, usage }),
        };
    }
    return .{ .name = try a.dupe(u8, name), .values = values };
}

fn parsePluginStore(a: Allocator, plugin: []const u8, module: PluginModule, node: kdl.Node, diag: ?*diagnostic.Diagnostic) WorkspaceError!PluginStoreSpec {
    if (node.args.len != 1) return reject(diag, "plugin \"{s}\": `store \"<name>\"` takes one name", .{plugin});
    const name = node.args[0].asString() orelse return reject(diag, "plugin \"{s}\": a store name must be a string", .{plugin});
    if (!isToolchainName(name)) {
        diagnostic.report(diag, "plugin \"{s}\": store name \"{f}\" must start with a lowercase letter and use only [a-z0-9_]", .{ plugin, std.zig.fmtString(name) });
        return error.InvalidWorkspace;
    }
    for (node.properties) |prop| {
        if (std.mem.eql(u8, prop.key, "lockfile")) {
            const shown = prop.value.asString() orelse "<path>";
            diagnostic.report(diag, "plugin \"{s}\": store \"{s}\": `lockfile=` is no longer accepted; name every lock file in one `lockfile` child, in order: `store \"{s}\" {{ lockfile \"{f}\" }}`", .{ plugin, name, name, std.zig.fmtString(shown) });
            return error.InvalidWorkspace;
        }
        diagnostic.report(diag, "plugin \"{s}\": store \"{s}\" takes no properties, only one `lockfile \"<path>\" ...` child", .{ plugin, name });
        return error.InvalidWorkspace;
    }
    var lockfiles: std.ArrayList([]const u8) = .empty;
    var seen_node = false;
    for (node.children) |child| {
        if (!std.mem.eql(u8, child.name, "lockfile") or child.properties.len != 0 or child.children.len != 0) {
            diagnostic.report(diag, "plugin \"{s}\": store \"{s}\" takes only one `lockfile \"<path>\" ...` child", .{ plugin, name });
            return error.InvalidWorkspace;
        }
        if (seen_node) {
            diagnostic.report(diag, "plugin \"{s}\": store \"{s}\" has a second `lockfile` child; list every lock file in one `lockfile` node, in order", .{ plugin, name });
            return error.InvalidWorkspace;
        }
        seen_node = true;
        if (child.args.len == 0) {
            diagnostic.report(diag, "plugin \"{s}\": store \"{s}\": a `lockfile` child needs at least one path", .{ plugin, name });
            return error.InvalidWorkspace;
        }
        for (child.args) |arg| {
            const v = arg.asString() orelse return reject(diag, "plugin \"{s}\": store \"{s}\": a lock file path must be a string", .{ plugin, name });
            if (std.mem.eql(u8, v, ".")) {
                diagnostic.report(diag, "plugin \"{s}\": store \"{s}\": lock file \".\" is not a file", .{ plugin, name });
                return error.InvalidWorkspace;
            }
            try requireSafePath(diag, "store", name, "lockfile", v);
            for (lockfiles.items) |seen| if (std.mem.eql(u8, seen, v)) {
                diagnostic.report(diag, "plugin \"{s}\": store \"{s}\" lists lock file {s} twice", .{ plugin, name, v });
                return error.InvalidWorkspace;
            };
            try lockfiles.append(a, try a.dupe(u8, v));
        }
    }
    if (!seen_node) {
        diagnostic.report(diag, "plugin \"{s}\": store \"{s}\" names no lock file; add a `lockfile \"<path>\" ...` child", .{ plugin, name });
        return error.InvalidWorkspace;
    }
    return .{
        .name = try a.dupe(u8, name),
        .plugin = plugin,
        .module = module,
        .lockfile = lockfiles.items[0],
        .lockfiles = try lockfiles.toOwnedSlice(a),
    };
}

fn parsePluginModule(a: Allocator, name: []const u8, node: kdl.Node, diag: ?*diagnostic.Diagnostic) WorkspaceError!PluginModule {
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
            diagnostic.report(diag, "plugin \"{s}\" {s}; '{s}' is not one of its properties", .{ name, usage, prop.key });
            return error.InvalidWorkspace;
        };
        if (slot.* != null) return reject(diag, "plugin \"{s}\" sets {s}= more than once", .{ name, prop.key });
        slot.* = prop.value.asString() orelse return reject(diag, "plugin \"{s}\": {s}= must be a string", .{ name, prop.key });
    }
    if (wasm) |w| {
        if (url != null or sha256 != null) {
            diagnostic.report(diag, "plugin \"{s}\" {s}, not both", .{ name, usage });
            return error.InvalidWorkspace;
        }
        if (w.len == 0 or (w[0] == '/' and !std.mem.startsWith(u8, w, "//"))) return reject(diag, "plugin \"{s}\": wasm=\"{f}\" must be a workspace-relative path or a //label", .{ name, std.zig.fmtString(w) });
        const owned = try a.dupe(u8, w);
        return if (std.mem.startsWith(u8, w, "//")) .{ .label = owned } else .{ .path = owned };
    }
    const u = url orelse "";
    const sha = sha256 orelse "";
    if (u.len == 0 or !validate.isLowerHexSha256(sha)) {
        diagnostic.report(diag, "plugin \"{s}\" {s}", .{ name, usage });
        return error.InvalidWorkspace;
    }
    return .{ .http = .{ .url = try a.dupe(u8, u), .sha256 = try a.dupe(u8, sha) } };
}

fn parseRulesDir(a: Allocator, node: kdl.Node, diag: ?*diagnostic.Diagnostic) WorkspaceError![]const u8 {
    if (node.args.len != 1 or node.properties.len != 0 or node.children.len != 0) return reject(diag, "`rules_dir \"<directory>\"` takes one directory", .{});
    const raw = node.args[0].asString() orelse return reject(diag, "`rules_dir` takes a string directory", .{});
    if (raw.len == 0) return reject(diag, "`rules_dir` names an empty directory", .{});
    return Io.Dir.path.resolvePosix(a, &.{raw});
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
        if (slot.* != null) return reject(diag, "{s}; it sets {s}= more than once", .{ usage, prop.key });
        slot.* = prop.value.asString() orelse return reject(diag, "{s}; {s}= must be a string", .{ usage, prop.key });
    }
    const u = url orelse "";
    const sha = sha256 orelse "";
    if (u.len == 0 or !validate.isLowerHexSha256(sha)) {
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
    const dir = if (raw.len == 0) "" else try Io.Dir.path.resolvePosix(a, &.{raw});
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

fn parseToolchain(a: Allocator, node: kdl.Node, diag: ?*diagnostic.Diagnostic) WorkspaceError!ToolchainSpec {
    const usage = "`toolchain \"<name>\" version=\"<version>\" [strip_components=<0-16>]` takes `path`, `exclude` and `platform` children";
    if (node.args.len != 1) return reject(diag, "{s}", .{usage});
    const name = node.args[0].asString() orelse return reject(diag, "{s}", .{usage});
    if (!isToolchainName(name)) return reject(diag, "toolchain name \"{f}\" must start with a lowercase letter and use only [a-z0-9_]", .{std.zig.fmtString(name)});
    var version: ?[]const u8 = null;
    var strip: ?u32 = null;
    for (node.properties) |prop| {
        const is_version = std.mem.eql(u8, prop.key, "version");
        if (!is_version and !std.mem.eql(u8, prop.key, "strip_components")) return reject(diag, "toolchain \"{s}\": unknown property \"{f}\" (expected version= and strip_components=)", .{ name, std.zig.fmtString(prop.key) });
        if (if (is_version) version != null else strip != null) return reject(diag, "toolchain \"{s}\": {s}= is set more than once", .{ name, prop.key });
        if (is_version) {
            version = prop.value.asString() orelse return reject(diag, "toolchain \"{s}\": version= must be a string", .{name});
        } else {
            const n = prop.value.asInt() orelse return reject(diag, "toolchain \"{s}\": strip_components= must be an integer from 0 to 16", .{name});
            if (n < 0 or n > 16) return reject(diag, "toolchain \"{s}\": strip_components= must be an integer from 0 to 16", .{name});
            strip = @intCast(n);
        }
    }
    const ver = version orelse return reject(diag, "toolchain \"{s}\" needs a non-empty version=", .{name});
    if (ver.len == 0) return reject(diag, "toolchain \"{s}\" needs a non-empty version=", .{name});

    var shared_excludes: std.ArrayList([]const u8) = .empty;
    for (node.children) |child| {
        if (std.mem.eql(u8, child.name, "exclude")) try appendExcludes(a, &shared_excludes, child, diag);
    }
    var paths: std.ArrayList([]const u8) = .empty;
    var platforms: std.ArrayList(ToolchainPlatform) = .empty;
    for (node.children) |child| {
        if (std.mem.eql(u8, child.name, "exclude")) continue;
        if (std.mem.eql(u8, child.name, "path")) {
            for (try stringArgs(a, child, diag)) |p| {
                try requireSafePath(diag, "toolchain", name, "path", p);
                try paths.append(a, p);
            }
        } else if (std.mem.eql(u8, child.name, "platform")) {
            const plat = try parseToolchainPlatform(a, name, child, shared_excludes.items, diag);
            for (platforms.items) |p| {
                if (std.mem.eql(u8, p.os, plat.os) and std.mem.eql(u8, p.arch, plat.arch)) return reject(diag, "toolchain \"{s}\" declares platform os=\"{s}\" arch=\"{s}\" more than once", .{ name, plat.os, plat.arch });
            }
            try platforms.append(a, plat);
        } else return reject(diag, "toolchain \"{s}\": unknown node \"{f}\" (expected `path`, `exclude` or `platform`)", .{ name, std.zig.fmtString(child.name) });
    }
    if (platforms.items.len == 0) return reject(diag, "toolchain \"{s}\" declares no platform", .{name});
    if (paths.items.len == 0) try paths.append(a, ".");
    if (hasDuplicate(paths.items)) return reject(diag, "toolchain \"{s}\" lists a path more than once", .{name});
    return .{
        .name = try a.dupe(u8, name),
        .version = try a.dupe(u8, ver),
        .strip_components = strip orelse 0,
        .paths = try paths.toOwnedSlice(a),
        .platforms = try platforms.toOwnedSlice(a),
    };
}

fn appendExcludes(a: Allocator, excludes: *std.ArrayList([]const u8), node: kdl.Node, diag: ?*diagnostic.Diagnostic) WorkspaceError!void {
    const globs = try stringArgs(a, node, diag);
    try requireRelativeGlobs(diag, node.name, globs);
    try excludes.appendSlice(a, globs);
}

fn parseToolchainPlatform(a: Allocator, toolchain: []const u8, node: kdl.Node, shared_excludes: []const []const u8, diag: ?*diagnostic.Diagnostic) WorkspaceError!ToolchainPlatform {
    const usage = "a toolchain `platform` takes os=, arch= and either url= and sha256= or `archive url=\"<url>\" sha256=\"<64 lowercase hex>\"` children";
    if (node.args.len != 0) return reject(diag, "toolchain \"{s}\": {s}", .{ toolchain, usage });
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
            return reject(diag, "toolchain \"{s}\": unknown property \"{f}\" on a `platform`; {s}", .{ toolchain, std.zig.fmtString(prop.key), usage });
        try setOnce(a, diag, toolchain, slot, prop.key, prop.value);
    }
    const os_v = os orelse return reject(diag, "toolchain \"{s}\": {s}", .{ toolchain, usage });
    const arch_v = arch orelse return reject(diag, "toolchain \"{s}\": {s}", .{ toolchain, usage });
    try requireKnownPlatform(diag, "toolchain", os_v, arch_v);
    var archives: std.ArrayList(ToolchainArchive) = .empty;
    if (url != null or sha != null) {
        if (node.children.len != 0 or url == null or sha == null) return reject(diag, "toolchain \"{s}\" platform {s}-{s}: {s}", .{ toolchain, os_v, arch_v, usage });
        try archives.append(a, .{ .url = url.?, .sha256 = sha.?, .excludes = try a.dupe([]const u8, shared_excludes) });
    }
    for (node.children) |child| {
        if (!std.mem.eql(u8, child.name, "archive") or child.args.len != 0) return reject(diag, "toolchain \"{s}\" platform {s}-{s}: {s}", .{ toolchain, os_v, arch_v, usage });
        var a_url: ?[]const u8 = null;
        var a_sha: ?[]const u8 = null;
        for (child.properties) |prop| {
            const slot: *?[]const u8 = if (std.mem.eql(u8, prop.key, "url"))
                &a_url
            else if (std.mem.eql(u8, prop.key, "sha256"))
                &a_sha
            else
                return reject(diag, "toolchain \"{s}\" platform {s}-{s}: unknown property \"{f}\" on an `archive` (expected url= and sha256=)", .{ toolchain, os_v, arch_v, std.zig.fmtString(prop.key) });
            try setOnce(a, diag, toolchain, slot, prop.key, prop.value);
        }
        var excludes: std.ArrayList([]const u8) = .empty;
        for (child.children) |ex| {
            if (!std.mem.eql(u8, ex.name, "exclude")) return reject(diag, "toolchain \"{s}\" platform {s}-{s}: unknown node \"{f}\" in an `archive` (expected `exclude`)", .{ toolchain, os_v, arch_v, std.zig.fmtString(ex.name) });
            try appendExcludes(a, &excludes, ex, diag);
        }
        try excludes.appendSlice(a, shared_excludes);
        try archives.append(a, .{
            .url = a_url orelse return reject(diag, "toolchain \"{s}\" platform {s}-{s}: an `archive` needs url= and sha256=", .{ toolchain, os_v, arch_v }),
            .sha256 = a_sha orelse return reject(diag, "toolchain \"{s}\" platform {s}-{s}: an `archive` needs url= and sha256=", .{ toolchain, os_v, arch_v }),
            .excludes = try excludes.toOwnedSlice(a),
        });
    }
    if (archives.items.len == 0) return reject(diag, "toolchain \"{s}\" platform {s}-{s}: {s}", .{ toolchain, os_v, arch_v, usage });
    for (archives.items) |ar| {
        if (!validate.isLowerHexSha256(ar.sha256)) return reject(diag, "toolchain \"{s}\" platform {s}-{s}: sha256 \"{f}\" is not 64 lowercase hex digits", .{ toolchain, os_v, arch_v, std.zig.fmtString(ar.sha256) });
    }
    return .{ .os = os_v, .arch = arch_v, .archives = try archives.toOwnedSlice(a) };
}

fn requireKnownPlatform(diag: ?*diagnostic.Diagnostic, comptime block: []const u8, os: []const u8, arch: []const u8) error{InvalidWorkspace}!void {
    if (std.meta.stringToEnum(std.Target.Os.Tag, os) == null) return reject(diag, "`" ++ block ++ "` platform os \"{f}\" is not a known os (Zig's names, such as linux or macos)", .{std.zig.fmtString(os)});
    if (std.meta.stringToEnum(std.Target.Cpu.Arch, arch) == null) return reject(diag, "`" ++ block ++ "` platform arch \"{f}\" is not a known arch (Zig's names, such as x86_64 or aarch64)", .{std.zig.fmtString(arch)});
}

fn setOnce(a: Allocator, diag: ?*diagnostic.Diagnostic, toolchain: []const u8, slot: *?[]const u8, key: []const u8, value: kdl.Value) WorkspaceError!void {
    const v = value.asString() orelse return reject(diag, "toolchain \"{s}\": {s}= must be a string", .{ toolchain, key });
    if (slot.* != null) return reject(diag, "toolchain \"{s}\": {s}= is set more than once", .{ toolchain, key });
    if (v.len == 0) return reject(diag, "toolchain \"{s}\": {s}= is empty", .{ toolchain, key });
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

fn parseHttpArchive(a: Allocator, node: kdl.Node, diag: ?*diagnostic.Diagnostic) WorkspaceError!HttpArchiveSpec {
    if (node.args.len != 1) return reject(diag, "`http_archive \"<name>\"` takes one name, then url= and sha256= as properties or as `url` and `sha256` children", .{});
    const name = node.args[0].asString() orelse return reject(diag, "an `http_archive` name must be a string", .{});
    try requireExternalName(diag, "http_archive", name);

    var url: ?[]const u8 = null;
    var sha256: ?[]const u8 = null;
    for (node.properties) |prop| try setArchiveField(diag, name, &url, &sha256, prop.key, prop.value);
    for (node.children) |child| {
        if (child.args.len != 1 or child.properties.len != 0 or child.children.len != 0) return reject(diag, "http_archive \"{s}\": a `{f}` child takes one string", .{ name, std.zig.fmtString(child.name) });
        try setArchiveField(diag, name, &url, &sha256, child.name, child.args[0]);
    }
    const u = url orelse return reject(diag, "http_archive \"{s}\" needs a url", .{name});
    if (u.len == 0) return reject(diag, "http_archive \"{s}\" needs a url", .{name});
    const sha = sha256 orelse return reject(diag, "http_archive \"{s}\" needs a sha256", .{name});
    if (!validate.isLowerHexSha256(sha)) return reject(diag, "http_archive \"{s}\": sha256 \"{f}\" is not 64 lowercase hex digits", .{ name, std.zig.fmtString(sha) });
    return .{ .name = try a.dupe(u8, name), .url = try a.dupe(u8, u), .sha256 = try a.dupe(u8, sha) };
}

fn setArchiveField(diag: ?*diagnostic.Diagnostic, name: []const u8, url: *?[]const u8, sha256: *?[]const u8, key: []const u8, value: kdl.Value) error{InvalidWorkspace}!void {
    const slot = if (std.mem.eql(u8, key, "url")) url else if (std.mem.eql(u8, key, "sha256")) sha256 else return reject(diag, "http_archive \"{s}\": \"{f}\" is not url or sha256", .{ name, std.zig.fmtString(key) });
    if (slot.* != null) return reject(diag, "http_archive \"{s}\" sets {s} more than once", .{ name, key });
    slot.* = value.asString() orelse return reject(diag, "http_archive \"{s}\": {s} must be a string", .{ name, key });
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

test "parse WORKSPACE.kdl external http_archive blocks" {
    const src =
        \\workspace "hoddmimir"
        \\external {
        \\    http_archive "zig_toolchain" {
        \\        url "https://ziglang.org/download/0.14.0/zig-linux-x86_64-0.14.0.tar.xz"
        \\        sha256 "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        \\    }
        \\}
    ;

    var ws = try parse(std.testing.allocator, src);
    defer ws.deinit();

    try std.testing.expectEqual(@as(usize, 1), ws.externals.len);

    const zig_tc = ws.findExternal("zig_toolchain").?;
    try std.testing.expectEqualStrings("zig_toolchain", zig_tc.name);
    try std.testing.expectEqualStrings("https://ziglang.org/download/0.14.0/zig-linux-x86_64-0.14.0.tar.xz", zig_tc.url);
    try std.testing.expectEqualStrings("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", zig_tc.sha256);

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

test "a toolchain-level exclude applies to every archive of every platform, after the archive's own" {
    const gpa = std.testing.allocator;
    var ws = try parse(gpa,
        \\toolchain "rust" version="1.100.0" {
        \\    exclude "manifest.in"
        \\    platform os="linux" arch="x86_64" {
        \\        archive url="https://example.invalid/rustc.tar.xz" sha256="0000000000000000000000000000000000000000000000000000000000000001" {
        \\            exclude "share/**"
        \\        }
        \\        archive url="https://example.invalid/cargo.tar.xz" sha256="0000000000000000000000000000000000000000000000000000000000000002"
        \\    }
        \\    platform os="macos" arch="aarch64" url="https://example.invalid/one.tar.xz" sha256="0000000000000000000000000000000000000000000000000000000000000003"
        \\}
    );
    defer ws.deinit();
    const rust = ws.findToolchain("rust").?;
    const linux = rust.platformFor("linux", "x86_64").?;
    try std.testing.expectEqual(@as(usize, 2), linux.archives[0].excludes.len);
    try std.testing.expectEqualStrings("share/**", linux.archives[0].excludes[0]);
    try std.testing.expectEqualStrings("manifest.in", linux.archives[0].excludes[1]);
    try std.testing.expectEqual(@as(usize, 1), linux.archives[1].excludes.len);
    try std.testing.expectEqualStrings("manifest.in", linux.archives[1].excludes[0]);
    const mac = rust.platformFor("macos", "aarch64").?;
    try std.testing.expectEqualStrings("manifest.in", mac.archives[0].excludes[0]);
    try std.testing.expectError(error.InvalidWorkspace, parse(gpa, "toolchain \"a\" version=\"1\" { exclude \"/abs\"; platform os=\"linux\" arch=\"x86_64\" url=\"u\" sha256=\"0000000000000000000000000000000000000000000000000000000000000001\" }"));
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
        .{ .src = "external { http_archive \"../../etc\" url=\"u\" sha256=\"" ++ sha ++ "\"; }", .message = "http_archive name \"../../etc\"" },
        .{ .src = "external { http_archive \"a/b\" url=\"u\" sha256=\"" ++ sha ++ "\"; }", .message = "http_archive name \"a/b\"" },
        .{ .src = "external { http_archive \"..\" url=\"u\" sha256=\"" ++ sha ++ "\"; }", .message = "http_archive name \"..\"" },
        .{ .src = "external { http_archive \"a\\u{0}b\" url=\"u\" sha256=\"" ++ sha ++ "\"; }", .message = "http_archive name \"a\\x00b\"" },
        .{ .src = "external { http_archive \"\" url=\"u\" sha256=\"" ++ sha ++ "\"; }", .message = "http_archive name \"\"" },
        .{ .src = "external { git_repo \"some_lib\" url=\"u\" rev=\"r\" tree_sha256=\"" ++ sha ++ "\"; }", .message = "external git_repo \"some_lib\" is no longer supported" },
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
        if (std.mem.find(u8, msg, c.message) == null) {
            std.debug.print("message {s} does not name {s}\n", .{ msg, c.message });
            return error.TestUnexpectedResult;
        }
    }

    var ws = try parse(gpa, "toolchain \"a\" version=\"1\" { path \"bin\" \"lib/x\" \".\"; " ++ plat ++ " }\nexternal { http_archive \"tool-a_1.2\" url=\"u\" sha256=\"" ++ sha ++ "\"; }");
    defer ws.deinit();
    try std.testing.expectEqualStrings("tool-a_1.2", ws.externals[0].name);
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
        if (std.mem.find(u8, msg, c.message) == null) {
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
        .{ "rules_dir \"../../libs/./zig/../zig/build-rules\"", "../../libs/zig/build-rules" },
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

test "parse WORKSPACE.kdl plugins with sync and store capabilities" {
    var ws = try parse(std.testing.allocator,
        \\plugin "typescript" wasm="//libs/zig/plugin-ts:wasm" {
        \\    sync {
        \\        include "apps/**" "libs/ts/**"
        \\        exclude "apps/legacy/**"
        \\    }
        \\}
        \\plugin "fixture" wasm="tools/fixture.wasm" {
        \\    sync {
        \\        include "**"
        \\    }
        \\}
        \\plugin "terraform" url="https://example.com/plugin-terraform.wasm" sha256="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef" {
        \\    sync {
        \\        include "infra/**"
        \\        skip "terraform_destroy"
        \\        skip "terraform_apply" "terraform_plan" in="infra/modules/**"
        \\        option "mode" "a" #true
        \\    }
        \\    store "tf_live" {
        \\        lockfile "infra/live/.terraform.lock.hcl"
        \\    }
        \\    store "tf_dev" {
        \\        lockfile "infra/dev/.terraform.lock.hcl"
        \\    }
        \\}
        \\plugin "go" wasm="tools/go.wasm" {
        \\    affected "go.work" "**/go.mod" "**/go.sum"
        \\}
        \\plugin "unused" wasm="unused.wasm"
    );
    defer ws.deinit();
    try std.testing.expectEqual(1, ws.affected_plugins.len);
    try std.testing.expectEqualStrings("go", ws.affected_plugins[0].name);
    try std.testing.expectEqualStrings("tools/go.wasm", ws.affected_plugins[0].module.path);
    try std.testing.expectEqual(3, ws.affected_plugins[0].claims.len);
    try std.testing.expectEqualStrings("**/go.sum", ws.affected_plugins[0].claims[2]);
    try std.testing.expectEqual(3, ws.sync_resolvers.len);
    const ts = ws.sync_resolvers[0];
    try std.testing.expectEqualStrings("typescript", ts.name);
    try std.testing.expectEqualStrings("//libs/zig/plugin-ts:wasm", ts.module.label);
    try std.testing.expectEqualStrings("libs/ts/**", ts.include[1]);
    try std.testing.expectEqualStrings("apps/legacy/**", ts.exclude[0]);
    try std.testing.expectEqualStrings("tools/fixture.wasm", ws.sync_resolvers[1].module.path);
    const pinned = ws.sync_resolvers[2].module.http;
    try std.testing.expectEqualStrings("https://example.com/plugin-terraform.wasm", pinned.url);
    try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef", pinned.sha256);
    try std.testing.expectEqualStrings("infra/**", ws.sync_resolvers[2].include[0]);
    const tf_skips = ws.sync_resolvers[2].skips;
    try std.testing.expectEqual(2, tf_skips.len);
    try std.testing.expectEqualStrings("terraform_destroy", tf_skips[0].rules[0]);
    try std.testing.expect(tf_skips[0].in == null);
    try std.testing.expectEqualStrings("terraform_plan", tf_skips[1].rules[1]);
    try std.testing.expectEqualStrings("infra/modules/**", tf_skips[1].in.?);
    const tf_options = ws.sync_resolvers[2].options;
    try std.testing.expectEqualStrings("mode", tf_options[0].name);
    try std.testing.expectEqualStrings("a", tf_options[0].values[0].string);
    try std.testing.expect(tf_options[0].values[1].bool);
    try std.testing.expectEqual(0, ts.skips.len);

    try std.testing.expectEqual(2, ws.plugin_stores.len);
    const live = ws.findPluginStore("tf_live").?;
    try std.testing.expectEqualStrings("terraform", live.plugin);
    try std.testing.expectEqualStrings("infra/live/.terraform.lock.hcl", live.lockfile);
    try std.testing.expectEqual(@as(usize, 1), live.lockfiles.len);
    try std.testing.expectEqualStrings("https://example.com/plugin-terraform.wasm", live.module.http.url);
    try std.testing.expect(ws.findPluginStore("terraform") == null);
    try std.testing.expectEqual(5, ws.plugins.len);
    try std.testing.expectEqualStrings("unused.wasm", ws.findPlugin("unused").?.module.path);
    try std.testing.expectEqualStrings("//libs/zig/plugin-ts:wasm", ws.findPlugin("typescript").?.module.label);
    try std.testing.expect(ws.findPlugin("tf_live") == null);

    const invalid = [_][]const u8{
        "plugin \"a\" wasm=\"a.wasm\" {\n    sync\n}",
        "plugin \"a\" { sync { include \"**\" } }",
        "plugin \"a\" wasm=\"/abs.wasm\" { sync { include \"**\" } }",
        "plugin \"a\" wasm=\"a.wasm\" { sync { include \"/abs/**\" } }",
        "plugin \"a\" wasm=\"a.wasm\" { sync { only \"**\" } }",
        "plugin \"a\" wasm=\"a.wasm\" { sync { include \"**\"; skip } }",
        "plugin \"a\" wasm=\"a.wasm\" { sync { include \"**\"; skip \"\" } }",
        "plugin \"a\" wasm=\"a.wasm\" { sync { include \"**\"; skip 1 } }",
        "plugin \"a\" wasm=\"a.wasm\" { sync { include \"**\"; skip \"r\" at=\"x/**\" } }",
        "plugin \"a\" wasm=\"a.wasm\" { sync { include \"**\"; skip \"r\" in=\"/abs/**\" } }",
        "plugin \"a\" wasm=\"a.wasm\" { sync { include \"**\"; skip \"r\" in=\"a/**\" in=\"b/**\" } }",
        "plugin \"a\" wasm=\"a.wasm\" { sync { include \"**\"; option \"x\" } }",
        "plugin \"a\" wasm=\"a.wasm\" { sync { include \"**\"; option \"x\" 1 } }",
        "plugin \"a\" wasm=\"a.wasm\" { sync { include \"**\"; option \"x\" \"v\" k=\"v\" } }",
        "plugin \"a\" wasm=\"a.wasm\" { sync { include \"**\" }; sync { include \"**\" } }",
        "plugin \"a\" wasm=\"a.wasm\"\nplugin \"a\" wasm=\"b.wasm\"",
        "plugin \"a\" wasm=\"a.wasm\" { other \"x\" }",
        "plugin \"a\" \"b\" wasm=\"a.wasm\"",
        "plugin \"a\" wasm=\"a.wasm\" { store \"S\" { lockfile \"x.lock\" } }",
        "plugin \"a\" wasm=\"a.wasm\" { store \"s\" { lockfile \"x.lock\" }; store \"s\" { lockfile \"y.lock\" } }",
        "plugin \"a\" wasm=\"a.wasm\" { store \"rule_scripts\" { lockfile \"x.lock\" } }",
        "plugin \"a\" wasm=\"a.wasm\" { affected }",
        "plugin \"a\" wasm=\"a.wasm\" { affected \"/abs/go.mod\" }",
        "plugin \"a\" wasm=\"a.wasm\" { affected \"\" }",
        "plugin \"a\" wasm=\"a.wasm\" { affected \"go.mod\"; affected \"go.sum\" }",
        "plugin \"a\" wasm=\"a.wasm\" { affected \"go.mod\" only=\"x\" }",
    };
    for (invalid) |src| {
        try std.testing.expectError(error.InvalidWorkspace, parse(std.testing.allocator, src));
    }
}

test "a store names its lock files in one lockfile child, in order, and a missing, second or invalid node, a duplicate or unsafe path, or a property is refused naming it" {
    const gpa = std.testing.allocator;
    var ws = try parse(gpa,
        \\plugin "go" wasm="go.wasm" {
        \\    store "go_modules" {
        \\        lockfile "go.work.sum" "app/go.sum" "lib/go.sum"
        \\    }
        \\    store "single" {
        \\        lockfile "one/go.sum"
        \\    }
        \\}
    );
    defer ws.deinit();
    const multi = ws.findPluginStore("go_modules").?;
    try std.testing.expectEqualStrings("go.work.sum", multi.lockfile);
    try std.testing.expectEqual(@as(usize, 3), multi.lockfiles.len);
    for ([_][]const u8{ "go.work.sum", "app/go.sum", "lib/go.sum" }, multi.lockfiles) |want, got| try std.testing.expectEqualStrings(want, got);
    const single = ws.findPluginStore("single").?;
    try std.testing.expectEqualStrings("one/go.sum", single.lockfile);
    try std.testing.expectEqual(@as(usize, 1), single.lockfiles.len);
    try std.testing.expectEqualStrings("one/go.sum", single.lockfiles[0]);

    const cases = [_]struct { store: []const u8, msg: []const u8 }{
        .{ .store = "store \"s\"", .msg = "plugin \"go\": store \"s\" names no lock file; add a `lockfile \"<path>\" ...` child" },
        .{ .store = "store \"s\" { }", .msg = "plugin \"go\": store \"s\" names no lock file; add a `lockfile \"<path>\" ...` child" },
        .{ .store = "store \"s\" lockfile=\"go.sum\"", .msg = "plugin \"go\": store \"s\": `lockfile=` is no longer accepted; name every lock file in one `lockfile` child, in order: `store \"s\" { lockfile \"go.sum\" }`" },
        .{ .store = "store \"s\" lockfile=\"go.work.sum\" { lockfile \"a/go.sum\"; }", .msg = "plugin \"go\": store \"s\": `lockfile=` is no longer accepted; name every lock file in one `lockfile` child, in order: `store \"s\" { lockfile \"go.work.sum\" }`" },
        .{ .store = "store \"s\" registry=\"y\" { lockfile \"a/go.sum\"; }", .msg = "plugin \"go\": store \"s\" takes no properties, only one `lockfile \"<path>\" ...` child" },
        .{ .store = "store \"s\" { lockfile \"a/go.sum\"; lockfile \"b/go.sum\"; }", .msg = "plugin \"go\": store \"s\" has a second `lockfile` child; list every lock file in one `lockfile` node, in order" },
        .{ .store = "store \"s\" { lockfile \"a/go.sum\" \"a/go.sum\"; }", .msg = "plugin \"go\": store \"s\" lists lock file a/go.sum twice" },
        .{ .store = "store \"s\" { lockfile \"../go.sum\"; }", .msg = "store 's' lockfile \"../go.sum\" must be \".\" or a relative path without empty, \".\" or \"..\" components, ':', '\\' or NUL" },
        .{ .store = "store \"s\" { lockfile \".\"; }", .msg = "plugin \"go\": store \"s\": lock file \".\" is not a file" },
        .{ .store = "store \"s\" { lockfile; }", .msg = "plugin \"go\": store \"s\": a `lockfile` child needs at least one path" },
        .{ .store = "store \"s\" { lockfile 1; }", .msg = "plugin \"go\": store \"s\": a lock file path must be a string" },
        .{ .store = "store \"s\" { registry \"x\"; }", .msg = "plugin \"go\": store \"s\" takes only one `lockfile \"<path>\" ...` child" },
        .{ .store = "store \"s\" { lockfile \"a/go.sum\" optional=#true; }", .msg = "plugin \"go\": store \"s\" takes only one `lockfile \"<path>\" ...` child" },
    };
    for (cases) |c| {
        const src = try std.fmt.allocPrint(gpa, "plugin \"go\" wasm=\"go.wasm\" {{ {s}; }}", .{c.store});
        defer gpa.free(src);
        var diag = diagnostic.Diagnostic.init(gpa);
        defer diag.deinit();
        try std.testing.expectError(error.InvalidWorkspace, parseReporting(gpa, src, &diag));
        try expectLocated(gpa, "WORKSPACE.kdl:1:1: ", c.msg, diag.get().?);
    }
}

fn expectLocated(gpa: Allocator, location: []const u8, msg: []const u8, got: []const u8) !void {
    const want = try std.mem.concat(gpa, u8, &.{ location, msg });
    defer gpa.free(want);
    try std.testing.expectEqualStrings(want, got[0 .. std.mem.findScalar(u8, got, '\n') orelse got.len]);
}

test "parse WORKSPACE.kdl refuses a plugin without exactly one well-formed module source" {
    const sha = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const usage = "plugin \"r\" takes either `wasm=\"<path or //label>\"` or `url=\"<url>\" sha256=\"<64 lowercase hex>\"`";
    const cases = [_]struct { props: []const u8, msg: ?[]const u8 }{
        .{ .props = "url=\"https://x/r.wasm\"", .msg = usage },
        .{ .props = "sha256=\"" ++ sha ++ "\"", .msg = usage },
        .{ .props = "url=\"\" sha256=\"" ++ sha ++ "\"", .msg = usage },
        .{ .props = "url=\"https://x/r.wasm\" sha256=\"0123456789ABCDEF0123456789abcdef0123456789abcdef0123456789abcdef\"", .msg = usage },
        .{ .props = "url=\"https://x/r.wasm\" sha256=\"0123\"", .msg = usage },
        .{ .props = "wasm=\"r.wasm\" url=\"https://x/r.wasm\" sha256=\"" ++ sha ++ "\"", .msg = usage ++ ", not both" },
        .{ .props = "wasm=\"r.wasm\" sha256=\"" ++ sha ++ "\"", .msg = usage ++ ", not both" },
        .{ .props = "url=\"https://x/r.wasm\" sha256=\"" ++ sha ++ "\" checksum=\"x\"", .msg = usage ++ "; 'checksum' is not one of its properties" },
        .{ .props = "url=\"https://x/r.wasm\" url=\"https://y/r.wasm\" sha256=\"" ++ sha ++ "\"", .msg = null },
        .{ .props = "url=1 sha256=\"" ++ sha ++ "\"", .msg = null },
    };
    for (cases) |c| {
        const src = try std.fmt.allocPrint(std.testing.allocator, "plugin \"r\" {s} {{\n    sync {{ include \"**\" }}\n}}", .{c.props});
        defer std.testing.allocator.free(src);
        var diag = diagnostic.Diagnostic.init(std.testing.allocator);
        defer diag.deinit();
        try std.testing.expectError(error.InvalidWorkspace, parseReporting(std.testing.allocator, src, &diag));
        if (c.msg) |m| try expectLocated(std.testing.allocator, "WORKSPACE.kdl:1:1: ", m, diag.get().?);
    }
}

test "parse WORKSPACE.kdl rejects an unknown top-level node, naming it and where it is" {
    const gpa = std.testing.allocator;
    var diag = diagnostic.Diagnostic.init(gpa);
    defer diag.deinit();
    try std.testing.expectError(error.InvalidWorkspace, parseReporting(gpa, "workspace \"w\"\nvisibilty {\n}\n", &diag));
    try std.testing.expectEqualStrings(
        "WORKSPACE.kdl:2:1: unknown node \"visibilty\" is not read: remove it or correct its name (WORKSPACE.kdl accepts " ++ top_level_nodes ++ ")\n    visibilty {\n    ^",
        diag.get().?,
    );
    try std.testing.expectError(error.InvalidWorkspace, parse(gpa, "sync {\n}\n"));
}

test "parse WORKSPACE.kdl locates syntax errors and the block a fault is in" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { src: []const u8, msg: []const u8 }{
        .{ .src = "workspace \"w\" {\n", .msg = "WORKSPACE.kdl:1:15: children block `{` is never closed\n    workspace \"w\" {\n                  ^" },
        .{ .src = "workspace \"w\"\nrules_dir \"a\"\n  rules_dir \"b\"\n", .msg = "WORKSPACE.kdl:3:3: `rules_dir` appears more than once; a workspace has at most one\n      rules_dir \"b\"\n      ^" },
        .{ .src = "visibility {\n    allow_deps to=\"x\"\n}\n", .msg = "WORKSPACE.kdl:1:1: `allow_deps` needs from=: `allow_deps from=\"<glob>\" to=\"<glob>\" [\"<glob>\" ...]`\n    visibility {\n    ^" },
    };
    for (cases) |c| {
        var diag = diagnostic.Diagnostic.init(gpa);
        defer diag.deinit();
        try std.testing.expect(std.meta.isError(parseReporting(gpa, c.src, &diag)));
        try std.testing.expectEqualStrings(c.msg, diag.get().?);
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

    var bare = try parse(gpa, "rules_overlay \"overlay\"\n");
    defer bare.deinit();
    try std.testing.expectEqualStrings("overlay", bare.rules_overlay.?.dir);

    var archive = try parse(gpa, "rules { http_archive url=\"u\" sha256=\"" ++ sha ++ "\"; }\nrules_overlay \"overlay\"\n");
    defer archive.deinit();
    try std.testing.expectEqualStrings("overlay", archive.rules_overlay.?.dir);
    try std.testing.expectEqual(@as(usize, 0), archive.rules_overlay.?.overrides.len);

    const invalid = [_]struct { src: []const u8, message: []const u8 }{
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
        if (std.mem.find(u8, got, c.message) == null) {
            std.debug.print("source: {s}\nmessage: {s}\n", .{ c.src, got });
            return error.TestUnexpectedResult;
        }
    }
}

test "parse WORKSPACE.kdl names the fault of every rejected block, not only where it is" {
    const gpa = std.testing.allocator;
    const sha = "0000000000000000000000000000000000000000000000000000000000000001";
    const plat = "platform os=\"linux\" arch=\"x86_64\" url=\"u\" sha256=\"" ++ sha ++ "\"";
    const cases = [_]struct { src: []const u8, msg: []const u8 }{
        .{ .src = "rules_dir", .msg = "`rules_dir \"<directory>\"` takes one directory" },
        .{ .src = "rules_dir \"\"", .msg = "`rules_dir` names an empty directory" },
        .{ .src = "tags {\n}\ntags {\n}", .msg = "`tags` appears more than once; a workspace has at most one" },
        .{ .src = "tags {\n    bogus \"x\"\n}", .msg = "unknown node \"bogus\" in `tags` (expected `tag`, `key` or `derive`)" },
        .{ .src = "tags {\n    tag \"has space\"\n}", .msg = "tag name \"has space\" must be letters, digits, '_', '-', '.', '/' or ':'" },
        .{ .src = "tags {\n    derive \"stacks/{env}\"\n}", .msg = "`derive` names \"env\", which is not a declared `key`" },
        .{ .src = "affected {\n    global_inputs \"/abs/**\"\n}", .msg = "`global_inputs` pattern \"/abs/**\" must be a non-empty workspace-relative glob" },
        .{ .src = "affected {\n    global_inputs\n}", .msg = "`global_inputs` takes one or more strings and no properties or children" },
        .{ .src = "timeout \"20x\"", .msg = "timeout \"20x\" is not a duration: a positive whole number of s, m or h (such as 90s, 20m or 1h), or none" },
        .{ .src = "timeout {\n    rule \"a\" \"1m\"\n    rule \"a\" \"2m\"\n}", .msg = "`timeout` sets rule \"a\" more than once" },
        .{ .src = "flaky_attempts 0", .msg = "`flaky_attempts` counts are whole numbers from 1 to 100" },
        .{ .src = "flaky_attempts {\n    retry \"a\" 2\n}", .msg = "unknown node \"retry\" in `flaky_attempts` (expected `rule`)" },
        .{ .src = "visibility {\n    allow_deps from=\"a\"\n}", .msg = "`allow_deps from=\"a\"` needs at least one to= glob" },
        .{ .src = "visibility {\n    allow_deps from=\"a\" too=\"b\" \"c\"\n}", .msg = "`allow_deps` takes one from= and to= globs, not too=: `allow_deps from=\"<glob>\" to=\"<glob>\" [\"<glob>\" ...]`" },
        .{ .src = "visibility {\n    deny_deps from=\"a\" to=\"b\"\n}", .msg = "unknown node \"deny_deps\" in `visibility` (expected `allow_deps from=\"<glob>\" to=\"<glob>\" [\"<glob>\" ...]`)" },
        .{ .src = "toolchain \"a\" { " ++ plat ++ " }", .msg = "toolchain \"a\" needs a non-empty version=" },
        .{ .src = "toolchain \"a\" version=\"1\" { bin \"x\"; " ++ plat ++ " }", .msg = "toolchain \"a\": unknown node \"bin\" (expected `path`, `exclude` or `platform`)" },
        .{ .src = "toolchain \"a\" version=\"1\" strip_components=-1 { " ++ plat ++ " }", .msg = "toolchain \"a\": strip_components= must be an integer from 0 to 16" },
        .{ .src = "toolchain \"a\" version=\"1\" version=\"2\" { " ++ plat ++ " }", .msg = "toolchain \"a\": version= is set more than once" },
        .{ .src = "toolchain \"a\" version=\"1\" { " ++ plat ++ "; " ++ plat ++ " }", .msg = "toolchain \"a\" declares platform os=\"linux\" arch=\"x86_64\" more than once" },
        .{ .src = "toolchain \"a\" version=\"1\" { platform os=\"linux\" arch=\"x86_64\" url=\"u\" sha256=\"abc\" }", .msg = "toolchain \"a\" platform linux-x86_64: sha256 \"abc\" is not 64 lowercase hex digits" },
        .{ .src = "toolchain \"a\" version=\"1\"\ntoolchain \"a\" version=\"2\" { " ++ plat ++ " }", .msg = "toolchain \"a\" declares no platform" },
        .{ .src = "external \"x\" {\n}", .msg = "`external` takes no arguments or properties; declare each archive as an `http_archive` child" },
        .{ .src = "external {\n    zip_archive \"a\"\n}", .msg = "unknown node \"zip_archive\" in `external` (expected `http_archive`)" },
        .{ .src = "external {\n    http_archive \"a\" url=\"u\" sha256=\"" ++ sha ++ "\"\n    http_archive \"a\" url=\"v\" sha256=\"" ++ sha ++ "\"\n}", .msg = "external \"a\" is declared more than once" },
        .{ .src = "plugin \"\" wasm=\"p.wasm\"", .msg = "`plugin \"<name>\"` takes one non-empty string name" },
        .{ .src = "plugin \"p\" wasm=\"p.wasm\" {\n    sync {\n        only \"**\"\n    }\n}", .msg = "plugin \"p\": unknown node \"only\" in `sync` (expected `include`, `exclude`, `skip` or `option`)" },
        .{ .src = "plugin \"p\" wasm=\"p.wasm\" {\n    sync {\n        include \"**\"\n        skip \"r\" on=\"x\"\n    }\n}", .msg = "plugin \"p\": `skip` takes one or more rule names and an optional in=\"<glob>\" of package directories, e.g. `skip \"terraform_apply\" in=\"infra/modules/**\"`" },
        .{ .src = "plugin \"p\" wasm=\"/abs/p.wasm\"", .msg = "plugin \"p\": wasm=\"/abs/p.wasm\" must be a workspace-relative path or a //label" },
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
        const got = diag.get().?;
        const msg_start = std.mem.find(u8, got, ": ").? + 2;
        const line_end = std.mem.findScalar(u8, got, '\n') orelse got.len;
        try std.testing.expect(std.mem.startsWith(u8, got, "WORKSPACE.kdl:"));
        std.testing.expectEqualStrings(c.msg, got[msg_start..line_end]) catch |e| {
            std.debug.print("source: {s}\n", .{c.src});
            return e;
        };
    }
}

test "parse WORKSPACE.kdl checks a toolchain platform's os and arch as the execution block does" {
    const gpa = std.testing.allocator;
    const sha = "0000000000000000000000000000000000000000000000000000000000000001";
    const cases = [_]struct { os: []const u8, arch: []const u8, msg: []const u8 }{
        .{ .os = "darwin", .arch = "aarch64", .msg = "`toolchain` platform os \"darwin\" is not a known os (Zig's names, such as linux or macos)" },
        .{ .os = "linux", .arch = "amd64", .msg = "`toolchain` platform arch \"amd64\" is not a known arch (Zig's names, such as x86_64 or aarch64)" },
    };
    for (cases) |c| {
        const src = try std.fmt.allocPrint(gpa, "toolchain \"a\" version=\"1\" {{\n    platform os=\"{s}\" arch=\"{s}\" url=\"u\" sha256=\"{s}\"\n}}", .{ c.os, c.arch, sha });
        defer gpa.free(src);
        var diag = diagnostic.Diagnostic.init(gpa);
        defer diag.deinit();
        try std.testing.expectError(error.InvalidWorkspace, parseReporting(gpa, src, &diag));
        try expectLocated(gpa, "WORKSPACE.kdl:1:1: ", c.msg, diag.get().?);
    }
    var ws = try parse(gpa, "toolchain \"a\" version=\"1\" {\n    platform os=\"linux\" arch=\"riscv64\" url=\"u\" sha256=\"" ++ sha ++ "\"\n}");
    defer ws.deinit();
    try std.testing.expectEqualStrings("riscv64", ws.toolchains[0].platforms[0].arch);
}

test "parse WORKSPACE.kdl http_archive takes url and sha256 once each, checks the sha256 and refuses other keys" {
    const gpa = std.testing.allocator;
    const sha = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";
    const cases = [_]struct { body: []const u8, msg: []const u8 }{
        .{ .body = "url=\"u\" sha256=\"E3B0C44298FC1C149AFBF4C8996FB92427AE41E4649B934CA495991B7852B855\"", .msg = "http_archive \"t\": sha256 \"E3B0C44298FC1C149AFBF4C8996FB92427AE41E4649B934CA495991B7852B855\" is not 64 lowercase hex digits" },
        .{ .body = "url=\"u\" sha256=\"abc\"", .msg = "http_archive \"t\": sha256 \"abc\" is not 64 lowercase hex digits" },
        .{ .body = "url=\"u\" sha256=\"" ++ sha ++ "\" strip_components=1", .msg = "http_archive \"t\": \"strip_components\" is not url or sha256" },
        .{ .body = "url=\"u\" sha256=\"" ++ sha ++ "\" {\n        url \"v\"\n    }", .msg = "http_archive \"t\" sets url more than once" },
        .{ .body = "{\n        url \"u\"\n        sha256 \"" ++ sha ++ "\"\n        sha256 \"" ++ sha ++ "\"\n    }", .msg = "http_archive \"t\" sets sha256 more than once" },
        .{ .body = "{\n        url \"u\" \"v\"\n        sha256 \"" ++ sha ++ "\"\n    }", .msg = "http_archive \"t\": a `url` child takes one string" },
        .{ .body = "sha256=\"" ++ sha ++ "\"", .msg = "http_archive \"t\" needs a url" },
        .{ .body = "url=\"u\"", .msg = "http_archive \"t\" needs a sha256" },
    };
    for (cases) |c| {
        const src = try std.fmt.allocPrint(gpa, "external {{\n    http_archive \"t\" {s}\n}}", .{c.body});
        defer gpa.free(src);
        var diag = diagnostic.Diagnostic.init(gpa);
        defer diag.deinit();
        try std.testing.expectError(error.InvalidWorkspace, parseReporting(gpa, src, &diag));
        try expectLocated(gpa, "WORKSPACE.kdl:1:1: ", c.msg, diag.get().?);
    }
    var ws = try parse(gpa, "external {\n    http_archive \"p\" url=\"u\" sha256=\"" ++ sha ++ "\"\n    http_archive \"c\" {\n        url \"v\"\n        sha256 \"" ++ sha ++ "\"\n    }\n}");
    defer ws.deinit();
    try std.testing.expectEqualStrings("u", ws.findExternal("p").?.url);
    try std.testing.expectEqualStrings("v", ws.findExternal("c").?.url);
}
