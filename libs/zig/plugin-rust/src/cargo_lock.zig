const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{ InvalidInput, OutOfMemory };

pub const crates_io_sources = [_][]const u8{
    "registry+https://github.com/rust-lang/crates.io-index",
    "sparse+https://index.crates.io/",
};

pub const Crate = struct {
    name: []const u8,
    version: []const u8,
    checksum: [64]u8,
};

pub const Lockfile = struct {
    version: u32,
    crates: []const Crate,
};

const Entry = struct {
    name: ?[]const u8 = null,
    version: ?[]const u8 = null,
    source: ?[]const u8 = null,
    checksum: ?[]const u8 = null,
    line: usize,
};

pub fn parse(a: Allocator, bytes: []const u8, message: *[]const u8) Error!Lockfile {
    var version: ?i64 = null;
    var entries: std.ArrayList(Entry) = .empty;
    const Section = enum { root, package, other };
    var section: Section = .root;

    var r: Reader = .{ .a = a, .src = bytes, .message = message };
    while (true) {
        r.skipBlankAndComments();
        if (r.pos >= r.src.len) break;
        if (r.peek() == '[') {
            const header = try r.tableHeader();
            if (header.array and std.mem.eql(u8, header.name, "package")) {
                section = .package;
                try entries.append(a, .{ .line = r.line });
            } else section = .other;
            continue;
        }
        const key = try r.key();
        r.skipSpaces();
        if (!r.consume('=')) return r.fail("expected '=' after key '{s}'", .{key});
        r.skipSpaces();
        const value = try r.value();
        try r.endOfLine();
        switch (section) {
            .root => if (std.mem.eql(u8, key, "version")) {
                version = switch (value) {
                    .int => |n| n,
                    else => return r.fail("top-level 'version' must be an integer", .{}),
                };
            },
            .package => {
                const e = &entries.items[entries.items.len - 1];
                const slot: ?*?[]const u8 = if (std.mem.eql(u8, key, "name"))
                    &e.name
                else if (std.mem.eql(u8, key, "version"))
                    &e.version
                else if (std.mem.eql(u8, key, "source"))
                    &e.source
                else if (std.mem.eql(u8, key, "checksum"))
                    &e.checksum
                else
                    null;
                if (slot) |field| field.* = switch (value) {
                    .string => |str| str,
                    else => return r.fail("[[package]] '{s}' must be a string", .{key}),
                };
            },
            .other => {},
        }
    }

    const v = version orelse return fail(a, message, "Cargo.lock has no top-level `version`, so it is lockfile version 1 or 2; regenerate it with a current Cargo (versions 3 and 4 are supported)", .{});
    if (v != 3 and v != 4) return fail(a, message, "Cargo.lock version {d} is not supported (versions 3 and 4 are)", .{v});

    var crates: std.ArrayList(Crate) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (entries.items) |e| {
        const name = e.name orelse return fail(a, message, "Cargo.lock line {d}: [[package]] has no name", .{e.line});
        const ver = e.version orelse return fail(a, message, "Cargo.lock: package {s} has no version", .{name});
        const source = e.source orelse continue;
        if (!isCratesIo(source)) {
            if (std.mem.startsWith(u8, source, "git+"))
                return fail(a, message, "Cargo.lock: crate {s} {s} comes from git ({s}); git dependencies have no lockfile checksum, so Sindri cannot pin them (only crates.io crates are supported)", .{ name, ver, source });
            return fail(a, message, "Cargo.lock: crate {s} {s} comes from {s}; only crates.io crates are supported", .{ name, ver, source });
        }
        if (!isCrateName(name) or !isCrateVersion(ver))
            return fail(a, message, "Cargo.lock: '{s}' '{s}' is not a valid crates.io crate name and version", .{ name, ver });
        const hex = e.checksum orelse
            return fail(a, message, "Cargo.lock: crate {s} {s} has no checksum; run `cargo generate-lockfile` (or any `cargo` command without `--locked`) to add it", .{ name, ver });
        var bytes32: [32]u8 = undefined;
        const decoded = std.fmt.hexToBytes(&bytes32, hex) catch &[_]u8{};
        if (hex.len != 64 or decoded.len != 32)
            return fail(a, message, "Cargo.lock: crate {s} {s} has an invalid checksum '{s}'", .{ name, ver, hex });
        const id = try std.fmt.allocPrint(a, "{s} {s}", .{ name, ver });
        if ((try seen.getOrPut(a, id)).found_existing)
            return fail(a, message, "Cargo.lock: crate {s} {s} is listed more than once", .{ name, ver });
        try crates.append(a, .{ .name = name, .version = ver, .checksum = std.fmt.bytesToHex(bytes32, .lower) });
    }
    return .{ .version = @intCast(v), .crates = crates.items };
}

fn fail(a: Allocator, message: *[]const u8, comptime fmt: []const u8, args: anytype) Error {
    message.* = try std.fmt.allocPrint(a, fmt, args);
    return error.InvalidInput;
}

pub fn isCratesIo(source: []const u8) bool {
    for (crates_io_sources) |s| if (std.mem.eql(u8, source, s)) return true;
    return false;
}

fn isCrateName(s: []const u8) bool {
    if (s.len == 0 or s.len > 64) return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    return true;
}

fn isCrateVersion(s: []const u8) bool {
    if (s.len == 0 or s.len > 128 or !std.ascii.isDigit(s[0])) return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '-' and c != '+') return false;
    return true;
}

const Value = union(enum) {
    string: []const u8,
    int: i64,
    other,
};

const Reader = struct {
    a: Allocator,
    src: []const u8,
    pos: usize = 0,
    line: usize = 1,
    message: *[]const u8,

    fn fail(r: *Reader, comptime fmt: []const u8, args: anytype) Error {
        var buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, fmt, args) catch "malformed";
        r.message.* = try std.fmt.allocPrint(r.a, "Cargo.lock line {d}: {s}", .{ r.line, msg });
        return error.InvalidInput;
    }

    fn peek(r: *Reader) u8 {
        return if (r.pos < r.src.len) r.src[r.pos] else 0;
    }

    fn consume(r: *Reader, c: u8) bool {
        if (r.peek() != c) return false;
        r.pos += 1;
        return true;
    }

    fn skipSpaces(r: *Reader) void {
        while (r.peek() == ' ' or r.peek() == '\t') r.pos += 1;
    }

    fn skipComment(r: *Reader) void {
        if (r.peek() != '#') return;
        while (r.pos < r.src.len and r.src[r.pos] != '\n') r.pos += 1;
    }

    fn skipBlankAndComments(r: *Reader) void {
        while (r.pos < r.src.len) {
            switch (r.src[r.pos]) {
                ' ', '\t', '\r' => r.pos += 1,
                '\n' => {
                    r.pos += 1;
                    r.line += 1;
                },
                '#' => r.skipComment(),
                else => return,
            }
        }
    }

    fn endOfLine(r: *Reader) Error!void {
        r.skipSpaces();
        r.skipComment();
        _ = r.consume('\r');
        if (r.pos >= r.src.len) return;
        if (!r.consume('\n')) return r.fail("unexpected '{c}' after a value", .{r.peek()});
        r.line += 1;
    }

    fn tableHeader(r: *Reader) Error!struct { name: []const u8, array: bool } {
        _ = r.consume('[');
        const array = r.consume('[');
        const start = r.pos;
        while (r.pos < r.src.len and r.src[r.pos] != ']' and r.src[r.pos] != '\n') r.pos += 1;
        const name = std.mem.trim(u8, r.src[start..r.pos], " \t");
        if (!r.consume(']') or (array and !r.consume(']'))) return r.fail("unterminated table header", .{});
        try r.endOfLine();
        return .{ .name = name, .array = array };
    }

    fn key(r: *Reader) Error![]const u8 {
        if (r.peek() == '"') return r.basicString();
        if (r.peek() == '\'') return r.literalString();
        const start = r.pos;
        while (r.pos < r.src.len) : (r.pos += 1) {
            const c = r.src[r.pos];
            if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-' and c != '.') break;
        }
        if (r.pos == start) return r.fail("expected a key", .{});
        return r.src[start..r.pos];
    }

    fn value(r: *Reader) Error!Value {
        switch (r.peek()) {
            '"' => return .{ .string = try r.basicString() },
            '\'' => return .{ .string = try r.literalString() },
            '[' => {
                try r.skipArray();
                return .other;
            },
            else => {},
        }
        const start = r.pos;
        while (r.pos < r.src.len) : (r.pos += 1) {
            const c = r.src[r.pos];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n' or c == '#' or c == ',' or c == ']') break;
        }
        const raw = r.src[start..r.pos];
        if (raw.len == 0) return r.fail("expected a value", .{});
        if (std.fmt.parseInt(i64, raw, 10)) |n| return .{ .int = n } else |_| {}
        if (std.mem.eql(u8, raw, "true") or std.mem.eql(u8, raw, "false")) return .other;
        return r.fail("unsupported value '{s}'", .{raw});
    }

    fn basicString(r: *Reader) Error![]const u8 {
        _ = r.consume('"');
        if (std.mem.startsWith(u8, r.src[r.pos..], "\"\"")) return r.fail("multi-line strings are not supported", .{});
        var out: std.ArrayList(u8) = .empty;
        while (true) {
            if (r.pos >= r.src.len or r.src[r.pos] == '\n') return r.fail("unterminated string", .{});
            const c = r.src[r.pos];
            r.pos += 1;
            switch (c) {
                '"' => return out.toOwnedSlice(r.a),
                '\\' => {
                    if (r.pos >= r.src.len or r.src[r.pos] == '\n') return r.fail("unterminated string", .{});
                    const e = r.src[r.pos];
                    r.pos += 1;
                    try out.append(r.a, switch (e) {
                        '"' => '"',
                        '\\' => '\\',
                        'n' => '\n',
                        't' => '\t',
                        'r' => '\r',
                        else => return r.fail("unsupported escape '\\{c}'", .{e}),
                    });
                },
                else => try out.append(r.a, c),
            }
        }
    }

    fn literalString(r: *Reader) Error![]const u8 {
        _ = r.consume('\'');
        if (std.mem.startsWith(u8, r.src[r.pos..], "''")) return r.fail("multi-line strings are not supported", .{});
        const start = r.pos;
        while (r.pos < r.src.len and r.src[r.pos] != '\'' and r.src[r.pos] != '\n') r.pos += 1;
        if (!r.consume('\'')) return r.fail("unterminated string", .{});
        return r.a.dupe(u8, r.src[start .. r.pos - 1]);
    }

    fn skipArray(r: *Reader) Error!void {
        _ = r.consume('[');
        while (true) {
            r.skipBlankAndComments();
            if (r.pos >= r.src.len) return r.fail("unterminated array", .{});
            if (r.consume(']')) return;
            _ = try r.value();
            r.skipBlankAndComments();
            if (r.consume(',')) continue;
            if (r.consume(']')) return;
            return r.fail("expected ',' or ']' in an array", .{});
        }
    }
};
