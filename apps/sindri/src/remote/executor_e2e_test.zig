const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const select_mod = @import("../loader/select.zig");
const digest_mod = @import("../cas/digest.zig");
const local_cas = @import("../cas/local_cas.zig");
const executor_mod = @import("../engine/executor.zig");
const process_group = @import("../engine/process_group.zig");
const pipeline = @import("../engine/pipeline.zig");
const diagnostic = @import("../diagnostic/diagnostic.zig");
const failure_report = @import("../engine/failure_report.zig");
const wat_fixture = @import("../rule_host/wat_fixture.zig");
const proto = @import("proto.zig");
const grpc = @import("grpc.zig");
const remote_exec = @import("executor.zig");

const CasDigest = digest_mod.Digest;
const BuildConfig = select_mod.BuildConfig;
const Methods = remote_exec.Methods;

const InProcessReapiServer = struct {
    allocator: Allocator,
    io: Io,
    work_root: []u8,
    work_dir: Io.Dir,
    mutex: Io.Mutex = .init,

    blobs: std.StringHashMapUnmanaged([]u8) = .empty,
    action_cache: std.StringHashMapUnmanaged([]u8) = .empty,

    downloaded_hashes: std.ArrayList([]u8) = .empty,
    batch_read_hashes: std.ArrayList([]u8) = .empty,
    batch_read_count: usize = 0,
    remote_exec_count: usize = 0,
    ac_hit_count: usize = 0,
    ac_miss_count: usize = 0,
    seq: u64 = 0,

    fn init(io: Io, allocator: Allocator, work_root: []const u8) !InProcessReapiServer {
        const root_copy = try allocator.dupe(u8, work_root);
        errdefer allocator.free(root_copy);
        var dir = try Io.Dir.openDirAbsolute(io, work_root, .{ .iterate = true });
        errdefer dir.close(io);
        return .{
            .allocator = allocator,
            .io = io,
            .work_root = root_copy,
            .work_dir = dir,
        };
    }

    fn deinit(self: *InProcessReapiServer) void {
        var bit = self.blobs.iterator();
        while (bit.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            self.allocator.free(e.value_ptr.*);
        }
        self.blobs.deinit(self.allocator);

        var ait = self.action_cache.iterator();
        while (ait.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            self.allocator.free(e.value_ptr.*);
        }
        self.action_cache.deinit(self.allocator);

        for (self.downloaded_hashes.items) |h| self.allocator.free(h);
        self.downloaded_hashes.deinit(self.allocator);
        for (self.batch_read_hashes.items) |h| self.allocator.free(h);
        self.batch_read_hashes.deinit(self.allocator);

        self.work_dir.close(self.io);
        self.allocator.free(self.work_root);
        self.* = undefined;
    }

    fn transport(self: *InProcessReapiServer) grpc.Transport {
        return .{
            .ptr = self,
            .vtable = &.{ .call = handleCall },
        };
    }

    fn putBlobLocked(self: *InProcessReapiServer, data: []const u8) !CasDigest {
        const d = CasDigest.fromBytes(data);
        const hex = d.toHex();
        if (!self.blobs.contains(&hex)) {
            const k = try self.allocator.dupe(u8, &hex);
            errdefer self.allocator.free(k);
            const v = try self.allocator.dupe(u8, data);
            errdefer self.allocator.free(v);
            try self.blobs.put(self.allocator, k, v);
        }
        return d;
    }

    fn handleCall(
        ptr: *anyopaque,
        alloc: Allocator,
        method_path: []const u8,
        request_frames: []const []const u8,
    ) anyerror!grpc.RpcResponse {
        const self: *InProcessReapiServer = @ptrCast(@alignCast(ptr));
        self.mutex.lock(self.io) catch return error.RemoteRpcFailed;
        defer self.mutex.unlock(self.io);

        if (std.mem.eql(u8, method_path, Methods.get_action_result)) {
            const req = try proto.GetActionResultRequest.decode(alloc, request_frames[0]);
            defer req.freeDecoded(alloc);
            const ad = req.action_digest orelse return error.RemoteRpcFailed;
            if (self.action_cache.get(ad.hash)) |cached_bytes| {
                self.ac_hit_count += 1;
                return okSingleResponse(alloc, cached_bytes);
            }
            self.ac_miss_count += 1;
            return notFoundResponse(alloc);
        }

        if (std.mem.eql(u8, method_path, Methods.find_missing_blobs)) {
            const req = try proto.FindMissingBlobsRequest.decode(alloc, request_frames[0]);
            defer req.freeDecoded(alloc);
            var missing: std.ArrayList(proto.Digest) = .empty;
            defer missing.deinit(alloc);
            for (req.blob_digests) |d| {
                if (!self.blobs.contains(d.hash)) {
                    try missing.append(alloc, d);
                }
            }
            const resp = proto.FindMissingBlobsResponse{ .missing_blob_digests = missing.items };
            const resp_bytes = try resp.encode(alloc);
            defer alloc.free(resp_bytes);
            return okSingleResponse(alloc, resp_bytes);
        }

        if (std.mem.eql(u8, method_path, Methods.batch_update_blobs)) {
            const req = try proto.BatchUpdateBlobsRequest.decode(alloc, request_frames[0]);
            defer req.freeDecoded(alloc);
            const responses = try alloc.alloc(proto.BatchUpdateBlobsResponse.Response, req.requests.len);
            defer alloc.free(responses);
            for (req.requests, 0..) |r, i| {
                _ = try self.putBlobLocked(r.data);
                responses[i] = .{
                    .digest = r.digest,
                    .status = .{ .code = 0 },
                };
            }
            const resp = proto.BatchUpdateBlobsResponse{ .responses = responses };
            const resp_bytes = try resp.encode(alloc);
            defer alloc.free(resp_bytes);
            return okSingleResponse(alloc, resp_bytes);
        }

        if (std.mem.eql(u8, method_path, Methods.bytestream_write)) {
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(alloc);
            for (request_frames) |f| {
                const wr = try proto.WriteRequest.decode(f);
                try buf.appendSlice(alloc, wr.data);
            }
            const d = try self.putBlobLocked(buf.items);
            const wresp = proto.WriteResponse{ .committed_size = @intCast(d.size_bytes) };
            const resp_bytes = try wresp.encode(alloc);
            defer alloc.free(resp_bytes);
            return okSingleResponse(alloc, resp_bytes);
        }

        if (std.mem.eql(u8, method_path, Methods.bytestream_read)) {
            const req = try proto.ReadRequest.decode(request_frames[0]);
            const marker = "blobs/";
            const idx = std.mem.find(u8, req.resource_name, marker) orelse return notFoundResponse(alloc);
            const after = req.resource_name[idx + marker.len ..];
            const slash = std.mem.findScalar(u8, after, '/') orelse return notFoundResponse(alloc);
            const hash = after[0..slash];
            const data = self.blobs.get(hash) orelse return notFoundResponse(alloc);
            try self.downloaded_hashes.append(self.allocator, try self.allocator.dupe(u8, hash));

            const rresp = proto.ReadResponse{ .data = data };
            const resp_bytes = try rresp.encode(alloc);
            defer alloc.free(resp_bytes);
            return okSingleResponse(alloc, resp_bytes);
        }

        if (std.mem.eql(u8, method_path, Methods.batch_read_blobs)) {
            const req = try proto.BatchReadBlobsRequest.decode(alloc, request_frames[0]);
            defer req.freeDecoded(alloc);
            self.batch_read_count += 1;
            const resps = try alloc.alloc(proto.BatchReadBlobsResponse.Response, req.digests.len);
            defer alloc.free(resps);
            for (req.digests, resps) |pd, *r| {
                if (self.blobs.get(pd.hash)) |data| {
                    try self.batch_read_hashes.append(self.allocator, try self.allocator.dupe(u8, pd.hash));
                    r.* = .{ .digest = pd, .data = data };
                } else {
                    r.* = .{ .digest = pd, .status = .{ .code = @backingInt(grpc.StatusCode.not_found) } };
                }
            }
            const resp_bytes = try (proto.BatchReadBlobsResponse{ .responses = resps }).encode(alloc);
            defer alloc.free(resp_bytes);
            return okSingleResponse(alloc, resp_bytes);
        }

        if (std.mem.eql(u8, method_path, Methods.execute)) {
            const req = try proto.ExecuteRequest.decode(request_frames[0]);
            const ad = req.action_digest orelse return error.RemoteRpcFailed;

            if (!req.skip_cache_lookup) {
                if (self.action_cache.get(ad.hash)) |cached_bytes| {
                    const cached_ar = try proto.ActionResult.decode(alloc, cached_bytes);
                    defer cached_ar.freeDecoded(alloc);
                    return wrapExecuteResponse(alloc, cached_ar, true);
                }
            }

            const act_bytes = self.blobs.get(ad.hash) orelse return notFoundResponse(alloc);
            const act = try proto.Action.decode(alloc, act_bytes);
            defer act.freeDecoded(alloc);

            const cmd_digest = act.command_digest orelse return error.RemoteRpcFailed;
            const cmd_bytes = self.blobs.get(cmd_digest.hash) orelse return notFoundResponse(alloc);
            const cmd = try proto.Command.decode(alloc, cmd_bytes);
            defer cmd.freeDecoded(alloc);

            const root_digest = act.input_root_digest orelse return error.RemoteRpcFailed;

            self.seq += 1;
            var name_buf: [64]u8 = undefined;
            const exec_dir_name = std.fmt.bufPrint(&name_buf, "worker-{d}", .{self.seq}) catch unreachable;
            try self.work_dir.createDir(self.io, exec_dir_name, .default_dir);
            defer executor_mod.cleanupSandboxDir(self.io, self.work_dir, exec_dir_name);

            var exec_dir = try self.work_dir.openDir(self.io, exec_dir_name, .{ .iterate = true });
            defer exec_dir.close(self.io);

            try self.materializeReapiDirLocked(alloc, root_digest.hash, exec_dir);

            const out_list = if (cmd.output_paths.len > 0) cmd.output_paths else cmd.output_files;
            for (out_list) |out_path| {
                if (std.mem.findScalarLast(u8, out_path, '/')) |slash| {
                    try exec_dir.createDirPath(self.io, out_path[0..slash]);
                }
            }

            var env_map = std.process.Environ.Map.init(alloc);
            defer env_map.deinit();
            for (cmd.environment_variables) |ev| {
                try env_map.put(ev.name, ev.value);
            }

            const exec_abs = try Io.Dir.path.join(alloc, &.{ self.work_root, exec_dir_name });
            defer alloc.free(exec_abs);

            var run_res = try process_group.run(self.io, alloc, .{
                .argv = cmd.arguments,
                .cwd = exec_abs,
                .environ_map = &env_map,
                .timeout_s = if (act.timeout) |t| @intCast(t.seconds) else null,
                .grace_s = 0,
            });
            defer run_res.deinit(alloc);

            const exit_code: i32 = if (run_res.timed_out) -1 else switch (run_res.term) {
                .exited => |c| @intCast(c),
                .signal => |s| -@as(i32, @intCast(@backingInt(s))),
                else => -1,
            };

            const stdout_d = try self.putBlobLocked(run_res.stdout);
            const stderr_d = try self.putBlobLocked(run_res.stderr);

            var out_files: std.ArrayList(proto.OutputFile) = .empty;
            defer out_files.deinit(alloc);
            var out_hexes = try alloc.alloc([64]u8, out_list.len);
            defer alloc.free(out_hexes);

            if (exit_code == 0 and !run_res.timed_out) {
                for (out_list, 0..) |out_path, i| {
                    const file_bytes = try exec_dir.readFileAlloc(self.io, out_path, alloc, .limited(64 * 1024 * 1024));
                    defer alloc.free(file_bytes);
                    const fd = try self.putBlobLocked(file_bytes);
                    try out_files.append(alloc, .{
                        .path = out_path,
                        .digest = proto.Digest.fromCas(fd, &out_hexes[i]),
                        .is_executable = false,
                    });
                }
            }

            var stdout_hex: [64]u8 = undefined;
            var stderr_hex: [64]u8 = undefined;
            const ar = proto.ActionResult{
                .output_files = out_files.items,
                .exit_code = exit_code,
                .stdout_digest = proto.Digest.fromCas(stdout_d, &stdout_hex),
                .stderr_digest = proto.Digest.fromCas(stderr_d, &stderr_hex),
            };

            self.remote_exec_count += 1;
            if (run_res.timed_out) return wrapExecuteResponseStatus(alloc, ar, false, @backingInt(grpc.StatusCode.deadline_exceeded));

            if (exit_code == 0 and !act.do_not_cache) {
                const ar_bytes = try ar.encode(self.allocator);
                errdefer self.allocator.free(ar_bytes);
                if (self.action_cache.getPtr(ad.hash)) |existing| {
                    self.allocator.free(existing.*);
                    existing.* = ar_bytes;
                } else {
                    const key = try self.allocator.dupe(u8, ad.hash);
                    errdefer self.allocator.free(key);
                    try self.action_cache.put(self.allocator, key, ar_bytes);
                }
            }

            return wrapExecuteResponse(alloc, ar, false);
        }

        return error.RemoteRpcFailed;
    }

    fn materializeReapiDirLocked(
        self: *InProcessReapiServer,
        alloc: Allocator,
        dir_hash: []const u8,
        dest_dir: Io.Dir,
    ) anyerror!void {
        const dir_bytes = self.blobs.get(dir_hash) orelse return error.MissingLocalBlob;
        const dir_proto = try proto.Directory.decode(alloc, dir_bytes);
        defer dir_proto.freeDecoded(alloc);

        for (dir_proto.files) |f| {
            const fd = f.digest orelse return error.InvalidRemoteDigest;
            const data = self.blobs.get(fd.hash) orelse return error.MissingLocalBlob;
            try dest_dir.writeFile(self.io, .{ .sub_path = f.name, .data = data });
            if (f.is_executable) {
                var file = try dest_dir.openFile(self.io, f.name, .{});
                defer file.close(self.io);
                file.setPermissions(self.io, .fromMode(0o755)) catch {};
            }
        }
        for (dir_proto.directories) |sub| {
            const sd = sub.digest orelse return error.InvalidRemoteDigest;
            try dest_dir.createDirPath(self.io, sub.name);
            var child_dir = try dest_dir.openDir(self.io, sub.name, .{ .iterate = true });
            defer child_dir.close(self.io);
            try self.materializeReapiDirLocked(alloc, sd.hash, child_dir);
        }
    }
};

fn okSingleResponse(alloc: Allocator, payload: []const u8) !grpc.RpcResponse {
    const owned = try alloc.dupe(u8, payload);
    errdefer alloc.free(owned);
    const msgs = try alloc.alloc([]const u8, 1);
    msgs[0] = owned;
    return .{
        .allocator = alloc,
        .http_status = 200,
        .grpc_status = 0,
        .grpc_message = try alloc.dupe(u8, ""),
        .messages = msgs,
        .raw_body = owned,
    };
}

fn notFoundResponse(alloc: Allocator) !grpc.RpcResponse {
    return .{
        .allocator = alloc,
        .http_status = 200,
        .grpc_status = @backingInt(grpc.StatusCode.not_found),
        .grpc_message = try alloc.dupe(u8, "not found"),
        .messages = try alloc.alloc([]const u8, 0),
        .raw_body = try alloc.dupe(u8, ""),
    };
}

fn wrapExecuteResponse(alloc: Allocator, ar: proto.ActionResult, cached: bool) !grpc.RpcResponse {
    return wrapExecuteResponseStatus(alloc, ar, cached, 0);
}

fn wrapExecuteResponseStatus(alloc: Allocator, ar: proto.ActionResult, cached: bool, code: i32) !grpc.RpcResponse {
    const exec_resp = proto.ExecuteResponse{
        .result = ar,
        .cached_result = cached,
        .status = .{ .code = code },
    };
    const er_bytes = try exec_resp.encode(alloc);
    defer alloc.free(er_bytes);

    const op = proto.Operation{
        .name = "operations/reapi-1",
        .done = true,
        .response = .{
            .type_url = "type.googleapis.com/build.bazel.remote.execution.v2.ExecuteResponse",
            .value = er_bytes,
        },
    };
    const op_bytes = try op.encode(alloc);
    defer alloc.free(op_bytes);
    return okSingleResponse(alloc, op_bytes);
}

pub fn createThreeStepFixture(io: Io, dir: Io.Dir) !void {
    try dir.writeFile(io, .{
        .sub_path = "WORKSPACE.kdl",
        .data =
        \\workspace "remote-fixture"
        \\rules_dir "rules"
        \\visibility {
        \\    allow_deps from="libs/**" to="libs/**"
        \\    allow_deps from="infra/**" to="infra/**" "libs/**"
        \\    allow_deps from="apps/**" to="infra/**" "libs/**"
        \\    allow_deps from="stacks/**" to="infra/**" "apps/**" "libs/**"
        \\}
        \\
        ,
    });

    try wat_fixture.writeStubRules(io, dir, "rules");

    try dir.createDirPath(io, "libs/ts/a/src");
    try dir.writeFile(io, .{ .sub_path = "libs/ts/a/src/a.txt", .data = "libA" });
    try dir.writeFile(io, .{
        .sub_path = "libs/ts/a/BUILD.kdl",
        .data =
        \\genrule "lib" {
        \\    srcs "src/a.txt"
        \\    outs "a.built"
        \\    cmd "printf '[A:%s]' \"$(cat libs/ts/a/src/a.txt)\" > libs/ts/a/a.built"
        \\}
        \\
        ,
    });

    try dir.createDirPath(io, "infra/b/src");
    try dir.writeFile(io, .{ .sub_path = "infra/b/src/b.txt", .data = "infraB" });
    try dir.writeFile(io, .{
        .sub_path = "infra/b/BUILD.kdl",
        .data =
        \\genrule "mod" {
        \\    srcs "src/b.txt"
        \\    deps "//libs/ts/a:lib"
        \\    outs "b.built"
        \\    cmd "printf '%s+[B:%s]' \"$(cat libs/ts/a/a.built)\" \"$(cat infra/b/src/b.txt)\" > infra/b/b.built"
        \\}
        \\
        ,
    });

    try dir.createDirPath(io, "apps/c/src");
    try dir.writeFile(io, .{ .sub_path = "apps/c/src/c.txt", .data = "appC" });
    try dir.writeFile(io, .{
        .sub_path = "apps/c/BUILD.kdl",
        .data =
        \\genrule "out" {
        \\    srcs "src/c.txt"
        \\    deps "//infra/b:mod"
        \\    outs "c.final"
        \\    cmd "printf '%s+[C:%s]' \"$(cat infra/b/b.built)\" \"$(cat apps/c/src/c.txt)\" > apps/c/c.final"
        \\}
        \\
        ,
    });
}

test "Build Without the Bytes over REAPI v2 + wiped .sindri/ CI cache hit" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer repo_tmp.cleanup();
    const repo_root = try repo_tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(repo_root);
    try createThreeStepFixture(io, repo_tmp.dir);
    var rules_compiler: wat_fixture.TemplateCompiler = .{};

    var server_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer server_tmp.cleanup();
    const server_root = try server_tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(server_root);

    var server = try InProcessReapiServer.init(io, gpa, server_root);
    defer server.deinit();

    var cfg = BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();

    const a_built_digest = CasDigest.fromBytes("[A:libA]");
    const b_built_digest = CasDigest.fromBytes("[A:libA]+[B:infraB]");
    const c_final_digest = CasDigest.fromBytes("[A:libA]+[B:infraB]+[C:appC]");
    const c_final_hex = c_final_digest.toHex();

    var sum1 = try pipeline.buildTarget(io, gpa, .{
        .workspace_root = repo_root,
        .target_labels = &.{"//apps/c:out"},
        .config = &cfg,
        .rule_compiler = rules_compiler.compiler(),
        .max_jobs = 2,
        .remote = .{
            .transport = server.transport(),
            .instance_name = "main",
            .download_outputs = .toplevel,
            .ci_mode = true,
        },
    });
    defer sum1.deinit();

    try std.testing.expectEqual(@as(usize, 3), sum1.stats.total_actions);
    try std.testing.expectEqual(@as(usize, 3), sum1.stats.executed);
    try std.testing.expectEqual(@as(usize, 0), sum1.stats.cache_hits);
    try std.testing.expectEqual(@as(usize, 3), server.remote_exec_count);

    try std.testing.expectEqual(@as(usize, 1), sum1.remote_blobs_downloaded);
    try std.testing.expectEqual(@as(usize, 0), server.downloaded_hashes.items.len);
    try std.testing.expectEqual(@as(usize, 1), server.batch_read_count);
    try std.testing.expectEqual(@as(usize, 1), server.batch_read_hashes.items.len);
    try std.testing.expectEqualStrings(&c_final_hex, server.batch_read_hashes.items[0]);

    {
        var cas_check = try local_cas.LocalCas.init(io, gpa, repo_root);
        defer cas_check.deinit(io);
        try std.testing.expect(!cas_check.contains(io, a_built_digest));
        try std.testing.expect(!cas_check.contains(io, b_built_digest));
    }
    try std.testing.expectError(error.FileNotFound, repo_tmp.dir.statFile(io, "sindri-out/libs/ts/a/a.built", .{}));
    try std.testing.expectError(error.FileNotFound, repo_tmp.dir.statFile(io, "sindri-out/infra/b/b.built", .{}));

    const out1 = try repo_tmp.dir.readFileAlloc(io, "sindri-out/apps/c/c.final", gpa, .limited(4096));
    defer gpa.free(out1);
    try std.testing.expectEqualStrings("[A:libA]+[B:infraB]+[C:appC]", out1);

    executor_mod.cleanupSandboxDir(io, repo_tmp.dir, ".sindri");
    executor_mod.cleanupSandboxDir(io, repo_tmp.dir, "sindri-out");

    var sum2 = try pipeline.buildTarget(io, gpa, .{
        .workspace_root = repo_root,
        .target_labels = &.{"//apps/c:out"},
        .config = &cfg,
        .rule_compiler = rules_compiler.compiler(),
        .max_jobs = 2,
        .remote = .{
            .transport = server.transport(),
            .instance_name = "main",
            .download_outputs = .toplevel,
            .ci_mode = true,
        },
    });
    defer sum2.deinit();

    try std.testing.expectEqual(@as(usize, 3), sum2.stats.total_actions);
    try std.testing.expectEqual(@as(usize, 0), sum2.stats.executed);
    try std.testing.expectEqual(@as(usize, 3), sum2.stats.cache_hits);
    try std.testing.expectEqual(@as(usize, 3), server.remote_exec_count);
    try std.testing.expectEqual(@as(usize, 3), server.ac_hit_count);
    try std.testing.expectEqual(@as(usize, 1), sum2.remote_blobs_downloaded);

    const out2 = try repo_tmp.dir.readFileAlloc(io, "sindri-out/apps/c/c.final", gpa, .limited(4096));
    defer gpa.free(out2);
    try std.testing.expectEqualStrings("[A:libA]+[B:infraB]+[C:appC]", out2);

    executor_mod.cleanupSandboxDir(io, repo_tmp.dir, ".sindri");
    var sum3 = try pipeline.buildTarget(io, gpa, .{
        .workspace_root = repo_root,
        .target_labels = &.{"//apps/c:out"},
        .config = &cfg,
        .rule_compiler = rules_compiler.compiler(),
        .max_jobs = 2,
        .remote = .{
            .transport = server.transport(),
            .instance_name = "main",
            .download_outputs = .all,
            .ci_mode = true,
        },
    });
    defer sum3.deinit();

    try std.testing.expectEqual(@as(usize, 3), sum3.remote_blobs_downloaded);
    try std.testing.expectEqual(@as(usize, 3), server.batch_read_count);
    try std.testing.expectEqual(@as(usize, 0), server.downloaded_hashes.items.len);
    {
        var cas_check = try local_cas.LocalCas.init(io, gpa, repo_root);
        defer cas_check.deinit(io);
        try std.testing.expect(cas_check.contains(io, a_built_digest));
        try std.testing.expect(cas_check.contains(io, b_built_digest));
        try std.testing.expect(cas_check.contains(io, c_final_digest));
    }
}

test "top-level outputs of several roots are downloaded in one BatchReadBlobs call" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer repo_tmp.cleanup();
    const repo_root = try repo_tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(repo_root);
    try createThreeStepFixture(io, repo_tmp.dir);
    var rules_compiler: wat_fixture.TemplateCompiler = .{};

    var server_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer server_tmp.cleanup();
    const server_root = try server_tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(server_root);
    var server = try InProcessReapiServer.init(io, gpa, server_root);
    defer server.deinit();

    var cfg = BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();

    var sum = try pipeline.buildTarget(io, gpa, .{
        .workspace_root = repo_root,
        .target_labels = &.{ "//libs/ts/a:lib", "//infra/b:mod", "//apps/c:out" },
        .config = &cfg,
        .rule_compiler = rules_compiler.compiler(),
        .max_jobs = 2,
        .remote = .{
            .transport = server.transport(),
            .instance_name = "main",
            .download_outputs = .toplevel,
            .ci_mode = true,
        },
    });
    defer sum.deinit();

    try std.testing.expectEqual(@as(usize, 3), sum.remote_blobs_downloaded);
    try std.testing.expectEqual(@as(usize, 1), server.batch_read_count);
    try std.testing.expectEqual(@as(usize, 3), server.batch_read_hashes.items.len);
    try std.testing.expectEqual(@as(usize, 0), server.downloaded_hashes.items.len);

    for ([_][2][]const u8{
        .{ "sindri-out/libs/ts/a/a.built", "[A:libA]" },
        .{ "sindri-out/infra/b/b.built", "[A:libA]+[B:infraB]" },
        .{ "sindri-out/apps/c/c.final", "[A:libA]+[B:infraB]+[C:appC]" },
    }) |want| {
        const got = try repo_tmp.dir.readFileAlloc(io, want[0], gpa, .limited(4096));
        defer gpa.free(got);
        try std.testing.expectEqualStrings(want[1], got);
    }
}

test "a failed remote action reports its command, exit code and output fetched from the CAS" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer repo_tmp.cleanup();
    const repo_root = try repo_tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(repo_root);
    try repo_tmp.dir.writeFile(io, .{
        .sub_path = "WORKSPACE.kdl",
        .data =
        \\workspace "remote-failure-fixture"
        \\rules_dir "rules"
        \\
        ,
    });
    try wat_fixture.writeStubRules(io, repo_tmp.dir, "rules");
    try repo_tmp.dir.createDirPath(io, "apps/bad");
    try repo_tmp.dir.writeFile(io, .{ .sub_path = "apps/bad/in.txt", .data = "x" });
    try repo_tmp.dir.writeFile(io, .{
        .sub_path = "apps/bad/BUILD.kdl",
        .data =
        \\genrule "broken" {
        \\    srcs "in.txt"
        \\    outs "never.txt"
        \\    cmd "echo compiling; echo 'syntax error at line 7' >&2; exit 4"
        \\}
        \\
        ,
    });
    var rules_compiler: wat_fixture.TemplateCompiler = .{};

    var server_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer server_tmp.cleanup();
    const server_root = try server_tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(server_root);
    var server = try InProcessReapiServer.init(io, gpa, server_root);
    defer server.deinit();

    var cfg = BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    var diag = pipeline.Diagnostic.init(gpa);
    defer diag.deinit();

    try std.testing.expectError(error.ActionFailed, pipeline.buildTarget(io, gpa, .{
        .workspace_root = repo_root,
        .target_labels = &.{"//apps/bad:broken"},
        .config = &cfg,
        .rule_compiler = rules_compiler.compiler(),
        .max_jobs = 1,
        .diagnostic = &diag,
        .remote = .{
            .transport = server.transport(),
            .instance_name = "main",
            .ci_mode = true,
        },
    }));

    var printed: Io.Writer.Allocating = .init(gpa);
    defer printed.deinit();
    try failure_report.writeMessage(io, &printed.writer, diag.get().?);
    const report = printed.written();
    try std.testing.expect(std.mem.startsWith(u8, report, "action //apps/bad:broken#0 failed (exit code 4)\n"));
    try std.testing.expect(std.mem.find(u8, report, "  stderr:\n    syntax error at line 7\n") != null);
    try std.testing.expect(std.mem.find(u8, report, "  stdout:\n    compiling\n") != null);
    try std.testing.expectEqual(@as(usize, 2), server.downloaded_hashes.items.len);
}

test "the worker enforces the action's timeout and the report names the limit and the output so far" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer repo_tmp.cleanup();
    const repo_root = try repo_tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(repo_root);
    try repo_tmp.dir.writeFile(io, .{
        .sub_path = "WORKSPACE.kdl",
        .data =
        \\workspace "remote-timeout-fixture"
        \\rules_dir "rules"
        \\
        ,
    });
    try wat_fixture.writeStubRules(io, repo_tmp.dir, "rules");
    try repo_tmp.dir.createDirPath(io, "apps/slow");
    try repo_tmp.dir.writeFile(io, .{ .sub_path = "apps/slow/in.txt", .data = "x" });
    try repo_tmp.dir.writeFile(io, .{
        .sub_path = "apps/slow/BUILD.kdl",
        .data =
        \\genrule "hang" {
        \\    srcs "in.txt"
        \\    outs "never.txt"
        \\    cmd "echo started; sleep 30"
        \\    timeout "1s"
        \\}
        \\
        ,
    });
    var rules_compiler: wat_fixture.TemplateCompiler = .{};

    var server_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer server_tmp.cleanup();
    const server_root = try server_tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(server_root);
    var server = try InProcessReapiServer.init(io, gpa, server_root);
    defer server.deinit();

    var cfg = BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    var diag = pipeline.Diagnostic.init(gpa);
    defer diag.deinit();

    try std.testing.expectError(error.ActionFailed, pipeline.buildTarget(io, gpa, .{
        .workspace_root = repo_root,
        .target_labels = &.{"//apps/slow:hang"},
        .config = &cfg,
        .rule_compiler = rules_compiler.compiler(),
        .max_jobs = 1,
        .diagnostic = &diag,
        .remote = .{
            .transport = server.transport(),
            .instance_name = "main",
            .ci_mode = true,
        },
    }));

    var printed: Io.Writer.Allocating = .init(gpa);
    defer printed.deinit();
    try failure_report.writeMessage(io, &printed.writer, diag.get().?);
    const report = printed.written();
    try std.testing.expect(std.mem.startsWith(u8, report, "action //apps/slow:hang#0 failed (timed out after 1s on the remote worker)\n"));
    try std.testing.expect(std.mem.find(u8, report, "  stdout:\n    started\n") != null);
    try std.testing.expectEqual(@as(usize, 0), server.action_cache.count());
}

test "gated: live REAPI v2 cluster via SINDRI_REMOTE_EXECUTOR" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const endpoint = std.testing.environ.getPosix("SINDRI_REMOTE_EXECUTOR") orelse return error.SkipZigTest;
    if (endpoint.len == 0) return error.SkipZigTest;
    const instance_name = std.testing.environ.getPosix("SINDRI_REMOTE_INSTANCE_NAME") orelse "main";

    var repo_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer repo_tmp.cleanup();
    const repo_root = try repo_tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(repo_root);
    try createThreeStepFixture(io, repo_tmp.dir);
    var rules_compiler: wat_fixture.TemplateCompiler = .{};

    var cfg = BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();

    var sum1 = try pipeline.buildTarget(io, gpa, .{
        .workspace_root = repo_root,
        .target_labels = &.{"//apps/c:out"},
        .config = &cfg,
        .rule_compiler = rules_compiler.compiler(),
        .max_jobs = 2,
        .remote = .{
            .endpoint = endpoint,
            .instance_name = instance_name,
            .download_outputs = .toplevel,
            .ci_mode = true,
        },
    });
    defer sum1.deinit();

    try std.testing.expectEqual(@as(usize, 1), sum1.remote_blobs_downloaded);
    const out1 = try repo_tmp.dir.readFileAlloc(io, "sindri-out/apps/c/c.final", gpa, .limited(4096));
    defer gpa.free(out1);
    try std.testing.expectEqualStrings("[A:libA]+[B:infraB]+[C:appC]", out1);

    executor_mod.cleanupSandboxDir(io, repo_tmp.dir, ".sindri");
    executor_mod.cleanupSandboxDir(io, repo_tmp.dir, "sindri-out");

    var sum2 = try pipeline.buildTarget(io, gpa, .{
        .workspace_root = repo_root,
        .target_labels = &.{"//apps/c:out"},
        .config = &cfg,
        .rule_compiler = rules_compiler.compiler(),
        .max_jobs = 2,
        .remote = .{
            .endpoint = endpoint,
            .instance_name = instance_name,
            .download_outputs = .toplevel,
            .ci_mode = true,
        },
    });
    defer sum2.deinit();

    try std.testing.expectEqual(@as(usize, 0), sum2.stats.executed);
    try std.testing.expectEqual(@as(usize, 3), sum2.stats.cache_hits);
    try std.testing.expectEqual(@as(usize, 1), sum2.remote_blobs_downloaded);
}

const archive_mod = @import("../engine/archive.zig");
const externals_mod = @import("../engine/externals.zig");
const toolchains_mod = @import("../engine/toolchains.zig");
const profile_mod = @import("../engine/profile.zig");

const remote_probe_rule =
    "{\"depsets\":[{\"direct\":\x01\"src_artifact_ids\":\x02,\"generated\":[],\"transitive\":[]}," ++
    "{\"direct\":[],\"generated\":[\"pkg/out.txt\"],\"transitive\":[]}]," ++
    "\"actions\":[{\"argv\":[\"/bin/sh\",\"-c\",\"sindri-tc-probe \\\"$0\\\" && { [ -d _toolchains/probe ] && [ ! -L _toolchains/probe ] && echo grafted; echo \\\"$SINDRI_TOOLCHAIN_PROBE\\\"; } >> \\\"$0\\\"\",\"pkg/out.txt\"]," ++
    "\"env\":[{\"key\":\"PATH\",\"value\":\"/usr/bin:/bin\"}],\"input_depset\":0,\"outputs\":[\"pkg/out.txt\"],\"platform_properties\":[],\"toolchains\":[\"probe\"]}]," ++
    "\"run_spec\":null,\"providers\":[{\"name\":\"DefaultInfo\",\"fields\":[{\"key\":\"files\",\"value\":{\"type\":\"depset\",\"value\":1}}]}]}";

const remote_cd_probe_rule =
    "{\"depsets\":[{\"direct\":\x01\"src_artifact_ids\":\x02,\"generated\":[],\"transitive\":[]}," ++
    "{\"direct\":[],\"generated\":[\"pkg/out.txt\"],\"transitive\":[]}]," ++
    "\"actions\":[{\"argv\":[\"/bin/bash\",\"-c\",\"cd pkg && /usr/bin/env sindri-tc-probe out.txt && { case \\\"$SINDRI_TOOLCHAIN_PROBE\\\" in /*) echo absolute ;; esac; [ \\\"$SINDRI_TOOLCHAIN_PROBE\\\" = \\\"$OLDPWD/_toolchains/probe\\\" ] && echo in-exec-root; /usr/bin/env | grep -x 0_odd=kept; } >> out.txt\"],\"env\":[{\"key\":\"0_odd\",\"value\":\"kept\"},{\"key\":\"PATH\",\"value\":\"/usr/bin:/bin\"}],\"input_depset\":0,\"outputs\":[\"pkg/out.txt\"],\"platform_properties\":[],\"toolchains\":[\"probe\"]}]," ++
    "\"run_spec\":null,\"providers\":[{\"name\":\"DefaultInfo\",\"fields\":[{\"key\":\"files\",\"value\":{\"type\":\"depset\",\"value\":1}}]}]}";

const other_platform: toolchains_mod.Platform = if (std.mem.eql(u8, toolchains_mod.Platform.host.os, "linux") and
    std.mem.eql(u8, toolchains_mod.Platform.host.arch, "x86_64"))
    .{ .os = "linux", .arch = "aarch64" }
else
    .{ .os = "linux", .arch = "x86_64" };

const RemoteToolchainFixture = struct {
    repo: std.testing.TmpDir,
    root: [:0]u8,
    server_tmp: std.testing.TmpDir,
    server_root: [:0]u8,
    server: InProcessReapiServer,
    profile: profile_mod.Sink = .{},

    fn init(io: Io, gpa: Allocator) !*RemoteToolchainFixture {
        const self = try gpa.create(RemoteToolchainFixture);
        errdefer gpa.destroy(self);
        self.repo = std.testing.tmpDir(.{ .iterate = true });
        self.root = try self.repo.dir.realPathFileAlloc(io, ".", gpa);
        try wat_fixture.writeRuleProtocol(io, self.repo.dir, "rules");
        try self.repo.dir.writeFile(io, .{ .sub_path = "rules/remote_probe.zig", .data = wat_fixture.declared("\"DefaultInfo\"", remote_probe_rule) });
        try self.repo.dir.createDirPath(io, "pkg");
        try self.repo.dir.writeFile(io, .{ .sub_path = "pkg/BUILD.kdl", .data = "remote_probe \"x\" {\n    srcs\n}\n" });
        self.server_tmp = std.testing.tmpDir(.{ .iterate = true });
        self.server_root = try self.server_tmp.dir.realPathFileAlloc(io, ".", gpa);
        self.server = try InProcessReapiServer.init(io, gpa, self.server_root);
        self.profile = .{};
        return self;
    }

    fn deinit(self: *RemoteToolchainFixture, gpa: Allocator) void {
        const io = std.testing.io;
        self.server.deinit();
        gpa.free(self.server_root);
        self.server_tmp.cleanup();
        externals_mod.deleteTreeForce(io, self.repo.dir, ".sindri/" ++ toolchains_mod.store_dir);
        gpa.free(self.root);
        self.repo.cleanup();
        gpa.destroy(self);
    }

    fn seed(self: *RemoteToolchainFixture, io: Io, gpa: Allocator, comptime says: []const u8) ![64]u8 {
        const tgz = try archive_mod.buildArchive(gpa, .tar_gz, &.{.{
            .name = "probe-1/bin/sindri-tc-probe",
            .data = "#!/bin/sh\necho " ++ says ++ " > \"$1\"\n",
            .mode = 0o755,
        }});
        defer gpa.free(tgz);
        var cas = try local_cas.LocalCas.init(io, gpa, self.root);
        defer cas.deinit(io);
        return (try cas.putBytes(io, tgz)).toHex();
    }

    fn pin(self: *RemoteToolchainFixture, io: Io, gpa: Allocator, pins: []const struct { toolchains_mod.Platform, []const u8 }) !void {
        var src: std.ArrayList(u8) = .empty;
        defer src.deinit(gpa);
        try src.appendSlice(gpa, "workspace \"remote-toolchains\"\nrules_dir \"rules\"\ntoolchain \"probe\" version=\"1\" strip_components=1 {\n    path \"bin\"\n");
        for (pins) |p| try src.print(gpa, "    platform os=\"{s}\" arch=\"{s}\" url=\"http://127.0.0.1:1/probe.tgz\" sha256=\"{s}\"\n", .{ p[0].os, p[0].arch, p[1] });
        try src.appendSlice(gpa, "}\n");
        try self.repo.dir.writeFile(io, .{ .sub_path = "WORKSPACE.kdl", .data = src.items });
    }

    fn declare(self: *RemoteToolchainFixture, io: Io, gpa: Allocator, platforms: []const toolchains_mod.Platform) !void {
        const old = try self.repo.dir.readFileAlloc(io, "WORKSPACE.kdl", gpa, .limited(64 * 1024));
        defer gpa.free(old);
        var src: std.ArrayList(u8) = .empty;
        defer src.deinit(gpa);
        try src.appendSlice(gpa, old);
        try src.appendSlice(gpa, "execution {\n");
        for (platforms) |p| try src.print(gpa, "    platform os=\"{s}\" arch=\"{s}\"\n", .{ p.os, p.arch });
        try src.appendSlice(gpa, "}\n");
        try self.repo.dir.writeFile(io, .{ .sub_path = "WORKSPACE.kdl", .data = src.items });
    }

    fn build(self: *RemoteToolchainFixture, io: Io, gpa: Allocator, platform: ?toolchains_mod.Platform, diag: ?*pipeline.Diagnostic) !pipeline.BuildSummary {
        return self.buildFor(io, gpa, .{ .os = "linux", .arch = "x86_64" }, platform, diag);
    }

    fn buildFor(self: *RemoteToolchainFixture, io: Io, gpa: Allocator, target: toolchains_mod.Platform, platform: ?toolchains_mod.Platform, diag: ?*pipeline.Diagnostic) !pipeline.BuildSummary {
        var cfg = BuildConfig.init(gpa, target.os, target.arch);
        defer cfg.deinit();
        var compiler: wat_fixture.TemplateCompiler = .{};
        return pipeline.buildTarget(io, gpa, .{
            .workspace_root = self.root,
            .target_labels = &.{"//pkg:x"},
            .config = &cfg,
            .rule_compiler = compiler.compiler(),
            .diagnostic = diag,
            .profile = self.profile,
            .remote = .{
                .transport = self.server.transport(),
                .instance_name = "main",
                .ci_mode = true,
                .platform = platform,
            },
        });
    }

    fn output(self: *RemoteToolchainFixture, io: Io, gpa: Allocator) ![]u8 {
        return self.repo.dir.readFileAlloc(io, "sindri-out/pkg/out.txt", gpa, .limited(4096));
    }
};

test "a remote action runs its toolchain from the grafted _toolchains input tree" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const fx = try RemoteToolchainFixture.init(io, gpa);
    defer fx.deinit(gpa);
    const hex = try fx.seed(io, gpa, "remote-pinned");
    try fx.pin(io, gpa, &.{.{ toolchains_mod.Platform.host, &hex }});

    var first = try fx.build(io, gpa, toolchains_mod.Platform.host, null);
    defer first.deinit();
    try std.testing.expectEqual(@as(usize, 1), first.stats.executed);
    try std.testing.expectEqual(@as(usize, 1), fx.server.remote_exec_count);
    const out = try fx.output(io, gpa);
    defer gpa.free(out);
    const want = try std.fmt.allocPrint(gpa, "remote-pinned\ngrafted\n{s}/worker-1/_toolchains/probe\n", .{fx.server_root});
    defer gpa.free(want);
    try std.testing.expectEqualStrings(want, out);

    var second = try fx.build(io, gpa, toolchains_mod.Platform.host, null);
    defer second.deinit();
    try std.testing.expectEqual(@as(usize, 0), second.stats.executed);
    try std.testing.expectEqual(@as(usize, 1), second.stats.cache_hits);
    try std.testing.expectEqual(@as(usize, 1), fx.server.remote_exec_count);
}

test "a remote action that changes directory still finds its toolchain on PATH" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const fx = try RemoteToolchainFixture.init(io, gpa);
    defer fx.deinit(gpa);
    try fx.repo.dir.writeFile(io, .{ .sub_path = "rules/remote_probe.zig", .data = wat_fixture.declared("\"DefaultInfo\"", remote_cd_probe_rule) });
    const hex = try fx.seed(io, gpa, "from-pkg");
    try fx.pin(io, gpa, &.{.{ toolchains_mod.Platform.host, &hex }});

    var first = try fx.build(io, gpa, toolchains_mod.Platform.host, null);
    defer first.deinit();
    try std.testing.expectEqual(@as(usize, 1), first.stats.executed);
    const out = try fx.output(io, gpa);
    defer gpa.free(out);
    try std.testing.expectEqualStrings("from-pkg\nabsolute\nin-exec-root\n0_odd=kept\n", out);

    var it = fx.server.blobs.valueIterator();
    while (it.next()) |blob| {
        try std.testing.expect(std.mem.find(u8, blob.*, fx.root) == null);
        try std.testing.expect(std.mem.find(u8, blob.*, fx.server_root) == null);
    }
}

test "a remote toolchain request without --remote-platform fails at analysis" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const fx = try RemoteToolchainFixture.init(io, gpa);
    defer fx.deinit(gpa);
    const hex = try fx.seed(io, gpa, "never");
    try fx.pin(io, gpa, &.{.{ toolchains_mod.Platform.host, &hex }});

    var diag = pipeline.Diagnostic.init(gpa);
    defer diag.deinit();
    try std.testing.expectError(error.ToolchainUnavailableForPlatform, fx.build(io, gpa, null, &diag));
    const msg = diag.get().?;
    try std.testing.expect(std.mem.find(u8, msg, "--remote-platform") != null);
    try std.testing.expect(std.mem.find(u8, msg, "'probe'") != null);
    try std.testing.expect(std.mem.find(u8, msg, "//pkg:x") != null);
    try std.testing.expectEqual(@as(usize, 0), fx.server.remote_exec_count);
    try std.testing.expectError(error.FileNotFound, fx.repo.dir.statFile(io, ".sindri/" ++ toolchains_mod.store_dir, .{}));
}

const remote_rule_scripts_rule =
    "{\"depsets\":[{\"direct\":\x01\"src_artifact_ids\":\x02,\"generated\":[],\"transitive\":[]}," ++
    "{\"direct\":[],\"generated\":[\"pkg/out.txt\"],\"transitive\":[]}]," ++
    "\"actions\":[{\"argv\":[\"/bin/sh\",\"-c\",\"cat \\\"$SINDRI_TOOLCHAIN_RULE_SCRIPTS/data.txt\\\" > pkg/out.txt && { [ -d _toolchains/rule_scripts ] && [ ! -L _toolchains/rule_scripts ] && echo grafted; } >> pkg/out.txt\"]," ++
    "\"env\":[{\"key\":\"PATH\",\"value\":\"/usr/bin:/bin\"}],\"input_depset\":0,\"outputs\":[\"pkg/out.txt\"],\"platform_properties\":[],\"toolchains\":[\"rule_scripts\"]}]," ++
    "\"run_spec\":null,\"providers\":[{\"name\":\"DefaultInfo\",\"fields\":[{\"key\":\"files\",\"value\":{\"type\":\"depset\",\"value\":1}}]}]}";

test "a remote action reads rule_scripts from the grafted input tree, on any remote platform" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const fx = try RemoteToolchainFixture.init(io, gpa);
    defer fx.deinit(gpa);
    try fx.repo.dir.writeFile(io, .{ .sub_path = "rules/remote_probe.zig", .data = wat_fixture.declared("\"DefaultInfo\"", remote_rule_scripts_rule) });
    try fx.repo.dir.writeFile(io, .{ .sub_path = "WORKSPACE.kdl", .data = "workspace \"remote-rule-scripts\"\nrules_dir \"rules\"\n" });
    try fx.repo.dir.createDirPath(io, "rules/scripts");
    try fx.repo.dir.writeFile(io, .{ .sub_path = "rules/scripts/data.txt", .data = "from-rules-root\n" });

    var first = try fx.build(io, gpa, null, null);
    defer first.deinit();
    try std.testing.expectEqual(@as(usize, 1), first.stats.executed);
    try std.testing.expectEqual(@as(usize, 1), fx.server.remote_exec_count);
    const out = try fx.output(io, gpa);
    defer gpa.free(out);
    try std.testing.expectEqualStrings("from-rules-root\ngrafted\n", out);

    var second = try fx.build(io, gpa, null, null);
    defer second.deinit();
    try std.testing.expectEqual(@as(usize, 0), second.stats.executed);
    try std.testing.expectEqual(@as(usize, 1), fx.server.remote_exec_count);

    try fx.repo.dir.writeFile(io, .{ .sub_path = "rules/scripts/data.txt", .data = "edited\n" });
    var third = try fx.build(io, gpa, null, null);
    defer third.deinit();
    try std.testing.expectEqual(@as(usize, 1), third.stats.executed);
    const edited = try fx.output(io, gpa);
    defer gpa.free(edited);
    try std.testing.expectEqualStrings("edited\ngrafted\n", edited);
}

test "a remote platform other than the host uses its own toolchain pin and action key, never the host's" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const fx = try RemoteToolchainFixture.init(io, gpa);
    defer fx.deinit(gpa);
    var plat_buf: [64]u8 = undefined;
    const other_name = try std.fmt.bufPrint(&plat_buf, "{s}-{s}", .{ other_platform.os, other_platform.arch });

    const host_hex = try fx.seed(io, gpa, "host-tool");
    try fx.pin(io, gpa, &.{.{ toolchains_mod.Platform.host, &host_hex }});
    var diag = pipeline.Diagnostic.init(gpa);
    defer diag.deinit();
    try std.testing.expectError(error.ToolchainUnavailableForPlatform, fx.build(io, gpa, other_platform, &diag));
    try std.testing.expect(std.mem.find(u8, diag.get().?, other_name) != null);
    try std.testing.expectEqual(@as(usize, 0), fx.server.remote_exec_count);

    const other_hex = try fx.seed(io, gpa, "other-tool");
    try fx.pin(io, gpa, &.{ .{ toolchains_mod.Platform.host, &host_hex }, .{ other_platform, &other_hex } });
    var other = try fx.build(io, gpa, other_platform, null);
    defer other.deinit();
    try std.testing.expectEqual(@as(usize, 1), other.stats.executed);
    const out_other = try fx.output(io, gpa);
    defer gpa.free(out_other);
    try std.testing.expect(std.mem.startsWith(u8, out_other, "other-tool\n"));

    var host = try fx.build(io, gpa, toolchains_mod.Platform.host, null);
    defer host.deinit();
    try std.testing.expectEqual(@as(usize, 1), host.stats.executed);
    try std.testing.expectEqual(@as(usize, 0), host.stats.cache_hits);
    try std.testing.expectEqual(@as(usize, 2), fx.server.remote_exec_count);
    try std.testing.expectEqual(@as(u32, 2), fx.server.action_cache.count());
    const out_host = try fx.output(io, gpa);
    defer gpa.free(out_host);
    try std.testing.expect(std.mem.startsWith(u8, out_host, "host-tool\n"));
}

test "toolchains resolve for the execution platform chosen from the execution block" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const fx = try RemoteToolchainFixture.init(io, gpa);
    defer fx.deinit(gpa);
    const host = toolchains_mod.Platform.host;
    const host_hex = try fx.seed(io, gpa, "host-tool");
    const other_hex = try fx.seed(io, gpa, "other-tool");
    try fx.pin(io, gpa, &.{ .{ host, &host_hex }, .{ other_platform, &other_hex } });
    try fx.declare(io, gpa, &.{ other_platform, host });

    var on_target = try fx.buildFor(io, gpa, host, null, null);
    defer on_target.deinit();
    const out_target = try fx.output(io, gpa);
    defer gpa.free(out_target);
    try std.testing.expect(std.mem.startsWith(u8, out_target, "host-tool\n"));

    var profile_json: Io.Writer.Allocating = .init(gpa);
    defer profile_json.deinit();
    fx.profile = .{ .json = &profile_json.writer };
    var first = try fx.buildFor(io, gpa, .{ .os = "plan9", .arch = "mips" }, null, null);
    defer first.deinit();
    fx.profile = .{};
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, profile_json.written(), .{});
    defer parsed.deinit();
    const reported = parsed.value.object.get("execution_platform").?.object;
    try std.testing.expectEqualStrings(other_platform.os, reported.get("os").?.string);
    try std.testing.expectEqualStrings(other_platform.arch, reported.get("arch").?.string);
    try std.testing.expectEqual(@as(usize, 1), first.stats.executed);
    const out_first = try fx.output(io, gpa);
    defer gpa.free(out_first);
    try std.testing.expect(std.mem.startsWith(u8, out_first, "other-tool\n"));
    try std.testing.expectEqual(@as(usize, 2), fx.server.remote_exec_count);

    var restricted = try fx.buildFor(io, gpa, host, other_platform, null);
    defer restricted.deinit();
    try std.testing.expectEqual(@as(usize, 1), restricted.stats.cache_hits);
    const out_restricted = try fx.output(io, gpa);
    defer gpa.free(out_restricted);
    try std.testing.expect(std.mem.startsWith(u8, out_restricted, "other-tool\n"));

    var diag = pipeline.Diagnostic.init(gpa);
    defer diag.deinit();
    try std.testing.expectError(error.RemotePlatformNotOffered, fx.buildFor(io, gpa, host, .{ .os = "linux", .arch = "riscv64" }, &diag));
    try std.testing.expect(std.mem.find(u8, diag.get().?, "--remote-platform=linux-riscv64") != null);
    try std.testing.expectEqual(@as(usize, 2), fx.server.remote_exec_count);
}

fn propertiesRule(comptime props: []const u8) []const u8 {
    return "{\"depsets\":[{\"direct\":\x01\"src_artifact_ids\":\x02,\"generated\":[],\"transitive\":[]}," ++
        "{\"direct\":[],\"generated\":[\"pkg/out.txt\"],\"transitive\":[]}]," ++
        "\"actions\":[{\"argv\":[\"/bin/sh\",\"-c\",\"echo ok > pkg/out.txt\"],\"env\":[{\"key\":\"PATH\",\"value\":\"/usr/bin:/bin\"}]," ++
        "\"input_depset\":0,\"outputs\":[\"pkg/out.txt\"],\"platform_properties\":[" ++ props ++ "]}]," ++
        "\"run_spec\":null,\"providers\":[{\"name\":\"DefaultInfo\",\"fields\":[{\"key\":\"files\",\"value\":{\"type\":\"depset\",\"value\":1}}]}]}";
}

test "a remote action is sent the chosen platform's properties, and a conflicting one fails at analysis" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const fx = try RemoteToolchainFixture.init(io, gpa);
    defer fx.deinit(gpa);
    try fx.repo.dir.writeFile(io, .{ .sub_path = "rules/remote_probe.zig", .data = wat_fixture.declared("\"DefaultInfo\"", propertiesRule("{\"key\":\"requires-network\",\"value\":\"true\"}")) });
    try fx.repo.dir.writeFile(io, .{ .sub_path = "WORKSPACE.kdl", .data =
        \\workspace "remote-properties"
        \\rules_dir "rules"
        \\execution {
        \\    platform os="linux" arch="x86_64" {
        \\        property "OSFamily" "linux"
        \\        property "ISA" "isa-probe"
        \\    }
        \\}
        \\
    });

    var sent = try fx.build(io, gpa, null, null);
    defer sent.deinit();
    try std.testing.expectEqual(@as(usize, 1), fx.server.remote_exec_count);
    var carrying: usize = 0;
    var it = fx.server.blobs.valueIterator();
    while (it.next()) |blob| {
        if (std.mem.find(u8, blob.*, "isa-probe") == null) continue;
        carrying += 1;
        try std.testing.expect(std.mem.find(u8, blob.*, "OSFamily") != null);
        try std.testing.expect(std.mem.find(u8, blob.*, "requires-network") != null);
    }
    try std.testing.expectEqual(@as(usize, 2), carrying);

    try fx.repo.dir.writeFile(io, .{ .sub_path = "rules/remote_probe.zig", .data = wat_fixture.declared("\"DefaultInfo\"", propertiesRule("{\"key\":\"ISA\",\"value\":\"other\"}")) });
    var diag = pipeline.Diagnostic.init(gpa);
    defer diag.deinit();
    try std.testing.expectError(error.PlatformPropertyConflict, fx.build(io, gpa, null, &diag));
    const msg = diag.get().?;
    try std.testing.expect(std.mem.find(u8, msg, "//pkg:x") != null);
    try std.testing.expect(std.mem.find(u8, msg, "\"ISA\"") != null);
    try std.testing.expectEqual(@as(usize, 1), fx.server.remote_exec_count);
}

test "a toolchain not pinned for the chosen platform fails, never falling through to the next offered" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const fx = try RemoteToolchainFixture.init(io, gpa);
    defer fx.deinit(gpa);
    const host = toolchains_mod.Platform.host;
    const host_hex = try fx.seed(io, gpa, "host-tool");
    try fx.pin(io, gpa, &.{.{ host, &host_hex }});
    try fx.declare(io, gpa, &.{ other_platform, host });

    var plat_buf: [64]u8 = undefined;
    const other_name = try std.fmt.bufPrint(&plat_buf, "{s}-{s}", .{ other_platform.os, other_platform.arch });
    var diag = pipeline.Diagnostic.init(gpa);
    defer diag.deinit();
    try std.testing.expectError(error.ToolchainUnavailableForPlatform, fx.buildFor(io, gpa, .{ .os = "plan9", .arch = "mips" }, null, &diag));
    try std.testing.expect(std.mem.find(u8, diag.get().?, other_name) != null);
    try std.testing.expectEqual(@as(usize, 0), fx.server.remote_exec_count);
}
