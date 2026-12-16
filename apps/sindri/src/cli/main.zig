const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const sindri = @import("sindri");

const Command = enum {
    query,
    build,
    run,
    check,
    @"test",
    sync,
};

const OutputFormat = enum {
    label,
    json,
    graph,
    dot,
};

const CliArgs = struct {
    command: Command,
    patterns: []const []const u8,
    excludes: []const []const u8 = &.{},
    tag_filters: []const []const u8 = &.{},
    kinds: []const []const u8 = &.{},
    providers: []const []const u8 = &.{},
    affected: ?sindri.selection.AffectedRequest = null,
    allow_empty: bool = false,
    output: OutputFormat = .label,
    os: []const u8,
    arch: []const u8,
    features: []const []const u8,
    cwd: ?[]const u8 = null,
    rules_dir: ?[]const u8 = null,
    jobs: ?usize = null,
    keep_going: bool = false,
    flaky_attempts: ?u32 = null,
    always_run: bool = false,
    skip_incompatible: bool = false,
    dry_run: bool = false,
    remote_executor: ?[]const u8 = null,
    remote_instance_name: []const u8 = "",
    remote_platform: ?sindri.toolchains.Platform = null,
    download_outputs: sindri.pipeline.DownloadOutputs = .toplevel,
    ci_mode: bool = false,
    remote_cache: ?[]const u8 = null,
    no_remote_cache_upload: bool = false,
    no_action_output: bool = false,
    no_progress: bool = false,
    remote_cache_wire: ?sindri.remote.grpc.Wire = null,
    remote_cache_max_upload: ?u64 = null,
    trace_path: ?[]const u8 = null,
    build_event_path: ?[]const u8 = null,
    check: bool = false,
    strict: bool = false,
    all_rules: bool = false,
    list_rules: bool = false,
    run_args: []const []const u8,

    pub fn deinit(self: *CliArgs, allocator: Allocator) void {
        allocator.free(self.patterns);
        allocator.free(self.excludes);
        allocator.free(self.tag_filters);
        allocator.free(self.kinds);
        allocator.free(self.providers);
        allocator.free(self.features);
        allocator.free(self.run_args);
        self.* = undefined;
    }
};

const ArgProblem = struct {
    arg: []const u8 = "",
    next: ?[]const u8 = null,

    fn at(argv: []const []const u8, i: usize) ArgProblem {
        return .{ .arg = argv[i], .next = if (i + 1 < argv.len) argv[i + 1] else null };
    }
};

fn parseArgs(allocator: Allocator, argv: []const []const u8) !CliArgs {
    var problem: ArgProblem = .{};
    return parseArgsReporting(allocator, argv, &problem);
}

fn parseArgsReporting(allocator: Allocator, argv: []const []const u8, problem: *ArgProblem) !CliArgs {
    if (argv.len < 2) return error.MissingCommand;
    problem.* = .at(argv, 1);
    const cmd: Command = if (std.mem.eql(u8, argv[1], "query"))
        .query
    else if (std.mem.eql(u8, argv[1], "build"))
        .build
    else if (std.mem.eql(u8, argv[1], "run"))
        .run
    else if (std.mem.eql(u8, argv[1], "test"))
        .@"test"
    else if (std.mem.eql(u8, argv[1], "check"))
        .check
    else if (std.mem.eql(u8, argv[1], "sync"))
        .sync
    else
        return error.UnknownCommand;

    var os: []const u8 = @tagName(builtin.os.tag);
    var arch: []const u8 = @tagName(builtin.cpu.arch);
    var cwd: ?[]const u8 = null;
    var rules_dir: ?[]const u8 = null;
    var jobs: ?usize = null;
    var keep_going = false;
    var skip_incompatible = false;
    var dry_run = false;
    var flaky_attempts: ?u32 = null;
    var always_run = false;
    var remote_executor: ?[]const u8 = null;
    var remote_instance_name: []const u8 = "";
    var remote_platform: ?sindri.toolchains.Platform = null;
    var download_outputs: sindri.pipeline.DownloadOutputs = .toplevel;
    var ci_mode: bool = false;
    var remote_cache: ?[]const u8 = null;
    var no_remote_cache_upload = false;
    var no_action_output = false;
    var no_progress = false;
    var remote_cache_wire: ?sindri.remote.grpc.Wire = null;
    var remote_cache_max_upload: ?u64 = null;
    var trace_path: ?[]const u8 = null;
    var build_event_path: ?[]const u8 = null;
    var allow_empty: bool = false;
    var check = false;
    var strict = false;
    var all_rules = false;
    var list_rules = false;
    var output: OutputFormat = .label;
    var affected: ?sindri.selection.AffectedRequest = null;
    var patterns: std.ArrayList([]const u8) = .empty;
    errdefer patterns.deinit(allocator);
    var excludes: std.ArrayList([]const u8) = .empty;
    errdefer excludes.deinit(allocator);
    var tag_filters: std.ArrayList([]const u8) = .empty;
    errdefer tag_filters.deinit(allocator);
    var kinds: std.ArrayList([]const u8) = .empty;
    errdefer kinds.deinit(allocator);
    var providers: std.ArrayList([]const u8) = .empty;
    errdefer providers.deinit(allocator);
    var features: std.ArrayList([]const u8) = .empty;
    errdefer features.deinit(allocator);
    var run_args: std.ArrayList([]const u8) = .empty;
    errdefer run_args.deinit(allocator);

    var i: usize = 2;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        problem.* = .at(argv, i);
        if (std.mem.eql(u8, arg, "--")) {
            if (cmd != .run and cmd != .@"test") return error.UnknownFlag;
            try run_args.appendSlice(allocator, argv[i + 1 ..]);
            break;
        } else if (matchFlagValue(arg, "--os", argv, &i)) |v| {
            os = v orelse return error.MissingFlagValue;
        } else if (matchFlagValue(arg, "--arch", argv, &i)) |v| {
            arch = v orelse return error.MissingFlagValue;
        } else if (matchFlagValue(arg, "--feature", argv, &i)) |v| {
            try features.append(allocator, v orelse return error.MissingFlagValue);
        } else if (matchFlagValue(arg, "--cwd", argv, &i)) |v| {
            cwd = v orelse return error.MissingFlagValue;
        } else if (matchFlagValue(arg, "--rules-dir", argv, &i)) |v| {
            rules_dir = v orelse return error.MissingFlagValue;
            if (rules_dir.?.len == 0) return error.InvalidFlagValue;
        } else if (matchFlagValue(arg, "--tags", argv, &i)) |v| {
            if (cmd == .sync) return error.UnknownFlag;
            const val = v orelse return error.MissingFlagValue;
            if (val.len == 0) return error.InvalidFlagValue;
            try tag_filters.append(allocator, val);
        } else if (matchFlagValue(arg, "--kind", argv, &i)) |v| {
            if (cmd == .sync) return error.UnknownFlag;
            const val = v orelse return error.MissingFlagValue;
            if (val.len == 0) return error.InvalidFlagValue;
            try kinds.append(allocator, val);
        } else if (matchFlagValue(arg, "--provides", argv, &i)) |v| {
            if (cmd == .sync) return error.UnknownFlag;
            const val = v orelse return error.MissingFlagValue;
            if (val.len == 0) return error.InvalidFlagValue;
            try providers.append(allocator, val);
        } else if (matchFlagValue(arg, "--exclude", argv, &i)) |v| {
            const val = v orelse return error.MissingFlagValue;
            if (val.len == 0) return error.InvalidFlagValue;
            try excludes.append(allocator, val);
        } else if (std.mem.eql(u8, arg, "--affected")) {
            if (cmd == .sync) return error.UnknownFlag;
            affected = .{};
        } else if (std.mem.startsWith(u8, arg, "--affected=")) {
            if (cmd == .sync) return error.UnknownFlag;
            const val = arg["--affected=".len..];
            if (val.len == 0) return error.InvalidFlagValue;
            affected = .{ .base_ref = val };
        } else if (std.mem.eql(u8, arg, "--check")) {
            if (cmd != .sync) return error.UnknownFlag;
            check = true;
        } else if (std.mem.eql(u8, arg, "--strict")) {
            if (cmd != .sync) return error.UnknownFlag;
            strict = true;
        } else if (std.mem.eql(u8, arg, "--all-rules")) {
            if (cmd != .build) return error.UnknownFlag;
            all_rules = true;
        } else if (std.mem.eql(u8, arg, "--rules")) {
            if (cmd != .query) return error.UnknownFlag;
            list_rules = true;
        } else if (std.mem.eql(u8, arg, "--allow-empty")) {
            if (cmd == .sync) return error.UnknownFlag;
            allow_empty = true;
        } else if (matchFlagValue(arg, "--output", argv, &i)) |v| {
            if (cmd != .query) return error.UnknownFlag;
            const val = v orelse return error.MissingFlagValue;
            output = std.meta.stringToEnum(OutputFormat, val) orelse return error.InvalidFlagValue;
        } else if (matchFlagValue(arg, "--remote-executor", argv, &i)) |v| {
            if (cmd == .query or cmd == .sync) return error.UnknownFlag;
            const val = v orelse return error.MissingFlagValue;
            if (val.len == 0) return error.InvalidFlagValue;
            remote_executor = val;
        } else if (matchFlagValue(arg, "--remote-cache", argv, &i)) |v| {
            if (cmd == .query) return error.UnknownFlag;
            const val = v orelse return error.MissingFlagValue;
            if (val.len == 0) return error.InvalidFlagValue;
            remote_cache = val;
        } else if (std.mem.eql(u8, arg, "--no-remote-cache-upload")) {
            if (cmd == .query) return error.UnknownFlag;
            no_remote_cache_upload = true;
        } else if (std.mem.eql(u8, arg, "--no-progress")) {
            no_progress = true;
        } else if (std.mem.eql(u8, arg, "--no-action-output")) {
            if (cmd == .query or cmd == .sync) return error.UnknownFlag;
            no_action_output = true;
        } else if (matchFlagValue(arg, "--remote-cache-transport", argv, &i)) |v| {
            if (cmd == .query) return error.UnknownFlag;
            const val = v orelse return error.MissingFlagValue;
            remote_cache_wire = parseWire(val) orelse return error.InvalidFlagValue;
        } else if (matchFlagValue(arg, "--remote-cache-max-upload", argv, &i)) |v| {
            if (cmd == .query) return error.UnknownFlag;
            const val = v orelse return error.MissingFlagValue;
            remote_cache_max_upload = parseByteSize(val) orelse return error.InvalidFlagValue;
        } else if (matchFlagValue(arg, "--remote-instance-name", argv, &i)) |v| {
            if (cmd == .query) return error.UnknownFlag;
            remote_instance_name = v orelse return error.MissingFlagValue;
        } else if (matchFlagValue(arg, "--remote-platform", argv, &i)) |v| {
            if (cmd == .query or cmd == .sync) return error.UnknownFlag;
            const val = v orelse return error.MissingFlagValue;
            remote_platform = sindri.toolchains.Platform.parse(val) orelse return error.InvalidFlagValue;
        } else if (matchFlagValue(arg, "--download-outputs", argv, &i)) |v| {
            if (cmd == .query or cmd == .sync) return error.UnknownFlag;
            const val = v orelse return error.MissingFlagValue;
            download_outputs = std.meta.stringToEnum(sindri.pipeline.DownloadOutputs, val) orelse return error.InvalidFlagValue;
        } else if (matchFlagValue(arg, "--trace", argv, &i)) |v| {
            const path = v orelse return error.MissingFlagValue;
            if (path.len == 0) return error.InvalidFlagValue;
            trace_path = path;
        } else if (matchFlagValue(arg, "--build-event-file", argv, &i)) |v| {
            const path = v orelse return error.MissingFlagValue;
            if (path.len == 0) return error.InvalidFlagValue;
            build_event_path = path;
        } else if (std.mem.eql(u8, arg, "--ci")) {
            if (cmd == .query or cmd == .sync) return error.UnknownFlag;
            ci_mode = true;
        } else if (std.mem.eql(u8, arg, "-j") or std.mem.eql(u8, arg, "--jobs")) {
            if (cmd == .query) return error.UnknownFlag;
            i += 1;
            if (i >= argv.len) return error.MissingFlagValue;
            const parsed_j = std.fmt.parseInt(usize, argv[i], 10) catch return error.InvalidFlagValue;
            if (parsed_j == 0) return error.InvalidFlagValue;
            jobs = parsed_j;
        } else if (std.mem.eql(u8, arg, "--dry-run")) {
            if (cmd != .run) return error.UnknownFlag;
            dry_run = true;
        } else if (std.mem.eql(u8, arg, "-k") or std.mem.eql(u8, arg, "--keep-going")) {
            if (cmd == .query or cmd == .sync) return error.UnknownFlag;
            keep_going = true;
        } else if (std.mem.eql(u8, arg, "--skip-incompatible")) {
            if (cmd == .query or cmd == .sync) return error.UnknownFlag;
            skip_incompatible = true;
        } else if (std.mem.eql(u8, arg, "--always-run")) {
            if (cmd != .@"test") return error.UnknownFlag;
            always_run = true;
        } else if (matchFlagValue(arg, "--flaky-attempts", argv, &i)) |v| {
            if (cmd != .@"test") return error.UnknownFlag;
            const val = v orelse return error.MissingFlagValue;
            flaky_attempts = sindri.attempts.parse(val) catch return error.InvalidFlagValue;
        } else if (std.mem.startsWith(u8, arg, "--jobs=") or parseShortJobs(arg) != null) {
            if (cmd == .query) return error.UnknownFlag;
            const value = parseShortJobs(arg) orelse arg["--jobs=".len..];
            const parsed_j = std.fmt.parseInt(usize, value, 10) catch return error.InvalidFlagValue;
            if (parsed_j == 0) return error.InvalidFlagValue;
            jobs = parsed_j;
        } else if (std.mem.startsWith(u8, arg, "--")) {
            return error.UnknownFlag;
        } else if (isExclusionPattern(arg)) {
            try patterns.append(allocator, arg);
        } else if (cmd == .query and std.mem.eql(u8, arg, "-")) {
            try patterns.append(allocator, arg);
        } else if (isBareDashWord(arg)) {
            return error.BareDashWord;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return error.UnknownFlag;
        } else {
            try patterns.append(allocator, arg);
        }
    }

    problem.* = .{};
    const has_filter = tag_filters.items.len > 0 or kinds.items.len > 0 or providers.items.len > 0 or affected != null;
    var has_include = false;
    for (patterns.items) |p| {
        if (!std.mem.startsWith(u8, p, "-")) has_include = true;
    }
    if (list_rules and (patterns.items.len > 0 or has_filter or output == .graph or output == .dot)) return error.RulesListingTakesNoSelector;
    if (!has_include and !has_filter and cmd != .sync and !all_rules and !list_rules) return error.MissingTarget;
    if (remote_executor != null and remote_cache != null) return error.ConflictingRemoteFlags;

    const owned_patterns = try patterns.toOwnedSlice(allocator);
    errdefer allocator.free(owned_patterns);
    const owned_excludes = try excludes.toOwnedSlice(allocator);
    errdefer allocator.free(owned_excludes);
    const owned_tag_filters = try tag_filters.toOwnedSlice(allocator);
    errdefer allocator.free(owned_tag_filters);
    const owned_kinds = try kinds.toOwnedSlice(allocator);
    errdefer allocator.free(owned_kinds);
    const owned_providers = try providers.toOwnedSlice(allocator);
    errdefer allocator.free(owned_providers);
    const owned_features = try features.toOwnedSlice(allocator);
    errdefer allocator.free(owned_features);
    return .{
        .command = cmd,
        .patterns = owned_patterns,
        .excludes = owned_excludes,
        .tag_filters = owned_tag_filters,
        .kinds = owned_kinds,
        .providers = owned_providers,
        .affected = affected,
        .allow_empty = allow_empty,
        .output = output,
        .os = os,
        .arch = arch,
        .features = owned_features,
        .cwd = cwd,
        .rules_dir = rules_dir,
        .jobs = jobs,
        .keep_going = keep_going,
        .skip_incompatible = skip_incompatible,
        .dry_run = dry_run,
        .flaky_attempts = flaky_attempts,
        .always_run = always_run,
        .remote_executor = remote_executor,
        .remote_instance_name = remote_instance_name,
        .remote_platform = remote_platform,
        .download_outputs = download_outputs,
        .ci_mode = ci_mode,
        .remote_cache = remote_cache,
        .no_remote_cache_upload = no_remote_cache_upload,
        .no_action_output = no_action_output,
        .no_progress = no_progress,
        .remote_cache_wire = remote_cache_wire,
        .remote_cache_max_upload = remote_cache_max_upload,
        .trace_path = trace_path,
        .build_event_path = build_event_path,
        .check = check,
        .strict = strict,
        .all_rules = all_rules,
        .list_rules = list_rules,
        .run_args = try run_args.toOwnedSlice(allocator),
    };
}

fn isExclusionPattern(arg: []const u8) bool {
    if (arg.len < 3 or arg[0] != '-') return false;
    const body = arg[1..];
    const c = body[0];
    if (!(c == '/' or c == ':' or c == '*' or c == '.' or c == '_' or std.ascii.isAlphanumeric(c))) return false;
    if (std.mem.eql(u8, body, "...")) return true;
    for (body) |ch| {
        if (ch == '/' or ch == ':' or ch == '*') return true;
        if (ch == '=') return false;
    }
    return false;
}

fn isBareDashWord(arg: []const u8) bool {
    if (arg.len < 3 or arg[0] != '-') return false;
    const c = arg[1];
    if (!(c == '.' or c == '_' or std.ascii.isAlphanumeric(c))) return false;
    for (arg[1..]) |ch| if (ch == '=' or ch == '/' or ch == ':' or ch == '*') return false;
    return true;
}

fn parseShortJobs(arg: []const u8) ?[]const u8 {
    if (arg.len < 3 or !std.mem.startsWith(u8, arg, "-j")) return null;
    const value = arg[2..];
    for (value) |ch| if (!std.ascii.isDigit(ch)) return null;
    return value;
}

fn parseWire(value: []const u8) ?sindri.remote.grpc.Wire {
    if (std.mem.eql(u8, value, "grpc")) return .grpc;
    if (std.mem.eql(u8, value, "grpc-web")) return .grpc_web;
    return null;
}

fn parseByteSize(value: []const u8) ?u64 {
    if (value.len == 0) return null;
    const shift: u6 = switch (value[value.len - 1]) {
        'K', 'k' => 10,
        'M', 'm' => 20,
        'G', 'g' => 30,
        else => 0,
    };
    const digits = if (shift == 0) value else value[0 .. value.len - 1];
    const n = std.fmt.parseInt(u64, digits, 10) catch return null;
    return std.math.shlExact(u64, n, shift) catch null;
}

fn matchFlagValue(
    arg: []const u8,
    flag_name: []const u8,
    argv: []const []const u8,
    idx: *usize,
) ??[]const u8 {
    if (std.mem.eql(u8, arg, flag_name)) {
        idx.* += 1;
        if (idx.* >= argv.len) return @as(?[]const u8, null);
        return @as(?[]const u8, argv[idx.*]);
    }
    if (arg.len > flag_name.len and std.mem.startsWith(u8, arg, flag_name) and arg[flag_name.len] == '=') {
        return @as(?[]const u8, arg[flag_name.len + 1 ..]);
    }
    return null;
}

fn rulesResolver(
    gpa: Allocator,
    workspace_root: []const u8,
    store_root: []const u8,
    args: CliArgs,
    env: *const std.process.Environ.Map,
    notice: ?*Io.Writer,
) sindri.rules_source.Resolver {
    const override: ?sindri.rules_source.Override = .select(args.rules_dir, env.get(sindri.rules_source.override_env));
    var r = sindri.rules_source.Resolver.init(gpa, workspace_root, store_root, override);
    r.notice = notice;
    return r;
}

const Context = struct {
    gpa: Allocator,
    workspace_root: []u8,
    store_root: []u8,
    rules: sindri.rules_source.Resolver,
    cfg: sindri.BuildConfig,
    selection: sindri.selection.Selection,
    invocation: sindri.pipeline.InvocationActions,

    const Options = struct {
        only: ?sindri.rule_decl.Behaviour = null,
        notice: ?*Io.Writer = null,
        warn: ?*Io.Writer = null,
        select: bool = true,
        check_visibility: bool = true,
    };

    fn initWith(
        io: Io,
        gpa: Allocator,
        args: CliArgs,
        env: *const std.process.Environ.Map,
        diag: *sindri.Diagnostic,
        trace: ?*sindri.trace.Trace,
        opts: Options,
    ) !*Context {
        const t_select = if (trace != null) sindri.trace.now(io) else 0;
        defer if (trace) |t| t.span("select", .phase, t_select, sindri.trace.now(io), .{});
        const start_dir = args.cwd orelse ".";
        const workspace_root = try findWorkspace(io, gpa, args.cwd, diag);
        errdefer gpa.free(workspace_root);
        const cwd_abs = try Io.Dir.cwd().realPathFileAlloc(io, start_dir, gpa);
        defer gpa.free(cwd_abs);

        const ctx = try gpa.create(Context);
        errdefer gpa.destroy(ctx);
        ctx.gpa = gpa;
        ctx.invocation = .init(gpa);
        errdefer ctx.invocation.deinit();
        ctx.workspace_root = workspace_root;
        ctx.store_root = try sindri.cas.store_dir.resolve(gpa, workspace_root, .fromMap(env), args.ci_mode);
        errdefer gpa.free(ctx.store_root);
        ctx.rules = rulesResolver(gpa, workspace_root, ctx.store_root, args, env, opts.notice);
        errdefer ctx.rules.deinit();
        ctx.cfg = sindri.BuildConfig.init(gpa, args.os, args.arch);
        errdefer ctx.cfg.deinit();
        for (args.features) |feat| try ctx.cfg.addFeature(feat);

        if (!opts.select) {
            ctx.selection = .{ .arena = .init(gpa), .labels = &.{} };
            return ctx;
        }
        var builder: PluginBuilder = undefined;
        var affected = args.affected;
        if (affected) |*aff| {
            aff.plugins.store_root = ctx.store_root;
            if (opts.warn) |warn| {
                builder = .{
                    .io = io,
                    .gpa = gpa,
                    .workspace_root = workspace_root,
                    .store_root = ctx.store_root,
                    .rules = &ctx.rules,
                    .cfg = &ctx.cfg,
                    .jobs = args.jobs,
                    .bins = RuleBins.resolve(env),
                    .warn_writer = warn,
                    .remote = try remoteConfig(args, env, diag),
                    .profile = .{},
                    .trace = trace,
                    .build_events = null,
                    .invocation = &ctx.invocation,
                };
                aff.plugins.module_builder = builder.moduleBuilder();
                aff.plugins.store_analyzer = builder.storeAnalyzer();
            }
        }
        ctx.selection = try sindri.selection.select(io, gpa, workspace_root, cwd_abs, &ctx.cfg, env, .{
            .patterns = args.patterns,
            .excludes = args.excludes,
            .tag_filters = args.tag_filters,
            .kinds = args.kinds,
            .providers = args.providers,
            .only = opts.only,
            .affected = affected,
            .allow_empty = args.allow_empty or args.all_rules,
            .check_visibility = opts.check_visibility,
            .rules = &ctx.rules,
        }, diag);
        return ctx;
    }

    fn deinit(self: *Context) void {
        const gpa = self.gpa;
        self.selection.deinit();
        self.cfg.deinit();
        self.rules.deinit();
        self.invocation.deinit();
        gpa.free(self.workspace_root);
        gpa.free(self.store_root);
        gpa.destroy(self);
    }

    fn preloaded(self: *const Context) ?*const sindri.ResolvedGraph {
        return if (self.selection.graph) |*g| g else null;
    }
};

fn runQuery(
    io: Io,
    gpa: Allocator,
    args: CliArgs,
    env: *const std.process.Environ.Map,
    diag: *sindri.Diagnostic,
    stdout_writer: *Io.Writer,
    stderr_writer: *Io.Writer,
    shared_stderr: *Io.Writer,
    profile: sindri.profile.Sink,
    trace: ?*sindri.trace.Trace,
    progress: ?*sindri.progress.Tree,
) !void {
    defer if (progress) |p| p.stop();
    if (args.list_rules) {
        if (progress) |p| p.stop();
        return runRulesListing(io, gpa, args, env, diag, stdout_writer, stderr_writer);
    }
    if (progress) |p| p.setPhase(.load, 0);
    if (sindri.query.isExpression(args.patterns)) {
        if (progress) |p| p.stop();
        return runQueryExpression(io, gpa, args, env, diag, stdout_writer, stderr_writer, shared_stderr, profile, trace);
    }
    const t_select = Io.Timestamp.now(io, .awake).nanoseconds;
    var ctx = try Context.initWith(io, gpa, args, env, diag, trace, .{ .notice = stderr_writer, .warn = shared_stderr, .check_visibility = false });
    defer ctx.deinit();
    const sel = &ctx.selection;
    if (progress) |p| if (args.output == .label or args.output == .json) p.stop();
    try printAffectedNotes(selectionPluginInputs(sel), stderr_writer);
    const select_ns = Io.Timestamp.now(io, .awake).nanoseconds - t_select;

    switch (args.output) {
        .label => for (sel.labels) |l| try stdout_writer.print("{s}\n", .{l}),
        .json => {
            try writeSelectionJson(sel, stdout_writer);
            try stdout_writer.writeByte('\n');
        },
        .graph => {
            if (sel.labels.len == 0) {
                if (progress) |p| p.stop();
                try stdout_writer.writeAll("{\"root\":null,\"roots\":[],\"targets\":[]}\n");
            } else {
                const t_load = if (trace != null) sindri.trace.now(io) else 0;
                var resolved = (if (ctx.preloaded()) |g|
                    g.subgraph(gpa, sel.labels)
                else
                    sindri.graph.loadTargetGraphRootsWith(io, gpa, ctx.workspace_root, sel.labels, &ctx.cfg, .{ .diagnostic = diag, .check_visibility = false })) catch |err| {
                    if (trace) |t| t.span("load_graph", .phase, t_load, sindri.trace.now(io), .{});
                    return err;
                };
                defer resolved.deinit();
                if (trace) |t| t.span("load_graph", .phase, t_load, sindri.trace.now(io), .{});
                if (progress) |p| p.stop();
                try resolved.writeJson(stdout_writer, .{ .whitespace = .indent_2 });
                try stdout_writer.writeByte('\n');
            }
        },
        .dot => {
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            const a = arena.allocator();
            var resolved: ?sindri.ResolvedGraph = if (sel.labels.len == 0 or ctx.preloaded() != null) null else try sindri.graph.loadTargetGraphRootsWith(io, gpa, ctx.workspace_root, sel.labels, &ctx.cfg, .{ .diagnostic = diag, .check_visibility = false });
            defer if (resolved) |*r| r.deinit();
            const targets = if (resolved) |r| r.targets else if (sel.labels.len == 0) &.{} else ctx.preloaded().?.targets;
            const nodes = try a.alloc(sindri.query_graph.Node, targets.len);
            for (nodes, targets) |*n, t| n.* = .{ .label = t.label, .deps = t.deps };
            const g = try sindri.query_graph.Graph.init(a, nodes);
            if (progress) |p| p.stop();
            try sindri.query_graph.writeDot(&g, try g.setOf(a, sel.labels), stdout_writer);
        },
    }
    try stdout_writer.flush();
    if (profile.enabled()) try sindri.profile.emit(profile, sindri.profile.QueryCounters{
        .targets = sel.labels.len,
        .packages_indexed = sel.stats.packages_indexed,
        .universe_targets = sel.stats.universe_targets,
        .packages_loaded = sel.stats.packages_loaded,
        .rule_declarations_read = sel.stats.rule_declarations_read,
    }, sindri.profile.QueryPhases{ .select = select_ns });
}

fn runRulesListing(
    io: Io,
    gpa: Allocator,
    args: CliArgs,
    env: *const std.process.Environ.Map,
    diag: *sindri.Diagnostic,
    stdout_writer: *Io.Writer,
    stderr_writer: *Io.Writer,
) !void {
    var ctx = try Context.initWith(io, gpa, args, env, diag, null, .{ .notice = stderr_writer, .select = false });
    defer ctx.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const ws_source = try Io.Dir.cwd().readFileAlloc(io, try Io.Dir.path.join(a, &.{ ctx.workspace_root, sindri.path.workspace_filename }), a, .limited(sindri.path.max_kdl_bytes));
    var ws_config = try sindri.workspace.parseReporting(gpa, ws_source, diag);
    defer ws_config.deinit();
    const root = try ctx.rules.root(io, &ws_config, diag) orelse {
        diag.set("WORKSPACE.kdl names no rules source (rules_dir or a rules block)", .{});
        return error.MissingRulesDir;
    };
    const rules = sindri.rules_source.listRules(io, a, ctx.workspace_root, root) catch |err| {
        if (diag.get() == null) diag.set("cannot list the rules at {s} ({s}): {s}", .{ root.dir, root.origin, @errorName(err) });
        return err;
    };
    switch (args.output) {
        .json => {
            try stdout_writer.writeByte('[');
            for (rules, 0..) |r, i| {
                if (i > 0) try stdout_writer.writeByte(',');
                try stdout_writer.print("{{\"rule\":{f},\"source\":\"{s}\",\"file\":{f}}}", .{ std.json.fmt(r.name, .{}), @tagName(r.source), std.json.fmt(r.file, .{}) });
            }
            try stdout_writer.writeAll("]\n");
        },
        else => for (rules) |r| try stdout_writer.print("{s}\t{s}\t{s}\n", .{ r.name, r.source.describe(), r.file }),
    }
    try stdout_writer.flush();
}

fn runQueryExpression(
    io: Io,
    gpa: Allocator,
    args: CliArgs,
    env: *const std.process.Environ.Map,
    diag: *sindri.Diagnostic,
    stdout_writer: *Io.Writer,
    stderr_writer: *Io.Writer,
    shared_stderr: *Io.Writer,
    profile: sindri.profile.Sink,
    trace: ?*sindri.trace.Trace,
) !void {
    const t_select = Io.Timestamp.now(io, .awake).nanoseconds;
    const t_trace = if (trace != null) sindri.trace.now(io) else 0;
    const start_dir = args.cwd orelse ".";
    const workspace_root = try findWorkspace(io, gpa, args.cwd, diag);
    defer gpa.free(workspace_root);
    const cwd_abs = try Io.Dir.cwd().realPathFileAlloc(io, start_dir, gpa);
    defer gpa.free(cwd_abs);
    var cfg = sindri.BuildConfig.init(gpa, args.os, args.arch);
    defer cfg.deinit();
    for (args.features) |feat| try cfg.addFeature(feat);

    const store_root = try sindri.cas.store_dir.resolve(gpa, workspace_root, .fromMap(env), args.ci_mode);
    defer gpa.free(store_root);
    var rules = rulesResolver(gpa, workspace_root, store_root, args, env, stderr_writer);
    defer rules.deinit();

    const expression = try std.mem.join(gpa, " ", args.patterns);
    defer gpa.free(expression);
    var invocation: sindri.pipeline.InvocationActions = .init(gpa);
    defer invocation.deinit();
    var builder: PluginBuilder = .{
        .io = io,
        .gpa = gpa,
        .workspace_root = workspace_root,
        .store_root = store_root,
        .rules = &rules,
        .cfg = &cfg,
        .jobs = args.jobs,
        .bins = RuleBins.resolve(env),
        .warn_writer = shared_stderr,
        .remote = if (args.affected != null) try remoteConfig(args, env, diag) else .{},
        .profile = .{},
        .trace = trace,
        .build_events = null,
        .invocation = &invocation,
    };
    var result = sindri.query.run(io, gpa, workspace_root, cwd_abs, &cfg, env, .{
        .affected_plugins = .{ .store_root = store_root, .module_builder = builder.moduleBuilder(), .store_analyzer = builder.storeAnalyzer() },
        .rules = &rules,
        .expression = expression,
        .kinds = args.kinds,
        .providers = args.providers,
        .tag_filters = args.tag_filters,
        .excludes = args.excludes,
        .affected = args.affected,
        .allow_empty = args.allow_empty,
        .want_edges = args.output == .dot,
    }, diag) catch |err| {
        if (trace) |t| t.span("select", .phase, t_trace, sindri.trace.now(io), .{});
        return err;
    };
    defer result.deinit();
    if (trace) |t| t.span("select", .phase, t_trace, sindri.trace.now(io), .{});
    try printAffectedNotes(result.plugin_inputs, stderr_writer);
    const select_ns = Io.Timestamp.now(io, .awake).nanoseconds - t_select;

    switch (args.output) {
        .label => for (result.labels) |l| try stdout_writer.print("{s}\n", .{l}),
        .json => {
            var jws: std.json.Stringify = .{ .writer = stdout_writer, .options = .{ .whitespace = .indent_2 } };
            try jws.write(.{ .targets = result.labels, .stats = result.stats });
            try stdout_writer.writeByte('\n');
        },
        .graph => {
            if (result.labels.len == 0) {
                try stdout_writer.writeAll("{\"root\":null,\"roots\":[],\"targets\":[]}\n");
            } else {
                var resolved = try result.labelGraph(io, gpa, workspace_root, &cfg, diag);
                defer resolved.deinit();
                try resolved.writeJson(stdout_writer, .{ .whitespace = .indent_2 });
                try stdout_writer.writeByte('\n');
            }
        },
        .dot => switch (result.value) {
            .set => |s| try sindri.query_graph.writeDot(result.graph, s, stdout_writer),
            .path => |p| try sindri.query_graph.writeDotPath(result.graph, p, stdout_writer),
        },
    }
    try stdout_writer.flush();
    if (profile.enabled()) try sindri.profile.emit(profile, sindri.profile.QueryCounters{
        .targets = result.labels.len,
        .packages_loaded = result.stats.packages_loaded,
        .rule_declarations_read = result.stats.rule_declarations_read,
    }, sindri.profile.QueryPhases{ .select = select_ns });
}

fn writeSelectionJson(sel: *const sindri.selection.Selection, writer: *Io.Writer) !void {
    var jws: std.json.Stringify = .{ .writer = writer, .options = .{ .whitespace = .indent_2 } };
    try jws.beginObject();
    try jws.objectField("targets");
    try jws.write(sel.labels);
    try jws.objectField("stats");
    try jws.write(sel.stats);
    if (sel.affected) |aff| {
        try jws.objectField("affected");
        try jws.beginObject();
        try jws.objectField("base_ref");
        try jws.write(aff.base_ref);
        try jws.objectField("merge_base");
        try jws.write(aff.merge_base);
        try jws.objectField("global_input");
        try jws.write(aff.global_input);
        try jws.objectField("plugin_inputs");
        try jws.write(aff.plugin_inputs);
        try jws.objectField("workspace_targets");
        try jws.write(aff.workspace_targets);
        try jws.objectField("changed_files");
        try jws.beginArray();
        for (aff.changed_files) |cf| {
            try jws.beginObject();
            try jws.objectField("path");
            try jws.write(cf.path);
            try jws.objectField("kind");
            try jws.write(@tagName(cf.kind));
            try jws.endObject();
        }
        try jws.endArray();
        try jws.endObject();
    }
    try jws.endObject();
}

fn selectionPluginInputs(sel: *const sindri.selection.Selection) []const sindri.selection.PluginInput {
    return if (sel.affected) |aff| aff.plugin_inputs else &.{};
}

fn printAffectedNotes(plugin_inputs: []const sindri.selection.PluginInput, writer: *Io.Writer) !void {
    for (plugin_inputs) |pi| {
        try writer.print("note: --affected: plugin \"{s}\": ", .{pi.plugin});
        for (pi.files, 0..) |f, i| try writer.print("{s}{s}", .{ if (i == 0) "" else ", ", f });
        if (pi.fallback) |why| {
            try writer.print(": {s}; every target that reads {s} is affected\n", .{ why, if (pi.files.len == 1) "it" else "them" });
        } else if (pi.packages.len == 0 and pi.named_targets.len == 0) {
            try writer.writeAll(": no target's dependencies changed\n");
        } else {
            try writer.writeAll(": dependencies changed for");
            for (pi.packages) |p| try writer.print(" {s}", .{if (p.len == 0) "<root>" else p});
            for (pi.named_targets) |t| try writer.print(" {s}", .{t});
            try writer.print(" ({d} target{s} directly affected)\n", .{ pi.targets.len, if (pi.targets.len == 1) "" else "s" });
        }
    }
    try writer.flush();
}

fn resolveZigBin(env: *const std.process.Environ.Map) []const u8 {
    if (env.get("SINDRI_ZIG")) |v| {
        if (v.len > 0) return v;
    }
    return "zig";
}

const RuleBins = struct {
    zig: []const u8 = "zig",
    search_path: ?[]const u8 = null,

    fn resolve(env: *const std.process.Environ.Map) RuleBins {
        return .{ .zig = resolveZigBin(env), .search_path = env.get("PATH") };
    }
};

fn printError(io: Io, writer: *Io.Writer, err: anyerror, diag: *const sindri.Diagnostic) !void {
    try writer.writeAll("error: ");
    try sindri.failure_report.writeMessage(io, writer, diag.get() orelse @errorName(err));
    try writer.writeByte('\n');
    try writer.flush();
}

fn runExitCode(code: i32) u8 {
    if (code > 0 and code <= 255) return @intCast(code);
    if (code < 0 and code >= -127) return @intCast(128 - code);
    return 1;
}

fn remoteConfig(args: CliArgs, env: *const std.process.Environ.Map, diag: *sindri.Diagnostic) error{ InvalidRemoteCacheTransport, CleartextBearerToken }!sindri.pipeline.RemoteConfig {
    const from_env = args.remote_executor == null;
    const cache_endpoint: ?[]const u8 = args.remote_cache orelse if (from_env) nonEmpty(env.get("SINDRI_REMOTE_CACHE")) else null;
    const token = nonEmpty(env.get(sindri.pipeline.remote_cache_token_env));
    if (cache_endpoint) |endpoint| if (token != null and sindri.curl_pool.isCleartextRemote(endpoint)) {
        diag.set("SINDRI_REMOTE_CACHE_TOKEN is not sent over plain http:// to {s}; use https://, or a loopback host", .{endpoint});
        return error.CleartextBearerToken;
    };
    const wire: sindri.remote.grpc.Wire = args.remote_cache_wire orelse wire: {
        const v = (if (from_env) nonEmpty(env.get("SINDRI_REMOTE_CACHE_TRANSPORT")) else null) orelse break :wire .grpc;
        break :wire parseWire(v) orelse {
            diag.set("SINDRI_REMOTE_CACHE_TRANSPORT must be grpc or grpc-web", .{});
            return error.InvalidRemoteCacheTransport;
        };
    };
    const instance_name = if (args.remote_instance_name.len > 0 or !from_env)
        args.remote_instance_name
    else
        nonEmpty(env.get("SINDRI_REMOTE_INSTANCE_NAME")) orelse "";
    return .{
        .endpoint = args.remote_executor,
        .instance_name = instance_name,
        .platform = args.remote_platform,
        .download_outputs = args.download_outputs,
        .ci_mode = args.ci_mode,
        .require_sandbox = envFlag(env.get("SINDRI_REQUIRE_SANDBOX")),
        .cache = .{
            .endpoint = cache_endpoint,
            .wire = wire,
            .token = token,
            .upload = token != null and !args.no_remote_cache_upload,
            .max_upload_blob_bytes = args.remote_cache_max_upload,
        },
    };
}

fn envFlag(v: ?[]const u8) bool {
    const s = v orelse return false;
    return s.len > 0 and !std.mem.eql(u8, s, "0");
}

fn nonEmpty(v: ?[]const u8) ?[]const u8 {
    const s = v orelse return null;
    return if (s.len > 0) s else null;
}

fn profileWriter(env: *const std.process.Environ.Map, stderr_writer: *Io.Writer) ?*Io.Writer {
    const v = env.get("SINDRI_PROFILE") orelse return null;
    return if (v.len > 0 and !std.mem.eql(u8, v, "0")) stderr_writer else null;
}

const ProfileJsonFile = struct {
    file: ?Io.File = null,
    buf: [4096]u8 = undefined,
    file_writer: Io.File.Writer = undefined,

    fn open(self: *ProfileJsonFile, io: Io, env: *const std.process.Environ.Map) !void {
        const path = env.get("SINDRI_PROFILE_JSON") orelse return;
        if (path.len == 0) return;
        const file = try Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
        self.file = file;
        self.file_writer = .initStreaming(file, io, &self.buf);
    }

    fn writer(self: *ProfileJsonFile) ?*Io.Writer {
        return if (self.file != null) &self.file_writer.interface else null;
    }

    fn close(self: *ProfileJsonFile, io: Io) void {
        const file = self.file orelse return;
        self.file_writer.interface.flush() catch {};
        file.close(io);
        self.file = null;
    }
};

fn runBuild(
    io: Io,
    gpa: Allocator,
    args: CliArgs,
    env: *const std.process.Environ.Map,
    bins: RuleBins,
    diag: *sindri.Diagnostic,
    stdout_writer: *Io.Writer,
    stderr_writer: *Io.Writer,
    shared_stderr: *Io.Writer,
    profile: sindri.profile.Sink,
    trace: ?*sindri.trace.Trace,
    build_events: ?*sindri.build_events.Log,
    progress: ?*sindri.progress.Tree,
) !?sindri.BuildSummary {
    defer if (progress) |p| p.stop();
    if (progress) |p| p.setPhase(.load, 0);
    var ctx = try Context.initWith(io, gpa, args, env, diag, trace, .{ .notice = stderr_writer, .warn = shared_stderr, .select = !args.all_rules or selectsTargets(args) });
    defer ctx.deinit();
    try printAffectedNotes(selectionPluginInputs(&ctx.selection), stderr_writer);
    if (ctx.selection.labels.len == 0 and !args.all_rules) {
        try stderr_writer.writeAll("no targets selected; nothing to build\n");
        try stderr_writer.flush();
        if (profile.enabled()) try sindri.profile.emit(profile, sindri.profile.BuildCounters{}, sindri.profile.BuildPhases{});
        return null;
    }

    var summary = try sindri.pipeline.buildTarget(io, gpa, .{
        .workspace_root = ctx.workspace_root,
        .store_root = ctx.store_root,
        .rules = &ctx.rules,
        .target_labels = ctx.selection.labels,
        .preloaded_graph = ctx.preloaded(),
        .config = &ctx.cfg,
        .max_jobs = args.jobs,
        .zig_bin = bins.zig,
        .zig_search_path = bins.search_path,
        .diagnostic = diag,
        .warn_writer = shared_stderr,
        .action_output = if (args.no_action_output) null else shared_stderr,
        .remote = try remoteConfig(args, env, diag),
        .profile = profile,
        .trace = trace,
        .progress = progress,
        .build_events = build_events,
        .keep_going = args.keep_going,
        .skip_incompatible = args.skip_incompatible,
        .all_rules = args.all_rules,
        .invocation = &ctx.invocation,
    });
    errdefer summary.deinit();
    if (args.all_rules) try writeAllRulesSummary(stdout_writer, &summary);
    if (summary.root_labels.len > 0) try writeBuildSummary(stdout_writer, &summary);
    for (summary.materialized_outputs) |out_path| {
        try stdout_writer.print("  sindri-out/{s}\n", .{out_path});
    }
    try stdout_writer.flush();

    return summary;
}

fn selectsTargets(args: CliArgs) bool {
    if (args.tag_filters.len > 0 or args.kinds.len > 0 or args.providers.len > 0 or args.affected != null) return true;
    for (args.patterns) |p| {
        if (!std.mem.startsWith(u8, p, "-")) return true;
    }
    return false;
}

fn writeAllRulesSummary(w: *Io.Writer, summary: *const sindri.BuildSummary) Io.Writer.Error!void {
    const st = summary.rule_stats;
    try w.print("compiled {d} rules ({d} built, {d} cached, {d} from the remote cache)\n", .{ summary.rules_compiled, st.compile_misses, st.compile_hits, st.compile_remote_hits });
}

fn writeBuildSummary(w: *Io.Writer, summary: *const sindri.BuildSummary) Io.Writer.Error!void {
    const single = summary.root_labels.len == 1;
    for (summary.root_labels) |label| {
        const skipped = for (summary.incompatible_roots) |r| {
            if (std.mem.eql(u8, r, label)) break true;
        } else false;
        try w.print("{s} {s}{s}", .{ if (skipped) "incompatible" else "built", label, if (single) " " else "\n" });
    }
    if (!single) try w.print("{d} targets ", .{summary.root_labels.len});
    const st = summary.stats;
    try w.print("({d} actions: {d} executed, {d} cached", .{ st.total_actions, st.executed, st.cache_hits });
    if (st.incompatible > 0) try w.print(", {d} incompatible", .{st.incompatible});
    try w.writeAll(")\n");
}

fn runRun(
    io: Io,
    gpa: Allocator,
    args: CliArgs,
    host_env: *const std.process.Environ.Map,
    bins: RuleBins,
    diag: *sindri.Diagnostic,
    stderr_writer: *Io.Writer,
    shared_stderr: *Io.Writer,
    capture_output: bool,
    profile: sindri.profile.Sink,
    trace: ?*sindri.trace.Trace,
    build_events: ?*sindri.build_events.Log,
    progress: ?*sindri.progress.Tree,
) !?sindri.RunSummary {
    defer if (progress) |p| p.stop();
    if (progress) |p| p.setPhase(.load, 0);
    var ctx = try Context.initWith(io, gpa, args, host_env, diag, trace, .{ .only = if (args.command == .check) .check else null, .notice = stderr_writer, .warn = shared_stderr });
    defer ctx.deinit();
    try printAffectedNotes(selectionPluginInputs(&ctx.selection), stderr_writer);
    if (ctx.selection.labels.len == 0 and args.dry_run) {
        diag.set("--dry-run applies to publish targets (their rule declares PublishInfo), and the selection is empty", .{});
        return error.NothingToDryRun;
    }
    if (ctx.selection.labels.len == 0) {
        try stderr_writer.writeAll(if (args.command == .check) "no check targets selected; nothing to check\n" else "no targets selected; nothing to run\n");
        try stderr_writer.flush();
        if (profile.enabled()) try sindri.profile.emit(profile, sindri.profile.BuildCounters{}, sindri.profile.BuildPhases{});
        return null;
    }

    return try sindri.pipeline.runTarget(io, gpa, .{
        .workspace_root = ctx.workspace_root,
        .store_root = ctx.store_root,
        .rules = &ctx.rules,
        .target_labels = ctx.selection.labels,
        .preloaded_graph = ctx.preloaded(),
        .config = &ctx.cfg,
        .extra_args = args.run_args,
        .host_env = host_env,
        .max_jobs = args.jobs,
        .zig_bin = bins.zig,
        .zig_search_path = bins.search_path,
        .diagnostic = diag,
        .warn_writer = shared_stderr,
        .action_output = if (args.no_action_output) null else shared_stderr,
        .capture_output = capture_output,
        .run_output = shared_stderr,
        .remote = try remoteConfig(args, host_env, diag),
        .profile = profile,
        .trace = trace,
        .progress = progress,
        .build_events = build_events,
        .keep_going = args.keep_going,
        .dry_run = args.dry_run,
        .skip_incompatible = args.skip_incompatible,
        .invocation = &ctx.invocation,
    });
}

fn runTest(
    io: Io,
    gpa: Allocator,
    args: CliArgs,
    host_env: *const std.process.Environ.Map,
    bins: RuleBins,
    diag: *sindri.Diagnostic,
    stderr_writer: *Io.Writer,
    shared_stderr: *Io.Writer,
    profile: sindri.profile.Sink,
    trace: ?*sindri.trace.Trace,
    build_events: ?*sindri.build_events.Log,
    progress: ?*sindri.progress.Tree,
) !?sindri.TestSummary {
    defer if (progress) |p| p.stop();
    if (progress) |p| p.setPhase(.load, 0);
    var ctx = try Context.initWith(io, gpa, args, host_env, diag, trace, .{ .only = .@"test", .notice = stderr_writer, .warn = shared_stderr });
    defer ctx.deinit();
    try printAffectedNotes(selectionPluginInputs(&ctx.selection), stderr_writer);
    if (ctx.selection.labels.len == 0) {
        try stderr_writer.writeAll("no test targets selected; nothing to test\n");
        try stderr_writer.flush();
        if (profile.enabled()) try sindri.profile.emit(profile, sindri.profile.BuildCounters{}, sindri.profile.BuildPhases{});
        return null;
    }

    const summary = try sindri.pipeline.runTests(io, gpa, .{
        .workspace_root = ctx.workspace_root,
        .store_root = ctx.store_root,
        .rules = &ctx.rules,
        .target_labels = ctx.selection.labels,
        .preloaded_graph = ctx.preloaded(),
        .config = &ctx.cfg,
        .extra_args = args.run_args,
        .host_env = host_env,
        .max_jobs = args.jobs,
        .zig_bin = bins.zig,
        .zig_search_path = bins.search_path,
        .diagnostic = diag,
        .warn_writer = shared_stderr,
        .remote = try remoteConfig(args, host_env, diag),
        .profile = profile,
        .trace = trace,
        .progress = progress,
        .build_events = build_events,
        .action_output = if (args.no_action_output) null else shared_stderr,
        .flaky_attempts = args.flaky_attempts,
        .always_run = args.always_run,
        .skip_incompatible = args.skip_incompatible,
        .invocation = &ctx.invocation,
    });
    return summary;
}

fn runSync(
    io: Io,
    gpa: Allocator,
    args: CliArgs,
    env: *const std.process.Environ.Map,
    bins: RuleBins,
    diag: *sindri.Diagnostic,
    stdout_writer: *Io.Writer,
    shared_stderr: *Io.Writer,
    profile: sindri.profile.Sink,
    trace: ?*sindri.trace.Trace,
    build_events: ?*sindri.build_events.Log,
    progress: ?*sindri.progress.Tree,
) !sindri.sync_runner.Summary {
    defer if (progress) |p| p.stop();
    if (progress) |p| p.setPhase(.sync, 0);
    const start_dir = args.cwd orelse ".";
    const workspace_root = try findWorkspace(io, gpa, args.cwd, diag);
    defer gpa.free(workspace_root);
    const cwd_abs = try Io.Dir.cwd().realPathFileAlloc(io, start_dir, gpa);
    defer gpa.free(cwd_abs);
    const cwd_package = try sindri.pattern.cwdPackage(gpa, workspace_root, cwd_abs);
    defer if (cwd_package) |p| gpa.free(p);
    const store_root = try sindri.cas.store_dir.resolve(gpa, workspace_root, .fromMap(env), args.ci_mode);
    defer gpa.free(store_root);
    var rules = rulesResolver(gpa, workspace_root, store_root, args, env, shared_stderr);
    defer rules.deinit();

    var patterns: std.ArrayList([]const u8) = .empty;
    defer patterns.deinit(gpa);
    try patterns.appendSlice(gpa, args.patterns);
    defer for (patterns.items[args.patterns.len..]) |p| gpa.free(p);
    for (args.excludes) |e| {
        const negated = try std.fmt.allocPrint(gpa, "-{s}", .{e});
        errdefer gpa.free(negated);
        try patterns.append(gpa, negated);
    }

    var cfg = sindri.BuildConfig.init(gpa, args.os, args.arch);
    defer cfg.deinit();
    for (args.features) |feat| try cfg.addFeature(feat);
    var build_profile: sindri.profile.Capture = .{};
    var invocation: sindri.pipeline.InvocationActions = .init(gpa);
    defer invocation.deinit();
    var builder: PluginBuilder = .{
        .io = io,
        .gpa = gpa,
        .workspace_root = workspace_root,
        .store_root = store_root,
        .rules = &rules,
        .cfg = &cfg,
        .jobs = args.jobs,
        .bins = bins,
        .warn_writer = shared_stderr,
        .remote = try remoteConfig(args, env, diag),
        .profile = .{ .capture = &build_profile },
        .trace = trace,
        .build_events = build_events,
        .invocation = &invocation,
    };

    const t_sync = if (trace != null) sindri.trace.now(io) else 0;
    const summary = blk: {
        defer if (trace) |t| t.span("sync", .phase, t_sync, sindri.trace.now(io), .{});
        break :blk try sindri.sync_runner.run(io, gpa, .{
            .workspace_root = workspace_root,
            .store_root = store_root,
            .patterns = patterns.items,
            .cwd_package = cwd_package orelse "",
            .check = args.check,
            .strict = args.strict,
            .rules = &rules,
            .warn = shared_stderr,
            .module_builder = builder.moduleBuilder(),
            .diagnostic = diag,
            .out = stdout_writer,
            .profile = profile,
            .build_profile = &build_profile,
            .trace = trace,
        });
    };
    if (build_events) |e| e.syncResult(.{ .files = summary.files, .changes = summary.changes, .check = args.check });
    if (progress) |p| p.stop();
    if (summary.files == 0) {
        try stdout_writer.writeAll("sync: every BUILD.kdl is up to date\n");
    } else if (args.check) {
        try stdout_writer.print("sync: {d} BUILD.kdl file(s) out of date; run `sindri sync`\n", .{summary.files});
    } else {
        try stdout_writer.print("sync: updated {d} BUILD.kdl file(s)\n", .{summary.files});
    }
    try stdout_writer.flush();
    return summary;
}

const PluginBuilder = struct {
    io: Io,
    gpa: Allocator,
    workspace_root: []const u8,
    store_root: []const u8,
    rules: *sindri.rules_source.Resolver,
    cfg: *const sindri.BuildConfig,
    jobs: ?usize,
    bins: RuleBins,
    warn_writer: *Io.Writer,
    remote: sindri.pipeline.RemoteConfig,
    profile: sindri.profile.Sink,
    trace: ?*sindri.trace.Trace,
    build_events: ?*sindri.build_events.Log,
    invocation: ?*sindri.pipeline.InvocationActions = null,

    fn moduleBuilder(self: *PluginBuilder) sindri.sync_runner.ModuleBuilder {
        return .{ .ctx = self, .buildFn = build };
    }

    fn storeAnalyzer(self: *PluginBuilder) sindri.selection.StoreAnalyzer {
        return .{ .ctx = self, .analyzeFn = analyze };
    }

    fn analyze(ctx: *anyopaque, a: Allocator, labels: []const []const u8, diag: ?*sindri.Diagnostic) anyerror![]const ?sindri.selection.StoreDef {
        const self: *PluginBuilder = @ptrCast(@alignCast(ctx));
        return sindri.pipeline.analyzeStores(self.io, self.gpa, a, .{
            .workspace_root = self.workspace_root,
            .store_root = self.store_root,
            .rules = self.rules,
            .target_labels = labels,
            .config = self.cfg,
            .max_jobs = self.jobs,
            .zig_bin = self.bins.zig,
            .zig_search_path = self.bins.search_path,
            .diagnostic = diag,
            .warn_writer = self.warn_writer,
            .invocation = self.invocation,
        });
    }

    fn build(ctx: *anyopaque, a: Allocator, labels: []const []const u8, diag: ?*sindri.Diagnostic) anyerror![]const []const u8 {
        const self: *PluginBuilder = @ptrCast(@alignCast(ctx));
        var remote = self.remote;
        if (remote.download_outputs == .minimal) remote.download_outputs = .toplevel;
        return sindri.pipeline.buildWasmModules(self.io, self.gpa, a, .{
            .workspace_root = self.workspace_root,
            .store_root = self.store_root,
            .rules = self.rules,
            .target_labels = labels,
            .config = self.cfg,
            .max_jobs = self.jobs,
            .zig_bin = self.bins.zig,
            .zig_search_path = self.bins.search_path,
            .diagnostic = diag,
            .warn_writer = self.warn_writer,
            .remote = remote,
            .profile = self.profile,
            .trace = self.trace,
            .build_events = self.build_events,
            .invocation = self.invocation,
        });
    }
};

const kind_deprecation =
    "warning: --kind is deprecated and will be removed; select by the providers a rule declares with --provides <Provider>" ++
    " (--kind npm_publish: --provides PublishInfo 'provides(NpmPackageInfo, <patterns>)'; --kind release_asset: --provides ReleaseAssetInfo;" ++
    " a test rule: --provides TestInfo, or sindri test)." ++
    " The kind() query function stays.\n";

const CacheArgs = struct {
    action: enum { info, gc },
    max_size: ?u64 = null,
    cwd: ?[]const u8 = null,
    ci_mode: bool = false,
};

fn parseCacheArgs(argv: []const []const u8) !CacheArgs {
    var problem: ArgProblem = .{};
    return parseCacheArgsReporting(argv, &problem);
}

fn parseCacheArgsReporting(argv: []const []const u8, problem: *ArgProblem) !CacheArgs {
    if (argv.len == 0) return error.MissingCommand;
    problem.* = .at(argv, 0);
    var out: CacheArgs = .{ .action = if (std.mem.eql(u8, argv[0], "info"))
        .info
    else if (std.mem.eql(u8, argv[0], "gc"))
        .gc
    else
        return error.UnknownCommand };
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        problem.* = .at(argv, i);
        if (matchFlagValue(arg, "--max-size", argv, &i)) |v| {
            if (out.action != .gc) return error.UnknownFlag;
            out.max_size = parseByteSize(v orelse return error.MissingFlagValue) orelse return error.InvalidFlagValue;
        } else if (matchFlagValue(arg, "--cwd", argv, &i)) |v| {
            out.cwd = v orelse return error.MissingFlagValue;
        } else if (std.mem.eql(u8, arg, "--ci")) {
            out.ci_mode = true;
        } else return error.UnknownFlag;
    }
    problem.* = .{ .arg = "--max-size" };
    if (out.action == .gc and out.max_size == null) return error.MissingFlagValue;
    problem.* = .{};
    return out;
}

fn cacheStore(io: Io, gpa: Allocator, args: CacheArgs, env: *const std.process.Environ.Map) ![]u8 {
    const start_dir = args.cwd orelse ".";
    const ws_root = sindri.fs.findWorkspaceRoot(io, gpa, start_dir) catch blk: {
        const real = try Io.Dir.cwd().realPathFileAlloc(io, start_dir, gpa);
        defer gpa.free(real);
        break :blk try gpa.dupe(u8, real);
    };
    defer gpa.free(ws_root);
    return sindri.cas.store_dir.resolve(gpa, ws_root, .fromMap(env), args.ci_mode);
}

fn runCache(io: Io, gpa: Allocator, argv: []const []const u8, env: *const std.process.Environ.Map, out: *Io.Writer, err_out: *Io.Writer) !u8 {
    const store_dir = sindri.cas.store_dir;
    var problem: ArgProblem = .{};
    const args = parseCacheArgsReporting(argv, &problem) catch |err| {
        try reportArgError(gpa, err_out, err, "cache", problem);
        return 2;
    };
    const store_path = cacheStore(io, gpa, args, env) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => {
            try err_out.print("error: --cwd {s}: no such directory\n", .{args.cwd orelse "."});
            return 1;
        },
        else => return err,
    };
    defer gpa.free(store_path);
    var store = Io.Dir.openDirAbsolute(io, store_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => {
            try out.print("store: {s} (empty)\n", .{store_path});
            return 0;
        },
        else => return err,
    };
    defer store.close(io);

    switch (args.action) {
        .info => {
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            const entries = try store_dir.collect(io, arena.allocator(), store);
            const totals = store_dir.totals(entries);
            var sum: u64 = 0;
            try out.print("store: {s}\n", .{store_path});
            for (std.enums.values(store_dir.Area)) |area| {
                const t = totals[@backingInt(area)];
                sum += t.bytes;
                try out.print("  {s}: {Bi:.1} in {d} entries\n", .{ area.label(), t.bytes, t.count });
            }
            try out.print("total: {Bi:.1}\n", .{sum});
        },
        .gc => {
            const lock_file = try store_dir.openLockFile(io, store, store_dir.lock_name);
            defer lock_file.close(io);
            if (!try lock_file.tryLock(io, .exclusive)) {
                try err_out.print("waiting for the Sindri processes using {s} to finish\n", .{store_path});
                try err_out.flush();
                try lock_file.lock(io, .exclusive);
            }
            const r = try store_dir.gc(io, gpa, store, args.max_size.?);
            try out.print("store: {s}\nremoved {d} leftovers of interrupted runs and {d} entries ({Bi:.1}); {Bi:.1} left\n", .{ store_path, r.leftovers, r.deleted, r.freed_bytes, r.left_bytes });
        },
    }
    return 0;
}

const PinArgs = struct {
    target: sindri.pin.Target,
    source: []const u8,
    template: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    ci_mode: bool = false,
};

fn parsePinArgs(argv: []const []const u8) !PinArgs {
    var problem: ArgProblem = .{};
    return parsePinArgsReporting(argv, &problem);
}

fn parsePinArgsReporting(argv: []const []const u8, problem: *ArgProblem) !PinArgs {
    if (argv.len == 0) return error.MissingCommand;
    problem.* = .at(argv, 0);
    var i: usize = 1;
    const target: sindri.pin.Target = if (std.mem.eql(u8, argv[0], "rules"))
        .rules
    else if (std.mem.eql(u8, argv[0], "plugin")) blk: {
        problem.* = .{ .arg = "<name>" };
        if (argv.len < 2 or std.mem.startsWith(u8, argv[1], "-")) return error.MissingArgument;
        i = 2;
        break :blk .{ .plugin = argv[1] };
    } else return error.UnknownCommand;
    var source: ?[]const u8 = null;
    var out: PinArgs = .{ .target = target, .source = undefined };
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        problem.* = .at(argv, i);
        if (matchFlagValue(arg, "--from", argv, &i)) |v| {
            out.template = v orelse return error.MissingFlagValue;
        } else if (matchFlagValue(arg, "--cwd", argv, &i)) |v| {
            out.cwd = v orelse return error.MissingFlagValue;
        } else if (std.mem.eql(u8, arg, "--ci")) {
            out.ci_mode = true;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return error.UnknownFlag;
        } else {
            if (source != null) return error.UnexpectedArgument;
            source = arg;
        }
    }
    problem.* = .{ .arg = "<source>" };
    out.source = source orelse return error.MissingArgument;
    problem.* = .{};
    return out;
}

fn runPin(io: Io, gpa: Allocator, argv: []const []const u8, env: *const std.process.Environ.Map, out: *Io.Writer, err_out: *Io.Writer) !u8 {
    var problem: ArgProblem = .{};
    const args = parsePinArgsReporting(argv, &problem) catch |err| {
        try reportArgError(gpa, err_out, err, "pin", problem);
        return 2;
    };
    var diag = sindri.Diagnostic.init(gpa);
    defer diag.deinit();
    const ws_root = findWorkspace(io, gpa, args.cwd, &diag) catch |err| {
        try printError(io, err_out, err, &diag);
        return 1;
    };
    defer gpa.free(ws_root);
    const store_path = try sindri.cas.store_dir.resolve(gpa, ws_root, .fromMap(env), args.ci_mode);
    defer gpa.free(store_path);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    _ = sindri.pin.run(io, arena.allocator(), .{
        .ws_root = ws_root,
        .store_root = store_path,
        .target = args.target,
        .source = args.source,
        .template = args.template,
    }, out, err_out, &diag) catch |err| {
        try printError(io, err_out, err, &diag);
        return 1;
    };
    return 0;
}

const flag_commands = [_][]const u8{ "query", "build", "run", "check", "test", "sync", "cache", "pin" };

fn flagName(arg: []const u8) []const u8 {
    if (std.mem.startsWith(u8, arg, "--")) return arg[0 .. std.mem.indexOfScalar(u8, arg, '=') orelse arg.len];
    if (parseShortJobs(arg) != null) return "-j";
    return arg;
}

fn flagValue(problem: ArgProblem) []const u8 {
    if (std.mem.startsWith(u8, problem.arg, "--")) if (std.mem.indexOfScalar(u8, problem.arg, '=')) |eq| return problem.arg[eq + 1 ..];
    if (parseShortJobs(problem.arg)) |v| return v;
    return problem.next orelse "";
}

fn acceptsFlag(gpa: Allocator, command: []const u8, problem: ArgProblem) bool {
    var buf: [4][]const u8 = undefined;
    var list: std.ArrayList([]const u8) = .initBuffer(&buf);
    const is_cache = std.mem.eql(u8, command, "cache");
    const is_pin = std.mem.eql(u8, command, "pin");
    if (is_cache) {
        list.appendAssumeCapacity("gc");
    } else if (is_pin) {
        list.appendAssumeCapacity("rules");
    } else {
        list.appendAssumeCapacity("sindri");
        list.appendAssumeCapacity(command);
    }
    list.appendAssumeCapacity(problem.arg);
    if (problem.next) |next| list.appendAssumeCapacity(next);
    var reparse: ArgProblem = .{};
    const result: anyerror!void = if (is_cache)
        if (parseCacheArgsReporting(list.items, &reparse)) |_| {} else |err| err
    else if (is_pin)
        if (parsePinArgsReporting(list.items, &reparse)) |_| {} else |err| err
    else if (parseArgsReporting(gpa, list.items, &reparse)) |parsed| {
        var owned = parsed;
        owned.deinit(gpa);
    } else |err| err;
    result catch |err| return !(err == error.UnknownFlag and reparse.arg.ptr == problem.arg.ptr) and err != error.OutOfMemory;
    return true;
}

fn writeArgError(w: *Io.Writer, err: anyerror, command: ?[]const u8, problem: ArgProblem, owners: []const []const u8) Io.Writer.Error!void {
    try w.writeAll("error: ");
    switch (err) {
        error.MissingCommand => if (command) |c| try w.print("`sindri {s}` needs a subcommand", .{c}) else try w.writeAll("missing command"),
        error.UnknownCommand => if (command) |c|
            try w.print("unknown `sindri {s}` subcommand `{s}`", .{ c, problem.arg })
        else
            try w.print("unknown command `{s}`", .{problem.arg}),
        error.UnknownFlag => if (owners.len == 0 or command == null)
            try w.print("unknown flag `{s}`", .{flagName(problem.arg)})
        else {
            try w.print("`{s}` is not a flag of `sindri {s}`; it belongs to", .{ flagName(problem.arg), command.? });
            for (owners, 0..) |owner, i| {
                const sep = if (i == 0) " " else if (i + 1 == owners.len) " and " else ", ";
                try w.print("{s}`sindri {s}`", .{ sep, owner });
            }
        },
        error.BareDashWord => try w.print("unknown flag `{s}`; to exclude the package `{s}`, write `--exclude {s}`", .{ problem.arg, problem.arg[1..], problem.arg[1..] }),
        error.MissingFlagValue => try w.print("`{s}` needs a value", .{flagName(problem.arg)}),
        error.InvalidFlagValue => try w.print("invalid value `{s}` for `{s}`", .{ flagValue(problem), flagName(problem.arg) }),
        error.MissingArgument => try w.print("missing {s}", .{problem.arg}),
        error.UnexpectedArgument => try w.print("unexpected argument `{s}`", .{problem.arg}),
        error.MissingTarget => try w.print("`sindri {s}` needs a target pattern or a filter (--affected, --tags, --provides)", .{command orelse "build"}),
        error.RulesListingTakesNoSelector => try w.writeAll("`--rules` takes no pattern, filter or --output=graph|dot"),
        error.ConflictingRemoteFlags => try w.writeAll("--remote-cache and --remote-executor are exclusive"),
        else => try w.writeAll(@errorName(err)),
    }
    try w.writeByte('\n');
    if (command) |c| try w.print("run `sindri help {s}` for its usage\n", .{c}) else try w.writeAll("run `sindri help` for usage\n");
}

fn reportArgError(gpa: Allocator, w: *Io.Writer, err: anyerror, command: ?[]const u8, problem: ArgProblem) Io.Writer.Error!void {
    var buf: [flag_commands.len][]const u8 = undefined;
    var n: usize = 0;
    if (err == error.UnknownFlag) if (command) |current| for (flag_commands) |c| {
        if (std.mem.eql(u8, c, current) or !acceptsFlag(gpa, c, problem)) continue;
        buf[n] = c;
        n += 1;
    };
    try writeArgError(w, err, command, problem, buf[0..n]);
    try w.flush();
}

fn findWorkspace(io: Io, gpa: Allocator, cwd: ?[]const u8, diag: *sindri.Diagnostic) ![]u8 {
    return sindri.fs.findWorkspaceRoot(io, gpa, cwd orelse ".") catch |err| {
        switch (err) {
            error.WorkspaceNotFound => diag.set("no {s} in {s} or any directory above it", .{ sindri.path.workspace_filename, cwd orelse "the current directory" }),
            error.FileNotFound, error.NotDir => if (cwd) |dir| diag.set("--cwd {s}: no such directory", .{dir}),
            else => {},
        }
        return err;
    };
}

const HelpRequest = union(enum) {
    text: []const u8,
    unknown: []const u8,
};

fn isHelpFlag(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help");
}

fn helpRequest(argv: []const []const u8) ?HelpRequest {
    if (argv.len < 2) return null;
    if (isHelpFlag(argv[1])) return .{ .text = full_help };
    if (std.mem.eql(u8, argv[1], "help")) {
        if (argv.len == 2) return .{ .text = full_help };
        return if (commandHelp(argv[2])) |text| .{ .text = text } else .{ .unknown = argv[2] };
    }
    const text = commandHelp(argv[1]) orelse return null;
    for (argv[2..]) |arg| {
        if (std.mem.eql(u8, arg, "--")) break;
        if (isHelpFlag(arg)) return .{ .text = text };
    }
    return null;
}

pub fn main(init: std.process.Init) !u8 {
    sindri.process_group.enableLifeline();
    sindri.process_group.installInterruptHandler();
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    return runCli(init.io, init.gpa, argv, init.environ_map, .stdout(), .stderr());
}

fn runCli(io: Io, gpa: Allocator, argv: []const []const u8, env: *const std.process.Environ.Map, stdout: Io.File, stderr: Io.File) !u8 {
    const t_start = sindri.trace.now(io);

    var stdout_buf: [4096]u8 = undefined;
    var stdout_file_writer: Io.File.Writer = .initStreaming(stdout, io, &stdout_buf);
    var stdout_writer = &stdout_file_writer.interface;

    var stderr_buf: [1024]u8 = undefined;
    var stderr_file_writer: Io.File.Writer = .initStreaming(stderr, io, &stderr_buf);
    var stderr_writer = &stderr_file_writer.interface;

    if (helpRequest(argv)) |request| switch (request) {
        .text => |text| {
            try stdout_writer.writeAll(text);
            try stdout_writer.flush();
            return 0;
        },
        .unknown => |name| {
            try reportArgError(gpa, stderr_writer, error.UnknownCommand, null, .{ .arg = name });
            return 2;
        },
    };
    if (argv.len >= 2 and std.mem.eql(u8, argv[1], "pin")) {
        const code = runPin(io, gpa, argv[2..], env, stdout_writer, stderr_writer) catch |err| blk: {
            try stderr_writer.print("error: {s}\n", .{@errorName(err)});
            break :blk 1;
        };
        try stdout_writer.flush();
        try stderr_writer.flush();
        return code;
    }
    if (argv.len >= 2 and std.mem.eql(u8, argv[1], "cache")) {
        const code = runCache(io, gpa, argv[2..], env, stdout_writer, stderr_writer) catch |err| blk: {
            try stderr_writer.print("error: {s}\n", .{@errorName(err)});
            break :blk 1;
        };
        try stdout_writer.flush();
        try stderr_writer.flush();
        return code;
    }

    var problem: ArgProblem = .{};
    var parsed = parseArgsReporting(gpa, argv, &problem) catch |err| {
        if (err == error.MissingCommand) {
            try stderr_writer.writeAll(full_help);
            try stderr_writer.flush();
            return 2;
        }
        try reportArgError(gpa, stderr_writer, err, if (err == error.UnknownCommand) null else argv[1], problem);
        return 2;
    };
    defer parsed.deinit(gpa);
    if (parsed.kinds.len > 0) {
        try stderr_writer.writeAll(kind_deprecation);
        try stderr_writer.flush();
    }

    var tree: sindri.progress.Tree = .{ .command = @tagName(parsed.command) };
    defer tree.stop();
    var locked_stdout_buf: [4096]u8 = undefined;
    var locked_stdout: sindri.progress.LockedWriter = .init(io, stdout, &locked_stdout_buf);
    var locked_stderr_buf: [64 * 1024]u8 = undefined;
    var locked_stderr: sindri.progress.LockedWriter = .init(io, stderr, &locked_stderr_buf);
    var locked_shared: sindri.progress.LockedWriter = .init(io, stderr, &.{});
    const shared_stderr = &locked_shared.interface;
    const progress: ?*sindri.progress.Tree = if (sindri.progress.wanted(parsed.no_progress, parsed.ci_mode, env.get("SINDRI_NO_PROGRESS")) and
        (stderr.isTty(io) catch false))
    blk: {
        if (!tree.start(io)) break :blk null;
        stdout_writer = &locked_stdout.interface;
        stderr_writer = &locked_stderr.interface;
        break :blk &tree;
    } else null;

    const bins = RuleBins.resolve(env);
    var diag = sindri.Diagnostic.init(gpa);
    defer diag.deinit();

    var profile_json: ProfileJsonFile = .{};
    profile_json.open(io, env) catch |err| {
        try stderr_writer.print("error: cannot create SINDRI_PROFILE_JSON file: {s}\n", .{@errorName(err)});
        try stderr_writer.flush();
        return 1;
    };
    defer profile_json.close(io);
    const profile: sindri.profile.Sink = .{
        .line = profileWriter(env, stderr_writer),
        .json = profile_json.writer(),
        .command = @tagName(parsed.command),
    };

    var trace: ?sindri.trace.Trace = if (parsed.trace_path != null) .init(gpa, t_start, @tagName(parsed.command)) else null;
    defer if (trace) |*t| t.deinit();
    const trace_ptr: ?*sindri.trace.Trace = if (trace) |*t| t else null;

    var event_file: BuildEventFile = .{};
    event_file.open(io, gpa, parsed.build_event_path, t_start) catch |err| {
        try stderr_writer.print("error: cannot create --build-event-file {s}: {s}\n", .{ parsed.build_event_path.?, @errorName(err) });
        try stderr_writer.flush();
        return 1;
    };
    defer event_file.close(io);
    const events_ptr = event_file.log();
    if (events_ptr) |e| startInvocation(io, gpa, e, argv, parsed);
    var failure: ?anyerror = null;

    const exit_code: u8 = switch (parsed.command) {
        .query => blk: {
            runQuery(io, gpa, parsed, env, &diag, stdout_writer, stderr_writer, shared_stderr, profile, trace_ptr, progress) catch |err| {
                failure = err;
                try printError(io, stderr_writer, err, &diag);
                break :blk 1;
            };
            break :blk 0;
        },
        .build => blk: {
            var summary = runBuild(io, gpa, parsed, env, bins, &diag, stdout_writer, stderr_writer, shared_stderr, profile, trace_ptr, events_ptr, progress) catch |err| {
                failure = err;
                try printError(io, stderr_writer, err, &diag);
                break :blk 1;
            };
            if (summary) |*s| s.deinit();
            break :blk 0;
        },
        .run, .check => blk: {
            const maybe_summary = runRun(io, gpa, parsed, env, bins, &diag, stderr_writer, shared_stderr, false, profile, trace_ptr, events_ptr, progress) catch |err| {
                failure = err;
                try printError(io, stderr_writer, err, &diag);
                break :blk 1;
            };
            var summary = maybe_summary orelse break :blk 0;
            defer summary.deinit();
            if (summary.exit_code == 0) break :blk 0;
            if (diag.get()) |msg| {
                try stderr_writer.writeAll("error: ");
                try sindri.failure_report.writeMessage(io, stderr_writer, msg);
                try stderr_writer.writeByte('\n');
                try stderr_writer.flush();
            }
            break :blk runExitCode(summary.exit_code);
        },
        .@"test" => blk: {
            const maybe_summary = runTest(io, gpa, parsed, env, bins, &diag, stderr_writer, shared_stderr, profile, trace_ptr, events_ptr, progress) catch |err| {
                failure = err;
                try printError(io, stderr_writer, err, &diag);
                break :blk 1;
            };
            var summary = maybe_summary orelse break :blk 0;
            defer summary.deinit();
            if (diag.get()) |msg| {
                try stderr_writer.writeAll("error: ");
                try sindri.failure_report.writeMessage(io, stderr_writer, msg);
                try stderr_writer.writeByte('\n');
            }
            try sindri.test_report.writeFailureLogs(io, stderr_writer, summary.results, summary.dependency_failures);
            try stderr_writer.flush();
            try sindri.test_report.writeSummary(stdout_writer, summary.results);
            try stdout_writer.flush();
            break :blk if (summary.failed()) 1 else 0;
        },
        .sync => blk: {
            const summary = runSync(io, gpa, parsed, env, bins, &diag, stdout_writer, shared_stderr, profile, trace_ptr, events_ptr, progress) catch |err| {
                failure = err;
                try printError(io, stderr_writer, err, &diag);
                break :blk 1;
            };
            break :blk if (parsed.check and summary.files > 0) 1 else 0;
        },
    };

    var final_code = exit_code;
    if (trace_ptr) |t| writeTraceFile(io, gpa, parsed.trace_path.?, t) catch |err| {
        try stderr_writer.print("error: cannot write --trace file {s}: {s}\n", .{ parsed.trace_path.?, @errorName(err) });
        try stderr_writer.flush();
        if (final_code == 0) final_code = 1;
    };
    if (events_ptr) |e| {
        e.invocationFinished(final_code, failure);
        event_file.finish() catch |err| {
            try stderr_writer.print("error: cannot write --build-event-file {s}: {s}\n", .{ parsed.build_event_path.?, @errorName(err) });
            try stderr_writer.flush();
            if (final_code == 0) final_code = 1;
        };
    }
    return final_code;
}

const BuildEventFile = struct {
    file: ?Io.File = null,
    buf: [64 * 1024]u8 = undefined,
    writer: Io.File.Writer = undefined,
    events: sindri.build_events.Log = undefined,

    fn open(self: *BuildEventFile, io: Io, gpa: Allocator, path: ?[]const u8, origin_ns: i96) !void {
        const p = path orelse return;
        const file = try Io.Dir.cwd().createFile(io, p, .{ .truncate = true });
        self.file = file;
        self.writer = .initStreaming(file, io, &self.buf);
        self.events = .init(io, gpa, origin_ns, &self.writer.interface);
        self.events.start();
    }

    fn log(self: *BuildEventFile) ?*sindri.build_events.Log {
        return if (self.file != null) &self.events else null;
    }

    fn finish(self: *BuildEventFile) !void {
        try self.events.finish();
    }

    fn close(self: *BuildEventFile, io: Io) void {
        const file = self.file orelse return;
        self.events.deinit();
        file.close(io);
        self.file = null;
    }
};

fn startInvocation(io: Io, gpa: Allocator, events: *sindri.build_events.Log, argv: []const []const u8, args: CliArgs) void {
    const start_dir = args.cwd orelse ".";
    const cwd = Io.Dir.cwd().realPathFileAlloc(io, ".", gpa) catch null;
    defer if (cwd) |p| gpa.free(p);
    const workspace = sindri.fs.findWorkspaceRoot(io, gpa, start_dir) catch null;
    defer if (workspace) |p| gpa.free(p);
    const exe = std.process.executablePathAlloc(io, gpa) catch null;
    defer if (exe) |p| gpa.free(p);
    const digest: ?[64]u8 = if (exe) |p| if (sindri.cas.hashFile(io, Io.Dir.cwd(), p)) |d| d.toHex() else |_| null else null;
    events.invocationStarted(.{
        .command = @tagName(args.command),
        .args = if (argv.len > 0) argv[1..] else argv,
        .cwd = cwd,
        .workspace = workspace,
        .start_unix_ms = @intCast(@divTrunc(Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms)),
        .sindri = .{ .executable_sha256 = if (digest) |*d| d else null },
    });
}

fn writeTraceFile(io: Io, gpa: Allocator, path: []const u8, trace: *const sindri.trace.Trace) !void {
    const file = try Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
    defer file.close(io);
    var buf: [64 * 1024]u8 = undefined;
    var file_writer: Io.File.Writer = .initStreaming(file, io, &buf);
    try trace.writeJson(gpa, &file_writer.interface);
}

const HelpTopic = struct {
    name: []const u8,
    usage: []const u8,
    sections: []const []const u8,
};

const help_topics = [_]HelpTopic{
    .{ .name = "query", .usage = usage_query, .sections = &.{ help_selectors, help_query_output, help_query_expressions, help_rules_listing, help_flags } },
    .{ .name = "build", .usage = usage_build, .sections = &.{ help_selectors, help_keep_going, help_all_rules, help_incompatible, help_flags } },
    .{ .name = "run", .usage = usage_run, .sections = &.{ help_selectors, help_run, help_keep_going, help_incompatible, help_flags } },
    .{ .name = "check", .usage = usage_check, .sections = &.{ help_selectors, help_check, help_keep_going, help_incompatible, help_flags } },
    .{ .name = "test", .usage = usage_test, .sections = &.{ help_selectors, help_test, help_incompatible, help_flags } },
    .{ .name = "sync", .usage = usage_sync, .sections = &.{ help_sync, help_flags } },
    .{ .name = "cache", .usage = usage_cache, .sections = &.{help_cache} },
    .{ .name = "pin", .usage = usage_pin, .sections = &.{help_pin} },
};

fn joinHelp(comptime usage: []const u8, comptime sections: []const []const u8) []const u8 {
    comptime {
        var text: []const u8 = "Usage:\n" ++ usage ++ "\n";
        for (sections, 0..) |section, i| text = text ++ (if (i == 0) "" else "\n") ++ section;
        return text;
    }
}

const full_help = joinHelp(
    usage_query ++ usage_build ++ usage_run ++ usage_check ++ usage_test ++ usage_sync ++ usage_cache ++ usage_pin ++ usage_help,
    &.{ help_selectors, help_query_output, help_query_expressions, help_run, help_keep_going, help_all_rules, help_rules_listing, help_check, help_test, help_incompatible, help_sync, help_cache, help_pin, help_flags, help_examples },
);

fn commandHelp(name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "help")) return full_help;
    inline for (help_topics) |topic| if (std.mem.eql(u8, name, topic.name)) return comptime joinHelp(topic.usage, topic.sections);
    return null;
}

const usage_query =
    \\  sindri query [selectors... | expression] [--output=label|json|graph|dot] [config flags]
    \\  sindri query --rules [--output=label|json]
    \\
;

const usage_build =
    \\  sindri build [selectors...] [-j <N>|-j<N>|--jobs <N>] [-k] [--skip-incompatible] [--all-rules] [remote flags] [config flags]
    \\
;

const usage_run =
    \\  sindri run   [selectors...] [-j <N>|-j<N>|--jobs <N>] [-k] [--skip-incompatible] [--dry-run] [remote flags] [config flags] [-- args...]
    \\
;

const usage_check =
    \\  sindri check [selectors...] [-j <N>|-j<N>|--jobs <N>] [-k] [--skip-incompatible] [remote flags] [config flags]
    \\
;

const usage_test =
    \\  sindri test  [selectors...] [-j <N>|-j<N>|--jobs <N>] [--flaky-attempts=<N>] [--always-run] [--skip-incompatible] [remote flags] [config flags] [-- args...]
    \\
;

const usage_sync =
    \\  sindri sync  [patterns...] [--check] [--strict] [-j <N>|-j<N>|--jobs <N>] [remote cache flags] [config flags]
    \\
;

const usage_cache =
    \\  sindri cache info | gc --max-size=<N>[K|M|G]
    \\
;

const usage_pin =
    \\  sindri pin   rules <source> | plugin <name> <source> [--from=<URL template>]
    \\
;

const usage_help =
    \\  sindri help [<command>] | <command> --help | -h | --help
    \\
;

const help_selectors =
    \\Selectors (patterns choose the universe; filters narrow it):
    \\  //pkg:target            one target (`//pkg` is short for `//pkg:<basename>`)
    \\  //pkg:all, //pkg:*      every target in a package
    \\  //pkg/...               every target in pkg and all packages beneath it
    \\  //a/*/b/...             `*` matches exactly one path segment
    \\  :t, sub:t, sub/...      relative to --cwd (default: current directory)
    \\  -<pattern>              exclude (also --exclude <pattern>); order does not matter
    \\                          needs a `/`, `:` or `*` (or `-...`); else use --exclude <pattern>
    \\  --tags <filter>         `,` = AND, `!` = NOT, `|` = OR within a term, e.g.
    \\                          --tags 'tier=1|2,owner=payments,!slow'; repeat to AND more
    \\  --provides <provider>   keep targets whose rule declares the provider (repeatable = OR),
    \\                          e.g. TestInfo, PublishInfo, ReleaseAssetInfo, ExecutableInfo
    \\  --kind <rule>           deprecated: keep targets whose rule matches (glob, repeatable = OR)
    \\  --affected[=<ref>]      keep targets whose sources, BUILD.kdl, or transitive deps
    \\                          changed since merge-base(<ref>, HEAD), uncommitted included,
    \\                          and every target whose rule declares WorkspaceInfo.
    \\                          Default ref: origin/$GITHUB_BASE_REF (CI), else origin/main
    \\  --allow-empty           an empty selection is not an error (exit 0, nothing to do)
    \\  With filters but no pattern the universe is //... . Publish and serve targets
    \\  (PublishInfo, ServeInfo) match only when named explicitly, unless --provides asks
    \\  for them. Filters pick roots; their deps are always built.
    \\
;

const help_query_output =
    \\Query output:
    \\  --output=label          matched labels, one per line (default)
    \\  --output=json           {"targets":[...],"stats":{...},"affected":{...}}
    \\  --output=graph          resolved graph JSON of the matched roots and their deps
    \\  --output=dot            Graphviz DOT of the matched targets and the edges between them
    \\
;

const help_query_expressions =
    \\Query expressions (one quoted argument; --provides/--kind/--tags/--exclude/--affected filter
    \\  the result):
    \\  deps(x[, depth])  rdeps(universe, x[, depth])  somepath(a, b)  allpaths(a, b)
    \\  owner(file, ...)  kind(rule-glob, x)  provides(provider, x)  tags('filter', x)
    \\  attr(name, value-glob, x)
    \\  affected([ref])   a + b, a union b   a ^ b, a intersect b   a - b, a except b
    \\  e.g. sindri query "rdeps(//..., //libs/zig/kdl:kdl)" --provides TestInfo
    \\
;

const help_run =
    \\Run: all selected targets are built in one scheduler pass. Then every runnable
    \\  dependency runs once (dependencies first, no args), then the selected targets run
    \\  one after another in label order with the same `-- args`, stopping at the first
    \\  non-zero exit. Every selected target must be runnable. A serve target (ServeInfo)
    \\  runs alone. --dry-run passes SINDRI_DRY_RUN=1 to every publish target (PublishInfo),
    \\  which then reports what it would do; it fails when no publish target is selected.
    \\
;

const help_keep_going =
    \\Keep going (build, run, check): -k, --keep-going
    \\  A failed or timed-out action no longer stops the build: actions that do not depend
    \\  on it still run, the ones that do are skipped. With run, a target runs unless its
    \\  build or a runnable target it depends on failed, and a failed run does not stop
    \\  the others. Every failure is reported, then a summary of what failed and what was
    \\  skipped; the exit code is non-zero. Without it, the first failure stops everything.
    \\
;

const help_all_rules =
    \\All rules (build): --all-rules compiles every rule in the rules root (each top-level
    \\  <name>.zig) besides the selected targets' rules, fetching them from the
    \\  remote cache first and uploading the ones it compiles; a rule that fails to compile
    \\  fails the build.
    \\  No selector is needed: `sindri build --all-rules` compiles the rules and builds nothing.
    \\
;

const help_rules_listing =
    \\Rules (query): --rules lists every rule with its source, one per line: the rule, then
    \\  `base`, `overlay (added)` or `overlay (overrides base)` (WORKSPACE.kdl `rules_overlay`),
    \\  then its file. It takes no selector.
    \\
;

const help_check =
    \\Check: `run` of the selected targets whose rule declares CheckInfo (format, lint, type
    \\  and drift checks), e.g. sindri check --affected; a selection without a check fails
    \\  unless --allow-empty. Hermetic checks are cached actions that run in parallel; checks
    \\  that are run steps run up to -j at a time (WorkspaceInfo ones one at a time), each
    \\  printing its output when it finishes.
    \\
;

const help_test =
    \\Test: builds and runs the selected targets whose rule declares TestInfo (bun_test,
    \\  zig_test, rust_test, smoke_test), never evaluating the others. It keeps going
    \\  after a failure like -k, prints the output of every failed test, then one line per
    \\  test (PASSED, FAILED, TIMED OUT, or SKIPPED when a dependency failed; `(cached)` when
    \\  nothing ran) and the totals; the exit code is 1 when any test did not pass.
    \\  `-- args` go to every test's run step (a cached test then re-runs, uncached).
    \\  A run step whose rule declares it does nothing without args (zig_test, bun_test,
    \\  buf) is skipped when every action of its target was a cache hit and no args were
    \\  given: the test prints `(cached, run step skipped)`. --always-run runs it anyway.
    \\  A failed or timed-out test action or run step runs again, past every cache, up to
    \\  the test's `flaky_attempts` (target child, else WORKSPACE.kdl per rule, else 1);
    \\  --flaky-attempts=<N> overrides it. A test that passes after a failed attempt is
    \\  FLAKY (exit 0), with each failed attempt's log under .sindri/logs/.
    \\
;

const help_incompatible =
    \\Incompatible actions (build, run, check, test): an action that must run on the target
    \\  platform (--os/--arch; its rule's `exec`, or the target's `runs_on "target"`) cannot
    \\  when the build executes on another one (a remote executor that does not offer it).
    \\  Run steps always run on the host, so for run, check and test a run step that must run on
    \\  the target platform cannot when the target platform is not the host.
    \\  The build then fails at the end of analysis, before anything runs, listing every such
    \\  target. --skip-incompatible skips them and what depends on them instead, named
    \\  targets included, with a notice; they are reported as incompatible (INCOMPATIBLE in
    \\  the test summary) and do not change the exit code.
    \\
;

const help_sync =
    \\Sync: runs the plugins WORKSPACE.kdl declares with a `sync` capability
    \\  (`plugin "<name>" wasm=... { sync { include ... } }`) and brings the deps of the
    \\  targets they derive (default: //...) in line with the sources, creating missing
    \\  targets; `(keep)` deps and `package { sync #false }` are left alone.
    \\  --check writes nothing, prints what would change and exits 1 on drift. Plugins
    \\  named by a label are built first, together, through the remote cache if one is set;
    \\  ones pinned by url= and sha256= are downloaded once, verified, into the store.
    \\  A rule a plugin declares but the workspace's rules lack is skipped with a warning
    \\  (`skip "<rule>"` in the plugin's `sync` block silences it); --strict fails on one.
    \\
;

const help_cache =
    \\Cache: builds keep the CAS, action cache, rule caches and toolchains in one store that
    \\  every worktree on the machine shares: $SINDRI_CACHE_DIR, else (outside CI)
    \\  ${XDG_CACHE_HOME:-~/.cache}/sindri/store/v1; SINDRI_CACHE_DIR=workspace or CI=true keep
    \\  it in <workspace>/.sindri. `cache info` prints its size; `cache gc` waits for running
    \\  builds, then deletes least recently used entries until it fits in --max-size.
    \\
;

const help_pin =
    \\Pin: points WORKSPACE.kdl's `rules { http_archive ... }`, or a `plugin "<name>"`
    \\  pinned by url=, at another published file and rewrites only its url= and sha256=.
    \\  <source> is the file's URL (checked against <URL>.sha256) or the URL of a checksum
    \\  file (`<sha256>  <file name>`, the file beside it). With --from, <source> is a version
    \\  or digest put in place of every {} in the template. It downloads and verifies the
    \\  file, prints the new rules' protocol version or the new plugin's capabilities and
    \\  their protocol versions, and warns when this Sindri does not speak one.
    \\
;

const help_flags =
    \\Config flags:  --os <os>  --arch <arch>  --feature <name>  --cwd <dir>
    \\Rules:         --rules-dir <dir> (or SINDRI_RULES_DIR) builds with a local rules checkout
    \\               instead of WORKSPACE.kdl's rules_dir or pinned rules archive; relative
    \\               to the workspace root. With it, --affected marks every target.
    \\Diagnosis:     --trace <file>  write a Chrome trace (open in Perfetto) of phases and actions
    \\Events:        --build-event-file <file>  write the build's events as they happen, one JSON
    \\               object per line (experimental; apps/sindri/docs/build-events.md)
    \\Output:        build, run, check and test print the stdout and stderr of every successful action,
    \\               executed or cached, on stderr; --no-action-output turns that off.
    \\               On a terminal, a live progress tree shows the phase and the running
    \\               actions; --no-progress, SINDRI_NO_PROGRESS=1 or --ci turn it off
    \\Remote flags:  --remote-executor=<url>  --remote-instance-name=<name>  --remote-platform=<os>-<arch>
    \\               --download-outputs=<toplevel|all|minimal> (build, run, check, test)  --ci
    \\Remote cache:  --remote-cache=<url> (or SINDRI_REMOTE_CACHE)  --no-remote-cache-upload
    \\               --remote-cache-transport=<grpc|grpc-web> (or SINDRI_REMOTE_CACHE_TRANSPORT)
    \\               --remote-cache-max-upload=<size>
    \\               actions run locally; results are reused from and uploaded to the cache.
    \\               grpc-web sends blobs over 4 MiB as plain HTTP and, by default, skips
    \\               uploading actions with an output over 95M (sizes take K, M or G).
    \\               SINDRI_REMOTE_CACHE_TOKEN is the bearer token; uploads need it.
    \\               SINDRI_REMOTE_INSTANCE_NAME stands in for --remote-instance-name.
    \\               Exclusive with --remote-executor.
    \\
;

const help_examples =
    \\Examples:
    \\  sindri query //stacks/projects/*/aws/prod/...
    \\  sindri build //stacks/projects/ledger/... -//stacks/projects/ledger/aws/sandbox/...
    \\  sindri run //stacks/projects/ledger/aws/*/us-east-1:plan
    \\  sindri test --affected=origin/main --allow-empty
    \\  sindri query --provides PublishInfo //apps/...
    \\
;

test "the --affected plugin attribution appears in the JSON output and the stderr notes" {
    const gpa = std.testing.allocator;
    var sel: sindri.selection.Selection = .{ .arena = .init(gpa), .labels = &.{"//apps/a:test"} };
    defer sel.deinit();
    sel.affected = .{
        .base_ref = "origin/main",
        .merge_base = "abc",
        .changed_files = &.{},
        .global_input = "package.json",
        .plugin_inputs = &.{
            .{ .plugin = "go", .files = &.{ "go.sum", "mods/a/go.mod" }, .packages = &.{ "", "apps/api" }, .named_targets = &.{"//:go-download"}, .targets = &.{ "//:go-download", "//apps/api:test" } },
            .{ .plugin = "go", .files = &.{"go.sum"} },
            .{ .plugin = "deps", .files = &.{"deps.lock"}, .fallback = "the plugin failed: cannot parse deps.lock" },
        },
        .workspace_targets = &.{"//:lint"},
    };

    var notes: Io.Writer.Allocating = .init(gpa);
    defer notes.deinit();
    try printAffectedNotes(selectionPluginInputs(&sel), &notes.writer);
    try std.testing.expectEqualStrings(
        \\note: --affected: plugin "go": go.sum, mods/a/go.mod: dependencies changed for <root> apps/api //:go-download (2 targets directly affected)
        \\note: --affected: plugin "go": go.sum: no target's dependencies changed
        \\note: --affected: plugin "deps": deps.lock: the plugin failed: cannot parse deps.lock; every target that reads it is affected
        \\
    , notes.written());

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try writeSelectionJson(&sel, &out.writer);
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, out.written(), .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("package.json", parsed.value.object.get("affected").?.object.get("global_input").?.string);
    try std.testing.expectEqualStrings("//:lint", parsed.value.object.get("affected").?.object.get("workspace_targets").?.array.items[0].string);
    const plugins = parsed.value.object.get("affected").?.object.get("plugin_inputs").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), plugins.len);
    try std.testing.expectEqualStrings("mods/a/go.mod", plugins[0].object.get("files").?.array.items[1].string);
    try std.testing.expectEqualStrings("//:go-download", plugins[0].object.get("named_targets").?.array.items[0].string);
    try std.testing.expectEqualStrings("//apps/api:test", plugins[0].object.get("targets").?.array.items[1].string);
    try std.testing.expectEqualStrings("the plugin failed: cannot parse deps.lock", plugins[2].object.get("fallback").?.string);
}

test "runExitCode passes an exit status through and reports a signal as 128 plus its number" {
    try std.testing.expectEqual(@as(u8, 3), runExitCode(3));
    try std.testing.expectEqual(@as(u8, 143), runExitCode(-15));
    try std.testing.expectEqual(@as(u8, 137), runExitCode(-9));
    try std.testing.expectEqual(@as(u8, 1), runExitCode(256));
}

test "parsePinArgs takes rules or plugin <name>, one source, --from, --cwd and --ci" {
    const rules = try parsePinArgs(&.{ "rules", "2.10.0", "--from=https://h.example/v{}/r.sha256", "--ci" });
    try std.testing.expect(rules.target == .rules);
    try std.testing.expectEqualStrings("2.10.0", rules.source);
    try std.testing.expectEqualStrings("https://h.example/v{}/r.sha256", rules.template.?);
    try std.testing.expect(rules.ci_mode);
    const plugin = try parsePinArgs(&.{ "plugin", "typescript", "--cwd", "/ws", "https://h.example/m.wasm" });
    try std.testing.expectEqualStrings("typescript", plugin.target.plugin);
    try std.testing.expectEqualStrings("/ws", plugin.cwd.?);
    try std.testing.expectError(error.MissingArgument, parsePinArgs(&.{"rules"}));
    try std.testing.expectError(error.MissingArgument, parsePinArgs(&.{ "plugin", "--from=x" }));
    try std.testing.expectError(error.UnexpectedArgument, parsePinArgs(&.{ "rules", "a", "b" }));
    try std.testing.expectError(error.UnknownFlag, parsePinArgs(&.{ "rules", "a", "--check" }));
    try std.testing.expectError(error.UnknownCommand, parsePinArgs(&.{"toolchain"}));
}

test "parseCacheArgs takes info, or gc with a byte size, plus --cwd and --ci" {
    const info = try parseCacheArgs(&.{ "info", "--ci", "--cwd", "/ws" });
    try std.testing.expectEqual(.info, info.action);
    try std.testing.expect(info.ci_mode);
    try std.testing.expectEqualStrings("/ws", info.cwd.?);
    const gc = try parseCacheArgs(&.{ "gc", "--max-size=2G" });
    try std.testing.expectEqual(@as(?u64, 2 << 30), gc.max_size);
    try std.testing.expectError(error.MissingFlagValue, parseCacheArgs(&.{"gc"}));
    try std.testing.expectError(error.UnknownFlag, parseCacheArgs(&.{ "info", "--max-size=1G" }));
    try std.testing.expectError(error.UnknownCommand, parseCacheArgs(&.{"clean"}));
}

test "parseArgs accepts --trace <file> on every command and rejects an empty path" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "query", "build", "run" }) |cmd| {
        const argv = [_][]const u8{ "sindri", cmd, "//a:b", "--trace", "out.json" };
        var args = try parseArgs(gpa, &argv);
        defer args.deinit(gpa);
        try std.testing.expectEqualStrings("out.json", args.trace_path.?);
    }
    {
        const argv = [_][]const u8{ "sindri", "build", "//a:b", "--trace=t.json" };
        var args = try parseArgs(gpa, &argv);
        defer args.deinit(gpa);
        try std.testing.expectEqualStrings("t.json", args.trace_path.?);
    }
    try std.testing.expectError(error.MissingFlagValue, parseArgs(gpa, &.{ "sindri", "build", "//a:b", "--trace" }));
    try std.testing.expectError(error.InvalidFlagValue, parseArgs(gpa, &.{ "sindri", "build", "//a:b", "--trace=" }));
}

test "parseArgs rejects single-dash words that name no package or target instead of excluding nothing" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "-ci", "-help", "-dry-run", "-foo", "-jx", "-j4x" }) |word| {
        var problem: ArgProblem = .{};
        try std.testing.expectError(error.BareDashWord, parseArgsReporting(gpa, &.{ "sindri", "build", "//a:b", word }, &problem));
        try std.testing.expectEqualStrings(word, problem.arg);
    }
    for ([_][]const u8{ "-affected=origin/main", "-exclude=//a:c", "-cwd=x" }) |word| {
        try std.testing.expectError(error.UnknownFlag, parseArgs(gpa, &.{ "sindri", "build", "//a:b", word }));
    }
    for ([_][]const u8{ "-//a:c", "-:c", "-sub/...", "-sub:c", "-...", "-*/x" }) |word| {
        var args = try parseArgs(gpa, &.{ "sindri", "build", "//a:b", word });
        defer args.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 2), args.patterns.len);
        try std.testing.expectEqualStrings(word, args.patterns[1]);
    }
}

test "parseArgs reads -j<N> as --jobs <N>" {
    const gpa = std.testing.allocator;
    var args = try parseArgs(gpa, &.{ "sindri", "build", "//a:b", "-j12" });
    defer args.deinit(gpa);
    try std.testing.expectEqual(@as(?usize, 12), args.jobs);
    try std.testing.expectEqual(@as(usize, 1), args.patterns.len);
    try std.testing.expectError(error.InvalidFlagValue, parseArgs(gpa, &.{ "sindri", "build", "//a:b", "-j0" }));
    try std.testing.expectError(error.UnknownFlag, parseArgs(gpa, &.{ "sindri", "query", "//a:b", "-j4" }));
}

test "parseArgs takes sync with no pattern, --check, --exclude, --trace and the remote cache flags, and rejects selection and executor flags" {
    const gpa = std.testing.allocator;
    {
        const argv = [_][]const u8{ "sindri", "sync", "--check", "--exclude", "//libs/old/..." };
        var args = try parseArgs(gpa, &argv);
        defer args.deinit(gpa);
        try std.testing.expectEqual(Command.sync, args.command);
        try std.testing.expect(args.check);
        try std.testing.expect(!args.strict);
        try std.testing.expectEqual(0, args.patterns.len);
        try std.testing.expectEqualStrings("//libs/old/...", args.excludes[0]);
    }
    {
        const argv = [_][]const u8{ "sindri", "sync", "--check", "--remote-cache=grpc://c", "--no-remote-cache-upload", "--remote-cache-transport=grpc-web", "--remote-instance-name=ci", "--trace", "t.json" };
        var args = try parseArgs(gpa, &argv);
        defer args.deinit(gpa);
        try std.testing.expectEqualStrings("grpc://c", args.remote_cache.?);
        try std.testing.expect(args.no_remote_cache_upload);
        try std.testing.expectEqual(sindri.remote.grpc.Wire.grpc_web, args.remote_cache_wire.?);
        try std.testing.expectEqualStrings("ci", args.remote_instance_name);
        try std.testing.expectEqualStrings("t.json", args.trace_path.?);
    }
    for ([_][]const u8{ "--tags=ci", "--affected", "--kind=ts_library", "--provides=TestInfo", "--remote-executor=grpc://e", "--remote-platform=linux-x64", "--ci", "--download-outputs=all", "--download-outputs=toplevel", "--output=json", "--allow-empty" }) |flag| {
        const argv = [_][]const u8{ "sindri", "sync", flag };
        try std.testing.expectError(error.UnknownFlag, parseArgs(gpa, &argv));
    }
    {
        var args = try parseArgs(gpa, &.{ "sindri", "sync", "--strict", "--check" });
        defer args.deinit(gpa);
        try std.testing.expect(args.strict);
        try std.testing.expect(args.check);
    }
    try std.testing.expectError(error.UnknownFlag, parseArgs(gpa, &.{ "sindri", "build", "//a:b", "--strict" }));
    const build_check = [_][]const u8{ "sindri", "build", "//a:b", "--check" };
    try std.testing.expectError(error.UnknownFlag, parseArgs(gpa, &build_check));
}

test "parseArgs parses query, build, and run commands with -j and -- trailing args" {
    const gpa = std.testing.allocator;

    {
        const argv = [_][]const u8{
            "sindri",
            "query",
            "//apps/api:server",
            "--os",
            "linux",
            "--arch",
            "x86_64",
            "--feature",
            "io_uring",
            "--feature",
            "tls",
        };
        var args = try parseArgs(gpa, &argv);
        defer args.deinit(gpa);
        try std.testing.expectEqual(Command.query, args.command);
        try std.testing.expectEqualStrings("//apps/api:server", args.patterns[0]);
        try std.testing.expectEqualStrings("linux", args.os);
        try std.testing.expectEqualStrings("x86_64", args.arch);
        try std.testing.expectEqual(@as(usize, 2), args.features.len);
        try std.testing.expectEqualStrings("io_uring", args.features[0]);
        try std.testing.expectEqualStrings("tls", args.features[1]);
    }

    {
        const argv = [_][]const u8{ "sindri", "build", "//apps/c:out", "-j", "4" };
        var args = try parseArgs(gpa, &argv);
        defer args.deinit(gpa);
        try std.testing.expectEqual(Command.build, args.command);
        try std.testing.expectEqualStrings("//apps/c:out", args.patterns[0]);
        try std.testing.expectEqual(@as(?usize, 4), args.jobs);
    }

    {
        const argv = [_][]const u8{
            "sindri",
            "run",
            "//stacks/demo:deploy",
            "-j",
            "2",
            "--",
            "preview",
            "--diff",
        };
        var args = try parseArgs(gpa, &argv);
        defer args.deinit(gpa);
        try std.testing.expectEqual(Command.run, args.command);
        try std.testing.expectEqualStrings("//stacks/demo:deploy", args.patterns[0]);
        try std.testing.expectEqual(@as(?usize, 2), args.jobs);
        try std.testing.expectEqual(@as(usize, 2), args.run_args.len);
        try std.testing.expectEqualStrings("preview", args.run_args[0]);
        try std.testing.expectEqualStrings("--diff", args.run_args[1]);
    }

    {
        const argv = [_][]const u8{
            "sindri",
            "build",
            "//apps/c:out",
            "--remote-executor=http://127.0.0.1:50051",
            "--remote-instance-name=ci-prod",
            "--remote-platform=linux-x86_64",
            "--download-outputs=all",
            "--ci",
            "--jobs=8",
        };
        var args = try parseArgs(gpa, &argv);
        defer args.deinit(gpa);
        try std.testing.expectEqual(Command.build, args.command);
        try std.testing.expectEqualStrings("http://127.0.0.1:50051", args.remote_executor.?);
        try std.testing.expectEqualStrings("ci-prod", args.remote_instance_name);
        try std.testing.expectEqualStrings("linux", args.remote_platform.?.os);
        try std.testing.expectEqualStrings("x86_64", args.remote_platform.?.arch);
        try std.testing.expectEqual(sindri.pipeline.DownloadOutputs.all, args.download_outputs);
        try std.testing.expect(args.ci_mode);
        try std.testing.expectEqual(@as(?usize, 8), args.jobs);
    }
}

test "parseArgs takes test with selectors, filters and trailing args, and rejects --check" {
    const gpa = std.testing.allocator;
    var args = try parseArgs(gpa, &.{ "sindri", "test", "//libs/...", "-//libs/zig/...", "--tags", "tier=1", "-j", "2", "--", "--filter", "x" });
    defer args.deinit(gpa);
    try std.testing.expectEqual(Command.@"test", args.command);
    try std.testing.expectEqual(@as(usize, 2), args.patterns.len);
    try std.testing.expectEqualStrings("tier=1", args.tag_filters[0]);
    try std.testing.expectEqual(@as(?usize, 2), args.jobs);
    try std.testing.expectEqual(@as(usize, 2), args.run_args.len);
    try std.testing.expectEqualStrings("--filter", args.run_args[0]);
    var filter_only = try parseArgs(gpa, &.{ "sindri", "test", "--affected" });
    defer filter_only.deinit(gpa);
    try std.testing.expect(filter_only.affected != null);
    try std.testing.expectError(error.MissingTarget, parseArgs(gpa, &.{ "sindri", "test" }));
    try std.testing.expectError(error.UnknownFlag, parseArgs(gpa, &.{ "sindri", "test", "//a:b", "--check" }));
    try std.testing.expectError(error.UnknownFlag, parseArgs(gpa, &.{ "sindri", "build", "//a:b", "--", "x" }));
}

test "parseArgs takes repeated --provides as a filter that stands in for a pattern" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "query", "build", "run", "test" }) |cmd| {
        var args = try parseArgs(gpa, &.{ "sindri", cmd, "--provides", "TestInfo", "--provides=PublishInfo" });
        defer args.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 0), args.patterns.len);
        try std.testing.expectEqualStrings("TestInfo", args.providers[0]);
        try std.testing.expectEqualStrings("PublishInfo", args.providers[1]);
    }
    try std.testing.expectError(error.InvalidFlagValue, parseArgs(gpa, &.{ "sindri", "query", "--provides=" }));
    try std.testing.expectError(error.MissingFlagValue, parseArgs(gpa, &.{ "sindri", "query", "--provides" }));
}

test "parseArgs takes --rules for query only, without a selector" {
    const gpa = std.testing.allocator;
    var bare = try parseArgs(gpa, &.{ "sindri", "query", "--rules" });
    defer bare.deinit(gpa);
    try std.testing.expect(bare.list_rules);
    var json = try parseArgs(gpa, &.{ "sindri", "query", "--rules", "--output=json" });
    defer json.deinit(gpa);
    try std.testing.expectEqual(OutputFormat.json, json.output);
    try std.testing.expectError(error.UnknownFlag, parseArgs(gpa, &.{ "sindri", "build", "--rules" }));
    try std.testing.expectError(error.RulesListingTakesNoSelector, parseArgs(gpa, &.{ "sindri", "query", "--rules", "//a:b" }));
    try std.testing.expectError(error.RulesListingTakesNoSelector, parseArgs(gpa, &.{ "sindri", "query", "--rules", "--output=dot" }));
}

test "parseArgs takes --all-rules for build only, with or without a selector" {
    const gpa = std.testing.allocator;
    var bare = try parseArgs(gpa, &.{ "sindri", "build", "--all-rules" });
    defer bare.deinit(gpa);
    try std.testing.expect(bare.all_rules);
    try std.testing.expectEqual(@as(usize, 0), bare.patterns.len);
    try std.testing.expect(!selectsTargets(bare));
    var with_pattern = try parseArgs(gpa, &.{ "sindri", "build", "//a:b", "--all-rules" });
    defer with_pattern.deinit(gpa);
    try std.testing.expect(with_pattern.all_rules);
    try std.testing.expect(selectsTargets(with_pattern));
    var excluded = try parseArgs(gpa, &.{ "sindri", "build", "--all-rules", "-//a:b" });
    defer excluded.deinit(gpa);
    try std.testing.expect(!selectsTargets(excluded));
    var plain = try parseArgs(gpa, &.{ "sindri", "build", "//a:b" });
    defer plain.deinit(gpa);
    try std.testing.expect(!plain.all_rules);
    try std.testing.expectError(error.MissingTarget, parseArgs(gpa, &.{ "sindri", "build" }));
    for ([_][]const u8{ "query", "run", "check", "test", "sync" }) |cmd| {
        try std.testing.expectError(error.UnknownFlag, parseArgs(gpa, &.{ "sindri", cmd, "//a:b", "--all-rules" }));
    }
}

test "parseArgs takes -k and --keep-going for build, run and test only" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "-k", "--keep-going" }) |flag| {
        var build = try parseArgs(gpa, &.{ "sindri", "build", "//a:b", flag });
        defer build.deinit(gpa);
        try std.testing.expect(build.keep_going);
        var run = try parseArgs(gpa, &.{ "sindri", "run", flag, "//a:b", "--", "-k" });
        defer run.deinit(gpa);
        try std.testing.expect(run.keep_going);
        try std.testing.expectEqualStrings("-k", run.run_args[0]);
        var t = try parseArgs(gpa, &.{ "sindri", "test", "//a:b", flag });
        defer t.deinit(gpa);
        try std.testing.expectError(error.UnknownFlag, parseArgs(gpa, &.{ "sindri", "query", "//a:b", flag }));
        try std.testing.expectError(error.UnknownFlag, parseArgs(gpa, &.{ "sindri", "sync", flag }));
    }
    var plain = try parseArgs(gpa, &.{ "sindri", "build", "//a:b" });
    defer plain.deinit(gpa);
    try std.testing.expect(!plain.keep_going);
}

test "parseArgs takes --skip-incompatible for build, run, check and test only" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "build", "run", "check", "test" }) |cmd| {
        var args = try parseArgs(gpa, &.{ "sindri", cmd, "//a:b", "--skip-incompatible" });
        defer args.deinit(gpa);
        try std.testing.expect(args.skip_incompatible);
        var plain = try parseArgs(gpa, &.{ "sindri", cmd, "//a:b" });
        defer plain.deinit(gpa);
        try std.testing.expect(!plain.skip_incompatible);
    }
    try std.testing.expectError(error.UnknownFlag, parseArgs(gpa, &.{ "sindri", "query", "//a:b", "--skip-incompatible" }));
    try std.testing.expectError(error.UnknownFlag, parseArgs(gpa, &.{ "sindri", "sync", "--skip-incompatible" }));
}

test "writeBuildSummary marks incompatible roots and counts their actions" {
    var buf: Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    var summary: sindri.BuildSummary = .{
        .arena = .init(std.testing.allocator),
        .root_labels = &.{ "//a:lib", "//n:native" },
        .stats = .{ .total_actions = 3, .executed = 1, .incompatible = 2 },
        .materialized_outputs = &.{},
        .root_outputs = &.{},
        .incompatible_roots = &.{"//n:native"},
    };
    defer summary.arena.deinit();
    try writeBuildSummary(&buf.writer, &summary);
    try std.testing.expectEqualStrings(
        \\built //a:lib
        \\incompatible //n:native
        \\2 targets (3 actions: 1 executed, 0 cached, 2 incompatible)
        \\
    , buf.written());
    buf.clearRetainingCapacity();
    summary.root_labels = &.{"//a:lib"};
    summary.incompatible_roots = &.{};
    summary.stats = .{ .total_actions = 1, .cache_hits = 1 };
    try writeBuildSummary(&buf.writer, &summary);
    try std.testing.expectEqualStrings("built //a:lib (1 actions: 0 executed, 1 cached)\n", buf.written());
}

test "parseArgs takes --flaky-attempts on test only" {
    const gpa = std.testing.allocator;
    for ([_][]const []const u8{
        &.{ "sindri", "test", "//a:b", "--flaky-attempts=3" },
        &.{ "sindri", "test", "--flaky-attempts", "3", "//a:b" },
    }) |argv| {
        var args = try parseArgs(gpa, argv);
        defer args.deinit(gpa);
        try std.testing.expectEqual(@as(?u32, 3), args.flaky_attempts);
    }
    var default = try parseArgs(gpa, &.{ "sindri", "test", "//a:b" });
    defer default.deinit(gpa);
    try std.testing.expectEqual(@as(?u32, null), default.flaky_attempts);
    for ([_][]const u8{ "0", "x", "-1", "101" }) |bad| {
        const flag = try std.fmt.allocPrint(gpa, "--flaky-attempts={s}", .{bad});
        defer gpa.free(flag);
        try std.testing.expectError(error.InvalidFlagValue, parseArgs(gpa, &.{ "sindri", "test", "//a:b", flag }));
    }
    for ([_][]const u8{ "build", "run" }) |cmd| {
        try std.testing.expectError(error.UnknownFlag, parseArgs(gpa, &.{ "sindri", cmd, "//a:b", "--flaky-attempts=2" }));
    }
}

test "parseArgs takes --always-run on test only" {
    const gpa = std.testing.allocator;
    var args = try parseArgs(gpa, &.{ "sindri", "test", "//a:b", "--always-run" });
    defer args.deinit(gpa);
    try std.testing.expect(args.always_run);
    var default = try parseArgs(gpa, &.{ "sindri", "test", "//a:b" });
    defer default.deinit(gpa);
    try std.testing.expect(!default.always_run);
    for ([_][]const u8{ "build", "run", "check" }) |cmd| {
        try std.testing.expectError(error.UnknownFlag, parseArgs(gpa, &.{ "sindri", cmd, "//a:b", "--always-run" }));
    }
}

test "parseArgs takes check like run, without trailing args or --dry-run" {
    const gpa = std.testing.allocator;
    var args = try parseArgs(gpa, &.{ "sindri", "check", "--affected", "-k", "-j", "4" });
    defer args.deinit(gpa);
    try std.testing.expectEqual(Command.check, args.command);
    try std.testing.expect(args.keep_going);
    try std.testing.expectError(error.UnknownFlag, parseArgs(gpa, &.{ "sindri", "check", "//a:b", "--", "-x" }));
    try std.testing.expectError(error.UnknownFlag, parseArgs(gpa, &.{ "sindri", "check", "//a:b", "--dry-run" }));
    try std.testing.expectError(error.MissingTarget, parseArgs(gpa, &.{ "sindri", "check" }));
}

test "parseArgs takes --dry-run on run only" {
    const gpa = std.testing.allocator;
    var args = try parseArgs(gpa, &.{ "sindri", "run", "--dry-run", "//a:publish", "--", "--tag", "next" });
    defer args.deinit(gpa);
    try std.testing.expect(args.dry_run);
    try std.testing.expectEqual(@as(usize, 2), args.run_args.len);
    for ([_][]const u8{ "query", "build", "test", "sync" }) |cmd| {
        try std.testing.expectError(error.UnknownFlag, parseArgs(gpa, &.{ "sindri", cmd, "//a:b", "--dry-run" }));
    }
}

test "parseArgs takes --no-progress on every command" {
    const gpa = std.testing.allocator;
    for ([_][]const []const u8{
        &.{ "sindri", "query", "//a:b", "--no-progress" },
        &.{ "sindri", "build", "//a:b", "--no-progress" },
        &.{ "sindri", "run", "//a:b", "--no-progress" },
        &.{ "sindri", "test", "//a:b", "--no-progress" },
        &.{ "sindri", "sync", "--no-progress" },
    }) |argv| {
        var args = try parseArgs(gpa, argv);
        defer args.deinit(gpa);
        try std.testing.expect(args.no_progress);
    }
    var default = try parseArgs(gpa, &.{ "sindri", "build", "//a:b" });
    defer default.deinit(gpa);
    try std.testing.expect(!default.no_progress);
}

test "parseArgs takes --no-action-output on build and run only" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "build", "run" }) |cmd| {
        var args = try parseArgs(gpa, &.{ "sindri", cmd, "//a:b", "--no-action-output" });
        defer args.deinit(gpa);
        try std.testing.expect(args.no_action_output);
    }
    var default = try parseArgs(gpa, &.{ "sindri", "build", "//a:b" });
    defer default.deinit(gpa);
    try std.testing.expect(!default.no_action_output);
    try std.testing.expectError(error.UnknownFlag, parseArgs(gpa, &.{ "sindri", "query", "//a:b", "--no-action-output" }));
    try std.testing.expectError(error.UnknownFlag, parseArgs(gpa, &.{ "sindri", "sync", "--no-action-output" }));
}

test "parseArgs takes --remote-cache and --no-remote-cache-upload and rejects them with --remote-executor" {
    const gpa = std.testing.allocator;
    var args = try parseArgs(gpa, &.{ "sindri", "build", "//a:b", "--remote-cache=http://cache:50051", "--no-remote-cache-upload" });
    defer args.deinit(gpa);
    try std.testing.expectEqualStrings("http://cache:50051", args.remote_cache.?);
    try std.testing.expect(args.no_remote_cache_upload);

    try std.testing.expectError(error.ConflictingRemoteFlags, parseArgs(gpa, &.{ "sindri", "build", "//a:b", "--remote-cache=http://c", "--remote-executor=http://e" }));
    try std.testing.expectError(error.UnknownFlag, parseArgs(gpa, &.{ "sindri", "query", "//a:b", "--remote-cache=http://c" }));
    try std.testing.expectError(error.InvalidFlagValue, parseArgs(gpa, &.{ "sindri", "build", "//a:b", "--remote-cache=" }));
}

test "parseArgs takes --remote-cache-transport and --remote-cache-max-upload" {
    const gpa = std.testing.allocator;
    var args = try parseArgs(gpa, &.{ "sindri", "build", "//a:b", "--remote-cache-transport=grpc-web", "--remote-cache-max-upload", "64M" });
    defer args.deinit(gpa);
    try std.testing.expectEqual(@as(?sindri.remote.grpc.Wire, .grpc_web), args.remote_cache_wire);
    try std.testing.expectEqual(@as(?u64, 64 * 1024 * 1024), args.remote_cache_max_upload);

    var default = try parseArgs(gpa, &.{ "sindri", "build", "//a:b" });
    defer default.deinit(gpa);
    try std.testing.expectEqual(@as(?sindri.remote.grpc.Wire, null), default.remote_cache_wire);
    try std.testing.expectEqual(@as(?u64, null), default.remote_cache_max_upload);

    try std.testing.expectError(error.InvalidFlagValue, parseArgs(gpa, &.{ "sindri", "build", "//a:b", "--remote-cache-transport=http" }));
    try std.testing.expectError(error.InvalidFlagValue, parseArgs(gpa, &.{ "sindri", "build", "//a:b", "--remote-cache-max-upload=lots" }));
    try std.testing.expectError(error.UnknownFlag, parseArgs(gpa, &.{ "sindri", "query", "//a:b", "--remote-cache-transport=grpc" }));
}

test "parseByteSize reads plain and binary-suffixed sizes and rejects overflow" {
    try std.testing.expectEqual(@as(?u64, 1000), parseByteSize("1000"));
    try std.testing.expectEqual(@as(?u64, 512 * 1024), parseByteSize("512K"));
    try std.testing.expectEqual(@as(?u64, 95 * 1024 * 1024), parseByteSize("95m"));
    try std.testing.expectEqual(@as(?u64, 2 * 1024 * 1024 * 1024), parseByteSize("2G"));
    try std.testing.expectEqual(@as(?u64, null), parseByteSize(""));
    try std.testing.expectEqual(@as(?u64, null), parseByteSize("M"));
    try std.testing.expectEqual(@as(?u64, null), parseByteSize("-1"));
    try std.testing.expectEqual(@as(?u64, null), parseByteSize("17179869184G"));
}

test "remoteConfig: the flag wins over SINDRI_REMOTE_CACHE, and only a token enables uploads" {
    const gpa = std.testing.allocator;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    var diag = sindri.Diagnostic.init(gpa);
    defer diag.deinit();

    var plain = try parseArgs(gpa, &.{ "sindri", "build", "//a:b" });
    defer plain.deinit(gpa);
    try std.testing.expect(!(try remoteConfig(plain, &env, &diag)).cache.enabled());

    try env.put("SINDRI_REMOTE_CACHE", "https://from-env");
    try std.testing.expectEqualStrings("https://from-env", (try remoteConfig(plain, &env, &diag)).cache.endpoint.?);
    try std.testing.expect(!(try remoteConfig(plain, &env, &diag)).cache.upload);

    var flag = try parseArgs(gpa, &.{ "sindri", "build", "//a:b", "--remote-cache=https://from-flag" });
    defer flag.deinit(gpa);
    try std.testing.expectEqualStrings("https://from-flag", (try remoteConfig(flag, &env, &diag)).cache.endpoint.?);

    var exec = try parseArgs(gpa, &.{ "sindri", "build", "//a:b", "--remote-executor=http://exec" });
    defer exec.deinit(gpa);
    try std.testing.expect(!(try remoteConfig(exec, &env, &diag)).cache.enabled());

    try std.testing.expectEqual(@as(?[]const u8, null), (try remoteConfig(plain, &env, &diag)).cache.token);
    try env.put("SINDRI_REMOTE_CACHE_TOKEN", "secret");
    try std.testing.expect((try remoteConfig(plain, &env, &diag)).cache.upload);
    try std.testing.expectEqualStrings("secret", (try remoteConfig(plain, &env, &diag)).cache.token.?);
    var no_upload = try parseArgs(gpa, &.{ "sindri", "build", "//a:b", "--no-remote-cache-upload" });
    defer no_upload.deinit(gpa);
    try std.testing.expect(!(try remoteConfig(no_upload, &env, &diag)).cache.upload);

    var cleartext = try parseArgs(gpa, &.{ "sindri", "build", "//a:b", "--remote-cache=http://cache.example.com" });
    defer cleartext.deinit(gpa);
    try std.testing.expectError(error.CleartextBearerToken, remoteConfig(cleartext, &env, &diag));
    try std.testing.expect(std.mem.indexOf(u8, diag.get().?, "secret") == null);
    var loopback = try parseArgs(gpa, &.{ "sindri", "build", "//a:b", "--remote-cache=http://localhost:8787" });
    defer loopback.deinit(gpa);
    try std.testing.expectEqualStrings("secret", (try remoteConfig(loopback, &env, &diag)).cache.token.?);
}

test "remoteConfig: transport and instance name come from the environment unless a flag or --remote-executor is given" {
    const gpa = std.testing.allocator;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    var diag = sindri.Diagnostic.init(gpa);
    defer diag.deinit();

    var plain = try parseArgs(gpa, &.{ "sindri", "build", "//a:b" });
    defer plain.deinit(gpa);
    try std.testing.expectEqual(sindri.remote.grpc.Wire.grpc, (try remoteConfig(plain, &env, &diag)).cache.wire);
    try std.testing.expectEqualStrings("", (try remoteConfig(plain, &env, &diag)).instance_name);

    try env.put("SINDRI_REMOTE_CACHE_TRANSPORT", "grpc-web");
    try env.put("SINDRI_REMOTE_INSTANCE_NAME", "main");
    try std.testing.expectEqual(sindri.remote.grpc.Wire.grpc_web, (try remoteConfig(plain, &env, &diag)).cache.wire);
    try std.testing.expectEqualStrings("main", (try remoteConfig(plain, &env, &diag)).instance_name);

    var flags = try parseArgs(gpa, &.{ "sindri", "build", "//a:b", "--remote-cache-transport=grpc", "--remote-instance-name=other" });
    defer flags.deinit(gpa);
    try std.testing.expectEqual(sindri.remote.grpc.Wire.grpc, (try remoteConfig(flags, &env, &diag)).cache.wire);
    try std.testing.expectEqualStrings("other", (try remoteConfig(flags, &env, &diag)).instance_name);

    var exec = try parseArgs(gpa, &.{ "sindri", "build", "//a:b", "--remote-executor=http://exec" });
    defer exec.deinit(gpa);
    try std.testing.expectEqualStrings("", (try remoteConfig(exec, &env, &diag)).instance_name);

    try env.put("SINDRI_REMOTE_CACHE_TRANSPORT", "http");
    try std.testing.expectError(error.InvalidRemoteCacheTransport, remoteConfig(plain, &env, &diag));
    try std.testing.expect(diag.get() != null);
    try std.testing.expect((try remoteConfig(exec, &env, &diag)).endpoint != null);
}

test "remoteConfig: SINDRI_REQUIRE_SANDBOX set to anything but empty or 0 requires the sandbox" {
    const gpa = std.testing.allocator;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    var diag = sindri.Diagnostic.init(gpa);
    defer diag.deinit();
    var plain = try parseArgs(gpa, &.{ "sindri", "test", "//..." });
    defer plain.deinit(gpa);

    try std.testing.expect(!(try remoteConfig(plain, &env, &diag)).require_sandbox);
    for ([_][]const u8{ "", "0" }) |off| {
        try env.put("SINDRI_REQUIRE_SANDBOX", off);
        try std.testing.expect(!(try remoteConfig(plain, &env, &diag)).require_sandbox);
    }
    for ([_][]const u8{ "1", "true" }) |on| {
        try env.put("SINDRI_REQUIRE_SANDBOX", on);
        try std.testing.expect((try remoteConfig(plain, &env, &diag)).require_sandbox);
    }
}

test "resolveZigBin prefers a non-empty SINDRI_ZIG over PATH zig" {
    const gpa = std.testing.allocator;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try std.testing.expectEqualStrings("zig", resolveZigBin(&env));
    try env.put("SINDRI_ZIG", "");
    try std.testing.expectEqualStrings("zig", resolveZigBin(&env));
    try env.put("SINDRI_ZIG", "/opt/zig/zig");
    try std.testing.expectEqualStrings("/opt/zig/zig", RuleBins.resolve(&env).zig);
}

fn runQueryForTest(io: Io, gpa: Allocator, argv: []const []const u8) ![]u8 {
    const streams = try runQueryStreamsForTest(io, gpa, argv);
    gpa.free(streams.stderr);
    return streams.stdout;
}

const QueryStreams = struct { stdout: []u8, stderr: []u8 };

fn runQueryStreamsForTest(io: Io, gpa: Allocator, argv: []const []const u8) !QueryStreams {
    var args = try parseArgs(gpa, argv);
    defer args.deinit(gpa);
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    var diag = sindri.Diagnostic.init(gpa);
    defer diag.deinit();
    var notes: Io.Writer.Allocating = .init(gpa);
    defer notes.deinit();
    try runQuery(io, gpa, args, &env, &diag, &out.writer, &notes.writer, &notes.writer, .{}, null, null);
    const stdout = try out.toOwnedSlice();
    errdefer gpa.free(stdout);
    return .{ .stdout = stdout, .stderr = try notes.toOwnedSlice() };
}

fn gitWorkspaceForTest(io: Io, gpa: Allocator, tmp: *std.testing.TmpDir, files: []const [2][]const u8) ![:0]u8 {
    for (files) |f| {
        if (Io.Dir.path.dirname(f[0])) |d| try tmp.dir.createDirPath(io, d);
        try tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
    }
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    errdefer gpa.free(root);
    const git = [_][]const []const u8{
        &.{ "git", "init", "-q", "-b", "main" },
        &.{ "git", "add", "-A" },
        &.{ "git", "-c", "user.email=t@t", "-c", "user.name=t", "-c", "commit.gpgsign=false", "commit", "-qm", "init" },
    };
    for (git) |argv| {
        const res = std.process.run(gpa, io, .{ .argv = argv, .cwd = .{ .path = root } }) catch return error.SkipZigTest;
        gpa.free(res.stdout);
        gpa.free(res.stderr);
        if (!res.term.success()) return error.SkipZigTest;
    }
    return root;
}

test "query succeeds on a graph with a visibility violation for every output and query form, while build still fails" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try gitWorkspaceForTest(io, gpa, &tmp, &.{
        .{ "WORKSPACE.kdl", "visibility {\n    allow_deps from=\"apps/**\" to=\"libs/**\"\n}\n" },
        .{ "libs/a/BUILD.kdl", "zig_library \"a\" {\n    srcs \"a.zig\"\n    deps \"//apps/b:b\"\n}\n" },
        .{ "libs/a/a.zig", "" },
        .{ "apps/b/BUILD.kdl", "zig_library \"b\" {\n    srcs \"b.zig\"\n}\n" },
        .{ "apps/b/b.zig", "" },
    });
    defer gpa.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "libs/a/a.zig", .data = "pub const x = 1;\n" });

    const queries = [_][]const []const u8{
        &.{"//libs/a:a"},
        &.{ "--affected=HEAD", "//libs/..." },
        &.{"deps(//libs/a:a)"},
        &.{"affected(HEAD)"},
    };
    for (queries) |q| for ([_][]const u8{ "--output=label", "--output=json", "--output=graph", "--output=dot" }) |output| {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        try argv.appendSlice(gpa, &.{ "sindri", "query", "--cwd", root, output });
        try argv.appendSlice(gpa, q);
        const out = runQueryForTest(io, gpa, argv.items) catch |err| {
            std.debug.print("query {s} {s} failed\n", .{ q[q.len - 1], output });
            return err;
        };
        defer gpa.free(out);
        try std.testing.expect(std.mem.find(u8, out, "//libs/a:a") != null);
    };

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    var diag = sindri.Diagnostic.init(gpa);
    defer diag.deinit();
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var args = try parseArgs(gpa, &.{ "sindri", "build", "--cwd", root, "--affected=HEAD", "//libs/..." });
    defer args.deinit(gpa);
    try std.testing.expectError(error.VisibilityViolation, runBuild(io, gpa, args, &env, .{}, &diag, &out.writer, &out.writer, &out.writer, .{}, null, null, null));
}

test "pattern and expression queries print a plugin's --affected fallback as a note on stderr" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try gitWorkspaceForTest(io, gpa, &tmp, &.{
        .{ "WORKSPACE.kdl", "plugin \"deps\" wasm=\"tools/garbage.wasm\" {\n    affected \"**/deps.lock\"\n}\n" },
        .{ "tools/garbage.wasm", "not a wasm module" },
        .{ "deps.lock", "m1 1\n" },
        .{ "BUILD.kdl", "lib \"lock\" {\n    srcs \"deps.lock\"\n}\n" },
        .{ "libs/b/BUILD.kdl", "lib \"b\" {\n}\n" },
    });
    defer gpa.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "deps.lock", .data = "m1 2\n" });

    const pattern = try runQueryStreamsForTest(io, gpa, &.{ "sindri", "query", "--cwd", root, "--affected=HEAD", "//..." });
    defer gpa.free(pattern.stdout);
    defer gpa.free(pattern.stderr);
    const expression = try runQueryStreamsForTest(io, gpa, &.{ "sindri", "query", "--cwd", root, "affected(HEAD)" });
    defer gpa.free(expression.stdout);
    defer gpa.free(expression.stderr);

    try std.testing.expect(std.mem.startsWith(u8, pattern.stderr, "note: --affected: plugin \"deps\": deps.lock: "));
    try std.testing.expect(std.mem.endsWith(u8, pattern.stderr, "; every target that reads it is affected\n"));
    try std.testing.expectEqualStrings("//:lock\n", pattern.stdout);
    try std.testing.expectEqualStrings(pattern.stderr, expression.stderr);
    try std.testing.expectEqualStrings(pattern.stdout, expression.stdout);
}

test "runQuery --affected writes the same graph and dot as querying the affected targets" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const files = [_][2][]const u8{
        .{ "WORKSPACE.kdl", "" },
        .{ "libs/a/BUILD.kdl", "zig_library \"a\" {\n    srcs \"a.zig\"\n}\n" },
        .{ "libs/a/a.zig", "" },
        .{ "apps/b/BUILD.kdl", "zig_binary \"b\" {\n    srcs \"b.zig\"\n    deps \"//libs/a:a\"\n}\n" },
        .{ "apps/b/b.zig", "" },
        .{ "apps/c/BUILD.kdl", "zig_binary \"c\" {\n    srcs \"c.zig\"\n}\n" },
        .{ "apps/c/c.zig", "" },
        .{ "notes.txt", "" },
    };
    for (files) |f| {
        if (Io.Dir.path.dirname(f[0])) |d| try tmp.dir.createDirPath(io, d);
        try tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
    }
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const git = [_][]const []const u8{
        &.{ "git", "init", "-q", "-b", "main" },
        &.{ "git", "add", "-A" },
        &.{ "git", "-c", "user.email=t@t", "-c", "user.name=t", "-c", "commit.gpgsign=false", "commit", "-qm", "init" },
    };
    for (git) |argv| {
        const res = std.process.run(gpa, io, .{ .argv = argv, .cwd = .{ .path = root } }) catch return error.SkipZigTest;
        gpa.free(res.stdout);
        gpa.free(res.stderr);
        if (!res.term.success()) return error.SkipZigTest;
    }

    const universe = [_][]const u8{ "//libs/a:a", "//apps/b:b", "//apps/c:c" };
    try tmp.dir.writeFile(io, .{ .sub_path = "libs/a/a.zig", .data = "pub const x = 1;\n" });
    for ([_][]const u8{ "--output=graph", "--output=dot" }) |output| {
        const affected = try runQueryForTest(io, gpa, &(.{ "sindri", "query", "--cwd", root, "--affected=HEAD", output } ++ universe));
        defer gpa.free(affected);
        const direct = try runQueryForTest(io, gpa, &.{ "sindri", "query", "--cwd", root, output, "//apps/b:b", "//libs/a:a" });
        defer gpa.free(direct);
        try std.testing.expectEqualStrings(direct, affected);
        try std.testing.expect(std.mem.find(u8, affected, "//apps/c:c") == null);
    }

    try tmp.dir.writeFile(io, .{ .sub_path = "libs/a/a.zig", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "changed\n" });
    const empty = [_][2][]const u8{
        .{ "--output=graph", "{\"root\":null,\"roots\":[],\"targets\":[]}\n" },
        .{ "--output=dot", "digraph sindri {\n}\n" },
    };
    for (empty) |e| {
        const out = try runQueryForTest(io, gpa, &(.{ "sindri", "query", "--cwd", root, "--affected=HEAD", "--allow-empty", e[0] } ++ universe));
        defer gpa.free(out);
        try std.testing.expectEqualStrings(e[1], out);
    }
}

test "an expression's --output=graph matches the graph of its labels queried directly" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try gitWorkspaceForTest(io, gpa, &tmp, &.{
        .{ "WORKSPACE.kdl", "" },
        .{ "libs/a/BUILD.kdl", "zig_library \"a\" {\n    srcs \"a.zig\"\n}\n" },
        .{ "libs/a/a.zig", "" },
        .{ "libs/d/BUILD.kdl", "zig_library \"d\" {\n    srcs \"d.zig\"\n}\n" },
        .{ "libs/d/d.zig", "" },
        .{ "apps/b/BUILD.kdl", "zig_binary \"b\" {\n    srcs \"b.zig\"\n    deps \"//libs/a:a\"\n}\n" },
        .{ "apps/b/b.zig", "" },
        .{ "apps/c/BUILD.kdl", "zig_binary \"c\" {\n    srcs \"c.zig\"\n    deps \"//libs/d:d\"\n}\n" },
        .{ "apps/c/c.zig", "" },
    });
    defer gpa.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "libs/a/a.zig", .data = "pub const x = 1;\n" });

    const expressions = [_][]const u8{
        "affected(HEAD)",
        "affected(HEAD) + //apps/c:c",
        "affected(HEAD) - //libs/...",
        "rdeps(//..., //libs/a:a) + //libs/d/...",
        "//apps/... + //libs/d:all",
    };
    for (expressions) |e| {
        const labels = try runQueryForTest(io, gpa, &.{ "sindri", "query", "--cwd", root, e });
        defer gpa.free(labels);
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        try argv.appendSlice(gpa, &.{ "sindri", "query", "--cwd", root, "--output=graph" });
        var it = std.mem.tokenizeScalar(u8, labels, '\n');
        while (it.next()) |l| try argv.append(gpa, l);
        const direct = try runQueryForTest(io, gpa, argv.items);
        defer gpa.free(direct);
        const graph = try runQueryForTest(io, gpa, &.{ "sindri", "query", "--cwd", root, "--output=graph", e });
        defer gpa.free(graph);
        errdefer std.debug.print("query {s}\n", .{e});
        try std.testing.expectEqualStrings(direct, graph);
    }
}

test "build writes the empty-selection message to stderr and nothing to stdout" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "WORKSPACE.kdl", .data = "" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var args = try parseArgs(gpa, &.{ "sindri", "build", "//...", "--allow-empty", "--cwd", root });
    defer args.deinit(gpa);
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    var diag = sindri.Diagnostic.init(gpa);
    defer diag.deinit();
    var stdout: Io.Writer.Allocating = .init(gpa);
    defer stdout.deinit();
    var stderr: Io.Writer.Allocating = .init(gpa);
    defer stderr.deinit();
    try std.testing.expectEqual(null, try runBuild(io, gpa, args, &env, .{}, &diag, &stdout.writer, &stderr.writer, &stderr.writer, .{}, null, null, null));
    try std.testing.expectEqualStrings("", stdout.written());
    try std.testing.expectEqualStrings("no targets selected; nothing to build\n", stderr.written());
}

test "runQuery discovers workspace root from nested subdir and writes deterministic JSON" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{
        .sub_path = "WORKSPACE.kdl",
        .data =
        \\visibility {
        \\    allow_deps from="libs/**" to="libs/**"
        \\    allow_deps from="apps/**" to="libs/**"
        \\}
        \\
        ,
    });
    try tmp.dir.createDirPath(io, "libs/zig/core/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "libs/zig/core/src/core.zig", .data = "" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "libs/zig/core/BUILD.kdl",
        .data =
        \\zig_library "core" {
        \\    srcs "src/core.zig"
        \\}
        \\
        ,
    });
    try tmp.dir.createDirPath(io, "apps/web/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "apps/web/src/main.zig", .data = "" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "apps/web/BUILD.kdl",
        .data =
        \\zig_binary "web" {
        \\    srcs "src/main.zig" {
        \\        select {
        \\            os="linux" "src/linux.zig"
        \\            os="macos" "src/macos.zig"
        \\        }
        \\    }
        \\    deps "//libs/zig/core:core"
        \\}
        \\
        ,
    });

    const nested_cwd = try tmp.dir.realPathFileAlloc(io, "apps/web/src", gpa);
    defer gpa.free(nested_cwd);

    const argv = [_][]const u8{
        "sindri",
        "query",
        "//apps/web:web",
        "--os",
        "macos",
        "--arch",
        "aarch64",
        "--cwd",
        nested_cwd,
        "--output=graph",
    };
    var args = try parseArgs(gpa, &argv);
    defer args.deinit(gpa);

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    var diag = sindri.Diagnostic.init(gpa);
    defer diag.deinit();
    var trace: sindri.trace.Trace = .init(gpa, sindri.trace.now(io), "query");
    defer trace.deinit();
    var notes: Io.Writer.Allocating = .init(gpa);
    defer notes.deinit();
    try runQuery(io, gpa, args, &env, &diag, &out.writer, &notes.writer, &notes.writer, .{}, &trace, null);

    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, out.written(), .{});
    defer parsed.deinit();

    const trace_path = try Io.Dir.path.join(gpa, &.{ nested_cwd, "trace.json" });
    defer gpa.free(trace_path);
    try writeTraceFile(io, gpa, trace_path, &trace);
    const trace_json = try Io.Dir.cwd().readFileAlloc(io, trace_path, gpa, .limited(1024 * 1024));
    defer gpa.free(trace_json);
    var trace_parsed = try std.json.parseFromSlice(std.json.Value, gpa, trace_json, .{});
    defer trace_parsed.deinit();
    var phases: [2][]const u8 = undefined;
    var n_phases: usize = 0;
    for (trace_parsed.value.object.get("traceEvents").?.array.items) |e| {
        if (!std.mem.eql(u8, e.object.get("ph").?.string, "X")) continue;
        try std.testing.expectEqualStrings("phase", e.object.get("cat").?.string);
        phases[n_phases] = e.object.get("name").?.string;
        n_phases += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), n_phases);
    try std.testing.expectEqualStrings("select", phases[0]);
    try std.testing.expectEqualStrings("load_graph", phases[1]);

    try std.testing.expectEqualStrings("//apps/web:web", parsed.value.object.get("root").?.string);
    const targets = parsed.value.object.get("targets").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), targets.len);
    try std.testing.expectEqualStrings("//apps/web:web", targets[0].object.get("label").?.string);
    const web_srcs = targets[0].object.get("srcs").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), web_srcs.len);
    try std.testing.expectEqualStrings("src/main.zig", web_srcs[0].string);
    try std.testing.expectEqualStrings("src/macos.zig", web_srcs[1].string);
}

test "build and run write a profile JSON when --allow-empty lets an empty selection through" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "WORKSPACE.kdl", .data = "" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    for ([_][]const u8{ "build", "run" }) |command| {
        var args = try parseArgs(gpa, &.{ "sindri", command, "//...", "--allow-empty", "--cwd", root });
        defer args.deinit(gpa);
        var env = std.process.Environ.Map.init(gpa);
        defer env.deinit();
        var diag = sindri.Diagnostic.init(gpa);
        defer diag.deinit();
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var json: Io.Writer.Allocating = .init(gpa);
        defer json.deinit();
        const profile: sindri.profile.Sink = .{ .json = &json.writer, .command = command };

        switch (args.command) {
            .build => try std.testing.expectEqual(null, try runBuild(io, gpa, args, &env, .{}, &diag, &out.writer, &out.writer, &out.writer, profile, null, null, null)),
            .run => try std.testing.expectEqual(null, try runRun(io, gpa, args, &env, .{}, &diag, &out.writer, &out.writer, false, profile, null, null, null)),
            else => unreachable,
        }

        var parsed = std.json.parseFromSlice(std.json.Value, gpa, json.written(), .{}) catch |err| {
            std.debug.print("{s}: profile JSON is {d} bytes\n", .{ command, json.written().len });
            return err;
        };
        defer parsed.deinit();
        try std.testing.expectEqualStrings(command, parsed.value.object.get("command").?.string);
        try std.testing.expectEqual(@as(i64, 0), parsed.value.object.get("counters").?.object.get("targets").?.integer);
    }
}

test "runQuery reads an expression from the selectors and writes DOT for expressions and plain selectors" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const files = [_][2][]const u8{
        .{ "WORKSPACE.kdl", "workspace \"t\"\n" },
        .{ "libs/a/BUILD.kdl", "lib \"a\" {\n}\n" },
        .{ "libs/b/BUILD.kdl", "lib \"b\" {\n    deps \"//libs/a:a\"\n}\n" },
        .{ "apps/c/BUILD.kdl", "bin \"c\" {\n    deps \"//libs/b:b\" \"//libs/a:a\"\n}\n" },
    };
    for (files) |f| {
        if (Io.Dir.path.dirname(f[0])) |d| try tmp.dir.createDirPath(io, d);
        try tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
    }
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const cases = [_]struct { argv: []const []const u8, want: []const u8 }{
        .{ .argv = &.{ "rdeps(//...,", "//libs/a:a)", "-", "//libs/a:a" }, .want = "//apps/c:c\n//libs/b:b\n" },
        .{ .argv = &.{ "somepath(//apps/c:c, //libs/a:a)", "--output=dot" }, .want =
        \\digraph sindri {
        \\  "//apps/c:c";
        \\  "//libs/a:a";
        \\  "//apps/c:c" -> "//libs/a:a";
        \\}
        \\
        },
        .{ .argv = &.{ "//apps/...", "//libs/b:b", "--output=dot" }, .want =
        \\digraph sindri {
        \\  "//apps/c:c";
        \\  "//libs/b:b";
        \\  "//apps/c:c" -> "//libs/b:b";
        \\}
        \\
        },
    };
    for (cases) |c| {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        try argv.appendSlice(gpa, &.{ "sindri", "query", "--cwd", root });
        try argv.appendSlice(gpa, c.argv);
        var args = try parseArgs(gpa, argv.items);
        defer args.deinit(gpa);
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var notes: Io.Writer.Allocating = .init(gpa);
        defer notes.deinit();
        var env = std.process.Environ.Map.init(gpa);
        defer env.deinit();
        var diag = sindri.Diagnostic.init(gpa);
        defer diag.deinit();
        try runQuery(io, gpa, args, &env, &diag, &out.writer, &notes.writer, &notes.writer, .{}, null, null);
        try std.testing.expectEqualStrings(c.want, out.written());
    }
}

fn parseAndFreeArgs(allocator: Allocator, argv: []const []const u8) !void {
    var args = try parseArgs(allocator, argv);
    args.deinit(allocator);
}

test "parseArgs frees every list it built when an allocation fails" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, parseAndFreeArgs, .{@as([]const []const u8, &.{
        "sindri",   "test",     "//libs/...", "--exclude", "//libs/old/...", "--tags", "tier=1",
        "--kind",   "bun_test", "--provides", "TestInfo",  "--feature",      "fast",   "--",
        "--filter", "x",
    })});
}

test "runCli returns a failing exit code to main instead of exiting the process" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "WORKSPACE.kdl", .data = "workspace \"t\"\n" });
    try tmp.dir.createDirPath(io, "a");
    try tmp.dir.writeFile(io, .{ .sub_path = "a/BUILD.kdl", .data = "genrule \"g\" {\n    outs \"g.out\"\n    cmd \"true\"\n}\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const profile_path = try Io.Dir.path.join(gpa, &.{ root, "profile.json" });
    defer gpa.free(profile_path);
    const trace_path = try Io.Dir.path.join(gpa, &.{ root, "missing", "trace.json" });
    defer gpa.free(trace_path);

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("SINDRI_PROFILE_JSON", profile_path);
    const stdout = try tmp.dir.createFile(io, "stdout", .{});
    defer stdout.close(io);
    const stderr = try tmp.dir.createFile(io, "stderr", .{});
    defer stderr.close(io);

    const code = try runCli(io, gpa, &.{ "sindri", "query", "//...", "--cwd", root, "--trace", trace_path }, &env, stdout, stderr);
    try std.testing.expectEqual(@as(u8, 1), code);

    const err_out = try tmp.dir.readFileAlloc(io, "stderr", gpa, .limited(1 << 16));
    defer gpa.free(err_out);
    try std.testing.expect(std.mem.find(u8, err_out, "cannot write --trace file") != null);
    const profile = try tmp.dir.readFileAlloc(io, "profile.json", gpa, .limited(1 << 16));
    defer gpa.free(profile);
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, profile, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("query", parsed.value.object.get("command").?.string);
}

test "sync --trace records the sync span and the phase that failed" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "WORKSPACE.kdl", .data = "workspace \"t\"\nplugin \"gone\" wasm=\"missing.wasm\" {\n    sync { include \"libs/**\"; }\n}\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const trace_path = try Io.Dir.path.join(gpa, &.{ root, "trace.json" });
    defer gpa.free(trace_path);
    const store = try Io.Dir.path.join(gpa, &.{ root, "store" });
    defer gpa.free(store);

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("SINDRI_CACHE_DIR", store);
    const stdout = try tmp.dir.createFile(io, "stdout", .{});
    defer stdout.close(io);
    const stderr = try tmp.dir.createFile(io, "stderr", .{});
    defer stderr.close(io);

    const code = try runCli(io, gpa, &.{ "sindri", "sync", "--check", "--cwd", root, "--trace", trace_path }, &env, stdout, stderr);
    try std.testing.expectEqual(@as(u8, 1), code);

    const trace_json = try tmp.dir.readFileAlloc(io, "trace.json", gpa, .limited(1 << 20));
    defer gpa.free(trace_json);
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, trace_json, .{});
    defer parsed.deinit();
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(gpa);
    for (parsed.value.object.get("traceEvents").?.array.items) |e| {
        if (!std.mem.eql(u8, (e.object.get("ph") orelse continue).string, "X")) continue;
        try names.print(gpa, "{s};", .{e.object.get("name").?.string});
    }
    try std.testing.expectEqualStrings("walk;build_plugins;load_plugins;sync;", names.items);
}

test "query --rules prints each rule's source as text and as JSON" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "rules/sindri-rule/src");
    try tmp.dir.createDirPath(io, "local");
    try tmp.dir.writeFile(io, .{ .sub_path = "WORKSPACE.kdl", .data = "workspace \"w\"\nrules_dir \"rules\"\nrules_overlay \"local\" {\n    override \"stamp\"\n}\n" });
    for ([_][]const u8{ "rules/genrule.zig", "rules/stamp.zig", "local/stamp.zig", "local/extra.zig", "local/Helper.zig" }) |path|
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "pub const declared_providers = .{\"DefaultInfo\"};\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const Case = struct { output: []const u8, want: []const u8 };
    const cases = [_]Case{
        .{ .output = "--output=label", .want = "extra\toverlay (added)\tlocal/extra.zig\ngenrule\tbase\trules/genrule.zig\nstamp\toverlay (overrides base)\tlocal/stamp.zig\n" },
        .{ .output = "--output=json", .want = "[{\"rule\":\"extra\",\"source\":\"overlay\",\"file\":\"local/extra.zig\"},{\"rule\":\"genrule\",\"source\":\"base\",\"file\":\"rules/genrule.zig\"},{\"rule\":\"stamp\",\"source\":\"override\",\"file\":\"local/stamp.zig\"}]\n" },
    };
    for (cases) |c| {
        var args = try parseArgs(gpa, &.{ "sindri", "query", "--rules", "--cwd", root, c.output });
        defer args.deinit(gpa);
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var notes: Io.Writer.Allocating = .init(gpa);
        defer notes.deinit();
        var env = std.process.Environ.Map.init(gpa);
        defer env.deinit();
        var diag = sindri.Diagnostic.init(gpa);
        defer diag.deinit();
        try runQuery(io, gpa, args, &env, &diag, &out.writer, &notes.writer, &notes.writer, .{}, null, null);
        try std.testing.expectEqualStrings(c.want, out.written());
    }
}

test "parseArgs accepts --build-event-file <file> on every command and rejects an empty path" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "query", "build", "run", "check", "test" }) |cmd| {
        const argv = [_][]const u8{ "sindri", cmd, "//a:b", "--build-event-file", "events.ndjson" };
        var args = try parseArgs(gpa, &argv);
        defer args.deinit(gpa);
        try std.testing.expectEqualStrings("events.ndjson", args.build_event_path.?);
    }
    {
        var args = try parseArgs(gpa, &.{ "sindri", "sync", "--build-event-file=e.ndjson" });
        defer args.deinit(gpa);
        try std.testing.expectEqualStrings("e.ndjson", args.build_event_path.?);
    }
    try std.testing.expectError(error.MissingFlagValue, parseArgs(gpa, &.{ "sindri", "build", "//a:b", "--build-event-file" }));
    try std.testing.expectError(error.InvalidFlagValue, parseArgs(gpa, &.{ "sindri", "build", "//a:b", "--build-event-file=" }));
}

fn readEvents(io: Io, gpa: Allocator, dir: Io.Dir, path: []const u8) !std.json.Parsed(std.json.Value) {
    const text = try dir.readFileAlloc(io, path, gpa, .limited(1 << 20));
    defer gpa.free(text);
    try std.testing.expect(std.mem.endsWith(u8, text, "\n"));
    var json: std.ArrayList(u8) = .empty;
    defer json.deinit(gpa);
    try json.append(gpa, '[');
    var lines = std.mem.splitScalar(u8, text[0 .. text.len - 1], '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try json.append(gpa, ',');
        try json.appendSlice(gpa, line);
        first = false;
    }
    try json.append(gpa, ']');
    return std.json.parseFromSlice(std.json.Value, gpa, json.items, .{});
}

test "runCli writes the invocation's start and end to --build-event-file, also when the command fails" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "WORKSPACE.kdl", .data = "workspace \"t\"\n" });
    try tmp.dir.createDirPath(io, "a");
    try tmp.dir.writeFile(io, .{ .sub_path = "a/BUILD.kdl", .data = "genrule \"g\" {\n    outs \"g.out\"\n    cmd \"true\"\n}\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const events_path = try Io.Dir.path.join(gpa, &.{ root, "events.ndjson" });
    defer gpa.free(events_path);
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    const stdout = try tmp.dir.createFile(io, "stdout", .{});
    defer stdout.close(io);
    const stderr = try tmp.dir.createFile(io, "stderr", .{});
    defer stderr.close(io);

    try std.testing.expectEqual(@as(u8, 0), try runCli(io, gpa, &.{ "sindri", "query", "//...", "--cwd", root, "--build-event-file", events_path }, &env, stdout, stderr));
    {
        var parsed = try readEvents(io, gpa, tmp.dir, "events.ndjson");
        defer parsed.deinit();
        const events = parsed.value.array.items;
        try std.testing.expectEqual(@as(usize, 2), events.len);
        const started = events[0].object;
        try std.testing.expectEqualStrings("invocation_started", started.get("event").?.string);
        try std.testing.expectEqualStrings("query", started.get("command").?.string);
        try std.testing.expectEqualStrings("--build-event-file", started.get("args").?.array.items[4].string);
        try std.testing.expectEqualStrings(root, started.get("workspace").?.string);
        const sha = started.get("sindri").?.object.get("executable_sha256").?.string;
        try std.testing.expectEqual(@as(usize, 64), sha.len);
        const finished = events[1].object;
        try std.testing.expectEqualStrings("invocation_finished", finished.get("event").?.string);
        try std.testing.expectEqual(@as(i64, 1), finished.get("seq").?.integer);
        try std.testing.expectEqual(@as(i64, 0), finished.get("exit_code").?.integer);
        try std.testing.expect(finished.get("error").? == .null);
    }

    try std.testing.expectEqual(@as(u8, 1), try runCli(io, gpa, &.{ "sindri", "build", "//a:missing", "--cwd", root, "--build-event-file", events_path }, &env, stdout, stderr));
    {
        var parsed = try readEvents(io, gpa, tmp.dir, "events.ndjson");
        defer parsed.deinit();
        const events = parsed.value.array.items;
        try std.testing.expectEqualStrings("build", events[0].object.get("command").?.string);
        const finished = events[events.len - 1].object;
        try std.testing.expectEqualStrings("invocation_finished", finished.get("event").?.string);
        try std.testing.expectEqual(@as(i64, 1), finished.get("exit_code").?.integer);
        try std.testing.expect(finished.get("error").?.string.len > 0);
    }

    const missing = try Io.Dir.path.join(gpa, &.{ root, "missing", "events.ndjson" });
    defer gpa.free(missing);
    try std.testing.expectEqual(@as(u8, 1), try runCli(io, gpa, &.{ "sindri", "query", "//...", "--cwd", root, "--build-event-file", missing }, &env, stdout, stderr));
    const err_out = try tmp.dir.readFileAlloc(io, "stderr", gpa, .limited(1 << 16));
    defer gpa.free(err_out);
    try std.testing.expect(std.mem.find(u8, err_out, "cannot create --build-event-file") != null);
}

const CliRun = struct {
    code: u8,
    stdout: []u8,
    stderr: []u8,

    fn deinit(self: CliRun, gpa: Allocator) void {
        gpa.free(self.stdout);
        gpa.free(self.stderr);
    }
};

fn runCliForTest(io: Io, gpa: Allocator, dir: Io.Dir, argv: []const []const u8) !CliRun {
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("SINDRI_CACHE_DIR", "workspace");
    const stdout = try dir.createFile(io, "stdout", .{ .truncate = true });
    const stderr = try dir.createFile(io, "stderr", .{ .truncate = true });
    const code = runCli(io, gpa, argv, &env, stdout, stderr);
    stdout.close(io);
    stderr.close(io);
    const out = try dir.readFileAlloc(io, "stdout", gpa, .limited(1 << 20));
    errdefer gpa.free(out);
    const err_out = try dir.readFileAlloc(io, "stderr", gpa, .limited(1 << 20));
    return .{ .code = try code, .stdout = out, .stderr = err_out };
}

test "runCli names the offending flag or value and points at the command's help instead of printing the full usage" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cases = [_]struct { argv: []const []const u8, stderr: []const u8 }{
        .{ .argv = &.{ "sindri", "sync", "--affected" }, .stderr = "error: `--affected` is not a flag of `sindri sync`; it belongs to `sindri query`, `sindri build`, `sindri run`, `sindri check` and `sindri test`\nrun `sindri help sync` for its usage\n" },
        .{ .argv = &.{ "sindri", "build", "--check", "//a:b" }, .stderr = "error: `--check` is not a flag of `sindri build`; it belongs to `sindri sync`\nrun `sindri help build` for its usage\n" },
        .{ .argv = &.{ "sindri", "build", "//a:b", "--", "x" }, .stderr = "error: `--` is not a flag of `sindri build`; it belongs to `sindri run` and `sindri test`\nrun `sindri help build` for its usage\n" },
        .{ .argv = &.{ "sindri", "build", "//a:b", "--max-size=1G" }, .stderr = "error: `--max-size` is not a flag of `sindri build`; it belongs to `sindri cache`\nrun `sindri help build` for its usage\n" },
        .{ .argv = &.{ "sindri", "build", "//a:b", "--bogus=1" }, .stderr = "error: unknown flag `--bogus`\nrun `sindri help build` for its usage\n" },
        .{ .argv = &.{ "sindri", "build", "//a:b", "--jobs", "many" }, .stderr = "error: invalid value `many` for `--jobs`\nrun `sindri help build` for its usage\n" },
        .{ .argv = &.{ "sindri", "build", "//a:b", "-j0" }, .stderr = "error: invalid value `0` for `-j`\nrun `sindri help build` for its usage\n" },
        .{ .argv = &.{ "sindri", "query", "//a:b", "--output=xml" }, .stderr = "error: invalid value `xml` for `--output`\nrun `sindri help query` for its usage\n" },
        .{ .argv = &.{ "sindri", "query", "//a:b", "--exclude" }, .stderr = "error: `--exclude` needs a value\nrun `sindri help query` for its usage\n" },
        .{ .argv = &.{ "sindri", "build", "-foo" }, .stderr = "error: unknown flag `-foo`; to exclude the package `foo`, write `--exclude foo`\nrun `sindri help build` for its usage\n" },
        .{ .argv = &.{ "sindri", "test" }, .stderr = "error: `sindri test` needs a target pattern or a filter (--affected, --tags, --provides)\nrun `sindri help test` for its usage\n" },
        .{ .argv = &.{ "sindri", "frobnicate" }, .stderr = "error: unknown command `frobnicate`\nrun `sindri help` for usage\n" },
        .{ .argv = &.{ "sindri", "help", "frobnicate" }, .stderr = "error: unknown command `frobnicate`\nrun `sindri help` for usage\n" },
        .{ .argv = &.{ "sindri", "cache", "gc" }, .stderr = "error: `--max-size` needs a value\nrun `sindri help cache` for its usage\n" },
        .{ .argv = &.{ "sindri", "cache", "gc", "--max-size=lots" }, .stderr = "error: invalid value `lots` for `--max-size`\nrun `sindri help cache` for its usage\n" },
        .{ .argv = &.{ "sindri", "cache", "clean" }, .stderr = "error: unknown `sindri cache` subcommand `clean`\nrun `sindri help cache` for its usage\n" },
        .{ .argv = &.{ "sindri", "cache", "info", "--affected" }, .stderr = "error: `--affected` is not a flag of `sindri cache`; it belongs to `sindri query`, `sindri build`, `sindri run`, `sindri check` and `sindri test`\nrun `sindri help cache` for its usage\n" },
        .{ .argv = &.{ "sindri", "pin", "plugin" }, .stderr = "error: missing <name>\nrun `sindri help pin` for its usage\n" },
        .{ .argv = &.{ "sindri", "pin", "rules", "--ci" }, .stderr = "error: missing <source>\nrun `sindri help pin` for its usage\n" },
        .{ .argv = &.{ "sindri", "pin", "rules", "a", "b" }, .stderr = "error: unexpected argument `b`\nrun `sindri help pin` for its usage\n" },
    };
    for (cases) |case| {
        const result = try runCliForTest(io, gpa, tmp.dir, case.argv);
        defer result.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 2), result.code);
        try std.testing.expectEqualStrings("", result.stdout);
        try std.testing.expectEqualStrings(case.stderr, result.stderr);
    }
}

test "runCli prints a command's help for <command> --help, <command> -h and help <command>" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const full = try runCliForTest(io, gpa, tmp.dir, &.{ "sindri", "--help" });
    defer full.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), full.code);
    for ([_][]const u8{ "query", "build", "run", "check", "test", "sync", "cache", "pin" }) |command| {
        const forms = [_][]const []const u8{
            &.{ "sindri", "help", command },
            &.{ "sindri", command, "--help" },
            &.{ "sindri", command, "info", "//a:b", "-h" },
        };
        var first: ?CliRun = null;
        defer if (first) |r| r.deinit(gpa);
        for (forms) |argv| {
            const result = try runCliForTest(io, gpa, tmp.dir, argv);
            try std.testing.expectEqual(@as(u8, 0), result.code);
            try std.testing.expectEqualStrings("", result.stderr);
            if (first) |f| {
                defer result.deinit(gpa);
                try std.testing.expectEqualStrings(f.stdout, result.stdout);
            } else first = result;
        }
        const text = first.?.stdout;
        const usage_line = try std.fmt.allocPrint(gpa, "Usage:\n  sindri {s} ", .{command});
        defer gpa.free(usage_line);
        try std.testing.expect(std.mem.startsWith(u8, text, usage_line));
        try std.testing.expect(text.len < full.stdout.len);
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| try std.testing.expect(std.mem.find(u8, full.stdout, line) != null);
    }
    const build_help = try runCliForTest(io, gpa, tmp.dir, &.{ "sindri", "build", "--help" });
    defer build_help.deinit(gpa);
    try std.testing.expect(std.mem.find(u8, build_help.stdout, "--all-rules compiles every rule") != null);
    try std.testing.expect(std.mem.find(u8, build_help.stdout, "Query output:") == null);
    try std.testing.expect(helpRequest(&.{ "sindri", "run", "//a:b", "--", "--help" }) == null);
}

test "runCli explains a --cwd that does not exist and a start directory outside any workspace" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const missing = try Io.Dir.path.join(gpa, &.{ root, "missing" });
    defer gpa.free(missing);
    const missing_msg = try std.fmt.allocPrint(gpa, "error: --cwd {s}: no such directory\n", .{missing});
    defer gpa.free(missing_msg);
    for ([_][]const []const u8{
        &.{ "sindri", "query", "//...", "--cwd", missing },
        &.{ "sindri", "sync", "--cwd", missing },
        &.{ "sindri", "pin", "rules", "x", "--cwd", missing },
        &.{ "sindri", "cache", "info", "--cwd", missing },
    }) |argv| {
        const result = try runCliForTest(io, gpa, tmp.dir, argv);
        defer result.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 1), result.code);
        try std.testing.expectEqualStrings(missing_msg, result.stderr);
    }
    for ([_][]const []const u8{
        &.{ "sindri", "query", "//...", "--cwd", "/" },
        &.{ "sindri", "pin", "rules", "x", "--cwd", "/" },
    }) |argv| {
        const result = try runCliForTest(io, gpa, tmp.dir, argv);
        defer result.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 1), result.code);
        try std.testing.expectEqualStrings("error: no WORKSPACE.kdl in / or any directory above it\n", result.stderr);
    }
    const cache = try runCliForTest(io, gpa, tmp.dir, &.{ "sindri", "cache", "info", "--cwd", "/" });
    defer cache.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), cache.code);
}
