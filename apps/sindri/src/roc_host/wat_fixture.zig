const std = @import("std");
const Allocator = std.mem.Allocator;
const wasm_host = @import("wasm_host.zig");
const rule_protocol = @import("../loader/rule_protocol.zig");

fn appendWatBytes(out: *std.ArrayList(u8), allocator: Allocator, bytes: []const u8) !void {
    for (bytes) |b| {
        var buf: [3]u8 = undefined;
        _ = std.fmt.bufPrint(&buf, "\\{x:0>2}", .{b}) catch unreachable;
        try out.appendSlice(allocator, &buf);
    }
}

pub fn templateGuestWat(allocator: Allocator, template: []const u8) ![]u8 {
    if (template.len > 60 * 1024) return error.TemplateTooLarge;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator,
        \\(module
        \\  (import "sindri" "rule_error" (func $rule_error (param i32 i32)))
        \\  (import "wasi_snapshot_preview1" "random_get" (func $random_get (param i32 i32) (result i32)))
        \\  (memory (export "memory") 32)
        \\  (global $bump (mut i32) (i32.const 65536))
        \\  (data (i32.const 512) "\"type\":\"depset\",\"value\":")
        \\  (data (i32.const 4096) "
    );
    try appendWatBytes(&out, allocator, template);
    try out.appendSlice(allocator, "\")\n");
    try out.print(allocator, "  (global $tlen i32 (i32.const {d}))\n", .{template.len});
    try out.appendSlice(allocator,
        \\  (func (export "sindri_alloc") (param $len i32) (result i32)
        \\    (local $ptr i32)
        \\    (local.set $ptr (global.get $bump))
        \\    (global.set $bump (i32.add (local.get $ptr) (local.get $len)))
        \\    (local.get $ptr)
        \\  )
        \\  (func $mem_eq (param $a i32) (param $b i32) (param $len i32) (result i32)
        \\    (local $i i32)
        \\    (block $done
        \\      (loop $lp
        \\        (br_if $done (i32.ge_u (local.get $i) (local.get $len)))
        \\        (if (i32.ne (i32.load8_u (i32.add (local.get $a) (local.get $i)))
        \\                    (i32.load8_u (i32.add (local.get $b) (local.get $i))))
        \\          (then (return (i32.const 0))))
        \\        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        \\        (br $lp)))
        \\    (i32.const 1)
        \\  )
        \\  (func $copy (param $dst i32) (param $src i32) (param $len i32) (result i32)
        \\    (memory.copy (local.get $dst) (local.get $src) (local.get $len))
        \\    (i32.add (local.get $dst) (local.get $len))
        \\  )
        \\  (func $write_u64 (param $dst i32) (param $val i64) (result i32)
        \\    (local $len i32)
        \\    (local $i i32)
        \\    (if (i64.eq (local.get $val) (i64.const 0))
        \\      (then
        \\        (i32.store8 (local.get $dst) (i32.const 48))
        \\        (return (i32.add (local.get $dst) (i32.const 1)))))
        \\    (block $done
        \\      (loop $lp
        \\        (br_if $done (i64.eq (local.get $val) (i64.const 0)))
        \\        (i32.store8 (i32.add (i32.const 1024) (local.get $len))
        \\          (i32.add (i32.const 48) (i32.wrap_i64 (i64.rem_u (local.get $val) (i64.const 10)))))
        \\        (local.set $val (i64.div_u (local.get $val) (i64.const 10)))
        \\        (local.set $len (i32.add (local.get $len) (i32.const 1)))
        \\        (br $lp)))
        \\    (block $rdone
        \\      (loop $rev
        \\        (br_if $rdone (i32.ge_u (local.get $i) (local.get $len)))
        \\        (i32.store8 (i32.add (local.get $dst) (local.get $i))
        \\          (i32.load8_u (i32.add (i32.const 1024) (i32.sub (i32.sub (local.get $len) (i32.const 1)) (local.get $i)))))
        \\        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        \\        (br $rev)))
        \\    (i32.add (local.get $dst) (local.get $len))
        \\  )
        \\  (func $find (param $p i32) (param $end i32) (param $n i32) (param $nlen i32) (result i32)
        \\    (block $done
        \\      (loop $lp
        \\        (br_if $done (i32.gt_u (i32.add (local.get $p) (local.get $nlen)) (local.get $end)))
        \\        (if (call $mem_eq (local.get $p) (local.get $n) (local.get $nlen))
        \\          (then (return (i32.add (local.get $p) (local.get $nlen)))))
        \\        (local.set $p (i32.add (local.get $p) (i32.const 1)))
        \\        (br $lp)))
        \\    (i32.const 0)
        \\  )
        \\  (func $is_ws (param $ch i32) (result i32)
        \\    (i32.or (i32.or (i32.eq (local.get $ch) (i32.const 32)) (i32.eq (local.get $ch) (i32.const 9)))
        \\            (i32.or (i32.eq (local.get $ch) (i32.const 10)) (i32.eq (local.get $ch) (i32.const 13))))
        \\  )
        \\  (func $skip_ws (param $p i32) (param $end i32) (result i32)
        \\    (block $done
        \\      (loop $lp
        \\        (br_if $done (i32.ge_u (local.get $p) (local.get $end)))
        \\        (br_if $done (i32.eqz (call $is_ws (i32.load8_u (local.get $p)))))
        \\        (local.set $p (i32.add (local.get $p) (i32.const 1)))
        \\        (br $lp)))
        \\    (local.get $p)
        \\  )
        \\  (func $value_end (param $p i32) (param $end i32) (result i32)
        \\    (local $ch i32)
        \\    (local $depth i32)
        \\    (local $in_str i32)
        \\    (local.set $ch (i32.load8_u (local.get $p)))
        \\    (if (i32.eq (local.get $ch) (i32.const 34))
        \\      (then
        \\        (local.set $p (i32.add (local.get $p) (i32.const 1)))
        \\        (loop $s
        \\          (if (i32.ge_u (local.get $p) (local.get $end)) (then (return (local.get $end))))
        \\          (local.set $ch (i32.load8_u (local.get $p)))
        \\          (if (i32.eq (local.get $ch) (i32.const 92))
        \\            (then (local.set $p (i32.add (local.get $p) (i32.const 2))) (br $s)))
        \\          (if (i32.eq (local.get $ch) (i32.const 34))
        \\            (then (return (i32.add (local.get $p) (i32.const 1)))))
        \\          (local.set $p (i32.add (local.get $p) (i32.const 1)))
        \\          (br $s))))
        \\    (if (i32.or (i32.eq (local.get $ch) (i32.const 91)) (i32.eq (local.get $ch) (i32.const 123)))
        \\      (then
        \\        (loop $c
        \\          (if (i32.ge_u (local.get $p) (local.get $end)) (then (return (local.get $end))))
        \\          (local.set $ch (i32.load8_u (local.get $p)))
        \\          (if (local.get $in_str)
        \\            (then
        \\              (if (i32.eq (local.get $ch) (i32.const 92))
        \\                (then (local.set $p (i32.add (local.get $p) (i32.const 2))) (br $c)))
        \\              (if (i32.eq (local.get $ch) (i32.const 34)) (then (local.set $in_str (i32.const 0)))))
        \\            (else
        \\              (if (i32.eq (local.get $ch) (i32.const 34)) (then (local.set $in_str (i32.const 1))))
        \\              (if (i32.or (i32.eq (local.get $ch) (i32.const 91)) (i32.eq (local.get $ch) (i32.const 123)))
        \\                (then (local.set $depth (i32.add (local.get $depth) (i32.const 1)))))
        \\              (if (i32.or (i32.eq (local.get $ch) (i32.const 93)) (i32.eq (local.get $ch) (i32.const 125)))
        \\                (then
        \\                  (local.set $depth (i32.sub (local.get $depth) (i32.const 1)))
        \\                  (if (i32.eqz (local.get $depth)) (then (return (i32.add (local.get $p) (i32.const 1)))))))))
        \\          (local.set $p (i32.add (local.get $p) (i32.const 1)))
        \\          (br $c))))
        \\    (block $done
        \\      (loop $lp
        \\        (br_if $done (i32.ge_u (local.get $p) (local.get $end)))
        \\        (local.set $ch (i32.load8_u (local.get $p)))
        \\        (br_if $done (i32.or (i32.or (i32.eq (local.get $ch) (i32.const 44)) (i32.eq (local.get $ch) (i32.const 125)))
        \\                             (i32.or (i32.eq (local.get $ch) (i32.const 93)) (call $is_ws (local.get $ch)))))
        \\        (local.set $p (i32.add (local.get $p) (i32.const 1)))
        \\        (br $lp)))
        \\    (local.get $p)
        \\  )
        \\  (func (export "sindri_eval") (param $in i32) (param $in_len i32) (result i64)
        \\    (local $end i32) (local $t i32) (local $tend i32) (local $out i32) (local $ch i32)
        \\    (local $n i32) (local $q i32) (local $v i32) (local $ve i32) (local $p i32)
        \\    (local $first i32) (local $num i64) (local $d i32)
        \\    (local.set $end (i32.add (local.get $in) (local.get $in_len)))
        \\    (local.set $t (i32.const 4096))
        \\    (local.set $tend (i32.add (i32.const 4096) (global.get $tlen)))
        \\    (local.set $out (i32.const 1048576))
        \\    (block $tdone
        \\      (loop $tl
        \\        (br_if $tdone (i32.ge_u (local.get $t) (local.get $tend)))
        \\        (local.set $ch (i32.load8_u (local.get $t)))
        \\        (if (i32.or (i32.eq (local.get $ch) (i32.const 1)) (i32.eq (local.get $ch) (i32.const 4)))
        \\          (then
        \\            (local.set $n (i32.add (local.get $t) (i32.const 1)))
        \\            (local.set $q (local.get $n))
        \\            (block $nd
        \\              (loop $nl
        \\                (br_if $nd (i32.eq (i32.load8_u (local.get $q)) (i32.const 2)))
        \\                (local.set $q (i32.add (local.get $q) (i32.const 1)))
        \\                (br $nl)))
        \\            (local.set $t (i32.add (local.get $q) (i32.const 1)))
        \\            (local.set $v (call $find (local.get $in) (local.get $end) (local.get $n) (i32.sub (local.get $q) (local.get $n))))
        \\            (if (i32.eqz (local.get $v))
        \\              (then
        \\                (if (i32.eq (local.get $ch) (i32.const 1))
        \\                  (then
        \\                    (i32.store (local.get $out) (i32.const 0x6c6c756e))
        \\                    (local.set $out (i32.add (local.get $out) (i32.const 4)))))
        \\                (br $tl)))
        \\            (local.set $v (call $skip_ws (local.get $v) (local.get $end)))
        \\            (local.set $ve (call $value_end (local.get $v) (local.get $end)))
        \\            (if (i32.and (i32.eq (local.get $ch) (i32.const 4)) (i32.eq (i32.load8_u (local.get $v)) (i32.const 34)))
        \\              (then (local.set $out (call $copy (local.get $out) (i32.add (local.get $v) (i32.const 1))
        \\                                               (i32.sub (i32.sub (local.get $ve) (local.get $v)) (i32.const 2)))))
        \\              (else (local.set $out (call $copy (local.get $out) (local.get $v) (i32.sub (local.get $ve) (local.get $v))))))
        \\            (br $tl)))
        \\        (if (i32.eq (local.get $ch) (i32.const 3))
        \\          (then
        \\            (local.set $p (local.get $in))
        \\            (local.set $first (i32.const 1))
        \\            (block $dd
        \\              (loop $dl
        \\                (local.set $v (call $find (local.get $p) (local.get $end) (i32.const 512) (i32.const 24)))
        \\                (br_if $dd (i32.eqz (local.get $v)))
        \\                (local.set $num (i64.const 0))
        \\                (block $numd
        \\                  (loop $numl
        \\                    (br_if $numd (i32.ge_u (local.get $v) (local.get $end)))
        \\                    (local.set $d (i32.sub (i32.load8_u (local.get $v)) (i32.const 48)))
        \\                    (br_if $numd (i32.gt_u (local.get $d) (i32.const 9)))
        \\                    (local.set $num (i64.add (i64.mul (local.get $num) (i64.const 10)) (i64.extend_i32_u (local.get $d))))
        \\                    (local.set $v (i32.add (local.get $v) (i32.const 1)))
        \\                    (br $numl)))
        \\                (local.set $p (local.get $v))
        \\                (if (i32.eqz (local.get $first))
        \\                  (then
        \\                    (i32.store8 (local.get $out) (i32.const 44))
        \\                    (local.set $out (i32.add (local.get $out) (i32.const 1)))))
        \\                (local.set $first (i32.const 0))
        \\                (local.set $out (call $write_u64 (local.get $out) (local.get $num)))
        \\                (br $dl)))
        \\            (local.set $t (i32.add (local.get $t) (i32.const 1)))
        \\            (br $tl)))
        \\        (i32.store8 (local.get $out) (local.get $ch))
        \\        (local.set $out (i32.add (local.get $out) (i32.const 1)))
        \\        (local.set $t (i32.add (local.get $t) (i32.const 1)))
        \\        (br $tl)))
        \\    (i64.or (i64.shl (i64.const 1048576) (i64.const 32))
        \\            (i64.extend_i32_u (i32.sub (local.get $out) (i32.const 1048576))))
        \\  )
        \\)
        \\
    );
    return out.toOwnedSlice(allocator);
}

pub fn templateGuestWasm(allocator: Allocator, template: []const u8) ![]u8 {
    const wat = try templateGuestWat(allocator, template);
    defer allocator.free(wat);
    return wasm_host.wat2wasm(allocator, wat);
}

pub fn ruleErrorGuestWasm(allocator: Allocator, message: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try out.appendSlice(allocator,
        \\(module
        \\  (import "sindri" "rule_error" (func $rule_error (param i32 i32)))
        \\  (import "wasi_snapshot_preview1" "random_get" (func $random_get (param i32 i32) (result i32)))
        \\  (memory (export "memory") 2)
        \\  (global $bump (mut i32) (i32.const 65536))
        \\  (data (i32.const 16) "
    );
    try appendWatBytes(&out, allocator, message);
    try out.appendSlice(allocator, "\")\n");
    try out.appendSlice(allocator,
        \\  (func (export "sindri_alloc") (param $len i32) (result i32)
        \\    (local $ptr i32)
        \\    (local.set $ptr (global.get $bump))
        \\    (global.set $bump (i32.add (local.get $ptr) (local.get $len)))
        \\    (local.get $ptr)
        \\  )
        \\  (func (export "sindri_eval") (param $in i32) (param $in_len i32) (result i64)
        \\
    );
    try out.print(allocator, "    (call $rule_error (i32.const 16) (i32.const {d}))\n", .{message.len});
    try out.appendSlice(allocator,
        \\    (unreachable)
        \\  )
        \\)
        \\
    );
    return wasm_host.wat2wasm(allocator, out.items);
}

pub fn pluginReplyWasm(allocator: Allocator, reply: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try out.appendSlice(allocator,
        \\(module
        \\  (memory (export "memory") 2)
        \\  (global $bump (mut i32) (i32.const 65536))
        \\  (data (i32.const 16) "
    );
    try appendWatBytes(&out, allocator, reply);
    try out.appendSlice(allocator, "\")\n");
    try out.appendSlice(allocator,
        \\  (func (export "sindri_alloc") (param $len i32) (result i32)
        \\    (local $ptr i32)
        \\    (local.set $ptr (global.get $bump))
        \\    (global.set $bump (i32.add (local.get $ptr) (local.get $len)))
        \\    (local.get $ptr)
        \\  )
        \\  (func (export "sindri_plugin") (param $in i32) (param $in_len i32) (result i64)
        \\
    );
    try out.print(allocator, "    (i64.const {d})\n", .{(@as(u64, 16) << 32) | reply.len});
    try out.appendSlice(allocator,
        \\  )
        \\)
        \\
    );
    return wasm_host.wat2wasm(allocator, out.items);
}

pub const TemplateCompiler = struct {
    compiles: usize = 0,

    pub fn compiler(self: *TemplateCompiler) @import("rule_cache.zig").RuleCompiler {
        return .{ .ctx = self, .compileFn = compile };
    }

    fn compile(ctx: *anyopaque, io: std.Io, allocator: Allocator, roc_source_path: []const u8) anyerror![]u8 {
        const self: *TemplateCompiler = @ptrCast(@alignCast(ctx));
        _ = @atomicRmw(usize, &self.compiles, .Add, 1, .monotonic);
        const src = try std.Io.Dir.cwd().readFileAlloc(io, roc_source_path, allocator, .limited(1024 * 1024));
        defer allocator.free(src);
        const trimmed = std.mem.trimEnd(u8, withoutDeclaration(src), "\r\n");
        if (std.mem.startsWith(u8, trimmed, "crash ")) {
            return ruleErrorGuestWasm(allocator, trimmed["crash ".len..]);
        }
        return templateGuestWasm(allocator, trimmed);
    }
};

fn withoutDeclaration(src: []const u8) []const u8 {
    if (!std.mem.startsWith(u8, src, "declared_providers ") and !std.mem.startsWith(u8, src, "pub const declared_providers ")) return src;
    const nl = std.mem.findScalar(u8, src, '\n') orelse return "";
    return src[nl + 1 ..];
}

pub fn declared(comptime providers: []const u8, comptime template: []const u8) []const u8 {
    return "declared_providers = [" ++ providers ++ "]\n" ++ template;
}

pub fn zigDeclared(comptime providers: []const u8, comptime template: []const u8) []const u8 {
    return "pub const declared_providers = .{" ++ providers ++ "};\n" ++ template;
}

pub const zig_protocol_source = std.fmt.comptimePrint("pub const protocol_version = {d};\n", .{rule_protocol.supported.max});

pub fn withMatchingDeclaration(allocator: Allocator, template: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "declared_providers = [");
    const marker = "{\"name\":\"";
    var rest = template;
    var first = true;
    while (std.mem.find(u8, rest, marker)) |at| {
        rest = rest[at + marker.len ..];
        const end = std.mem.findScalar(u8, rest, '"') orelse break;
        try out.print(allocator, "{s}\"{s}\"", .{ if (first) "" else ", ", rest[0..end] });
        first = false;
    }
    try out.appendSlice(allocator, "]\n");
    try out.appendSlice(allocator, template);
    return out.toOwnedSlice(allocator);
}

pub const genrule_template =
    "{\"depsets\":[{\"direct\":\x01\"src_artifact_ids\":\x02,\"generated\":[],\"transitive\":[\x03]}," ++
    "{\"direct\":[],\"generated\":[\"\x04\"package\":\x02/\x04\"outs\":\x02\"],\"transitive\":[]}]," ++
    "\"actions\":[{\"argv\":[\"/bin/sh\",\"-c\",\x01\"cmd\":\x02],\"env\":[{\"key\":\"PATH\",\"value\":\"/usr/bin:/bin\"}]," ++
    "\"input_depset\":0,\"outputs\":[\"\x04\"package\":\x02/\x04\"outs\":\x02\"],\"platform_properties\":[]}]," ++
    "\"run_spec\":null,\"providers\":[{\"name\":\"DefaultInfo\",\"fields\":[{\"key\":\"files\",\"value\":{\"type\":\"depset\",\"value\":1}}]}]}";

pub const stack_run_template =
    "{\"depsets\":[{\"direct\":\x01\"src_artifact_ids\":\x02,\"generated\":[],\"transitive\":[\x03]}],\"actions\":[]," ++
    "\"run_spec\":{\"entrypoint\":\x01\"entrypoint\":\x02,\"pass_through_env\":\x01\"pass_through_env\":\x02,\"input_depset\":0}," ++
    "\"providers\":[{\"name\":\"DefaultInfo\",\"fields\":[{\"key\":\"files\",\"value\":{\"type\":\"depset\",\"value\":0}}]}]}";

pub fn writeRuleProtocol(io: std.Io, dir: std.Io.Dir, rules_dir: []const u8) !void {
    try dir.createDirPath(io, rules_dir);
    var sub = try dir.openDir(io, rules_dir, .{});
    defer sub.close(io);
    try sub.createDirPath(io, "platform");
    try sub.writeFile(io, .{ .sub_path = "platform/Rule.roc", .data = rule_protocol_source });
}

pub const rule_protocol_source = std.fmt.comptimePrint("Rule :: [].{{\n\tprotocol_version : U32\n\tprotocol_version = {d}\n}}\n", .{rule_protocol.supported.max});

pub fn writeStubRules(io: std.Io, dir: std.Io.Dir, rules_dir: []const u8) !void {
    try writeRuleProtocol(io, dir, rules_dir);
    var sub = try dir.openDir(io, rules_dir, .{});
    defer sub.close(io);
    try sub.writeFile(io, .{ .sub_path = "genrule.roc", .data = comptime declared("\"DefaultInfo\"", genrule_template) });
    try sub.writeFile(io, .{ .sub_path = "stack_run.roc", .data = comptime declared("\"DefaultInfo\"", stack_run_template) });
}
