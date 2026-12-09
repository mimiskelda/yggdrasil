import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { test } from 'node:test';
import { type Entry, HOST_OBJECT, archive, contentHash, isPackaged, readSources, untar } from './rules-archive.ts';

const text = (s: string) => Buffer.from(s, 'utf8');
const host = text('const x = 1;\n');
const sources: Entry[] = [
  { path: 'scripts/run.ts', mode: 0o755, data: text('console.log(1)\n') },
  { path: 'genrule.roc', mode: 0o644, data: text('app [rule] {}\n') },
  { path: 'platform/Rule.roc', mode: 0o644, data: text('protocol_version = 3\n') },
  { path: 'zig_rule.zig', mode: 0o644, data: text('const x = 1;\n') },
];

test('the archive carries the Roc and Zig rules, the platform, the Zig rule library sources, the scripts and the host object only', () => {
  const packaged = [
    'genrule.roc',
    'concat_files.zig',
    'platform/Rule.roc',
    'sindri-rule/src/root.zig',
    'sindri-rule/src/protocol.zig',
    'scripts/buf-generate.ts',
    'scripts/nested/helper.ts',
  ];
  const left = [
    'README.md',
    'CHANGELOG.md',
    'docs.md',
    'BUILD.kdl',
    'release-please.json',
    'tsconfig.json',
    'rules-archive.ts',
    'rule-parity.ts',
    'rule-script.mjs',
    'testdata/parity/genrule/copy.json',
    'zig-tests/build.zig',
    'sindri-rule/build.zig',
    'sindri-rule/README.md',
    'sindri-rule/src/testdata/x.zig',
    'consumer.test.ts',
    'zig.test.mjs',
    'platform/host.zig',
    'platform/.gitignore',
    'platform/targets/wasm32/host.wasm',
    'testdata/consumer/BUILD.fixture.kdl',
    'scripts/.cache/x',
  ];
  for (const rel of packaged) assert.ok(isPackaged(rel), rel);
  for (const rel of left) assert.ok(!isPackaged(rel), rel);
});

test('the same inputs give the same bytes, whatever their order', () => {
  const a = archive(sources, host);
  const b = archive(sources.toReversed(), Buffer.from(host));
  assert.deepEqual(a, b);
});

test('entries are sorted, owned by 0:0 at mtime 0, with modes 0644 or 0755, under no gzip name or time', () => {
  const bytes = archive(sources, host);
  assert.deepEqual([...bytes.subarray(3, 8)], [0, 0, 0, 0, 0]);
  const files = untar(bytes);
  assert.deepEqual([...files.keys()], ['genrule.roc', 'platform/Rule.roc', HOST_OBJECT, 'scripts/run.ts', 'zig_rule.zig']);
  assert.equal(files.get('scripts/run.ts')!.mode, 0o755);
  assert.equal(files.get('genrule.roc')!.mode, 0o644);
  assert.deepEqual(files.get(HOST_OBJECT)!.data, host);

  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'rules-archive-'));
  try {
    const file = path.join(dir, 'a.tar.gz');
    fs.writeFileSync(file, bytes);
    const listing = spawnSync('tar', ['-tvzf', file], { encoding: 'utf8' });
    assert.equal(listing.status, 0, listing.stderr);
    for (const line of listing.stdout.trim().split('\n')) assert.match(line, /^-rw[-x]r-[-x]r-[-x] +0(\/| +)0 /);
    assert.equal(spawnSync('tar', ['-xzf', file, '-C', dir]).status, 0);
    assert.equal(fs.readFileSync(path.join(dir, 'platform', 'Rule.roc'), 'utf8'), 'protocol_version = 3\n');
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('the content hash names every packaged source, its mode, the host source and the Zig version', () => {
  const base = contentHash(sources, host, '0.17.1');
  assert.match(base, /^[0-9a-f]{64}$/);
  assert.equal(contentHash(sources.toReversed(), host, '0.17.1'), base);
  const changed = (i: number, entry: Partial<Entry>) => sources.map((s, j) => (j === i ? { ...s, ...entry } : s));
  assert.notEqual(contentHash(changed(0, { data: text('console.log(2)\n') }), host, '0.17.1'), base);
  assert.notEqual(contentHash(changed(0, { mode: 0o644 }), host, '0.17.1'), base);
  assert.notEqual(contentHash(changed(3, { path: 'other_rule.zig' }), host, '0.17.1'), base);
  assert.notEqual(contentHash(sources.slice(1), host, '0.17.1'), base);
  assert.notEqual(contentHash(sources, text('const x = 2;\n'), '0.17.1'), base);
  assert.notEqual(contentHash(sources, host, '0.17.2'), base);
});

test('readSources hashes a checkout without building and ignores what the archive leaves out', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'rules-archive-src-'));
  try {
    const write = (rel: string, data: string, mode = 0o644) => {
      fs.mkdirSync(path.dirname(path.join(dir, rel)), { recursive: true });
      fs.writeFileSync(path.join(dir, rel), data, { mode });
    };
    write('genrule.roc', 'app\n');
    write('platform/Rule.roc', 'protocol_version = 3\n');
    write('platform/host.zig', 'const x = 1;\n');
    write('scripts/run.ts', 'x\n', 0o755);
    write('README.md', '# r\n');
    write('lib/src/root.zig', 'pub const protocol_version = 3;\n');
    write('lib/build.zig', 'x\n');
    fs.symlinkSync('lib', path.join(dir, 'sindri-rule'));
    write('concat_files.zig', 'const x = 1;\n');
    const hash = () => contentHash(readSources(dir), fs.readFileSync(path.join(dir, 'platform/host.zig')), '0.17.1');
    const before = hash();
    assert.deepEqual(
      readSources(dir).map((e) => [e.path, e.mode]),
      [
        ['concat_files.zig', 0o644],
        ['genrule.roc', 0o644],
        ['platform/Rule.roc', 0o644],
        ['scripts/run.ts', 0o755],
        ['sindri-rule/src/root.zig', 0o644],
      ],
    );
    write('CHANGELOG.md', '## 1.0.0\n');
    write('README.md', '# edited\n');
    write('genrule.test.mjs', 'test\n');
    write('platform/targets/wasm32/host.wasm', 'wasm');
    write('BUILD.kdl', 'x\n');
    assert.equal(hash(), before);
    write('lib/build.zig', 'y\n');
    assert.equal(hash(), before);
    write('lib/src/root.zig', 'pub const protocol_version = 4;\n');
    const libraryChanged = hash();
    assert.notEqual(libraryChanged, before);
    write('scripts/run.ts', 'y\n', 0o755);
    assert.notEqual(hash(), libraryChanged);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('readSources takes the Zig rule library from --zig-library instead of the sindri-rule link', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'rules-archive-lib-'));
  try {
    const write = (rel: string, data: string) => {
      fs.mkdirSync(path.dirname(path.join(dir, rel)), { recursive: true });
      fs.writeFileSync(path.join(dir, rel), data);
    };
    write('rules/genrule.zig', 'const x = 1;\n');
    write('stale/src/root.zig', 'stale\n');
    fs.symlinkSync('../stale', path.join(dir, 'rules', 'sindri-rule'));
    write('lib/src/root.zig', 'fresh\n');
    write('lib/BUILD.kdl', 'x\n');
    const entries = readSources(path.join(dir, 'rules'), path.join(dir, 'lib'));
    assert.deepEqual(
      entries.map((e) => [e.path, e.data.toString()]),
      [
        ['genrule.zig', 'const x = 1;\n'],
        ['sindri-rule/src/root.zig', 'fresh\n'],
      ],
    );
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});
