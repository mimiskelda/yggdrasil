import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { type TestContext, test } from 'node:test';

const rulesDir = import.meta.dirname;
const repo = path.resolve(rulesDir, '../../..');
const fixture = path.join(rulesDir, 'testdata', 'terraform');

function pinnedToolchain(source: string, name: string): string {
  const lines = source.split('\n');
  const start = lines.findIndex((line) => line.startsWith(`toolchain "${name}"`));
  if (start < 0) throw new Error(`WORKSPACE.kdl has no toolchain "${name}"`);
  const end = lines.findIndex((line, i) => i > start && line === '}');
  return lines.slice(start, end + 1).join('\n');
}

function copyFixture(from: string, to: string): void {
  fs.mkdirSync(to, { recursive: true });
  for (const entry of fs.readdirSync(from, { withFileTypes: true })) {
    const source = path.join(from, entry.name);
    if (entry.isDirectory()) copyFixture(source, path.join(to, entry.name));
    else fs.copyFileSync(source, path.join(to, entry.name === 'BUILD.fixture.kdl' ? 'BUILD.kdl' : entry.name));
  }
}

function workspace(t: TestContext): string {
  const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'sindri-rules-terraform-')));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  copyFixture(fixture, root);
  const pins = fs.readFileSync(path.join(repo, 'WORKSPACE.kdl'), 'utf8');
  fs.writeFileSync(
    path.join(root, 'WORKSPACE.kdl'),
    ['workspace "terraform"', `rules_dir ${JSON.stringify(rulesDir)}`, pinnedToolchain(pins, 'opentofu'), ''].join('\n'),
  );
  return root;
}

function sindri(root: string, args: string[]): { status: number | null; output: string } {
  const launcherTools = new Set(['SINDRI_ROC', 'SINDRI_ZIG', 'SINDRI_BUN']);
  const env = Object.fromEntries(
    Object.entries(process.env).filter(([key]) => !key.startsWith('TF_') && (!key.startsWith('SINDRI_') || launcherTools.has(key))),
  );
  const [command, ...rest] = args;
  const result = spawnSync(path.join(repo, 'sindri'), [command!, '--cwd', root, ...rest], { cwd: repo, env, encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 });
  return { status: result.status, output: `${result.stdout}${result.stderr}`.replace(/\x1b\[[0-9;]*m/g, '') };
}

function state(root: string): { resources: unknown[]; outputs: Record<string, { value: unknown }> } | undefined {
  const file = path.join(root, 'live', 'terraform.tfstate');
  return fs.existsSync(file) ? JSON.parse(fs.readFileSync(file, 'utf8')) : undefined;
}

test('a module with only built-in providers is format-checked and validated offline in cached actions', { timeout: 15 * 60_000 }, (t) => {
  const root = workspace(t);
  const build = sindri(root, ['build', '//live:fmt-check', '//live:validate', '//modules/greet:fmt-check', '//modules/greet:validate']);
  assert.equal(build.status, 0, build.output);
  assert.match(build.output, /live is formatted/);
  assert.match(build.output, /live is valid/);
  assert.match(build.output, /modules\/greet is valid/);
  assert.ok(!fs.existsSync(path.join(root, 'live', '.terraform')), 'validate wrote into the workspace');
});

test('fmt-check fails on a badly formatted file and fmt rewrites it', { timeout: 15 * 60_000 }, (t) => {
  const root = workspace(t);
  fs.appendFileSync(path.join(root, 'live', 'main.tf'), '\nlocals {\n    padded="x"\n}\n');
  const check = sindri(root, ['build', '//live:fmt-check']);
  assert.notEqual(check.status, 0, check.output);
  assert.match(check.output, /padded/);

  const fmt = sindri(root, ['run', '//live:fmt']);
  assert.equal(fmt.status, 0, fmt.output);
  assert.match(fs.readFileSync(path.join(root, 'live', 'main.tf'), 'utf8'), /\n {2}padded = "x"\n/);
  const again = sindri(root, ['build', '//live:fmt-check']);
  assert.equal(again.status, 0, again.output);
});

test('validate fails offline, saying why, when a module needs a downloaded provider', { timeout: 15 * 60_000 }, (t) => {
  const root = workspace(t);
  fs.writeFileSync(
    path.join(root, 'modules', 'greet', 'random.tf'),
    'terraform {\n  required_providers {\n    random = {\n      source = "hashicorp/random"\n    }\n  }\n}\n',
  );
  const validate = sindri(root, ['build', '//live:validate']);
  assert.notEqual(validate.status, 0, validate.output);
  assert.match(validate.output, /hashicorp\/random/);
  assert.match(validate.output, /live: init failed offline\. terraform_validate runs in Sindri's sandbox without network/);
});

test('plan, a dry-run apply, apply and destroy run the root module in the workspace with arguments after --', { timeout: 15 * 60_000 }, (t) => {
  const root = workspace(t);
  const plan = sindri(root, ['run', '//live:plan', '--', '-var=name=plan']);
  assert.equal(plan.status, 0, plan.output);
  assert.match(plan.output, /Plan: 1 to add, 0 to change, 0 to destroy/);
  assert.match(plan.output, /"hello plan"/);
  assert.equal(state(root), undefined, plan.output);

  const dryRun = sindri(root, ['run', '--dry-run', '//live:apply', '--', '-auto-approve', '-var=name=dry']);
  assert.equal(dryRun.status, 0, dryRun.output);
  assert.match(dryRun.output, /sindri run --dry-run: planning only/);
  assert.match(dryRun.output, /"hello dry"/);
  assert.equal(state(root), undefined, dryRun.output);

  const apply = sindri(root, ['run', '//live:apply', '--', '-auto-approve']);
  assert.equal(apply.status, 0, apply.output);
  assert.match(apply.output, /Apply complete! Resources: 1 added/);
  assert.equal(state(root)?.outputs.greeting?.value, 'hello world');

  const dryDestroy = sindri(root, ['run', '--dry-run', '//live:destroy', '--', '-auto-approve']);
  assert.equal(dryDestroy.status, 0, dryDestroy.output);
  assert.match(dryDestroy.output, /Plan: 0 to add, 0 to change, 1 to destroy/);
  assert.equal(state(root)?.resources.length, 1);

  const destroy = sindri(root, ['run', '//live:destroy', '--', '-auto-approve']);
  assert.equal(destroy.status, 0, destroy.output);
  assert.match(destroy.output, /Destroy complete! Resources: 1 destroyed/);
  assert.equal(state(root)?.resources.length, 0);
});
