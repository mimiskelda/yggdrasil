import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import crypto from 'node:crypto';
import { planPlugins, publishPlugins, releasedPlugins, plugins, pluginsFrom, stageModule } from './plugins.mjs';

const repo = 'acme/tools';
const head = 'b'.repeat(40);
const wasm = (body) => Buffer.concat([Buffer.from([0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00]), Buffer.from(body)]);
const typescript = { path: 'libs/zig/plugin-typescript', asset: 'plugin-typescript.wasm' };
const rust = { path: 'libs/zig/plugin-rust', asset: 'plugin-rust.wasm' };
const terraform = { path: 'libs/zig/plugin-terraform', asset: 'plugin-terraform.wasm' };
const config = {
  packages: {
    'apps/sindri': { component: 'sindri' },
    'libs/zig/kdl': { component: 'kdl' },
    [typescript.path]: { component: 'plugin-typescript' },
    [rust.path]: { component: 'plugin-rust' },
    [terraform.path]: { component: 'plugin-terraform' },
  },
};

function tmp(t) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'plugins-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  return dir;
}

function writeBuild(dir, plugin, bytes) {
  const file = path.join(dir, plugin.path, plugin.asset);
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

test('every libs/zig/plugin-<language> package in the release config is a plugin', () => {
  assert.deepEqual(pluginsFrom(config), [rust, terraform, typescript]);
  assert.deepEqual(pluginsFrom({ packages: { 'apps/sindri': { component: 'sindri' } } }), []);
  assert.deepEqual(pluginsFrom({}), []);
});

test('the repository release config names the plugins it publishes', () => {
  const root = path.resolve(import.meta.dirname, '../../..');
  const found = plugins(root).map((r) => r.path);
  assert.ok(found.includes(typescript.path) && found.includes(rust.path));
  assert.ok(found.every((p) => p.startsWith('libs/zig/plugin-')));
});

test('a plugin package whose component does not match its directory is refused', () => {
  assert.throws(() => pluginsFrom({ packages: { [terraform.path]: { component: 'terraform' } } }), /component plugin-<language>/);
  assert.throws(() => pluginsFrom({ packages: { 'libs/zig/plugin-x/sub': { component: 'sub' } } }), /component plugin-<language>/);
});

test('only the plugins release-please released are published', () => {
  const all = pluginsFrom(config);
  assert.deepEqual(releasedPlugins(['apps/sindri', rust.path], all), [rust]);
  assert.deepEqual(releasedPlugins([terraform.path, typescript.path], all), [terraform, typescript]);
  assert.deepEqual(releasedPlugins([], all), []);
  assert.deepEqual(releasedPlugins(undefined, all), []);
});

test('a module that two fresh builds do not reproduce is refused', (t) => {
  const ws = workspace(t, { tsCheck: wasm('other') });
  assert.throws(() => stageModule({ plugin: typescript, builtDir: ws.builtDir, checkDir: ws.checkDir, assetsDir: ws.assetsDir }), /not reproducible/);
  assert.equal(fs.existsSync(path.join(ws.assetsDir, typescript.asset)), false);
});

test('a missing or non-Wasm build is refused', (t) => {
  const ws = workspace(t, { rustBytes: Buffer.from('#!/bin/sh\n') });
  assert.throws(() => stageModule({ plugin: rust, builtDir: ws.builtDir, checkDir: ws.checkDir, assetsDir: ws.assetsDir }), /not a WebAssembly module/);
  fs.rmSync(path.join(ws.builtDir, typescript.path, typescript.asset));
  assert.throws(() => stageModule({ plugin: typescript, builtDir: ws.builtDir, checkDir: ws.checkDir, assetsDir: ws.assetsDir }), /missing or empty/);
});

test('a released plugin gets its module and a checksum naming it on its own release', (t) => {
  const ws = workspace(t);
  const releases = { 'plugin-typescript-v1.4.0': [], 'plugin-rust-v1.2.0': [] };
  const { gh } = fakeGh(releases);
  const results = publishPlugins({ repo, pathsReleased: [typescript.path], ...ws, gh, git: tagsAtHead });
  assert.equal(results.length, 1);
  const [r] = results;
  assert.equal(r.tag, 'plugin-typescript-v1.4.0');
  assert.equal(r.uploaded, true);
  assert.equal(r.url, `https://github.com/${repo}/releases/download/plugin-typescript-v1.4.0/plugin-typescript.wasm`);
  assert.deepEqual(releases['plugin-typescript-v1.4.0'].sort(), ['plugin-typescript.wasm', 'plugin-typescript.wasm.sha256']);
  assert.deepEqual(releases['plugin-rust-v1.2.0'], []);
  const sidecar = fs.readFileSync(path.join(ws.assetsDir, 'plugin-typescript.wasm.sha256'), 'utf8');
  assert.equal(sidecar, `${r.sha256}  plugin-typescript.wasm\n`);
  assert.deepEqual(fs.readFileSync(path.join(ws.assetsDir, 'plugin-typescript.wasm')), wasm('ts'));
});

test('a rerun over the same module uploads nothing and succeeds', (t) => {
  const ws = workspace(t);
  const releases = { 'plugin-rust-v1.2.0': ['plugin-rust.wasm', 'plugin-rust.wasm.sha256'] };
  const sha = crypto.createHash('sha256').update(wasm('rs')).digest('hex');
  const { gh, calls } = fakeGh(releases, {
    'plugin-rust-v1.2.0/plugin-rust.wasm': wasm('rs'),
    'plugin-rust-v1.2.0/plugin-rust.wasm.sha256': `${sha}  plugin-rust.wasm\n`,
  });
  const [r] = publishPlugins({ repo, pathsReleased: [rust.path], ...ws, gh, git: tagsAtHead });
  assert.equal(r.uploaded, false);
  assert.equal(r.sha256, sha);
  assert.ok(!calls.some((args) => args[1] === 'upload'));
});

test('a different module is never published under a name a release already carries', (t) => {
  const ws = workspace(t);
  const releases = { 'plugin-rust-v1.2.0': ['plugin-rust.wasm', 'plugin-rust.wasm.sha256'] };
  const { gh, calls } = fakeGh(releases, { 'plugin-rust-v1.2.0/plugin-rust.wasm': wasm('older') });
  assert.throws(() => publishPlugins({ repo, pathsReleased: [rust.path], ...ws, gh, git: tagsAtHead }), /refusing to replace a published module/);
  assert.ok(!calls.some((args) => args[1] === 'upload'));
});

test('a release tag that is not this checkout is refused before anything is uploaded', (t) => {
  const ws = workspace(t);
  const { gh, calls } = fakeGh({ 'plugin-rust-v1.2.0': [] });
  const git = (args) => (args[0] === 'rev-parse' && args.includes('HEAD') ? `${head}\n` : `${'c'.repeat(40)}\n`);
  assert.throws(() => publishPlugins({ repo, pathsReleased: [rust.path], ...ws, gh, git }), /mismatched release/);
  assert.equal(calls.length, 0);
});

test('a rerun repairs a checksum that does not name the published module', (t) => {
  const ws = workspace(t);
  const releases = { 'plugin-rust-v1.2.0': ['plugin-rust.wasm', 'plugin-rust.wasm.sha256'] };
  const { gh, calls } = fakeGh(releases, { 'plugin-rust-v1.2.0/plugin-rust.wasm': wasm('rs'), 'plugin-rust-v1.2.0/plugin-rust.wasm.sha256': '' });
  const [r] = publishPlugins({ repo, pathsReleased: [rust.path], ...ws, gh, git: tagsAtHead });
  assert.equal(r.uploaded, false);
  const uploads = calls.filter((args) => args[1] === 'upload');
  assert.equal(uploads.length, 1);
  assert.deepEqual(
    uploads[0].slice(3, -2).map((a) => path.basename(a)),
    ['plugin-rust.wasm.sha256', '--clobber'],
  );
});

test('a plugin added to the release config is published without naming it anywhere else', (t) => {
  const ws = workspace(t);
  const releases = { 'plugin-terraform-v0.1.0': [] };
  const { gh } = fakeGh(releases);
  const [r, ...others] = publishPlugins({ repo, pathsReleased: [terraform.path], ...ws, gh, git: tagsAtHead });
  assert.equal(others.length, 0);
  assert.equal(r.tag, 'plugin-terraform-v0.1.0');
  assert.equal(r.url, `https://github.com/${repo}/releases/download/plugin-terraform-v0.1.0/plugin-terraform.wasm`);
  assert.deepEqual(releases['plugin-terraform-v0.1.0'].toSorted(), ['plugin-terraform.wasm', 'plugin-terraform.wasm.sha256']);
});

function tagsAt(commits) {
  return (args) => {
    const ref = args[args.length - 1].replace(/\^\{commit\}$/, '');
    if (!(ref in commits)) throw new Error(`fatal: ${ref} is not a commit`);
    return `${commits[ref]}\n`;
  };
}

test('a plugin release at its manifest version that lacks its module or checksum is planned at its tag commit', (t) => {
  const ws = workspace(t);
  const release = 'a'.repeat(40);
  const { gh, calls } = fakeGh({
    'plugin-typescript-v1.4.0': ['plugin-typescript.wasm', 'plugin-typescript.wasm.sha256'],
    'plugin-rust-v1.2.0': [],
    'plugin-terraform-v0.1.0': ['plugin-terraform.wasm'],
  });
  const git = tagsAt({ 'plugin-typescript-v1.4.0': release, 'plugin-rust-v1.2.0': release, 'plugin-terraform-v0.1.0': release });
  const plan = planPlugins({ repo, root: ws.root, gh, git });
  assert.deepEqual(plan.pending, [
    { path: rust.path, tag: 'plugin-rust-v1.2.0', sha: release, missing: ['plugin-rust.wasm', 'plugin-rust.wasm.sha256'] },
    { path: terraform.path, tag: 'plugin-terraform-v0.1.0', sha: release, missing: ['plugin-terraform.wasm.sha256'] },
  ]);
  assert.deepEqual(plan.groups, [{ sha: release, paths: [rust.path, terraform.path] }]);
  assert.ok(!calls.some((args) => args[1] !== 'view'));
});

test('releases cut at different commits are planned as one build per commit', (t) => {
  const ws = workspace(t);
  const older = 'c'.repeat(40);
  const newer = 'd'.repeat(40);
  const { gh } = fakeGh({ 'plugin-typescript-v1.4.0': [], 'plugin-rust-v1.2.0': [], 'plugin-terraform-v0.1.0': [] });
  const git = tagsAt({ 'plugin-typescript-v1.4.0': newer, 'plugin-rust-v1.2.0': older, 'plugin-terraform-v0.1.0': newer });
  assert.deepEqual(planPlugins({ repo, root: ws.root, gh, git }).groups, [
    { sha: older, paths: [rust.path] },
    { sha: newer, paths: [terraform.path, typescript.path] },
  ]);
});

test('nothing is planned when every plugin release carries its module, or a plugin was never released', (t) => {
  const ws = workspace(t);
  fs.writeFileSync(path.join(ws.root, '.release-please-manifest.json'), JSON.stringify({ [rust.path]: '1.2.0', [typescript.path]: '1.5.0-rc.1' }));
  const { gh } = fakeGh({ 'plugin-rust-v1.2.0': ['plugin-rust.wasm', 'plugin-rust.wasm.sha256'] });
  const plan = planPlugins({ repo, root: ws.root, gh, git: tagsAt({ 'plugin-rust-v1.2.0': head }) });
  assert.deepEqual(plan, { pending: [], groups: [] });
});

test('a manifest version without its release tag is refused', (t) => {
  const ws = workspace(t);
  const { gh } = fakeGh({});
  assert.throws(() => planPlugins({ repo, root: ws.root, gh, git: tagsAt({}) }), /release tag plugin-rust-v1.2.0 .* does not exist/);
});

test('a rebuild of every release plans the plugins that carry their module too', (t) => {
  const ws = workspace(t);
  const { gh } = fakeGh({
    'plugin-typescript-v1.4.0': ['plugin-typescript.wasm', 'plugin-typescript.wasm.sha256'],
    'plugin-rust-v1.2.0': ['plugin-rust.wasm', 'plugin-rust.wasm.sha256'],
    'plugin-terraform-v0.1.0': [],
  });
  const git = tagsAt({ 'plugin-typescript-v1.4.0': head, 'plugin-rust-v1.2.0': head, 'plugin-terraform-v0.1.0': head });
  assert.deepEqual(planPlugins({ repo, root: ws.root, gh, git }).groups, [{ sha: head, paths: [terraform.path] }]);
  const plan = planPlugins({ repo, all: true, root: ws.root, gh, git });
  assert.deepEqual(plan.groups, [{ sha: head, paths: [rust.path, terraform.path, typescript.path] }]);
  assert.deepEqual(plan.pending.find((r) => r.path === rust.path).missing, []);
});
