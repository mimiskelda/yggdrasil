import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { ruleLines } from './rule-script.mjs';

const SCRIPT = ruleLines('github_release_asset.zig', 'script_lines').join('\n');
const ASSET = 'dist/release-assets/tool-linux-x64';

const FAKE_GH = `#!/bin/sh
printf '%s\\n' "$*" >>"$FAKE_GH_LOG"
case "$1 $2" in
  "release view")
    [ "$3" = "$FAKE_GH_RELEASE" ] || { echo "release not found" >&2; exit 1; }
    case "$5" in assets) printf '%s' "$FAKE_GH_LISTING" ;; esac ;;
esac
exit 0
`;

function upload(t, { args = [], env = {}, version = null, bytes = 'binary', sidecar = null, release = 'tool-v1.2.3', listing = null } = {}) {
  const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'github-release-asset-test-')));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  fs.mkdirSync(path.join(root, 'bin'));
  fs.writeFileSync(path.join(root, 'bin', 'gh'), FAKE_GH, { mode: 0o755 });
  fs.mkdirSync(path.join(root, 'dist', 'release-assets'), { recursive: true });
  fs.writeFileSync(path.join(root, ASSET), bytes, { mode: 0o755 });
  const digest = crypto.createHash('sha256').update(bytes).digest('hex');
  fs.writeFileSync(path.join(root, `${ASSET}.sha256`), sidecar ?? `${digest}  tool-linux-x64\n`);
  const versionFile = version == null ? '' : `${ASSET}.version`;
  if (version != null) fs.writeFileSync(path.join(root, versionFile), `${version}\n`);
  const log = path.join(root, 'gh.log');
  const res = spawnSync('/bin/sh', ['-c', SCRIPT, '--', '//t:release-upload', ASSET, versionFile, ...args], {
    cwd: root,
    env: {
      PATH: `${path.join(root, 'bin')}:/usr/bin:/bin`,
      SINDRI_WORKSPACE_ROOT: root,
      FAKE_GH_LOG: log,
      FAKE_GH_RELEASE: release,
      FAKE_GH_LISTING: listing ?? 'notes.txt\ntool-linux-x64\ntool-linux-x64.sha256\n',
      ...env,
    },
    encoding: 'utf8',
  });
  const calls = fs.existsSync(log) ? fs.readFileSync(log, 'utf8').trim().split('\n') : [];
  return { ...res, calls, digest };
}

test('uploads the asset and its checksum to the named release, then checks the listing', (t) => {
  const { status, stderr, stdout, calls, digest } = upload(t, { args: ['--tag', 'tool-v1.2.3', '--version', '1.2.3'], version: '1.2.3' });
  assert.equal(status, 0, stderr);
  assert.deepEqual(calls, [
    'release view tool-v1.2.3 --json tagName',
    `release upload tool-v1.2.3 ${ASSET} ${ASSET}.sha256`,
    'release view tool-v1.2.3 --json assets --jq .assets[].name',
  ]);
  assert.match(stdout, new RegExp(`uploaded tool-linux-x64 and tool-linux-x64.sha256 \\(sha256 ${digest}\\) to release tool-v1.2.3`));
});

test('an asset without a version needs only the tag, and --clobber reaches gh', (t) => {
  const { status, stderr, calls } = upload(t, { args: ['--tag', 'tool-prebuilt-abc123', '--clobber'], release: 'tool-prebuilt-abc123' });
  assert.equal(status, 0, stderr);
  assert.equal(calls[1], `release upload tool-prebuilt-abc123 ${ASSET} ${ASSET}.sha256 --clobber`);
  const meta = upload(t, { args: ['--tag', 'tool-v1.2.3+build.5', '--version', '1.2.3+build.5'], version: '1.2.3+build.5', release: 'tool-v1.2.3+build.5' });
  assert.equal(meta.status, 0, meta.stderr);
});

test('a dry run checks everything but calls no gh', (t) => {
  for (const dry of [{ env: { SINDRI_DRY_RUN: '1' } }, { args: ['--dry-run'] }]) {
    const { status, stderr, stdout, calls } = upload(t, {
      ...dry,
      args: ['--tag', 'tool-v1.2.3', '--version', '1.2.3', ...(dry.args ?? [])],
      version: '1.2.3',
      release: 'no-such-release',
    });
    assert.equal(status, 0, stderr);
    assert.deepEqual(calls, []);
    assert.match(
      stdout,
      /dry run: would upload dist\/release-assets\/tool-linux-x64 and dist\/release-assets\/tool-linux-x64\.sha256 \(sha256 [0-9a-f]{64}\) to release tool-v1\.2\.3/,
    );
  }
  const { status, stderr, calls } = upload(t, { env: { SINDRI_DRY_RUN: '1' }, args: ['--tag', 'tool-v1.2.4', '--version', '1.2.4'], version: '1.2.3' });
  assert.notEqual(status, 0);
  assert.match(stderr, /is version 1\.2\.3, not 1\.2\.4/);
  assert.deepEqual(calls, []);
});

function assertRefused(t, options, message) {
  const { status, stderr, calls } = upload(t, options);
  assert.notEqual(status, 0, `expected a refusal matching ${message}`);
  assert.match(stderr, message);
  assert.ok(!calls.some((call) => call.startsWith('release upload')), `nothing is uploaded: ${calls.join('; ')}`);
}

test('the release must be passed in, and safely', (t) => {
  assertRefused(t, {}, /--tag is required/);
  assertRefused(t, { args: ['--tag'] }, /--tag needs a value/);
  assertRefused(t, { args: ['--tag', 'x', '--draft'] }, /unknown argument '--draft'/);
  for (const tag of ['-v1', '.hidden', 'a b', 'a/b', 'a;b']) {
    assertRefused(t, { args: ['--tag', tag] }, /unsafe release tag/);
  }
});

test('the version binds the tag and the asset', (t) => {
  assertRefused(t, { args: ['--tag', 'tool-v1.2.3', '--version', '1.2.4'] }, /release tag tool-v1\.2\.3 does not match version 1\.2\.4/);
  assertRefused(t, { args: ['--tag', 'tool-v1.2.3', '--version', 'latest'] }, /not a semantic version/);
  assertRefused(t, { args: ['--tag', 'tool-v1.2.3'], version: '1.2.3' }, /--version is required: .* is version 1\.2\.3/);
  assertRefused(
    t,
    { args: ['--tag', 'tool-v1.2.4', '--version', '1.2.4'], version: '1.2.3' },
    /is version 1\.2\.3, not 1\.2\.4; refusing to upload an ambiguous version/,
  );
});

test('the asset must match its checksum', (t) => {
  const tag = ['--tag', 'tool-v1.2.3'];
  assertRefused(t, { args: tag, bytes: '' }, /is missing or empty/);
  assertRefused(t, { args: tag, sidecar: `${'0'.repeat(64)}  tool-linux-x64\n` }, /has sha256 [0-9a-f]{64}, but .*\.sha256 says 0{64}/);
  assertRefused(t, { args: tag, sidecar: `${'0'.repeat(64)}  other\n` }, /names 'other', not tool-linux-x64/);
  assertRefused(t, { args: tag, sidecar: '' }, /\.sha256 is empty/);
});

test('fails when the release does not exist or lacks the asset after the upload', (t) => {
  assertRefused(t, { args: ['--tag', 'tool-v9.9.9'] }, /release tool-v9\.9\.9 does not exist; create it before uploading/);
  const { status, stderr } = upload(t, { args: ['--tag', 'tool-v1.2.3'], listing: 'tool-linux-x64\n' });
  assert.notEqual(status, 0);
  assert.match(stderr, /tool-linux-x64\.sha256 is not on release tool-v1\.2\.3 after the upload/);
});
