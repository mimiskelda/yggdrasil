const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const depset_mod = @import("../depset/depset.zig");
const digest_mod = @import("../cas/digest.zig");
const exec_constraint = @import("../loader/exec_constraint.zig");
const fs_mod = @import("../loader/fs.zig");

pub const DepsetId = depset_mod.DepsetId;
pub const Digest = digest_mod.Digest;
pub const Exec = exec_constraint.Constraint;

pub const IrError = error{
    InvalidRuleOutput,
    InvalidExecConstraint,
    InvalidProviderValue,
    InvalidOutputPath,
} || Allocator.Error || std.json.ParseError(std.json.Scanner);

pub const EnvVar = struct {
    key: []const u8,
    value: []const u8,

    fn lessThan(_: void, a: EnvVar, b: EnvVar) bool {
        return std.mem.order(u8, a.key, b.key) == .lt;
    }
};

pub const Property = struct {
    key: []const u8,
    value: []const u8,

    fn lessThan(_: void, a: Property, b: Property) bool {
        return std.mem.order(u8, a.key, b.key) == .lt;
    }
};

pub const Action = struct {
    argv: []const []const u8,
    env: []const EnvVar,
    input_depset: DepsetId,
    outputs: []const []const u8,
    platform_properties: []const Property,
    toolchains: []const []const u8 = &.{},
    exec: Exec = .any,

    pub fn jsonStringify(self: Action, jws: anytype) !void {
        try jws.beginObject();
        try jws.objectField("argv");
        try jws.write(self.argv);
        try jws.objectField("env");
        try jws.beginArray();
        for (self.env) |e| {
            try jws.beginObject();
            try jws.objectField("key");
            try jws.write(e.key);
            try jws.objectField("value");
            try jws.write(e.value);
            try jws.endObject();
        }
        try jws.endArray();
        try jws.objectField("input_depset");
        try jws.write(self.input_depset);
        try jws.objectField("outputs");
        try jws.write(self.outputs);
        try jws.objectField("platform_properties");
        try jws.beginArray();
        for (self.platform_properties) |p| {
            try jws.beginObject();
            try jws.objectField("key");
            try jws.write(p.key);
            try jws.objectField("value");
            try jws.write(p.value);
            try jws.endObject();
        }
        try jws.endArray();
        if (self.toolchains.len > 0) {
            try jws.objectField("toolchains");
            try jws.write(self.toolchains);
        }
        try writeExec(jws, self.exec);
        try jws.endObject();
    }
};

pub const RunSpec = struct {
    entrypoint: []const []const u8,
    pass_through_env: []const []const u8,
    input_depset: DepsetId,
    toolchains: []const []const u8 = &.{},
    exec: Exec = .any,
    locks: []const []const u8 = &.{},

    pub fn jsonStringify(self: RunSpec, jws: anytype) !void {
        try jws.beginObject();
        try jws.objectField("entrypoint");
        try jws.write(self.entrypoint);
        try jws.objectField("pass_through_env");
        try jws.write(self.pass_through_env);
        try jws.objectField("input_depset");
        try jws.write(self.input_depset);
        if (self.toolchains.len > 0) {
            try jws.objectField("toolchains");
            try jws.write(self.toolchains);
        }
        try writeExec(jws, self.exec);
        if (self.locks.len > 0) {
            try jws.objectField("locks");
            try jws.write(self.locks);
        }
        try jws.endObject();
    }
};

fn writeExec(jws: anytype, exec: Exec) !void {
    if (exec == .any) return;
    try jws.objectField("exec");
    try jws.write(@tagName(exec));
}

pub const ProviderValue = union(enum) {
    string: []const u8,
    integer: i64,
    boolean: bool,
    depset: DepsetId,
    string_list: []const []const u8,

    pub fn jsonStringify(self: ProviderValue, jws: anytype) !void {
        try jws.beginObject();
        switch (self) {
            .string => |s| {
                try jws.objectField("type");
                try jws.write("string");
                try jws.objectField("value");
                try jws.write(s);
            },
            .integer => |n| {
                try jws.objectField("type");
                try jws.write("integer");
                try jws.objectField("value");
                try jws.write(n);
            },
            .boolean => |b| {
                try jws.objectField("type");
                try jws.write("boolean");
                try jws.objectField("value");
                try jws.write(b);
            },
            .depset => |id| {
                try jws.objectField("type");
                try jws.write("depset");
                try jws.objectField("value");
                try jws.write(id);
            },
            .string_list => |items| {
                try jws.objectField("type");
                try jws.write("string_list");
                try jws.objectField("value");
                try jws.write(items);
            },
        }
        try jws.endObject();
    }
};

pub const ProviderField = struct {
    key: []const u8,
    value: ProviderValue,

    fn lessThan(_: void, a: ProviderField, b: ProviderField) bool {
        return std.mem.order(u8, a.key, b.key) == .lt;
    }
};

pub const Provider = struct {
    name: []const u8,
    fields: []const ProviderField,

    fn lessThan(_: void, a: Provider, b: Provider) bool {
        return std.mem.order(u8, a.name, b.name) == .lt;
    }

    pub fn getField(self: Provider, key: []const u8) ?ProviderValue {
        for (self.fields) |f| {
            if (std.mem.eql(u8, f.key, key)) return f.value;
        }
        return null;
    }

    pub fn jsonStringify(self: Provider, jws: anytype) !void {
        try jws.beginObject();
        try jws.objectField("name");
        try jws.write(self.name);
        try jws.objectField("fields");
        try jws.beginArray();
        for (self.fields) |f| {
            try jws.beginObject();
            try jws.objectField("key");
            try jws.write(f.key);
            try jws.objectField("value");
            try jws.write(f.value);
            try jws.endObject();
        }
        try jws.endArray();
        try jws.endObject();
    }
};

pub const RuleOutput = struct {
    arena: std.heap.ArenaAllocator,
    actions: []const Action,
    run_spec: ?RunSpec,
    providers: []const Provider,
    externals: []const []const u8 = &.{},

    pub fn deinit(self: *RuleOutput) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn findProvider(self: *const RuleOutput, name: []const u8) ?Provider {
        for (self.providers) |p| {
            if (std.mem.eql(u8, p.name, name)) return p;
        }
        return null;
    }

    pub fn jsonStringify(self: *const RuleOutput, jws: anytype) !void {
        try jws.beginObject();
        try jws.objectField("actions");
        try jws.write(self.actions);
        try jws.objectField("run_spec");
        try jws.write(self.run_spec);
        try jws.objectField("providers");
        try jws.write(self.providers);
        try jws.objectField("externals");
        try jws.write(self.externals);
        try jws.endObject();
    }

    pub fn findDepsetRefOutOfRange(self: *const RuleOutput, limit: usize) ?DepsetId {
        for (self.actions) |act| {
            if (act.input_depset >= limit) return act.input_depset;
        }
        if (self.run_spec) |rs| {
            if (rs.input_depset >= limit) return rs.input_depset;
        }
        for (self.providers) |p| {
            for (p.fields) |f| switch (f.value) {
                .depset => |id| if (id >= limit) return id,
                else => {},
            };
        }
        return null;
    }

    pub fn remapDepsets(self: *RuleOutput, map: []const DepsetId) error{InvalidRuleOutput}!void {
        if (self.findDepsetRefOutOfRange(map.len) != null) return error.InvalidRuleOutput;
        for (@constCast(self.actions)) |*act| act.input_depset = map[@intCast(act.input_depset)];
        if (self.run_spec) |*rs| rs.input_depset = map[@intCast(rs.input_depset)];
        for (self.providers) |p| {
            for (@constCast(p.fields)) |*f| switch (f.value) {
                .depset => |*id| id.* = map[@intCast(id.*)],
                else => {},
            };
        }
    }

    pub fn overrideExec(self: *RuleOutput, runs_on: Exec) void {
        for (@constCast(self.actions)) |*act| act.exec = runs_on;
        if (self.run_spec) |*rs| rs.exec = runs_on;
    }

    pub fn toJsonAlloc(self: *const RuleOutput, allocator: Allocator) ![]u8 {
        var out: Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        try std.json.Stringify.value(self, .{}, &out.writer);
        return out.toOwnedSlice();
    }

    pub fn computeDigest(self: *const RuleOutput, allocator: Allocator) !Digest {
        const json_bytes = try self.toJsonAlloc(allocator);
        defer allocator.free(json_bytes);
        return Digest.fromBytes(json_bytes);
    }
};

pub fn parseRuleOutputJson(allocator: Allocator, json_bytes: []const u8) IrError!RuleOutput {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json_bytes, .{});
    defer parsed.deinit();
    return parseRuleOutputValue(allocator, parsed.value);
}

pub fn parseRuleOutputValue(allocator: Allocator, value: std.json.Value) IrError!RuleOutput {
    const root = switch (value) {
        .object => |o| o,
        else => return error.InvalidRuleOutput,
    };

    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    const actions_arr = if (root.get("actions")) |actions_val| switch (actions_val) {
        .array => |arr| arr.items,
        else => return error.InvalidRuleOutput,
    } else &[_]std.json.Value{};
    const actions = try a.alloc(Action, actions_arr.len);
    for (actions_arr, 0..) |act_val, i| {
        actions[i] = try parseActionJson(a, act_val);
    }

    const run_spec: ?RunSpec = if (root.get("run_spec")) |rs_val| switch (rs_val) {
        .null => null,
        .object => try parseRunSpecJson(a, rs_val),
        else => return error.InvalidRuleOutput,
    } else null;

    const providers: []Provider = if (root.get("providers")) |p_val| blk: {
        const arr = switch (p_val) {
            .array => |x| x.items,
            else => return error.InvalidRuleOutput,
        };
        const out = try a.alloc(Provider, arr.len);
        for (arr, 0..) |pv, i| {
            out[i] = try parseProviderJson(a, pv);
        }
        std.mem.sort(Provider, out, {}, Provider.lessThan);
        break :blk out;
    } else &.{};

    const externals: []const []const u8 = if (root.get("externals")) |e_val| switch (e_val) {
        .null => &.{},
        else => try parseStringArray(a, e_val),
    } else &.{};

    return .{
        .arena = arena,
        .actions = actions,
        .run_spec = run_spec,
        .providers = providers,
        .externals = externals,
    };
}

fn dedupStrings(items: [][]const u8) []const []const u8 {
    var n: usize = 0;
    outer: for (items) |item| {
        for (items[0..n]) |kept| if (std.mem.eql(u8, kept, item)) continue :outer;
        items[n] = item;
        n += 1;
    }
    return items[0..n];
}

fn parseActionJson(a: Allocator, val: std.json.Value) IrError!Action {
    const obj = switch (val) {
        .object => |o| o,
        else => return error.InvalidRuleOutput,
    };
    const argv = try parseStringArray(a, obj.get("argv") orelse return error.InvalidRuleOutput);
    const outputs = try parseStringArray(a, obj.get("outputs") orelse return error.InvalidRuleOutput);
    for (outputs) |out_path| if (!fs_mod.isCleanRelativePath(out_path)) return error.InvalidOutputPath;
    const input_depset = try parseU64(obj.get("input_depset") orelse return error.InvalidRuleOutput);

    const env = if (obj.get("env")) |ev| try parseKeyValueArray(EnvVar, a, ev) else &[_]EnvVar{};
    const props = if (obj.get("platform_properties")) |pv| try parseKeyValueArray(Property, a, pv) else &[_]Property{};
    const toolchains = if (obj.get("toolchains")) |tv| dedupStrings(@constCast(try parseStringArray(a, tv))) else &[_][]const u8{};

    return .{
        .argv = argv,
        .env = env,
        .input_depset = input_depset,
        .outputs = outputs,
        .platform_properties = props,
        .toolchains = toolchains,
        .exec = try parseExec(obj.get("exec")),
    };
}

fn parseRunSpecJson(a: Allocator, val: std.json.Value) IrError!RunSpec {
    const obj = switch (val) {
        .object => |o| o,
        else => return error.InvalidRuleOutput,
    };
    const entrypoint = try parseStringArray(a, obj.get("entrypoint") orelse return error.InvalidRuleOutput);
    const pass_through_env = if (obj.get("pass_through_env")) |v| try parseStringArray(a, v) else &[_][]const u8{};
    const input_depset = try parseU64(obj.get("input_depset") orelse return error.InvalidRuleOutput);
    const toolchains = if (obj.get("toolchains")) |tv| dedupStrings(@constCast(try parseStringArray(a, tv))) else &[_][]const u8{};
    return .{
        .entrypoint = entrypoint,
        .pass_through_env = pass_through_env,
        .input_depset = input_depset,
        .toolchains = toolchains,
        .exec = try parseExec(obj.get("exec")),
        .locks = if (obj.get("locks")) |v| try parseLocks(a, v) else &[_][]const u8{},
    };
}

fn parseLocks(a: Allocator, val: std.json.Value) IrError![]const []const u8 {
    const names = @constCast(try parseStringArray(a, val));
    for (names) |name| if (name.len == 0) return error.InvalidRuleOutput;
    std.mem.sort([]const u8, names, {}, struct {
        fn lt(_: void, l: []const u8, r: []const u8) bool {
            return std.mem.order(u8, l, r) == .lt;
        }
    }.lt);
    var n: usize = 0;
    for (names) |name| {
        if (n > 0 and std.mem.eql(u8, names[n - 1], name)) continue;
        names[n] = name;
        n += 1;
    }
    return names[0..n];
}

fn parseExec(val: ?std.json.Value) IrError!Exec {
    const v = val orelse return .any;
    return switch (v) {
        .string => |s| Exec.parse(s) orelse error.InvalidExecConstraint,
        else => error.InvalidExecConstraint,
    };
}

fn parseProviderJson(a: Allocator, val: std.json.Value) IrError!Provider {
    const obj = switch (val) {
        .object => |o| o,
        else => return error.InvalidRuleOutput,
    };
    const name_val = obj.get("name") orelse return error.InvalidRuleOutput;
    const name = switch (name_val) {
        .string => |s| try a.dupe(u8, s),
        else => return error.InvalidRuleOutput,
    };
    const fields_val = obj.get("fields") orelse return error.InvalidRuleOutput;
    const fields_arr = switch (fields_val) {
        .array => |arr| arr.items,
        else => return error.InvalidRuleOutput,
    };
    const fields = try a.alloc(ProviderField, fields_arr.len);
    for (fields_arr, 0..) |fv, i| {
        const fobj = switch (fv) {
            .object => |o| o,
            else => return error.InvalidRuleOutput,
        };
        const key_v = fobj.get("key") orelse return error.InvalidRuleOutput;
        const key = switch (key_v) {
            .string => |s| try a.dupe(u8, s),
            else => return error.InvalidRuleOutput,
        };
        const val_v = fobj.get("value") orelse return error.InvalidRuleOutput;
        fields[i] = .{
            .key = key,
            .value = try parseProviderValueJson(a, val_v),
        };
    }
    std.mem.sort(ProviderField, fields, {}, ProviderField.lessThan);
    return .{
        .name = name,
        .fields = fields,
    };
}

fn parseProviderValueJson(a: Allocator, val: std.json.Value) IrError!ProviderValue {
    const obj = switch (val) {
        .object => |o| o,
        else => return error.InvalidProviderValue,
    };
    const type_v = obj.get("type") orelse return error.InvalidProviderValue;
    const type_str = switch (type_v) {
        .string => |s| s,
        else => return error.InvalidProviderValue,
    };
    const inner = obj.get("value") orelse return error.InvalidProviderValue;

    if (std.mem.eql(u8, type_str, "string")) {
        return switch (inner) {
            .string => |s| .{ .string = try a.dupe(u8, s) },
            else => error.InvalidProviderValue,
        };
    } else if (std.mem.eql(u8, type_str, "integer")) {
        return switch (inner) {
            .integer => |n| .{ .integer = n },
            else => error.InvalidProviderValue,
        };
    } else if (std.mem.eql(u8, type_str, "boolean")) {
        return switch (inner) {
            .bool => |b| .{ .boolean = b },
            else => error.InvalidProviderValue,
        };
    } else if (std.mem.eql(u8, type_str, "depset")) {
        return .{ .depset = try parseU64(inner) };
    } else if (std.mem.eql(u8, type_str, "string_list")) {
        return .{ .string_list = try parseStringArray(a, inner) };
    } else {
        return error.InvalidProviderValue;
    }
}

fn parseStringArray(a: Allocator, val: std.json.Value) IrError![]const []const u8 {
    const arr = switch (val) {
        .array => |x| x.items,
        else => return error.InvalidRuleOutput,
    };
    const out = try a.alloc([]const u8, arr.len);
    for (arr, 0..) |item, i| {
        out[i] = switch (item) {
            .string => |s| try a.dupe(u8, s),
            else => return error.InvalidRuleOutput,
        };
    }
    return out;
}

fn parseKeyValueArray(comptime T: type, a: Allocator, val: std.json.Value) IrError![]const T {
    const arr = switch (val) {
        .array => |x| x.items,
        else => return error.InvalidRuleOutput,
    };
    const out = try a.alloc(T, arr.len);
    for (arr, 0..) |item, i| {
        const obj = switch (item) {
            .object => |o| o,
            else => return error.InvalidRuleOutput,
        };
        const k = obj.get("key") orelse return error.InvalidRuleOutput;
        const v = obj.get("value") orelse return error.InvalidRuleOutput;
        out[i] = .{
            .key = switch (k) {
                .string => |s| try a.dupe(u8, s),
                else => return error.InvalidRuleOutput,
            },
            .value = switch (v) {
                .string => |s| try a.dupe(u8, s),
                else => return error.InvalidRuleOutput,
            },
        };
    }
    std.mem.sort(T, out, {}, T.lessThan);
    return out;
}

fn parseU64(val: std.json.Value) IrError!u64 {
    return switch (val) {
        .integer => |n| if (n < 0) error.InvalidRuleOutput else @intCast(n),
        else => error.InvalidRuleOutput,
    };
}

test "a toolchain requested twice by an action or run spec is one request, in first-seen order" {
    var out = try parseRuleOutputJson(std.testing.allocator,
        \\{"depsets":[{"direct":[],"generated":[],"transitive":[]}],
        \\ "actions":[{"argv":["bun"],"env":[],"input_depset":0,"outputs":["o"],"platform_properties":[],"toolchains":["bun","zig","bun"]}],
        \\ "run_spec":{"entrypoint":["sh"],"pass_through_env":[],"input_depset":0,"toolchains":["zig","zig"]},
        \\ "providers":[],"externals":[]}
    );
    defer out.deinit();
    try std.testing.expectEqual(@as(usize, 2), out.actions[0].toolchains.len);
    try std.testing.expectEqualStrings("bun", out.actions[0].toolchains[0]);
    try std.testing.expectEqualStrings("zig", out.actions[0].toolchains[1]);
    try std.testing.expectEqual(@as(usize, 1), out.run_spec.?.toolchains.len);
}

test "a run spec's locks are optional, sorted and deduplicated, and an empty name is invalid" {
    const gpa = std.testing.allocator;
    var bare = try parseRuleOutputJson(gpa,
        \\{"run_spec":{"entrypoint":["sh"],"input_depset":0}}
    );
    defer bare.deinit();
    try std.testing.expectEqual(@as(usize, 0), bare.run_spec.?.locks.len);
    var locked = try parseRuleOutputJson(gpa,
        \\{"run_spec":{"entrypoint":["sh"],"input_depset":0,"locks":["workspace","bun-install","workspace"]}}
    );
    defer locked.deinit();
    const locks = locked.run_spec.?.locks;
    try std.testing.expectEqual(@as(usize, 2), locks.len);
    try std.testing.expectEqualStrings("bun-install", locks[0]);
    try std.testing.expectEqualStrings("workspace", locks[1]);
    try std.testing.expectError(error.InvalidRuleOutput, parseRuleOutputJson(gpa,
        \\{"run_spec":{"entrypoint":["sh"],"input_depset":0,"locks":[""]}}
    ));
}

test "RuleOutput parsing sorts env, platform_properties, and provider fields deterministically" {
    const gpa = std.testing.allocator;

    var out_a = try parseRuleOutputJson(gpa,
        \\{"actions":[{"argv":["/bin/sh","-c","cat a b > out"],"input_depset":7,"outputs":["out.txt"],
        \\  "env":[{"key":"Z_VAR","value":"1"},{"key":"A_VAR","value":"2"}],
        \\  "platform_properties":[{"key":"os","value":"linux"},{"key":"arch","value":"x86_64"}]}],
        \\ "providers":[{"name":"DefaultInfo","fields":[{"key":"files","value":{"type":"depset","value":7}},{"key":"executable","value":{"type":"boolean","value":false}}]}]}
    );
    defer out_a.deinit();
    var out_b = try parseRuleOutputJson(gpa,
        \\{"actions":[{"argv":["/bin/sh","-c","cat a b > out"],"input_depset":7,"outputs":["out.txt"],
        \\  "env":[{"key":"A_VAR","value":"2"},{"key":"Z_VAR","value":"1"}],
        \\  "platform_properties":[{"key":"arch","value":"x86_64"},{"key":"os","value":"linux"}]}],
        \\ "providers":[{"name":"DefaultInfo","fields":[{"key":"executable","value":{"type":"boolean","value":false}},{"key":"files","value":{"type":"depset","value":7}}]}]}
    );
    defer out_b.deinit();

    try std.testing.expectEqualStrings("A_VAR", out_a.actions[0].env[0].key);
    try std.testing.expectEqualStrings("Z_VAR", out_a.actions[0].env[1].key);
    try std.testing.expectEqualStrings("arch", out_a.actions[0].platform_properties[0].key);
    try std.testing.expectEqualStrings("os", out_a.actions[0].platform_properties[1].key);
    try std.testing.expectEqualStrings("executable", out_a.providers[0].fields[0].key);
    try std.testing.expectEqualStrings("files", out_a.providers[0].fields[1].key);

    const d_a = try out_a.computeDigest(gpa);
    const d_b = try out_b.computeDigest(gpa);
    try std.testing.expect(d_a.eql(d_b));

    const json = try out_a.toJsonAlloc(gpa);
    defer gpa.free(json);
    var parsed = try parseRuleOutputJson(gpa, json);
    defer parsed.deinit();

    const d_parsed = try parsed.computeDigest(gpa);
    try std.testing.expect(d_a.eql(d_parsed));
    try std.testing.expectEqual(@as(DepsetId, 7), parsed.findProvider("DefaultInfo").?.getField("files").?.depset);
}

test "exec is read for actions and the run spec, absent means any, and survives a JSON round trip" {
    const gpa = std.testing.allocator;
    var out = try parseRuleOutputJson(gpa,
        \\{"actions":[{"argv":["a"],"input_depset":0,"outputs":["o1"]},
        \\            {"argv":["b"],"input_depset":0,"outputs":["o2"],"exec":"target"},
        \\            {"argv":["c"],"input_depset":0,"outputs":["o3"],"exec":"any"}],
        \\ "run_spec":{"entrypoint":["sh"],"input_depset":0,"exec":"target"}}
    );
    defer out.deinit();
    try std.testing.expectEqual(Exec.any, out.actions[0].exec);
    try std.testing.expectEqual(Exec.target, out.actions[1].exec);
    try std.testing.expectEqual(Exec.any, out.actions[2].exec);
    try std.testing.expectEqual(Exec.target, out.run_spec.?.exec);

    const json = try out.toJsonAlloc(gpa);
    defer gpa.free(json);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, json, "\"exec\""));
    var again = try parseRuleOutputJson(gpa, json);
    defer again.deinit();
    try std.testing.expectEqual(Exec.target, again.actions[1].exec);
    try std.testing.expectEqual(Exec.any, again.actions[2].exec);
    try std.testing.expectEqual(Exec.target, again.run_spec.?.exec);

    var no_run = try parseRuleOutputJson(gpa,
        \\{"actions":[],"run_spec":{"entrypoint":["sh"],"input_depset":0}}
    );
    defer no_run.deinit();
    try std.testing.expectEqual(Exec.any, no_run.run_spec.?.exec);
}

test "an exec other than any or target fails the parse" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{
        \\{"actions":[{"argv":["a"],"input_depset":0,"outputs":["o"],"exec":"host"}]}
        ,
        \\{"actions":[{"argv":["a"],"input_depset":0,"outputs":["o"],"exec":null}]}
        ,
        \\{"actions":[{"argv":["a"],"input_depset":0,"outputs":["o"],"exec":1}]}
        ,
        \\{"run_spec":{"entrypoint":["sh"],"input_depset":0,"exec":"Target"}}
        ,
    }) |json| try std.testing.expectError(error.InvalidExecConstraint, parseRuleOutputJson(gpa, json));
}

test "overrideExec sets every action and the run spec, whatever the rule chose" {
    const gpa = std.testing.allocator;
    var out = try parseRuleOutputJson(gpa,
        \\{"actions":[{"argv":["a"],"input_depset":0,"outputs":["o1"],"exec":"target"},
        \\            {"argv":["b"],"input_depset":0,"outputs":["o2"]}],
        \\ "run_spec":{"entrypoint":["sh"],"input_depset":0,"exec":"target"}}
    );
    defer out.deinit();
    out.overrideExec(.any);
    for (out.actions) |act| try std.testing.expectEqual(Exec.any, act.exec);
    try std.testing.expectEqual(Exec.any, out.run_spec.?.exec);
    out.overrideExec(.target);
    for (out.actions) |act| try std.testing.expectEqual(Exec.target, act.exec);
    try std.testing.expectEqual(Exec.target, out.run_spec.?.exec);
}

test "an action output that is absolute, empty or leaves its directory fails the parse" {
    const bad = [_][]const u8{ "../x", "a/../../x", "/tmp/x", "", "a//b", "./a", "a/." };
    for (bad) |out| {
        const json = try std.fmt.allocPrint(std.testing.allocator,
            \\{{"actions":[{{"argv":["a"],"input_depset":0,"outputs":["{s}"]}}]}}
        , .{out});
        defer std.testing.allocator.free(json);
        try std.testing.expectError(error.InvalidOutputPath, parseRuleOutputJson(std.testing.allocator, json));
    }
    var ok = try parseRuleOutputJson(std.testing.allocator,
        \\{"actions":[{"argv":["a"],"input_depset":0,"outputs":["pkg/out.txt"]}]}
    );
    defer ok.deinit();
    try std.testing.expectEqualStrings("pkg/out.txt", ok.actions[0].outputs[0]);
}
