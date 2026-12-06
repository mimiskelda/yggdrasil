import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import crypto from 'node:crypto';
import { RESOLVERS, publishResolvers, releasedResolvers, stageModule } from './sync-resolvers.mjs';

const repo = 'acme/tools';
const head = 'b'.repeat(40);
const wasm = (body) => Buffer.concat([Buffer.from([0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00]), Buffer.from(body)]);
const [typescript, rust] = RESOLVERS;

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
  fs.writeFileSync(
    path.join(root, 'release-please-config.json'),
    JSON.stringify({ packages: { [typescript.path]: { component: 'sync-typescript' }, [rust.path]: { component: 'sync-rust' } } }),
  );
  fs.writeFileSync(path.join(root, '.release-please-manifest.json'), JSON.stringify({ [typescript.path]: '1.4.0', [rust.path]: '1.2.0' }));
  const builtDir = path.join(root, 'built');
  const checkDir = path.join(root, 'check');
  writeBuild(builtDir, typescript, tsBytes);
  writeBuild(builtDir, rust, rustBytes);
  writeBuild(checkDir, typescript, tsCheck);
  writeBuild(checkDir, rust, rustCheck);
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

test('only the resolvers release-please released are published', () => {
  assert.deepEqual(releasedResolvers(['apps/sindri', rust.path]), [rust]);
  assert.deepEqual(releasedResolvers([]), []);
  assert.deepEqual(releasedResolvers(undefined), []);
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
