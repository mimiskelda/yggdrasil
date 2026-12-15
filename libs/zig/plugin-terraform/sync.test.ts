import { afterAll, beforeAll, expect, test } from 'bun:test';
import { copyFileSync, cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';

const root = process.env.SINDRI_WORKSPACE_ROOT ?? join(import.meta.dir, '../../..');
const wasm = join(root, 'sindri-out/libs/zig/plugin-terraform/plugin-terraform.wasm');
const rules = join(root, 'libs/zig/build-rules');

function pinnedToolchain(source: string, name: string): string {
  const lines = source.split('\n');
  const start = lines.findIndex((line) => line.startsWith(`toolchain "${name}"`));
  if (start < 0) throw new Error(`WORKSPACE.kdl has no toolchain "${name}"`);
  const end = lines.findIndex((line, i) => i > start && line === '}');
  return lines.slice(start, end + 1).join('\n');
}

const opentofu = pinnedToolchain(readFileSync(join(root, 'WORKSPACE.kdl'), 'utf8'), 'opentofu');

const files: Record<string, string> = {
  'WORKSPACE.kdl': `workspace "t"\nrules_dir "rules"\n${opentofu}\nplugin "terraform" wasm="plugin-terraform.wasm" {\n    sync {\n        include "**"\n    }\n}\n`,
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
  'live/.terraform.lock.hcl': '',
  'live/variables.tofu': 'variable "prefix" {\n  default = "t"\n}\n',
  'live/BUILD.kdl': 'terraform_module "live" {\n    srcs {\n        glob "*.tf"\n    }\n}\n',
  'modules/network/main.tf': 'resource "terraform_data" "net" {\n  input = var.name\n}\n',
  'modules/network/variables.tf.json': '{"variable": {"name": {"type": "string"}}}',
  'modules/unused/main.tf': '',
  'pinned/.terraform.lock.hcl': '',
  'pinned/main.tf': 'resource "aws_s3_bucket" "b" {}\n',
  'unpinned/main.tf': 'resource "aws_s3_bucket" "b" {}\n',
  'vendored/main.tf':
    'module "label" {\n  source  = "acme/label/null"\n  version = "1.0.0"\n  name    = "vendored"\n}\n\noutput "id" {\n  value = module.label.id\n}\n',
  'vendored/BUILD.kdl': 'terraform_module "vendored" {\n    srcs {\n        glob "*.tf"\n    }\n}\n',
  'vendored/terraform_modules/modules.json': JSON.stringify({
    Modules: [
      { Key: '', Source: '', Dir: '.' },
      { Key: 'label', Source: 'registry.opentofu.org/acme/label/null', Version: '1.0.0', Dir: 'terraform_modules/label' },
    ],
  }),
  'vendored/terraform_modules/label/main.tf': 'variable "name" {\n  type = string\n}\n\noutput "id" {\n  value = "acme-${var.name}"\n}\n',
  'vendored/terraform_modules/label/.terraform.lock.hcl': '',
  'tested/main.tf': 'variable "name" {\n  type    = string\n  default = "hello"\n}\n\noutput "greeting" {\n  value = var.name\n}\n',
  'tested/BUILD.kdl': 'terraform_module "tested" {\n    srcs {\n        glob "*.tf"\n    }\n}\n\nterraform_fmt_check "fmt-check" {\n    deps ":tested"\n}\n',
  'tested/tests/x.tftest.hcl': [
    'run "helper" {',
    '  module {',
    '    source = "./tests/helper"',
    '  }',
    '',
    '  assert {',
    '    condition     = output.seed == "seed"',
    '    error_message = "the helper module did not run"',
    '  }',
    '}',
    '',
    'run "greeting" {',
    '  assert {',
    '    condition     = output.greeting == "hello"',
    '    error_message = "greeting is not hello"',
    '  }',
    '}',
    '',
  ].join('\n'),
  'tested/tests/helper/main.tf': 'resource "terraform_data" "seed" {\n  input = "seed"\n}\n\noutput "seed" {\n  value = terraform_data.seed.output\n}\n',
};

let dir = '';

const env = { ...process.env, MISE_TRUSTED_CONFIG_PATHS: root };

beforeAll(() => {
  const build = Bun.spawnSync([join(root, 'sindri'), 'build', '//libs/zig/plugin-terraform:wasm'], { cwd: root, env, stderr: 'inherit' });
  if (build.exitCode !== 0) throw new Error(`sindri build //libs/zig/plugin-terraform:wasm exited ${build.exitCode}`);
  dir = mkdtempSync(join(tmpdir(), 'plugin-terraform-'));
  for (const [path, contents] of Object.entries(files)) {
    mkdirSync(dirname(join(dir, path)), { recursive: true });
    writeFileSync(join(dir, path), contents);
  }
  copyFileSync(wasm, join(dir, 'plugin-terraform.wasm'));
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
  expect(drift.out).toContain('//live:fmt-check: + terraform_fmt_check target');
  expect(drift.out).toContain('//live:plan: + terraform_plan target');
  expect(drift.out).toContain('//live:destroy: + terraform_destroy target');
  expect(drift.out).toContain('//modules/network:validate: + terraform_validate target');
  expect(drift.out).not.toContain('//live:validate');
  expect(drift.out).not.toContain('//modules/network:plan');
  expect(drift.out).toContain('//live:modules-vendor: + terraform_modules_vendor target');
  expect(drift.out).toContain('//vendored:vendored: + glob terraform_modules/**');
  expect(drift.out).toContain('//vendored:validate: + terraform_validate target');
  expect(drift.out).toContain('//vendored:modules-vendor: + terraform_modules_vendor target');
  expect(drift.out).not.toContain('//vendored/terraform_modules');
  expect(drift.out).toContain('//tested:test: + terraform_test target');
  expect(drift.out).toContain('//tested:fmt-check: + glob tests/**/*.tf\n');
  expect(drift.out).toContain('//tested:fmt-check: + glob tests/**/*.tftest.hcl\n');
  expect(drift.out).not.toContain('//tested/tests');

  expect(sindri('sync').code).toBe(0);
  const live = readFileSync(join(dir, 'live/BUILD.kdl'), 'utf8');
  expect(live).toStartWith(
    'terraform_module "live" {\n    srcs ".terraform.lock.hcl" {\n        glob "*.tf" "*.tofu"\n    }\n    deps "//modules/network:network"\n}\n',
  );
  expect(live).toContain('terraform_plan "plan" {\n    deps ":live"\n}\n');
  expect(live).toContain('terraform_apply "apply" {\n    deps ":live"\n}\n');
  expect(live).toContain('terraform_destroy "destroy" {\n    deps ":live"\n}\n');
  expect(live).not.toContain('terraform_validate');
  const network = readFileSync(join(dir, 'modules/network/BUILD.kdl'), 'utf8');
  expect(network).toContain('terraform_module "network" {');
  expect(network).toContain('glob "*.tf" "*.tf.json"');
  expect(network).not.toContain('.terraform.lock.hcl');
  expect(network).toContain('terraform_validate "validate" {\n    deps ":network"\n}\n');
  expect(network).not.toContain('terraform_plan');
  expect(network).not.toContain('terraform_destroy');
  expect(readFileSync(join(dir, 'modules/unused/BUILD.kdl'), 'utf8')).toContain('terraform_module "unused" {');
  const pinned = readFileSync(join(dir, 'pinned/BUILD.kdl'), 'utf8');
  expect(pinned).toContain('terraform_module "pinned" {\n    srcs ".terraform.lock.hcl" {\n        glob "*.tf"\n    }\n}\n');
  expect(pinned).toContain('terraform_validate "validate" {\n    deps ":pinned"\n}\n');
  const unpinned = readFileSync(join(dir, 'unpinned/BUILD.kdl'), 'utf8');
  expect(unpinned).toContain('terraform_fmt_check "fmt-check"');
  expect(unpinned).not.toContain('terraform_validate');
  expect(live).toContain('terraform_modules_vendor "modules-vendor" {\n    deps ":live"\n}\n');
  const vendored = readFileSync(join(dir, 'vendored/BUILD.kdl'), 'utf8');
  expect(vendored).toStartWith('terraform_module "vendored" {\n    srcs {\n        glob "*.tf" "terraform_modules/**"\n    }\n}\n');
  expect(vendored).toContain('terraform_validate "validate" {\n    modules "terraform_modules"\n    deps ":vendored"\n}\n');
  expect(vendored).toContain('terraform_modules_vendor "modules-vendor" {\n    deps ":vendored"\n}\n');
  expect(existsSync(join(dir, 'vendored/terraform_modules/BUILD.kdl'))).toBe(false);
  expect(existsSync(join(dir, 'vendored/terraform_modules/label/BUILD.kdl'))).toBe(false);
  const tested = readFileSync(join(dir, 'tested/BUILD.kdl'), 'utf8');
  expect(tested).toContain(
    'terraform_fmt_check "fmt-check" {\n    deps ":tested"\n    srcs {\n        glob "tests/**/*.tf" "tests/**/*.tftest.hcl"\n    }\n}\n',
  );
  expect(tested).toContain('terraform_test "test" {\n    srcs {\n        glob "tests/**"\n    }\n    deps ":tested"\n}\n');
  expect(tested).toContain('terraform_validate "validate" {\n    deps ":tested"\n}\n');
  expect(tested).toContain('terraform_plan "plan" {\n    deps ":tested"\n}\n');
  expect(existsSync(join(dir, 'tested/tests/BUILD.kdl'))).toBe(false);
  expect(existsSync(join(dir, 'tested/tests/helper/BUILD.kdl'))).toBe(false);

  const clean = sindri('sync', '--check');
  expect(clean.out).not.toContain('out of date');
  expect(clean.code).toBe(0);

  writeFileSync(join(dir, 'live/BUILD.kdl'), live.replace('terraform_apply "apply" {\n    deps ":live"\n}\n', ''));
  const deleted = sindri('sync', '--check');
  expect(deleted.out).toContain('//live:apply: + terraform_apply target');
  expect(deleted.code).toBe(1);
  expect(sindri('sync').code).toBe(0);
}, 120_000);

test(
  'the created checks pass offline',
  () => {
    const check = sindri('check', '//...', '-//pinned/...');
    expect(check.out).toContain('//live:fmt-check');
    expect(check.out).toContain('//modules/network:validate');
    expect(check.out).toContain('//vendored:validate');
    expect(check.out).toContain('//tested:fmt-check');
    expect(check.code).toBe(0);
  },
  15 * 60_000,
);

test(
  "the created terraform_test runs the module's tests offline, with its helper module under tests/",
  () => {
    const run = sindri('test', '//tested:test');
    expect(run.out).toContain('Success! 2 passed, 0 failed.');
    expect(run.out).toContain('//tested:test  PASSED');
    expect(run.code).toBe(0);
  },
  15 * 60_000,
);

test(
  'the created targets build offline, and a change in a module affects its dependants',
  () => {
    expect(sindri('build', '//...', '-//pinned/...').code).toBe(0);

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
  },
  15 * 60_000,
);

test('skip "terraform_destroy" in the sync block stops destroy targets, and leaves existing ones alone', () => {
  const workspace = readFileSync(join(dir, 'WORKSPACE.kdl'), 'utf8');
  const skipping = (skip: string) => workspace.replace('        include "**"\n', `        include "**"\n        ${skip}\n`);
  try {
    writeFileSync(join(dir, 'WORKSPACE.kdl'), skipping('skip "terraform_destroy"'));
    writeFileSync(
      join(dir, 'pinned/BUILD.kdl'),
      readFileSync(join(dir, 'pinned/BUILD.kdl'), 'utf8').replace('terraform_destroy "destroy" {\n    deps ":pinned"\n}\n', ''),
    );
    const skipped = sindri('sync', '--check');
    expect(skipped.out).not.toContain('terraform_destroy');
    expect(skipped.code).toBe(0);
    expect(readFileSync(join(dir, 'live/BUILD.kdl'), 'utf8')).toContain('terraform_destroy "destroy" {\n    deps ":live"\n}\n');

    writeFileSync(join(dir, 'WORKSPACE.kdl'), skipping('skip "terraform_destroy" in="live"'));
    const scoped = sindri('sync', '--check');
    expect(scoped.out).toContain('//pinned:destroy: + terraform_destroy target');
    expect(scoped.out).not.toContain('//live:destroy');
    expect(scoped.code).toBe(1);
  } finally {
    writeFileSync(join(dir, 'WORKSPACE.kdl'), workspace);
    expect(sindri('sync').code).toBe(0);
  }
}, 120_000);

test('sync drops the vendored tree from srcs when it is gone', () => {
  rmSync(join(dir, 'vendored/terraform_modules'), { recursive: true });
  const drift = sindri('sync', '--check');
  expect(drift.out).toContain('//vendored:vendored: - glob terraform_modules/**');
  expect(drift.code).toBe(1);
}, 120_000);
