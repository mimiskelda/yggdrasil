import { afterAll, beforeAll, beforeEach, expect, test } from 'bun:test';
import { copyFileSync, cpSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';

const root = process.env.SINDRI_WORKSPACE_ROOT ?? join(import.meta.dir, '../../..');
const wasm = join(root, 'sindri-out/libs/zig/plugin-typescript/plugin-typescript.wasm');
const rules = join(root, 'libs/zig/build-rules');
const buildEnv = { ...process.env, MISE_TRUSTED_CONFIG_PATHS: root };

function pinnedToolchain(source: string, name: string): string {
  const lines = source.split('\n');
  const start = lines.findIndex((line) => line.startsWith(`toolchain "${name}"`));
  if (start < 0) throw new Error(`WORKSPACE.kdl has no toolchain "${name}"`);
  const end = lines.findIndex((line, i) => i > start && line === '}');
  return lines.slice(start, end + 1).join('\n');
}

const bun = pinnedToolchain(readFileSync(join(root, 'WORKSPACE.kdl'), 'utf8'), 'bun');

const entry = (id: string, integrity: string, meta = '{}') => `["${id}", "", ${meta}, "sha512-${integrity}"]`;

const lock = (o: { version?: number; ms?: string; ansi?: string; bDeps?: string; extra?: string } = {}) => `{
  "lockfileVersion": ${o.version ?? 1},
  "workspaces": {
    "": {
      "name": "t",
      "devDependencies": { "typescript": "^5" },
    },
    "apps/a": {
      "name": "@t/a",
      "dependencies": { "@t/lib": "workspace:*", "left-pad": "^1" },
    },
    "apps/b": {
      "name": "@t/b",
      "dependencies": { ${o.bDeps ?? '"chalk": "^5"'} },
    },
    "libs/lib": {
      "name": "@t/lib",
      "dependencies": { "ms": "^2" },
    },
  },
  "packages": {
    "@t/lib": ["@t/lib@workspace:libs/lib"],
    "ansi": ${entry(`ansi@${o.ansi ?? '6.0.0'}`, 'ansi')},
    "chalk": ${entry('chalk@5.0.0', 'chalk', '{ "dependencies": { "ansi": "^6" } }')},
    "left-pad": ${entry('left-pad@1.3.0', 'leftpad')},
    "ms": ${entry(`ms@${o.ms ?? '2.1.3'}`, 'ms')},
    "typescript": ${entry('typescript@5.9.3', 'ts')},${o.extra ?? ''}
  }
}
`;

const rootManifest = '{\n  "name": "t",\n  "private": true,\n  "workspaces": ["apps/*", "libs/*"],\n  "devDependencies": { "typescript": "^5" }\n}\n';

const genrule = 'genrule "test" {\n    deps "//:bun-workspace"\n    outs "t.txt"\n    cmd "true"\n}\n';

const files: Record<string, string> = {
  'WORKSPACE.kdl': `workspace "t"\nrules_dir "rules"\n${bun}\nplugin "typescript" wasm="plugin-typescript.wasm" {\n    sync {\n        include "**"\n    }\n    affected "**/bun.lock" "**/package.json"\n}\n`,
  '.gitignore': '.sindri/\nsindri-out/\n',
  'BUILD.kdl': '',
  'package.json': rootManifest,
  'bun.lock': lock(),
  'bunfig.toml': '[install]\nexact = true\n',
  'apps/a/package.json': '{ "name": "@t/a", "dependencies": { "@t/lib": "workspace:*", "left-pad": "^1" } }\n',
  'apps/a/index.ts': "import { lib } from '@t/lib';\n\nexport const a = lib + 1;\n",
  'apps/a/BUILD.kdl': genrule,
  'apps/b/package.json': '{ "name": "@t/b", "dependencies": { "chalk": "^5" } }\n',
  'apps/b/index.ts': 'export const b = 1;\n',
  'apps/b/BUILD.kdl': genrule,
  'libs/lib/package.json': '{ "name": "@t/lib", "dependencies": { "ms": "^2" } }\n',
  'libs/lib/index.ts': 'export const lib = 1;\n',
  'libs/lib/BUILD.kdl': genrule,
};

let scratch = '';
let dir = '';
let store = '';
let base = '';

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
  const result = Bun.spawnSync([join(root, 'sindri'), ...args, '--cwd', dir], {
    cwd: root,
    env: { ...buildEnv, SINDRI_CACHE_DIR: store, SINDRI_REMOTE_CACHE: '' },
  });
  return { code: result.exitCode, out: result.stdout.toString(), err: result.stderr.toString() };
}

type PluginInput = { plugin: string; files: string[]; packages: string[]; named_targets: string[]; targets: string[]; fallback: string | null; rounds: number };
type Affected = { targets: string[]; plugin: PluginInput | undefined; err: string };

function query(): Affected {
  const result = sindri('query', '--affected=HEAD', '--allow-empty', '--output=json', '//...');
  if (result.code !== 0) throw new Error(`sindri query exited ${result.code}:\n${result.out}${result.err}`);
  const json = JSON.parse(result.out) as { targets: string[]; affected: { plugin_inputs: PluginInput[] } };
  return { targets: [...json.targets].sort(), plugin: json.affected.plugin_inputs.find((p) => p.plugin === 'typescript'), err: result.err };
}

const lockReaders = ['//:bun-workspace', '//apps/a:test', '//apps/b:test', '//libs/lib:test'];

beforeAll(() => {
  const build = Bun.spawnSync([join(root, 'sindri'), 'build', '//libs/zig/plugin-typescript:wasm'], { cwd: root, env: buildEnv, stderr: 'inherit' });
  if (build.exitCode !== 0) throw new Error(`sindri build //libs/zig/plugin-typescript:wasm exited ${build.exitCode}`);
  scratch = mkdtempSync(join(tmpdir(), 'plugin-typescript-affected-'));
  dir = join(scratch, 'repo');
  store = join(scratch, 'store');
  for (const [path, contents] of Object.entries(files)) write(path, contents);
  copyFileSync(wasm, join(dir, 'plugin-typescript.wasm'));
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

test('sync writes the bun_workspace target at the root and a ts_library per package', () => {
  expect(readFileSync(join(dir, 'BUILD.kdl'), 'utf8')).toContain('bun_workspace "bun-workspace" {\n    srcs "package.json" "bun.lock" "bunfig.toml"\n}');
  const all = sindri('query', '//...');
  expect(all.code).toBe(0);
  expect(all.out.split('\n').filter((line) => line.startsWith('//'))).toEqual(
    ['//:bun-workspace', '//apps/a:a', '//apps/a:test', '//apps/b:b', '//apps/b:test', '//libs/lib:lib', '//libs/lib:test'].sort(),
  );
}, 300_000);

test('a transitive re-pin in bun.lock affects only the packages whose closure reaches it', () => {
  write('bun.lock', lock({ ansi: '6.0.1' }));
  const result = query();
  expect(result.targets).toEqual(['//apps/b:test']);
  expect(result.plugin?.fallback).toBeNull();
  expect(result.plugin?.packages).toEqual(['apps/b']);
}, 600_000);

test('a re-pin of a workspace library dependency affects the library and the packages that link it', () => {
  write('bun.lock', lock({ ms: '2.1.4' }));
  const result = query();
  expect(result.targets).toEqual(['//apps/a:test', '//libs/lib:test']);
  expect(result.plugin?.fallback).toBeNull();
}, 600_000);

test('adding a dependency to one package affects that package through its manifest and the lock', () => {
  write('apps/b/package.json', '{ "name": "@t/b", "dependencies": { "chalk": "^5", "zod": "^4" } }\n');
  write('bun.lock', lock({ bDeps: '"chalk": "^5", "zod": "^4"', extra: `\n    "zod": ${entry('zod@4.0.0', 'zod')},` }));
  const result = query();
  expect(result.targets).toEqual(['//apps/b:b', '//apps/b:test']);
  expect(result.plugin?.fallback).toBeNull();
}, 600_000);

test('a reformatted root package.json affects nothing, and a changed one every reader', () => {
  write('package.json', JSON.stringify(JSON.parse(rootManifest)));
  const reformatted = query();
  expect(reformatted.targets).toEqual([]);
  expect(reformatted.plugin?.fallback).toBeNull();

  write('package.json', rootManifest.replace('"private": true,', '"private": true,\n  "scripts": { "x": "true" },'));
  const changed = query();
  expect(changed.targets).toEqual(lockReaders);
  expect(changed.plugin?.fallback).toBeNull();
  expect(changed.plugin?.packages).toEqual(['']);
}, 600_000);

test('a lock it cannot attribute falls back to every target that reads it', () => {
  write('bun.lock', lock({ version: 9 }));
  const result = query();
  expect(result.targets).toEqual(lockReaders);
  expect(result.plugin?.fallback).toContain('unsupported lockfileVersion 9');
}, 600_000);
