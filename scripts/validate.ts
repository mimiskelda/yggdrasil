// Copyright 2026 mimiskelda contributors.
// Licensed under the Apache License, Version 2.0 (see LICENSE).

import { spawnSync } from 'node:child_process';
import { readFileSync, writeFileSync } from 'node:fs';

const LOCKED = 'HODDMIMIR_VALIDATE_LOCKED';
const LOCK_FILE = '/tmp/hoddmimir-validate.lock';
const SINDRI_TEST = '//apps/sindri:test';
const MACOS_TOOLCHAIN_TEST = '//apps/sindri:toolchain-test';
const MACOS_TOOLCHAIN_TESTS = ['./sindri', 'run', MACOS_TOOLCHAIN_TEST];

export interface Options {
  all: boolean;
  native: boolean;
  rebaseCheck: boolean;
}

export interface Step {
  name: string;
  argv: string[];
}

export interface Result {
  step: Step;
  status: number;
  seconds: number;
}

export function parseArgs(args: readonly string[]): Options {
  const options: Options = { all: false, native: false, rebaseCheck: true };
  for (const arg of args) {
    if (arg === '--all') options.all = true;
    else if (arg === '--native') options.native = true;
    else if (arg === '--no-rebase-check') options.rebaseCheck = false;
    else throw new Error(`unknown argument ${arg}; expected --all, --native or --no-rebase-check`);
  }
  return options;
}

export function runsMacosToolchainTests(options: Options, platform: string, sindriTestAffected: boolean): boolean {
  return platform === 'darwin' && (options.all || options.native || sindriTestAffected);
}

export function validationSteps(options: Options, platform: string, arch: string, sindriTestAffected = false): Step[] {
  const scope = options.all ? [] : ['--affected', '--allow-empty'];
  const steps: Step[] = [
    { name: 'BUILD.kdl deps in sync', argv: ['./sindri', 'sync', '--check'] },
    { name: 'Comment ratchet', argv: ['bun', 'scripts/comment-ratchet.ts'] },
    { name: options.all ? 'Every test' : 'Affected tests', argv: ['./sindri', 'test', ...scope, '//...', `-${MACOS_TOOLCHAIN_TEST}`] },
    { name: options.all ? 'Every check' : 'Affected checks', argv: ['./sindri', 'check', ...scope, '//...'] },
  ];
  if (runsMacosToolchainTests(options, platform, sindriTestAffected)) {
    steps.push({ name: 'macOS toolchain and sandbox tests', argv: MACOS_TOOLCHAIN_TESTS });
  }
  if (options.native) {
    const native = ['bun', '.github/actions/native-build/native-build.mjs', '--os', platform, '--arch', arch, '--mode', 'check'];
    steps.push({ name: 'Native build (Sindri)', argv: [...native, '--project', 'sindri'] });
  }
  return steps;
}

export function lockedCommand(platform: string, lockFile: string, argv: readonly string[]): string[] | null {
  if (platform === 'darwin') return ['lockf', '-k', lockFile, ...argv];
  if (platform === 'linux') return ['flock', lockFile, ...argv];
  return null;
}

export function awakeCommand(platform: string, argv: readonly string[]): string[] {
  return platform === 'darwin' ? ['caffeinate', '-i', ...argv] : [...argv];
}

export function probeCommand(platform: string, lockFile: string): string[] | null {
  if (platform === 'darwin') return ['lockf', '-k', '-t', '0', lockFile, 'true'];
  if (platform === 'linux') return ['flock', '-n', lockFile, 'true'];
  return null;
}

function duration(seconds: number): string {
  const minutes = Math.floor(seconds / 60);
  return minutes > 0 ? `${minutes}m ${Math.round(seconds % 60)}s` : `${Math.round(seconds)}s`;
}

export function summary(results: readonly Result[], head: string, host: string, dirty: boolean): string {
  const failed = results.some((r) => r.status !== 0);
  const total = results.reduce((sum, r) => sum + r.seconds, 0);
  const lines = [
    `### Local validation: ${failed ? 'FAILED' : 'passed'}`,
    '',
    `\`bun scripts/validate.ts\` on \`${head}\` (${host})${dirty ? ', with uncommitted changes' : ''}, ${duration(total)}:`,
    '',
    '| Command | Result | Time |',
    '| --- | --- | --- |',
    ...results.map((r) => `| \`${r.step.argv.join(' ')}\` | ${r.status === 0 ? 'pass' : `fail (exit ${r.status})`} | ${duration(r.seconds)} |`),
  ];
  return `${lines.join('\n')}\n`;
}

function output(argv: string[]): string {
  const [cmd, ...args] = argv as [string, ...string[]];
  const run = spawnSync(cmd, args, { encoding: 'utf8' });
  return run.status === 0 ? run.stdout.trim() : '';
}

function querySindriTestAffected(): boolean {
  const query = spawnSync('./sindri', ['query', '--affected', '--allow-empty', SINDRI_TEST], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'inherit'] });
  return query.status !== 0 || query.stdout.split('\n').includes(SINDRI_TEST);
}

function lockPath(): string {
  return process.env.HODDMIMIR_VALIDATE_LOCK || LOCK_FILE;
}

function holderFile(lock: string): string {
  return `${lock}.holder`;
}

function holder(lock: string): string {
  try {
    return readFileSync(holderFile(lock), 'utf8').trim();
  } catch {
    return 'another worktree';
  }
}

function runLocked(args: readonly string[]): number {
  const lock = lockPath();
  const self = [process.execPath, import.meta.path, ...args];
  const locked = lockedCommand(process.platform, lock, self);
  if (locked === null) throw new Error(`no lock tool for ${process.platform}`);
  const probe = probeCommand(process.platform, lock) as [string, ...string[]];
  if (spawnSync(probe[0], probe.slice(1)).status !== 0) {
    console.error(`Waiting for the validation lock (${lock}), held by ${holder(lock)}.`);
  }
  const [cmd, ...rest] = awakeCommand(process.platform, locked) as [string, ...string[]];
  const run = spawnSync(cmd, rest, { stdio: 'inherit', env: { ...process.env, [LOCKED]: '1' } });
  return run.status ?? 1;
}

function runSuite(options: Options): number {
  writeFileSync(holderFile(lockPath()), `${process.cwd()} (pid ${process.pid}, since ${new Date().toISOString()})\n`);
  const arch = process.arch === 'x64' ? 'x64' : 'arm64';
  const results: Result[] = [];
  const affected = process.platform === 'darwin' && !options.all && !options.native && querySindriTestAffected();
  for (const step of validationSteps(options, process.platform, arch, affected)) {
    console.error(`\n==> ${step.name}: ${step.argv.join(' ')}`);
    const start = performance.now();
    const [cmd, ...args] = step.argv as [string, ...string[]];
    const run = spawnSync(cmd, args, { stdio: 'inherit' });
    results.push({ step, status: run.status ?? 1, seconds: (performance.now() - start) / 1000 });
  }
  const head = output(['git', 'rev-parse', '--short', 'HEAD']);
  const dirty = output(['git', 'status', '--porcelain']) !== '';
  const host = `${process.platform}-${process.arch}`;
  console.log(`\n${summary(results, head, host, dirty)}`);
  return results.every((r) => r.status === 0) ? 0 : 1;
}

function main(args: readonly string[]): number {
  const options = parseArgs(args);
  if (process.env[LOCKED] !== '1') return runLocked(args);
  if (options.rebaseCheck && spawnSync('git', ['merge-base', '--is-ancestor', 'origin/main', 'HEAD']).status !== 0) {
    console.error('The branch does not contain origin/main: run `git fetch origin && git rebase origin/main` first (or pass --no-rebase-check).');
    return 1;
  }
  return runSuite(options);
}

if (import.meta.main) process.exit(main(process.argv.slice(2)));
