
import Action exposing [Step]
import Rule exposing [Input, Output, Provider]
import Attr
import Target
import Toolchain
import Cmd exposing [Arg]

Rust :: [].{

	toolchains : List(Str)
	toolchains = ["rust", Rust.crate_store, "zig"]

	zig_cache_epoch : { key : Str, value : Str }
	zig_cache_epoch = { key: "SINDRI_ZIG_CACHE_EPOCH", value: "1" }

	crate_store : Str
	crate_store = "cargo_crates"

	cargo_targets : List((Str, Str))
	cargo_targets = [
		("x86_64-unknown-linux-gnu", "x86_64-linux-gnu.2.31"),
		("aarch64-unknown-linux-gnu", "aarch64-linux-gnu.2.31"),
		("x86_64-apple-darwin", "x86_64-macos"),
		("aarch64-apple-darwin", "aarch64-macos"),
	]

	CargoTarget : [Host, Triple(Str)]

	target : Input -> Try(CargoTarget, Str)
	target = |input|
		match Attr.get(input, "target") {
			Err(Absent) => Ok(Host)
			Ok(String(triple)) | Ok(Array([String(triple)])) =>
				if Rust.cargo_targets.any(|(rust, _)| rust == triple) {
					Ok(Triple(triple))
				} else {
					Err("attribute 'target' must be one of ${Str.join_with(Rust.cargo_targets.map(|(rust, _)| rust), ", ")}, got '${triple}'")
				}
			Ok(_) => Err("attribute 'target' must be a string")
		}

	native : CargoTarget -> Bool
	native = |t|
		match t {
			Host => Bool.True
			Triple(triple) => triple.contains("apple-darwin")
		}

	triple_or_host : CargoTarget -> Str
	triple_or_host = |t|
		match t {
			Host => ""
			Triple(triple) => triple
		}

	package_name : Input -> Str
	package_name = |input| Attr.string_or(input, "package", input.name)

	package_selector : Input -> List(Arg)
	package_selector = |input|
		match Attr.string(input, "package") {
			Ok(name) => [Opt("-p", Lit(name))]
			Err(Absent) => [Opt("--manifest-path", In(Target.workspace_path(input, "Cargo.toml")))]
		}

	cargo : Str -> Cmd
	cargo = |subcommand| Cmd.new("cargo_offline").arg(subcommand)

	target_arg : Arg
	target_arg = Opt("--target", Env("TARGET"))

	rustfmt_cmd : Cmd
	rustfmt_cmd = Cmd.new("rustfmt").args([Opt("--config-path", In("rustfmt.toml"))])

	rustfmt_srcs : Input -> Try(List(Str), Str)
	rustfmt_srcs = |input| {
		srcs = Toolchain.src_args(input)?
		match srcs.find_first(|src| !src.ends_with(".rs")) {
			Ok(src) => Err("attribute 'srcs' must name only .rs files, got '${src}'")
			Err(_) => Ok(srcs)
		}
	}

	cached_target : Input, { target : CargoTarget, runtime : [Runtime(Str), NoRuntime], deps : [Deps(Str), NoDeps], steps : List(Step) } -> Output
	cached_target = |input, spec| {
		action =
			Action.new(0)
				.steps(Rust.prelude(spec.target, spec.runtime))
				.steps(Rust.unpack_deps(spec.deps))
				.steps(spec.steps)
				.toolchains(Rust.toolchains)
				.build()
		Rust.cached_output(input, action)
	}

	all_members_present : Step
	all_members_present = Script(all_members_present_lines, [])

	cached_output : Input, Rule.Action -> Output
	cached_output = |input, action| {
		depsets: [Target.inputs_depset(input), { direct: [], generated: action.outputs, transitive: [] }],
		actions: [action],
		run_spec: Some({
			entrypoint: Action.render(if (action.outputs.is_empty()) [] else [CopyToWorkspace(action.outputs)], Workspace),
			pass_through_env: ["PATH", "HOME", "TMPDIR"],
			input_depset: 1,
			toolchains: [],
			exec: Any,
		}),
		providers: [Target.default_info(1)],
		externals: [],
	}

	DepsMode : [Test, Clippy, Build(Str)]

	deps_mode_name : DepsMode -> Str
	deps_mode_name = |mode|
		match mode {
			Test => "test"
			Clippy => "clippy"
			Build(profile) => "build:${profile}"
		}

	deps_provider : { archive : Str, mode : DepsMode } -> Provider
	deps_provider = |info| { name: deps_provider_name, fields: [{ key: "archive", value: String(info.archive) }, { key: "mode", value: String(Rust.deps_mode_name(info.mode)) }] }

	cargo_deps : Input, DepsMode -> Try([Deps(Str), NoDeps], Str)
	cargo_deps = |input, mode| {
		name = Rust.deps_mode_name(mode)
		match Target.dep_providers(input, deps_provider_name, decode_deps)?.keep_if(|(_, m)| m == name) {
			[] => Ok(NoDeps)
			[(archive, _)] => Ok(Deps(archive))
			_ => Err("more than one dep provides ${deps_provider_name} for ${name}")
		}
	}

	unpack_deps : [Deps(Str), NoDeps] -> List(Step)
	unpack_deps = |deps|
		match deps {
			NoDeps => []
			Deps(archive) => [Script(unpack_deps_lines, [("CARGO_DEPS", In(archive))])]
		}

	fresh_deps_check : Input, Cmd -> Try(List(Step), Str)
	fresh_deps_check = |input, cmd|
		if Attr.bool_or(input, "fresh_deps", Bool.False)? {
			Ok([RunTo(cmd.arg("--message-format=json"), Lit(".sindri-cargo-messages")), Script(fresh_deps_lines, [])])
		} else {
			Ok([])
		}

	clippy_config : Step
	clippy_config = Script(["printf '[net]\\noffline = true\\n[source.crates-io]\\nreplace-with = \"sindri\"\\n[source.sindri]\\ndirectory = \"%s\"\\n' \"\$STORE\" > \"\$CARGO_HOME/config.toml\""], [])

	deps_steps : DepsMode, List(CargoTarget), List(Str), Str -> List(Step)
	deps_steps = |mode, triples, manifests, out| {
		cmd =
			match mode {
				Test => ["test", "--no-run"]
				Clippy => ["clippy", "--all-targets"]
				Build(profile) => ["build", "--profile", profile]
			}
		names = triples.map(
			|t|
				match t {
					Host => "\$HOST"
					Triple(triple) => Cmd.shell_quote(triple)
				},
		)
		config = if (mode == Clippy) [Rust.clippy_config] else []
		config.concat([
			Script(
				["sindri_triples=", "for sindri_t in ${Str.join_with(names, " ")}; do"]
					.concat(deps_triple_lines)
					.concat(["done", "sindri_manifests=${Cmd.shell_quote(Str.join_with(manifests, " "))}", "sindri_cargo=${Cmd.shell_quote(Str.join_with(cmd, " "))}"])
					.concat(deps_lines),
				[("OUT", Out(out))],
			),
		])
	}

	prelude : CargoTarget, [Runtime(Str), NoRuntime] -> List(Step)
	prelude = |cargo_target, runtime|
		[
			RequireFiles(["Cargo.toml", "Cargo.lock"], "add //:cargo-workspace to this target's deps"),
			scratch,
			Script(environment, []),
			Script(writable_lockfile, []),
			Script(sandbox_members, []),
		]
			.concat(linker_steps(cargo_target))
			.concat(
				match runtime {
					Runtime(dir) => [Script(unpack_runtime, [("RUNTIME", In(dir))])]
					NoRuntime => []
				},
			)
			.concat([Script(cargo_offline, [])])

	runtime_provider : Str -> Provider
	runtime_provider = |dir| { name: runtime_provider_name, fields: [{ key: "dir", value: String(dir) }] }

	zig_cc_runtime : Input -> Try([Runtime(Str), NoRuntime], Str)
	zig_cc_runtime = |input|
		match Target.dep_providers(input, runtime_provider_name, decode_runtime)? {
			[dir] => Ok(Runtime(dir))
			[] => Err("no dep provides ${runtime_provider_name}: add //:zig-cc-runtime to this target's deps")
			_ => Err("more than one dep provides ${runtime_provider_name}")
		}

	runtime_dep : { label : Str, providers : List(Provider) }
	runtime_dep = { label: "//:zig-cc-runtime", providers: [Target.default_info(9), Rust.runtime_provider("zig-cc-runtime")] }

	runtime_steps : Str, Str -> List(Step)
	runtime_steps = |triple, archive|
		[scratch, Script(environment, [])]
			.concat(linker_steps(Triple(triple)))
			.append(Script(runtime_lines, [("OUT", Out(archive))]))

	StaticLibInfo : { archive : Str, option : Str, target : Str, libraries : List(Str) }

	static_lib_provider : StaticLibInfo -> Provider
	static_lib_provider = |info| {
		name: static_lib_provider_name,
		fields: [
			{ key: "archive", value: String(info.archive) },
			{ key: "option", value: String(info.option) },
			{ key: "target", value: String(info.target) },
			{ key: "libraries", value: StringList(info.libraries) },
		],
	}

	link_libraries : CargoTarget -> List(Str)
	link_libraries = |t|
		match t {
			Host => []
			Triple(triple) =>
				if triple.contains("-linux-") {
					["c", "unwind"]
				} else if triple.contains("-apple-") {
					["c"]
				} else {
					[]
				}
		}

	zig_links : Input -> Try(List((Str, Str)), Str)
	zig_links = |input| {
		libs = Target.dep_providers(input, static_lib_provider_name, decode_static_lib)?
		libs.fold_try(
			[],
			|acc, lib|
				if acc.any(|(option, _)| option == lib.option) {
					Err("two deps set the zig build option '${lib.option}'")
				} else {
					Ok(acc.append((lib.option, lib.archive)))
				},
		)
	}
}

static_lib_provider_name : Str
static_lib_provider_name = "RustStaticLibInfo"

runtime_provider_name : Str
runtime_provider_name = "ZigCcRuntimeInfo"

deps_provider_name : Str
deps_provider_name = "RustDepsInfo"

decode_deps : Provider -> Try((Str, Str), [Malformed])
decode_deps = |p|
	match (Target.provider_field(p, "archive"), Target.provider_field(p, "mode")) {
		(Ok(String(archive)), Ok(String(mode))) => Ok((archive, mode))
		_ => Err(Malformed)
	}

decode_runtime : Provider -> Try(Str, [Malformed])
decode_runtime = |p|
	match Target.provider_field(p, "dir") {
		Ok(String(dir)) => Ok(dir)
		_ => Err(Malformed)
	}

decode_static_lib : Provider -> Try(Rust.StaticLibInfo, [Malformed])
decode_static_lib = |p|
	match (Target.provider_field(p, "archive"), Target.provider_field(p, "option"), Target.provider_field(p, "target"), Target.provider_field(p, "libraries")) {
		(Ok(String(archive)), Ok(String(option)), Ok(String(target)), Ok(StringList(libraries))) => Ok({ archive, option, target, libraries })
		_ => Err(Malformed)
	}

scratch : Step
scratch = Scratch(["HOME", "CARGO_HOME", "CARGO_TARGET_DIR", "ZIG_GLOBAL_CACHE_DIR"])

environment : List(Str)
environment = [
	"ROOT=\"\$PWD\"",
	"export CARGO_INCREMENTAL=0 ZIG_LOCAL_CACHE_DIR=\"\$ZIG_GLOBAL_CACHE_DIR\"",
	"export DYLD_FALLBACK_LIBRARY_PATH=\"\$SINDRI_TOOLCHAIN_RUST/lib:/usr/local/lib:/usr/lib\"",
	"BIN=\"\$ROOT/.sindri-cargo-bin\"",
	"mkdir -p \"\$BIN\"",
]

writable_lockfile : List(Str)
writable_lockfile = [
	"cp Cargo.lock .sindri-Cargo.lock",
	"rm -f Cargo.lock",
	"mv .sindri-Cargo.lock Cargo.lock",
	"chmod u+w Cargo.lock",
]

sandbox_members : List(Str)
sandbox_members = [
	"sindri_members() {",
	"  awk -v m=\"\$1\" -v k=\"\${2:-}\" -v q=\"'\" '",
	"    /^[[:space:]]*\\[/ && s != 1 { w = (\$0 ~ /^[[:space:]]*\\[workspace\\][[:space:]]*(#.*)?\$/) }",
	"    s == 0 && w && /^[[:space:]]*members[[:space:]]*=/ { s = 1 }",
	"    s == 1 {",
	"      l = \$0; r = \"\"; re = \"\\\"[^\\\"]*\\\"|\" q \"[^\" q \"]*\" q \"|#.*\"",
	"      while (match(l, re)) {",
	"        r = r substr(l, 1, RSTART - 1); t = substr(l, RSTART, RLENGTH); l = substr(l, RSTART + RLENGTH)",
	"        if (t ~ /^#/) { l = \"\"; break }",
	"        if (m == \"list\") print substr(t, 2, length(t) - 2)",
	"      }",
	"      r = r l",
	"      if (r ~ /\\]/) { s = 2; if (m == \"write\") print \"members = [\" k \"]\" }",
	"      next",
	"    }",
	"    m == \"write\" { print }",
	"  ' Cargo.toml",
	"}",
	"sindri_members list > .sindri-members",
	"sindri_kept=",
	": > .sindri-dropped-members",
	"while IFS= read -r sindri_p; do",
	"  sindri_found=",
	"  for sindri_c in \$sindri_p; do",
	"    if [ -f \"\$sindri_c/Cargo.toml\" ]; then sindri_found=1; break; fi",
	"  done",
	"  if [ -n \"\$sindri_found\" ]; then sindri_kept=\"\$sindri_kept\${sindri_kept:+, }\\\"\$sindri_p\\\"\"; else printf '%s\\n' \"\$sindri_p\" >> .sindri-dropped-members; fi",
	"done < .sindri-members",
	"sindri_members write \"\$sindri_kept\" > .sindri-Cargo.toml",
	"rm -f Cargo.toml .sindri-members",
	"mv .sindri-Cargo.toml Cargo.toml",
]

linker_steps : Rust.CargoTarget -> List(Step)
linker_steps = |cargo_target| {
	host = "HOST=\"\$(rustc -vV | sed -n 's/^host: //p')\""
	sets =
		match cargo_target {
			Host => Script([host, "TARGET=\"\$HOST\""], [])
			Triple(triple) => Script([host], [("TARGET", Lit(triple))])
		}
	[sets, Script(zig_target_function, []), Script(wrappers, []), Script(use_zig, [])]
}

zig_target_function : List(Str)
zig_target_function =
	["zig_target() {", "  case \"\$1\" in"]
		.concat(Rust.cargo_targets.map(|(rust, zig)| "    ${rust}) echo ${zig} ;;"))
		.concat(["    *) echo \"unsupported Cargo target \$1\" >&2; return 1 ;;", "  esac", "}"])

wrappers : List(Str)
wrappers = [
	"printf '%s\\n' '#!/bin/sh' 'for a; do shift; case \"\$a\" in -Wl,--fix-cortex-a53-843419|-Wl,-O1|--target=*) ;; *) set -- \"\$@\" \"\$a\" ;; esac; done' 'T=\"\${0##*/zig-cc-}\"' 'case \"\$T\" in *-macos) S=\"\$(xcrun --sdk macosx --show-sdk-path 2>/dev/null)\" && set -- \"\$@\" -F\"\$S/System/Library/Frameworks\" -L\"\$S/usr/lib\" ;; esac' 'exec zig cc -target \"\$T\" \"\$@\"' > \"\$BIN/zig-cc\"",
	"printf '%s\\n' '#!/bin/sh' 'exec zig ar \"\$@\"' > \"\$BIN/zig-ar\"",
	"printf '%s\\n' '#!/bin/sh' 'exec zig ranlib \"\$@\"' > \"\$BIN/zig-ranlib\"",
	"printf '%s\\n' '#!/bin/bash' 'exec \"\$@\" \"--remap-path-prefix=\$SINDRI_CARGO_ROOT=.\" \"--remap-path-prefix=\$SINDRI_CARGO_STORE=/cargo_crates\"' > \"\$BIN/sindri-rustc\"",
	"printf '%s\\n' '#!/bin/sh' 'echo \"pkg-config \$*: Sindri Rust actions have no system libraries; use the crate'\\''s feature that builds the C library from source (often vendored or bundled)\" >&2' 'exit 1' > \"\$BIN/pkg-config\"",
	"chmod +x \"\$BIN/zig-cc\" \"\$BIN/zig-ar\" \"\$BIN/zig-ranlib\" \"\$BIN/sindri-rustc\" \"\$BIN/pkg-config\"",
	"export PATH=\"\$BIN:\$PATH\" PKG_CONFIG=pkg-config PKG_CONFIG_ALLOW_CROSS=1",
]

use_zig : List(Str)
use_zig = [
	"use_zig() {",
	"  CC=\"zig-cc-\$(zig_target \"\$1\")\"",
	"  ln -sf zig-cc \"\$BIN/\$CC\"",
	"  ENV=\"\$(printf %s \"\$1\" | tr 'a-z-' 'A-Z_')\"",
	"  LOWER=\"\$(printf %s \"\$1\" | tr - _)\"",
	"  export \"CARGO_TARGET_\${ENV}_LINKER=\$CC\" \"CC_\$LOWER=\$CC\" \"AR_\$LOWER=zig-ar\" \"RANLIB_\$LOWER=zig-ranlib\"",
	"}",
	"use_zig \"\$HOST\"",
	"use_zig \"\$TARGET\"",
]

unpack_runtime : List(Str)
unpack_runtime = [
	"tar -xf \"\$RUNTIME/\$HOST.tar\" -C \"\$ZIG_GLOBAL_CACHE_DIR\"",
	"[ \"\$TARGET\" = \"\$HOST\" ] || tar -xf \"\$RUNTIME/\$TARGET.tar\" -C \"\$ZIG_GLOBAL_CACHE_DIR\"",
]

cargo_offline : List(Str)
cargo_offline = [
	"STORE=\"\$(cd \"\$SINDRI_TOOLCHAIN_CARGO_CRATES\" && pwd -P)\"",
	"export SINDRI_CARGO_ROOT=\"\$ROOT\" SINDRI_CARGO_STORE=\"\$STORE\" RUSTC_WRAPPER=sindri-rustc",
	"cargo_offline() {",
	"  cargo --offline --config 'source.crates-io.replace-with=\"sindri\"' --config \"source.sindri.directory=\\\"\$STORE\\\"\" \"\$@\"",
	"}",
]

all_members_present_lines : List(Str)
all_members_present_lines = [
	"if [ -s .sindri-dropped-members ]; then",
	"  printf 'the root Cargo.toml members entries below match no crate directory with a Cargo.toml:\\n' >&2",
	"  sed 's/^/  /' .sindri-dropped-members >&2",
	"  exit 1",
	"fi",
]

unpack_deps_lines : List(Str)
unpack_deps_lines = [
	"tar -xJf \"\$CARGO_DEPS\" -C \"\$CARGO_TARGET_DIR\"",
	"sindri_now=\"\$(date +%Y%m%d%H%M.%S)\"",
	"find \"\$CARGO_TARGET_DIR\" -exec touch -h -t \"\$sindri_now\" {} +",
]

fresh_deps_lines : List(Str)
fresh_deps_lines = [
	"grep '\"reason\":\"compiler-artifact\"' .sindri-cargo-messages | grep '\"fresh\":false' | grep -v '\"package_id\":\"path+' | sed 's/.*\"package_id\":\"[^#\"]*#\\([^\"]*\\)\".*/\\1/' | LC_ALL=C sort -u > .sindri-cargo-rebuilt || true",
	"if [ -s .sindri-cargo-rebuilt ]; then",
	"  printf 'fresh_deps: compiled crates.io packages the rust_deps archive should hold:\\n' >&2",
	"  sed 's/^/  /' .sindri-cargo-rebuilt >&2",
	"  exit 1",
	"fi",
	"echo 'fresh_deps: every crates.io dependency came from the rust_deps archive'",
]

deps_triple_lines : List(Str)
deps_triple_lines = [
	"  case \" \$sindri_triples \" in *\" \$sindri_t \"*) continue ;; esac",
	"  if [ -d \"\$(rustc --print sysroot)/lib/rustlib/\$sindri_t/lib\" ]; then",
	"    use_zig \"\$sindri_t\"",
	"    [ \"\$sindri_t\" = \"\$HOST\" ] || tar -xf \"\$RUNTIME/\$sindri_t.tar\" -C \"\$ZIG_GLOBAL_CACHE_DIR\"",
	"    sindri_triples=\"\$sindri_triples \$sindri_t\"",
	"  else",
	"    echo \"rust_deps: no std for \$sindri_t in the rust toolchain; skipped\"",
	"  fi",
]

deps_lines : List(Str)
deps_lines = [
	"W=\"\$ROOT/.sindri-rust-deps\"",
	"mkdir -p \"\$W\"",
	"for sindri_m in \$sindri_manifests; do",
	"  sindri_d=\"\$(dirname \"\$sindri_m\")\"",
	"  mkdir -p \"\$sindri_d/src\"",
	"  : > \"\$sindri_d/src/lib.rs\"",
	"  {",
	"    printf '%s\\n' build.rs",
	"    sed -n -e \"s/^[[:space:]]*path[[:space:]]*=[[:space:]]*[\\\"']\\([^\\\"']*\\.rs\\)[\\\"'].*/\\1/p\" -e \"s/^[[:space:]]*build[[:space:]]*=[[:space:]]*[\\\"']\\([^\\\"']*\\.rs\\)[\\\"'].*/\\1/p\" \"\$sindri_m\"",
	"    awk -F'\"' '/^\\[\\[bin\\]\\]/{d=\"src/bin\"} /^\\[\\[test\\]\\]/{d=\"tests\"} /^\\[\\[bench\\]\\]/{d=\"benches\"} /^\\[\\[example\\]\\]/{d=\"examples\"} /^\\[[^[]/{d=\"\"} d != \"\" && /^[[:space:]]*name[[:space:]]*=/{print d \"/\" \$2 \".rs\"}' \"\$sindri_m\"",
	"  } | while read -r sindri_p; do",
	"    mkdir -p \"\$sindri_d/\$(dirname \"\$sindri_p\")\"",
	"    [ -f \"\$sindri_d/\$sindri_p\" ] || printf 'fn main() {}\\n' > \"\$sindri_d/\$sindri_p\"",
	"  done",
	"done",
	"for sindri_t in \$sindri_triples; do",
	"  for sindri_m in \$sindri_manifests; do",
	"    cargo_offline \$sindri_cargo --manifest-path \"\$sindri_m\" --target \"\$sindri_t\" || echo \"rust_deps: cargo failed for \$sindri_m on \$sindri_t; its actions build the dependencies the archive lacks\" >&2",
	"  done",
	"done",
	"awk -F'\"' '/^\\[\\[package\\]\\]/{if (n != \"\") print n, r; n=\"\"; r=0} /^name = /{n=\$2} /^source = \"registry\\+/{r=1} END{if (n != \"\") print n, r}' Cargo.lock > \"\$W/packages\"",
	"awk '\$2 == 0 {print \$1}' \"\$W/packages\" | LC_ALL=C sort -u > \"\$W/path\"",
	"awk '\$2 == 1 {print \$1}' \"\$W/packages\" | LC_ALL=C sort -u | LC_ALL=C comm -23 - \"\$W/path\" > \"\$W/registry\"",
	"for sindri_u in \"\$CARGO_TARGET_DIR\"/*/build/* \"\$CARGO_TARGET_DIR\"/*/*/build/*; do",
	"  [ -d \"\$sindri_u\" ] || continue",
	"  grep -qxF \"\$(basename \"\$sindri_u\")\" \"\$W/registry\" || rm -rf \"\$sindri_u\"",
	"done",
	"find \"\$CARGO_TARGET_DIR\" -path '*/build/*/run/*' \\( -name root-output -o -name output \\) -exec sed -i.sindri-bak \"s|\$CARGO_TARGET_DIR|/sindri-cargo-target|g\" {} +",
	"find \"\$CARGO_TARGET_DIR\" -type f \\( -name '*.sindri-bak' -o -path '*/build/*/out/*.d' -o -name '*.rcgu.o' \\) -exec rm -f {} +",
	"cd \"\$CARGO_TARGET_DIR\"",
	"find . -exec touch -h -t 200001010000 {} +",
	"find . -type f \\( -path './*/build/*' -o -path './*/*/build/*' \\) | LC_ALL=C sort > \"\$W/files\"",
	"if tar --version 2>/dev/null | grep -q 'GNU tar'; then",
	"  XZ_OPT='-1 -T4' tar -cJf \"\$ROOT/\$OUT\" --owner=0 --group=0 --numeric-owner -T \"\$W/files\"",
	"else",
	"  tar --options xz:compression-level=1,xz:threads=4 -cJf \"\$ROOT/\$OUT\" --uid 0 --gid 0 --no-mac-metadata --no-xattrs -T \"\$W/files\"",
	"fi",
	"sindri_size=\"\$(wc -c < \"\$ROOT/\$OUT\" | tr -d ' ')\"",
	"echo \"rust_deps: \$(wc -l < \"\$W/files\" | tr -d ' ') files, \$sindri_size bytes\"",
	"[ \"\$sindri_size\" -lt 94371840 ] || echo \"rust_deps: over 90 MiB, near the remote cache's 95 MiB upload limit: over it, every machine builds its own archive (docs/decisions/0144-prebuilt-cargo-dependencies.md)\" >&2",
]

runtime_lines : List(Str)
runtime_lines = [
	"W=\"\$ROOT/.sindri-zig-cc-runtime\"",
	"mkdir -p \"\$W\"",
	"if [ -d \"\$(rustc --print sysroot)/lib/rustlib/\$TARGET/lib\" ]; then",
	"  LINKER=\"\$BIN/zig-cc-\$(zig_target \"\$TARGET\")\"",
	"  printf 'fn main() {}\\n' > \"\$W/main.rs\"",
	"  printf '%s\\n' 'extern crate proc_macro;' > \"\$W/pm.rs\"",
	"  for flags in '-C opt-level=0 -C debuginfo=0' '-C opt-level=0 -C debuginfo=2' '-C opt-level=3 -C debuginfo=0 -C strip=debuginfo'; do",
	"    rustc --edition 2021 --target \"\$TARGET\" -C linker=\"\$LINKER\" \$flags -o \"\$W/main\" \"\$W/main.rs\"",
	"    if [ \"\$TARGET\" = \"\$HOST\" ]; then",
	"      rustc --edition 2021 --crate-type proc-macro -C linker=\"\$LINKER\" \$flags --out-dir \"\$W\" \"\$W/pm.rs\"",
	"    fi",
	"  done",
	"fi",
	"cd \"\$ZIG_GLOBAL_CACHE_DIR\"",
	"rm -rf z tmp",
	"find . -exec touch -h -t 200001010000 {} +",
	"find . -type f | LC_ALL=C sort > \"\$W/files\"",
	"if tar --version 2>/dev/null | grep -q 'GNU tar'; then",
	"  tar -cf \"\$ROOT/\$OUT\" --owner=0 --group=0 --numeric-owner -T \"\$W/files\"",
	"else",
	"  tar -cf \"\$ROOT/\$OUT\" --uid 0 --gid 0 --no-mac-metadata --no-xattrs -T \"\$W/files\"",
	"fi",
]

expect
	[
		Rule.blank_input,
		Rule.with_attrs(Rule.blank_input, [("target", String("x86_64-unknown-linux-gnu"))]),
		Rule.with_attrs(Rule.blank_input, [("target", String("x86_64-unknown-linux-musl"))]),
		Rule.with_attrs(Rule.blank_input, [("target", Bool(Bool.True))]),
	].map(Rust.target)
		== [
			Ok(Host),
			Ok(Triple("x86_64-unknown-linux-gnu")),
			Err("attribute 'target' must be one of x86_64-unknown-linux-gnu, aarch64-unknown-linux-gnu, x86_64-apple-darwin, aarch64-apple-darwin, got 'x86_64-unknown-linux-musl'"),
			Err("attribute 'target' must be a string"),
		]

expect
	(Rust.package_name({ ..Rule.blank_input, name: "ffi" }) == "ffi")
		and (Rust.package_name(Rule.with_attrs({ ..Rule.blank_input, name: "ffi" }, [("package", String("ffi-core"))])) == "ffi-core")

expect {
	selector = |input| Rust.cargo("test").args(Rust.package_selector(input)).render()
	(selector({ ..Rule.blank_input, pkg: "libs/rust/core", name: "test" }) == ["cargo_offline", "test", "--manifest-path", "libs/rust/core/Cargo.toml"])
		and (selector(Rule.with_attrs({ ..Rule.blank_input, pkg: "libs/rust/core", name: "test" }, [("package", String("core"))])) == ["cargo_offline", "test", "-p", "core"])
}

expect
	(Rust.link_libraries(Triple("x86_64-unknown-linux-gnu")) == ["c", "unwind"])
		and (Rust.link_libraries(Triple("aarch64-unknown-linux-gnu")) == ["c", "unwind"])
		and (Rust.link_libraries(Triple("aarch64-apple-darwin")) == ["c"])
		and (Rust.link_libraries(Host) == [])

expect {
	expected = Str.join_with(
		[
			"set -eu",
			"for sindri_f in 'Cargo.toml' 'Cargo.lock'; do",
			"  [ -f \"\$sindri_f\" ] || { printf 'missing input %s: %s\\n' \"\$sindri_f\" 'add //:cargo-workspace to this target'\\''s deps' >&2; exit 1; }",
			"done",
			"export TMPDIR=/tmp HOME=\"\$PWD/.sindri-home\" CARGO_HOME=\"\$PWD/.sindri-cargo-home\" CARGO_TARGET_DIR=\"\$PWD/.sindri-cargo-target\" ZIG_GLOBAL_CACHE_DIR=\"\$PWD/.sindri-zig-cache\"",
			"mkdir -p \"\$HOME\" \"\$CARGO_HOME\" \"\$CARGO_TARGET_DIR\" \"\$ZIG_GLOBAL_CACHE_DIR\"",
		]
			.concat(environment)
			.concat(writable_lockfile)
			.concat(sandbox_members)
			.concat(["TARGET='x86_64-unknown-linux-gnu'", "HOST=\"\$(rustc -vV | sed -n 's/^host: //p')\""])
			.concat(zig_target_function)
			.concat(wrappers)
			.concat(use_zig)
			.concat(["RUNTIME='zig-cc-runtime'"])
			.concat(unpack_runtime)
			.concat(cargo_offline)
			.concat(["'cargo_offline' 'build' '--target' \"\$TARGET\""]),
		"\n",
	)
	steps = Rust.prelude(Triple("x86_64-unknown-linux-gnu"), Runtime("zig-cc-runtime")).append(Run(Rust.cargo("build").args([Rust.target_arg])))
	Action.render(steps, Sandbox) == ["/bin/sh", "-c", expected, "--"]
}

expect {
	script = |cargo_target, runtime|
		match Action.render(Rust.prelude(cargo_target, runtime), Sandbox) {
			["/bin/sh", "-c", s, "--"] => s
			_ => ""
		}
	host = script(Host, NoRuntime)
	host.contains("\nHOST=\"\$(rustc -vV | sed -n 's/^host: //p')\"\nTARGET=\"\$HOST\"\nzig_target() {\n")
		and !host.contains("TARGET='")
		and !host.contains("RUNTIME=")
		and Rust.cargo_targets.all(|(rust, zig)| host.contains("\n    ${rust}) echo ${zig} ;;\n"))
}

expect {
	input = { ..Rule.blank_input, pkg: "libs/rust/ffi", name: "ffi", src_artifact_ids: [7], deps: [{ label: "//:cargo-workspace", providers: [Target.default_info(3)] }] }
	steps = [MkdirParent(Out("dist/libffi.a")), Run(Rust.cargo("build").args([Rust.target_arg]))]
	out = Rust.cached_target(input, { target: Triple("x86_64-unknown-linux-gnu"), runtime: Runtime("zig-cc-runtime"), deps: Deps("cargo-deps-release.tar.xz"), steps })
	copy = "set -eu\nSINDRI_OUTPUTS=\"\$PWD\"\ncd \"\$SINDRI_WORKSPACE_ROOT\"\nmkdir -p \"\$(dirname 'dist/libffi.a')\"\nrm -f 'dist/libffi.a'\ncp \"\$SINDRI_OUTPUTS\"/'dist/libffi.a' 'dist/libffi.a'"
	match (out.actions, out.run_spec) {
		([action], Some(spec)) =>
			(action.argv == Action.render(Rust.prelude(Triple("x86_64-unknown-linux-gnu"), Runtime("zig-cc-runtime")).append(Script(unpack_deps_lines, [("CARGO_DEPS", In("cargo-deps-release.tar.xz"))])).concat(steps), Sandbox))
				and (action.outputs == ["dist/libffi.a"])
				and (action.toolchains == ["rust", "cargo_crates", "zig"])
				and (action.env == [{ key: "PATH", value: "/usr/bin:/bin" }])
				and (action.input_depset == 0)
				and (out.depsets == [{ direct: [7], generated: [], transitive: [3] }, { direct: [], generated: ["dist/libffi.a"], transitive: [] }])
				and (spec.entrypoint == ["/bin/sh", "-c", copy, "--"])
				and (spec.input_depset == 1)
				and (out.providers == [Target.default_info(1)])
		_ => Bool.False
	}
}

expect
	match Rust.cached_target(Rule.blank_input, { target: Host, runtime: NoRuntime, deps: NoDeps, steps: [Run(Rust.cargo("test"))] }).run_spec {
		Some(spec) => spec.entrypoint == ["/bin/sh", "-c", "set -eu\ncd \"\$SINDRI_WORKSPACE_ROOT\"", "--"]
		None => Bool.False
	}

expect {
	expected = Str.join_with(
		[
			"set -eu",
			"export TMPDIR=/tmp HOME=\"\$PWD/.sindri-home\" CARGO_HOME=\"\$PWD/.sindri-cargo-home\" CARGO_TARGET_DIR=\"\$PWD/.sindri-cargo-target\" ZIG_GLOBAL_CACHE_DIR=\"\$PWD/.sindri-zig-cache\"",
			"mkdir -p \"\$HOME\" \"\$CARGO_HOME\" \"\$CARGO_TARGET_DIR\" \"\$ZIG_GLOBAL_CACHE_DIR\"",
		]
			.concat(environment)
			.concat(["TARGET='aarch64-apple-darwin'", "HOST=\"\$(rustc -vV | sed -n 's/^host: //p')\""])
			.concat(zig_target_function)
			.concat(wrappers)
			.concat(use_zig)
			.concat(["OUT='zig-cc-runtime/aarch64-apple-darwin.tar'"])
			.concat(runtime_lines),
		"\n",
	)
	steps = Rust.runtime_steps("aarch64-apple-darwin", "zig-cc-runtime/aarch64-apple-darwin.tar")
	(Action.render(steps, Sandbox) == ["/bin/sh", "-c", expected, "--"])
		and (Action.outputs(steps) == ["zig-cc-runtime/aarch64-apple-darwin.tar"])
}

expect {
	lib = |label, option, archive| { label, providers: [Target.default_info(2), Rust.static_lib_provider({ archive, option, target: "", libraries: [] })] }
	source = { label: "//a:src", providers: [Target.default_info(4)] }
	malformed = { label: "//a:bad", providers: [{ name: "RustStaticLibInfo", fields: [{ key: "archive", value: String("x.a") }] }] }
	links = |deps| Rust.zig_links({ ..Rule.blank_input, deps })
	(links([source]) == Ok([]))
		and (links([lib("//a:a", "ffi", "dist/a/libffi.a"), source, lib("//b:b", "other", "dist/b/libother.a")]) == Ok([("ffi", "dist/a/libffi.a"), ("other", "dist/b/libother.a")]))
		and (links([lib("//a:a", "ffi", "a.a"), lib("//b:b", "ffi", "b.a")]) == Err("two deps set the zig build option 'ffi'"))
		and (links([malformed]) == Err("dep //a:bad has a malformed RustStaticLibInfo provider"))
}

expect {
	runtime = |label, dir| { label, providers: [Target.default_info(2), Rust.runtime_provider(dir)] }
	source = { label: "//:cargo-workspace", providers: [Target.default_info(4)] }
	malformed = { label: "//:bad", providers: [{ name: "ZigCcRuntimeInfo", fields: [] }] }
	find = |deps| Rust.zig_cc_runtime({ ..Rule.blank_input, deps })
	(find([source, runtime("//:zig-cc-runtime", "zig-cc-runtime")]) == Ok(Runtime("zig-cc-runtime")))
		and (find([source]) == Err("no dep provides ZigCcRuntimeInfo: add //:zig-cc-runtime to this target's deps"))
		and (find([runtime("//:a", "a"), runtime("//:b", "b")]) == Err("more than one dep provides ZigCcRuntimeInfo"))
		and (find([malformed]) == Err("dep //:bad has a malformed ZigCcRuntimeInfo provider"))
}

expect {
	dep = |label, mode| { label, providers: [Target.default_info(2), Rust.deps_provider({ archive: "${label}.tar.xz", mode })] }
	find = |deps, mode| Rust.cargo_deps({ ..Rule.blank_input, deps }, mode)
	all = [dep("t", Test), dep("c", Clippy), dep("r", Build("release"))]
	(find(all, Test) == Ok(Deps("t.tar.xz")))
		and (find(all, Clippy) == Ok(Deps("c.tar.xz")))
		and (find(all, Build("release")) == Ok(Deps("r.tar.xz")))
		and (find(all, Build("dev")) == Ok(NoDeps))
		and (find([], Test) == Ok(NoDeps))
		and (find([dep("a", Test), dep("b", Test)], Test) == Err("more than one dep provides RustDepsInfo for test"))
}

expect {
	cmd = Rust.cargo("test").arg("--no-run")
	rendered = |input| Rust.fresh_deps_check(input, cmd).map_ok(|steps| Action.render(steps, Sandbox))
	(rendered(Rule.blank_input) == Ok(Action.render([], Sandbox)))
		and (rendered(Rule.with_attrs(Rule.blank_input, [("fresh_deps", Bool(Bool.True))])) == Ok(Action.render([RunTo(cmd.arg("--message-format=json"), Lit(".sindri-cargo-messages")), Script(fresh_deps_lines, [])], Sandbox)))
}

expect {
	script = |mode|
		match Action.render(Rust.deps_steps(mode, [Host, Triple("aarch64-unknown-linux-gnu")], ["libs/rust/a/Cargo.toml"], "d.tar.xz"), Sandbox) {
			["/bin/sh", "-c", s, "--"] => s
			_ => ""
		}
	build = script(Build("release"))
	clippy = script(Clippy)
	build.contains("for sindri_t in \$HOST 'aarch64-unknown-linux-gnu'; do")
		and build.contains("sindri_manifests='libs/rust/a/Cargo.toml'")
		and build.contains("sindri_cargo='build --profile release'")
		and build.contains("OUT='d.tar.xz'")
		and !build.contains("config.toml")
		and clippy.contains("sindri_cargo='clippy --all-targets'")
		and clippy.contains("> \"\$CARGO_HOME/config.toml\"")
}
