# Sandbox inputs are cloned or copied, not hard-linked

- Status: Accepted
- Date: 2026-12-09
- Supersedes: [0112](0112-sindri-shared-local-store.md) (its decision 8, that inputs are hard-linked from the CAS into the sandbox, and its rejected alternative "`clonefile` (copy-on-write) instead of hard links for sandbox inputs")

## Context

Sindri materialised a non-executable action input by hard-linking its CAS blob into the sandbox and setting the link to mode 0444. The sandbox file and the blob were one inode, so a write to an input inside the sandbox was a write to the store, which [0112](0112-sindri-shared-local-store.md) shares between every worktree on the machine, and setting the link's mode changed the blob's mode too. [0112](0112-sindri-shared-local-store.md) rejected `clonefile` for its cost and because it is macOS-only, and left it as a follow-up.

## Decision

Every materialised file gets its own inode. On macOS Sindri clones the blob with `clonefileat` (copy-on-write on APFS, one syscall, as the link was); where cloning fails, and on Linux, it copies the blob with `sendFile` (`copy_file_range`), which shares extents on filesystems that support it (btrfs, XFS) and copies in the kernel elsewhere. The mode (0444 or 0555 for sandbox inputs, 0644 or 0755 for `sindri-out/`) is set on the new file only, so the blob keeps its own. Executable inputs, which were already copied, take the same path. `MaterializeOptions.prefer_hardlink` is removed.

## Alternatives rejected

- **Bind each input read-only under `bwrap`:** keeps the link and makes writes fail, but needs one mount per input file (thousands for a `node_modules` tree) and covers Linux only.
- **Bind the sandbox read-only and only output directories writable:** outputs may sit next to inputs and actions write scratch files in their working directory, so it would break actions.

## Consequences

- Materialising costs a clone (macOS) or an in-kernel copy (Linux on ext4) per input instead of a link and a `chmod`. The `Sindri performance gate` measures it.
- A write to an input changes only that sandbox's copy.

## Links

- [0112](0112-sindri-shared-local-store.md)
