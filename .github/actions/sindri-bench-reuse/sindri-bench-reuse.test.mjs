import { test } from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { benchKey, keyOf, parseResult, reusableRun, withResult, withReuseNote } from './sindri-bench-reuse.mjs';

const SETTINGS = { BENCH_ROUNDS: '4', BENCH_RUNS: '5', WALL_THRESHOLD: '0.2', RSS_THRESHOLD: '0.1', HOME: '/home/runner' };

function repo(t) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'sindri-bench-reuse-test-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const env = { ...process.env, GIT_CONFIG_GLOBAL: '/dev/null', GIT_CONFIG_NOSYSTEM: '1' };
  const git = (...args) => execFileSync('git', args, { cwd: dir, env, stdio: 'pipe' });
  const write = (rel, content, mode) => {
    fs.mkdirSync(path.dirname(path.join(dir, rel)), { recursive: true });
    fs.writeFileSync(path.join(dir, rel), content);
    if (mode) fs.chmodSync(path.join(dir, rel), mode);
    git('add', rel);
  };
  git('init', '-q');
  write('sindri', `#!/bin/sh\necho ${'a'.repeat(64)}\n`, 0o755);
  write('mise.toml', 'zig = "0.17.1"\n');
  write('WORKSPACE.kdl', 'workspace\n');
  write('apps/sindri/src/main.zig', 'main\n');
  write('apps/sindri/README.md', 'readme\n');
  write('apps/sindri/bench/main.ts', 'bench\n');
  write('apps/sindri/bench/compare.test.ts', 'test\n');
  write('apps/sindri/testdata/cargo-crates/Cargo.lock', 'lock\n');
  write('libs/zig/kdl/src/root.zig', 'kdl\n');
  write('libs/zig/build-rules/zig_compile.zig', 'rule\n');
  write('libs/zig/build-rules/zig.test.mjs', 'test\n');
  write('libs/ts/other/index.ts', 'other\n');
  write('.github/workflows/reusable-sindri-bench.yaml', 'name: bench\n');
  return { key: (settings = SETTINGS) => keyOf(dir, settings), write };
}

test('docs, tests, test data and other packages leave the key unchanged', (t) => {
  const r = repo(t);
  const before = r.key();
  r.write('apps/sindri/README.md', 'readme 2\n');
  r.write('libs/zig/build-rules/zig.test.mjs', 'test 2\n');
  r.write('apps/sindri/bench/compare.test.ts', 'test 2\n');
  r.write('apps/sindri/testdata/cargo-crates/Cargo.lock', 'lock 2\n');
  r.write('libs/ts/other/index.ts', 'other 2\n');
  r.write('libs/zig/kdl/NOTES.md', 'notes\n');
  assert.equal(r.key(), before);
});

for (const [file, content] of [
  ['apps/sindri/src/main.zig', 'main 2\n'],
  ['apps/sindri/src/new.zig', 'new\n'],
  ['apps/sindri/bench/main.ts', 'bench 2\n'],
  ['libs/zig/kdl/src/root.zig', 'kdl 2\n'],
  ['libs/zig/build-rules/zig_compile.zig', 'rule 2\n'],
  ['mise.toml', 'zig = "0.17.2"\n'],
  ['WORKSPACE.kdl', 'workspace 2\n'],
  ['.github/workflows/reusable-sindri-bench.yaml', 'name: bench 2\n'],
]) {
  test(`a change to ${file} changes the key`, (t) => {
    const r = repo(t);
    const before = r.key();
    r.write(file, content);
    assert.notEqual(r.key(), before);
  });
}

test('the launcher script changes the key even when its source hash does not', (t) => {
  const r = repo(t);
  const before = r.key();
  r.write('sindri', `#!/bin/sh\n# other script\necho ${'a'.repeat(64)}\n`, 0o755);
  assert.notEqual(r.key(), before);
});

test("the launcher's source hash changes the key for the same files", () => {
  const index = '100644 0123456789abcdef0123456789abcdef01234567 0\tapps/sindri/src/main.zig\n';
  assert.notEqual(benchKey({ launcherHash: 'a'.repeat(64), index, settings: SETTINGS }), benchKey({ launcherHash: 'b'.repeat(64), index, settings: SETTINGS }));
});

test('the benchmark and gate settings change the key; other environment does not', (t) => {
  const r = repo(t);
  const before = r.key();
  assert.notEqual(r.key({ ...SETTINGS, BENCH_RUNS: '6' }), before);
  assert.notEqual(r.key({ ...SETTINGS, WALL_FLOOR_MS: '5' }), before);
  assert.notEqual(r.key({ ...SETTINGS, RSS_THRESHOLD: '0.2' }), before);
  assert.equal(r.key({ ...SETTINGS, HOME: '/root', GITHUB_RUN_ID: '9' }), before);
  assert.equal(r.key(Object.fromEntries(Object.entries(SETTINGS).reverse())), before);
});

const COMMENT = '<!-- sindri-bench -->\n## Sindri benchmark\n\n| scenario | base | head |\n';
const KEY = 'c'.repeat(64);

const recorded = (regression, runId = '101') =>
  withResult(COMMENT, { key: KEY, verdict: { regression, regressions: [] }, runId, runUrl: `https://github.example/runs/${runId}` });

test('a passed run with the same key is reused', () => {
  assert.deepEqual(reusableRun(recorded(false), KEY), { runId: '101', runUrl: 'https://github.example/runs/101' });
});

test('a regression is never reused, signed off or not', () => {
  assert.equal(reusableRun(recorded(true), KEY), null);
});

test('another key, or a comment without a result, is not reused', () => {
  assert.equal(reusableRun(recorded(false), 'd'.repeat(64)), null);
  assert.equal(reusableRun(COMMENT, KEY), null);
  assert.equal(reusableRun('', KEY), null);
  assert.equal(reusableRun(`${COMMENT}\n<!-- sindri-bench-result {not json} -->\n`, KEY), null);
});

test('a new result replaces the recorded one', () => {
  const body = withResult(recorded(false), { key: KEY, verdict: { regression: true }, runId: '102', runUrl: 'https://github.example/runs/102' });
  assert.equal(reusableRun(body, KEY), null);
  assert.equal(parseResult(body).runId, '102');
  assert.equal(body.split('sindri-bench-result').length, 2);
  assert.ok(body.startsWith('<!-- sindri-bench -->\n'));
});

test('a verdict without a regression flag is rejected', () => {
  assert.throws(() => withResult(COMMENT, { key: KEY, verdict: {}, runId: '1', runUrl: 'u' }), /regression/);
});

test('the reuse note names both runs, keeps the comment marker first and the result reusable', () => {
  const body = recorded(false);
  const reused = parseResult(body);
  const once = withReuseNote(body, { reused, runId: '103', runUrl: 'https://github.example/runs/103', headSha: 'abc123' });
  assert.ok(once.startsWith('<!-- sindri-bench -->\n'));
  assert.match(once, /Run \[103\]\(https:\/\/github\.example\/runs\/103\) did not benchmark head `abc123`/);
  assert.match(once, /run \[101\]\(https:\/\/github\.example\/runs\/101\) benchmarked/);
  assert.deepEqual(reusableRun(once, KEY), { runId: '101', runUrl: 'https://github.example/runs/101' });

  const twice = withReuseNote(once, { reused, runId: '104', runUrl: 'https://github.example/runs/104', headSha: 'def456' });
  assert.doesNotMatch(twice, /\[103\]/);
  assert.match(twice, /Run \[104\]/);
  assert.equal(twice.split('Reused.').length, 2);
});
