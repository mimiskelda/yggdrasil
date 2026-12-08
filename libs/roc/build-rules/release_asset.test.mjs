import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { renderWorkspaceSteps, ruleLines } from './rule-script.mjs';

const ARCH_CODES = { x64: ['003e', '01000007'], arm64: ['00b7', '0100000c'] };

const [CHECK, VERSION, STAGE] = ['check_lines', 'version_lines', 'stage_lines'].map((name) => ruleLines('release_asset.zig', name));

function u16(value, le) {
  const b = Buffer.alloc(2);
  if (le) b.writeUInt16LE(value);
  else b.writeUInt16BE(value);
  return b;
}

function u32(value, le) {
  const b = Buffer.alloc(4);
  if (le) b.writeUInt32LE(value);
  else b.writeUInt32BE(value);
  return b;
}

const EM = { x64: 0x3e, arm64: 0xb7 };
const CPU = { x64: 0x01000007, arm64: 0x0100000c };

function elf(arch, { le = true } = {}) {
  const ident = Buffer.from([0x7f, 0x45, 0x4c, 0x46, 2, le ? 1 : 2, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0]);
  return Buffer.concat([ident, u16(2, le), u16(EM[arch], le), Buffer.alloc(44)]);
}

function macho(arch, { le = true } = {}) {
  return Buffer.concat([u32(0xfeedfacf, le), u32(CPU[arch], le), Buffer.alloc(24)]);
}

function fat(archs, { le = false } = {}) {
  const slices = archs.map((arch) => Buffer.concat([u32(CPU[arch], le), Buffer.alloc(16)]));
  return Buffer.concat([u32(0xcafebabe, le), u32(archs.length, le), ...slices, Buffer.alloc(16)]);
}

function stage(t, bytes, targetOs, arch, { versionFrom = null, packageJson = null } = {}) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'release-asset-test-'));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  fs.writeFileSync(path.join(root, 'bin'), bytes, { mode: 0o755 });
  if (packageJson != null) fs.writeFileSync(path.join(root, 'package.json'), packageJson);
  const asset = `tool-${targetOs}-${arch}`;
  const [ELF_WANT, MACHO_WANT] = ARCH_CODES[arch];
  const vars = { LABEL: '//t:asset', BIN: 'bin', OUT: 'out', ASSET: asset, OS: targetOs, ARCH: arch, ELF_WANT, MACHO_WANT };
  const version = versionFrom == null ? [] : [{ lines: VERSION, vars: { VERSION_JSON: versionFrom[0], VERSION_FIELD: versionFrom[1] } }];
  const script = renderWorkspaceSteps([{ lines: CHECK, vars }, ...version, { lines: STAGE, vars: {} }]);
  const res = spawnSync('/bin/sh', ['-c', script, '--'], {
    env: { PATH: process.env.PATH, SINDRI_WORKSPACE_ROOT: root },
    encoding: 'utf8',
  });
  return { ...res, root, asset };
}

function assertStaged(t, bytes, targetOs, arch) {
  const { status, stderr, root, asset } = stage(t, bytes, targetOs, arch);
  assert.equal(status, 0, stderr);
  const file = path.join(root, 'out', asset);
  assert.deepEqual(fs.readFileSync(file), bytes);
  assert.equal(fs.statSync(file).mode & 0o777, 0o755);
  const digest = crypto.createHash('sha256').update(bytes).digest('hex');
  assert.equal(fs.readFileSync(`${file}.sha256`, 'utf8'), `${digest}  ${asset}\n`);
  assert.ok(!fs.existsSync(`${file}.version`), 'an asset without version_from records no version');
}

function assertRejected(t, bytes, targetOs, arch, message) {
  const { status, stderr, root } = stage(t, bytes, targetOs, arch);
  assert.notEqual(status, 0);
  assert.match(stderr, message);
  assert.ok(!fs.existsSync(path.join(root, 'out')), 'nothing is staged');
}

test('stages ELF executables for the matching machine, in either byte order', (t) => {
  assertStaged(t, elf('x64'), 'linux', 'x64');
  assertStaged(t, elf('arm64'), 'linux', 'arm64');
  assertStaged(t, elf('arm64', { le: false }), 'linux', 'arm64');
});

test('rejects an ELF executable for another machine', (t) => {
  assertRejected(t, elf('x64'), 'linux', 'arm64', /ELF executable for machine 0x003e, not arm64 \(0x00b7\)/);
  assertRejected(t, elf('arm64', { le: false }), 'linux', 'x64', /machine 0x00b7, not x64/);
});

test('stages thin Mach-O executables for the matching cputype', (t) => {
  assertStaged(t, macho('arm64'), 'darwin', 'arm64');
  assertStaged(t, macho('x64', { le: false }), 'darwin', 'x64');
});

test('rejects a thin Mach-O executable for another cputype', (t) => {
  assertRejected(t, macho('x64'), 'darwin', 'arm64', /Mach-O executable for cputype 0x01000007, not arm64 \(0x0100000c\)/);
});

test('stages a universal binary only when it has the expected slice', (t) => {
  assertStaged(t, fat(['x64', 'arm64']), 'darwin', 'arm64');
  assertStaged(t, fat(['arm64', 'x64'], { le: true }), 'darwin', 'x64');
  assertRejected(t, fat(['x64']), 'darwin', 'arm64', /universal binary without an arm64 slice \(0x0100000c; it has 0x01000007\)/);
});

test('rejects the wrong executable format, truncated headers and empty files', (t) => {
  assertRejected(t, macho('arm64'), 'linux', 'arm64', /not a linux executable \(magic cffaedfe\)/);
  assertRejected(t, elf('arm64'), 'darwin', 'arm64', /not a darwin executable \(magic 7f454c46\)/);
  assertRejected(t, elf('x64').subarray(0, 19), 'linux', 'x64', /truncated/);
  assertRejected(t, fat(['x64', 'arm64']).subarray(0, 30), 'darwin', 'arm64', /truncated/);
  assertRejected(t, Buffer.alloc(0), 'linux', 'x64', /missing or empty/);
});

test('records the version read from version_from next to the asset', (t) => {
  const { status, stderr, stdout, root, asset } = stage(t, elf('x64'), 'linux', 'x64', {
    versionFrom: ['package.json', 'version'],
    packageJson: '{"name": "tool", "version": "1.4.2"}',
  });
  assert.equal(status, 0, stderr);
  assert.equal(fs.readFileSync(path.join(root, 'out', `${asset}.version`), 'utf8'), '1.4.2\n');
  assert.match(stdout, /version 1\.4\.2$/m);
});

test('records a version made only of newlines', (t) => {
  const { status, stderr, root, asset } = stage(t, elf('x64'), 'linux', 'x64', { versionFrom: ['package.json', 'version'], packageJson: '{"version": "\\n"}' });
  assert.equal(status, 0, stderr);
  assert.equal(fs.readFileSync(path.join(root, 'out', `${asset}.version`), 'utf8'), '\n');
});

test('fails without staging when version_from has no version', (t) => {
  for (const packageJson of ['{"name": "tool"}', '{"version": ""}', '{"version": 1}', 'not json']) {
    const { status, stderr, root } = stage(t, elf('x64'), 'linux', 'x64', { versionFrom: ['package.json', 'version'], packageJson });
    assert.notEqual(status, 0, packageJson);
    assert.match(stderr, /cannot read string field 'version' from package\.json/);
    assert.ok(!fs.existsSync(path.join(root, 'out')), 'nothing is staged');
  }
});
