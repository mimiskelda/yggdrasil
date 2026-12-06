#!/usr/bin/env bun

import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

import { type Policy, archiveCountProblems, checkTarball, loadPolicy, validPackageName, validVersion } from './npm-package-checks.ts';

type Mode = { kind: 'publish' } | { kind: 'record' | 'guarded' | 'verify'; nonce: string };

type Arguments = {
  policy: string;
  name: string;
  version: string | undefined;
  tag: string;
  dryRun: boolean;
  checkNames: string[];
  releaseConfig: string | undefined;
  mode: Mode;
};

type PublishOptions = { policy: Policy; name: string; version: string | undefined; tag: string; dryRun: boolean; names: string[] };

type Lock = { lock: string; fd: number };

export type PrivacyGuard = { nonce: string; repository: string | null; checked: boolean; names: string[]; existing: string[]; checkedAt: number };

export type GuardExpectation = { nonce: string; repository: string | null; names: string[]; dryRun: boolean; now: number };

export const privacyGuardMaxAgeMs = 6 * 60 * 60 * 1000;

const lockWaitMs = 120000;

const queuedLockWaitMs = 20 * 60 * 1000;

const guardFlags = new Map<string, Exclude<Mode['kind'], 'publish'>>([
  ['--privacy-guard-record', 'record'],
  ['--privacy-guard', 'guarded'],
  ['--privacy-guard-verify', 'verify'],
]);

function errorMessage(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
}

function errorCode(error: unknown): unknown {
  return typeof error === 'object' && error !== null && 'code' in error ? error.code : undefined;
}

function command(binary: string, args: string[], timeout = 300000): string {
  const result = spawnSync(binary, args, { encoding: 'utf8', timeout, maxBuffer: 16 * 1024 * 1024 });
  if (result.error) throw new Error(`${binary}: ${result.error.message}`);
  if (result.status !== 0) throw new Error(`${binary} failed: ${(result.stderr || result.stdout || `exit ${result.status}`).trim()}`);
  return result.stdout;
}

function github(endpoint: string, field: string, allowMissing = false): string | null {
  const result = spawnSync('gh', ['api', endpoint, '--jq', field], { encoding: 'utf8', timeout: 30000 });
  if (result.error) throw new Error(`gh: ${result.error.message}`);
  if (result.status !== 0) {
    if (allowMissing && /HTTP 404\b/.test(result.stderr || '')) return null;
    throw new Error(`cannot verify ${endpoint}: ${(result.stderr || result.stdout || `exit ${result.status}`).trim()}`);
  }
  return result.stdout.trim();
}

function parseArgs(argv: readonly string[]): Arguments {
  let policy: string | undefined;
  let releaseConfig: string | undefined;
  let name: string | undefined;
  let version: string | undefined;
  let tag = 'latest';
  let dryRun = false;
  const names: string[] = [];
  const modes: [string, Mode][] = [];
  const args = argv[Symbol.iterator]();
  for (const arg of args) {
    const kind = guardFlags.get(arg);
    if (arg === '--dry-run') dryRun = true;
    else if (kind) {
      const nonce = args.next().value;
      if (!nonce) throw new Error(`missing value for ${arg}`);
      if (!validNonce(nonce)) throw new Error(`invalid ${arg} nonce: expected 8 to 128 letters, digits or dashes, starting with a letter or digit`);
      modes.push([arg, { kind, nonce }]);
    } else if (['--policy', '--release-config', '--name', '--version', '--tag', '--check-name'].includes(arg)) {
      const value = args.next().value;
      if (!value) throw new Error(`missing value for ${arg}`);
      if (arg === '--policy') policy = value;
      else if (arg === '--release-config') releaseConfig = value;
      else if (arg === '--name') name = value;
      else if (arg === '--version') version = value;
      else if (arg === '--tag') tag = value;
      else names.push(value);
    } else throw new Error(`unknown argument ${arg}`);
  }
  if (modes.length > 1) throw new Error(`${modes.map(([flag]) => flag).join(' and ')} are mutually exclusive`);
  if (!policy) throw new Error('missing required --policy');
  if (!name) throw new Error('missing required --name');
  if (version && !validVersion(version)) throw new Error(`invalid version: ${version}`);
  if (!tag || /\s/.test(tag) || validVersion(tag)) throw new Error(`invalid npm tag: ${tag}`);
  return { policy, name, version, tag, dryRun, checkNames: names, releaseConfig, mode: modes[0]?.[1] ?? { kind: 'publish' } };
}

export function validNonce(nonce: string): boolean {
  return /^[A-Za-z0-9][A-Za-z0-9-]{7,127}$/.test(nonce);
}

function stringList(value: unknown): value is string[] {
  return Array.isArray(value) && value.every((each) => typeof each === 'string');
}

export function parsePrivacyGuard(text: string): PrivacyGuard {
  let value: unknown;
  try {
    value = JSON.parse(text);
  } catch (error) {
    throw new Error(`unreadable record: ${errorMessage(error)}`, { cause: error });
  }
  if (typeof value !== 'object' || value === null) throw new Error('unreadable record: not an object');
  const record = value as Record<string, unknown>;
  const { nonce, repository, checked, names, existing, checkedAt } = record;
  if (typeof nonce !== 'string' || !validNonce(nonce)) throw new Error('unreadable record: invalid nonce');
  if (repository !== null && typeof repository !== 'string') throw new Error('unreadable record: invalid repository');
  if (typeof checked !== 'boolean') throw new Error('unreadable record: invalid checked');
  if (!stringList(names) || !stringList(existing)) throw new Error('unreadable record: invalid package names');
  if (typeof checkedAt !== 'number' || !Number.isFinite(checkedAt)) throw new Error('unreadable record: invalid checkedAt');
  return { nonce, repository, checked, names, existing, checkedAt };
}

export function privacyGuardProblem(guard: PrivacyGuard, expected: GuardExpectation): string | undefined {
  if (guard.nonce !== expected.nonce) return 'nonce does not match';
  if (guard.repository !== expected.repository) return `recorded for repository ${guard.repository ?? '(none)'}, not ${expected.repository ?? '(none)'}`;
  if (!expected.dryRun && (!guard.checked || guard.repository === null)) return 'the record holds no privacy check, so it cannot authorize an upload';
  const unchecked = expected.names.filter((name) => !guard.names.includes(name));
  if (unchecked.length > 0) return `${unchecked.join(', ')} ${unchecked.length === 1 ? 'was' : 'were'} not checked`;
  if (guard.checkedAt > expected.now) return 'checkedAt is in the future';
  if (expected.now - guard.checkedAt > privacyGuardMaxAgeMs) return 'record is older than 6 hours';
  return undefined;
}

export function formatDuration(ms: number): string {
  return `${(ms / 1000).toFixed(1)}s`;
}

export function releaseConfigNames(configPath: string, scope: string): string[] {
  const config = JSON.parse(fs.readFileSync(configPath, 'utf8')) as { packages?: Record<string, { 'release-type'?: unknown }> };
  const base = path.dirname(configPath);
  const names: string[] = [];
  for (const [dir, entry] of Object.entries(config.packages ?? {})) {
    if (entry['release-type'] !== 'node') continue;
    const manifest = path.join(base, dir, 'package.json');
    if (!fs.existsSync(manifest)) continue;
    const { name } = JSON.parse(fs.readFileSync(manifest, 'utf8')) as { name?: unknown };
    if (typeof name === 'string' && name.startsWith(scope)) names.push(name);
  }
  return names;
}

async function resolveOptions(args: Arguments): Promise<PublishOptions> {
  const policy = await loadPolicy(args.policy);
  const fromConfig = args.releaseConfig ? releaseConfigNames(args.releaseConfig, policy.scope) : [];
  const names = [...new Set([args.name, ...args.checkNames, ...fromConfig])];
  for (const each of names) {
    if (!validPackageName(each, policy.scope)) throw new Error(`invalid package name for scope ${policy.scope}: ${each}`);
  }
  return { policy, name: args.name, version: args.version, tag: args.tag, dryRun: args.dryRun, names };
}

function organization(scope: string): string {
  return scope.slice(1, -1);
}

export function npmrc({ scope, registry }: Policy): string {
  const url = new URL(registry);
  const hostPath = `${url.host}${url.pathname.replace(/\/+$/, '')}`;
  return `${scope.slice(0, -1)}:registry=${registry}\n//${hostPath}/:_authToken=\${NODE_AUTH_TOKEN}\n`;
}

function sleep(ms: number): void {
  Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);
}

function acquireLock(dir: string, waitMs: number): Lock {
  fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
  const lock = path.join(dir, 'publish.lock');
  const deadline = Date.now() + waitMs;
  for (;;) {
    try {
      const fd = fs.openSync(lock, 'wx', 0o600);
      fs.writeFileSync(fd, `${process.pid}\n`);
      return { lock, fd };
    } catch (error) {
      if (errorCode(error) !== 'EEXIST') throw error;
      if (Date.now() >= deadline) throw new Error(`publish lock held: ${lock}; investigate before removing a stale lock`, { cause: error });
      sleep(250);
    }
  }
}

function removeLock(lock: string): void {
  try {
    fs.unlinkSync(lock);
  } catch (error) {
    if (errorCode(error) !== 'ENOENT') throw error;
  }
}

function releaseLock({ lock, fd }: Lock): void {
  try {
    fs.closeSync(fd);
  } finally {
    removeLock(lock);
  }
}

function findTarballs(dir: string): string[] {
  return fs.readdirSync(dir, { withFileTypes: true }).flatMap((entry) => {
    const file = path.join(dir, entry.name);
    return entry.isDirectory() ? findTarballs(file) : entry.isFile() && file.endsWith('.tgz') ? [file] : [];
  });
}

function packageVisibility(scope: string, name: string): string | null {
  return github(`orgs/${organization(scope)}/packages/npm/${name.slice(scope.length)}`, '.visibility', true);
}

function checkPrivacy(opts: PublishOptions): string[] {
  const org = organization(opts.policy.scope);
  const repo = process.env.GITHUB_REPOSITORY;
  if (!repo || !repo.startsWith(`${org}/`) || !/^[A-Za-z0-9_.-]+$/.test(repo.slice(org.length + 1)))
    throw new Error(`GITHUB_REPOSITORY must identify a private ${org} repository`);
  if (github(`repos/${repo}`, '.private') !== 'true') throw new Error(`repository ${repo} is not private`);
  const existing: string[] = [];
  for (const name of opts.names) {
    const visibility = packageVisibility(opts.policy.scope, name);
    if (visibility !== null && visibility !== 'private') throw new Error(`package ${name} is ${visibility}, not private`);
    if (visibility === 'private') existing.push(name);
  }
  return existing;
}

function privacyChecks(opts: PublishOptions): string[] | undefined {
  if (opts.dryRun && !process.env.GITHUB_REPOSITORY) {
    console.log('Dry run: repository privacy checks skipped because GITHUB_REPOSITORY is unset.');
    return undefined;
  }
  return checkPrivacy(opts);
}

function verifyPublished(opts: PublishOptions, siblings: boolean): void {
  const name = opts.name;
  for (let attempt = 0; attempt < 15; attempt++) {
    const visibility = packageVisibility(opts.policy.scope, name);
    if (visibility === 'private') {
      if (!siblings) return;
      for (const sibling of opts.names) {
        if (sibling === name) continue;
        const siblingVisibility = packageVisibility(opts.policy.scope, sibling);
        if (siblingVisibility !== null && siblingVisibility !== 'private') {
          throw new Error(`package ${sibling} is ${siblingVisibility}, not private`);
        }
      }
      return;
    }
    if (visibility !== null) throw new Error(`package ${name} is ${visibility}, not private`);
    if (attempt < 14) sleep(10000);
  }
  throw new Error(`cannot confirm ${name} is private after upload`);
}

function elapsed(action: () => void): number {
  const start = performance.now();
  action();
  return performance.now() - start;
}

function prepareTarball(opts: PublishOptions): { tarball: string; version: string } {
  const files = findTarballs('.');
  const count = archiveCountProblems(files);
  if (count.length) throw new Error(count[0]);
  let tarball = `./${files[0]}`;
  const pkg = checkTarball(tarball, opts.name, opts.policy);
  if (opts.version && opts.version !== pkg.version) {
    const stage = fs.mkdtempSync('.npm-publish-stage-');
    try {
      command('tar', ['-xzf', tarball, '-C', stage]);
      const pkgPath = path.join(stage, 'package', 'package.json');
      pkg.version = opts.version;
      fs.writeFileSync(pkgPath, `${JSON.stringify(pkg, null, 2)}\n`);
      tarball = './npm-publish-versioned.tgz';
      command('tar', ['-czf', tarball, '-C', stage, 'package']);
    } finally {
      fs.rmSync(stage, { recursive: true, force: true });
    }
  }
  return { tarball, version: pkg.version };
}

function upload(opts: PublishOptions, tarball: string): void {
  if (!opts.dryRun && !process.env.NODE_AUTH_TOKEN) throw new Error('NODE_AUTH_TOKEN is required to publish');
  fs.writeFileSync('.npmrc', npmrc(opts.policy), { mode: 0o600 });
  if (!fs.existsSync('package.json')) fs.writeFileSync('package.json', '{ "name": "npm-publish-stage", "private": true }\n');
  if (!opts.dryRun || process.env.NODE_AUTH_TOKEN) {
    const args = ['publish', tarball, '--registry', opts.policy.registry, '--access', 'restricted', '--tag', opts.tag];
    if (opts.dryRun) args.push('--dry-run');
    command('bun', args);
  }
}

function publish(opts: PublishOptions, check: () => void, siblings: boolean): void {
  const start = performance.now();
  const { tarball, version } = prepareTarball(opts);
  const checks = elapsed(check);
  const uploaded = elapsed(() => upload(opts, tarball));
  const verified = opts.dryRun ? 0 : elapsed(() => verifyPublished(opts, siblings));
  const total = performance.now() - start;
  console.log(
    `${opts.dryRun ? 'Dry run validated' : 'Published privately'}: ${opts.name}@${version} (${opts.tag}) in ${formatDuration(total)} (checks ${formatDuration(checks)}, upload ${formatDuration(uploaded)}, verify ${formatDuration(verified)})`,
  );
}

function markerPath(dir: string): string {
  return path.join(dir, 'aborted.json');
}

function guardPath(dir: string): string {
  return path.join(dir, 'privacy-guard.json');
}

function refuseIfAborted(dir: string, dryRun: boolean): void {
  const marker = markerPath(dir);
  if (!dryRun && fs.existsSync(marker)) throw new Error(`a previous publication failed; investigate and remove ${marker} before retrying`);
}

function writeMarker(dir: string, error: unknown): void {
  try {
    fs.writeFileSync(markerPath(dir), JSON.stringify({ reason: errorMessage(error) }) + '\n', { mode: 0o600, flag: 'wx' });
  } catch (writeError) {
    if (errorCode(writeError) !== 'EEXIST') throw writeError;
  }
}

function withLock<T>(dir: string, waitMs: number, action: () => T): T {
  const held = acquireLock(dir, waitMs);
  try {
    return action();
  } finally {
    releaseLock(held);
  }
}

function failClosed<T>(dir: string, dryRun: boolean, action: () => T): T {
  try {
    return action();
  } catch (error) {
    if (!dryRun) writeMarker(dir, error);
    throw error;
  }
}

function readPrivacyGuard(dir: string, nonce: string): PrivacyGuard {
  const file = guardPath(dir);
  const fail = (problem: string): Error => new Error(`privacy guard ${file}: ${problem}; run --privacy-guard-record first`);
  let text: string;
  try {
    text = fs.readFileSync(file, 'utf8');
  } catch (error) {
    if (errorCode(error) === 'ENOENT') throw fail('missing');
    throw fail(errorMessage(error));
  }
  let guard: PrivacyGuard;
  try {
    guard = parsePrivacyGuard(text);
  } catch (error) {
    throw fail(errorMessage(error));
  }
  if (guard.nonce !== nonce) throw fail('nonce does not match');
  return guard;
}

function validPrivacyGuard(dir: string, expected: GuardExpectation): PrivacyGuard {
  const guard = readPrivacyGuard(dir, expected.nonce);
  const problem = privacyGuardProblem(guard, expected);
  if (problem) throw new Error(`privacy guard ${guardPath(dir)}: ${problem}; run --privacy-guard-record first`);
  return guard;
}

function writePrivacyGuard(dir: string, guard: PrivacyGuard): void {
  const file = guardPath(dir);
  const staged = `${file}.${process.pid}.tmp`;
  fs.writeFileSync(staged, `${JSON.stringify(guard)}\n`, { mode: 0o600 });
  fs.renameSync(staged, file);
}

function repositoryLabel(): string {
  return process.env.GITHUB_REPOSITORY ?? '(unchecked: GITHUB_REPOSITORY unset)';
}

function runPublish(opts: PublishOptions, dir: string): void {
  withLock(dir, lockWaitMs, () => {
    refuseIfAborted(dir, opts.dryRun);
    failClosed(dir, opts.dryRun, () => publish(opts, () => privacyChecks(opts), true));
  });
}

function runGuarded(opts: PublishOptions, dir: string, nonce: string): void {
  let held: Lock | undefined = acquireLock(dir, queuedLockWaitMs);
  try {
    refuseIfAborted(dir, opts.dryRun);
    const guard = validPrivacyGuard(dir, { nonce, repository: process.env.GITHUB_REPOSITORY ?? null, names: opts.names, dryRun: opts.dryRun, now: Date.now() });
    if (guard.existing.includes(opts.name)) {
      releaseLock(held);
      held = undefined;
    }
    try {
      publish(opts, () => refuseIfAborted(dir, opts.dryRun), false);
    } catch (error) {
      if (!opts.dryRun) {
        if (held) writeMarker(dir, error);
        else {
          try {
            withLock(dir, queuedLockWaitMs, () => writeMarker(dir, error));
          } catch {
            writeMarker(dir, error);
          }
        }
      }
      throw error;
    }
  } finally {
    if (held) releaseLock(held);
  }
}

function runRecord(opts: PublishOptions, dir: string, nonce: string): void {
  const start = performance.now();
  const existing = withLock(dir, lockWaitMs, () => {
    refuseIfAborted(dir, opts.dryRun);
    fs.rmSync(guardPath(dir), { force: true });
    const checkedAt = Date.now();
    const found = failClosed(dir, opts.dryRun, () => privacyChecks(opts));
    writePrivacyGuard(dir, {
      nonce,
      repository: process.env.GITHUB_REPOSITORY ?? null,
      checked: found !== undefined,
      names: opts.names,
      existing: found ?? [],
      checkedAt,
    });
    return found ?? [];
  });
  console.log(
    `Privacy guard recorded: ${opts.names.length} packages private or absent (${existing.length} existing) in ${repositoryLabel()} in ${formatDuration(performance.now() - start)}`,
  );
}

function runVerify(opts: PublishOptions, dir: string, nonce: string): void {
  const start = performance.now();
  const names = withLock(dir, queuedLockWaitMs, () => {
    const guard = readPrivacyGuard(dir, nonce);
    const repository = process.env.GITHUB_REPOSITORY ?? null;
    if (guard.repository !== repository)
      throw new Error(
        `privacy guard ${guardPath(dir)}: recorded for ${guard.repository ?? 'no repository'}, not ${repository ?? 'an unset GITHUB_REPOSITORY'}`,
      );
    const checked = { ...opts, names: [...new Set([...opts.names, ...guard.names])] };
    try {
      failClosed(dir, opts.dryRun, () => privacyChecks(checked));
    } finally {
      fs.rmSync(guardPath(dir), { force: true });
    }
    return checked.names;
  });
  console.log(`Privacy guard verified: ${names.length} packages private or absent in ${repositoryLabel()} in ${formatDuration(performance.now() - start)}`);
}

if (import.meta.main) {
  try {
    const args = parseArgs(process.argv.slice(2));
    const opts = await resolveOptions(args);
    const dir = process.env.NPM_PUBLISH_LOCK_DIR || path.join(os.homedir(), '.cache', 'sindri-npm-publish');
    const { mode } = args;
    if (mode.kind === 'publish') runPublish(opts, dir);
    else if (mode.kind === 'guarded') runGuarded(opts, dir, mode.nonce);
    else if (mode.kind === 'record') runRecord(opts, dir, mode.nonce);
    else runVerify(opts, dir, mode.nonce);
  } catch (error) {
    console.error(`npm publish: ${errorMessage(error)}`);
    process.exitCode = 1;
  }
}
