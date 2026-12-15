// Copyright 2026 mimiskelda contributors.
// Licensed under the Apache License, Version 2.0 (see LICENSE).

import { expect, test } from 'bun:test';
import { spawn, spawnSync } from 'node:child_process';
import { chmodSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

import { awakeCommand, lockedCommand, parseArgs, probeCommand, summary, validationSteps } from './validate.ts';

const commands = (argv: readonly string[], platform = 'darwin', sindriTestAffected = false) =>
  validationSteps(parseArgs(argv), platform, 'arm64', sindriTestAffected).map((s) => s.argv.join(' '));

const MACOS = './sindri run //apps/sindri:toolchain-test';

test('the default suite checks sync and the comment ratchet, then the affected tests and checks', () => {
  expect(commands([])).toEqual([
    './sindri sync --check',
    'bun scripts/comment-ratchet.ts',
    './sindri test --affected --allow-empty //... -//apps/sindri:toolchain-test',
    './sindri check --affected --allow-empty //...',
  ]);
});

test('--all runs every test and check instead of the affected ones, and the macOS toolchain tests on darwin', () => {
  expect(commands(['--all'])).toEqual([
    './sindri sync --check',
    'bun scripts/comment-ratchet.ts',
    './sindri test //... -//apps/sindri:toolchain-test',
    './sindri check //...',
    MACOS,
  ]);
  expect(commands(['--all'], 'linux')).not.toContain(MACOS);
});

test('on darwin the macOS toolchain tests run when the change affects Sindri tests', () => {
  expect(commands([], 'darwin', true).at(-1)).toBe(MACOS);
  expect(commands([], 'darwin', false)).not.toContain(MACOS);
  expect(commands([], 'linux', true)).not.toContain(MACOS);
});

test('--native on darwin runs the macOS toolchain tests before the native build check', () => {
  expect(commands(['--native'], 'darwin').slice(-2)).toEqual([
    MACOS,
    'bun .github/actions/native-build/native-build.mjs --os darwin --arch arm64 --mode check --project sindri',
  ]);
});

test('--native adds the Sindri native build check for the host', () => {
  expect(commands(['--native'], 'linux').slice(-2)).toEqual([
    './sindri check --affected --allow-empty //...',
    'bun .github/actions/native-build/native-build.mjs --os linux --arch arm64 --mode check --project sindri',
  ]);
});

test('an unknown argument is refused', () => {
  expect(() => parseArgs(['--fast'])).toThrow('unknown argument --fast');
});

test('the summary reports a failed step and the overall result', () => {
  const steps = validationSteps(parseArgs([]), 'darwin', 'arm64');
  const text = summary(
    steps.map((step, i) => ({ step, status: i === 2 ? 2 : 0, seconds: 61 })),
    'abc1234',
    'darwin-arm64',
    false,
  );
  expect(text).toContain('Local validation: FAILED');
  expect(text).toContain('| `./sindri test --affected --allow-empty //... -//apps/sindri:toolchain-test` | fail (exit 2) | 1m 1s |');
  expect(text).toContain('4m 4s');
  expect(text).not.toContain('uncommitted');
});

const lockTool = process.platform === 'darwin' ? 'lockf' : 'flock';
const hasLockTool = spawnSync('sh', ['-c', `command -v ${lockTool}`]).status === 0;

test.skipIf(!hasLockTool)('a held lock makes the probe fail until the holder exits', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'validate-lock-'));
  try {
    const lock = join(dir, 'validate.lock');
    const probe = probeCommand(process.platform, lock) as [string, ...string[]];
    const [cmd, ...args] = lockedCommand(process.platform, lock, ['sh', '-c', 'echo held; read -r _']) as [string, ...string[]];
    const holder = spawn(cmd, args, { stdio: ['pipe', 'pipe', 'inherit'] });
    await new Promise((resolve) => holder.stdout.once('data', resolve));
    expect(spawnSync(probe[0], probe.slice(1)).status).not.toBe(0);
    holder.stdin.end();
    await new Promise((resolve) => holder.once('exit', resolve));
    expect(spawnSync(probe[0], probe.slice(1)).status).toBe(0);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('the wake-keeping wrapper passes the exit status through, and is a no-op off macOS', () => {
  const [cmd, ...args] = awakeCommand(process.platform, ['sh', '-c', 'exit 7']) as [string, ...string[]];
  expect(spawnSync(cmd, args).status).toBe(7);
  expect(awakeCommand('linux', ['true'])).toEqual(['true']);
});

const FAKE_SINDRI = '#!/bin/sh\ncase "$1" in test) exit 3;; esac\nexit 0\n';

function cli(setup: (git: (...args: string[]) => void) => void, args: string[] = [], sindri = FAKE_SINDRI) {
  const dir = mkdtempSync(join(tmpdir(), 'validate-cli-'));
  try {
    const git = (...a: string[]) => {
      const run = spawnSync('git', a, { cwd: dir, encoding: 'utf8' });
      if (run.status !== 0) throw new Error(run.stderr);
    };
    git('init', '-q', '-b', 'work');
    git('-c', 'user.name=t', '-c', 'user.email=t@example.test', 'commit', '-q', '--allow-empty', '-m', 'base');
    writeFileSync(join(dir, 'sindri'), sindri);
    chmodSync(join(dir, 'sindri'), 0o755);
    setup(git);
    const env = { ...process.env, HODDMIMIR_VALIDATE_LOCK: join(dir, 'lock') };
    delete env.HODDMIMIR_VALIDATE_LOCKED;
    return spawnSync(process.execPath, [join(import.meta.dir, 'validate.ts'), ...args], { cwd: dir, encoding: 'utf8', env });
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

test.skipIf(!hasLockTool)('the CLI refuses a branch that does not contain origin/main', () => {
  const run = cli((git) => {
    git('-c', 'user.name=t', '-c', 'user.email=t@example.test', 'commit', '-q', '--allow-empty', '-m', 'main moved');
    git('update-ref', 'refs/remotes/origin/main', 'HEAD');
    git('reset', '-q', '--hard', 'HEAD~1');
  });
  expect(run.status).toBe(1);
  expect(run.stderr).toContain('does not contain origin/main');
});

test.skipIf(!hasLockTool)('the CLI runs every step and exits 1 when one fails', () => {
  const run = cli((git) => git('update-ref', 'refs/remotes/origin/main', 'HEAD'));
  expect(run.status).toBe(1);
  expect(run.stdout).toContain('| `./sindri sync --check` | pass |');
  expect(run.stdout).toContain('| `./sindri test --affected --allow-empty //... -//apps/sindri:toolchain-test` | fail (exit 3) |');
  expect(run.stdout).toContain('| `./sindri check --affected --allow-empty //...` | pass |');
});

test.skipIf(!hasLockTool || process.platform !== 'darwin').each([
  ['names the toolchain test target', 'echo //apps/sindri:toolchain-test', true],
  ['names nothing', 'true', false],
  ['fails', 'exit 2', true],
])('on darwin the CLI runs the macOS toolchain tests when the affected query %s', (_, query, runs) => {
  const sindri = `#!/bin/sh\ncase "$1" in query) ${query};; esac\nexit 0\n`;
  const run = cli((git) => git('update-ref', 'refs/remotes/origin/main', 'HEAD'), [], sindri);
  expect(run.stdout.includes(`| \`${MACOS}\` | pass |`)).toBe(runs);
});
