import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { renderWorkspaceScript, ruleLines } from './rule-script.mjs';

const LINES = ruleLines('../../zig/sindri-rule/src/rust.zig', 'sandbox_members');
const CHECK_LINES = ruleLines('../../zig/sindri-rule/src/rust.zig', 'all_members_present_lines');

function sandbox(t, manifest, crates, dirs = []) {
  const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'rust-members-test-')));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  fs.writeFileSync(path.join(root, 'Cargo.toml'), manifest);
  for (const dir of dirs) fs.mkdirSync(path.join(root, dir), { recursive: true });
  for (const crate of crates) {
    fs.mkdirSync(path.join(root, crate), { recursive: true });
    fs.writeFileSync(path.join(root, crate, 'Cargo.toml'), `[package]\nname = "${path.basename(crate)}"\n`);
  }
  const run = (lines) =>
    spawnSync('/bin/sh', ['-c', renderWorkspaceScript(lines, {}), '--'], {
      env: { PATH: process.env.PATH, SINDRI_WORKSPACE_ROOT: root },
      encoding: 'utf8',
    });
  const result = run(LINES);
  assert.equal(result.status, 0, result.stderr);
  return {
    manifest: fs.readFileSync(path.join(root, 'Cargo.toml'), 'utf8'),
    entries: fs.readdirSync(root).sort(),
    dropped: fs.readFileSync(path.join(root, '.sindri-dropped-members'), 'utf8'),
    check: run(CHECK_LINES),
  };
}

const TWO_PLACES = [
  '[workspace]',
  'resolver = "3"',
  'members = [',
  '    "libs/rust/*", # libraries',
  "    'apps/x/client',",
  ']',
  '',
  '[workspace.package]',
  'edition = "2024"',
  '',
].join('\n');

const rewritten = (members) => TWO_PLACES.replace(/members = \[[^\]]*\]/, `members = [${members}]`);

test('an action that sees only the crate outside libs/rust keeps only its entry', (t) => {
  assert.equal(sandbox(t, TWO_PLACES, ['apps/x/client']).manifest, rewritten('"apps/x/client"'));
});

test('an action that sees only libs/rust crates keeps only the glob', (t) => {
  assert.equal(sandbox(t, TWO_PLACES, ['libs/rust/a', 'libs/rust/b']).manifest, rewritten('"libs/rust/*"'));
});

test('an action that sees crates in both places keeps both entries in order', (t) => {
  assert.equal(sandbox(t, TWO_PLACES, ['apps/x/client', 'libs/rust/a']).manifest, rewritten('"libs/rust/*", "apps/x/client"'));
});

test('a directory without a Cargo.toml does not keep an entry', (t) => {
  const root = sandbox(t, TWO_PLACES, ['apps/x/client'], ['libs/rust/docs']);
  assert.equal(root.manifest, rewritten('"apps/x/client"'));
  assert.deepEqual(root.entries, ['.sindri-dropped-members', 'Cargo.toml', 'apps', 'libs']);
  assert.equal(root.dropped, 'libs/rust/*\n');
});

test('members keys outside [workspace] and manifests without a workspace stay as written', (t) => {
  const other = '[package]\nname = "root"\n\n[package.metadata.x]\nmembers = ["gone"]\n';
  assert.equal(sandbox(t, other, []).manifest, other);
  const later = '[package.metadata.x]\nmembers = ["gone"]\n\n[workspace]\nmembers = ["libs/rust/*", "apps/x/client"]\n';
  assert.equal(sandbox(t, later, ['libs/rust/a']).manifest, '[package.metadata.x]\nmembers = ["gone"]\n\n[workspace]\nmembers = ["libs/rust/*"]\n');
});

test('a # inside a quoted entry is part of the path, after it a comment', (t) => {
  const manifest = '[workspace]\nmembers = ["apps/a#b/client", # "libs/rust/*"\n]\nresolver = "3"\n';
  assert.equal(sandbox(t, manifest, ['apps/a#b/client']).manifest, '[workspace]\nmembers = ["apps/a#b/client"]\nresolver = "3"\n');
});

test('the lockfile check fails on an entry no crate matches and passes when every entry matches', (t) => {
  const missing = sandbox(t, TWO_PLACES, ['libs/rust/a']).check;
  assert.equal(missing.status, 1);
  assert.match(missing.stderr, /match no crate directory with a Cargo\.toml:\n {2}apps\/x\/client\n/);
  const complete = sandbox(t, TWO_PLACES, ['libs/rust/a', 'apps/x/client']);
  assert.equal(complete.check.status, 0, complete.check.stderr);
  assert.equal(complete.dropped, '');
});

function zigCcArgs(t, zigTarget, xcrun) {
  const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'rust-zig-cc-test-')));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const stubs = path.join(root, 'stubs');
  fs.mkdirSync(stubs);
  fs.writeFileSync(path.join(stubs, 'zig'), '#!/bin/sh\nprintf "%s\\n" "$@"\n', { mode: 0o755 });
  if (xcrun) fs.writeFileSync(path.join(stubs, 'xcrun'), '#!/bin/sh\necho /sdk\n', { mode: 0o755 });
  else fs.writeFileSync(path.join(stubs, 'xcrun'), '#!/bin/sh\nexit 1\n', { mode: 0o755 });
  const bin = path.join(root, 'bin');
  fs.mkdirSync(bin);
  const lines = [
    ...ruleLines('../../zig/sindri-rule/src/rust.zig', 'wrappers'),
    `ln -sf zig-cc "$BIN/zig-cc-${zigTarget}"`,
    `"$BIN/zig-cc-${zigTarget}" -lfoo -Wl,-O1 --target=x`,
  ];
  const result = spawnSync('/bin/sh', ['-c', renderWorkspaceScript(lines, { BIN: bin }), '--'], {
    env: { PATH: `${stubs}:/usr/bin:/bin`, SINDRI_WORKSPACE_ROOT: root },
    encoding: 'utf8',
  });
  assert.equal(result.status, 0, result.stderr);
  return result.stdout.trimEnd().split('\n');
}

test('zig-cc adds the macOS SDK framework and library directories for an Apple target', (t) => {
  assert.deepEqual(zigCcArgs(t, 'aarch64-macos', true), ['cc', '-target', 'aarch64-macos', '-lfoo', '-F/sdk/System/Library/Frameworks', '-L/sdk/usr/lib']);
});

test('zig-cc adds nothing for an Apple target when xcrun finds no SDK', (t) => {
  assert.deepEqual(zigCcArgs(t, 'x86_64-macos', false), ['cc', '-target', 'x86_64-macos', '-lfoo']);
});

test('zig-cc adds nothing for a Linux target, even where xcrun finds an SDK', (t) => {
  for (const target of ['x86_64-linux-gnu.2.31', 'aarch64-linux-gnu.2.31']) {
    assert.deepEqual(zigCcArgs(t, target, true), ['cc', '-target', target, '-lfoo']);
  }
});
