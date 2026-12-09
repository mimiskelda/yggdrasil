import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { test } from 'node:test';
import { type Entry, archive, contentHash, isPackaged, readSources, untar } from './rules-archive.ts';

const text = (s: string) => Buffer.from(s, 'utf8');
const sources: Entry[] = [
  { path: 'scripts/run.ts', mode: 0o755, data: text('console.log(1)\n') },
  { path: 'genrule.zig', mode: 0o644, data: text('pub const rule = 1;\n') },
  { path: 'sindri-rule/src/root.zig', mode: 0o644, data: text('pub const protocol_version = 3;\n') },
  { path: 'zig_rule.zig', mode: 0o644, data: text('const x = 1;\n') },
];

test('the archive carries the Zig rules, the Zig rule library sources and the scripts only', () => {
  const packaged = ['concat_files.zig', 'sindri-rule/src/root.zig', 'sindri-rule/src/protocol.zig', 'scripts/buf-generate.ts', 'scripts/nested/helper.ts'];
  const left = [
    'README.md',
    'CHANGELOG.md',
    'docs.md',
    'BUILD.kdl',
    'release-please.json',
    'tsconfig.json',
    'rules-archive.ts',
    'rule-script.mjs',
    'testdata/parity/genrule/copy.json',
    'zig-tests/build.zig',
    'sindri-rule/build.zig',
    'sindri-rule/README.md',
    'sindri-rule/src/testdata/x.zig',
    'consumer.test.ts',
    'zig.test.mjs',
    'genrule.roc',
    'platform/Rule.roc',
    'testdata/consumer/BUILD.fixture.kdl',
    'scripts/.cache/x',
  ];
  for (const rel of packaged) assert.ok(isPackaged(rel), rel);
  for (const rel of left) assert.ok(!isPackaged(rel), rel);
});

test('the same inputs give the same bytes, whatever their order', () => {
  const a = archive(sources);
  const b = archive(sources.toReversed());
  assert.deepEqual(a, b);
});

test('entries are sorted, owned by 0:0 at mtime 0, with modes 0644 or 0755, under no gzip name or time', () => {
  const bytes = archive(sources);
  assert.deepEqual([...bytes.subarray(3, 8)], [0, 0, 0, 0, 0]);
  const files = untar(bytes);
  assert.deepEqual([...files.keys()], ['genrule.zig', 'scripts/run.ts', 'sindri-rule/src/root.zig', 'zig_rule.zig']);
  assert.equal(files.get('scripts/run.ts')!.mode, 0o755);
  assert.equal(files.get('genrule.zig')!.mode, 0o644);

  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'rules-archive-'));
  try {
    const file = path.join(dir, 'a.tar.gz');
    fs.writeFileSync(file, bytes);
    const listing = spawnSync('tar', ['-tvzf', file], { encoding: 'utf8' });
    assert.equal(listing.status, 0, listing.stderr);
    for (const line of listing.stdout.trim().split('\n')) assert.match(line, /^-rw[-x]r-[-x]r-[-x] +0(\/| +)0 /);
    assert.equal(spawnSync('tar', ['-xzf', file, '-C', dir]).status, 0);
    assert.equal(fs.readFileSync(path.join(dir, 'sindri-rule', 'src', 'root.zig'), 'utf8'), 'pub const protocol_version = 3;\n');
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('an archive with a Roc file in it is refused', () => {
  assert.throws(
    () => archive([...sources, { path: 'scripts/old.roc', mode: 0o644, data: text('app [rule] {}\n') }]),
    /scripts\/old\.roc: a rules archive holds Zig rules only/,
  );
});

test('the content hash names every packaged source and its mode', () => {
  const base = contentHash(sources);
  assert.match(base, /^[0-9a-f]{64}$/);
  assert.equal(contentHash(sources.toReversed()), base);
  const changed = (i: number, entry: Partial<Entry>) => sources.map((s, j) => (j === i ? { ...s, ...entry } : s));
  assert.notEqual(contentHash(changed(0, { data: text('console.log(2)\n') })), base);
  assert.notEqual(contentHash(changed(0, { mode: 0o644 })), base);
  assert.notEqual(contentHash(changed(3, { path: 'other_rule.zig' })), base);
  assert.notEqual(contentHash(sources.slice(1)), base);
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
    write('scripts/run.ts', 'x\n', 0o755);
    write('README.md', '# r\n');
    write('lib/src/root.zig', 'pub const protocol_version = 3;\n');
    write('lib/build.zig', 'x\n');
    fs.symlinkSync('lib', path.join(dir, 'sindri-rule'));
    write('concat_files.zig', 'const x = 1;\n');
    const hash = () => contentHash(readSources(dir));
    const before = hash();
    assert.deepEqual(
      readSources(dir).map((e) => [e.path, e.mode]),
      [
        ['concat_files.zig', 0o644],
        ['scripts/run.ts', 0o755],
        ['sindri-rule/src/root.zig', 0o644],
      ],
    );
    write('CHANGELOG.md', '## 1.0.0\n');
    write('README.md', '# edited\n');
    write('genrule.test.mjs', 'test\n');
    write('genrule.roc', 'app, edited\n');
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
