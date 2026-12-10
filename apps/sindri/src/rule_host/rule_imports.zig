const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Reason = enum { import, embed_file, c_import, non_literal_import };

pub const Violation = struct {
    reason: Reason,
    target: []const u8,
    line: usize,
};

pub const Scan = union(enum) {
    helpers: []const []const u8,
    violation: Violation,
};

const library_modules = [_][]const u8{ "std", "builtin", "sindri_rule" };

pub fn isHelperName(name: []const u8) bool {
    if (name.len <= ".zig".len or !std.mem.endsWith(u8, name, ".zig")) return false;
    if (!std.ascii.isUpper(name[0])) return false;
    return std.mem.indexOfAny(u8, name, "/\\") == null;
}

fn isLibraryModule(name: []const u8) bool {
    for (library_modules) |m| if (std.mem.eql(u8, m, name)) return true;
    return false;
}

fn lineOf(source: []const u8, offset: usize) usize {
    return std.mem.count(u8, source[0..offset], "\n") + 1;
}

fn nextCode(tokenizer: *std.zig.Tokenizer) std.zig.Token {
    while (true) {
        const tok = tokenizer.next();
        switch (tok.tag) {
            .doc_comment, .container_doc_comment => continue,
            else => return tok,
        }
    }
}

pub fn scan(a: Allocator, source: [:0]const u8, allow_helpers: bool) Allocator.Error!Scan {
    var tokenizer = std.zig.Tokenizer.init(source);
    var helpers: std.ArrayList([]const u8) = .empty;
    while (true) {
        const tok = tokenizer.next();
        switch (tok.tag) {
            .eof => break,
            .builtin => {},
            else => continue,
        }
        const name = source[tok.loc.start..tok.loc.end];
        const line = lineOf(source, tok.loc.start);
        if (std.mem.eql(u8, name, "@embedFile")) return .{ .violation = .{ .reason = .embed_file, .target = "", .line = line } };
        if (std.mem.eql(u8, name, "@cImport")) return .{ .violation = .{ .reason = .c_import, .target = "", .line = line } };
        if (!std.mem.eql(u8, name, "@import")) continue;
        const open = nextCode(&tokenizer);
        const literal = nextCode(&tokenizer);
        const non_literal: Scan = .{ .violation = .{ .reason = .non_literal_import, .target = "", .line = line } };
        if (open.tag != .l_paren or literal.tag != .string_literal) return non_literal;
        const target = std.zig.string_literal.parseAlloc(a, source[literal.loc.start..literal.loc.end]) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return non_literal,
        };
        if (isLibraryModule(target)) continue;
        if (allow_helpers and isHelperName(target)) {
            for (helpers.items) |h| {
                if (std.mem.eql(u8, h, target)) break;
            } else try helpers.append(a, target);
            continue;
        }
        return .{ .violation = .{ .reason = .import, .target = target, .line = line } };
    }
    return .{ .helpers = helpers.items };
}

pub fn describe(a: Allocator, path: []const u8, v: Violation, allow_helpers: bool) Allocator.Error![]u8 {
    const allowed = if (allow_helpers)
        "a rule or overlay helper imports only std, builtin, sindri_rule and the overlay's uppercase helper modules"
    else
        "a rule imports only std, builtin and sindri_rule";
    return switch (v.reason) {
        .import => std.fmt.allocPrint(a, "{s}:{d}: rule imports \"{s}\"; {s}", .{ path, v.line, v.target, allowed }),
        .embed_file => std.fmt.allocPrint(a, "{s}:{d}: rule uses @embedFile; {s}, and embeds no files", .{ path, v.line, allowed }),
        .c_import => std.fmt.allocPrint(a, "{s}:{d}: rule uses @cImport; {s}", .{ path, v.line, allowed }),
        .non_literal_import => std.fmt.allocPrint(a, "{s}:{d}: rule has an @import without a string literal; {s}", .{ path, v.line, allowed }),
    };
}

const TestScan = struct {
    arena: std.heap.ArenaAllocator,

    fn init() TestScan {
        return .{ .arena = .init(std.testing.allocator) };
    }

    fn deinit(self: *TestScan) void {
        self.arena.deinit();
    }

    fn run(self: *TestScan, source: [:0]const u8, allow_helpers: bool) !Scan {
        return scan(self.arena.allocator(), source, allow_helpers);
    }
};

test "a rule may import std, builtin and sindri_rule" {
    var t = TestScan.init();
    defer t.deinit();
    const r = try t.run(
        \\const std = @import("std");
        \\const builtin = @import("builtin");
        \\const sr = @import("sindri_rule");
        \\pub fn rule() void {}
    , false);
    try std.testing.expectEqual(@as(usize, 0), r.helpers.len);
}

test "a rule importing a sibling rule is rejected with its line" {
    var t = TestScan.init();
    defer t.deinit();
    const r = try t.run("const std = @import(\"std\");\nconst g = @import(\"genrule.zig\");\n", false);
    try std.testing.expectEqual(Reason.import, r.violation.reason);
    try std.testing.expectEqualStrings("genrule.zig", r.violation.target);
    try std.testing.expectEqual(@as(usize, 2), r.violation.line);
}

test "a rule reaching into the library by path is rejected" {
    var t = TestScan.init();
    defer t.deinit();
    const r = try t.run("const b = @import(\"sindri-rule/src/bun.zig\");\n", true);
    try std.testing.expectEqualStrings("sindri-rule/src/bun.zig", r.violation.target);
}

test "@embedFile and @cImport are rejected" {
    var t = TestScan.init();
    defer t.deinit();
    try std.testing.expectEqual(Reason.embed_file, (try t.run("const x = @embedFile(\"genrule.zig\");\n", false)).violation.reason);
    try std.testing.expectEqual(Reason.c_import, (try t.run("const c = @cImport({});\n", false)).violation.reason);
}

test "an import that is not a string literal is rejected" {
    var t = TestScan.init();
    defer t.deinit();
    try std.testing.expectEqual(Reason.non_literal_import, (try t.run("const p = \"genrule.zig\";\nconst g = @import(p);\n", false)).violation.reason);
}

test "an escaped import path is decoded before it is checked" {
    var t = TestScan.init();
    defer t.deinit();
    const r = try t.run("const g = @import(\"gen\\x72ule.zig\");\n", false);
    try std.testing.expectEqualStrings("genrule.zig", r.violation.target);
}

test "imports inside strings and comments, zig fmt: off regions included, are not imports" {
    var t = TestScan.init();
    defer t.deinit();
    const r = try t.run(
        \\// zig fmt: off
        \\// const g = @import("genrule.zig");
        \\const text = "@import(\"genrule.zig\") @embedFile(\"x\")";
        \\const multi =
        \\    \\@import("genrule.zig")
        \\;
        \\// zig fmt: on
    , false);
    try std.testing.expectEqual(@as(usize, 0), r.helpers.len);
}

test "an import split by a doc comment is still seen" {
    var t = TestScan.init();
    defer t.deinit();
    const r = try t.run("const g = @import(\n/// doc\n\"genrule.zig\");\n", false);
    try std.testing.expectEqualStrings("genrule.zig", r.violation.target);
}

test "uppercase helper modules are allowed only where helpers are, and listed once" {
    var t = TestScan.init();
    defer t.deinit();
    const src = "const h = @import(\"Helper.zig\");\nconst i = @import(\"Helper.zig\");\nconst j = @import(\"Other.zig\");\n";
    const r = try t.run(src, true);
    try std.testing.expectEqual(@as(usize, 2), r.helpers.len);
    try std.testing.expectEqualStrings("Helper.zig", r.helpers[0]);
    try std.testing.expectEqualStrings("Other.zig", r.helpers[1]);
    try std.testing.expectEqualStrings("Helper.zig", (try t.run(src, false)).violation.target);
}

test "helper names are uppercase .zig files in the same directory" {
    try std.testing.expect(isHelperName("Helper.zig"));
    try std.testing.expect(!isHelperName("helper.zig"));
    try std.testing.expect(!isHelperName("Sub/Helper.zig"));
    try std.testing.expect(!isHelperName("Helper.zon"));
    try std.testing.expect(!isHelperName(".zig"));
}
