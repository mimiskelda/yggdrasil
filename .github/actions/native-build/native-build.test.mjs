import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { assetBaseName, buildAsset, resolveProject } from './native-build.mjs';

function repo(t, version = '1.2.3') {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'native-build-test-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  fs.mkdirSync(path.join(dir, 'apps', 'tool'), { recursive: true });
  fs.writeFileSync(path.join(dir, 'apps', 'tool', 'package.json'), JSON.stringify({ name: '@mimiskelda/tool', version }));
  return dir;
}

function fakeQuery(calls = [], assets = { 'apps/tool': 'tool', 'apps/sindri': 'sindri' }) {
  return (selectors) => {
    calls.push(selectors);
    const targets = Object.entries(assets).flatMap(([pkg, names]) =>
      [names].flat().map((assetName, i) => ({
        label: `//${pkg}:release-asset${i ? `-${i}` : ''}`,
        package: pkg,
        rule: 'release_asset',
        attrs: { asset_name: assetName },
      })),
    );
    return { roots: targets.map((target) => target.label), targets };
  };
}

function fakeSindri(root, calls, { write = true } = {}) {
  return (args) => {
    calls.push(args);
    if (!write) return;
    const os = args[args.indexOf('--os') + 1] === 'macos' ? 'darwin' : 'linux';
    const arch = args[args.indexOf('--arch') + 1] === 'aarch64' ? 'arm64' : 'x64';
    const project = args.at(-1).match(/^\/\/apps\/([a-z]+):release-asset$/)[1];
    const dir = path.join(root, 'dist', 'release-assets');
    fs.mkdirSync(dir, { recursive: true });
    fs.writeFileSync(path.join(dir, `${project}-${os}-${arch}`), 'binary');
    fs.writeFileSync(path.join(dir, `${project}-${os}-${arch}.sha256`), `digest  ${project}-${os}-${arch}\n`);
  };
}

test('assetBaseName covers the native runner labels', () => {
  assert.equal(assetBaseName('linux', 'x64', 'tool'), 'tool-linux-x64');
  assert.equal(assetBaseName('darwin', 'arm64', 'tool'), 'tool-darwin-arm64');
  assert.throws(() => assetBaseName('windows', 'x64', 'tool'), /unsupported asset os/);
  assert.throws(() => assetBaseName('linux', 'riscv64', 'tool'), /unsupported asset arch/);
  assert.throws(() => assetBaseName('toString', 'x64', 'tool'), /unsupported asset os/);
});

test('resolveProject matches the project against every release_asset asset_name', () => {
  const calls = [];
  assert.deepEqual(resolveProject('sindri', fakeQuery(calls)), { label: '//apps/sindri:release-asset', package: 'apps/sindri', project: 'sindri' });
  assert.deepEqual(calls, [['--kind', 'release_asset']]);
  assert.deepEqual(resolveProject('cli', fakeQuery([], { 'apps/tools/cli-app': 'cli' })), {
    label: '//apps/tools/cli-app:release-asset',
    package: 'apps/tools/cli-app',
    project: 'cli',
  });
});

test('resolveProject fails unless exactly one release_asset target has the asset_name', () => {
  assert.throws(() => resolveProject('rex', fakeQuery()), /unsupported native project "rex": .*found none/);
  assert.throws(
    () => resolveProject('rex', fakeQuery([], { 'apps/rex': 'rex', 'apps/rex2': 'rex' })),
    /found \/\/apps\/rex:release-asset, \/\/apps\/rex2:release-asset/,
  );
  const calls = [];
  for (const project of ['', '../etc', 'a:b', '//apps/x', 'Tool']) {
    assert.throws(() => resolveProject(project, fakeQuery(calls)), /unsupported native project/);
  }
  assert.deepEqual(calls, [], 'unsafe names never reach the query');
});

test('buildAsset runs the release-asset target for the runner platform and stages both files', (t) => {
  const root = repo(t);
  const calls = [];
  const assetDir = path.join(root, 'staged');
  const result = buildAsset({
    project: 'tool',
    os: 'darwin',
    arch: 'arm64',
    mode: 'release',
    expectedVersion: '1.2.3',
    assetDir,
    root,
    query: fakeQuery(),
    sindri: fakeSindri(root, calls),
  });
  assert.deepEqual(calls, [['run', '--os', 'macos', '--arch', 'aarch64', '//apps/tool:release-asset']]);
  assert.deepEqual(result, {
    assetName: 'tool-darwin-arm64',
    assetPath: path.join(assetDir, 'tool-darwin-arm64'),
    version: '1.2.3',
    buildSpec: '//apps/tool:release-asset',
  });
  assert.deepEqual(fs.readdirSync(assetDir).sort(), ['tool-darwin-arm64', 'tool-darwin-arm64.sha256']);
  assert.equal(fs.statSync(result.assetPath).mode & 0o777, 0o755);
});

test('buildAsset in check mode needs no expected version and leaves outputs in place', (t) => {
  const root = repo(t, '0.4.0');
  const calls = [];
  const result = buildAsset({ project: 'tool', os: 'linux', arch: 'x64', mode: 'check', root, query: fakeQuery(), sindri: fakeSindri(root, calls) });
  assert.deepEqual(calls[0].slice(1, 5), ['--os', 'linux', '--arch', 'x86_64']);
  assert.equal(result.version, '0.4.0');
  assert.equal(result.assetPath, path.join(root, 'dist', 'release-assets', 'tool-linux-x64'));
});

test('buildAsset logs how long resolving the project and running its target took', (t) => {
  const root = repo(t);
  const lines = [];
  const clock = [0, 1500, 1500, 64250];
  buildAsset({
    project: 'tool',
    os: 'linux',
    arch: 'x64',
    mode: 'check',
    root,
    query: fakeQuery(),
    sindri: fakeSindri(root, []),
    log: (line) => lines.push(line),
    now: () => clock.shift(),
  });
  assert.deepEqual(lines, ['native-build: resolved //apps/tool:release-asset in 1.5 s', 'native-build: ran //apps/tool:release-asset in 62.8 s']);
});

test('buildAsset refuses a release version that differs from the source before building', (t) => {
  const root = repo(t, '1.0.0');
  const calls = [];
  const opts = { project: 'tool', os: 'linux', arch: 'arm64', root, query: fakeQuery(), sindri: fakeSindri(root, calls) };
  assert.throws(() => buildAsset({ ...opts, mode: 'release', expectedVersion: '9.9.9' }), /refusing to ship an ambiguous native version/);
  assert.throws(() => buildAsset({ ...opts, mode: 'release', expectedVersion: '' }), /--expected-version is required in release mode/);
  assert.throws(() => buildAsset({ ...opts, mode: 'publish' }), /mode must be/);
  assert.deepEqual(calls, []);
});

test('buildAsset fails when the target does not produce the asset', (t) => {
  const root = repo(t);
  assert.throws(
    () => buildAsset({ project: 'tool', os: 'linux', arch: 'x64', mode: 'check', root, query: fakeQuery(), sindri: fakeSindri(root, [], { write: false }) }),
    /did not produce dist\/release-assets\/tool-linux-x64;/,
  );
});

test('buildAsset builds the Sindri release asset by default, without a source version check', (t) => {
  const root = repo(t, '9.9.9');
  const calls = [];
  const assetDir = path.join(root, 'staged');
  const result = buildAsset({
    os: 'linux',
    arch: 'arm64',
    mode: 'release',
    expectedVersion: '1.1.0',
    assetDir,
    root,
    query: fakeQuery(),
    sindri: fakeSindri(root, calls),
  });
  assert.deepEqual(calls, [['run', '--os', 'linux', '--arch', 'aarch64', '//apps/sindri:release-asset']]);
  assert.deepEqual(result, {
    assetName: 'sindri-linux-arm64',
    assetPath: path.join(assetDir, 'sindri-linux-arm64'),
    version: '1.1.0',
    buildSpec: '//apps/sindri:release-asset',
  });
  assert.deepEqual(fs.readdirSync(assetDir).sort(), ['sindri-linux-arm64', 'sindri-linux-arm64.sha256']);
  assert.throws(
    () =>
      buildAsset({ project: 'sindri', os: 'linux', arch: 'x64', mode: 'release', expectedVersion: '', root, query: fakeQuery(), sindri: fakeSindri(root, []) }),
    /--expected-version is required/,
  );
});

test('buildAsset fails when the Sindri target does not produce the asset', (t) => {
  const root = repo(t);
  assert.throws(
    () =>
      buildAsset({ project: 'sindri', os: 'darwin', arch: 'arm64', mode: 'check', root, query: fakeQuery(), sindri: fakeSindri(root, [], { write: false }) }),
    /\/\/apps\/sindri:release-asset did not produce dist\/release-assets\/sindri-darwin-arm64;/,
  );
});

test('buildAsset fails for a project without a release_asset target before building', (t) => {
  const root = repo(t);
  const calls = [];
  assert.throws(
    () => buildAsset({ project: 'rex', os: 'linux', arch: 'x64', mode: 'check', root, query: fakeQuery(), sindri: fakeSindri(root, calls) }),
    /unsupported native project "rex"/,
  );
  assert.deepEqual(calls, []);
});
