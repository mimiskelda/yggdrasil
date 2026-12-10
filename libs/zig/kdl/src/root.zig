const std = @import("std");
const Allocator = std.mem.Allocator;

pub const ParseError = error{
    UnexpectedCharacter,
    UnexpectedEof,
    UnterminatedString,
    UnterminatedComment,
    InvalidEscape,
    InvalidNumber,
    InvalidIdentifier,
    ExpectedNodeName,
    ExpectedValue,
    ExpectedPropertyValue,
    UnexpectedClosingBrace,
    UnclosedChildrenBlock,
    DuplicateChildrenBlock,
    TrailingTokensAfterChildren,
    InvalidLineContinuation,
    InvalidSlashdash,
} || Allocator.Error;

pub const Value = union(enum) {
    string: []const u8,
    integer: i128,
    float: f64,
    boolean: bool,
    null,

    pub fn asString(self: Value) ?[]const u8 {
        return switch (self) {
            .string => |s| s,
            else => null,
        };
    }

    pub fn asInt(self: Value) ?i128 {
        return switch (self) {
            .integer => |n| n,
            else => null,
        };
    }

    pub fn asFloat(self: Value) ?f64 {
        return switch (self) {
            .float => |f| f,
            .integer => |n| @floatFromInt(n),
            else => null,
        };
    }

    pub fn asBool(self: Value) ?bool {
        return switch (self) {
            .boolean => |b| b,
            else => null,
        };
    }

    pub fn isNull(self: Value) bool {
        return self == .null;
    }

    pub fn eql(self: Value, other: Value) bool {
        if (std.meta.activeTag(self) != std.meta.activeTag(other)) return false;
        return switch (self) {
            .string => |a| std.mem.eql(u8, a, other.string),
            .integer => |a| a == other.integer,
            .float => |a| a == other.float or (std.math.isNan(a) and std.math.isNan(other.float)),
            .boolean => |a| a == other.boolean,
            .null => true,
        };
    }
};

pub const Span = struct {
    start: usize = 0,
    end: usize = 0,
};

pub const Property = struct {
    key: []const u8,
    value: Value,
    type_annotation: ?[]const u8 = null,
    span: Span = .{},
};

pub const Argument = struct {
    value: Value,
    type_annotation: ?[]const u8 = null,
    span: Span = .{},
};

pub const Node = struct {
    name: []const u8,
    type_annotation: ?[]const u8 = null,
    args: []const Value,
    typed_args: []const Argument = &.{},
    properties: []const Property,
    children: []const Node,
    span: Span = .{},
    name_span: Span = .{},
    children_span: ?Span = null,

    pub fn getProperty(self: Node, key: []const u8) ?Value {
        var it = std.mem.reverseIterator(self.properties);
        while (it.next()) |prop| {
            if (std.mem.eql(u8, prop.key, key)) return prop.value;
        }
        return null;
    }

    pub fn getStringProperty(self: Node, key: []const u8) ?[]const u8 {
        const value = self.getProperty(key) orelse return null;
        return value.asString();
    }

    pub fn findChild(self: Node, name: []const u8) ?Node {
        return findByName(self.children, name);
    }
};

pub const Document = struct {
    arena: std.heap.ArenaAllocator,
    nodes: []const Node,

    pub fn deinit(self: *Document) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn findNode(self: Document, name: []const u8) ?Node {
        return findByName(self.nodes, name);
    }
};

fn findByName(nodes: []const Node, name: []const u8) ?Node {
    for (nodes) |node| {
        if (std.mem.eql(u8, node.name, name)) return node;
    }
    return null;
}

pub const ErrorInfo = struct {
    offset: usize = 0,
};

pub const Location = struct {
    line: usize,
    column: usize,
    line_text: []const u8,
    line_offset: usize,
};

pub fn describe(err: ParseError) []const u8 {
    return switch (err) {
        error.UnexpectedCharacter => "unexpected character",
        error.UnexpectedEof => "unexpected end of file",
        error.UnterminatedString => "string is never closed",
        error.UnterminatedComment => "block comment is never closed",
        error.InvalidEscape => "invalid escape in string",
        error.InvalidNumber => "invalid number",
        error.InvalidIdentifier => "invalid identifier",
        error.ExpectedNodeName => "expected a node name",
        error.ExpectedValue => "expected a value",
        error.ExpectedPropertyValue => "expected a value after `=`",
        error.UnexpectedClosingBrace => "`}` closes no children block",
        error.UnclosedChildrenBlock => "children block `{` is never closed",
        error.DuplicateChildrenBlock => "node has a second children block",
        error.TrailingTokensAfterChildren => "node continues after its children block",
        error.InvalidLineContinuation => "`\\` must be followed by a line break",
        error.InvalidSlashdash => "`/-` comments out nothing",
        error.OutOfMemory => "out of memory",
    };
}

pub fn locate(source: []const u8, offset: usize) Location {
    const at = @min(offset, source.len);
    const line_start = if (std.mem.findScalarLast(u8, source[0..at], '\n')) |nl| nl + 1 else 0;
    const line_end = std.mem.findAnyPos(u8, source, at, "\r\n") orelse source.len;
    const column = (std.unicode.utf8CountCodepoints(source[line_start..at]) catch at - line_start) + 1;
    return .{
        .line = std.mem.countScalar(u8, source[0..line_start], '\n') + 1,
        .column = column,
        .line_text = std.mem.trimEnd(u8, source[line_start..line_end], "\r"),
        .line_offset = at - line_start,
    };
}

pub fn writeString(w: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    try w.writeByte('"');
    for (s) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        0...0x08, 0x0B...0x0C, 0x0E...0x1F, 0x7F => try w.print("\\u{{{x}}}", .{c}),
        else => try w.writeByte(c),
    };
    try w.writeByte('"');
}

pub fn parse(allocator: Allocator, source: []const u8) ParseError!Document {
    return parseReporting(allocator, source, null);
}

pub fn parseReporting(allocator: Allocator, source: []const u8, info: ?*ErrorInfo) ParseError!Document {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();

    const bom = "\xEF\xBB\xBF";
    const has_bom = std.mem.startsWith(u8, source, bom);
    var parser: Parser = .{
        .allocator = arena.allocator(),
        .source = if (has_bom) source[bom.len..] else source,
        .base = if (has_bom) bom.len else 0,
    };
    const nodes = parser.parseNodeList(.document) catch |err| {
        if (info) |i| i.offset = parser.base + (parser.fail_at orelse @min(parser.pos, parser.source.len));
        return err;
    };
    return .{ .arena = arena, .nodes = nodes };
}

const Parser = struct {
    allocator: Allocator,
    source: []const u8,
    base: usize = 0,
    pos: usize = 0,
    fail_at: ?usize = null,

    fn failAt(self: *Parser, at: usize, err: ParseError) ParseError {
        if (self.fail_at == null) self.fail_at = at;
        return err;
    }

    fn spanFrom(self: *const Parser, start: usize) Span {
        return .{ .start = self.base + start, .end = self.base + self.pos };
    }

    fn peek(self: *const Parser) ?u8 {
        return if (self.pos < self.source.len) self.source[self.pos] else null;
    }

    fn advance(self: *Parser) ?u8 {
        const c = self.peek() orelse return null;
        self.pos += 1;
        return c;
    }

    fn startsWith(self: *const Parser, prefix: []const u8) bool {
        return std.mem.startsWith(u8, self.source[self.pos..], prefix);
    }

    fn atString(self: *const Parser) bool {
        return self.startsWith("\"") or self.startsWith("#\"") or self.startsWith("##");
    }

    fn scanToken(self: *Parser) []const u8 {
        const start = self.pos;
        while (self.peek()) |c| : (self.pos += 1) {
            if (isDelimiter(c)) break;
        }
        return self.source[start..self.pos];
    }

    fn consumeNewline(self: *Parser) bool {
        if (self.startsWith("\r\n")) {
            self.pos += 2;
        } else if (self.peek() == '\n' or self.peek() == '\r') {
            self.pos += 1;
        } else return false;
        return true;
    }

    fn skipNodeSpace(self: *Parser) ParseError!void {
        while (self.peek()) |c| {
            if (isHorizontalSpace(c)) {
                self.pos += 1;
            } else if (self.startsWith("/*")) {
                try self.skipBlockComment();
            } else if (c == '\\') {
                self.pos += 1;
                try self.skipLineContinuation();
            } else break;
        }
    }

    fn skipLineContinuation(self: *Parser) ParseError!void {
        while (self.peek()) |c| {
            if (isHorizontalSpace(c)) {
                self.pos += 1;
            } else if (self.startsWith("/*")) {
                try self.skipBlockComment();
            } else if (self.startsWith("//")) {
                self.skipLineComment();
                _ = self.consumeNewline();
                return;
            } else if (self.consumeNewline()) {
                return;
            } else break;
        }
        return error.InvalidLineContinuation;
    }

    fn skipLineSpace(self: *Parser) ParseError!void {
        while (self.peek()) |c| {
            if (isHorizontalSpace(c) or isNewline(c) or c == ';') {
                self.pos += 1;
            } else if (self.startsWith("//")) {
                self.skipLineComment();
            } else if (self.startsWith("/*")) {
                try self.skipBlockComment();
            } else break;
        }
    }

    fn skipLineComment(self: *Parser) void {
        while (self.peek()) |c| : (self.pos += 1) {
            if (isNewline(c)) break;
        }
    }

    fn skipBlockComment(self: *Parser) ParseError!void {
        const start = self.pos;
        self.pos += "/*".len;
        var depth: usize = 1;
        while (depth > 0) {
            if (self.startsWith("/*")) {
                depth += 1;
                self.pos += 2;
            } else if (self.startsWith("*/")) {
                depth -= 1;
                self.pos += 2;
            } else if (self.advance() == null) {
                return self.failAt(start, error.UnterminatedComment);
            }
        }
    }

    fn parseNodeList(self: *Parser, scope: enum { document, children }) ParseError![]const Node {
        var nodes: std.ArrayList(Node) = .empty;
        while (true) {
            try self.skipLineSpace();
            const c = self.peek() orelse {
                if (scope == .children) return error.UnclosedChildrenBlock;
                break;
            };
            if (c == '}') {
                if (scope == .document) return error.UnexpectedClosingBrace;
                self.pos += 1;
                break;
            }
            if (self.startsWith("/-")) {
                self.pos += 2;
                try self.skipLineSpace();
                _ = try self.parseNode();
                continue;
            }
            try nodes.append(self.allocator, try self.parseNode());
        }
        return try nodes.toOwnedSlice(self.allocator);
    }

    fn parseTypeAnnotation(self: *Parser) ParseError!?[]const u8 {
        if (self.peek() != '(') return null;
        self.pos += 1;
        try self.skipNodeSpace();
        const type_name = try self.parseIdentifierOrString();
        try self.skipNodeSpace();
        if (self.advance() != ')') return error.UnexpectedCharacter;
        try self.skipNodeSpace();
        return type_name;
    }

    fn parseNode(self: *Parser) ParseError!Node {
        const start = self.pos;
        const type_annotation = try self.parseTypeAnnotation();
        const name_start = self.pos;
        var name = self.parseIdentifierOrString() catch |err| switch (err) {
            error.InvalidIdentifier, error.UnexpectedCharacter => return self.failAt(name_start, error.ExpectedNodeName),
            else => return self.failAt(name_start, err),
        };
        const name_span: Span = .{ .start = self.base + name_start, .end = self.base + self.pos };

        var args: std.ArrayList(Value) = .empty;
        var typed_args: std.ArrayList(Argument) = .empty;
        var props: std.ArrayList(Property) = .empty;
        var children: ?[]const Node = null;
        var children_span: ?Span = null;

        if (type_annotation == null and self.peek() == '=') {
            var prop = try self.parsePropertyValue(name);
            prop.span = self.spanFrom(start);
            try props.append(self.allocator, prop);
            name = "";
        }
        var end = self.pos;

        while (true) {
            try self.skipNodeSpace();
            const c = self.peek() orelse break;
            if (c == ';' or c == '}' or isNewline(c) or self.startsWith("//")) {
                break;
            }
            defer end = self.pos;
            if (self.startsWith("/-")) {
                self.pos += 2;
                try self.skipNodeSpace();
                const next = self.peek() orelse return error.InvalidSlashdash;
                const at = self.pos;
                if (next == '{') {
                    self.pos += 1;
                    _ = self.parseNodeList(.children) catch |err| return self.failAt(at, err);
                } else {
                    _ = self.parseEntry() catch |err| return self.failAt(at, err);
                }
                continue;
            }
            if (c == '{') {
                if (children != null) return error.DuplicateChildrenBlock;
                const open = self.pos;
                self.pos += 1;
                children = self.parseNodeList(.children) catch |err| return self.failAt(open, err);
                children_span = self.spanFrom(open);
                continue;
            }
            if (children != null) return error.TrailingTokensAfterChildren;

            const entry_start = self.pos;
            switch (self.parseEntry() catch |err| return self.failAt(entry_start, err)) {
                .arg => |parsed| {
                    var arg = parsed;
                    arg.span = self.spanFrom(entry_start);
                    try args.append(self.allocator, arg.value);
                    try typed_args.append(self.allocator, arg);
                },
                .prop => |parsed| {
                    var prop = parsed;
                    prop.span = self.spanFrom(entry_start);
                    try props.append(self.allocator, prop);
                },
            }
        }

        return .{
            .name = name,
            .type_annotation = type_annotation,
            .args = try args.toOwnedSlice(self.allocator),
            .typed_args = try typed_args.toOwnedSlice(self.allocator),
            .properties = try props.toOwnedSlice(self.allocator),
            .children = children orelse &.{},
            .span = .{ .start = self.base + start, .end = self.base + end },
            .name_span = name_span,
            .children_span = children_span,
        };
    }

    const Entry = union(enum) {
        arg: Argument,
        prop: Property,
    };

    fn parseEntry(self: *Parser) ParseError!Entry {
        if (self.peek() == '(') {
            const type_annotation = try self.parseTypeAnnotation();
            return .{ .arg = .{ .value = try self.parseValue(), .type_annotation = type_annotation } };
        }
        if (self.atString()) {
            const string = try self.parseString();
            if (self.peek() == '=') return .{ .prop = try self.parsePropertyValue(string) };
            return .{ .arg = .{ .value = .{ .string = string } } };
        }
        const start = self.pos;
        const word = self.scanToken();
        if (self.peek() == '=' and isBareIdentifier(word)) {
            return .{ .prop = try self.parsePropertyValue(try self.allocator.dupe(u8, word)) };
        }
        self.pos = start;
        return .{ .arg = .{ .value = try self.parseValue() } };
    }

    fn parsePropertyValue(self: *Parser, key: []const u8) ParseError!Property {
        self.pos += "=".len;
        const type_annotation = try self.parseTypeAnnotation();
        const value = self.parseValue() catch |err| switch (err) {
            error.ExpectedValue => return error.ExpectedPropertyValue,
            else => return err,
        };
        return .{ .key = key, .value = value, .type_annotation = type_annotation };
    }

    fn parseIdentifierOrString(self: *Parser) ParseError![]const u8 {
        if (self.peek() == null) return error.UnexpectedEof;
        if (self.atString()) return try self.parseString();
        const word = self.scanToken();
        if (!isBareIdentifier(word)) return error.InvalidIdentifier;
        return try self.allocator.dupe(u8, word);
    }

    fn parseValue(self: *Parser) ParseError!Value {
        if (self.atString()) return .{ .string = try self.parseString() };
        if (self.startsWith("r\"") or self.startsWith("r#")) {
            self.pos += 1;
            return .{ .string = try self.parseRawString() };
        }

        const token = self.scanToken();
        if (token.len == 0) return error.ExpectedValue;
        if (token[0] == '#') {
            const word = token[1..];
            if (keywordValue(word)) |value| return value;
            if (std.mem.eql(u8, word, "inf")) return .{ .float = std.math.inf(f64) };
            if (std.mem.eql(u8, word, "-inf")) return .{ .float = -std.math.inf(f64) };
            if (std.mem.eql(u8, word, "nan")) return .{ .float = std.math.nan(f64) };
            return error.UnexpectedCharacter;
        }
        if (keywordValue(token)) |value| return value;
        if (startsNumber(token)) return try parseNumber(token);
        return .{ .string = try self.allocator.dupe(u8, token) };
    }

    fn parseString(self: *Parser) ParseError![]const u8 {
        return if (self.peek() == '"') self.parseQuotedString() else self.parseRawString();
    }

    fn parseQuotedString(self: *Parser) ParseError![]const u8 {
        const quote = if (self.startsWith("\"\"\"")) "\"\"\"" else "\"";
        self.pos += quote.len;
        if (quote.len > 1) _ = self.consumeNewline();
        var out: std.ArrayList(u8) = .empty;
        while (!self.startsWith(quote)) {
            const c = self.advance() orelse return error.UnterminatedString;
            if (c == '\\') {
                try self.parseEscape(&out);
            } else {
                try out.append(self.allocator, c);
            }
        }
        self.pos += quote.len;
        return try out.toOwnedSlice(self.allocator);
    }

    fn parseEscape(self: *Parser, out: *std.ArrayList(u8)) ParseError!void {
        const byte: u8 = switch (self.advance() orelse return error.UnterminatedString) {
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            '\\' => '\\',
            '"' => '"',
            '/' => '/',
            'b' => 0x08,
            'f' => 0x0C,
            's' => ' ',
            'u' => return self.parseUnicodeEscape(out),
            ' ', '\t', '\r', '\n' => {
                while (self.peek()) |c| : (self.pos += 1) {
                    if (!isHorizontalSpace(c) and !isNewline(c)) break;
                }
                return;
            },
            else => return error.InvalidEscape,
        };
        try out.append(self.allocator, byte);
    }

    fn parseUnicodeEscape(self: *Parser, out: *std.ArrayList(u8)) ParseError!void {
        if (self.advance() != '{') return error.InvalidEscape;
        const close = std.mem.findScalarPos(u8, self.source, self.pos, '}') orelse return error.InvalidEscape;
        const hex = self.source[self.pos..close];
        self.pos = close + 1;
        if (hex.len == 0 or hex.len > 6) return error.InvalidEscape;
        const codepoint = std.fmt.parseInt(u21, hex, 16) catch return error.InvalidEscape;
        var utf8: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(codepoint, &utf8) catch return error.InvalidEscape;
        try out.appendSlice(self.allocator, utf8[0..len]);
    }

    fn parseRawString(self: *Parser) ParseError![]const u8 {
        const hashes_start = self.pos;
        while (self.peek() == '#') self.pos += 1;
        const hashes = self.source[hashes_start..self.pos];
        if (self.advance() != '"') return error.UnexpectedCharacter;

        const content_start = self.pos;
        var search = content_start;
        while (std.mem.findScalarPos(u8, self.source, search, '"')) |quote| : (search = quote + 1) {
            if (std.mem.startsWith(u8, self.source[quote + 1 ..], hashes)) {
                self.pos = quote + 1 + hashes.len;
                return try self.allocator.dupe(u8, self.source[content_start..quote]);
            }
        }
        return error.UnterminatedString;
    }
};

fn isHorizontalSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == 0x0B or c == 0x0C;
}

fn isNewline(c: u8) bool {
    return c == '\n' or c == '\r';
}

fn isDelimiter(c: u8) bool {
    return isHorizontalSpace(c) or isNewline(c) or std.mem.findScalar(u8, ";{}()=\"\\/", c) != null;
}

fn keywordValue(word: []const u8) ?Value {
    if (std.mem.eql(u8, word, "true")) return .{ .boolean = true };
    if (std.mem.eql(u8, word, "false")) return .{ .boolean = false };
    if (std.mem.eql(u8, word, "null")) return .null;
    return null;
}

fn startsNumber(token: []const u8) bool {
    const unsigned = if (token[0] == '+' or token[0] == '-') token[1..] else token;
    return unsigned.len > 0 and std.ascii.isDigit(unsigned[0]);
}

fn isBareIdentifier(word: []const u8) bool {
    if (word.len == 0 or word[0] == '#' or startsNumber(word)) return false;
    return keywordValue(word) == null;
}

fn parseNumber(token: []const u8) ParseError!Value {
    if (token[token.len - 1] == '_') return error.InvalidNumber;
    var buf: [128]u8 = undefined;
    if (token.len > buf.len) return error.InvalidNumber;
    var len: usize = 0;
    for (token) |c| {
        if (c == '_') continue;
        buf[len] = c;
        len += 1;
    }
    const digits = buf[0..len];

    const unsigned = if (digits[0] == '+' or digits[0] == '-') digits[1..] else digits;
    const radix_prefixed = unsigned.len >= 2 and unsigned[0] == '0' and
        std.mem.findScalar(u8, "xXoObB", unsigned[1]) != null;
    if (!radix_prefixed and std.mem.findAny(u8, unsigned, ".eE") != null) {
        return .{ .float = std.fmt.parseFloat(f64, digits) catch return error.InvalidNumber };
    }
    return .{ .integer = std.fmt.parseInt(i128, digits, 0) catch return error.InvalidNumber };
}

const testing = std.testing;

test "document structure: args, properties, children, comments and anonymous select branches" {
    const src =
        \\// Top-level comment
        \\package "sindri" version=1 enabled=true {
        \\    /* Nested /* block */ comment */
        \\    target "cli" opt=#false extra=null ratio=1.5 {
        \\        srcs "src/main.zig" "src/cli.zig"
        \\        select {
        \\            os="linux" "src/epoll.zig"
        \\            os="macos" arch="arm64" "src/kqueue.zig"
        \\            "quoted"="key" 1
        \\            default "src/fallback.zig"
        \\        }
        \\    }
        \\}
        \\empty_children {}
    ;
    var doc = try parse(testing.allocator, src);
    defer doc.deinit();

    try testing.expectEqual(2, doc.nodes.len);
    const pkg = doc.nodes[0];
    try testing.expectEqualStrings("package", pkg.name);
    try expectValues(&.{.{ .string = "sindri" }}, pkg.args);
    try testing.expectEqual(2, pkg.properties.len);
    try testing.expectEqual(@as(?i128, 1), pkg.getProperty("version").?.asInt());
    try testing.expectEqual(@as(?bool, true), pkg.getProperty("enabled").?.asBool());

    const target = pkg.findChild("target").?;
    try expectValues(&.{.{ .string = "cli" }}, target.args);
    try testing.expectEqual(@as(?bool, false), target.getProperty("opt").?.asBool());
    try testing.expect(target.getProperty("extra").?.isNull());
    try testing.expectEqual(@as(?f64, 1.5), target.getProperty("ratio").?.asFloat());
    try expectValues(&.{ .{ .string = "src/main.zig" }, .{ .string = "src/cli.zig" } }, target.findChild("srcs").?.args);

    const branches = target.findChild("select").?.children;
    try testing.expectEqual(4, branches.len);
    try testing.expectEqualStrings("", branches[0].name);
    try testing.expectEqualStrings("linux", branches[0].getStringProperty("os").?);
    try expectValues(&.{.{ .string = "src/epoll.zig" }}, branches[0].args);
    try testing.expectEqualStrings("", branches[1].name);
    try testing.expectEqualStrings("arm64", branches[1].getStringProperty("arch").?);
    try testing.expectEqualStrings("", branches[2].name);
    try testing.expectEqualStrings("key", branches[2].getStringProperty("quoted").?);
    try expectValues(&.{.{ .integer = 1 }}, branches[2].args);
    try testing.expectEqualStrings("default", branches[3].name);
    try testing.expectEqual(0, branches[3].properties.len);

    try testing.expectEqualStrings("empty_children", doc.nodes[1].name);
    try testing.expectEqual(0, doc.nodes[1].children.len);
}

test "trivia: slashdash, semicolons, line continuations, type annotations, BOM and CRLF" {
    const src = "\xEF\xBB\xBF" ++
        "/- skipped_node \"ignored\" { child 1 }\r\n" ++
        "/-\n  also_skipped\n" ++
        "(rule)node1 \"a\" /- \"skipped_arg\" /- key=\"skipped\" \\ // comment after continuation\r\n" ++
        "    \"b\" ( u32 )42 key=(str)\"val\" /- { skipped_child }; node2 \"c\"\r\n" ++
        "node3 /* inline */ 1 \\\n 2 { a; b } /- { dropped }\n" ++
        ";;\n";
    var doc = try parse(testing.allocator, src);
    defer doc.deinit();

    try testing.expectEqual(3, doc.nodes.len);
    const n1 = doc.nodes[0];
    try testing.expectEqualStrings("node1", n1.name);
    try testing.expectEqualStrings("rule", n1.type_annotation.?);
    try expectValues(&.{ .{ .string = "a" }, .{ .string = "b" }, .{ .integer = 42 } }, n1.args);
    try testing.expectEqual(n1.args.len, n1.typed_args.len);
    try testing.expectEqual(null, n1.typed_args[0].type_annotation);
    try testing.expectEqualStrings("u32", n1.typed_args[2].type_annotation.?);
    try testing.expectEqual(1, n1.properties.len);
    try testing.expectEqualStrings("val", n1.getStringProperty("key").?);
    try testing.expectEqualStrings("str", n1.properties[0].type_annotation.?);
    try testing.expectEqual(0, n1.children.len);

    try testing.expectEqualStrings("node2", doc.nodes[1].name);
    try expectValues(&.{.{ .string = "c" }}, doc.nodes[1].args);

    const n3 = doc.nodes[2];
    try expectValues(&.{ .{ .integer = 1 }, .{ .integer = 2 } }, n3.args);
    try testing.expectEqual(2, n3.children.len);
    try testing.expectEqualStrings("b", n3.children[1].name);
}

test "spans: nodes, entries and children blocks index the caller's source, BOM included" {
    const src = "\xEF\xBB\xBFtarget \"cli\" (t)\"a\" k=1 /- \"gone\" { deps \":x\" \\\n  \":y\" } // trailing\nnext;os=\"linux\" 2\n";
    var doc = try parse(testing.allocator, src);
    defer doc.deinit();

    const target = doc.nodes[0];
    try expectSpan("target \"cli\" (t)\"a\" k=1 /- \"gone\" { deps \":x\" \\\n  \":y\" }", src, target.span);
    try expectSpan("(t)\"a\"", src, target.typed_args[1].span);
    try expectSpan("k=1", src, target.properties[0].span);
    try expectSpan("{ deps \":x\" \\\n  \":y\" }", src, target.children_span.?);
    const deps = target.children[0];
    try expectSpan("deps \":x\" \\\n  \":y\"", src, deps.span);
    try expectSpan("deps", src, deps.name_span);
    try expectSpan("target", src, target.name_span);
    try expectSpan("\":y\"", src, deps.typed_args[1].span);
    try testing.expectEqual(null, deps.children_span);
    try expectSpan("next", src, doc.nodes[1].span);
    try expectSpan("os=\"linux\" 2", src, doc.nodes[2].span);
    try expectSpan("os=\"linux\"", src, doc.nodes[2].properties[0].span);
}

test "values: every scalar form parses to the expected value as an argument and as a property" {
    const cases = [_]struct { src: []const u8, want: Value }{
        .{ .src = "42", .want = .{ .integer = 42 } },
        .{ .src = "+7", .want = .{ .integer = 7 } },
        .{ .src = "-100", .want = .{ .integer = -100 } },
        .{ .src = "1_000_000", .want = .{ .integer = 1_000_000 } },
        .{ .src = "0xff", .want = .{ .integer = 255 } },
        .{ .src = "0XFF", .want = .{ .integer = 255 } },
        .{ .src = "0o755", .want = .{ .integer = 493 } },
        .{ .src = "0b1010_0101", .want = .{ .integer = 165 } },
        .{ .src = "-0x10", .want = .{ .integer = -16 } },
        .{ .src = "0x7fffffffffffffffffffffffffffffff", .want = .{ .integer = std.math.maxInt(i128) } },
        .{ .src = "-0x80000000000000000000000000000000", .want = .{ .integer = std.math.minInt(i128) } },
        .{ .src = "-170141183460469231731687303715884105728", .want = .{ .integer = std.math.minInt(i128) } },
        .{ .src = "3.25", .want = .{ .float = 3.25 } },
        .{ .src = "-2.5e3", .want = .{ .float = -2500 } },
        .{ .src = "1e10", .want = .{ .float = 1e10 } },
        .{ .src = "6.5E-1", .want = .{ .float = 0.65 } },
        .{ .src = "1_000.5", .want = .{ .float = 1000.5 } },
        .{ .src = "1__0.5", .want = .{ .float = 10.5 } },
        .{ .src = "1_.5e1_0", .want = .{ .float = 1.5e10 } },
        .{ .src = "#inf", .want = .{ .float = std.math.inf(f64) } },
        .{ .src = "#-inf", .want = .{ .float = -std.math.inf(f64) } },
        .{ .src = "#nan", .want = .{ .float = std.math.nan(f64) } },
        .{ .src = "#true", .want = .{ .boolean = true } },
        .{ .src = "true", .want = .{ .boolean = true } },
        .{ .src = "#false", .want = .{ .boolean = false } },
        .{ .src = "false", .want = .{ .boolean = false } },
        .{ .src = "#null", .want = .null },
        .{ .src = "null", .want = .null },
        .{ .src = "foo-bar.baz", .want = .{ .string = "foo-bar.baz" } },
        .{ .src = "a#b", .want = .{ .string = "a#b" } },
        .{ .src = "\"\"", .want = .{ .string = "" } },
        .{ .src =
        \\"\n\r\t\\\"\/\b\f\s"
        , .want = .{ .string = "\n\r\t\\\"/\x08\x0c " } },
        .{ .src =
        \\"\u{2603}\u{41}\u{10FFFF}"
        , .want = .{ .string = "\u{2603}A\u{10FFFF}" } },
        .{ .src = "\"a\\   \n\t  b\"", .want = .{ .string = "ab" } },
        .{ .src = "\"keeps ; { } = // chars\"", .want = .{ .string = "keeps ; { } = // chars" } },
        .{ .src =
        \\#"raw \n "q""#
        , .want = .{ .string = "raw \\n \"q\"" } },
        .{ .src =
        \\##"x "# y"##
        , .want = .{ .string = "x \"# y" } },
        .{ .src = "r\"legacy\"", .want = .{ .string = "legacy" } },
        .{ .src = "r#\"le\"gacy\"#", .want = .{ .string = "le\"gacy" } },
        .{ .src = "\"\"\"\nline 1\n  line 2\"\"\"", .want = .{ .string = "line 1\n  line 2" } },
        .{ .src = "\"\"\"\r\nl1\r\nl2 \\t\"\"\"", .want = .{ .string = "l1\r\nl2 \t" } },
    };
    for (cases) |case| {
        inline for (.{ "n ", "n key=", "n (t)", "n key=(t)" }) |prefix| {
            const src = try std.mem.concat(testing.allocator, u8, &.{ prefix, case.src, " ;" });
            defer testing.allocator.free(src);
            var doc = parse(testing.allocator, src) catch |err| {
                std.debug.print("source: {s}\n", .{src});
                return err;
            };
            defer doc.deinit();
            const node = doc.nodes[0];
            const got = if (node.args.len == 1) node.args[0] else node.getProperty("key").?;
            if (!got.eql(case.want)) {
                std.debug.print("source: {s}\nwant: {any}\ngot: {any}\n", .{ src, case.want, got });
                return error.TestExpectedEqual;
            }
        }
    }
}

test "errors: malformed documents fail with a specific error and leak nothing" {
    const cases = [_]struct { src: []const u8, err: ParseError }{
        .{ .src = "node \"unterminated", .err = error.UnterminatedString },
        .{ .src = "node #\"raw", .err = error.UnterminatedString },
        .{ .src = "node ##\"raw\"#", .err = error.UnterminatedString },
        .{ .src = "node \"\"\"multi\nline", .err = error.UnterminatedString },
        .{ .src = "node \"trailing escape\\", .err = error.UnterminatedString },
        .{ .src = "node /* unterminated", .err = error.UnterminatedComment },
        .{ .src = "/* outer /* inner */ still open", .err = error.UnterminatedComment },
        .{ .src = "node { child 1", .err = error.UnclosedChildrenBlock },
        .{ .src = "a { b { c }", .err = error.UnclosedChildrenBlock },
        .{ .src = "}", .err = error.UnexpectedClosingBrace },
        .{ .src = "a {}\n}", .err = error.UnexpectedClosingBrace },
        .{ .src = "node { a } { b }", .err = error.DuplicateChildrenBlock },
        .{ .src = "node { a } extra", .err = error.TrailingTokensAfterChildren },
        .{ .src = "node key=", .err = error.ExpectedPropertyValue },
        .{ .src = "node key= 1", .err = error.ExpectedPropertyValue },
        .{ .src = "node (t)", .err = error.ExpectedValue },
        .{ .src = "node \"bad\\q\"", .err = error.InvalidEscape },
        .{ .src = "node \"\\u41\"", .err = error.InvalidEscape },
        .{ .src = "node \"\\u{}\"", .err = error.InvalidEscape },
        .{ .src = "node \"\\u{0000041}\"", .err = error.InvalidEscape },
        .{ .src = "node \"\\u{110000}\"", .err = error.InvalidEscape },
        .{ .src = "node \"\\u{D800}\"", .err = error.InvalidEscape },
        .{ .src = "node \"\\u{zz}\"", .err = error.InvalidEscape },
        .{ .src = "node \"\\u{41", .err = error.InvalidEscape },
        .{ .src = "node 0xZZ", .err = error.InvalidNumber },
        .{ .src = "node 0x", .err = error.InvalidNumber },
        .{ .src = "node 0x+5", .err = error.InvalidNumber },
        .{ .src = "node 1_", .err = error.InvalidNumber },
        .{ .src = "node 1.2.3", .err = error.InvalidNumber },
        .{ .src = "node 12abc", .err = error.InvalidNumber },
        .{ .src = "node 170141183460469231731687303715884105728", .err = error.InvalidNumber },
        .{ .src = "node 0x80000000000000000000000000000000", .err = error.InvalidNumber },
        .{ .src = "node -0x80000000000000000000000000000001", .err = error.InvalidNumber },
        .{ .src = "node " ++ @as([129]u8, @splat('1')), .err = error.InvalidNumber },
        .{ .src = "123", .err = error.ExpectedNodeName },
        .{ .src = "true", .err = error.ExpectedNodeName },
        .{ .src = "-1node", .err = error.ExpectedNodeName },
        .{ .src = "#foo", .err = error.ExpectedNodeName },
        .{ .src = "(123)node", .err = error.InvalidIdentifier },
        .{ .src = "()node", .err = error.InvalidIdentifier },
        .{ .src = "(type node", .err = error.UnexpectedCharacter },
        .{ .src = "node #foo", .err = error.UnexpectedCharacter },
        .{ .src = "(t)", .err = error.UnexpectedEof },
        .{ .src = "/-", .err = error.UnexpectedEof },
        .{ .src = "node \\ x", .err = error.InvalidLineContinuation },
        .{ .src = "node \\", .err = error.InvalidLineContinuation },
        .{ .src = "node /-", .err = error.InvalidSlashdash },
    };
    for (cases) |case| {
        const got = parse(testing.allocator, case.src);
        if (got) |ok| {
            var doc = ok;
            doc.deinit();
            std.debug.print("source: {s}\nwant: {t}, got a document\n", .{ case.src, case.err });
            return error.TestExpectedError;
        } else |err| if (err != case.err) {
            std.debug.print("source: {s}\nwant: {t}, got: {t}\n", .{ case.src, case.err, err });
            return error.TestExpectedError;
        }
    }
}

test "parseReporting points at where a malformed document goes wrong" {
    const cases = [_]struct { src: []const u8, line: usize, column: usize, err: ParseError }{
        .{ .src = "a 1\nb {\n  c 1\n", .line = 2, .column = 3, .err = error.UnclosedChildrenBlock },
        .{ .src = "a {\n  b {\n  }\n", .line = 1, .column = 3, .err = error.UnclosedChildrenBlock },
        .{ .src = "a {}\n}\n", .line = 2, .column = 1, .err = error.UnexpectedClosingBrace },
        .{ .src = "a \"x\" 12abc", .line = 1, .column = 7, .err = error.InvalidNumber },
        .{ .src = "a\nb \"never closed\nc", .line = 2, .column = 3, .err = error.UnterminatedString },
        .{ .src = "a\n  /* open\n", .line = 2, .column = 3, .err = error.UnterminatedComment },
        .{ .src = "\xEF\xBB\xBFa\n123", .line = 2, .column = 1, .err = error.ExpectedNodeName },
        .{ .src = "\u{e9}t\u{e9} k=\"\\q\"", .line = 1, .column = 5, .err = error.InvalidEscape },
        .{ .src = "a\r\nb { c }\r\n}", .line = 3, .column = 1, .err = error.UnexpectedClosingBrace },
    };
    for (cases) |case| {
        var info: ErrorInfo = .{};
        try testing.expectError(case.err, parseReporting(testing.allocator, case.src, &info));
        const loc = locate(case.src, info.offset);
        if (loc.line != case.line or loc.column != case.column) {
            std.debug.print("source: {s}\nwant: {d}:{d}, got: {d}:{d}\n", .{ case.src, case.line, case.column, loc.line, loc.column });
            return error.TestExpectedEqual;
        }
    }
}

test "writeString quotes any string so that it parses back unchanged" {
    var all: [128]u8 = undefined;
    for (&all, 0..) |*b, i| b.* = @intCast(i);
    const inputs = [_][]const u8{ "", "plain", "say \"hi\" \\ there", "line\nbreak\r\ttab", &all, "caf\u{e9} \u{1f600}" };
    for (inputs) |input| {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try out.writer.writeAll("n ");
        try writeString(&out.writer, input);
        var doc = try parse(testing.allocator, out.written());
        defer doc.deinit();
        try testing.expectEqualStrings(input, doc.nodes[0].args[0].string);
    }
}

test "locate returns the line holding an offset, without its line ending" {
    const src = "first\r\nsecond line\nthird";
    const loc = locate(src, 10);
    try testing.expectEqual(@as(usize, 2), loc.line);
    try testing.expectEqual(@as(usize, 4), loc.column);
    try testing.expectEqualStrings("second line", loc.line_text);
    const end = locate(src, src.len + 5);
    try testing.expectEqual(@as(usize, 3), end.line);
    try testing.expectEqual(@as(usize, 6), end.column);
    try testing.expectEqualStrings("third", end.line_text);
}

test "accessors: lookups pick the right entry and typed getters reject other kinds" {
    var doc = try parse(testing.allocator,
        \\a k=1 k="two" n=3 { c 1; c 2; d }
        \\a "second"
    );
    defer doc.deinit();

    const a = doc.findNode("a").?;
    try testing.expectEqual(3, a.properties.len);
    try testing.expectEqualStrings("two", a.getStringProperty("k").?);
    try testing.expectEqual(null, a.getStringProperty("n"));
    try testing.expectEqual(null, a.getProperty("missing"));
    try expectValues(&.{.{ .integer = 1 }}, a.findChild("c").?.args);
    try testing.expectEqual(null, a.findChild("missing"));
    try testing.expectEqual(null, doc.findNode("missing"));

    const values = [_]Value{ .{ .string = "s" }, .{ .integer = 3 }, .{ .float = 0.5 }, .{ .boolean = true }, .null };
    for (values, 0..) |v, i| {
        try testing.expectEqual(i == 0, v.asString() != null);
        try testing.expectEqual(i == 1, v.asInt() != null);
        try testing.expectEqual(i == 1 or i == 2, v.asFloat() != null);
        try testing.expectEqual(i == 3, v.asBool() != null);
        try testing.expectEqual(i == 4, v.isNull());
        for (values, 0..) |w, j| try testing.expectEqual(i == j, v.eql(w));
    }
    try testing.expectEqual(@as(?f64, 3), values[1].asFloat());
    const nan: Value = .{ .float = std.math.nan(f64) };
    try testing.expect(nan.eql(nan));
    const heap_s = try testing.allocator.dupe(u8, "s");
    defer testing.allocator.free(heap_s);
    try testing.expect(values[0].eql(.{ .string = heap_s }));
    try testing.expect(!values[0].eql(.{ .string = "t" }));
}

const corpus = [_][]const u8{
    @embedFile("testdata/workspace.kdl"),
    @embedFile("testdata/root_build.kdl"),
    @embedFile("testdata/sindri_build.kdl"),
    @embedFile("testdata/regent_build.kdl"),
};

test "corpus: the repo's own WORKSPACE.kdl and BUILD.kdl files parse, own their memory and round-trip" {
    for (corpus) |text| {
        const scratch = try testing.allocator.dupe(u8, text);
        var doc = try parse(testing.allocator, scratch);
        defer doc.deinit();
        @memset(scratch, '!');
        testing.allocator.free(scratch);
        try expectRoundTrip(doc);
    }

    var ws = try parse(testing.allocator, corpus[0]);
    defer ws.deinit();
    try expectValues(&.{.{ .string = "hoddmimir" }}, ws.findNode("workspace").?.args);
    const rules = ws.findNode("visibility").?.children;
    try testing.expectEqual(5, rules.len);
    try testing.expectEqualStrings("", rules[0].getStringProperty("from").?);
    try testing.expectEqualStrings("stacks/**", rules[4].getStringProperty("from").?);
    try testing.expectEqualStrings("infra/**", rules[4].getStringProperty("to").?);
    try expectValues(&.{ .{ .string = "apps/**" }, .{ .string = "libs/**" } }, rules[4].args);

    var root = try parse(testing.allocator, corpus[1]);
    defer root.deinit();
    var scripts: ?Node = null;
    for (root.nodes) |n| {
        if (n.args.len == 1 and std.mem.eql(u8, n.args[0].asString().?, "test-scripts")) scripts = n;
    }
    try testing.expectEqual(12, scripts.?.findChild("srcs").?.args.len);

    var sindri = try parse(testing.allocator, corpus[2]);
    defer sindri.deinit();
    const srcs = sindri.findNode("zig_binary").?.findChild("srcs").?;
    try testing.expectEqual(2, srcs.args.len);
    try testing.expectEqual(6, srcs.findChild("glob").?.args.len);
    const fmt_check = sindri.nodes[sindri.nodes.len - 1];
    try expectValues(&.{.{ .boolean = true }}, fmt_check.findChild("check").?.args);
}

test "fuzz: truncated and mutated documents never crash or leak, and round-trip when they parse" {
    const seeds = corpus ++ [_][]const u8{
        \\(t)n (u8)1 -0x10 1.5e3 #nan #-inf "a\tb\u{1F600}" #"r"# k=(t)#null { "" os="x" 1; /- c }
    };
    var prng = std.Random.DefaultPrng.init(0x6b646c);
    const random = prng.random();
    const alphabet = "{}()\"#=;/\\*-_+.ex0123456789 \t\r\nr";
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);

    for (seeds) |seed| {
        var end: usize = 0;
        while (end <= seed.len) : (end += 13) try expectParseIsTotal(seed[0..end]);

        for (0..200) |_| {
            buf.clearRetainingCapacity();
            try buf.appendSlice(testing.allocator, seed);
            for (0..random.intRangeAtMost(usize, 1, 4)) |_| {
                const at = random.uintAtMost(usize, buf.items.len);
                const byte = if (random.boolean()) alphabet[random.uintLessThan(usize, alphabet.len)] else random.int(u8);
                switch (random.uintLessThan(u8, 3)) {
                    0 => try buf.insert(testing.allocator, at, byte),
                    1 => if (at < buf.items.len) {
                        _ = buf.orderedRemove(at);
                    },
                    else => if (at < buf.items.len) {
                        buf.items[at] = byte;
                    },
                }
            }
            try expectParseIsTotal(buf.items);
        }
    }
}

test "allocation failures surface as OutOfMemory without leaking" {
    for (corpus) |text| {
        try testing.checkAllAllocationFailures(testing.allocator, struct {
            fn run(allocator: Allocator, src: []const u8) !void {
                var doc = try parse(allocator, src);
                doc.deinit();
            }
        }.run, .{text});
    }
}

fn expectValues(want: []const Value, got: []const Value) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| {
        if (!w.eql(g)) {
            std.debug.print("want: {any}\ngot: {any}\n", .{ w, g });
            return error.TestExpectedEqual;
        }
    }
}

fn expectParseIsTotal(src: []const u8) !void {
    var doc = parse(testing.allocator, src) catch return;
    defer doc.deinit();
    expectRoundTrip(doc) catch |err| {
        std.debug.print("round-trip failed for source:\n{s}\n", .{src});
        return err;
    };
}

fn expectRoundTrip(doc: Document) !void {
    var first: std.Io.Writer.Allocating = .init(testing.allocator);
    defer first.deinit();
    try writeNodes(&first.writer, doc.nodes, 0);

    var reparsed = try parse(testing.allocator, first.written());
    defer reparsed.deinit();
    try expectNodesEqual(doc.nodes, reparsed.nodes);

    var second: std.Io.Writer.Allocating = .init(testing.allocator);
    defer second.deinit();
    try writeNodes(&second.writer, reparsed.nodes, 0);
    try testing.expectEqualStrings(first.written(), second.written());
}

fn expectNodesEqual(want: []const Node, got: []const Node) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| {
        try testing.expectEqualStrings(w.name, g.name);
        try expectAnnotation(w.type_annotation, g.type_annotation);
        try expectValues(w.args, g.args);
        try testing.expectEqual(w.typed_args.len, g.typed_args.len);
        for (w.typed_args, g.typed_args) |wa, ga| try expectAnnotation(wa.type_annotation, ga.type_annotation);
        try testing.expectEqual(w.properties.len, g.properties.len);
        for (w.properties, g.properties) |wp, gp| {
            try testing.expectEqualStrings(wp.key, gp.key);
            try expectValues(&.{wp.value}, &.{gp.value});
            try expectAnnotation(wp.type_annotation, gp.type_annotation);
        }
        try expectNodesEqual(w.children, g.children);
    }
}

fn expectSpan(want: []const u8, src: []const u8, span: Span) !void {
    try testing.expectEqualStrings(want, src[span.start..span.end]);
}

fn expectAnnotation(want: ?[]const u8, got: ?[]const u8) !void {
    try testing.expectEqual(want == null, got == null);
    if (want) |w| try testing.expectEqualStrings(w, got.?);
}

fn writeNodes(w: *std.Io.Writer, nodes: []const Node, depth: usize) std.Io.Writer.Error!void {
    for (nodes) |node| {
        try w.splatByteAll(' ', depth * 4);
        try writeAnnotation(w, node.type_annotation);
        try writeString(w, node.name);
        for (node.typed_args) |arg| {
            try w.writeByte(' ');
            try writeAnnotation(w, arg.type_annotation);
            try writeValue(w, arg.value);
        }
        for (node.properties) |prop| {
            try w.writeByte(' ');
            try writeString(w, prop.key);
            try w.writeByte('=');
            try writeAnnotation(w, prop.type_annotation);
            try writeValue(w, prop.value);
        }
        if (node.children.len > 0) {
            try w.writeAll(" {\n");
            try writeNodes(w, node.children, depth + 1);
            try w.splatByteAll(' ', depth * 4);
            try w.writeByte('}');
        }
        try w.writeByte('\n');
    }
}

fn writeAnnotation(w: *std.Io.Writer, annotation: ?[]const u8) std.Io.Writer.Error!void {
    const name = annotation orelse return;
    try w.writeByte('(');
    try writeString(w, name);
    try w.writeByte(')');
}

fn writeValue(w: *std.Io.Writer, value: Value) std.Io.Writer.Error!void {
    switch (value) {
        .string => |s| try writeString(w, s),
        .integer => |n| try w.print("{d}", .{n}),
        .float => |f| if (std.math.isNan(f))
            try w.writeAll("#nan")
        else if (std.math.isInf(f))
            try w.writeAll(if (f > 0) "#inf" else "#-inf")
        else
            try w.print("{e}", .{f}),
        .boolean => |b| try w.writeAll(if (b) "#true" else "#false"),
        .null => try w.writeAll("#null"),
    }
}

