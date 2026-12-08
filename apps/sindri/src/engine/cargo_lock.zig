const std = @import("std");
const Allocator = std.mem.Allocator;
const diagnostic = @import("diagnostic.zig");

const Diagnostic = diagnostic.Diagnostic;

pub const ParseError = error{
    InvalidLockfile,
    UnsupportedLockfileVersion,
    UnsupportedSource,
    MissingChecksum,
    OutOfMemory,
};

pub const crates_io_sources = [_][]const u8{
    "registry+https://github.com/rust-lang/crates.io-index",
    "sparse+https://index.crates.io/",
};

pub const Crate = struct {
    name: []const u8,
    version: []const u8,
    checksum: [32]u8,

    pub fn dirName(self: Crate, buf: []u8) ![]const u8 {
        return std.fmt.bufPrint(buf, "{s}-{s}", .{ self.name, self.version });
    }
};

pub const Lockfile = struct {
    arena: std.heap.ArenaAllocator,
    version: u32,
    crates: []const Crate,

    pub fn deinit(self: *Lockfile) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

const Entry = struct {
    name: ?[]const u8 = null,
    version: ?[]const u8 = null,
    source: ?[]const u8 = null,
    checksum: ?[]const u8 = null,
    line: usize,
};

pub fn parse(gpa: Allocator, bytes: []const u8, diag: ?*Diagnostic) ParseError!Lockfile {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const s = scratch.allocator();

    var version: ?i64 = null;
    var entries: std.ArrayList(Entry) = .empty;
    const Section = enum { root, package, other };
    var section: Section = .root;

    var r: Reader = .{ .src = bytes, .diag = diag };
    while (true) {
        r.skipBlankAndComments();
        if (r.pos >= r.src.len) break;
        if (r.peek() == '[') {
            const header = try r.tableHeader();
            if (header.array and std.mem.eql(u8, header.name, "package")) {
                section = .package;
                try entries.append(s, .{ .line = r.line });
            } else section = .other;
            continue;
        }
        const key = try r.key(s);
        r.skipSpaces();
        if (!r.consume('=')) return r.fail("expected '=' after key '{s}'", .{key});
        r.skipSpaces();
        const value = try r.value(s);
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

    const v = version orelse {
        diagnostic.report(diag, "Cargo.lock has no top-level `version`, so it is lockfile version 1 or 2; regenerate it with a current Cargo (versions 3 and 4 are supported)", .{});
        return error.UnsupportedLockfileVersion;
    };
    if (v != 3 and v != 4) {
        diagnostic.report(diag, "Cargo.lock version {d} is not supported (versions 3 and 4 are)", .{v});
        return error.UnsupportedLockfileVersion;
    }

    var crates: std.ArrayList(Crate) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (entries.items) |e| {
        const name = e.name orelse {
            diagnostic.report(diag, "Cargo.lock line {d}: [[package]] has no name", .{e.line});
            return error.InvalidLockfile;
        };
        const ver = e.version orelse {
            diagnostic.report(diag, "Cargo.lock: package {s} has no version", .{name});
            return error.InvalidLockfile;
        };
        const source = e.source orelse continue;
        if (!isCratesIo(source)) {
            if (std.mem.startsWith(u8, source, "git+"))
                diagnostic.report(diag, "Cargo.lock: crate {s} {s} comes from git ({s}); git dependencies have no lockfile checksum, so Sindri cannot pin them (only crates.io crates are supported)", .{ name, ver, source })
            else
                diagnostic.report(diag, "Cargo.lock: crate {s} {s} comes from {s}; only crates.io crates are supported", .{ name, ver, source });
            return error.UnsupportedSource;
        }
        if (!isCrateName(name) or !isCrateVersion(ver)) {
            diagnostic.report(diag, "Cargo.lock: '{s}' '{s}' is not a valid crates.io crate name and version", .{ name, ver });
            return error.InvalidLockfile;
        }
        const hex = e.checksum orelse {
            diagnostic.report(diag, "Cargo.lock: crate {s} {s} has no checksum; run `cargo generate-lockfile` (or any `cargo` command without `--locked`) to add it", .{ name, ver });
            return error.MissingChecksum;
        };
        var checksum: [32]u8 = undefined;
        const decoded = std.fmt.hexToBytes(&checksum, hex) catch &[_]u8{};
        if (hex.len != 64 or decoded.len != 32) {
            diagnostic.report(diag, "Cargo.lock: crate {s} {s} has an invalid checksum '{s}'", .{ name, ver, hex });
            return error.InvalidLockfile;
        }
        const id = try std.fmt.allocPrint(s, "{s} {s}", .{ name, ver });
        if ((try seen.getOrPut(s, id)).found_existing) {
            diagnostic.report(diag, "Cargo.lock: crate {s} {s} is listed more than once", .{ name, ver });
            return error.InvalidLockfile;
        }
        try crates.append(s, .{ .name = try a.dupe(u8, name), .version = try a.dupe(u8, ver), .checksum = checksum });
    }
    const owned = try a.dupe(Crate, crates.items);
    return .{ .arena = arena, .version = @intCast(v), .crates = owned };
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
    src: []const u8,
    pos: usize = 0,
    line: usize = 1,
    diag: ?*Diagnostic,

    fn fail(r: *Reader, comptime fmt: []const u8, args: anytype) ParseError {
        var buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, fmt, args) catch "malformed";
        diagnostic.report(r.diag, "Cargo.lock line {d}: {s}", .{ r.line, msg });
        return error.InvalidLockfile;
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

    fn endOfLine(r: *Reader) ParseError!void {
        r.skipSpaces();
        r.skipComment();
        _ = r.consume('\r');
        if (r.pos >= r.src.len) return;
        if (!r.consume('\n')) return r.fail("unexpected '{c}' after a value", .{r.peek()});
        r.line += 1;
    }

    fn tableHeader(r: *Reader) ParseError!struct { name: []const u8, array: bool } {
        _ = r.consume('[');
        const array = r.consume('[');
        const start = r.pos;
        while (r.pos < r.src.len and r.src[r.pos] != ']' and r.src[r.pos] != '\n') r.pos += 1;
        const name = std.mem.trim(u8, r.src[start..r.pos], " \t");
        if (!r.consume(']') or (array and !r.consume(']'))) return r.fail("unterminated table header", .{});
        try r.endOfLine();
        return .{ .name = name, .array = array };
    }

    fn key(r: *Reader, a: Allocator) ParseError![]const u8 {
        if (r.peek() == '"') return r.basicString(a);
        if (r.peek() == '\'') return r.literalString(a);
        const start = r.pos;
        while (r.pos < r.src.len) : (r.pos += 1) {
            const c = r.src[r.pos];
            if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-' and c != '.') break;
        }
        if (r.pos == start) return r.fail("expected a key", .{});
        return r.src[start..r.pos];
    }

    fn value(r: *Reader, a: Allocator) ParseError!Value {
        switch (r.peek()) {
            '"' => return .{ .string = try r.basicString(a) },
            '\'' => return .{ .string = try r.literalString(a) },
            '[' => {
                try r.skipArray(a);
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

    fn basicString(r: *Reader, a: Allocator) ParseError![]const u8 {
        _ = r.consume('"');
        if (std.mem.startsWith(u8, r.src[r.pos..], "\"\"")) return r.fail("multi-line strings are not supported", .{});
        var out: std.ArrayList(u8) = .empty;
        while (true) {
            if (r.pos >= r.src.len or r.src[r.pos] == '\n') return r.fail("unterminated string", .{});
            const c = r.src[r.pos];
            r.pos += 1;
            switch (c) {
                '"' => return out.toOwnedSlice(a),
                '\\' => {
                    if (r.pos >= r.src.len or r.src[r.pos] == '\n') return r.fail("unterminated string", .{});
                    const e = r.src[r.pos];
                    r.pos += 1;
                    try out.append(a, switch (e) {
                        '"' => '"',
                        '\\' => '\\',
                        'n' => '\n',
                        't' => '\t',
                        'r' => '\r',
                        else => return r.fail("unsupported escape '\\{c}'", .{e}),
                    });
                },
                else => try out.append(a, c),
            }
        }
    }

    fn literalString(r: *Reader, a: Allocator) ParseError![]const u8 {
        _ = r.consume('\'');
        if (std.mem.startsWith(u8, r.src[r.pos..], "''")) return r.fail("multi-line strings are not supported", .{});
        const start = r.pos;
        while (r.pos < r.src.len and r.src[r.pos] != '\'' and r.src[r.pos] != '\n') r.pos += 1;
        if (!r.consume('\'')) return r.fail("unterminated string", .{});
        return a.dupe(u8, r.src[start .. r.pos - 1]);
    }

    fn skipArray(r: *Reader, a: Allocator) ParseError!void {
        _ = r.consume('[');
        while (true) {
            r.skipBlankAndComments();
            if (r.pos >= r.src.len) return r.fail("unterminated array", .{});
            if (r.consume(']')) return;
            _ = try r.value(a);
            r.skipBlankAndComments();
            if (r.consume(',')) continue;
            if (r.consume(']')) return;
            return r.fail("expected ',' or ']' in an array", .{});
        }
    }
};

const testing = std.testing;

const v4_lockfile =
    \\# This file is automatically @generated by Cargo.
    \\# It is not intended for manual editing.
    \\version = 4
    \\
    \\[[package]]
    \\name = "fixture"
    \\version = "0.1.0"
    \\dependencies = [
    \\ "serde",
    \\ "syn",
    \\]
    \\
    \\[[package]]
    \\name = "serde"
    \\version = "1.0.229"
    \\source = "registry+https://github.com/rust-lang/crates.io-index"
    \\checksum = "4148590afebada386688f18773da617792bf2ef03ffc1e4cbd2b1d45b023e0ba"
    \\dependencies = [
    \\ "serde_derive",
    \\]
    \\
    \\[[package]]
    \\name = "syn"
    \\version = "3.0.10"
    \\source = "sparse+https://index.crates.io/"
    \\checksum = "4ae9ccbea3a7b0b09443036490c8f34a8b1b760fd345e5c0dae0aac718faea79"
    \\
    \\[[package]]
    \\name = "syn"
    \\version = "2.0.100"
    \\source = "registry+https://github.com/rust-lang/crates.io-index"
    \\checksum = "b09a44accad81e1ba1cd74a32461ba89dee89095ba17b32f5d03683b1b1fc2a0"
    \\
    \\[[package]]
    \\name = "local-helper"
    \\version = "0.0.1"
    \\
;

test "parse reads a version 4 lockfile's crates.io crates and skips path crates" {
    var lock = try parse(testing.allocator, v4_lockfile, null);
    defer lock.deinit();
    try testing.expectEqual(@as(u32, 4), lock.version);
    try testing.expectEqual(@as(usize, 3), lock.crates.len);
    try testing.expectEqualStrings("serde", lock.crates[0].name);
    try testing.expectEqualStrings("1.0.229", lock.crates[0].version);
    try testing.expectEqualStrings("4148590afebada386688f18773da617792bf2ef03ffc1e4cbd2b1d45b023e0ba", &std.fmt.bytesToHex(lock.crates[0].checksum, .lower));
    try testing.expectEqualStrings("3.0.10", lock.crates[1].version);
    try testing.expectEqualStrings("2.0.100", lock.crates[2].version);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("syn-2.0.100", try lock.crates[2].dirName(&buf));
}

test "parse reads a version 3 lockfile, ignoring other tables and comments" {
    const src =
        "version = 3\r\n" ++
        "\r\n" ++
        "[[package]]\r\n" ++
        "name = \"anyhow\" # trailing comment\r\n" ++
        "version = '1.0.98'\r\n" ++
        "source = \"registry+https://github.com/rust-lang/crates.io-index\"\r\n" ++
        "checksum = \"e16d2d3311acee920a9eb8d33b8cbc1787ce4a264e85f964c2404b969bdcd487\"\r\n" ++
        "dependencies = [\"a\", \"b 1.0.0 (registry+https://github.com/rust-lang/crates.io-index)\"]\r\n" ++
        "\r\n" ++
        "[[patch.unused]]\r\n" ++
        "name = \"ignored\"\r\n" ++
        "version = \"9.9.9\"\r\n" ++
        "\r\n" ++
        "[metadata]\r\n" ++
        "flag = true\r\n";
    var lock = try parse(testing.allocator, src, null);
    defer lock.deinit();
    try testing.expectEqual(@as(u32, 3), lock.version);
    try testing.expectEqual(@as(usize, 1), lock.crates.len);
    try testing.expectEqualStrings("anyhow", lock.crates[0].name);
    try testing.expectEqualStrings("1.0.98", lock.crates[0].version);
}

fn expectParseError(src: []const u8, expected: ParseError, needles: []const []const u8) !void {
    var diag = Diagnostic.init(testing.allocator);
    defer diag.deinit();
    try testing.expectError(expected, parse(testing.allocator, src, &diag));
    for (needles) |n| {
        if (std.mem.indexOf(u8, diag.get().?, n) == null) {
            std.debug.print("diagnostic '{s}' lacks '{s}'\n", .{ diag.get().?, n });
            return error.TestExpectedNeedle;
        }
    }
}

test "parse rejects git sources, other registries and missing checksums, naming the crate" {
    try expectParseError(
        \\version = 4
        \\[[package]]
        \\name = "gitdep"
        \\version = "0.3.0"
        \\source = "git+https://github.com/example/gitdep?rev=abc#0123456789abcdef"
    , error.UnsupportedSource, &.{ "gitdep 0.3.0", "git" });
    try expectParseError(
        \\version = 4
        \\[[package]]
        \\name = "private"
        \\version = "1.2.3"
        \\source = "sparse+https://crates.example.invalid/index/"
        \\checksum = "4148590afebada386688f18773da617792bf2ef03ffc1e4cbd2b1d45b023e0ba"
    , error.UnsupportedSource, &.{ "private 1.2.3", "crates.example.invalid", "only crates.io" });
    try expectParseError(
        \\version = 4
        \\[[package]]
        \\name = "mirror"
        \\version = "1.0.0"
        \\source = "registry+https://github.com/example/crates.io-index"
        \\checksum = "4148590afebada386688f18773da617792bf2ef03ffc1e4cbd2b1d45b023e0ba"
    , error.UnsupportedSource, &.{"mirror 1.0.0"});
    try expectParseError(
        \\version = 3
        \\[[package]]
        \\name = "nosum"
        \\version = "0.1.0"
        \\source = "registry+https://github.com/rust-lang/crates.io-index"
    , error.MissingChecksum, &.{ "nosum 0.1.0", "checksum" });
}

test "parse rejects old or unknown lockfile versions and malformed input" {
    try expectParseError(
        \\[[package]]
        \\name = "a"
        \\version = "1.0.0"
        \\
        \\[metadata]
        \\"checksum a 1.0.0 (registry+https://github.com/rust-lang/crates.io-index)" = "00"
    , error.UnsupportedLockfileVersion, &.{"version 1 or 2"});
    try expectParseError("version = 4\n[[package]]\nname = \"a\"\n= \"x\"\n", error.InvalidLockfile, &.{"line 4"});
    try expectParseError("[[package]]\nname = \"a\"\nversion = \"1.0.0\"\n", error.UnsupportedLockfileVersion, &.{"version 1 or 2"});
    try expectParseError("version = 5\n", error.UnsupportedLockfileVersion, &.{"version 5"});
    try expectParseError("version = 4\n[[package]]\nname = \"a\nversion = \"1\"\n", error.InvalidLockfile, &.{"line 3"});
    try expectParseError("version = 4\n[[package]]\nname = \"a\"\ndependencies = [\n \"b\",\n", error.InvalidLockfile, &.{"unterminated array"});
    try expectParseError(
        \\version = 4
        \\[[package]]
        \\name = "../escape"
        \\version = "1.0.0"
        \\source = "registry+https://github.com/rust-lang/crates.io-index"
        \\checksum = "4148590afebada386688f18773da617792bf2ef03ffc1e4cbd2b1d45b023e0ba"
    , error.InvalidLockfile, &.{"../escape"});
    try expectParseError(
        \\version = 4
        \\[[package]]
        \\name = "short"
        \\version = "1.0.0"
        \\source = "registry+https://github.com/rust-lang/crates.io-index"
        \\checksum = "4148"
    , error.InvalidLockfile, &.{"short 1.0.0"});
}

test "parse keeps single-quoted names and versions after the input is freed" {
    const src = try testing.allocator.dupe(u8,
        \\version = 4
        \\[[package]]
        \\name = 'literal'
        \\version = '1.2.3'
        \\source = 'registry+https://github.com/rust-lang/crates.io-index'
        \\checksum = '4148590afebada386688f18773da617792bf2ef03ffc1e4cbd2b1d45b023e0ba'
    );
    var lock = parse(testing.allocator, src, null) catch |err| {
        testing.allocator.free(src);
        return err;
    };
    defer lock.deinit();
    testing.allocator.free(src);
    try testing.expectEqual(@as(usize, 1), lock.crates.len);
    try testing.expectEqualStrings("literal", lock.crates[0].name);
    try testing.expectEqualStrings("1.2.3", lock.crates[0].version);
}

test "parse accepts single-quoted keys" {
    var lock = try parse(testing.allocator,
        \\version = 4
        \\[[package]]
        \\'name' = "quoted-key"
        \\'version' = "0.1.0"
        \\source = "sparse+https://index.crates.io/"
        \\'checksum' = "4148590afebada386688f18773da617792bf2ef03ffc1e4cbd2b1d45b023e0ba"
    , null);
    defer lock.deinit();
    try testing.expectEqual(@as(usize, 1), lock.crates.len);
    try testing.expectEqualStrings("quoted-key", lock.crates[0].name);
}

test "parse rejects a crate listed twice" {
    try expectParseError(
        \\version = 4
        \\[[package]]
        \\name = "dup"
        \\version = "1.0.0"
        \\source = "registry+https://github.com/rust-lang/crates.io-index"
        \\checksum = "4148590afebada386688f18773da617792bf2ef03ffc1e4cbd2b1d45b023e0ba"
        \\
        \\[[package]]
        \\name = "dup"
        \\version = "1.0.0"
        \\source = "sparse+https://index.crates.io/"
        \\checksum = "4148590afebada386688f18773da617792bf2ef03ffc1e4cbd2b1d45b023e0ba"
    , error.InvalidLockfile, &.{ "dup 1.0.0", "more than once" });
}

test "parse names unterminated escapes and multi-line literal strings" {
    try expectParseError("version = 4\n[[package]]\nname = \"a\\", error.InvalidLockfile, &.{ "line 3", "unterminated string" });
    try expectParseError("version = 4\n[[package]]\nname = \"a\\\nversion = \"1\"\n", error.InvalidLockfile, &.{ "line 3", "unterminated string" });
    try expectParseError("version = 4\n[[package]]\nname = '''a'''\n", error.InvalidLockfile, &.{ "line 3", "multi-line strings are not supported" });
    try expectParseError("version = 4\n[[package]]\nname = '''\na\n'''\n", error.InvalidLockfile, &.{ "line 3", "multi-line strings are not supported" });
}
