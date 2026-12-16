const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const protocol = @import("protocol.zig");

pub const DecodeError = error{ InvalidInput, OutOfMemory };

pub const Decoder = struct {
    arena: Allocator,
    message: []const u8 = "",

    fn fail(self: *Decoder, comptime fmt: []const u8, args: anytype) DecodeError {
        self.message = try std.fmt.allocPrint(self.arena, fmt, args);
        return error.InvalidInput;
    }

    pub fn input(self: *Decoder, bytes: []const u8) DecodeError!protocol.Input {
        const doc = std.json.parseFromSliceLeaky(Value, self.arena, bytes, .{
            .parse_numbers = false,
            .duplicate_field_behavior = .use_first,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return self.fail("{s}", .{@errorName(err)}),
        };
        var result: protocol.Input = .{};
        result.label = try self.reqStr(doc, "label");
        result.pkg = try self.reqStr(doc, "package");
        result.name = try self.reqStr(doc, "name");
        result.rule = try self.reqStr(doc, "rule");
        result.srcs = try self.list([]const u8, field(doc, "srcs"), "srcs", asStr);
        result.src_artifact_ids = try self.list(u64, field(doc, "src_artifact_ids"), "src_artifact_ids", asU64);
        result.deps = try self.deps(field(doc, "deps"));
        result.attrs = try self.attrs(field(doc, "attrs"));
        result.externals = try self.externals(field(doc, "externals"));
        result.depset_files = try self.depsetFiles(field(doc, "depset_files"));
        if (result.srcs.len != result.src_artifact_ids.len) return self.fail("srcs and src_artifact_ids differ in length", .{});
        return result;
    }

    fn reqStr(self: *Decoder, doc: Value, key: []const u8) DecodeError![]const u8 {
        return switch (field(doc, key)) {
            .string => |s| s,
            else => self.fail("missing or non-string field '{s}'", .{key}),
        };
    }

    fn list(
        self: *Decoder,
        comptime T: type,
        v: Value,
        what: []const u8,
        comptime decode: fn (Value) ?T,
    ) DecodeError![]const T {
        const items = switch (v) {
            .null => return &.{},
            .array => |a| a.items,
            else => return self.fail("{s}: expected an array", .{what}),
        };
        const out = try self.arena.alloc(T, items.len);
        for (items, out) |item, *o| o.* = decode(item) orelse return self.fail("{s}: expected {s}", .{ what, expected(T) });
        return out;
    }

    fn members(self: *Decoder, v: Value, what: []const u8) DecodeError!?std.json.ObjectMap {
        return switch (v) {
            .null => null,
            .object => |o| o,
            else => self.fail("{s}: expected an object", .{what}),
        };
    }

    fn attrs(self: *Decoder, v: Value) DecodeError![]const protocol.AttrEntry {
        const obj = try self.members(v, "attrs") orelse return &.{};
        const out = try self.arena.alloc(protocol.AttrEntry, obj.count());
        for (obj.keys(), obj.values(), out) |k, val, *o| o.* = .{ .key = k, .value = val };
        return out;
    }

    fn externals(self: *Decoder, v: Value) DecodeError![]const protocol.KeyValue {
        const obj = try self.members(v, "externals") orelse return &.{};
        const out = try self.arena.alloc(protocol.KeyValue, obj.count());
        for (obj.keys(), obj.values(), out) |k, val, *o| {
            o.* = .{ .key = k, .value = asStr(val) orelse return self.fail("externals: expected a string", .{}) };
        }
        return out;
    }

    fn depsetFiles(self: *Decoder, v: Value) DecodeError![]const protocol.DepsetFiles {
        const obj = try self.members(v, "depset_files") orelse return &.{};
        const out = try self.arena.alloc(protocol.DepsetFiles, obj.count());
        for (obj.keys(), obj.values(), out) |k, val, *o| {
            const id = std.fmt.parseInt(u64, k, 10) catch return self.fail("depset_files: invalid depset id '{s}'", .{k});
            const what = try std.fmt.allocPrint(self.arena, "depset_files.{s}", .{k});
            o.* = .{ .key = id, .value = try self.list([]const u8, val, what, asStr) };
        }
        return out;
    }

    fn deps(self: *Decoder, v: Value) DecodeError![]const protocol.Dep {
        const items = switch (v) {
            .null => return &.{},
            .array => |a| a.items,
            else => return self.fail("deps: expected an array", .{}),
        };
        const out = try self.arena.alloc(protocol.Dep, items.len);
        for (items, out) |item, *o| {
            const label = try self.reqStr(item, "label");
            o.* = .{ .label = label, .providers = try self.providers(field(item, "providers"), label) };
        }
        return out;
    }

    fn providers(self: *Decoder, v: Value, label: []const u8) DecodeError![]const protocol.Provider {
        const items = switch (v) {
            .null => return &.{},
            .array => |a| a.items,
            else => return self.fail("providers of {s}: expected an array", .{label}),
        };
        const out = try self.arena.alloc(protocol.Provider, items.len);
        for (items, out) |item, *o| {
            const name = try self.reqStr(item, "name");
            const fields_doc = switch (field(item, "fields")) {
                .null => &[_]Value{},
                .array => |a| a.items,
                else => return self.fail("fields of {s}: expected an array", .{name}),
            };
            const fields = try self.arena.alloc(protocol.ProviderField, fields_doc.len);
            for (fields_doc, fields) |f, *pf| pf.* = try self.providerField(f);
            o.* = .{ .name = name, .fields = fields };
        }
        return out;
    }

    fn providerField(self: *Decoder, v: Value) DecodeError!protocol.ProviderField {
        const key = try self.reqStr(v, "key");
        const value_doc = field(v, "value");
        const kind = try self.reqStr(value_doc, "type");
        const raw = field(value_doc, "value");
        const value: protocol.ProviderValue = if (std.mem.eql(u8, kind, "string"))
            .{ .string = asStr(raw) orelse return self.fail("provider field '{s}': expected a string", .{key}) }
        else if (std.mem.eql(u8, kind, "integer"))
            .{ .integer = asI64(raw) orelse return self.fail("provider field '{s}': expected an integer", .{key}) }
        else if (std.mem.eql(u8, kind, "boolean"))
            .{ .boolean = switch (raw) {
                .bool => |b| b,
                else => return self.fail("provider field '{s}': expected a boolean", .{key}),
            } }
        else if (std.mem.eql(u8, kind, "depset"))
            .{ .depset = asU64(raw) orelse return self.fail("provider field '{s}': expected an unsigned integer", .{key}) }
        else if (std.mem.eql(u8, kind, "string_list"))
            .{ .string_list = try self.list([]const u8, raw, "string_list", asStr) }
        else
            return self.fail("provider field '{s}': unknown provider value type '{s}'", .{ key, kind });
        return .{ .key = key, .value = value };
    }
};

fn expected(comptime T: type) []const u8 {
    return if (T == u64) "an unsigned integer" else "a string";
}

pub fn field(doc: Value, key: []const u8) Value {
    return switch (doc) {
        .object => |o| o.get(key) orelse .null,
        else => .null,
    };
}

fn asStr(v: Value) ?[]const u8 {
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn numberText(v: Value) ?[]const u8 {
    return switch (v) {
        .number_string => |s| s,
        else => null,
    };
}

fn asU64(v: Value) ?u64 {
    return std.fmt.parseInt(u64, numberText(v) orelse return null, 10) catch null;
}

fn asI64(v: Value) ?i64 {
    return std.fmt.parseInt(i64, numberText(v) orelse return null, 10) catch null;
}

const Stringify = std.json.Stringify;

pub fn encodeOutput(gpa: Allocator, out: protocol.Output) Allocator.Error![]u8 {
    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    var jw: Stringify = .{ .writer = &buf.writer };
    writeOutput(&jw, out) catch return error.OutOfMemory;
    return buf.toOwnedSlice();
}

pub fn encodeError(gpa: Allocator, message: []const u8) Allocator.Error![]u8 {
    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    var jw: Stringify = .{ .writer = &buf.writer };
    (struct {
        fn f(w: *Stringify, msg: []const u8) Stringify.Error!void {
            try w.beginObject();
            try w.objectField("error");
            try w.write(msg);
            try w.endObject();
        }
    }).f(&jw, message) catch return error.OutOfMemory;
    return buf.toOwnedSlice();
}

fn writeOutput(w: *Stringify, out: protocol.Output) Stringify.Error!void {
    try w.beginObject();
    try w.objectField("depsets");
    try w.beginArray();
    for (out.depsets) |d| {
        try w.beginObject();
        try w.objectField("direct");
        try w.write(d.direct);
        try w.objectField("generated");
        try w.write(d.generated);
        try w.objectField("transitive");
        try w.write(d.transitive);
        try w.endObject();
    }
    try w.endArray();
    try w.objectField("actions");
    try w.beginArray();
    for (out.actions) |a| {
        try w.beginObject();
        try w.objectField("argv");
        try w.write(a.argv);
        try w.objectField("env");
        try writeKeyValues(w, a.env);
        try w.objectField("input_depset");
        try w.write(a.input_depset);
        try w.objectField("outputs");
        try w.write(a.outputs);
        try w.objectField("platform_properties");
        try writeKeyValues(w, a.platform_properties);
        try w.objectField("toolchains");
        try w.write(a.toolchains);
        try writeStores(w, a.stores);
        try writeExec(w, a.exec);
        try w.endObject();
    }
    try w.endArray();
    try w.objectField("run_spec");
    if (out.run_spec) |r| {
        try w.beginObject();
        try w.objectField("entrypoint");
        try w.write(r.entrypoint);
        try w.objectField("pass_through_env");
        try w.write(r.pass_through_env);
        try w.objectField("input_depset");
        try w.write(r.input_depset);
        try w.objectField("toolchains");
        try w.write(r.toolchains);
        try writeStores(w, r.stores);
        try writeExec(w, r.exec);
        if (r.locks.len > 0) {
            try w.objectField("locks");
            try w.write(r.locks);
        }
        if (r.stops_without_args) {
            try w.objectField("stops_without_args");
            try w.write(true);
        }
        try w.endObject();
    } else try w.write(null);
    try w.objectField("providers");
    try w.beginArray();
    for (out.providers) |p| {
        try w.beginObject();
        try w.objectField("name");
        try w.write(p.name);
        try w.objectField("fields");
        try w.beginArray();
        for (p.fields) |f| {
            try w.beginObject();
            try w.objectField("key");
            try w.write(f.key);
            try w.objectField("value");
            try w.beginObject();
            try w.objectField("type");
            try w.write(@tagName(f.value));
            try w.objectField("value");
            switch (f.value) {
                inline else => |v| try w.write(v),
            }
            try w.endObject();
            try w.endObject();
        }
        try w.endArray();
        try w.endObject();
    }
    try w.endArray();
    try w.objectField("externals");
    try w.write(out.externals);
    if (out.store) |s| {
        try w.objectField("store");
        try w.beginObject();
        try w.objectField("plugin");
        try w.write(s.plugin);
        try w.objectField("lockfiles");
        try w.write(s.lockfiles);
        try w.endObject();
    }
    try w.endObject();
}

fn writeStores(w: *Stringify, stores: []const protocol.StoreRequest) Stringify.Error!void {
    if (stores.len == 0) return;
    try w.objectField("stores");
    try w.beginArray();
    for (stores) |s| {
        try w.beginObject();
        try w.objectField("role");
        try w.write(s.role);
        try w.objectField("label");
        try w.write(s.label);
        try w.endObject();
    }
    try w.endArray();
}

fn writeKeyValues(w: *Stringify, items: []const protocol.KeyValue) Stringify.Error!void {
    try w.beginArray();
    for (items) |kv| {
        try w.beginObject();
        try w.objectField("key");
        try w.write(kv.key);
        try w.objectField("value");
        try w.write(kv.value);
        try w.endObject();
    }
    try w.endArray();
}

fn writeExec(w: *Stringify, exec: protocol.Exec) Stringify.Error!void {
    switch (exec) {
        .any => {},
        .target => {
            try w.objectField("exec");
            try w.write("target");
        },
    }
}

const example_input =
    \\{
    \\  "label": "//apps/regent:native",
    \\  "package": "apps/regent",
    \\  "name": "native",
    \\  "rule": "bun_compile",
    \\  "srcs": ["native/cli.ts"],
    \\  "src_artifact_ids": [12],
    \\  "deps": [
    \\    {"label": "//apps/regent:regent",
    \\     "providers": [{"name": "DefaultInfo",
    \\                    "fields": [{"key": "files", "value": {"type": "depset", "value": 3}},
    \\                               {"key": "n", "value": {"type": "integer", "value": -4}},
    \\                               {"key": "ok", "value": {"type": "boolean", "value": true}},
    \\                               {"key": "out", "value": {"type": "string", "value": "x"}},
    \\                               {"key": "outs", "value": {"type": "string_list", "value": ["a", "b"]}}]}]}
    \\  ],
    \\  "attrs": {"entry_point": "native/cli.ts", "paths": ["a", "b"], "n": 3, "flag": true, "x": null, "entry_point": "dup"},
    \\  "externals": {"tool_macos_arm64": ".sindri/tools/tool_macos_arm64-afd61f2d3be7"},
    \\  "depset_files": {"3": ["libs/ts/result/package.json", "libs/ts/result/index.ts"]}
    \\}
;

test "the decoder reads every input field, keeps attribute order and the first of a repeated key" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var d: Decoder = .{ .arena = arena.allocator() };
    const in = try d.input(example_input);
    try std.testing.expectEqualStrings("//apps/regent:native", in.label);
    try std.testing.expectEqualStrings("apps/regent", in.pkg);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"native/cli.ts"}), in.srcs);
    try std.testing.expectEqualDeep(@as([]const u64, &.{12}), in.src_artifact_ids);
    const want_fields = [_]protocol.ProviderField{
        .{ .key = "files", .value = .{ .depset = 3 } },
        .{ .key = "n", .value = .{ .integer = -4 } },
        .{ .key = "ok", .value = .{ .boolean = true } },
        .{ .key = "out", .value = .{ .string = "x" } },
        .{ .key = "outs", .value = .{ .string_list = &.{ "a", "b" } } },
    };
    try std.testing.expectEqualDeep(@as([]const protocol.Dep, &.{.{ .label = "//apps/regent:regent", .providers = &.{.{ .name = "DefaultInfo", .fields = &want_fields }} }}), in.deps);
    var keys: [5][]const u8 = undefined;
    for (in.attrs, &keys) |a, *k| k.* = a.key;
    try std.testing.expectEqualDeep([_][]const u8{ "entry_point", "paths", "n", "flag", "x" }, keys);
    try std.testing.expectEqualStrings("native/cli.ts", in.attrs[0].value.string);
    try std.testing.expectEqualStrings("3", in.attrs[2].value.number_string);
    try std.testing.expectEqualDeep(@as([]const protocol.KeyValue, &.{.{ .key = "tool_macos_arm64", .value = ".sindri/tools/tool_macos_arm64-afd61f2d3be7" }}), in.externals);
    try std.testing.expectEqualDeep(@as([]const protocol.DepsetFiles, &.{.{ .key = 3, .value = &.{ "libs/ts/result/package.json", "libs/ts/result/index.ts" } }}), in.depset_files);
}

test "the decoder treats absent and null lists as empty and rejects inconsistent input" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var d: Decoder = .{ .arena = arena.allocator() };
    const in = try d.input("{\"label\":\"//:a\",\"package\":\"\",\"name\":\"a\",\"rule\":\"genrule\",\"deps\":null}");
    try std.testing.expect(in.srcs.len == 0 and in.deps.len == 0 and in.attrs.len == 0);
    try std.testing.expectError(error.InvalidInput, d.input("{\"label\":\"//:a\",\"package\":\"\",\"name\":\"a\",\"rule\":\"x\",\"srcs\":[\"a\"],\"src_artifact_ids\":[]}"));
    try std.testing.expectEqualStrings("srcs and src_artifact_ids differ in length", d.message);
    try std.testing.expectError(error.InvalidInput, d.input("{\"package\":\"\"}"));
    try std.testing.expectEqualStrings("missing or non-string field 'label'", d.message);
    try std.testing.expectError(error.InvalidInput, d.input("{not json"));
}

test "the encoder writes the protocol's field order, omits exec for any and escapes like the host" {
    const gpa = std.testing.allocator;
    const out: protocol.Output = .{
        .depsets = &.{.{ .direct = &.{12}, .generated = &.{"out/x.txt"}, .transitive = &.{3} }},
        .actions = &.{
            .{ .argv = &.{ "/bin/sh", "-c", "echo \"hi\"\t\x01" }, .env = &.{.{ .key = "PATH", .value = "/usr/bin:/bin" }}, .outputs = &.{"pkg/out.txt"}, .toolchains = &.{ "bun", "zig" } },
            .{ .argv = &.{"zig"}, .exec = .target },
        },
        .run_spec = .{ .entrypoint = &.{ "bun", "test" }, .pass_through_env = &.{"HOME"}, .toolchains = &.{"bun"}, .exec = .target },
        .providers = &.{.{ .name = "DefaultInfo", .fields = &.{
            .{ .key = "files", .value = .{ .depset = 0 } },
            .{ .key = "outputs", .value = .{ .string_list = &.{"pkg/out.txt"} } },
            .{ .key = "n", .value = .{ .integer = -4 } },
            .{ .key = "ok", .value = .{ .boolean = false } },
            .{ .key = "s", .value = .{ .string = "é/" } },
        } }},
    };
    const json = try encodeOutput(gpa, out);
    defer gpa.free(json);
    try std.testing.expectEqualStrings(
        "{\"depsets\":[{\"direct\":[12],\"generated\":[\"out/x.txt\"],\"transitive\":[3]}]," ++
            "\"actions\":[{\"argv\":[\"/bin/sh\",\"-c\",\"echo \\\"hi\\\"\\t\\u0001\"],\"env\":[{\"key\":\"PATH\",\"value\":\"/usr/bin:/bin\"}],\"input_depset\":0,\"outputs\":[\"pkg/out.txt\"],\"platform_properties\":[],\"toolchains\":[\"bun\",\"zig\"]}," ++
            "{\"argv\":[\"zig\"],\"env\":[],\"input_depset\":0,\"outputs\":[],\"platform_properties\":[],\"toolchains\":[],\"exec\":\"target\"}]," ++
            "\"run_spec\":{\"entrypoint\":[\"bun\",\"test\"],\"pass_through_env\":[\"HOME\"],\"input_depset\":0,\"toolchains\":[\"bun\"],\"exec\":\"target\"}," ++
            "\"providers\":[{\"name\":\"DefaultInfo\",\"fields\":[{\"key\":\"files\",\"value\":{\"type\":\"depset\",\"value\":0}},{\"key\":\"outputs\",\"value\":{\"type\":\"string_list\",\"value\":[\"pkg/out.txt\"]}},{\"key\":\"n\",\"value\":{\"type\":\"integer\",\"value\":-4}},{\"key\":\"ok\",\"value\":{\"type\":\"boolean\",\"value\":false}},{\"key\":\"s\",\"value\":{\"type\":\"string\",\"value\":\"é/\"}}]}]," ++
            "\"externals\":[]}",
        json,
    );
    const locked = try encodeOutput(gpa, .{ .run_spec = .{ .entrypoint = &.{"sh"}, .locks = &.{ "bun-install", "workspace" } } });
    defer gpa.free(locked);
    try std.testing.expectEqualStrings(
        "{\"depsets\":[],\"actions\":[],\"run_spec\":{\"entrypoint\":[\"sh\"],\"pass_through_env\":[],\"input_depset\":0,\"toolchains\":[],\"locks\":[\"bun-install\",\"workspace\"]},\"providers\":[],\"externals\":[]}",
        locked,
    );
    const stops = try encodeOutput(gpa, .{ .run_spec = .{ .entrypoint = &.{"sh"}, .stops_without_args = true } });
    defer gpa.free(stops);
    try std.testing.expectEqualStrings(
        "{\"depsets\":[],\"actions\":[],\"run_spec\":{\"entrypoint\":[\"sh\"],\"pass_through_env\":[],\"input_depset\":0,\"toolchains\":[],\"stops_without_args\":true},\"providers\":[],\"externals\":[]}",
        stops,
    );
    const empty = try encodeOutput(gpa, .{});
    defer gpa.free(empty);
    try std.testing.expectEqualStrings("{\"depsets\":[],\"actions\":[],\"run_spec\":null,\"providers\":[],\"externals\":[]}", empty);
    const err = try encodeError(gpa, "bad \"x\"\n");
    defer gpa.free(err);
    try std.testing.expectEqualStrings("{\"error\":\"bad \\\"x\\\"\\n\"}", err);
}

test "the encoder writes store requests and a store definition only when there are some" {
    const gpa = std.testing.allocator;
    const stores: []const protocol.StoreRequest = &.{ .{ .role = "go_modules", .label = "//libs/go:store" }, .{ .role = "b", .label = "//:b" } };
    const json = try encodeOutput(gpa, .{
        .actions = &.{.{ .argv = &.{"go"}, .toolchains = &.{"go"}, .stores = stores, .exec = .target }},
        .run_spec = .{ .entrypoint = &.{"go"}, .stores = stores[1..], .locks = &.{"w"} },
        .store = .{ .plugin = "go", .lockfiles = &.{ "libs/go/go.mod", "libs/go/go.sum" } },
    });
    defer gpa.free(json);
    try std.testing.expectEqualStrings(
        "{\"depsets\":[]," ++
            "\"actions\":[{\"argv\":[\"go\"],\"env\":[],\"input_depset\":0,\"outputs\":[],\"platform_properties\":[],\"toolchains\":[\"go\"],\"stores\":[{\"role\":\"go_modules\",\"label\":\"//libs/go:store\"},{\"role\":\"b\",\"label\":\"//:b\"}],\"exec\":\"target\"}]," ++
            "\"run_spec\":{\"entrypoint\":[\"go\"],\"pass_through_env\":[],\"input_depset\":0,\"toolchains\":[],\"stores\":[{\"role\":\"b\",\"label\":\"//:b\"}],\"locks\":[\"w\"]}," ++
            "\"providers\":[],\"externals\":[]," ++
            "\"store\":{\"plugin\":\"go\",\"lockfiles\":[\"libs/go/go.mod\",\"libs/go/go.sum\"]}}",
        json,
    );
}
