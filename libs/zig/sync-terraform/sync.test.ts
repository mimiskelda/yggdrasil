import { afterAll, beforeAll, expect, test } from 'bun:test';
import { copyFileSync, cpSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';

const root = process.env.SINDRI_WORKSPACE_ROOT ?? join(import.meta.dir, '../../..');
const wasm = join(root, 'sindri-out/libs/zig/sync-terraform/sync-terraform.wasm');
const rules = join(root, 'libs/roc/build-rules');

const files: Record<string, string> = {
  'WORKSPACE.kdl': `workspace "t"\nrules_dir "rules"\nsync {\n    resolver "terraform" wasm="sync-terraform.wasm" {\n        include "**"\n    }\n}\n`,
  'live/main.tf': [
    '# module "commented" { source = "../modules/unused" }',
    'module "network" {',
    '  source = "../modules/network"',
    '  name   = "${var.prefix}-net } module \\"x\\" {"',
    '}',
    'module "remote" {',
    '  source  = "example/thing/null"',
    '  version = "1.0.0"',
    '}',
    '',
  ].join('\n'),
  'live/variables.tofu': 'variable "prefix" {\n  default = "t"\n}\n',
  'live/BUILD.kdl': 'terraform_module "live" {\n    srcs {\n        glob "*.tf"\n    }\n}\n',
  'modules/network/main.tf': 'resource "terraform_data" "net" {\n  input = var.name\n}\n',
  'modules/network/variables.tf.json': '{"variable": {"name": {"type": "string"}}}',
  'modules/unused/main.tf': '',
};

let dir = '';

const env = { ...process.env, MISE_TRUSTED_CONFIG_PATHS: root };

beforeAll(() => {
  const build = Bun.spawnSync([join(root, 'sindri'), 'build', '//libs/zig/sync-terraform:wasm'], { cwd: root, env, stderr: 'inherit' });
  if (build.exitCode !== 0) throw new Error(`sindri build //libs/zig/sync-terraform:wasm exited ${build.exitCode}`);
  dir = mkdtempSync(join(tmpdir(), 'sync-terraform-'));
  for (const [path, contents] of Object.entries(files)) {
    mkdirSync(dirname(join(dir, path)), { recursive: true });
    writeFileSync(join(dir, path), contents);
  }
  copyFileSync(wasm, join(dir, 'sync-terraform.wasm'));
  cpSync(rules, join(dir, 'rules'), { recursive: true, filter: (src) => !/\/(BUILD\.kdl|testdata)$/.test(src) });
});

afterAll(() => rmSync(dir, { recursive: true, force: true }));

function sindri(...args: string[]) {
  const result = Bun.spawnSync([join(root, 'sindri'), ...args, '--cwd', dir], { cwd: root, env });
  return { code: result.exitCode, out: result.stdout.toString() + result.stderr.toString() };
}

test('sync --check reports drifted Terraform modules, and sync creates and fixes their targets', () => {
  const drift = sindri('sync', '--check');
  expect(drift.code).toBe(1);
  expect(drift.out).toContain('//live:live: + dep //modules/network:network');
  expect(drift.out).toContain('//modules/network:network: + terraform_module target');

  expect(sindri('sync').code).toBe(0);
  expect(readFileSync(join(dir, 'live/BUILD.kdl'), 'utf8')).toBe(
    'terraform_module "live" {\n    srcs {\n        glob "*.tf" "*.tofu"\n    }\n    deps "//modules/network:network"\n}\n',
  );
  const network = readFileSync(join(dir, 'modules/network/BUILD.kdl'), 'utf8');
  expect(network).toContain('terraform_module "network" {');
  expect(network).toContain('glob "*.tf" "*.tf.json"');
  expect(network).not.toContain('deps');
  expect(readFileSync(join(dir, 'modules/unused/BUILD.kdl'), 'utf8')).toContain('terraform_module "unused" {');

  const clean = sindri('sync', '--check');
  expect(clean.out).not.toContain('out of date');
  expect(clean.code).toBe(0);
});

test('the created targets build offline, and a change in a module affects its dependants', () => {
  expect(sindri('build', '//...').code).toBe(0);

  const git = (...args: string[]) => {
    const result = Bun.spawnSync(['git', '-c', 'user.name=t', '-c', 'user.email=t@example.com', ...args], { cwd: dir });
    if (result.exitCode !== 0) throw new Error(`git ${args.join(' ')}: ${result.stderr.toString()}`);
  };
  git('init', '-q', '-b', 'main');
  git('add', '-A');
  git('commit', '-q', '-m', 'init');
  writeFileSync(join(dir, 'modules/network/main.tf'), 'resource "terraform_data" "net" {}\n');

  const affected = sindri('query', '--affected=HEAD', '//...');
  expect(affected.code).toBe(0);
  const labels = affected.out.split('\n').filter((line) => line.startsWith('//'));
  expect(labels).toContain('//modules/network:network');
  expect(labels).toContain('//live:live');
  expect(labels).not.toContain('//modules/unused:unused');
});
