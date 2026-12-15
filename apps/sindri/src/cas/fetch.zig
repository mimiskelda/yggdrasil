const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const digest_mod = @import("digest.zig");
const local_cas = @import("local_cas.zig");
const workspace_mod = @import("../loader/workspace.zig");
const curl = @import("curl").c;
const curl_pool = @import("../http/curl_pool.zig");

pub const Digest = digest_mod.Digest;
pub const LocalCas = local_cas.LocalCas;
pub const HttpArchiveSpec = workspace_mod.HttpArchiveSpec;

pub const FetchResult = struct {
    digest: Digest,
    cache_hit: bool,
};

pub const FetchStats = struct {
    http_requests: usize = 0,
    cache_hits: usize = 0,
};

pub const download_attempts = 3;

pub const Limits = struct {
    connect_timeout_ms: u32 = 10_000,
    low_speed_bytes_per_s: u32 = 1024,
    low_speed_time_s: u32 = 30,
    max_download_bytes: u64 = 16 << 30,
};

pub const Failure = struct {
    kind: Kind = .none,
    bytes: u64 = 0,
    attempts: usize = 0,
    limits: Limits = .{},
    curl_code: c_int = 0,
    http_status: u16 = 0,
    max_bytes: u64 = 0,
    from_https: bool = false,
    refused_buf: [256]u8 = undefined,
    refused_len: usize = 0,

    pub const Kind = enum { none, connect_timeout, stalled, transport, http_status, too_large, link_local, redirect };

    pub fn refused(self: *const Failure) []const u8 {
        return self.refused_buf[0..self.refused_len];
    }

    fn setRefused(self: *Failure, text: []const u8) void {
        const n = @min(text.len, self.refused_buf.len);
        @memcpy(self.refused_buf[0..n], text[0..n]);
        self.refused_len = n;
    }

    pub fn isClientError(self: Failure) bool {
        return self.kind == .http_status and self.http_status >= 400 and self.http_status < 500;
    }

    pub fn format(self: Failure, w: *Io.Writer) Io.Writer.Error!void {
        switch (self.kind) {
            .none => return,
            .connect_timeout => try w.print(" (no connection: the TCP connect and TLS handshake did not finish within {d} ms", .{self.limits.connect_timeout_ms}),
            .stalled => try w.print(" (the server stalled: under {d} bytes/s for {d} s after {d} bytes received", .{ self.limits.low_speed_bytes_per_s, self.limits.low_speed_time_s, self.bytes }),
            .transport => try w.print(" (curl {d}: {s}; {d} bytes received", .{ self.curl_code, std.mem.span(curl.curl_easy_strerror(@intCast(self.curl_code))), self.bytes }),
            .http_status => try w.print(" (HTTP {d}", .{self.http_status}),
            .too_large => try w.print(" (the response passed its {d}-byte limit", .{self.max_bytes}),
            .link_local => try w.print(" (refused to connect to {s}: a store plugin's fetch may not reach a link-local address (169.254.0.0/16, fe80::/10), where cloud metadata services listen", .{self.refused()}),
            .redirect => if (self.from_https)
                try w.print(" (refused the redirect to {s}: a fetch that starts on https may only be redirected to https", .{self.refused()})
            else
                try w.print(" (refused the redirect to {s}: only http and https redirects are followed", .{self.refused()}),
        }
        if (self.attempts > 0) try w.print("; {d} attempt{s}", .{ self.attempts, if (self.attempts == 1) "" else "s" });
        try w.writeByte(')');
    }
};

pub const Fetcher = struct {
    io: Io,
    allocator: Allocator,
    cas: *LocalCas,
    stats: FetchStats = .{},
    ca_bundle: ?[:0]const u8 = null,
    retry_delay: Io.Duration = .fromMilliseconds(500),
    limits: Limits = .{},
    last_failure: Failure = .{},
    mismatch_actual: ?[32]u8 = null,
    refuse_link_local: bool = false,

    pub fn init(io: Io, allocator: Allocator, cas: *LocalCas) Fetcher {
        return .{
            .io = io,
            .allocator = allocator,
            .cas = cas,
            .ca_bundle = curl_pool.systemCaBundle(),
        };
    }

    pub fn fetchHttpArchive(self: *Fetcher, spec: HttpArchiveSpec) !FetchResult {
        const expected_hash = try Digest.parseHexHash(spec.sha256);

        if (self.cas.statHash(self.io, expected_hash)) |existing| {
            self.stats.cache_hits += 1;
            return .{ .digest = existing, .cache_hit = true };
        }

        var tmp_name_buf: [64]u8 = undefined;
        const tmp_name = LocalCas.nextTempName("http", &tmp_name_buf);

        var cleanup_tmp = true;
        defer if (cleanup_tmp) self.cas.tmp_dir.deleteFile(self.io, tmp_name) catch {};

        const actual = try self.downloadRetrying(spec.url, tmp_name);
        if (!Digest.hashEql(actual.hash, expected_hash)) {
            self.mismatch_actual = actual.hash;
            return error.HashMismatch;
        }

        try self.cas.commitTempFile(self.io, tmp_name, actual);
        cleanup_tmp = false;

        return .{ .digest = actual, .cache_hit = false };
    }

    pub fn fetchUnpinned(self: *Fetcher, url: []const u8) !Digest {
        var tmp_name_buf: [64]u8 = undefined;
        const tmp_name = LocalCas.nextTempName("http", &tmp_name_buf);
        var cleanup_tmp = true;
        defer if (cleanup_tmp) self.cas.tmp_dir.deleteFile(self.io, tmp_name) catch {};
        const actual = try self.downloadRetrying(url, tmp_name);
        try self.cas.commitTempFile(self.io, tmp_name, actual);
        cleanup_tmp = false;
        return actual;
    }

    pub const Pinned = struct {
        digest: Digest,
        file: Io.File,
    };

    pub fn fetchSha512(self: *Fetcher, url: []const u8, expected: [64]u8) !Pinned {
        return self.fetchPinned(url, std.crypto.hash.sha2.Sha512, expected);
    }

    pub fn fetchPinned(self: *Fetcher, url: []const u8, comptime Hash: type, expected: [Hash.digest_length]u8) !Pinned {
        return self.fetchIntoCas(url, Hash, expected, self.limits.max_download_bytes);
    }

    pub fn fetchOpen(self: *Fetcher, url: []const u8, max_bytes: u64) !Pinned {
        return self.fetchIntoCas(url, Sha256, null, max_bytes);
    }

    fn fetchIntoCas(self: *Fetcher, url: []const u8, comptime Hash: type, expected: ?[Hash.digest_length]u8, max_bytes: u64) !Pinned {
        var tmp_name_buf: [64]u8 = undefined;
        const tmp_name = LocalCas.nextTempName("http", &tmp_name_buf);
        const tmp_file = try self.cas.tmp_dir.createFile(self.io, tmp_name, .{ .truncate = true });
        var cleanup_tmp = true;
        defer if (cleanup_tmp) self.cas.tmp_dir.deleteFile(self.io, tmp_name) catch {};
        const got = try self.download(url, tmp_file, Hash, max_bytes);
        if (expected) |e| if (!std.mem.eql(u8, &got.pin, &e)) return error.HashMismatch;
        const file = try self.cas.tmp_dir.openFile(self.io, tmp_name, .{});
        errdefer file.close(self.io);
        const hex = got.digest.toHex();
        try Io.Dir.rename(self.cas.tmp_dir, tmp_name, self.cas.blobs_dir, &hex, self.io);
        cleanup_tmp = false;
        return .{ .digest = got.digest, .file = file };
    }

    pub const Response = struct {
        status: u16,
        body: []u8,
    };

    pub fn fetchResponse(self: *Fetcher, url: []const u8, max_bytes: u64) !Response {
        var attempt: usize = 1;
        while (true) : (attempt += 1) {
            var body: Io.Writer.Allocating = .init(self.allocator);
            defer body.deinit();
            if (self.transfer(url, &body.writer, .{ .any_status = true, .max_bytes = max_bytes })) |status| {
                return .{ .status = std.math.cast(u16, status) orelse 0, .body = try body.toOwnedSlice() };
            } else |err| switch (err) {
                error.FetchStalled, error.FetchFailed => {
                    self.last_failure.attempts = attempt;
                    if (attempt == download_attempts) return err;
                    try self.backoff(attempt);
                },
                error.WriteFailed => return error.OutOfMemory,
                else => return err,
            }
        }
    }

    pub fn backoff(self: *Fetcher, attempt: usize) !void {
        try self.io.sleep(.{ .nanoseconds = self.retry_delay.nanoseconds * @as(i96, @intCast(attempt)) }, .awake);
    }

    fn downloadRetrying(self: *Fetcher, url: []const u8, tmp_name: []const u8) !Digest {
        var attempt: usize = 1;
        while (true) : (attempt += 1) {
            const tmp_file = try self.cas.tmp_dir.createFile(self.io, tmp_name, .{ .truncate = true });
            if (self.download(url, tmp_file, Sha256, self.limits.max_download_bytes)) |got| return got.digest else |err| {
                self.last_failure.attempts = attempt;
                if (attempt == download_attempts or err == error.ResponseTooLarge or err == error.LinkLocalAddress or err == error.RedirectRefused) return err;
                try self.backoff(attempt);
            }
        }
    }

    fn Downloaded(comptime Pin: type) type {
        return struct { digest: Digest, pin: [Pin.digest_length]u8 };
    }

    fn download(self: *Fetcher, url: []const u8, file: Io.File, comptime Pin: type, max_bytes: u64) !Downloaded(Pin) {
        defer file.close(self.io);
        var write_buf: [64 * 1024]u8 = undefined;
        var file_writer = file.writer(self.io, &write_buf);
        var hashers: Hashers(Pin) = .{};
        const status = self.transfer(url, &file_writer.interface, .{ .max_bytes = max_bytes, .observer = hashers.observer() }) catch |err| {
            if (err == error.WriteFailed) return file_writer.err orelse err;
            return err;
        };
        try file_writer.interface.flush();
        if (status < 200 or status >= 300) {
            self.last_failure.kind = .http_status;
            self.last_failure.http_status = std.math.cast(u16, status) orelse 0;
            return error.HttpFailed;
        }
        return hashers.finish();
    }

    fn Hashers(comptime Pin: type) type {
        return struct {
            sha256: Sha256 = .init(.{}),
            pin: if (Pin == Sha256) void else Pin = if (Pin == Sha256) {} else .init(.{}),
            bytes: u64 = 0,

            const Self = @This();

            fn observer(self: *Self) Observer {
                return .{ .ctx = self, .update = update };
            }

            fn update(ctx: *anyopaque, chunk: []const u8) void {
                const self: *Self = @ptrCast(@alignCast(ctx));
                self.sha256.update(chunk);
                if (Pin != Sha256) self.pin.update(chunk);
                self.bytes += chunk.len;
            }

            fn finish(self: *Self) Downloaded(Pin) {
                const hash = self.sha256.finalResult();
                return .{
                    .digest = .{ .hash = hash, .size_bytes = self.bytes },
                    .pin = if (Pin == Sha256) hash else self.pin.finalResult(),
                };
            }
        };
    }

    const Observer = struct {
        ctx: *anyopaque,
        update: *const fn (ctx: *anyopaque, chunk: []const u8) void,
    };

    const TransferOptions = struct {
        any_status: bool = false,
        max_bytes: ?u64 = null,
        observer: ?Observer = null,
    };

    fn transfer(self: *Fetcher, url: []const u8, writer: *Io.Writer, opts: TransferOptions) !c_long {
        self.stats.http_requests += 1;
        self.last_failure = .{ .limits = self.limits };

        try curl_pool.ensureCurlGlobalInit();
        const url_z = try self.allocator.dupeSentinel(u8, url, 0);
        defer self.allocator.free(url_z);
        const easy = curl_pool.shared.acquire() orelse return error.CurlInitFailed;
        defer curl_pool.shared.release(easy);

        var sink: Sink = .{ .easy = easy, .writer = writer, .any_status = opts.any_status, .max_bytes = opts.max_bytes, .observer = opts.observer };
        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_URL, url_z.ptr);
        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_USERAGENT, "sindri-fetch/0.1");
        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_FOLLOWLOCATION, @as(c_long, 1));
        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_MAXREDIRS, @as(c_long, 10));
        if (curl.curl_easy_setopt(easy, curl.CURLOPT_REDIR_PROTOCOLS_STR, redirectProtocols(url).ptr) != curl.CURLE_OK) return error.CurlInitFailed;
        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_HTTP_VERSION, @as(c_long, @intCast(curl.CURL_HTTP_VERSION_2TLS)));
        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_NOSIGNAL, @as(c_long, 1));
        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_CONNECTTIMEOUT_MS, @as(c_long, self.limits.connect_timeout_ms));
        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_LOW_SPEED_LIMIT, @as(c_long, self.limits.low_speed_bytes_per_s));
        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_LOW_SPEED_TIME, @as(c_long, self.limits.low_speed_time_s));
        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_WRITEFUNCTION, &Sink.write);
        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_WRITEDATA, &sink);
        if (self.ca_bundle) |path| _ = curl.curl_easy_setopt(easy, curl.CURLOPT_CAINFO, path.ptr);
        var guard: LinkLocalGuard = .{};
        if (self.refuse_link_local) guard.install(easy);

        const rc = curl.curl_easy_perform(easy);
        if (sink.err) |err| {
            if (err == error.ResponseTooLarge) {
                self.last_failure.kind = .too_large;
                self.last_failure.bytes = sink.bytes;
                self.last_failure.max_bytes = opts.max_bytes orelse 0;
            }
            return err;
        }
        self.last_failure.bytes = sink.bytes;
        if (rc != curl.CURLE_OK and guard.refused_len > 0) {
            self.last_failure.kind = .link_local;
            self.last_failure.setRefused(guard.refused_buf[0..guard.refused_len]);
            return error.LinkLocalAddress;
        }
        if (rc == curl.CURLE_UNSUPPORTED_PROTOCOL) if (refusedRedirect(easy)) |target| {
            self.last_failure.kind = .redirect;
            self.last_failure.from_https = isHttps(url);
            self.last_failure.setRefused(target);
            return error.RedirectRefused;
        };
        switch (rc) {
            curl.CURLE_OK => {},
            curl.CURLE_OPERATION_TIMEDOUT => {
                self.last_failure.kind = if (connected(easy)) .stalled else .connect_timeout;
                return error.FetchStalled;
            },
            else => {
                self.last_failure.kind = .transport;
                self.last_failure.curl_code = @intCast(rc);
                return error.FetchFailed;
            },
        }

        var status: c_long = 0;
        _ = curl.curl_easy_getinfo(easy, curl.CURLINFO_RESPONSE_CODE, &status);
        return status;
    }

    fn refusedRedirect(easy: *curl.CURL) ?[]const u8 {
        var redirects: c_long = 0;
        _ = curl.curl_easy_getinfo(easy, curl.CURLINFO_REDIRECT_COUNT, &redirects);
        if (redirects == 0) return null;
        var target: [*c]const u8 = null;
        _ = curl.curl_easy_getinfo(easy, curl.CURLINFO_EFFECTIVE_URL, &target);
        return if (target == null) "" else std.mem.span(target);
    }

    fn connected(easy: *curl.CURL) bool {
        var request_bytes: c_long = 0;
        _ = curl.curl_easy_getinfo(easy, curl.CURLINFO_REQUEST_SIZE, &request_bytes);
        if (request_bytes > 0) return true;
        var connect_us: curl.curl_off_t = 0;
        _ = curl.curl_easy_getinfo(easy, curl.CURLINFO_CONNECT_TIME_T, &connect_us);
        if (connect_us == 0) return false;
        var scheme: [*c]const u8 = null;
        _ = curl.curl_easy_getinfo(easy, curl.CURLINFO_SCHEME, &scheme);
        if (scheme == null or !std.ascii.eqlIgnoreCase(std.mem.span(scheme), "https")) return true;
        var app_connect_us: curl.curl_off_t = 0;
        _ = curl.curl_easy_getinfo(easy, curl.CURLINFO_APPCONNECT_TIME_T, &app_connect_us);
        return app_connect_us != 0;
    }

    const Sink = struct {
        easy: *curl.CURL,
        writer: *Io.Writer,
        any_status: bool = false,
        max_bytes: ?u64 = null,
        observer: ?Observer = null,
        bytes: u64 = 0,
        err: ?anyerror = null,

        fn write(ptr: [*c]const u8, size: usize, nmemb: usize, userdata: ?*anyopaque) callconv(.c) usize {
            const sink: *Sink = @ptrCast(@alignCast(userdata orelse return 0));
            const total = size * nmemb;
            var status: c_long = 0;
            _ = curl.curl_easy_getinfo(sink.easy, curl.CURLINFO_RESPONSE_CODE, &status);
            if (!sink.any_status and (status < 200 or status >= 300)) return total;
            if (sink.max_bytes) |max| if (sink.bytes + total > max) {
                sink.err = error.ResponseTooLarge;
                return 0;
            };
            sink.writer.writeAll(ptr[0..total]) catch |err| {
                sink.err = err;
                return 0;
            };
            if (sink.observer) |o| o.update(o.ctx, ptr[0..total]);
            sink.bytes += total;
            return total;
        }
    };
};

const LocalHttpFixture = struct {
    server: Io.net.Server,
    payload: []const u8,
    request_count: std.atomic.Value(usize),
    io: Io,
    failing_requests: usize = 0,
    stall_after: ?usize = null,

    fn serveMany(self: *LocalHttpFixture, n: usize) void {
        for (0..n) |_| self.serveOne();
    }

    fn serveOne(self: *LocalHttpFixture) void {
        var stream = self.server.accept(self.io) catch return;
        defer stream.close(self.io);

        const index = self.request_count.fetchAdd(1, .monotonic);

        var recv_buf: [4096]u8 = undefined;
        var send_buf: [4096]u8 = undefined;
        var net_reader = stream.reader(self.io, &recv_buf);
        var net_writer = stream.writer(self.io, &send_buf);

        var http_server = std.http.Server.init(&net_reader.interface, &net_writer.interface);
        var req = http_server.receiveHead() catch return;
        if (index < self.failing_requests) {
            req.respond("try later", .{ .status = .service_unavailable, .keep_alive = false }) catch {};
            return;
        }
        if (self.stall_after) |n| {
            const w = &net_writer.interface;
            w.print("HTTP/1.1 200 OK\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n", .{self.payload.len}) catch return;
            w.writeAll(self.payload[0..n]) catch return;
            w.flush() catch return;
            _ = net_reader.interface.discardRemaining() catch {};
            return;
        }
        req.respond(self.payload, .{
            .keep_alive = false,
            .extra_headers = &.{
                .{ .name = "content-type", .value = "application/octet-stream" },
            },
        }) catch return;
    }
};

fn isHttps(url: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(url, "https://");
}

fn redirectProtocols(url: []const u8) [:0]const u8 {
    return if (isHttps(url)) "https" else "http,https";
}

pub fn isLinkLocal(addr: Io.net.IpAddress) bool {
    return switch (addr) {
        .ip4 => |a| isLinkLocal4(a.bytes),
        .ip6 => |a| a.isLinkLocal() or (std.mem.allEqual(u8, a.bytes[0..10], 0) and a.bytes[10] == 0xff and a.bytes[11] == 0xff and isLinkLocal4(a.bytes[12..16].*)),
    };
}

fn isLinkLocal4(bytes: [4]u8) bool {
    return bytes[0] == 169 and bytes[1] == 254;
}

fn sockaddrIp(family: c_int, sa: *const anyopaque) ?Io.net.IpAddress {
    if (family == std.c.AF.INET) {
        const in: *const std.c.sockaddr.in = @ptrCast(@alignCast(sa));
        return .{ .ip4 = .{ .bytes = @bitCast(in.addr), .port = std.mem.bigToNative(u16, in.port) } };
    }
    if (family == std.c.AF.INET6) {
        const in6: *const std.c.sockaddr.in6 = @ptrCast(@alignCast(sa));
        return .{ .ip6 = .{ .bytes = in6.addr, .port = std.mem.bigToNative(u16, in6.port) } };
    }
    return null;
}

fn peerIp(text: []const u8, port: c_int) ?Io.net.IpAddress {
    const bare = text[0 .. std.mem.indexOfScalar(u8, text, '%') orelse text.len];
    return Io.net.IpAddress.parse(bare, std.math.cast(u16, port) orelse 0) catch null;
}

const LinkLocalGuard = struct {
    refused_buf: [64]u8 = undefined,
    refused_len: usize = 0,

    fn install(g: *LinkLocalGuard, easy: *curl.CURL) void {
        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_OPENSOCKETFUNCTION, &openSocket);
        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_OPENSOCKETDATA, g);
        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_PREREQFUNCTION, &preRequest);
        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_PREREQDATA, g);
    }

    fn refuses(g: *LinkLocalGuard, addr: ?Io.net.IpAddress) bool {
        const a = addr orelse return false;
        if (!isLinkLocal(a)) return false;
        var w: Io.Writer = .fixed(&g.refused_buf);
        a.format(&w) catch {};
        g.refused_len = w.end;
        return true;
    }

    fn openSocket(clientp: ?*anyopaque, purpose: curl.curlsocktype, address: [*c]curl.struct_curl_sockaddr) callconv(.c) curl.curl_socket_t {
        _ = purpose;
        const g: *LinkLocalGuard = @ptrCast(@alignCast(clientp orelse return curl.CURL_SOCKET_BAD));
        const sa: *curl.struct_curl_sockaddr = address orelse return curl.CURL_SOCKET_BAD;
        if (g.refuses(sockaddrIp(sa.family, &sa.addr))) return curl.CURL_SOCKET_BAD;
        return std.c.socket(@bitCast(sa.family), @bitCast(sa.socktype), @bitCast(sa.protocol));
    }

    fn preRequest(clientp: ?*anyopaque, primary_ip: [*c]u8, local_ip: [*c]u8, primary_port: c_int, local_port: c_int) callconv(.c) c_int {
        _ = local_ip;
        _ = local_port;
        const g: *LinkLocalGuard = @ptrCast(@alignCast(clientp orelse return curl.CURL_PREREQFUNC_ABORT));
        if (primary_ip == null) return curl.CURL_PREREQFUNC_ABORT;
        if (g.refuses(peerIp(std.mem.span(primary_ip), primary_port))) return curl.CURL_PREREQFUNC_ABORT;
        g.refused_len = 0;
        return curl.CURL_PREREQFUNC_OK;
    }
};

test "a redirect from https stays on https, and one from http may only go to http or https" {
    try std.testing.expectEqualStrings("https", redirectProtocols("https://example.com/a.tar.gz"));
    try std.testing.expectEqualStrings("https", redirectProtocols("HTTPS://example.com/a.tar.gz"));
    try std.testing.expectEqualStrings("http,https", redirectProtocols("http://127.0.0.1:8080/a.tar.gz"));
}

test "isLinkLocal covers 169.254.0.0/16, fe80::/10 and their IPv4-mapped forms only" {
    for ([_][]const u8{ "169.254.169.254", "169.254.0.1", "fe80::1", "febf::1", "::ffff:169.254.169.254" }) |text| {
        try std.testing.expect(isLinkLocal(try Io.net.IpAddress.parse(text, 80)));
    }
    for ([_][]const u8{ "127.0.0.1", "10.0.0.1", "192.168.1.1", "169.253.255.255", "169.255.0.1", "::1", "fec0::1", "::ffff:127.0.0.1", "::169.254.169.254" }) |text| {
        try std.testing.expect(!isLinkLocal(try Io.net.IpAddress.parse(text, 80)));
    }
}

const RedirectServer = struct {
    server: Io.net.Server,
    io: Io,
    location: []const u8,

    fn serveOne(self: *RedirectServer) void {
        var stream = self.server.accept(self.io) catch return;
        defer stream.close(self.io);
        var recv_buf: [4096]u8 = undefined;
        var send_buf: [4096]u8 = undefined;
        var net_reader = stream.reader(self.io, &recv_buf);
        var net_writer = stream.writer(self.io, &send_buf);
        var http_server = std.http.Server.init(&net_reader.interface, &net_writer.interface);
        var req = http_server.receiveHead() catch return;
        req.respond("moved", .{ .status = .found, .keep_alive = false, .extra_headers = &.{.{ .name = "location", .value = self.location }} }) catch return;
    }
};

fn testFetchFailure(cas: *LocalCas, url: []const u8, refuse_link_local: bool, expected: anyerror, buf: []u8) ![]const u8 {
    var fetcher = Fetcher.init(std.testing.io, std.testing.allocator, cas);
    fetcher.retry_delay = .zero;
    fetcher.limits.connect_timeout_ms = 2_000;
    fetcher.refuse_link_local = refuse_link_local;
    try std.testing.expectError(expected, fetcher.fetchResponse(url, 1024));
    try std.testing.expectEqual(@as(usize, 1), fetcher.stats.http_requests);
    return std.fmt.bufPrint(buf, "{f}", .{fetcher.last_failure});
}

test "a fetch that refuses link-local addresses refuses a link-local literal without connecting or retrying" {
    var ws_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer ws_tmp.cleanup();
    const ws_root = try ws_tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(ws_root);
    var cas = try LocalCas.init(std.testing.io, std.testing.allocator, ws_root);
    defer cas.deinit(std.testing.io);

    const Case = struct { url: []const u8, address: []const u8 };
    for ([_]Case{
        .{ .url = "http://169.254.169.254/latest/meta-data/", .address = "169.254.169.254:80" },
        .{ .url = "https://169.254.170.2:8443/v2/credentials", .address = "169.254.170.2:8443" },
        .{ .url = "http://[fe80::a9fe:a9fe]/", .address = "[fe80::a9fe:a9fe]:80" },
        .{ .url = "http://[::ffff:169.254.169.254]/", .address = "[::ffff:169.254.169.254]:80" },
    }) |c| {
        var buf: [512]u8 = undefined;
        const text = try testFetchFailure(&cas, c.url, true, error.LinkLocalAddress, &buf);
        const expected = try std.fmt.allocPrint(std.testing.allocator, " (refused to connect to {s}: a store plugin's fetch may not reach a link-local address (169.254.0.0/16, fe80::/10), where cloud metadata services listen)", .{c.address});
        defer std.testing.allocator.free(expected);
        try std.testing.expectEqualStrings(expected, text);
    }
}

test "a fetch that refuses link-local addresses checks each redirect hop" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var ws_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer ws_tmp.cleanup();
    const ws_root = try ws_tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(ws_root);
    var cas = try LocalCas.init(io, gpa, ws_root);
    defer cas.deinit(io);

    const listen_addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var srv: RedirectServer = .{ .server = try listen_addr.listen(io, .{ .reuse_address = true }), .io = io, .location = "http://169.254.169.254/latest/meta-data/" };
    defer srv.server.deinit(io);
    const url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/index.json", .{srv.server.socket.address.getPort()});
    defer gpa.free(url);

    const t = try std.Thread.spawn(.{}, RedirectServer.serveOne, .{&srv});
    var buf: [512]u8 = undefined;
    const text = testFetchFailure(&cas, url, true, error.LinkLocalAddress, &buf);
    t.join();
    try std.testing.expectEqualStrings(" (refused to connect to 169.254.169.254:80: a store plugin's fetch may not reach a link-local address (169.254.0.0/16, fe80::/10), where cloud metadata services listen)", try text);
}

test "a refused redirect fails without retrying and names its target" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var ws_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer ws_tmp.cleanup();
    const ws_root = try ws_tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(ws_root);
    var cas = try LocalCas.init(io, gpa, ws_root);
    defer cas.deinit(io);

    const listen_addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var srv: RedirectServer = .{ .server = try listen_addr.listen(io, .{ .reuse_address = true }), .io = io, .location = "ftp://127.0.0.1/index.json" };
    defer srv.server.deinit(io);
    const url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/index.json", .{srv.server.socket.address.getPort()});
    defer gpa.free(url);

    const t = try std.Thread.spawn(.{}, RedirectServer.serveOne, .{&srv});
    var buf: [512]u8 = undefined;
    const text = testFetchFailure(&cas, url, false, error.RedirectRefused, &buf);
    t.join();
    try std.testing.expectEqualStrings(" (refused the redirect to ftp://127.0.0.1/index.json: only http and https redirects are followed)", try text);
}

test "a refused redirect from https names the https-only rule" {
    var failure: Failure = .{ .kind = .redirect, .from_https = true };
    failure.setRefused("http://registry.example/index.json");
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(" (refused the redirect to http://registry.example/index.json: a fetch that starts on https may only be redirected to https)", try std.fmt.bufPrint(&buf, "{f}", .{failure}));
}

test "Fetcher http_archive downloads, verifies sha256, caches, and rejects tampered sha256" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const archive_bytes = "sindri-fake-tar-archive-payload-v1";
    const expected_digest = Digest.fromBytes(archive_bytes);
    const expected_hex = expected_digest.toHex();

    const listen_addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    var http_fixture: LocalHttpFixture = .{
        .server = server,
        .payload = archive_bytes,
        .request_count = .init(0),
        .io = io,
    };

    const url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/toolchain.tar.xz", .{port});
    defer gpa.free(url);

    var ws_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer ws_tmp.cleanup();
    const ws_root = try ws_tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(ws_root);

    var cas = try LocalCas.init(io, gpa, ws_root);
    defer cas.deinit(io);

    var fetcher = Fetcher.init(io, gpa, &cas);

    {
        var server_thread = try std.Thread.spawn(.{}, LocalHttpFixture.serveOne, .{&http_fixture});
        defer server_thread.join();

        try std.testing.expectError(
            error.HashMismatch,
            fetcher.fetchHttpArchive(.{
                .name = "zig_toolchain",
                .url = url,
                .sha256 = "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff",
            }),
        );
    }
    try std.testing.expectEqual(@as(usize, 1), http_fixture.request_count.load(.monotonic));
    try std.testing.expectEqualSlices(u8, &Digest.fromBytes(archive_bytes).hash, &fetcher.mismatch_actual.?);
    try std.testing.expectEqual(@as(usize, 0), try cas.blobCount(io));
    try std.testing.expectEqual(@as(usize, 0), try cas.tmpCount(io));

    const first = blk: {
        var server_thread = try std.Thread.spawn(.{}, LocalHttpFixture.serveOne, .{&http_fixture});
        defer server_thread.join();

        break :blk try fetcher.fetchHttpArchive(.{
            .name = "zig_toolchain",
            .url = url,
            .sha256 = &expected_hex,
        });
    };
    try std.testing.expect(!first.cache_hit);
    try std.testing.expect(first.digest.eql(expected_digest));
    try std.testing.expectEqual(@as(usize, 2), http_fixture.request_count.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 1), try cas.blobCount(io));
    try std.testing.expectEqual(@as(usize, 0), try cas.tmpCount(io));

    const stored = try cas.getBytes(io, gpa, first.digest);
    defer gpa.free(stored);
    try std.testing.expectEqualStrings(archive_bytes, stored);

    const second = try fetcher.fetchHttpArchive(.{
        .name = "zig_toolchain",
        .url = url,
        .sha256 = &expected_hex,
    });
    try std.testing.expect(second.cache_hit);
    try std.testing.expect(second.digest.eql(first.digest));
    try std.testing.expectEqual(@as(usize, 2), http_fixture.request_count.load(.monotonic));
}

test "Fetcher http_archive tries a failed download again, and gives up after download_attempts" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const archive_bytes = "sindri-fake-tar-archive-payload-v2";
    const expected_hex = Digest.fromBytes(archive_bytes).toHex();

    const listen_addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    var http_fixture: LocalHttpFixture = .{ .server = server, .payload = archive_bytes, .request_count = .init(0), .io = io };
    const url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/toolchain.tar.xz", .{server.socket.address.getPort()});
    defer gpa.free(url);

    var ws_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer ws_tmp.cleanup();
    const ws_root = try ws_tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(ws_root);
    var cas = try LocalCas.init(io, gpa, ws_root);
    defer cas.deinit(io);
    var fetcher = Fetcher.init(io, gpa, &cas);
    fetcher.retry_delay = .zero;

    http_fixture.failing_requests = download_attempts;
    {
        const t = try std.Thread.spawn(.{}, LocalHttpFixture.serveMany, .{ &http_fixture, download_attempts });
        defer t.join();
        try std.testing.expectError(error.HttpFailed, fetcher.fetchHttpArchive(.{ .name = "zig_toolchain", .url = url, .sha256 = &expected_hex }));
    }
    try std.testing.expectEqual(download_attempts, http_fixture.request_count.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 0), try cas.blobCount(io));
    try std.testing.expectEqual(@as(usize, 0), try cas.tmpCount(io));

    http_fixture.request_count.store(0, .monotonic);
    http_fixture.failing_requests = download_attempts - 1;
    const fetched = blk: {
        const t = try std.Thread.spawn(.{}, LocalHttpFixture.serveMany, .{ &http_fixture, download_attempts });
        defer t.join();
        break :blk try fetcher.fetchHttpArchive(.{ .name = "zig_toolchain", .url = url, .sha256 = &expected_hex });
    };
    try std.testing.expect(!fetched.cache_hit);
    try std.testing.expectEqual(download_attempts, http_fixture.request_count.load(.monotonic));
    const stored = try cas.getBytes(io, gpa, fetched.digest);
    defer gpa.free(stored);
    try std.testing.expectEqualStrings(archive_bytes, stored);
    try std.testing.expectEqual(@as(usize, 0), try cas.tmpCount(io));
}

test "Fetcher http_archive fails a stalled download as FetchStalled, retries it, and reports the bytes received" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const archive_bytes = "sindri-fake-tar-archive-payload-that-stalls-halfway";
    const expected_hex = Digest.fromBytes(archive_bytes).toHex();
    const sent = 20;

    const listen_addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    var http_fixture: LocalHttpFixture = .{ .server = server, .payload = archive_bytes, .request_count = .init(0), .io = io, .stall_after = sent };
    const url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/toolchain.tar.xz", .{server.socket.address.getPort()});
    defer gpa.free(url);

    var ws_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer ws_tmp.cleanup();
    const ws_root = try ws_tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(ws_root);
    var cas = try LocalCas.init(io, gpa, ws_root);
    defer cas.deinit(io);
    var fetcher = Fetcher.init(io, gpa, &cas);
    fetcher.retry_delay = .zero;
    fetcher.limits = .{ .low_speed_bytes_per_s = 1, .low_speed_time_s = 1 };

    {
        const t = try std.Thread.spawn(.{}, LocalHttpFixture.serveMany, .{ &http_fixture, download_attempts });
        defer t.join();
        try std.testing.expectError(error.FetchStalled, fetcher.fetchHttpArchive(.{ .name = "zig_toolchain", .url = url, .sha256 = &expected_hex }));
    }
    try std.testing.expectEqual(download_attempts, http_fixture.request_count.load(.monotonic));
    try std.testing.expectEqual(Failure.Kind.stalled, fetcher.last_failure.kind);
    try std.testing.expectEqual(@as(u64, sent), fetcher.last_failure.bytes);
    try std.testing.expectEqual(@as(usize, 0), try cas.blobCount(io));
    try std.testing.expectEqual(@as(usize, 0), try cas.tmpCount(io));

    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        " (the server stalled: under 1 bytes/s for 1 s after 20 bytes received; 3 attempts)",
        try std.fmt.bufPrint(&buf, "{f}", .{fetcher.last_failure}),
    );
}

test "Fetcher http_archive fails a TLS handshake that never finishes as FetchStalled" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const expected_hex = Digest.fromBytes("unused").toHex();

    const listen_addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const url = try std.fmt.allocPrint(gpa, "https://127.0.0.1:{d}/toolchain.tar.xz", .{server.socket.address.getPort()});
    defer gpa.free(url);

    var ws_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer ws_tmp.cleanup();
    const ws_root = try ws_tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(ws_root);
    var cas = try LocalCas.init(io, gpa, ws_root);
    defer cas.deinit(io);
    var fetcher = Fetcher.init(io, gpa, &cas);
    fetcher.retry_delay = .zero;
    fetcher.limits.connect_timeout_ms = 200;

    try std.testing.expectError(error.FetchStalled, fetcher.fetchHttpArchive(.{ .name = "zig_toolchain", .url = url, .sha256 = &expected_hex }));
    try std.testing.expectEqual(Failure.Kind.connect_timeout, fetcher.last_failure.kind);
    try std.testing.expectEqual(@as(usize, download_attempts), fetcher.last_failure.attempts);
    try std.testing.expectEqual(@as(usize, 0), try cas.tmpCount(io));
}

test "Fetcher reports a stall on a reused connection as a stall, not a connect timeout" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const listen_addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/pkg.tgz", .{server.socket.address.getPort()});
    defer gpa.free(url);
    var stub: curl_pool.KeepAliveStub = .{ .server = server, .io = io, .body = "package-bytes", .requests = 2, .stall_from = 1 };
    try stub.start();
    errdefer stub.abort();

    var ws_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer ws_tmp.cleanup();
    const ws_root = try ws_tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(ws_root);
    var cas = try LocalCas.init(io, gpa, ws_root);
    defer cas.deinit(io);
    var fetcher = Fetcher.init(io, gpa, &cas);
    fetcher.limits = .{ .low_speed_bytes_per_s = 1, .low_speed_time_s = 1 };

    const got = try fetcher.download(url, try cas.tmp_dir.createFile(io, "first", .{}), Sha256, fetcher.limits.max_download_bytes);
    try std.testing.expect(got.digest.eql(Digest.fromBytes("package-bytes")));
    var read_buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("package-bytes", try cas.tmp_dir.readFile(io, "first", &read_buf));
    try std.testing.expectError(error.FetchStalled, fetcher.download(url, try cas.tmp_dir.createFile(io, "second", .{}), Sha256, fetcher.limits.max_download_bytes));
    try std.testing.expectEqual(Failure.Kind.stalled, fetcher.last_failure.kind);
    curl_pool.shared.drain();
    stub.join();
}

test "Fetcher fetchPinned checks a sha256 or sha512 pin and stores the download under its sha256 digest" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const Sha512 = std.crypto.hash.sha2.Sha512;
    const payload = try gpa.alloc(u8, 300 * 1024 + 7);
    defer gpa.free(payload);
    for (payload, 0..) |*b, i| b.* = @truncate(i *% 2654435761);
    var pin256: [32]u8 = undefined;
    Sha256.hash(payload, &pin256, .{});
    var pin512: [64]u8 = undefined;
    Sha512.hash(payload, &pin512, .{});
    var wrong512 = pin512;
    wrong512[0] ^= 1;

    const listen_addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    var http_fixture: LocalHttpFixture = .{ .server = server, .payload = payload, .request_count = .init(0), .io = io };
    const url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/pkg.tgz", .{server.socket.address.getPort()});
    defer gpa.free(url);

    var ws_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer ws_tmp.cleanup();
    const ws_root = try ws_tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(ws_root);
    var cas = try LocalCas.init(io, gpa, ws_root);
    defer cas.deinit(io);
    var fetcher = Fetcher.init(io, gpa, &cas);

    const t = try std.Thread.spawn(.{}, LocalHttpFixture.serveMany, .{ &http_fixture, 3 });
    defer t.join();

    try std.testing.expectError(error.HashMismatch, fetcher.fetchSha512(url, wrong512));
    try std.testing.expectEqual(@as(usize, 0), try cas.blobCount(io));
    try std.testing.expectEqual(@as(usize, 0), try cas.tmpCount(io));

    const via512 = try fetcher.fetchSha512(url, pin512);
    defer via512.file.close(io);
    try std.testing.expect(via512.digest.eql(Digest.fromBytes(payload)));
    const stored = try cas.getBytes(io, gpa, via512.digest);
    defer gpa.free(stored);
    try std.testing.expectEqualSlices(u8, payload, stored);
    var read_buf: [4096]u8 = undefined;
    var reader = via512.file.reader(io, &read_buf);
    const opened = try reader.interface.allocRemaining(gpa, .unlimited);
    defer gpa.free(opened);
    try std.testing.expectEqualSlices(u8, payload, opened);

    const via256 = try fetcher.fetchPinned(url, Sha256, pin256);
    via256.file.close(io);
    try std.testing.expect(via256.digest.eql(via512.digest));
    try std.testing.expectEqual(@as(usize, 1), try cas.blobCount(io));
    try std.testing.expectEqual(@as(usize, 0), try cas.tmpCount(io));
}

test "Fetcher fetchOpen stops a download over its byte limit and keeps nothing, and stores one within it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const payload = try gpa.alloc(u8, 300 * 1024 + 7);
    defer gpa.free(payload);
    for (payload, 0..) |*b, i| b.* = @truncate(i *% 2654435761);

    const listen_addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    var http_fixture: LocalHttpFixture = .{ .server = server, .payload = payload, .request_count = .init(0), .io = io };
    const url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/m.zip", .{server.socket.address.getPort()});
    defer gpa.free(url);

    var ws_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer ws_tmp.cleanup();
    const ws_root = try ws_tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(ws_root);
    var cas = try LocalCas.init(io, gpa, ws_root);
    defer cas.deinit(io);
    var fetcher = Fetcher.init(io, gpa, &cas);

    const t = try std.Thread.spawn(.{}, LocalHttpFixture.serveMany, .{ &http_fixture, 2 });
    defer t.join();

    try std.testing.expectError(error.ResponseTooLarge, fetcher.fetchOpen(url, payload.len - 1));
    try std.testing.expectEqual(@as(usize, 0), try cas.blobCount(io));
    try std.testing.expectEqual(@as(usize, 0), try cas.tmpCount(io));

    const got = try fetcher.fetchOpen(url, payload.len);
    got.file.close(io);
    try std.testing.expect(got.digest.eql(Digest.fromBytes(payload)));
    try std.testing.expectEqual(@as(usize, 1), try cas.blobCount(io));
}

test "Fetcher stops a hash-pinned download over its byte limit without retrying it and keeps nothing" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const payload = try gpa.alloc(u8, 300 * 1024 + 7);
    defer gpa.free(payload);
    for (payload, 0..) |*b, i| b.* = @truncate(i *% 2654435761);
    var pin256: [32]u8 = undefined;
    Sha256.hash(payload, &pin256, .{});
    const pin_hex = std.fmt.bytesToHex(pin256, .lower);

    const listen_addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    var http_fixture: LocalHttpFixture = .{ .server = server, .payload = payload, .request_count = .init(0), .io = io };
    const url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/toolchain.tar.xz", .{server.socket.address.getPort()});
    defer gpa.free(url);

    var ws_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer ws_tmp.cleanup();
    const ws_root = try ws_tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(ws_root);
    var cas = try LocalCas.init(io, gpa, ws_root);
    defer cas.deinit(io);
    var fetcher = Fetcher.init(io, gpa, &cas);
    fetcher.retry_delay = .fromMilliseconds(1);
    fetcher.limits.max_download_bytes = payload.len - 1;

    const t = try std.Thread.spawn(.{}, LocalHttpFixture.serveMany, .{ &http_fixture, 3 });
    defer t.join();

    try std.testing.expectError(error.ResponseTooLarge, fetcher.fetchHttpArchive(.{ .name = "zig_toolchain", .url = url, .sha256 = &pin_hex }));
    try std.testing.expectEqual(@as(usize, 1), http_fixture.request_count.load(.monotonic));
    try std.testing.expectEqual(Failure.Kind.too_large, fetcher.last_failure.kind);
    var msg_buf: [256]u8 = undefined;
    const msg = try std.fmt.bufPrint(&msg_buf, "{f}", .{fetcher.last_failure});
    var want_buf: [64]u8 = undefined;
    const want = try std.fmt.bufPrint(&want_buf, " (the response passed its {d}-byte limit", .{payload.len - 1});
    try std.testing.expect(std.mem.startsWith(u8, msg, want));
    try std.testing.expectEqual(@as(usize, 0), try cas.blobCount(io));
    try std.testing.expectEqual(@as(usize, 0), try cas.tmpCount(io));

    try std.testing.expectError(error.ResponseTooLarge, fetcher.fetchPinned(url, Sha256, pin256));
    try std.testing.expectEqual(@as(usize, 0), try cas.blobCount(io));
    try std.testing.expectEqual(@as(usize, 0), try cas.tmpCount(io));

    fetcher.limits.max_download_bytes = payload.len;
    const got = try fetcher.fetchPinned(url, Sha256, pin256);
    got.file.close(io);
    try std.testing.expect(got.digest.eql(Digest.fromBytes(payload)));
    try std.testing.expectEqual(@as(usize, 1), try cas.blobCount(io));
}
