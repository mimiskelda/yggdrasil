import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { type TestContext, test } from 'node:test';

const driver = path.join(import.meta.dirname, 'scripts', 'npm-publish.ts');
const registry = 'https://npm.example.com/acme';

function fixture(t: TestContext, manifest: Record<string, unknown> = { name: '@acme/result', version: '0.1.0' }) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'npm-publisher-test-'));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const policy = path.join(root, 'policy.ts');
  fs.writeFileSync(policy, `export const scope = '@acme/';\nexport const registry = '${registry}';\n`);
  const bin = path.join(root, 'bin');
  const source = path.join(root, 'source');
  fs.mkdirSync(bin);
  fs.mkdirSync(path.join(source, 'package'), { recursive: true });
  fs.writeFileSync(path.join(source, 'package', 'package.json'), JSON.stringify(manifest));
  fs.writeFileSync(
    path.join(bin, 'gh'),
    '#!/bin/sh\ncase "$2" in repos/*) echo true ;; orgs/*) if [ -f "$PUBLIC_FLAG" ] || [ "$2" = "orgs/acme/packages/npm/$PUBLIC_PACKAGE" ] || { [ -f "$POST_PUBLIC_FLAG" ] && [ "$2" = "orgs/acme/packages/npm/$POST_PUBLIC_PACKAGE" ]; }; then echo public; else echo private; fi ;; *) exit 1 ;; esac\n',
    { mode: 0o755 },
  );
  fs.writeFileSync(
    path.join(bin, 'bun'),
    '#!/bin/sh\nprintf "%s\\n" "$*" >> "$UPLOAD_LOG"\ntar -xOf "$2" package/package.json > "$MANIFEST_LOG"\nif [ "$MAKE_PUBLIC" = 1 ]; then touch "$PUBLIC_FLAG"; fi\nif [ "$MAKE_SIBLING_PUBLIC" = 1 ]; then touch "$POST_PUBLIC_FLAG"; fi\n',
    { mode: 0o755 },
  );
  const workdir = (name: string): string => {
    const dir = path.join(root, name);
    fs.mkdirSync(dir);
    execFileSync('tar', ['-czf', path.join(dir, 'package.tgz'), '-C', source, 'package']);
    return dir;
  };
  const cwd: [string, string] = [workdir('one'), workdir('two')];
  const env = {
    ...process.env,
    PATH: `${bin}${path.delimiter}${process.env.PATH}`,
    GITHUB_REPOSITORY: 'acme/widgets',
    NODE_AUTH_TOKEN: 'test-only',
    NPM_PUBLISH_LOCK_DIR: path.join(root, 'lock'),
    PUBLIC_FLAG: path.join(root, 'public'),
    PUBLIC_PACKAGE: '',
    POST_PUBLIC_FLAG: path.join(root, 'post-public'),
    POST_PUBLIC_PACKAGE: '',
    UPLOAD_LOG: path.join(root, 'uploads'),
    MANIFEST_LOG: path.join(root, 'manifest'),
    MAKE_PUBLIC: '0',
    MAKE_SIBLING_PUBLIC: '0',
  };
  return { root, policy, cwd, env };
}

function invoke(
  cwd: string,
  env: NodeJS.ProcessEnv,
  args: readonly string[] = ['--policy', path.join(cwd, '..', 'policy.ts'), '--check-name', '@acme/logging'],
): Promise<{ code: number | null; stderr: string }> {
  return new Promise((resolve, reject) => {
    const proc = spawn(process.execPath, [driver, '--name', '@acme/result', '--version', '0.2.0-rc.1', '--tag', 'rc', ...args], { cwd, env });
    let stderr = '';
    proc.stderr.on('data', (chunk: Buffer) => {
      stderr += chunk.toString();
    });
    proc.on('error', reject);
    proc.on('close', (code) => resolve({ code, stderr }));
  });
}

test('publishes the requested version and tag without changing the source archive', async (t) => {
  const { root, cwd, env } = fixture(t);
  const result = await invoke(cwd[0], env);
  assert.equal(result.code, 0, result.stderr);
  assert.equal(JSON.parse(fs.readFileSync(env.MANIFEST_LOG, 'utf8')).version, '0.2.0-rc.1');
  assert.match(fs.readFileSync(env.UPLOAD_LOG, 'utf8'), new RegExp(`--registry ${registry} --access restricted --tag rc`));
  assert.equal(fs.readFileSync(path.join(cwd[0], '.npmrc'), 'utf8'), `@acme:registry=${registry}\n//npm.example.com/acme/:_authToken=\${NODE_AUTH_TOKEN}\n`);
  const original = execFileSync('tar', ['-xOf', path.join(cwd[0], 'package.tgz'), 'package/package.json'], { encoding: 'utf8' });
  assert.equal(JSON.parse(original).version, '0.1.0');
  assert.equal(fs.existsSync(path.join(root, 'lock', 'aborted.json')), false);
});

test('an archive failing the package checks is refused before any lookup or upload', async (t) => {
  const { cwd, env } = fixture(t, { name: '@acme/result', version: '0.1.0', publishConfig: { access: 'public' } });
  env.PUBLIC_PACKAGE = 'logging';
  const result = await invoke(cwd[0], env);
  assert.notEqual(result.code, 0);
  assert.match(result.stderr, /invalid archive for @acme\/result:\n\s+archive requests non-private access: public/);
  assert.doesNotMatch(result.stderr, /logging is public/);
  assert.equal(fs.existsSync(env.UPLOAD_LOG), false);
});

test('a public sibling package prevents any upload', async (t) => {
  const { cwd, env } = fixture(t);
  env.PUBLIC_PACKAGE = 'logging';
  const result = await invoke(cwd[0], env);
  assert.notEqual(result.code, 0);
  assert.match(result.stderr, /logging is public/);
  assert.equal(fs.existsSync(env.UPLOAD_LOG), false);
});

test('missing registry credentials fail before upload', async (t) => {
  const { cwd, env } = fixture(t);
  env.NODE_AUTH_TOKEN = '';
  const result = await invoke(cwd[0], env);
  assert.notEqual(result.code, 0);
  assert.match(result.stderr, /NODE_AUTH_TOKEN is required/);
  assert.equal(fs.existsSync(env.UPLOAD_LOG), false);
});

test('a public post-publish result prevents another concurrent upload', async (t) => {
  const { root, cwd, env } = fixture(t);
  env.MAKE_PUBLIC = '1';
  const results = await Promise.all(cwd.map((dir) => invoke(dir, env)));
  assert.deepEqual(
    results.map((result) => result.code),
    [1, 1],
  );
  assert.match(results.map((result) => result.stderr).join('\n'), /not private/);
  assert.match(results.map((result) => result.stderr).join('\n'), /previous publication failed/);
  assert.equal(fs.readFileSync(env.UPLOAD_LOG, 'utf8').trim().split('\n').length, 1);
  assert.equal(fs.existsSync(path.join(root, 'lock', 'aborted.json')), true);
});

test('a sibling that becomes public after upload fails the run and writes the marker', async (t) => {
  const { root, cwd, env } = fixture(t);
  env.POST_PUBLIC_PACKAGE = 'logging';
  env.MAKE_SIBLING_PUBLIC = '1';
  const result = await invoke(cwd[0], env);
  assert.notEqual(result.code, 0);
  assert.match(result.stderr, /logging is public/);
  assert.equal(fs.readFileSync(env.UPLOAD_LOG, 'utf8').trim().split('\n').length, 1);
  assert.equal(fs.existsSync(path.join(root, 'lock', 'aborted.json')), true);
});

test('a dry run without --policy fails before anything is read or uploaded', async (t) => {
  const { cwd, env } = fixture(t);
  const result = await invoke(cwd[0], env, ['--dry-run']);
  assert.notEqual(result.code, 0);
  assert.match(result.stderr, /missing required --policy/);
  assert.equal(fs.existsSync(env.UPLOAD_LOG), false);
});

test('a package outside the policy scope is refused', async (t) => {
  const { policy, cwd, env } = fixture(t);
  const result = await invoke(cwd[0], env, ['--policy', policy, '--check-name', '@other/logging', '--dry-run']);
  assert.notEqual(result.code, 0);
  assert.match(result.stderr, /invalid package name for scope @acme\/: @other\/logging/);
  assert.equal(fs.existsSync(env.UPLOAD_LOG), false);
});

test('--release-config checks every node package of the config in the policy scope', async (t) => {
  const { root, policy, cwd, env } = fixture(t);
  const config = path.join(root, 'repo', 'release-please-config.json');
  const packages: Record<string, [string, string | null]> = {
    'libs/logging': ['node', '@acme/logging'],
    'libs/foreign': ['node', '@other/foreign'],
    'libs/crate': ['rust', '@acme/crate'],
    'libs/absent': ['node', null],
  };
  for (const [dir, [, name]] of Object.entries(packages)) {
    fs.mkdirSync(path.join(root, 'repo', dir), { recursive: true });
    if (name) fs.writeFileSync(path.join(root, 'repo', dir, 'package.json'), JSON.stringify({ name }));
  }
  fs.writeFileSync(config, JSON.stringify({ packages: Object.fromEntries(Object.entries(packages).map(([dir, [type]]) => [dir, { 'release-type': type }])) }));
  const args = ['--policy', policy, '--release-config', config, '--dry-run'];

  env.PUBLIC_PACKAGE = 'logging';
  const checked = await invoke(cwd[0], env, args);
  assert.notEqual(checked.code, 0);
  assert.match(checked.stderr, /package @acme\/logging is public, not private/);

  env.PUBLIC_PACKAGE = 'crate';
  const skipped = await invoke(cwd[1], env, args);
  assert.equal(skipped.code, 0, skipped.stderr);
  assert.match(fs.readFileSync(env.UPLOAD_LOG, 'utf8'), /--dry-run/);
});
