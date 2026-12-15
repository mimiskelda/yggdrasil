import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { createHash, randomUUID } from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import type { AddressInfo } from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { type TestContext, test } from 'node:test';
import zlib from 'node:zlib';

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

function workspace(t: TestContext, extra: string[] = []): string {
  const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'sindri-rules-terraform-')));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  copyFixture(fixture, root);
  const pins = fs.readFileSync(path.join(repo, 'WORKSPACE.kdl'), 'utf8');
  fs.writeFileSync(
    path.join(root, 'WORKSPACE.kdl'),
    ['workspace "terraform"', `rules_dir ${JSON.stringify(rulesDir)}`, pinnedToolchain(pins, 'opentofu'), ...extra, ''].join('\n'),
  );
  return root;
}

const inheritedSindriEnv = new Set([
  'SINDRI_ZIG',
  'SINDRI_BUN',
  'SINDRI_CACHE_DIR',
  'SINDRI_REMOTE_CACHE',
  'SINDRI_REMOTE_CACHE_TRANSPORT',
  'SINDRI_REMOTE_INSTANCE_NAME',
  'SINDRI_REMOTE_CACHE_TOKEN',
  'SINDRI_LAUNCHER_OPTIMIZE',
]);

function sindriEnv(): Record<string, string | undefined> {
  return Object.fromEntries(
    Object.entries(process.env).filter(([key]) => !key.startsWith('TF_') && (!key.startsWith('SINDRI_') || inheritedSindriEnv.has(key))),
  );
}

function plain(output: string): string {
  return output.replace(/\x1b\[[0-9;]*m/g, '');
}

function sindri(root: string, args: string[]): { status: number | null; output: string } {
  const [command, ...rest] = args;
  const result = spawnSync(path.join(repo, 'sindri'), [command!, '--cwd', root, ...rest], {
    cwd: repo,
    env: sindriEnv(),
    encoding: 'utf8',
    maxBuffer: 64 * 1024 * 1024,
  });
  return { status: result.status, output: plain(`${result.stdout}${result.stderr}`) };
}

function sindriAsync(root: string, args: string[]): Promise<{ status: number | null; output: string }> {
  const [command, ...rest] = args;
  const child = spawn(path.join(repo, 'sindri'), [command!, '--cwd', root, ...rest], { cwd: repo, env: sindriEnv() });
  let output = '';
  child.stdout.on('data', (chunk) => (output += chunk));
  child.stderr.on('data', (chunk) => (output += chunk));
  return new Promise((resolve, reject) => {
    child.on('error', reject);
    child.on('close', (status) => resolve({ status, output: plain(output) }));
  });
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

test('test runs tofu test offline in a cached test action, with a test-only helper module', { timeout: 15 * 60_000 }, (t) => {
  const root = workspace(t);
  const first = sindri(root, ['test', '//tested:test']);
  assert.equal(first.status, 0, first.output);
  assert.match(first.output, /Success! 2 passed, 0 failed\./);
  assert.match(first.output, /- test\.tests\.main\.helper in tests\/helper\n/);
  assert.ok(!fs.existsSync(path.join(root, 'tested', '.terraform')), 'test wrote into the workspace');

  const again = sindri(root, ['test', '//tested:test']);
  assert.equal(again.status, 0, again.output);
  assert.match(again.output, /\/\/tested:test\s+PASSED \(cached\)/);
  assert.match(again.output, /1 test: 1 passed \(1 cached\)/);

  const tests = path.join(root, 'tested', 'tests', 'main.tftest.hcl');
  fs.writeFileSync(tests, fs.readFileSync(tests, 'utf8').replace('output.message == "hello test"', 'output.message == "goodbye test"'));
  const failing = sindri(root, ['test', '//tested:test']);
  assert.notEqual(failing.status, 0, failing.output);
  assert.match(failing.output, /the module greets by name/);
  assert.match(failing.output, /Failure! 1 passed, 1 failed\./);
  assert.doesNotMatch(failing.output, /^\s*tested: init failed offline/m);
});

test('fmt-check fails on a badly formatted test file and fmt rewrites it', { timeout: 15 * 60_000 }, (t) => {
  const root = workspace(t);
  const clean = sindri(root, ['build', '//tested:fmt-check']);
  assert.equal(clean.status, 0, clean.output);
  assert.match(clean.output, /tested is formatted/);

  const tests = path.join(root, 'tested', 'tests', 'main.tftest.hcl');
  fs.appendFileSync(tests, '\nrun "padded" {\n    command=plan\n  variables {\n    name = "padded"\n  }\n}\n');
  const check = sindri(root, ['build', '//tested:fmt-check']);
  assert.notEqual(check.status, 0, check.output);
  assert.match(check.output, /command=plan/);

  const fmt = sindri(root, ['run', '//tested:fmt']);
  assert.equal(fmt.status, 0, fmt.output);
  assert.match(fs.readFileSync(tests, 'utf8'), /\n {2}command = plan\n/);
  const again = sindri(root, ['build', '//tested:fmt-check']);
  assert.equal(again.status, 0, again.output);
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

const providerPlatform = `${process.platform}_${({ x64: 'amd64', arm64: 'arm64' } as Record<string, string>)[process.arch] ?? process.arch}`;

let builtPlugin: string | undefined;

function pluginWasm(): string {
  if (builtPlugin) return builtPlugin;
  const build = spawnSync(path.join(repo, 'sindri'), ['build', '//libs/zig/plugin-terraform:wasm'], {
    cwd: repo,
    env: sindriEnv(),
    encoding: 'utf8',
    maxBuffer: 64 * 1024 * 1024,
  });
  assert.equal(build.status, 0, plain(`${build.stdout}${build.stderr}`));
  builtPlugin = path.join(repo, 'sindri-out', 'libs', 'zig', 'plugin-terraform', 'plugin-terraform.wasm');
  return builtPlugin;
}

function storeWorkspace(t: TestContext): string {
  const root = workspace(t, ['plugin "terraform" wasm="plugin-terraform.wasm"']);
  fs.copyFileSync(pluginWasm(), path.join(root, 'plugin-terraform.wasm'));
  return root;
}

function writeModule(root: string, dir: string, files: Record<string, string>): void {
  fs.mkdirSync(path.join(root, dir), { recursive: true });
  for (const [name, contents] of Object.entries(files)) fs.writeFileSync(path.join(root, dir, name), contents);
  fs.writeFileSync(
    path.join(root, dir, 'BUILD.kdl'),
    `terraform_module "${dir}" {\n    srcs ".terraform.lock.hcl" {\n        glob "*.tf"\n    }\n}\n\nterraform_validate "validate" {\n    deps ":${dir}"\n}\n`,
  );
}

function sha256(data: Buffer | string): Buffer {
  return createHash('sha256').update(data).digest();
}

function storedZip(name: string, contents: Buffer): Buffer {
  const nameBytes = Buffer.from(name);
  const crc = zlib.crc32(contents);
  const local = Buffer.alloc(30);
  local.writeUInt32LE(0x04034b50, 0);
  local.writeUInt16LE(10, 4);
  local.writeUInt32LE(crc, 14);
  local.writeUInt32LE(contents.length, 18);
  local.writeUInt32LE(contents.length, 22);
  local.writeUInt16LE(nameBytes.length, 26);
  const central = Buffer.alloc(46);
  central.writeUInt32LE(0x02014b50, 0);
  central.writeUInt16LE((3 << 8) | 20, 4);
  central.writeUInt16LE(10, 6);
  central.writeUInt32LE(crc, 16);
  central.writeUInt32LE(contents.length, 20);
  central.writeUInt32LE(contents.length, 24);
  central.writeUInt16LE(nameBytes.length, 28);
  central.writeUInt32LE((0o100755 << 16) >>> 0, 38);
  const end = Buffer.alloc(22);
  end.writeUInt32LE(0x06054b50, 0);
  end.writeUInt16LE(1, 8);
  end.writeUInt16LE(1, 10);
  end.writeUInt32LE(central.length + nameBytes.length, 12);
  end.writeUInt32LE(local.length + nameBytes.length + contents.length, 16);
  return Buffer.concat([local, nameBytes, contents, central, nameBytes, end]);
}

const instantiationFailure = /failed to instantiate provider|Unrecognized remote plugin message/;

type FakeRegistry = { source: string; requests: string[]; zh: string; h1: string };

async function fakeRegistry(t: TestContext): Promise<FakeRegistry> {
  const binary = 'terraform-provider-fake_v1.0.0';
  const script = Buffer.from(`#!/bin/sh\necho "this is not a provider: ${randomUUID()}"\nexit 1\n`);
  const zip = storedZip(binary, script);
  const requests: string[] = [];
  const server = http.createServer((req, res) => {
    const url = req.url ?? '';
    requests.push(url);
    const download = url.match(/^\/v1\/providers\/acme\/fake\/1\.0\.0\/download\/([a-z0-9]+)\/([a-z0-9]+)$/);
    if (url === '/.well-known/terraform.json') {
      res.setHeader('content-type', 'application/json');
      res.end(JSON.stringify({ 'providers.v1': '/v1/providers/' }));
    } else if (download) {
      const [, platformOs, platformArch] = download;
      const filename = `terraform-provider-fake_1.0.0_${platformOs}_${platformArch}.zip`;
      const { port } = server.address() as AddressInfo;
      res.setHeader('content-type', 'application/json');
      res.end(
        JSON.stringify({
          download_url: `http://127.0.0.1:${port}/files/${filename}`,
          shasum: sha256(zip).toString('hex'),
          os: platformOs,
          arch: platformArch,
          filename,
        }),
      );
    } else if (url.startsWith('/files/terraform-provider-fake_1.0.0_')) {
      res.setHeader('content-type', 'application/zip');
      res.end(zip);
    } else {
      res.statusCode = 404;
      res.end();
    }
  });
  await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve));
  t.after(() => {
    server.closeAllConnections();
    server.close();
  });
  const host = `127.0.0.1:${(server.address() as AddressInfo).port}`;
  return {
    source: `${host}/acme/fake`,
    requests,
    zh: `zh:${sha256(zip).toString('hex')}`,
    h1: `h1:${sha256(`${sha256(script).toString('hex')}  ${binary}\n`).toString('base64')}`,
  };
}

function lockFor(source: string, hashes: string[]): string {
  return [
    `provider "${source}" {`,
    '  version     = "1.0.0"',
    '  constraints = "1.0.0"',
    '  hashes = [',
    ...hashes.map((h) => `    "${h}",`),
    '  ]',
    '}',
    '',
  ].join('\n');
}

function requiring(providers: Record<string, string>): string {
  const entries = Object.entries(providers).map(([name, source]) => `    ${name} = {\n      source  = "${source}"\n      version = "1.0.0"\n    }\n`);
  return `terraform {\n  required_providers {\n${entries.join('')}  }\n}\n\nresource "fake_thing" "x" {}\n`;
}

test('validate installs a fake provider offline from the plugin store and gets as far as starting it', { timeout: 15 * 60_000 }, async (t) => {
  const registry = await fakeRegistry(t);
  const root = storeWorkspace(t);
  writeModule(root, 'fake', {
    'main.tf': requiring({ fake: registry.source }),
    '.terraform.lock.hcl': lockFor(registry.source, [registry.h1, registry.zh]),
  });

  const validate = await sindriAsync(root, ['build', '//fake:validate']);
  assert.notEqual(validate.status, 0, validate.output);
  assert.doesNotMatch(validate.output, /^\s*fake: init failed offline/m);
  assert.match(validate.output, /OpenTofu has been successfully initialized!/);
  assert.doesNotMatch(validate.output, /not found in any of the search locations/);
  assert.match(validate.output, instantiationFailure);
  assert.deepEqual(registry.requests, [
    '/.well-known/terraform.json',
    `/v1/providers/acme/fake/1.0.0/download/${providerPlatform.replace('_', '/')}`,
    `/files/terraform-provider-fake_1.0.0_${providerPlatform}.zip`,
  ]);

  const again = await sindriAsync(root, ['build', '//fake:validate']);
  assert.notEqual(again.status, 0, again.output);
  assert.match(again.output, instantiationFailure);
  assert.equal(registry.requests.length, 3, registry.requests.join('\n'));
});

test('test installs a fake provider offline from the plugin store and gets as far as starting it', { timeout: 15 * 60_000 }, async (t) => {
  const registry = await fakeRegistry(t);
  const root = storeWorkspace(t);
  writeModule(root, 'fake', {
    'main.tf': requiring({ fake: registry.source }),
    '.terraform.lock.hcl': lockFor(registry.source, [registry.h1, registry.zh]),
  });
  fs.mkdirSync(path.join(root, 'fake', 'tests'));
  fs.writeFileSync(path.join(root, 'fake', 'tests', 'main.tftest.hcl'), 'run "plans" {\n  command = plan\n}\n');
  fs.appendFileSync(path.join(root, 'fake', 'BUILD.kdl'), '\nterraform_test "test" {\n    deps ":fake"\n    srcs {\n        glob "tests/**"\n    }\n}\n');

  const run = await sindriAsync(root, ['test', '//fake:test']);
  assert.notEqual(run.status, 0, run.output);
  assert.doesNotMatch(run.output, /^\s*fake: init failed offline/m);
  assert.match(run.output, /OpenTofu has been successfully initialized!/);
  assert.doesNotMatch(run.output, /not found in any of the search locations/);
  assert.match(run.output, instantiationFailure);
  assert.equal(registry.requests.filter((r) => r.startsWith('/files/')).length, 1, registry.requests.join('\n'));
});

test('validate fails with the store hint when the module requires a provider its lock does not pin', { timeout: 15 * 60_000 }, async (t) => {
  const registry = await fakeRegistry(t);
  const root = storeWorkspace(t);
  writeModule(root, 'fake', {
    'main.tf': requiring({ fake: registry.source, other: registry.source.replace(/fake$/, 'other') }),
    '.terraform.lock.hcl': lockFor(registry.source, [registry.h1, registry.zh]),
  });

  const validate = await sindriAsync(root, ['build', '//fake:validate']);
  assert.notEqual(validate.status, 0, validate.output);
  assert.match(validate.output, /acme\/other was not found\s+in any of the search locations/);
  assert.match(
    validate.output,
    /^\s*fake: init failed offline\. terraform_validate takes the module's providers from the store \/\/fake:fake defines from fake\/\.terraform\.lock\.hcl/m,
  );
});

test('the plugin store refuses a provider whose served zip the lock does not pin', { timeout: 15 * 60_000 }, async (t) => {
  const registry = await fakeRegistry(t);
  const root = storeWorkspace(t);
  writeModule(root, 'fake', {
    'main.tf': requiring({ fake: registry.source }),
    '.terraform.lock.hcl': lockFor(registry.source, [registry.h1, `zh:${sha256('another zip').toString('hex')}`]),
  });

  const validate = await sindriAsync(root, ['build', '//fake:validate']);
  assert.notEqual(validate.status, 0, validate.output);
  assert.ok(validate.output.includes(`has no zh: hash for ${providerPlatform}; run \`tofu providers lock -platform=${providerPlatform}\``), validate.output);
  assert.ok(!registry.requests.some((r) => r.startsWith('/files/')), registry.requests.join('\n'));
});

test(
  'validate passes with hashicorp/null from registry.opentofu.org through the plugin store',
  {
    timeout: 15 * 60_000,
    skip: process.env.SINDRI_TERRAFORM_NETWORK_TEST === '1' ? false : 'needs the public OpenTofu registry; set SINDRI_TERRAFORM_NETWORK_TEST=1 to run it',
  },
  async (t) => {
    const root = storeWorkspace(t);
    writeModule(root, 'null', {
      'main.tf':
        'terraform {\n  required_providers {\n    null = {\n      source  = "hashicorp/null"\n      version = "3.2.4"\n    }\n  }\n}\n\nresource "null_resource" "x" {}\n',
    });
    const scratch = fs.mkdtempSync(path.join(os.tmpdir(), 'sindri-rules-terraform-lock-'));
    t.after(() => fs.rmSync(scratch, { recursive: true, force: true }));
    const lock = spawnSync('tofu', [`-chdir=${path.join(root, 'null')}`, 'providers', 'lock', `-platform=${providerPlatform}`], {
      env: { ...sindriEnv(), HOME: scratch, TF_DATA_DIR: path.join(scratch, 'data') },
      encoding: 'utf8',
    });
    assert.equal(lock.status, 0, `${lock.stdout}${lock.stderr}`);

    const validate = await sindriAsync(root, ['build', '//null:validate']);
    assert.equal(validate.status, 0, validate.output);
    assert.match(validate.output, /null is valid/);
    const again = await sindriAsync(root, ['build', '//null:validate']);
    assert.equal(again.status, 0, again.output);
    assert.match(again.output, /0 executed, 1 cached/);
  },
);

const vendoredHint =
  /^\s*vendored: init failed offline\. .*remote modules from vendored\/terraform_modules, vendored by `sindri run \/\/vendored:modules-vendor`/m;

test('validate takes vendored remote modules offline, and fmt-check leaves the vendored tree alone', { timeout: 15 * 60_000 }, (t) => {
  const root = workspace(t);
  const build = sindri(root, ['build', '//vendored:validate', '//vendored:fmt-check']);
  assert.equal(build.status, 0, build.output);
  assert.match(build.output, /vendored is valid/);
  assert.match(build.output, /vendored is formatted/);
  assert.ok(!fs.existsSync(path.join(root, 'vendored', '.terraform')), 'validate wrote into the workspace');
});

test('validate fails offline with the vendoring hint when a vendored call is stale', { timeout: 15 * 60_000 }, (t) => {
  const root = workspace(t);
  const main = path.join(root, 'vendored', 'main.tf');
  const original = fs.readFileSync(main, 'utf8');

  fs.writeFileSync(main, original.replace('version = "1.0.0"', 'version = "1.0.1"'));
  const version = sindri(root, ['build', '//vendored:validate']);
  assert.notEqual(version.status, 0, version.output);
  assert.match(version.output, /Module version requirements have changed/);
  assert.match(version.output, vendoredHint);

  fs.writeFileSync(main, original.replace('"acme/label/null"', '"acme/tag/null"'));
  const source = sindri(root, ['build', '//vendored:validate']);
  assert.notEqual(source.status, 0, source.output);
  assert.match(source.output, /Module source has changed/);
  assert.match(source.output, vendoredHint);
});

test('validate fails offline with the vendoring hint when a remote call was never vendored', { timeout: 15 * 60_000 }, (t) => {
  const root = workspace(t);
  fs.appendFileSync(path.join(root, 'vendored', 'main.tf'), '\nmodule "extra" {\n  source  = "acme/extra/null"\n  version = "2.0.0"\n}\n');
  const validate = sindri(root, ['build', '//vendored:validate']);
  assert.notEqual(validate.status, 0, validate.output);
  assert.match(validate.output, /Module not installed/);
  assert.match(validate.output, vendoredHint);
});

function git(cwd: string, args: string[]): void {
  const result = spawnSync('git', args, {
    cwd,
    encoding: 'utf8',
    env: {
      ...sindriEnv(),
      GIT_CONFIG_GLOBAL: '/dev/null',
      GIT_CONFIG_NOSYSTEM: '1',
      GIT_AUTHOR_DATE: '2026-01-01T00:00:00Z',
      GIT_COMMITTER_DATE: '2026-01-01T00:00:00Z',
    },
  });
  assert.equal(result.status, 0, `git ${args.join(' ')}: ${result.stdout}${result.stderr}`);
}

function tree(dir: string, prefix = ''): string[] {
  return fs
    .readdirSync(dir, { withFileTypes: true })
    .sort((a, b) => (a.name < b.name ? -1 : 1))
    .flatMap((entry) => {
      const rel = `${prefix}${entry.name}`;
      const full = path.join(dir, entry.name);
      if (entry.isDirectory()) return [`${rel}/`, ...tree(full, `${rel}/`)];
      return [`${rel} ${sha256(fs.readFileSync(full)).toString('hex')}`];
    });
}

function vendorPackage(root: string, dir: string, main: string): void {
  fs.mkdirSync(path.join(root, dir), { recursive: true });
  fs.writeFileSync(path.join(root, dir, 'main.tf'), main);
  fs.writeFileSync(
    path.join(root, dir, 'BUILD.kdl'),
    `terraform_module "${dir}" {\n    srcs {\n        glob "*.tf" "terraform_modules/**"\n    }\n}\n\nterraform_validate "validate" {\n    deps ":${dir}"\n    modules "terraform_modules"\n}\n\nterraform_modules_vendor "modules-vendor" {\n    deps ":${dir}"\n}\n`,
  );
}

function gitUpstream(t: TestContext): string {
  const upstream = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'sindri-rules-terraform-git-')));
  t.after(() => fs.rmSync(upstream, { recursive: true, force: true }));
  fs.mkdirSync(path.join(upstream, 'sub'));
  fs.mkdirSync(path.join(upstream, '.github'));
  fs.writeFileSync(
    path.join(upstream, 'main.tf'),
    'variable "name" {\n  type = string\n}\n\nmodule "sub" {\n  source = "./sub"\n}\n\noutput "id" {\n  value = "${var.name}-${module.sub.suffix}"\n}\n',
  );
  fs.writeFileSync(path.join(upstream, 'sub', 'main.tf'), 'output "suffix" {\n  value = "git"\n}\n');
  fs.writeFileSync(path.join(upstream, '.gitignore'), '*.tfstate\n');
  fs.writeFileSync(path.join(upstream, '.github', 'ci.yaml'), 'on: push\n');
  git(upstream, ['init', '-q', '-b', 'main']);
  git(upstream, ['add', '-A']);
  git(upstream, ['-c', 'user.name=t', '-c', 'user.email=t@example.invalid', 'commit', '-q', '-m', 'module']);
  git(upstream, ['tag', 'v1.0.0']);
  return upstream;
}

function gitConsumer(upstream: string, ref: string): string {
  return `module "label" {\n  source = "git::file://${upstream}?ref=${ref}"\n  name   = "x"\n}\n\noutput "id" {\n  value = module.label.id\n}\n`;
}

test('modules-vendor vendors a git module tree reproducibly, without .git or temporary paths, for validate', { timeout: 15 * 60_000 }, (t) => {
  const root = workspace(t);
  const upstream = gitUpstream(t);
  vendorPackage(root, 'consumer', gitConsumer(upstream, 'v1.0.0'));

  const missing = sindri(root, ['build', '//consumer:validate']);
  assert.notEqual(missing.status, 0, missing.output);
  assert.match(missing.output, /Module not installed/);
  assert.match(missing.output, /consumer: init failed offline\. .*`sindri run \/\/consumer:modules-vendor`/);

  const vendored = path.join(root, 'consumer', 'terraform_modules');
  const first = sindri(root, ['run', '//consumer:modules-vendor']);
  assert.equal(first.status, 0, first.output);
  assert.match(first.output, /consumer\/terraform_modules: vendored 2 module\(s\); commit it/);
  const listing = tree(vendored);
  assert.ok(!listing.some((entry) => entry.split('/').some((part) => part.startsWith('.'))), listing.join('\n'));
  const manifest = fs.readFileSync(path.join(vendored, 'modules.json'), 'utf8');
  assert.deepEqual(
    JSON.parse(manifest).Modules.map((m: { Key: string; Dir: string }) => [m.Key, m.Dir]),
    [
      ['', '.'],
      ['label', 'terraform_modules/label'],
      ['label.sub', 'terraform_modules/label/sub'],
    ],
  );
  assert.ok(!manifest.includes('sindri-tf-data') && !manifest.includes('"Dir":"/'), manifest);
  assert.ok(manifest.endsWith('}\n') && !manifest.endsWith('\n\n'), JSON.stringify(manifest));
  assert.deepEqual(
    fs.readdirSync(path.join(root, 'consumer')).filter((name) => name.startsWith('.')),
    [],
  );

  fs.writeFileSync(path.join(vendored, 'label', 'leftover.tf'), '');
  const second = sindri(root, ['run', '//consumer:modules-vendor']);
  assert.equal(second.status, 0, second.output);
  assert.deepEqual(tree(vendored), listing);

  fs.writeFileSync(path.join(vendored, 'label', 'sentinel.tf'), '');
  const before = tree(vendored);
  const dry = sindri(root, ['run', '--dry-run', '//consumer:modules-vendor']);
  assert.equal(dry.status, 0, dry.output);
  assert.match(dry.output, /would vendor 2 module\(s\); left unchanged/);
  assert.deepEqual(tree(vendored), before);
  assert.deepEqual(
    fs.readdirSync(path.join(root, 'consumer')).filter((name) => name.startsWith('.')),
    [],
  );

  const validate = sindri(root, ['build', '//consumer:validate']);
  assert.equal(validate.status, 0, validate.output);
  assert.match(validate.output, /consumer is valid/);
});

test('modules-vendor refuses a module tree with a symbolic link and leaves the vendored tree alone', { timeout: 15 * 60_000 }, (t) => {
  const root = workspace(t);
  const upstream = gitUpstream(t);
  vendorPackage(root, 'consumer', gitConsumer(upstream, 'v1.0.0'));
  const vendored = path.join(root, 'consumer', 'terraform_modules');
  const first = sindri(root, ['run', '//consumer:modules-vendor']);
  assert.equal(first.status, 0, first.output);
  const listing = tree(vendored);

  fs.symlinkSync('/etc/hosts', path.join(upstream, 'sub', 'hosts'));
  git(upstream, ['add', '-A']);
  git(upstream, ['-c', 'user.name=t', '-c', 'user.email=t@example.invalid', 'commit', '-q', '-m', 'link']);
  git(upstream, ['tag', 'v1.1.0']);
  fs.writeFileSync(path.join(root, 'consumer', 'main.tf'), gitConsumer(upstream, 'v1.1.0'));

  for (const args of [
    ['run', '--dry-run', '//consumer:modules-vendor'],
    ['run', '//consumer:modules-vendor'],
  ]) {
    const linked = sindri(root, args);
    assert.notEqual(linked.status, 0, linked.output);
    assert.match(linked.output, /consumer\/terraform_modules: left unchanged: the downloaded modules hold symbolic links/);
    assert.match(linked.output, /^\.\/label\/sub\/hosts$/m);
    assert.deepEqual(tree(vendored), listing);
  }
  assert.deepEqual(
    fs.readdirSync(path.join(root, 'consumer')).filter((name) => name.startsWith('.')),
    [],
  );
});

test(
  'modules-vendor vendors cloudposse/label/null from registry.opentofu.org and validate passes offline',
  {
    timeout: 15 * 60_000,
    skip: process.env.SINDRI_TERRAFORM_NETWORK_TEST === '1' ? false : 'needs the public OpenTofu registry; set SINDRI_TERRAFORM_NETWORK_TEST=1 to run it',
  },
  async (t) => {
    const root = workspace(t);
    vendorPackage(
      root,
      'label',
      'module "label" {\n  source  = "cloudposse/label/null"\n  version = "0.25.0"\n  name    = "x"\n}\n\noutput "id" {\n  value = module.label.id\n}\n',
    );
    const vendor = await sindriAsync(root, ['run', '//label:modules-vendor']);
    assert.equal(vendor.status, 0, vendor.output);
    const listing = tree(path.join(root, 'label', 'terraform_modules'));
    assert.ok(!listing.some((entry) => entry.split('/').some((part) => part.startsWith('.'))), listing.join('\n'));
    const again = await sindriAsync(root, ['run', '//label:modules-vendor']);
    assert.equal(again.status, 0, again.output);
    assert.deepEqual(tree(path.join(root, 'label', 'terraform_modules')), listing);

    const validate = await sindriAsync(root, ['build', '//label:validate']);
    assert.equal(validate.status, 0, validate.output);
    assert.match(validate.output, /label is valid/);
  },
);
