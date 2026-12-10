import { afterAll, beforeAll, expect, test } from 'bun:test';
import { copyFileSync, cpSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';

const root = process.env.SINDRI_WORKSPACE_ROOT ?? join(import.meta.dir, '../../..');
const wasm = join(root, 'sindri-out/libs/zig/plugin-rust/plugin-rust.wasm');
const rules = join(root, 'libs/zig/build-rules');

const files: Record<string, string> = {
  'WORKSPACE.kdl': 'workspace "t"\nrules_dir "rules"\nplugin "rust" wasm="plugin-rust.wasm" {\n    sync {\n        include "**"\n    }\n}\n',
  'Cargo.toml': '[workspace]\nresolver = "3"\nmembers = ["crates/*"]\n',
  'BUILD.kdl': 'filegroup "cargo-workspace" {\n    srcs "Cargo.toml"\n}\nrust_deps "cargo-deps-test" {\n    mode "test"\n}\n',
  'crates/greeting/Cargo.toml': '[package]\nname = "greeting"\nversion = "0.0.0"\nedition = "2024"\n',
  'crates/greeting/src/lib.rs': '',
  'crates/greet/Cargo.toml': '[package]\nname = "greet"\nversion = "0.0.0"\nedition = "2024"\n\n[dependencies]\ngreeting = { path = "../greeting" }\n',
  'crates/greet/src/main.rs': '',
  'crates/greet/BUILD.kdl': 'rust_binary "greet" {\n    deps "//:cargo-workspace"\n}\n',
};

let dir = '';

const env = { ...process.env, MISE_TRUSTED_CONFIG_PATHS: root };

beforeAll(() => {
  const build = Bun.spawnSync([join(root, 'sindri'), 'build', '//libs/zig/plugin-rust:wasm'], { cwd: root, env, stderr: 'inherit' });
  if (build.exitCode !== 0) throw new Error(`sindri build //libs/zig/plugin-rust:wasm exited ${build.exitCode}`);
  dir = mkdtempSync(join(tmpdir(), 'plugin-rust-'));
  for (const [path, contents] of Object.entries(files)) {
    mkdirSync(dirname(join(dir, path)), { recursive: true });
    writeFileSync(join(dir, path), contents);
  }
  copyFileSync(wasm, join(dir, 'plugin-rust.wasm'));
  cpSync(rules, join(dir, 'rules'), { recursive: true, filter: (src) => !/\/(BUILD\.kdl|testdata)$/.test(src) });
});

afterAll(() => rmSync(dir, { recursive: true, force: true }));

function sync(...args: string[]) {
  const result = Bun.spawnSync([join(root, 'sindri'), 'sync', ...args, '--cwd', dir], { cwd: root, env });
  return { code: result.exitCode, out: result.stdout.toString() + result.stderr.toString() };
}

test('sync --check reports a drifted Rust target, and sync fixes it', () => {
  const drift = sync('--check');
  expect(drift.code).toBe(1);
  expect(drift.out).toContain('//crates/greet:greet: + dep //crates/greeting:greeting');
  expect(drift.out).toContain('//crates/greet:test: + rust_test target');

  expect(sync().code).toBe(0);
  const build = readFileSync(join(dir, 'crates/greet/BUILD.kdl'), 'utf8');
  const derived = '    deps "//:cargo-workspace" "//:zig-cc-runtime" "//crates/greeting:greeting"\n';
  const sources = '    srcs "Cargo.toml" {\n        glob "src/**/*.rs"\n    }\n';
  const testDeps = '    deps "//:cargo-deps-test" "//:cargo-workspace" "//:zig-cc-runtime" "//crates/greeting:greeting"\n';
  expect(build).toStartWith(`rust_binary "greet" {\n${derived}${sources}}\n`);
  expect(build).toContain(`rust_test "test" {\n${sources}${testDeps}}\n`);
  expect(build).toContain(`rust_clippy "clippy" {\n${sources}${derived}}\n`);

  const rootBuild = readFileSync(join(dir, 'BUILD.kdl'), 'utf8');
  expect(rootBuild).toContain(
    'rust_deps "cargo-deps-test" {\n    mode "test"\n    srcs "crates/greet/Cargo.toml" "crates/greeting/Cargo.toml"\n    deps ":cargo-workspace" ":zig-cc-runtime"\n}\n',
  );

  const clean = sync('--check');
  expect(clean.out).not.toContain('out of date');
  expect(clean.code).toBe(0);
});
