# Sindri's scheduler builds one CSR action graph and pops a cursor queue

- Status: Accepted
- Date: 2026-12-07

## Context

The owner's Sindri performance audit (hoddmimir issue 676) made three proposals for `apps/sindri/src/engine/scheduler.zig`: drop the `seen_paths` map that de-duplicated input paths, build the action graph once instead of in both `validateAcyclic` and `Scheduler.run`, and replace `ready.orderedRemove(0)`, which shifts the whole ready list on every dispatch, with a queue.

Measured with a temporary probe in `Scheduler.run` on the benchmark fixture's warm no-op build (darwin-arm64, 8 CPUs, ReleaseFast, 3 runs each):

| Fixture | Actions | Graph built twice, then checked | One graph, checked | Ready pops, `orderedRemove(0)` | Ready pops, cursor |
|:--|--:|--:|--:|--:|--:|
| 3,000 targets | 1,500 | 0.13–0.16 ms | 0.06 ms | 0.05–0.13 ms | 0.04 ms |
| 30,000 targets | 15,000 | 1.5–1.8 ms | 0.6–1.4 ms | 10.7–35.8 ms | 0.4–0.5 ms |

Pop times include two clock reads per pop, about 0.4 ms of the 15,000-action figures. The ready list peaks at about 290 actions on the small fixture and 2,900 on the large one, so the shifting grows with the square of the graph's width, and the dispatching thread does it while holding the scheduler mutex that every worker takes to finish an action.

## Decision

- `Graph` holds the dependents of every action in one compressed sparse row array (`offsets`, `edges`) plus each action's in-degree. It is built once, rejects out-of-range and self dependencies as before, is checked for cycles before anything runs, and is the graph the scheduler then drives. Each action's dependents keep their order (ascending action index), so dispatch order is unchanged.
- The ready queue is an array of one slot per action with a head and a tail cursor. An action becomes ready at most once, so it never wraps or grows, and the worker's allocation-failure path for adding a ready action is gone.
- The `seen_paths` finding is dropped: the map no longer exists. The scheduler lock-scope change ([2026-12-07-sindri-scheduler-lock-scope](2026-12-07-sindri-scheduler-lock-scope.md)) removed it, and a test there holds that each input path appears once.

On the default 3,000-target fixture the saving is about 0.2 ms of a roughly 450 ms build, below what the benchmark can resolve: a local paired run of 10 rounds had a median absolute deviation of 40 to 80 ms, and every counter was identical. The change is kept for wide graphs, where it removes tens of milliseconds of work under the scheduler mutex, and because the scheduler now builds one graph instead of two.

## Alternatives rejected

- `u32` node indices in the CSR arrays, as the audit suggested: `ScheduledAction.depends_on` is `[]const usize`, so narrowing would add casts to save about 60 KB on a 15,000-action graph.
- A wrapping ring buffer: the queue holds each action at most once over a whole run, so a fixed array of `n` slots with two cursors suffices.
- Dropping the up-front cycle check and relying on the scheduler's stall detection: a cyclic graph would then run actions before failing, which changes behaviour.

## Consequences

The graph and the ready queue are allocated once per `Scheduler.run`, sized by the number of actions; nothing grows while actions run.

## Links

- hoddmimir issue 676 (audit item 2.7).
- `apps/sindri/src/engine/scheduler.zig`.
