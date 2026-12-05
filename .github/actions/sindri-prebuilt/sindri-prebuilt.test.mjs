import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { execFileSync } from 'node:child_process';
import { sha256Hex } from '../lib/release.mjs';
import {
  BOT_NAME,
  EMPTY_PREBUILT,
  KEEP_HASH_RELEASES,
  MANIFEST_REL,
  PER_HASH_PLATFORMS,
  PLATFORMS,
  RELEASE_PR_BRANCH,
  assetUrl,
  buildPrebuilt,
  commitMessage,
  decidePlan,
  findReleasePr,
  hashReleaseAssets,
  hashReleaseComplete,
  hashTag,
  main,
  parsePlatforms,
  parsePrebuilt,
  parseSidecar,
  pickReleasePr,
  planBuilds,
  prebuiltComplete,
  presentPlatforms,
  pruneHashReleases,
  publishPrebuilt,
  publishSource,
  recordPrebuilt,
  renderPrebuilt,
  resolvePlan,
  samePrebuilt,
  uploadAssets,
  verifyPublishCopy,
} from './sindri-prebuilt.mjs';

const H = 'a'.repeat(64);
const H2 = 'b'.repeat(64);
const REPO = 'acme/widgets';
const TAG = 'sindri-v1.2.0';
const names = (platforms) => platforms.flatMap((platform) => [`sindri-${platform}`, `sindri-${platform}.sha256`]);
const ALL_ASSETS = names(PLATFORMS);
const LINUX = ['linux-arm64', 'linux-x64'];
const DARWIN = PLATFORMS.filter((platform) => !LINUX.includes(platform));
const hashOf = (n) => n.toString(16).padStart(64, '0');
const at = (n) => new Date(Date.UTC(2026, 0, 1, 0, n)).toISOString();

function digests(digit = '1') {
  return Object.fromEntries(PLATFORMS.map((platform, i) => [platform, String(Number(digit) + i).repeat(64)]));
}

function tmp(t, prefix) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), prefix));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  return dir;
}

function collect() {
  const lines = [];
  return { lines, log: (line) => lines.push(line) };
}

const GIT_ENV = {
  ...process.env,
  GIT_AUTHOR_NAME: 'Test',
  GIT_AUTHOR_EMAIL: 'test@example.invalid',
  GIT_COMMITTER_NAME: 'Test',
  GIT_COMMITTER_EMAIL: 'test@example.invalid',
  GIT_CONFIG_GLOBAL: '/dev/null',
  GIT_CONFIG_NOSYSTEM: '1',
};

function gitIn(dir) {
  return (...args) => execFileSync('git', args, { cwd: dir, env: GIT_ENV, stdio: 'pipe' }).toString().trim();
}

function gitRunner(dir) {
  return (args, env = {}) => execFileSync('git', args, { cwd: dir, env: { ...GIT_ENV, ...env }, stdio: 'pipe' }).toString();
}

function release(tagName, { isDraft = false, createdAt = at(0), assets = {} } = {}) {
  return { tagName, isDraft, createdAt, assets };
}

function fileArgs(args) {
  const rest = args.slice(3);
  const flag = rest.findIndex((arg) => arg.startsWith('--'));
  return flag === -1 ? rest : rest.slice(0, flag);
}

function putFiles(target, files, clobber) {
  for (const file of files) {
    const name = path.basename(file);
    if (target.assets[name] !== undefined && !clobber) throw new Error(`asset exists: ${name}`);
    target.assets[name] = fs.readFileSync(file);
  }
}

function fakeGh({ releases = [], prs = [] } = {}) {
  const store = { releases, prs, calls: [], deleted: [] };
  let clock = 1000;
  const find = (tag) => store.releases.find((r) => r.tagName === tag);
  store.gh = (args) => {
    store.calls.push(args);
    const repoAt = args.indexOf('--repo');
    assert.equal(args[repoAt + 1], REPO, 'every gh call names the repository');
    const [group, verb, tag] = args;
    if (group === 'pr' && verb === 'list') return JSON.stringify(store.prs);
    if (group !== 'release') throw new Error(`unexpected gh ${args.join(' ')}`);
    if (verb === 'list') {
      assert.ok(args.includes('tagName,isDraft,createdAt'));
      return JSON.stringify(store.releases.map(({ tagName, isDraft, createdAt }) => ({ tagName, isDraft, createdAt })));
    }
    const existing = find(tag);
    if (verb === 'create') {
      if (existing && !existing.isDraft) throw new Error(`release exists: ${tag}`);
      const created = {
        ...release(tag, { isDraft: args.includes('--draft'), createdAt: at(clock++) }),
        target: args[args.indexOf('--target') + 1],
        prerelease: args.includes('--prerelease'),
        latest: !args.includes('--latest=false'),
      };
      putFiles(created, fileArgs(args), false);
      store.releases.push(created);
      return '';
    }
    if (!existing) throw new Error(`release not found: ${tag}`);
    if (verb === 'view') {
      if (args.includes('--jq')) return JSON.stringify(Object.keys(existing.assets));
      return JSON.stringify({ tagName: tag, isDraft: existing.isDraft, assets: Object.keys(existing.assets).map((name) => ({ name })) });
    }
    if (verb === 'upload') {
      putFiles(existing, fileArgs(args), args.includes('--clobber'));
      return '';
    }
    if (verb === 'download') {
      const dir = args[args.indexOf('--dir') + 1];
      const pattern = new RegExp(`^${args[args.indexOf('--pattern') + 1].replace(/\./g, '\\.').replace(/\*/g, '.*')}$`);
      for (const [name, bytes] of Object.entries(existing.assets)) if (pattern.test(name)) fs.writeFileSync(path.join(dir, name), bytes);
      return '';
    }
    if (verb === 'delete') {
      assert.ok(args.includes('--yes'));
      store.releases = store.releases.filter((r) => r !== existing);
      store.deleted.push({ tag, cleanupTag: args.includes('--cleanup-tag') });
      return '';
    }
    throw new Error(`unexpected gh ${args.join(' ')}`);
  };
  return store;
}

function writeAssets(dir, label = 'v1') {
  fs.mkdirSync(dir, { recursive: true });
  const out = {};
  for (const platform of PLATFORMS) {
    const name = `sindri-${platform}`;
    fs.writeFileSync(path.join(dir, name), `binary ${platform} ${label}`);
    out[platform] = sha256Hex(path.join(dir, name));
    fs.writeFileSync(path.join(dir, `${name}.sha256`), `${out[platform]}  ${name}\n`);
  }
  return out;
}

function hashReleaseWithAssets(dir, hash = H, label = 'v1') {
  const sums = writeAssets(dir, label);
  const assets = Object.fromEntries(ALL_ASSETS.map((name) => [name, fs.readFileSync(path.join(dir, name))]));
  return { release: release(hashTag(hash), { assets }), sums };
}

test('renderPrebuilt sorts assets by platform and round-trips through parsePrebuilt', () => {
  const manifest = buildPrebuilt({ repo: REPO, tag: TAG, hash: H, digests: digests() });
  const shuffled = { ...manifest, assets: [...manifest.assets].toReversed() };
  const text = renderPrebuilt(shuffled);
  assert.deepEqual(
    parsePrebuilt(text).assets.map((asset) => asset.platform),
    ['darwin-arm64', 'linux-arm64', 'linux-x64'],
  );
  assert.equal(parsePrebuilt(text).assets[0].url, `https://github.com/${REPO}/releases/download/${TAG}/sindri-darwin-arm64`);
  assert.equal(renderPrebuilt(parsePrebuilt(text)), text);
  assert.ok(samePrebuilt(manifest, shuffled));
  assert.ok(!samePrebuilt(manifest, { ...manifest, hash: H2 }));
});

test('parsePrebuilt accepts the placeholder in any layout and rejects malformed manifests', () => {
  assert.deepEqual(parsePrebuilt('{"tag": "", "hash": "", "assets": []}'), EMPTY_PREBUILT);
  assert.throws(() => parsePrebuilt('{'), /not valid JSON/);
  assert.throws(() => parsePrebuilt('[]'), /must be an object/);
  assert.throws(() => parsePrebuilt('{"tag": "", "hash": "x", "assets": []}'), /64 lowercase hex/);
  const asset = { platform: 'linux-x64', sha256: '1'.repeat(64), url: 'https://example.invalid/x' };
  assert.throws(() => parsePrebuilt(JSON.stringify({ tag: TAG, hash: H, assets: [asset, asset] })), /duplicate platform/);
  assert.throws(() => parsePrebuilt(JSON.stringify({ tag: TAG, hash: H, assets: [{ ...asset, platform: 'windows-x64' }] })), /unsupported platform/);
  assert.throws(() => parsePrebuilt(JSON.stringify({ tag: TAG, hash: H, assets: [{ ...asset, sha256: 'z' }] })), /malformed sha256/);
});

test('buildPrebuilt needs a verified digest for every platform', () => {
  const partial = digests();
  delete partial['linux-arm64'];
  assert.throws(() => buildPrebuilt({ repo: REPO, tag: TAG, hash: H, digests: partial }), /no verified sha256 for sindri-linux-arm64/);
  assert.throws(() => buildPrebuilt({ repo: 'acme/../x y', tag: TAG, hash: H, digests: digests() }), /unsafe repository/);
});

test('prebuiltComplete requires the tag, hash, every platform and the release URLs', () => {
  const manifest = buildPrebuilt({ repo: REPO, tag: TAG, hash: H, digests: digests() });
  assert.ok(prebuiltComplete(manifest, { repo: REPO, tag: TAG, hash: H }));
  assert.ok(!prebuiltComplete(manifest, { repo: REPO, tag: 'sindri-v1.3.0', hash: H }));
  assert.ok(!prebuiltComplete(manifest, { repo: REPO, tag: TAG, hash: H2 }));
  assert.ok(!prebuiltComplete(manifest, { repo: 'acme/other', tag: TAG, hash: H }));
  assert.ok(!prebuiltComplete({ ...manifest, assets: manifest.assets.slice(1) }, { repo: REPO, tag: TAG, hash: H }));
  assert.ok(!prebuiltComplete(EMPTY_PREBUILT, { repo: REPO, tag: TAG, hash: H }));
  assert.ok(!prebuiltComplete(null, { repo: REPO, tag: TAG, hash: H }));
});

test('parseSidecar reads the digest and checks the file name', () => {
  assert.equal(parseSidecar(`${'A'.repeat(64)}  sindri-linux-x64\n`, 'sindri-linux-x64'), 'a'.repeat(64));
  assert.equal(parseSidecar(`${'1'.repeat(64)}\n`, 'sindri-linux-x64'), '1'.repeat(64));
  assert.throws(() => parseSidecar(`${'1'.repeat(64)}  sindri-linux-arm64`, 'sindri-linux-x64'), /names "sindri-linux-arm64"/);
  assert.throws(() => parseSidecar('nope  sindri-linux-x64', 'sindri-linux-x64'), /malformed checksum/);
});

test('presentPlatforms needs both the binary and its sidecar; hashReleaseComplete needs every platform', () => {
  assert.deepEqual(presentPlatforms(ALL_ASSETS), PLATFORMS);
  assert.deepEqual(presentPlatforms([...names(LINUX), 'sindri-darwin-arm64', 'notes.txt']), LINUX);
  assert.deepEqual(presentPlatforms(ALL_ASSETS.filter((name) => name !== 'sindri-linux-x64.sha256')), ['darwin-arm64', 'linux-arm64']);
  assert.deepEqual(presentPlatforms(null), []);
  assert.ok(hashReleaseComplete(ALL_ASSETS));
  assert.ok(!hashReleaseComplete(names(LINUX)));
  assert.ok(!hashReleaseComplete(ALL_ASSETS.filter((name) => name !== 'sindri-darwin-arm64')));
  assert.ok(!hashReleaseComplete(null));
});

test('parsePlatforms accepts a JSON array of distinct supported platforms', () => {
  assert.deepEqual(parsePlatforms('["linux-x64","darwin-arm64"]'), ['linux-x64', 'darwin-arm64']);
  assert.throws(() => parsePlatforms(''), /non-empty JSON array/);
  assert.throws(() => parsePlatforms('linux-x64'), /non-empty JSON array/);
  assert.throws(() => parsePlatforms('[]'), /non-empty JSON array/);
  assert.throws(() => parsePlatforms('{"linux-x64": true}'), /non-empty JSON array/);
  assert.throws(() => parsePlatforms('["windows-x64"]'), /unsupported platform "windows-x64"/);
  assert.throws(() => parsePlatforms('["linux-x64","linux-x64"]'), /duplicate platform/);
});

test('pickReleasePr selects the single release-please PR against main', () => {
  const pr = { number: 7, headRefName: RELEASE_PR_BRANCH, baseRefName: 'main', headRefOid: 'c'.repeat(40) };
  assert.deepEqual(pickReleasePr([pr, { ...pr, number: 8, headRefName: 'feature' }]), { number: 7, headSha: 'c'.repeat(40), headRef: RELEASE_PR_BRANCH });
  assert.equal(pickReleasePr([]), null);
  assert.throws(() => pickReleasePr([pr, { ...pr, number: 9 }]), /2 open release PRs/);
  assert.throws(() => pickReleasePr([{ ...pr, headRefOid: 'main' }]), /40-hex commit/);
});

test('decidePlan picks none, skip or record', () => {
  const complete = buildPrebuilt({ repo: REPO, tag: TAG, hash: H, digests: digests() });
  const base = { repo: REPO, component: 'sindri', baseVersion: '1.1.0', headVersion: '1.2.0', sourceHash: H, headPrebuilt: EMPTY_PREBUILT };
  const out = (action) => ({ action, tag: TAG, version: '1.2.0' });
  assert.deepEqual(decidePlan({ ...base, headVersion: '1.1.0' }), { action: 'none', tag: '', version: '' });
  assert.deepEqual(decidePlan({ ...base, headVersion: '' }), { action: 'none', tag: '', version: '' });
  assert.deepEqual(decidePlan(base), out('record'));
  assert.deepEqual(decidePlan({ ...base, headPrebuilt: null }), out('record'));
  assert.deepEqual(decidePlan({ ...base, headPrebuilt: complete }), out('skip'));
  assert.deepEqual(decidePlan({ ...base, headPrebuilt: complete, sourceHash: H2 }), out('record'));
  assert.deepEqual(decidePlan({ ...base, headPrebuilt: complete, rebuild: true }), out('record'));
  assert.throws(() => decidePlan({ ...base, sourceHash: '' }), /64 lowercase hex/);
  assert.throws(() => decidePlan({ ...base, headVersion: '1.2.0-rc.1' }), /not stable semver/);
  assert.throws(() => decidePlan({ ...base, component: '' }), /no component/);
});

const presentIn = (have) => (hash) => have[hash] || [];

test('planBuilds builds the per-hash platforms for main alone', () => {
  assert.deepEqual(planBuilds({ releaseAction: 'none', releaseHash: '', mainHash: H, present: presentIn({}) }), {
    platforms: [],
    mainPlatforms: PER_HASH_PLATFORMS,
  });
  assert.deepEqual(planBuilds({ releaseAction: 'none', releaseHash: '', mainHash: '', present: presentIn({}) }), { platforms: [], mainPlatforms: [] });
});

test('planBuilds builds every platform for a release PR being recorded alone', () => {
  assert.deepEqual(planBuilds({ releaseAction: 'record', releaseHash: H, mainHash: '', present: presentIn({}) }), { platforms: PLATFORMS, mainPlatforms: [] });
  assert.deepEqual(planBuilds({ releaseAction: 'skip', releaseHash: H, mainHash: '', present: presentIn({}) }), { platforms: [], mainPlatforms: [] });
});

test('planBuilds builds a platform both need once, by the main build, when the hashes match', () => {
  assert.deepEqual(planBuilds({ releaseAction: 'record', releaseHash: H, mainHash: H, present: presentIn({}) }), {
    platforms: DARWIN,
    mainPlatforms: LINUX,
  });
});

test('planBuilds plans each hash separately when main and the release PR differ', () => {
  assert.deepEqual(planBuilds({ releaseAction: 'record', releaseHash: H, mainHash: H2, present: presentIn({ [H2]: ['linux-x64'] }) }), {
    platforms: PLATFORMS,
    mainPlatforms: ['linux-arm64'],
  });
});

test('planBuilds skips platforms the hash release already holds', () => {
  assert.deepEqual(planBuilds({ releaseAction: 'record', releaseHash: H, mainHash: H, present: presentIn({ [H]: LINUX }) }), {
    platforms: DARWIN,
    mainPlatforms: [],
  });
  assert.deepEqual(planBuilds({ releaseAction: 'record', releaseHash: H, mainHash: H, present: presentIn({ [H]: PLATFORMS }) }), {
    platforms: [],
    mainPlatforms: [],
  });
  assert.deepEqual(planBuilds({ releaseAction: 'record', releaseHash: H, mainHash: H2, present: presentIn({ [H]: ['darwin-arm64'], [H2]: LINUX }) }), {
    platforms: LINUX,
    mainPlatforms: [],
  });
});

test('planBuilds rebuild rebuilds every release platform and leaves nothing to the main build of that hash', () => {
  const present = presentIn({ [H]: PLATFORMS });
  assert.deepEqual(planBuilds({ releaseAction: 'record', releaseHash: H, mainHash: H, present, rebuild: true }), {
    platforms: PLATFORMS,
    mainPlatforms: [],
  });
  assert.deepEqual(planBuilds({ releaseAction: 'record', releaseHash: H, mainHash: H2, present, rebuild: true }), {
    platforms: PLATFORMS,
    mainPlatforms: LINUX,
  });
});

test('pruneHashReleases keeps the newest published hash releases and every needed hash', () => {
  const count = KEEP_HASH_RELEASES + 3;
  const published = Array.from({ length: count }, (_, i) => ({ tagName: hashTag(hashOf(i)), isDraft: false, createdAt: at(i) }));
  const shuffled = [...published.slice(3), ...published.slice(0, 3)].toReversed();
  const prunable = published.slice(0, count - KEEP_HASH_RELEASES).toReversed();
  assert.deepEqual(
    pruneHashReleases(shuffled, []),
    prunable.map(({ tagName }) => ({ tag: tagName, isDraft: false })),
  );
  const keptNewest = hashOf(count - 1);
  const keptOldest = hashOf(0);
  assert.deepEqual(
    pruneHashReleases(published, [keptOldest, keptNewest, '', undefined]).map(({ tag }) => tag),
    [hashTag(hashOf(1))],
  );
  assert.equal(pruneHashReleases(published, [], 0).length, count);
});

test('pruneHashReleases prunes every draft, even of a needed hash, and never touches other releases', () => {
  const releases = [
    { tagName: hashTag(H), isDraft: true, createdAt: at(9) },
    { tagName: hashTag(H2), isDraft: true, createdAt: at(8) },
    { tagName: hashTag(hashOf(1)), isDraft: false, createdAt: at(1) },
    { tagName: 'sindri-prebuilt-notahash', isDraft: true, createdAt: at(0) },
    { tagName: 'sindri-v1.1.0', isDraft: false, createdAt: at(0) },
    { tagName: 'other-v3.3.0', isDraft: true, createdAt: at(0) },
  ];
  assert.deepEqual(pruneHashReleases(releases, [H]), [
    { tag: hashTag(H), isDraft: true },
    { tag: hashTag(H2), isDraft: true },
  ]);
  assert.deepEqual(pruneHashReleases(releases, [], 0), [
    { tag: hashTag(H), isDraft: true },
    { tag: hashTag(H2), isDraft: true },
    { tag: hashTag(hashOf(1)), isDraft: false },
  ]);
});

test('publishSource only copies a complete manifest for the released tag', () => {
  const manifest = buildPrebuilt({ repo: REPO, tag: TAG, hash: H, digests: digests() });
  assert.deepEqual(publishSource(manifest, TAG), { source: hashTag(H) });
  assert.match(publishSource(manifest, 'sindri-v1.3.0').warning, /records "sindri-v1\.2\.0", not sindri-v1\.3\.0/);
  assert.match(publishSource(EMPTY_PREBUILT, TAG).warning, /records "", not/);
  assert.match(publishSource({ ...manifest, assets: manifest.assets.slice(1) }, TAG).warning, /does not record every platform/);
  assert.match(publishSource(null, TAG).warning, /is missing/);
});

test('verifyPublishCopy checks each downloaded binary and sidecar against the manifest', () => {
  const sums = digests();
  const manifest = buildPrebuilt({ repo: REPO, tag: TAG, hash: H, digests: sums });
  const files = Object.fromEntries(PLATFORMS.map((platform) => [platform, { sha256: sums[platform], sidecar: sums[platform] }]));
  verifyPublishCopy(manifest, files);
  assert.throws(
    () => verifyPublishCopy(manifest, { ...files, 'linux-x64': { ...files['linux-x64'], sha256: '9'.repeat(64) } }),
    /sindri-linux-x64 from sindri-prebuilt-a{64} has sha256/,
  );
  assert.throws(
    () => verifyPublishCopy(manifest, { ...files, 'linux-x64': { ...files['linux-x64'], sidecar: '9'.repeat(64) } }),
    /sindri-linux-x64\.sha256 from sindri-prebuilt-a{64}/,
  );
  const { 'darwin-arm64': _, ...missing } = files;
  assert.throws(() => verifyPublishCopy(manifest, missing), /sindri-prebuilt-a{64} is missing sindri-darwin-arm64/);
});

test('findReleasePr asks gh for the open release-please PR', () => {
  const store = fakeGh({ prs: [{ number: 3, headRefName: RELEASE_PR_BRANCH, baseRefName: 'main', headRefOid: 'd'.repeat(40) }] });
  assert.deepEqual(findReleasePr({ repo: REPO, gh: store.gh }), { number: 3, headSha: 'd'.repeat(40), headRef: RELEASE_PR_BRANCH });
  assert.deepEqual(store.calls[0].slice(0, 4), ['pr', 'list', '--head', RELEASE_PR_BRANCH]);
});

test('hashReleaseAssets lists a published hash release and ignores drafts and missing releases', () => {
  const store = fakeGh({
    releases: [
      release(hashTag(H), { assets: { 'sindri-linux-x64': Buffer.from('x') } }),
      release(hashTag(H2), { isDraft: true, assets: { 'sindri-linux-x64': Buffer.from('x') } }),
    ],
  });
  const gh = (args) => store.gh([...args, '--repo', REPO]);
  assert.deepEqual(hashReleaseAssets(gh, hashTag(H)), ['sindri-linux-x64']);
  assert.equal(hashReleaseAssets(gh, hashTag(H2)), null);
  assert.equal(hashReleaseAssets(gh, hashTag(hashOf(1))), null);
});

const renderManifest = (value) => (typeof value === 'string' ? value : renderPrebuilt(value));

function planRepo(t, { base = '1.1.0', head = '1.2.0', basePrebuilt = EMPTY_PREBUILT, prebuilt = EMPTY_PREBUILT } = {}) {
  const dir = tmp(t, 'sindri-prebuilt-plan-');
  const git = gitIn(dir);
  git('init', '-q', '-b', 'main');
  fs.writeFileSync(
    path.join(dir, 'release-please-config.json'),
    JSON.stringify({ packages: { 'apps/sindri': { component: 'sindri', 'release-type': 'simple' } } }),
  );
  fs.mkdirSync(path.join(dir, 'apps', 'sindri'), { recursive: true });
  fs.writeFileSync(path.join(dir, MANIFEST_REL), renderManifest(basePrebuilt));
  fs.writeFileSync(path.join(dir, '.release-please-manifest.json'), JSON.stringify({ 'apps/sindri': base, 'apps/other': '3.3.0' }));
  git('add', '.');
  git('commit', '-qm', 'feat: base');
  const baseSha = git('rev-parse', 'HEAD');
  fs.writeFileSync(path.join(dir, '.release-please-manifest.json'), JSON.stringify({ 'apps/sindri': head, 'apps/other': '3.4.0' }));
  fs.writeFileSync(path.join(dir, MANIFEST_REL), renderManifest(prebuilt));
  git('add', '.');
  git('commit', '-qm', 'chore(main): release');
  const headSha = git('rev-parse', 'HEAD');
  git('checkout', '-q', baseSha);
  return { dir, baseSha, headSha };
}

test('resolvePlan plans both builds, keeps every needed hash release and prunes the rest', (t) => {
  const MAIN = hashOf(100);
  const BASE = hashOf(101);
  const HEAD_RECORDED = hashOf(102);
  const { dir, baseSha, headSha } = planRepo(t, {
    basePrebuilt: buildPrebuilt({ repo: REPO, tag: 'sindri-v1.1.0', hash: BASE, digests: digests() }),
    prebuilt: buildPrebuilt({ repo: REPO, tag: TAG, hash: HEAD_RECORDED, digests: digests() }),
  });
  const filler = Array.from({ length: KEEP_HASH_RELEASES + 2 }, (_, i) => release(hashTag(hashOf(i)), { createdAt: at(10 + i) }));
  const store = fakeGh({
    releases: [
      release(hashTag(MAIN), { createdAt: at(1), assets: { 'sindri-linux-x64': Buffer.from('x'), 'sindri-linux-x64.sha256': Buffer.from('x') } }),
      release(hashTag(BASE), { createdAt: at(2) }),
      release(hashTag(HEAD_RECORDED), { createdAt: at(3) }),
      release(hashTag(H), { isDraft: true, createdAt: at(4) }),
      release(hashTag(H2), { isDraft: true, createdAt: at(5) }),
      ...filler,
      release('sindri-v1.1.0', { createdAt: at(0) }),
      release('other-v3.3.0', { createdAt: at(0) }),
    ],
  });
  const { lines, log } = collect();
  const plan = resolvePlan({ repo: REPO, baseSha, headSha, sourceHash: H, mainHash: MAIN, root: dir, gh: store.gh, git: gitRunner(dir), log });
  assert.deepEqual(plan, {
    action: 'record',
    tag: TAG,
    version: '1.2.0',
    hash: H,
    headSha,
    platforms: PLATFORMS,
    mainHash: MAIN,
    mainPlatforms: ['linux-arm64'],
    deleted: [hashTag(hashOf(1)), hashTag(hashOf(0)), hashTag(H2), hashTag(H)],
  });
  assert.deepEqual(store.deleted, [
    { tag: hashTag(hashOf(1)), cleanupTag: true },
    { tag: hashTag(hashOf(0)), cleanupTag: true },
    { tag: hashTag(H2), cleanupTag: false },
    { tag: hashTag(H), cleanupTag: false },
  ]);
  assert.ok(store.releases.some((r) => r.tagName === 'sindri-v1.1.0'));
  assert.ok(store.releases.some((r) => r.tagName === 'other-v3.3.0'));
  for (const hash of [MAIN, BASE, HEAD_RECORDED])
    assert.ok(
      store.releases.some((r) => r.tagName === hashTag(hash)),
      `keeps ${hash}`,
    );
  assert.deepEqual(lines, []);
});

test('resolvePlan splits one hash between the main and release builds', (t) => {
  const { dir, baseSha, headSha } = planRepo(t);
  const store = fakeGh();
  const { log } = collect();
  const plan = resolvePlan({ repo: REPO, baseSha, headSha, sourceHash: H, mainHash: H, root: dir, gh: store.gh, git: gitRunner(dir), log });
  assert.deepEqual([plan.action, plan.platforms, plan.mainPlatforms], ['record', DARWIN, LINUX]);
});

test('resolvePlan skips when the PR head already records the tag and hash, unless rebuilding', (t) => {
  const prebuilt = buildPrebuilt({ repo: REPO, tag: TAG, hash: H, digests: digests() });
  const { dir, baseSha, headSha } = planRepo(t, { prebuilt });
  const store = fakeGh({ releases: [hashReleaseWithAssets(tmp(t, 'sindri-prebuilt-assets-')).release] });
  const { log } = collect();
  const opts = { repo: REPO, baseSha, headSha, sourceHash: H, mainHash: H, root: dir, gh: store.gh, git: gitRunner(dir), log };
  const skip = resolvePlan(opts);
  assert.deepEqual([skip.action, skip.hash, skip.platforms, skip.mainPlatforms], ['skip', H, [], []]);
  const rebuild = resolvePlan({ ...opts, rebuild: true });
  assert.deepEqual([rebuild.action, rebuild.platforms, rebuild.mainPlatforms], ['record', PLATFORMS, []]);
  assert.deepEqual(store.deleted, []);
});

test('resolvePlan warns about a malformed PR head prebuilt.json and records over it', (t) => {
  const { dir, baseSha, headSha } = planRepo(t, { prebuilt: '{"tag": 1}\n' });
  const store = fakeGh();
  const { lines, log } = collect();
  const plan = resolvePlan({ repo: REPO, baseSha, headSha, sourceHash: H, root: dir, gh: store.gh, git: gitRunner(dir), log });
  assert.equal(plan.action, 'record');
  assert.equal(lines.length, 1);
  assert.match(lines[0], new RegExp(`^::warning::.*needs string "tag".* at ${headSha}; it will be rewritten$`));
});

test('resolvePlan builds only for main without a release PR bump, and cleanup: false deletes nothing', (t) => {
  const { dir, baseSha, headSha } = planRepo(t, { head: '1.1.0' });
  const store = fakeGh({ releases: [release(hashTag(H2), { isDraft: true })] });
  const { log } = collect();
  const plan = resolvePlan({ repo: REPO, baseSha, headSha, sourceHash: H, mainHash: H, root: dir, gh: store.gh, git: gitRunner(dir), log });
  assert.deepEqual(plan, {
    action: 'none',
    tag: '',
    version: '',
    hash: '',
    headSha: '',
    platforms: [],
    mainHash: H,
    mainPlatforms: PER_HASH_PLATFORMS,
    deleted: [hashTag(H2)],
  });

  const kept = fakeGh({ releases: [release(hashTag(H2), { isDraft: true })] });
  const none = resolvePlan({ repo: REPO, baseSha, headSha: '', sourceHash: '', cleanup: false, root: dir, gh: kept.gh, git: gitRunner(dir), log });
  assert.deepEqual([none.action, none.platforms, none.mainPlatforms, none.deleted], ['none', [], [], []]);
  assert.equal(kept.releases.length, 1);
});

test('resolvePlan requires a base commit and a well-formed main hash', (t) => {
  const { dir, headSha } = planRepo(t);
  const store = fakeGh();
  const { log } = collect();
  const opts = { repo: REPO, headSha, sourceHash: H, root: dir, gh: store.gh, git: gitRunner(dir), log };
  assert.throws(() => resolvePlan({ ...opts, baseSha: '' }), /--base-sha must be a 40-hex commit/);
  assert.throws(() => resolvePlan({ ...opts, baseSha: headSha, mainHash: 'main' }), /64 lowercase hex/);
  assert.deepEqual(store.calls, []);
});

test('uploadAssets creates a published prerelease at the head with the built platforms', (t) => {
  const assets = tmp(t, 'sindri-prebuilt-assets-');
  writeAssets(assets);
  const store = fakeGh();
  const headSha = 'e'.repeat(40);
  assert.deepEqual(uploadAssets({ repo: REPO, hash: H, headSha, assetsDir: assets, platforms: LINUX, gh: store.gh }), { tag: hashTag(H) });
  assert.deepEqual(
    store.releases.map(({ tagName, isDraft, prerelease, latest, target }) => ({ tagName, isDraft, prerelease, latest, target })),
    [{ tagName: hashTag(H), isDraft: false, prerelease: true, latest: false, target: headSha }],
  );
  assert.deepEqual(Object.keys(store.releases[0].assets).toSorted(), names(LINUX).toSorted());
  assert.ok(!store.calls.some((args) => args[1] === 'upload'), 'a new release gets its files on create');
});

test('uploadAssets adds platforms to an existing hash release and replaces rebuilt ones', (t) => {
  const assets = tmp(t, 'sindri-prebuilt-assets-');
  writeAssets(assets);
  const headSha = 'e'.repeat(40);
  const store = fakeGh();
  uploadAssets({ repo: REPO, hash: H, headSha, assetsDir: assets, platforms: LINUX, gh: store.gh });
  writeAssets(assets, 'v2');
  uploadAssets({ repo: REPO, hash: H, headSha: 'f'.repeat(40), assetsDir: assets, platforms: [...DARWIN, 'linux-x64'], gh: store.gh });
  assert.equal(store.releases.length, 1);
  assert.equal(store.releases[0].target, headSha, 'the release stays where it was created');
  assert.deepEqual(Object.keys(store.releases[0].assets).toSorted(), [...ALL_ASSETS].toSorted());
  assert.equal(store.releases[0].assets['sindri-linux-x64'].toString(), 'binary linux-x64 v2');
  assert.equal(store.releases[0].assets['sindri-linux-arm64'].toString(), 'binary linux-arm64 v1');
  assert.equal(store.calls.filter((args) => args[1] === 'create').length, 1);
});

test('uploadAssets refuses unverified assets and bad platforms before any gh call', (t) => {
  const assets = tmp(t, 'sindri-prebuilt-assets-');
  writeAssets(assets);
  fs.writeFileSync(path.join(assets, 'sindri-linux-arm64'), 'tampered');
  fs.rmSync(path.join(assets, 'sindri-darwin-arm64'));
  const store = fakeGh();
  const opts = { repo: REPO, hash: H, headSha: 'e'.repeat(40), assetsDir: assets, gh: store.gh };
  assert.throws(() => uploadAssets({ ...opts, platforms: LINUX }), /checksum mismatch for sindri-linux-arm64/);
  assert.throws(() => uploadAssets({ ...opts, platforms: DARWIN }), /sindri-darwin-arm64 is missing or empty/);
  assert.throws(() => uploadAssets({ ...opts, platforms: [] }), /non-empty JSON array/);
  assert.throws(() => uploadAssets({ ...opts, platforms: ['linux-x64'], hash: 'x' }), /64 lowercase hex/);
  assert.deepEqual(store.calls, []);
});

test('uploadAssets fails when the hash release lacks an uploaded platform afterwards', (t) => {
  const assets = tmp(t, 'sindri-prebuilt-assets-');
  writeAssets(assets);
  const store = fakeGh({ releases: [release(hashTag(H))] });
  const gh = (args) => (args[1] === 'upload' ? '' : store.gh(args));
  assert.throws(
    () => uploadAssets({ repo: REPO, hash: H, headSha: 'e'.repeat(40), assetsDir: assets, platforms: ['linux-x64'], gh }),
    /lacks sindri-linux-x64 after upload/,
  );
});

function recordFixture(t) {
  const base = tmp(t, 'sindri-prebuilt-record-');
  const origin = path.join(base, 'origin.git');
  const work = path.join(base, 'work');
  execFileSync('git', ['init', '-q', '--bare', '-b', 'main', origin], { env: GIT_ENV });
  execFileSync('git', ['clone', '-q', origin, work], { env: GIT_ENV, stdio: 'pipe' });
  const git = gitIn(work);
  fs.mkdirSync(path.join(work, 'apps', 'sindri'), { recursive: true });
  fs.writeFileSync(path.join(work, MANIFEST_REL), '{"tag": "", "hash": "", "assets": []}\n');
  git('add', '.');
  git('commit', '-qm', 'chore(main): release');
  git('push', '-q', 'origin', `HEAD:refs/heads/${RELEASE_PR_BRANCH}`);
  const headSha = git('rev-parse', 'HEAD');
  git('checkout', '-q', '--detach', headSha);
  const { release: hashRelease, sums } = hashReleaseWithAssets(path.join(base, 'assets'));
  const store = fakeGh({ releases: [hashRelease] });
  const { lines, log } = collect();
  const opts = {
    repo: REPO,
    tag: TAG,
    version: '1.2.0',
    hash: H,
    headSha,
    headRef: RELEASE_PR_BRANCH,
    downloadDir: path.join(base, 'dl'),
    root: work,
    gh: store.gh,
    git: gitRunner(work),
    log,
  };
  return { base, origin, work, headSha, sums, store, opts, lines };
}

test('recordPrebuilt pushes the manifest from the hash release sidecars to the PR branch and is idempotent', (t) => {
  const fx = recordFixture(t);
  assert.deepEqual({ changed: true, pushed: true }, (({ changed, pushed }) => ({ changed, pushed }))(recordPrebuilt(fx.opts)));
  const originGit = gitIn(fx.origin);
  assert.equal(originGit('log', '-1', '--format=%s|%an|%cn', RELEASE_PR_BRANCH), `${commitMessage(TAG)}|${BOT_NAME}|${BOT_NAME}`);
  assert.equal(originGit('rev-parse', `${RELEASE_PR_BRANCH}~1`), fx.headSha);
  const recorded = parsePrebuilt(originGit('show', `${RELEASE_PR_BRANCH}:${MANIFEST_REL}`));
  assert.equal(recorded.tag, TAG);
  assert.equal(recorded.hash, H);
  assert.deepEqual(
    recorded.assets.map(({ platform, sha256, url }) => [platform, sha256, url]),
    PLATFORMS.map((platform) => [platform, fx.sums[platform], assetUrl(REPO, TAG, platform)]),
  );
  assert.ok(fx.store.calls.some((args) => args[1] === 'download' && args[2] === hashTag(H)));

  const newHead = originGit('rev-parse', RELEASE_PR_BRANCH);
  gitIn(fx.work)('checkout', '-q', '--detach', newHead);
  const again = recordPrebuilt({ ...fx.opts, headSha: newHead });
  assert.deepEqual([again.changed, again.pushed], [false, false]);
  assert.equal(originGit('rev-parse', RELEASE_PR_BRANCH), newHead);
  assert.deepEqual(fx.lines, []);
});

test('recordPrebuilt fails when the hash release lacks a sidecar', (t) => {
  const fx = recordFixture(t);
  delete fx.store.releases[0].assets['sindri-darwin-arm64.sha256'];
  assert.throws(() => recordPrebuilt(fx.opts), /sindri-prebuilt-a{64} is missing sindri-darwin-arm64\.sha256/);
});

test('recordPrebuilt leaves a branch that moved alone, warns and does not force', (t) => {
  const fx = recordFixture(t);
  const other = path.join(fx.base, 'other');
  execFileSync('git', ['clone', '-q', '-b', RELEASE_PR_BRANCH, fx.origin, other], { env: GIT_ENV, stdio: 'pipe' });
  gitIn(other)('commit', '-q', '--allow-empty', '-m', 'chore(main): release again');
  gitIn(other)('push', '-q', 'origin', RELEASE_PR_BRANCH);
  const moved = gitIn(other)('rev-parse', 'HEAD');
  const result = recordPrebuilt(fx.opts);
  assert.deepEqual([result.changed, result.pushed], [true, false]);
  assert.equal(gitIn(fx.origin)('rev-parse', RELEASE_PR_BRANCH), moved);
  assert.deepEqual(fx.lines, [
    `::warning::${RELEASE_PR_BRANCH} moved from ${fx.headSha} to ${moved}; not recording ${TAG} on it (the next release run records it)`,
  ]);
});

test('recordPrebuilt rethrows a push failure when the branch did not move', (t) => {
  const fx = recordFixture(t);
  const git = (args, env) => {
    if (args[0] === 'push') throw new Error('permission denied');
    return fx.opts.git(args, env);
  };
  assert.throws(() => recordPrebuilt({ ...fx.opts, git }), /permission denied/);
  assert.deepEqual(fx.lines, []);
});

test('recordPrebuilt refuses other branches, a different checkout, and mismatched tags', (t) => {
  const fx = recordFixture(t);
  assert.throws(() => recordPrebuilt({ ...fx.opts, headRef: 'main' }), /refusing to push to "main"/);
  assert.throws(() => recordPrebuilt({ ...fx.opts, headSha: 'f'.repeat(40) }), /expected the planned release PR head/);
  assert.throws(() => recordPrebuilt({ ...fx.opts, tag: 'sindri-v1.3.0' }), /does not match version/);
  assert.deepEqual(fx.store.calls, []);
});

function releaseRepo(t, { version = '1.2.0', prebuilt, tag = true }) {
  const dir = tmp(t, 'sindri-prebuilt-publish-');
  const git = gitIn(dir);
  git('init', '-q', '-b', 'main');
  fs.writeFileSync(
    path.join(dir, 'release-please-config.json'),
    JSON.stringify({ packages: { 'apps/sindri': { component: 'sindri', 'release-type': 'simple' } } }),
  );
  fs.writeFileSync(path.join(dir, '.release-please-manifest.json'), JSON.stringify({ 'apps/sindri': version }));
  fs.mkdirSync(path.join(dir, 'apps', 'sindri'), { recursive: true });
  fs.writeFileSync(path.join(dir, MANIFEST_REL), renderManifest(prebuilt));
  git('add', '.');
  git('commit', '-qm', 'chore(main): release');
  if (tag) git('tag', `sindri-v${version}`);
  return dir;
}

function publishFixture(t, { label = 'v1', tag = true, manifestTag = TAG, prebuilt } = {}) {
  const { release: hashRelease, sums } = hashReleaseWithAssets(tmp(t, 'sindri-prebuilt-assets-'), H, label);
  const dir = releaseRepo(t, { prebuilt: prebuilt ?? buildPrebuilt({ repo: REPO, tag: manifestTag, hash: H, digests: sums }), tag });
  const store = fakeGh({ releases: [release(TAG), hashRelease] });
  const downloadDir = tmp(t, 'sindri-prebuilt-dl-');
  const { lines, log } = collect();
  return { dir, store, sums, lines, opts: { repo: REPO, downloadDir, root: dir, gh: store.gh, git: gitRunner(dir), log } };
}

test('publishPrebuilt copies the verified hash release assets to the release and keeps the hash release', (t) => {
  const fx = publishFixture(t);
  assert.deepEqual(publishPrebuilt(fx.opts), { published: true, tag: TAG, source: hashTag(H) });
  assert.deepEqual(
    fx.store.releases.map((r) => r.tagName),
    [TAG, hashTag(H)],
  );
  assert.deepEqual(fx.store.deleted, []);
  const published = fx.store.releases[0].assets;
  assert.deepEqual(Object.keys(published).toSorted(), [...ALL_ASSETS].toSorted());
  assert.deepEqual(published['sindri-linux-x64'], fx.store.releases[1].assets['sindri-linux-x64']);
  assert.equal(Object.keys(fx.store.releases[1].assets).length, ALL_ASSETS.length);
  assert.deepEqual(fx.lines, []);
});

test('publishPrebuilt warns without failing when the manifest is for another tag, unreadable, or the hash release is unusable', (t) => {
  const other = publishFixture(t, { manifestTag: 'sindri-v1.1.0' });
  const skipped = publishPrebuilt(other.opts);
  assert.equal(skipped.published, false);
  assert.match(skipped.warning, /records "sindri-v1\.1\.0", not sindri-v1\.2\.0/);
  assert.deepEqual(other.lines, [`::warning::${skipped.warning}`]);
  assert.deepEqual(Object.keys(other.store.releases[0].assets), []);

  const malformed = publishFixture(t, { prebuilt: '{\n' });
  assert.match(publishPrebuilt(malformed.opts).warning, /not valid JSON.*; sindri-v1\.2\.0 ships without prebuilt Sindri binaries/);
  assert.equal(malformed.lines.length, 1);

  const gone = publishFixture(t);
  gone.store.releases.pop();
  assert.match(publishPrebuilt(gone.opts).warning, /sindri-prebuilt-a{64} is missing or incomplete/);
  assert.match(gone.lines[0], /^::warning::sindri-prebuilt-a{64} is missing or incomplete/);

  const partial = publishFixture(t);
  delete partial.store.releases[1].assets['sindri-darwin-arm64'];
  assert.match(publishPrebuilt(partial.opts).warning, /is missing or incomplete/);

  const draft = publishFixture(t);
  draft.store.releases[1].isDraft = true;
  assert.match(publishPrebuilt(draft.opts).warning, /is missing or incomplete/);

  const untagged = publishFixture(t, { tag: false });
  assert.match(publishPrebuilt(untagged.opts).warning, /release tag sindri-v1\.2\.0 does not exist/);
  assert.equal(untagged.lines.length, 1);
  assert.deepEqual(untagged.store.calls, []);
});

test('publishPrebuilt fails, keeping both releases untouched, when the hash release bytes differ from the manifest', (t) => {
  const fx = publishFixture(t);
  fx.store.releases[1].assets['sindri-linux-arm64'] = Buffer.from('replaced');
  assert.throws(() => publishPrebuilt(fx.opts), /sindri-linux-arm64 from sindri-prebuilt-a{64} has sha256/);
  assert.equal(fx.store.releases.length, 2);
  assert.deepEqual(fx.store.releases[0].assets, {});
  assert.deepEqual(fx.lines, []);
});

test('main rejects unknown commands, options and malformed upload platforms', () => {
  assert.throws(() => main(['nope'], { GITHUB_REPOSITORY: REPO }), /usage/);
  assert.throws(() => main(['plan', '--bogus', 'x'], { GITHUB_REPOSITORY: REPO }), /unknown option: --bogus/);
  assert.throws(() => main(['upload-draft'], { GITHUB_REPOSITORY: REPO }), /usage/);
  assert.throws(() => main(['upload', '--platforms', '["linux-x64"'], { GITHUB_REPOSITORY: REPO }), /non-empty JSON array/);
});
