const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Value = union(enum) {
    string: []const u8,
    boolean: bool,
    other: []const u8,
    array: []const Value,
    table: *Table,
};

pub const Table = struct {
    keys: std.ArrayList([]const u8) = .empty,
    values: std.ArrayList(Value) = .empty,

    pub fn get(self: *const Table, key: []const u8) ?Value {
        for (self.keys.items, self.values.items) |k, v| if (std.mem.eql(u8, k, key)) return v;
        return null;
    }
};

pub const Error = error{InvalidToml} || Allocator.Error;

pub fn parse(a: Allocator, source: []const u8) Error!*Table {
    var p: Parser = .{ .a = a, .src = source };
    if (std.mem.startsWith(u8, source, "\xEF\xBB\xBF")) p.i = 3;
    const root = try p.newTable(.header);
    var current = root;
    while (true) {
        p.skipSpace();
        if (p.i >= p.src.len) break;
        switch (p.src[p.i]) {
            '#', '\n', '\r' => {},
            '[' => current = try p.header(root),
            else => try p.keyValue(current),
        }
        try p.endOfLine();
    }
    return root;
}

const max_depth = 64;

const Kind = enum {
    implicit,
    header,
    dotted,
    frozen,
};

const Slot = struct { table: *const Table, index: usize };

const Parser = struct {
    a: Allocator,
    src: []const u8,
    i: usize = 0,
    depth: usize = 0,
    kinds: std.AutoHashMapUnmanaged(*const Table, Kind) = .empty,
    arrays_of_tables: std.AutoHashMapUnmanaged(Slot, std.ArrayList(Value)) = .empty,

    fn peek(p: *const Parser) ?u8 {
        return if (p.i < p.src.len) p.src[p.i] else null;
    }

    fn eat(p: *Parser, c: u8) bool {
        if (p.peek() != c) return false;
        p.i += 1;
        return true;
    }

    fn skipSpace(p: *Parser) void {
        while (p.peek()) |c| {
            if (c != ' ' and c != '\t') break;
            p.i += 1;
        }
    }

    fn skipComment(p: *Parser) void {
        if (p.peek() != '#') return;
        while (p.peek()) |c| {
            if (c == '\n' or (c == '\r' and p.i + 1 < p.src.len and p.src[p.i + 1] == '\n')) break;
            p.i += 1;
        }
    }

    fn eatNewline(p: *Parser) bool {
        if (p.eat('\n')) return true;
        if (std.mem.startsWith(u8, p.src[p.i..], "\r\n")) {
            p.i += 2;
            return true;
        }
        return false;
    }

    fn endOfLine(p: *Parser) Error!void {
        p.skipSpace();
        p.skipComment();
        if (p.i >= p.src.len or p.eatNewline()) return;
        return error.InvalidToml;
    }

    fn skipBlank(p: *Parser) void {
        while (true) {
            p.skipSpace();
            p.skipComment();
            if (!p.eatNewline()) return;
        }
    }

    fn enter(p: *Parser) Error!void {
        if (p.depth >= max_depth) return error.InvalidToml;
        p.depth += 1;
    }

    fn newTable(p: *Parser, kind: Kind) Error!*Table {
        const t = try p.a.create(Table);
        t.* = .{};
        try p.kinds.put(p.a, t, kind);
        return t;
    }

    fn kindOf(p: *const Parser, t: *const Table) Kind {
        return p.kinds.get(t) orelse .frozen;
    }

    fn put(p: *Parser, t: *Table, key: []const u8, v: Value) Error!void {
        try t.keys.append(p.a, key);
        try t.values.append(p.a, v);
    }

    fn addTable(p: *Parser, parent: *Table, key: []const u8, kind: Kind) Error!*Table {
        const t = try p.newTable(kind);
        try p.put(parent, key, .{ .table = t });
        return t;
    }

    fn header(p: *Parser, root: *Table) Error!*Table {
        p.i += 1;
        const of_tables = p.eat('[');
        p.skipSpace();
        const path = try p.dottedKey();
        p.skipSpace();
        if (!p.eat(']')) return error.InvalidToml;
        if (of_tables and !p.eat(']')) return error.InvalidToml;

        var t = root;
        for (path[0 .. path.len - 1]) |k| t = try p.descendHeader(t, k);
        const last = path[path.len - 1];
        if (of_tables) return p.appendTable(t, last);
        const index = indexOf(t, last) orelse return p.addTable(t, last, .header);
        switch (t.values.items[index]) {
            .table => |sub| {
                const kind = p.kinds.getPtr(sub) orelse return error.InvalidToml;
                if (kind.* != .implicit) return error.InvalidToml;
                kind.* = .header;
                return sub;
            },
            else => return error.InvalidToml,
        }
    }

    fn descendHeader(p: *Parser, t: *Table, key: []const u8) Error!*Table {
        const index = indexOf(t, key) orelse return p.addTable(t, key, .implicit);
        switch (t.values.items[index]) {
            .table => |sub| {
                if (p.kindOf(sub) == .frozen) return error.InvalidToml;
                return sub;
            },
            .array => {
                const list = p.arrays_of_tables.get(.{ .table = t, .index = index }) orelse return error.InvalidToml;
                return switch (list.items[list.items.len - 1]) {
                    .table => |sub| sub,
                    else => error.InvalidToml,
                };
            },
            else => return error.InvalidToml,
        }
    }

    fn appendTable(p: *Parser, t: *Table, key: []const u8) Error!*Table {
        const sub = try p.newTable(.header);
        if (indexOf(t, key)) |index| {
            const list = p.arrays_of_tables.getPtr(.{ .table = t, .index = index }) orelse return error.InvalidToml;
            try list.append(p.a, .{ .table = sub });
            t.values.items[index] = .{ .array = list.items };
        } else {
            var list: std.ArrayList(Value) = .empty;
            try list.append(p.a, .{ .table = sub });
            try p.put(t, key, .{ .array = list.items });
            try p.arrays_of_tables.put(p.a, .{ .table = t, .index = t.keys.items.len - 1 }, list);
        }
        return sub;
    }

    fn keyValue(p: *Parser, base: *Table) Error!void {
        const path = try p.dottedKey();
        p.skipSpace();
        if (!p.eat('=')) return error.InvalidToml;
        p.skipSpace();
        const v = try p.value();

        var t = base;
        for (path[0 .. path.len - 1]) |k| {
            if (indexOf(t, k)) |index| {
                t = switch (t.values.items[index]) {
                    .table => |sub| switch (p.kindOf(sub)) {
                        .dotted, .implicit => sub,
                        .header, .frozen => return error.InvalidToml,
                    },
                    else => return error.InvalidToml,
                };
            } else {
                t = try p.addTable(t, k, .dotted);
            }
        }
        const last = path[path.len - 1];
        if (indexOf(t, last) != null) return error.InvalidToml;
        try p.put(t, last, v);
    }

    fn dottedKey(p: *Parser) Error![]const []const u8 {
        var parts: std.ArrayList([]const u8) = .empty;
        while (true) {
            try parts.append(p.a, try p.simpleKey());
            p.skipSpace();
            if (!p.eat('.')) break;
            p.skipSpace();
        }
        return parts.items;
    }

    fn simpleKey(p: *Parser) Error![]const u8 {
        switch (p.peek() orelse return error.InvalidToml) {
            '"' => return p.basicString(),
            '\'' => return p.literalString(),
            else => {
                const start = p.i;
                while (p.peek()) |c| {
                    if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) break;
                    p.i += 1;
                }
                if (p.i == start) return error.InvalidToml;
                return p.a.dupe(u8, p.src[start..p.i]);
            },
        }
    }

    fn value(p: *Parser) Error!Value {
        const rest = p.src[p.i..];
        switch (p.peek() orelse return error.InvalidToml) {
            '"' => return .{ .string = if (std.mem.startsWith(u8, rest, "\"\"\"")) try p.multilineString('"') else try p.basicString() },
            '\'' => return .{ .string = if (std.mem.startsWith(u8, rest, "'''")) try p.multilineString('\'') else try p.literalString() },
            '[' => return p.arrayValue(),
            '{' => return p.inlineTable(),
            else => return p.scalar(),
        }
    }

    fn arrayValue(p: *Parser) Error!Value {
        try p.enter();
        defer p.depth -= 1;
        p.i += 1;
        var items: std.ArrayList(Value) = .empty;
        while (true) {
            p.skipBlank();
            if (p.eat(']')) break;
            try items.append(p.a, try p.value());
            p.skipBlank();
            if (p.eat(',')) continue;
            if (p.eat(']')) break;
            return error.InvalidToml;
        }
        return .{ .array = items.items };
    }

    fn inlineTable(p: *Parser) Error!Value {
        try p.enter();
        defer p.depth -= 1;
        p.i += 1;
        const t = try p.newTable(.dotted);
        p.skipBlank();
        if (!p.eat('}')) while (true) {
            try p.keyValue(t);
            p.skipBlank();
            if (p.eat('}')) break;
            if (!p.eat(',')) return error.InvalidToml;
            p.skipBlank();
            if (p.eat('}')) break;
        };
        try p.freeze(t);
        return .{ .table = t };
    }

    fn freeze(p: *Parser, t: *Table) Error!void {
        var stack: std.ArrayList(*Table) = .empty;
        try stack.append(p.a, t);
        while (stack.pop()) |next| {
            try p.kinds.put(p.a, next, .frozen);
            for (next.values.items) |v| switch (v) {
                .table => |sub| if (p.kindOf(sub) != .frozen) try stack.append(p.a, sub),
                else => {},
            };
        }
    }

    fn scalar(p: *Parser) Error!Value {
        const start = p.i;
        p.skipToken();
        const date = p.src[start..p.i];
        if (date.len == 10 and date[4] == '-' and date[7] == '-' and p.i + 3 < p.src.len and
            p.src[p.i] == ' ' and std.ascii.isDigit(p.src[p.i + 1]) and
            std.ascii.isDigit(p.src[p.i + 2]) and p.src[p.i + 3] == ':')
        {
            p.i += 1;
            p.skipToken();
        }
        const text = p.src[start..p.i];
        if (std.mem.eql(u8, text, "true")) return .{ .boolean = true };
        if (std.mem.eql(u8, text, "false")) return .{ .boolean = false };
        if (text.len == 0) return error.InvalidToml;
        for (text) |c| {
            if (!(std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "_+-.: ", c) != null)) return error.InvalidToml;
        }
        const unsigned = if (text[0] == '+' or text[0] == '-') text[1..] else text;
        const special = std.mem.eql(u8, unsigned, "inf") or std.mem.eql(u8, unsigned, "nan");
        if (!special and (unsigned.len == 0 or !std.ascii.isDigit(unsigned[0]))) return error.InvalidToml;
        return .{ .other = try p.a.dupe(u8, text) };
    }

    fn skipToken(p: *Parser) void {
        while (p.peek()) |c| {
            if (std.mem.indexOfScalar(u8, " \t\r\n,]}#", c) != null) break;
            p.i += 1;
        }
    }

    fn basicString(p: *Parser) Error![]const u8 {
        p.i += 1;
        var buf: std.ArrayList(u8) = .empty;
        while (true) {
            const c = p.peek() orelse return error.InvalidToml;
            switch (c) {
                '"' => {
                    p.i += 1;
                    return buf.items;
                },
                '\\' => try p.escape(&buf),
                '\n', '\r' => return error.InvalidToml,
                else => {
                    try buf.append(p.a, c);
                    p.i += 1;
                },
            }
        }
    }

    fn literalString(p: *Parser) Error![]const u8 {
        p.i += 1;
        const start = p.i;
        while (true) {
            const c = p.peek() orelse return error.InvalidToml;
            switch (c) {
                '\'' => {
                    p.i += 1;
                    return p.a.dupe(u8, p.src[start .. p.i - 1]);
                },
                '\n', '\r' => return error.InvalidToml,
                else => p.i += 1,
            }
        }
    }

    fn multilineString(p: *Parser, quote: u8) Error![]const u8 {
        p.i += 3;
        _ = p.eatNewline();
        var buf: std.ArrayList(u8) = .empty;
        while (true) {
            const c = p.peek() orelse return error.InvalidToml;
            if (c == quote) {
                var n: usize = 0;
                while (p.i + n < p.src.len and p.src[p.i + n] == quote) n += 1;
                if (n >= 3) {
                    if (n > 5) return error.InvalidToml;
                    try buf.appendNTimes(p.a, quote, n - 3);
                    p.i += n;
                    return buf.items;
                }
                try buf.appendNTimes(p.a, quote, n);
                p.i += n;
            } else if (c == '\\' and quote == '"') {
                var j = p.i + 1;
                while (j < p.src.len and (p.src[j] == ' ' or p.src[j] == '\t')) j += 1;
                if (j < p.src.len and (p.src[j] == '\n' or p.src[j] == '\r')) {
                    p.i = j;
                    while (true) {
                        p.skipSpace();
                        if (!p.eatNewline()) break;
                    }
                } else {
                    try p.escape(&buf);
                }
            } else if (c == '\r') {
                if (!p.eatNewline()) return error.InvalidToml;
                try buf.append(p.a, '\n');
            } else {
                try buf.append(p.a, c);
                p.i += 1;
            }
        }
    }

    fn escape(p: *Parser, buf: *std.ArrayList(u8)) Error!void {
        p.i += 1;
        const c = p.peek() orelse return error.InvalidToml;
        p.i += 1;
        const byte: u8 = switch (c) {
            'b' => 0x08,
            't' => '\t',
            'n' => '\n',
            'f' => 0x0c,
            'r' => '\r',
            'e' => 0x1b,
            '"' => '"',
            '\\' => '\\',
            'u', 'U' => {
                const len: usize = if (c == 'u') 4 else 8;
                if (p.i + len > p.src.len) return error.InvalidToml;
                var code: u32 = 0;
                for (p.src[p.i .. p.i + len]) |h| {
                    const digit = std.fmt.charToDigit(h, 16) catch return error.InvalidToml;
                    code = code * 16 + digit;
                }
                p.i += len;
                if (code > 0x10FFFF or (code >= 0xD800 and code <= 0xDFFF)) return error.InvalidToml;
                var utf8: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(@intCast(code), &utf8) catch return error.InvalidToml;
                try buf.appendSlice(p.a, utf8[0..n]);
                return;
            },
            else => return error.InvalidToml,
        };
        try buf.append(p.a, byte);
    }
};

fn indexOf(t: *const Table, key: []const u8) ?usize {
    for (t.keys.items, 0..) |k, i| if (std.mem.eql(u8, k, key)) return i;
    return null;
}

const testing = std.testing;

fn tableAt(t: *const Table, key: []const u8) !*Table {
    const v = t.get(key) orelse return error.TestMissingKey;
    return switch (v) {
        .table => |sub| sub,
        else => error.TestWrongType,
    };
}

fn arrayAt(t: *const Table, key: []const u8) ![]const Value {
    const v = t.get(key) orelse return error.TestMissingKey;
    return switch (v) {
        .array => |items| items,
        else => error.TestWrongType,
    };
}

fn stringAt(t: *const Table, key: []const u8) ![]const u8 {
    const v = t.get(key) orelse return error.TestMissingKey;
    return switch (v) {
        .string => |s| s,
        else => error.TestWrongType,
    };
}

fn expectString(expected: []const u8, v: Value) !void {
    switch (v) {
        .string => |s| try testing.expectEqualStrings(expected, s),
        else => return error.TestWrongType,
    }
}

fn expectKeys(expected: []const []const u8, t: *const Table) !void {
    try testing.expectEqual(expected.len, t.keys.items.len);
    for (expected, t.keys.items) |e, k| try testing.expectEqualStrings(e, k);
}

const cargo_manifest =
    \\# A workspace root that is also a package.
    \\[package]
    \\name = "demo"
    \\version = "0.1.0"
    \\edition = "2021"
    \\authors = ["A <a@example.com>", 'B']
    \\
    \\[lib]
    \\name = "demo_lib"
    \\crate-type = ["cdylib", "rlib"]
    \\
    \\[[bin]]
    \\name = "demo"
    \\path = "src/main.rs"
    \\
    \\[[bin]]
    \\name = "demo-tool"
    \\path = "src/bin/tool.rs"
    \\required-features = ["cli"]
    \\
    \\[dependencies]
    \\serde = { version = "1.0", features = ["derive"] }
    \\local = { path = "../local" }
    \\renamed = { package = "real-name", version = "2" }
    \\shared = { workspace = true }
    \\tokio.workspace = true
    \\anyhow = "1"
    \\
    \\[target.'cfg(unix)'.dependencies]
    \\libc = "0.2"
    \\
    \\[workspace]
    \\members = [
    \\    "crates/a",
    \\    "crates/b", # the second
    \\]
    \\
    \\[workspace.dependencies]
    \\shared = { path = "crates/shared" }
    \\
;

test "a realistic Cargo.toml" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const root = try parse(arena.allocator(), cargo_manifest);

    try expectKeys(&.{ "package", "lib", "bin", "dependencies", "target", "workspace" }, root);

    const package = try tableAt(root, "package");
    try testing.expectEqualStrings("demo", try stringAt(package, "name"));
    const authors = try arrayAt(package, "authors");
    try testing.expectEqual(2, authors.len);
    try expectString("B", authors[1]);

    const crate_type = try arrayAt(try tableAt(root, "lib"), "crate-type");
    try testing.expectEqual(2, crate_type.len);
    try expectString("cdylib", crate_type[0]);
    try expectString("rlib", crate_type[1]);

    const bins = try arrayAt(root, "bin");
    try testing.expectEqual(2, bins.len);
    try testing.expectEqualStrings("demo", try stringAt(bins[0].table, "name"));
    try testing.expectEqualStrings("src/bin/tool.rs", try stringAt(bins[1].table, "path"));
    try testing.expect(bins[0].table.get("required-features") == null);

    const deps = try tableAt(root, "dependencies");
    try expectKeys(&.{ "serde", "local", "renamed", "shared", "tokio", "anyhow" }, deps);
    const serde = try tableAt(deps, "serde");
    try testing.expectEqualStrings("1.0", try stringAt(serde, "version"));
    try expectString("derive", (try arrayAt(serde, "features"))[0]);
    try testing.expectEqualStrings("../local", try stringAt(try tableAt(deps, "local"), "path"));
    try testing.expectEqualStrings("real-name", try stringAt(try tableAt(deps, "renamed"), "package"));
    try testing.expectEqual(Value{ .boolean = true }, (try tableAt(deps, "shared")).get("workspace").?);
    try testing.expectEqual(Value{ .boolean = true }, (try tableAt(deps, "tokio")).get("workspace").?);
    try testing.expectEqualStrings("1", try stringAt(deps, "anyhow"));

    const unix = try tableAt(try tableAt(try tableAt(root, "target"), "cfg(unix)"), "dependencies");
    try testing.expectEqualStrings("0.2", try stringAt(unix, "libc"));

    const workspace = try tableAt(root, "workspace");
    const members = try arrayAt(workspace, "members");
    try testing.expectEqual(2, members.len);
    try expectString("crates/b", members[1]);
    const ws_deps = try tableAt(workspace, "dependencies");
    try testing.expectEqualStrings("crates/shared", try stringAt(try tableAt(ws_deps, "shared"), "path"));
}

test "CRLF line endings parse like LF" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const crlf = try std.mem.replaceOwned(u8, a, cargo_manifest, "\n", "\r\n");
    const root = try parse(a, crlf);
    try testing.expectEqual(2, (try arrayAt(root, "bin")).len);
    const members = try arrayAt(try tableAt(root, "workspace"), "members");
    try expectString("crates/b", members[1]);

    const ml = try parse(a, "s = \"\"\"\r\none\r\ntwo \\\r\n   three\"\"\"\r\n");
    try testing.expectEqualStrings("one\ntwo three", try stringAt(ml, "s"));
}

test "basic strings decode every escape" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const root = try parse(arena.allocator(),
        \\s = "q\" b\\ n\n t\t r\r b\b f\f"
        \\u = "\u00e9 \U0001F600"
        \\empty = ""
        \\hash = "not # a comment" # but this is
    );
    try testing.expectEqualStrings("q\" b\\ n\n t\t r\r b\x08 f\x0c", try stringAt(root, "s"));
    try testing.expectEqualStrings("é 😀", try stringAt(root, "u"));
    try testing.expectEqualStrings("", try stringAt(root, "empty"));
    try testing.expectEqualStrings("not # a comment", try stringAt(root, "hash"));
}

test "literal strings keep backslashes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const root = try parse(arena.allocator(),
        \\path = 'C:\Users\n'
        \\quoted = '"<\i\c*\s*>"'
    );
    try testing.expectEqualStrings("C:\\Users\\n", try stringAt(root, "path"));
    try testing.expectEqualStrings("\"<\\i\\c*\\s*>\"", try stringAt(root, "quoted"));
}

test "multi-line basic strings trim the first newline and escaped line endings" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const root = try parse(arena.allocator(),
        \\a = """
        \\Roses are red
        \\Violets are blue"""
        \\b = """\
        \\       The quick brown \
        \\
        \\
        \\       fox."""
        \\c = """Here are two quotes: "". Ends with one quote:""""
        \\d = """tab\there"""
        \\e = """line \
        \\  end"""
    );
    try testing.expectEqualStrings("Roses are red\nViolets are blue", try stringAt(root, "a"));
    try testing.expectEqualStrings("The quick brown fox.", try stringAt(root, "b"));
    try testing.expectEqualStrings("Here are two quotes: \"\". Ends with one quote:\"", try stringAt(root, "c"));
    try testing.expectEqualStrings("tab\there", try stringAt(root, "d"));
    try testing.expectEqualStrings("line end", try stringAt(root, "e"));

    const spaced = try parse(arena.allocator(), "s = \"\"\"a \\ \t \n  \n b\"\"\"");
    try testing.expectEqualStrings("a b", try stringAt(spaced, "s"));
    try testing.expectError(error.InvalidToml, parse(arena.allocator(), "s = \"\"\"a \\ b\"\"\""));
}

test "multi-line literal strings keep their content verbatim" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const root = try parse(arena.allocator(),
        \\regex = '''I [dw]on't need \d{2} apples'''
        \\lines = '''
        \\The first newline is
        \\trimmed in raw strings. \
        \\'''
        \\quotes = ''''That,' she said, 'is it.''''
    );
    try testing.expectEqualStrings("I [dw]on't need \\d{2} apples", try stringAt(root, "regex"));
    try testing.expectEqualStrings("The first newline is\ntrimmed in raw strings. \\\n", try stringAt(root, "lines"));
    try testing.expectEqualStrings("'That,' she said, 'is it.'", try stringAt(root, "quotes"));
}

test "quoted and dotted keys" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const root = try parse(arena.allocator(),
        \\"quoted key" = 1
        \\'literal.key' = 2
        \\a."b.c".d = 3
        \\a . x = 4
        \\"" = 5
        \\
        \\[t."with \" quote"]
        \\k = 6
    );
    try testing.expectEqualStrings("1", root.get("quoted key").?.other);
    try testing.expect(root.get("literal.key") != null);
    try testing.expect(root.get("literal") == null);
    const a = try tableAt(root, "a");
    try expectKeys(&.{ "b.c", "x" }, a);
    try testing.expectEqualStrings("3", (try tableAt(a, "b.c")).get("d").?.other);
    try testing.expectEqualStrings("5", root.get("").?.other);
    try testing.expectEqualStrings("6", (try tableAt(try tableAt(root, "t"), "with \" quote")).get("k").?.other);
}

test "numbers and date-times keep their source text" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const root = try parse(arena.allocator(),
        \\int = -1_000
        \\hex = 0xDEAD_beef
        \\float = 6.626e-34
        \\inf = -inf
        \\nan = nan
        \\odt = 1979-05-27 07:32:00Z
        \\ldt = 1979-05-27T00:32:00.999999-07:00
        \\date = 1979-05-27 # a comment
        \\time = 07:32:00
        \\flags = [true, false]
    );
    const cases = [_][2][]const u8{
        .{ "int", "-1_000" },
        .{ "hex", "0xDEAD_beef" },
        .{ "float", "6.626e-34" },
        .{ "inf", "-inf" },
        .{ "nan", "nan" },
        .{ "odt", "1979-05-27 07:32:00Z" },
        .{ "ldt", "1979-05-27T00:32:00.999999-07:00" },
        .{ "date", "1979-05-27" },
        .{ "time", "07:32:00" },
    };
    for (cases) |c| try testing.expectEqualStrings(c[1], root.get(c[0]).?.other);
    const flags = try arrayAt(root, "flags");
    try testing.expectEqual(Value{ .boolean = true }, flags[0]);
    try testing.expectEqual(Value{ .boolean = false }, flags[1]);
}

test "arrays span lines, nest and mix types" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const root = try parse(arena.allocator(),
        \\mixed = [ # comment after the bracket
        \\  1,
        \\
        \\  "two", # comment
        \\  [3, [4]],
        \\  { five = 5 },
        \\]
        \\empty = [
        \\]
        \\tight = ["a","b"]
    );
    const mixed = try arrayAt(root, "mixed");
    try testing.expectEqual(4, mixed.len);
    try testing.expectEqualStrings("1", mixed[0].other);
    try expectString("two", mixed[1]);
    try testing.expectEqualStrings("4", mixed[2].array[1].array[0].other);
    try testing.expectEqualStrings("5", mixed[3].table.get("five").?.other);
    try testing.expectEqual(0, (try arrayAt(root, "empty")).len);
    try testing.expectEqual(2, (try arrayAt(root, "tight")).len);
}

test "inline tables with dotted keys" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const root = try parse(arena.allocator(),
        \\t = { a = 1, b.c = "x", b.d = true, e = {} }
    );
    const t = try tableAt(root, "t");
    try expectKeys(&.{ "a", "b", "e" }, t);
    const b = try tableAt(t, "b");
    try testing.expectEqualStrings("x", try stringAt(b, "c"));
    try testing.expectEqual(Value{ .boolean = true }, b.get("d").?);
    try testing.expectEqual(0, (try tableAt(t, "e")).keys.items.len);
}

test "a header after an array of tables extends its last element" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const root = try parse(arena.allocator(),
        \\[[fruit]]
        \\name = "apple"
        \\[fruit.physical]
        \\color = "red"
        \\[[fruit.variety]]
        \\name = "red delicious"
        \\[[fruit]]
        \\name = "banana"
        \\[[fruit.variety]]
        \\name = "plantain"
    );
    const fruit = try arrayAt(root, "fruit");
    try testing.expectEqual(2, fruit.len);
    try testing.expectEqualStrings("red", try stringAt(try tableAt(fruit[0].table, "physical"), "color"));
    try testing.expectEqualStrings("red delicious", try stringAt((try arrayAt(fruit[0].table, "variety"))[0].table, "name"));
    try testing.expect(fruit[1].table.get("physical") == null);
    try testing.expectEqualStrings("plantain", try stringAt((try arrayAt(fruit[1].table, "variety"))[0].table, "name"));
}

test "tables may be defined after their subtables, and dotted tables extended by subtables" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const root = try parse(arena.allocator(),
        \\[x.y.z]
        \\a = 1
        \\[x]
        \\b = 2
        \\[fruit]
        \\apple.color = "red"
        \\[fruit.apple.texture]
        \\smooth = true
    );
    const x = try tableAt(root, "x");
    try expectKeys(&.{ "y", "b" }, x);
    const apple = try tableAt(try tableAt(root, "fruit"), "apple");
    try expectKeys(&.{ "color", "texture" }, apple);
}

test "invalid documents" {
    const cases = [_][]const u8{
        "s = \"unterminated",
        "s = \"split\nacross\"",
        "s = 'unterminated",
        "s = \"\"\"never closed",
        "s = '''never closed",
        "s = \"\"\"six\"\"\"\"\"\"",
        "s = \"bad \\x escape\"",
        "s = \"\\u12\"",
        "s = \"\\uD800\"",
        "s = \"\\U00110000\"",
        "a = 1\na = 2",
        "a = 1\na.b = 2",
        "a.b = 1\na.b = 2",
        "[t]\nk = 1\n[t]",
        "[a.b]\n[a.b]",
        "[t]\nk = 1\n[[t]]",
        "[[t]]\n[t]",
        "arr = []\n[[arr]]",
        "arr = [{}]\n[arr.x]",
        "key \"value\"",
        "key",
        "= 1",
        "a = ",
        "a = 1 2",
        "a = \"x\" garbage",
        "a = 1 # ok\nb = true false",
        "a = bare",
        "a = [1 2]",
        "a = [1,,2]",
        "a = [1",
        "a = {b = 1",
        "a = {b = 1 c = 2}",
        "a = {b = 1, b = 2}",
        "a = {b = 1}\na.c = 2",
        "a = {b = {}}\n[a.b]",
        "a = {}\n[a]",
        "[fruit]\napple.color = 'red'\n[fruit.apple]",
        "[a.b]\n[a]\nb.c = 1",
        "[]",
        "[a",
        "[[a]",
        "[a] x",
        "a = 1\r",
        "a = 1\rb = 2",
        "a.",
    };
    for (cases) |source| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        testing.expectError(error.InvalidToml, parse(arena.allocator(), source)) catch |err| {
            std.debug.print("accepted: {s}\n", .{source});
            return err;
        };
    }
}

test "nesting beyond the depth limit is rejected" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expect((try parse(a, try nested(a, max_depth))).get("a") != null);
    try testing.expectError(error.InvalidToml, parse(a, try nested(a, max_depth + 1)));
    var unclosed: std.ArrayList(u8) = .empty;
    try unclosed.appendSlice(a, "a = ");
    for (0..10_000) |_| try unclosed.appendSlice(a, "{ b = [");
    try testing.expectError(error.InvalidToml, parse(a, unclosed.items));
}

fn nested(a: Allocator, depth: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "a = ");
    try out.appendNTimes(a, '[', depth);
    try out.appendNTimes(a, ']', depth);
    return out.items;
}

test "every prefix and byte-corruption of a manifest parses or fails cleanly" {
    var buf: [cargo_manifest.len]u8 = undefined;
    for (0..cargo_manifest.len + 1) |len| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        _ = parse(arena.allocator(), cargo_manifest[0..len]) catch |err| try testing.expectEqual(error.InvalidToml, err);
    }
    for (0..cargo_manifest.len) |i| {
        for ("\"'[]{}=,.#\\\n\r") |c| {
            @memcpy(&buf, cargo_manifest);
            buf[i] = c;
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            _ = parse(arena.allocator(), &buf) catch |err| try testing.expectEqual(error.InvalidToml, err);
        }
    }
}
