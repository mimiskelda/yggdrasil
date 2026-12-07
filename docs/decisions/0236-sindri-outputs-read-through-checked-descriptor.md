# 0236. Sindri reads a declared output through the descriptor that passed the sandbox check

- Status: Accepted
- Date: 2026-12-07

## Context

[0135](0135-sindri-sandbox-outputs-and-workspace-paths.md) accepts a declared output only when its `realpath` lies inside the action's sandbox, then reads it again by path. An action without a timeout gets no process group of its own, so nothing ends a process it leaves running. Such a process could swap the output, or a directory above it, for a symlink to a host file between the check and the read, and Sindri would store that host file in the CAS, the action cache and `sindri-out/` (hoddmimir issue 703, a follow-up of 0135).

## Decision

- The 0135 path check stays first and unchanged: `realpath`, inside the sandbox, `lstat` of the resolved path is a regular file. It opens nothing readable on Linux (`O_PATH`), so a link to a host device or an unreadable host file is classified without being opened, and every rejection keeps its message.
- The resolved in-sandbox path is then opened with `O_NOFOLLOW` (on Linux `O_PATH`, elsewhere `O_RDONLY | O_NONBLOCK`). That descriptor's own path (`/proc/self/fd`, `F_GETPATH` on macOS) must lie inside the sandbox and its `fstat` must be a regular file; on Linux the readable descriptor is reopened from `/proc/self/fd/<n>`, the same inode. The digest, the stored blob and the executable bit all come from that descriptor (`LocalCas.putReadFile`). A path swapped in between the two checks fails the action; nothing is read by path after the check.

## Alternatives rejected

- Ending every action's process group when the action exits: a process that calls `setsid` or double-forks leaves the group and can still race; the descriptor closes the race whatever survives the action.
- Opening the declared path readable first and checking the descriptor alone: a link to a host device would be opened (with whatever effect opening it has) before being rejected, and a link to an unreadable host file or a socket would fail the open instead of reporting where it points.
- `RESOLVE_BENEATH` on the open: not available through the same call on every supported kernel, and it refuses the absolute in-sandbox links 0135 keeps.
- An end-to-end test with a background process swapping the output: the window between the old check and read is a few microseconds; 60 runs with a tight Perl swap loop never hit it. The test instead swaps the path from a hook `ingestOutput` calls between the check and the read (production passes a no-op), so it fails if ingestion reads by path again.

## Consequences

- One more `open` and `fstat` per declared output after a local execution (two on Linux); none on a cache hit.
- As before, a macOS descriptor path is the name the file was last looked up by, so an output hard-linked to a file outside the sandbox can be reported as escaping it; that is unchanged from the `realpath` check.

## Links

- hoddmimir issue 703, hoddmimir issue 663
- `apps/sindri/src/engine/executor.zig`, `apps/sindri/src/cas/local_cas.zig`
