import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const action = Bun.YAML.parse(fs.readFileSync(path.join(import.meta.dirname, 'action.yml'), 'utf8'));
const steps = action.runs.steps;
const step = (id) => steps.find((s) => s.id === id);

function runLauncherPhase(t, env = {}) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'sindri-compile-cache-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  fs.writeFileSync(path.join(dir, 'sindri'), '#!/bin/sh\necho abc123\n', { mode: 0o755 });
  const files = { GITHUB_ENV: path.join(dir, 'env'), GITHUB_OUTPUT: path.join(dir, 'output') };
  for (const file of Object.values(files)) fs.writeFileSync(file, '');
  const home = path.join(dir, 'home');
  const result = spawnSync('bash', ['-c', step('launcher').run], {
    cwd: dir,
    env: { PATH: process.env.PATH, HOME: home, RUNNER_OS: 'Linux', RUNNER_ARCH: 'X64', ...files, ...env },
    encoding: 'utf8',
  });
  return { result, home, env: fs.readFileSync(files.GITHUB_ENV, 'utf8'), output: fs.readFileSync(files.GITHUB_OUTPUT, 'utf8') };
}

test("the launcher binary is cached in the launcher's default directory, which tests without SINDRI_* variables also use", (t) => {
  const { result, home, env, output } = runLauncherPhase(t);
  assert.equal(result.status, 0, result.stderr);
  assert.doesNotMatch(env, /^SINDRI_LAUNCHER_CACHE=/m);
  assert.match(output, new RegExp(`^entry=${home}/\\.cache/sindri/launcher/abc123-\\*$`, 'm'));
});

test('the launcher key names the runner OS and architecture', (t) => {
  const { output } = runLauncherPhase(t);
  assert.match(output, /^key=sindri-launcher-Linux-X64-abc123$/m);
});

test('a job that moves the launcher cache fails instead of hiding the binary from tests', (t) => {
  const { result } = runLauncherPhase(t, { SINDRI_LAUNCHER_CACHE: '/elsewhere' });
  assert.notEqual(result.status, 0);
  assert.match(result.stdout, /SINDRI_LAUNCHER_CACHE is set/);
});

test('every Zig cache key and restore prefix names the runner OS and architecture', () => {
  const restore = step('zig-cache').with;
  const keys = [
    restore.key,
    ...String(restore['restore-keys'])
      .split('\n')
      .filter((line) => line.trim() !== ''),
  ];
  for (const key of keys) {
    assert.match(key, /\$\{\{ runner\.os \}\}/, key);
    assert.match(key, /\$\{\{ runner\.arch \}\}/, key);
  }
});
