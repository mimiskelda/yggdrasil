import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import crypto from 'node:crypto';
import { publishResolvers, releasedResolvers, resolvers, resolversFrom, stageModule } from './sync-resolvers.mjs';

const repo = 'acme/tools';
const head = 'b'.repeat(40);
const wasm = (body) => Buffer.concat([Buffer.from([0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00]), Buffer.from(body)]);
const typescript = { path: 'libs/zig/sync-typescript', asset: 'sync-typescript.wasm' };
const rust = { path: 'libs/zig/sync-rust', asset: 'sync-rust.wasm' };
const terraform = { path: 'libs/zig/sync-terraform', asset: 'sync-terraform.wasm' };
const config = {
  packages: {
    'apps/sindri': { component: 'sindri' },
    'libs/zig/kdl': { component: 'kdl' },
    [typescript.path]: { component: 'sync-typescript' },
    [rust.path]: { component: 'sync-rust' },
    [terraform.path]: { component: 'sync-terraform' },
  },
};

function tmp(t) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'sync-resolvers-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  return dir;
}

function writeBuild(dir, resolver, bytes) {
  const file = path.join(dir, resolver.path, resolver.asset);
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, bytes);
}

function workspace(t, { tsBytes = wasm('ts'), rustBytes = wasm('rs'), tsCheck = tsBytes, rustCheck = rustBytes } = {}) {
  const root = tmp(t);
  fs.writeFileSync(path.join(root, 'release-please-config.json'), JSON.stringify(config));
  fs.writeFileSync(
    path.join(root, '.release-please-manifest.json'),
    JSON.stringify({ [typescript.path]: '1.4.0', [rust.path]: '1.2.0', [terraform.path]: '0.1.0' }),
  );
  const builtDir = path.join(root, 'built');
  const checkDir = path.join(root, 'check');
  writeBuild(builtDir, typescript, tsBytes);
  writeBuild(builtDir, rust, rustBytes);
  writeBuild(builtDir, terraform, wasm('tf'));
  writeBuild(checkDir, typescript, tsCheck);
  writeBuild(checkDir, rust, rustCheck);
  writeBuild(checkDir, terraform, wasm('tf'));
  return { root, builtDir, checkDir, assetsDir: path.join(root, 'assets'), downloadDir: path.join(root, 'dl') };
}

function fakeGh(releases, published = {}) {
  const calls = [];
  const gh = (args) => {
    calls.push(args);
    assert.deepEqual(args.slice(-2), ['--repo', repo]);
    const [group, verb, tag] = args;
    if (group !== 'release') throw new Error(`unexpected gh ${args.join(' ')}`);
    const release = releases[tag];
    if (!release) throw new Error(`release not found: ${tag}`);
    if (verb === 'view') return JSON.stringify(release);
    if (verb === 'upload') {
      for (const f of args.slice(3, -2).filter((a) => !a.startsWith('--'))) {
        const name = path.basename(f);
        if (!release.includes(name)) release.push(name);
      }
      return '';
    }
    if (verb === 'download') {
      const dir = args[args.indexOf('--dir') + 1];
      const name = args[args.indexOf('--pattern') + 1];
      fs.writeFileSync(path.join(dir, name), published[`${tag}/${name}`]);
      return '';
    }
    throw new Error(`unexpected gh ${args.join(' ')}`);
  };
  return { gh, calls };
}

const tagsAtHead = () => `${head}\n`;

test('every libs/zig/sync-<language> package in the release config is a resolver', () => {
  assert.deepEqual(resolversFrom(config), [rust, terraform, typescript]);
  assert.deepEqual(resolversFrom({ packages: { 'apps/sindri': { component: 'sindri' } } }), []);
  assert.deepEqual(resolversFrom({}), []);
});

test('the repository release config names the resolvers it publishes', () => {
  const root = path.resolve(import.meta.dirname, '../../..');
  const found = resolvers(root).map((r) => r.path);
  assert.ok(found.includes(typescript.path) && found.includes(rust.path));
  assert.ok(found.every((p) => p.startsWith('libs/zig/sync-')));
});

test('a resolver package whose component does not match its directory is refused', () => {
  assert.throws(() => resolversFrom({ packages: { [terraform.path]: { component: 'terraform' } } }), /component sync-<language>/);
  assert.throws(() => resolversFrom({ packages: { 'libs/zig/sync-x/sub': { component: 'sub' } } }), /component sync-<language>/);
});

test('only the resolvers release-please released are published', () => {
  const all = resolversFrom(config);
  assert.deepEqual(releasedResolvers(['apps/sindri', rust.path], all), [rust]);
  assert.deepEqual(releasedResolvers([terraform.path, typescript.path], all), [terraform, typescript]);
  assert.deepEqual(releasedResolvers([], all), []);
  assert.deepEqual(releasedResolvers(undefined, all), []);
});

test('a module that two fresh builds do not reproduce is refused', (t) => {
  const ws = workspace(t, { tsCheck: wasm('other') });
  assert.throws(() => stageModule({ resolver: typescript, builtDir: ws.builtDir, checkDir: ws.checkDir, assetsDir: ws.assetsDir }), /not reproducible/);
  assert.equal(fs.existsSync(path.join(ws.assetsDir, typescript.asset)), false);
});

test('a missing or non-Wasm build is refused', (t) => {
  const ws = workspace(t, { rustBytes: Buffer.from('#!/bin/sh\n') });
  assert.throws(() => stageModule({ resolver: rust, builtDir: ws.builtDir, checkDir: ws.checkDir, assetsDir: ws.assetsDir }), /not a WebAssembly module/);
  fs.rmSync(path.join(ws.builtDir, typescript.path, typescript.asset));
  assert.throws(() => stageModule({ resolver: typescript, builtDir: ws.builtDir, checkDir: ws.checkDir, assetsDir: ws.assetsDir }), /missing or empty/);
});

test('a released resolver gets its module and a checksum naming it on its own release', (t) => {
  const ws = workspace(t);
  const releases = { 'sync-typescript-v1.4.0': [], 'sync-rust-v1.2.0': [] };
  const { gh } = fakeGh(releases);
  const results = publishResolvers({ repo, pathsReleased: [typescript.path], ...ws, gh, git: tagsAtHead });
  assert.equal(results.length, 1);
  const [r] = results;
  assert.equal(r.tag, 'sync-typescript-v1.4.0');
  assert.equal(r.uploaded, true);
  assert.equal(r.url, `https://github.com/${repo}/releases/download/sync-typescript-v1.4.0/sync-typescript.wasm`);
  assert.deepEqual(releases['sync-typescript-v1.4.0'].sort(), ['sync-typescript.wasm', 'sync-typescript.wasm.sha256']);
  assert.deepEqual(releases['sync-rust-v1.2.0'], []);
  const sidecar = fs.readFileSync(path.join(ws.assetsDir, 'sync-typescript.wasm.sha256'), 'utf8');
  assert.equal(sidecar, `${r.sha256}  sync-typescript.wasm\n`);
  assert.deepEqual(fs.readFileSync(path.join(ws.assetsDir, 'sync-typescript.wasm')), wasm('ts'));
});

test('a rerun over the same module uploads nothing and succeeds', (t) => {
  const ws = workspace(t);
  const releases = { 'sync-rust-v1.2.0': ['sync-rust.wasm', 'sync-rust.wasm.sha256'] };
  const sha = crypto.createHash('sha256').update(wasm('rs')).digest('hex');
  const { gh, calls } = fakeGh(releases, {
    'sync-rust-v1.2.0/sync-rust.wasm': wasm('rs'),
    'sync-rust-v1.2.0/sync-rust.wasm.sha256': `${sha}  sync-rust.wasm\n`,
  });
  const [r] = publishResolvers({ repo, pathsReleased: [rust.path], ...ws, gh, git: tagsAtHead });
  assert.equal(r.uploaded, false);
  assert.equal(r.sha256, sha);
  assert.ok(!calls.some((args) => args[1] === 'upload'));
});

test('a different module is never published under a name a release already carries', (t) => {
  const ws = workspace(t);
  const releases = { 'sync-rust-v1.2.0': ['sync-rust.wasm', 'sync-rust.wasm.sha256'] };
  const { gh, calls } = fakeGh(releases, { 'sync-rust-v1.2.0/sync-rust.wasm': wasm('older') });
  assert.throws(() => publishResolvers({ repo, pathsReleased: [rust.path], ...ws, gh, git: tagsAtHead }), /refusing to replace a published module/);
  assert.ok(!calls.some((args) => args[1] === 'upload'));
});

test('a release tag that is not this checkout is refused before anything is uploaded', (t) => {
  const ws = workspace(t);
  const { gh, calls } = fakeGh({ 'sync-rust-v1.2.0': [] });
  const git = (args) => (args[0] === 'rev-parse' && args.includes('HEAD') ? `${head}\n` : `${'c'.repeat(40)}\n`);
  assert.throws(() => publishResolvers({ repo, pathsReleased: [rust.path], ...ws, gh, git }), /mismatched release/);
  assert.equal(calls.length, 0);
});

test('a rerun repairs a checksum that does not name the published module', (t) => {
  const ws = workspace(t);
  const releases = { 'sync-rust-v1.2.0': ['sync-rust.wasm', 'sync-rust.wasm.sha256'] };
  const { gh, calls } = fakeGh(releases, { 'sync-rust-v1.2.0/sync-rust.wasm': wasm('rs'), 'sync-rust-v1.2.0/sync-rust.wasm.sha256': '' });
  const [r] = publishResolvers({ repo, pathsReleased: [rust.path], ...ws, gh, git: tagsAtHead });
  assert.equal(r.uploaded, false);
  const uploads = calls.filter((args) => args[1] === 'upload');
  assert.equal(uploads.length, 1);
  assert.deepEqual(
    uploads[0].slice(3, -2).map((a) => path.basename(a)),
    ['sync-rust.wasm.sha256', '--clobber'],
  );
});

test('a resolver added to the release config is published without naming it anywhere else', (t) => {
  const ws = workspace(t);
  const releases = { 'sync-terraform-v0.1.0': [] };
  const { gh } = fakeGh(releases);
  const [r, ...others] = publishResolvers({ repo, pathsReleased: [terraform.path], ...ws, gh, git: tagsAtHead });
  assert.equal(others.length, 0);
  assert.equal(r.tag, 'sync-terraform-v0.1.0');
  assert.equal(r.url, `https://github.com/${repo}/releases/download/sync-terraform-v0.1.0/sync-terraform.wasm`);
  assert.deepEqual(releases['sync-terraform-v0.1.0'].toSorted(), ['sync-terraform.wasm', 'sync-terraform.wasm.sha256']);
});
