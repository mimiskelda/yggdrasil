# Sindri sync profiles its own phases, and CI keeps the checks job's traces

- Status: Accepted
- Date: 2026-12-07
- Supersedes: [0110](0110-sync-resolvers-through-the-remote-cache.md) (its "Profiled" item)

## Context

hoddmimir issue 523 found that `sync --check` in the CI checks job printed no profile and wrote no trace, so its 2 minutes could only be split by timing it locally. [0110](0110-sync-resolvers-through-the-remote-cache.md) then made `SINDRI_PROFILE`, `SINDRI_PROFILE_JSON` and `--trace` cover the plugin build, with one `sync` span around the run. What `sync` does outside that build stayed invisible: listing the files, loading or fetching each plugin, the plugins' calls, reading their sources, planning and writing. A workspace whose plugins are all pinned by URL or path printed no profile at all, because the build did not run. CI wrote no `SINDRI_PROFILE_JSON` for `sync` and recorded no trace for any step, so a slow step's `execute_ms` could not be split between its few executed actions and its remote downloads.

## Decision

- **One profile record per `sync`.** `sync` writes one `sindri-profile:` line and one JSON document with `command` `sync`, as the other commands write one each. It holds the plugin build's counters and phases, flattened under their usual keys, then its own: counters `plugins`, `source_files`, `packages`, `build_files_changed`, `changes`; phases `walk`, `build_plugins`, `load_plugins`, `resolve`, `read_sources`, `plan`, `write`. The plugin build reports into a capturing sink (`profile.Capture`) instead of printing its own record. With no build, its counters and phases are 0.
- **Trace spans per phase and plugin.** Inside the `sync` span, the trace has a span for each of those phases, also for the phase that failed; `load_plugins`, `resolve` and `read_sources` are per plugin and name it in `args.target`. The plugin build's phases and actions nest inside `build_plugins`, as before.
- **CI keeps the traces.** The checks job (`reusable-ci.yaml`) writes `1-sync.json` to its profile directory, so `sync` joins the job summary, and passes `--trace` to `sync`, `test`, `check` and `run`. One artifact, `sindri-trace-<run attempt>` (`sindri-trace-release-verify-<run attempt>` for the release pipeline's second call in the same run), holds the traces and the profiles, uploaded also when a step failed, with `retention-days: 7` (the bench artifact keeps 14). A trace event is about 130 bytes (the `sync --check` trace of this repository: 70 events, 9 KB), so even a full `//...` run stays at a few MB before compression. Artifact storage of a public repository is not billed, and the 7 days cap what the account holds at once.

## Alternatives rejected

- **Two records for `sync` (the build's, then the sync's):** `SINDRI_PROFILE_JSON` is documented as one JSON document, and `profile-summary.mjs` and the bench read it with one `JSON.parse`.
- **Nest the build counters under a `build` key:** the job summary reads `actions`, `remote_cache_hits` and the other build keys at the top level of `counters`; flattening keeps `sync` in the same table without changing the script.
- **Return the build's counters from the pipeline:** a field on `BuildSummary` or `RunOptions` would change `pipeline.zig` for one caller; the sink already carries everything the build reports.
- **Trace only `sync` in CI:** the issue's other case (a 34 s `execute_ms` with one executed action) was the affected checks step, not `sync`; tracing every step costs only the artifact.
- **Longer retention:** a regression is attributed from the run that showed it, within days; main reruns the checks on every push, so newer traces keep coming.

## Consequences

- `sync` with `SINDRI_PROFILE=1` prints one line where it printed the build's line before; the build's fields come first and keep their names, so a reader of the old line still finds them.
- The checks job uploads one small artifact per run.
- Removing the sync resolver disk (0110, "The disk is retired by platform") is untouched.

## Links

- hoddmimir issue 523; decision [0110](0110-sync-resolvers-through-the-remote-cache.md), [0084](0084-draupnir-cache-in-ci.md).
- `apps/sindri/src/engine/sync_runner.zig`, `apps/sindri/src/engine/profile.zig`, `apps/sindri/src/cli/main.zig` (`runSync`), `.github/workflows/reusable-ci.yaml`.
