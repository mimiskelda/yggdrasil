import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

function npmPublishScript() {
  const source = fs.readFileSync(new URL('npm_publish.roc', import.meta.url), 'utf8');
  const start = source.indexOf('\nscript = [\n');
  const end = source.indexOf('\n]\n', start);
  if (start < 0 || end < start) throw new Error('npm_publish.roc does not define `script` as a list of string literals');
  return source
    .slice(start, end)
    .split('\n')
    .map((line) => /^\t"(.*)",$/.exec(line))
    .filter(Boolean)
    .map(([, literal]) => literal.replace(/\\(["\\$])/g, '$1'))
    .join('\n');
}

const FAKE_BUN = `#!/bin/sh
printf '%s\\n' "$*" >>"$FAKE_BUN_LOG"
`;

function publish(t, env, args = [], { releaseConfig = false } = {}) {
  const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'npm-publish-test-')));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  fs.mkdirSync(path.join(root, 'bin'));
  fs.writeFileSync(path.join(root, 'bin', 'bun'), FAKE_BUN, { mode: 0o755 });
  fs.writeFileSync(path.join(root, 'pkg.tgz'), 'archive');
  if (releaseConfig) fs.writeFileSync(path.join(root, 'release-please-config.json'), '{}');
  const log = path.join(root, 'bun.log');
  const res = spawnSync('/bin/sh', ['-c', npmPublishScript(), '--', 'pkg.tgz', '@mimiskelda/result', 'policy/npm.ts', ...args], {
    cwd: root,
    env: {
      PATH: `${path.join(root, 'bin')}:${process.env.PATH}`,
      SINDRI_WORKSPACE_ROOT: root,
      SINDRI_TOOLCHAIN_RULE_SCRIPTS: '/rules/scripts',
      FAKE_BUN_LOG: log,
      ...env,
    },
    encoding: 'utf8',
  });
  assert.equal(res.status, 0, res.stderr);
  return fs.readFileSync(log, 'utf8').trim().replaceAll(root, '<root>');
}

const publisher = '/rules/scripts/npm-publish.ts --policy <root>/policy/npm.ts --name @mimiskelda/result';

test('SINDRI_DRY_RUN=1 adds --dry-run to the publish script', (t) => {
  assert.equal(publish(t, { SINDRI_DRY_RUN: '1' }, ['--tag', 'next']), `${publisher} --tag next --dry-run`);
});

test('without SINDRI_DRY_RUN the publish script gets only the given arguments', (t) => {
  assert.equal(publish(t, {}, ['--tag', 'next']), `${publisher} --tag next`);
  assert.equal(publish(t, { SINDRI_DRY_RUN: '0' }), publisher);
});

test("the workspace's release-please config reaches the publish script when it exists", (t) => {
  assert.equal(publish(t, {}, ['--tag', 'next'], { releaseConfig: true }), `${publisher} --release-config <root>/release-please-config.json --tag next`);
});
