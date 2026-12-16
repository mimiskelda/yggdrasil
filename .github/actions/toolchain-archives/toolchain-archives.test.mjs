import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { archiveSha256, main, plan, platformOf } from './toolchain-archives.mjs';

const sha = (c) => c.repeat(64);

const kdl = `toolchain "zig" version="0.17.1" strip_components=1 {
    path "."
    platform os="macos" arch="aarch64" url="https://example.test/zig-aarch64-macos.tar.xz" sha256="${sha('a')}"
    platform os="linux" arch="x86_64" url="https://example.test/zig-x86_64-linux.tar.xz" sha256="${sha('b')}"
}

toolchain "wasmtime" version="50.0.2" strip_components=1 {
    platform os="macos" arch="aarch64" url="https://example.test/wasmtime.tar.xz" sha256="${sha('c')}"
}

toolchain "rust" version="1.0.0" {
    platform os="linux" arch="x86_64" {
        archive url="https://example.test/rustc.tar.xz" sha256="${sha('d')}"
    }
}
`;

test('each runner platform maps to the os and arch WORKSPACE.kdl pins archives for', () => {
  assert.deepEqual(platformOf('macOS', 'ARM64'), { os: 'macos', arch: 'aarch64' });
  assert.deepEqual(platformOf('Linux', 'X64'), { os: 'linux', arch: 'x86_64' });
  assert.throws(() => platformOf('Windows', 'X64'), /no toolchain platform/);
});

test('the archive is the pinned one of the named toolchain on the runner platform, not of another toolchain', () => {
  assert.equal(archiveSha256(kdl, 'zig', { os: 'linux', arch: 'x86_64' }), sha('b'));
  assert.equal(archiveSha256(kdl, 'wasmtime', { os: 'macos', arch: 'aarch64' }), sha('c'));
  assert.throws(() => archiveSha256(kdl, 'wasmtime', { os: 'linux', arch: 'x86_64' }), /no single url= archive/);
  assert.throws(() => archiveSha256(kdl, 'rust', { os: 'linux', arch: 'x86_64' }), /no single url= archive/);
  assert.throws(() => archiveSha256(kdl, 'go', { os: 'linux', arch: 'x86_64' }), /declares no toolchain "go"/);
});

test('the archives are restored to the CAS blobs Sindri looks up by sha256, and a new pin changes the key', () => {
  const mac = { os: 'macos', arch: 'aarch64' };
  const both = plan(kdl, ['zig', 'wasmtime'], mac);
  assert.deepEqual(both.paths, [`.sindri/cas/blobs/${sha('a')}`, `.sindri/cas/blobs/${sha('c')}`]);
  const bumped = plan(kdl.replace(sha('a'), sha('e')), ['zig', 'wasmtime'], mac);
  assert.notEqual(bumped.key, both.key);
  assert.notEqual(plan(kdl, ['zig'], mac).key, both.key);
  assert.notEqual(plan(kdl, ['zig'], { os: 'linux', arch: 'x86_64' }).key, plan(kdl, ['zig'], mac).key);
});

test('plan writes the key and the CAS paths as step outputs', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'toolchain-archives-'));
  try {
    fs.writeFileSync(path.join(dir, 'WORKSPACE.kdl'), kdl);
    const out = main(['plan', 'zig'], { RUNNER_OS: 'macOS', RUNNER_ARCH: 'ARM64' }, dir);
    assert.match(out[0], /^key=sindri-toolchain-archives-v1-macos-aarch64-zig-a{16}$/);
    assert.deepEqual(out.slice(1), ['paths<<EOF', `.sindri/cas/blobs/${sha('a')}`, 'EOF']);
    assert.throws(() => main(['save', 'zig'], {}, dir), /usage/);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('the real WORKSPACE.kdl pins a zig archive for every runner platform CI uses', () => {
  const real = fs.readFileSync(new URL('../../../WORKSPACE.kdl', import.meta.url), 'utf8');
  for (const [runnerOs, runnerArch] of [
    ['Linux', 'X64'],
    ['Linux', 'ARM64'],
    ['macOS', 'ARM64'],
  ]) {
    assert.match(archiveSha256(real, 'zig', platformOf(runnerOs, runnerArch)), /^[0-9a-f]{64}$/);
  }
  assert.match(archiveSha256(real, 'wasmtime', platformOf('macOS', 'ARM64')), /^[0-9a-f]{64}$/);
});
