import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { renderWorkspaceScript, ruleLines } from './rule-script.mjs';

const LINES = ruleLines('buf_breaking.zig', 'script_lines');

const FAKE_BUF = `#!/bin/sh
{
  printf 'cwd=%s\\n' "$PWD"
  printf 'argv=%s\\n' "$*"
  if [ "$1" = build ] && [ "$2" = --output ] && [ "$3" = previous.binpb ]; then
    printf 'files=%s\\n' "$(find . -type f | sort | tr '\\n' ' ')"
  fi
} >>"$FAKE_BUF_LOG"
if [ "$1" = build ] && [ "$2" = --output ]; then
  echo image >"$3"
fi
if [ "$1" = breaking ]; then exit "\${FAKE_BUF_BREAKING_STATUS:-0}"; fi
exit 0
`;

function git(cwd, ...args) {
  const res = spawnSync('git', args, { cwd, encoding: 'utf8' });
  assert.equal(res.status, 0, res.stderr);
  return res.stdout.trim();
}

function workspace(t) {
  const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'buf-breaking-test-')));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const repo = path.join(root, 'repo');
  const bin = path.join(root, 'bin');
  const tmp = path.join(root, 'tmp');
  const log = path.join(root, 'buf.log');
  for (const dir of [repo, bin, tmp]) fs.mkdirSync(dir);
  fs.writeFileSync(path.join(bin, 'buf'), FAKE_BUF, { mode: 0o755 });

  const write = (rel, contents) => {
    const file = path.join(repo, rel);
    fs.mkdirSync(path.dirname(file), { recursive: true });
    fs.writeFileSync(file, contents);
  };
  git(repo, 'init', '-q');
  git(repo, 'config', 'user.name', 'jdoe');
  git(repo, 'config', 'user.email', 'jdoe@example.invalid');
  git(repo, 'config', 'commit.gpgsign', 'false');
  write('buf.yaml', 'version: v2\nmodules:\n  - path: proto\n');
  write('proto/README.md', 'contracts\n');
  write('notes.txt', 'outside the module\n');
  git(repo, 'add', '-A');
  git(repo, 'commit', '-q', '-m', 'no protos');
  git(repo, 'tag', 'no-protos');
  write('proto/acme/v1/a.proto', 'syntax = "proto3";\npackage acme.v1;\n');
  git(repo, 'add', '-A');
  git(repo, 'commit', '-q', '-m', 'protos');
  git(repo, 'tag', 'with-protos');
  git(repo, 'update-ref', 'refs/remotes/origin/main', 'with-protos');
  git(repo, 'update-ref', 'refs/remotes/origin/release', 'with-protos');
  git(repo, 'update-ref', 'refs/remotes/origin/bare', 'no-protos');

  return {
    repo,
    run({ paths = ['acme'], args = [], env = {} } = {}) {
      const script = renderWorkspaceScript(LINES, { MODULE: 'proto', PATHS: paths.join(' ') });
      return spawnSync('/bin/sh', ['-c', script, '--', ...args], {
        cwd: tmp,
        env: {
          PATH: `${bin}:${process.env.PATH}`,
          HOME: process.env.HOME,
          SINDRI_WORKSPACE_ROOT: repo,
          FAKE_BUF_LOG: log,
          ...env,
        },
        encoding: 'utf8',
      });
    },
    calls() {
      if (!fs.existsSync(log)) return [];
      const calls = [];
      for (const line of fs.readFileSync(log, 'utf8').trimEnd().split('\n')) {
        const [key, value] = line.split(/=(.*)/s);
        if (key === 'cwd') calls.push({ cwd: value });
        else calls.at(-1)[key] = value;
      }
      fs.rmSync(log);
      return calls;
    },
  };
}

function assertComparedAgainst(ws, calls, { paths = '--path acme' } = {}) {
  assert.equal(calls.length, 3, JSON.stringify(calls));
  const [current, previous, breaking] = calls;
  const baseline = previous.cwd;
  assert.notEqual(baseline, ws.repo);
  assert.deepEqual(current, { cwd: ws.repo, argv: `build --output ${baseline}/current.binpb` });
  assert.deepEqual(previous, {
    cwd: baseline,
    argv: 'build --output previous.binpb',
    files: './buf.yaml ./current.binpb ./proto/README.md ./proto/acme/v1/a.proto ',
  });
  assert.deepEqual(breaking, {
    cwd: ws.repo,
    argv: `breaking ${baseline}/current.binpb --against ${baseline}/previous.binpb ${paths}`.trimEnd(),
  });
  assert.equal(fs.existsSync(baseline), false, 'the baseline directory is removed afterwards');
}

test('fails on an unknown Git ref, suggesting a fetch', (t) => {
  const ws = workspace(t);
  const res = ws.run({ args: ['--against', 'origin/nope'] });
  assert.equal(res.status, 1);
  assert.match(res.stderr, /unknown Git ref origin\/nope; fetch it first .*`git fetch/);
  assert.deepEqual(ws.calls(), []);
});

test('skips without running buf while the module has no .proto files at the ref', (t) => {
  const ws = workspace(t);
  const res = ws.run({ args: ['--against', 'no-protos'] });
  assert.equal(res.status, 0, res.stderr);
  assert.equal(res.stdout, 'proto/ has no .proto files at no-protos; nothing to compare, skipping buf breaking.\n');
  assert.deepEqual(ws.calls(), []);
});

test('builds both images and compares them, propagating the buf breaking status', (t) => {
  const ws = workspace(t);
  const ok = ws.run();
  assert.equal(ok.status, 0, ok.stderr);
  assertComparedAgainst(ws, ws.calls());

  const broken = ws.run({ env: { FAKE_BUF_BREAKING_STATUS: '100' } });
  assert.equal(broken.status, 100);
  assertComparedAgainst(ws, ws.calls());

  const all = ws.run({ paths: [] });
  assert.equal(all.status, 0, all.stderr);
  assertComparedAgainst(ws, ws.calls(), { paths: '' });

  const two = ws.run({ paths: ['acme', 'shop'] });
  assert.equal(two.status, 0, two.stderr);
  assertComparedAgainst(ws, ws.calls(), { paths: '--path acme --path shop' });
});

test('compares against origin/$GITHUB_BASE_REF, origin/main or the --against ref', (t) => {
  const ws = workspace(t);
  const skipped = (res, ref) => {
    assert.equal(res.status, 0, res.stderr);
    assert.match(res.stdout, new RegExp(`no \\.proto files at ${ref};`));
    assert.deepEqual(ws.calls(), []);
  };

  assert.equal(ws.run().status, 0);
  assert.equal(ws.calls().length, 3, 'origin/main has protos');
  skipped(ws.run({ env: { GITHUB_BASE_REF: 'bare' } }), 'origin/bare');
  assert.equal(ws.run({ env: { GITHUB_BASE_REF: 'release' } }).status, 0);
  assert.equal(ws.calls().length, 3, 'origin/release has protos');

  skipped(ws.run({ args: ['--against', 'no-protos'], env: { GITHUB_BASE_REF: 'release' } }), 'no-protos');
  skipped(ws.run({ args: ['--against=no-protos'] }), 'no-protos');
  skipped(ws.run({ args: ['--against=with-protos', '--against', 'origin/bare'] }), 'origin/bare');
});

test('compares against the merge-base, so protos the ref added after the branch forked do not read as deleted', (t) => {
  const ws = workspace(t);
  git(ws.repo, 'checkout', '-q', '-b', 'later');
  fs.writeFileSync(path.join(ws.repo, 'proto/acme/v1/b.proto'), 'syntax = "proto3";\npackage acme.v1;\n');
  git(ws.repo, 'add', '-A');
  git(ws.repo, 'commit', '-q', '-m', 'a newer contract on main');
  git(ws.repo, 'update-ref', 'refs/remotes/origin/main', 'HEAD');
  git(ws.repo, 'checkout', '-q', 'with-protos');

  const res = ws.run();
  assert.equal(res.status, 0, res.stderr);
  assertComparedAgainst(ws, ws.calls());
});

test('names the merge-base when the module gained its first protos on the ref after the branch forked', (t) => {
  const ws = workspace(t);
  git(ws.repo, 'checkout', '-q', 'no-protos');
  const res = ws.run();
  assert.equal(res.status, 0, res.stderr);
  assert.equal(res.stdout, 'proto/ has no .proto files at the merge-base of HEAD and origin/main; nothing to compare, skipping buf breaking.\n');
  assert.deepEqual(ws.calls(), []);
});

test('rejects unknown arguments and a missing --against ref', (t) => {
  const ws = workspace(t);
  const unknown = ws.run({ args: ['--strict'] });
  assert.equal(unknown.status, 2);
  assert.match(unknown.stderr, /unknown argument --strict \(expected --against <ref>\)/);

  const missing = ws.run({ args: ['--against'] });
  assert.equal(missing.status, 2);
  assert.match(missing.stderr, /--against needs a Git ref/);
  assert.deepEqual(ws.calls(), []);
});
