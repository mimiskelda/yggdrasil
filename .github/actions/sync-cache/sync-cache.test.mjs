import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { blobsToKeep, cacheKey, keyFiles, main, zigPin } from './sync-cache.mjs';

const workspace = () => ({
  'libs/zig/plugin-typescript/BUILD.kdl': 'genrule "wasm" { cmd "zig build -Doptimize=ReleaseSmall" }',
  'libs/zig/plugin-typescript/build.zig': 'pub fn build() void {}',
  'libs/zig/plugin-typescript/build.zig.zon': '.{ .name = .plugin_typescript }',
  'libs/zig/plugin-typescript/src/root.zig': 'pub const x = 1;',
  'libs/zig/plugin-typescript/src/nested/scan.zig': 'pub const y = 1;',
  'libs/zig/kdl/BUILD.kdl': 'zig_library "lib" {}',
  'libs/zig/kdl/build.zig': 'kdl',
  'libs/zig/kdl/build.zig.zon': '.{ .name = .kdl }',
  'libs/zig/kdl/src/root.zig': 'pub const kdl = 1;',
  'libs/zig/build-rules/genrule.zig': 'genrule',
  'libs/zig/sindri-rule/src/root.zig': 'pub const protocol_version = 4;',
  'libs/zig/build-rules/zig_library.zig': 'zig_library',
  'apps/sindri/src/cas/action_cache.zig': 'key v1',
  'apps/sindri/src/cas/merkle.zig': 'merkle',
  'apps/sindri/src/engine/toolchains.zig': 'toolchains',
  'apps/sindri/src/ir/action_key.zig': 'action key v1',
  'apps/sindri/src/cli/main.zig': 'main',
});

const listDir = (ws) => (dir) => Object.keys(ws).filter((rel) => rel.startsWith(`${dir}/`));

const keyOf = (ws, overrides = {}) => {
  const files = Object.fromEntries(keyFiles(listDir(ws)).map((rel) => [rel, Object.hasOwn(ws, rel) ? ws[rel] : null]));
  return cacheKey({ platform: 'linux-x64', zigVersion: '0.17.1', files, ...overrides });
};

test('the resolver source, its command and its dependency change the key', () => {
  const ws = workspace();
  const base = keyOf(ws);
  assert.notEqual(keyOf({ ...ws, 'libs/zig/plugin-typescript/src/nested/scan.zig': 'pub const y = 2;' }), base);
  assert.notEqual(keyOf({ ...ws, 'libs/zig/plugin-typescript/BUILD.kdl': 'genrule "wasm" { cmd "zig build" }' }), base);
  assert.notEqual(keyOf({ ...ws, 'libs/zig/kdl/src/root.zig': 'pub const kdl = 2;' }), base);
  assert.notEqual(keyOf({ ...ws, 'libs/zig/plugin-typescript/src/new.zig': 'pub const z = 1;' }), base);
  assert.notEqual(keyOf({ ...ws, 'libs/zig/plugin-rust/src/root.zig': 'pub const r = 1;' }), base);
});

test('the rules, the action key format, the Zig pin and the platform change the key', () => {
  const ws = workspace();
  const base = keyOf(ws);
  assert.notEqual(keyOf({ ...ws, 'libs/zig/build-rules/genrule.zig': 'genrule 2' }), base);
  assert.notEqual(keyOf({ ...ws, 'libs/zig/build-rules/zig_library.zig': 'zig_library 2' }), base);
  assert.notEqual(keyOf({ ...ws, 'libs/zig/sindri-rule/src/root.zig': 'pub const protocol_version = 5;' }), base);
  assert.notEqual(keyOf({ ...ws, 'apps/sindri/src/cas/action_cache.zig': 'key v2' }), base);
  assert.notEqual(keyOf({ ...ws, 'apps/sindri/src/ir/action_key.zig': 'action key v2' }), base);
  assert.notEqual(keyOf(ws, { zigVersion: '0.17.2' }), base);
  assert.notEqual(keyOf(ws, { platform: 'linux-arm64' }), base);
});

test('the rest of Sindri keeps the key', () => {
  const ws = workspace();
  assert.equal(keyOf({ ...ws, 'apps/sindri/src/cli/main.zig': 'main 2' }), keyOf(ws));
});

test('the key names its platform', () => {
  assert.match(keyOf(workspace()), /^sindri-sync-v1-linux-x64-[0-9a-f]{32}$/);
  assert.throws(() => keyOf(workspace(), { platform: 'Linux x64' }), /lowercase word/);
  assert.throws(() => keyOf(workspace(), { zigVersion: '' }), /zigVersion is required/);
});

test('zigPin reads the mise.toml zig version', () => {
  assert.equal(zigPin('[tools]\nbun = "1.4.5"\nzig = "0.17.1"\n'), '0.17.1');
  assert.throws(() => zigPin('[tools]\n'), /no zig version/);
});

const zigArchive = '75f1bc7a1e9852f17ec9a0c1895f767c4ec56d46bc8a834920eece1d0359dd8d';
const wasmBlob = '2330c0c9071278a1eeafe63413b82aab585c945503d27b7c19ab97f231ae4419';
const workspaceKdl = `toolchain "zig" version="0.17.1" {\n    platform os="macos" arch="aarch64" url="https://example.invalid/zig.tar.xz" sha256="${zigArchive}"\n}\n`;

test('blobsToKeep drops the archives WORKSPACE.kdl pins', () => {
  assert.deepEqual(blobsToKeep([zigArchive, wasmBlob], workspaceKdl), [wasmBlob]);
});

test('save copies the action results and the kept blobs to the disk', () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'sync-cache-'));
  try {
    const root = path.join(tmp, 'ws');
    const disk = path.join(tmp, 'disk');
    fs.mkdirSync(path.join(root, '.sindri', 'cas', 'ac'), { recursive: true });
    fs.mkdirSync(path.join(root, '.sindri', 'cas', 'blobs'), { recursive: true });
    fs.writeFileSync(path.join(root, 'WORKSPACE.kdl'), workspaceKdl);
    fs.writeFileSync(path.join(root, '.sindri', 'cas', 'ac', 'abc'), 'result');
    fs.writeFileSync(path.join(root, '.sindri', 'cas', 'blobs', zigArchive), 'archive');
    fs.writeFileSync(path.join(root, '.sindri', 'cas', 'blobs', wasmBlob), 'wasm');
    main(['save', '--disk', disk], root);
    assert.deepEqual(fs.readdirSync(path.join(disk, 'cas', 'ac')), ['abc']);
    assert.deepEqual(fs.readdirSync(path.join(disk, 'cas', 'blobs')), [wasmBlob]);
    assert.equal(fs.readFileSync(path.join(disk, 'cas', 'blobs', wasmBlob), 'utf8'), 'wasm');
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});
