const std = @import("std");
const Allocator = std.mem.Allocator;
const curl = @import("curl").c;
const curl_pool = @import("curl_pool.zig");

pub const GrpcError = error{
    CurlGlobalInitFailed,
    CurlInitFailed,
    CurlPerformFailed,
    CompressedFrameUnsupported,
    TruncatedFrameHeader,
    TruncatedFramePayload,
    UnknownFrameFlags,
    DataAfterTrailerFrame,
    InvalidHeader,
    Timeout,
    HttpError,
    GrpcStatusError,
    NotFound,
    InvalidUrl,
} || Allocator.Error;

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

pub const StatusCode = enum(i32) {
    ok = 0,
    cancelled = 1,
    unknown = 2,
    invalid_argument = 3,
    deadline_exceeded = 4,
    not_found = 5,
    already_exists = 6,
    permission_denied = 7,
    resource_exhausted = 8,
    failed_precondition = 9,
    aborted = 10,
    out_of_range = 11,
    unimplemented = 12,
    internal = 13,
    unavailable = 14,
    data_loss = 15,
    unauthenticated = 16,
    _,
};

pub const RpcResponse = struct {
    allocator: Allocator,
    http_status: i64,
    grpc_status: i32,
    grpc_message: []u8,
    messages: [][]const u8,
    raw_body: []u8,

    pub fn deinit(self: *RpcResponse) void {
        self.allocator.free(self.grpc_message);
        self.allocator.free(self.messages);
        self.allocator.free(self.raw_body);
        self.* = undefined;
    }

    pub fn isOk(self: *const RpcResponse) bool {
        return self.http_status == 200 and self.grpc_status == @backingInt(StatusCode.ok);
    }

    pub fn isNotFound(self: *const RpcResponse) bool {
        return self.grpc_status == @backingInt(StatusCode.not_found);
    }
};

pub const frame_header_len: usize = 5;

pub fn encodeFrame(allocator: Allocator, payload: []const u8) Allocator.Error![]u8 {
    return encodeFrames(allocator, &.{payload});
}

pub fn encodeFrames(allocator: Allocator, payloads: []const []const u8) Allocator.Error![]u8 {
    var total_len: usize = 0;
    for (payloads) |p| {
        total_len += frame_header_len + p.len;
    }
    const out = try allocator.alloc(u8, total_len);
    var pos: usize = 0;
    for (payloads) |p| {
        out[pos] = 0;
        std.mem.writeInt(u32, out[pos + 1 ..][0..4], @intCast(p.len), .big);
        @memcpy(out[pos + frame_header_len ..][0..p.len], p);
        pos += frame_header_len + p.len;
    }
    return out;
}

pub fn decodeFrames(allocator: Allocator, body: []const u8) GrpcError![][]const u8 {
    var frames: std.ArrayList([]const u8) = .empty;
    errdefer frames.deinit(allocator);

    var pos: usize = 0;
    while (pos < body.len) {
        if (body.len - pos < frame_header_len) return error.TruncatedFrameHeader;
        const compressed = body[pos];
        if (compressed != 0) return error.CompressedFrameUnsupported;
        const msg_len: usize = std.mem.readInt(u32, body[pos + 1 ..][0..4], .big);
        pos += frame_header_len;
        if (body.len - pos < msg_len) return error.TruncatedFramePayload;
        try frames.append(allocator, body[pos .. pos + msg_len]);
        pos += msg_len;
    }
    return frames.toOwnedSlice(allocator);
}

pub const FrameDecoder = struct {
    wire: Wire,
    header: [frame_header_len]u8 = undefined,
    header_len: usize = 0,
    payload: std.ArrayList(u8) = .empty,
    payload_len: usize = 0,
    trailer_block: std.ArrayList(u8) = .empty,
    saw_trailers: bool = false,

    pub fn init(wire: Wire) FrameDecoder {
        return .{ .wire = wire };
    }

    pub fn deinit(self: *FrameDecoder, allocator: Allocator) void {
        self.payload.deinit(allocator);
        self.trailer_block.deinit(allocator);
    }

    pub fn feed(self: *FrameDecoder, allocator: Allocator, bytes: []const u8, sink: MessageSink) anyerror!void {
        var rest = bytes;
        while (rest.len > 0) {
            if (self.saw_trailers) return error.DataAfterTrailerFrame;
            if (self.header_len < frame_header_len) {
                const n = @min(frame_header_len - self.header_len, rest.len);
                @memcpy(self.header[self.header_len..][0..n], rest[0..n]);
                self.header_len += n;
                rest = rest[n..];
                if (self.header_len < frame_header_len) return;
                const flags = self.header[0];
                if (flags & 0x01 != 0) return error.CompressedFrameUnsupported;
                const allowed: u8 = switch (self.wire) {
                    .grpc => 0,
                    .grpc_web => trailer_frame_flag,
                };
                if (flags & ~allowed != 0) return error.UnknownFrameFlags;
                self.payload_len = std.mem.readInt(u32, self.header[1..5], .big);
                self.payload.clearRetainingCapacity();
            }
            const n = @min(self.payload_len - self.payload.items.len, rest.len);
            try self.payload.appendSlice(allocator, rest[0..n]);
            rest = rest[n..];
            if (self.payload.items.len < self.payload_len) return;
            self.header_len = 0;
            if (self.header[0] == trailer_frame_flag) {
                try self.trailer_block.appendSlice(allocator, self.payload.items);
                self.saw_trailers = true;
            } else {
                try sink.message(self.payload.items);
            }
        }
    }

    pub fn finish(self: *const FrameDecoder) GrpcError!void {
        if (self.header_len == 0) return;
        if (self.header_len < frame_header_len) return error.TruncatedFrameHeader;
        return error.TruncatedFramePayload;
    }

    pub fn trailers(self: *const FrameDecoder) ?Trailers {
        return if (self.saw_trailers) parseTrailerBlock(self.trailer_block.items) else null;
    }
};

pub const trailer_frame_flag: u8 = 0x80;

pub const Trailers = struct {
    status: ?i32 = null,
    message: []const u8 = "",

    fn apply(self: *Trailers, line: []const u8) void {
        switch (parseHeaderLine(line)) {
            .none => {},
            .grpc_status => |code| self.status = code,
            .grpc_message => |msg| self.message = msg,
        }
    }
};

pub fn parseTrailerBlock(block: []const u8) Trailers {
    var trailers: Trailers = .{};
    var lines = std.mem.splitScalar(u8, block, '\n');
    while (lines.next()) |line| trailers.apply(line);
    return trailers;
}

pub const GrpcWebBody = struct {
    messages: [][]const u8,
    trailers: ?Trailers,
};

pub fn decodeGrpcWebBody(allocator: Allocator, body: []const u8) GrpcError!GrpcWebBody {
    var frames: std.ArrayList([]const u8) = .empty;
    errdefer frames.deinit(allocator);

    var trailers: ?Trailers = null;
    var pos: usize = 0;
    while (pos < body.len) {
        if (trailers != null) return error.DataAfterTrailerFrame;
        if (body.len - pos < frame_header_len) return error.TruncatedFrameHeader;
        const flags = body[pos];
        const msg_len: usize = std.mem.readInt(u32, body[pos + 1 ..][0..4], .big);
        pos += frame_header_len;
        if (flags & 0x01 != 0) return error.CompressedFrameUnsupported;
        if (flags & ~trailer_frame_flag != 0) return error.UnknownFrameFlags;
        if (body.len - pos < msg_len) return error.TruncatedFramePayload;
        const payload = body[pos .. pos + msg_len];
        pos += msg_len;
        if (flags == trailer_frame_flag) {
            trailers = parseTrailerBlock(payload);
        } else {
            try frames.append(allocator, payload);
        }
    }
    return .{ .messages = try frames.toOwnedSlice(allocator), .trailers = trailers };
}

pub fn statusFromHttp(http_status: i64) StatusCode {
    return switch (http_status) {
        400 => .internal,
        401 => .unauthenticated,
        403 => .permission_denied,
        404 => .unimplemented,
        429, 502, 503, 504 => .unavailable,
        else => .unknown,
    };
}

pub const ResolvedStatus = struct {
    code: i32,
    message: []const u8,
};

pub fn resolveGrpcWebStatus(http_status: i64, headers: Trailers, body_trailers: ?Trailers) ResolvedStatus {
    if (body_trailers) |t| if (t.status) |code| return .{ .code = code, .message = t.message };
    if (headers.status) |code| return .{ .code = code, .message = headers.message };
    const code: StatusCode = if (http_status == 200) .unknown else statusFromHttp(http_status);
    return .{ .code = @backingInt(code), .message = "" };
}

pub fn resolveGrpcStatus(http_status: i64, trailers: Trailers) ResolvedStatus {
    if (trailers.status) |code| return .{ .code = code, .message = trailers.message };
    const code: StatusCode = if (http_status == 200) .unknown else statusFromHttp(http_status);
    return .{ .code = @backingInt(code), .message = trailers.message };
}

pub const ParsedTrailer = union(enum) {
    none,
    grpc_status: i32,
    grpc_message: []const u8,
};

pub fn parseHeaderLine(line: []const u8) ParsedTrailer {
    const trimmed = std.mem.trimEnd(u8, line, "\r\n");
    const colon = std.mem.indexOfScalar(u8, trimmed, ':') orelse return .none;
    const name = std.mem.trim(u8, trimmed[0..colon], " \t");
    const value = std.mem.trim(u8, trimmed[colon + 1 ..], " \t");

    if (std.ascii.eqlIgnoreCase(name, "grpc-status")) {
        const code = std.fmt.parseInt(i32, value, 10) catch return .none;
        return .{ .grpc_status = code };
    }
    if (std.ascii.eqlIgnoreCase(name, "grpc-message")) {
        return .{ .grpc_message = value };
    }
    return .none;
}

pub fn percentDecode(allocator: Allocator, input: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < input.len) {
        if (input[i] == '%' and i + 2 < input.len) {
            const hi = hexVal(input[i + 1]);
            const lo = hexVal(input[i + 2]);
            if (hi != null and lo != null) {
                try out.append(allocator, (hi.? << 4) | lo.?);
                i += 3;
                continue;
            }
        }
        try out.append(allocator, input[i]);
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

fn hexVal(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

pub const RequestSource = struct {
    ptr: *anyopaque,
    nextFn: *const fn (ptr: *anyopaque) anyerror!?[]const u8,

    pub fn next(self: RequestSource) anyerror!?[]const u8 {
        return self.nextFn(self.ptr);
    }
};

pub const SingleMessage = struct {
    payload: []const u8,
    sent: bool = false,

    pub fn source(self: *SingleMessage) RequestSource {
        return .{ .ptr = self, .nextFn = next };
    }

    fn next(ptr: *anyopaque) anyerror!?[]const u8 {
        const self: *SingleMessage = @ptrCast(@alignCast(ptr));
        if (self.sent) return null;
        self.sent = true;
        return self.payload;
    }
};

pub const MessageSink = struct {
    ptr: *anyopaque,
    messageFn: *const fn (ptr: *anyopaque, payload: []const u8) anyerror!void,

    pub fn message(self: MessageSink, payload: []const u8) anyerror!void {
        return self.messageFn(self.ptr, payload);
    }
};

pub const Transport = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        call: *const fn (
            ptr: *anyopaque,
            allocator: Allocator,
            method_path: []const u8,
            request_frames: []const []const u8,
        ) anyerror!RpcResponse,
        stream: ?*const fn (
            ptr: *anyopaque,
            allocator: Allocator,
            method_path: []const u8,
            source: RequestSource,
            sink: MessageSink,
        ) anyerror!RpcResponse = null,
    };

    pub fn stream(
        self: Transport,
        allocator: Allocator,
        method_path: []const u8,
        source: RequestSource,
        sink: MessageSink,
    ) anyerror!RpcResponse {
        if (self.vtable.stream) |f| return f(self.ptr, allocator, method_path, source, sink);

        var frames: std.ArrayList([]u8) = .empty;
        defer {
            for (frames.items) |f| allocator.free(f);
            frames.deinit(allocator);
        }
        while (try source.next()) |msg| {
            const copy = try allocator.dupe(u8, msg);
            frames.append(allocator, copy) catch |err| {
                allocator.free(copy);
                return err;
            };
        }
        var resp = try self.vtable.call(self.ptr, allocator, method_path, @ptrCast(frames.items));
        errdefer resp.deinit();
        for (resp.messages) |m| try sink.message(m);
        allocator.free(resp.messages);
        resp.messages = &.{};
        return resp;
    }

    pub fn callUnary(
        self: Transport,
        allocator: Allocator,
        method_path: []const u8,
        request_proto: []const u8,
    ) anyerror!RpcResponse {
        return self.vtable.call(self.ptr, allocator, method_path, &.{request_proto});
    }

    pub fn callStreaming(
        self: Transport,
        allocator: Allocator,
        method_path: []const u8,
        request_frames: []const []const u8,
    ) anyerror!RpcResponse {
        return self.vtable.call(self.ptr, allocator, method_path, request_frames);
    }
};

var curl_init_state: std.atomic.Value(u8) = .init(0);

pub fn ensureCurlGlobalInit() GrpcError!void {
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

pub const Wire = enum {
    grpc,
    grpc_web,
};

pub const HttpVersion = enum {
    h2_prior_knowledge,
    negotiate,
};

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

pub const ClientOptions = struct {
    wire: Wire = .grpc,
    http_version: ?HttpVersion = null,
    bearer_token: ?[]const u8 = null,
    extra_headers: []const Header = &.{},
    connect_timeout_ms: u32 = 0,
    timeout_ms: u32 = 0,
};

fn isHeaderToken(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => {},
        else => return false,
    };
    return true;
}

fn isHeaderValue(value: []const u8) bool {
    for (value) |c| if (c == '\r' or c == '\n' or c == 0) return false;
    return true;
}

pub fn headerLine(allocator: Allocator, name: []const u8, value: []const u8) GrpcError![:0]u8 {
    if (!isHeaderToken(name) or !isHeaderValue(value)) return error.InvalidHeader;
    return std.fmt.allocPrintSentinel(allocator, "{s}: {s}", .{ name, value }, 0);
}

pub fn bearerLine(allocator: Allocator, token: ?[]const u8) GrpcError!?[:0]u8 {
    const t = token orelse return null;
    if (t.len == 0 or !isHeaderValue(t)) return error.InvalidHeader;
    return try std.fmt.allocPrintSentinel(allocator, "authorization: Bearer {s}", .{t}, 0);
}

pub const GrpcClient = struct {
    allocator: Allocator,
    endpoint: []u8,
    wire: Wire = .grpc,
    http_version: HttpVersion = .h2_prior_knowledge,
    connect_timeout_ms: u32 = 0,
    timeout_ms: u32 = 0,
    ca_bundle: ?[:0]const u8 = null,
    extra_header_lines: [][:0]u8 = &.{},
    authorization_line: ?[:0]u8 = null,

    pub fn init(allocator: Allocator, endpoint: []const u8) GrpcError!GrpcClient {
        return initWithOptions(allocator, endpoint, .{});
    }

    pub fn initWithOptions(allocator: Allocator, endpoint: []const u8, options: ClientOptions) GrpcError!GrpcClient {
        try ensureCurlGlobalInit();
        const trimmed = std.mem.trimEnd(u8, endpoint, "/");
        if (!std.mem.startsWith(u8, trimmed, "http://") and !std.mem.startsWith(u8, trimmed, "https://")) {
            return error.InvalidUrl;
        }

        const lines = try allocator.alloc([:0]u8, options.extra_headers.len);
        var filled: usize = 0;
        errdefer {
            for (lines[0..filled]) |l| allocator.free(l);
            allocator.free(lines);
        }
        for (options.extra_headers) |h| {
            lines[filled] = try headerLine(allocator, h.name, h.value);
            filled += 1;
        }

        const auth = try bearerLine(allocator, options.bearer_token);
        errdefer if (auth) |a| freeSecret(allocator, a);

        return .{
            .allocator = allocator,
            .endpoint = try allocator.dupe(u8, trimmed),
            .wire = options.wire,
            .http_version = options.http_version orelse switch (options.wire) {
                .grpc => .h2_prior_knowledge,
                .grpc_web => .negotiate,
            },
            .connect_timeout_ms = options.connect_timeout_ms,
            .timeout_ms = options.timeout_ms,
            .ca_bundle = if (std.mem.startsWith(u8, trimmed, "https://")) systemCaBundle() else null,
            .extra_header_lines = lines,
            .authorization_line = auth,
        };
    }

    pub fn deinit(self: *GrpcClient) void {
        self.allocator.free(self.endpoint);
        for (self.extra_header_lines) |l| self.allocator.free(l);
        self.allocator.free(self.extra_header_lines);
        if (self.authorization_line) |a| freeSecret(self.allocator, a);
        self.* = undefined;
    }

    pub fn format(self: *const GrpcClient, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{s} ({s}, {s}", .{ self.endpoint, @tagName(self.wire), @tagName(self.http_version) });
        if (self.authorization_line != null) try writer.writeAll(", bearer token");
        try writer.writeAll(")");
    }

    pub fn transport(self: *GrpcClient) Transport {
        return .{
            .ptr = self,
            .vtable = &.{
                .call = callVtable,
                .stream = streamVtable,
            },
        };
    }

    fn callVtable(
        ptr: *anyopaque,
        allocator: Allocator,
        method_path: []const u8,
        request_frames: []const []const u8,
    ) anyerror!RpcResponse {
        const self: *GrpcClient = @ptrCast(@alignCast(ptr));
        return self.call(allocator, method_path, request_frames);
    }

    fn streamVtable(
        ptr: *anyopaque,
        allocator: Allocator,
        method_path: []const u8,
        source: RequestSource,
        sink: MessageSink,
    ) anyerror!RpcResponse {
        const self: *GrpcClient = @ptrCast(@alignCast(ptr));
        return self.stream(allocator, method_path, source, sink);
    }

    fn begin(self: *const GrpcClient, allocator: Allocator, method_path: []const u8, header_ctx: *CallbackCtx) GrpcError!Request {
        const needs_slash = !std.mem.startsWith(u8, method_path, "/");
        const full_url = if (needs_slash)
            try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ self.endpoint, method_path }, 0)
        else
            try std.fmt.allocPrintSentinel(allocator, "{s}{s}", .{ self.endpoint, method_path }, 0);
        const easy = curl_pool.shared.acquire() orelse {
            allocator.free(full_url);
            return error.CurlInitFailed;
        };
        var req: Request = .{ .easy = easy, .url = full_url };
        errdefer req.deinit(allocator);

        switch (self.wire) {
            .grpc => {
                try req.header("content-type: application/grpc");
                try req.header("te: trailers");
            },
            .grpc_web => try req.header("content-type: application/grpc-web+proto"),
        }
        try req.header("user-agent: sindri-grpc/0.1");
        try req.header("expect:");
        for (self.extra_header_lines) |line| try req.header(line);
        if (self.authorization_line) |line| try req.header(line);

        const is_https = std.mem.startsWith(u8, self.endpoint, "https://");
        const http_ver: c_long = switch (self.http_version) {
            .h2_prior_knowledge => if (is_https)
                @intCast(curl.CURL_HTTP_VERSION_2TLS)
            else
                @intCast(curl.CURL_HTTP_VERSION_2_PRIOR_KNOWLEDGE),
            .negotiate => @intCast(curl.CURL_HTTP_VERSION_2TLS),
        };

        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_URL, full_url.ptr);
        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_HTTP_VERSION, http_ver);
        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_POST, @as(c_long, 1));
        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_HTTPHEADER, req.headers);
        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_HEADERFUNCTION, &headerCallback);
        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_HEADERDATA, header_ctx);
        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_NOSIGNAL, @as(c_long, 1));
        if (self.ca_bundle) |path| {
            _ = curl.curl_easy_setopt(easy, curl.CURLOPT_CAINFO, path.ptr);
        }
        if (self.connect_timeout_ms > 0) {
            _ = curl.curl_easy_setopt(easy, curl.CURLOPT_CONNECTTIMEOUT_MS, @as(c_long, self.connect_timeout_ms));
        }
        if (self.timeout_ms > 0) {
            _ = curl.curl_easy_setopt(easy, curl.CURLOPT_TIMEOUT_MS, @as(c_long, self.timeout_ms));
        }
        return req;
    }

    pub fn call(
        self: *const GrpcClient,
        allocator: Allocator,
        method_path: []const u8,
        request_frames: []const []const u8,
    ) GrpcError!RpcResponse {
        const framed_req = try encodeFrames(allocator, request_frames);
        defer allocator.free(framed_req);

        var resp_ctx = CallbackCtx{
            .allocator = allocator,
        };
        defer resp_ctx.deinitOnError();

        var req = try self.begin(allocator, method_path, &resp_ctx);
        defer req.deinit(allocator);
        const easy = req.easy;

        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_POSTFIELDS, framed_req.ptr);
        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_POSTFIELDSIZE_LARGE, @as(curl.curl_off_t, @intCast(framed_req.len)));
        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_WRITEFUNCTION, &writeCallback);
        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_WRITEDATA, &resp_ctx);

        const rc = perform(easy);
        if (resp_ctx.oom) return error.OutOfMemory;
        if (rc == curl.CURLE_OPERATION_TIMEDOUT) return error.Timeout;
        if (rc != curl.CURLE_OK) return error.CurlPerformFailed;

        var http_status: c_long = 0;
        _ = curl.curl_easy_getinfo(easy, curl.CURLINFO_RESPONSE_CODE, &http_status);

        const raw_body = try resp_ctx.body.toOwnedSlice(allocator);
        errdefer allocator.free(raw_body);

        var messages: [][]const u8 = undefined;
        var grpc_status: i32 = undefined;
        var encoded_msg: []const u8 = undefined;
        switch (self.wire) {
            .grpc => {
                const resolved = resolveGrpcStatus(http_status, .{
                    .status = resp_ctx.grpc_status,
                    .message = resp_ctx.grpc_message.items,
                });
                grpc_status = resolved.code;
                encoded_msg = resolved.message;
                messages = if (http_status == 200 and raw_body.len > 0)
                    try decodeFrames(allocator, raw_body)
                else
                    try allocator.alloc([]const u8, 0);
            },
            .grpc_web => {
                const body: GrpcWebBody = if (http_status == 200)
                    try decodeGrpcWebBody(allocator, raw_body)
                else
                    .{ .messages = try allocator.alloc([]const u8, 0), .trailers = null };
                messages = body.messages;
                const resolved = resolveGrpcWebStatus(http_status, .{
                    .status = resp_ctx.grpc_status,
                    .message = resp_ctx.grpc_message.items,
                }, body.trailers);
                grpc_status = resolved.code;
                encoded_msg = resolved.message;
            },
        }
        errdefer allocator.free(messages);

        const decoded_msg = try percentDecode(allocator, encoded_msg);
        errdefer allocator.free(decoded_msg);

        resp_ctx.grpc_message.deinit(allocator);
        resp_ctx.grpc_message = .empty;
        resp_ctx.transferred = true;

        return .{
            .allocator = allocator,
            .http_status = @intCast(http_status),
            .grpc_status = grpc_status,
            .grpc_message = decoded_msg,
            .messages = messages,
            .raw_body = raw_body,
        };
    }

    pub fn stream(
        self: *const GrpcClient,
        allocator: Allocator,
        method_path: []const u8,
        source: RequestSource,
        sink: MessageSink,
    ) anyerror!RpcResponse {
        var hdr_ctx = CallbackCtx{ .allocator = allocator };
        defer hdr_ctx.deinitOnError();

        var req = try self.begin(allocator, method_path, &hdr_ctx);
        defer req.deinit(allocator);

        var ctx: StreamCtx = .{
            .allocator = allocator,
            .easy = req.easy,
            .source = source,
            .sink = sink,
            .decoder = .init(self.wire),
        };
        defer ctx.decoder.deinit(allocator);

        _ = curl.curl_easy_setopt(req.easy, curl.CURLOPT_FRESH_CONNECT, @as(c_long, 1));
        _ = curl.curl_easy_setopt(req.easy, curl.CURLOPT_READFUNCTION, &streamReadCallback);
        _ = curl.curl_easy_setopt(req.easy, curl.CURLOPT_READDATA, &ctx);
        _ = curl.curl_easy_setopt(req.easy, curl.CURLOPT_WRITEFUNCTION, &streamWriteCallback);
        _ = curl.curl_easy_setopt(req.easy, curl.CURLOPT_WRITEDATA, &ctx);

        const rc = perform(req.easy);
        if (ctx.err) |err| return err;
        if (hdr_ctx.oom) return error.OutOfMemory;
        if (rc == curl.CURLE_OPERATION_TIMEDOUT) return error.Timeout;
        if (rc != curl.CURLE_OK) return error.CurlPerformFailed;

        var http_status: c_long = 0;
        _ = curl.curl_easy_getinfo(req.easy, curl.CURLINFO_RESPONSE_CODE, &http_status);

        const headers: Trailers = .{ .status = hdr_ctx.grpc_status, .message = hdr_ctx.grpc_message.items };
        const resolved: ResolvedStatus = switch (self.wire) {
            .grpc => resolveGrpcStatus(http_status, headers),
            .grpc_web => resolveGrpcWebStatus(http_status, headers, ctx.decoder.trailers()),
        };
        if (http_status == 200 and resolved.code == @backingInt(StatusCode.ok)) try ctx.decoder.finish();

        const decoded_msg = try percentDecode(allocator, resolved.message);
        return .{
            .allocator = allocator,
            .http_status = @intCast(http_status),
            .grpc_status = resolved.code,
            .grpc_message = decoded_msg,
            .messages = &.{},
            .raw_body = &.{},
        };
    }
};

pub fn freeSecret(allocator: Allocator, secret: [:0]u8) void {
    std.crypto.secureZero(u8, secret);
    allocator.free(secret);
}

const CallbackCtx = struct {
    allocator: Allocator,
    body: std.ArrayList(u8) = .empty,
    grpc_status: ?i32 = null,
    grpc_message: std.ArrayList(u8) = .empty,
    oom: bool = false,
    transferred: bool = false,

    fn deinitOnError(self: *CallbackCtx) void {
        if (!self.transferred) {
            self.body.deinit(self.allocator);
            self.grpc_message.deinit(self.allocator);
        }
    }
};

fn writeCallback(
    ptr: [*c]const u8,
    size: usize,
    nmemb: usize,
    userdata: ?*anyopaque,
) callconv(.c) usize {
    const ctx: *CallbackCtx = @ptrCast(@alignCast(userdata orelse return 0));
    const total = size * nmemb;
    if (total == 0) return 0;
    ctx.body.appendSlice(ctx.allocator, ptr[0..total]) catch {
        ctx.oom = true;
        return 0;
    };
    return total;
}

fn headerCallback(
    ptr: [*c]const u8,
    size: usize,
    nmemb: usize,
    userdata: ?*anyopaque,
) callconv(.c) usize {
    const ctx: *CallbackCtx = @ptrCast(@alignCast(userdata orelse return 0));
    const total = size * nmemb;
    if (total == 0) return 0;
    const line = ptr[0..total];
    switch (parseHeaderLine(line)) {
        .none => {},
        .grpc_status => |code| ctx.grpc_status = code,
        .grpc_message => |msg| {
            ctx.grpc_message.clearRetainingCapacity();
            ctx.grpc_message.appendSlice(ctx.allocator, msg) catch {
                ctx.oom = true;
                return 0;
            };
        },
    }
    return total;
}

const Request = struct {
    easy: *curl.CURL,
    url: [:0]u8,
    headers: ?*curl.struct_curl_slist = null,

    fn header(self: *Request, line: [*:0]const u8) Allocator.Error!void {
        self.headers = curl.curl_slist_append(self.headers, line) orelse return error.OutOfMemory;
    }

    fn deinit(self: *Request, allocator: Allocator) void {
        curl_pool.shared.release(self.easy);
        if (self.headers) |h| curl.curl_slist_free_all(h);
        allocator.free(self.url);
    }
};

const StreamCtx = struct {
    allocator: Allocator,
    easy: *curl.CURL,
    source: RequestSource,
    sink: MessageSink,
    decoder: FrameDecoder,
    out_header: [frame_header_len]u8 = undefined,
    out_payload: ?[]const u8 = null,
    out_pos: usize = 0,
    source_done: bool = false,
    err: ?anyerror = null,
};

fn streamReadCallback(buffer: [*c]u8, size: usize, nitems: usize, userdata: ?*anyopaque) callconv(.c) usize {
    const ctx: *StreamCtx = @ptrCast(@alignCast(userdata orelse return curl.CURL_READFUNC_ABORT));
    const dest = buffer[0 .. size * nitems];
    var written: usize = 0;
    while (written < dest.len) {
        const payload = ctx.out_payload orelse blk: {
            if (ctx.source_done) break;
            const next = ctx.source.next() catch |err| {
                ctx.err = err;
                return curl.CURL_READFUNC_ABORT;
            } orelse {
                ctx.source_done = true;
                break;
            };
            if (next.len > std.math.maxInt(u32)) {
                ctx.err = error.MessageTooLarge;
                return curl.CURL_READFUNC_ABORT;
            }
            ctx.out_header[0] = 0;
            std.mem.writeInt(u32, ctx.out_header[1..5], @intCast(next.len), .big);
            ctx.out_payload = next;
            ctx.out_pos = 0;
            break :blk next;
        };
        if (ctx.out_pos < frame_header_len) {
            const n = @min(frame_header_len - ctx.out_pos, dest.len - written);
            @memcpy(dest[written..][0..n], ctx.out_header[ctx.out_pos..][0..n]);
            written += n;
            ctx.out_pos += n;
        }
        const sent = ctx.out_pos -| frame_header_len;
        const n = @min(payload.len - sent, dest.len - written);
        @memcpy(dest[written..][0..n], payload[sent..][0..n]);
        written += n;
        ctx.out_pos += n;
        if (ctx.out_pos == frame_header_len + payload.len) ctx.out_payload = null;
    }
    return written;
}

fn streamWriteCallback(ptr: [*c]const u8, size: usize, nmemb: usize, userdata: ?*anyopaque) callconv(.c) usize {
    const ctx: *StreamCtx = @ptrCast(@alignCast(userdata orelse return 0));
    const total = size * nmemb;
    if (total == 0) return 0;
    var status: c_long = 0;
    _ = curl.curl_easy_getinfo(ctx.easy, curl.CURLINFO_RESPONSE_CODE, &status);
    if (status != 200) return total;
    ctx.decoder.feed(ctx.allocator, ptr[0..total], ctx.sink) catch |err| {
        ctx.err = err;
        return 0;
    };
    return total;
}

test "gRPC frame encoding and decoding match length-prefixed wire format" {
    const gpa = std.testing.allocator;

    const frame = try encodeFrame(gpa, "hello");
    defer gpa.free(frame);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x00, 0x00, 0x00, 0x00, 0x05, 'h', 'e', 'l', 'l', 'o' }, frame);

    const decoded = try decodeFrames(gpa, frame);
    defer gpa.free(decoded);
    try std.testing.expectEqual(@as(usize, 1), decoded.len);
    try std.testing.expectEqualStrings("hello", decoded[0]);

    const multi = try encodeFrames(gpa, &.{ "chunk1", "", "chunk3!" });
    defer gpa.free(multi);
    const decoded_multi = try decodeFrames(gpa, multi);
    defer gpa.free(decoded_multi);
    try std.testing.expectEqual(@as(usize, 3), decoded_multi.len);
    try std.testing.expectEqualStrings("chunk1", decoded_multi[0]);
    try std.testing.expectEqualStrings("", decoded_multi[1]);
    try std.testing.expectEqualStrings("chunk3!", decoded_multi[2]);

    try std.testing.expectError(error.CompressedFrameUnsupported, decodeFrames(gpa, &[_]u8{ 1, 0, 0, 0, 0 }));
    try std.testing.expectError(error.TruncatedFrameHeader, decodeFrames(gpa, &[_]u8{ 0, 0, 0 }));
    try std.testing.expectError(error.TruncatedFramePayload, decodeFrames(gpa, &[_]u8{ 0, 0, 0, 0, 10, 'a', 'b' }));
}

const CollectingSink = struct {
    gpa: Allocator,
    messages: std.ArrayList([]u8) = .empty,

    fn deinit(self: *CollectingSink) void {
        for (self.messages.items) |m| self.gpa.free(m);
        self.messages.deinit(self.gpa);
    }

    fn sink(self: *CollectingSink) MessageSink {
        return .{ .ptr = self, .messageFn = message };
    }

    fn message(ptr: *anyopaque, payload: []const u8) anyerror!void {
        const self: *CollectingSink = @ptrCast(@alignCast(ptr));
        const copy = try self.gpa.dupe(u8, payload);
        errdefer self.gpa.free(copy);
        try self.messages.append(self.gpa, copy);
    }
};

test "FrameDecoder yields each message once it is whole, however the body is split" {
    const gpa = std.testing.allocator;
    const body = try encodeFrames(gpa, &.{ "chunk1", "", "chunk3!" });
    defer gpa.free(body);

    for ([_]usize{ 1, 3, 5, 7, body.len }) |piece| {
        var collected: CollectingSink = .{ .gpa = gpa };
        defer collected.deinit();
        var dec: FrameDecoder = .init(.grpc);
        defer dec.deinit(gpa);
        var pos: usize = 0;
        while (pos < body.len) {
            const end = @min(body.len, pos + piece);
            try dec.feed(gpa, body[pos..end], collected.sink());
            pos = end;
        }
        try dec.finish();
        try std.testing.expectEqual(@as(usize, 3), collected.messages.items.len);
        try std.testing.expectEqualStrings("chunk1", collected.messages.items[0]);
        try std.testing.expectEqualStrings("", collected.messages.items[1]);
        try std.testing.expectEqualStrings("chunk3!", collected.messages.items[2]);
        try std.testing.expect(dec.trailers() == null);
    }

    var collected: CollectingSink = .{ .gpa = gpa };
    defer collected.deinit();
    var truncated: FrameDecoder = .init(.grpc);
    defer truncated.deinit(gpa);
    try truncated.feed(gpa, body[0..3], collected.sink());
    try std.testing.expectError(error.TruncatedFrameHeader, truncated.finish());
    try truncated.feed(gpa, body[3..8], collected.sink());
    try std.testing.expectError(error.TruncatedFramePayload, truncated.finish());
}

test "FrameDecoder takes a trailer frame only on gRPC-web, and only as the last frame" {
    const gpa = std.testing.allocator;
    const body = try testGrpcWebBody(gpa, &.{"hello"}, "grpc-status: 5\r\ngrpc-message: gone\r\n");
    defer gpa.free(body);

    var collected: CollectingSink = .{ .gpa = gpa };
    defer collected.deinit();
    var web: FrameDecoder = .init(.grpc_web);
    defer web.deinit(gpa);
    try web.feed(gpa, body, collected.sink());
    try web.finish();
    try std.testing.expectEqual(@as(usize, 1), collected.messages.items.len);
    const t = web.trailers().?;
    try std.testing.expectEqual(@as(?i32, 5), t.status);
    try std.testing.expectEqualStrings("gone", t.message);
    try std.testing.expectError(error.DataAfterTrailerFrame, web.feed(gpa, body[0..1], collected.sink()));

    var native: FrameDecoder = .init(.grpc);
    defer native.deinit(gpa);
    try std.testing.expectError(error.UnknownFrameFlags, native.feed(gpa, body, collected.sink()));
    var compressed: FrameDecoder = .init(.grpc);
    defer compressed.deinit(gpa);
    try std.testing.expectError(error.CompressedFrameUnsupported, compressed.feed(gpa, &.{ 1, 0, 0, 0, 0 }, collected.sink()));
}

test "gRPC trailer header parsing and percent-decoding" {
    const gpa = std.testing.allocator;
    try std.testing.expectEqual(ParsedTrailer{ .grpc_status = 5 }, parseHeaderLine("grpc-status: 5\r\n"));
    try std.testing.expectEqual(ParsedTrailer{ .grpc_status = 0 }, parseHeaderLine("GRPC-STATUS: 0\n"));

    const msg_parsed = parseHeaderLine("grpc-message: action%20not%20found%21\r\n");
    try std.testing.expectEqualStrings("action%20not%20found%21", msg_parsed.grpc_message);

    const decoded = try percentDecode(gpa, msg_parsed.grpc_message);
    defer gpa.free(decoded);
    try std.testing.expectEqualStrings("action not found!", decoded);
}

test "GrpcClient validates endpoint URL scheme and initializes libcurl cleanly" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.InvalidUrl, GrpcClient.init(gpa, "grpc://localhost:50051"));

    var client = try GrpcClient.init(gpa, "http://127.0.0.1:50051/");
    defer client.deinit();
    try std.testing.expectEqualStrings("http://127.0.0.1:50051", client.endpoint);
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

fn testTrailerFrame(allocator: Allocator, block: []const u8) ![]u8 {
    const frame = try encodeFrame(allocator, block);
    frame[0] = trailer_frame_flag;
    return frame;
}

fn testGrpcWebBody(allocator: Allocator, messages: []const []const u8, trailer_block: ?[]const u8) ![]u8 {
    const data = try encodeFrames(allocator, messages);
    defer allocator.free(data);
    const trailer = if (trailer_block) |b| try testTrailerFrame(allocator, b) else try allocator.alloc(u8, 0);
    defer allocator.free(trailer);
    return std.mem.concat(allocator, u8, &.{ data, trailer });
}

test "decodeGrpcWebBody returns the messages and the trailers from the 0x80 frame" {
    const gpa = std.testing.allocator;
    const body = try testGrpcWebBody(gpa, &.{ "first", "second" }, "grpc-status: 0\r\ngrpc-message: all%20good\r\n");
    defer gpa.free(body);

    const decoded = try decodeGrpcWebBody(gpa, body);
    defer gpa.free(decoded.messages);
    try std.testing.expectEqual(@as(usize, 2), decoded.messages.len);
    try std.testing.expectEqualStrings("first", decoded.messages[0]);
    try std.testing.expectEqualStrings("second", decoded.messages[1]);
    try std.testing.expectEqual(@as(?i32, 0), decoded.trailers.?.status);
    try std.testing.expectEqualStrings("all%20good", decoded.trailers.?.message);

    const resolved = resolveGrpcWebStatus(200, .{}, decoded.trailers);
    try std.testing.expectEqual(@as(i32, 0), resolved.code);
}

test "decodeGrpcWebBody reports a non-zero status from the trailer frame over the headers" {
    const gpa = std.testing.allocator;
    const body = try testGrpcWebBody(gpa, &.{}, "GRPC-Status: 5\ngrpc-message: action%20missing");
    defer gpa.free(body);

    const decoded = try decodeGrpcWebBody(gpa, body);
    defer gpa.free(decoded.messages);
    try std.testing.expectEqual(@as(usize, 0), decoded.messages.len);

    const resolved = resolveGrpcWebStatus(200, .{ .status = 0 }, decoded.trailers);
    try std.testing.expectEqual(@backingInt(StatusCode.not_found), resolved.code);
    try std.testing.expectEqualStrings("action%20missing", resolved.message);
}

test "a trailers-only gRPC-web response takes its status from the headers" {
    const gpa = std.testing.allocator;
    const decoded = try decodeGrpcWebBody(gpa, "");
    defer gpa.free(decoded.messages);
    try std.testing.expectEqual(@as(?Trailers, null), decoded.trailers);

    const resolved = resolveGrpcWebStatus(200, .{ .status = 16, .message = "no%20token" }, decoded.trailers);
    try std.testing.expectEqual(@backingInt(StatusCode.unauthenticated), resolved.code);
    try std.testing.expectEqualStrings("no%20token", resolved.message);
}

test "a gRPC-web response without any grpc-status follows the HTTP status" {
    try std.testing.expectEqual(@backingInt(StatusCode.unknown), resolveGrpcWebStatus(200, .{}, null).code);
    try std.testing.expectEqual(@backingInt(StatusCode.unknown), resolveGrpcWebStatus(200, .{}, .{}).code);
    try std.testing.expectEqual(@backingInt(StatusCode.unauthenticated), resolveGrpcWebStatus(401, .{}, null).code);
    try std.testing.expectEqual(@backingInt(StatusCode.permission_denied), resolveGrpcWebStatus(403, .{}, null).code);
    try std.testing.expectEqual(@backingInt(StatusCode.unavailable), resolveGrpcWebStatus(503, .{}, null).code);
    try std.testing.expectEqual(@backingInt(StatusCode.unavailable), resolveGrpcWebStatus(502, .{ .status = 14 }, null).code);
}

test "a native gRPC response without grpc-status follows the HTTP status, and a 200 is not OK" {
    try std.testing.expectEqual(@backingInt(StatusCode.unknown), resolveGrpcStatus(200, .{}).code);
    try std.testing.expectEqual(@backingInt(StatusCode.unauthenticated), resolveGrpcStatus(401, .{}).code);
    try std.testing.expectEqual(@backingInt(StatusCode.permission_denied), resolveGrpcStatus(403, .{}).code);
    try std.testing.expectEqual(@backingInt(StatusCode.unavailable), resolveGrpcStatus(429, .{}).code);
    try std.testing.expectEqual(@backingInt(StatusCode.ok), resolveGrpcStatus(200, .{ .status = 0 }).code);
    const resolved = resolveGrpcStatus(503, .{ .status = 8, .message = "over%20quota" });
    try std.testing.expectEqual(@backingInt(StatusCode.resource_exhausted), resolved.code);
    try std.testing.expectEqualStrings("over%20quota", resolved.message);
}

test "FrameDecoder allocates for the bytes that arrive, not the length a header claims" {
    var backing: [64 * 1024]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&backing);
    const a = fba.allocator();
    var collected: CollectingSink = .{ .gpa = std.testing.allocator };
    defer collected.deinit();
    var dec: FrameDecoder = .init(.grpc);
    defer dec.deinit(a);
    try dec.feed(a, &.{ 0, 0xff, 0xff, 0xff, 0xf0 }, collected.sink());
    try dec.feed(a, "partial", collected.sink());
    try std.testing.expectError(error.TruncatedFramePayload, dec.finish());
    try std.testing.expectEqual(0, collected.messages.items.len);
}

test "decodeGrpcWebBody rejects truncated, compressed, unknown and misplaced frames" {
    const gpa = std.testing.allocator;
    const body = try testGrpcWebBody(gpa, &.{"payload"}, "grpc-status: 0\r\n");
    defer gpa.free(body);

    for (1..body.len) |cut| {
        const result = decodeGrpcWebBody(gpa, body[0..cut]);
        if (result) |decoded| {
            gpa.free(decoded.messages);
            try std.testing.expectEqual(frame_header_len + "payload".len, cut);
        } else |err| switch (err) {
            error.TruncatedFrameHeader, error.TruncatedFramePayload => {},
            else => return err,
        }
    }

    try std.testing.expectError(error.CompressedFrameUnsupported, decodeGrpcWebBody(gpa, &[_]u8{ 0x01, 0, 0, 0, 0 }));
    try std.testing.expectError(error.CompressedFrameUnsupported, decodeGrpcWebBody(gpa, &[_]u8{ 0x81, 0, 0, 0, 0 }));
    try std.testing.expectError(error.UnknownFrameFlags, decodeGrpcWebBody(gpa, &[_]u8{ 0x02, 0, 0, 0, 0 }));

    const after = try std.mem.concat(gpa, u8, &.{ body, &[_]u8{ 0, 0, 0, 0, 0 } });
    defer gpa.free(after);
    try std.testing.expectError(error.DataAfterTrailerFrame, decodeGrpcWebBody(gpa, after));
}

test "GrpcClient rejects header injection and never formats the bearer token" {
    const gpa = std.testing.allocator;
    const token = "s3cr3t-token-value";

    try std.testing.expectError(error.InvalidHeader, GrpcClient.initWithOptions(gpa, "http://127.0.0.1:1", .{
        .bearer_token = "abc\r\nx-evil: 1",
    }));
    try std.testing.expectError(error.InvalidHeader, GrpcClient.initWithOptions(gpa, "http://127.0.0.1:1", .{
        .extra_headers = &.{ .{ .name = "x-ok", .value = "v" }, .{ .name = "bad name", .value = "v" } },
    }));

    var client = try GrpcClient.initWithOptions(gpa, "http://127.0.0.1:1", .{
        .wire = .grpc_web,
        .bearer_token = token,
    });
    defer client.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try out.writer.print("{f}", .{client});
    try std.testing.expectEqualStrings("http://127.0.0.1:1 (grpc_web, negotiate, bearer token)", out.written());
}

const Io = std.Io;

const StubResponse = struct {
    status: std.http.Status = .ok,
    headers: []const std.http.Header = &.{},
    body: []const u8 = "",
};

const StubRequest = struct {
    version: std.http.Version = .@"HTTP/1.0",
    target: [128]u8 = undefined,
    target_len: usize = 0,
    content_type: [64]u8 = undefined,
    content_type_len: usize = 0,
    authorization: [128]u8 = undefined,
    authorization_len: usize = 0,
    extra: [64]u8 = undefined,
    extra_len: usize = 0,
    has_te: bool = false,
    body: [256]u8 = undefined,
    body_len: usize = 0,

    fn copy(dst: []u8, len: *usize, src: []const u8) void {
        len.* = @min(dst.len, src.len);
        @memcpy(dst[0..len.*], src[0..len.*]);
    }
};

const GrpcWebStub = struct {
    server: Io.net.Server,
    io: Io,
    responses: []const StubResponse,
    requests: []StubRequest,
    stall: bool = false,

    fn serve(self: *GrpcWebStub) void {
        for (self.responses, self.requests) |resp, *seen| self.serveOne(resp, seen) catch return;
    }

    fn wake(self: *GrpcWebStub) void {
        var stream = self.server.socket.address.connect(self.io, .{ .mode = .stream }) catch return;
        stream.close(self.io);
    }

    fn serveOne(self: *GrpcWebStub, resp: StubResponse, seen: *StubRequest) !void {
        var stream = try self.server.accept(self.io);
        defer stream.close(self.io);
        const read_deadline: std.posix.timeval = .{ .sec = 10, .usec = 0 };
        try std.posix.setsockopt(stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&read_deadline));

        var recv_buf: [4096]u8 = undefined;
        var send_buf: [4096]u8 = undefined;
        var net_reader = stream.reader(self.io, &recv_buf);
        var net_writer = stream.writer(self.io, &send_buf);
        var http_server = std.http.Server.init(&net_reader.interface, &net_writer.interface);
        var req = try http_server.receiveHead();

        seen.version = req.head.version;
        StubRequest.copy(&seen.target, &seen.target_len, req.head.target);
        var it = req.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "content-type")) StubRequest.copy(&seen.content_type, &seen.content_type_len, h.value);
            if (std.ascii.eqlIgnoreCase(h.name, "authorization")) StubRequest.copy(&seen.authorization, &seen.authorization_len, h.value);
            if (std.ascii.eqlIgnoreCase(h.name, "x-sindri-test")) StubRequest.copy(&seen.extra, &seen.extra_len, h.value);
            if (std.ascii.eqlIgnoreCase(h.name, "te")) seen.has_te = true;
        }
        var body_buf: [256]u8 = undefined;
        const body_reader = req.readerExpectNone(&body_buf);
        seen.body_len = try body_reader.readSliceShort(&seen.body);

        if (self.stall) {
            _ = net_reader.interface.discardRemaining() catch {};
            return;
        }
        try req.respond(resp.body, .{ .status = resp.status, .keep_alive = false, .extra_headers = resp.headers });
    }
};

test "GrpcClient speaks gRPC-web over HTTP/1.1 with a bearer token and round-trips the status" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const listen_addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const endpoint = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/cache/", .{server.socket.address.getPort()});
    defer gpa.free(endpoint);

    const with_trailer_frame = try testGrpcWebBody(gpa, &.{"result-bytes"}, "grpc-status: 5\r\ngrpc-message: action%20missing\r\n");
    defer gpa.free(with_trailer_frame);
    const ok_body = try testGrpcWebBody(gpa, &.{"ok-bytes"}, "grpc-status: 0\r\n");
    defer gpa.free(ok_body);

    const responses = [_]StubResponse{
        .{ .body = with_trailer_frame, .headers = &.{.{ .name = "content-type", .value = "application/grpc-web+proto" }} },
        .{ .headers = &.{
            .{ .name = "content-type", .value = "application/grpc-web+proto" },
            .{ .name = "grpc-status", .value = "16" },
            .{ .name = "grpc-message", .value = "unknown%20token" },
        } },
        .{ .status = .unauthorized, .body = "<html>no</html>" },
        .{ .body = ok_body },
    };
    var requests: [responses.len]StubRequest = @splat(.{});
    var stub: GrpcWebStub = .{ .server = server, .io = io, .responses = &responses, .requests = &requests };
    const thread = try std.Thread.spawn(.{}, GrpcWebStub.serve, .{&stub});
    var joined = false;
    errdefer if (!joined) {
        stub.wake();
        thread.join();
    };

    const token = "dev-token-0123456789";
    var client = try GrpcClient.initWithOptions(gpa, endpoint, .{
        .wire = .grpc_web,
        .bearer_token = token,
        .extra_headers = &.{.{ .name = "x-sindri-test", .value = "hello" }},
        .connect_timeout_ms = 5_000,
        .timeout_ms = 10_000,
    });
    defer client.deinit();
    const tr = client.transport();
    const method = "/build.bazel.remote.execution.v2.ActionCache/GetActionResult";

    var outcomes: [responses.len]?RpcResponse = @splat(null);
    defer for (&outcomes) |*o| if (o.*) |*r| r.deinit();
    for (&outcomes) |*o| o.* = try tr.callUnary(gpa, method, "request-bytes");
    thread.join();
    joined = true;

    for (requests) |r| {
        try std.testing.expectEqual(std.http.Version.@"HTTP/1.1", r.version);
        try std.testing.expectEqualStrings("/cache" ++ method, r.target[0..r.target_len]);
        try std.testing.expectEqualStrings("application/grpc-web+proto", r.content_type[0..r.content_type_len]);
        try std.testing.expectEqualStrings("Bearer " ++ token, r.authorization[0..r.authorization_len]);
        try std.testing.expectEqualStrings("hello", r.extra[0..r.extra_len]);
        try std.testing.expect(!r.has_te);
        const frames = try decodeFrames(gpa, r.body[0..r.body_len]);
        defer gpa.free(frames);
        try std.testing.expectEqual(@as(usize, 1), frames.len);
        try std.testing.expectEqualStrings("request-bytes", frames[0]);
    }

    const not_found = &outcomes[0].?;
    try std.testing.expect(not_found.isNotFound());
    try std.testing.expectEqualStrings("action missing", not_found.grpc_message);
    try std.testing.expectEqual(@as(usize, 1), not_found.messages.len);
    try std.testing.expectEqualStrings("result-bytes", not_found.messages[0]);

    const trailers_only = &outcomes[1].?;
    try std.testing.expectEqual(@backingInt(StatusCode.unauthenticated), trailers_only.grpc_status);
    try std.testing.expectEqualStrings("unknown token", trailers_only.grpc_message);
    try std.testing.expectEqual(@as(usize, 0), trailers_only.messages.len);

    const http_401 = &outcomes[2].?;
    try std.testing.expectEqual(@as(i64, 401), http_401.http_status);
    try std.testing.expectEqual(@backingInt(StatusCode.unauthenticated), http_401.grpc_status);
    try std.testing.expectEqual(@as(usize, 0), http_401.messages.len);

    const ok = &outcomes[3].?;
    try std.testing.expect(ok.isOk());
    try std.testing.expectEqualStrings("ok-bytes", ok.messages[0]);
}

test "GrpcClient reuses the connection an earlier RPC left open, without its headers" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const listen_addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const endpoint = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}", .{server.socket.address.getPort()});
    defer gpa.free(endpoint);

    const ok_body = try testGrpcWebBody(gpa, &.{"ok-bytes"}, "grpc-status: 0\r\n");
    defer gpa.free(ok_body);
    var stub: curl_pool.KeepAliveStub = .{ .server = server, .io = io, .body = ok_body, .requests = 3 };
    try stub.start();
    errdefer stub.abort();

    const options: ClientOptions = .{ .wire = .grpc_web, .connect_timeout_ms = 5_000, .timeout_ms = 5_000 };
    var with_token = options;
    with_token.bearer_token = "reuse-token";
    var authed = try GrpcClient.initWithOptions(gpa, endpoint, with_token);
    defer authed.deinit();
    var anonymous = try GrpcClient.initWithOptions(gpa, endpoint, options);
    defer anonymous.deinit();
    for ([_]*const GrpcClient{ &authed, &anonymous, &anonymous }) |client| {
        var resp = try client.call(gpa, "/pkg.Service/Method", &.{"x"});
        defer resp.deinit();
        try std.testing.expect(resp.isOk());
    }
    stub.join();
    try std.testing.expectEqualSlices(bool, &.{ true, false, false }, stub.authorized[0..3]);
}

test "GrpcClient gives up with error.Timeout when the server never answers" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const listen_addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const endpoint = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}", .{server.socket.address.getPort()});
    defer gpa.free(endpoint);

    const responses = [_]StubResponse{.{}};
    var requests: [1]StubRequest = @splat(.{});
    var stub: GrpcWebStub = .{ .server = server, .io = io, .responses = &responses, .requests = &requests, .stall = true };
    const thread = try std.Thread.spawn(.{}, GrpcWebStub.serve, .{&stub});
    errdefer {
        stub.wake();
        thread.join();
    }

    var client = try GrpcClient.initWithOptions(gpa, endpoint, .{ .wire = .grpc_web, .connect_timeout_ms = 5_000, .timeout_ms = 200 });
    defer client.deinit();
    try std.testing.expectError(error.Timeout, client.call(gpa, "/pkg.Service/Method", &.{"x"}));
    thread.join();
}

test "a refused connection keeps the CURLcode and libcurl's text, never the bearer token" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const token = "s3cr3t-token-value";

    const listen_addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    const endpoint = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}", .{server.socket.address.getPort()});
    defer gpa.free(endpoint);
    server.deinit(io);

    var client = try GrpcClient.initWithOptions(gpa, endpoint, .{ .wire = .grpc_web, .bearer_token = token, .connect_timeout_ms = 5_000 });
    defer client.deinit();
    try std.testing.expectError(error.CurlPerformFailed, client.call(gpa, "/pkg.Service/Method", &.{"x"}));

    const f = last_curl_failure;
    try std.testing.expectEqual(@as(c_int, curl.CURLE_COULDNT_CONNECT), f.code);
    try std.testing.expect(f.text().len > 0);
    try std.testing.expect(std.mem.indexOf(u8, f.text(), token) == null);
    try std.testing.expect(std.ascii.findIgnoreCase(f.text(), "authorization") == null);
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
