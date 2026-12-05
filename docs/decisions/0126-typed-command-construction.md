# 0126. Roc rules build commands from typed arguments and named steps, rendered to argv in one place

- Status: Accepted
- Date: 2026-12-02

## Context

Issue #564 asks whether Roc rules should build commands with a fluent, type-safe API instead of strings. An action's `argv` is already `List(Str)` (`platform/Rule.roc`). The strings are in the `/bin/sh -c` scripts. These are hand-escaped lines that take rule data as positional arguments after `--`.

**Inventory (50 rule files plus `platform/`):**

| Bucket | Rules | Where their shell goes |
| --- | --- | --- |
| No shell | `ts_library`, `zig_library`, `zig_binary`, `rust_library` (no action); `run_binary`, `run_test` (user argv) | Unchanged |
| User shell by design | `genrule` | Unchanged (`cmd` stays a script) |
| Prelude and plumbing only | `buf_lint`, `buf_generate`, `buf_generate_check`, `bun_build`, `bun_check`, `bun_check_workspace`, `bun_fmt`, `bun_fmt_check`, `bun_fmt_check_workspace`, `bun_lint`, `bun_lint_workspace`, `bun_run`, `bun_serve`, `bun_deploy`, `bun_test`, `bun_compile`, `release_config`, `release_config_check`, `roc_format`, `roc_format_check`, `zig_fmt`, `zig_fmt_check`, `rust_fmt`, `rust_fmt_check`, `rust_test`, `rust_clippy`, `rust_binary`, `cargo_lockfile` | Typed `Run` steps plus named steps |
| Shell only in the platform script | `zig_test`, `zig_cache`, `zig_install` (`Zig.target`), `zig_cc_runtime` (`Rust.runtime_script`) | `Zig.target`: typed `Run` steps and named steps (`Scratch`, `AbsolutePath`, `Untar`, `Tar`) rendered twice; the zig-cc runtime builder stays a `Script` |
| Small logic that steps absorb | `bun_install` (re-run with extra args), `roc_check` (keep-going loop), `rust_static_library` (one-file glob), `zig_compile` (`-D` path rewriting, temp dir); `concat_files` (`cat … > out`) | Named steps (`RunEach`, `OnlyFile`, `TempDir`, `RunTo`); paths become `In` args |
| Real shell logic | `buf_breaking`, `npm_package`, `npm_publish`, `release_asset`, `smoke_test`, `github_release_asset` | Stays shell, as a `Script` step with named, quoted variables instead of positions |
| Platform preludes | `Bun.action_script`, `replay_script`, `offline_install`; `Rust.prelude`, `linker`, `runtime_lines`, `copy_script`; `Zig.script`; `Buf.replay_script`; `Exec.run_step` | See below |

Each prelude line falls into one of these destinations:

- **Engine, already there.** These lines are `exec 3>&2 >"$LOG" 2>&1`, the EXIT trap that `cat`s the log on failure, `trap 'exit 143' TERM`, and the run step's `exec cat "$LOG"`.
  - Sindri captures every action's streams and prints them on success and on a cache hit ([0100](0100-sindri-action-output-replay.md)).
  - It prints a failure report with the full log in `.sindri/logs/` (`failure_report.zig`).
  - It kills the action's process group on timeout ([0030](0030-sindri-action-timeouts.md)).
- **Named steps, rendered once.**
  - `set -eu`.
  - `Scratch`: `export HOME=$PWD/.sindri-home TMPDIR=/tmp` plus `mkdir`, and the same for `CARGO_HOME`, `CARGO_TARGET_DIR` and `ZIG_GLOBAL_CACHE_DIR`.
  - `RequireFiles`: the `for f in package.json bun.lock …` guards and `buf.yaml`, `rustfmt.toml`, `Cargo.toml`/`Cargo.lock`.
  - `BunOfflineInstall`.
  - A command's `in_dir` (a `cd`), and `AbsolutePath` (Zig's `PATH` rewrite).
  - `Untar` and `Tar` (Zig seeds and archives, the zig-cc runtime).
  - `CopyToWorkspace`: the replay `while` loops.
  - `MkdirParent`, `Copy`.
  - `StopUnlessArgs`: the `"$#" -eq "$N"` checks.
- **Stays shell, as named `Script` fragments in `platform/Rust.roc`.** These are Cargo's `zig_target`, `use_zig`, the zig-cc and pkg-config wrapper scripts, `cargo_offline`, the host-triple `sed`, and the zig-cc runtime builder. They are real shell programs, and only how they receive data changes.

Positional encodings disappear:
- fixed positions up to `${10}`;
- count-prefixed lists (`N`, outputs, `M`, args);
- Zig's `p:`, `i:`, `t:`, `c:` and `o:` entries;
- the `""` sentinels.

The same output path is spelled twice, in `argv` and in `outputs`, by `bun_build`, `bun_compile`, `rust_binary`, `rust_static_library`, `npm_package`, `concat_files`, `zig_cache` and `zig_install`. `Exec.run_step` quotes an inner `sh -c` into an outer one.

The issue's hypothesis that moving the prelude into the engine removes most shell does not hold. Bun, Cargo and Zig all need a writable `HOME` and caches, and most Bun actions run an offline install first. Even with `cwd` and an engine-made `HOME`, only about five rules would run without `/bin/sh`.

## Decision

**Typed arguments.** A `Cmd` holds a program and a list of `Arg`:
- `Lit(Str)`;
- `In(path)`, a workspace-relative input;
- `Out(path)`, a workspace-relative output;
- `Env(name)`, a variable a prior step set;
- `Toolchain(name)`, a toolchain's absolute root;
- `Rest`, the arguments after `--` on `sindri run`, in run steps only.

`In` and `Out` render relative to the step's working directory, so `zig build` in a package directory gets `-Drust-ffi=../../dist/libffi.a` with no `$ROOT`. An action's `outputs` are its `Out` args plus any extra outputs the rule names, so no path is spelled twice. Inputs stay the target's depset, as today.

**Named steps.** An action is a list of steps:

```
Step : [
	Run(Cmd), RunEach(Cmd, List(Arg)), RunTo(Cmd, Arg), Scratch(List(Str)),
	TempDir(Str), RequireFiles(List(Str), Str), BunOfflineInstall, AbsolutePath,
	Untar(Arg, Str), Tar(Str, Arg), MkdirParent(Arg), Copy(Arg, Arg),
	OnlyFile(Str, Str, Arg), CopyToWorkspace(List(Str)), StopUnlessArgs,
	Script(List(Str), List((Str, Arg))),
]
```

- **Step semantics.**
  - `RunTo` sends a command's stdout to a file (`concat_files`).
  - `TempDir` makes a temporary directory, named by a variable and removed on exit.
  - `OnlyFile(dir, suffix, dest)` copies the one file in `dir` with that suffix and fails on none or several (`rust_static_library`).
  - A step's `Arg` destinations are typed like a command's.
- **Outputs.** An action's outputs are the `Out` args of every step, so `Tar`'s archive and `Copy`'s and `RunTo`'s destinations are declared once.
- **One renderer.** `Cmd.render` (`platform/Cmd.roc`) turns steps into `argv` with one quoting function, the current `Exec.shell_quote`.
- **Direct exec for a single command.** A single `Run` step whose command has no `in_dir` and that needs no setup renders to the command's argv with no shell. A working directory renders as a `cd`, which needs the shell until the engine has a `cwd`.
- **One generated `/bin/sh -c` for anything else.** Rule data is spliced in quoted; nothing is passed by position.
- **Where the steps run.** The renderer takes `Sandbox` (action: root is `$PWD`) or `Workspace` (run step: root is `$SINDRI_WORKSPACE_ROOT`). The same steps render the action and its uncached re-run, replacing Zig's runtime `MODE` switch.
- **`Script`.** It is the escape hatch for the six real-shell rules and the Cargo fragments. It takes named variables, rendered as quoted assignments before the lines.

**Logs.** Actions stop writing `<package>/<name>.log`. Sindri's captured streams and failure report replace the redirect, the trap and the run step's `cat`. This supersedes 0100's point "rules that log to a file keep doing so". Cached run steps keep `CopyToWorkspace` and `StopUnlessArgs`.

- **What users see.** A cached test's or build's output appears on stderr as 0100's `From <action> (cached):` block. `--no-action-output` hides it, and redirecting `sindri run`'s stdout no longer captures it.
- **Prerequisite.** Sindri holds captured streams in memory today (`process_group.zig`). Before any family drops its log, the engine spools streams to disk so that a noisy action cannot exhaust memory.

**Engine.** No new action fields now (`cwd`, scratch directories, command lists). A follow-up measures the per-action `/bin/sh` cost, to decide whether `cwd` and engine scratch directories are worth their engine and REAPI work.

**API (Roc has no overloading).** The API is a method chain on an opaque `Cmd`.

- **`.args(list)` is the general form.** It takes a list of the same `Arg` values the table's methods add: `Lit(s)`, `In(path)`, `Out(path)`, `Env(name)`, `Toolchain(name)`, `Rest`, `Opt(name, Arg)` and `OptEq(name, Arg)`.
- **Conditional and repeated arguments use ordinary Roc.** Write `.args(if (aot) [Lit("--aot")] else [])` and `.args(deps.map(|d| OptEq("-D${d.option}", In(d.archive))))`. There is no `opt_if` or per-case helper.

| Method | Adds | Renders |
| --- | --- | --- |
| `Cmd.new(program)` | | the program |
| `.arg(s)` | `Lit(s)` | `s` |
| `.flag(f)` | `Lit(f)` | `--check` |
| `.opt(name, s)` | `Opt(name, Lit(s))` | `name s` |
| `.opt_eq(name, s)` | `OptEq(name, Lit(s))` | `name=s` |
| `.input(path)` | `In(path)` | the path, relative to the step's cwd |
| `.output(path)` | `Out(path)` | the path, relative to the step's cwd |
| `.args(list)` | any `Arg` values | each in turn |
| `.rest()` | `Rest` | the arguments after `--` |
| `.in_dir(dir)` | | the command's working directory |

`Action.new(input).step(…).run(cmd).build()` returns a `Rule.Action`. `Bun`, `Rust`, `Zig` and `Buf` keep their helpers as thin wrappers over it.

**Render functions for tests.** A rule exposes the commands it builds, for example `test_cmd : Input -> Try(Cmd, Str)`.

- **`Cmd.render : Cmd -> List(Str)`** gives a command's argv, with paths relative to its cwd.
- **`Action.render : List(Step), [Sandbox, Workspace] -> List(Str)`** gives the action's whole argv. The rules use it, and so do the platform tests.

Tests compare whole commands, for example:

```
Cmd.render(test_cmd(input)?) == ["bun", "test", "--path-ignore-patterns=a.test.ts", "./scripts"]
```

They no longer slice argv with `action.argv.drop_first(7)` or `Bun.args_of`.

### Before and after

`bun_test`, paths mode (`Bun.cached_target` and `Bun.logged_action`).

Before:

```
(lines, args) = (["bun test \"\$@\""], exclude.map(|p| "--path-ignore-patterns=${p}").concat(paths.map(as_path)))
Bun.cached_target(input, { lines, args, install: Bool.True, outputs: [] })
# argv: ["/bin/sh", "-c", <~20 lines>, "--", "pkg/test.log", "--path-ignore-patterns=…", "./a"]
```

After:

```
cmd = Cmd.new("bun").arg("test").args(exclude.map(|p| OptEq("--path-ignore-patterns", Lit(p)))).args(paths.map(|p| In(as_path(p))))
Bun.cached_target(input, { run: [cmd], install: Bool.True })
# action steps: Scratch(["HOME"]), RequireFiles(bun workspace), BunOfflineInstall, Run(cmd)
# argv: ["/bin/sh", "-c", "set -eu\nexport HOME=…\n…\nbun test '--path-ignore-patterns=…' './a'"]
```

`rust_test` (`Rust.cached_target`).

Before:

```
script = ["cargo_offline test \"\$@\" --target \"\$TARGET\""]
Rust.cached_target(input, { target: "", runtime, lines: script, args: Rust.package_selector(input), outputs: [] })
# argv: [sh, -c, <prelude>, "--", log, "", "zig-cc-runtime", "--manifest-path", "libs/rust/greet/Cargo.toml"]
```

After:

```
cmd = Cmd.new("cargo_offline").arg("test").args(Rust.package_selector(input)).args([Opt("--target", Env("TARGET"))])
Rust.cached_target(input, { target: Host, runtime, run: [cmd] })
# package_selector returns [Lit("-p"), Lit(name)] or [Lit("--manifest-path"), In(".../Cargo.toml")]
```

`bun_compile`: a conditional step, a conditional flag, repeated flags, and an output spelled once.

Before:

```
package_name = Attr.string_or(input, "package_name", "")
mode = if (aot) ["--compile", "--aot"] else ["--compile"]
args = [Target.workspace_path(input, entry), output_path, package_name].concat(mode.concat(flags))
Bun.cached_target(input, { lines: script, args, install: Bool.True, outputs: [output_path] })
# script: ENTRY="$1" OUT="$2" PKG="$3"; shift 3
#         if [ -n "$PKG" ]; then bun run --filter "${PKG}..." build; fi
#         mkdir -p "$(dirname "$OUT")"; bun build "$ENTRY" --outfile "$OUT" "$@"
```

After:

```
build_deps =
	match Attr.string(input, "package_name") {
		Ok(pkg) if !pkg.is_empty() => [Run(Cmd.new("bun").arg("run").opt("--filter", "${pkg}...").arg("build"))]
		_ => []
	}
compile = Cmd.new("bun").arg("build").input(Target.workspace_path(input, entry))
	.args([OptEq("--outfile", Out(output_path)), Lit("--compile")])
	.args(if (aot) [Lit("--aot")] else [])
	.args(flags.map(Lit))
Bun.cached_target(input, { steps: build_deps.concat([MkdirParent(Out(output_path)), Run(compile)]), install: Bool.True })
# outputs = [output_path], from the Out arg; no "" sentinel, no positions
```

`zig_test` (`Zig.target`, rendered twice).

Before:

```
entries = links.concat(prefixes).concat(options.map(|(o, t)| "t:${o}=${t}")).concat(seeds).concat(archive_entry)
args = |mode, log| ["/bin/sh", "-c", script, "--", mode, log, input.pkg, spec.step, entries.len().to_str()].concat(entries)
# a 70-line script decodes MODE and the p:/i:/t:/c:/o: entries at run time
```

After:

```
zig = Cmd.new("zig").arg("build").in_dir(input.pkg)
build = zig.args([Lit(spec.step), Lit("--summary"), Lit("all")])
	.args(links.map(|l| OptEq("-D${l.option}", In(l.archive))))
	.args(options.map(|(o, t)| OptEq("-D${o}", Toolchain(t))))
action = [Scratch(["HOME", "ZIG_GLOBAL_CACHE_DIR"]), AbsolutePath]
	.concat(seeds.map(|s| Untar(In(s), "\$ZIG_GLOBAL_CACHE_DIR")))
	.concat([Run(zig.flag("--fetch")), Run(build.args(prefixes.map(|p| OptEq("-D${p.option}", In(p.prefix)))))])
	.concat(if (archive.is_empty()) [] else [Tar("\$ZIG_GLOBAL_CACHE_DIR", Out(archive))])
replay = [StopUnlessArgs, Run(build.rest())]
# one list of steps, rendered as the action (Sandbox) and as the run step (Workspace);
# the replay leaves out the zig_install prefixes, as the script does today
```

The JS tests that run a rule's extracted `script =` (`rule-script.mjs`, `zig.test.mjs`, `buf_breaking.test.mjs` and others) feed it positional arguments. Each family's migration moves its tests to running the rendered action or run step (`Action.render`) with the new variable bindings and arguments after `--`.

## Migration and cost

- **Order.** One pull request per family, cheapest actions first:
  1. `Cmd.roc` with its renderer and tests, used by nothing yet. In parallel, the engine spools captured streams to disk.
  2. Toolchain `fmt` and `roc` rules.
  3. Bun and Buf.
  4. `Exec.run_step` (`smoke_test`, `release_asset`): run steps only, no cache keys.
  5. Rust.
  6. Zig.

  Each family drops its log files in the same pull request, so its keys change only once.
- **Cache keys.** Every migrated action's `argv`, and so its key ([`action_cache.zig`](../../apps/sindri/src/cas/action_cache.zig)), changes once. Editing `platform/*.roc` recompiles every rule and re-evaluates those whose Wasm changes.
- **Cold rebuild.** The one-off cold rebuild is that family's actions, locally and in the remote cache. The Rust step re-runs Cargo builds and the zig-cc runtime. The Zig step re-runs every `zig_test` and rebuilds the `zig_cache` seeds and `zig_install` C libraries, which is the costliest step. The CI "Affected checks" step's 15-minute limit can be exceeded on that cold run; a timeout there is reported, not rerun.
- **Speed.**
  - Rule evaluation builds about the same amount of string as today and stays memoised on the Wasm digest and canonical input.
  - Actions save the double shell of `Exec.run_step`, and the process for every single-command action rendered as a direct exec.
  - The benchmark fixture uses only `genrule`, whose argv does not change, and `ts_library`, which has no action. So `rule-change-analysis` and `rebuild-one-source` should be neutral within noise.
  - Every implementation pull request touches `libs/roc/build-rules` and goes through the gate.

## Alternatives rejected

- **Drop the log files in a separate, final pull request.** Every action would change its key, and rebuild cold, a second time.

- **Do nothing.** The positional encodings, duplicated output paths, five preludes and nested shells stay. Every new rule copies one of them, and tests keep asserting on argv positions.
- **Fluent builder over strings only.** It hides concatenation but keeps the positions, the duplicated outputs and the per-language preludes. Its quoting stays per rule.
- **Derive inputs from `In` arguments (Bazel `Args`, Buck2 `cmd_args`).** An action's inputs are its target's depset cone, and the tools read files no argument names (`Cargo.lock`, `node_modules`, `buf.yaml`, `bunfig.toml`). Narrowing inputs to the arguments would break hermetic actions. Deriving outputs has no such problem.
- **A tagged-list literal (`cmd("bun", [Lit("test"), Out(p)])`) as the API.** It is the same data without the chain the owner asked for. It stays the internal representation.
- **Keep log files with a single `LogTo` step.** It duplicates what 0100 and the failure report already give, and keeps a `cat` in every run step.
- **Engine `cwd` and scratch directories now.** They let about five rules drop `/bin/sh` at the cost of new action and REAPI fields. Deferred until the shell's cost is measured.
- **A list of commands in the action.** It is a small shell in the engine, and REAPI has one argv per command.
- **One big-bang migration.** It makes one cold rebuild of every family at once, and one pull request too large to review or bisect.

## Consequences

- Rule authors write commands as `Cmd` values and pick steps from a closed set. New shell goes into `Script` with named variables, and a reviewer sees it as such.
- Quoting lives in one function. Positions, counts and prefix tags leave the rules.
- `zig_test` and other test output appears as the action's replayed streams instead of a printed log file.
- Follow-up issues, in dependency order:
  - #633: `Cmd.roc` with its renderer.
  - #639: spool captured streams to disk before the log files go (parallel to #633).
  - #634: toolchain `fmt` and `roc` rules.
  - #635: Bun and Buf.
  - #636: `Exec.run_step`.
  - #637: Rust.
  - #638: Zig.
  - #640: measure the shell's cost before adding engine `cwd` and scratch directories.

## Links

- Issue #564.
- `libs/roc/build-rules/platform/{Bun,Rust,Zig,Buf,Exec,Rule}.roc`; `apps/sindri/src/engine/ir.zig` (action schema), `executor.zig`, `failure_report.zig`; `apps/sindri/src/cas/action_cache.zig`; `apps/sindri/bench/scenarios.ts`.
- [0030](0030-sindri-action-timeouts.md), [0098](0098-cached-zig-test-actions.md), [0100](0100-sindri-action-output-replay.md), [0101](0101-sindri-test-command.md).
