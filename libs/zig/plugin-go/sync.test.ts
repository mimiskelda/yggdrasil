import { afterAll, beforeAll, expect, test } from 'bun:test';
import { copyFileSync, cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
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

const workspaceKdl = `workspace "t"\nrules_dir "rules"\n${go}\nplugin "go" wasm="plugin-go.wasm" {\n    sync {\n        include "**"\n    }\n}\n`;

function h1(seed: string): string {
  return `h1:${new Bun.CryptoHasher('sha256').update(seed).digest('base64')}`;
}

function sum(...modules: string[]): string {
  return modules.map((m) => `${m} ${h1(m)}\n${m}/go.mod ${h1(`${m}/go.mod`)}\n`).join('');
}

const dirs: string[] = [];

function workspace(files: Record<string, string>): string {
  const dir = mkdtempSync(join(tmpdir(), 'plugin-go-sync-'));
  dirs.push(dir);
  for (const [path, contents] of Object.entries(files)) {
    mkdirSync(dirname(join(dir, path)), { recursive: true });
    writeFileSync(join(dir, path), contents);
  }
  copyFileSync(wasm, join(dir, 'plugin-go.wasm'));
  cpSync(rules, join(dir, 'rules'), { recursive: true, filter: (src) => !/\/(BUILD\.kdl|testdata)$/.test(src) });
  return dir;
}

function sindri(dir: string, ...args: string[]) {
  const result = Bun.spawnSync([join(root, 'sindri'), ...args, '--cwd', dir], { cwd: root, env });
  return { code: result.exitCode, out: result.stdout.toString() + result.stderr.toString() };
}

beforeAll(() => {
  const build = Bun.spawnSync([join(root, 'sindri'), 'build', '//libs/zig/plugin-go:wasm'], { cwd: root, env, stderr: 'inherit' });
  if (build.exitCode !== 0) throw new Error(`sindri build //libs/zig/plugin-go:wasm exited ${build.exitCode}`);
});

afterAll(() => {
  for (const dir of dirs) rmSync(dir, { recursive: true, force: true });
});

const single: Record<string, string> = {
  'WORKSPACE.kdl': workspaceKdl,
  'go.mod': 'module example.com/mono\n\ngo 1.24\n\nrequire (\n\texample.com/one v1.0.0\n\texample.com/two v1.0.0\n)\n',
  'go.sum': sum('example.com/one v1.0.0', 'example.com/two v1.0.0'),
  'apps/one/main.go':
    'package main\n\nimport (\n\t"fmt"\n\n\t"example.com/one/greet"\n\tsh "example.com/mono/libs/shared"\n)\n\nfunc main() {\n\tfmt.Println(greet.Hello(), sh.Name())\n}\n',
  'apps/one/main_test.go': 'package main\n\nimport "testing"\n\nfunc TestMain(t *testing.T) {}\n',
  'apps/two/main.go':
    'package main\n\nimport (\n\t"fmt"\n\n\t"example.com/mono/libs/shared"\n\t"example.com/two/words"\n)\n\nfunc main() {\n\tfmt.Println(words.All(), shared.Name())\n}\n',
  'libs/shared/shared.go': 'package shared\n\nfunc Name() string {\n\treturn "shared"\n}\n',
  'libs/shared/shared_windows.go': '//go:build windows\n\npackage shared\n\nimport "example.com/mono/libs/winonly"\n\nvar _ = winonly.X\n',
  'libs/shared/gen.go': '//go:build ignore\n\npackage main\n\nimport "example.com/mono/libs/genonly"\n\nfunc main() {\n\tgenonly.Run()\n}\n',
  'libs/shared/shared_test.go': 'package shared\n\nimport "testing"\n\nfunc TestName(t *testing.T) {}\n',
  'libs/shared/x_test.go':
    'package shared_test\n\nimport (\n\t"testing"\n\n\t"example.com/mono/libs/shared"\n\t"example.com/mono/libs/testutil"\n)\n\nfunc TestX(t *testing.T) {\n\ttestutil.Check(t, shared.Name())\n}\n',
  'libs/shared/testdata/bad.go': 'package bad\n\nimport "example.com/mono/apps/two"\n',
  'libs/testutil/testutil.go': 'package testutil\n\nimport "testing"\n\nfunc Check(t *testing.T, s string) {}\n',
  'libs/winonly/winonly.go': 'package winonly\n\nvar X = 1\n',
  'libs/genonly/genonly.go': 'package genonly\n\nfunc Run() {}\n',
};

function block(build: string, header: string): string {
  const start = build.indexOf(`${header} {\n`);
  if (start < 0) throw new Error(`no ${header} in\n${build}`);
  return build.slice(start, build.indexOf('\n}\n', start) + 3);
}

test('sync --check reports drift in a single-module workspace, and sync writes its Go targets', () => {
  const dir = workspace(single);

  const drift = sindri(dir, 'sync', '--check');
  expect(drift.code).toBe(1);
  expect(drift.out).toContain('//apps/one:one: + go_binary target');
  expect(drift.out).toContain('//libs/shared:shared: + go_library target');
  expect(drift.out).toContain('//:go-workspace: + go_workspace target');
  expect(drift.out).not.toContain('testdata');

  const synced = sindri(dir, 'sync');
  expect(synced).toMatchObject({ code: 0 });

  const rootBuild = readFileSync(join(dir, 'BUILD.kdl'), 'utf8');
  const ws = block(rootBuild, 'go_workspace "go-workspace"');
  expect(ws).toContain('srcs "go.mod" "go.sum"');
  expect(ws).toContain('deps ":example.com_one_greet" ":example.com_two_words"');
  expect(ws).not.toContain('store');
  expect(block(rootBuild, 'go_third_party "example.com_one_greet"')).toBe(
    'go_third_party "example.com_one_greet" {\n    importpath "example.com/one/greet"\n}\n',
  );
  expect(block(rootBuild, 'go_third_party "example.com_two_words"')).toContain('importpath "example.com/two/words"');
  expect(rootBuild).not.toContain('go_third_party "fmt"');
  expect(rootBuild).not.toContain('example.com_mono');

  const one = readFileSync(join(dir, 'apps/one/BUILD.kdl'), 'utf8');
  const oneBin = block(one, 'go_binary "one"');
  expect(oneBin).toContain('srcs "main.go"');
  expect(oneBin).toContain('deps "//:example.com_one_greet" "//:go-workspace" "//libs/shared:shared"');
  expect(block(one, 'go_test "test"')).toContain('srcs "main.go" "main_test.go"');
  expect(one).toContain('go_vet "vet"');
  expect(one).toContain('go_fmt "fmt"');
  expect(one).toContain('go_fmt_check "fmt-check"');

  const two = readFileSync(join(dir, 'apps/two/BUILD.kdl'), 'utf8');
  expect(block(two, 'go_binary "two"')).toContain('deps "//:example.com_two_words" "//:go-workspace" "//libs/shared:shared"');
  expect(two).not.toContain('go_test');

  const shared = readFileSync(join(dir, 'libs/shared/BUILD.kdl'), 'utf8');
  expect(shared).not.toContain('go_binary');
  const lib = block(shared, 'go_library "shared"');
  expect(lib).toContain('srcs "shared.go" "shared_windows.go"');
  expect(lib).toContain('deps "//:go-workspace" "//libs/winonly:winonly"');
  expect(lib).not.toContain('genonly');
  const sharedTest = block(shared, 'go_test "test"');
  expect(sharedTest).toContain('srcs "shared.go" "shared_test.go" "shared_windows.go" "x_test.go"');
  expect(sharedTest).toContain('deps "//:go-workspace" ":shared" "//libs/testutil:testutil" "//libs/winonly:winonly"');
  expect(shared).not.toContain('gen.go');
  expect(shared).not.toContain('genonly');
  expect(shared).not.toContain('bad.go');
  expect(existsSync(join(dir, 'libs/shared/testdata/BUILD.kdl'))).toBe(false);

  const clean = sindri(dir, 'sync', '--check');
  expect(clean.out).not.toContain('out of date');
  expect(clean.code).toBe(0);
}, 120_000);

test('sync turns a cross-module import in a go.work workspace into a dep, and a third-party import into a go_third_party dep', () => {
  const files: Record<string, string> = {
    'WORKSPACE.kdl': workspaceKdl,
    'go.work': 'go 1.24\n\nuse (\n\t./alpha\n\t./beta\n\t./gamma\n)\n',
    'go.work.sum': sum('example.com/extra v1.0.0'),
    'alpha/go.mod': 'module example.com/alpha\n\ngo 1.24\n',
    'alpha/alpha.go': 'package alpha\n\nfunc A() string {\n\treturn "a"\n}\n',
    'beta/go.mod': 'module example.com/beta\n\ngo 1.24\n\nrequire example.com/dep v1.0.0\n',
    'beta/go.sum': sum('example.com/dep v1.0.0'),
    'beta/cmd/beta/main.go':
      'package main\n\nimport (\n\t"fmt"\n\n\t"example.com/alpha"\n\t"example.com/dep"\n)\n\nfunc main() {\n\tfmt.Println(alpha.A(), dep.D())\n}\n',
    'gamma/go.mod': 'module example.com/gamma\n\ngo 1.24\n',
    'gamma/gamma.go': 'package gamma\n',
  };
  const dir = workspace(files);

  expect(sindri(dir, 'sync', '--check').code).toBe(1);
  const synced = sindri(dir, 'sync');
  expect(synced).toMatchObject({ code: 0 });

  const ws = block(readFileSync(join(dir, 'BUILD.kdl'), 'utf8'), 'go_workspace "go-workspace"');
  expect(ws).toContain('srcs "alpha/go.mod" "beta/go.mod" "beta/go.sum" "gamma/go.mod" "go.work" "go.work.sum"');
  expect(ws).toContain('deps ":example.com_dep"\n');
  expect(ws).not.toContain('store');
  const beta = block(readFileSync(join(dir, 'beta/cmd/beta/BUILD.kdl'), 'utf8'), 'go_binary "beta"');
  expect(beta).toContain('deps "//:example.com_dep" "//:go-workspace" "//alpha:alpha"');
  const gamma = block(readFileSync(join(dir, 'gamma/BUILD.kdl'), 'utf8'), 'go_library "gamma"');
  expect(gamma).toContain('deps "//:go-workspace"\n');
  expect(existsSync(join(dir, 'alpha/BUILD.kdl'))).toBe(true);

  const clean = sindri(dir, 'sync', '--check');
  expect(clean.code).toBe(0);
}, 120_000);

test('sync keeps the .go files and the embedded files of every Go target in line, the hand-written ones included', () => {
  const dir = workspace({
    'WORKSPACE.kdl': workspaceKdl,
    'go.mod': 'module example.com/mono\n\ngo 1.24\n',
    'cmd/tool/main.go':
      'package main\n\nimport (\n\t_ "embed"\n\t"fmt"\n)\n\n//go:embed version.json\nvar version []byte\n\nfunc main() {\n\tfmt.Println(string(version))\n}\n',
    'cmd/tool/main_test.go': 'package main\n\nimport "testing"\n\nfunc TestMain(t *testing.T) {}\n',
    'cmd/tool/version.json': '{"version":"1.0.0"}\n',
    'cmd/tool/NOTES.md': 'notes\n',
    'cmd/tool/BUILD.kdl': [
      'go_binary "tool" {',
      '    srcs "main.go" {',
      '        glob "version.json" "version.json/**"',
      '    }',
      '    deps "//:go-workspace"',
      '}',
      'go_binary "native" {',
      '    srcs "main.go" "version.json" (keep)"NOTES.md"',
      '    deps "//:go-workspace"',
      '    goos "linux"',
      '}',
      '(keep)go_binary "frozen" {',
      '    srcs "main.go"',
      '}',
      '',
    ].join('\n'),
    'web/web.go': 'package web\n\nimport "embed"\n\n//go:embed static\nvar Static embed.FS\n',
    'web/static/index.html': '<p>hi</p>\n',
  });

  expect(sindri(dir, 'sync')).toMatchObject({ code: 0 });
  expect(sindri(dir, 'sync', '--check').code).toBe(0);
  const synced = readFileSync(join(dir, 'cmd/tool/BUILD.kdl'), 'utf8');
  expect(block(synced, 'go_binary "tool"')).toContain('srcs "main.go" {\n        glob "version.json" "version.json/**"\n    }');
  expect(block(synced, 'go_test "test"')).toContain('srcs "main.go" "main_test.go" "version.json"');
  expect(block(synced, 'go_binary "native"')).toContain('srcs "main.go" "version.json" (keep)"NOTES.md"');
  expect(block(readFileSync(join(dir, 'web/BUILD.kdl'), 'utf8'), 'go_library "web"')).toContain('srcs "web.go" {\n        glob "static/**"\n    }');

  writeFileSync(join(dir, 'cmd/tool/stale.go'), 'package main\n\nfunc stale() {}\n');
  writeFileSync(join(dir, 'web/static/app.css'), 'p {}\n');
  const drift = sindri(dir, 'sync', '--check');
  expect(drift.code).toBe(1);
  for (const label of ['tool', 'test', 'vet', 'fmt', 'fmt-check', 'native']) {
    expect(drift.out).toContain(`//cmd/tool:${label}: + src stale.go`);
  }
  expect(drift.out).not.toContain('//cmd/tool:frozen');
  expect(drift.out).not.toContain('//web:');

  expect(sindri(dir, 'sync')).toMatchObject({ code: 0 });
  expect(sindri(dir, 'sync', '--check').code).toBe(0);
  const fixed = readFileSync(join(dir, 'cmd/tool/BUILD.kdl'), 'utf8');
  expect(block(fixed, 'go_binary "tool"')).toContain('srcs "main.go" "stale.go" {\n        glob "version.json" "version.json/**"\n    }');
  const native = block(fixed, 'go_binary "native"');
  expect(native).toContain('srcs "main.go" "version.json" (keep)"NOTES.md" "stale.go"');
  expect(native).toContain('goos "linux"');
  expect(block(fixed, '(keep)go_binary "frozen"')).toContain('srcs "main.go"\n}');
}, 120_000);
