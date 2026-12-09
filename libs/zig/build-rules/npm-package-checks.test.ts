import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { type TestContext, test } from 'node:test';

import { archiveProblems, contentProblems, loadPolicy, manifestProblems, validPackageName, validVersion } from './scripts/npm-package-checks.ts';

const policy = { scope: '@mimiskelda/', registry: 'https://npm.pkg.github.com' };
const checks = path.join(import.meta.dirname, 'scripts', 'npm-package-checks.ts');

function tempDir(t: TestContext): string {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'npm-package-checks-test-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  return dir;
}

function writePolicy(dir: string, source: string): string {
  const file = path.join(dir, 'policy.ts');
  fs.writeFileSync(file, source);
  return file;
}

const good = {
  name: '@mimiskelda/result',
  version: '0.3.0',
  dependencies: { '@mimiskelda/logging': '0.3.0' },
  publishConfig: { registry: 'https://npm.pkg.github.com', access: 'restricted' },
};
const entries = ['package/package.json', 'package/dist/index.js', 'package/dist/index.d.ts', 'package/README.md'];

test('versions follow SemVer, including prerelease identifiers', () => {
  for (const ok of ['0.1.0', '1.0.0-rc.1', '2.3.4-alpha.0.beta', '1.0.0+build.5']) assert.equal(validVersion(ok), true, ok);
  for (const bad of ['1.0', '01.0.0', '1.0.0-rc.01', 'latest', '', undefined]) assert.equal(validVersion(bad), false, String(bad));
});

test('package names must be in the policy scope', () => {
  assert.equal(validPackageName('@mimiskelda/regent-cli', policy.scope), true);
  assert.equal(validPackageName('@acme/regent-cli', '@acme/'), true);
  for (const bad of ['result', '@other/result', '@mimiskelda/Result', '@mimiskelda/../x', '@mimiskelda/'])
    assert.equal(validPackageName(bad, policy.scope), false, bad);
});

test('a well-formed private archive has no problems', () => {
  assert.deepEqual(archiveProblems({ name: good.name, tarballs: ['a.tgz'], entries, manifest: good, policy }), []);
});

test('manifest problems name each privacy or identity defect', () => {
  const problems = manifestProblems(
    {
      ...good,
      name: '@mimiskelda/other',
      version: '1.0',
      publishConfig: { registry: 'https://registry.npmjs.org', access: 'public' },
      peerDependencies: { '@mimiskelda/result': 'workspace:*' },
    },
    good.name,
    policy,
  );
  assert.equal(problems.length, 5, problems.join('\n'));
  assert.match(problems.join('\n'), /named "@mimiskelda\/other"/);
  assert.match(problems.join('\n'), /invalid version/);
  assert.match(problems.join('\n'), /different publish registry/);
  assert.match(problems.join('\n'), /non-private access: public/);
  assert.match(problems.join('\n'), /peerDependencies\.@mimiskelda\/result keeps an unresolved workspace:\* range/);
});

test('an archive for a package outside the policy scope is rejected', () => {
  assert.match(manifestProblems({ ...good, name: 'result' }, 'result', policy).join('\n'), /invalid package name for scope @mimiskelda\/: result/);
});

test('the publish registry is the one the policy names', () => {
  const acme = { scope: '@acme/', registry: 'https://npm.example.com/acme' };
  const manifest = { name: '@acme/tool', version: '1.0.0', publishConfig: { registry: acme.registry } };
  assert.deepEqual(manifestProblems(manifest, '@acme/tool', acme), []);
  assert.match(manifestProblems(manifest, '@acme/tool', { ...acme, registry: policy.registry }).join('\n'), /different publish registry/);
});

test('omitted publishConfig fields are accepted; a private: true manifest is not', () => {
  assert.deepEqual(manifestProblems({ name: good.name, version: '1.0.0' }, good.name, policy), []);
  assert.match(manifestProblems({ ...good, private: true }, good.name, policy).join('\n'), /private: true/);
  assert.deepEqual(manifestProblems(null, good.name, policy), ['package.json is not a JSON object']);
});

test('contents must exclude tests, TypeScript sources and credentials', () => {
  const problems = contentProblems([
    ...entries,
    'package/index.ts',
    'package/dist/index.test.js',
    'package/__tests__/x.js',
    'package/.npmrc',
    'package/.env.local',
    'other/file.js',
  ]);
  assert.deepEqual(problems, [
    'archive contains a TypeScript source: index.ts',
    'archive contains a test file: dist/index.test.js',
    'archive contains a test file: __tests__/x.js',
    'archive contains a credentials file: .npmrc',
    'archive contains a credentials file: .env.local',
    'unexpected archive entry outside package/: other/file.js',
  ]);
  assert.deepEqual(contentProblems(['package/dist/', 'package/dist/types.d.mts', 'package/package.json']), []);
  assert.deepEqual(contentProblems(['package/dist/index.js']), ['archive has no package/package.json']);
});

test('exactly one archive must be packed', () => {
  assert.deepEqual(archiveProblems({ name: good.name, tarballs: [], entries: [], manifest: null, policy }), ['expected exactly one package tarball; found 0']);
  assert.deepEqual(archiveProblems({ name: good.name, tarballs: ['a.tgz', 'b.tgz'], entries, manifest: good, policy }), [
    'expected exactly one package tarball; found 2',
  ]);
});

test('loadPolicy reads the scope and registry a module exports', async (t) => {
  const dir = tempDir(t);
  const file = writePolicy(dir, "export const scope = '@acme/';\nexport const registry = 'https://npm.example.com';\n");
  assert.deepEqual(await loadPolicy(file), { scope: '@acme/', registry: 'https://npm.example.com' });
});

test('loadPolicy resolves a relative module path against the working directory', async (t) => {
  const dir = tempDir(t);
  writePolicy(dir, "export const scope = '@acme/';\nexport const registry = 'https://npm.example.com';\n");
  const cwd = process.cwd();
  process.chdir(dir);
  t.after(() => process.chdir(cwd));
  assert.deepEqual(await loadPolicy('policy.ts'), { scope: '@acme/', registry: 'https://npm.example.com' });
});

test('loadPolicy rejects a scope without the @org/ form and names the module', async (t) => {
  const file = writePolicy(tempDir(t), "export const scope = '@acme';\nexport const registry = 'https://npm.example.com';\n");
  await assert.rejects(loadPolicy(file), (error: Error) => {
    assert.ok(error.message.startsWith(`invalid npm package policy ${file}:`), error.message);
    assert.match(error.message, /scope must be a string like "@org\/", got "@acme"/);
    return true;
  });
});

test('loadPolicy rejects a module missing an export or with a non-https registry', async (t) => {
  const dir = tempDir(t);
  await assert.rejects(loadPolicy(writePolicy(dir, "export const scope = '@acme/';\n")), /registry must be an https: URL, got undefined/);
  const plain = path.join(dir, 'plain.ts');
  fs.writeFileSync(plain, "export const scope = '@acme/';\nexport const registry = 'http://npm.example.com';\n");
  await assert.rejects(loadPolicy(plain), /registry must be an https: URL, got "http:\/\/npm.example.com"/);
  await assert.rejects(loadPolicy(path.join(dir, 'absent.ts')), /cannot load the npm package policy/);
});

test('the CLI validates an archive against the policy module it is given', async (t) => {
  const dir = tempDir(t);
  const file = writePolicy(dir, "export const scope = '@acme/';\nexport const registry = 'https://npm.example.com';\n");
  fs.mkdirSync(path.join(dir, 'package'));
  fs.writeFileSync(path.join(dir, 'package', 'package.json'), JSON.stringify({ name: '@acme/tool', version: '1.2.3' }));
  const tarball = path.join(dir, 'tool.tgz');
  execFileSync('tar', ['-czf', tarball, '-C', dir, 'package']);
  const cli = (...args: string[]) => spawnSync(process.execPath, [checks, ...args], { encoding: 'utf8' });

  const ok = cli('--policy', file, tarball, '@acme/tool');
  assert.equal(ok.status, 0, ok.stderr);
  assert.equal(ok.stdout.trim(), `Valid archive: @acme/tool@1.2.3 (${tarball})`);

  const wrong = cli('--policy', file, tarball, '@mimiskelda/tool');
  assert.equal(wrong.status, 1);
  assert.match(wrong.stderr, /invalid package name for scope @acme\/: @mimiskelda\/tool/);

  const missing = cli(tarball, '@acme/tool');
  assert.equal(missing.status, 1);
  assert.match(missing.stderr, /usage: npm-package-checks\.ts --policy <module> <tarball> <package name>/);
});
