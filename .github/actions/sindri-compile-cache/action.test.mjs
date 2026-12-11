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

test('a Debug launcher gets its own key and compiled binary, and the ReleaseFast key stays as it was', (t) => {
  const debug = runLauncherPhase(t, { SINDRI_LAUNCHER_OPTIMIZE: 'Debug' });
  assert.equal(debug.result.status, 0, debug.result.stderr);
  assert.match(debug.output, /^key=sindri-launcher-debug-Linux-X64-abc123$/m);
  assert.match(debug.env, /^SINDRI_COMPILE_CACHE_LAUNCHER_BINARY=sindri-compiled-debug$/m);
  const release = runLauncherPhase(t, { SINDRI_LAUNCHER_OPTIMIZE: 'ReleaseFast' });
  assert.match(release.output, /^key=sindri-launcher-Linux-X64-abc123$/m);
  assert.match(release.env, /^SINDRI_COMPILE_CACHE_LAUNCHER_BINARY=sindri-compiled$/m);
});

test('an unknown launcher mode fails the launcher phase', (t) => {
  const { result } = runLauncherPhase(t, { SINDRI_LAUNCHER_OPTIMIZE: 'ReleaseSmall' });
  assert.notEqual(result.status, 0);
  assert.match(result.stdout, /SINDRI_LAUNCHER_OPTIMIZE must be ReleaseFast or Debug/);
});

function runSavePhase(t, { binaries = [], binary, launcherHit, zigHit, zigWrites, ref = 'refs/heads/main' }) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'sindri-compile-cache-save-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const entry = path.join(dir, 'launcher', 'abc123-linux-x64');
  fs.mkdirSync(entry, { recursive: true });
  for (const name of binaries) fs.writeFileSync(path.join(entry, name), '');
  const old = new Date(Date.now() - 3_600_000);
  const zigCache = path.join(dir, 'apps/sindri/.zig-cache');
  fs.mkdirSync(zigCache, { recursive: true });
  fs.writeFileSync(path.join(zigCache, 'restored'), '');
  fs.utimesSync(path.join(zigCache, 'restored'), old, old);
  fs.utimesSync(zigCache, old, old);
  const marker = path.join(dir, 'marker');
  fs.writeFileSync(marker, '');
  fs.utimesSync(marker, new Date(Date.now() - 60_000), new Date(Date.now() - 60_000));
  if (zigWrites) fs.writeFileSync(path.join(zigCache, 'compiled'), '');
  const output = path.join(dir, 'output');
  fs.writeFileSync(output, '');
  const env = {
    PATH: process.env.PATH,
    GITHUB_OUTPUT: output,
    GITHUB_REF: ref,
    SINDRI_COMPILE_CACHE_LAUNCHER_ENTRY: path.join(dir, 'launcher', 'abc123-*'),
    SINDRI_COMPILE_CACHE_LAUNCHER_HIT: String(launcherHit),
    ...(binary ? { SINDRI_COMPILE_CACHE_LAUNCHER_BINARY: binary } : {}),
    ...(zigHit === undefined ? {} : { SINDRI_COMPILE_CACHE_ZIG_HIT: String(zigHit), SINDRI_COMPILE_CACHE_ZIG_MARKER: marker }),
  };
  const result = spawnSync('bash', ['-c', step('compiled').run], { cwd: dir, env, encoding: 'utf8' });
  assert.equal(result.status, 0, result.stderr);
  const out = fs.readFileSync(output, 'utf8');
  return { launcher: out.match(/^launcher=(.*)$/m)[1], zig: out.match(/^zig=(.*)$/m)[1] };
}

test('the binary is saved only when this job compiled it, not when it was restored', (t) => {
  assert.equal(runSavePhase(t, { binaries: ['sindri-compiled'], launcherHit: false }).launcher, 'true');
  assert.equal(runSavePhase(t, { binaries: ['sindri-compiled'], launcherHit: true }).launcher, 'false');
  assert.equal(runSavePhase(t, { binaries: ['sindri-prebuilt'], launcherHit: false }).launcher, 'false');
});

test("a Debug job saves its compiled Debug binary, and only that mode's binary counts", (t) => {
  const debug = { binary: 'sindri-compiled-debug', launcherHit: false };
  assert.equal(runSavePhase(t, { ...debug, binaries: ['sindri-compiled-debug'] }).launcher, 'true');
  assert.equal(runSavePhase(t, { ...debug, binaries: ['sindri-compiled'] }).launcher, 'false');
  assert.equal(runSavePhase(t, { binary: 'sindri-compiled', launcherHit: false, binaries: ['sindri-compiled-debug'] }).launcher, 'false');
});

test('the Zig caches are saved only when a build in apps/sindri wrote to them after a restore that missed the exact key', (t) => {
  assert.equal(runSavePhase(t, { launcherHit: true, zigHit: false, zigWrites: true }).zig, 'true');
  assert.equal(runSavePhase(t, { launcherHit: true, zigHit: false, zigWrites: false }).zig, 'false');
  assert.equal(runSavePhase(t, { launcherHit: false, binaries: ['sindri-compiled'], zigHit: true, zigWrites: true }).zig, 'false');
  assert.equal(runSavePhase(t, { launcherHit: false, binaries: ['sindri-compiled'], zigWrites: true }).zig, 'false');
});

test('only main saves the Zig caches, so branches read its entries instead of evicting them; branches still save their binary', (t) => {
  const branch = { ref: 'refs/heads/some/fix', launcherHit: false, binaries: ['sindri-compiled'], zigHit: false, zigWrites: true };
  assert.deepEqual(runSavePhase(t, branch), { launcher: 'true', zig: 'false' });
  assert.deepEqual(runSavePhase(t, { ...branch, ref: 'refs/heads/main' }), { launcher: 'true', zig: 'true' });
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

function runCpuStep(t, cpuinfo) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'sindri-compile-cache-cpu-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const info = path.join(dir, 'cpuinfo');
  fs.writeFileSync(info, cpuinfo);
  const output = path.join(dir, 'output');
  fs.writeFileSync(output, '');
  const result = spawnSync('bash', ['-c', step('cpu').run.replaceAll('/proc/cpuinfo', info)], {
    cwd: dir,
    env: { PATH: process.env.PATH, GITHUB_OUTPUT: output },
    encoding: 'utf8',
  });
  assert.equal(result.status, 0, result.stderr);
  const out = fs.readFileSync(output, 'utf8');
  return { known: out.match(/^known=(.*)$/m)[1], id: out.match(/^id=(.*)$/m)?.[1], stdout: result.stdout };
}

const arm64Cpuinfo = (part) =>
  [0, 1]
    .map(
      (n) =>
        `processor\t: ${n}\nBogoMIPS\t: 2000.00\nFeatures\t: fp asimd\nCPU implementer\t: 0x41\nCPU architecture: 8\nCPU variant\t: 0x0\nCPU part\t: ${part}\nCPU revision\t: 0\n`,
    )
    .join('\n');

test('arm64 runners, whose cpuinfo has no model name, get a Zig cache id per CPU part', (t) => {
  const n2 = runCpuStep(t, arm64Cpuinfo('0xd49'));
  const n1 = runCpuStep(t, arm64Cpuinfo('0xd0c'));
  assert.notEqual(n2.id, n1.id);
  assert.match(n2.stdout, /CPU part : 0xd49/);
  assert.equal(runCpuStep(t, arm64Cpuinfo('0xd49')).id, n2.id);
});

test('a cpuinfo without any CPU model restores and saves no Zig cache', (t) => {
  const unknown = runCpuStep(t, 'processor\t: 0\n');
  assert.equal(unknown.known, 'false');
  assert.equal(unknown.id, undefined);
  assert.match(unknown.stdout, /no CPU model/);
});
