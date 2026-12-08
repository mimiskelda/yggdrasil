const std = @import("std");
const curl = @import("curl").c;
const grpc = @import("grpc.zig");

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
        var outcome: Outcome = .{ .rc = grpc.perform(self.easy) };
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
    try grpc.ensureCurlGlobalInit();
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
