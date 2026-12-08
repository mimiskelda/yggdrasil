const std = @import("std");
const curl = @import("curl").c;
const curl_pool = @This();

pub const CurlFailure = struct {
    code: c_int = 0,
    text_buf: [curl.CURL_ERROR_SIZE]u8 = undefined,
    text_len: usize = 0,

    pub fn text(self: *const CurlFailure) []const u8 {
        return self.text_buf[0..self.text_len];
    }

    pub fn format(self: *const CurlFailure, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("curl {d}, {s}", .{ self.code, self.text() });
    }
};

pub threadlocal var last_curl_failure: CurlFailure = .{};

pub fn perform(easy: *curl.CURL) curl.CURLcode {
    var buf: [curl.CURL_ERROR_SIZE]u8 = undefined;
    buf[0] = 0;
    _ = curl.curl_easy_setopt(easy, curl.CURLOPT_ERRORBUFFER, &buf);
    const rc = curl.curl_easy_perform(easy);
    _ = curl.curl_easy_setopt(easy, curl.CURLOPT_ERRORBUFFER, @as(?*u8, null));
    recordCurlOutcome(@intCast(rc), std.mem.sliceTo(&buf, 0), std.mem.span(curl.curl_easy_strerror(rc)));
    return rc;
}

fn recordCurlOutcome(code: c_int, error_text: []const u8, fallback: []const u8) void {
    const f = &last_curl_failure;
    f.code = code;
    f.text_len = 0;
    if (code == 0) return;
    const trimmed = std.mem.trim(u8, error_text, " \t\r\n");
    const t = if (trimmed.len > 0) trimmed else fallback;
    const n = @min(t.len, f.text_buf.len);
    for (t[0..n], f.text_buf[0..n]) |c, *d| d.* = if (std.ascii.isPrint(c)) c else ' ';
    f.text_len = n;
}

var curl_init_state: std.atomic.Value(u8) = .init(0);

pub fn ensureCurlGlobalInit() error{CurlGlobalInitFailed}!void {
    while (true) {
        const state = curl_init_state.load(.acquire);
        if (state == 2) return;
        if (state == 0) {
            if (curl_init_state.cmpxchgWeak(0, 1, .acq_rel, .acquire) == null) {
                if (curl.curl_global_init(curl.CURL_GLOBAL_DEFAULT) != curl.CURLE_OK) {
                    curl_init_state.store(0, .release);
                    return error.CurlGlobalInitFailed;
                }
                curl_init_state.store(2, .release);
                return;
            }
        }
        std.atomic.spinLoopHint();
    }
}

pub const ca_bundle_candidates = [_][:0]const u8{
    "/etc/ssl/certs/ca-certificates.crt",
    "/etc/pki/tls/certs/ca-bundle.crt",
    "/etc/ssl/ca-bundle.pem",
    "/etc/pki/tls/cacert.pem",
    "/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem",
    "/etc/ssl/cert.pem",
};

pub fn selectCaBundle(
    override: ?[:0]const u8,
    candidates: []const [:0]const u8,
    exists: *const fn ([:0]const u8) bool,
) ?[:0]const u8 {
    if (override) |path| if (path.len > 0) return path;
    for (candidates) |path| if (exists(path)) return path;
    return null;
}

fn fileExists(path: [:0]const u8) bool {
    return std.c.access(path.ptr, std.c.F_OK) == 0;
}

pub fn systemCaBundle() ?[:0]const u8 {
    const override: ?[:0]const u8 = if (std.c.getenv("SSL_CERT_FILE")) |v| std.mem.span(v) else null;
    return selectCaBundle(override, &ca_bundle_candidates, &fileExists);
}

pub fn isHeaderValue(value: []const u8) bool {
    for (value) |c| if (c == '\r' or c == '\n' or c == 0) return false;
    return true;
}

pub fn bearerLine(allocator: std.mem.Allocator, token: ?[]const u8) error{ InvalidHeader, OutOfMemory }!?[:0]u8 {
    const t = token orelse return null;
    if (t.len == 0 or !isHeaderValue(t)) return error.InvalidHeader;
    return try std.fmt.allocPrintSentinel(allocator, "authorization: Bearer {s}", .{t}, 0);
}

pub fn freeSecret(allocator: std.mem.Allocator, secret: [:0]u8) void {
    std.crypto.secureZero(u8, secret);
    allocator.free(secret);
}

pub const capacity = 64;

pub const Pool = struct {
    slots: [capacity]std.atomic.Value(?*curl.CURL) = @splat(.init(null)),

    pub fn acquire(self: *Pool) ?*curl.CURL {
        for (&self.slots) |*slot| {
            if (slot.load(.monotonic) == null) continue;
            if (slot.swap(null, .acquire)) |easy| return easy;
        }
        return curl.curl_easy_init();
    }

    pub fn release(self: *Pool, easy: *curl.CURL) void {
        curl.curl_easy_reset(easy);
        for (&self.slots) |*slot| {
            if (slot.cmpxchgStrong(null, easy, .release, .monotonic) == null) return;
        }
        curl.curl_easy_cleanup(easy);
    }

    pub fn drain(self: *Pool) void {
        for (&self.slots) |*slot| if (slot.swap(null, .acquire)) |easy| curl.curl_easy_cleanup(easy);
    }
};

pub var shared: Pool = .{};

pub const Request = struct {
    easy: *curl.CURL,
    url: [:0]u8,
    headers: ?*curl.struct_curl_slist = null,

    pub const Outcome = struct {
        rc: curl.CURLcode,
        http_status: c_long = 0,
    };

    pub fn open(allocator: std.mem.Allocator, url: [:0]u8) error{CurlInitFailed}!Request {
        const easy = shared.acquire() orelse {
            allocator.free(url);
            return error.CurlInitFailed;
        };
        return .{ .easy = easy, .url = url };
    }

    pub fn header(self: *Request, line: [*:0]const u8) error{OutOfMemory}!void {
        self.headers = curl.curl_slist_append(self.headers, line) orelse return error.OutOfMemory;
    }

    pub fn identify(self: *Request, user_agent: [*:0]const u8) error{OutOfMemory}!void {
        try self.header(user_agent);
        try self.header("expect:");
    }

    pub fn connect(self: *Request, ca_bundle: ?[:0]const u8, connect_timeout_ms: u32) void {
        _ = curl.curl_easy_setopt(self.easy, curl.CURLOPT_URL, self.url.ptr);
        _ = curl.curl_easy_setopt(self.easy, curl.CURLOPT_NOSIGNAL, @as(c_long, 1));
        if (ca_bundle) |path| _ = curl.curl_easy_setopt(self.easy, curl.CURLOPT_CAINFO, path.ptr);
        if (connect_timeout_ms > 0) {
            _ = curl.curl_easy_setopt(self.easy, curl.CURLOPT_CONNECTTIMEOUT_MS, @as(c_long, connect_timeout_ms));
        }
    }

    pub fn perform(self: *Request) Outcome {
        _ = curl.curl_easy_setopt(self.easy, curl.CURLOPT_HTTPHEADER, self.headers);
        var outcome: Outcome = .{ .rc = curl_pool.perform(self.easy) };
        if (outcome.rc == curl.CURLE_OK) _ = curl.curl_easy_getinfo(self.easy, curl.CURLINFO_RESPONSE_CODE, &outcome.http_status);
        return outcome;
    }

    pub fn deinit(self: *Request, allocator: std.mem.Allocator) void {
        shared.release(self.easy);
        if (self.headers) |h| curl.curl_slist_free_all(h);
        allocator.free(self.url);
    }
};

pub const KeepAliveStub = struct {
    server: std.Io.net.Server,
    io: std.Io,
    body: []const u8,
    requests: usize,
    authorized: [8]bool = @splat(false),
    stall_from: usize = std.math.maxInt(usize),
    thread: ?std.Thread = null,

    pub fn start(self: *KeepAliveStub) !void {
        std.debug.assert(self.requests <= self.authorized.len);
        self.thread = try std.Thread.spawn(.{}, serve, .{self});
    }

    pub fn join(self: *KeepAliveStub) void {
        if (self.thread) |t| t.join();
        self.thread = null;
    }

    pub fn abort(self: *KeepAliveStub) void {
        shared.drain();
        if (self.server.socket.address.connect(self.io, .{ .mode = .stream })) |stream| stream.close(self.io) else |_| {}
        self.join();
    }

    fn serve(self: *KeepAliveStub) void {
        self.serveAll() catch {};
    }

    fn serveAll(self: *KeepAliveStub) !void {
        var stream = try self.server.accept(self.io);
        defer stream.close(self.io);
        var recv_buf: [4096]u8 = undefined;
        var send_buf: [4096]u8 = undefined;
        var net_reader = stream.reader(self.io, &recv_buf);
        var net_writer = stream.writer(self.io, &send_buf);
        var http_server = std.http.Server.init(&net_reader.interface, &net_writer.interface);
        for (self.authorized[0..self.requests], 0..) |*authorized, i| {
            var req = try http_server.receiveHead();
            var it = req.iterateHeaders();
            while (it.next()) |h| {
                if (std.ascii.eqlIgnoreCase(h.name, "authorization")) authorized.* = true;
            }
            var body_buf: [256]u8 = undefined;
            const body_reader = req.readerExpectNone(&body_buf);
            if (body_reader != std.Io.Reader.ending) _ = try body_reader.discardRemaining();
            if (i >= self.stall_from) {
                _ = net_reader.interface.discardRemaining() catch {};
                return;
            }
            try req.respond(self.body, .{ .keep_alive = true });
        }
    }
};

test "a full pool closes the handles released beyond its capacity" {
    try ensureCurlGlobalInit();
    var pool: Pool = .{};
    defer pool.drain();

    var held: [capacity + 1]*curl.CURL = undefined;
    for (&held) |*h| h.* = pool.acquire().?;
    for (held) |h| pool.release(h);
    var parked: usize = 0;
    for (&pool.slots) |*slot| {
        if (slot.load(.monotonic) != null) parked += 1;
    }
    try std.testing.expectEqual(capacity, parked);
    try std.testing.expectEqual(held[0], pool.acquire().?);
    pool.release(held[0]);
}

fn existsNever(_: [:0]const u8) bool {
    return false;
}

fn existsOnlyRhel(path: [:0]const u8) bool {
    return std.mem.eql(u8, path, "/etc/pki/tls/certs/ca-bundle.crt");
}

test "selectCaBundle prefers SSL_CERT_FILE, then the first existing system bundle" {
    try std.testing.expectEqualStrings(
        "/custom/roots.pem",
        selectCaBundle("/custom/roots.pem", &ca_bundle_candidates, &existsOnlyRhel).?,
    );
    try std.testing.expectEqualStrings(
        "/etc/pki/tls/certs/ca-bundle.crt",
        selectCaBundle("", &ca_bundle_candidates, &existsOnlyRhel).?,
    );
    try std.testing.expectEqualStrings(
        "/etc/pki/tls/certs/ca-bundle.crt",
        selectCaBundle(null, &ca_bundle_candidates, &existsOnlyRhel).?,
    );
    try std.testing.expectEqual(@as(?[:0]const u8, null), selectCaBundle(null, &ca_bundle_candidates, &existsNever));
}

test "recordCurlOutcome trims the text, falls back to the code's text, and clears on success" {
    recordCurlOutcome(35, "TLS connect error\r\n", "SSL connect error");
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("curl 35, TLS connect error", try std.fmt.bufPrint(&buf, "{f}", .{&last_curl_failure}));

    recordCurlOutcome(6, "", "Could not resolve hostname");
    try std.testing.expectEqualStrings("Could not resolve hostname", last_curl_failure.text());

    recordCurlOutcome(56, "recv\x1bfailure", "");
    try std.testing.expectEqualStrings("recv failure", last_curl_failure.text());

    recordCurlOutcome(0, "", "No error");
    try std.testing.expectEqual(@as(c_int, 0), last_curl_failure.code);
    try std.testing.expectEqualStrings("", last_curl_failure.text());
}
