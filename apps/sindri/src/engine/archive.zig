const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const flate = std.compress.flate;
const zstd = std.compress.zstd;
const glob_match = @import("../loader/glob_match.zig");

pub const Format = enum {
    zip,
    tar,
    tar_gz,
    tar_xz,
    tar_zst,

    pub fn label(f: Format) []const u8 {
        return switch (f) {
            .zip => "zip",
            .tar => "tar",
            .tar_gz => "tar.gz",
            .tar_xz => "tar.xz",
            .tar_zst => "tar.zst",
        };
    }
};

pub const max_zstd_window_len: u64 = 1 << 30;

pub const Limits = struct {
    max_bytes: u64 = std.math.maxInt(u64),
    max_entries: u64 = std.math.maxInt(u64),
    max_zstd_window_len: u64 = max_zstd_window_len,
    max_xz_memory: u64 = std.math.maxInt(u64),
};

pub const unverified_limits: Limits = .{
    .max_bytes = 500 << 20,
    .max_entries = 1 << 18,
    .max_zstd_window_len = 1 << 27,
    .max_xz_memory = 1 << 30,
};

const Budget = struct {
    child: Allocator,
    left: u64,
    exceeded: bool = false,

    fn allocator(b: *Budget) Allocator {
        return .{ .ptr = b, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn take(b: *Budget, n: usize) bool {
        if (n > b.left) {
            b.exceeded = true;
            return false;
        }
        b.left -= n;
        return true;
    }

    fn grow(b: *Budget, old_len: usize, new_len: usize) bool {
        return new_len <= old_len or b.take(new_len - old_len);
    }

    fn settle(b: *Budget, old_len: usize, new_len: usize, ok: bool) void {
        if (ok) {
            if (new_len < old_len) b.left += old_len - new_len;
        } else if (new_len > old_len) b.left += new_len - old_len;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const b: *Budget = @ptrCast(@alignCast(ctx));
        if (!b.take(len)) return null;
        const p = b.child.rawAlloc(len, alignment, ret_addr);
        if (p == null) b.left += len;
        return p;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const b: *Budget = @ptrCast(@alignCast(ctx));
        if (!b.grow(memory.len, new_len)) return false;
        const ok = b.child.rawResize(memory, alignment, new_len, ret_addr);
        b.settle(memory.len, new_len, ok);
        return ok;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const b: *Budget = @ptrCast(@alignCast(ctx));
        if (!b.grow(memory.len, new_len)) return null;
        const p = b.child.rawRemap(memory, alignment, new_len, ret_addr);
        b.settle(memory.len, new_len, p != null);
        return p;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const b: *Budget = @ptrCast(@alignCast(ctx));
        b.left += memory.len;
        b.child.rawFree(memory, alignment, ret_addr);
    }
};

pub const magic_len = 512;

pub fn formatFromName(name_or_url: []const u8) ?Format {
    const end = std.mem.findAny(u8, name_or_url, "?#") orelse name_or_url.len;
    const path = name_or_url[0..end];
    const suffixes = [_]struct { []const u8, Format }{
        .{ ".zip", .zip },
        .{ ".tar.gz", .tar_gz },
        .{ ".tgz", .tar_gz },
        .{ ".tar.xz", .tar_xz },
        .{ ".txz", .tar_xz },
        .{ ".tar.zst", .tar_zst },
        .{ ".tar.zstd", .tar_zst },
        .{ ".tzst", .tar_zst },
        .{ ".tar", .tar },
    };
    for (suffixes) |s| {
        if (path.len >= s[0].len and std.ascii.eqlIgnoreCase(path[path.len - s[0].len ..], s[0])) return s[1];
    }
    return null;
}

pub fn formatFromMagic(head: []const u8) ?Format {
    if (std.mem.startsWith(u8, head, "PK\x03\x04") or std.mem.startsWith(u8, head, "PK\x05\x06")) return .zip;
    if (std.mem.startsWith(u8, head, "\x1f\x8b")) return .tar_gz;
    if (std.mem.startsWith(u8, head, "\xfd7zXZ\x00")) return .tar_xz;
    if (std.mem.startsWith(u8, head, "\x28\xb5\x2f\xfd")) return .tar_zst;
    if (head.len >= 262 and std.mem.eql(u8, head[257..262], "ustar")) return .tar;
    return null;
}

pub fn detectFormat(url: []const u8, head: []const u8) ?Format {
    return formatFromName(url) orelse formatFromMagic(head);
}

pub fn cleanEntryPath(buf: []u8, raw: []const u8) error{ArchiveEntryPathUnsafe}![]const u8 {
    if (raw.len == 0 or raw[0] == '/' or std.mem.findScalar(u8, raw, 0) != null) return error.ArchiveEntryPathUnsafe;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, raw, '/');
    while (it.next()) |comp| {
        if (comp.len == 0 or std.mem.eql(u8, comp, ".")) continue;
        if (std.mem.eql(u8, comp, "..")) return error.ArchiveEntryPathUnsafe;
        const sep: usize = @intFromBool(n > 0);
        if (n + sep + comp.len > buf.len) return error.ArchiveEntryPathUnsafe;
        if (sep == 1) buf[n] = '/';
        @memcpy(buf[n + sep ..][0..comp.len], comp);
        n += sep + comp.len;
    }
    return buf[0..n];
}

pub fn checkSymlinkTarget(link_rel: []const u8, target: []const u8) error{ArchiveSymlinkEscapes}!void {
    if (target.len == 0 or target[0] == '/' or std.mem.findScalar(u8, target, 0) != null) return error.ArchiveSymlinkEscapes;
    const depth: usize = if (std.mem.findScalarLast(u8, link_rel, '/')) |i| std.mem.countScalar(u8, link_rel[0..i], '/') + 1 else 0;
    var ups: usize = 0;
    var descended = false;
    var it = std.mem.splitScalar(u8, target, '/');
    while (it.next()) |comp| {
        if (comp.len == 0 or std.mem.eql(u8, comp, ".")) continue;
        if (std.mem.eql(u8, comp, "..")) {
            if (descended) return error.ArchiveSymlinkEscapes;
            ups += 1;
            if (ups > depth) return error.ArchiveSymlinkEscapes;
        } else descended = true;
    }
}

fn permissionsFor(mode: u32) Io.File.Permissions {
    return if (Io.File.Permissions.has_executable_bit and mode & 0o111 != 0) .executable_file else .default_file;
}

pub const EntryReport = struct {
    buf: [256]u8 = undefined,
    len: usize = 0,

    pub fn name(r: *const EntryReport) ?[]const u8 {
        return if (r.len == 0) null else r.buf[0..r.len];
    }

    fn set(r: *EntryReport, entry_name: []const u8) void {
        r.len = @min(entry_name.len, r.buf.len);
        @memcpy(r.buf[0..r.len], entry_name[0..r.len]);
    }
};

pub const ExtractOptions = struct {
    strip_components: u32 = 0,
    normalize: bool = false,
    refuse_links: bool = false,
    exclude: []const []const u8 = &.{},
    limits: Limits = .{},
};

pub fn normalizedFileMode(mode: u32) u32 {
    return ((mode & 0o777) | 0o666) & 0o755;
}

pub fn stripComponents(rel: []const u8, n: u32) ?[]const u8 {
    var rest = rel;
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const slash = std.mem.findScalar(u8, rest, '/') orelse return null;
        rest = rest[slash + 1 ..];
    }
    return if (rest.len == 0) null else rest;
}

pub fn extractWith(
    io: Io,
    gpa: Allocator,
    file_reader: *Io.File.Reader,
    format: Format,
    dest: Io.Dir,
    report: ?*EntryReport,
    options: ExtractOptions,
) !void {
    var sink: Sink = .{ .io = io, .root = dest, .report = report, .strip = options.strip_components, .normalize = options.normalize, .refuse_links = options.refuse_links, .exclude = options.exclude, .limits = options.limits };
    defer sink.deinit();
    try file_reader.seekTo(0);
    const in = &file_reader.interface;
    switch (format) {
        .zip => try extractZip(&sink, file_reader),
        .tar => extractTar(&sink, in) catch |err| return readErr(err, file_reader),
        .tar_gz => {
            const window = try gpa.alloc(u8, flate.max_window_len);
            defer gpa.free(window);
            var gz: flate.Decompress = .init(in, .gzip, window);
            extractTar(&sink, &gz.reader) catch |err| {
                if (err == error.ReadFailed and file_reader.err == null) if (gz.err) |e| return e;
                return readErr(err, file_reader);
            };
        },
        .tar_xz => {
            var budget: Budget = .{ .child = gpa, .left = options.limits.max_xz_memory };
            var xz = std.compress.xz.Decompress.init(in, budget.allocator(), &.{}) catch |err| {
                if (budget.exceeded) return error.ArchiveTooLarge;
                return readErr(err, file_reader);
            };
            defer xz.deinit();
            var adapter_buf: [16 * 1024]u8 = undefined;
            var adapter: StreamOnly = .init(&xz.reader, &adapter_buf);
            extractTar(&sink, &adapter.reader) catch |err| {
                if (budget.exceeded) return error.ArchiveTooLarge;
                if (err == error.ReadFailed and file_reader.err == null) if (xz.err) |e| return e;
                return readErr(err, file_reader);
            };
        },
        .tar_zst => {
            var head: [32]u8 = undefined;
            const head_n = in.readSliceShort(&head) catch |err| return readErr(err, file_reader);
            const window_len = try zstdWindowLen(head[0..head_n], options.limits.max_zstd_window_len);
            try file_reader.seekTo(0);
            const window = try gpa.alloc(u8, @as(usize, window_len) + zstd.block_size_max);
            defer gpa.free(window);
            var zs: zstd.Decompress = .init(in, window, .{ .window_len = window_len });
            extractTar(&sink, &zs.reader) catch |err| {
                if (err == error.ReadFailed and file_reader.err == null) if (zs.err) |e| return e;
                return readErr(err, file_reader);
            };
        },
    }
}

fn readErr(err: anyerror, file_reader: *Io.File.Reader) anyerror {
    if (err == error.ReadFailed) if (file_reader.err) |e| return e;
    return err;
}

fn zstdWindowLen(head: []const u8, max_window_len: u64) !u32 {
    const cap: u32 = @intCast(@min(max_window_len, std.math.maxInt(u32) - zstd.block_size_max));
    const fallback: u32 = @min(zstd.default_window_len, cap);
    var r: Io.Reader = .fixed(head);
    const magic = r.takeInt(u32, .little) catch return fallback;
    if (magic != @backingInt(zstd.Decompress.Frame.Magic.zstandard)) return fallback;
    const header = zstd.Decompress.Frame.Zstandard.Header.decode(&r) catch return fallback;
    const needed = header.windowSize() orelse return fallback;
    if (needed > cap) return error.ArchiveWindowTooLarge;
    return @max(@as(u32, @intCast(needed)), fallback);
}

const StreamOnly = struct {
    inner: *Io.Reader,
    reader: Io.Reader,

    fn init(inner: *Io.Reader, buffer: []u8) StreamOnly {
        return .{
            .inner = inner,
            .reader = .{ .vtable = &.{ .stream = stream }, .buffer = buffer, .seek = 0, .end = 0 },
        };
    }

    fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const self: *StreamOnly = @alignCast(@fieldParentPtr("reader", r));
        return self.inner.stream(w, limit);
    }
};

const Sink = struct {
    io: Io,
    root: Io.Dir,
    report: ?*EntryReport,
    strip: u32 = 0,
    normalize: bool = false,
    refuse_links: bool = false,
    exclude: []const []const u8 = &.{},
    limits: Limits = .{},
    bytes: u64 = 0,
    entries: u64 = 0,
    parent: ?Parent = null,

    const Parent = struct {
        dir: Io.Dir,
        path: [Io.Dir.max_path_bytes]u8 = undefined,
        len: usize,
    };

    fn place(s: *const Sink, rel: []const u8) ?[]const u8 {
        const out = if (s.strip == 0) rel else stripComponents(rel, s.strip) orelse return null;
        for (s.exclude) |g| {
            if (glob_match.match(g, out)) return null;
        }
        return out;
    }

    fn note(s: *Sink, entry_name: []const u8) error{ArchiveTooManyEntries}!void {
        if (s.report) |r| r.set(entry_name);
        try s.count();
    }

    fn count(s: *Sink) error{ArchiveTooManyEntries}!void {
        s.entries += 1;
        if (s.entries > s.limits.max_entries) return error.ArchiveTooManyEntries;
    }

    fn reserve(s: *Sink, size: u64) error{ArchiveTooLarge}!void {
        if (size > s.limits.max_bytes - s.bytes) return error.ArchiveTooLarge;
        s.bytes += size;
    }

    fn deinit(s: *Sink) void {
        if (s.parent) |p| p.dir.close(s.io);
        s.parent = null;
    }

    fn walkNoFollow(s: *Sink, from: Io.Dir, rel: []const u8) !Io.Dir {
        var cur = from;
        errdefer if (cur.handle != from.handle) cur.close(s.io);
        var it = std.mem.splitScalar(u8, rel, '/');
        while (it.next()) |comp| {
            if (comp.len == 0) continue;
            if (cur.createDir(s.io, comp, .default_dir)) {
                try s.count();
            } else |err| switch (err) {
                error.PathAlreadyExists => {},
                else => return err,
            }
            const next = cur.openDir(s.io, comp, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.SymLinkLoop, error.NotDir => return error.ArchiveEntryThroughSymlink,
                else => return err,
            };
            if (cur.handle != from.handle) cur.close(s.io);
            cur = next;
        }
        return cur;
    }

    fn openDirNoFollow(s: *Sink, rel: []const u8) !Io.Dir {
        if (rel.len == 0) return s.root;
        if (s.parent) |p| {
            const cached = p.path[0..p.len];
            if (std.mem.eql(u8, rel, cached)) return p.dir;
            if (rel.len > cached.len and rel[cached.len] == '/' and std.mem.startsWith(u8, rel, cached)) {
                const dir = try s.walkNoFollow(p.dir, rel[cached.len + 1 ..]);
                return s.remember(rel, dir);
            }
        }
        return s.remember(rel, try s.walkNoFollow(s.root, rel));
    }

    fn remember(s: *Sink, rel: []const u8, dir: Io.Dir) Io.Dir {
        if (dir.handle == s.root.handle) return dir;
        if (s.parent) |old| if (old.dir.handle != dir.handle) old.dir.close(s.io);
        var p: Parent = .{ .dir = dir, .len = rel.len };
        @memcpy(p.path[0..rel.len], rel);
        s.parent = p;
        return dir;
    }

    fn makeDir(s: *Sink, rel: []const u8) !void {
        _ = try s.openDirNoFollow(rel);
    }

    fn writeFile(s: *Sink, rel: []const u8, mode: u32, ctx: anytype, comptime pump: fn (@TypeOf(ctx), *Io.Writer) anyerror!void) !void {
        if (rel.len == 0) return error.ArchiveEntryPathUnsafe;
        const parent = try s.openDirNoFollow(Io.Dir.path.dirnamePosix(rel) orelse "");
        var file = parent.createFile(s.io, Io.Dir.path.basenamePosix(rel), .{ .exclusive = !s.normalize, .permissions = permissionsFor(mode) }) catch |err| return switch (err) {
            error.PathAlreadyExists => error.ArchiveEntryExists,
            else => err,
        };
        defer file.close(s.io);
        if (s.normalize) try file.setPermissions(s.io, .fromMode(@intCast(normalizedFileMode(mode))));
        var buf: [64 * 1024]u8 = undefined;
        var fw = file.writer(s.io, &buf);
        pump(ctx, &fw.interface) catch |err| {
            if (err == error.WriteFailed) if (fw.err) |e| return e;
            return err;
        };
        fw.interface.flush() catch |err| return fw.err orelse err;
    }

    fn makeSymlink(s: *Sink, rel: []const u8, target: []const u8) !void {
        if (rel.len == 0) return error.ArchiveEntryPathUnsafe;
        if (s.refuse_links) return error.ArchiveLinkRefused;
        try checkSymlinkTarget(rel, target);
        const parent = try s.openDirNoFollow(Io.Dir.path.dirnamePosix(rel) orelse "");
        parent.symLink(s.io, target, Io.Dir.path.basenamePosix(rel), .{}) catch |err| return switch (err) {
            error.PathAlreadyExists => error.ArchiveEntryExists,
            else => err,
        };
    }
};

fn extractTar(sink: *Sink, reader: *Io.Reader) !void {
    if (sink.limits.max_bytes == std.math.maxInt(u64)) return extractTarFrom(sink, reader);
    var buf: [16 * 1024]u8 = undefined;
    var limited = reader.limited(.limited64(sink.limits.max_bytes), &buf);
    extractTarFrom(sink, &limited.interface) catch |err| {
        if (limited.remaining == .nothing) return error.ArchiveTooLarge;
        return err;
    };
}

fn extractTarFrom(sink: *Sink, reader: *Io.Reader) !void {
    var name_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    var link_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    var clean_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    var it: std.tar.Iterator = .init(reader, .{ .file_name_buffer = &name_buf, .link_name_buffer = &link_buf });
    while (true) {
        const next = it.next() catch |err| return switch (err) {
            error.TarUnsupportedHeader => error.UnsupportedArchiveEntry,
            else => err,
        };
        const entry = next orelse break;
        try sink.note(entry.name);
        const rel = sink.place(try cleanEntryPath(&clean_buf, entry.name)) orelse continue;
        if (sink.normalize and entry.kind != .file) continue;
        switch (entry.kind) {
            .directory => try sink.makeDir(rel),
            .sym_link => try sink.makeSymlink(rel, entry.link_name),
            .file => {
                const Pump = struct {
                    it: *std.tar.Iterator,
                    entry: std.tar.Iterator.File,
                    fn run(p: @This(), w: *Io.Writer) anyerror!void {
                        try p.it.streamRemaining(p.entry, w);
                    }
                };
                try sink.reserve(entry.size);
                try sink.writeFile(rel, entry.mode, Pump{ .it = &it, .entry = entry }, Pump.run);
            },
        }
    }
    if (sink.report) |r| r.len = 0;
}

const unix_hosts = [_]u8{ 3, 19 };
const s_ifmt: u32 = 0o170000;
const s_ifdir: u32 = 0o040000;
const s_iflnk: u32 = 0o120000;

fn extractZip(sink: *Sink, fr: *Io.File.Reader) !void {
    var name_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    var clean_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    var link_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    var it = try std.zip.Iterator.init(fr);
    while (try it.next()) |entry| {
        const raw = entry.getFilename(fr, &name_buf, .{}) catch |err| {
            if (entry.filename_len <= name_buf.len) if (sink.report) |r| r.set(name_buf[0..entry.filename_len]);
            return switch (err) {
                error.ZipBadFilename, error.ZipFilenameHasBackslash => error.ArchiveEntryPathUnsafe,
                else => err,
            };
        };
        try sink.note(raw);
        try fr.seekTo(entry.header_zip_offset);
        const cdh = fr.interface.takeStruct(std.zip.CentralDirectoryFileHeader, .little) catch |err|
            return readErr(err, fr);
        const host: u8 = @truncate(cdh.version_made_by >> 8);
        const mode: u32 = if (std.mem.findScalar(u8, &unix_hosts, host) != null) cdh.external_file_attributes >> 16 else 0;
        const rel = sink.place(try cleanEntryPath(&clean_buf, raw)) orelse continue;
        const is_dir = raw[raw.len - 1] == '/' or mode & s_ifmt == s_ifdir;
        if (sink.normalize and (is_dir or mode & s_ifmt == s_iflnk)) continue;

        if (is_dir) {
            try sink.makeDir(rel);
        } else if (mode & s_ifmt == s_iflnk) {
            if (entry.uncompressed_size > link_buf.len) return error.ArchiveSymlinkEscapes;
            var w: Io.Writer = .fixed(&link_buf);
            try entry.extractTo(fr, &w);
            try sink.makeSymlink(rel, w.buffered());
        } else if (mode & s_ifmt == 0 or mode & s_ifmt == 0o100000) {
            const Pump = struct {
                entry: std.zip.Iterator.Entry,
                fr: *Io.File.Reader,
                fn run(p: @This(), w: *Io.Writer) anyerror!void {
                    try p.entry.extractTo(p.fr, w);
                }
            };
            try sink.reserve(entry.uncompressed_size);
            try sink.writeFile(rel, mode, Pump{ .entry = entry, .fr = fr }, Pump.run);
        } else return error.UnsupportedArchiveEntry;
    }
    if (sink.report) |r| r.len = 0;
}

const testing = std.testing;

pub const TestEntry = struct {
    name: []const u8,
    data: []const u8 = "",
    mode: u32 = 0o644,
    kind: enum { file, dir, symlink } = .file,
};

fn buildTar(gpa: Allocator, entries: []const TestEntry) ![]u8 {
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var tw: std.tar.Writer = .{ .underlying_writer = &out.writer };
    for (entries) |e| switch (e.kind) {
        .file => try tw.writeFileBytes(e.name, e.data, .{ .mode = e.mode }),
        .dir => try tw.writeDir(e.name, .{ .mode = 0o755 }),
        .symlink => try tw.writeLink(e.name, e.data, .{ .mode = 0o777 }),
    };
    try tw.finishPedantically();
    return out.toOwnedSlice();
}

fn deflate(gpa: Allocator, data: []const u8, container: flate.Container) ![]u8 {
    var out: Io.Writer.Allocating = try .initCapacity(gpa, 64);
    defer out.deinit();
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    const c = try gpa.create(flate.Compress);
    defer gpa.destroy(c);
    c.* = try .init(&out.writer, window, container, .default);
    try c.writer.writeAll(data);
    try c.finish();
    return out.toOwnedSlice();
}

fn zstdStored(gpa: Allocator, data: []const u8) ![]u8 {
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    try w.writeInt(u32, 0xFD2FB528, .little);
    try w.writeByte(0xA0);
    try w.writeInt(u32, @intCast(data.len), .little);
    var rest = data;
    while (true) {
        const n = @min(rest.len, 64 * 1024);
        const last: u24 = @intFromBool(n == rest.len);
        try w.writeInt(u24, last | (@as(u24, @intCast(n)) << 3), .little);
        try w.writeAll(rest[0..n]);
        rest = rest[n..];
        if (last == 1) break;
    }
    return out.toOwnedSlice();
}

fn xzStored(gpa: Allocator, data: []const u8) ![]u8 {
    const Crc32 = std.hash.Crc32;
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll("\xfd7zXZ\x00");
    const stream_flags = [2]u8{ 0, 0 };
    try w.writeAll(&stream_flags);
    try w.writeInt(u32, Crc32.hash(&stream_flags), .little);

    const block_header = [8]u8{ 0x02, 0x00, 0x21, 0x01, 0x00, 0, 0, 0 };
    try w.writeAll(&block_header);
    try w.writeInt(u32, Crc32.hash(&block_header), .little);
    var packed_len: usize = 0;
    var rest = data;
    var first = true;
    while (rest.len > 0) {
        const n = @min(rest.len, 64 * 1024);
        try w.writeByte(if (first) 0x01 else 0x02);
        try w.writeInt(u16, @intCast(n - 1), .big);
        try w.writeAll(rest[0..n]);
        packed_len += 3 + n;
        rest = rest[n..];
        first = false;
    }
    try w.writeByte(0x00);
    packed_len += 1;
    const unpadded = block_header.len + 4 + packed_len;
    try w.splatByteAll(0, (4 - unpadded % 4) % 4);

    var index: Io.Writer.Allocating = .init(gpa);
    defer index.deinit();
    try index.writer.writeByte(0);
    try index.writer.writeUleb128(@as(u64, 1));
    try index.writer.writeUleb128(@as(u64, unpadded));
    try index.writer.writeUleb128(@as(u64, data.len));
    try index.writer.splatByteAll(0, (4 - index.written().len % 4) % 4);
    try w.writeAll(index.written());
    try w.writeInt(u32, Crc32.hash(index.written()), .little);

    var footer: [6]u8 = undefined;
    std.mem.writeInt(u32, footer[0..4], @intCast((index.written().len + 4) / 4 - 1), .little);
    footer[4..6].* = stream_flags;
    try w.writeInt(u32, Crc32.hash(&footer), .little);
    try w.writeAll(&footer);
    try w.writeAll("YZ");
    return out.toOwnedSlice();
}

fn buildZip(gpa: Allocator, entries: []const TestEntry) ![]u8 {
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var central: Io.Writer.Allocating = .init(gpa);
    defer central.deinit();
    const w = &out.writer;
    const cw = &central.writer;
    for (entries) |e| {
        const name = if (e.kind == .dir) try std.fmt.allocPrint(gpa, "{s}/", .{e.name}) else try gpa.dupe(u8, e.name);
        defer gpa.free(name);
        const deflated = e.kind == .file;
        const body = if (deflated) try deflate(gpa, e.data, .raw) else try gpa.dupe(u8, e.data);
        defer gpa.free(body);
        const method: u16 = if (deflated) 8 else 0;
        const mode: u32 = switch (e.kind) {
            .file => 0o100000 | e.mode,
            .dir => 0o040755,
            .symlink => 0o120777,
        };
        const crc = std.hash.Crc32.hash(e.data);
        const offset: u32 = @intCast(out.written().len);

        try w.writeAll(&std.zip.local_file_header_sig);
        inline for (.{ u16, u16, u16, u16, u16, u32, u32, u32, u16, u16 }, .{ 20, 0, method, 0, 0x21, crc, body.len, e.data.len, name.len, 0 }) |T, v|
            try w.writeInt(T, @intCast(v), .little);
        try w.writeAll(name);
        try w.writeAll(body);

        try cw.writeAll(&std.zip.central_file_header_sig);
        inline for (
            .{ u16, u16, u16, u16, u16, u16, u32, u32, u32, u16, u16, u16, u16, u16, u32, u32 },
            .{ (3 << 8) | 20, 20, 0, method, 0, 0x21, crc, body.len, e.data.len, name.len, 0, 0, 0, 0, mode << 16, offset },
        ) |T, v| try cw.writeInt(T, @intCast(v), .little);
        try cw.writeAll(name);
    }
    const cd_offset = out.written().len;
    try w.writeAll(central.written());
    try w.writeAll(&std.zip.end_record_sig);
    inline for (.{ u16, u16, u16, u16, u32, u32, u16 }, .{ 0, 0, entries.len, entries.len, central.written().len, cd_offset, 0 }) |T, v|
        try w.writeInt(T, @intCast(v), .little);
    return out.toOwnedSlice();
}

pub fn buildArchive(gpa: Allocator, format: Format, entries: []const TestEntry) ![]u8 {
    if (format == .zip) return buildZip(gpa, entries);
    const tar = try buildTar(gpa, entries);
    if (format == .tar) return tar;
    defer gpa.free(tar);
    return switch (format) {
        .tar_gz => deflate(gpa, tar, .gzip),
        .tar_xz => xzStored(gpa, tar),
        .tar_zst => zstdStored(gpa, tar),
        .zip, .tar => unreachable,
    };
}

fn extractBytes(tmp: *testing.TmpDir, bytes: []const u8, format: Format, report: ?*EntryReport) !void {
    return extractBytesWith(tmp, bytes, format, report, .{});
}

fn extractBytesWith(tmp: *testing.TmpDir, bytes: []const u8, format: Format, report: ?*EntryReport, options: ExtractOptions) !void {
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "archive", .data = bytes });
    var file = try tmp.dir.openFile(io, "archive", .{});
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var fr = file.reader(io, &buf);
    try tmp.dir.createDirPath(io, "out");
    var out = try tmp.dir.openDir(io, "out", .{});
    defer out.close(io);
    try extractWith(io, testing.allocator, &fr, format, out, report, options);
}

fn isExecutable(dir: Io.Dir, sub_path: []const u8) !bool {
    const st = try dir.statFile(testing.io, sub_path, .{});
    return st.permissions.toMode() & 0o100 != 0;
}

test "formatFromName and formatFromMagic recognize every supported archive" {
    try testing.expectEqual(Format.zip, formatFromName("https://x/tofu_1.8.0_linux_amd64.zip").?);
    try testing.expectEqual(Format.tar_gz, formatFromName("https://x/tofu_1.8.0_darwin_arm64.TAR.GZ?raw=1").?);
    try testing.expectEqual(Format.tar_gz, formatFromName("a.tgz#frag").?);
    try testing.expectEqual(Format.tar_xz, formatFromName("a.tar.xz").?);
    try testing.expectEqual(Format.tar_zst, formatFromName("a.tar.zst").?);
    try testing.expectEqual(Format.tar, formatFromName("a.tar").?);
    try testing.expectEqual(@as(?Format, null), formatFromName("https://x/download?file=a.zip.sig"));

    const gpa = testing.allocator;
    for ([_]Format{ .zip, .tar, .tar_gz, .tar_xz, .tar_zst }) |f| {
        const bytes = try buildArchive(gpa, f, &.{.{ .name = "a", .data = "x" }});
        defer gpa.free(bytes);
        try testing.expectEqual(f, formatFromMagic(bytes[0..@min(bytes.len, magic_len)]).?);
        try testing.expectEqual(f, detectFormat("https://x/download?id=1", bytes[0..@min(bytes.len, magic_len)]).?);
    }
    try testing.expectEqual(@as(?Format, null), formatFromMagic("#!/bin/sh\n"));
}

test "stripComponents drops leading components and skips entries that vanish" {
    try testing.expectEqualStrings("bin/bun", stripComponents("package/bin/bun", 1).?);
    try testing.expectEqualStrings("a/b", stripComponents("a/b", 0).?);
    try testing.expect(stripComponents("package", 1) == null);
    try testing.expect(stripComponents("package/bin", 2) == null);
}

test "extractWith merges archives into one directory, skips excluded entries and refuses collisions" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "out");
    var out = try tmp.dir.openDir(io, "out", .{});
    defer out.close(io);

    const archives = [_][]const TestEntry{
        &.{
            .{ .name = "rustc-1/rustc/bin/rustc", .data = "rustc", .mode = 0o755 },
            .{ .name = "rustc-1/rustc/manifest.in", .data = "file:bin/rustc" },
            .{ .name = "rustc-1/install.sh", .data = "#!/bin/sh" },
        },
        &.{
            .{ .name = "cargo-1/cargo/bin/", .kind = .dir },
            .{ .name = "cargo-1/cargo/bin/cargo", .data = "cargo", .mode = 0o755 },
            .{ .name = "cargo-1/cargo/manifest.in", .data = "file:bin/cargo" },
            .{ .name = "cargo-1/cargo/share/doc/cargo/README", .data = "doc" },
        },
    };
    const excludes = [_][]const []const u8{ &.{"manifest.in"}, &.{ "manifest.in", "share/**" } };
    for (archives, excludes) |entries, ex| {
        const bytes = try buildArchive(gpa, .tar_xz, entries);
        defer gpa.free(bytes);
        try tmp.dir.writeFile(io, .{ .sub_path = "a.tar.xz", .data = bytes });
        var f = try tmp.dir.openFile(io, "a.tar.xz", .{});
        defer f.close(io);
        var buf: [4096]u8 = undefined;
        var fr = f.reader(io, &buf);
        try extractWith(io, gpa, &fr, .tar_xz, out, null, .{ .strip_components = 2, .exclude = ex });
    }
    const cargo = try out.readFileAlloc(io, "bin/cargo", gpa, .limited(64));
    defer gpa.free(cargo);
    try testing.expectEqualStrings("cargo", cargo);
    try testing.expect(try isExecutable(out, "bin/rustc"));
    try testing.expectError(error.FileNotFound, out.statFile(io, "manifest.in", .{}));
    try testing.expectError(error.FileNotFound, out.statFile(io, "share", .{}));

    const again = try buildArchive(gpa, .tar_xz, &.{
        .{ .name = "std-1/std/manifest.in", .data = "file:lib/x" },
    });
    defer gpa.free(again);
    try tmp.dir.writeFile(io, .{ .sub_path = "b.tar.xz", .data = again });
    try tmp.dir.createDirPath(io, "out2");
    var out2 = try tmp.dir.openDir(io, "out2", .{});
    defer out2.close(io);
    try out2.writeFile(io, .{ .sub_path = "manifest.in", .data = "earlier" });
    var bf = try tmp.dir.openFile(io, "b.tar.xz", .{});
    defer bf.close(io);
    var bbuf: [4096]u8 = undefined;
    var bfr = bf.reader(io, &bbuf);
    var report: EntryReport = .{};
    try testing.expectError(error.ArchiveEntryExists, extractWith(io, gpa, &bfr, .tar_xz, out2, &report, .{ .strip_components = 2 }));
    try testing.expectEqualStrings("std-1/std/manifest.in", report.name().?);
}

test "extractWith strip_components drops the top-level directory and keeps links inside" {
    const gpa = testing.allocator;
    const io = testing.io;
    const tgz = try buildArchive(gpa, .tar_gz, &.{
        .{ .name = "zig-1.0/", .kind = .dir },
        .{ .name = "zig-1.0/zig", .data = "bin", .mode = 0o755 },
        .{ .name = "zig-1.0/lib/std.zig", .data = "std" },
        .{ .name = "zig-1.0/lib/alias.zig", .data = "std.zig", .kind = .symlink },
    });
    defer gpa.free(tgz);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.tgz", .data = tgz });
    var f = try tmp.dir.openFile(io, "a.tgz", .{});
    defer f.close(io);
    var buf: [4096]u8 = undefined;
    var fr = f.reader(io, &buf);
    try tmp.dir.createDirPath(io, "out");
    var out = try tmp.dir.openDir(io, "out", .{});
    defer out.close(io);
    try extractWith(io, gpa, &fr, .tar_gz, out, null, .{ .strip_components = 1 });
    const zig = try out.readFileAlloc(io, "zig", gpa, .limited(64));
    defer gpa.free(zig);
    try testing.expectEqualStrings("bin", zig);
    const alias = try out.readFileAlloc(io, "lib/alias.zig", gpa, .limited(64));
    defer gpa.free(alias);
    try testing.expectEqualStrings("std", alias);
    try testing.expectError(error.FileNotFound, out.statFile(io, "zig-1.0", .{}));
}

test "extractWith normalize unpacks only regular files, lets duplicates replace, and normalizes modes" {
    const gpa = testing.allocator;
    const io = testing.io;
    for ([_]Format{ .tar_gz, .zip }) |format| {
        const bytes = try buildArchive(gpa, format, &.{
            .{ .name = "core/", .kind = .dir },
            .{ .name = "core/empty/", .kind = .dir },
            .{ .name = "core/package.json", .data = "old", .mode = 0o600 },
            .{ .name = "core/bin/cli", .data = "x", .mode = 0o700 },
            .{ .name = "core/lib/link.js", .data = "../package.json", .kind = .symlink },
            .{ .name = "core/package.json", .data = "new", .mode = 0o640 },
        });
        defer gpa.free(bytes);
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "a", .data = bytes });
        var f = try tmp.dir.openFile(io, "a", .{});
        defer f.close(io);
        var buf: [4096]u8 = undefined;
        var fr = f.reader(io, &buf);
        try tmp.dir.createDirPath(io, "out");
        var out = try tmp.dir.openDir(io, "out", .{});
        defer out.close(io);
        try extractWith(io, gpa, &fr, format, out, null, .{ .strip_components = 1, .normalize = true });
        const pkg = try out.readFileAlloc(io, "package.json", gpa, .limited(64));
        defer gpa.free(pkg);
        try testing.expectEqualStrings("new", pkg);
        try testing.expectError(error.FileNotFound, out.statFile(io, "lib/link.js", .{}));
        try testing.expectError(error.FileNotFound, out.statFile(io, "empty", .{}));
        if (Io.File.Permissions.has_executable_bit) {
            try testing.expectEqual(@as(u32, 0o644), (try out.statFile(io, "package.json", .{})).permissions.toMode() & 0o777);
            try testing.expectEqual(@as(u32, 0o744), (try out.statFile(io, "bin/cli", .{})).permissions.toMode() & 0o777);
        }
    }
}

test "extract reports the archive file's underlying read error for every format" {
    const gpa = testing.allocator;
    const io = testing.io;
    for (std.enums.values(Format)) |format| {
        const bytes = try buildArchive(gpa, format, &.{.{ .name = "f", .data = "x" }});
        defer gpa.free(bytes);
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "a", .data = bytes });
        var f = try tmp.dir.openFile(io, "a", .{ .mode = .write_only });
        defer f.close(io);
        var buf: [4096]u8 = undefined;
        var fr = f.reader(io, &buf);
        try tmp.dir.createDirPath(io, "out");
        var out = try tmp.dir.openDir(io, "out", .{});
        defer out.close(io);
        const err = if (extractWith(io, gpa, &fr, format, out, null, .{})) error.Unexpected else |e| e;
        testing.expectEqual(error.NotOpenForReading, err) catch |e| {
            std.debug.print("{t}: {t}\n", .{ format, err });
            return e;
        };
    }
}

test "cleanEntryPath normalizes names and rejects absolute and parent components" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("bin/tool", try cleanEntryPath(&buf, "./bin//tool"));
    try testing.expectEqualStrings("", try cleanEntryPath(&buf, "./"));
    try testing.expectEqualStrings("dir", try cleanEntryPath(&buf, "dir/"));
    try testing.expectError(error.ArchiveEntryPathUnsafe, cleanEntryPath(&buf, "../evil"));
    try testing.expectError(error.ArchiveEntryPathUnsafe, cleanEntryPath(&buf, "a/../../evil"));
    try testing.expectError(error.ArchiveEntryPathUnsafe, cleanEntryPath(&buf, "a/.."));
    try testing.expectError(error.ArchiveEntryPathUnsafe, cleanEntryPath(&buf, "/etc/passwd"));
    try testing.expectError(error.ArchiveEntryPathUnsafe, cleanEntryPath(&buf, "a\x00b"));
}

test "checkSymlinkTarget allows links that stay inside and refuses escaping ones" {
    try checkSymlinkTarget("bin/tool", "../libexec/tool");
    try checkSymlinkTarget("lib/libfoo.so", "libfoo.so.1");
    try checkSymlinkTarget("a/b/c", "../../x");
    try checkSymlinkTarget("current", ".");
    try testing.expectError(error.ArchiveSymlinkEscapes, checkSymlinkTarget("bin/tool", "../../etc/passwd"));
    try testing.expectError(error.ArchiveSymlinkEscapes, checkSymlinkTarget("evil", ".."));
    try testing.expectError(error.ArchiveSymlinkEscapes, checkSymlinkTarget("bin/tool", "/usr/bin/env"));
    try testing.expectError(error.ArchiveSymlinkEscapes, checkSymlinkTarget("a/b", "x/../y"));
}

test "extract unpacks every format and keeps executable bits and in-tree symlinks" {
    const gpa = testing.allocator;
    const io = testing.io;
    const big = try gpa.alloc(u8, 150_001);
    defer gpa.free(big);
    for (big, 0..) |*b, i| b.* = @truncate(i *% 31);

    const entries = [_]TestEntry{
        .{ .name = "tool-1.0", .kind = .dir },
        .{ .name = "tool-1.0/bin/tool", .data = "#!/bin/sh\necho hi\n", .mode = 0o755 },
        .{ .name = "tool-1.0/share/README", .data = "docs\n", .mode = 0o644 },
        .{ .name = "tool-1.0/share/big.bin", .data = big },
        .{ .name = "tool-1.0/bin/tool-link", .data = "tool", .kind = .symlink },
        .{ .name = "tool-1.0/doc", .data = "../tool-1.0/share", .kind = .symlink },
    };
    for ([_]Format{ .zip, .tar, .tar_gz, .tar_xz, .tar_zst }) |f| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const bytes = try buildArchive(gpa, f, &entries);
        defer gpa.free(bytes);
        try extractBytes(&tmp, bytes, f, null);

        var out = try tmp.dir.openDir(io, "out/tool-1.0", .{});
        defer out.close(io);
        const tool = try out.readFileAlloc(io, "bin/tool", gpa, .limited(1024));
        defer gpa.free(tool);
        try testing.expectEqualStrings("#!/bin/sh\necho hi\n", tool);
        const big_out = try out.readFileAlloc(io, "share/big.bin", gpa, .unlimited);
        defer gpa.free(big_out);
        try testing.expectEqualSlices(u8, big, big_out);
        if (Io.File.Permissions.has_executable_bit) {
            try testing.expect(try isExecutable(out, "bin/tool"));
            try testing.expect(!try isExecutable(out, "share/README"));
        }
        var link_buf: [64]u8 = undefined;
        try testing.expectEqualStrings("tool", link_buf[0..try out.readLink(io, "bin/tool-link", &link_buf)]);
        const via_link = try out.readFileAlloc(io, "doc/README", gpa, .limited(64));
        defer gpa.free(via_link);
        try testing.expectEqualStrings("docs\n", via_link);
    }
}

test "extract rejects path traversal, absolute paths, escaping symlinks and writes through symlinks" {
    const gpa = testing.allocator;
    const io = testing.io;
    const Case = struct { entries: []const TestEntry, err: anyerror, bad: []const u8 };
    const cases = [_]Case{
        .{ .entries = &.{.{ .name = "../evil", .data = "x" }}, .err = error.ArchiveEntryPathUnsafe, .bad = "../evil" },
        .{ .entries = &.{.{ .name = "ok/../../evil", .data = "x" }}, .err = error.ArchiveEntryPathUnsafe, .bad = "ok/../../evil" },
        .{ .entries = &.{.{ .name = "/tmp/evil", .data = "x" }}, .err = error.ArchiveEntryPathUnsafe, .bad = "/tmp/evil" },
        .{ .entries = &.{.{ .name = "link", .data = "../..", .kind = .symlink }}, .err = error.ArchiveSymlinkEscapes, .bad = "link" },
        .{ .entries = &.{.{ .name = "link", .data = "/etc", .kind = .symlink }}, .err = error.ArchiveSymlinkEscapes, .bad = "link" },
        .{
            .entries = &.{ .{ .name = "real", .kind = .dir }, .{ .name = "link", .data = "real", .kind = .symlink }, .{ .name = "link/x", .data = "x" } },
            .err = error.ArchiveEntryThroughSymlink,
            .bad = "link/x",
        },
    };
    for ([_]Format{ .zip, .tar, .tar_gz }) |f| for (cases) |c| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const bytes = try buildArchive(gpa, f, c.entries);
        defer gpa.free(bytes);
        var report: EntryReport = .{};
        try testing.expectError(c.err, extractBytes(&tmp, bytes, f, &report));
        try testing.expectEqualStrings(c.bad, report.name().?);
        try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "evil", .{}));
        try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "real/x", .{}));
        try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "out/real/x", .{}));
    };
}

test "extractWith refuse_links fails on an in-tree symlink, naming it, and still unpacks files and directories" {
    const gpa = testing.allocator;
    const io = testing.io;
    for ([_]Format{ .zip, .tar, .tar_gz }) |f| {
        const plain = try buildArchive(gpa, f, &.{ .{ .name = "m/", .kind = .dir }, .{ .name = "m/a.go", .data = "package m" } });
        defer gpa.free(plain);
        const linked = try buildArchive(gpa, f, &.{ .{ .name = "m/a.go", .data = "package m" }, .{ .name = "m/injected.go", .data = "a.go", .kind = .symlink } });
        defer gpa.free(linked);
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "plain", .data = plain });
        try tmp.dir.writeFile(io, .{ .sub_path = "linked", .data = linked });
        for ([_][]const u8{ "plain", "linked" }) |name| {
            try tmp.dir.createDirPath(io, "out");
            var out = try tmp.dir.openDir(io, "out", .{});
            defer out.close(io);
            var file = try tmp.dir.openFile(io, name, .{});
            defer file.close(io);
            var buf: [4096]u8 = undefined;
            var reader = file.reader(io, &buf);
            var report: EntryReport = .{};
            const got = extractWith(io, gpa, &reader, f, out, &report, .{ .refuse_links = true });
            if (std.mem.eql(u8, name, "plain")) {
                try got;
                const data = try out.readFileAlloc(io, "m/a.go", gpa, .limited(64));
                defer gpa.free(data);
                try testing.expectEqualStrings("package m", data);
                try tmp.dir.deleteTree(io, "out");
            } else {
                try testing.expectError(error.ArchiveLinkRefused, got);
                try testing.expectEqualStrings("m/injected.go", report.name().?);
                try testing.expectError(error.FileNotFound, out.statFile(io, "m/injected.go", .{}));
            }
        }
    }
}

test "extract places entries whose parents come in any order and refuses a symlink below the last parent" {
    const gpa = testing.allocator;
    const io = testing.io;
    const entries = [_]TestEntry{
        .{ .name = "a/b/one", .data = "1" },
        .{ .name = "a/b/c/d/two", .data = "2" },
        .{ .name = "a/b/three", .data = "3" },
        .{ .name = "ab/four", .data = "4" },
        .{ .name = "a/five", .data = "5" },
        .{ .name = "six", .data = "6" },
        .{ .name = "a/b/c/d/seven", .data = "7" },
        .{ .name = "a/b/c/d", .kind = .dir },
    };
    for ([_]Format{ .zip, .tar }) |f| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const bytes = try buildArchive(gpa, f, &entries);
        defer gpa.free(bytes);
        try extractBytes(&tmp, bytes, f, null);
        for (entries) |e| {
            if (e.kind != .file) continue;
            var path_buf: [64]u8 = undefined;
            const got = try tmp.dir.readFileAlloc(io, try std.fmt.bufPrint(&path_buf, "out/{s}", .{e.name}), gpa, .limited(8));
            defer gpa.free(got);
            try testing.expectEqualStrings(e.data, got);
        }
    }

    const escapes = [_]TestEntry{
        .{ .name = "real/x", .data = "x" },
        .{ .name = "a/b/y", .data = "y" },
        .{ .name = "a/b/up", .data = "../../real", .kind = .symlink },
        .{ .name = "a/b/up/z", .data = "z" },
    };
    for ([_]Format{ .zip, .tar }) |f| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const bytes = try buildArchive(gpa, f, &escapes);
        defer gpa.free(bytes);
        var report: EntryReport = .{};
        try testing.expectError(error.ArchiveEntryThroughSymlink, extractBytes(&tmp, bytes, f, &report));
        try testing.expectEqualStrings("a/b/up/z", report.name().?);
        try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "out/real/z", .{}));
    }
}

test "extractWith limits refuse an archive over its byte, entry or zstd window budget before writing past it, and accept one that fits" {
    const gpa = testing.allocator;
    const io = testing.io;
    const entries = [_]TestEntry{
        .{ .name = "m/", .kind = .dir },
        .{ .name = "m/a.txt", .data = &@as([600]u8, @splat('a')) },
        .{ .name = "m/b.txt", .data = &@as([600]u8, @splat('b')) },
    };
    const Case = struct { limits: Limits, err: ?anyerror, entry: ?[]const u8 = null };
    const cases = [_]Case{
        .{ .limits = .{ .max_bytes = 1 << 20, .max_entries = 4, .max_xz_memory = 1 << 20 }, .err = null },
        .{ .limits = .{ .max_bytes = 1199 }, .err = error.ArchiveTooLarge },
        .{ .limits = .{ .max_bytes = 599 }, .err = error.ArchiveTooLarge },
        .{ .limits = .{ .max_entries = 3 }, .err = error.ArchiveTooManyEntries, .entry = "m/b.txt" },
    };
    for ([_]Format{ .zip, .tar, .tar_gz, .tar_xz, .tar_zst }) |f| {
        const bytes = try buildArchive(gpa, f, &entries);
        defer gpa.free(bytes);
        for (cases) |case| {
            var tmp = testing.tmpDir(.{});
            defer tmp.cleanup();
            var report: EntryReport = .{};
            const got = extractBytesWith(&tmp, bytes, f, &report, .{ .limits = case.limits });
            if (case.err) |want| {
                try testing.expectError(want, got);
                if (case.entry) |e| try testing.expectEqualStrings(e, report.name().?);
                try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "out/m/b.txt", .{}));
            } else {
                try got;
                const data = try tmp.dir.readFileAlloc(io, "out/m/b.txt", gpa, .limited(1024));
                defer gpa.free(data);
                try testing.expectEqualStrings(entries[2].data, data);
            }
        }
    }

    const zst = try buildArchive(gpa, .tar_zst, &entries);
    defer gpa.free(zst);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try testing.expectError(error.ArchiveWindowTooLarge, extractBytesWith(&tmp, zst, .tar_zst, null, .{ .limits = .{ .max_zstd_window_len = 1024 } }));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "out/m/a.txt", .{}));
}

test "extractWith limits charge the tar stream for skipped entries, the directories an entry creates and the xz decompressor's memory" {
    const gpa = testing.allocator;
    const big = [_]TestEntry{
        .{ .name = "skip/big.bin", .data = &@as([8192]u8, @splat('x')) },
        .{ .name = "m/a.txt", .data = "a" },
    };
    for ([_]Format{ .tar, .tar_gz, .tar_xz, .tar_zst }) |f| {
        const bytes = try buildArchive(gpa, f, &big);
        defer gpa.free(bytes);
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try testing.expectError(error.ArchiveTooLarge, extractBytesWith(&tmp, bytes, f, null, .{ .exclude = &.{"skip/**"}, .limits = .{ .max_bytes = 4096 } }));
        var fits = testing.tmpDir(.{});
        defer fits.cleanup();
        try extractBytesWith(&fits, bytes, f, null, .{ .exclude = &.{"skip/**"}, .limits = .{ .max_bytes = 1 << 20 } });
    }

    const deep = [_]TestEntry{.{ .name = "a/b/c/d/e/f.txt", .data = "f" }};
    for ([_]Format{ .zip, .tar }) |f| {
        const bytes = try buildArchive(gpa, f, &deep);
        defer gpa.free(bytes);
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try testing.expectError(error.ArchiveTooManyEntries, extractBytesWith(&tmp, bytes, f, null, .{ .limits = .{ .max_entries = 5 } }));
        var fits = testing.tmpDir(.{});
        defer fits.cleanup();
        try extractBytesWith(&fits, bytes, f, null, .{ .limits = .{ .max_entries = 6 } });
    }

    const xz = try buildArchive(gpa, .tar_xz, &big);
    defer gpa.free(xz);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try testing.expectError(error.ArchiveTooLarge, extractBytesWith(&tmp, xz, .tar_xz, null, .{ .limits = .{ .max_xz_memory = 4096 } }));
}

test "zstdWindowLen refuses a window over its limit, never falls back past it, and the unverified limit refuses 256 MiB that the default accepts" {
    var head: [32]u8 = undefined;
    var w: Io.Writer = .fixed(&head);
    try w.writeInt(u32, 0xFD2FB528, .little);
    try w.writeByte(0x00);
    try w.writeByte((28 - 10) << 3);
    try testing.expectError(error.ArchiveWindowTooLarge, zstdWindowLen(w.buffered(), unverified_limits.max_zstd_window_len));
    try testing.expectEqual(@as(u32, 1 << 28), try zstdWindowLen(w.buffered(), (Limits{}).max_zstd_window_len));
    try testing.expectEqual(@as(u32, 1024), try zstdWindowLen("not zstd", 1024));
    try testing.expectEqual(@as(u32, zstd.default_window_len), try zstdWindowLen("not zstd", (Limits{}).max_zstd_window_len));
}
