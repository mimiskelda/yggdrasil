import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { STABLE_VERSION_RE, attachNative, bindTagToHead, collectAssets, collectDigests, expectedAssets, releaseAssets, sha256Hex, tagFor } from './release.mjs';

function assetDir(t, files = {}) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'release-test-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  for (const [name, bytes] of Object.entries(files)) {
    fs.writeFileSync(path.join(dir, name), bytes);
  }
  return dir;
}

const SINDRI_ASSETS = expectedAssets('sindri');

function withSidecars(dir, names = SINDRI_ASSETS) {
  for (const name of names) {
    fs.writeFileSync(path.join(dir, name), `binary for ${name}`);
    fs.writeFileSync(path.join(dir, `${name}.sha256`), `${sha256Hex(path.join(dir, name))}  ${name}\n`);
  }
}

test('collectAssets accepts the complete verified set', (t) => {
  const dir = assetDir(t);
  withSidecars(dir);
  assert.deepEqual(collectAssets(dir, 'sindri'), SINDRI_ASSETS);
});

test('collectAssets fails when any asset is missing', (t) => {
  const dir = assetDir(t);
  withSidecars(dir);
  fs.rmSync(path.join(dir, 'sindri-darwin-arm64'));
  assert.throws(() => collectAssets(dir, 'sindri'), /sindri-darwin-arm64 is missing/);
});

test('collectAssets rejects empty assets', (t) => {
  const dir = assetDir(t);
  withSidecars(dir);
  fs.writeFileSync(path.join(dir, 'sindri-linux-x64'), '');
  assert.throws(() => collectAssets(dir, 'sindri'), /sindri-linux-x64 is not a non-empty file/);
});

test('collectAssets rejects checksum mismatch and malformed sidecars', (t) => {
  const dir = assetDir(t);
  withSidecars(dir);
  fs.writeFileSync(path.join(dir, 'sindri-linux-arm64'), 'tampered');
  assert.throws(() => collectAssets(dir, 'sindri'), /checksum mismatch for sindri-linux-arm64/);

  const dir2 = assetDir(t);
  withSidecars(dir2);
  fs.writeFileSync(path.join(dir2, 'sindri-darwin-arm64.sha256'), 'not-a-checksum\n');
  assert.throws(() => collectAssets(dir2, 'sindri'), /malformed checksum/);

  const dir3 = assetDir(t);
  withSidecars(dir3);
  fs.rmSync(path.join(dir3, 'sindri-linux-x64.sha256'));
  assert.throws(() => collectAssets(dir3, 'sindri'), /checksum file missing/);
});

test('attachNative uploads only after full verification and confirms listing', (t) => {
  const dir = assetDir(t);
  withSidecars(dir);
  const calls = [];
  const gh = (args) => {
    calls.push(args);
    if (args[0] === 'release' && args[1] === 'view') {
      if (calls.length === 1) return JSON.stringify({ tagName: 'sindri-v1.0.0' });
      return JSON.stringify(SINDRI_ASSETS);
    }
    return '';
  };
  const result = attachNative({
    tag: 'sindri-v1.0.0',
    version: '1.0.0',
    assetsDir: dir,
    project: 'sindri',
    gh,
  });
  assert.deepEqual(result.assets, SINDRI_ASSETS);
  const upload = calls.find((args) => args[0] === 'release' && args[1] === 'upload');
  assert.ok(upload, 'gh release upload was issued');
  assert.equal(upload[2], 'sindri-v1.0.0');
  assert.equal(upload.length, 2 + 1 + SINDRI_ASSETS.length * 2);
});

test('attachNative refuses mismatched tag/version and unsafe tags', (t) => {
  const dir = assetDir(t);
  withSidecars(dir);
  assert.throws(() => attachNative({ tag: 'sindri-v2.0.0', version: '1.0.0', assetsDir: dir, project: 'sindri', gh: () => '' }), /does not match version/);
  assert.throws(() => attachNative({ tag: 'sindri-v1.0.0;rm', version: '1.0.0', assetsDir: dir, project: 'sindri', gh: () => '' }), /unsafe release tag/);
});

test('attachNative does not upload when verification fails', (t) => {
  const dir = assetDir(t);
  withSidecars(dir);
  fs.rmSync(path.join(dir, 'sindri-darwin-arm64'));
  let uploaded = false;
  assert.throws(
    () =>
      attachNative({
        tag: 'sindri-v1.0.0',
        version: '1.0.0',
        assetsDir: dir,
        project: 'sindri',
        gh: () => {
          uploaded = true;
          return '';
        },
      }),
    /sindri-darwin-arm64 is missing/,
  );
  assert.ok(!uploaded, 'upload must not run before all assets are verified');
});

test('expectedAssets names one asset per native runner for each project', () => {
  assert.deepEqual(expectedAssets('sindri'), ['sindri-linux-x64', 'sindri-linux-arm64', 'sindri-darwin-arm64']);
  for (const project of [undefined, '', '../sindri', 'sindri;rm']) {
    assert.throws(() => expectedAssets(project), /unsupported native project/);
  }
});

test('collectDigests returns the verified digest of every Sindri asset', (t) => {
  const dir = assetDir(t);
  const names = expectedAssets('sindri');
  withSidecars(dir, names);
  assert.deepEqual(
    collectDigests(dir, 'sindri'),
    names.map((name) => ({ name, sha256: sha256Hex(path.join(dir, name)) })),
  );
  assert.throws(() => collectAssets(dir, 'other'), /other-linux-x64 is missing/);
});

test('attachNative uploads and confirms the Sindri assets', (t) => {
  const dir = assetDir(t);
  const names = expectedAssets('sindri');
  withSidecars(dir, names);
  const calls = [];
  const gh = (args) => {
    calls.push(args);
    return args.includes('assets') ? JSON.stringify(names) : '{}';
  };
  const result = attachNative({ tag: 'sindri-v1.1.0', version: '1.1.0', assetsDir: dir, project: 'sindri', clobber: true, gh });
  assert.deepEqual(result.assets, names);
  const upload = calls.find((args) => args[1] === 'upload');
  assert.deepEqual(
    upload.slice(3).map((file) => path.basename(file)),
    [...names.flatMap((name) => [name, `${name}.sha256`]), '--clobber'],
  );
});

test('attachNative fails when an uploaded Sindri asset is missing from the listing', (t) => {
  const dir = assetDir(t);
  const names = expectedAssets('sindri');
  withSidecars(dir, names);
  const gh = (args) => (args.includes('assets') ? JSON.stringify(names.slice(1)) : '{}');
  assert.throws(() => attachNative({ tag: 'sindri-v1.1.0', version: '1.1.0', assetsDir: dir, project: 'sindri', gh }), /asset sindri-linux-x64 not found/);
});

test('tagFor derives release-please component tags', (t) => {
  assert.equal(tagFor('sindri', '1.0.0'), 'sindri-v1.0.0');
  assert.equal(tagFor('result', '0.1.0'), 'result-v0.1.0');
});

function releaseAssetNode(pkg, assetName) {
  return {
    label: `//${pkg}:release-asset`,
    package: pkg,
    name: 'release-asset',
    rule: 'release_asset',
    deps: [`//${pkg}:smoke`],
    tags: ['native=release'],
    attrs: { asset_name: assetName, os: 'darwin', arch: 'arm64' },
  };
}

function graphOf(...nodes) {
  const dep = (node) => ({
    label: node.deps[0],
    package: node.package,
    name: 'smoke',
    rule: 'release_asset',
    deps: [],
    tags: [],
    attrs: { asset_name: 'not-a-root' },
  });
  return { root: nodes[0]?.label ?? null, roots: nodes.map((node) => node.label), targets: [...nodes, ...nodes.map(dep)] };
}

test('releaseAssets keeps the release_asset roots and drops their deps', () => {
  const graph = graphOf(releaseAssetNode('apps/sindri', 'sindri'), releaseAssetNode('apps/other', 'other'));
  assert.deepEqual(releaseAssets(graph), [
    { label: '//apps/sindri:release-asset', package: 'apps/sindri', project: 'sindri' },
    { label: '//apps/other:release-asset', package: 'apps/other', project: 'other' },
  ]);
  assert.deepEqual(releaseAssets({ roots: [], targets: [] }), []);
});

test('releaseAssets rejects a target without a usable asset_name', () => {
  const node = releaseAssetNode('apps/sindri', '../sindri');
  assert.throws(() => releaseAssets(graphOf(node)), /\/\/apps\/sindri:release-asset: release_asset has no usable asset_name/);
  delete node.attrs.asset_name;
  assert.throws(() => releaseAssets(graphOf(node)), /no usable asset_name \(undefined\)/);
});

function gitAt(refs) {
  return (args) => {
    const ref = args[args.length - 1];
    if (!(ref in refs)) throw new Error(`unknown revision ${ref}`);
    return `${refs[ref]}\n`;
  };
}

test('bindTagToHead accepts a tag on the checked-out commit', () => {
  assert.doesNotThrow(() => bindTagToHead('sindri-v1.0.0', gitAt({ 'sindri-v1.0.0^{commit}': 'abc', HEAD: 'abc' })));
});

test('bindTagToHead fails when the tag points at a different commit', () => {
  assert.throws(
    () => bindTagToHead('sindri-v1.0.0', gitAt({ 'sindri-v1.0.0^{commit}': 'abc', HEAD: 'def' })),
    /release tag sindri-v1\.0\.0 points at abc but this checkout is def; refusing to attach assets to a mismatched release/,
  );
});

test('bindTagToHead fails when the release tag is missing', () => {
  assert.throws(() => bindTagToHead('sindri-v1.0.0', gitAt({ HEAD: 'abc' })), /release tag sindri-v1\.0\.0 does not exist/);
});

test('STABLE_VERSION_RE only matches plain semver', (t) => {
  assert.ok(STABLE_VERSION_RE.test('1.0.0'));
  assert.ok(!STABLE_VERSION_RE.test('1.0.0-rc.1'));
  assert.ok(!STABLE_VERSION_RE.test('1.0'));
});
