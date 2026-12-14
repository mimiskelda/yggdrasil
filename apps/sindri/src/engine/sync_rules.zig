const std = @import("std");
const Allocator = std.mem.Allocator;
const sync = @import("sync.zig");
const workspace_mod = @import("../loader/workspace.zig");
const glob_match = @import("../loader/glob_match.zig");
const path_mod = @import("../loader/path.zig");
const diagnostic = @import("../diagnostic/diagnostic.zig");

pub const Diagnostic = diagnostic.Diagnostic;

pub const any_rule = "*";
pub const whole_scope = "**";

pub const Kind = enum { required, default, existing };

pub const RuleDecl = struct {
    rule: []const u8,
    kind: Kind,
    name: ?[]const u8 = null,
    when: []const u8,
};

pub const OptionType = enum { string, strings, bool };

pub const OptionDecl = struct {
    name: []const u8,
    type: OptionType,
    about: []const u8,
};

pub const Declaration = struct {
    files: []const []const u8,
    paths: []const []const u8 = &.{},
    rules: []const RuleDecl,
    options: []const OptionDecl = &.{},

    pub fn find(self: Declaration, rule: []const u8) ?RuleDecl {
        for (self.rules) |r| if (std.mem.eql(u8, r.rule, rule)) return r;
        return null;
    }

    pub fn coversAny(self: Declaration) bool {
        return self.find(any_rule) != null;
    }
};

pub const Warning = struct {
    plugin: []const u8,
    rule: []const u8,

    pub fn format(self: Warning, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("plugin \"{s}\" emits rule \"{s}\", which the workspace's rules do not provide, so sync skips it; add the rule, or add `skip \"{s}\"` to the plugin's `sync` block", .{ self.plugin, self.rule, self.rule });
    }
};

pub const Effective = struct {
    skips: []const sync.Skip,
    options: []const sync.Option,
    warnings: []const Warning,
};

pub const Error = error{ InvalidSyncConfig, MissingRule } || sync.SyncError;

pub fn parseDeclareResponse(a: Allocator, plugin: []const u8, json: []const u8, diag: ?*Diagnostic) Error!Declaration {
    const root = try sync.parseResponse(a, plugin, json, diag);
    const files = try sync.stringArray(a, (try requireField(root, "files", plugin, diag)), plugin, "files", diag);
    for (files) |f| {
        if (f.len == 0 or f[0] == '/') return sync.invalid(diag, plugin, "file glob \"{s}\" is not workspace-relative", .{f});
    }
    const paths = try sync.stringArray(a, root.get("paths"), plugin, "paths", diag);
    for (paths) |f| {
        if (f.len == 0 or f[0] == '/') return sync.invalid(diag, plugin, "path glob \"{s}\" is not workspace-relative", .{f});
    }
    const rule_vals = try sync.array(root.get("rules"), plugin, "rules", diag);
    const rules = try a.alloc(RuleDecl, rule_vals.len);
    for (rule_vals, rules, 0..) |val, *r, i| {
        const obj = try sync.object(val, plugin, "a rule", diag);
        const rule = try sync.string(obj.get("rule"), plugin, "rule \"rule\"", diag);
        const kind_name = try sync.string(obj.get("kind"), plugin, "rule \"kind\"", diag);
        const kind = std.meta.stringToEnum(Kind, kind_name) orelse
            return sync.invalid(diag, plugin, "rule \"{s}\" has kind \"{s}\" (expected \"required\", \"default\" or \"existing\")", .{ rule, kind_name });
        if (std.mem.eql(u8, rule, any_rule)) {
            if (kind != .existing) return sync.invalid(diag, plugin, "rule \"*\" must have kind \"existing\"", .{});
        } else if (!sync.validRule(rule)) return sync.invalid(diag, plugin, "rule \"{s}\" is not a bare KDL identifier", .{rule});
        for (rules[0..i]) |prev| if (std.mem.eql(u8, prev.rule, rule)) return sync.invalid(diag, plugin, "rule \"{s}\" is declared twice", .{rule});
        const name: ?[]const u8 = if (obj.get("name")) |v| try sync.string(v, plugin, "rule \"name\"", diag) else null;
        if (name) |n| _ = sync.labelOf(a, "", n) catch return sync.invalid(diag, plugin, "rule \"{s}\" has default name \"{s}\", which is not a valid target name", .{ rule, n });
        const when = try sync.string(obj.get("when"), plugin, "rule \"when\"", diag);
        r.* = .{ .rule = rule, .kind = kind, .name = name, .when = when };
    }
    const option_vals = try sync.optionalArray(root.get("options"), plugin, "options", diag);
    const option_decls = try a.alloc(OptionDecl, option_vals.len);
    for (option_vals, option_decls, 0..) |val, *o, i| {
        const obj = try sync.object(val, plugin, "an option", diag);
        const name = try sync.string(obj.get("name"), plugin, "option \"name\"", diag);
        if (name.len == 0) return sync.invalid(diag, plugin, "an option has an empty name", .{});
        for (option_decls[0..i]) |prev| if (std.mem.eql(u8, prev.name, name)) return sync.invalid(diag, plugin, "option \"{s}\" is declared twice", .{name});
        const type_name = try sync.string(obj.get("type"), plugin, "option \"type\"", diag);
        const t = std.meta.stringToEnum(OptionType, type_name) orelse
            return sync.invalid(diag, plugin, "option \"{s}\" has type \"{s}\" (expected \"string\", \"strings\" or \"bool\")", .{ name, type_name });
        o.* = .{ .name = name, .type = t, .about = try sync.string(obj.get("about"), plugin, "option \"about\"", diag) };
    }
    return .{ .files = files, .paths = paths, .rules = rules, .options = option_decls };
}

fn requireField(root: std.json.ObjectMap, field: []const u8, plugin: []const u8, diag: ?*Diagnostic) Error!std.json.Value {
    return root.get(field) orelse sync.invalid(diag, plugin, "\"{s}\" is missing", .{field});
}

pub fn effective(
    a: Allocator,
    spec: workspace_mod.SyncResolverSpec,
    decl: Declaration,
    workspace_rules: []const []const u8,
    diag: ?*Diagnostic,
) Error!Effective {
    const plugin = spec.name;
    var by_rule: std.StringArrayHashMapUnmanaged(std.ArrayList([]const u8)) = .empty;
    var whole: std.StringHashMapUnmanaged(void) = .empty;
    for (spec.skips) |skip| for (skip.rules) |rule| {
        if (std.mem.eql(u8, rule, any_rule)) {
            diagnostic.report(diag, "plugin \"{s}\": `skip \"*\"` is not a rule; name each rule to skip", .{plugin});
            return error.InvalidSyncConfig;
        }
        if (decl.find(rule)) |r| {
            if (r.kind == .required) {
                diagnostic.report(diag, "plugin \"{s}\": `skip \"{s}\"`: the plugin cannot sync without rule \"{s}\"; use `exclude` to keep it out of directories", .{ plugin, rule, rule });
                return error.InvalidSyncConfig;
            }
        } else if (!decl.coversAny()) {
            diagnostic.report(diag, "plugin \"{s}\": `skip \"{s}\"` names a rule the plugin does not emit (it declares {f})", .{ plugin, rule, ruleList(decl) });
            return error.InvalidSyncConfig;
        }
        const pattern = skip.in orelse whole_scope;
        if (std.mem.eql(u8, pattern, whole_scope)) try whole.put(a, rule, {});
        try addSkip(a, &by_rule, rule, pattern);
    };

    var warnings: std.ArrayList(Warning) = .empty;
    for (decl.rules) |r| {
        if (std.mem.eql(u8, r.rule, any_rule) or path_mod.containsStr(workspace_rules, r.rule)) continue;
        switch (r.kind) {
            .required => {
                diagnostic.report(diag, "plugin \"{s}\" cannot sync without rule \"{s}\", which the workspace's rules do not provide; add it to the rules (or the rules overlay), or remove the plugin's `sync` block", .{ plugin, r.rule });
                return error.MissingRule;
            },
            .default => if (!whole.contains(r.rule)) try warnings.append(a, .{ .plugin = plugin, .rule = r.rule }),
            .existing => {},
        }
        try addSkip(a, &by_rule, r.rule, whole_scope);
    }

    const skips = try a.alloc(sync.Skip, by_rule.count());
    for (by_rule.keys(), by_rule.values(), skips) |rule, globs, *s| s.* = .{ .rule = rule, .in = globs.items };
    std.mem.sort(sync.Skip, skips, {}, struct {
        fn lt(_: void, x: sync.Skip, y: sync.Skip) bool {
            return std.mem.lessThan(u8, x.rule, y.rule);
        }
    }.lt);
    return .{ .skips = skips, .options = try options(a, plugin, spec.options, decl, diag), .warnings = warnings.items };
}

fn addSkip(a: Allocator, by_rule: *std.StringArrayHashMapUnmanaged(std.ArrayList([]const u8)), rule: []const u8, pattern: []const u8) Allocator.Error!void {
    const gop = try by_rule.getOrPut(a, rule);
    if (!gop.found_existing) gop.value_ptr.* = .empty;
    if (!path_mod.containsStr(gop.value_ptr.items, pattern)) try gop.value_ptr.append(a, pattern);
}

fn options(a: Allocator, plugin: []const u8, given: []const workspace_mod.SyncOption, decl: Declaration, diag: ?*Diagnostic) Error![]const sync.Option {
    const out = try a.alloc(sync.Option, given.len);
    for (given, out, 0..) |g, *o, i| {
        for (given[0..i]) |prev| if (std.mem.eql(u8, prev.name, g.name)) {
            diagnostic.report(diag, "plugin \"{s}\": option \"{s}\" is set twice", .{ plugin, g.name });
            return error.InvalidSyncConfig;
        };
        const d = for (decl.options) |d| {
            if (std.mem.eql(u8, d.name, g.name)) break d;
        } else {
            diagnostic.report(diag, "plugin \"{s}\": option \"{s}\" is not one the plugin accepts ({f})", .{ plugin, g.name, optionList(decl) });
            return error.InvalidSyncConfig;
        };
        o.* = .{ .name = g.name, .value = optionValue(a, d.type, g.values) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.WrongType => {
                diagnostic.report(diag, "plugin \"{s}\": option \"{s}\" takes {s}", .{ plugin, g.name, switch (d.type) {
                    .string => "one string",
                    .strings => "one or more strings",
                    .bool => "one boolean (#true or #false)",
                } });
                return error.InvalidSyncConfig;
            },
        } };
    }
    return out;
}

fn optionValue(a: Allocator, t: OptionType, values: []const workspace_mod.SyncOptionValue) error{ WrongType, OutOfMemory }!sync.OptionValue {
    switch (t) {
        .string => {
            if (values.len != 1 or values[0] != .string) return error.WrongType;
            return .{ .string = values[0].string };
        },
        .bool => {
            if (values.len != 1 or values[0] != .bool) return error.WrongType;
            return .{ .bool = values[0].bool };
        },
        .strings => {
            const out = try a.alloc([]const u8, values.len);
            for (values, out) |v, *o| {
                if (v != .string) return error.WrongType;
                o.* = v.string;
            }
            return .{ .strings = out };
        },
    }
}

const RuleList = struct {
    decl: Declaration,

    pub fn format(self: RuleList, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var first = true;
        for (self.decl.rules) |r| {
            if (std.mem.eql(u8, r.rule, any_rule)) continue;
            try w.print("{s}\"{s}\"", .{ if (first) "" else ", ", r.rule });
            first = false;
        }
        if (first) try w.writeAll("no rule");
    }
};

fn ruleList(decl: Declaration) RuleList {
    return .{ .decl = decl };
}

const OptionList = struct {
    decl: Declaration,

    pub fn format(self: OptionList, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.decl.options.len == 0) return w.writeAll("it accepts none");
        for (self.decl.options, 0..) |o, i| try w.print("{s}\"{s}\"", .{ if (i == 0) "it accepts " else ", ", o.name });
    }
};

fn optionList(decl: Declaration) OptionList {
    return .{ .decl = decl };
}

pub fn skipped(skips: []const sync.Skip, rule: []const u8, dir: []const u8) bool {
    for (skips) |s| {
        if (!std.mem.eql(u8, s.rule, rule)) continue;
        for (s.in) |pattern| if (glob_match.match(pattern, dir)) return true;
    }
    return false;
}

pub fn verify(a: Allocator, plugin: []const u8, decl: Declaration, skips: []const sync.Skip, resolved: []sync.Resolved, diag: ?*Diagnostic) Error!void {
    for (resolved) |*r| {
        const label = try sync.labelOf(a, r.dir, r.name);
        const d = decl.find(r.rule) orelse decl.find(any_rule) orelse {
            diagnostic.report(diag, "plugin \"{s}\" returned {s}, a {s} target, but does not declare rule \"{s}\"", .{ plugin, label, r.rule, r.rule });
            return error.InvalidResolverOutput;
        };
        if (skipped(skips, r.rule, r.dir)) {
            diagnostic.report(diag, "plugin \"{s}\" returned {s}, a {s} target, but rule \"{s}\" is skipped there", .{ plugin, label, r.rule, r.rule });
            return error.InvalidResolverOutput;
        }
        r.existing_only = d.kind == .existing;
    }
}

const testing = std.testing;

const terraform_decl: Declaration = .{
    .files = &.{"**/*.tf"},
    .rules = &.{
        .{ .rule = "terraform_module", .kind = .required, .when = "every module" },
        .{ .rule = "terraform_plan", .kind = .default, .name = "plan", .when = "a root" },
        .{ .rule = "terraform_apply", .kind = .default, .name = "apply", .when = "a root" },
        .{ .rule = "terraform_vendor", .kind = .existing, .when = "an existing one" },
    },
    .options = &.{
        .{ .name = "mode", .type = .string, .about = "m" },
        .{ .name = "dirs", .type = .strings, .about = "d" },
        .{ .name = "on", .type = .bool, .about = "o" },
    },
};

const all_rules: []const []const u8 = &.{ "terraform_apply", "terraform_module", "terraform_plan", "terraform_vendor" };

fn tfSpec(skips: []const workspace_mod.SyncSkip, opts: []const workspace_mod.SyncOption) workspace_mod.SyncResolverSpec {
    return .{ .name = "terraform", .module = .{ .path = "tf.wasm" }, .include = &.{"**"}, .skips = skips, .options = opts };
}

test "parseDeclareResponse reads the file globs, the rules and the options" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const decl = try parseDeclareResponse(a, "tf", "{\"protocol\":3,\"files\":[\"**/*.tf\"],\"rules\":[{\"rule\":\"terraform_module\",\"kind\":\"required\",\"when\":\"w\"},{\"rule\":\"terraform_apply\",\"kind\":\"default\",\"name\":\"apply\",\"when\":\"w\"},{\"rule\":\"*\",\"kind\":\"existing\",\"when\":\"w\"}],\"options\":[{\"name\":\"mode\",\"type\":\"strings\",\"about\":\"a\"}]}", null);
    try testing.expectEqualStrings("**/*.tf", decl.files[0]);
    try testing.expectEqual(Kind.default, decl.find("terraform_apply").?.kind);
    try testing.expectEqualStrings("apply", decl.find("terraform_apply").?.name.?);
    try testing.expect(decl.find("terraform_module").?.name == null);
    try testing.expect(decl.coversAny());
    try testing.expectEqual(OptionType.strings, decl.options[0].type);
    try testing.expectEqual(0, (try parseDeclareResponse(a, "tf", "{\"protocol\":3,\"files\":[],\"rules\":[]}", null)).options.len);
    try testing.expectEqual(0, decl.paths.len);
    const listed = try parseDeclareResponse(a, "go", "{\"protocol\":3,\"files\":[\"**/*.go\"],\"paths\":[\"**\"],\"rules\":[]}", null);
    try testing.expectEqualStrings("**", listed.paths[0]);
}

test "parseDeclareResponse rejects a malformed declaration, naming the plugin" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag = Diagnostic.init(testing.allocator);
    defer diag.deinit();
    const r = "\"when\":\"w\"";
    const cases = [_]struct { json: []const u8, msg: []const u8 }{
        .{ .json = "{\"protocol\":1,\"files\":[],\"rules\":[]}", .msg = "response protocol is not 3" },
        .{ .json = "{\"protocol\":3,\"rules\":[]}", .msg = "\"files\" is missing" },
        .{ .json = "{\"protocol\":3,\"files\":[\"/abs/**\"],\"rules\":[]}", .msg = "file glob \"/abs/**\" is not workspace-relative" },
        .{ .json = "{\"protocol\":3,\"files\":[]}", .msg = "\"rules\" is missing" },
        .{ .json = "{\"protocol\":3,\"files\":[],\"paths\":[\"\"],\"rules\":[]}", .msg = "path glob \"\" is not workspace-relative" },
        .{ .json = "{\"protocol\":3,\"files\":[],\"paths\":\"**\",\"rules\":[]}", .msg = "\"paths\" is not an array" },
        .{ .json = "{\"protocol\":3,\"files\":[],\"rules\":[{\"rule\":\"a\",\"kind\":\"maybe\"," ++ r ++ "}]}", .msg = "rule \"a\" has kind \"maybe\" (expected \"required\", \"default\" or \"existing\")" },
        .{ .json = "{\"protocol\":3,\"files\":[],\"rules\":[{\"rule\":\"a b\",\"kind\":\"default\"," ++ r ++ "}]}", .msg = "rule \"a b\" is not a bare KDL identifier" },
        .{ .json = "{\"protocol\":3,\"files\":[],\"rules\":[{\"rule\":\"*\",\"kind\":\"default\"," ++ r ++ "}]}", .msg = "rule \"*\" must have kind \"existing\"" },
        .{ .json = "{\"protocol\":3,\"files\":[],\"rules\":[{\"rule\":\"a\",\"kind\":\"default\"," ++ r ++ "},{\"rule\":\"a\",\"kind\":\"existing\"," ++ r ++ "}]}", .msg = "rule \"a\" is declared twice" },
        .{ .json = "{\"protocol\":3,\"files\":[],\"rules\":[{\"rule\":\"a\",\"kind\":\"default\",\"name\":\"x:y\"," ++ r ++ "}]}", .msg = "rule \"a\" has default name \"x:y\", which is not a valid target name" },
        .{ .json = "{\"protocol\":3,\"files\":[],\"rules\":[{\"rule\":\"a\",\"kind\":\"default\"}]}", .msg = "rule \"when\" is missing" },
        .{ .json = "{\"protocol\":3,\"files\":[],\"rules\":[],\"options\":[{\"name\":\"o\",\"type\":\"int\",\"about\":\"a\"}]}", .msg = "option \"o\" has type \"int\" (expected \"string\", \"strings\" or \"bool\")" },
        .{ .json = "{\"protocol\":3,\"files\":[],\"rules\":[],\"options\":[{\"name\":\"o\",\"type\":\"bool\",\"about\":\"a\"},{\"name\":\"o\",\"type\":\"bool\",\"about\":\"a\"}]}", .msg = "option \"o\" is declared twice" },
    };
    for (cases) |case| {
        try testing.expectError(error.InvalidResolverOutput, parseDeclareResponse(a, "tf", case.json, &diag));
        const want = try std.fmt.allocPrint(a, "resolver \"tf\" broke protocol 3: {s}", .{case.msg});
        try testing.expectEqualStrings(want, diag.get().?);
    }
    try testing.expectError(error.ResolverFailed, parseDeclareResponse(a, "tf", "{\"protocol\":3,\"error\":\"no\"}", &diag));
}

test "effective merges config skips by rule, and skips a missing default rule everywhere with one warning" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const eff = try effective(a, tfSpec(&.{
        .{ .rules = &.{"terraform_apply"}, .in = "infra/modules/**" },
        .{ .rules = &.{ "terraform_apply", "terraform_plan" }, .in = "legacy/**" },
    }, &.{}), terraform_decl, &.{ "terraform_module", "terraform_apply", "terraform_vendor" }, null);
    try testing.expectEqual(2, eff.skips.len);
    try testing.expectEqualStrings("terraform_apply", eff.skips[0].rule);
    try testing.expectEqual(2, eff.skips[0].in.len);
    try testing.expectEqualStrings("legacy/**", eff.skips[0].in[1]);
    try testing.expectEqualStrings("terraform_plan", eff.skips[1].rule);
    try testing.expectEqualStrings("legacy/**", eff.skips[1].in[0]);
    try testing.expectEqualStrings("**", eff.skips[1].in[1]);
    try testing.expectEqual(1, eff.warnings.len);
    const msg = try std.fmt.allocPrint(a, "{f}", .{eff.warnings[0]});
    try testing.expectEqualStrings("plugin \"terraform\" emits rule \"terraform_plan\", which the workspace's rules do not provide, so sync skips it; add the rule, or add `skip \"terraform_plan\"` to the plugin's `sync` block", msg);
}

test "effective skips a rule skipped in config, or an existing-only rule, silently when the workspace lacks it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const eff = try effective(a, tfSpec(&.{.{ .rules = &.{"terraform_plan"} }}, &.{}), terraform_decl, &.{ "terraform_module", "terraform_apply" }, null);
    try testing.expectEqual(0, eff.warnings.len);
    try testing.expectEqual(0, (try effective(a, tfSpec(&.{.{ .rules = &.{"terraform_plan"}, .in = "**" }}, &.{}), terraform_decl, &.{ "terraform_module", "terraform_apply" }, null)).warnings.len);
    try testing.expectEqual(2, eff.skips.len);
    try testing.expectEqualStrings("terraform_plan", eff.skips[0].rule);
    try testing.expectEqualStrings("terraform_vendor", eff.skips[1].rule);
    try testing.expectEqual(0, (try effective(a, tfSpec(&.{}, &.{}), terraform_decl, all_rules, null)).skips.len);
}

test "effective fails for a skip of an undeclared or required rule, and for a missing required rule" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag = Diagnostic.init(testing.allocator);
    defer diag.deinit();
    try testing.expectError(error.InvalidSyncConfig, effective(a, tfSpec(&.{.{ .rules = &.{"terraform_destroy"} }}, &.{}), terraform_decl, all_rules, &diag));
    try testing.expectEqualStrings("plugin \"terraform\": `skip \"terraform_destroy\"` names a rule the plugin does not emit (it declares \"terraform_module\", \"terraform_plan\", \"terraform_apply\", \"terraform_vendor\")", diag.get().?);
    try testing.expectError(error.InvalidSyncConfig, effective(a, tfSpec(&.{.{ .rules = &.{"terraform_module"}, .in = "x/**" }}, &.{}), terraform_decl, all_rules, &diag));
    try testing.expectEqualStrings("plugin \"terraform\": `skip \"terraform_module\"`: the plugin cannot sync without rule \"terraform_module\"; use `exclude` to keep it out of directories", diag.get().?);
    try testing.expectError(error.MissingRule, effective(a, tfSpec(&.{}, &.{}), terraform_decl, &.{"terraform_plan"}, &diag));
    try testing.expectEqualStrings("plugin \"terraform\" cannot sync without rule \"terraform_module\", which the workspace's rules do not provide; add it to the rules (or the rules overlay), or remove the plugin's `sync` block", diag.get().?);
}

test "a plugin that declares rule \"*\" accepts a skip of any rule but \"*\"" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag = Diagnostic.init(testing.allocator);
    defer diag.deinit();
    const ts: Declaration = .{ .files = &.{}, .rules = &.{ .{ .rule = "ts_library", .kind = .required, .when = "w" }, .{ .rule = "*", .kind = .existing, .when = "w" } } };
    const eff = try effective(a, tfSpec(&.{.{ .rules = &.{"bun_test"} }}, &.{}), ts, &.{"ts_library"}, &diag);
    try testing.expectEqualStrings("bun_test", eff.skips[0].rule);
    try testing.expectError(error.InvalidSyncConfig, effective(a, tfSpec(&.{.{ .rules = &.{"*"} }}, &.{}), ts, &.{"ts_library"}, &diag));
}

test "effective checks each option against the declaration" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag = Diagnostic.init(testing.allocator);
    defer diag.deinit();
    const eff = try effective(a, tfSpec(&.{}, &.{
        .{ .name = "mode", .values = &.{.{ .string = "fast" }} },
        .{ .name = "dirs", .values = &.{ .{ .string = "a" }, .{ .string = "b" } } },
        .{ .name = "on", .values = &.{.{ .bool = false }} },
    }), terraform_decl, all_rules, &diag);
    try testing.expectEqualStrings("fast", eff.options[0].value.string);
    try testing.expectEqualStrings("b", eff.options[1].value.strings[1]);
    try testing.expect(!eff.options[2].value.bool);

    const cases = [_]struct { opts: []const workspace_mod.SyncOption, msg: []const u8 }{
        .{ .opts = &.{.{ .name = "speed", .values = &.{.{ .string = "x" }} }}, .msg = "plugin \"terraform\": option \"speed\" is not one the plugin accepts (it accepts \"mode\", \"dirs\", \"on\")" },
        .{ .opts = &.{.{ .name = "mode", .values = &.{ .{ .string = "a" }, .{ .string = "b" } } }}, .msg = "plugin \"terraform\": option \"mode\" takes one string" },
        .{ .opts = &.{.{ .name = "on", .values = &.{.{ .string = "yes" }} }}, .msg = "plugin \"terraform\": option \"on\" takes one boolean (#true or #false)" },
        .{ .opts = &.{.{ .name = "dirs", .values = &.{.{ .bool = true }} }}, .msg = "plugin \"terraform\": option \"dirs\" takes one or more strings" },
        .{ .opts = &.{ .{ .name = "on", .values = &.{.{ .bool = true }} }, .{ .name = "on", .values = &.{.{ .bool = true }} } }, .msg = "plugin \"terraform\": option \"on\" is set twice" },
    };
    for (cases) |case| {
        try testing.expectError(error.InvalidSyncConfig, effective(a, tfSpec(&.{}, case.opts), terraform_decl, all_rules, &diag));
        try testing.expectEqualStrings(case.msg, diag.get().?);
    }
}

test "verify rejects an undeclared rule and a skipped one, and marks existing-only targets" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag = Diagnostic.init(testing.allocator);
    defer diag.deinit();
    const skips: []const sync.Skip = &.{.{ .rule = "terraform_apply", .in = &.{"infra/modules/**"} }};
    var ok = [_]sync.Resolved{
        .{ .resolver = "terraform", .dir = "infra/live", .rule = "terraform_apply", .name = "apply" },
        .{ .resolver = "terraform", .dir = "infra/live", .rule = "terraform_vendor", .name = "vendor" },
    };
    try verify(a, "terraform", terraform_decl, skips, &ok, &diag);
    try testing.expect(!ok[0].existing_only);
    try testing.expect(ok[1].existing_only);

    var skipped_target = [_]sync.Resolved{.{ .resolver = "terraform", .dir = "infra/modules", .rule = "terraform_apply", .name = "apply" }};
    try testing.expectError(error.InvalidResolverOutput, verify(a, "terraform", terraform_decl, skips, &skipped_target, &diag));
    try testing.expectEqualStrings("plugin \"terraform\" returned //infra/modules:apply, a terraform_apply target, but rule \"terraform_apply\" is skipped there", diag.get().?);

    var undeclared = [_]sync.Resolved{.{ .resolver = "terraform", .dir = "infra/live", .rule = "terraform_destroy", .name = "destroy" }};
    try testing.expectError(error.InvalidResolverOutput, verify(a, "terraform", terraform_decl, skips, &undeclared, &diag));
    try testing.expectEqualStrings("plugin \"terraform\" returned //infra/live:destroy, a terraform_destroy target, but does not declare rule \"terraform_destroy\"", diag.get().?);
}
