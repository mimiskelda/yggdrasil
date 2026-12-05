import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { type TestContext, test } from 'node:test';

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

function consumer(t: TestContext): string {
  const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'sindri-rules-consumer-')));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  copyFixture(fixture, root);
  const pins = fs.readFileSync(path.join(repo, 'WORKSPACE.kdl'), 'utf8');
  fs.writeFileSync(
    path.join(root, 'WORKSPACE.kdl'),
    [
      'workspace "consumer"',
      `rules_dir ${JSON.stringify(rulesDir)}`,
      'bun_packages "bun_packages" lockfile="bun.lock"',
      pinnedNode(pins, 'toolchain', 'bun'),
      pinnedNode(pins, 'toolchain', 'buf'),
      '',
    ].join('\n'),
  );
  return root;
}

function sindri(root: string, args: string[]): { status: number | null; output: string } {
  const launcherTools = new Set(['SINDRI_ROC', 'SINDRI_ZIG', 'SINDRI_BUN']);
  const env = Object.fromEntries(Object.entries(process.env).filter(([key]) => !key.startsWith('SINDRI_') || launcherTools.has(key)));
  const [command, ...rest] = args;
  const result = spawnSync(path.join(repo, 'sindri'), [command!, '--cwd', root, ...rest], { cwd: repo, env, encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 });
  return { status: result.status, output: `${result.stdout}${result.stderr}` };
}

test('a workspace elsewhere builds Bun, Buf and npm package targets with these rules', { timeout: 15 * 60_000 }, (t) => {
  const root = consumer(t);
  const build = sindri(root, ['build', '-j', '2', '//greet:bundle', '//greet:package', '//proto:lint', '//proto:generate-check']);
  assert.equal(build.status, 0, build.output);
  assert.ok(fs.existsSync(path.join(root, 'sindri-out', 'dist', 'greet', 'index.js')), build.output);
  assert.ok(fs.existsSync(path.join(root, 'sindri-out', 'dist', 'greet', 'acme-greet.tgz')), build.output);
  assert.match(build.output, /Valid archive: @acme\/greet@1\.0\.0/);

  const generate = sindri(root, ['run', '//proto:generate', '--', '--check']);
  assert.equal(generate.status, 0, generate.output);
});

test("a consumer's stale generated code fails the packaged generator's check", { timeout: 15 * 60_000 }, (t) => {
  const root = consumer(t);
  fs.appendFileSync(path.join(root, 'gen', 'ts', 'greet-proto', 'v1', 'index.ts'), '// stale\n');
  const check = sindri(root, ['build', '//proto:generate-check']);
  assert.notEqual(check.status, 0, check.output);
  assert.match(check.output, /out of date/);
});
