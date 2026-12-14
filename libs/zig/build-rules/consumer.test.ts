import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import type { AddressInfo } from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { type TestContext, test } from 'node:test';
import { archive, readSources } from './rules-archive.ts';

const rulesDir = import.meta.dirname;
const repo = path.resolve(rulesDir, '../../..');
const fixture = path.join(rulesDir, 'testdata', 'consumer');

function pinnedNode(source: string, kind: string, name: string): string {
  const lines = source.split('\n');
  const start = lines.findIndex((line) => line.startsWith(`${kind} "${name}"`));
  if (start < 0) throw new Error(`WORKSPACE.kdl has no ${kind} "${name}"`);
  if (!lines[start]!.trimEnd().endsWith('{')) return lines[start]!;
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

let builtPlugin: string | undefined;

function pluginWasm(): string {
  if (builtPlugin) return builtPlugin;
  const build = sindri(repo, ['build', '//libs/zig/plugin-typescript:wasm']);
  assert.equal(build.status, 0, build.output);
  builtPlugin = path.join(repo, 'sindri-out', 'libs', 'zig', 'plugin-typescript', 'plugin-typescript.wasm');
  return builtPlugin;
}

function consumer(t: TestContext, rules = `rules_dir ${JSON.stringify(rulesDir)}`): string {
  const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'sindri-rules-consumer-')));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  copyFixture(fixture, root);
  const pins = fs.readFileSync(path.join(repo, 'WORKSPACE.kdl'), 'utf8');
  fs.writeFileSync(
    path.join(root, 'WORKSPACE.kdl'),
    [
      'workspace "consumer"',
      rules,
      'plugin "typescript" wasm="plugin-typescript.wasm"',
      pinnedNode(pins, 'toolchain', 'bun'),
      pinnedNode(pins, 'toolchain', 'buf'),
      '',
    ].join('\n'),
  );
  fs.copyFileSync(pluginWasm(), path.join(root, 'plugin-typescript.wasm'));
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

function sindriEnv(extraEnv: Record<string, string>): Record<string, string | undefined> {
  return { ...Object.fromEntries(Object.entries(process.env).filter(([key]) => !key.startsWith('SINDRI_') || inheritedSindriEnv.has(key))), ...extraEnv };
}

function isolatedStore(store: string): Record<string, string> {
  return { SINDRI_CACHE_DIR: store, SINDRI_REMOTE_CACHE: '' };
}

function sindri(root: string, args: string[], extraEnv: Record<string, string> = {}): { status: number | null; output: string } {
  const env = sindriEnv(extraEnv);
  const [command, ...rest] = args;
  const result = spawnSync(path.join(repo, 'sindri'), [command!, '--cwd', root, ...rest], { cwd: repo, env, encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 });
  return { status: result.status, output: `${result.stdout}${result.stderr}` };
}

test('a workspace elsewhere builds Bun, Buf and npm package targets with these rules', { timeout: 15 * 60_000 }, (t) => {
  const root = consumer(t);
  const build = sindri(root, ['build', '-j', '2', '//greet:bundle', '//greet:package', '//schema:lint', '//schema:generate-check']);
  assert.equal(build.status, 0, build.output);
  assert.ok(fs.existsSync(path.join(root, 'sindri-out', 'dist', 'greet', 'index.js')), build.output);
  assert.ok(fs.existsSync(path.join(root, 'sindri-out', 'dist', 'greet', 'acme-greet.tgz')), build.output);
  assert.match(build.output, /Valid archive: @acme\/greet@1\.0\.0/);

  const generate = sindri(root, ['run', '//schema:generate', '--', '--check']);
  assert.equal(generate.status, 0, generate.output);

  const notes = path.join(root, 'gen', 'acme', 'text', 'notes');
  const committed = fs.readFileSync(path.join(notes, 'BUILD.kdl'), 'utf8');
  fs.rmSync(notes, { recursive: true });
  fs.rmSync(path.join(root, 'tools', 'protoc-gen-note'));
  const regenerate = sindri(root, ['run', '//schema:generate']);
  assert.equal(regenerate.status, 0, regenerate.output);
  assert.equal(fs.readFileSync(path.join(notes, 'note.txt'), 'utf8'), 'note\n');
  assert.equal(fs.readFileSync(path.join(notes, 'BUILD.kdl'), 'utf8'), committed);

  const pages = path.join(root, 'gen', 'acme', 'pages');
  const synced = 'filegroup "page" {\n    srcs "note.txt"\n}\n';
  fs.writeFileSync(path.join(pages, 'greet', 'BUILD.kdl'), synced);
  fs.rmSync(path.join(pages, 'greet', 'note.txt'));
  const keep = sindri(root, ['run', '//schema:generate']);
  assert.equal(keep.status, 0, keep.output);
  assert.equal(fs.readFileSync(path.join(pages, 'greet', 'note.txt'), 'utf8'), 'note\n');
  assert.equal(fs.readFileSync(path.join(pages, 'greet', 'BUILD.kdl'), 'utf8'), synced);
  const kept = sindri(root, ['build', '//schema:generate-check']);
  assert.equal(kept.status, 0, kept.output);

  fs.mkdirSync(path.join(pages, 'gone'));
  fs.writeFileSync(path.join(pages, 'gone', 'BUILD.kdl'), 'filegroup "gone" {}\n');
  const stale = sindri(root, ['build', '//schema:generate-check']);
  assert.notEqual(stale.status, 0, stale.output);
  assert.match(stale.output, /- gen\/acme\/pages\/gone\/BUILD\.kdl/);
  const prune = sindri(root, ['run', '//schema:generate']);
  assert.equal(prune.status, 0, prune.output);
  assert.equal(fs.existsSync(path.join(pages, 'gone')), false);
});

test("a consumer's generated npm policy reaches the dry-run publish", { timeout: 15 * 60_000 }, (t) => {
  const root = consumer(t);
  assert.equal(fs.existsSync(path.join(root, 'npm-policy.ts')), false);
  const lockDir = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'sindri-npm-lock-')));
  t.after(() => fs.rmSync(lockDir, { recursive: true, force: true }));
  const publish = sindri(root, ['run', '--dry-run', '//greet:publish'], { NPM_PUBLISH_LOCK_DIR: lockDir, GITHUB_REPOSITORY: '', NODE_AUTH_TOKEN: '' });
  assert.equal(publish.status, 0, publish.output);
  assert.match(publish.output, /Dry run validated: @acme\/greet@1\.0\.0/);
});

test("a consumer's stale generated code fails the packaged generator's check", { timeout: 15 * 60_000 }, (t) => {
  const root = consumer(t);
  fs.appendFileSync(path.join(root, 'gen', 'acme', 'ts', 'greet-proto', 'v1', 'index.ts'), '// stale\n');
  const check = sindri(root, ['build', '//schema:generate-check']);
  assert.notEqual(check.status, 0, check.output);
  assert.match(check.output, /out of date/);
});

function tempDir(t: TestContext, prefix: string): string {
  const dir = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), prefix)));
  t.after(() => {
    spawnSync('chmod', ['-R', 'u+w', dir]);
    fs.rmSync(dir, { recursive: true, force: true });
  });
  return dir;
}

async function serve(t: TestContext, bytes: Uint8Array): Promise<{ url: string; sha256: string }> {
  const server = http.createServer((_req, res) => res.end(bytes));
  await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve));
  t.after(() => {
    server.closeAllConnections();
    server.close();
  });
  const { port } = server.address() as AddressInfo;
  return { url: `http://127.0.0.1:${port}/sindri-rules.tar.gz`, sha256: createHash('sha256').update(bytes).digest('hex') };
}

function pinned(pin: { url: string; sha256: string }): string {
  return `rules {\n    http_archive url=${JSON.stringify(pin.url)} sha256=${JSON.stringify(pin.sha256)}\n}`;
}

function sindriAsync(root: string, args: string[], extraEnv: Record<string, string>): Promise<{ status: number | null; output: string }> {
  const env = sindriEnv(extraEnv);
  const [command, ...rest] = args;
  return new Promise((resolve, reject) => {
    const child = spawn(path.join(repo, 'sindri'), [command!, '--cwd', root, ...rest], { cwd: repo, env });
    let output = '';
    child.stdout.on('data', (d) => (output += d));
    child.stderr.on('data', (d) => (output += d));
    child.on('error', reject);
    child.on('close', (status) => resolve({ status, output }));
  });
}

function ruleCompiles(profilePath: string): { misses: number; hits: number } {
  const profile = JSON.parse(fs.readFileSync(profilePath, 'utf8'));
  const counters = profile.counters ?? profile;
  return { misses: counters.rule_compile_misses, hits: counters.rule_compile_hits + counters.rule_compile_remote_hits };
}

test('a workspace pinned to the rules archive builds with no local rules and compiles none the local tree compiled', { timeout: 15 * 60_000 }, async (t) => {
  const store = tempDir(t, 'sindri-rules-store-');
  const profiles = tempDir(t, 'sindri-rules-profile-');
  const local = consumer(t);
  const first = await sindriAsync(local, ['build', '//greet:bundle', '//:npm-policy'], isolatedStore(store));
  assert.equal(first.status, 0, first.output);

  const pin = await serve(t, archive(readSources(rulesDir)));
  const root = consumer(t, pinned(pin));
  const profile = path.join(profiles, 'archive.json');
  const build = await sindriAsync(root, ['build', '//greet:bundle', '//:npm-policy'], { ...isolatedStore(store), SINDRI_PROFILE_JSON: profile });
  assert.equal(build.status, 0, build.output);
  assert.ok(fs.existsSync(path.join(root, 'sindri-out', 'dist', 'greet', 'index.js')), build.output);
  assert.ok(fs.existsSync(path.join(root, 'sindri-out', 'npm-policy.ts')), build.output);
  const compiles = ruleCompiles(profile);
  assert.equal(compiles.misses, 0, build.output);
  assert.ok(compiles.hits > 0, build.output);
});

test('rules archived for another rule protocol fail to load with both versions', { timeout: 5 * 60_000 }, async (t) => {
  const sources = readSources(rulesDir);
  const protocol = sources.find((entry) => entry.path === 'sindri-rule/src/protocol.zig');
  assert.ok(protocol, 'sindri-rule/src/protocol.zig is not in the archive');
  protocol.data = Buffer.from(
    Buffer.from(protocol.data)
      .toString('utf8')
      .replace(/protocol_version = \d+/, 'protocol_version = 99'),
  );
  const pin = await serve(t, archive(sources));
  const root = consumer(t, pinned(pin));
  const build = await sindriAsync(root, ['build', '//greet:bundle'], isolatedStore(tempDir(t, 'sindri-rules-store-')));
  assert.notEqual(build.status, 0, build.output);
  assert.match(build.output, /speak rule protocol 99; this Sindri speaks \d+: update Sindri, or pin rules for protocol \d+/);
});

const raceTests = ['t1', 't2', 't3', 't4'];

function raceWorkspace(t: TestContext): string {
  const root = tempDir(t, 'sindri-rules-install-race-');
  const pins = fs.readFileSync(path.join(repo, 'WORKSPACE.kdl'), 'utf8');
  const files: Record<string, string> = {
    'WORKSPACE.kdl': ['workspace "install-race"', `rules_dir ${JSON.stringify(rulesDir)}`, pinnedNode(pins, 'toolchain', 'bun'), ''].join('\n'),
    'package.json': JSON.stringify({
      name: 'install-race',
      private: true,
      workspaces: ['a'],
      scripts: { postinstall: 'mkdir .installing && sleep 0.3 && rmdir .installing' },
    }),
    'a/package.json': JSON.stringify({ name: 'a', version: '1.0.0' }),
    'bun.lock': JSON.stringify({
      lockfileVersion: 2,
      configVersion: 1,
      workspaces: { '': { name: 'install-race' }, a: { name: 'a', version: '1.0.0' } },
      packages: { a: ['a@workspace:a'] },
    }),
    'BUILD.kdl': raceTests.map((name) => `bun_test "${name}" {\n    hermetic #false\n    srcs "${name}.test.ts"\n    paths "${name}.test.ts"\n}\n`).join('\n'),
  };
  for (const name of raceTests) {
    files[`${name}.test.ts`] = [
      "import { appendFileSync } from 'node:fs';",
      "import { test } from 'bun:test';",
      `test('${name}', () => {`,
      '  const start = Date.now();',
      '  Bun.sleepSync(3000);',
      `  appendFileSync('times', \`\${start} \${Date.now()}\\n\`);`,
      '});',
      '',
    ].join('\n');
  }
  for (const [file, text] of Object.entries(files)) {
    fs.mkdirSync(path.dirname(path.join(root, file)), { recursive: true });
    fs.writeFileSync(path.join(root, file), text);
  }
  return root;
}

test('concurrent Bun run targets on a workspace without node_modules install one at a time and test in parallel', { timeout: 10 * 60_000 }, (t) => {
  const root = raceWorkspace(t);
  assert.equal(fs.existsSync(path.join(root, 'node_modules')), false);
  const run = sindri(root, ['test', '-j', String(raceTests.length), ...raceTests.map((name) => `//:${name}`)]);
  assert.equal(run.status, 0, run.output);
  const spans = fs
    .readFileSync(path.join(root, 'times'), 'utf8')
    .trim()
    .split('\n')
    .map((line) => line.split(' ').map(Number) as [number, number]);
  assert.equal(spans.length, raceTests.length, run.output);
  assert.ok(Math.max(...spans.map(([start]) => start)) < Math.min(...spans.map(([, end]) => end)), `the tests did not overlap: ${JSON.stringify(spans)}`);
});
