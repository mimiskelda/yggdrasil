import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { sha256Hex } from '../lib/release.mjs';
import { POINTER_NAME, assetName, hashReleaseComplete, hashTag, planRules, publishRules, uploadRules } from './sindri-rules.mjs';

const repo = 'acme/rules';
const hash = 'a'.repeat(64);
const other = (c) => c.repeat(64);
const head = 'b'.repeat(40);

function tmp(t) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'sindri-rules-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  return dir;
}

function fakeGh(releases) {
  const calls = [];
  const gh = (args) => {
    calls.push(args);
    const [group, verb, tag] = args;
    if (group !== 'release') throw new Error(`unexpected gh ${args.join(' ')}`);
    if (verb === 'list') return JSON.stringify(releases.map(({ tagName, isDraft = false, createdAt }) => ({ tagName, isDraft, createdAt })));
    if (verb === 'view') {
      const release = releases.find((r) => r.tagName === tag);
      if (!release) throw new Error(`release not found: ${tag}`);
      if (args.includes('--jq')) return JSON.stringify(release.assets);
      return JSON.stringify({ isDraft: false, tagName: tag, assets: release.assets.map((name) => ({ name })) });
    }
    if (verb === 'create') {
      const files = args.slice(3, args.indexOf('--target'));
      releases.push({ tagName: tag, createdAt: '2026-12-06T00:00:00Z', assets: files.map((f) => path.basename(f)) });
      return '';
    }
    if (verb === 'upload') {
      const release = releases.find((r) => r.tagName === tag);
      for (const f of args.slice(3).filter((a) => !a.startsWith('--') && a !== repo)) release.assets.push(path.basename(f));
      return '';
    }
    if (verb === 'delete' || verb === 'download') return '';
    throw new Error(`unexpected gh ${args.join(' ')}`);
  };
  return { gh, calls };
}

test('a hash release needs the archive and its checksum', () => {
  assert.equal(hashReleaseComplete([assetName(hash), `${assetName(hash)}.sha256`], hash), true);
  assert.equal(hashReleaseComplete([assetName(hash)], hash), false);
  assert.equal(hashReleaseComplete(null, hash), false);
});

test('plan builds only a hash that has no complete release, and prunes all but the newest hash releases', () => {
  const releases = [
    { tagName: hashTag(hash), createdAt: '2026-01-01T00:00:00Z', assets: [assetName(hash), `${assetName(hash)}.sha256`] },
    ...['1', '2', '3', '4', '5', '6'].map((c, i) => ({ tagName: hashTag(other(c)), createdAt: `2026-02-0${i + 1}T00:00:00Z`, assets: [] })),
    { tagName: 'sindri-prebuilt-' + other('9'), createdAt: '2026-01-01T00:00:00Z', assets: [] },
  ];
  const { gh, calls } = fakeGh(releases);
  const plan = planRules({ repo, hash, gh });
  assert.equal(plan.build, false);
  assert.deepEqual(plan.deleted, [hashTag(other('1'))]);
  assert.ok(calls.every((args) => args.at(-1) === repo && args.at(-2) === '--repo'));

  const fresh = planRules({ repo, hash: other('c'), gh: fakeGh([]).gh });
  assert.equal(fresh.build, true);
  assert.throws(() => planRules({ repo, hash: 'abc', gh }), /64 lowercase hex/);
});

test('upload refuses an archive whose built hash differs from the plan', (t) => {
  const dir = tmp(t);
  const archive = path.join(dir, 'sindri-rules.tar.gz');
  fs.writeFileSync(archive, 'bytes');
  assert.throws(
    () => uploadRules({ repo, hash, builtHash: other('c'), headSha: head, archive, assetsDir: path.join(dir, 'out'), gh: fakeGh([]).gh }),
    /hashed its sources/,
  );
});

test('upload creates the hash prerelease with the archive and a checksum naming it', (t) => {
  const dir = tmp(t);
  const archive = path.join(dir, 'sindri-rules.tar.gz');
  fs.writeFileSync(archive, 'bytes');
  const { gh, calls } = fakeGh([]);
  const result = uploadRules({ repo, hash, builtHash: `${hash}\n`, headSha: head, archive, assetsDir: path.join(dir, 'out'), gh });
  const create = calls.find((args) => args[1] === 'create');
  assert.ok(create.includes('--prerelease') && create.includes('--latest=false'));
  assert.equal(create[create.indexOf('--target') + 1], head);
  assert.equal(result.sha256, sha256Hex(archive));
  assert.equal(result.url, `https://github.com/${repo}/releases/download/${hashTag(hash)}/${assetName(hash)}`);
  assert.equal(fs.readFileSync(path.join(dir, 'out', `${assetName(hash)}.sha256`), 'utf8'), `${result.sha256}  ${assetName(hash)}\n`);
  assert.equal(fs.readFileSync(path.join(dir, 'out', POINTER_NAME), 'utf8'), `${result.sha256}  ${assetName(hash)}\n`);
  assert.ok(create.some((f) => path.basename(f) === POINTER_NAME));
});

function releaseRoot(t, tagCommit) {
  const root = tmp(t);
  fs.writeFileSync(path.join(root, 'release-please-config.json'), JSON.stringify({ packages: { 'libs/roc/build-rules': { component: 'build-rules' } } }));
  fs.writeFileSync(path.join(root, '.release-please-manifest.json'), JSON.stringify({ 'libs/roc/build-rules': '2.8.0' }));
  const git = (args) => (args[0] === 'rev-parse' && args.includes('HEAD') ? `${head}\n` : `${tagCommit}\n`);
  return { root, git };
}

test('publish copies the hash release asset to the build-rules release, never rebuilding it', (t) => {
  const { root, git } = releaseRoot(t, head);
  const downloads = path.join(root, 'dl');
  fs.mkdirSync(downloads);
  fs.writeFileSync(path.join(downloads, assetName(hash)), 'bytes');
  const sha = sha256Hex(path.join(downloads, assetName(hash)));
  fs.writeFileSync(path.join(downloads, `${assetName(hash)}.sha256`), `${sha}  ${assetName(hash)}\n`);
  const releases = [
    { tagName: hashTag(hash), createdAt: '2026-01-01T00:00:00Z', assets: [assetName(hash), `${assetName(hash)}.sha256`] },
    { tagName: 'build-rules-v2.8.0', createdAt: '2026-01-02T00:00:00Z', assets: [] },
  ];
  const { gh, calls } = fakeGh(releases);
  const result = publishRules({ repo, hash, downloadDir: downloads, root, gh, git });
  assert.equal(result.tag, 'build-rules-v2.8.0');
  assert.equal(result.sha256, sha);
  const upload = calls.find((args) => args[1] === 'upload' && args[2] === 'build-rules-v2.8.0');
  assert.ok(upload.some((f) => path.basename(f) === POINTER_NAME));
  assert.equal(fs.readFileSync(path.join(downloads, POINTER_NAME), 'utf8'), `${sha}  ${assetName(hash)}\n`);
  assert.ok(!calls.some((args) => args[1] === 'create'));
});

test('publish fails when the hash release is incomplete, or the tag is not this commit', (t) => {
  const { root, git } = releaseRoot(t, head);
  const incomplete = [{ tagName: hashTag(hash), createdAt: '2026-01-01T00:00:00Z', assets: [assetName(hash)] }];
  assert.throws(() => publishRules({ repo, hash, downloadDir: path.join(root, 'dl'), root, gh: fakeGh(incomplete).gh, git }), /missing or incomplete/);
  const moved = releaseRoot(t, other('d').slice(0, 40));
  assert.throws(
    () => publishRules({ repo, hash, downloadDir: path.join(root, 'dl'), root: moved.root, gh: fakeGh(incomplete).gh, git: moved.git }),
    /points at/,
  );
});

test('publish refuses a downloaded archive that does not match its checksum', (t) => {
  const { root, git } = releaseRoot(t, head);
  const downloads = path.join(root, 'dl');
  fs.mkdirSync(downloads);
  fs.writeFileSync(path.join(downloads, assetName(hash)), 'bytes');
  fs.writeFileSync(path.join(downloads, `${assetName(hash)}.sha256`), `${other('e')}  ${assetName(hash)}\n`);
  const releases = [{ tagName: hashTag(hash), createdAt: '2026-01-01T00:00:00Z', assets: [assetName(hash), `${assetName(hash)}.sha256`] }];
  assert.throws(() => publishRules({ repo, hash, downloadDir: downloads, root, gh: fakeGh(releases).gh, git }), /checksum mismatch/);
});
