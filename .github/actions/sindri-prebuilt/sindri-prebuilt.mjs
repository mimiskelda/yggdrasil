#!/usr/bin/env bun
import fs from 'node:fs';
import path from 'node:path';
import { NATIVE_PLATFORMS, STABLE_VERSION_RE, attachNative, bindTagToHead, readConfig, readManifest, run, sha256Hex, tagFor } from '../lib/release.mjs';

export const PROJECT_PATH = 'apps/sindri';
export const MANIFEST_REL = path.posix.join(PROJECT_PATH, 'prebuilt.json');
export const RELEASE_MANIFEST_REL = '.release-please-manifest.json';
export const RELEASE_CONFIG_REL = 'release-please-config.json';
export const RELEASE_PR_BRANCH = 'release-please--branches--main';
export const HASH_RELEASE_PREFIX = 'sindri-prebuilt-';
export const PLATFORMS = [...NATIVE_PLATFORMS].sort();
export const PER_HASH_PLATFORMS = ['linux-arm64', 'linux-x64'];
export const KEEP_HASH_RELEASES = 5;
export const HASH_RE = /^[0-9a-f]{64}$/;
export const COMMIT_RE = /^[0-9a-f]{40}$/;
export const REPO_RE = /^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/;
export const BOT_NAME = 'github-actions[bot]';
export const BOT_EMAIL = '41898282+github-actions[bot]@users.noreply.github.com';
export const BOT_IDENTITY_ENV = {
  GIT_AUTHOR_NAME: BOT_NAME,
  GIT_AUTHOR_EMAIL: BOT_EMAIL,
  GIT_COMMITTER_NAME: BOT_NAME,
  GIT_COMMITTER_EMAIL: BOT_EMAIL,
};
export const EMPTY_PREBUILT = { tag: '', hash: '', assets: [] };

export const hashTag = (hash) => `${HASH_RELEASE_PREFIX}${hash}`;
export const assetName = (platform) => `sindri-${platform}`;
export const assetUrl = (repo, tag, platform) => `https://github.com/${repo}/releases/download/${tag}/${assetName(platform)}`;
export const commitMessage = (tag) => `chore(sindri): record prebuilt binaries for ${tag}`;

function requireRepo(repo) {
  if (!REPO_RE.test(repo || '')) throw new Error(`unsafe repository: ${JSON.stringify(repo)}`);
}

function requireHash(hash) {
  if (!HASH_RE.test(hash || '')) throw new Error(`Sindri source hash must be 64 lowercase hex characters, got ${JSON.stringify(hash)}`);
}

function requireCommit(sha, what) {
  if (!COMMIT_RE.test(sha || '')) throw new Error(`${what} must be a 40-hex commit, got ${JSON.stringify(sha)}`);
}

export function parsePrebuilt(text) {
  let value;
  try {
    value = JSON.parse(text);
  } catch (error) {
    throw new Error(`${MANIFEST_REL} is not valid JSON: ${error.message}`);
  }
  if (!value || typeof value !== 'object' || Array.isArray(value)) throw new Error(`${MANIFEST_REL} must be an object`);
  const { tag, hash, assets } = value;
  if (typeof tag !== 'string' || typeof hash !== 'string' || !Array.isArray(assets)) {
    throw new Error(`${MANIFEST_REL} needs string "tag" and "hash" and an "assets" array`);
  }
  if (hash !== '') requireHash(hash);
  const seen = new Set();
  const parsed = assets.map((asset) => {
    const { platform, sha256, url } = asset || {};
    if (!PLATFORMS.includes(platform)) throw new Error(`${MANIFEST_REL}: unsupported platform ${JSON.stringify(platform)}`);
    if (seen.has(platform)) throw new Error(`${MANIFEST_REL}: duplicate platform ${platform}`);
    seen.add(platform);
    if (!HASH_RE.test(sha256 || '')) throw new Error(`${MANIFEST_REL}: malformed sha256 for ${platform}`);
    if (typeof url !== 'string' || !url.startsWith('https://')) throw new Error(`${MANIFEST_REL}: malformed url for ${platform}`);
    return { platform, sha256, url };
  });
  return { tag, hash, assets: parsed };
}

export function renderPrebuilt({ tag, hash, assets }) {
  const sorted = [...assets].sort((a, b) => (a.platform < b.platform ? -1 : a.platform > b.platform ? 1 : 0));
  return `${JSON.stringify({ tag, hash, assets: sorted.map(({ platform, sha256, url }) => ({ platform, sha256, url })) }, null, 2)}\n`;
}

export function samePrebuilt(a, b) {
  return renderPrebuilt(a) === renderPrebuilt(b);
}

export function buildPrebuilt({ repo, tag, hash, digests }) {
  requireRepo(repo);
  requireHash(hash);
  const assets = PLATFORMS.map((platform) => {
    const sha256 = digests[platform];
    if (!HASH_RE.test(sha256 || '')) throw new Error(`no verified sha256 for ${assetName(platform)}`);
    return { platform, sha256, url: assetUrl(repo, tag, platform) };
  });
  return { tag, hash, assets };
}

export function prebuiltComplete(manifest, { repo, tag, hash }) {
  if (!manifest || manifest.tag !== tag || manifest.hash !== hash) return false;
  return (
    manifest.assets.length === PLATFORMS.length &&
    PLATFORMS.every((platform) => manifest.assets.some((asset) => asset.platform === platform && asset.url === assetUrl(repo, tag, platform)))
  );
}

export function parseSidecar(text, name) {
  const [digest, file] = String(text).trim().split(/\s+/);
  if (!HASH_RE.test((digest || '').toLowerCase())) throw new Error(`malformed checksum in ${name}.sha256`);
  if (file !== undefined && file.replace(/^\*/, '') !== name) throw new Error(`${name}.sha256 names ${JSON.stringify(file)}`);
  return digest.toLowerCase();
}

export function presentPlatforms(assetNames) {
  const names = new Set(assetNames || []);
  return PLATFORMS.filter((platform) => names.has(assetName(platform)) && names.has(`${assetName(platform)}.sha256`));
}

export function hashReleaseComplete(assetNames) {
  return presentPlatforms(assetNames).length === PLATFORMS.length;
}

export function parsePlatforms(text) {
  let value;
  try {
    value = JSON.parse(text);
  } catch {
    value = null;
  }
  if (!Array.isArray(value) || value.length === 0) throw new Error(`platforms must be a non-empty JSON array, got ${JSON.stringify(text)}`);
  for (const platform of value) {
    if (!PLATFORMS.includes(platform)) throw new Error(`unsupported platform ${JSON.stringify(platform)}`);
  }
  if (new Set(value).size !== value.length) throw new Error(`duplicate platform in ${JSON.stringify(text)}`);
  return value;
}

export function pickReleasePr(prs) {
  if (!Array.isArray(prs)) throw new Error('PR listing must be a JSON array');
  const matches = prs.filter((pr) => pr && pr.headRefName === RELEASE_PR_BRANCH && pr.baseRefName === 'main');
  if (matches.length === 0) return null;
  if (matches.length > 1) throw new Error(`${matches.length} open release PRs from ${RELEASE_PR_BRANCH}`);
  const [pr] = matches;
  requireCommit(pr.headRefOid, 'release PR head');
  return { number: pr.number, headSha: pr.headRefOid, headRef: pr.headRefName };
}

export function decidePlan({ repo, component, baseVersion, headVersion, sourceHash, headPrebuilt, rebuild = false }) {
  if (!headVersion || headVersion === baseVersion) return { action: 'none', tag: '', version: '' };
  if (!STABLE_VERSION_RE.test(headVersion)) throw new Error(`${PROJECT_PATH}: release PR version ${JSON.stringify(headVersion)} is not stable semver`);
  if (typeof component !== 'string' || component.length === 0) throw new Error(`${PROJECT_PATH}: release config has no component`);
  requireHash(sourceHash);
  const tag = tagFor(component, headVersion);
  const plan = (action) => ({ action, tag, version: headVersion });
  if (!rebuild && prebuiltComplete(headPrebuilt, { repo, tag, hash: sourceHash })) return plan('skip');
  return plan('record');
}

export function planBuilds({ releaseAction, releaseHash, mainHash, present, rebuild = false }) {
  const missing = (hash, platforms) => {
    const have = new Set(present(hash));
    return platforms.filter((platform) => !have.has(platform));
  };
  const recording = releaseAction === 'record';
  let platforms = recording ? (rebuild ? [...PLATFORMS] : missing(releaseHash, PLATFORMS)) : [];
  let mainPlatforms = mainHash ? missing(mainHash, PER_HASH_PLATFORMS) : [];
  if (recording && mainHash === releaseHash) {
    if (rebuild) mainPlatforms = [];
    else platforms = platforms.filter((platform) => !mainPlatforms.includes(platform));
  }
  return { platforms, mainPlatforms };
}

export function pruneHashReleases(releases, keepHashes, keep = KEEP_HASH_RELEASES, prefix = HASH_RELEASE_PREFIX) {
  const pattern = new RegExp(`^${prefix}([0-9a-f]{64})$`);
  const needed = new Set(keepHashes.filter(Boolean));
  const newestFirst = releases
    .filter((release) => pattern.test(release.tagName))
    .toSorted((a, b) => (a.createdAt < b.createdAt ? 1 : a.createdAt > b.createdAt ? -1 : 0));
  const prune = [];
  let kept = 0;
  for (const release of newestFirst) {
    if (release.isDraft) {
      prune.push({ tag: release.tagName, isDraft: true });
      continue;
    }
    if (needed.has(pattern.exec(release.tagName)[1])) continue;
    if (kept < keep) {
      kept++;
      continue;
    }
    prune.push({ tag: release.tagName, isDraft: false });
  }
  return prune;
}

export function publishSource(manifest, tag) {
  if (!manifest) return { warning: `${MANIFEST_REL} is missing; ${tag} ships without prebuilt Sindri binaries` };
  if (manifest.tag !== tag) {
    return { warning: `${MANIFEST_REL} records ${JSON.stringify(manifest.tag)}, not ${tag}; ${tag} ships without prebuilt Sindri binaries` };
  }
  if (!HASH_RE.test(manifest.hash) || manifest.assets.length !== PLATFORMS.length) {
    return { warning: `${MANIFEST_REL} does not record every platform for ${tag}; ${tag} ships without prebuilt Sindri binaries` };
  }
  return { source: hashTag(manifest.hash) };
}

export function verifyPublishCopy(manifest, files) {
  for (const { platform, sha256 } of manifest.assets) {
    const file = files[platform];
    const from = hashTag(manifest.hash);
    if (!file) throw new Error(`${from} is missing ${assetName(platform)}`);
    if (file.sha256 !== sha256) throw new Error(`${assetName(platform)} from ${from} has sha256 ${file.sha256}, ${MANIFEST_REL} records ${sha256}`);
    if (file.sidecar !== sha256) throw new Error(`${assetName(platform)}.sha256 from ${from} records ${file.sidecar}, ${MANIFEST_REL} records ${sha256}`);
  }
}

const defaultGh = (args) => run('gh', args, { capture: true });
const defaultGit =
  (root) =>
  (args, env = {}) =>
    run('git', args, { cwd: root, capture: true, env: { ...process.env, ...env } });

function parseJson(raw, what) {
  try {
    return JSON.parse(raw);
  } catch (error) {
    throw new Error(`cannot parse ${what}: ${error.message}`);
  }
}

function warn(log, message) {
  log(`::warning::${message}`);
  return message;
}

function repoGh(gh, repo) {
  requireRepo(repo);
  return (args) => gh([...args, '--repo', repo]);
}

export function listReleases(gh) {
  return parseJson(gh(['release', 'list', '--limit', '1000', '--json', 'tagName,isDraft,createdAt']), 'release listing');
}

export function hashReleaseAssets(gh, tag, releases = listReleases(gh)) {
  if (!releases.some((release) => release.tagName === tag && !release.isDraft)) return null;
  const view = parseJson(gh(['release', 'view', tag, '--json', 'isDraft,assets']), `release ${tag}`);
  if (view.isDraft) return null;
  return (view.assets || []).map((asset) => asset.name);
}

export function findReleasePr({ repo, gh = defaultGh }) {
  const raw = repoGh(
    gh,
    repo,
  )(['pr', 'list', '--head', RELEASE_PR_BRANCH, '--base', 'main', '--state', 'open', '--json', 'number,headRefName,headRefOid,baseRefName']);
  return pickReleasePr(parseJson(raw, 'PR listing'));
}

function gitShow(git, sha, file) {
  try {
    return git(['show', `${sha}:${file}`]);
  } catch {
    return null;
  }
}

function prebuiltAt(git, sha, log) {
  const raw = gitShow(git, sha, MANIFEST_REL);
  try {
    return raw == null ? null : parsePrebuilt(raw);
  } catch (error) {
    warn(log, `${error.message} at ${sha}; it will be rewritten`);
    return null;
  }
}

export function resolvePlan({
  repo,
  baseSha,
  headSha,
  sourceHash,
  mainHash = '',
  rebuild = false,
  cleanup = true,
  root = process.cwd(),
  gh = defaultGh,
  git = defaultGit(root),
  log = console.log,
}) {
  const rgh = repoGh(gh, repo);
  requireCommit(baseSha, '--base-sha');
  if (mainHash) requireHash(mainHash);
  const releases = listReleases(rgh);
  const presentByHash = new Map();
  const present = (hash) => {
    if (!presentByHash.has(hash)) presentByHash.set(hash, presentPlatforms(hashReleaseAssets(rgh, hashTag(hash), releases)));
    return presentByHash.get(hash);
  };
  let plan = { action: 'none', tag: '', version: '' };
  let headPrebuilt = null;
  if (headSha) {
    requireCommit(headSha, '--head-sha');
    const versionAt = (sha) => {
      const raw = gitShow(git, sha, RELEASE_MANIFEST_REL);
      return raw == null ? '' : parseJson(raw, `${RELEASE_MANIFEST_REL} at ${sha}`)[PROJECT_PATH] || '';
    };
    const config = parseJson(gitShow(git, headSha, RELEASE_CONFIG_REL) ?? '{}', `${RELEASE_CONFIG_REL} at ${headSha}`);
    const settings = (config.packages || {})[PROJECT_PATH] || {};
    headPrebuilt = prebuiltAt(git, headSha, log);
    plan = decidePlan({
      repo,
      component: settings.component,
      baseVersion: versionAt(baseSha),
      headVersion: versionAt(headSha),
      sourceHash,
      headPrebuilt,
      rebuild,
    });
  }
  const releaseHash = plan.action === 'none' ? '' : sourceHash;
  const { platforms, mainPlatforms } = planBuilds({ releaseAction: plan.action, releaseHash, mainHash, present, rebuild });
  const deleted = [];
  if (cleanup) {
    const keepHashes = [mainHash, releaseHash, prebuiltAt(git, baseSha, log)?.hash, headPrebuilt?.hash];
    for (const { tag, isDraft } of pruneHashReleases(releases, keepHashes)) {
      rgh(['release', 'delete', tag, '--yes', ...(isDraft ? [] : ['--cleanup-tag'])]);
      deleted.push(tag);
    }
  }
  return { ...plan, hash: releaseHash, headSha: releaseHash ? headSha : '', platforms, mainHash, mainPlatforms, deleted };
}

function verifiedAssetFiles(dir, platforms) {
  return platforms.flatMap((platform) => {
    const name = assetName(platform);
    const binary = path.join(dir, name);
    const sidecar = `${binary}.sha256`;
    const stat = fs.statSync(binary, { throwIfNoEntry: false });
    if (!stat?.isFile() || stat.size === 0) throw new Error(`native asset ${name} is missing or empty`);
    if (!fs.existsSync(sidecar)) throw new Error(`checksum file missing for ${name}`);
    if (parseSidecar(fs.readFileSync(sidecar, 'utf8'), name) !== sha256Hex(binary)) throw new Error(`checksum mismatch for ${name}`);
    return [binary, sidecar];
  });
}

export function uploadAssets({ repo, hash, headSha, assetsDir, platforms, gh = defaultGh }) {
  requireHash(hash);
  requireCommit(headSha, '--head-sha');
  parsePlatforms(JSON.stringify(platforms));
  const rgh = repoGh(gh, repo);
  const files = verifiedAssetFiles(assetsDir, platforms);
  const tag = hashTag(hash);
  if (hashReleaseAssets(rgh, tag) == null) {
    const notes = `Prebuilt Sindri binaries for source hash ${hash}, built from ${headSha}. The ./sindri launcher downloads them by source hash; old hash releases are pruned.`;
    rgh(['release', 'create', tag, ...files, '--target', headSha, '--title', tag, '--notes', notes, '--prerelease', '--latest=false']);
  } else {
    rgh(['release', 'upload', tag, ...files, '--clobber']);
  }
  const have = presentPlatforms(hashReleaseAssets(rgh, tag));
  const lacking = platforms.filter((platform) => !have.includes(platform));
  if (lacking.length > 0) throw new Error(`${tag} lacks ${lacking.map(assetName).join(', ')} after upload`);
  return { tag };
}

function sidecarDigests(dir, from) {
  const digests = {};
  for (const platform of PLATFORMS) {
    const name = assetName(platform);
    const file = path.join(dir, `${name}.sha256`);
    if (!fs.existsSync(file)) throw new Error(`${from} is missing ${name}.sha256`);
    digests[platform] = parseSidecar(fs.readFileSync(file, 'utf8'), name);
  }
  return digests;
}

export function recordPrebuilt({
  repo,
  tag,
  version,
  hash,
  headSha,
  headRef,
  downloadDir,
  root = process.cwd(),
  gh = defaultGh,
  git = defaultGit(root),
  log = console.log,
}) {
  if (!STABLE_VERSION_RE.test(version || '') || tag !== `sindri-v${version}`) {
    throw new Error(`release tag ${JSON.stringify(tag)} does not match version ${JSON.stringify(version)}`);
  }
  requireHash(hash);
  requireCommit(headSha, '--head-sha');
  if (headRef !== RELEASE_PR_BRANCH) throw new Error(`refusing to push to ${JSON.stringify(headRef)}; only ${RELEASE_PR_BRANCH} is recorded`);
  const head = git(['rev-parse', 'HEAD']).trim();
  if (head !== headSha) throw new Error(`checkout is ${head}, expected the planned release PR head ${headSha}`);
  const rgh = repoGh(gh, repo);
  fs.mkdirSync(downloadDir, { recursive: true });
  rgh(['release', 'download', hashTag(hash), '--dir', downloadDir, '--pattern', 'sindri-*.sha256', '--clobber']);
  const manifest = buildPrebuilt({ repo, tag, hash, digests: sidecarDigests(downloadDir, hashTag(hash)) });
  const file = path.join(root, MANIFEST_REL);
  let current = null;
  try {
    current = fs.existsSync(file) ? parsePrebuilt(fs.readFileSync(file, 'utf8')) : null;
  } catch {
    current = null;
  }
  if (current && samePrebuilt(current, manifest)) return { changed: false, pushed: false, manifest };
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, renderPrebuilt(manifest));
  git(['add', '--', MANIFEST_REL]);
  git(['commit', '-q', '-m', commitMessage(tag), '--', MANIFEST_REL], BOT_IDENTITY_ENV);
  try {
    git(['push', 'origin', `HEAD:refs/heads/${headRef}`]);
  } catch (error) {
    const remote = (
      git(['ls-remote', 'origin', `refs/heads/${headRef}`])
        .trim()
        .split(/\s+/)[0] || ''
    ).trim();
    if (remote === headSha) throw error;
    warn(log, `${headRef} moved from ${headSha} to ${remote || '(deleted)'}; not recording ${tag} on it (the next release run records it)`);
    return { changed: true, pushed: false, manifest };
  }
  return { changed: true, pushed: true, manifest };
}

export function publishPrebuilt({ repo, downloadDir, root = process.cwd(), gh = defaultGh, git = defaultGit(root), log = console.log }) {
  const settings = (readConfig(root).packages || {})[PROJECT_PATH] || {};
  const version = readManifest(root)[PROJECT_PATH];
  if (typeof settings.component !== 'string' || !STABLE_VERSION_RE.test(version || '')) {
    throw new Error(`${PROJECT_PATH}: no released component and stable version to publish`);
  }
  const tag = tagFor(settings.component, version);
  try {
    bindTagToHead(tag, git);
  } catch (error) {
    return { published: false, warning: warn(log, error.message) };
  }
  const file = path.join(root, MANIFEST_REL);
  let manifest = null;
  try {
    manifest = fs.existsSync(file) ? parsePrebuilt(fs.readFileSync(file, 'utf8')) : null;
  } catch (error) {
    return { published: false, warning: warn(log, `${error.message}; ${tag} ships without prebuilt Sindri binaries`) };
  }
  const { source, warning } = publishSource(manifest, tag);
  if (warning) return { published: false, warning: warn(log, warning) };
  const rgh = repoGh(gh, repo);
  if (!hashReleaseComplete(hashReleaseAssets(rgh, source))) {
    return { published: false, warning: warn(log, `${source} is missing or incomplete; ${tag} ships without prebuilt Sindri binaries`) };
  }
  fs.mkdirSync(downloadDir, { recursive: true });
  rgh(['release', 'download', source, '--dir', downloadDir, '--pattern', 'sindri-*', '--clobber']);
  const files = {};
  for (const platform of PLATFORMS) {
    const name = assetName(platform);
    const binary = path.join(downloadDir, name);
    const sidecar = path.join(downloadDir, `${name}.sha256`);
    if (!fs.existsSync(binary) || !fs.existsSync(sidecar)) continue;
    files[platform] = { sha256: sha256Hex(binary), sidecar: parseSidecar(fs.readFileSync(sidecar, 'utf8'), name) };
  }
  verifyPublishCopy(manifest, files);
  attachNative({ tag, version, assetsDir: downloadDir, project: 'sindri', clobber: true, gh: rgh });
  return { published: true, tag, source };
}

function parseArgs(argv, known) {
  const opts = {};
  for (let i = 0; i < argv.length; i++) {
    const key = argv[i].replace(/^--/, '');
    if (!argv[i].startsWith('--') || !known.includes(key)) throw new Error(`unknown option: ${argv[i]}`);
    opts[key] = argv[++i] ?? '';
  }
  return opts;
}

function writeOutputs(values) {
  const lines = `${Object.entries(values)
    .map(([key, value]) => `${key}=${value}`)
    .join('\n')}\n`;
  if (process.env.GITHUB_OUTPUT) fs.appendFileSync(process.env.GITHUB_OUTPUT, lines);
  process.stdout.write(lines);
}

export function main(argv, env = process.env) {
  const [command, ...rest] = argv;
  const repo = env.GITHUB_REPOSITORY;
  if (command === 'find-pr') {
    parseArgs(rest, []);
    const pr = findReleasePr({ repo });
    writeOutputs({ number: pr ? pr.number : '', 'head-sha': pr ? pr.headSha : '', 'head-ref': pr ? pr.headRef : '' });
  } else if (command === 'plan') {
    const opts = parseArgs(rest, ['base-sha', 'head-sha', 'source-hash', 'main-hash', 'rebuild', 'cleanup']);
    const plan = resolvePlan({
      repo,
      baseSha: opts['base-sha'],
      headSha: opts['head-sha'],
      sourceHash: (opts['source-hash'] || '').trim(),
      mainHash: (opts['main-hash'] || '').trim(),
      rebuild: opts.rebuild === 'true',
      cleanup: opts.cleanup !== 'false',
    });
    for (const tag of plan.deleted) console.log(`sindri-prebuilt: deleted old hash release ${tag}`);
    writeOutputs({
      action: plan.action,
      tag: plan.tag,
      version: plan.version,
      hash: plan.hash,
      'head-sha': plan.headSha,
      platforms: JSON.stringify(plan.platforms),
      'main-hash': plan.mainHash,
      'main-platforms': JSON.stringify(plan.mainPlatforms),
    });
  } else if (command === 'upload') {
    const opts = parseArgs(rest, ['hash', 'head-sha', 'assets-dir', 'platforms']);
    const platforms = parsePlatforms(opts.platforms ?? '');
    const result = uploadAssets({ repo, hash: opts.hash, headSha: opts['head-sha'], assetsDir: opts['assets-dir'], platforms });
    console.log(`sindri-prebuilt: uploaded ${platforms.map(assetName).join(', ')} to ${result.tag}`);
  } else if (command === 'record') {
    const opts = parseArgs(rest, ['tag', 'version', 'hash', 'head-sha', 'head-ref', 'download-dir']);
    const result = recordPrebuilt({
      repo,
      tag: opts.tag,
      version: opts.version,
      hash: opts.hash,
      headSha: opts['head-sha'],
      headRef: opts['head-ref'],
      downloadDir: opts['download-dir'],
    });
    writeOutputs({ changed: String(result.changed), pushed: String(result.pushed) });
  } else if (command === 'publish') {
    const opts = parseArgs(rest, ['download-dir']);
    const result = publishPrebuilt({ repo, downloadDir: opts['download-dir'] });
    writeOutputs({ published: String(result.published) });
  } else {
    throw new Error('usage: sindri-prebuilt.mjs find-pr | plan | upload | record | publish [options]');
  }
}

const isMain = process.argv[1] && import.meta.url === `file://${path.resolve(process.argv[1]).split(path.sep).join('/')}`;

if (isMain) {
  try {
    main(process.argv.slice(2));
  } catch (error) {
    console.error(`sindri-prebuilt: ${error.message}`);
    process.exit(1);
  }
}
