const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const digest_mod = @import("../cas/digest.zig");
const local_cas = @import("../cas/local_cas.zig");
const merkle = @import("../cas/merkle.zig");
const action_cache = @import("../cas/action_cache.zig");
const action_key = @import("../ir/action_key.zig");
const read_only_tree = @import("../cas/read_only_tree.zig");
const path_mod = @import("../loader/path.zig");
const ir = @import("../ir/ir.zig");
const failure_report = @import("failure_report.zig");
const toolchains_mod = @import("toolchains.zig");
const process_group = @import("process_group.zig");
const captured_stream = @import("captured_stream.zig");
const events = @import("events.zig");
const progress = @import("progress.zig");
const diagnostic = @import("../diagnostic/diagnostic.zig");

pub const Digest = digest_mod.Digest;
pub const ActionDigest = action_cache.ActionDigest;
pub const LocalCas = local_cas.LocalCas;
pub const ActionCache = action_cache.ActionCache;
pub const ActionResult = action_cache.ActionResult;
pub const OutputFile = action_cache.OutputFile;
pub const Action = ir.Action;
pub const ActionFailure = failure_report.ActionFailure;
pub const Termination = failure_report.Termination;

pub const ExecuteRequest = struct {
    action: Action,
    action_digest: ActionDigest,
    local_key: ?ActionDigest = null,
    input_root_digest: Digest,
    failure: ?*ActionFailure = null,
    toolchains: []const toolchains_mod.Mount = &.{},
    timeout_s: ?u64 = null,
    skip_cache_lookup: bool = false,
    stages: ?events.StageReporter = null,
    progress: ?progress.ChildPipe = null,
    diag: ?*diagnostic.Diagnostic = null,

    pub fn localKey(self: ExecuteRequest) ActionDigest {
        return self.local_key orelse self.action_digest;
    }
};

pub const Executor = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        execute: *const fn (
            ptr: *anyopaque,
            io: Io,
            allocator: Allocator,
            req: ExecuteRequest,
        ) anyerror!ActionResult,
        check_cache: ?*const fn (
            ptr: *anyopaque,
            io: Io,
            allocator: Allocator,
            req: ExecuteRequest,
        ) anyerror!?ActionResult = null,
    };

    pub fn execute(
        self: Executor,
        io: Io,
        allocator: Allocator,
        req: ExecuteRequest,
    ) anyerror!ActionResult {
        return self.vtable.execute(self.ptr, io, allocator, req);
    }

    pub fn checkCache(
        self: Executor,
        io: Io,
        allocator: Allocator,
        req: ExecuteRequest,
    ) anyerror!?ActionResult {
        if (self.vtable.check_cache) |cb| {
            return cb(self.ptr, io, allocator, req);
        }
        return null;
    }
};

var global_sandbox_counter: std.atomic.Value(u64) = .init(0);

pub const SandboxExecutor = struct {
    allocator: Allocator,
    sandbox_parent_dir: Io.Dir,
    sandbox_parent_abs: []u8,
    cas: *LocalCas,
    action_cache: *ActionCache,
    warn_writer: ?*Io.Writer = null,
    warned_fallback: std.atomic.Value(bool) = .init(false),
    probe: *BwrapProbe = &process_bwrap_probe,

    pub fn init(
        io: Io,
        allocator: Allocator,
        monorepo_root: []const u8,
        cas: *LocalCas,
        ac: *ActionCache,
    ) !SandboxExecutor {
        var root_dir = try Io.Dir.openDirAbsolute(io, monorepo_root, .{});
        defer root_dir.close(io);

        try root_dir.createDirPath(io, ".sindri/sandbox");
        var sandbox_parent_dir = try root_dir.openDir(io, ".sindri/sandbox", .{ .iterate = true });
        errdefer sandbox_parent_dir.close(io);

        const sandbox_parent_abs = try Io.Dir.path.join(allocator, &.{ monorepo_root, ".sindri", "sandbox" });

        return .{
            .allocator = allocator,
            .sandbox_parent_dir = sandbox_parent_dir,
            .sandbox_parent_abs = sandbox_parent_abs,
            .cas = cas,
            .action_cache = ac,
        };
    }

    pub fn deinit(self: *SandboxExecutor, io: Io) void {
        self.sandbox_parent_dir.close(io);
        self.allocator.free(self.sandbox_parent_abs);
        self.* = undefined;
    }

    pub fn executor(self: *SandboxExecutor) Executor {
        return .{
            .ptr = self,
            .vtable = &.{
                .execute = executeVtable,
            },
        };
    }

    fn executeVtable(
        ptr: *anyopaque,
        io: Io,
        allocator: Allocator,
        req: ExecuteRequest,
    ) anyerror!ActionResult {
        const self: *SandboxExecutor = @ptrCast(@alignCast(ptr));
        return self.execute(io, allocator, req);
    }

    pub fn execute(
        self: *SandboxExecutor,
        io: Io,
        allocator: Allocator,
        req: ExecuteRequest,
    ) !ActionResult {
        if (req.action.argv.len == 0) return error.EmptyArgv;

        for (req.action.outputs) |out_path| {
            if (!path_mod.isCleanRelativePath(out_path)) return error.InvalidOutputPath;
            if (isBelowMountDir(out_path)) return error.InvalidOutputPath;
        }
        std.debug.assert(req.toolchains.len == req.action.toolchains.len + req.action.stores.len);
        const choice = try self.probe.get(io, self.sandbox_parent_abs);

        var name_buf: [64]u8 = undefined;
        const id = global_sandbox_counter.fetchAdd(1, .monotonic);
        const pid: i32 = if (builtin.os.tag != .windows and builtin.os.tag != .wasi)
            std.c.getpid()
        else
            0;
        const sandbox_name = std.fmt.bufPrint(&name_buf, "exec-{d}-{d}", .{ pid, id }) catch unreachable;
        try self.sandbox_parent_dir.createDir(io, sandbox_name, .default_dir);
        defer cleanupSandboxDir(io, self.sandbox_parent_dir, sandbox_name);

        var sandbox_dir = try self.sandbox_parent_dir.openDir(io, sandbox_name, .{ .iterate = true });
        defer sandbox_dir.close(io);

        const sandbox_abs = try Io.Dir.path.join(allocator, &.{ self.sandbox_parent_abs, sandbox_name });
        defer allocator.free(sandbox_abs);

        try materializeTree(io, allocator, self.cas, req.input_root_digest, sandbox_dir, .{
            .read_only = true,
            .fresh_dest = true,
        });

        const use_bwrap = builtin.os.tag == .linux and choice.path != null;
        const mount_ctx: MountContext = .{ .sandbox_abs = sandbox_abs, .fixed = use_bwrap };
        if (req.toolchains.len > 0) {
            try sandbox_dir.createDirPath(io, toolchains_mod.mount_dir);
            var mounts_dir = try sandbox_dir.openDir(io, toolchains_mod.mount_dir, .{});
            defer mounts_dir.close(io);
            var root_buf: [Io.Dir.max_path_bytes]u8 = undefined;
            for (req.toolchains) |m| {
                const target = if (use_bwrap) mountRoot(mount_ctx, m, &root_buf) else m.root_abs;
                try mounts_dir.symLink(io, target, m.name, .{ .is_directory = true });
            }
        }

        for (req.action.outputs) |out_path| {
            if (Io.Dir.path.dirname(out_path)) |parent| {
                if (parent.len > 0) {
                    try sandbox_dir.createDirPath(io, parent);
                }
            }
        }

        var env_map = std.process.Environ.Map.init(allocator);
        defer env_map.deinit();
        for (req.action.env) |kv| {
            try env_map.put(kv.key, kv.value);
        }
        try toolchains_mod.applyEnv(allocator, &env_map, req.toolchains, mount_ctx, mountRoot);
        try applyActionHostPath(allocator, &env_map, choice.host, use_bwrap);

        var argv = try allocator.dupe([]const u8, req.action.argv);
        defer allocator.free(argv);
        const resolved_argv0 = if (use_bwrap) null else try toolchains_mod.resolveArgv0(io, allocator, &env_map, sandbox_abs, argv[0]);
        defer if (resolved_argv0) |p| allocator.free(p);
        if (resolved_argv0) |p| argv[0] = p;

        const pipe: ?[2]posix.fd_t = if (req.progress != null) progress.openPipe() else null;
        var write_fd: ?posix.fd_t = if (pipe) |fds| fds[1] else null;
        defer if (write_fd) |fd| closeFd(fd);
        if (pipe) |fds| req.progress.?.offer(fds[0]);
        defer if (pipe) |fds| if (req.progress.?.reclaim(fds[0])) closeFd(fds[0]);
        var fd_buf: [16]u8 = undefined;
        const progress_fd: ?[]const u8 = if (pipe) |fds| std.fmt.bufPrint(&fd_buf, "{d}", .{fds[1]}) catch unreachable else null;
        var assign_buf: [32]u8 = undefined;
        const env_argv: [2][]const u8 = .{ "/usr/bin/env", if (progress_fd) |fd| std.fmt.bufPrint(&assign_buf, "ZIG_PROGRESS={s}", .{fd}) catch unreachable else "" };
        const env_prefix: []const []const u8 = if (progress_fd != null) &env_argv else &.{};

        var spawn_argv: std.ArrayList([]const u8) = .empty;
        defer spawn_argv.deinit(allocator);
        var mount_args: std.ArrayList([]const u8) = .empty;
        defer {
            for (mount_args.items) |m| allocator.free(m);
            mount_args.deinit(allocator);
        }

        var bwrap_info: ?[2]posix.fd_t = null;
        defer if (bwrap_info) |fds| for (fds) |fd| closeFd(fd);
        var info_buf: [16]u8 = undefined;

        if (builtin.os.tag == .linux) {
            if (choice.path) |bwrap| {
                const info = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
                bwrap_info = info;
                const info_fd = std.fmt.bufPrint(&info_buf, "{d}", .{info[1]}) catch unreachable;
                var root_buf: [Io.Dir.max_path_bytes]u8 = undefined;
                for (req.toolchains) |m| {
                    try mount_args.append(allocator, try allocator.dupe(u8, m.root_abs));
                    try mount_args.append(allocator, try allocator.dupe(u8, mountRoot(mount_ctx, m, &root_buf)));
                }
                try appendBwrapArgs(&spawn_argv, allocator, bwrap, choice.host, sandbox_abs, mount_args.items, requiresNetwork(req.action), progress_fd, info_fd, argv);
            } else {
                self.warnFallbackOnce(choice.fallback_warning);
                try spawn_argv.appendSlice(allocator, env_prefix);
                try spawn_argv.appendSlice(allocator, argv);
            }
        } else {
            self.warnFallbackOnce(choice.fallback_warning);
            try spawn_argv.appendSlice(allocator, env_prefix);
            try spawn_argv.appendSlice(allocator, argv);
        }

        const inherit_fd = write_fd;
        write_fd = null;
        const info = bwrap_info;
        bwrap_info = null;
        var run_res = try process_group.runCaptured(io, allocator, .{
            .argv = spawn_argv.items,
            .cwd = sandbox_abs,
            .environ_map = &env_map,
            .timeout_s = req.timeout_s,
            .inherit_fd = inherit_fd,
            .bwrap_info = info,
        }, .{ .dir = self.cas.tmp_dir });
        defer run_res.deinit(io, allocator);

        const term: Termination = if (run_res.timed_out) .{ .timed_out = req.timeout_s.? } else switch (run_res.term) {
            .exited => |code| .{ .exited = @intCast(code) },
            .signal => |sig| .{ .signal = @intCast(@backingInt(sig)) },
            else => .unknown,
        };
        const exit_code: i32 = switch (term) {
            .exited => |code| code,
            .signal => |sig| -@as(i32, @intCast(sig)),
            .timed_out, .remote_timed_out, .unknown => -1,
        };

        if (exit_code != 0) {
            if (req.failure) |f| f.recordStreams(io, allocator, term, run_res.stdout.take(), run_res.stderr.take());
            return error.ActionFailed;
        }
        const stdout_digest = try putStream(io, self.cas, run_res.stdout);
        const stderr_digest = try putStream(io, self.cas, run_res.stderr);

        var outputs: std.ArrayList(OutputFile) = .empty;
        defer outputs.deinit(allocator);

        const sandbox_real = if (req.action.outputs.len > 0) try sandbox_dir.realPathFileAlloc(io, ".", allocator) else "";
        defer if (req.action.outputs.len > 0) allocator.free(sandbox_real);
        for (req.action.outputs) |out_path| {
            try outputs.append(allocator, try ingestOutput(io, allocator, self.cas, sandbox_dir, sandbox_real, out_path, req.diag, no_swap));
        }

        var result = try ActionResult.create(
            allocator,
            outputs.items,
            exit_code,
            stdout_digest,
            stderr_digest,
        );
        errdefer result.deinit();

        try self.action_cache.put(io, req.localKey(), &result);
        return result;
    }

    pub fn unsandboxedReason(self: *const SandboxExecutor, io: Io) Allocator.Error!?[]const u8 {
        const choice = try self.probe.get(io, self.sandbox_parent_abs);
        if (builtin.os.tag == .linux and choice.path != null) return null;
        return choice.fallback_reason;
    }

    pub fn fallbackWarning(self: *const SandboxExecutor, io: Io) Allocator.Error![]const u8 {
        return (try self.probe.get(io, self.sandbox_parent_abs)).fallback_warning;
    }

    fn warnFallbackOnce(self: *SandboxExecutor, msg: []const u8) void {
        if (self.warned_fallback.swap(true, .acq_rel)) return;
        const w = self.warn_writer orelse return;
        w.writeAll(msg) catch {};
        w.flush() catch {};
    }
};

fn putStream(io: Io, cas: *LocalCas, s: captured_stream.Stream) !Digest {
    switch (s) {
        .bytes => |b| return cas.putBytes(io, b),
        .file => |f| {
            try cas.putOpenFile(io, f.file, f.digest);
            return f.digest;
        },
    }
}

pub const MaterializeOptions = struct {
    read_only: bool = true,
    fresh_dest: bool = false,
};

pub fn materializeTree(
    io: Io,
    allocator: Allocator,
    cas: *const LocalCas,
    root_digest: Digest,
    dest_dir: Io.Dir,
    opts: MaterializeOptions,
) !void {
    const raw_blob = try cas.getBytes(io, allocator, root_digest);
    defer allocator.free(raw_blob);

    const node = try merkle.deserializeDirectoryNode(allocator, raw_blob);
    defer {
        allocator.free(node.files);
        allocator.free(node.directories);
    }

    for (node.files) |f| {
        try materializeFile(io, cas, dest_dir, f.name, f.digest, f.is_executable, opts);
    }

    for (node.directories) |d| {
        dest_dir.createDir(io, d.name, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        var sub_dir = try dest_dir.openDir(io, d.name, .{ .iterate = true });
        defer sub_dir.close(io);
        try materializeTree(io, allocator, cas, d.digest, sub_dir, opts);
    }
}

pub fn materializeFile(
    io: Io,
    cas: *const LocalCas,
    dest_dir: Io.Dir,
    rel_path: []const u8,
    digest: Digest,
    is_executable: bool,
    opts: MaterializeOptions,
) !void {
    if (!path_mod.isCleanRelativePath(rel_path)) return error.InvalidOutputPath;
    const parent = Io.Dir.path.dirname(rel_path);
    if (parent) |p| {
        if (p.len > 0) {
            try dest_dir.createDirPath(io, p);
        }
    }
    if (opts.fresh_dest) return writeMaterialized(io, cas, dest_dir, rel_path, digest, is_executable, opts);

    var name_buf: [64]u8 = undefined;
    const tmp_name = LocalCas.nextTempName(".sindri-materialize", &name_buf);
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const tmp_path = if (parent) |p|
        std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ p, tmp_name }) catch return error.NameTooLong
    else
        tmp_name;
    defer dest_dir.deleteFile(io, tmp_path) catch {};
    try writeMaterialized(io, cas, dest_dir, tmp_path, digest, is_executable, opts);
    try Io.Dir.rename(dest_dir, tmp_path, dest_dir, rel_path, io);
}

fn writeMaterialized(
    io: Io,
    cas: *const LocalCas,
    dest_dir: Io.Dir,
    rel_path: []const u8,
    digest: Digest,
    is_executable: bool,
    opts: MaterializeOptions,
) !void {
    const hex = digest.toHex();
    if (!cloneBlob(cas, &hex, dest_dir, rel_path)) try copyBlob(io, cas, digest, dest_dir, rel_path);
    if (Io.File.Permissions.has_executable_bit) {
        const mode: std.posix.mode_t = if (opts.read_only)
            (if (is_executable) 0o555 else 0o444)
        else
            (if (is_executable) 0o755 else 0o644);
        try dest_dir.setFilePermissions(io, rel_path, Io.File.Permissions.fromMode(mode), .{});
    }
}

extern "c" fn clonefileat(src_dirfd: std.c.fd_t, src: [*:0]const u8, dst_dirfd: std.c.fd_t, dst: [*:0]const u8, flags: u32) c_int;

const clone_nofollow: u32 = 0x1;
const clone_noownercopy: u32 = 0x2;

fn cloneBlob(cas: *const LocalCas, hex: []const u8, dest_dir: Io.Dir, rel_path: []const u8) bool {
    if (comptime !builtin.os.tag.isDarwin()) return false;
    var src_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    var dst_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const src = cString(&src_buf, hex) orelse return false;
    const dst = cString(&dst_buf, rel_path) orelse return false;
    return clonefileat(cas.blobs_dir.handle, src, dest_dir.handle, dst, clone_nofollow | clone_noownercopy) == 0;
}

fn cString(buf: []u8, s: []const u8) ?[*:0]const u8 {
    if (s.len >= buf.len or std.mem.indexOfScalar(u8, s, 0) != null) return null;
    @memcpy(buf[0..s.len], s);
    buf[s.len] = 0;
    return buf[0..s.len :0].ptr;
}

fn copyBlob(io: Io, cas: *const LocalCas, digest: Digest, dest_dir: Io.Dir, rel_path: []const u8) !void {
    const src = try cas.openBlob(io, digest);
    var reader: Io.File.Reader = .init(src, io, &.{});
    defer reader.file.close(io);
    reader.size = digest.size_bytes;

    var file = try dest_dir.createFile(io, rel_path, .{ .truncate = true });
    defer file.close(io);
    var write_buf: [8192]u8 = undefined;
    var writer = file.writer(io, &write_buf);
    const copied = writer.interface.sendFileAll(&reader, .unlimited) catch |err| switch (err) {
        error.ReadFailed => return reader.err orelse err,
        error.WriteFailed => {
            if (writer.err) |e| return e;
            if (writer.write_file_err) |e| return e;
            return err;
        },
    };
    try writer.flush();
    if (copied != digest.size_bytes) return error.CorruptBlob;
}

pub fn cleanupSandboxDir(io: Io, parent_dir: Io.Dir, sandbox_name: []const u8) void {
    read_only_tree.deleteTreeForce(io, parent_dir, sandbox_name);
}

const CheckedOutput = struct {
    file: Io.File,
    is_executable: bool,
};

const no_swap = struct {
    fn run(_: Io, _: Io.Dir, _: []const u8) !void {}
};

fn ingestOutput(io: Io, allocator: Allocator, cas: *LocalCas, sandbox_dir: Io.Dir, sandbox_real: []const u8, out_path: []const u8, diag: ?*diagnostic.Diagnostic, after_check: anytype) !OutputFile {
    const checked = try openCheckedOutput(io, allocator, sandbox_dir, sandbox_real, out_path, diag);
    defer checked.file.close(io);
    try after_check.run(io, sandbox_dir, out_path);
    return .{
        .path = out_path,
        .digest = try cas.putReadFile(io, checked.file),
        .is_executable = checked.is_executable,
    };
}

fn openCheckedOutput(io: Io, allocator: Allocator, sandbox_dir: Io.Dir, sandbox_real: []const u8, out_path: []const u8, diag: ?*diagnostic.Diagnostic) !CheckedOutput {
    const real = sandbox_dir.realPathFileAlloc(io, out_path, allocator) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => {
            diagnostic.report(diag, "action succeeded but did not create its declared output '{s}'", .{out_path});
            return error.MissingDeclaredOutput;
        },
        else => return err,
    };
    defer allocator.free(real);
    const in_sandbox = try checkInSandbox(sandbox_real, real, out_path, diag);
    const lst = try sandbox_dir.statFile(io, in_sandbox, .{ .follow_symlinks = false });
    if (lst.kind != .file) return notRegular(out_path, diag);

    const probe_flags: posix.O = if (builtin.os.tag == .linux)
        .{ .PATH = true, .NOFOLLOW = true, .CLOEXEC = true }
    else
        .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .NOFOLLOW = true, .CLOEXEC = true };
    const probe_fd = posix.openat(sandbox_dir.handle, in_sandbox, probe_flags, 0) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.SymLinkLoop => {
            diagnostic.report(diag, "declared output '{s}' changed while Sindri was reading it", .{out_path});
            return error.OutputEscapesSandbox;
        },
        else => return err,
    };
    const probe: Io.File = .{ .handle = probe_fd, .flags = .{ .nonblocking = builtin.os.tag != .linux } };
    var keep_probe = false;
    defer if (!keep_probe) probe.close(io);
    var real_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    _ = try checkInSandbox(sandbox_real, real_buf[0..try probe.realPath(io, &real_buf)], out_path, diag);
    const st = try probe.stat(io);
    if (st.kind != .file) return notRegular(out_path, diag);
    const file: Io.File = if (builtin.os.tag == .linux) blk: {
        var proc_buf: [32]u8 = undefined;
        const proc_path = std.fmt.bufPrint(&proc_buf, "/proc/self/fd/{d}", .{probe_fd}) catch unreachable;
        break :blk .{ .handle = try posix.openat(posix.AT.FDCWD, proc_path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true }, 0), .flags = .{ .nonblocking = true } };
    } else blk: {
        keep_probe = true;
        break :blk probe;
    };
    return .{ .file = file, .is_executable = path_mod.isExecutableMode(st.permissions) };
}

fn checkInSandbox(sandbox_real: []const u8, real: []const u8, out_path: []const u8, diag: ?*diagnostic.Diagnostic) ![]const u8 {
    return inSandbox(sandbox_real, real) orelse {
        diagnostic.report(diag, "declared output '{s}' resolves to '{s}', outside the action's sandbox (a symlink out of the sandbox is never followed)", .{ out_path, real });
        return error.OutputEscapesSandbox;
    };
}

fn notRegular(out_path: []const u8, diag: ?*diagnostic.Diagnostic) error{MissingDeclaredOutput} {
    diagnostic.report(diag, "declared output '{s}' is not a regular file", .{out_path});
    return error.MissingDeclaredOutput;
}

fn inSandbox(sandbox_real: []const u8, real: []const u8) ?[]const u8 {
    if (real.len <= sandbox_real.len + 1 or !std.mem.startsWith(u8, real, sandbox_real) or real[sandbox_real.len] != '/') return null;
    return real[sandbox_real.len + 1 ..];
}

const posix = std.posix;
const can_pipe = builtin.os.tag != .windows and builtin.os.tag != .wasi;
const closeFd = progress.closeFd;

const bwrap_candidates = [_][]const u8{
    "/usr/bin/bwrap",
    "/bin/bwrap",
    "/usr/local/bin/bwrap",
};

pub const HostBase = struct {
    tools_dir: ?[]const u8 = null,
    lib: bool = true,
    nix_store: bool = false,
    nix_system: bool = false,
    etc_static: bool = false,
    store_shell: bool = false,
};

const base_tools = [_][]const u8{ "sh", "mkdir", "cat", "cp", "rm", "tar" };
const nix_system_tools = "/run/current-system/sw/bin";
const nix_system = "/run/current-system/sw";
const nix_store = "/nix/store";
const etc_static = "/etc/static";
pub const bwrap_env_key = "SINDRI_BWRAP";

fn providesBaseTools(ctx: anytype, exists: fn (@TypeOf(ctx), []const u8) bool, dirs: []const []const u8) bool {
    var buf: [256]u8 = undefined;
    tool: for (base_tools) |tool| {
        for (dirs) |dir| {
            const path = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, tool }) catch continue;
            if (exists(ctx, path)) continue :tool;
        }
        return false;
    }
    return true;
}

fn detectHostBase(ctx: anytype, exists: fn (@TypeOf(ctx), []const u8) bool, shell_real: []const u8) HostBase {
    const store = exists(ctx, nix_store);
    return .{
        .tools_dir = if (store and providesBaseTools(ctx, exists, &.{nix_system_tools})) nix_system_tools else null,
        .lib = exists(ctx, "/lib"),
        .nix_store = store,
        .nix_system = store and exists(ctx, nix_system),
        .etc_static = store and exists(ctx, etc_static),
        .store_shell = store and std.mem.startsWith(u8, shell_real, nix_store ++ "/"),
    };
}

pub fn detectHost(io: Io) HostBase {
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = Io.Dir.realPathFileAbsolute(io, "/bin/sh", &buf) catch 0;
    return detectHostBase(io, hostPathExists, buf[0..n]);
}

fn applyActionHostPath(allocator: Allocator, env: *std.process.Environ.Map, host: HostBase, sandboxed: bool) Allocator.Error!void {
    if (!sandboxed) return applyHostPath(allocator, env, host);
    if (env.get("PATH") == null and host.store_shell) try env.put("PATH", "/usr/bin:/bin");
}

fn defaultHostPath(host: HostBase) ?[]const u8 {
    if (host.tools_dir) |tools| return tools;
    if (host.store_shell) return "/usr/bin:/bin";
    return null;
}

pub fn applyHostPath(allocator: Allocator, env: *std.process.Environ.Map, host: HostBase) Allocator.Error!void {
    const path = env.get("PATH") orelse {
        if (defaultHostPath(host)) |p| try env.put("PATH", p);
        return;
    };
    const amended = try hostToolsPath(allocator, path, host) orelse return;
    defer allocator.free(amended);
    try env.put("PATH", amended);
}

fn hostPathExists(io: Io, path: []const u8) bool {
    Io.Dir.accessAbsolute(io, path, .{}) catch return false;
    return true;
}

fn bwrapSearchList(allocator: Allocator, host: HostBase, override: ?[]const u8, path_env: []const u8) Allocator.Error![][]const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (list.items) |p| allocator.free(p);
        list.deinit(allocator);
    }
    try list.ensureUnusedCapacity(allocator, bwrap_candidates.len);
    for (bwrap_candidates) |c| list.appendAssumeCapacity(try allocator.dupe(u8, c));
    if (override) |p| if (p.len > 0 and p[0] == '/') try list.append(allocator, try allocator.dupe(u8, p));
    var dirs: std.ArrayList([]const u8) = .empty;
    defer dirs.deinit(allocator);
    if (host.tools_dir) |d| try dirs.append(allocator, d);
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |d| if (d.len > 0 and d[0] == '/') try dirs.append(allocator, std.mem.trimEnd(u8, d, "/"));
    next: for (dirs.items) |d| {
        const cand = try std.fmt.allocPrint(allocator, "{s}/bwrap", .{d});
        for (list.items) |seen| if (std.mem.eql(u8, seen, cand)) {
            allocator.free(cand);
            continue :next;
        };
        list.append(allocator, cand) catch |err| {
            allocator.free(cand);
            return err;
        };
    }
    return list.toOwnedSlice(allocator);
}

fn freeSearchList(allocator: Allocator, list: [][]const u8) void {
    for (list) |p| allocator.free(p);
    allocator.free(list);
}

fn hostToolsPath(allocator: Allocator, action_path: []const u8, host: HostBase) Allocator.Error!?[]u8 {
    const tools = host.tools_dir orelse return null;
    var base = false;
    var it = std.mem.splitScalar(u8, action_path, ':');
    while (it.next()) |d| {
        if (std.mem.eql(u8, d, tools)) return null;
        if (std.mem.eql(u8, d, "/usr/bin") or std.mem.eql(u8, d, "/bin")) base = true;
    }
    if (!base) return null;
    return try std.fmt.allocPrint(allocator, "{s}:{s}", .{ action_path, tools });
}

const BwrapChoice = struct {
    path: ?[]u8,
    fallback_warning: []u8,
    fallback_reason: []u8,
    host: HostBase = .{},

    fn deinit(self: BwrapChoice, allocator: Allocator) void {
        if (self.path) |p| allocator.free(p);
        allocator.free(self.fallback_warning);
        allocator.free(self.fallback_reason);
    }
};

pub const BwrapProbe = struct {
    allocator: Allocator,
    candidates: ?[]const []const u8 = null,
    host: ?HostBase = null,
    mutex: Io.Mutex = .init,
    choice: ?BwrapChoice = null,

    pub fn get(self: *BwrapProbe, io: Io, probe_dir: []const u8) Allocator.Error!*const BwrapChoice {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.choice) |*c| return c;
        const host = self.host orelse detectHost(io);
        var choice = if (self.candidates) |cands|
            try chooseBwrap(io, self.allocator, cands, host, probe_dir)
        else if (builtin.os.tag == .linux) linux: {
            const path_env: []const u8 = if (std.c.getenv("PATH")) |v| std.mem.span(v) else "";
            const override: ?[]const u8 = if (std.c.getenv(bwrap_env_key)) |v| std.mem.span(v) else null;
            const cands = try bwrapSearchList(self.allocator, host, override, path_env);
            defer freeSearchList(self.allocator, cands);
            break :linux try chooseBwrap(io, self.allocator, cands, host, probe_dir);
        } else BwrapChoice{
            .path = null,
            .fallback_warning = try self.allocator.dupe(u8, "warning: " ++ macos_reason ++ "; executing action in isolated temp-dir sandbox\n"),
            .fallback_reason = try self.allocator.dupe(u8, macos_reason),
        };
        choice.host = host;
        self.choice = choice;
        return &self.choice.?;
    }

    pub fn deinit(self: *BwrapProbe) void {
        if (self.choice) |c| c.deinit(self.allocator);
        self.* = undefined;
    }
};

var process_bwrap_probe: BwrapProbe = .{ .allocator = std.heap.page_allocator };

const fallback_consequence = "falling back to isolated temp-dir execution without network namespace";
const macos_reason = "bubblewrap sandbox unavailable on macOS";
pub const sandbox_env_key = "SINDRI_SANDBOX";

fn fallbackChoice(allocator: Allocator, reason: []u8) Allocator.Error!BwrapChoice {
    errdefer allocator.free(reason);
    return .{ .path = null, .fallback_warning = try std.fmt.allocPrint(allocator, "warning: {s}; " ++ fallback_consequence ++ "\n", .{reason}), .fallback_reason = reason };
}

fn chooseBwrap(io: Io, allocator: Allocator, candidates: []const []const u8, host: HostBase, probe_dir: []const u8) Allocator.Error!BwrapChoice {
    const found = for (candidates) |cand| {
        if (Io.Dir.accessAbsolute(io, cand, .{})) |_| break cand else |_| {}
    } else {
        const looked = try std.mem.join(allocator, ", ", candidates);
        defer allocator.free(looked);
        return fallbackChoice(allocator, try std.fmt.allocPrint(allocator, "`bwrap` not found on Linux (looked for {s})", .{looked}));
    };
    const resolved = if (isFhsBwrap(found)) try allocator.dupe(u8, found) else try realBwrapPath(io, allocator, found);
    errdefer allocator.free(resolved);
    const failure = try probeBwrap(io, allocator, resolved, host, probe_dir) orelse
        return .{ .path = resolved, .fallback_warning = try allocator.dupe(u8, ""), .fallback_reason = try allocator.dupe(u8, "") };
    allocator.free(resolved);
    defer allocator.free(failure);
    return fallbackChoice(allocator, try std.fmt.allocPrint(allocator, "`{s}` cannot create a sandbox ({s})", .{ found, failure }));
}

fn realBwrapPath(io: Io, allocator: Allocator, path: []const u8) Allocator.Error![]u8 {
    const real = Io.Dir.cwd().realPathFileAlloc(io, path, allocator) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return allocator.dupe(u8, path),
    };
    defer allocator.free(real);
    return allocator.dupe(u8, real);
}

fn isFhsBwrap(path: []const u8) bool {
    for (bwrap_candidates) |c| if (std.mem.eql(u8, c, path)) return true;
    return false;
}

fn probeBwrap(io: Io, allocator: Allocator, bwrap_path: []const u8, host: HostBase, probe_dir: []const u8) Allocator.Error!?[]u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try appendBwrapArgs(&argv, allocator, bwrap_path, host, probe_dir, &.{}, false, null, null, &.{ "/bin/sh", "-c", ":" });
    const res = std.process.run(allocator, io, .{
        .argv = argv.items,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return try std.fmt.allocPrint(allocator, "running it failed: {s}", .{@errorName(err)}),
    };
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    if (res.term.success()) return null;
    const stderr = std.mem.trim(u8, res.stderr, " \t\r\n");
    const status = switch (res.term) {
        .exited => |code| try std.fmt.allocPrint(allocator, "exit code {d}", .{code}),
        .signal => |sig| try std.fmt.allocPrint(allocator, "signal {d}", .{@backingInt(sig)}),
        else => try allocator.dupe(u8, "abnormal termination"),
    };
    defer allocator.free(status);
    if (stderr.len == 0) return try allocator.dupe(u8, status);
    return try std.fmt.allocPrint(allocator, "{s}: {s}", .{ status, stderr });
}

const MountContext = struct {
    sandbox_abs: []const u8,
    fixed: bool,
};

fn mountRoot(ctx: MountContext, m: toolchains_mod.Mount, buf: []u8) []const u8 {
    if (ctx.fixed) return std.fmt.bufPrint(buf, toolchains_mod.sandbox_mount_root ++ "/{s}", .{m.name}) catch toolchains_mod.sandbox_mount_root;
    return std.fmt.bufPrint(buf, "{s}/" ++ toolchains_mod.mount_dir ++ "/{s}", .{ ctx.sandbox_abs, m.name }) catch ctx.sandbox_abs;
}

fn isBelowMountDir(path: []const u8) bool {
    const d = toolchains_mod.mount_dir;
    return std.mem.eql(u8, path, d) or (std.mem.startsWith(u8, path, d) and path[d.len] == '/');
}

pub const requires_network_property = "requires-network";

pub fn requiresNetwork(action: Action) bool {
    for (action.platform_properties) |p| {
        if (std.mem.eql(u8, p.key, requires_network_property)) {
            return std.mem.eql(u8, p.value, "true") or std.mem.eql(u8, p.value, "1");
        }
    }
    return false;
}

const network_ro_binds = [_][]const u8{
    "/etc/resolv.conf",
    "/etc/hosts",
    "/etc/nsswitch.conf",
    "/etc/ssl",
    "/etc/ca-certificates",
    "/etc/pki",
};

fn appendBwrapArgs(
    out: *std.ArrayList([]const u8),
    allocator: Allocator,
    bwrap_path: []const u8,
    host: HostBase,
    sandbox_abs: []const u8,
    ro_binds: []const []const u8,
    network: bool,
    progress_fd: ?[]const u8,
    info_fd: ?[]const u8,
    action_argv: []const []const u8,
) Allocator.Error!void {
    try out.append(allocator, bwrap_path);
    if (network) {
        for (network_ro_binds) |path| {
            try out.appendSlice(allocator, &.{ "--ro-bind-try", path, path });
        }
        if (host.etc_static) try out.appendSlice(allocator, &.{ "--ro-bind-try", etc_static, etc_static });
    } else {
        try out.append(allocator, "--unshare-net");
    }
    if (info_fd) |fd| try out.appendSlice(allocator, &.{ "--info-fd", fd });
    try out.appendSlice(allocator, &.{
        "--die-with-parent",
        "--new-session",
        "--unshare-pid",
        "--unshare-ipc",
        "--unshare-uts",
    });
    if (host.tools_dir) |tools| {
        try out.appendSlice(allocator, &.{ "--ro-bind", tools, "/usr/bin", "--ro-bind", tools, "/bin" });
    } else {
        try out.appendSlice(allocator, &.{ "--ro-bind", "/usr", "/usr", "--ro-bind", "/bin", "/bin" });
    }
    if (host.lib) try out.appendSlice(allocator, &.{ "--ro-bind", "/lib", "/lib" });
    try out.appendSlice(allocator, &.{ "--ro-bind-try", "/lib64", "/lib64", "--ro-bind-try", "/etc/alternatives", "/etc/alternatives" });
    if (host.nix_store) try out.appendSlice(allocator, &.{ "--ro-bind", nix_store, nix_store });
    if (host.nix_system) try out.appendSlice(allocator, &.{ "--ro-bind", nix_system, nix_system });
    if (!isFhsBwrap(bwrap_path)) try out.appendSlice(allocator, &.{ "--ro-bind", bwrap_path, bwrap_path });
    try out.appendSlice(allocator, &.{
        "--proc",
        "/proc",
        "--dev",
        "/dev",
        "--tmpfs",
        "/tmp",
        "--bind",
        sandbox_abs,
        sandbox_abs,
    });
    var i: usize = 0;
    while (i + 1 < ro_binds.len) : (i += 2) {
        try out.appendSlice(allocator, &.{ "--ro-bind", ro_binds[i], ro_binds[i + 1] });
    }
    try out.appendSlice(allocator, &.{ "--setenv", sandbox_env_key, "bwrap" });
    if (!isFhsBwrap(bwrap_path)) try out.appendSlice(allocator, &.{ "--setenv", bwrap_env_key, bwrap_path });
    if (progress_fd) |fd| try out.appendSlice(allocator, &.{ "--setenv", "ZIG_PROGRESS", fd });
    try out.appendSlice(allocator, &.{ "--chdir", sandbox_abs, "--" });
    try out.appendSlice(allocator, action_argv);
}

test "requiresNetwork reads the requires-network platform property" {
    const base: Action = .{ .argv = &.{"x"}, .env = &.{}, .input_depset = 0, .outputs = &.{}, .platform_properties = &.{} };
    try std.testing.expect(!requiresNetwork(base));
    var on = base;
    on.platform_properties = &.{.{ .key = "requires-network", .value = "true" }};
    try std.testing.expect(requiresNetwork(on));
    var one = base;
    one.platform_properties = &.{ .{ .key = "OSFamily", .value = "linux" }, .{ .key = "requires-network", .value = "1" } };
    try std.testing.expect(requiresNetwork(one));
    var off = base;
    off.platform_properties = &.{.{ .key = "requires-network", .value = "false" }};
    try std.testing.expect(!requiresNetwork(off));
}

test "appendBwrapArgs unshares the network unless the action requires it" {
    const gpa = std.testing.allocator;
    const has = struct {
        fn f(args: []const []const u8, want: []const []const u8) bool {
            if (want.len > args.len) return false;
            var i: usize = 0;
            while (i + want.len <= args.len) : (i += 1) {
                var all = true;
                for (want, 0..) |w, j| {
                    if (!std.mem.eql(u8, args[i + j], w)) all = false;
                }
                if (all) return true;
            }
            return false;
        }
    }.f;

    var isolated: std.ArrayList([]const u8) = .empty;
    defer isolated.deinit(gpa);
    try appendBwrapArgs(&isolated, gpa, "/usr/bin/bwrap", .{}, "/sb", &.{}, false, null, null, &.{"true"});
    try std.testing.expectEqualStrings("/usr/bin/bwrap", isolated.items[0]);
    try std.testing.expect(has(isolated.items, &.{"--unshare-net"}));
    try std.testing.expect(!has(isolated.items, &.{"/etc/resolv.conf"}));
    try std.testing.expect(has(isolated.items, &.{ "--ro-bind-try", "/etc/alternatives", "/etc/alternatives" }));

    var networked: std.ArrayList([]const u8) = .empty;
    defer networked.deinit(gpa);
    try appendBwrapArgs(&networked, gpa, "/usr/bin/bwrap", .{}, "/sb", &.{}, true, "9", "7", &.{"true"});
    try std.testing.expectEqualStrings("/usr/bin/bwrap", networked.items[0]);
    try std.testing.expect(!has(networked.items, &.{"--unshare-net"}));
    try std.testing.expect(has(networked.items, &.{ "--ro-bind-try", "/etc/resolv.conf", "/etc/resolv.conf" }));
    try std.testing.expect(has(networked.items, &.{ "--setenv", "ZIG_PROGRESS", "9", "--chdir", "/sb", "--", "true" }));
    try std.testing.expect(!has(isolated.items, &.{ "--setenv", "ZIG_PROGRESS" }));
    try std.testing.expect(has(networked.items, &.{ "--info-fd", "7" }));
    try std.testing.expect(!has(isolated.items, &.{"--info-fd"}));
    for ([_][]const []const u8{ isolated.items, networked.items }) |args| {
        for ([_][]const u8{ "--die-with-parent", "--new-session", "--unshare-pid", "--unshare-ipc", "--unshare-uts" }) |flag| {
            try std.testing.expect(has(args, &.{flag}));
        }
    }
}

const nixos_host: HostBase = .{ .tools_dir = nix_system_tools, .lib = false, .nix_store = true, .nix_system = true, .etc_static = true, .store_shell = true };
const nix_sh = "/nix/store/abc-bash-interactive-5.3/bin/bash";

fn argsContain(args: []const []const u8, want: []const []const u8) bool {
    if (want.len > args.len) return false;
    var i: usize = 0;
    while (i + want.len <= args.len) : (i += 1) {
        var all = true;
        for (want, 0..) |w, j| {
            if (!std.mem.eql(u8, args[i + j], w)) all = false;
        }
        if (all) return true;
    }
    return false;
}

const FakeHost = struct {
    paths: []const []const u8,

    fn exists(self: FakeHost, path: []const u8) bool {
        for (self.paths) |p| if (std.mem.eql(u8, p, path)) return true;
        return false;
    }
};

const nixos_paths = [_][]const u8{ "/usr/bin/env", "/bin/sh", "/lib64", "/nix/store", "/etc/static", "/run/current-system/sw", "/run/current-system/sw/bin/sh", "/run/current-system/sw/bin/mkdir", "/run/current-system/sw/bin/cat", "/run/current-system/sw/bin/cp", "/run/current-system/sw/bin/rm", "/run/current-system/sw/bin/tar" };
const fhs_tool_paths = [_][]const u8{ "/usr/bin/sh", "/usr/bin/mkdir", "/usr/bin/cat", "/usr/bin/cp", "/usr/bin/rm", "/usr/bin/tar" };

test "detectHostBase decides each bind from what the host's paths provide" {
    const bare: FakeHost = .{ .paths = &nixos_paths };
    try std.testing.expectEqualDeep(nixos_host, detectHostBase(bare, FakeHost.exists, nix_sh));

    const stopgap: FakeHost = .{ .paths = &(nixos_paths ++ fhs_tool_paths) };
    try std.testing.expectEqualDeep(nixos_host, detectHostBase(stopgap, FakeHost.exists, nix_sh));

    const profile_without_tools: FakeHost = .{ .paths = &(fhs_tool_paths ++ [_][]const u8{ "/nix/store", "/run/current-system/sw", "/run/current-system/sw/bin/mkdir" }) };
    const fallback = detectHostBase(profile_without_tools, FakeHost.exists, nix_sh);
    try std.testing.expect(fallback.tools_dir == null);
    try std.testing.expect(fallback.nix_store and fallback.nix_system and fallback.store_shell);

    const nix_on_ubuntu: FakeHost = .{ .paths = &(fhs_tool_paths ++ [_][]const u8{ "/lib", "/nix/store" }) };
    try std.testing.expectEqualDeep(HostBase{ .nix_store = true }, detectHostBase(nix_on_ubuntu, FakeHost.exists, "/usr/bin/dash"));

    const ubuntu: FakeHost = .{ .paths = &(fhs_tool_paths ++ [_][]const u8{ "/lib", "/lib64" }) };
    try std.testing.expectEqualDeep(HostBase{}, detectHostBase(ubuntu, FakeHost.exists, "/usr/bin/dash"));

    const store_without_tools: FakeHost = .{ .paths = &.{ "/nix/store", "/usr/bin/env" } };
    const found = detectHostBase(store_without_tools, FakeHost.exists, "/usr/bin/dash");
    try std.testing.expect(found.tools_dir == null);
    try std.testing.expect(found.nix_store);
    try std.testing.expect(!found.store_shell);
}

test "bwrapSearchList tries the FHS paths, SINDRI_BWRAP, the host's tools, then absolute PATH entries, once each" {
    const gpa = std.testing.allocator;
    const path_env = "/nix/store/abc-bubblewrap/bin:bin:/usr/bin::/opt/tools/";

    const fhs = try bwrapSearchList(gpa, .{}, null, path_env);
    defer freeSearchList(gpa, fhs);
    const fhs_want = [_][]const u8{ "/usr/bin/bwrap", "/bin/bwrap", "/usr/local/bin/bwrap", "/nix/store/abc-bubblewrap/bin/bwrap", "/opt/tools/bwrap" };
    try std.testing.expectEqual(fhs_want.len, fhs.len);
    for (fhs_want, fhs) |w, got| try std.testing.expectEqualStrings(w, got);

    const nix = try bwrapSearchList(gpa, nixos_host, "/nix/store/def-bubblewrap/bin/bwrap", path_env);
    defer freeSearchList(gpa, nix);
    try std.testing.expectEqualStrings("/nix/store/def-bubblewrap/bin/bwrap", nix[3]);
    try std.testing.expectEqualStrings("/run/current-system/sw/bin/bwrap", nix[4]);
    try std.testing.expectEqualStrings("/nix/store/abc-bubblewrap/bin/bwrap", nix[5]);

    const empty = try bwrapSearchList(gpa, .{}, "relative/bwrap", "");
    defer freeSearchList(gpa, empty);
    try std.testing.expectEqual(bwrap_candidates.len, empty.len);
}

test "hostToolsPath appends the host's tools to an action PATH that names the base directories" {
    const gpa = std.testing.allocator;
    try std.testing.expect(try hostToolsPath(gpa, "/usr/bin:/bin", .{}) == null);

    const amended = (try hostToolsPath(gpa, "/sb/.sindri/toolchains/zig:/usr/bin:/bin", nixos_host)).?;
    defer gpa.free(amended);
    try std.testing.expectEqualStrings("/sb/.sindri/toolchains/zig:/usr/bin:/bin:/run/current-system/sw/bin", amended);

    try std.testing.expect(try hostToolsPath(gpa, "/opt/only", nixos_host) == null);
    try std.testing.expect(try hostToolsPath(gpa, "/usr/bin:/run/current-system/sw/bin", nixos_host) == null);
}

test "applyHostPath gives a host process the host's tools on a non-FHS host only" {
    const gpa = std.testing.allocator;
    var bare = std.process.Environ.Map.init(gpa);
    defer bare.deinit();
    try applyHostPath(gpa, &bare, .{});
    try std.testing.expect(bare.get("PATH") == null);
    try applyHostPath(gpa, &bare, nixos_host);
    try std.testing.expectEqualStrings("/run/current-system/sw/bin", bare.get("PATH").?);

    var base = std.process.Environ.Map.init(gpa);
    defer base.deinit();
    try base.put("PATH", "/usr/bin:/bin");
    try applyHostPath(gpa, &base, .{});
    try std.testing.expectEqualStrings("/usr/bin:/bin", base.get("PATH").?);
    try applyHostPath(gpa, &base, nixos_host);
    try std.testing.expectEqualStrings("/usr/bin:/bin:/run/current-system/sw/bin", base.get("PATH").?);

    var stopgap = std.process.Environ.Map.init(gpa);
    defer stopgap.deinit();
    try applyHostPath(gpa, &stopgap, .{ .lib = false, .nix_store = true, .store_shell = true });
    try std.testing.expectEqualStrings("/usr/bin:/bin", stopgap.get("PATH").?);

    var own = std.process.Environ.Map.init(gpa);
    defer own.deinit();
    try own.put("PATH", "/opt/bin");
    try applyHostPath(gpa, &own, nixos_host);
    try std.testing.expectEqualStrings("/opt/bin", own.get("PATH").?);
}

test "applyActionHostPath gives an action without PATH a working one only where Nix's shell would search nowhere" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { host: HostBase, sandboxed: bool, want: ?[]const u8 }{
        .{ .host = .{}, .sandboxed = true, .want = null },
        .{ .host = .{}, .sandboxed = false, .want = null },
        .{ .host = nixos_host, .sandboxed = true, .want = "/usr/bin:/bin" },
        .{ .host = nixos_host, .sandboxed = false, .want = nix_system_tools },
        .{ .host = .{ .lib = false, .nix_store = true, .store_shell = true }, .sandboxed = false, .want = "/usr/bin:/bin" },
    };
    for (cases) |c| {
        var env = std.process.Environ.Map.init(gpa);
        defer env.deinit();
        try applyActionHostPath(gpa, &env, c.host, c.sandboxed);
        if (c.want) |w| try std.testing.expectEqualStrings(w, env.get("PATH").?) else try std.testing.expect(env.get("PATH") == null);
    }

    var sandboxed = std.process.Environ.Map.init(gpa);
    defer sandboxed.deinit();
    try sandboxed.put("PATH", "/usr/bin:/bin");
    try applyActionHostPath(gpa, &sandboxed, nixos_host, true);
    try std.testing.expectEqualStrings("/usr/bin:/bin", sandboxed.get("PATH").?);
}

test "appendBwrapArgs on a NixOS host binds the system profile as the base system and keeps the isolation" {
    const gpa = std.testing.allocator;
    const store_bwrap = "/nix/store/abc-bubblewrap/bin/bwrap";

    var isolated: std.ArrayList([]const u8) = .empty;
    defer isolated.deinit(gpa);
    try appendBwrapArgs(&isolated, gpa, store_bwrap, nixos_host, "/sb", &.{}, false, null, null, &.{"true"});
    try std.testing.expect(argsContain(isolated.items, &.{ "--ro-bind", "/run/current-system/sw/bin", "/usr/bin" }));
    try std.testing.expect(argsContain(isolated.items, &.{ "--ro-bind", "/run/current-system/sw/bin", "/bin" }));
    try std.testing.expect(argsContain(isolated.items, &.{ "--ro-bind", "/nix/store", "/nix/store" }));
    try std.testing.expect(argsContain(isolated.items, &.{ "--ro-bind", "/run/current-system/sw", "/run/current-system/sw" }));
    try std.testing.expect(argsContain(isolated.items, &.{ "--ro-bind", store_bwrap, store_bwrap }));
    try std.testing.expect(argsContain(isolated.items, &.{ "--setenv", "SINDRI_BWRAP", store_bwrap }));
    try std.testing.expect(!argsContain(isolated.items, &.{"/lib"}));
    try std.testing.expect(!argsContain(isolated.items, &.{"/usr"}));
    try std.testing.expect(!argsContain(isolated.items, &.{"/run"}));
    try std.testing.expect(!argsContain(isolated.items, &.{"/etc/static"}));
    for ([_][]const u8{ "--unshare-net", "--die-with-parent", "--new-session", "--unshare-pid", "--unshare-ipc", "--unshare-uts" }) |flag| {
        try std.testing.expect(argsContain(isolated.items, &.{flag}));
    }
    try std.testing.expect(argsContain(isolated.items, &.{ "--proc", "/proc", "--dev", "/dev", "--tmpfs", "/tmp", "--bind", "/sb", "/sb" }));

    var stopgap: std.ArrayList([]const u8) = .empty;
    defer stopgap.deinit(gpa);
    var with_usr = nixos_host;
    with_usr.tools_dir = null;
    try appendBwrapArgs(&stopgap, gpa, store_bwrap, with_usr, "/sb", &.{}, true, null, null, &.{"true"});
    try std.testing.expect(argsContain(stopgap.items, &.{ "--ro-bind", "/usr", "/usr", "--ro-bind", "/bin", "/bin", "--ro-bind-try", "/lib64" }));
    try std.testing.expect(argsContain(stopgap.items, &.{ "--ro-bind", "/nix/store", "/nix/store" }));
    try std.testing.expect(argsContain(stopgap.items, &.{ "--ro-bind-try", "/etc/static", "/etc/static" }));
    try std.testing.expect(argsContain(stopgap.items, &.{ "--ro-bind-try", "/etc/resolv.conf", "/etc/resolv.conf" }));
    try std.testing.expect(!argsContain(stopgap.items, &.{"/lib"}));
}

test "appendBwrapArgs on an FHS host passes exactly the binds it always has" {
    const gpa = std.testing.allocator;
    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(gpa);
    try appendBwrapArgs(&args, gpa, "/usr/bin/bwrap", .{}, "/sb", &.{ "/store/zig", "/sindri/toolchains/zig" }, false, null, null, &.{"true"});
    const want = [_][]const u8{
        "/usr/bin/bwrap",    "--unshare-net", "--die-with-parent", "--new-session", "--unshare-pid", "--unshare-ipc",          "--unshare-uts",
        "--ro-bind",         "/usr",          "/usr",              "--ro-bind",     "/bin",          "/bin",                   "--ro-bind",
        "/lib",              "/lib",          "--ro-bind-try",     "/lib64",        "/lib64",        "--ro-bind-try",          "/etc/alternatives",
        "/etc/alternatives", "--proc",        "/proc",             "--dev",         "/dev",          "--tmpfs",                "/tmp",
        "--bind",            "/sb",           "/sb",               "--ro-bind",     "/store/zig",    "/sindri/toolchains/zig", "--setenv",
        "SINDRI_SANDBOX",    "bwrap",         "--chdir",           "/sb",           "--",            "true",
    };
    try std.testing.expectEqual(want.len, args.items.len);
    for (want, args.items) |w, got| try std.testing.expectEqualStrings(w, got);
}

test "SandboxExecutor without bwrap finds the host's tools for an action PATH of /usr/bin:/bin" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.createDirPath(io, "host-tools");
    try tmp.dir.writeFile(io, .{ .sub_path = "host-tools/sindri-host-tool", .data = "#!/bin/sh\necho from-host-tools\n", .flags = .{ .permissions = .executable_file } });
    const tools = try Io.Dir.path.join(gpa, &.{ root, "host-tools" });
    defer gpa.free(tools);
    const missing = try Io.Dir.path.join(gpa, &.{ root, "no-bwrap" });
    defer gpa.free(missing);

    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var ac = try ActionCache.init(io, gpa, root);
    defer ac.deinit(io);
    var probe: BwrapProbe = .{ .allocator = gpa, .candidates = &.{missing}, .host = .{ .tools_dir = tools } };
    defer probe.deinit();
    var sb = try SandboxExecutor.init(io, gpa, root, &cas, &ac);
    defer sb.deinit(io);
    sb.probe = &probe;

    var tree = try merkle.buildTree(gpa, &.{});
    defer tree.deinit();
    const input_root = try tree.storeInto(io, &cas);
    for ([_][]const []const u8{ &.{ "/bin/sh", "-c", "sindri-host-tool" }, &.{"sindri-host-tool"} }) |argv| {
        const action: Action = .{
            .argv = argv,
            .env = &.{.{ .key = "PATH", .value = "/usr/bin:/bin" }},
            .input_depset = 0,
            .outputs = &.{},
            .platform_properties = &.{},
        };
        var res = try sb.executor().execute(io, gpa, .{
            .action = action,
            .action_digest = try action_key.computeActionDigest(gpa, action, input_root),
            .input_root_digest = input_root,
        });
        defer res.deinit();
        const out = try cas.getBytes(io, gpa, res.stdout_digest);
        defer gpa.free(out);
        try std.testing.expectEqualStrings("from-host-tools\n", out);
    }
}

test "chooseBwrap falls back with the reason when bwrap is missing or cannot create a sandbox" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "restricted", .data = "#!/bin/sh\necho 'bwrap: setting up uid map: Permission denied' >&2\nexit 1\n", .flags = .{ .permissions = .executable_file } });
    try tmp.dir.writeFile(io, .{ .sub_path = "working", .data = "#!/bin/sh\nexit 0\n", .flags = .{ .permissions = .executable_file } });
    const missing = try Io.Dir.path.join(gpa, &.{ dir, "missing" });
    defer gpa.free(missing);
    const restricted = try Io.Dir.path.join(gpa, &.{ dir, "restricted" });
    defer gpa.free(restricted);
    const working = try Io.Dir.path.join(gpa, &.{ dir, "working" });
    defer gpa.free(working);

    const none = try chooseBwrap(io, gpa, &.{missing}, .{}, dir);
    defer gpa.free(none.fallback_warning);
    defer gpa.free(none.fallback_reason);
    try std.testing.expect(none.path == null);
    const none_want = try std.fmt.allocPrint(gpa, "warning: `bwrap` not found on Linux (looked for {s}); falling back to isolated temp-dir execution without network namespace\n", .{missing});
    defer gpa.free(none_want);
    try std.testing.expectEqualStrings(none_want, none.fallback_warning);

    const unusable = try chooseBwrap(io, gpa, &.{ missing, restricted, working }, .{}, dir);
    defer gpa.free(unusable.fallback_warning);
    defer gpa.free(unusable.fallback_reason);
    try std.testing.expect(unusable.path == null);
    const unusable_want = try std.fmt.allocPrint(gpa, "warning: `{s}` cannot create a sandbox (exit code 1: bwrap: setting up uid map: Permission denied); falling back to isolated temp-dir execution without network namespace\n", .{restricted});
    defer gpa.free(unusable_want);
    try std.testing.expectEqualStrings(unusable_want, unusable.fallback_warning);
    const unusable_reason = try std.fmt.allocPrint(gpa, "`{s}` cannot create a sandbox (exit code 1: bwrap: setting up uid map: Permission denied)", .{restricted});
    defer gpa.free(unusable_reason);
    try std.testing.expectEqualStrings(unusable_reason, unusable.fallback_reason);

    const usable = try chooseBwrap(io, gpa, &.{ missing, working }, .{}, dir);
    defer gpa.free(usable.fallback_warning);
    defer gpa.free(usable.fallback_reason);
    defer if (usable.path) |p| gpa.free(p);
    try std.testing.expectEqualStrings(working, usable.path.?);
    try std.testing.expectEqualStrings("", usable.fallback_warning);
}

test "SandboxExecutor warns once, with the reason, when it runs actions without bwrap" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var ac = try ActionCache.init(io, gpa, root);
    defer ac.deinit(io);
    var warn_buf: Io.Writer.Allocating = .init(gpa);
    defer warn_buf.deinit();
    const missing = try Io.Dir.path.join(gpa, &.{ root, "no-bwrap" });
    defer gpa.free(missing);
    var probe: BwrapProbe = .{ .allocator = gpa, .candidates = &.{missing} };
    defer probe.deinit();
    var sb = try SandboxExecutor.init(io, gpa, root, &cas, &ac);
    defer sb.deinit(io);
    sb.warn_writer = &warn_buf.writer;
    if (builtin.os.tag == .linux) sb.probe = &probe;
    const fallback_warning = try sb.fallbackWarning(io);
    try std.testing.expect(std.mem.find(u8, fallback_warning, (try sb.unsandboxedReason(io)).?) != null);

    var tree = try merkle.buildTree(gpa, &.{});
    defer tree.deinit();
    const input_root = try tree.storeInto(io, &cas);
    for ([_][]const u8{ "exit 0", "true" }) |script| {
        const action: Action = .{
            .argv = &.{ "/bin/sh", "-c", script },
            .env = &.{.{ .key = "PATH", .value = "/usr/bin:/bin" }},
            .input_depset = 0,
            .outputs = &.{},
            .platform_properties = &.{},
        };
        var res = try sb.executor().execute(io, gpa, .{
            .action = action,
            .action_digest = try action_key.computeActionDigest(gpa, action, input_root),
            .input_root_digest = input_root,
        });
        res.deinit();
    }
    try std.testing.expect(fallback_warning.len > 0);
    try std.testing.expectEqualStrings(fallback_warning, warn_buf.written());
}

test "SandboxExecutor probes bwrap on its first action, once for every executor that shares the probe" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const log = try Io.Dir.path.join(gpa, &.{ root, "probes.log" });
    defer gpa.free(log);
    const script = try std.fmt.allocPrint(gpa, "#!/bin/sh\necho probed >> '{s}'\necho 'bwrap: denied' >&2\nexit 1\n", .{log});
    defer gpa.free(script);
    try tmp.dir.writeFile(io, .{ .sub_path = "fake-bwrap", .data = script, .flags = .{ .permissions = .executable_file } });
    const fake = try Io.Dir.path.join(gpa, &.{ root, "fake-bwrap" });
    defer gpa.free(fake);

    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var ac = try ActionCache.init(io, gpa, root);
    defer ac.deinit(io);
    var warn_buf: Io.Writer.Allocating = .init(gpa);
    defer warn_buf.deinit();
    var probe: BwrapProbe = .{ .allocator = gpa, .candidates = &.{fake} };
    defer probe.deinit();

    var outer = try SandboxExecutor.init(io, gpa, root, &cas, &ac);
    defer outer.deinit(io);
    outer.probe = &probe;
    outer.warn_writer = &warn_buf.writer;
    var nested = try SandboxExecutor.init(io, gpa, root, &cas, &ac);
    defer nested.deinit(io);
    nested.probe = &probe;
    nested.warn_writer = &warn_buf.writer;
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "probes.log", .{}));

    var tree = try merkle.buildTree(gpa, &.{});
    defer tree.deinit();
    const input_root = try tree.storeInto(io, &cas);
    const action: Action = .{
        .argv = &.{ "/bin/sh", "-c", "true" },
        .env = &.{.{ .key = "PATH", .value = "/usr/bin:/bin" }},
        .input_depset = 0,
        .outputs = &.{},
        .platform_properties = &.{},
    };
    for ([_]*SandboxExecutor{ &outer, &nested, &outer }) |sb| {
        var res = try sb.executor().execute(io, gpa, .{
            .action = action,
            .action_digest = try action_key.computeActionDigest(gpa, action, input_root),
            .input_root_digest = input_root,
        });
        res.deinit();
    }
    const probes = try tmp.dir.readFileAlloc(io, "probes.log", gpa, .limited(1024));
    defer gpa.free(probes);
    try std.testing.expectEqualStrings("probed\n", probes);
    const reason = try std.fmt.allocPrint(gpa, "`{s}` cannot create a sandbox (exit code 1: bwrap: denied)", .{fake});
    defer gpa.free(reason);
    try std.testing.expectEqualStrings(reason, (try nested.unsandboxedReason(io)) orelse "");
}

test "SandboxExecutor runs actions under bwrap on Linux when bwrap can create a sandbox: no network, no host files, no host processes" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "secret.txt", .data = "host" });

    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var ac = try ActionCache.init(io, gpa, root);
    defer ac.deinit(io);
    var warn_buf: Io.Writer.Allocating = .init(gpa);
    defer warn_buf.deinit();
    var sb = try SandboxExecutor.init(io, gpa, root, &cas, &ac);
    defer sb.deinit(io);
    sb.warn_writer = &warn_buf.writer;

    if (try sb.unsandboxedReason(io)) |reason| {
        if (std.mem.eql(u8, std.testing.environ.getPosix(sandbox_env_key) orelse "", "bwrap")) {
            std.debug.print("this test runs inside Sindri's bwrap sandbox, yet cannot create one: {s}\n", .{reason});
            return error.NestedBwrapUnusable;
        }
        std.log.warn("skipping the bwrap sandbox test, the Linux sandbox is not exercised: {s}", .{std.mem.trimEnd(u8, try sb.fallbackWarning(io), "\n")});
        return error.SkipZigTest;
    }

    var tree = try merkle.buildTree(gpa, &.{});
    defer tree.deinit();
    const input_root = try tree.storeInto(io, &cas);
    const secret = try Io.Dir.path.join(gpa, &.{ root, "secret.txt" });
    defer gpa.free(secret);
    var ns_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const outer_net = ns_buf[0..try Io.Dir.readLinkAbsolute(io, "/proc/self/ns/net", &ns_buf)];
    var pid_ns_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const outer_pid_ns = pid_ns_buf[0..try Io.Dir.readLinkAbsolute(io, "/proc/self/ns/pid", &pid_ns_buf)];
    var ipc_ns_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const outer_ipc_ns = ipc_ns_buf[0..try Io.Dir.readLinkAbsolute(io, "/proc/self/ns/ipc", &ipc_ns_buf)];
    var uts_ns_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const outer_uts_ns = uts_ns_buf[0..try Io.Dir.readLinkAbsolute(io, "/proc/self/ns/uts", &uts_ns_buf)];
    var pid_buf: [16]u8 = undefined;
    const outer_pid = try std.fmt.bufPrint(&pid_buf, "{d}", .{std.c.getpid()});
    var exe_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const outer_exe = exe_buf[0..try Io.Dir.readLinkAbsolute(io, "/proc/self/exe", &exe_buf)];
    const action: Action = .{
        .argv = &.{ "/bin/sh", "-c", "sed -n '3,$s/:.*//p' /proc/net/dev | tr -d ' '; [ \"$(readlink /proc/self/ns/net)\" = \"$OUTER_NET\" ] && echo same-netns || echo new-netns; cat \"$SECRET\" 2>/dev/null || echo hidden; echo \"$SINDRI_SANDBOX\"; for ns in pid ipc uts; do eval outer=\\$OUTER_$ns; [ \"$(readlink /proc/self/ns/$ns)\" = \"$outer\" ] && echo same-$ns || echo new-$ns; done; [ \"$(readlink /proc/$OUTER_PID/exe 2>/dev/null)\" = \"$OUTER_EXE\" ] && echo host-process || echo no-host-process" },
        .env = &.{ .{ .key = "PATH", .value = "/usr/bin:/bin" }, .{ .key = "SECRET", .value = secret }, .{ .key = "OUTER_NET", .value = outer_net }, .{ .key = "OUTER_pid", .value = outer_pid_ns }, .{ .key = "OUTER_ipc", .value = outer_ipc_ns }, .{ .key = "OUTER_uts", .value = outer_uts_ns }, .{ .key = "OUTER_PID", .value = outer_pid }, .{ .key = "OUTER_EXE", .value = outer_exe } },
        .input_depset = 0,
        .outputs = &.{},
        .platform_properties = &.{},
    };
    var failure: ActionFailure = .{};
    defer failure.deinit();
    var res = sb.executor().execute(io, gpa, .{
        .action = action,
        .action_digest = try action_key.computeActionDigest(gpa, action, input_root),
        .input_root_digest = input_root,
        .failure = &failure,
    }) catch |err| {
        std.debug.print("bwrap action failed ({s}): stdout={s} stderr={s}\n", .{ @errorName(err), failure.stdout.bytes, failure.stderr.bytes });
        return err;
    };
    defer res.deinit();
    const out = try cas.getBytes(io, gpa, res.stdout_digest);
    defer gpa.free(out);
    try std.testing.expectEqualStrings("lo\nnew-netns\nhidden\nbwrap\nnew-pid\nnew-ipc\nnew-uts\nno-host-process\n", out);
    try std.testing.expectEqualStrings("", warn_buf.written());
}

test "SandboxExecutor materializes read-only inputs, isolates env, ingests outputs, and cleans sandbox" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    try tmp.dir.writeFile(io, .{ .sub_path = "secret.txt", .data = "should-not-be-visible" });

    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var ac = try ActionCache.init(io, gpa, root);
    defer ac.deinit(io);

    var warn_buf: Io.Writer.Allocating = .init(gpa);
    defer warn_buf.deinit();

    var sb = try SandboxExecutor.init(io, gpa, root, &cas, &ac);
    defer sb.deinit(io);
    sb.warn_writer = &warn_buf.writer;

    const in_digest = try cas.putBytes(io, "hello ");
    var tree = try merkle.buildTree(gpa, &.{
        .{ .path = "in/hello.txt", .digest = in_digest, .is_executable = false },
    });
    defer tree.deinit();
    const input_root = try tree.storeInto(io, &cas);

    const action: Action = .{
        .argv = &.{
            "/bin/sh",
            "-c",
            "if [ -n \"$HOME\" ]; then exit 42; fi; printf '%s%s' \"$(cat in/hello.txt)\" \"$GREETING\" > out/result.txt",
        },
        .env = &.{
            .{ .key = "GREETING", .value = "sindri" },
            .{ .key = "PATH", .value = "/usr/bin:/bin" },
        },
        .input_depset = 0,
        .outputs = &.{"out/result.txt"},
        .platform_properties = &.{},
    };
    const action_digest = try action_key.computeActionDigest(gpa, action, input_root);

    const exec = sb.executor();
    var res = try exec.execute(io, gpa, .{
        .action = action,
        .action_digest = action_digest,
        .input_root_digest = input_root,
    });
    defer res.deinit();

    try std.testing.expectEqual(@as(i32, 0), res.exit_code);
    try std.testing.expectEqual(@as(usize, 1), res.output_files.len);
    try std.testing.expectEqualStrings("out/result.txt", res.output_files[0].path);

    const out_bytes = try cas.getBytes(io, gpa, res.output_files[0].digest);
    defer gpa.free(out_bytes);
    try std.testing.expectEqualStrings("hello sindri", out_bytes);

    var remaining: usize = 0;
    var it = sb.sandbox_parent_dir.iterate();
    while (try it.next(io)) |_| remaining += 1;
    try std.testing.expectEqual(@as(usize, 0), remaining);

    var cached = (try ac.get(io, gpa, &cas, action_digest)).?;
    defer cached.deinit();
    try std.testing.expect(cached.output_files[0].digest.eql(res.output_files[0].digest));
}

test "SandboxExecutor hands an action a ZIG_PROGRESS pipe outside its environment, through bwrap on Linux" {
    if (!can_pipe) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var ac = try ActionCache.init(io, gpa, root);
    defer ac.deinit(io);
    var warn_buf: Io.Writer.Allocating = .init(gpa);
    defer warn_buf.deinit();
    var sb = try SandboxExecutor.init(io, gpa, root, &cas, &ac);
    defer sb.deinit(io);
    sb.warn_writer = &warn_buf.writer;

    var tree = try merkle.buildTree(gpa, &.{});
    defer tree.deinit();
    const input_root = try tree.storeInto(io, &cas);

    const action: Action = .{
        .argv = &.{
            "/bin/sh",
            "-c",
            "if [ -z \"$ZIG_PROGRESS\" ]; then echo none; exit 0; fi; [ -p /dev/fd/$ZIG_PROGRESS ] || exit 3; printf x >/dev/fd/$ZIG_PROGRESS; while [ ! -e go ]; do sleep 0.02; done; echo piped",
        },
        .env = &.{.{ .key = "PATH", .value = "/usr/bin:/bin" }},
        .input_depset = 0,
        .outputs = &.{},
        .platform_properties = &.{},
    };
    const action_digest = try action_key.computeActionDigest(gpa, action, input_root);
    const exec = sb.executor();

    var plain = try exec.execute(io, gpa, .{ .action = action, .action_digest = action_digest, .input_root_digest = input_root });
    defer plain.deinit();
    const plain_out = try cas.getBytes(io, gpa, plain.stdout_digest);
    defer gpa.free(plain_out);
    try std.testing.expectEqualStrings("none\n", plain_out);

    var cell: std.atomic.Value(u64) = .init(std.math.maxInt(u64));
    const handoff: progress.ChildPipe = .{ .cell = &cell, .run = 5 };
    var future = try io.concurrent(SandboxExecutor.execute, .{ &sb, io, gpa, ExecuteRequest{
        .action = action,
        .action_digest = action_digest,
        .input_root_digest = input_root,
        .timeout_s = 60,
        .progress = handoff,
    } });
    var piped_res: ?ActionResult = null;
    defer if (piped_res) |*r| r.deinit() else if (future.cancel(io)) |r| {
        var res = r;
        res.deinit();
    } else |_| {};

    const read_fd = for (0..60_000) |_| {
        if (progress.ChildPipe.take(&cell, handoff.run)) |fd| break fd;
        try io.sleep(.fromMilliseconds(1), .awake);
    } else return error.NoPipeOffered;
    defer closeFd(read_fd);
    var byte: [1]u8 = undefined;
    for (0..12_000) |_| {
        const rc = posix.system.read(read_fd, &byte, 1);
        if (rc == 1) break;
        try std.testing.expect(posix.errno(rc) == .AGAIN);
        try io.sleep(.fromMilliseconds(5), .awake);
    } else return error.NothingWritten;
    try std.testing.expectEqual(@as(u8, 'x'), byte[0]);

    var it = sb.sandbox_parent_dir.iterate();
    const entry = (try it.next(io)).?;
    var sandbox = try sb.sandbox_parent_dir.openDir(io, entry.name, .{});
    defer sandbox.close(io);
    try sandbox.writeFile(io, .{ .sub_path = "go", .data = "" });

    piped_res = try future.await(io);
    const piped_out = try cas.getBytes(io, gpa, piped_res.?.stdout_digest);
    defer gpa.free(piped_out);
    try std.testing.expectEqualStrings("piped\n", piped_out);
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u64)), cell.load(.acquire));
}

test "SandboxExecutor mounts a pinned toolchain read-only, ahead of the host PATH" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const archive_mod = @import("archive.zig");
    const workspace_mod = @import("../loader/workspace.zig");

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    defer @import("externals.zig").deleteTreeForce(io, tmp.dir, ".sindri/" ++ toolchains_mod.store_dir);
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var ac = try ActionCache.init(io, gpa, root);
    defer ac.deinit(io);

    const tgz = try archive_mod.buildArchive(gpa, .tar_gz, &.{
        .{ .name = "probe-1.0/bin/sindri-tc-probe", .data = "#!/bin/sh\necho pinned\n", .mode = 0o755 },
    });
    defer gpa.free(tgz);
    const hex = (try cas.putBytes(io, tgz)).toHex();
    try tmp.dir.createDirPath(io, "decoy");
    try tmp.dir.writeFile(io, .{ .sub_path = "decoy/sindri-tc-probe", .data = "#!/bin/sh\necho host\n", .flags = .{ .permissions = .executable_file } });
    const host = toolchains_mod.Platform.host;
    const ws_src = try std.fmt.allocPrint(gpa,
        \\toolchain "probe" version="1.0" strip_components=1 {{
        \\    path "bin"
        \\    platform os="{s}" arch="{s}" url="http://127.0.0.1:1/probe.tgz" sha256="{s}"
        \\}}
    , .{ host.os, host.arch, &hex });
    defer gpa.free(ws_src);
    var ws = try workspace_mod.parse(gpa, ws_src);
    defer ws.deinit();
    var set = try toolchains_mod.Set.init(gpa, &ws, host, &.{});
    defer set.deinit();
    set.attach(root, &cas);
    const mounts = try set.ensure(io, gpa, &.{"probe"}, null);
    defer gpa.free(mounts);

    var sb = try SandboxExecutor.init(io, gpa, root, &cas, &ac);
    defer sb.deinit(io);
    var warn_buf: Io.Writer.Allocating = .init(gpa);
    defer warn_buf.deinit();
    sb.warn_writer = &warn_buf.writer;

    var tree = try merkle.buildTree(gpa, &.{});
    defer tree.deinit();
    const input_root = try tree.storeInto(io, &cas);
    const decoy_path = try std.fmt.allocPrint(gpa, "{s}/decoy:/usr/bin:/bin", .{root});
    defer gpa.free(decoy_path);

    const script =
        \\{
        \\  sindri-tc-probe
        \\  R="$(readlink _toolchains/probe)"; case "$R" in /sindri/toolchains/probe) R=fixed ;; *) R=installed ;; esac
        \\  case "$R" in fixed) T=/sindri/toolchains/probe ;; *) T="$PWD/_toolchains/probe" ;; esac
        \\  case "$PATH" in "$T/bin:"*) echo path-first ;; *) echo "path=$PATH" ;; esac
        \\  [ "$SINDRI_TOOLCHAIN_PROBE" = "$T" ] && echo root-var
        \\  echo "$R"
        \\  [ "$(cat _toolchains/probe/bin/sindri-tc-probe)" = "$(cat "$T/bin/sindri-tc-probe")" ] && echo same
        \\  if touch _toolchains/probe/bin/new 2>/dev/null || echo x >> _toolchains/probe/bin/sindri-tc-probe 2>/dev/null; then echo writable; else echo read-only; fi
        \\} > out.txt
    ;
    const action: Action = .{
        .argv = &.{ "sh", "-c", script },
        .env = &.{.{ .key = "PATH", .value = decoy_path }},
        .input_depset = 0,
        .outputs = &.{"out.txt"},
        .platform_properties = &.{},
        .toolchains = &.{"probe"},
    };
    const digests = try set.digests(gpa, action.toolchains);
    defer gpa.free(digests);
    const action_digest = try action_key.computeActionDigestWithToolchains(gpa, action, input_root, digests);
    var failure: ActionFailure = .{};
    defer failure.deinit();
    var res = sb.executor().execute(io, gpa, .{
        .action = action,
        .action_digest = action_digest,
        .input_root_digest = input_root,
        .toolchains = mounts,
        .failure = &failure,
    }) catch |err| {
        std.debug.print("toolchain action failed ({s}): stdout={s} stderr={s}\n", .{ @errorName(err), failure.stdout.bytes, failure.stderr.bytes });
        return err;
    };
    defer res.deinit();

    const out = try cas.getBytes(io, gpa, res.output_files[0].digest);
    defer gpa.free(out);
    const how = if (builtin.os.tag == .linux and try sb.unsandboxedReason(io) == null) "fixed" else "installed";
    const expected = try std.fmt.allocPrint(gpa, "pinned\npath-first\nroot-var\n{s}\nsame\nread-only\n", .{how});
    defer gpa.free(expected);
    try std.testing.expectEqualStrings(expected, out);

    var tc = try Io.Dir.openDirAbsolute(io, mounts[0].root_abs, .{});
    defer tc.close(io);
    const tool = try tc.readFileAlloc(io, "bin/sindri-tc-probe", gpa, .limited(64));
    defer gpa.free(tool);
    try std.testing.expectEqualStrings("#!/bin/sh\necho pinned\n", tool);

    const bare: Action = .{
        .argv = &.{"sindri-tc-probe"},
        .env = &.{.{ .key = "PATH", .value = decoy_path }},
        .input_depset = 0,
        .outputs = &.{},
        .platform_properties = &.{},
        .toolchains = &.{"probe"},
    };
    var bare_res = try sb.executor().execute(io, gpa, .{
        .action = bare,
        .action_digest = try action_key.computeActionDigestWithToolchains(gpa, bare, input_root, digests),
        .input_root_digest = input_root,
        .toolchains = mounts,
    });
    defer bare_res.deinit();
    const bare_out = try cas.getBytes(io, gpa, bare_res.stdout_digest);
    defer gpa.free(bare_out);
    try std.testing.expectEqualStrings("pinned\n", bare_out);

    var bad = action;
    bad.outputs = &.{"_toolchains/probe/x"};
    try std.testing.expectError(error.InvalidOutputPath, sb.executor().execute(io, gpa, .{
        .action = bad,
        .action_digest = action_digest,
        .input_root_digest = input_root,
        .toolchains = mounts,
    }));
}

test "SandboxExecutor fails when action tries to read undeclared repo file or omits declared output" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    try tmp.dir.writeFile(io, .{ .sub_path = "undeclared.txt", .data = "top-secret" });

    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var ac = try ActionCache.init(io, gpa, root);
    defer ac.deinit(io);

    var warn_buf: Io.Writer.Allocating = .init(gpa);
    defer warn_buf.deinit();

    var sb = try SandboxExecutor.init(io, gpa, root, &cas, &ac);
    defer sb.deinit(io);
    sb.warn_writer = &warn_buf.writer;

    var empty_tree = try merkle.buildTree(gpa, &.{});
    defer empty_tree.deinit();
    const empty_root = try empty_tree.storeInto(io, &cas);

    const read_undeclared: Action = .{
        .argv = &.{ "/bin/sh", "-c", "cat undeclared.txt > out.txt" },
        .env = &.{.{ .key = "PATH", .value = "/usr/bin:/bin" }},
        .input_depset = 0,
        .outputs = &.{"out.txt"},
        .platform_properties = &.{},
    };
    const d1 = try action_key.computeActionDigest(gpa, read_undeclared, empty_root);
    var failure: ActionFailure = .{};
    defer failure.deinit();
    try std.testing.expectError(error.ActionFailed, sb.execute(io, gpa, .{
        .action = read_undeclared,
        .action_digest = d1,
        .input_root_digest = empty_root,
        .failure = &failure,
    }));
    try std.testing.expect(failure.isRecorded());
    try std.testing.expect(failure.term == .exited and failure.term.exited != 0);
    try std.testing.expect(std.mem.find(u8, failure.stderr.bytes, "undeclared.txt") != null);

    const missing_out: Action = .{
        .argv = &.{ "/bin/sh", "-c", "true" },
        .env = &.{.{ .key = "PATH", .value = "/usr/bin:/bin" }},
        .input_depset = 0,
        .outputs = &.{"expected.txt"},
        .platform_properties = &.{},
    };
    const d2 = try action_key.computeActionDigest(gpa, missing_out, empty_root);
    try std.testing.expectError(error.MissingDeclaredOutput, sb.execute(io, gpa, .{
        .action = missing_out,
        .action_digest = d2,
        .input_root_digest = empty_root,
    }));
}

test "SandboxExecutor rejects a declared output that is a symlink out of the sandbox, keeps one within it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    try tmp.dir.createDirPath(io, "host");
    try tmp.dir.writeFile(io, .{ .sub_path = "host/secret.txt", .data = "host-secret" });
    const host_dir = try Io.Dir.path.join(gpa, &.{ root, "host" });
    defer gpa.free(host_dir);

    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var ac = try ActionCache.init(io, gpa, root);
    defer ac.deinit(io);

    var warn_buf: Io.Writer.Allocating = .init(gpa);
    defer warn_buf.deinit();

    var sb = try SandboxExecutor.init(io, gpa, root, &cas, &ac);
    defer sb.deinit(io);
    sb.warn_writer = &warn_buf.writer;

    var empty_tree = try merkle.buildTree(gpa, &.{});
    defer empty_tree.deinit();
    const empty_root = try empty_tree.storeInto(io, &cas);

    const escapes = .{
        .{ .script = "ln -s {s}/secret.txt out.txt", .output = "out.txt" },
        .{ .script = "rmdir d && ln -s {s} d", .output = "d/secret.txt" },
    };
    inline for (escapes) |e| {
        const cmd = try std.fmt.allocPrint(gpa, e.script, .{host_dir});
        defer gpa.free(cmd);
        const action: Action = .{
            .argv = &.{ "/bin/sh", "-c", cmd },
            .env = &.{.{ .key = "PATH", .value = "/usr/bin:/bin" }},
            .input_depset = 0,
            .outputs = &.{e.output},
            .platform_properties = &.{},
        };
        const d = try action_key.computeActionDigest(gpa, action, empty_root);
        var diag = diagnostic.Diagnostic.init(gpa);
        defer diag.deinit();
        try std.testing.expectError(error.OutputEscapesSandbox, sb.execute(io, gpa, .{
            .action = action,
            .action_digest = d,
            .input_root_digest = empty_root,
            .diag = &diag,
        }));
        const msg = diag.get().?;
        try std.testing.expect(std.mem.find(u8, msg, e.output) != null);
        try std.testing.expect(std.mem.find(u8, msg, "outside the action's sandbox") != null);
        try std.testing.expect(try ac.get(io, gpa, &cas, d) == null);
    }

    const inside: Action = .{
        .argv = &.{ "/bin/sh", "-c", "mkdir -p tree && echo inside > tree/real.txt && ln -s tree/real.txt out.txt" },
        .env = &.{.{ .key = "PATH", .value = "/usr/bin:/bin" }},
        .input_depset = 0,
        .outputs = &.{"out.txt"},
        .platform_properties = &.{},
    };
    const d_in = try action_key.computeActionDigest(gpa, inside, empty_root);
    var res = try sb.execute(io, gpa, .{ .action = inside, .action_digest = d_in, .input_root_digest = empty_root });
    defer res.deinit();
    try std.testing.expectEqualStrings("out.txt", res.output_files[0].path);
    try std.testing.expect(res.output_files[0].digest.eql(try cas.putBytes(io, "inside\n")));
}

test "ingestOutput stores the file it checked: a path swapped for a host link after the check never reaches the CAS" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    try tmp.dir.createDirPath(io, "host/d");
    try tmp.dir.writeFile(io, .{ .sub_path = "host/out.txt", .data = "host-secret" });
    try tmp.dir.writeFile(io, .{ .sub_path = "host/d/out.txt", .data = "host-secret" });
    const host_file = try Io.Dir.path.join(gpa, &.{ root, "host", "out.txt" });
    defer gpa.free(host_file);
    const host_dir = try Io.Dir.path.join(gpa, &.{ root, "host", "d" });
    defer gpa.free(host_dir);

    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);

    try tmp.dir.createDirPath(io, "sandbox/d");
    var sandbox_dir = try tmp.dir.openDir(io, "sandbox", .{});
    defer sandbox_dir.close(io);
    const sandbox_real = try sandbox_dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(sandbox_real);

    const Swap = struct {
        target: []const u8,
        parent: bool,

        fn run(self: @This(), io_: Io, dir: Io.Dir, out_path: []const u8) !void {
            if (self.parent) {
                try dir.rename("d", dir, "d.checked", io_);
                try dir.symLink(io_, self.target, "d", .{ .is_directory = true });
            } else {
                try dir.deleteFile(io_, out_path);
                try dir.symLink(io_, self.target, out_path, .{});
            }
            const swapped = try dir.readFileAlloc(io_, out_path, std.testing.allocator, .unlimited);
            defer std.testing.allocator.free(swapped);
            try std.testing.expectEqualStrings("host-secret", swapped);
        }
    };
    const cases = [_]struct { []const u8, Swap }{
        .{ "out.txt", .{ .target = host_file, .parent = false } },
        .{ "d/out.txt", .{ .target = host_dir, .parent = true } },
    };
    for (cases) |case| {
        try sandbox_dir.writeFile(io, .{ .sub_path = case[0], .data = "inside\n" });
        const out = try ingestOutput(io, gpa, &cas, sandbox_dir, sandbox_real, case[0], null, case[1]);
        try std.testing.expectEqualStrings(case[0], out.path);
        try std.testing.expect(out.digest.eql(Digest.fromBytes("inside\n")));
        try std.testing.expect(!cas.contains(io, Digest.fromBytes("host-secret")));
    }
}

test "SandboxExecutor rejects a FIFO declared output without blocking on it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var ac = try ActionCache.init(io, gpa, root);
    defer ac.deinit(io);

    var warn_buf: Io.Writer.Allocating = .init(gpa);
    defer warn_buf.deinit();

    var sb = try SandboxExecutor.init(io, gpa, root, &cas, &ac);
    defer sb.deinit(io);
    sb.warn_writer = &warn_buf.writer;

    var empty_tree = try merkle.buildTree(gpa, &.{});
    defer empty_tree.deinit();
    const empty_root = try empty_tree.storeInto(io, &cas);

    const action: Action = .{
        .argv = &.{ "/bin/sh", "-c", "mkfifo out.txt" },
        .env = &.{.{ .key = "PATH", .value = "/usr/bin:/bin" }},
        .input_depset = 0,
        .outputs = &.{"out.txt"},
        .platform_properties = &.{},
    };
    const d = try action_key.computeActionDigest(gpa, action, empty_root);
    var diag = diagnostic.Diagnostic.init(gpa);
    defer diag.deinit();
    try std.testing.expectError(error.MissingDeclaredOutput, sb.execute(io, gpa, .{
        .action = action,
        .action_digest = d,
        .input_root_digest = empty_root,
        .diag = &diag,
    }));
    try std.testing.expect(std.mem.find(u8, diag.get().?, "not a regular file") != null);
}

test "SandboxExecutor fails a timed-out action with its output so far and never caches it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var ac = try ActionCache.init(io, gpa, root);
    defer ac.deinit(io);
    var warn_buf: Io.Writer.Allocating = .init(gpa);
    defer warn_buf.deinit();
    var sb = try SandboxExecutor.init(io, gpa, root, &cas, &ac);
    defer sb.deinit(io);
    sb.warn_writer = &warn_buf.writer;

    var empty_tree = try merkle.buildTree(gpa, &.{});
    defer empty_tree.deinit();
    const empty_root = try empty_tree.storeInto(io, &cas);

    const hang: Action = .{
        .argv = &.{ "/bin/sh", "-c", "echo before-hang; touch out.txt; sleep 300" },
        .env = &.{.{ .key = "PATH", .value = "/usr/bin:/bin" }},
        .input_depset = 0,
        .outputs = &.{"out.txt"},
        .platform_properties = &.{},
    };
    const digest = try action_key.computeActionDigest(gpa, hang, empty_root);
    var failure: ActionFailure = .{};
    defer failure.deinit();
    try std.testing.expectError(error.ActionFailed, sb.execute(io, gpa, .{
        .action = hang,
        .action_digest = digest,
        .input_root_digest = empty_root,
        .failure = &failure,
        .timeout_s = 1,
    }));
    try std.testing.expectEqual(Termination{ .timed_out = 1 }, failure.term);
    try std.testing.expectEqualStrings("before-hang\n", failure.stdout.bytes);
    try std.testing.expect((try ac.get(io, gpa, &cas, digest)) == null);
}

fn skipUnlessBwrap(io: Io, sb: *const SandboxExecutor) !void {
    const reason = try sb.unsandboxedReason(io) orelse return;
    if (std.mem.eql(u8, std.testing.environ.getPosix(sandbox_env_key) orelse "", "bwrap")) {
        std.debug.print("this test runs inside Sindri's bwrap sandbox, yet cannot create one: {s}\n", .{reason});
        return error.NestedBwrapUnusable;
    }
    std.log.warn("skipping a bwrap sandbox test, the Linux sandbox is not exercised: {s}", .{std.mem.trimEnd(u8, try sb.fallbackWarning(io), "\n")});
    return error.SkipZigTest;
}

test "SandboxExecutor gives a timed-out action under bwrap its grace period inside the sandbox" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var ac = try ActionCache.init(io, gpa, root);
    defer ac.deinit(io);
    var sb = try SandboxExecutor.init(io, gpa, root, &cas, &ac);
    defer sb.deinit(io);
    try skipUnlessBwrap(io, &sb);

    var empty_tree = try merkle.buildTree(gpa, &.{});
    defer empty_tree.deinit();
    const empty_root = try empty_tree.storeInto(io, &cas);
    const action: Action = .{
        .argv = &.{ "/bin/sh", "-c", "trap 'sleep 1; echo graceful; exit 143' TERM; echo started; sleep 300 & wait" },
        .env = &.{.{ .key = "PATH", .value = "/usr/bin:/bin" }},
        .input_depset = 0,
        .outputs = &.{},
        .platform_properties = &.{},
    };
    var failure: ActionFailure = .{};
    defer failure.deinit();
    try std.testing.expectError(error.ActionFailed, sb.execute(io, gpa, .{
        .action = action,
        .action_digest = try action_key.computeActionDigest(gpa, action, empty_root),
        .input_root_digest = empty_root,
        .failure = &failure,
        .timeout_s = 1,
    }));
    try std.testing.expectEqual(Termination{ .timed_out = 1 }, failure.term);
    try std.testing.expectEqualStrings("started\ngraceful\n", failure.stdout.bytes);
}

test "a sandboxed action dies with the process that started bwrap when that process is SIGKILLed" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var ac = try ActionCache.init(io, gpa, root);
    defer ac.deinit(io);
    var sb = try SandboxExecutor.init(io, gpa, root, &cas, &ac);
    defer sb.deinit(io);
    try skipUnlessBwrap(io, &sb);
    const bwrap = (try sb.probe.get(io, sb.sandbox_parent_abs)).path.?;

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{ "/bin/sh", "-c", "\"$@\" & wait", "sh" });
    try appendBwrapArgs(&argv, gpa, bwrap, (try sb.probe.get(io, sb.sandbox_parent_abs)).host, root, &.{}, false, null, null, &.{ "/bin/sh", "-c", "echo started; sleep 300" });
    var parent = try std.process.spawn(io, .{
        .argv = argv.items,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    var reaped = false;
    defer if (!reaped) parent.kill(io);
    const out = parent.stdout.?.handle;

    var buf: [64]u8 = undefined;
    const n = posix.system.read(out, &buf, buf.len);
    try std.testing.expect(n > 0);
    try std.testing.expectEqualStrings("started\n", buf[0..@intCast(n)]);

    try posix.kill(parent.id.?, .KILL);
    var fds: [1]posix.pollfd = .{.{ .fd = out, .events = posix.POLL.IN, .revents = 0 }};
    try std.testing.expect(try posix.poll(&fds, 10 * std.time.ms_per_s) == 1);
    try std.testing.expectEqual(@as(isize, 0), posix.system.read(out, &buf, buf.len));
    try std.testing.expectEqual(std.process.Child.Term{ .signal = .KILL }, try parent.wait(io));
    reaped = true;
}

const MaterializeReader = struct {
    dir: Io.Dir,
    stop: std.atomic.Value(bool) = .init(false),
    reads: std.atomic.Value(usize) = .init(0),
    missing: usize = 0,
    torn: usize = 0,

    fn run(self: *MaterializeReader) void {
        const io = std.testing.io;
        var buf: [32]u8 = undefined;
        while (!self.stop.load(.acquire)) {
            _ = self.reads.fetchAdd(1, .monotonic);
            var f = self.dir.openFile(io, "pkg/a.bin", .{}) catch {
                self.missing += 1;
                continue;
            };
            defer f.close(io);
            const n = f.readPositionalAll(io, &buf, 0) catch 0;
            const got = buf[0..n];
            if (!std.mem.eql(u8, got, "contents one") and !std.mem.eql(u8, got, "contents two")) self.torn += 1;
        }
    }
};

test "SandboxExecutor spools a failing action's large output and reports all of it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var ac = try ActionCache.init(io, gpa, root);
    defer ac.deinit(io);
    var warn_buf: Io.Writer.Allocating = .init(gpa);
    defer warn_buf.deinit();
    var sb = try SandboxExecutor.init(io, gpa, root, &cas, &ac);
    defer sb.deinit(io);
    sb.warn_writer = &warn_buf.writer;

    var empty_tree = try merkle.buildTree(gpa, &.{});
    defer empty_tree.deinit();
    const empty_root = try empty_tree.storeInto(io, &cas);

    const size = 20 * 1024 * 1024;
    const noisy: Action = .{
        .argv = &.{ "/bin/sh", "-c", "(yes out | head -c 20971520) & (yes err | head -c 20971520 >&2) & wait; exit 3" },
        .env = &.{.{ .key = "PATH", .value = "/usr/bin:/bin" }},
        .input_depset = 0,
        .outputs = &.{},
        .platform_properties = &.{},
    };
    const digest = try action_key.computeActionDigest(gpa, noisy, empty_root);
    var failure: ActionFailure = .{};
    defer failure.deinit();
    try std.testing.expectError(error.ActionFailed, sb.execute(io, gpa, .{
        .action = noisy,
        .action_digest = digest,
        .input_root_digest = empty_root,
        .failure = &failure,
    }));
    try std.testing.expectEqual(Termination{ .exited = 3 }, failure.term);
    for ([_]captured_stream.Stream{ failure.stdout, failure.stderr }) |stream| {
        try std.testing.expect(stream == .file);
        try std.testing.expectEqual(@as(u64, size), stream.len());
    }
    try std.testing.expectEqual(@as(usize, 0), try cas.tmpCount(io));

    var diag = @import("../diagnostic/diagnostic.zig").Diagnostic.init(gpa);
    defer diag.deinit();
    if (failure_report.persist(io, gpa, &diag, .{ .workspace_root = root }, "//p:noisy#0", noisy.argv, &failure)) |p| gpa.free(p);
    const msg = diag.get().?;
    try std.testing.expect(msg.len < 64 * 1024);
    try std.testing.expect(std.mem.find(u8, msg, "bytes truncated") != null);
    try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, msg[0..std.mem.find(u8, msg, "  stdout:").?], "\n"), "    err"));

    const log = try tmp.dir.readFileAlloc(io, ".sindri/logs/p+noisy=0.log", gpa, .unlimited);
    defer gpa.free(log);
    const err_at = std.mem.find(u8, log, "  stderr:\n").? + "  stderr:\n".len;
    const out_at = std.mem.find(u8, log, "  stdout:\n").? + "  stdout:\n".len;
    try std.testing.expectEqual(@as(usize, 2 * size), out_at - "  stdout:\n".len - err_at);
    try std.testing.expectEqual(@as(usize, 2 * size), log.len - out_at);
    try std.testing.expectEqualStrings("    err\n    err\n", log[err_at..][0..16]);
    try std.testing.expectEqualStrings("    out\n    out\n", log[log.len - 16 ..]);
}

test "materializeFile replaces an existing file atomically: a concurrent reader never finds it missing or partial" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    const one = try cas.putBytes(io, "contents one");
    const two = try cas.putBytes(io, "contents two");

    try tmp.dir.createDirPath(io, "out/pkg");
    var out = try tmp.dir.openDir(io, "out", .{ .iterate = true });
    defer out.close(io);
    try out.writeFile(io, .{ .sub_path = "pkg/a.bin", .data = "contents one" });

    var reader: MaterializeReader = .{ .dir = out };
    const thread = try std.Thread.spawn(.{}, MaterializeReader.run, .{&reader});
    while (reader.reads.load(.monotonic) == 0) std.Thread.yield() catch {};
    for (0..300) |i| {
        const opts: MaterializeOptions = if (i % 3 == 0) .{} else .{ .read_only = false };
        try materializeFile(io, &cas, out, "pkg/a.bin", if (i % 2 == 0) two else one, false, opts);
    }
    try materializeFile(io, &cas, out, "pkg/a.bin", one, false, .{});
    try materializeFile(io, &cas, out, "pkg/a.bin", one, false, .{});
    reader.stop.store(true, .release);
    thread.join();

    try std.testing.expectEqual(0, reader.missing);
    try std.testing.expectEqual(0, reader.torn);
    var pkg = try out.openDir(io, "pkg", .{ .iterate = true });
    defer pkg.close(io);
    var it = pkg.iterate();
    var names: usize = 0;
    while (try it.next(io)) |e| : (names += 1) try std.testing.expectEqualStrings("a.bin", e.name);
    try std.testing.expectEqual(1, names);
}

test "copyBlob streams a blob larger than its buffer and refuses one whose length differs from the digest" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    const payload = try gpa.alloc(u8, 100_000);
    defer gpa.free(payload);
    for (payload, 0..) |*b, i| b.* = @truncate(i *% 31);
    const big = try cas.putBytes(io, payload);

    try copyBlob(io, &cas, big, tmp.dir, "copy.bin");
    const copy = try tmp.dir.readFileAlloc(io, "copy.bin", gpa, .unlimited);
    defer gpa.free(copy);
    try std.testing.expectEqualSlices(u8, payload, copy);
    const hex = big.toHex();
    try std.testing.expect((try cas.blobs_dir.statFile(io, &hex, .{})).inode != (try tmp.dir.statFile(io, "copy.bin", .{})).inode);

    var short = big;
    short.size_bytes -= 1;
    try std.testing.expectError(error.BlobNotFound, copyBlob(io, &cas, short, tmp.dir, "short.bin"));
    const missing = Digest.fromBytes("absent");
    try std.testing.expectError(error.BlobNotFound, copyBlob(io, &cas, missing, tmp.dir, "missing.bin"));
}

test "materializeFile gives a sandbox input its own inode, so writing it leaves the store's blob intact" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    const data = try cas.putBytes(io, "input");
    const tool = try cas.putBytes(io, "#!/bin/sh\n");
    const hex = data.toHex();
    const blob_mode = (try cas.blobs_dir.statFile(io, &hex, .{})).permissions.toMode() & 0o777;

    try tmp.dir.createDirPath(io, "sandbox");
    var out = try tmp.dir.openDir(io, "sandbox", .{ .iterate = true });
    defer out.close(io);
    const fresh: MaterializeOptions = .{ .read_only = true, .fresh_dest = true };
    try materializeFile(io, &cas, out, "pkg/in.txt", data, false, fresh);
    try materializeFile(io, &cas, out, "pkg/tool", tool, true, fresh);

    const in_st = try out.statFile(io, "pkg/in.txt", .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o444), in_st.permissions.toMode() & 0o777);
    const tool_st = try out.statFile(io, "pkg/tool", .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o555), tool_st.permissions.toMode() & 0o777);
    const tool_body = try out.readFileAlloc(io, "pkg/tool", gpa, .unlimited);
    defer gpa.free(tool_body);
    try std.testing.expectEqualStrings("#!/bin/sh\n", tool_body);

    try out.setFilePermissions(io, "pkg/in.txt", Io.File.Permissions.fromMode(0o644), .{});
    try out.writeFile(io, .{ .sub_path = "pkg/in.txt", .data = "evil!" });

    try std.testing.expectEqual(blob_mode, (try cas.blobs_dir.statFile(io, &hex, .{})).permissions.toMode() & 0o777);
    const blob = try cas.getBytes(io, gpa, data);
    defer gpa.free(blob);
    try std.testing.expectEqualStrings("input", blob);
}

test "cloneBlob clones a store blob with clonefileat on Darwin, keeping its bytes and giving it its own inode" {
    if (comptime !builtin.os.tag.isDarwin()) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    const data = try cas.putBytes(io, "cloned input");
    const hex = data.toHex();

    try std.testing.expect(cloneBlob(&cas, &hex, tmp.dir, "clone.txt"));
    const body = try tmp.dir.readFileAlloc(io, "clone.txt", gpa, .unlimited);
    defer gpa.free(body);
    try std.testing.expectEqualStrings("cloned input", body);
    try std.testing.expect((try cas.blobs_dir.statFile(io, &hex, .{})).inode != (try tmp.dir.statFile(io, "clone.txt", .{})).inode);
    try std.testing.expect(!cloneBlob(&cas, &hex, tmp.dir, "clone.txt"));
}

test "materializeFile refuses a path that is absolute or leaves the destination directory" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    const data = try cas.putBytes(io, "payload");

    try tmp.dir.createDirPath(io, "out/inner");
    var out = try tmp.dir.openDir(io, "out/inner", .{ .iterate = true });
    defer out.close(io);
    const escape = try std.fmt.allocPrint(gpa, "{s}/abs.txt", .{root});
    defer gpa.free(escape);
    for ([_][]const u8{ "../escape.txt", "a/../../escape.txt", escape }) |p| {
        try std.testing.expectError(error.InvalidOutputPath, materializeFile(io, &cas, out, p, data, false, .{ .read_only = false }));
    }
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "out/escape.txt", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "abs.txt", .{}));
}
