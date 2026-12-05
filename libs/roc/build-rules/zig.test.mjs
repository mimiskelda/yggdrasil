import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { ruleLines } from './rule-script.mjs';

const script = (file, name) => ruleLines(file, name).join('\n');
const TEST_ACTION = script('platform/Zig.roc', 'test_action_lines');
const CACHE_ACTION = script('platform/Zig.roc', 'cache_action_lines');
const TEST_RUN = script('platform/Zig.roc', 'test_run_lines');
const COMPILE = script('zig_compile.roc', 'compile_lines');

function setup(t, { exitCode = 0 } = {}) {
  const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'zig-test-test-')));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const bin = path.join(root, 'bin');
  fs.mkdirSync(bin);
  fs.writeFileSync(
    path.join(bin, 'zig'),
    [
      '#!/bin/sh',
      'if [ "$*" = "build --fetch" ]; then echo "fetched in $PWD"; exit 0; fi',
      'echo "cwd=$PWD"',
      'echo "home=${HOME:-}"',
      'echo "zig_cache=${ZIG_GLOBAL_CACHE_DIR:-}"',
      'if [ -n "${ZIG_GLOBAL_CACHE_DIR:-}" ]; then ls "$ZIG_GLOBAL_CACHE_DIR" | sed "s/^/cached=/"; touch "$ZIG_GLOBAL_CACHE_DIR/built"; mkdir -p "$ZIG_GLOBAL_CACHE_DIR/tmp"; touch "$ZIG_GLOBAL_CACHE_DIR/tmp/scratch"; fi',
      'prev=',
      'for a; do',
      '  echo "arg=$a"',
      '  if [ "$prev" = --prefix ]; then mkdir -p "$a/bin"; echo "built by zig" > "$a/bin/sindri"; fi',
      '  prev="$a"',
      'done',
      `exit ${exitCode}`,
      '',
    ].join('\n'),
    { mode: 0o755 },
  );
  const wasmtime = path.join(root, 'toolchains', 'wasmtime');
  fs.mkdirSync(wasmtime, { recursive: true });
  const exec = path.join(root, 'exec');
  const ws = path.join(root, 'ws');
  fs.mkdirSync(path.join(exec, 'apps', 'app'), { recursive: true });
  fs.mkdirSync(path.join(ws, 'apps', 'app'), { recursive: true });
  const seed = path.join(root, 'seed');
  fs.mkdirSync(path.join(seed, 'o'), { recursive: true });
  fs.writeFileSync(path.join(seed, 'o', 'compiler_rt.a'), 'object');
  fs.mkdirSync(path.join(exec, 'libs/zig/curl'), { recursive: true });
  assert.equal(spawnSync('tar', ['-cJf', path.join(exec, 'libs/zig/curl/zig-cache.tar.xz'), '-C', seed, '.']).status, 0);
  const run = (body, args = [], { cwd = exec, env = {} } = {}) =>
    spawnSync('/bin/sh', ['-c', body, '--', ...args], {
      cwd,
      env: Object.fromEntries(
        Object.entries({ PATH: `${bin}:/usr/bin:/bin`, SINDRI_TOOLCHAIN_WASMTIME: wasmtime, SINDRI_WORKSPACE_ROOT: ws, ...env }).filter(
          ([, v]) => v !== undefined,
        ),
      ),
      encoding: 'utf8',
    });
  return { root, exec, ws, wasmtime, run };
}

test('the action unpacks the seed and runs the tests in the package with fresh caches, its output on its own streams', (t) => {
  const { exec, wasmtime, run } = setup(t);
  const result = run(TEST_ACTION);
  assert.equal(result.status, 0, result.stderr);
  assert.equal(result.stderr, '');
  assert.deepEqual(result.stdout.trim().split('\n'), [
    `fetched in ${exec}/apps/app`,
    `cwd=${exec}/apps/app`,
    `home=${exec}/.sindri-home`,
    `zig_cache=${exec}/.sindri-zig-cache`,
    'cached=o',
    'arg=build',
    'arg=test',
    'arg=--summary',
    'arg=all',
    'arg=-Drust-ffi=../../dist/libffi.a',
    'arg=-Dcurl-prebuilt=../../libs/zig/curl/c-libs',
    `arg=-Dwasmtime-prefix=${wasmtime}`,
  ]);
  assert.deepEqual(fs.readdirSync(path.join(exec, 'apps/app')), [], 'the action writes no log');
});

test('a failing action exits with zig build status, its whole output on its streams', (t) => {
  const { run } = setup(t, { exitCode: 3 });
  const result = run(TEST_ACTION);
  assert.equal(result.status, 3);
  assert.match(result.stdout, /^arg=build$/m);
  assert.match(result.stdout, /^arg=-Dwasmtime-prefix=/m);
});

test('the cache action writes its Zig cache, seed included and temporary files left out', (t) => {
  const { exec, run } = setup(t);
  const result = run(CACHE_ACTION);
  assert.equal(result.status, 0, result.stderr);
  assert.match(result.stdout, /^cached=o$/m);

  const listing = spawnSync('tar', ['-tJf', path.join(exec, 'apps/app/zig-cache.tar.xz')], { encoding: 'utf8' });
  assert.equal(listing.status, 0, listing.stderr);
  const entries = listing.stdout.split('\n').map((e) => e.replace(/^\.\//, '').replace(/\/$/, ''));
  assert.ok(entries.includes('o/compiler_rt.a'), listing.stdout);
  assert.ok(entries.includes('built'), listing.stdout);
  assert.ok(!entries.some((e) => e === 'tmp' || e.startsWith('tmp/')), listing.stdout);
});

test('a failing cache action writes no archive', (t) => {
  const { exec, run } = setup(t, { exitCode: 1 });
  const result = run(CACHE_ACTION);
  assert.equal(result.status, 1);
  assert.ok(!fs.existsSync(path.join(exec, 'apps/app/zig-cache.tar.xz')));
});

test('the action resolves toolchain paths relative to the exec root, as a remote worker gives them', (t) => {
  const { root, exec, run } = setup(t);
  fs.mkdirSync(path.join(exec, '_toolchains'), { recursive: true });
  fs.symlinkSync(path.join(root, 'bin'), path.join(exec, '_toolchains', 'zig'));
  fs.mkdirSync(path.join(exec, '_toolchains', 'wasmtime'));
  const result = run(TEST_ACTION, [], {
    env: { PATH: '_toolchains/zig:/usr/bin:/bin', SINDRI_TOOLCHAIN_WASMTIME: '_toolchains/wasmtime' },
  });
  assert.equal(result.status, 0, result.stderr);
  assert.match(result.stdout, new RegExp(`^arg=-Dwasmtime-prefix=${exec}/_toolchains/wasmtime$`, 'm'));
});

test('the run step does nothing without arguments and re-runs the tests in the workspace with them, without install prefixes', (t) => {
  const { ws, wasmtime, run } = setup(t);
  const step = fs.mkdtempSync(path.join(os.tmpdir(), 'zig-run-step-'));
  t.after(() => fs.rmSync(step, { recursive: true, force: true }));

  const replay = run(TEST_RUN, [], { cwd: step });
  assert.equal(replay.status, 0, replay.stderr);
  assert.equal(replay.stdout, '');

  const rerun = run(TEST_RUN, ['-Dtest-filter=Sandbox'], { cwd: step });
  assert.equal(rerun.status, 0, rerun.stderr);
  const lines = rerun.stdout.trim().split('\n');
  assert.equal(lines[0], `cwd=${ws}/apps/app`, 'only actions fetch first');
  assert.deepEqual(
    lines.filter((l) => l.startsWith('arg=')),
    [
      'arg=build',
      'arg=test',
      'arg=--summary',
      'arg=all',
      'arg=-Drust-ffi=../../dist/libffi.a',
      `arg=-Dwasmtime-prefix=${wasmtime}`,
      'arg=-Dtest-filter=Sandbox',
    ],
  );
});

test('a toolchain that is not mounted fails before running zig', (t) => {
  const { ws, run } = setup(t);
  const result = run(TEST_RUN, ['-Dtest-filter=x'], { cwd: ws, env: { SINDRI_TOOLCHAIN_WASMTIME: undefined } });
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /SINDRI_TOOLCHAIN_WASMTIME/);
  assert.doesNotMatch(result.stdout, /cwd=/);
});

test('zig_compile installs to a temporary prefix and replaces the output with its binary, mode 755', (t) => {
  const { ws, run } = setup(t);
  fs.mkdirSync(path.join(ws, 'apps/sindri'), { recursive: true });
  fs.mkdirSync(path.join(ws, 'dist'));
  fs.writeFileSync(path.join(ws, 'dist/sindri'), 'old', { mode: 0o444 });
  const result = run(COMPILE, ['-Dcpu=baseline'], { cwd: ws });
  assert.equal(result.status, 0, result.stderr);
  assert.match(result.stdout, new RegExp(`^cwd=${ws}/apps/sindri$`, 'm'));
  const args = result.stdout.split('\n').filter((l) => l.startsWith('arg='));
  assert.deepEqual([args[0], args[1], args[2], args[4]], ['arg=build', 'arg=-Doptimize=ReleaseFast', 'arg=--prefix', 'arg=-Dcpu=baseline']);
  assert.equal(fs.readFileSync(path.join(ws, 'dist/sindri'), 'utf8'), 'built by zig\n');
  assert.equal(fs.statSync(path.join(ws, 'dist/sindri')).mode & 0o777, 0o755);
  assert.ok(!fs.existsSync(args[3].slice('arg='.length)), 'the temporary prefix is removed');
});

test('a failing zig_compile leaves the output alone', (t) => {
  const { ws, run } = setup(t, { exitCode: 2 });
  fs.mkdirSync(path.join(ws, 'apps/sindri'), { recursive: true });
  const result = run(COMPILE, [], { cwd: ws });
  assert.equal(result.status, 2);
  assert.ok(!fs.existsSync(path.join(ws, 'dist/sindri')));
});
