# 0226. Sindri bumps its pins with `sindri pin`

- Status: Accepted
- Date: 2026-12-06

## Context

A consuming workspace pins its rules archive (`rules { http_archive url= sha256= }`, [0148](0148-sindri-rules-from-a-pinned-archive.md), [0219](0219-publishing-the-rules-archive.md)) and its sync resolvers (`resolver "<name>" url= sha256=`, [0222](0222-pinned-sync-resolver-modules.md)) by URL and sha256, and bumped both by hand. hoddmimir issue 792 asks for a command that takes a rules version or a commit, finds the published archive, verifies it, rewrites the pin in place, reports the new rules' protocol and warns when the running Sindri does not speak it. Sindri must stay generic: nothing in it may know this repository, GitHub's release layout or any host.

Two facts shaped the design. The consumer (hoddmimir) installs Sindri from mise and has no launcher, so a launcher script would not reach it. And a `build-rules-v<version>` release's asset is named by the rules content hash (`sindri-rules-<hash>.tar.gz`, 0148 point 9), so no URL for a version could be formed without listing the release, which is a host API.

## Decision

**A Sindri subcommand.** `sindri pin rules <source>` and `sindri pin resolver <name> <source>`, each with an optional `--from=<URL template>`.

- `<source>` is a URL: of a checksum file (`<sha256>  <file name>`, one `sha256sum` line; the file it names is resolved beside it), or of the file itself, checked against its `<URL>.sha256` sidecar, which must name it. The file name in a checksum file may not contain a path.
- With `--from`, `<source>` is a version or digest substituted for every `{}` in the template. The consumer keeps its templates (a task runner entry); Sindri sees only a URL.
- Sindri fetches the checksum file (a new `Fetcher.fetchUnpinned`, with the same retries), then the file itself, always downloaded even when its digest is already in the CAS (so the URL written is one that serves it), and compares it with the published sha256. A checksum file over 4 KiB is refused. For rules it extracts the archive into `<store>/rules/<sha256>` with `installArchive`, as a build would, reads `platform/Rule.roc` with the loader's parser and prints the protocol; outside this Sindri's range, or with no valid declaration, it warns on stderr and still writes the pin, since bumping rules ahead of Sindri is a legitimate order of steps. For a resolver it checks the Wasm magic.
- It re-parses `WORKSPACE.kdl` with the KDL parser's spans and replaces only the values of `url=` and `sha256=` on the pinned node, keeping each key, a type annotation and what precedes the value, and leaves a value that does not change as written; every other byte is copied. Before writing, Sindri reads the file again and stops if it changed during the download; it writes a uniquely named temporary file and renames it. A workspace that pins nothing to bump (`rules_dir`, a `wasm=` resolver) fails before any download.

**"A commit" means a per-hash prerelease.** Per-hash prereleases are keyed by the rules content hash, not by a git commit, and a consumer cannot map a commit to that hash without a yggdrasil checkout (`rules-archive.ts hash`). So the commit form is the hash form: `sindri pin rules <hash> --from='.../sindri-rules-{}/sindri-rules-{}.tar.gz'`, whose URL is predictable and whose sidecar verifies it.

**A stable-named pointer on the releases.** `sindri-rules.mjs` attaches `sindri-rules.sha256` (the sidecar's one line, naming `sindri-rules-<hash>.tar.gz`) to every `sindri-rules-<hash>` prerelease and `build-rules-v<version>` release it creates or fills, and checks it is listed after the upload. The existing assets and their names are unchanged, so current pins keep working. A version then fits a template: `.../build-rules-v{}/sindri-rules.sha256`. Releases published before this change have no pointer; a consumer bumps to them by the archive URL. The hash-release completeness check still asks only for the archive and its sidecar, so older hash releases are not rebuilt. Resolver releases need nothing new: their asset names are already predictable.

**No per-hash warning in Sindri.** 0148 point 9 says the bump command warns when it writes a per-hash pin. Telling a prerelease from a release is knowing the host's layout, so Sindri cannot; the consumer's task, which holds the prerelease template, says so instead.

## Alternatives rejected

- **A script the `./sindri` launcher exposes:** the consumer runs a mise-installed Sindri with no launcher, and a script would need its own download and verification code beside Sindri's fetcher and KDL parser.
- **Querying the GitHub API for a release's assets:** it hard-codes one host and its API into Sindri.
- **Deriving a version's URL from the current pin's URL:** Sindri would have to recognise the version and hash inside an arbitrary URL, which is a layout guess.
- **A template stored in `WORKSPACE.kdl`:** 0148 accepts only `url` and `sha256` on `http_archive`, and the template is a property of the publisher's layout, not of the pin; an argument keeps the schema as it is.
- **Publishing the archive a second time under a stable name:** it duplicates every archive and loses the content-named file 0148 relies on; a one-line pointer does the same job.
- **Failing when the new rules speak a protocol this Sindri does not:** the pin and the Sindri upgrade are separate steps, often in that order; the warning says which side to update.
- **Serialising the whole document again:** the KDL library does not round-trip comments or formatting, and the issue requires every other byte unchanged.

## Consequences

- Bumping a pin is one command and never involves a hand-copied sha256; the first build after it is offline, since the rules are already extracted.
- The pointer appears on rules releases cut after this change; the next `build-rules` release and the next per-hash prerelease confirm it in production.
- Bumping the Sindri binary in a consumer's `mise.toml` stays manual; Sindri does not know about mise.
- The consumer adds the templates once (hoddmimir follow-up under hoddmimir issue 1049).

## Links

- hoddmimir issues 786 (epic) and 792 (this work); [0148](0148-sindri-rules-from-a-pinned-archive.md), [0219](0219-publishing-the-rules-archive.md), [0222](0222-pinned-sync-resolver-modules.md).
- `apps/sindri/src/engine/pin.zig`, `apps/sindri/src/cas/fetch.zig`, `apps/sindri/src/cli/main.zig`, `.github/actions/sindri-rules/sindri-rules.mjs`.
