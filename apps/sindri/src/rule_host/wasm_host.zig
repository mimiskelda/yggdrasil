const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const depset_mod = @import("../depset/depset.zig");
const ir = @import("../ir/ir.zig");
const artifact_registry = @import("../ir/artifact_registry.zig");
const diagnostic = @import("../diagnostic/diagnostic.zig");
const build_file = @import("../loader/build_file.zig");

pub const c = @import("wasmtime_c");

pub const DepsetId = depset_mod.DepsetId;
pub const ArtifactId = depset_mod.ArtifactId;
pub const DepsetStore = depset_mod.DepsetStore;
pub const ArtifactRegistry = artifact_registry.ArtifactRegistry;
pub const Diagnostic = diagnostic.Diagnostic;

pub const WasmHostError = error{
    WasmEngineInitFailed,
    WasmStoreInitFailed,
    WasmLinkerInitFailed,
    WasmCompileFailed,
    WasmLinkFailed,
    WasmInstantiateFailed,
    WasmMissingExport,
    WasmMissingEntry,
    WasmCallFailed,
    WasmTrap,
    WasmMemoryOutOfBounds,
    WasmInvalidResult,
    WasmInputTooLarge,
};

pub const DepProviders = struct {
    label: []const u8,
    providers: []const ir.Provider,

    pub fn jsonStringify(self: DepProviders, jws: anytype) !void {
        try jws.beginObject();
        try jws.objectField("label");
        try jws.write(self.label);
        try jws.objectField("providers");
        try jws.write(self.providers);
        try jws.endObject();
    }
};

pub const ExternalDir = struct {
    name: []const u8,
    dir: []const u8,
};

pub const DepsetFiles = struct {
    id: DepsetId,
    paths: []const []const u8,
};

pub const RuleInput = struct {
    label: []const u8,
    package: []const u8,
    name: []const u8,
    rule: []const u8,
    srcs: []const []const u8,
    src_artifact_ids: []const ArtifactId,
    deps: []const DepProviders,
    attrs: []const build_file.AttrEntry,
    externals: []const ExternalDir = &.{},
    depset_files: []const DepsetFiles = &.{},

    pub fn jsonStringify(self: RuleInput, jws: anytype) !void {
        try jws.beginObject();
        try jws.objectField("label");
        try jws.write(self.label);
        try jws.objectField("package");
        try jws.write(self.package);
        try jws.objectField("name");
        try jws.write(self.name);
        try jws.objectField("rule");
        try jws.write(self.rule);
        try jws.objectField("srcs");
        try jws.write(self.srcs);
        try jws.objectField("src_artifact_ids");
        try jws.write(self.src_artifact_ids);
        try jws.objectField("deps");
        try jws.write(self.deps);
        try jws.objectField("attrs");
        try jws.beginObject();
        for (self.attrs) |attr| {
            try jws.objectField(attr.key);
            try jws.write(attr.value);
        }
        try jws.endObject();
        try jws.objectField("externals");
        try jws.beginObject();
        for (self.externals) |ext| {
            try jws.objectField(ext.name);
            try jws.write(ext.dir);
        }
        try jws.endObject();
        try jws.objectField("depset_files");
        try jws.beginObject();
        for (self.depset_files) |df| {
            var key_buf: [20]u8 = undefined;
            const key = std.fmt.bufPrint(&key_buf, "{d}", .{df.id}) catch unreachable;
            try jws.objectField(key);
            try jws.write(df.paths);
        }
        try jws.endObject();
        try jws.endObject();
    }

    pub fn toJsonAlloc(self: RuleInput, allocator: Allocator) ![]u8 {
        var out: Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        try std.json.Stringify.value(self, .{}, &out.writer);
        return out.toOwnedSlice();
    }
};

pub const GuestIds = struct {
    artifacts: []const ArtifactId,
    depsets: []const DepsetId,
};

pub const CanonicalInput = struct {
    input: RuleInput,
    ids: GuestIds,
};

pub fn canonicalizeInput(arena: Allocator, input: RuleInput) Allocator.Error!CanonicalInput {
    var artifacts: IdNumbering = .{};
    const src_ids = try arena.alloc(ArtifactId, input.src_artifact_ids.len);
    for (input.src_artifact_ids, 0..) |id, i| src_ids[i] = try artifacts.canonical(arena, id);

    var depsets: IdNumbering = .{};
    const deps = try arena.alloc(DepProviders, input.deps.len);
    for (input.deps, 0..) |dep, i| {
        const providers = try arena.alloc(ir.Provider, dep.providers.len);
        for (dep.providers, 0..) |p, j| {
            const fields = try arena.alloc(ir.ProviderField, p.fields.len);
            for (p.fields, 0..) |f, k| {
                fields[k] = .{ .key = f.key, .value = switch (f.value) {
                    .depset => |id| .{ .depset = try depsets.canonical(arena, id) },
                    else => f.value,
                } };
            }
            providers[j] = .{ .name = p.name, .fields = fields };
        }
        deps[i] = .{ .label = dep.label, .providers = providers };
    }

    const files = try arena.alloc(DepsetFiles, input.depset_files.len);
    for (input.depset_files, 0..) |df, i| {
        files[i] = .{ .id = try depsets.canonical(arena, df.id), .paths = df.paths };
    }
    std.mem.sort(DepsetFiles, files, {}, struct {
        fn lt(_: void, a: DepsetFiles, b: DepsetFiles) bool {
            return a.id < b.id;
        }
    }.lt);

    var out = input;
    out.src_artifact_ids = src_ids;
    out.deps = deps;
    out.depset_files = files;
    return .{ .input = out, .ids = .{ .artifacts = artifacts.hosts.items, .depsets = depsets.hosts.items } };
}

const IdNumbering = struct {
    by_host: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    hosts: std.ArrayList(u64) = .empty,

    fn canonical(self: *IdNumbering, arena: Allocator, host: u64) Allocator.Error!u64 {
        const gop = try self.by_host.getOrPut(arena, host);
        if (!gop.found_existing) {
            gop.value_ptr.* = self.hosts.items.len;
            try self.hosts.append(arena, host);
        }
        return gop.value_ptr.*;
    }
};

const DepsetDecl = struct {
    direct: []const ArtifactId,
    generated: []const []const u8,
    transitive: []const DepsetId,
};

const ShapeError = error{ InvalidRuleOutput, OutOfMemory };

fn parseIdArray(a: Allocator, val: ?std.json.Value) ShapeError![]const u64 {
    const v = val orelse return &.{};
    const arr = switch (v) {
        .array => |x| x.items,
        else => return error.InvalidRuleOutput,
    };
    const out = try a.alloc(u64, arr.len);
    for (arr, 0..) |item, i| {
        out[i] = switch (item) {
            .integer => |n| if (n < 0) return error.InvalidRuleOutput else @intCast(n),
            else => return error.InvalidRuleOutput,
        };
    }
    return out;
}

fn parseStrArray(a: Allocator, val: ?std.json.Value) ShapeError![]const []const u8 {
    const v = val orelse return &.{};
    const arr = switch (v) {
        .array => |x| x.items,
        else => return error.InvalidRuleOutput,
    };
    const out = try a.alloc([]const u8, arr.len);
    for (arr, 0..) |item, i| {
        out[i] = switch (item) {
            .string => |s| s,
            else => return error.InvalidRuleOutput,
        };
    }
    return out;
}

pub fn materializeGuestOutput(
    allocator: Allocator,
    out_json: []const u8,
    depsets: *DepsetStore,
    artifacts: *ArtifactRegistry,
    ids: ?GuestIds,
    diag: ?*Diagnostic,
) !ir.RuleOutput {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, out_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            diagnostic.report(diag, "rule output is not valid JSON", .{});
            return error.InvalidRuleOutput;
        },
    };
    defer parsed.deinit();

    const root = switch (parsed.value) {
        .object => |o| o,
        else => {
            diagnostic.report(diag, "rule output is not a JSON object", .{});
            return error.InvalidRuleOutput;
        },
    };

    if (root.get("error")) |err_val| {
        switch (err_val) {
            .string => |msg| diagnostic.report(diag, "{s}", .{msg}),
            else => diagnostic.report(diag, "rule reported an error (non-string \"error\" value)", .{}),
        }
        return error.RuleFailed;
    }

    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const sa = scratch.allocator();

    const decls: []DepsetDecl = blk: {
        const v = root.get("depsets") orelse break :blk try sa.alloc(DepsetDecl, 0);
        const arr = switch (v) {
            .array => |x| x.items,
            else => {
                diagnostic.report(diag, "rule output field \"depsets\" must be an array", .{});
                return error.InvalidRuleOutput;
            },
        };
        const out = try sa.alloc(DepsetDecl, arr.len);
        for (arr, 0..) |item, i| {
            const obj = switch (item) {
                .object => |o| o,
                else => {
                    diagnostic.report(diag, "rule output depsets[{d}] must be an object", .{i});
                    return error.InvalidRuleOutput;
                },
            };
            out[i] = .{
                .direct = parseIdArray(sa, obj.get("direct")) catch |e| return reportShape(diag, e, i),
                .generated = parseStrArray(sa, obj.get("generated")) catch |e| return reportShape(diag, e, i),
                .transitive = parseIdArray(sa, obj.get("transitive")) catch |e| return reportShape(diag, e, i),
            };
        }
        break :blk out;
    };

    var failure: ir.ParseFailure = .{};
    var output = ir.parseRuleOutputValue(allocator, parsed.value, &failure) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            diagnostic.report(diag, "rule output {s} {s}", .{ failure.path(), failure.problem });
            return error.InvalidRuleOutput;
        },
    };
    errdefer output.deinit();

    if (ids) |t| {
        for (decls, 0..) |*d, i| {
            d.direct = translateIds(sa, d.direct, t.artifacts) orelse {
                diagnostic.report(diag, "rule output depsets[{d}].direct references an artifact id that is not in its input", .{i});
                return error.InvalidRuleOutput;
            };
            d.transitive = translateIds(sa, d.transitive, t.depsets) orelse {
                diagnostic.report(diag, "rule output depsets[{d}].transitive references a depset id that is not in its input", .{i});
                return error.InvalidRuleOutput;
            };
        }
    }
    if (output.findDepsetRefOutOfRange(decls.len)) |bad| {
        diagnostic.report(diag, "rule output references depset index {d} but declares only {d} depsets", .{ bad, decls.len });
        return error.InvalidRuleOutput;
    }
    const existing_depsets = depsets.count();
    for (decls, 0..) |d, i| {
        for (d.direct) |aid| {
            if (artifacts.get(aid) == null) {
                diagnostic.report(diag, "rule output depsets[{d}].direct references unknown artifact id {d}", .{ i, aid });
                return error.InvalidRuleOutput;
            }
        }
        for (d.transitive) |tid| {
            if (tid >= existing_depsets) {
                diagnostic.report(diag, "rule output depsets[{d}].transitive references unknown depset id {d}", .{ i, tid });
                return error.InvalidRuleOutput;
            }
        }
        for (d.generated) |path| {
            if (path.len == 0) {
                diagnostic.report(diag, "rule output depsets[{d}].generated contains an empty path", .{i});
                return error.InvalidRuleOutput;
            }
        }
    }

    const map = try sa.alloc(DepsetId, decls.len);
    for (decls, 0..) |d, i| {
        const direct = try sa.alloc(ArtifactId, d.direct.len + d.generated.len);
        @memcpy(direct[0..d.direct.len], d.direct);
        for (d.generated, 0..) |path, j| {
            direct[d.direct.len + j] = try artifacts.registerGenerated(path);
        }
        map[i] = depsets.create(direct, d.transitive) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidDepsetId => unreachable,
        };
    }
    output.remapDepsets(map) catch unreachable;
    return output;
}

fn translateIds(a: Allocator, canonical: []const u64, table: []const u64) ?[]const u64 {
    const out = a.alloc(u64, canonical.len) catch return null;
    for (canonical, 0..) |id, i| {
        if (id >= table.len) return null;
        out[i] = table[id];
    }
    return out;
}

fn reportShape(diag: ?*Diagnostic, err: ShapeError, index: usize) ShapeError {
    if (err == error.OutOfMemory) return err;
    diagnostic.report(diag, "rule output depsets[{d}] has an invalid direct/generated/transitive field", .{index});
    return error.InvalidRuleOutput;
}

const HostCallbackEnv = struct {
    allocator: Allocator,
    guest_error: ?[]u8 = null,

    fn deinit(self: *HostCallbackEnv) void {
        if (self.guest_error) |m| self.allocator.free(m);
        self.guest_error = null;
    }
};

pub const Module = c.wasmtime_module_t;

pub const WasmHost = struct {
    allocator: Allocator,
    engine: *c.wasm_engine_t,
    modules: std.AutoHashMapUnmanaged([32]u8, *Module) = .empty,

    pub fn init(allocator: Allocator) WasmHostError!WasmHost {
        const engine = c.wasm_engine_new() orelse return error.WasmEngineInitFailed;
        return .{ .allocator = allocator, .engine = engine };
    }

    pub fn deinit(self: *WasmHost) void {
        var it = self.modules.valueIterator();
        while (it.next()) |m| c.wasmtime_module_delete(m.*);
        self.modules.deinit(self.allocator);
        c.wasm_engine_delete(self.engine);
        self.* = undefined;
    }

    pub fn cachedModule(self: *const WasmHost, hash: [32]u8) ?*Module {
        return self.modules.get(hash);
    }

    pub fn compileModule(self: *WasmHost, wasm_bytes: []const u8, diag: ?*Diagnostic) WasmHostError!*Module {
        var module: ?*Module = null;
        if (c.wasmtime_module_new(self.engine, wasm_bytes.ptr, wasm_bytes.len, &module)) |err| {
            reportWasmtimeError(diag, "invalid Wasm module", err);
            return error.WasmCompileFailed;
        }
        return module.?;
    }

    pub fn validModule(self: *WasmHost, wasm_bytes: []const u8) bool {
        if (c.wasmtime_module_validate(self.engine, wasm_bytes.ptr, wasm_bytes.len)) |err| {
            c.wasmtime_error_delete(err);
            return false;
        }
        return true;
    }

    pub const serialized_module_tag = "wasmtime-" ++ c.WASMTIME_VERSION ++ "-" ++
        @tagName(builtin.cpu.arch) ++ "-" ++ @tagName(builtin.os.tag) ++ "-default-config";

    pub fn serializeModule(_: *WasmHost, allocator: Allocator, module: *const Module) ![]u8 {
        var vec: c.wasm_byte_vec_t = undefined;
        if (c.wasmtime_module_serialize(module, &vec)) |err| {
            c.wasmtime_error_delete(err);
            return error.WasmCompileFailed;
        }
        defer c.wasm_byte_vec_delete(&vec);
        return allocator.dupe(u8, byteVecBytes(&vec));
    }

    pub fn deserializeModule(self: *WasmHost, bytes: []const u8) WasmHostError!*Module {
        var module: ?*Module = null;
        if (c.wasmtime_module_deserialize(self.engine, bytes.ptr, bytes.len, &module)) |err| {
            c.wasmtime_error_delete(err);
            return error.WasmCompileFailed;
        }
        return module.?;
    }

    pub fn deleteModule(_: *WasmHost, module: *Module) void {
        c.wasmtime_module_delete(module);
    }

    pub fn addModule(self: *WasmHost, hash: [32]u8, module: *Module) Allocator.Error!*Module {
        const gop = self.modules.getOrPut(self.allocator, hash) catch |err| {
            c.wasmtime_module_delete(module);
            return err;
        };
        if (gop.found_existing) {
            c.wasmtime_module_delete(module);
        } else {
            gop.value_ptr.* = module;
        }
        return gop.value_ptr.*;
    }

    pub fn moduleFor(self: *WasmHost, wasm_bytes: []const u8, diag: ?*Diagnostic) !*Module {
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(wasm_bytes, &hash, .{});
        if (self.cachedModule(hash)) |m| return m;
        return self.addModule(hash, try self.compileModule(wasm_bytes, diag));
    }

    pub fn evaluateModule(
        self: *WasmHost,
        allocator: Allocator,
        module: *Module,
        input_json: []const u8,
        diag: ?*Diagnostic,
    ) ![]u8 {
        return self.callEntry(allocator, module, "sindri_eval", input_json, diag) catch |err| switch (err) {
            error.GuestFailed => error.RuleFailed,
            else => err,
        };
    }

    pub fn callEntry(
        self: *WasmHost,
        allocator: Allocator,
        module: *Module,
        entry: []const u8,
        input_json: []const u8,
        diag: ?*Diagnostic,
    ) ![]u8 {
        const store = c.wasmtime_store_new(self.engine, null, null) orelse return error.WasmStoreInitFailed;
        defer c.wasmtime_store_delete(store);
        const context = c.wasmtime_store_context(store) orelse return error.WasmStoreInitFailed;

        const linker = c.wasmtime_linker_new(self.engine) orelse return error.WasmLinkerInitFailed;
        defer c.wasmtime_linker_delete(linker);

        var cb_env: HostCallbackEnv = .{ .allocator = allocator };
        defer cb_env.deinit();
        try defineGuestError(linker, &cb_env);
        if (c.wasmtime_linker_define_unknown_imports_as_traps(linker, module)) |err| {
            reportWasmtimeError(diag, "failed to link Wasm module imports", err);
            return error.WasmLinkFailed;
        }

        var instance: c.wasmtime_instance_t = undefined;
        var trap: ?*c.wasm_trap_t = null;
        if (c.wasmtime_linker_instantiate(linker, context, module, &instance, &trap)) |err| {
            reportWasmtimeError(diag, "failed to instantiate Wasm module", err);
            return error.WasmInstantiateFailed;
        }
        if (trap) |t| {
            reportTrap(diag, t);
            return error.WasmTrap;
        }

        const memory = (try requireExport(context, &instance, "memory", c.WASMTIME_EXTERN_MEMORY, diag)).of.memory;
        const alloc_fn = (try requireExport(context, &instance, "sindri_alloc", c.WASMTIME_EXTERN_FUNC, diag)).of.func;
        const eval_fn = (requireExport(context, &instance, entry, c.WASMTIME_EXTERN_FUNC, diag) catch return error.WasmMissingEntry).of.func;

        const input_len = guestLen(input_json.len) catch |err| {
            diagnostic.report(diag, "input of {d} bytes does not fit a wasm32 guest", .{input_json.len});
            return err;
        };
        var alloc_args = [_]c.wasmtime_val_t{
            .{ .kind = c.WASMTIME_I32, .of = .{ .i32 = input_len } },
        };
        var alloc_results = [_]c.wasmtime_val_t{undefined};
        try callFunc(context, &alloc_fn, &alloc_args, &alloc_results, &cb_env, diag);
        try expectResultKind(alloc_results[0], c.WASMTIME_I32, "sindri_alloc", diag);
        const guest_in_ptr: usize = @intCast(@as(u32, @bitCast(alloc_results[0].of.i32)));

        {
            const mem = memoryBytes(context, &memory);
            if (guest_in_ptr + input_json.len > mem.len) return error.WasmMemoryOutOfBounds;
            @memcpy(mem[guest_in_ptr .. guest_in_ptr + input_json.len], input_json);
        }

        var eval_args = [_]c.wasmtime_val_t{
            .{ .kind = c.WASMTIME_I32, .of = .{ .i32 = alloc_results[0].of.i32 } },
            .{ .kind = c.WASMTIME_I32, .of = .{ .i32 = input_len } },
        };
        var eval_results = [_]c.wasmtime_val_t{undefined};
        try callFunc(context, &eval_fn, &eval_args, &eval_results, &cb_env, diag);
        try expectResultKind(eval_results[0], c.WASMTIME_I64, entry, diag);

        const packed_res: u64 = @bitCast(eval_results[0].of.i64);
        const out_ptr: usize = @intCast(packed_res >> 32);
        const out_len: usize = @intCast(packed_res & 0xFFFF_FFFF);

        const mem = memoryBytes(context, &memory);
        if (out_ptr + out_len > mem.len) {
            diagnostic.report(diag, "Wasm module returned an output buffer outside its linear memory", .{});
            return error.WasmMemoryOutOfBounds;
        }
        return allocator.dupe(u8, mem[out_ptr .. out_ptr + out_len]);
    }
};

fn defineGuestError(linker: *c.wasmtime_linker_t, cb_env: *HostCallbackEnv) WasmHostError!void {
    var params = [_]?*c.wasm_valtype_t{
        c.wasm_valtype_new_i32(),
        c.wasm_valtype_new_i32(),
    };
    var params_vec: c.wasm_valtype_vec_t = undefined;
    var results_vec: c.wasm_valtype_vec_t = undefined;
    c.wasm_valtype_vec_new(&params_vec, params.len, &params);
    c.wasm_valtype_vec_new_empty(&results_vec);

    const ftype = c.wasm_functype_new(&params_vec, &results_vec) orelse return error.WasmLinkFailed;
    defer c.wasm_functype_delete(ftype);

    const mod_name = "sindri";
    const fn_name = "rule_error";
    if (c.wasmtime_linker_define_func(
        linker,
        mod_name.ptr,
        mod_name.len,
        fn_name.ptr,
        fn_name.len,
        ftype,
        ruleErrorCallback,
        cb_env,
        null,
    )) |err| {
        c.wasmtime_error_delete(err);
        return error.WasmLinkFailed;
    }
}

fn ruleErrorCallback(
    env_ptr: ?*anyopaque,
    caller_opt: ?*c.wasmtime_caller_t,
    args_opt: [*c]const c.wasmtime_val_t,
    nargs: usize,
    _: [*c]c.wasmtime_val_t,
    _: usize,
) callconv(.c) ?*c.wasm_trap_t {
    if (nargs != 2) return makeTrap("rule_error: invalid arity");
    const env: *HostCallbackEnv = @ptrCast(@alignCast(env_ptr orelse return makeTrap("rule_error: null env")));
    const caller = caller_opt orelse return makeTrap("rule_error: null caller");
    const args = args_opt[0..2];
    const ptr: usize = @intCast(@as(u32, @bitCast(args[0].of.i32)));
    const len: usize = @intCast(@as(u32, @bitCast(args[1].of.i32)));

    var mem_ext: c.wasmtime_extern_t = undefined;
    const mem_name = "memory";
    if (!c.wasmtime_caller_export_get(caller, mem_name.ptr, mem_name.len, &mem_ext) or
        mem_ext.kind != c.WASMTIME_EXTERN_MEMORY)
    {
        return makeTrap("rule_error: caller missing exported memory");
    }
    const mem = memoryBytes(c.wasmtime_caller_context(caller), &mem_ext.of.memory);
    if (ptr + len > mem.len) return makeTrap("rule_error: memory out of bounds");

    const msg = env.allocator.dupe(u8, mem[ptr .. ptr + len]) catch return makeTrap("rule_error: oom");
    if (env.guest_error) |old| env.allocator.free(old);
    env.guest_error = msg;
    return null;
}

fn cBytes(ptr: [*c]u8, len: usize) []u8 {
    if (len == 0) return &.{};
    return ptr[0..len];
}

fn byteVecBytes(vec: *const c.wasm_byte_vec_t) []const u8 {
    return cBytes(@ptrCast(vec.data), vec.size);
}

fn memoryBytes(context: ?*c.wasmtime_context_t, memory: *const c.wasmtime_memory_t) []u8 {
    return cBytes(c.wasmtime_memory_data(context, memory), c.wasmtime_memory_data_size(context, memory));
}

fn guestLen(len: usize) WasmHostError!i32 {
    return std.math.cast(i32, len) orelse error.WasmInputTooLarge;
}

fn valKindName(kind: c.wasmtime_valkind_t) []const u8 {
    return switch (kind) {
        c.WASMTIME_I32 => "i32",
        c.WASMTIME_I64 => "i64",
        c.WASMTIME_F32 => "f32",
        c.WASMTIME_F64 => "f64",
        c.WASMTIME_V128 => "v128",
        else => "a reference",
    };
}

fn expectResultKind(
    result: c.wasmtime_val_t,
    kind: c.wasmtime_valkind_t,
    entry: []const u8,
    diag: ?*Diagnostic,
) WasmHostError!void {
    if (result.kind == kind) return;
    diagnostic.report(diag, "Wasm export `{s}` must return one {s}, not {s}", .{ entry, valKindName(kind), valKindName(result.kind) });
    return error.WasmInvalidResult;
}

fn makeTrap(msg: []const u8) ?*c.wasm_trap_t {
    return c.wasmtime_trap_new(msg.ptr, msg.len);
}

fn reportWasmtimeError(diag: ?*Diagnostic, what: []const u8, err: *c.wasmtime_error_t) void {
    defer c.wasmtime_error_delete(err);
    if (diag) |d| {
        var msg: c.wasm_byte_vec_t = undefined;
        c.wasmtime_error_message(err, &msg);
        defer c.wasm_byte_vec_delete(&msg);
        d.set("{s}: {s}", .{ what, byteVecBytes(&msg) });
    }
}

fn reportTrap(diag: ?*Diagnostic, trap: *c.wasm_trap_t) void {
    defer c.wasm_trap_delete(trap);
    if (diag) |d| {
        var msg: c.wasm_byte_vec_t = undefined;
        c.wasm_trap_message(trap, &msg);
        defer c.wasm_byte_vec_delete(&msg);
        const text = std.mem.trimEnd(u8, byteVecBytes(&msg), "\x00");
        d.set("Wasm module trapped: {s}", .{text});
    }
}

fn requireExport(
    context: *c.wasmtime_context_t,
    instance: *const c.wasmtime_instance_t,
    name: []const u8,
    kind: c.wasmtime_extern_kind_t,
    diag: ?*Diagnostic,
) WasmHostError!c.wasmtime_extern_t {
    var ext: c.wasmtime_extern_t = undefined;
    if (!c.wasmtime_instance_export_get(context, instance, name.ptr, name.len, &ext) or ext.kind != kind) {
        diagnostic.report(diag, "Wasm module does not export `{s}`", .{name});
        return error.WasmMissingExport;
    }
    return ext;
}

fn callFunc(
    context: *c.wasmtime_context_t,
    func: *const c.wasmtime_func_t,
    args: []const c.wasmtime_val_t,
    results: []c.wasmtime_val_t,
    cb_env: *const HostCallbackEnv,
    diag: ?*Diagnostic,
) (WasmHostError || error{GuestFailed})!void {
    var trap: ?*c.wasm_trap_t = null;
    if (c.wasmtime_func_call(
        context,
        func,
        if (args.len > 0) args.ptr else null,
        args.len,
        if (results.len > 0) results.ptr else null,
        results.len,
        &trap,
    )) |err| {
        if (cb_env.guest_error) |msg| {
            c.wasmtime_error_delete(err);
            diagnostic.report(diag, "{s}", .{msg});
            return error.GuestFailed;
        }
        reportWasmtimeError(diag, "Wasm call failed", err);
        return error.WasmCallFailed;
    }
    if (trap) |t| {
        if (cb_env.guest_error) |msg| {
            c.wasm_trap_delete(t);
            diagnostic.report(diag, "{s}", .{msg});
            return error.GuestFailed;
        }
        reportTrap(diag, t);
        return error.WasmTrap;
    }
}

pub fn wat2wasm(allocator: Allocator, wat: []const u8) ![]u8 {
    var bytes: c.wasm_byte_vec_t = undefined;
    if (c.wasmtime_wat2wasm(wat.ptr, wat.len, &bytes)) |err| {
        c.wasmtime_error_delete(err);
        return error.WasmCompileFailed;
    }
    defer c.wasm_byte_vec_delete(&bytes);
    return allocator.dupe(u8, byteVecBytes(&bytes));
}

const wat_fixture = @import("wat_fixture.zig");

fn registerTestSource(artifacts: *ArtifactRegistry, path: []const u8) !ArtifactId {
    return artifacts.registerSource(path, @import("../cas/digest.zig").Digest.fromBytes(path), false);
}

test "materializeGuestOutput creates declared depsets, registers generated outputs, and remaps local indices" {
    const gpa = std.testing.allocator;
    var depsets = DepsetStore.init(gpa);
    defer depsets.deinit();
    var artifacts = ArtifactRegistry.init(gpa);
    defer artifacts.deinit();

    const dep_src = try registerTestSource(&artifacts, "libs/a/a.txt");
    const own_src = try registerTestSource(&artifacts, "apps/b/b.txt");
    _ = try depsets.create(&.{}, &.{});
    const dep_ds = try depsets.create(&.{dep_src}, &.{});

    const json = try std.fmt.allocPrint(gpa,
        \\{{"depsets":[{{"direct":[{d}],"generated":[],"transitive":[{d}]}},
        \\             {{"direct":[],"generated":["apps/b/out.txt"],"transitive":[]}}],
        \\ "actions":[{{"argv":["cat"],"env":[{{"key":"Z","value":"1"}},{{"key":"A","value":"2"}}],
        \\             "input_depset":0,"outputs":["apps/b/out.txt"],"platform_properties":[]}}],
        \\ "run_spec":{{"entrypoint":["run"],"pass_through_env":["PATH"],"input_depset":1}},
        \\ "providers":[{{"name":"DefaultInfo","fields":[{{"key":"files","value":{{"type":"depset","value":1}}}}]}}],
        \\ "externals":["tool_a"]}}
    , .{ own_src, dep_ds });
    defer gpa.free(json);

    var out = try materializeGuestOutput(gpa, json, &depsets, &artifacts, null, null);
    defer out.deinit();

    const input_ds = out.actions[0].input_depset;
    const files_ds = out.findProvider("DefaultInfo").?.getField("files").?.depset;
    try std.testing.expectEqual(files_ds, out.run_spec.?.input_depset);
    try std.testing.expect(input_ds != files_ds);
    try std.testing.expectEqualStrings("A", out.actions[0].env[0].key);
    try std.testing.expectEqual(@as(usize, 1), out.externals.len);
    try std.testing.expectEqualStrings("tool_a", out.externals[0]);

    const input_flat = try depsets.flatten(gpa, input_ds);
    defer gpa.free(input_flat);
    try std.testing.expectEqualSlices(ArtifactId, &.{ dep_src, own_src }, input_flat);

    const files_flat = try depsets.flatten(gpa, files_ds);
    defer gpa.free(files_flat);
    try std.testing.expectEqual(@as(usize, 1), files_flat.len);
    const gen = artifacts.get(files_flat[0]).?;
    try std.testing.expectEqualStrings("apps/b/out.txt", gen.exec_path);
    try std.testing.expect(gen.digest == null);

    var again = try materializeGuestOutput(gpa, json, &depsets, &artifacts, null, null);
    defer again.deinit();
    const again_flat = try depsets.flatten(gpa, again.findProvider("DefaultInfo").?.getField("files").?.depset);
    defer gpa.free(again_flat);
    try std.testing.expectEqualSlices(ArtifactId, files_flat, again_flat);
}

test "materializeGuestOutput rejects invalid references without touching the stores" {
    const gpa = std.testing.allocator;
    var depsets = DepsetStore.init(gpa);
    defer depsets.deinit();
    var artifacts = ArtifactRegistry.init(gpa);
    defer artifacts.deinit();
    _ = try registerTestSource(&artifacts, "a.txt");

    const cases = [_]struct { json: []const u8, needle: []const u8 }{
        .{
            .json =
            \\{"depsets":[{"direct":[0],"generated":["x"],"transitive":[]}],
            \\ "actions":[{"argv":["x"],"env":[],"input_depset":1,"outputs":["x"],"platform_properties":[]}],
            \\ "run_spec":null,"providers":[]}
            ,
            .needle = "depset index 1",
        },
        .{
            .json =
            \\{"depsets":[],"actions":[],"run_spec":null,
            \\ "providers":[{"name":"DefaultInfo","fields":[{"key":"files","value":{"type":"depset","value":0}}]}]}
            ,
            .needle = "depset index 0",
        },
        .{
            .json =
            \\{"depsets":[{"direct":[7],"generated":[],"transitive":[]}],"actions":[],"run_spec":null,"providers":[]}
            ,
            .needle = "unknown artifact id 7",
        },
        .{
            .json =
            \\{"depsets":[{"direct":[],"generated":[],"transitive":[3]}],"actions":[],"run_spec":null,"providers":[]}
            ,
            .needle = "unknown depset id 3",
        },
    };

    for (cases) |case| {
        var diag = Diagnostic.init(gpa);
        defer diag.deinit();
        try std.testing.expectError(error.InvalidRuleOutput, materializeGuestOutput(gpa, case.json, &depsets, &artifacts, null, &diag));
        try std.testing.expect(std.mem.find(u8, diag.get().?, case.needle) != null);
        try std.testing.expectEqual(@as(usize, 0), depsets.count());
        try std.testing.expect(artifacts.getByPath("x") == null);
    }
}

test "materializeGuestOutput names the field of a malformed rule output" {
    const gpa = std.testing.allocator;
    var depsets = DepsetStore.init(gpa);
    defer depsets.deinit();
    var artifacts = ArtifactRegistry.init(gpa);
    defer artifacts.deinit();

    const cases = [_]struct { json: []const u8, message: []const u8 }{
        .{
            .json =
            \\{"actions":[{"argv":["a"],"input_depset":0,"outputs":["o"]},
            \\            {"argv":["b"],"input_depset":0,"outputs":["p"]},
            \\            {"argv":"c","input_depset":0,"outputs":["q"]}]}
            ,
            .message = "rule output actions[2].argv must be a list of strings",
        },
        .{
            .json =
            \\{"actions":[{"argv":["a"],"outputs":["o"]}]}
            ,
            .message = "rule output actions[0].input_depset is missing",
        },
        .{
            .json =
            \\{"actions":[{"argv":["a"],"input_depset":0,"outputs":["o"],"env":[{"key":"K","value":1}]}]}
            ,
            .message = "rule output actions[0].env[0] must be a {\"key\", \"value\"} pair of strings",
        },
        .{
            .json =
            \\{"actions":[{"argv":["a"],"input_depset":0,"outputs":["ok","../x"]}]}
            ,
            .message = "rule output actions[0].outputs[1] is not a clean relative path",
        },
        .{
            .json =
            \\{"run_spec":{"entrypoint":["sh"],"input_depset":0,"exec":"host"}}
            ,
            .message = "rule output run_spec.exec must be \"any\" or \"target\"",
        },
        .{
            .json =
            \\{"providers":[{"name":"DefaultInfo","fields":[{"key":"a","value":{"type":"string","value":"x"}},
            \\                                              {"key":"b","value":{"type":"integer","value":"x"}}]}]}
            ,
            .message = "rule output providers[0].fields[1].value must hold an integer",
        },
        .{
            .json =
            \\{"externals":[1]}
            ,
            .message = "rule output externals must be a list of strings",
        },
    };

    for (cases) |case| {
        var diag = Diagnostic.init(gpa);
        defer diag.deinit();
        try std.testing.expectError(error.InvalidRuleOutput, materializeGuestOutput(gpa, case.json, &depsets, &artifacts, null, &diag));
        try std.testing.expectEqualStrings(case.message, diag.get().?);
    }
}

test "materializeGuestOutput surfaces a rule's {\"error\": ...} as RuleFailed" {
    const gpa = std.testing.allocator;
    var depsets = DepsetStore.init(gpa);
    defer depsets.deinit();
    var artifacts = ArtifactRegistry.init(gpa);
    defer artifacts.deinit();
    var diag = Diagnostic.init(gpa);
    defer diag.deinit();

    try std.testing.expectError(
        error.RuleFailed,
        materializeGuestOutput(gpa, "{\"error\":\"attr 'cmd' is required\"}", &depsets, &artifacts, null, &diag),
    );
    try std.testing.expectEqualStrings("attr 'cmd' is required", diag.get().?);
}

test "WasmHost evaluates a protocol v2 guest that sees externals and depset_files in its input" {
    const gpa = std.testing.allocator;

    const wasm = try wat_fixture.templateGuestWasm(gpa,
        \\{"depsets":[],"actions":[],"run_spec":null,"providers":[{"name":"Seen","fields":[
    ++ "{\"key\":\"tool\",\"value\":{\"type\":\"string\",\"value\":\x01\"tool_a\":\x02}}," ++
        "{\"key\":\"files\",\"value\":{\"type\":\"string_list\",\"value\":\x01\"depset_files\":{\"0\":\x02}}]}]}");
    defer gpa.free(wasm);

    var depsets = DepsetStore.init(gpa);
    defer depsets.deinit();
    var artifacts = ArtifactRegistry.init(gpa);
    defer artifacts.deinit();

    var host = try WasmHost.init(gpa);
    defer host.deinit();

    const input: RuleInput = .{
        .label = "//apps/x:x",
        .package = "apps/x",
        .name = "x",
        .rule = "probe",
        .srcs = &.{},
        .src_artifact_ids = &.{},
        .deps = &.{},
        .attrs = &.{},
        .externals = &.{.{ .name = "tool_a", .dir = ".sindri/tools/tool_a-0123456789ab" }},
        .depset_files = &.{.{ .id = 0, .paths = &.{ "libs/a/a.txt", "libs/a/b.txt" } }},
    };
    const input_json = try input.toJsonAlloc(gpa);
    defer gpa.free(input_json);
    const raw = try evaluateBytes(&host, gpa, wasm, input_json, null);
    defer gpa.free(raw);
    var out = try materializeGuestOutput(gpa, raw, &depsets, &artifacts, null, null);
    defer out.deinit();

    const seen = out.findProvider("Seen").?;
    try std.testing.expectEqualStrings(".sindri/tools/tool_a-0123456789ab", seen.getField("tool").?.string);
    const files = seen.getField("files").?.string_list;
    try std.testing.expectEqual(@as(usize, 2), files.len);
    try std.testing.expectEqualStrings("libs/a/b.txt", files[1]);
}

fn evaluateBytes(host: *WasmHost, gpa: Allocator, wasm_bytes: []const u8, input_json: []const u8, diag: ?*Diagnostic) ![]u8 {
    return host.evaluateModule(gpa, try host.moduleFor(wasm_bytes, diag), input_json, diag);
}

test "WasmHost turns sindri.rule_error + trap into RuleFailed with the guest's message" {
    const gpa = std.testing.allocator;
    const wasm = try wat_fixture.ruleErrorGuestWasm(gpa, "missing required attr `out`");
    defer gpa.free(wasm);

    var host = try WasmHost.init(gpa);
    defer host.deinit();
    var diag = Diagnostic.init(gpa);
    defer diag.deinit();

    try std.testing.expectError(error.RuleFailed, evaluateBytes(&host, gpa, wasm, "{}", &diag));
    try std.testing.expectEqualStrings("missing required attr `out`", diag.get().?);
}

test "WasmHost.callEntry reports a guest's sindri.rule_error + trap as GuestFailed, not as a rule failure" {
    const gpa = std.testing.allocator;
    const wasm = try wat_fixture.ruleErrorGuestWasm(gpa, "unsupported request");
    defer gpa.free(wasm);

    var host = try WasmHost.init(gpa);
    defer host.deinit();
    var diag = Diagnostic.init(gpa);
    defer diag.deinit();

    const module = try host.moduleFor(wasm, &diag);
    try std.testing.expectError(error.GuestFailed, host.callEntry(gpa, module, "sindri_eval", "{}", &diag));
    try std.testing.expectEqualStrings("unsupported request", diag.get().?);
}

test "WasmHost names a missing export without calling the guest a rule" {
    const gpa = std.testing.allocator;
    const wasm = try wat2wasm(gpa,
        \\(module
        \\  (memory (export "memory") 1)
        \\  (func (export "sindri_alloc") (param i32) (result i32) (i32.const 1024))
        \\)
    );
    defer gpa.free(wasm);

    var host = try WasmHost.init(gpa);
    defer host.deinit();
    var diag = Diagnostic.init(gpa);
    defer diag.deinit();

    const module = try host.moduleFor(wasm, &diag);
    try std.testing.expectError(error.WasmMissingEntry, host.callEntry(gpa, module, "sindri_resolve", "{}", &diag));
    try std.testing.expectEqualStrings("Wasm module does not export `sindri_resolve`", diag.get().?);
    const no_memory = try wat2wasm(gpa, "(module (func (export \"sindri_resolve\") (param i32 i32) (result i64) (i64.const 0)))");
    defer gpa.free(no_memory);
    try std.testing.expectError(error.WasmMissingExport, host.callEntry(gpa, try host.moduleFor(no_memory, null), "sindri_resolve", "{}", &diag));
    try std.testing.expectEqualStrings("Wasm module does not export `memory`", diag.get().?);
}

test "WasmHost links unknown imports as traps: calling one fails the rule" {
    const gpa = std.testing.allocator;
    const wasm = try wat2wasm(gpa,
        \\(module
        \\  (import "wasi_snapshot_preview1" "fd_write" (func $fd_write (param i32 i32 i32 i32) (result i32)))
        \\  (memory (export "memory") 1)
        \\  (func (export "sindri_alloc") (param i32) (result i32) (i32.const 1024))
        \\  (func (export "sindri_eval") (param i32 i32) (result i64)
        \\    (drop (call $fd_write (i32.const 1) (i32.const 0) (i32.const 0) (i32.const 0)))
        \\    (i64.const 0))
        \\)
    );
    defer gpa.free(wasm);

    var host = try WasmHost.init(gpa);
    defer host.deinit();
    var diag = Diagnostic.init(gpa);
    defer diag.deinit();
    try std.testing.expectError(error.WasmCallFailed, evaluateBytes(&host, gpa, wasm, "{}", &diag));
    try std.testing.expect(std.mem.find(u8, diag.get().?, "fd_write") != null);
}

test "WasmHost rejects a guest whose sindri_eval returns an i32 instead of the packed i64" {
    const gpa = std.testing.allocator;
    const wasm = try wat2wasm(gpa,
        \\(module
        \\  (memory (export "memory") 1)
        \\  (func (export "sindri_alloc") (param i32) (result i32) (i32.const 1024))
        \\  (func (export "sindri_eval") (param i32 i32) (result i32) (i32.const 0))
        \\)
    );
    defer gpa.free(wasm);

    var host = try WasmHost.init(gpa);
    defer host.deinit();
    var diag = Diagnostic.init(gpa);
    defer diag.deinit();
    try std.testing.expectError(error.WasmInvalidResult, evaluateBytes(&host, gpa, wasm, "{}", &diag));
    try std.testing.expectEqualStrings("Wasm export `sindri_eval` must return one i64, not i32", diag.get().?);
}

test "WasmHost rejects a guest whose sindri_alloc returns an i64 instead of an i32 pointer" {
    const gpa = std.testing.allocator;
    const wasm = try wat2wasm(gpa,
        \\(module
        \\  (memory (export "memory") 1)
        \\  (func (export "sindri_alloc") (param i32) (result i64) (i64.const 1024))
        \\  (func (export "sindri_eval") (param i32 i32) (result i64) (i64.const 0))
        \\)
    );
    defer gpa.free(wasm);

    var host = try WasmHost.init(gpa);
    defer host.deinit();
    var diag = Diagnostic.init(gpa);
    defer diag.deinit();
    try std.testing.expectError(error.WasmInvalidResult, evaluateBytes(&host, gpa, wasm, "{}", &diag));
    try std.testing.expectEqualStrings("Wasm export `sindri_alloc` must return one i32, not i64", diag.get().?);
}

test "cBytes views a null C pointer of zero length as an empty slice" {
    const empty: [*c]u8 = null;
    try std.testing.expectEqual(@as(usize, 0), cBytes(empty, 0).len);
    var buf = [_]u8{ 'a', 'b', 'c' };
    const some: [*c]u8 = &buf;
    try std.testing.expectEqualStrings("ab", cBytes(some, 2));
}

test "guestLen passes a length up to the largest i32 and refuses a larger one" {
    try std.testing.expectEqual(@as(i32, 3), try guestLen(3));
    try std.testing.expectEqual(@as(i32, std.math.maxInt(i32)), try guestLen(std.math.maxInt(i32)));
    try std.testing.expectError(error.WasmInputTooLarge, guestLen(@as(usize, std.math.maxInt(i32)) + 1));
    try std.testing.expectError(error.WasmInputTooLarge, guestLen(std.math.maxInt(u32)));
}

test "canonicalizeInput makes the input JSON independent of host id numbering" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Make = struct {
        fn input(src: []const ArtifactId, d1: DepsetId, d2: DepsetId) RuleInput {
            const S = struct {
                var fields1: [1]ir.ProviderField = undefined;
                var fields2: [2]ir.ProviderField = undefined;
                var providers: [2]ir.Provider = undefined;
                var deps: [1]DepProviders = undefined;
                var files: [2]DepsetFiles = undefined;
            };
            S.fields1 = .{.{ .key = "files", .value = .{ .depset = d1 } }};
            S.fields2 = .{ .{ .key = "name", .value = .{ .string = "x" } }, .{ .key = "runfiles", .value = .{ .depset = d2 } } };
            S.providers = .{ .{ .name = "A", .fields = &S.fields1 }, .{ .name = "B", .fields = &S.fields2 } };
            S.deps = .{.{ .label = "//d:d", .providers = &S.providers }};
            S.files = if (d1 < d2)
                .{ .{ .id = d1, .paths = &.{"d/one"} }, .{ .id = d2, .paths = &.{"d/two"} } }
            else
                .{ .{ .id = d2, .paths = &.{"d/two"} }, .{ .id = d1, .paths = &.{"d/one"} } };
            return .{
                .label = "//p:t",
                .package = "p",
                .name = "t",
                .rule = "r",
                .srcs = &.{ "a", "b" },
                .src_artifact_ids = src,
                .deps = &S.deps,
                .attrs = &.{},
                .depset_files = &S.files,
            };
        }
    };

    const first = try canonicalizeInput(arena, Make.input(&.{ 3, 4 }, 1, 2));
    const first_json = try first.input.toJsonAlloc(arena);
    const second = try canonicalizeInput(arena, Make.input(&.{ 90, 12 }, 40, 7));
    const second_json = try second.input.toJsonAlloc(arena);
    try std.testing.expectEqualStrings(first_json, second_json);
    try std.testing.expectEqualSlices(ArtifactId, &.{ 90, 12 }, second.ids.artifacts);
    try std.testing.expectEqualSlices(DepsetId, &.{ 40, 7 }, second.ids.depsets);

    var moved = Make.input(&.{ 3, 4 }, 1, 2);
    moved.srcs = &.{ "a", "c" };
    const moved_json = try (try canonicalizeInput(arena, moved)).input.toJsonAlloc(arena);
    try std.testing.expect(!std.mem.eql(u8, first_json, moved_json));
}

test "materializeGuestOutput translates canonical ids and rejects ids outside the input" {
    const gpa = std.testing.allocator;
    var depsets = DepsetStore.init(gpa);
    defer depsets.deinit();
    var artifacts = ArtifactRegistry.init(gpa);
    defer artifacts.deinit();
    _ = try artifacts.registerSource("junk", @import("../cas/digest.zig").Digest.fromBytes("j"), false);
    const src = try artifacts.registerSource("p/a", @import("../cas/digest.zig").Digest.fromBytes("a"), false);
    _ = try depsets.create(&.{0}, &.{});
    const dep = try depsets.create(&.{0}, &.{});
    const ids: GuestIds = .{ .artifacts = &.{src}, .depsets = &.{dep} };

    var out = try materializeGuestOutput(gpa,
        \\{"depsets":[{"direct":[0],"generated":[],"transitive":[0]}],"actions":[],"run_spec":null,
        \\ "providers":[{"name":"DefaultInfo","fields":[{"key":"files","value":{"type":"depset","value":0}}]}]}
    , &depsets, &artifacts, ids, null);
    defer out.deinit();
    const flat = try depsets.flatten(gpa, out.providers[0].getField("files").?.depset);
    defer gpa.free(flat);
    try std.testing.expectEqualSlices(ArtifactId, &.{ 0, src }, flat);

    try std.testing.expectError(error.InvalidRuleOutput, materializeGuestOutput(gpa,
        \\{"depsets":[{"direct":[1],"generated":[],"transitive":[]}],"actions":[],"run_spec":null,"providers":[]}
    , &depsets, &artifacts, ids, null));
    try std.testing.expectError(error.InvalidRuleOutput, materializeGuestOutput(gpa,
        \\{"depsets":[{"direct":[],"generated":[],"transitive":[1]}],"actions":[],"run_spec":null,"providers":[]}
    , &depsets, &artifacts, ids, null));
}
