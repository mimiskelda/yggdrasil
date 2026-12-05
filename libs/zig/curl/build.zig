const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const test_filters = b.option(
        []const []const u8,
        "test-filter",
        "Only run tests whose name contains this string (repeatable)",
    ) orelse &.{};

    const os = target.result.os.tag;
    if (os != .linux and !os.isDarwin()) {
        std.debug.panic("libs/zig/curl supports Linux and macOS targets, not {s}", .{@tagName(os)});
    }

    const prebuilt = b.option(
        []const u8,
        "curl-prebuilt",
        "Link lib/libcurl.a, lib/libnghttp2.a and lib/libmbedtls.a from this install prefix of the c-libs step (same target OS and ABI) instead of compiling them",
    );

    const curl_src = b.dependency("curl", .{});
    const translate = b.addTranslateC(.{
        .root_source_file = curl_src.path("include/curl/curl.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    translate.addIncludePath(curl_src.path("include"));
    translate.defineCMacro("CURL_STATICLIB", "1");
    translate.defineCMacro("CURL_DISABLE_TYPECHECK", "1");

    const mod = b.addModule("curl", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "curl_c", .module = translate.createModule() }},
    });
    if (prebuilt) |dir| {
        for ([_][]const u8{ "curl", "nghttp2", "mbedtls" }) |name| {
            mod.addObjectFile(.{ .cwd_relative = b.pathJoin(&.{ dir, "lib", b.fmt("lib{s}.a", .{name}) }) });
        }
    } else {
        const mbedtls = buildMbedtls(b, target, optimize);
        const nghttp2 = buildNghttp2(b, target, optimize);
        const curl = buildCurl(b, target, optimize, mbedtls, nghttp2);
        mod.linkLibrary(curl);
        b.installArtifact(curl);

        const c_libs = b.step("c-libs", "Install the static mbedtls, nghttp2 and curl libraries to <prefix>/lib, for -Dcurl-prebuilt");
        for ([_]*std.Build.Step.Compile{ mbedtls, nghttp2, curl }) |lib| {
            c_libs.dependOn(&b.addInstallArtifact(lib, .{ .h_dir = .disabled }).step);
        }
    }
    linkFrameworks(b, mod);

    const mod_tests = b.addTest(.{
        .root_module = mod,
        .filters = test_filters,
    });
    const run_mod_tests = b.addRunArtifact(mod_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_mod_tests.step);
}

const mbedtls_macros = [_][2][]const u8{
    .{ "MBEDTLS_THREADING_C", "1" },
    .{ "MBEDTLS_THREADING_PTHREAD", "1" },
};

fn buildMbedtls(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    const src = b.dependency("mbedtls", .{});
    const lib = b.addLibrary(.{
        .name = "mbedtls",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    for (mbedtls_macros) |m| lib.root_module.addCMacro(m[0], m[1]);
    lib.root_module.addIncludePath(src.path("include"));
    lib.root_module.addIncludePath(src.path("library"));
    lib.root_module.addCSourceFiles(.{
        .root = src.path("library"),
        .files = &mbedtls_sources,
        .flags = &.{"-std=c99"},
    });
    lib.installHeadersDirectory(src.path("include"), "", .{});
    return lib;
}

fn buildNghttp2(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    const src = b.dependency("nghttp2", .{});
    const lib = b.addLibrary(.{
        .name = "nghttp2",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    lib.root_module.addCMacro("NGHTTP2_STATICLIB", "1");
    lib.root_module.addCMacro("HAVE_ARPA_INET_H", "1");
    lib.root_module.addCMacro("HAVE_NETINET_IN_H", "1");
    lib.root_module.addIncludePath(src.path("lib/includes"));
    lib.root_module.addIncludePath(src.path("lib"));
    lib.root_module.addCSourceFiles(.{
        .root = src.path("lib"),
        .files = &nghttp2_sources,
    });
    lib.installHeadersDirectory(src.path("lib/includes"), "", .{});
    return lib;
}

fn buildCurl(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    mbedtls: *std.Build.Step.Compile,
    nghttp2: *std.Build.Step.Compile,
) *std.Build.Step.Compile {
    const src = b.dependency("curl", .{});
    const lib = b.addLibrary(.{
        .name = "curl",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    const config = b.addConfigHeader(.{ .include_path = "curl_config.h" }, .{});
    addCurlConfig(config, target.result);

    const m = lib.root_module;
    m.addConfigHeader(config);
    m.addCMacro("HAVE_CONFIG_H", "1");
    m.addCMacro("BUILDING_LIBCURL", "1");
    m.addCMacro("CURL_STATICLIB", "1");
    m.addCMacro("CURL_HIDDEN_SYMBOLS", "1");
    m.addCMacro("NGHTTP2_STATICLIB", "1");
    for (mbedtls_macros) |mac| m.addCMacro(mac[0], mac[1]);
    if (target.result.os.tag == .linux) m.addCMacro("_GNU_SOURCE", "1");
    m.addIncludePath(src.path("include"));
    m.addIncludePath(src.path("lib"));
    m.addCSourceFiles(.{
        .root = src.path("lib"),
        .files = &curl_sources,
        .flags = &.{"-fvisibility=hidden"},
    });
    m.linkLibrary(mbedtls);
    m.linkLibrary(nghttp2);
    linkFrameworks(b, m);
    lib.installHeadersDirectory(src.path("include"), "", .{});
    return lib;
}

fn linkFrameworks(b: *std.Build, m: *std.Build.Module) void {
    const target = m.resolved_target.?.result;
    if (!target.os.tag.isDarwin()) return;
    if (b.graph.host.result.os.tag.isDarwin()) {
        if (std.zig.system.darwin.getSdk(b.allocator, b.graph.io, &target)) |sdk| {
            m.addFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "System/Library/Frameworks" }) });
            m.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "usr/lib" }) });
        }
    }
    m.linkFramework("CoreFoundation", .{});
    m.linkFramework("SystemConfiguration", .{});
}

fn flag(on: bool) ?u1 {
    return if (on) 1 else null;
}

fn addCurlConfig(c: *std.Build.Step.ConfigHeader, t: std.Target) void {
    const linux = t.os.tag == .linux;
    const darwin = t.os.tag.isDarwin();

    c.addValues(.{
        .CURL_OS = if (linux) "Linux" else "Darwin",
        .CURL_EXTERN_SYMBOL = {},

        .USE_MBEDTLS = true,
        .USE_NGHTTP2 = true,
        .USE_IPV6 = true,
        .USE_UNIX_SOCKETS = true,
        .USE_RESOLV_THREADED = true,
        .HAVE_THREADS_POSIX = true,

        .CURL_DISABLE_ALTSVC = true,
        .CURL_DISABLE_AWS = true,
        .CURL_DISABLE_COOKIES = true,
        .CURL_DISABLE_DICT = true,
        .CURL_DISABLE_DOH = true,
        .CURL_DISABLE_FILE = true,
        .CURL_DISABLE_FORM_API = true,
        .CURL_DISABLE_FTP = true,
        .CURL_DISABLE_GOPHER = true,
        .CURL_DISABLE_HSTS = true,
        .CURL_DISABLE_HTTPSIG = true,
        .CURL_DISABLE_IMAP = true,
        .CURL_DISABLE_IPFS = true,
        .CURL_DISABLE_KERBEROS_AUTH = true,
        .CURL_DISABLE_LDAP = true,
        .CURL_DISABLE_LDAPS = true,
        .CURL_DISABLE_LIBCURL_OPTION = true,
        .CURL_DISABLE_MIME = true,
        .CURL_DISABLE_MQTT = true,
        .CURL_DISABLE_NEGOTIATE_AUTH = true,
        .CURL_DISABLE_NETRC = true,
        .CURL_DISABLE_POP3 = true,
        .CURL_DISABLE_RTSP = true,
        .CURL_DISABLE_SMB = true,
        .CURL_DISABLE_SMTP = true,
        .CURL_DISABLE_TELNET = true,
        .CURL_DISABLE_TFTP = true,
        .CURL_DISABLE_WEBSOCKETS = true,

        .SIZEOF_INT = t.cTypeByteSize(.int),
        .SIZEOF_LONG = t.cTypeByteSize(.long),
        .SIZEOF_OFF_T = 8,
        .SIZEOF_CURL_OFF_T = 8,
        .SIZEOF_CURL_SOCKET_T = t.cTypeByteSize(.int),
        .SIZEOF_SIZE_T = t.ptrBitWidth() / 8,
        .SIZEOF_TIME_T = 8,

        .HAVE_ARPA_INET_H = true,
        .HAVE_DIRENT_H = true,
        .HAVE_FCNTL_H = true,
        .HAVE_IFADDRS_H = true,
        .HAVE_LIBGEN_H = true,
        .HAVE_LOCALE_H = true,
        .HAVE_NETDB_H = true,
        .HAVE_NETINET_IN_H = true,
        .HAVE_NETINET_TCP_H = true,
        .HAVE_NETINET_UDP_H = true,
        .HAVE_NET_IF_H = true,
        .HAVE_POLL_H = true,
        .HAVE_PWD_H = true,
        .HAVE_STDATOMIC_H = true,
        .HAVE_STDBOOL_H = true,
        .HAVE_STRINGS_H = true,
        .HAVE_SYS_IOCTL_H = true,
        .HAVE_SYS_PARAM_H = true,
        .HAVE_SYS_POLL_H = true,
        .HAVE_SYS_RESOURCE_H = true,
        .HAVE_SYS_SELECT_H = true,
        .HAVE_SYS_TYPES_H = true,
        .HAVE_SYS_UN_H = true,
        .HAVE_TERMIOS_H = true,
        .HAVE_UNISTD_H = true,
        .HAVE_UTIME_H = true,

        .HAVE_ALARM = true,
        .HAVE_ATOMIC = true,
        .HAVE_BASENAME = true,
        .HAVE_BOOL_T = true,
        .HAVE_CLOCK_GETTIME_MONOTONIC = true,
        .HAVE_FCHMOD = true,
        .HAVE_FCNTL = true,
        .HAVE_FCNTL_O_NONBLOCK = true,
        .HAVE_FNMATCH = true,
        .HAVE_FREEADDRINFO = true,
        .HAVE_FSEEKO = true,
        .HAVE_DECL_FSEEKO = true,
        .HAVE_GETADDRINFO = true,
        .HAVE_GETADDRINFO_THREADSAFE = true,
        .HAVE_GETEUID = true,
        .HAVE_GETHOSTNAME = true,
        .HAVE_GETIFADDRS = true,
        .HAVE_GETPEERNAME = true,
        .HAVE_GETPPID = true,
        .HAVE_GETPWUID = true,
        .HAVE_GETPWUID_R = true,
        .HAVE_GETRLIMIT = true,
        .HAVE_GETSOCKNAME = true,
        .HAVE_GETTIMEOFDAY = true,
        .HAVE_GMTIME_R = true,
        .HAVE_IF_NAMETOINDEX = true,
        .HAVE_IOCTL_FIONBIO = true,
        .HAVE_IOCTL_SIOCGIFADDR = true,
        .HAVE_LOCALTIME_R = true,
        .HAVE_OPENDIR = true,
        .HAVE_PIPE = true,
        .HAVE_POLL = true,
        .HAVE_REALPATH = true,
        .HAVE_RECV = true,
        .HAVE_SA_FAMILY_T = true,
        .HAVE_SCHED_YIELD = true,
        .HAVE_SEND = true,
        .HAVE_SENDMSG = true,
        .HAVE_SETLOCALE = true,
        .HAVE_SETRLIMIT = true,
        .HAVE_SIGACTION = true,
        .HAVE_SIGINTERRUPT = true,
        .HAVE_SIGNAL = true,
        .HAVE_SIGSETJMP = true,
        .HAVE_SOCKADDR_IN6_SIN6_SCOPE_ID = true,
        .HAVE_SOCKET = true,
        .HAVE_SOCKETPAIR = true,
        .HAVE_STRCASECMP = true,
        .HAVE_STRERROR_R = true,
        .HAVE_STRUCT_SOCKADDR_STORAGE = true,
        .HAVE_STRUCT_TIMEVAL = true,
        .HAVE_SUSECONDS_T = true,
        .HAVE_UTIME = true,
        .HAVE_UTIMES = true,
        .HAVE_WRITABLE_ARGV = true,
    });

    c.addValues(.{
        .HAVE_GLIBC_STRERROR_R = flag(linux),
        .HAVE_POSIX_STRERROR_R = flag(darwin),

        .HAVE_ACCEPT4 = flag(linux),
        .HAVE_CLOCK_GETTIME_MONOTONIC_RAW = flag(linux),
        .HAVE_EVENTFD = flag(linux),
        .HAVE_FSETXATTR = true,
        .HAVE_FSETXATTR_5 = flag(linux),
        .HAVE_FSETXATTR_6 = flag(darwin),
        .HAVE_GETHOSTBYNAME_R = flag(linux),
        .HAVE_GETHOSTBYNAME_R_6 = flag(linux),
        .HAVE_LINUX_TCP_H = flag(linux),
        .HAVE_MEMRCHR = flag(linux),
        .HAVE_NETINET_IP_H = flag(linux),
        .HAVE_PIPE2 = flag(linux),
        .HAVE_SENDMMSG = flag(linux),
        .HAVE_SYS_EVENTFD_H = flag(linux),

        .HAVE_ARC4RANDOM = flag(darwin),
        .HAVE_MACH_ABSOLUTE_TIME = flag(darwin),
        .HAVE_MEMSET_S = flag(darwin),
        .HAVE_SYS_FILIO_H = flag(darwin),
        .HAVE_SYS_SOCKIO_H = flag(darwin),
    });
}

const curl_sources = [_][]const u8{
    "altsvc.c",
    "amigaos.c",
    "api.c",
    "bufq.c",
    "bufref.c",
    "cf-h1-proxy.c",
    "cf-h2-proxy.c",
    "cf-haproxy.c",
    "cf-https-connect.c",
    "cf-ip-happy.c",
    "cf-recvbuf.c",
    "cf-setup.c",
    "cf-socket.c",
    "cfilters.c",
    "conncache.c",
    "connect.c",
    "content_encoding.c",
    "cookie.c",
    "creds.c",
    "cshutdn.c",
    "curl_addrinfo.c",
    "curl_endian.c",
    "curl_fnmatch.c",
    "curl_fopen.c",
    "curl_get_line.c",
    "curl_gethostname.c",
    "curl_gssapi.c",
    "curl_memrchr.c",
    "curl_ntlm_core.c",
    "curl_range.c",
    "curl_sasl.c",
    "curl_sha512_256.c",
    "curl_share.c",
    "curl_sspi.c",
    "curl_threads.c",
    "curl_trc.c",
    "cw-out.c",
    "cw-pause.c",
    "dict.c",
    "dynhds.c",
    "easy.c",
    "easygetopt.c",
    "easyoptions.c",
    "escape.c",
    "fake_addrinfo.c",
    "file.c",
    "fileinfo.c",
    "formdata.c",
    "ftp.c",
    "ftplistparser.c",
    "getenv.c",
    "getinfo.c",
    "gopher.c",
    "hash.c",
    "headers.c",
    "hmac.c",
    "hsts.c",
    "http.c",
    "http1.c",
    "http2.c",
    "http_aws_sigv4.c",
    "http_httpsig.c",
    "curl_ed25519.c",
    "http_chunks.c",
    "http_digest.c",
    "http_negotiate.c",
    "http_ntlm.c",
    "http_proxy.c",
    "idn.c",
    "if2ip.c",
    "imap.c",
    "ldap.c",
    "llist.c",
    "macos.c",
    "md4.c",
    "md5.c",
    "memdebug.c",
    "mime.c",
    "mprintf.c",
    "mqtt.c",
    "multi.c",
    "multi_ev.c",
    "multi_ntfy.c",
    "netrc.c",
    "openldap.c",
    "parsedate.c",
    "peer.c",
    "pingpong.c",
    "pop3.c",
    "progress.c",
    "protocol.c",
    "proxy.c",
    "psl.c",
    "ptrarray.c",
    "rand.c",
    "ratelimit.c",
    "request.c",
    "rtsp.c",
    "select.c",
    "sendf.c",
    "setopt.c",
    "sha256.c",
    "slist.c",
    "smtp.c",
    "socketpair.c",
    "socks.c",
    "socks_gssapi.c",
    "socks_sspi.c",
    "splay.c",
    "strcase.c",
    "strequal.c",
    "strerror.c",
    "telnet.c",
    "tftp.c",
    "thrdpool.c",
    "thrdqueue.c",
    "transfer.c",
    "u8_strset.c",
    "u32_ptrset.c",
    "uint-bset.c",
    "uint-spbset.c",
    "uint-table.c",
    "url.c",
    "urlapi.c",
    "version.c",
    "ws.c",
    "vauth/cleartext.c",
    "vauth/cram.c",
    "vauth/digest.c",
    "vauth/digest_sspi.c",
    "vauth/gsasl.c",
    "vauth/krb5_gssapi.c",
    "vauth/krb5_sspi.c",
    "vauth/ntlm.c",
    "vauth/ntlm_sspi.c",
    "vauth/oauth2.c",
    "vauth/spnego_gssapi.c",
    "vauth/spnego_sspi.c",
    "vauth/vauth.c",
    "vdns/asyn-ares.c",
    "vdns/asyn-base.c",
    "vdns/asyn-thrdd.c",
    "vdns/cf-dns.c",
    "vdns/dnscache.c",
    "vdns/doh.c",
    "vdns/hostip.c",
    "vdns/hostip4.c",
    "vdns/hostip6.c",
    "vdns/httpsrr.c",
    "vtls/apple.c",
    "vtls/cipher_suite.c",
    "vtls/gtls.c",
    "vtls/hostcheck.c",
    "vtls/keylog.c",
    "vtls/mbedtls.c",
    "vtls/openssl.c",
    "vtls/rustls.c",
    "vtls/schannel.c",
    "vtls/schannel_verify.c",
    "vtls/vtls.c",
    "vtls/vtls_config.c",
    "vtls/vtls_scache.c",
    "vtls/vtls_spack.c",
    "vtls/wolfssl.c",
    "vtls/x509asn1.c",
    "vquic/capsule.c",
    "vquic/cf-capsule.c",
    "vquic/cf-ngtcp2.c",
    "vquic/cf-ngtcp2-cmn.c",
    "vquic/cf-ngtcp2-proxy.c",
    "vquic/cf-quiche.c",
    "vquic/vquic.c",
    "vquic/vquic-tls.c",
    "vssh/libssh.c",
    "vssh/libssh2.c",
    "vssh/vssh.c",
    "curlx/base64.c",
    "curlx/basename.c",
    "curlx/dynbuf.c",
    "curlx/win32-fopen.c",
    "curlx/inet_ntop.c",
    "curlx/inet_pton.c",
    "curlx/multibyte.c",
    "curlx/nonblock.c",
    "curlx/snprintf.c",
    "curlx/strcopy.c",
    "curlx/strdup.c",
    "curlx/strerr.c",
    "curlx/strparse.c",
    "curlx/timediff.c",
    "curlx/timeval.c",
    "curlx/version_win32.c",
    "curlx/wait.c",
    "curlx/warnless.c",
    "curlx/winapi.c",
};

const nghttp2_sources = [_][]const u8{
    "nghttp2_alpn.c",
    "nghttp2_buf.c",
    "nghttp2_callbacks.c",
    "nghttp2_debug.c",
    "nghttp2_extpri.c",
    "nghttp2_frame.c",
    "nghttp2_hd_huffman_data.c",
    "nghttp2_hd_huffman.c",
    "nghttp2_hd.c",
    "nghttp2_helper.c",
    "nghttp2_http.c",
    "nghttp2_map.c",
    "nghttp2_mem.c",
    "nghttp2_option.c",
    "nghttp2_outbound_item.c",
    "nghttp2_pq.c",
    "nghttp2_priority_spec.c",
    "nghttp2_queue.c",
    "nghttp2_ratelim.c",
    "nghttp2_rcbuf.c",
    "nghttp2_session.c",
    "nghttp2_stream.c",
    "nghttp2_submit.c",
    "nghttp2_time.c",
    "nghttp2_version.c",
    "sfparse.c",
};

const mbedtls_sources = [_][]const u8{
    "aes.c",
    "aesce.c",
    "aesni.c",
    "aria.c",
    "asn1parse.c",
    "asn1write.c",
    "base64.c",
    "bignum_core.c",
    "bignum_mod_raw.c",
    "bignum_mod.c",
    "bignum.c",
    "block_cipher.c",
    "camellia.c",
    "ccm.c",
    "chacha20.c",
    "chachapoly.c",
    "cipher_wrap.c",
    "cipher.c",
    "cmac.c",
    "constant_time.c",
    "ctr_drbg.c",
    "debug.c",
    "des.c",
    "dhm.c",
    "ecdh.c",
    "ecdsa.c",
    "ecjpake.c",
    "ecp_curves_new.c",
    "ecp_curves.c",
    "ecp.c",
    "entropy_poll.c",
    "entropy.c",
    "error.c",
    "gcm.c",
    "hkdf.c",
    "hmac_drbg.c",
    "lmots.c",
    "lms.c",
    "md.c",
    "md5.c",
    "memory_buffer_alloc.c",
    "mps_reader.c",
    "mps_trace.c",
    "net_sockets.c",
    "nist_kw.c",
    "oid.c",
    "padlock.c",
    "pem.c",
    "pk_ecc.c",
    "pk_wrap.c",
    "pk.c",
    "pkcs12.c",
    "pkcs5.c",
    "pkcs7.c",
    "pkparse.c",
    "pkwrite.c",
    "platform_util.c",
    "platform.c",
    "poly1305.c",
    "psa_crypto_aead.c",
    "psa_crypto_cipher.c",
    "psa_crypto_client.c",
    "psa_crypto_driver_wrappers_no_static.c",
    "psa_crypto_ecp.c",
    "psa_crypto_ffdh.c",
    "psa_crypto_hash.c",
    "psa_crypto_mac.c",
    "psa_crypto_pake.c",
    "psa_crypto_random.c",
    "psa_crypto_rsa.c",
    "psa_crypto_se.c",
    "psa_crypto_slot_management.c",
    "psa_crypto_storage.c",
    "psa_crypto.c",
    "psa_its_file.c",
    "psa_util.c",
    "ripemd160.c",
    "rsa_alt_helpers.c",
    "rsa.c",
    "sha1.c",
    "sha256.c",
    "sha3.c",
    "sha512.c",
    "ssl_cache.c",
    "ssl_ciphersuites.c",
    "ssl_client.c",
    "ssl_cookie.c",
    "ssl_debug_helpers_generated.c",
    "ssl_msg.c",
    "ssl_ticket.c",
    "ssl_tls.c",
    "ssl_tls12_client.c",
    "ssl_tls12_server.c",
    "ssl_tls13_client.c",
    "ssl_tls13_generic.c",
    "ssl_tls13_keys.c",
    "ssl_tls13_server.c",
    "threading.c",
    "timing.c",
    "version_features.c",
    "version.c",
    "x509_create.c",
    "x509_crl.c",
    "x509_crt.c",
    "x509_csr.c",
    "x509.c",
    "x509write_crt.c",
    "x509write_csr.c",
    "x509write.c",
};
