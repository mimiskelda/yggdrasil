import { afterAll, beforeAll, beforeEach, expect, test } from 'bun:test';
import { copyFileSync, cpSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';

const root = process.env.SINDRI_WORKSPACE_ROOT ?? join(import.meta.dir, '../../..');
const wasm = join(root, 'sindri-out/libs/zig/plugin-go/plugin-go.wasm');
const rules = join(root, 'libs/zig/build-rules');
const env = { ...process.env, MISE_TRUSTED_CONFIG_PATHS: root };

function pinnedToolchain(source: string, name: string): string {
  const lines = source.split('\n');
  const start = lines.findIndex((line) => line.startsWith(`toolchain "${name}"`));
  if (start < 0) throw new Error(`WORKSPACE.kdl has no toolchain "${name}"`);
  const end = lines.findIndex((line, i) => i > start && line === '}');
  return lines.slice(start, end + 1).join('\n');
}

const go = pinnedToolchain(readFileSync(join(root, 'WORKSPACE.kdl'), 'utf8'), 'go');

function sha256(contents: string): string {
  return new Bun.CryptoHasher('sha256').update(contents).digest('hex');
}

function h1(seed: string): string {
  return `h1:${new Bun.CryptoHasher('sha256').update(seed).digest('base64')}`;
}

function sum(...modules: string[]): string {
  return modules.map((m) => `${m} ${h1(m)}\n${m}/go.mod ${h1(`${m}/go.mod`)}\n`).join('');
}

type Packages = Record<string, string[]>;

const rootInputs = ['go.mod', 'go.sum'];
const workInputs = ['go.work', 'i/go.mod', 'i/go.sum', 'q/go.mod', 'q/go.sum', 'sh/go.mod'];

const rootPackages: Packages = { 'apps/a': ['example.com/m1@v1.0.0'], 'apps/b': ['example.com/m2@v1.0.0', 'example.com/m3@v1.0.0'], 'libs/s': [] };
const workPackages: Packages = { q: ['example.com/m4@v1.0.0'], i: ['example.com/m5@v1.0.0'], sh: [] };

const goMod = (goVersion: string, m3: string) =>
  `module example.com/mono\n\ngo ${goVersion}\n\nrequire (\n\texample.com/m1 v1.0.0\n\texample.com/m2 v1.0.0\n)\n\nrequire example.com/m3 ${m3} // indirect\n`;

const files: Record<string, string> = {
  'WORKSPACE.kdl': `workspace "t"\nrules_dir "rules"\n${go}\nplugin "go" wasm="plugin-go.wasm" {\n    sync {\n        include "**"\n    }\n    affected "**/go.work" "**/go.work.sum" "**/go.mod" "**/go.sum"\n}\n`,
  '.gitignore': '.sindri/\nsindri-out/\n',
  'BUILD.kdl': 'genrule "lock-digest" {\n    srcs "go.sum"\n    outs "lock-digest.txt"\n    cmd "cksum go.sum > lock-digest.txt"\n}\n',
  'go.mod': goMod('1.24', 'v1.0.0'),
  'go.sum': sum('example.com/m1 v1.0.0', 'example.com/m2 v1.0.0', 'example.com/m3 v1.0.0'),
  'apps/a/main.go':
    'package main\n\nimport (\n\t"fmt"\n\n\t"example.com/m1/x"\n\t"example.com/mono/libs/s"\n)\n\nfunc main() {\n\tfmt.Println(x.X(), s.S())\n}\n',
  'apps/a/main_test.go': 'package main\n\nimport "testing"\n\nfunc TestA(t *testing.T) {}\n',
  'apps/b/main.go':
    'package main\n\nimport (\n\t"fmt"\n\n\t"example.com/m2/y"\n\t"example.com/mono/libs/s"\n)\n\nfunc main() {\n\tfmt.Println(y.Y(), s.S())\n}\n',
  'apps/b/main_test.go': 'package main\n\nimport "testing"\n\nfunc TestB(t *testing.T) {}\n',
  'libs/s/s.go': 'package s\n\nfunc S() string {\n\treturn "s"\n}\n',
  'libs/s/s_test.go': 'package s\n\nimport "testing"\n\nfunc TestS(t *testing.T) {}\n',
  'work/go.work': 'go 1.24\n\nuse (\n\t./i\n\t./q\n\t./sh\n)\n',
  'work/q/go.mod': 'module example.com/q\n\ngo 1.24\n\nrequire example.com/m4 v1.0.0\n',
  'work/q/go.sum': sum('example.com/m4 v1.0.0'),
  'work/q/main.go': 'package main\n\nimport (\n\t"example.com/m4/z"\n\t"example.com/sh"\n)\n\nfunc main() {\n\tz.Z(sh.Sh())\n}\n',
  'work/q/main_test.go': 'package main\n\nimport "testing"\n\nfunc TestQ(t *testing.T) {}\n',
  'work/i/go.mod': 'module example.com/i\n\ngo 1.24\n\nrequire example.com/m5 v1.0.0\n',
  'work/i/go.sum': sum('example.com/m5 v1.0.0'),
  'work/i/i.go': 'package i\n\nimport (\n\t"example.com/m5"\n\t"example.com/sh"\n)\n\nvar I = m5.V + sh.Sh()\n',
  'work/sh/go.mod': 'module example.com/sh\n\ngo 1.24\n',
  'work/sh/sh.go': 'package sh\n\nfunc Sh() string {\n\treturn "sh"\n}\n',
};

let dir = '';

function read(path: string): string {
  return readFileSync(join(dir, path), 'utf8');
}

function write(path: string, contents: string) {
  mkdirSync(dirname(join(dir, path)), { recursive: true });
  writeFileSync(join(dir, path), contents);
}

function writeMap(r: string, inputs: string[], packages: Packages) {
  const sorted = [...inputs].sort();
  const digest = sha256(sorted.map((p) => `${p}\0${sha256(read(join(r, p)))}\n`).join(''));
  const entries = Object.fromEntries(
    Object.keys(packages)
      .sort()
      .map((p) => [p, { build: [...packages[p]].sort(), test: [...packages[p]].sort() }]),
  );
  const map = { sindri_go_deps: 1, digest, inputs: sorted, platforms: ['darwin/arm64', 'linux/amd64'], packages: entries };
  write(join(r, 'sindri-go-deps.json'), `${JSON.stringify(map, null, 2)}\n`);
}

function git(...args: string[]) {
  const result = Bun.spawnSync(['git', '-c', 'user.name=t', '-c', 'user.email=t@example.com', ...args], { cwd: dir });
  if (result.exitCode !== 0) throw new Error(`git ${args.join(' ')}: ${result.stderr.toString()}`);
}

function sindri(...args: string[]) {
  const result = Bun.spawnSync([join(root, 'sindri'), ...args, '--cwd', dir], { cwd: root, env });
  return { code: result.exitCode, out: result.stdout.toString(), err: result.stderr.toString() };
}

type PluginInput = { plugin: string; files: string[]; named_targets: string[]; targets: string[]; fallback: string | null };

function affected(): { targets: string[]; plugin: PluginInput | undefined; err: string } {
  const result = sindri('query', '--affected=HEAD', '--allow-empty', '--output=json', '//...');
  if (result.code !== 0) throw new Error(`sindri query exited ${result.code}:\n${result.out}${result.err}`);
  const json = JSON.parse(result.out) as { targets: string[]; affected: { plugin_inputs: PluginInput[] } };
  return { targets: [...json.targets].sort(), plugin: json.affected.plugin_inputs.find((p) => p.plugin === 'go'), err: result.err };
}

const pkg = (p: string, ...names: string[]) => names.map((n) => `//${p}:${n}`);
const rootGoReaders = [
  ...pkg('', 'go-deps', 'go-deps-check'),
  ...pkg('apps/a', 'a', 'test', 'vet'),
  ...pkg('apps/b', 'b', 'test', 'vet'),
  ...pkg('libs/s', 's', 'test', 'vet'),
];
const sorted = (labels: string[]) => [...labels].sort();

beforeAll(() => {
  const build = Bun.spawnSync([join(root, 'sindri'), 'build', '//libs/zig/plugin-go:wasm'], { cwd: root, env, stderr: 'inherit' });
  if (build.exitCode !== 0) throw new Error(`sindri build //libs/zig/plugin-go:wasm exited ${build.exitCode}`);
  dir = mkdtempSync(join(tmpdir(), 'plugin-go-affected-'));
  for (const [path, contents] of Object.entries(files)) write(path, contents);
  copyFileSync(wasm, join(dir, 'plugin-go.wasm'));
  cpSync(rules, join(dir, 'rules'), { recursive: true, filter: (src) => !/\/(BUILD\.kdl|testdata)$/.test(src) });
  writeMap('', rootInputs, rootPackages);
  writeMap('work', workInputs, workPackages);
  const synced = sindri('sync');
  if (synced.code !== 0) throw new Error(`sindri sync exited ${synced.code}:\n${synced.out}${synced.err}`);
  git('init', '-q', '-b', 'main');
  git('add', '-A');
  git('commit', '-q', '-m', 'base');
}, 300_000);

beforeEach(() => {
  git('reset', '-q', '--hard', 'HEAD');
  git('clean', '-q', '-fd');
});

afterAll(() => rmSync(dir, { recursive: true, force: true }));

test('the base commit has every expected Go target', () => {
  const all = sindri('query', '//...');
  expect(all.code).toBe(0);
  const labels = all.out.split('\n').filter((line) => line.startsWith('//'));
  expect(labels).toEqual(
    sorted([
      ...pkg('', 'go-workspace', 'go-deps', 'go-deps-check', 'lock-digest'),
      ...pkg('apps/a', 'a', 'test', 'vet', 'fmt', 'fmt-check'),
      ...pkg('apps/b', 'b', 'test', 'vet', 'fmt', 'fmt-check'),
      ...pkg('libs/s', 's', 'test', 'vet', 'fmt', 'fmt-check'),
      ...pkg('work', 'go-workspace', 'go-deps', 'go-deps-check'),
      ...pkg('work/q', 'q', 'test', 'vet', 'fmt', 'fmt-check'),
      ...pkg('work/i', 'i', 'vet', 'fmt', 'fmt-check'),
      ...pkg('work/sh', 'sh', 'vet', 'fmt', 'fmt-check'),
    ]),
  );
}, 300_000);

test('bumping a module only b reaches affects only b and what reads go.sum outside Go packages', () => {
  write('go.mod', goMod('1.24', 'v1.1.0'));
  write('go.sum', sum('example.com/m1 v1.0.0', 'example.com/m2 v1.0.0', 'example.com/m3 v1.1.0'));
  writeMap('', rootInputs, { ...rootPackages, 'apps/b': ['example.com/m2@v1.0.0', 'example.com/m3@v1.1.0'] });
  const result = affected();
  expect(result.targets).toEqual(sorted([...pkg('', 'go-deps', 'go-deps-check', 'lock-digest'), ...pkg('apps/b', 'b', 'test', 'vet')]));
  expect(result.plugin?.fallback).toBeNull();
}, 300_000);

test('a go.sum line no package uses, with the map regenerated, affects no Go package target', () => {
  write('go.sum', read('go.sum') + `example.com/unused v0.1.0/go.mod ${h1('unused')}\n`);
  writeMap('', rootInputs, rootPackages);
  const result = affected();
  expect(result.targets).toEqual(sorted(pkg('', 'go-deps', 'go-deps-check', 'lock-digest')));
  expect(result.plugin?.fallback).toBeNull();
}, 300_000);

test('a stale map falls back to every target that reads go.sum', () => {
  write('go.sum', read('go.sum') + `example.com/unused v0.1.0/go.mod ${h1('unused')}\n`);
  const result = affected();
  expect(result.targets).toEqual(sorted([...rootGoReaders, ...pkg('', 'go-workspace', 'lock-digest')]));
  expect(result.plugin?.fallback).toContain('sindri-go-deps.json at head');
  expect(result.plugin?.fallback).toContain('stale');
  expect(result.err).toContain('note: --affected: plugin "go"');
}, 300_000);

test('a map missing at head falls back to every target that reads go.sum', () => {
  write('go.sum', read('go.sum') + `example.com/unused v0.1.0/go.mod ${h1('unused')}\n`);
  rmSync(join(dir, 'sindri-go-deps.json'));
  const result = affected();
  expect(result.targets).toEqual(sorted([...rootGoReaders, ...pkg('', 'go-workspace', 'lock-digest')]));
  expect(result.plugin?.fallback).toContain('does not exist');
}, 300_000);

test('a go directive change affects every Go target of the module', () => {
  write('go.mod', goMod('1.25', 'v1.0.0'));
  writeMap('', rootInputs, rootPackages);
  const result = affected();
  expect(result.targets).toEqual(sorted(rootGoReaders));
  expect(result.plugin?.fallback).toBeNull();
}, 300_000);

test('editing a library source affects the library and its dependents as usual', () => {
  write('libs/s/s.go', 'package s\n\nfunc S() string {\n\treturn "t"\n}\n');
  const result = affected();
  expect(result.targets).toEqual(
    sorted([
      '//:go-deps',
      '//:go-deps-check',
      ...pkg('libs/s', 's', 'test', 'vet', 'fmt', 'fmt-check'),
      ...pkg('apps/a', 'a', 'test', 'vet'),
      ...pkg('apps/b', 'b', 'test', 'vet'),
    ]),
  );
  expect(result.plugin).toBeUndefined();
}, 300_000);

test('a bump in one go.work module affects only that module', () => {
  write('work/q/go.mod', 'module example.com/q\n\ngo 1.24\n\nrequire example.com/m4 v1.1.0\n');
  write('work/q/go.sum', sum('example.com/m4 v1.1.0'));
  writeMap('work', workInputs, { ...workPackages, q: ['example.com/m4@v1.1.0'] });
  const result = affected();
  expect(result.targets).toEqual(sorted([...pkg('work', 'go-deps', 'go-deps-check'), ...pkg('work/q', 'q', 'test', 'vet')]));
  expect(result.plugin?.fallback).toBeNull();
}, 300_000);
