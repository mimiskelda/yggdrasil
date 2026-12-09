import { afterAll, beforeAll, beforeEach, expect, test } from 'bun:test';
import { copyFileSync, cpSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';

const root = process.env.SINDRI_WORKSPACE_ROOT ?? join(import.meta.dir, '../../..');
const wasm = join(root, 'sindri-out/libs/zig/plugin-go/plugin-go.wasm');
const rules = join(root, 'libs/zig/build-rules');
const buildEnv = { ...process.env, MISE_TRUSTED_CONFIG_PATHS: root };

function pinnedToolchain(source: string, name: string): string {
  const lines = source.split('\n');
  const start = lines.findIndex((line) => line.startsWith(`toolchain "${name}"`));
  if (start < 0) throw new Error(`WORKSPACE.kdl has no toolchain "${name}"`);
  const end = lines.findIndex((line, i) => i > start && line === '}');
  return lines.slice(start, end + 1).join('\n');
}

const go = pinnedToolchain(readFileSync(join(root, 'WORKSPACE.kdl'), 'utf8'), 'go');

const pins = {
  uuid150: 'github.com/google/uuid v1.5.0 h1:1p67kYwdtXjb0gL0BPiP1Av9wiZPo5A8z2cWkTZ+eyU=',
  uuid150Mod: 'github.com/google/uuid v1.5.0/go.mod h1:TIyPZe4MgqvfeYDBFedMoGGpEw/LqOeaOT+nhxU+yHo=',
  uuid160: 'github.com/google/uuid v1.6.0 h1:NIvaJDMOsjHA8n1jAhLSgzrAzy1Hgr+hNrb57e+94F0=',
  uuid160Mod: 'github.com/google/uuid v1.6.0/go.mod h1:TIyPZe4MgqvfeYDBFedMoGGpEw/LqOeaOT+nhxU+yHo=',
  text: 'golang.org/x/text v0.0.0-20170915032832-14c0d48ead0c h1:qgOY6WgZOaTkIIMiVjBQcw93ERBE4m30iBm00nkL0i8=',
  textMod: 'golang.org/x/text v0.0.0-20170915032832-14c0d48ead0c/go.mod h1:NqM8EUOU14njkJ3fqMW+pc6Ldnwhi/IjpwHt7yyuwOQ=',
  qr: 'rsc.io/qr v0.2.0 h1:6vBLea5/NRMVTz8V66gipeLycZMl/+UlFmk8DvqQ6WY=',
  qrMod: 'rsc.io/qr v0.2.0/go.mod h1:IF+uZjkb9fqyeF/4tlBoynqmQxUoPfWEKh921coOuXs=',
  quote300: 'rsc.io/quote/v3 v3.0.0 h1:OEIXClZHFMyx5FdatYfxxpNEvxTqHlu5PNdla+vSYGg=',
  quote300Mod: 'rsc.io/quote/v3 v3.0.0/go.mod h1:yEA65RcK8LyAZtP9Kv3t0HmxON59tX3rD+tICJqUlj0=',
  quote310: 'rsc.io/quote/v3 v3.1.0 h1:9JKUTTIUgS6kzR9mK1YuGKv6Nl+DijDNIc0ghT58FaY=',
  quote310Mod: 'rsc.io/quote/v3 v3.1.0/go.mod h1:yEA65RcK8LyAZtP9Kv3t0HmxON59tX3rD+tICJqUlj0=',
  sampler130: 'rsc.io/sampler v1.3.0 h1:7uVkIFmeBqHfdjD+gZwtXXI+RODJ2Wc4O7MPEh/QiW4=',
  sampler130Mod: 'rsc.io/sampler v1.3.0/go.mod h1:T1hPZKmBbMNahiBKFy5HrXp6adAjACjK9JXDnKaTXpA=',
  sampler131: 'rsc.io/sampler v1.3.1 h1:F0c3J2nQCdk9ODsNhU3sElnvPIxM/xV1c/qZuAeZmac=',
  sampler131Mod: 'rsc.io/sampler v1.3.1/go.mod h1:T1hPZKmBbMNahiBKFy5HrXp6adAjACjK9JXDnKaTXpA=',
};

const lines = (...entries: string[]) => entries.map((e) => `${e}\n`).join('');

const rootGoMod = (o: { goVersion?: string; uuid?: string; sampler?: string } = {}) =>
  `module example.com/mono\n\ngo ${o.goVersion ?? '1.24'}\n\nrequire (\n\tgithub.com/google/uuid ${o.uuid ?? 'v1.6.0'}\n\trsc.io/quote/v3 v3.1.0\n)\n\nrequire (\n\tgolang.org/x/text v0.0.0-20170915032832-14c0d48ead0c // indirect\n\trsc.io/sampler ${o.sampler ?? 'v1.3.0'} // indirect\n)\n`;

const rootGoSum = lines(pins.uuid160, pins.uuid160Mod, pins.text, pins.textMod, pins.quote310, pins.quote310Mod, pins.sampler130, pins.sampler130Mod);

const quoteGoMod = (o: { quote?: string; sampler?: string } = {}) =>
  `module example.com/q\n\ngo 1.24\n\nrequire rsc.io/quote/v3 ${o.quote ?? 'v3.1.0'}\n\nrequire (\n\tgolang.org/x/text v0.0.0-20170915032832-14c0d48ead0c // indirect\n\trsc.io/sampler ${o.sampler ?? 'v1.3.0'} // indirect\n)\n`;

const quoteGoSum = lines(pins.text, pins.textMod, pins.quote310, pins.quote310Mod, pins.sampler130, pins.sampler130Mod);
const idsGoSum = lines(pins.uuid160, pins.uuid160Mod);

const files: Record<string, string> = {
  'WORKSPACE.kdl': `workspace "t"\nrules_dir "rules"\n${go}\nplugin "go" wasm="plugin-go.wasm" {\n    sync {\n        include "**"\n    }\n    store "go_modules" lockfile="go.sum"\n    store "go_work_modules" lockfile="work/q/go.sum" {\n        lockfile "work/i/go.sum"\n    }\n    affected "**/go.work" "**/go.work.sum" "**/go.mod" "**/go.sum"\n}\n`,
  '.gitignore': '.sindri/\nsindri-out/\n',
  'BUILD.kdl': 'genrule "lock-digest" {\n    srcs "go.sum"\n    outs "lock-digest.txt"\n    cmd "cksum go.sum > lock-digest.txt"\n}\n',
  'go.mod': rootGoMod(),
  'go.sum': rootGoSum,
  'apps/a/main.go':
    'package main\n\nimport (\n\t"fmt"\n\n\t"example.com/mono/libs/s"\n\t"github.com/google/uuid"\n)\n\nfunc main() {\n\tfmt.Println(uuid.NewString(), s.S())\n}\n',
  'apps/a/main_test.go': 'package main\n\nimport "testing"\n\nfunc TestA(t *testing.T) {}\n',
  'apps/b/main.go':
    'package main\n\nimport (\n\t"fmt"\n\n\t"example.com/mono/libs/greet"\n\t"example.com/mono/libs/s"\n)\n\nfunc main() {\n\tfmt.Println(greet.Hello(), s.S())\n}\n',
  'apps/b/main_test.go': 'package main\n\nimport "testing"\n\nfunc TestB(t *testing.T) {}\n',
  'libs/greet/greet.go': 'package greet\n\nimport "rsc.io/quote/v3"\n\nfunc Hello() string {\n\treturn quote.HelloV3()\n}\n',
  'libs/s/s.go': 'package s\n\nfunc S() string {\n\treturn "s"\n}\n',
  'libs/s/s_test.go': 'package s\n\nimport "testing"\n\nfunc TestS(t *testing.T) {}\n',
  'work/go.work': 'go 1.24\n\nuse (\n\t./i\n\t./q\n\t./sh\n)\n',
  'work/q/go.mod': quoteGoMod(),
  'work/q/go.sum': quoteGoSum,
  'work/q/main.go':
    'package main\n\nimport (\n\t"fmt"\n\n\t"example.com/sh"\n\t"rsc.io/quote/v3"\n)\n\nfunc main() {\n\tfmt.Println(quote.HelloV3(), sh.Sh())\n}\n',
  'work/q/main_test.go': 'package main\n\nimport "testing"\n\nfunc TestQ(t *testing.T) {}\n',
  'work/i/go.mod': 'module example.com/i\n\ngo 1.24\n\nrequire github.com/google/uuid v1.6.0\n',
  'work/i/go.sum': idsGoSum,
  'work/i/i.go': 'package i\n\nimport (\n\t"example.com/sh"\n\t"github.com/google/uuid"\n)\n\nvar I = uuid.NewString() + sh.Sh()\n',
  'work/sh/go.mod': 'module example.com/sh\n\ngo 1.24\n',
  'work/sh/sh.go': 'package sh\n\nfunc Sh() string {\n\treturn "sh"\n}\n',
};

let scratch = '';
let dir = '';
let store = '';
let base = '';

function sindriEnv() {
  return { ...buildEnv, SINDRI_CACHE_DIR: store, SINDRI_REMOTE_CACHE: '' };
}

function write(path: string, contents: string) {
  mkdirSync(dirname(join(dir, path)), { recursive: true });
  writeFileSync(join(dir, path), contents);
}

function git(...args: string[]) {
  const result = Bun.spawnSync(['git', '-c', 'user.name=t', '-c', 'user.email=t@example.com', ...args], { cwd: dir });
  if (result.exitCode !== 0) throw new Error(`git ${args.join(' ')}: ${result.stderr.toString()}`);
  return result.stdout.toString().trim();
}

function sindri(...args: string[]) {
  const result = Bun.spawnSync([join(root, 'sindri'), ...args, '--cwd', dir], { cwd: root, env: sindriEnv() });
  return { code: result.exitCode, out: result.stdout.toString(), err: result.stderr.toString() };
}

function materialised(): string[] {
  const toolchains = join(store, 'toolchains');
  if (!existsSync(toolchains)) return [];
  return readdirSync(toolchains, { withFileTypes: true })
    .filter((e) => e.isDirectory() && existsSync(join(toolchains, e.name, 'cache/download')))
    .map((e) => e.name)
    .sort();
}

type PluginInput = { plugin: string; files: string[]; packages: string[]; named_targets: string[]; targets: string[]; fallback: string | null; rounds: number };
type Affected = { targets: string[]; plugin: PluginInput | undefined; err: string };

function query(): Affected {
  const result = sindri('query', '--affected=HEAD', '--allow-empty', '--output=json', '//...');
  if (result.code !== 0) throw new Error(`sindri query exited ${result.code}:\n${result.out}${result.err}`);
  const json = JSON.parse(result.out) as { targets: string[]; affected: { plugin_inputs: PluginInput[] } };
  return { targets: [...json.targets].sort(), plugin: json.affected.plugin_inputs.find((p) => p.plugin === 'go'), err: result.err };
}

function timed(name: string): Affected {
  const before = materialised();
  const t0 = performance.now();
  const cold = query();
  const t1 = performance.now();
  const warm = query();
  const t2 = performance.now();
  const added = materialised().filter((s) => !before.includes(s)).length;
  console.log(`timing ${name}: first ${(t1 - t0).toFixed(0)} ms (${added} store(s) materialised), second ${(t2 - t1).toFixed(0)} ms`);
  expect(warm.targets).toEqual(cold.targets);
  expect(warm.plugin?.fallback ?? null).toEqual(cold.plugin?.fallback ?? null);
  return cold;
}

const pkg = (p: string, ...names: string[]) => names.map((n) => `//${p}:${n}`);
const sorted = (labels: string[]) => [...labels].sort();

const rootGoReaders = [
  ...pkg('apps/a', 'a', 'test', 'vet'),
  ...pkg('apps/b', 'b', 'test', 'vet'),
  ...pkg('libs/greet', 'greet', 'vet'),
  ...pkg('libs/s', 's', 'test', 'vet'),
];
const workGoReaders = [...pkg('work/q', 'q', 'test', 'vet'), ...pkg('work/i', 'i', 'vet'), ...pkg('work/sh', 'sh', 'vet')];

beforeAll(() => {
  const build = Bun.spawnSync([join(root, 'sindri'), 'build', '//libs/zig/plugin-go:wasm'], { cwd: root, env: buildEnv, stderr: 'inherit' });
  if (build.exitCode !== 0) throw new Error(`sindri build //libs/zig/plugin-go:wasm exited ${build.exitCode}`);
  scratch = mkdtempSync(join(tmpdir(), 'plugin-go-affected-'));
  dir = join(scratch, 'repo');
  store = join(scratch, 'store');
  for (const [path, contents] of Object.entries(files)) write(path, contents);
  copyFileSync(wasm, join(dir, 'plugin-go.wasm'));
  cpSync(rules, join(dir, 'rules'), { recursive: true, filter: (src) => !/\/(BUILD\.kdl|testdata)$/.test(src) });
  const synced = sindri('sync');
  if (synced.code !== 0) throw new Error(`sindri sync exited ${synced.code}:\n${synced.out}${synced.err}`);
  git('init', '-q', '-b', 'main');
  git('add', '-A');
  git('commit', '-q', '-m', 'base');
  base = git('rev-parse', 'HEAD');
}, 600_000);

beforeEach(() => {
  git('reset', '-q', '--hard', base);
  git('clean', '-q', '-fd');
});

afterAll(() => {
  if (!scratch) return;
  Bun.spawnSync(['chmod', '-R', 'u+w', scratch]);
  rmSync(scratch, { recursive: true, force: true });
});

test('the base commit has every expected Go target', () => {
  const all = sindri('query', '//...');
  expect(all.code).toBe(0);
  const labels = all.out.split('\n').filter((line) => line.startsWith('//'));
  expect(labels).toEqual(
    sorted([
      ...pkg('', 'go-workspace', 'lock-digest'),
      ...pkg('apps/a', 'a', 'test', 'vet', 'fmt', 'fmt-check'),
      ...pkg('apps/b', 'b', 'test', 'vet', 'fmt', 'fmt-check'),
      ...pkg('libs/greet', 'greet', 'vet', 'fmt', 'fmt-check'),
      ...pkg('libs/s', 's', 'test', 'vet', 'fmt', 'fmt-check'),
      ...pkg('work', 'go-workspace'),
      ...pkg('work/q', 'q', 'test', 'vet', 'fmt', 'fmt-check'),
      ...pkg('work/i', 'i', 'vet', 'fmt', 'fmt-check'),
      ...pkg('work/sh', 'sh', 'vet', 'fmt', 'fmt-check'),
    ]),
  );
}, 300_000);

test('editing a library source affects it and its dependents without loading the plugin or materialising a store', () => {
  write('libs/s/s.go', 'package s\n\nfunc S() string {\n\treturn "t"\n}\n');
  const result = timed('root .go edit');
  expect(result.targets).toEqual(
    sorted([...pkg('libs/s', 's', 'test', 'vet', 'fmt', 'fmt-check'), ...pkg('apps/a', 'a', 'test', 'vet'), ...pkg('apps/b', 'b', 'test', 'vet')]),
  );
  expect(result.plugin).toBeUndefined();
  expect(materialised()).toEqual([]);
}, 300_000);

test('editing a go.work module source affects it and its dependents without materialising a store', () => {
  write('work/sh/sh.go', 'package sh\n\nfunc Sh() string {\n\treturn "t"\n}\n');
  const result = timed('go.work .go edit');
  expect(result.targets).toEqual(
    sorted([...pkg('work/sh', 'sh', 'vet', 'fmt', 'fmt-check'), ...pkg('work/q', 'q', 'test', 'vet'), ...pkg('work/i', 'i', 'vet')]),
  );
  expect(result.plugin).toBeUndefined();
  expect(materialised()).toEqual([]);
}, 300_000);

test('bumping a directly imported module affects only its importer and what reads go.sum outside Go packages', () => {
  write('go.mod', rootGoMod({ uuid: 'v1.5.0' }));
  write('go.sum', rootGoSum.replace(lines(pins.uuid160, pins.uuid160Mod), lines(pins.uuid150, pins.uuid150Mod)));
  const result = timed('root uuid bump');
  expect(result.targets).toEqual(sorted([...pkg('', 'lock-digest'), ...pkg('apps/a', 'a', 'test', 'vet')]));
  expect(result.plugin?.fallback).toBeNull();
  expect(result.plugin?.rounds).toBeGreaterThan(0);
  expect(materialised().length).toBeGreaterThan(0);
}, 600_000);

test('bumping a module reached only transitively affects the packages that reach it and their dependents', () => {
  write('go.mod', rootGoMod({ sampler: 'v1.3.1' }));
  write('go.sum', rootGoSum.replace(lines(pins.sampler130, pins.sampler130Mod), lines(pins.sampler130Mod, pins.sampler131, pins.sampler131Mod)));
  const result = timed('root sampler bump');
  expect(result.targets).toEqual(sorted([...pkg('', 'lock-digest'), ...pkg('libs/greet', 'greet', 'vet'), ...pkg('apps/b', 'b', 'test', 'vet')]));
  expect(result.plugin?.fallback).toBeNull();
}, 600_000);

test('adding or removing go.sum pins of a module no package reaches affects no Go target', () => {
  write('go.sum', rootGoSum + lines(pins.qr, pins.qrMod));
  const added = timed('root unused pins added');
  expect(added.targets).toEqual(pkg('', 'lock-digest'));
  expect(added.plugin?.fallback).toBeNull();

  git('commit', '-q', '-am', 'pin rsc.io/qr');
  write('go.sum', rootGoSum);
  const removed = timed('root unused pins removed');
  expect(removed.targets).toEqual(pkg('', 'lock-digest'));
  expect(removed.plugin?.fallback).toBeNull();
}, 600_000);

test('removing the zip pin of a directly imported module affects its importer', () => {
  write('go.sum', rootGoSum.replace(lines(pins.uuid160), ''));
  const result = timed('root zip pin removed');
  expect(result.targets).toEqual(sorted([...pkg('', 'lock-digest'), ...pkg('apps/a', 'a', 'test', 'vet')]));
  expect(result.plugin?.fallback).toBeNull();
}, 600_000);

test('a store that cannot be installed falls back to every target that reads go.sum', () => {
  write('go.sum', rootGoSum.replace(pins.uuid160, pins.uuid160.replace('h1:NIvaJDMO', 'h1:AAAAAAAA')));
  const result = timed('root wrong h1');
  expect(result.targets).toEqual(sorted([...rootGoReaders, ...pkg('', 'go-workspace', 'lock-digest')]));
  expect(result.plugin?.fallback).toContain('check failed: github.com/google/uuid v1.6.0');
  expect(result.err).toContain('every target that reads it is affected');
}, 600_000);

test('a go directive change affects every Go target of the module', () => {
  write('go.mod', rootGoMod({ goVersion: '1.25' }));
  const result = timed('root go directive');
  expect(result.targets).toEqual(sorted(rootGoReaders));
  expect(result.plugin?.fallback).toBeNull();
}, 600_000);

test('bumping a directly imported module in one go.work module affects only that module', () => {
  write('work/q/go.mod', quoteGoMod({ quote: 'v3.0.0' }));
  write('work/q/go.sum', quoteGoSum.replace(lines(pins.quote310, pins.quote310Mod), lines(pins.quote300, pins.quote300Mod)));
  const result = timed('go.work quote bump');
  expect(result.targets).toEqual(sorted(pkg('work/q', 'q', 'test', 'vet')));
  expect(result.plugin?.fallback).toBeNull();
}, 600_000);

test('bumping a module one go.work module reaches only transitively affects only that module', () => {
  write('work/q/go.mod', quoteGoMod({ sampler: 'v1.3.1' }));
  write('work/q/go.sum', quoteGoSum.replace(lines(pins.sampler130, pins.sampler130Mod), lines(pins.sampler130Mod, pins.sampler131, pins.sampler131Mod)));
  const result = timed('go.work sampler bump');
  expect(result.targets).toEqual(sorted(pkg('work/q', 'q', 'test', 'vet')));
  expect(result.plugin?.fallback).toBeNull();
}, 600_000);

test('adding or removing go.sum pins no go.work package reaches affects no target', () => {
  write('work/i/go.sum', idsGoSum + lines(pins.qr, pins.qrMod));
  const added = timed('go.work unused pins added');
  expect(added.targets).toEqual([]);
  expect(added.plugin?.fallback).toBeNull();

  git('commit', '-q', '-am', 'pin rsc.io/qr');
  write('work/i/go.sum', idsGoSum);
  const removed = timed('go.work unused pins removed');
  expect(removed.targets).toEqual([]);
  expect(removed.plugin?.fallback).toBeNull();
}, 600_000);

test('a go.work store that cannot be installed falls back to every target that reads the lock files', () => {
  write('work/i/go.sum', idsGoSum.replace(pins.uuid160, pins.uuid160.replace('h1:NIvaJDMO', 'h1:AAAAAAAA')));
  const result = timed('go.work wrong h1');
  expect(result.targets).toEqual(sorted([...workGoReaders, ...pkg('work', 'go-workspace')]));
  expect(result.plugin?.fallback).toContain('check failed: github.com/google/uuid v1.6.0');
  expect(result.err).toContain('every target that reads it is affected');
}, 600_000);
