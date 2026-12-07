const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Module = struct {
    name: []const u8,
    source: ?[]const u8,
};

const Tag = enum { ident, string, heredoc, lbrace, rbrace, open, close, equals, newline, other, eof };

const Token = struct {
    tag: Tag,
    text: []const u8 = "",
    literal: ?[]const u8 = null,
};

const Lexer = struct {
    a: Allocator,
    src: []const u8,
    pos: usize = 0,
    peeked: ?Token = null,

    fn peek(self: *Lexer) Allocator.Error!Token {
        if (self.peeked == null) self.peeked = try self.lex();
        return self.peeked.?;
    }

    fn next(self: *Lexer) Allocator.Error!Token {
        if (self.peeked) |t| {
            self.peeked = null;
            return t;
        }
        return self.lex();
    }

    fn at(self: *Lexer, offset: usize) u8 {
        const i = self.pos + offset;
        return if (i < self.src.len) self.src[i] else 0;
    }

    fn lex(self: *Lexer) Allocator.Error!Token {
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            switch (c) {
                ' ', '\t', '\r' => self.pos += 1,
                '#' => self.skipLineComment(),
                '/' => if (self.at(1) == '/') {
                    self.skipLineComment();
                } else if (self.at(1) == '*') {
                    self.pos += 2;
                    while (self.pos < self.src.len and !(self.src[self.pos] == '*' and self.at(1) == '/')) self.pos += 1;
                    self.pos = @min(self.pos + 2, self.src.len);
                } else return self.single(.other),
                '\n' => return self.single(.newline),
                '{' => return self.single(.lbrace),
                '}' => return self.single(.rbrace),
                '(', '[' => return self.single(.open),
                ')', ']' => return self.single(.close),
                '=' => return if (self.at(1) == '=' or self.at(1) == '>') self.multi(.other, 2) else self.single(.equals),
                '!', '<', '>' => {
                    if (c == '<' and self.at(1) == '<') {
                        if (self.heredoc()) return .{ .tag = .heredoc };
                    }
                    return if (self.at(1) == '=') self.multi(.other, 2) else self.single(.other);
                },
                '"' => return self.string(),
                else => {
                    if (isIdentStart(c)) {
                        const start = self.pos;
                        while (self.pos < self.src.len and isIdentChar(self.src[self.pos])) self.pos += 1;
                        return .{ .tag = .ident, .text = self.src[start..self.pos] };
                    }
                    return self.single(.other);
                },
            }
        }
        return .{ .tag = .eof };
    }

    fn single(self: *Lexer, tag: Tag) Token {
        return self.multi(tag, 1);
    }

    fn multi(self: *Lexer, tag: Tag, len: usize) Token {
        const start = self.pos;
        self.pos += len;
        return .{ .tag = tag, .text = self.src[start..self.pos] };
    }

    fn skipLineComment(self: *Lexer) void {
        while (self.pos < self.src.len and self.src[self.pos] != '\n') self.pos += 1;
    }

    fn heredoc(self: *Lexer) bool {
        var i = self.pos + 2;
        if (i < self.src.len and self.src[i] == '-') i += 1;
        const start = i;
        if (i >= self.src.len or !isIdentStart(self.src[i])) return false;
        while (i < self.src.len and isIdentChar(self.src[i])) i += 1;
        const marker = self.src[start..i];
        while (i < self.src.len and (self.src[i] == ' ' or self.src[i] == '\t' or self.src[i] == '\r')) i += 1;
        if (i < self.src.len and self.src[i] != '\n') return false;
        while (i < self.src.len) {
            i += 1;
            const line_start = i;
            while (i < self.src.len and self.src[i] != '\n') i += 1;
            if (std.mem.eql(u8, std.mem.trim(u8, self.src[line_start..i], " \t\r"), marker)) break;
        }
        self.pos = i;
        return true;
    }

    fn string(self: *Lexer) Allocator.Error!Token {
        self.pos += 1;
        var value: std.ArrayList(u8) = .empty;
        var literal = true;
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            switch (c) {
                '"' => {
                    self.pos += 1;
                    return .{ .tag = .string, .literal = if (literal) value.items else null };
                },
                '\n' => return .{ .tag = .string },
                '\\' => {
                    const e = self.at(1);
                    self.pos = @min(self.pos + 2, self.src.len);
                    switch (e) {
                        '\\', '"' => try value.append(self.a, e),
                        'n' => try value.append(self.a, '\n'),
                        'r' => try value.append(self.a, '\r'),
                        't' => try value.append(self.a, '\t'),
                        'u', 'U' => {
                            const len: usize = if (e == 'u') 4 else 8;
                            const end = self.pos + len;
                            const code = if (end <= self.src.len) std.fmt.parseInt(u21, self.src[self.pos..end], 16) catch null else null;
                            var buf: [4]u8 = undefined;
                            const n = if (code) |cp| std.unicode.utf8Encode(cp, &buf) catch null else null;
                            if (n) |count| {
                                try value.appendSlice(self.a, buf[0..count]);
                                self.pos = end;
                            } else literal = false;
                        },
                        else => literal = false,
                    }
                },
                '$', '%' => if (self.at(1) == c and self.at(2) == '{') {
                    try value.appendSlice(self.a, &.{ c, '{' });
                    self.pos += 3;
                } else if (self.at(1) == '{') {
                    literal = false;
                    self.pos += 2;
                    try self.skipTemplate();
                } else {
                    try value.append(self.a, c);
                    self.pos += 1;
                },
                else => {
                    try value.append(self.a, c);
                    self.pos += 1;
                },
            }
        }
        return .{ .tag = .string };
    }

    fn skipTemplate(self: *Lexer) Allocator.Error!void {
        var depth: usize = 0;
        while (true) {
            const t = try self.lex();
            switch (t.tag) {
                .eof => return,
                .lbrace => depth += 1,
                .rbrace => {
                    if (depth == 0) return;
                    depth -= 1;
                },
                else => {},
            }
        }
    }
};

fn isIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c >= 0x80;
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c >= 0x80;
}

const End = enum { line, block };

const Parser = struct {
    a: Allocator,
    lexer: Lexer,
    modules: std.ArrayList(Module) = .empty,

    fn body(self: *Parser, top: bool, source: ?*?[]const u8) Allocator.Error!void {
        while (true) {
            const t = try self.lexer.next();
            switch (t.tag) {
                .eof => return,
                .newline => {},
                .rbrace => if (!top) return,
                .ident => if (try self.item(t, top, source) == .block and !top) return,
                else => if (try self.rest(t) == .block and !top) return,
            }
        }
    }

    fn item(self: *Parser, ident: Token, top: bool, source: ?*?[]const u8) Allocator.Error!End {
        var t = try self.lexer.next();
        if (t.tag == .equals) {
            const value = try self.lexer.next();
            if (source) |s| if (s.* == null and std.mem.eql(u8, ident.text, "source") and value.tag == .string and value.literal != null) {
                const after = try self.lexer.peek();
                if (after.tag == .newline or after.tag == .rbrace or after.tag == .eof) {
                    s.* = value.literal;
                    return .line;
                }
            };
            return self.rest(value);
        }
        var labels: std.ArrayList(Token) = .empty;
        while (t.tag == .string or t.tag == .ident) : (t = try self.lexer.next()) try labels.append(self.a, t);
        if (t.tag != .lbrace) return self.rest(t);
        const label: ?[]const u8 = if (labels.items.len != 1) null else switch (labels.items[0].tag) {
            .ident => labels.items[0].text,
            else => labels.items[0].literal,
        };
        if (top and std.mem.eql(u8, ident.text, "module") and label != null) {
            var found: ?[]const u8 = null;
            try self.body(false, &found);
            try self.modules.append(self.a, .{ .name = label.?, .source = found });
        } else try self.body(false, null);
        return .line;
    }

    fn rest(self: *Parser, first: Token) Allocator.Error!End {
        var depth: usize = 0;
        var t = first;
        while (true) : (t = try self.lexer.next()) {
            switch (t.tag) {
                .eof => return .line,
                .newline => if (depth == 0) return .line,
                .open, .lbrace => depth += 1,
                .close => depth -|= 1,
                .rbrace => {
                    if (depth == 0) return .block;
                    depth -= 1;
                },
                else => {},
            }
        }
    }
};

pub fn modules(a: Allocator, src: []const u8) Allocator.Error![]const Module {
    var p: Parser = .{ .a = a, .lexer = .{ .a = a, .src = src } };
    try p.body(true, null);
    return p.modules.items;
}

pub const JsonError = error{InvalidJson} || Allocator.Error;

pub fn jsonModules(a: Allocator, src: []const u8) JsonError![]const Module {
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, src, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJson,
    };
    if (root != .object) return error.InvalidJson;
    var out: std.ArrayList(Module) = .empty;
    const block = root.object.get("module") orelse return out.items;
    for (try objects(a, block)) |names| {
        var it = names.iterator();
        while (it.next()) |entry| {
            for (try objects(a, entry.value_ptr.*)) |m| {
                const source: ?[]const u8 = if (m.get("source")) |s| switch (s) {
                    .string => |v| try jsonLiteral(a, v),
                    else => null,
                } else null;
                try out.append(a, .{ .name = entry.key_ptr.*, .source = source });
            }
        }
    }
    return out.items;
}

fn jsonLiteral(a: Allocator, v: []const u8) Allocator.Error!?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < v.len) {
        const c = v[i];
        if ((c == '$' or c == '%') and i + 1 < v.len) {
            if (v[i + 1] == '{') return null;
            if (v[i + 1] == c and i + 2 < v.len and v[i + 2] == '{') {
                try out.appendSlice(a, &.{ c, '{' });
                i += 3;
                continue;
            }
        }
        try out.append(a, c);
        i += 1;
    }
    return out.items;
}

fn objects(a: Allocator, value: std.json.Value) Allocator.Error![]const std.json.ObjectMap {
    var out: std.ArrayList(std.json.ObjectMap) = .empty;
    switch (value) {
        .object => |o| try out.append(a, o),
        .array => |items| for (items.items) |item| if (item == .object) try out.append(a, item.object),
        else => {},
    }
    return out.items;
}
