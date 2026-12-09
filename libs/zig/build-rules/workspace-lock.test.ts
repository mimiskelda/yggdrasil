import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { type TestContext, test } from 'node:test';

const script = path.join(import.meta.dirname, 'scripts', 'workspace-lock.ts');

type Result = { status: number | null; stderr: string };

function workspace(t: TestContext): { cwd: string; env: NodeJS.ProcessEnv } {
  const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'workspace-lock-test-')));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  fs.mkdirSync(path.join(root, 'ws'));
  return { cwd: path.join(root, 'ws'), env: { ...process.env, XDG_CACHE_HOME: path.join(root, 'cache') } };
}

function lock(ws: { cwd: string; env: NodeJS.ProcessEnv }, args: string[]): Promise<Result> {
  return new Promise((resolve, reject) => {
    const child = spawn(process.execPath, [script, ...args], { cwd: ws.cwd, env: ws.env, stdio: ['ignore', 'ignore', 'pipe'] });
    let stderr = '';
    child.stderr.on('data', (d) => (stderr += d));
    child.on('error', reject);
    child.on('close', (status) => resolve({ status, stderr }));
  });
}

function appears(file: string): Promise<void> {
  return new Promise((resolve) => {
    const poll = setInterval(() => {
      if (!fs.existsSync(file)) return;
      clearInterval(poll);
      resolve();
    }, 20);
  });
}

const overlapCheck = 'mkdir held || exit 9; sleep 0.3; rmdir held';

test('commands in one workspace run one at a time', { timeout: 30_000 }, async (t) => {
  const ws = workspace(t);
  const results = await Promise.all([1, 2, 3, 4].map(() => lock(ws, ['sh', '-c', overlapCheck])));
  assert.deepEqual(
    results.map((r) => r.status),
    [0, 0, 0, 0],
    results.map((r) => r.stderr).join(''),
  );
});

test('commands in different workspaces do not wait for each other', { timeout: 30_000 }, async (t) => {
  const a = workspace(t);
  const b = workspace(t);
  const marker = path.join(path.dirname(a.cwd), 'started');
  const first = lock(a, ['sh', '-c', `touch '${marker}'; sleep 2`]);
  await appears(marker);
  const started = Date.now();
  const second = await lock(b, ['true']);
  assert.equal(second.status, 0, second.stderr);
  assert.ok(Date.now() - started < 1500, 'the other workspace waited for the lock');
  assert.equal((await first).status, 0);
});

test('the command exit status passes through and the lock is released after a failure', { timeout: 30_000 }, async (t) => {
  const ws = workspace(t);
  assert.equal((await lock(ws, ['sh', '-c', 'exit 3'])).status, 3);
  assert.equal((await lock(ws, ['true'])).status, 0);
});

test('a killed holder releases the lock', { timeout: 30_000 }, async (t) => {
  const ws = workspace(t);
  const marker = path.join(ws.cwd, 'started');
  const child = spawn(process.execPath, [script, 'sh', '-c', `touch started; sleep 30`], { cwd: ws.cwd, env: ws.env, stdio: 'ignore', detached: true });
  await appears(marker);
  process.kill(-child.pid!, 'SIGKILL');
  await new Promise((r) => child.on('close', r));
  const next = await lock(ws, ['true']);
  assert.equal(next.status, 0, next.stderr);
});

test('a missing command fails with 127 and no command is a usage error', { timeout: 30_000 }, async (t) => {
  const ws = workspace(t);
  const missing = await lock(ws, ['sindri-no-such-command']);
  assert.equal(missing.status, 127);
  assert.match(missing.stderr, /workspace-lock: /);
  const usage = await lock(ws, []);
  assert.equal(usage.status, 2);
  assert.match(usage.stderr, /usage: workspace-lock\.ts <command>/);
});
