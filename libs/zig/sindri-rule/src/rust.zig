const std = @import("std");
const root = @import("root.zig");
const action = @import("action.zig");
const attr = @import("attr.zig");
const cmd_mod = @import("cmd.zig");
const target_mod = @import("target.zig");
const toolchain = @import("toolchain.zig");
const store_mod = @import("store.zig");
const Context = root.Context;
const Error = root.Error;
const Input = root.Input;
const Output = root.Output;
const Provider = root.Provider;
const Dep = root.Dep;
const Cmd = cmd_mod.Cmd;
const Arg = cmd_mod.Arg;
const Step = action.Step;
const ScriptVar = action.ScriptVar;

pub const toolchains = [_][]const u8{ "rust", "zig" };

pub const zig_cache_epoch: root.KeyValue = .{ .key = "SINDRI_ZIG_CACHE_EPOCH", .value = "1" };

pub const store_plugin = "rust";

pub const store_role = "cargo_crates";

pub const lock_file_name = "Cargo.lock";

pub const workspace_provider_name = "CargoWorkspaceInfo";

pub fn workspaceProvider(ctx: *Context, store: []const u8) Error!Provider {
    return .{ .name = workspace_provider_name, .fields = try ctx.list(root.ProviderField, &.{.{ .key = "store", .value = .{ .string = store } }}) };
}

pub fn workspaceOfTarget(ctx: *Context, input: Input) Error!Output {
    var lock: ?[]const u8 = null;
    for (input.srcs) |src| {
        if (!std.mem.eql(u8, std.fs.path.basenamePosix(src), lock_file_name)) continue;
        if (lock) |first| return ctx.fail("a Cargo workspace has one Cargo.lock, but srcs name '{s}' and '{s}'; give each Cargo workspace its own cargo_workspace target", .{ first, src });
        lock = src;
    }
    const lockfile = lock orelse return ctx.fail("attribute 'srcs' must name the Cargo workspace's Cargo.lock: cargo_workspace defines the rust plugin's crate store from it", .{});
    var out = try target_mod.sourceGroup(ctx, input);
    out.providers = try ctx.concat(Provider, &.{ out.providers, &.{try workspaceProvider(ctx, input.label)} });
    return store_mod.addDefinition(ctx, out, try store_mod.define(ctx, input, store_plugin, &.{lockfile}));
}

pub fn workspace(ctx: *Context, input: Input) Error![]const u8 {
    var found: ?[]const u8 = null;
    for (input.deps) |dep| {
        const p = target_mod.provider(dep, workspace_provider_name) orelse continue;
        const v = target_mod.providerField(p, "store") orelse return ctx.fail("dep {s} has a malformed {s} provider", .{ dep.label, workspace_provider_name });
        if (v != .string or v.string.len == 0) return ctx.fail("dep {s} has a malformed {s} provider", .{ dep.label, workspace_provider_name });
        if (found) |first| return ctx.fail("more than one dep provides {s}: {s} and {s}", .{ workspace_provider_name, first, dep.label });
        found = v.string;
    }
    return found orelse ctx.fail("no dep provides {s}: add //:cargo-workspace to this target's deps", .{workspace_provider_name});
}

pub fn stores(ctx: *Context, input: Input) Error![]const root.StoreRequest {
    return ctx.list(root.StoreRequest, &.{.{ .role = store_role, .label = try workspace(ctx, input) }});
}

pub const CargoTriple = struct { rust: []const u8, zig: []const u8 };

pub const cargo_targets = [_]CargoTriple{
    .{ .rust = "x86_64-unknown-linux-gnu", .zig = "x86_64-linux-gnu.2.31" },
    .{ .rust = "aarch64-unknown-linux-gnu", .zig = "aarch64-linux-gnu.2.31" },
    .{ .rust = "x86_64-apple-darwin", .zig = "x86_64-macos" },
    .{ .rust = "aarch64-apple-darwin", .zig = "aarch64-macos" },
};

pub const CargoTarget = union(enum) { host, triple: []const u8 };

pub fn target(ctx: *Context, input: Input) Error!CargoTarget {
    if (attr.get(input, "target") == null) return .host;
    const triple = attr.string(input, "target") orelse return ctx.fail("attribute 'target' must be a string", .{});
    for (cargo_targets) |t| if (std.mem.eql(u8, t.rust, triple)) return .{ .triple = triple };
    var names: [cargo_targets.len][]const u8 = undefined;
    for (cargo_targets, &names) |t, *n| n.* = t.rust;
    return ctx.fail("attribute 'target' must be one of {s}, got '{s}'", .{ try std.mem.join(ctx.arena, ", ", &names), triple });
}

pub fn native(t: CargoTarget) bool {
    return switch (t) {
        .host => true,
        .triple => |triple| std.mem.indexOf(u8, triple, "apple-darwin") != null,
    };
}

pub fn tripleOrHost(t: CargoTarget) []const u8 {
    return switch (t) {
        .host => "",
        .triple => |triple| triple,
    };
}

pub fn packageName(input: Input) []const u8 {
    return attr.stringOr(input, "package", input.name);
}

pub fn packageSelector(ctx: *Context, input: Input) Error![]const Arg {
    if (attr.string(input, "package")) |name| return ctx.list(Arg, &.{Arg.optOf("-p", .{ .lit = name })});
    return ctx.list(Arg, &.{Arg.optOf("--manifest-path", .{ .in = try target_mod.workspacePath(ctx, input, "Cargo.toml") })});
}

pub fn cargo(ctx: *Context, subcommand: []const u8) Error!Cmd {
    return Cmd.init("cargo_offline").arg(ctx, subcommand);
}

pub const target_arg: Arg = Arg.optOf("--target", .{ .env = "TARGET" });

pub fn rustfmtCmd(ctx: *Context) Error!Cmd {
    return Cmd.init("rustfmt").args(ctx, &.{Arg.optOf("--config-path", .{ .in = "rustfmt.toml" })});
}

pub fn rustfmtSrcs(ctx: *Context, input: Input) Error![]const []const u8 {
    const srcs = try toolchain.srcArgs(ctx, input);
    for (srcs) |src| if (!std.mem.endsWith(u8, src, ".rs")) return ctx.fail("attribute 'srcs' must name only .rs files, got '{s}'", .{src});
    return srcs;
}

pub const CachedTarget = struct {
    target: CargoTarget,
    runtime: ?[]const u8,
    deps: ?[]const u8,
    steps: []const Step,
};

pub fn cachedTarget(ctx: *Context, input: Input, spec: CachedTarget) Error!Output {
    var a = try action.Action.init(0).steps(ctx, try prelude(ctx, spec.target, spec.runtime));
    a = try a.steps(ctx, try unpackDeps(ctx, spec.deps));
    a = try a.steps(ctx, spec.steps);
    a = try a.toolchains(ctx, &toolchains);
    a = try a.stores(ctx, try stores(ctx, input));
    return cachedOutput(ctx, input, try a.build(ctx));
}

pub const all_members_present: Step = .{ .script = .{ .lines = all_members_present_lines } };

pub fn cachedOutput(ctx: *Context, input: Input, a: root.Action) Error!Output {
    const copy: []const Step = if (a.outputs.len == 0) &.{} else try ctx.list(Step, &.{.{ .copy_to_workspace = a.outputs }});
    return target_mod.cachedOutput(ctx, input, a, .{
        .entrypoint = try action.render(ctx, copy, .workspace),
        .pass_through_env = &.{ "PATH", "HOME", "TMPDIR" },
        .input_depset = 1,
    });
}

pub const DepsMode = union(enum) { @"test", clippy, build: []const u8 };

pub fn depsModeName(ctx: *Context, mode: DepsMode) Error![]const u8 {
    return switch (mode) {
        .@"test" => "test",
        .clippy => "clippy",
        .build => |profile| ctx.print("build:{s}", .{profile}),
    };
}

pub const DepsInfo = struct { archive: []const u8, mode: DepsMode };

pub fn depsProvider(ctx: *Context, info: DepsInfo) Error!Provider {
    return .{ .name = deps_provider_name, .fields = try ctx.list(root.ProviderField, &.{
        .{ .key = "archive", .value = .{ .string = info.archive } },
        .{ .key = "mode", .value = .{ .string = try depsModeName(ctx, info.mode) } },
    }) };
}

pub fn cargoDeps(ctx: *Context, input: Input, mode: DepsMode) Error!?[]const u8 {
    const name = try depsModeName(ctx, mode);
    var found: ?[]const u8 = null;
    for (try target_mod.depProviders(ctx, DecodedDeps, input, deps_provider_name, decodeDeps)) |d| {
        if (!std.mem.eql(u8, d.mode, name)) continue;
        if (found != null) return ctx.fail("more than one dep provides {s} for {s}", .{ deps_provider_name, name });
        found = d.archive;
    }
    return found;
}

pub fn unpackDeps(ctx: *Context, deps: ?[]const u8) Error![]const Step {
    const archive = deps orelse return &.{};
    return ctx.list(Step, &.{.{ .script = .{ .lines = unpack_deps_lines, .vars = try ctx.list(ScriptVar, &.{.{ .name = "CARGO_DEPS", .value = .{ .in = archive } }}) } }});
}

pub fn freshDepsCheck(ctx: *Context, input: Input, cmd: Cmd) Error![]const Step {
    if (!try attr.boolOr(ctx, input, "fresh_deps", false)) return &.{};
    return ctx.list(Step, &.{
        .{ .run_to = .{ .cmd = try cmd.arg(ctx, "--message-format=json"), .dest = .{ .lit = ".sindri-cargo-messages" } } },
        .{ .script = .{ .lines = fresh_deps_lines } },
    });
}

pub const clippy_config: Step = .{ .script = .{ .lines = &clippy_config_lines } };

const clippy_config_lines = [_][]const u8{"printf '[net]\\noffline = true\\n[source.crates-io]\\nreplace-with = \"sindri\"\\n[source.sindri]\\ndirectory = \"%s\"\\n' \"$STORE\" > \"$CARGO_HOME/config.toml\""};

pub fn depsSteps(ctx: *Context, mode: DepsMode, triples: []const CargoTarget, manifests: []const []const u8, out: []const u8) Error![]const Step {
    const cmd: []const []const u8 = switch (mode) {
        .@"test" => &.{ "test", "--no-run" },
        .clippy => &.{ "clippy", "--all-targets" },
        .build => |profile| try ctx.list([]const u8, &.{ "build", "--profile", profile }),
    };
    const names = try ctx.arena.alloc([]const u8, triples.len);
    for (triples, names) |t, *n| n.* = switch (t) {
        .host => "$HOST",
        .triple => |triple| try cmd_mod.shellQuote(ctx, triple),
    };
    const lines = try ctx.concat([]const u8, &.{
        &.{ "sindri_triples=", try ctx.print("for sindri_t in {s}; do", .{try std.mem.join(ctx.arena, " ", names)}) },
        deps_triple_lines,
        &.{
            "done",
            try ctx.print("sindri_manifests={s}", .{try cmd_mod.shellQuote(ctx, try std.mem.join(ctx.arena, " ", manifests))}),
            try ctx.print("sindri_cargo={s}", .{try cmd_mod.shellQuote(ctx, try std.mem.join(ctx.arena, " ", cmd))}),
        },
        deps_lines,
    });
    const script: Step = .{ .script = .{ .lines = lines, .vars = try ctx.list(ScriptVar, &.{.{ .name = "OUT", .value = .{ .out = out } }}) } };
    if (mode == .clippy) return ctx.list(Step, &.{ clippy_config, script });
    return ctx.list(Step, &.{script});
}

pub fn prelude(ctx: *Context, cargo_target: CargoTarget, runtime: ?[]const u8) Error![]const Step {
    const runtime_steps: []const Step = if (runtime) |dir|
        try ctx.list(Step, &.{.{ .script = .{ .lines = unpack_runtime, .vars = try ctx.list(ScriptVar, &.{.{ .name = "RUNTIME", .value = .{ .in = dir } }}) } }})
    else
        &.{};
    return ctx.concat(Step, &.{
        &.{
            .{ .require_files = .{ .files = &.{ "Cargo.toml", "Cargo.lock" }, .hint = "add //:cargo-workspace to this target's deps" } },
            scratch,
            .{ .script = .{ .lines = environment } },
            .{ .script = .{ .lines = writable_lockfile } },
            .{ .script = .{ .lines = sandbox_members } },
        },
        try linkerSteps(ctx, cargo_target),
        runtime_steps,
        &.{.{ .script = .{ .lines = cargo_offline } }},
    });
}

pub fn runtimeProvider(ctx: *Context, dir: []const u8) Error!Provider {
    return .{ .name = runtime_provider_name, .fields = try ctx.list(root.ProviderField, &.{.{ .key = "dir", .value = .{ .string = dir } }}) };
}

pub fn zigCcRuntime(ctx: *Context, input: Input) Error![]const u8 {
    const dirs = try target_mod.depProviders(ctx, []const u8, input, runtime_provider_name, decodeRuntime);
    return switch (dirs.len) {
        1 => dirs[0],
        0 => ctx.fail("no dep provides {s}: add //:zig-cc-runtime to this target's deps", .{runtime_provider_name}),
        else => ctx.fail("more than one dep provides {s}", .{runtime_provider_name}),
    };
}

pub fn runtimeDep(ctx: *Context) Error!Dep {
    return .{ .label = "//:zig-cc-runtime", .providers = try ctx.list(Provider, &.{ try target_mod.defaultInfo(ctx, 9), try runtimeProvider(ctx, "zig-cc-runtime") }) };
}

pub fn runtimeSteps(ctx: *Context, triple: []const u8, archive: []const u8) Error![]const Step {
    return ctx.concat(Step, &.{
        &.{ scratch, .{ .script = .{ .lines = environment } } },
        try linkerSteps(ctx, .{ .triple = triple }),
        &.{.{ .script = .{ .lines = runtime_lines, .vars = try ctx.list(ScriptVar, &.{.{ .name = "OUT", .value = .{ .out = archive } }}) } }},
    });
}

pub const StaticLibInfo = struct { archive: []const u8, option: []const u8, target: []const u8, libraries: []const []const u8 };

pub fn staticLibProvider(ctx: *Context, info: StaticLibInfo) Error!Provider {
    return .{ .name = static_lib_provider_name, .fields = try ctx.list(root.ProviderField, &.{
        .{ .key = "archive", .value = .{ .string = info.archive } },
        .{ .key = "option", .value = .{ .string = info.option } },
        .{ .key = "target", .value = .{ .string = info.target } },
        .{ .key = "libraries", .value = .{ .string_list = info.libraries } },
    }) };
}

pub fn linkLibraries(t: CargoTarget) []const []const u8 {
    return switch (t) {
        .host => &.{},
        .triple => |triple| if (std.mem.indexOf(u8, triple, "-linux-") != null)
            &.{ "c", "unwind" }
        else if (std.mem.indexOf(u8, triple, "-apple-") != null)
            &.{"c"}
        else
            &.{},
    };
}

pub const ZigLink = struct { option: []const u8, archive: []const u8 };

pub fn zigLinks(ctx: *Context, input: Input) Error![]const ZigLink {
    const libs = try target_mod.depProviders(ctx, StaticLibInfo, input, static_lib_provider_name, decodeStaticLib);
    var out: std.ArrayList(ZigLink) = .empty;
    for (libs) |lib| {
        for (out.items) |l| if (std.mem.eql(u8, l.option, lib.option)) return ctx.fail("two deps set the zig build option '{s}'", .{lib.option});
        try out.append(ctx.arena, .{ .option = lib.option, .archive = lib.archive });
    }
    return out.items;
}

const static_lib_provider_name = "RustStaticLibInfo";
const runtime_provider_name = "ZigCcRuntimeInfo";
const deps_provider_name = "RustDepsInfo";

const DecodedDeps = struct { archive: []const u8, mode: []const u8 };

fn stringField(p: Provider, key: []const u8) ?[]const u8 {
    const v = target_mod.providerField(p, key) orelse return null;
    return if (v == .string) v.string else null;
}

fn decodeDeps(p: Provider) ?DecodedDeps {
    return .{ .archive = stringField(p, "archive") orelse return null, .mode = stringField(p, "mode") orelse return null };
}

fn decodeRuntime(p: Provider) ?[]const u8 {
    return stringField(p, "dir");
}

fn decodeStaticLib(p: Provider) ?StaticLibInfo {
    const libraries = target_mod.providerField(p, "libraries") orelse return null;
    if (libraries != .string_list) return null;
    return .{
        .archive = stringField(p, "archive") orelse return null,
        .option = stringField(p, "option") orelse return null,
        .target = stringField(p, "target") orelse return null,
        .libraries = libraries.string_list,
    };
}

const scratch: Step = .{ .scratch = &.{ "HOME", "CARGO_HOME", "CARGO_TARGET_DIR", "ZIG_GLOBAL_CACHE_DIR" } };

const host_line = "HOST=\"$(rustc -vV | sed -n 's/^host: //p')\"";

fn linkerSteps(ctx: *Context, cargo_target: CargoTarget) Error![]const Step {
    const sets: Step = switch (cargo_target) {
        .host => .{ .script = .{ .lines = &.{ host_line, "TARGET=\"$HOST\"" } } },
        .triple => |triple| .{ .script = .{ .lines = &.{host_line}, .vars = try ctx.list(ScriptVar, &.{.{ .name = "TARGET", .value = .{ .lit = triple } }}) } },
    };
    return ctx.list(Step, &.{ sets, .{ .script = .{ .lines = &zig_target_function } }, .{ .script = .{ .lines = wrappers } }, .{ .script = .{ .lines = use_zig } } });
}

const zig_target_function = blk: {
    var lines: []const []const u8 = &.{ "zig_target() {", "  case \"$1\" in" };
    for (cargo_targets) |t| lines = lines ++ .{"    " ++ t.rust ++ ") echo " ++ t.zig ++ " ;;"};
    lines = lines ++ .{ "    *) echo \"unsupported Cargo target $1\" >&2; return 1 ;;", "  esac", "}" };
    var out: [lines.len][]const u8 = undefined;
    for (&out, lines) |*o, l| o.* = l;
    const final = out;
    break :blk final;
};

const environment = action.scriptLines(
    \\ROOT="$PWD"
    \\export CARGO_INCREMENTAL=0 ZIG_LOCAL_CACHE_DIR="$ZIG_GLOBAL_CACHE_DIR"
    \\export DYLD_FALLBACK_LIBRARY_PATH="$SINDRI_TOOLCHAIN_RUST/lib:/usr/local/lib:/usr/lib"
    \\BIN="$ROOT/.sindri-cargo-bin"
    \\mkdir -p "$BIN"
);

const writable_lockfile = action.scriptLines(
    \\cp Cargo.lock .sindri-Cargo.lock
    \\rm -f Cargo.lock
    \\mv .sindri-Cargo.lock Cargo.lock
    \\chmod u+w Cargo.lock
);

const sandbox_members = action.scriptLines(
    \\sindri_members() {
    \\  awk -v m="$1" -v k="${2:-}" -v q="'" '
    \\    /^[[:space:]]*\[/ && s != 1 { w = ($0 ~ /^[[:space:]]*\[workspace\][[:space:]]*(#.*)?$/) }
    \\    s == 0 && w && /^[[:space:]]*members[[:space:]]*=/ { s = 1 }
    \\    s == 1 {
    \\      l = $0; r = ""; re = "\"[^\"]*\"|" q "[^" q "]*" q "|#.*"
    \\      while (match(l, re)) {
    \\        r = r substr(l, 1, RSTART - 1); t = substr(l, RSTART, RLENGTH); l = substr(l, RSTART + RLENGTH)
    \\        if (t ~ /^#/) { l = ""; break }
    \\        if (m == "list") print substr(t, 2, length(t) - 2)
    \\      }
    \\      r = r l
    \\      if (r ~ /\]/) { s = 2; if (m == "write") print "members = [" k "]" }
    \\      next
    \\    }
    \\    m == "write" { print }
    \\  ' Cargo.toml
    \\}
    \\sindri_members list > .sindri-members
    \\sindri_kept=
    \\: > .sindri-dropped-members
    \\while IFS= read -r sindri_p; do
    \\  sindri_found=
    \\  for sindri_c in $sindri_p; do
    \\    if [ -f "$sindri_c/Cargo.toml" ]; then sindri_found=1; break; fi
    \\  done
    \\  if [ -n "$sindri_found" ]; then sindri_kept="$sindri_kept${sindri_kept:+, }\"$sindri_p\""; else printf '%s\n' "$sindri_p" >> .sindri-dropped-members; fi
    \\done < .sindri-members
    \\sindri_members write "$sindri_kept" > .sindri-Cargo.toml
    \\rm -f Cargo.toml .sindri-members
    \\mv .sindri-Cargo.toml Cargo.toml
);

const wrappers = action.scriptLines(
    \\printf '%s\n' '#!/bin/sh' 'for a; do shift; case "$a" in -Wl,--fix-cortex-a53-843419|-Wl,-O1|--target=*) ;; *) set -- "$@" "$a" ;; esac; done' 'T="${0##*/zig-cc-}"' 'case "$T" in *-macos) S="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null)" && set -- "$@" -F"$S/System/Library/Frameworks" -L"$S/usr/lib" ;; esac' 'exec zig cc -target "$T" "$@"' > "$BIN/zig-cc"
    \\printf '%s\n' '#!/bin/sh' 'exec zig ar "$@"' > "$BIN/zig-ar"
    \\printf '%s\n' '#!/bin/sh' 'exec zig ranlib "$@"' > "$BIN/zig-ranlib"
    \\printf '%s\n' '#!/bin/bash' 'exec "$@" "--remap-path-prefix=$SINDRI_CARGO_ROOT=." "--remap-path-prefix=$SINDRI_CARGO_STORE=/cargo_crates"' > "$BIN/sindri-rustc"
    \\printf '%s\n' '#!/bin/sh' 'echo "pkg-config $*: Sindri Rust actions have no system libraries; use the crate'\''s feature that builds the C library from source (often vendored or bundled)" >&2' 'exit 1' > "$BIN/pkg-config"
    \\chmod +x "$BIN/zig-cc" "$BIN/zig-ar" "$BIN/zig-ranlib" "$BIN/sindri-rustc" "$BIN/pkg-config"
    \\export PATH="$BIN:$PATH" PKG_CONFIG=pkg-config PKG_CONFIG_ALLOW_CROSS=1
);

const use_zig = action.scriptLines(
    \\use_zig() {
    \\  CC="zig-cc-$(zig_target "$1")"
    \\  ln -sf zig-cc "$BIN/$CC"
    \\  ENV="$(printf %s "$1" | tr 'a-z-' 'A-Z_')"
    \\  LOWER="$(printf %s "$1" | tr - _)"
    \\  export "CARGO_TARGET_${ENV}_LINKER=$CC" "CC_$LOWER=$CC" "AR_$LOWER=zig-ar" "RANLIB_$LOWER=zig-ranlib"
    \\}
    \\use_zig "$HOST"
    \\use_zig "$TARGET"
);

const unpack_runtime = action.scriptLines(
    \\tar -xf "$RUNTIME/$HOST.tar" -C "$ZIG_GLOBAL_CACHE_DIR"
    \\[ "$TARGET" = "$HOST" ] || tar -xf "$RUNTIME/$TARGET.tar" -C "$ZIG_GLOBAL_CACHE_DIR"
);

const cargo_offline = action.scriptLines(
    \\STORE="$(cd "$SINDRI_TOOLCHAIN_CARGO_CRATES" && pwd -P)"
    \\export SINDRI_CARGO_ROOT="$ROOT" SINDRI_CARGO_STORE="$STORE" RUSTC_WRAPPER=sindri-rustc
    \\cargo_offline() {
    \\  cargo --offline --config 'source.crates-io.replace-with="sindri"' --config "source.sindri.directory=\"$STORE\"" "$@"
    \\}
);

const all_members_present_lines = action.scriptLines(
    \\if [ -s .sindri-dropped-members ]; then
    \\  printf 'the root Cargo.toml members entries below match no crate directory with a Cargo.toml:\n' >&2
    \\  sed 's/^/  /' .sindri-dropped-members >&2
    \\  exit 1
    \\fi
);

const unpack_deps_lines = action.scriptLines(
    \\tar -xJf "$CARGO_DEPS" -C "$CARGO_TARGET_DIR"
    \\sindri_now="$(date +%Y%m%d%H%M.%S)"
    \\find "$CARGO_TARGET_DIR" -exec touch -h -t "$sindri_now" {} +
);

const fresh_deps_lines = action.scriptLines(
    \\grep '"reason":"compiler-artifact"' .sindri-cargo-messages | grep '"fresh":false' | grep -v '"package_id":"path+' | sed 's/.*"package_id":"[^#"]*#\([^"]*\)".*/\1/' | LC_ALL=C sort -u > .sindri-cargo-rebuilt || true
    \\if [ -s .sindri-cargo-rebuilt ]; then
    \\  printf 'fresh_deps: compiled crates.io packages the rust_deps archive should hold:\n' >&2
    \\  sed 's/^/  /' .sindri-cargo-rebuilt >&2
    \\  exit 1
    \\fi
    \\echo 'fresh_deps: every crates.io dependency came from the rust_deps archive'
);

const deps_triple_lines = action.scriptLines(
    \\  case " $sindri_triples " in *" $sindri_t "*) continue ;; esac
    \\  if [ -d "$(rustc --print sysroot)/lib/rustlib/$sindri_t/lib" ]; then
    \\    use_zig "$sindri_t"
    \\    [ "$sindri_t" = "$HOST" ] || tar -xf "$RUNTIME/$sindri_t.tar" -C "$ZIG_GLOBAL_CACHE_DIR"
    \\    sindri_triples="$sindri_triples $sindri_t"
    \\  else
    \\    echo "rust_deps: no std for $sindri_t in the rust toolchain; skipped"
    \\  fi
);

const deps_lines = action.scriptLines(
    \\W="$ROOT/.sindri-rust-deps"
    \\mkdir -p "$W"
    \\for sindri_m in $sindri_manifests; do
    \\  sindri_d="$(dirname "$sindri_m")"
    \\  mkdir -p "$sindri_d/src"
    \\  : > "$sindri_d/src/lib.rs"
    \\  {
    \\    printf '%s\n' build.rs
    \\    sed -n -e "s/^[[:space:]]*path[[:space:]]*=[[:space:]]*[\"']\([^\"']*\.rs\)[\"'].*/\1/p" -e "s/^[[:space:]]*build[[:space:]]*=[[:space:]]*[\"']\([^\"']*\.rs\)[\"'].*/\1/p" "$sindri_m"
    \\    awk -F'"' '/^\[\[bin\]\]/{d="src/bin"} /^\[\[test\]\]/{d="tests"} /^\[\[bench\]\]/{d="benches"} /^\[\[example\]\]/{d="examples"} /^\[[^[]/{d=""} d != "" && /^[[:space:]]*name[[:space:]]*=/{print d "/" $2 ".rs"}' "$sindri_m"
    \\  } | while read -r sindri_p; do
    \\    mkdir -p "$sindri_d/$(dirname "$sindri_p")"
    \\    [ -f "$sindri_d/$sindri_p" ] || printf 'fn main() {}\n' > "$sindri_d/$sindri_p"
    \\  done
    \\done
    \\for sindri_t in $sindri_triples; do
    \\  for sindri_m in $sindri_manifests; do
    \\    cargo_offline $sindri_cargo --manifest-path "$sindri_m" --target "$sindri_t" || echo "rust_deps: cargo failed for $sindri_m on $sindri_t; its actions build the dependencies the archive lacks" >&2
    \\  done
    \\done
    \\awk -F'"' '/^\[\[package\]\]/{if (n != "") print n, r; n=""; r=0} /^name = /{n=$2} /^source = "registry\+/{r=1} END{if (n != "") print n, r}' Cargo.lock > "$W/packages"
    \\awk '$2 == 0 {print $1}' "$W/packages" | LC_ALL=C sort -u > "$W/path"
    \\awk '$2 == 1 {print $1}' "$W/packages" | LC_ALL=C sort -u | LC_ALL=C comm -23 - "$W/path" > "$W/registry"
    \\for sindri_u in "$CARGO_TARGET_DIR"/*/build/* "$CARGO_TARGET_DIR"/*/*/build/*; do
    \\  [ -d "$sindri_u" ] || continue
    \\  grep -qxF "$(basename "$sindri_u")" "$W/registry" || rm -rf "$sindri_u"
    \\done
    \\find "$CARGO_TARGET_DIR" -path '*/build/*/run/*' \( -name root-output -o -name output \) -exec sed -i.sindri-bak "s|$CARGO_TARGET_DIR|/sindri-cargo-target|g" {} +
    \\find "$CARGO_TARGET_DIR" -type f \( -name '*.sindri-bak' -o -path '*/build/*/out/*.d' -o -name '*.rcgu.o' \) -exec rm -f {} +
    \\cd "$CARGO_TARGET_DIR"
    \\find . -exec touch -h -t 200001010000 {} +
    \\find . -type f \( -path './*/build/*' -o -path './*/*/build/*' \) | LC_ALL=C sort > "$W/files"
    \\if tar --version 2>/dev/null | grep -q 'GNU tar'; then
    \\  XZ_OPT='-1 -T4' tar -cJf "$ROOT/$OUT" --owner=0 --group=0 --numeric-owner -T "$W/files"
    \\else
    \\  tar --options xz:compression-level=1,xz:threads=4 -cJf "$ROOT/$OUT" --uid 0 --gid 0 --no-mac-metadata --no-xattrs -T "$W/files"
    \\fi
    \\sindri_size="$(wc -c < "$ROOT/$OUT" | tr -d ' ')"
    \\echo "rust_deps: $(wc -l < "$W/files" | tr -d ' ') files, $sindri_size bytes"
    \\[ "$sindri_size" -lt 94371840 ] || echo "rust_deps: over 90 MiB, near the remote cache's 95 MiB upload limit: over it, every machine builds its own archive (docs/decisions/0144-prebuilt-cargo-dependencies.md)" >&2
);

const runtime_lines = action.scriptLines(
    \\W="$ROOT/.sindri-zig-cc-runtime"
    \\mkdir -p "$W"
    \\if [ -d "$(rustc --print sysroot)/lib/rustlib/$TARGET/lib" ]; then
    \\  LINKER="$BIN/zig-cc-$(zig_target "$TARGET")"
    \\  printf 'fn main() {}\n' > "$W/main.rs"
    \\  printf '%s\n' 'extern crate proc_macro;' > "$W/pm.rs"
    \\  for flags in '-C opt-level=0 -C debuginfo=0' '-C opt-level=0 -C debuginfo=2' '-C opt-level=3 -C debuginfo=0 -C strip=debuginfo'; do
    \\    rustc --edition 2021 --target "$TARGET" -C linker="$LINKER" $flags -o "$W/main" "$W/main.rs"
    \\    if [ "$TARGET" = "$HOST" ]; then
    \\      rustc --edition 2021 --crate-type proc-macro -C linker="$LINKER" $flags --out-dir "$W" "$W/pm.rs"
    \\    fi
    \\  done
    \\fi
    \\cd "$ZIG_GLOBAL_CACHE_DIR"
    \\rm -rf z tmp
    \\find . -exec touch -h -t 200001010000 {} +
    \\find . -type f | LC_ALL=C sort > "$W/files"
    \\if tar --version 2>/dev/null | grep -q 'GNU tar'; then
    \\  tar -cf "$ROOT/$OUT" --owner=0 --group=0 --numeric-owner -T "$W/files"
    \\else
    \\  tar -cf "$ROOT/$OUT" --uid 0 --gid 0 --no-mac-metadata --no-xattrs -T "$W/files"
    \\fi
);

const testing = @import("testing.zig");

pub fn workspaceDep(ctx: *Context, label: []const u8, depset: u64) Error!Dep {
    return .{ .label = label, .providers = try ctx.list(Provider, &.{ try target_mod.defaultInfo(ctx, depset), try workspaceProvider(ctx, label) }) };
}

fn renderedScript(ctx: *Context, steps: []const Step) ![]const u8 {
    const argv = try action.render(ctx, steps, .sandbox);
    try std.testing.expectEqual(@as(usize, 4), argv.len);
    try std.testing.expectEqualStrings("/bin/sh", argv[0]);
    return argv[2];
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("missing: {s}\n", .{needle});
        return error.TestExpectedContains;
    }
}

test "target is the host, a supported triple or an error" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    try std.testing.expectEqualDeep(CargoTarget.host, try target(ctx, .{}));
    try std.testing.expectEqualDeep(CargoTarget{ .triple = "x86_64-unknown-linux-gnu" }, try target(ctx, try t.withAttrs(.{}, &.{.{ "target", testing.str("x86_64-unknown-linux-gnu") }})));
    try std.testing.expectError(error.RuleFailed, target(ctx, try t.withAttrs(.{}, &.{.{ "target", testing.str("x86_64-unknown-linux-musl") }})));
    try std.testing.expectEqualStrings("attribute 'target' must be one of x86_64-unknown-linux-gnu, aarch64-unknown-linux-gnu, x86_64-apple-darwin, aarch64-apple-darwin, got 'x86_64-unknown-linux-musl'", ctx.message);
    try std.testing.expectError(error.RuleFailed, target(ctx, try t.withAttrs(.{}, &.{.{ "target", .{ .bool = true } }})));
    try std.testing.expectEqualStrings("attribute 'target' must be a string", ctx.message);
}

test "packageName defaults to the target name" {
    var t = testing.Fixture.init();
    defer t.deinit();
    try std.testing.expectEqualStrings("ffi", packageName(.{ .name = "ffi" }));
    try std.testing.expectEqualStrings("ffi-core", packageName(try t.withAttrs(.{ .name = "ffi" }, &.{.{ "package", testing.str("ffi-core") }})));
}

test "packageSelector names the package or the package's manifest" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const core: Input = .{ .pkg = "libs/rust/core", .name = "test" };
    const manifest = try (try (try cargo(ctx, "test")).args(ctx, try packageSelector(ctx, core))).render(ctx);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "cargo_offline", "test", "--manifest-path", "libs/rust/core/Cargo.toml" }), manifest);
    const named = try (try (try cargo(ctx, "test")).args(ctx, try packageSelector(ctx, try t.withAttrs(core, &.{.{ "package", testing.str("core") }})))).render(ctx);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "cargo_offline", "test", "-p", "core" }), named);
}

test "linkLibraries follows the triple's libc" {
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "c", "unwind" }), linkLibraries(.{ .triple = "x86_64-unknown-linux-gnu" }));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "c", "unwind" }), linkLibraries(.{ .triple = "aarch64-unknown-linux-gnu" }));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"c"}), linkLibraries(.{ .triple = "aarch64-apple-darwin" }));
    try std.testing.expectEqual(@as(usize, 0), linkLibraries(.host).len);
}

test "prelude renders the workspace checks, scratch dirs, linker wrappers, runtime and offline cargo" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const expected = try std.mem.join(ctx.arena, "\n", try ctx.concat([]const u8, &.{
        &.{
            "set -eu",
            "for sindri_f in 'Cargo.toml' 'Cargo.lock'; do",
            "  [ -f \"$sindri_f\" ] || { printf 'missing input %s: %s\\n' \"$sindri_f\" 'add //:cargo-workspace to this target'\\''s deps' >&2; exit 1; }",
            "done",
            "export TMPDIR=/tmp HOME=\"$PWD/.sindri-home\" CARGO_HOME=\"$PWD/.sindri-cargo-home\" CARGO_TARGET_DIR=\"$PWD/.sindri-cargo-target\" ZIG_GLOBAL_CACHE_DIR=\"$PWD/.sindri-zig-cache\"",
            "mkdir -p \"$HOME\" \"$CARGO_HOME\" \"$CARGO_TARGET_DIR\" \"$ZIG_GLOBAL_CACHE_DIR\"",
        },
        environment,
        writable_lockfile,
        sandbox_members,
        &.{ "TARGET='x86_64-unknown-linux-gnu'", "HOST=\"$(rustc -vV | sed -n 's/^host: //p')\"" },
        &zig_target_function,
        wrappers,
        use_zig,
        &.{"RUNTIME='zig-cc-runtime'"},
        unpack_runtime,
        cargo_offline,
        &.{"'cargo_offline' 'build' '--target' \"$TARGET\""},
    }));
    const steps = try ctx.concat(Step, &.{ try prelude(ctx, .{ .triple = "x86_64-unknown-linux-gnu" }, "zig-cc-runtime"), &.{.{ .run = try (try cargo(ctx, "build")).args(ctx, &.{target_arg}) }} });
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "/bin/sh", "-c", expected, "--" }), try action.render(ctx, steps, .sandbox));
}

test "prelude for the host sets TARGET from HOST and lists every Cargo target" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const host = try renderedScript(ctx, try prelude(ctx, .host, null));
    try expectContains(host, "\nHOST=\"$(rustc -vV | sed -n 's/^host: //p')\"\nTARGET=\"$HOST\"\nzig_target() {\n");
    try std.testing.expect(std.mem.indexOf(u8, host, "TARGET='") == null);
    try std.testing.expect(std.mem.indexOf(u8, host, "RUNTIME=") == null);
    for (cargo_targets) |c| try expectContains(host, try ctx.print("\n    {s}) echo {s} ;;\n", .{ c.rust, c.zig }));
}

test "cachedTarget runs one cached action and copies its outputs to the workspace" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const input: Input = .{ .pkg = "libs/rust/ffi", .name = "ffi", .src_artifact_ids = &.{7}, .deps = try ctx.list(Dep, &.{try workspaceDep(ctx, "//:cargo-workspace", 3)}) };
    const steps = try ctx.list(Step, &.{ .{ .mkdir_parent = .{ .out = "dist/libffi.a" } }, .{ .run = try (try cargo(ctx, "build")).args(ctx, &.{target_arg}) } });
    const out = try cachedTarget(ctx, input, .{ .target = .{ .triple = "x86_64-unknown-linux-gnu" }, .runtime = "zig-cc-runtime", .deps = "cargo-deps-release.tar.xz", .steps = steps });
    const copy = "set -eu\nSINDRI_OUTPUTS=\"$PWD\"\ncd \"$SINDRI_WORKSPACE_ROOT\"\nmkdir -p \"$(dirname 'dist/libffi.a')\"\nrm -f 'dist/libffi.a'\ncp \"$SINDRI_OUTPUTS\"/'dist/libffi.a' 'dist/libffi.a'";
    try std.testing.expectEqual(@as(usize, 1), out.actions.len);
    const a = out.actions[0];
    const want_steps = try ctx.concat(Step, &.{
        try prelude(ctx, .{ .triple = "x86_64-unknown-linux-gnu" }, "zig-cc-runtime"),
        &.{.{ .script = .{ .lines = unpack_deps_lines, .vars = &.{.{ .name = "CARGO_DEPS", .value = .{ .in = "cargo-deps-release.tar.xz" } }} } }},
        steps,
    });
    try std.testing.expectEqualDeep(try action.render(ctx, want_steps, .sandbox), a.argv);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"dist/libffi.a"}), a.outputs);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "rust", "zig" }), a.toolchains);
    try std.testing.expectEqualDeep(@as([]const root.StoreRequest, &.{.{ .role = "cargo_crates", .label = "//:cargo-workspace" }}), a.stores);
    try std.testing.expectEqualDeep(@as([]const root.EnvVar, &.{.{ .key = "PATH", .value = "/usr/bin:/bin" }}), a.env);
    try std.testing.expectEqual(@as(u64, 0), a.input_depset);
    try std.testing.expectEqualDeep(@as([]const root.DepsetDecl, &.{ .{ .direct = &.{7}, .transitive = &.{3} }, .{ .generated = &.{"dist/libffi.a"} } }), out.depsets);
    const spec = out.run_spec.?;
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "/bin/sh", "-c", copy, "--" }), spec.entrypoint);
    try std.testing.expectEqual(@as(u64, 1), spec.input_depset);
    try std.testing.expectEqualDeep(@as([]const Provider, &.{try target_mod.defaultInfo(ctx, 1)}), out.providers);
}

test "cachedTarget without outputs only changes to the workspace" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const out = try cachedTarget(ctx, .{ .deps = try ctx.list(Dep, &.{try workspaceDep(ctx, "//:cargo-workspace", 3)}) }, .{ .target = .host, .runtime = null, .deps = null, .steps = &.{.{ .run = try cargo(ctx, "test") }} });
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "/bin/sh", "-c", "set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"", "--" }), out.run_spec.?.entrypoint);
}

test "runtimeSteps builds the zig cc runtime archive for a triple" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const expected = try std.mem.join(ctx.arena, "\n", try ctx.concat([]const u8, &.{
        &.{
            "set -eu",
            "export TMPDIR=/tmp HOME=\"$PWD/.sindri-home\" CARGO_HOME=\"$PWD/.sindri-cargo-home\" CARGO_TARGET_DIR=\"$PWD/.sindri-cargo-target\" ZIG_GLOBAL_CACHE_DIR=\"$PWD/.sindri-zig-cache\"",
            "mkdir -p \"$HOME\" \"$CARGO_HOME\" \"$CARGO_TARGET_DIR\" \"$ZIG_GLOBAL_CACHE_DIR\"",
        },
        environment,
        &.{ "TARGET='aarch64-apple-darwin'", "HOST=\"$(rustc -vV | sed -n 's/^host: //p')\"" },
        &zig_target_function,
        wrappers,
        use_zig,
        &.{"OUT='zig-cc-runtime/aarch64-apple-darwin.tar'"},
        runtime_lines,
    }));
    const steps = try runtimeSteps(ctx, "aarch64-apple-darwin", "zig-cc-runtime/aarch64-apple-darwin.tar");
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "/bin/sh", "-c", expected, "--" }), try action.render(ctx, steps, .sandbox));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"zig-cc-runtime/aarch64-apple-darwin.tar"}), try action.outputs(ctx, steps));
}

test "zigLinks collects the static libraries of the deps, one per build option" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const lib = struct {
        fn of(c: *Context, label: []const u8, option: []const u8, archive: []const u8) !Dep {
            return .{ .label = label, .providers = try c.list(Provider, &.{ try target_mod.defaultInfo(c, 2), try staticLibProvider(c, .{ .archive = archive, .option = option, .target = "", .libraries = &.{} }) }) };
        }
    }.of;
    const source: Dep = .{ .label = "//a:src", .providers = &.{.{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = 4 } }} }} };
    const malformed: Dep = .{ .label = "//a:bad", .providers = &.{.{ .name = "RustStaticLibInfo", .fields = &.{.{ .key = "archive", .value = .{ .string = "x.a" } }} }} };
    try std.testing.expectEqual(@as(usize, 0), (try zigLinks(ctx, .{ .deps = &.{source} })).len);
    try std.testing.expectEqualDeep(@as([]const ZigLink, &.{ .{ .option = "ffi", .archive = "dist/a/libffi.a" }, .{ .option = "other", .archive = "dist/b/libother.a" } }), try zigLinks(ctx, .{ .deps = &.{ try lib(ctx, "//a:a", "ffi", "dist/a/libffi.a"), source, try lib(ctx, "//b:b", "other", "dist/b/libother.a") } }));
    try std.testing.expectError(error.RuleFailed, zigLinks(ctx, .{ .deps = &.{ try lib(ctx, "//a:a", "ffi", "a.a"), try lib(ctx, "//b:b", "ffi", "b.a") } }));
    try std.testing.expectEqualStrings("two deps set the zig build option 'ffi'", ctx.message);
    try std.testing.expectError(error.RuleFailed, zigLinks(ctx, .{ .deps = &.{malformed} }));
    try std.testing.expectEqualStrings("dep //a:bad has a malformed RustStaticLibInfo provider", ctx.message);
}

test "zigCcRuntime finds exactly one runtime dep" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const runtime = struct {
        fn of(c: *Context, label: []const u8, dir: []const u8) !Dep {
            return .{ .label = label, .providers = try c.list(Provider, &.{ try target_mod.defaultInfo(c, 2), try runtimeProvider(c, dir) }) };
        }
    }.of;
    const source: Dep = .{ .label = "//:cargo-workspace", .providers = &.{.{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = 4 } }} }} };
    const malformed: Dep = .{ .label = "//:bad", .providers = &.{.{ .name = "ZigCcRuntimeInfo" }} };
    try std.testing.expectEqualStrings("zig-cc-runtime", try zigCcRuntime(ctx, .{ .deps = &.{ source, try runtime(ctx, "//:zig-cc-runtime", "zig-cc-runtime") } }));
    try std.testing.expectError(error.RuleFailed, zigCcRuntime(ctx, .{ .deps = &.{source} }));
    try std.testing.expectEqualStrings("no dep provides ZigCcRuntimeInfo: add //:zig-cc-runtime to this target's deps", ctx.message);
    try std.testing.expectError(error.RuleFailed, zigCcRuntime(ctx, .{ .deps = &.{ try runtime(ctx, "//:a", "a"), try runtime(ctx, "//:b", "b") } }));
    try std.testing.expectEqualStrings("more than one dep provides ZigCcRuntimeInfo", ctx.message);
    try std.testing.expectError(error.RuleFailed, zigCcRuntime(ctx, .{ .deps = &.{malformed} }));
    try std.testing.expectEqualStrings("dep //:bad has a malformed ZigCcRuntimeInfo provider", ctx.message);
}

test "cargoDeps picks the deps archive of the mode" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const dep = struct {
        fn of(c: *Context, label: []const u8, mode: DepsMode) !Dep {
            return .{ .label = label, .providers = try c.list(Provider, &.{ try target_mod.defaultInfo(c, 2), try depsProvider(c, .{ .archive = try c.print("{s}.tar.xz", .{label}), .mode = mode }) }) };
        }
    }.of;
    const all = try ctx.list(Dep, &.{ try dep(ctx, "t", .@"test"), try dep(ctx, "c", .clippy), try dep(ctx, "r", .{ .build = "release" }) });
    try std.testing.expectEqualStrings("t.tar.xz", (try cargoDeps(ctx, .{ .deps = all }, .@"test")).?);
    try std.testing.expectEqualStrings("c.tar.xz", (try cargoDeps(ctx, .{ .deps = all }, .clippy)).?);
    try std.testing.expectEqualStrings("r.tar.xz", (try cargoDeps(ctx, .{ .deps = all }, .{ .build = "release" })).?);
    try std.testing.expectEqual(@as(?[]const u8, null), try cargoDeps(ctx, .{ .deps = all }, .{ .build = "dev" }));
    try std.testing.expectEqual(@as(?[]const u8, null), try cargoDeps(ctx, .{}, .@"test"));
    try std.testing.expectError(error.RuleFailed, cargoDeps(ctx, .{ .deps = &.{ try dep(ctx, "a", .@"test"), try dep(ctx, "b", .@"test") } }, .@"test"));
    try std.testing.expectEqualStrings("more than one dep provides RustDepsInfo for test", ctx.message);
}

test "freshDepsCheck records cargo's messages and fails on rebuilt crates.io packages" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const cmd = try (try cargo(ctx, "test")).arg(ctx, "--no-run");
    try std.testing.expectEqual(@as(usize, 0), (try freshDepsCheck(ctx, .{}, cmd)).len);
    const want = try action.render(ctx, &.{ .{ .run_to = .{ .cmd = try cmd.arg(ctx, "--message-format=json"), .dest = .{ .lit = ".sindri-cargo-messages" } } }, .{ .script = .{ .lines = fresh_deps_lines } } }, .sandbox);
    try std.testing.expectEqualDeep(want, try action.render(ctx, try freshDepsCheck(ctx, try t.withAttrs(.{}, &.{.{ "fresh_deps", .{ .bool = true } }}), cmd), .sandbox));
}

test "depsSteps loops over the triples and manifests and configures clippy offline" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const triples = [_]CargoTarget{ .host, .{ .triple = "aarch64-unknown-linux-gnu" } };
    const manifests = [_][]const u8{"libs/rust/a/Cargo.toml"};
    const build = try renderedScript(ctx, try depsSteps(ctx, .{ .build = "release" }, &triples, &manifests, "d.tar.xz"));
    const clippy = try renderedScript(ctx, try depsSteps(ctx, .clippy, &triples, &manifests, "d.tar.xz"));
    try expectContains(build, "for sindri_t in $HOST 'aarch64-unknown-linux-gnu'; do");
    try expectContains(build, "sindri_manifests='libs/rust/a/Cargo.toml'");
    try expectContains(build, "sindri_cargo='build --profile release'");
    try expectContains(build, "OUT='d.tar.xz'");
    try std.testing.expect(std.mem.indexOf(u8, build, "config.toml") == null);
    try expectContains(clippy, "sindri_cargo='clippy --all-targets'");
    try expectContains(clippy, "> \"$CARGO_HOME/config.toml\"");
}

test "a cargo_workspace target groups its files and defines the rust plugin's store over its one Cargo.lock" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const ws: Input = .{ .label = "//:cargo-workspace", .name = "cargo-workspace", .srcs = &.{ "Cargo.toml", "Cargo.lock", "rustfmt.toml" }, .src_artifact_ids = &.{ 1, 2, 3 } };
    const out = try workspaceOfTarget(ctx, ws);
    try std.testing.expectEqualStrings(
        \\{"depsets":[{"direct":[1,2,3],"generated":[],"transitive":[]}],"actions":[],"run_spec":null,"providers":[{"name":"DefaultInfo","fields":[{"key":"files","value":{"type":"depset","value":0}}]},{"name":"CargoWorkspaceInfo","fields":[{"key":"store","value":{"type":"string","value":"//:cargo-workspace"}}]},{"name":"StoreInfo","fields":[{"key":"label","value":{"type":"string","value":"//:cargo-workspace"}},{"key":"plugin","value":{"type":"string","value":"rust"}}]}],"externals":[],"store":{"plugin":"rust","lockfiles":["Cargo.lock"]}}
    , try t.encode(out));
    const nested: Input = .{ .label = "//apps/x:crates", .pkg = "apps/x", .name = "crates", .srcs = &.{ "testdata/ws/Cargo.toml", "testdata/ws/Cargo.lock" }, .src_artifact_ids = &.{ 1, 2 } };
    try std.testing.expectEqualDeep(root.StoreDef{ .plugin = "rust", .lockfiles = &.{"apps/x/testdata/ws/Cargo.lock"} }, (try workspaceOfTarget(ctx, nested)).store.?);
}

test "a cargo_workspace target needs exactly one Cargo.lock" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    try std.testing.expectError(error.RuleFailed, workspaceOfTarget(ctx, .{ .label = "//:w", .name = "w", .srcs = &.{"Cargo.toml"}, .src_artifact_ids = &.{1} }));
    try std.testing.expectEqualStrings("attribute 'srcs' must name the Cargo workspace's Cargo.lock: cargo_workspace defines the rust plugin's crate store from it", ctx.message);
    try std.testing.expectError(error.RuleFailed, workspaceOfTarget(ctx, .{ .label = "//:w", .name = "w", .srcs = &.{ "Cargo.lock", "b/Cargo.lock" }, .src_artifact_ids = &.{ 1, 2 } }));
    try std.testing.expectEqualStrings("a Cargo workspace has one Cargo.lock, but srcs name 'Cargo.lock' and 'b/Cargo.lock'; give each Cargo workspace its own cargo_workspace target", ctx.message);
}

test "each Cargo action requests the crate store of the one Cargo workspace among its deps, as cargo_crates" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const root_ws = try workspaceDep(ctx, "//:cargo-workspace", 3);
    const other_ws = try workspaceDep(ctx, "//tools:cargo-workspace", 4);
    const source: Dep = .{ .label = "//a:src" };
    try std.testing.expectEqualDeep(@as([]const root.StoreRequest, &.{.{ .role = "cargo_crates", .label = "//:cargo-workspace" }}), try stores(ctx, .{ .deps = &.{ source, root_ws } }));
    try std.testing.expectEqualDeep(@as([]const root.StoreRequest, &.{.{ .role = "cargo_crates", .label = "//tools:cargo-workspace" }}), try stores(ctx, .{ .deps = &.{other_ws} }));
    try std.testing.expectError(error.RuleFailed, stores(ctx, .{ .deps = &.{source} }));
    try std.testing.expectEqualStrings("no dep provides CargoWorkspaceInfo: add //:cargo-workspace to this target's deps", ctx.message);
    try std.testing.expectError(error.RuleFailed, stores(ctx, .{ .deps = &.{ root_ws, other_ws } }));
    try std.testing.expectEqualStrings("more than one dep provides CargoWorkspaceInfo: //:cargo-workspace and //tools:cargo-workspace", ctx.message);
    const malformed: Dep = .{ .label = "//:bad", .providers = &.{.{ .name = "CargoWorkspaceInfo", .fields = &.{.{ .key = "store", .value = .{ .boolean = true } }} }} };
    try std.testing.expectError(error.RuleFailed, stores(ctx, .{ .deps = &.{malformed} }));
    try std.testing.expectEqualStrings("dep //:bad has a malformed CargoWorkspaceInfo provider", ctx.message);
}
