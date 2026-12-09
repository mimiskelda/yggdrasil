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
  fs.writeFileSync(policy, `export const scope = '@acme/';\nexport const registry = '${registry}';\nexport const packageNames = ['@acme/logging'];\n`);
  const bin = path.join(root, 'bin');
  const source = path.join(root, 'source');
  fs.mkdirSync(bin);
  fs.mkdirSync(path.join(source, 'package'), { recursive: true });
  fs.writeFileSync(path.join(source, 'package', 'package.json'), JSON.stringify(manifest));
  fs.writeFileSync(
    path.join(bin, 'gh'),
    [
      '#!/bin/sh',
      'printf "%s\\n" "$2" >> "$GH_LOG"',
      'case "$2" in',
      '  repos/*) echo true ;;',
      '  orgs/*)',
      '    if [ -f "$ABSENT_DIR/${2##*/}" ]; then echo "gh: Not Found (HTTP 404)" >&2; exit 1; fi',
      '    if [ -f "$PUBLIC_FLAG" ] || [ "$2" = "orgs/acme/packages/npm/$PUBLIC_PACKAGE" ] || { [ -f "$POST_PUBLIC_FLAG" ] && [ "$2" = "orgs/acme/packages/npm/$POST_PUBLIC_PACKAGE" ]; }; then echo public; else echo private; fi ;;',
      '  *) exit 1 ;;',
      'esac',
      '',
    ].join('\n'),
    { mode: 0o755 },
  );
  fs.writeFileSync(
    path.join(bin, 'bun'),
    [
      '#!/bin/sh',
      'printf "%s\\n" "$*" >> "$UPLOAD_LOG"',
      'tar -xOf "$2" package/package.json > "$MANIFEST_LOG"',
      'if [ -n "$UPLOAD_SECONDS" ]; then',
      '  mkdir -p "$RUNNING_DIR" && touch "$RUNNING_DIR/$$" && sleep "$UPLOAD_SECONDS"',
      '  if [ "$(ls "$RUNNING_DIR" | wc -l)" -gt 1 ]; then echo overlap >> "$OVERLAP_LOG"; fi',
      '  rm -f "$RUNNING_DIR/$$"',
      'fi',
      'rm -f "$ABSENT_DIR"/*',
      'if [ "$MAKE_PUBLIC" = 1 ]; then touch "$PUBLIC_FLAG"; fi',
      'if [ "$MAKE_SIBLING_PUBLIC" = 1 ]; then touch "$POST_PUBLIC_FLAG"; fi',
      '',
    ].join('\n'),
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
    GH_LOG: path.join(root, 'gh-calls'),
    ABSENT_DIR: path.join(root, 'absent'),
    UPLOAD_SECONDS: '',
    RUNNING_DIR: path.join(root, 'running'),
    OVERLAP_LOG: path.join(root, 'overlaps'),
  };
  fs.mkdirSync(env.ABSENT_DIR);
  return { root, policy, cwd, env, workdir };
}

function invoke(
  cwd: string,
  env: NodeJS.ProcessEnv,
  args: readonly string[] = ['--policy', path.join(cwd, '..', 'policy.ts')],
): Promise<{ code: number | null; stderr: string; stdout: string }> {
  return new Promise((resolve, reject) => {
    const proc = spawn(process.execPath, [driver, '--name', '@acme/result', '--version', '0.2.0-rc.1', '--tag', 'rc', ...args], { cwd, env });
    let stderr = '';
    let stdout = '';
    proc.stderr.on('data', (chunk: Buffer) => {
      stderr += chunk.toString();
    });
    proc.stdout.on('data', (chunk: Buffer) => {
      stdout += chunk.toString();
    });
    proc.on('error', reject);
    proc.on('close', (code) => resolve({ code, stderr, stdout }));
  });
}

function lines(file: string | undefined): string[] {
  return file && fs.existsSync(file) ? fs.readFileSync(file, 'utf8').trim().split('\n').filter(Boolean) : [];
}

const nonce = 'release-1234abcd';

function guarded(cwd: string, flag: string, value = nonce): string[] {
  return ['--policy', path.join(cwd, '..', 'policy.ts'), flag, value];
}

function guardFile(root: string): string {
  return path.join(root, 'lock', 'privacy-guard.json');
}

function writeGuard(root: string, overrides: Record<string, unknown>): void {
  fs.mkdirSync(path.join(root, 'lock'), { recursive: true });
  const guard = {
    nonce,
    repository: 'acme/widgets',
    checked: true,
    names: ['@acme/result', '@acme/logging'],
    existing: ['@acme/result', '@acme/logging'],
    checkedAt: Date.now(),
  };
  fs.writeFileSync(guardFile(root), JSON.stringify({ ...guard, ...overrides }));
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

test('the policy names every package to check, as a list or a function', async (t) => {
  const { root, cwd, env } = fixture(t);
  const args = (policy: string) => ['--policy', policy, '--dry-run'];
  const listed = path.join(root, 'listed.ts');
  fs.writeFileSync(listed, `export const scope = '@acme/';\nexport const registry = '${registry}';\nexport const packageNames = ['@acme/logging'];\n`);
  const computed = path.join(root, 'computed.ts');
  fs.writeFileSync(
    computed,
    `export const scope = '@acme/';\nexport const registry = '${registry}';\nexport async function packageNames() { return ['@acme/logging']; }\n`,
  );
  env.PUBLIC_PACKAGE = 'logging';
  const results = await Promise.all([listed, computed].map((policy, index) => invoke(cwd[index] as string, env, args(policy))));
  for (const checked of results) {
    assert.notEqual(checked.code, 0);
    assert.match(checked.stderr, /package @acme\/logging is public, not private/);
  }
  assert.equal(fs.existsSync(env.UPLOAD_LOG), false);
});

test('a policy without packageNames is refused with the migration', async (t) => {
  const { root, cwd, env } = fixture(t);
  const policy = path.join(root, 'old.ts');
  fs.writeFileSync(policy, `export const scope = '@acme/';\nexport const registry = '${registry}';\n`);
  const result = await invoke(cwd[0], env, ['--policy', policy, '--dry-run']);
  assert.notEqual(result.code, 0);
  assert.match(result.stderr, /exports no packageNames: .*no longer reads release-please-config\.json/);
  assert.deepEqual(lines(env.GH_LOG), []);
  assert.equal(fs.existsSync(env.UPLOAD_LOG), false);
});

test('policy package names that are not a string list or leave the scope are refused', async (t) => {
  const { root, cwd, env } = fixture(t);
  const cases: [string, RegExp][] = [
    ["'@acme/logging'", /packageNames must be a string array or a function returning one, got "@acme\/logging"/],
    ["() => { throw new Error('no manifest'); }", /packageNames failed: no manifest/],
    ["['@other/logging']", /invalid package name for scope @acme\/: @other\/logging/],
  ];
  const results = await Promise.all(
    cases.map(([value], index) => {
      const policy = path.join(root, `bad-${index}.ts`);
      fs.writeFileSync(policy, `export const scope = '@acme/';\nexport const registry = '${registry}';\nexport const packageNames = ${value};\n`);
      return invoke(cwd[0], env, ['--policy', policy, '--dry-run']);
    }),
  );
  for (const [index, result] of results.entries()) {
    assert.notEqual(result.code, 0);
    assert.match(result.stderr, cases[index]?.[1] as RegExp);
  }
  assert.equal(fs.existsSync(env.UPLOAD_LOG), false);
});

test('a hand run checks the repository and every package before upload and every package after', async (t) => {
  const { cwd, env } = fixture(t);
  const result = await invoke(cwd[0], env);
  assert.equal(result.code, 0, result.stderr);
  assert.deepEqual(lines(env.GH_LOG), [
    'repos/acme/widgets',
    'orgs/acme/packages/npm/result',
    'orgs/acme/packages/npm/logging',
    'orgs/acme/packages/npm/result',
    'orgs/acme/packages/npm/logging',
  ]);
  assert.match(result.stdout, /Published privately: @acme\/result@0\.2\.0-rc\.1 \(rc\) in \d+\.\ds \(checks \d+\.\ds, upload \d+\.\ds, verify \d+\.\ds\)/);
});

test('recording the privacy guard writes a private record of the existing packages', async (t) => {
  const { root, cwd, env } = fixture(t);
  fs.writeFileSync(path.join(env.ABSENT_DIR, 'logging'), '');
  const result = await invoke(cwd[0], env, guarded(cwd[0], '--privacy-guard-record'));
  assert.equal(result.code, 0, result.stderr);
  assert.match(result.stdout, /Privacy guard recorded: 2 packages private or absent \(1 existing\) in acme\/widgets in \d+\.\ds/);
  const guard = JSON.parse(fs.readFileSync(guardFile(root), 'utf8'));
  assert.deepEqual(
    { ...guard, checkedAt: typeof guard.checkedAt },
    { nonce, repository: 'acme/widgets', checked: true, names: ['@acme/result', '@acme/logging'], existing: ['@acme/result'], checkedAt: 'number' },
  );
  assert.equal(fs.statSync(guardFile(root)).mode & 0o777, 0o600);
  assert.equal(fs.existsSync(env.UPLOAD_LOG), false);
});

test('a public package refuses the privacy guard record and any guarded publish after it', async (t) => {
  const { root, cwd, env } = fixture(t);
  env.PUBLIC_PACKAGE = 'logging';
  const record = await invoke(cwd[0], env, guarded(cwd[0], '--privacy-guard-record'));
  assert.notEqual(record.code, 0);
  assert.match(record.stderr, /logging is public/);
  assert.equal(fs.existsSync(guardFile(root)), false);
  assert.equal(fs.existsSync(path.join(root, 'lock', 'aborted.json')), true);

  env.PUBLIC_PACKAGE = '';
  const publish = await invoke(cwd[1], env, guarded(cwd[1], '--privacy-guard'));
  assert.notEqual(publish.code, 0);
  assert.match(publish.stderr, /previous publication failed/);
  assert.equal(fs.existsSync(env.UPLOAD_LOG), false);
});

const guardProblems: [string, (root: string) => void, (env: NodeJS.ProcessEnv) => NodeJS.ProcessEnv, string, RegExp][] = [
  ['missing', (root) => fs.rmSync(guardFile(root), { force: true }), (env) => env, nonce, /missing/],
  ['wrong nonce', (root) => writeGuard(root, {}), (env) => env, 'release-other-nonce', /nonce does not match/],
  ['name not checked', (root) => writeGuard(root, { names: ['@acme/logging'] }), (env) => env, nonce, /@acme\/result was not checked/],
  [
    'other repository',
    (root) => writeGuard(root, {}),
    (env) => ({ ...env, GITHUB_REPOSITORY: 'acme/gadgets' }),
    nonce,
    /recorded for repository acme\/widgets, not acme\/gadgets/,
  ],
  ['missing a sibling', (root) => writeGuard(root, { names: ['@acme/result'] }), (env) => env, nonce, /@acme\/logging was not checked/],
  ['from an unchecked dry run', (root) => writeGuard(root, { checked: false }), (env) => env, nonce, /holds no privacy check/],
  [
    'without a repository',
    (root) => writeGuard(root, { repository: null }),
    (env) => {
      const { GITHUB_REPOSITORY: _repository, ...unset } = env;
      return unset;
    },
    nonce,
    /holds no privacy check/,
  ],
  ['stale', (root) => writeGuard(root, { checkedAt: Date.now() - 7 * 60 * 60 * 1000 }), (env) => env, nonce, /older than 6 hours/],
  ['future', (root) => writeGuard(root, { checkedAt: Date.now() + 60 * 60 * 1000 }), (env) => env, nonce, /in the future/],
  [
    'unreadable',
    (root) => {
      writeGuard(root, {});
      fs.writeFileSync(guardFile(root), '{');
    },
    (env) => env,
    nonce,
    /unreadable record/,
  ],
];

for (const [label, arrange, caseEnv, value, expected] of guardProblems) {
  test(`a guarded publish fails before upload when the privacy guard is ${label}`, async (t) => {
    const { root, cwd, env } = fixture(t);
    arrange(root);
    const result = await invoke(cwd[0], caseEnv(env), guarded(cwd[0], '--privacy-guard', value));
    assert.notEqual(result.code, 0);
    assert.match(result.stderr, expected);
    assert.match(result.stderr, /run --privacy-guard-record first/);
    assert.equal(fs.existsSync(env.UPLOAD_LOG), false);
    assert.deepEqual(lines(env.GH_LOG), []);
    assert.equal(fs.existsSync(path.join(root, 'lock', 'aborted.json')), false);
  });
}

test('a guarded publish looks up only its own package, and only after upload', async (t) => {
  const { cwd, env } = fixture(t);
  const record = await invoke(cwd[0], env, guarded(cwd[0], '--privacy-guard-record'));
  assert.equal(record.code, 0, record.stderr);
  fs.rmSync(env.GH_LOG);
  const events = { ...env, UPLOAD_LOG: env.GH_LOG };
  const result = await invoke(cwd[1], events, guarded(cwd[1], '--privacy-guard'));
  assert.equal(result.code, 0, result.stderr);
  const log = lines(env.GH_LOG);
  assert.equal(log.length, 2);
  assert.match(log[0]!, /--access restricted/);
  assert.equal(log[1], 'orgs/acme/packages/npm/result');
  assert.match(result.stdout, /Published privately: @acme\/result@0\.2\.0-rc\.1 \(rc\) in \d+\.\ds \(checks/);
});

test('a guarded publish that turns public writes the marker and stops later guarded publishes', async (t) => {
  const { root, cwd, env, workdir } = fixture(t);
  const third = workdir('three');
  const record = await invoke(cwd[0], env, guarded(cwd[0], '--privacy-guard-record'));
  assert.equal(record.code, 0, record.stderr);
  const failed = await invoke(cwd[1], { ...env, MAKE_PUBLIC: '1' }, guarded(cwd[1], '--privacy-guard'));
  assert.notEqual(failed.code, 0);
  assert.match(failed.stderr, /result is public, not private/);
  assert.match(fs.readFileSync(path.join(root, 'lock', 'aborted.json'), 'utf8'), /result is public/);

  fs.rmSync(env.PUBLIC_FLAG);
  const refused = await invoke(third, env, guarded(third, '--privacy-guard'));
  assert.notEqual(refused.code, 0);
  assert.match(refused.stderr, /previous publication failed/);
  assert.equal(lines(env.UPLOAD_LOG).length, 1);
});

test('guarded publishes of existing packages upload concurrently', async (t) => {
  const { cwd, env, workdir } = fixture(t);
  const record = await invoke(cwd[0], env, guarded(cwd[0], '--privacy-guard-record'));
  assert.equal(record.code, 0, record.stderr);
  const results = await Promise.all(
    [workdir('three'), workdir('four')].map((dir) => invoke(dir, { ...env, UPLOAD_SECONDS: '1' }, guarded(dir, '--privacy-guard'))),
  );
  for (const result of results) assert.equal(result.code, 0, result.stderr);
  assert.notDeepEqual(lines(env.OVERLAP_LOG), []);
});

test('guarded first publications of absent packages hold the lock and do not overlap', async (t) => {
  const { root, cwd, env, workdir } = fixture(t);
  fs.writeFileSync(path.join(env.ABSENT_DIR, 'result'), '');
  const record = await invoke(cwd[0], env, guarded(cwd[0], '--privacy-guard-record'));
  assert.equal(record.code, 0, record.stderr);
  assert.deepEqual(JSON.parse(fs.readFileSync(guardFile(root), 'utf8')).existing, ['@acme/logging']);
  const results = await Promise.all(
    [workdir('three'), workdir('four')].map((dir) => invoke(dir, { ...env, UPLOAD_SECONDS: '1' }, guarded(dir, '--privacy-guard'))),
  );
  for (const result of results) assert.equal(result.code, 0, result.stderr);
  assert.equal(lines(env.UPLOAD_LOG).length, 2);
  assert.deepEqual(lines(env.OVERLAP_LOG), []);
});

test('verifying the privacy guard passes and removes the record', async (t) => {
  const { root, cwd, env } = fixture(t);
  const record = await invoke(cwd[0], env, guarded(cwd[0], '--privacy-guard-record'));
  assert.equal(record.code, 0, record.stderr);
  const verify = await invoke(cwd[1], env, guarded(cwd[1], '--privacy-guard-verify'));
  assert.equal(verify.code, 0, verify.stderr);
  assert.match(verify.stdout, /Privacy guard verified: 2 packages private or absent in acme\/widgets in \d+\.\ds/);
  assert.equal(fs.existsSync(guardFile(root)), false);
  assert.equal(fs.existsSync(path.join(root, 'lock', 'aborted.json')), false);
  assert.equal(fs.existsSync(env.UPLOAD_LOG), false);
});

test('verifying the privacy guard fails, writes the marker and removes the record when a package turned public', async (t) => {
  const { root, cwd, env } = fixture(t);
  const record = await invoke(cwd[0], env, guarded(cwd[0], '--privacy-guard-record'));
  assert.equal(record.code, 0, record.stderr);
  env.PUBLIC_PACKAGE = 'logging';
  const verify = await invoke(cwd[1], env, guarded(cwd[1], '--privacy-guard-verify'));
  assert.notEqual(verify.code, 0);
  assert.match(verify.stderr, /logging is public/);
  assert.equal(fs.existsSync(guardFile(root)), false);
  assert.equal(fs.existsSync(path.join(root, 'lock', 'aborted.json')), true);
});

test('verifying needs the recorded nonce and keeps a record of another nonce', async (t) => {
  const { root, cwd, env } = fixture(t);
  const missing = await invoke(cwd[0], env, guarded(cwd[0], '--privacy-guard-verify'));
  assert.notEqual(missing.code, 0);
  assert.match(missing.stderr, /privacy guard .*: missing; run --privacy-guard-record first/);
  writeGuard(root, {});
  const other = await invoke(cwd[0], env, guarded(cwd[0], '--privacy-guard-verify', 'release-other-nonce'));
  assert.notEqual(other.code, 0);
  assert.match(other.stderr, /nonce does not match/);
  assert.equal(fs.existsSync(guardFile(root)), true);
  assert.deepEqual(lines(env.GH_LOG), []);
});

test('verifying refuses another repository than the recorded one and keeps the record', async (t) => {
  const { root, cwd, env } = fixture(t);
  const record = await invoke(cwd[0], env, guarded(cwd[0], '--privacy-guard-record'));
  assert.equal(record.code, 0, record.stderr);
  const calls = lines(env.GH_LOG).length;
  const other = await invoke(cwd[1], { ...env, GITHUB_REPOSITORY: 'acme/other' }, guarded(cwd[1], '--privacy-guard-verify'));
  assert.notEqual(other.code, 0);
  assert.match(other.stderr, /recorded for acme\/widgets, not acme\/other/);
  const { GITHUB_REPOSITORY: _repository, ...unset } = env;
  const dry = await invoke(cwd[1], unset, [...guarded(cwd[1], '--privacy-guard-verify'), '--dry-run']);
  assert.notEqual(dry.code, 0);
  assert.match(dry.stderr, /recorded for acme\/widgets, not an unset GITHUB_REPOSITORY/);
  assert.equal(fs.existsSync(guardFile(root)), true);
  assert.equal(lines(env.GH_LOG).length, calls);
});

test('the privacy guard flags are exclusive and need a well-formed nonce', async (t) => {
  const { cwd, env } = fixture(t);
  const both = await invoke(cwd[0], env, [...guarded(cwd[0], '--privacy-guard-record'), '--privacy-guard-verify', nonce]);
  assert.notEqual(both.code, 0);
  assert.match(both.stderr, /--privacy-guard-record and --privacy-guard-verify are mutually exclusive/);
  const short = await invoke(cwd[0], env, guarded(cwd[0], '--privacy-guard', 'short'));
  assert.notEqual(short.code, 0);
  assert.match(short.stderr, /invalid --privacy-guard nonce/);
  const flag = await invoke(cwd[0], env, [...guarded(cwd[0], '--privacy-guard', '--dry-run'), '--dry-run']);
  assert.notEqual(flag.code, 0);
  assert.match(flag.stderr, /invalid --privacy-guard nonce/);
  assert.equal(fs.existsSync(env.UPLOAD_LOG), false);
  assert.deepEqual(lines(env.GH_LOG), []);
});

test('a dry-run record without GITHUB_REPOSITORY skips the checks and records no repository', async (t) => {
  const { root, cwd, env } = fixture(t);
  const { GITHUB_REPOSITORY: _repository, ...unset } = env;
  const record = await invoke(cwd[0], unset, [...guarded(cwd[0], '--privacy-guard-record'), '--dry-run']);
  assert.equal(record.code, 0, record.stderr);
  assert.match(record.stdout, /repository privacy checks skipped/);
  assert.equal(JSON.parse(fs.readFileSync(guardFile(root), 'utf8')).repository, null);
  const publish = await invoke(cwd[1], unset, [...guarded(cwd[1], '--privacy-guard'), '--dry-run']);
  assert.equal(publish.code, 0, publish.stderr);
  assert.match(publish.stdout, /Dry run validated: @acme\/result@0\.2\.0-rc\.1 \(rc\) in /);
  assert.deepEqual(lines(env.GH_LOG), []);
  const uploads = lines(env.UPLOAD_LOG).length;
  const upload = await invoke(cwd[1], unset, guarded(cwd[1], '--privacy-guard'));
  assert.notEqual(upload.code, 0);
  assert.match(upload.stderr, /holds no privacy check/);
  assert.equal(lines(env.UPLOAD_LOG).length, uploads);
});
