const std = @import("std");

pub const c = @import("curl_c");

test "libcurl speaks HTTP/2 over TLS" {
    const info: *const c.curl_version_info_data = c.curl_version_info(c.CURLVERSION_NOW);
    try std.testing.expect(info.features & c.CURL_VERSION_SSL != 0);
    try std.testing.expect(info.features & c.CURL_VERSION_HTTP2 != 0);
    try std.testing.expect(info.features & c.CURL_VERSION_THREADSAFE != 0);
    try std.testing.expect(std.mem.startsWith(u8, std.mem.span(info.ssl_version), "mbedTLS/"));
}

test "libcurl supports only HTTP and HTTPS" {
    const info: *const c.curl_version_info_data = c.curl_version_info(c.CURLVERSION_NOW);
    var protocols: [8][]const u8 = undefined;
    var n: usize = 0;
    var it: [*]const ?[*:0]const u8 = @ptrCast(info.protocols);
    while (it[0]) |p| : (it += 1) {
        try std.testing.expect(n < protocols.len);
        protocols[n] = std.mem.span(p);
        n += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqualStrings("http", protocols[0]);
    try std.testing.expectEqualStrings("https", protocols[1]);
}
