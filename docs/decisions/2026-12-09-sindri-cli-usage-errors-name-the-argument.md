# Sindri usage errors name the argument and point at one command's help

- Status: Accepted
- Date: 2026-12-09

## Context

A usage error printed a bare Zig error name (`error: UnknownFlag`, `error: InvalidFlagValue`) followed by the whole 150-line usage, so the one line that mattered scrolled away and never said which flag or value was wrong. A flag given to the wrong command read the same as a typo, and `-h`/`--help` worked only as the first argument. This came from an automated review of Sindri's CLI (HM-223 in the private tracker).

## Decision

The parsers (`parseArgs`, `parseCacheArgs`, `parsePinArgs`) record the argument they stopped at. A usage error prints one line that names that flag or value, and, for a flag that another command accepts, which commands accept it (found by parsing the same argument as each other command, so no second flag table exists); then `run 'sindri help <command>' for its usage`. Exit status stays 2. `sindri <command> --help`, `-h` anywhere before `--`, and `sindri help <command>` print that command's usage lines and the sections of the full usage that apply to it; `sindri --help` prints the full usage, built from the same sections and unchanged but for its `sindri help` line. A missing or non-directory `--cwd` and a start directory outside any workspace are reported in words instead of `FileNotFound` and `WorkspaceNotFound`.

## Alternatives rejected

- One parser for every command, `cache` and `pin` included, as the review suggested: `cache` and `pin` take subcommands and positional arguments that `CliArgs` does not model, and merging them would change no output that the shared error reporting does not already fix.
- A table of flags per command, to say which commands accept a flag: it would duplicate the parser and drift from it.
- Treating the word after a bare `--affected` as its ref: `--affected[=<ref>]` takes its value only after `=`, and the word is reported as a package with no `BUILD.kdl`, which is not silent.

## Consequences

The benchmark harness recognises both the old and the new wording when it skips a scenario on a binary that lacks a flag or command (`apps/sindri/bench/scenarios.ts`). A new section of the usage must be added to the topics of the commands it applies to, or it appears only in the full usage.

## Links

- `apps/sindri/src/cli/main.zig` (`writeArgError`, `helpRequest`, `help_topics`)
