const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Provider = struct {
    host: []const u8,
    namespace: []const u8,
    type: []const u8,
    version: []const u8,
    zh: []const []const u8,
    h1: []const []const u8,
};

pub const Error = error{ InvalidInput, OutOfMemory };

pub fn parse(a: Allocator, path: []const u8, src: []const u8, message: *[]const u8) Error![]const Provider {
    var p: Parser = .{ .a = a, .path = path, .src = src, .message = message };
    var providers: std.ArrayList(Provider) = .empty;
    var addresses: std.ArrayList([]const u8) = .empty;
    while (true) {
        const t = try p.next();
        switch (t.tag) {
            .newline => {},
            .eof => return providers.items,
            .ident => if (std.mem.eql(u8, t.text, "provider")) {
                const label = try p.next();
                if (label.tag != .string) return p.fail(label.line, "expected the provider address after provider", .{});
                for (addresses.items) |seen| {
                    if (std.mem.eql(u8, seen, label.text)) return p.fail(label.line, "provider \"{s}\" is locked twice", .{label.text});
                }
                try addresses.append(a, label.text);
                try providers.append(a, try p.provider(label));
            } else try p.skipStatement(t),
            else => return p.fail(t.line, "expected a provider block, found {s}", .{describe(t)}),
        }
    }
}

pub fn safeComponent(s: []const u8) bool {
    if (s.len == 0 or std.mem.eql(u8, s, ".") or std.mem.eql(u8, s, "..")) return false;
    for (s) |c| {
        if (c == '/' or c == '\\' or c < 0x20 or c == 0x7f) return false;
    }
    return true;
}

pub fn isHex64(s: []const u8) bool {
    if (s.len != 64) return false;
    for (s) |c| {
        if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    }
    return true;
}

const Tag = enum { ident, string, lbrace, rbrace, lbracket, rbracket, equals, comma, newline, other, eof };

const Token = struct {
    tag: Tag,
    text: []const u8 = "",
    line: usize,
};

fn describe(t: Token) []const u8 {
    return switch (t.tag) {
        .ident => "an identifier",
        .string => "a string",
        .lbrace => "\"{\"",
        .rbrace => "\"}\"",
        .lbracket => "\"[\"",
        .rbracket => "\"]\"",
        .equals => "\"=\"",
        .comma => "\",\"",
        .newline => "the end of the line",
        .other => "an unexpected character",
        .eof => "the end of the file",
    };
}

const Parser = struct {
    a: Allocator,
    path: []const u8,
    src: []const u8,
    message: *[]const u8,
    pos: usize = 0,
    line: usize = 1,
    peeked: ?Token = null,

    fn fail(self: *Parser, line: usize, comptime fmt: []const u8, args: anytype) Error {
        self.message.* = try std.fmt.allocPrint(self.a, "{s}:{d}: " ++ fmt, .{ self.path, line } ++ args);
        return error.InvalidInput;
    }

    fn peek(self: *Parser) Error!Token {
        if (self.peeked == null) self.peeked = try self.lex();
        return self.peeked.?;
    }

    fn next(self: *Parser) Error!Token {
        if (self.peeked) |t| {
            self.peeked = null;
            return t;
        }
        return self.lex();
    }

    fn at(self: *Parser, offset: usize) u8 {
        const i = self.pos + offset;
        return if (i < self.src.len) self.src[i] else 0;
    }

    fn single(self: *Parser, tag: Tag) Token {
        const t: Token = .{ .tag = tag, .text = self.src[self.pos .. self.pos + 1], .line = self.line };
        self.pos += 1;
        if (tag == .newline) self.line += 1;
        return t;
    }

    fn lex(self: *Parser) Error!Token {
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            switch (c) {
                ' ', '\t', '\r' => self.pos += 1,
                '#' => self.skipLineComment(),
                '/' => if (self.at(1) == '/') {
                    self.skipLineComment();
                } else if (self.at(1) == '*') {
                    const start = self.line;
                    self.pos += 2;
                    while (true) {
                        if (self.pos >= self.src.len) return self.fail(start, "unterminated /* comment", .{});
                        if (self.src[self.pos] == '*' and self.at(1) == '/') break;
                        if (self.src[self.pos] == '\n') self.line += 1;
                        self.pos += 1;
                    }
                    self.pos += 2;
                } else return self.single(.other),
                '\n' => return self.single(.newline),
                '{' => return self.single(.lbrace),
                '}' => return self.single(.rbrace),
                '[' => return self.single(.lbracket),
                ']' => return self.single(.rbracket),
                '=' => return self.single(.equals),
                ',' => return self.single(.comma),
                '"' => return self.string(),
                else => if (std.ascii.isAlphabetic(c) or c == '_') {
                    const start = self.pos;
                    while (self.pos < self.src.len and (std.ascii.isAlphanumeric(self.src[self.pos]) or self.src[self.pos] == '_' or self.src[self.pos] == '-')) self.pos += 1;
                    return .{ .tag = .ident, .text = self.src[start..self.pos], .line = self.line };
                } else return self.single(.other),
            }
        }
        return .{ .tag = .eof, .line = self.line };
    }

    fn skipLineComment(self: *Parser) void {
        while (self.pos < self.src.len and self.src[self.pos] != '\n') self.pos += 1;
    }

    fn string(self: *Parser) Error!Token {
        const line = self.line;
        self.pos += 1;
        var out: std.ArrayList(u8) = .empty;
        while (true) {
            if (self.pos >= self.src.len or self.src[self.pos] == '\n') return self.fail(line, "unterminated string", .{});
            const c = self.src[self.pos];
            self.pos += 1;
            switch (c) {
                '"' => return .{ .tag = .string, .text = out.items, .line = line },
                '\\' => {
                    if (self.pos >= self.src.len) return self.fail(line, "unterminated string", .{});
                    const e = self.src[self.pos];
                    self.pos += 1;
                    switch (e) {
                        'n' => try out.append(self.a, '\n'),
                        't' => try out.append(self.a, '\t'),
                        'r' => try out.append(self.a, '\r'),
                        '"', '\\' => try out.append(self.a, e),
                        else => try out.appendSlice(self.a, &.{ '\\', e }),
                    }
                },
                else => try out.append(self.a, c),
            }
        }
    }

    fn skipStatement(self: *Parser, first: Token) Error!void {
        var depth: usize = 0;
        var t = first;
        while (true) : (t = try self.next()) {
            switch (t.tag) {
                .eof => if (depth > 0) return self.fail(t.line, "unclosed block or list at the end of the file", .{}) else return,
                .newline => if (depth == 0) return,
                .lbrace, .lbracket => depth += 1,
                .rbrace, .rbracket => {
                    if (depth == 0) return self.fail(t.line, "unexpected {s}", .{describe(t)});
                    depth -= 1;
                    if (depth == 0 and t.tag == .rbrace) return;
                },
                else => {},
            }
        }
    }

    fn provider(self: *Parser, label: Token) Error!Provider {
        var parts = std.mem.splitScalar(u8, label.text, '/');
        var fields: [3][]const u8 = undefined;
        var n: usize = 0;
        while (parts.next()) |part| : (n += 1) {
            if (n == 3 or !safeComponent(part)) return self.fail(label.line, "invalid provider address \"{s}\": expected <host>/<namespace>/<type>", .{label.text});
            fields[n] = part;
        }
        if (n != 3) return self.fail(label.line, "invalid provider address \"{s}\": expected <host>/<namespace>/<type>", .{label.text});

        const open = try self.next();
        if (open.tag != .lbrace) return self.fail(open.line, "expected {{ after provider \"{s}\", found {s}", .{ label.text, describe(open) });

        var version: ?[]const u8 = null;
        var hashes_seen = false;
        var zh: std.ArrayList([]const u8) = .empty;
        var h1: std.ArrayList([]const u8) = .empty;
        while (true) {
            const t = try self.next();
            switch (t.tag) {
                .newline => {},
                .rbrace => break,
                .eof => return self.fail(label.line, "provider \"{s}\" block is not closed", .{label.text}),
                .ident => {
                    if ((try self.peek()).tag != .equals) {
                        try self.skipStatement(t);
                        continue;
                    }
                    if (std.mem.eql(u8, t.text, "version")) {
                        if (version != null) return self.fail(t.line, "provider \"{s}\" sets version twice", .{label.text});
                        _ = try self.next();
                        const v = try self.next();
                        if (v.tag != .string) return self.fail(v.line, "version of provider \"{s}\" must be a string", .{label.text});
                        if (!safeComponent(v.text)) return self.fail(v.line, "invalid version \"{s}\" for provider \"{s}\"", .{ v.text, label.text });
                        version = v.text;
                        try self.endAttribute(t);
                    } else if (std.mem.eql(u8, t.text, "hashes")) {
                        if (hashes_seen) return self.fail(t.line, "provider \"{s}\" sets hashes twice", .{label.text});
                        hashes_seen = true;
                        _ = try self.next();
                        try self.hashes(label.text, &zh, &h1);
                        try self.endAttribute(t);
                    } else try self.skipStatement(try self.next());
                },
                else => return self.fail(t.line, "unexpected {s} in provider \"{s}\"", .{ describe(t), label.text }),
            }
        }
        return .{
            .host = fields[0],
            .namespace = fields[1],
            .type = fields[2],
            .version = version orelse return self.fail(label.line, "provider \"{s}\" has no version", .{label.text}),
            .zh = zh.items,
            .h1 = h1.items,
        };
    }

    fn endAttribute(self: *Parser, name: Token) Error!void {
        const t = try self.peek();
        switch (t.tag) {
            .newline, .rbrace, .eof => {},
            else => return self.fail(t.line, "expected the end of the line after {s}, found {s}", .{ name.text, describe(t) }),
        }
    }

    fn hashes(self: *Parser, address: []const u8, zh: *std.ArrayList([]const u8), h1: *std.ArrayList([]const u8)) Error!void {
        const open = try self.next();
        if (open.tag != .lbracket) return self.fail(open.line, "hashes of provider \"{s}\" must be a list of strings", .{address});
        while (true) {
            var t = try self.next();
            while (t.tag == .newline) t = try self.next();
            if (t.tag == .rbracket) return;
            if (t.tag != .string) return self.fail(t.line, "expected a hash string in the hashes of provider \"{s}\", found {s}", .{ address, describe(t) });
            if (std.mem.startsWith(u8, t.text, "zh:")) {
                if (!isHex64(t.text[3..])) return self.fail(t.line, "invalid zh: hash \"{s}\" in provider \"{s}\": expected 64 lowercase hex digits", .{ t.text, address });
                try zh.append(self.a, t.text[3..]);
            } else if (std.mem.startsWith(u8, t.text, "h1:")) {
                try h1.append(self.a, t.text);
            }
            var sep = try self.next();
            while (sep.tag == .newline) sep = try self.next();
            switch (sep.tag) {
                .comma => {},
                .rbracket => return,
                else => return self.fail(sep.line, "expected \",\" or \"]\" in the hashes of provider \"{s}\", found {s}", .{ address, describe(sep) }),
            }
        }
    }
};
