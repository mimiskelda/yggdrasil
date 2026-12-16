const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const depset_mod = @import("../depset/depset.zig");
const digest_mod = @import("../cas/digest.zig");
const exec_constraint = @import("../loader/exec_constraint.zig");
const path_mod = @import("../loader/path.zig");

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

pub const StoreRequest = struct {
    role: []const u8,
    label: []const u8,
};

pub const StoreDef = struct {
    plugin: []const u8,
    lockfiles: []const []const u8,
};

pub const Action = struct {
    argv: []const []const u8,
    env: []const EnvVar,
    input_depset: DepsetId,
    outputs: []const []const u8,
    platform_properties: []const Property,
    toolchains: []const []const u8 = &.{},
    stores: []const StoreRequest = &.{},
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
        try writeStores(jws, self.stores);
        try writeExec(jws, self.exec);
        try jws.endObject();
    }
};

pub const RunSpec = struct {
    entrypoint: []const []const u8,
    pass_through_env: []const []const u8,
    input_depset: DepsetId,
    toolchains: []const []const u8 = &.{},
    stores: []const StoreRequest = &.{},
    exec: Exec = .any,
    locks: []const []const u8 = &.{},
    stops_without_args: bool = false,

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
        try writeStores(jws, self.stores);
        try writeExec(jws, self.exec);
        if (self.locks.len > 0) {
            try jws.objectField("locks");
            try jws.write(self.locks);
        }
        if (self.stops_without_args) {
            try jws.objectField("stops_without_args");
            try jws.write(true);
        }
        try jws.endObject();
    }
};

fn writeStores(jws: anytype, stores: []const StoreRequest) !void {
    if (stores.len == 0) return;
    try jws.objectField("stores");
    try jws.write(stores);
}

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
    store: ?StoreDef = null,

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
        if (self.store) |st| {
            try jws.objectField("store");
            try jws.write(st);
        }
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

pub const ParseFailure = struct {
    path_buf: [256]u8 = undefined,
    path_len: usize = 0,
    problem: []const u8 = "is invalid",
    failed: bool = false,

    pub fn path(self: *const ParseFailure) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    fn field(self: *ParseFailure, key: []const u8) usize {
        const mark = self.path_len;
        const sep: []const u8 = if (mark == 0) "" else ".";
        const written = std.fmt.bufPrint(self.path_buf[mark..], "{s}{s}", .{ sep, key }) catch "";
        self.path_len += written.len;
        return mark;
    }

    fn index(self: *ParseFailure, i: usize) usize {
        const mark = self.path_len;
        const written = std.fmt.bufPrint(self.path_buf[mark..], "[{d}]", .{i}) catch "";
        self.path_len += written.len;
        return mark;
    }

    fn leave(self: *ParseFailure, mark: usize) void {
        if (!self.failed) self.path_len = mark;
    }

    fn note(self: *ParseFailure, problem: []const u8) void {
        self.failed = true;
        self.problem = problem;
    }

    fn fail(self: *ParseFailure, problem: []const u8) error{InvalidRuleOutput} {
        self.note(problem);
        return error.InvalidRuleOutput;
    }
};

pub fn parseRuleOutputJson(allocator: Allocator, json_bytes: []const u8) IrError!RuleOutput {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json_bytes, .{});
    defer parsed.deinit();
    var failure: ParseFailure = .{};
    return parseRuleOutputValue(allocator, parsed.value, &failure);
}

pub fn parseRuleOutputValue(allocator: Allocator, value: std.json.Value, f: *ParseFailure) IrError!RuleOutput {
    const root = switch (value) {
        .object => |o| o,
        else => return f.fail("must be an object"),
    };

    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    const actions: []Action = if (root.get("actions")) |actions_val| blk: {
        const m = f.field("actions");
        defer f.leave(m);
        const arr = switch (actions_val) {
            .array => |x| x.items,
            else => return f.fail("must be a list"),
        };
        const out = try a.alloc(Action, arr.len);
        for (arr, 0..) |act_val, i| {
            const mi = f.index(i);
            defer f.leave(mi);
            out[i] = try parseActionJson(a, act_val, f);
        }
        break :blk out;
    } else &.{};

    const run_spec: ?RunSpec = if (root.get("run_spec")) |rs_val| blk: {
        const m = f.field("run_spec");
        defer f.leave(m);
        break :blk switch (rs_val) {
            .null => null,
            .object => try parseRunSpecJson(a, rs_val, f),
            else => return f.fail("must be an object or null"),
        };
    } else null;

    const providers: []Provider = if (root.get("providers")) |p_val| blk: {
        const m = f.field("providers");
        defer f.leave(m);
        const arr = switch (p_val) {
            .array => |x| x.items,
            else => return f.fail("must be a list"),
        };
        const out = try a.alloc(Provider, arr.len);
        for (arr, 0..) |pv, i| {
            const mi = f.index(i);
            defer f.leave(mi);
            out[i] = try parseProviderJson(a, pv, f);
        }
        std.mem.sort(Provider, out, {}, Provider.lessThan);
        break :blk out;
    } else &.{};

    const externals: []const []const u8 = if (root.get("externals")) |e_val| switch (e_val) {
        .null => &.{},
        else => blk: {
            const m = f.field("externals");
            defer f.leave(m);
            break :blk try parseStringArray(a, e_val, f);
        },
    } else &.{};

    const store: ?StoreDef = if (root.get("store")) |s_val| switch (s_val) {
        .null => null,
        else => blk: {
            const m = f.field("store");
            defer f.leave(m);
            break :blk try parseStoreDef(a, s_val, f);
        },
    } else null;

    return .{
        .arena = arena,
        .actions = actions,
        .run_spec = run_spec,
        .providers = providers,
        .externals = externals,
        .store = store,
    };
}

fn parseStoreDef(a: Allocator, val: std.json.Value, f: *ParseFailure) IrError!StoreDef {
    const obj = switch (val) {
        .object => |o| o,
        else => return f.fail("must be an object or null"),
    };
    const plugin = try requiredString(a, obj, "plugin", f);
    const lockfiles = try requiredStrings(a, obj, "lockfiles", f);
    const m = f.field("lockfiles");
    defer f.leave(m);
    if (lockfiles.len == 0) return f.fail("must name at least one lock file");
    for (lockfiles, 0..) |path, i| {
        const mi = f.index(i);
        defer f.leave(mi);
        if (!path_mod.isCleanRelativePath(path)) return f.fail("is not a clean relative path");
        for (lockfiles[0..i]) |prev| if (std.mem.eql(u8, prev, path)) return f.fail("names a lock file twice");
    }
    return .{ .plugin = plugin, .lockfiles = lockfiles };
}

fn requiredString(a: Allocator, obj: std.json.ObjectMap, key: []const u8, f: *ParseFailure) IrError![]const u8 {
    const m = f.field(key);
    defer f.leave(m);
    return switch (obj.get(key) orelse return f.fail("is missing")) {
        .string => |s| if (s.len == 0) f.fail("must not be empty") else try a.dupe(u8, s),
        else => f.fail("must be a string"),
    };
}

fn parseStores(a: Allocator, obj: std.json.ObjectMap, f: *ParseFailure) IrError![]const StoreRequest {
    const v = obj.get("stores") orelse return &.{};
    const m = f.field("stores");
    defer f.leave(m);
    const arr = switch (v) {
        .array => |x| x.items,
        else => return f.fail("must be a list"),
    };
    const out = try a.alloc(StoreRequest, arr.len);
    for (arr, out, 0..) |item, *dst, i| {
        const mi = f.index(i);
        defer f.leave(mi);
        const o = switch (item) {
            .object => |x| x,
            else => return f.fail("must be an object"),
        };
        dst.* = .{ .role = try requiredString(a, o, "role", f), .label = try requiredString(a, o, "label", f) };
    }
    return out;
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

fn requiredStrings(a: Allocator, obj: std.json.ObjectMap, key: []const u8, f: *ParseFailure) IrError![]const []const u8 {
    const m = f.field(key);
    defer f.leave(m);
    return parseStringArray(a, obj.get(key) orelse return f.fail("is missing"), f);
}

fn optionalStrings(a: Allocator, obj: std.json.ObjectMap, key: []const u8, f: *ParseFailure) IrError![]const []const u8 {
    const v = obj.get(key) orelse return &.{};
    const m = f.field(key);
    defer f.leave(m);
    return parseStringArray(a, v, f);
}

fn optionalToolchains(a: Allocator, obj: std.json.ObjectMap, f: *ParseFailure) IrError![]const []const u8 {
    return dedupStrings(@constCast(try optionalStrings(a, obj, "toolchains", f)));
}

fn requiredU64(obj: std.json.ObjectMap, key: []const u8, f: *ParseFailure) IrError!u64 {
    const m = f.field(key);
    defer f.leave(m);
    return parseU64(obj.get(key) orelse return f.fail("is missing"), f);
}

fn optionalKeyValues(comptime T: type, a: Allocator, obj: std.json.ObjectMap, key: []const u8, f: *ParseFailure) IrError![]const T {
    const v = obj.get(key) orelse return &.{};
    const m = f.field(key);
    defer f.leave(m);
    return parseKeyValueArray(T, a, v, f);
}

fn parseActionJson(a: Allocator, val: std.json.Value, f: *ParseFailure) IrError!Action {
    const obj = switch (val) {
        .object => |o| o,
        else => return f.fail("must be an object"),
    };
    const argv = try requiredStrings(a, obj, "argv", f);
    const outputs = try requiredStrings(a, obj, "outputs", f);
    for (outputs, 0..) |out_path, i| {
        if (path_mod.isCleanRelativePath(out_path)) continue;
        _ = f.field("outputs");
        _ = f.index(i);
        f.note("is not a clean relative path");
        return error.InvalidOutputPath;
    }
    const input_depset = try requiredU64(obj, "input_depset", f);

    return .{
        .argv = argv,
        .env = try optionalKeyValues(EnvVar, a, obj, "env", f),
        .input_depset = input_depset,
        .outputs = outputs,
        .platform_properties = try optionalKeyValues(Property, a, obj, "platform_properties", f),
        .toolchains = try optionalToolchains(a, obj, f),
        .stores = try parseStores(a, obj, f),
        .exec = try parseExec(obj, f),
    };
}

fn parseRunSpecJson(a: Allocator, val: std.json.Value, f: *ParseFailure) IrError!RunSpec {
    const obj = switch (val) {
        .object => |o| o,
        else => return f.fail("must be an object"),
    };
    const entrypoint = try requiredStrings(a, obj, "entrypoint", f);
    const pass_through_env = try optionalStrings(a, obj, "pass_through_env", f);
    const input_depset = try requiredU64(obj, "input_depset", f);
    return .{
        .entrypoint = entrypoint,
        .pass_through_env = pass_through_env,
        .input_depset = input_depset,
        .toolchains = try optionalToolchains(a, obj, f),
        .stores = try parseStores(a, obj, f),
        .exec = try parseExec(obj, f),
        .locks = try parseLocks(a, obj, f),
        .stops_without_args = try optionalBool(obj, "stops_without_args", f),
    };
}

fn optionalBool(obj: std.json.ObjectMap, key: []const u8, f: *ParseFailure) IrError!bool {
    const v = obj.get(key) orelse return false;
    return switch (v) {
        .bool => |b| b,
        else => {
            _ = f.field(key);
            return f.fail("must be a boolean");
        },
    };
}

fn parseLocks(a: Allocator, obj: std.json.ObjectMap, f: *ParseFailure) IrError![]const []const u8 {
    const names = @constCast(try optionalStrings(a, obj, "locks", f));
    for (names, 0..) |name, i| {
        if (name.len > 0) continue;
        _ = f.field("locks");
        _ = f.index(i);
        return f.fail("is an empty lock name");
    }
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

fn parseExec(obj: std.json.ObjectMap, f: *ParseFailure) IrError!Exec {
    const v = obj.get("exec") orelse return .any;
    const parsed: ?Exec = switch (v) {
        .string => |s| Exec.parse(s),
        else => null,
    };
    return parsed orelse {
        _ = f.field("exec");
        f.note("must be \"any\" or \"target\"");
        return error.InvalidExecConstraint;
    };
}

fn parseProviderJson(a: Allocator, val: std.json.Value, f: *ParseFailure) IrError!Provider {
    const obj = switch (val) {
        .object => |o| o,
        else => return f.fail("must be an object"),
    };
    const name = blk: {
        const m = f.field("name");
        defer f.leave(m);
        break :blk switch (obj.get("name") orelse return f.fail("is missing")) {
            .string => |s| try a.dupe(u8, s),
            else => return f.fail("must be a string"),
        };
    };
    const mf = f.field("fields");
    const fields_arr = switch (obj.get("fields") orelse return f.fail("is missing")) {
        .array => |arr| arr.items,
        else => return f.fail("must be a list"),
    };
    const fields = try a.alloc(ProviderField, fields_arr.len);
    for (fields_arr, 0..) |fv, i| {
        const mi = f.index(i);
        defer f.leave(mi);
        fields[i] = try parseProviderFieldJson(a, fv, f);
    }
    f.leave(mf);
    std.mem.sort(ProviderField, fields, {}, ProviderField.lessThan);
    return .{
        .name = name,
        .fields = fields,
    };
}

fn parseProviderFieldJson(a: Allocator, val: std.json.Value, f: *ParseFailure) IrError!ProviderField {
    const obj = switch (val) {
        .object => |o| o,
        else => return f.fail("must be an object"),
    };
    const key = blk: {
        const m = f.field("key");
        defer f.leave(m);
        break :blk switch (obj.get("key") orelse return f.fail("is missing")) {
            .string => |s| try a.dupe(u8, s),
            else => return f.fail("must be a string"),
        };
    };
    const m = f.field("value");
    defer f.leave(m);
    return .{
        .key = key,
        .value = try parseProviderValueJson(a, obj.get("value") orelse return f.fail("is missing"), f),
    };
}

fn invalidValue(f: *ParseFailure, problem: []const u8) IrError {
    f.note(problem);
    return error.InvalidProviderValue;
}

fn parseProviderValueJson(a: Allocator, val: std.json.Value, f: *ParseFailure) IrError!ProviderValue {
    const obj = switch (val) {
        .object => |o| o,
        else => return invalidValue(f, "must be an object with a type and a value"),
    };
    const type_str = switch (obj.get("type") orelse return invalidValue(f, "has no type")) {
        .string => |s| s,
        else => return invalidValue(f, "has a type that is not a string"),
    };
    const inner = obj.get("value") orelse return invalidValue(f, "has no value");

    if (std.mem.eql(u8, type_str, "string")) {
        return switch (inner) {
            .string => |s| .{ .string = try a.dupe(u8, s) },
            else => invalidValue(f, "must hold a string"),
        };
    } else if (std.mem.eql(u8, type_str, "integer")) {
        return switch (inner) {
            .integer => |n| .{ .integer = n },
            else => invalidValue(f, "must hold an integer"),
        };
    } else if (std.mem.eql(u8, type_str, "boolean")) {
        return switch (inner) {
            .bool => |b| .{ .boolean = b },
            else => invalidValue(f, "must hold a boolean"),
        };
    } else if (std.mem.eql(u8, type_str, "depset")) {
        return .{ .depset = parseU64(inner, f) catch return invalidValue(f, "must hold a depset index") };
    } else if (std.mem.eql(u8, type_str, "string_list")) {
        return .{ .string_list = parseStringArray(a, inner, f) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return invalidValue(f, "must hold a list of strings"),
        } };
    } else {
        return invalidValue(f, "has an unknown type");
    }
}

fn parseStringArray(a: Allocator, val: std.json.Value, f: *ParseFailure) IrError![]const []const u8 {
    const arr = switch (val) {
        .array => |x| x.items,
        else => return f.fail("must be a list of strings"),
    };
    const out = try a.alloc([]const u8, arr.len);
    for (arr, 0..) |item, i| {
        out[i] = switch (item) {
            .string => |s| try a.dupe(u8, s),
            else => return f.fail("must be a list of strings"),
        };
    }
    return out;
}

fn parseKeyValueArray(comptime T: type, a: Allocator, val: std.json.Value, f: *ParseFailure) IrError![]const T {
    const problem = "must be a {\"key\", \"value\"} pair of strings";
    const arr = switch (val) {
        .array => |x| x.items,
        else => return f.fail("must be a list of {\"key\", \"value\"} pairs of strings"),
    };
    const out = try a.alloc(T, arr.len);
    for (arr, 0..) |item, i| {
        const mi = f.index(i);
        defer f.leave(mi);
        const obj = switch (item) {
            .object => |o| o,
            else => return f.fail(problem),
        };
        const k = obj.get("key") orelse return f.fail(problem);
        const v = obj.get("value") orelse return f.fail(problem);
        out[i] = .{
            .key = switch (k) {
                .string => |s| try a.dupe(u8, s),
                else => return f.fail(problem),
            },
            .value = switch (v) {
                .string => |s| try a.dupe(u8, s),
                else => return f.fail(problem),
            },
        };
    }
    std.mem.sort(T, out, {}, T.lessThan);
    return out;
}

fn parseU64(val: std.json.Value, f: *ParseFailure) IrError!u64 {
    return switch (val) {
        .integer => |n| if (n < 0) f.fail("must be a non-negative integer") else @intCast(n),
        else => f.fail("must be a non-negative integer"),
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

test "a run spec stops without arguments only when it says so, as a boolean" {
    const gpa = std.testing.allocator;
    var bare = try parseRuleOutputJson(gpa,
        \\{"run_spec":{"entrypoint":["sh"],"input_depset":0}}
    );
    defer bare.deinit();
    try std.testing.expect(!bare.run_spec.?.stops_without_args);
    var stops = try parseRuleOutputJson(gpa,
        \\{"run_spec":{"entrypoint":["sh"],"input_depset":0,"stops_without_args":true}}
    );
    defer stops.deinit();
    try std.testing.expect(stops.run_spec.?.stops_without_args);
    try std.testing.expectError(error.InvalidRuleOutput, parseRuleOutputJson(gpa,
        \\{"run_spec":{"entrypoint":["sh"],"input_depset":0,"stops_without_args":"yes"}}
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

test "a store definition and store requests are read, survive a JSON round trip, and are left out when absent" {
    const gpa = std.testing.allocator;
    var out = try parseRuleOutputJson(gpa,
        \\{"actions":[{"argv":["go"],"input_depset":0,"outputs":[],"stores":[{"role":"go_modules","label":"//:go-workspace"}]}],
        \\ "run_spec":{"entrypoint":["sh"],"input_depset":0,"stores":[{"role":"mods","label":"//a:b"}]},
        \\ "store":{"plugin":"go","lockfiles":["go.work.sum","app/go.sum"]}}
    );
    defer out.deinit();
    try std.testing.expectEqualStrings("go_modules", out.actions[0].stores[0].role);
    try std.testing.expectEqualStrings("//:go-workspace", out.actions[0].stores[0].label);
    try std.testing.expectEqualStrings("//a:b", out.run_spec.?.stores[0].label);
    try std.testing.expectEqualStrings("go", out.store.?.plugin);
    try std.testing.expectEqualStrings("app/go.sum", out.store.?.lockfiles[1]);
    const json = try out.toJsonAlloc(gpa);
    defer gpa.free(json);
    var again = try parseRuleOutputJson(gpa, json);
    defer again.deinit();
    try std.testing.expectEqualDeep(out.store, again.store);
    try std.testing.expectEqualDeep(out.actions[0].stores, again.actions[0].stores);

    var bare = try parseRuleOutputJson(gpa,
        \\{"actions":[{"argv":["a"],"input_depset":0,"outputs":[]}],"store":null}
    );
    defer bare.deinit();
    try std.testing.expect(bare.store == null);
    const bare_json = try bare.toJsonAlloc(gpa);
    defer gpa.free(bare_json);
    try std.testing.expect(std.mem.find(u8, bare_json, "store") == null);
}

test "a malformed store definition or store request fails the parse, naming the field" {
    const gpa = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "{\"store\":{\"plugin\":\"go\",\"lockfiles\":[]}}", "store.lockfiles: must name at least one lock file" },
        .{ "{\"store\":{\"plugin\":\"\",\"lockfiles\":[\"a\"]}}", "store.plugin: must not be empty" },
        .{ "{\"store\":{\"lockfiles\":[\"a\"]}}", "store.plugin: is missing" },
        .{ "{\"store\":{\"plugin\":\"go\",\"lockfiles\":[\"a\",\"../b\"]}}", "store.lockfiles[1]: is not a clean relative path" },
        .{ "{\"store\":{\"plugin\":\"go\",\"lockfiles\":[\"a\",\"a\"]}}", "store.lockfiles[1]: names a lock file twice" },
        .{ "{\"store\":\"go\"}", "store: must be an object or null" },
        .{ "{\"actions\":[{\"argv\":[\"a\"],\"input_depset\":0,\"outputs\":[],\"stores\":[{\"role\":\"r\"}]}]}", "actions[0].stores[0].label: is missing" },
        .{ "{\"actions\":[{\"argv\":[\"a\"],\"input_depset\":0,\"outputs\":[],\"stores\":{}}]}", "actions[0].stores: must be a list" },
        .{ "{\"run_spec\":{\"entrypoint\":[\"a\"],\"input_depset\":0,\"stores\":[\"r\"]}}", "run_spec.stores[0]: must be an object" },
    };
    for (cases) |c| {
        var parsed = try std.json.parseFromSlice(std.json.Value, gpa, c[0], .{});
        defer parsed.deinit();
        var f: ParseFailure = .{};
        try std.testing.expectError(error.InvalidRuleOutput, parseRuleOutputValue(gpa, parsed.value, &f));
        const shown = try std.fmt.allocPrint(gpa, "{s}: {s}", .{ f.path(), f.problem });
        defer gpa.free(shown);
        try std.testing.expectEqualStrings(c[1], shown);
    }
}
