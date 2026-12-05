#!/usr/bin/env bun

import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

import { type Policy, archiveCountProblems, checkTarball, loadPolicy, validPackageName, validVersion } from './npm-package-checks.ts';

type Arguments = {
  policy: string;
  name: string;
  version: string | undefined;
  tag: string;
  dryRun: boolean;
  checkNames: string[];
  releaseConfig: string | undefined;
};

type PublishOptions = { policy: Policy; name: string; version: string | undefined; tag: string; dryRun: boolean; names: string[] };

type Lock = { lock: string; fd: number };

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
  const args = argv[Symbol.iterator]();
  for (const arg of args) {
    if (arg === '--dry-run') dryRun = true;
    else if (['--policy', '--release-config', '--name', '--version', '--tag', '--check-name'].includes(arg)) {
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
  if (!policy) throw new Error('missing required --policy');
  if (!name) throw new Error('missing required --name');
  if (version && !validVersion(version)) throw new Error(`invalid version: ${version}`);
  if (!tag || /\s/.test(tag) || validVersion(tag)) throw new Error(`invalid npm tag: ${tag}`);
  return { policy, name, version, tag, dryRun, checkNames: names, releaseConfig };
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

function acquireLock(dir: string): Lock {
  fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
  const lock = path.join(dir, 'publish.lock');
  const deadline = Date.now() + 120000;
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

function checkPrivacy(opts: PublishOptions): void {
  const org = organization(opts.policy.scope);
  const repo = process.env.GITHUB_REPOSITORY;
  if (!repo || !repo.startsWith(`${org}/`) || !/^[A-Za-z0-9_.-]+$/.test(repo.slice(org.length + 1)))
    throw new Error(`GITHUB_REPOSITORY must identify a private ${org} repository`);
  if (github(`repos/${repo}`, '.private') !== 'true') throw new Error(`repository ${repo} is not private`);
  for (const name of opts.names) {
    const visibility = packageVisibility(opts.policy.scope, name);
    if (visibility !== null && visibility !== 'private') throw new Error(`package ${name} is ${visibility}, not private`);
  }
}

function verifyPublished(opts: PublishOptions): void {
  const name = opts.name;
  for (let attempt = 0; attempt < 15; attempt++) {
    const visibility = packageVisibility(opts.policy.scope, name);
    if (visibility === 'private') {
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

function publish(opts: PublishOptions): void {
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
  if (opts.dryRun && !process.env.GITHUB_REPOSITORY) {
    console.log('Dry run: repository privacy checks skipped because GITHUB_REPOSITORY is unset.');
  } else {
    checkPrivacy(opts);
  }
  if (!opts.dryRun && !process.env.NODE_AUTH_TOKEN) throw new Error('NODE_AUTH_TOKEN is required to publish');
  fs.writeFileSync('.npmrc', npmrc(opts.policy), { mode: 0o600 });
  if (!fs.existsSync('package.json')) fs.writeFileSync('package.json', '{ "name": "npm-publish-stage", "private": true }\n');
  if (!opts.dryRun || process.env.NODE_AUTH_TOKEN) {
    const args = ['publish', tarball, '--registry', opts.policy.registry, '--access', 'restricted', '--tag', opts.tag];
    if (opts.dryRun) args.push('--dry-run');
    command('bun', args);
  }
  if (!opts.dryRun) verifyPublished(opts);
  console.log(`${opts.dryRun ? 'Dry run validated' : 'Published privately'}: ${opts.name}@${pkg.version} (${opts.tag})`);
}

if (import.meta.main) {
  let held: Lock | undefined;
  try {
    const opts = await resolveOptions(parseArgs(process.argv.slice(2)));
    const dir = process.env.NPM_PUBLISH_LOCK_DIR || path.join(os.homedir(), '.cache', 'sindri-npm-publish');
    held = acquireLock(dir);
    const marker = path.join(dir, 'aborted.json');
    if (!opts.dryRun && fs.existsSync(marker)) throw new Error(`a previous publication failed; investigate and remove ${marker} before retrying`);
    try {
      publish(opts);
    } catch (error) {
      if (!opts.dryRun) fs.writeFileSync(marker, JSON.stringify({ reason: errorMessage(error) }) + '\n', { mode: 0o600 });
      throw error;
    }
  } catch (error) {
    console.error(`npm publish: ${errorMessage(error)}`);
    process.exitCode = 1;
  } finally {
    if (held) releaseLock(held);
  }
}
