#!/usr/bin/env bun
import fs from 'node:fs';
import path from 'node:path';
import { STABLE_VERSION_RE, bindTagToHead, readConfig, readManifest, run, sha256Hex, tagFor } from '../lib/release.mjs';
import { KEEP_HASH_RELEASES, hashReleaseAssets, listReleases, parseSidecar, pruneHashReleases } from '../sindri-prebuilt/sindri-prebuilt.mjs';

export const PROJECT_PATH = 'libs/zig/build-rules';
export const HASH_RELEASE_PREFIX = 'sindri-rules-';
export const HASH_RE = /^[0-9a-f]{64}$/;
export const COMMIT_RE = /^[0-9a-f]{40}$/;
export const REPO_RE = /^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/;

export const hashTag = (hash) => `${HASH_RELEASE_PREFIX}${hash}`;
export const assetName = (hash) => `${HASH_RELEASE_PREFIX}${hash}.tar.gz`;
export const POINTER_NAME = 'sindri-rules.sha256';
export const assetUrl = (repo, tag, hash) => `https://github.com/${repo}/releases/download/${tag}/${assetName(hash)}`;

function requireHash(hash) {
  if (!HASH_RE.test(hash || '')) throw new Error(`rules content hash must be 64 lowercase hex characters, got ${JSON.stringify(hash)}`);
}

function repoGh(gh, repo) {
  if (!REPO_RE.test(repo || '')) throw new Error(`unsafe repository: ${JSON.stringify(repo)}`);
  return (args) => gh([...args, '--repo', repo]);
}

const defaultGh = (args) => run('gh', args, { capture: true });
const defaultGit = (root) => (args) => run('git', args, { cwd: root, capture: true });

export function hashReleaseComplete(assetNames, hash) {
  const names = new Set(assetNames || []);
  return names.has(assetName(hash)) && names.has(`${assetName(hash)}.sha256`);
}

export function planRules({ repo, hash, cleanup = true, gh = defaultGh }) {
  requireHash(hash);
  const rgh = repoGh(gh, repo);
  const releases = listReleases(rgh);
  const build = !hashReleaseComplete(hashReleaseAssets(rgh, hashTag(hash), releases), hash);
  const deleted = [];
  if (cleanup) {
    for (const { tag, isDraft } of pruneHashReleases(releases, [hash], KEEP_HASH_RELEASES, HASH_RELEASE_PREFIX)) {
      rgh(['release', 'delete', tag, '--yes', ...(isDraft ? [] : ['--cleanup-tag'])]);
      deleted.push(tag);
    }
  }
  return { hash, tag: hashTag(hash), build, deleted };
}

export function writeSidecar(file) {
  const sha256 = sha256Hex(file);
  fs.writeFileSync(`${file}.sha256`, `${sha256}  ${path.basename(file)}\n`);
  return sha256;
}

function verifiedArchive(dir, hash) {
  const file = path.join(dir, assetName(hash));
  const sidecar = `${file}.sha256`;
  const stat = fs.statSync(file, { throwIfNoEntry: false });
  if (!stat?.isFile() || stat.size === 0) throw new Error(`${assetName(hash)} is missing or empty in ${dir}`);
  if (!fs.existsSync(sidecar)) throw new Error(`checksum file missing for ${assetName(hash)}`);
  const sha256 = sha256Hex(file);
  if (parseSidecar(fs.readFileSync(sidecar, 'utf8'), assetName(hash)) !== sha256) throw new Error(`checksum mismatch for ${assetName(hash)}`);
  const pointer = path.join(dir, POINTER_NAME);
  fs.copyFileSync(sidecar, pointer);
  return { files: [file, sidecar, pointer], sha256 };
}

function requirePublished(assetNames, tag, hash) {
  if (!hashReleaseComplete(assetNames, hash) || !(assetNames || []).includes(POINTER_NAME)) {
    throw new Error(`${tag} lacks ${assetName(hash)}, its checksum or ${POINTER_NAME} after upload`);
  }
}

export function uploadRules({ repo, hash, builtHash, headSha, archive, assetsDir, gh = defaultGh }) {
  requireHash(hash);
  if ((builtHash || '').trim() !== hash) {
    throw new Error(`the archive target hashed its sources to ${JSON.stringify((builtHash || '').trim())}, the plan to ${hash}`);
  }
  if (!COMMIT_RE.test(headSha || '')) throw new Error(`--head-sha must be a 40-hex commit, got ${JSON.stringify(headSha)}`);
  fs.mkdirSync(assetsDir, { recursive: true });
  fs.copyFileSync(archive, path.join(assetsDir, assetName(hash)));
  writeSidecar(path.join(assetsDir, assetName(hash)));
  const { files, sha256 } = verifiedArchive(assetsDir, hash);
  const rgh = repoGh(gh, repo);
  const tag = hashTag(hash);
  if (hashReleaseAssets(rgh, tag) == null) {
    const notes = `Sindri rules archive for rules content hash ${hash}, built from ${headSha}. Pin a build-rules release instead; old hash releases are pruned (decision 0148).`;
    rgh(['release', 'create', tag, ...files, '--target', headSha, '--title', tag, '--notes', notes, '--prerelease', '--latest=false']);
  } else {
    rgh(['release', 'upload', tag, ...files, '--clobber']);
  }
  requirePublished(hashReleaseAssets(rgh, tag), tag, hash);
  return { tag, sha256, url: assetUrl(repo, tag, hash) };
}

export function publishRules({ repo, hash, downloadDir, root = process.cwd(), gh = defaultGh, git = defaultGit(root) }) {
  requireHash(hash);
  const settings = (readConfig(root).packages || {})[PROJECT_PATH] || {};
  const version = readManifest(root)[PROJECT_PATH];
  if (typeof settings.component !== 'string' || !STABLE_VERSION_RE.test(version || '')) {
    throw new Error(`${PROJECT_PATH}: no released component and stable version to publish`);
  }
  const tag = tagFor(settings.component, version);
  bindTagToHead(tag, git);
  const rgh = repoGh(gh, repo);
  const source = hashTag(hash);
  if (!hashReleaseComplete(hashReleaseAssets(rgh, source), hash)) throw new Error(`${source} is missing or incomplete; ${tag} cannot carry the rules archive`);
  fs.mkdirSync(downloadDir, { recursive: true });
  rgh(['release', 'download', source, '--dir', downloadDir, '--pattern', `${assetName(hash)}*`, '--clobber']);
  const { files, sha256 } = verifiedArchive(downloadDir, hash);
  rgh(['release', 'view', tag, '--json', 'tagName']);
  rgh(['release', 'upload', tag, ...files, '--clobber']);
  const listing = JSON.parse(rgh(['release', 'view', tag, '--json', 'assets', '--jq', '[.assets[].name]']));
  requirePublished(listing, tag, hash);
  return { tag, source, sha256, url: assetUrl(repo, tag, hash) };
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

function writeSummary(lines) {
  if (process.env.GITHUB_STEP_SUMMARY) fs.appendFileSync(process.env.GITHUB_STEP_SUMMARY, `${lines.join('\n')}\n`);
}

export function main(argv, env = process.env) {
  const [command, ...rest] = argv;
  const repo = env.GITHUB_REPOSITORY;
  if (command === 'plan') {
    const opts = parseArgs(rest, ['hash', 'cleanup']);
    const plan = planRules({ repo, hash: (opts.hash || '').trim(), cleanup: opts.cleanup !== 'false' });
    for (const tag of plan.deleted) console.log(`sindri-rules: deleted old hash release ${tag}`);
    writeOutputs({ hash: plan.hash, tag: plan.tag, build: String(plan.build) });
  } else if (command === 'upload') {
    const opts = parseArgs(rest, ['hash', 'built-hash-file', 'head-sha', 'archive', 'assets-dir']);
    const builtHash = fs.readFileSync(opts['built-hash-file'], 'utf8');
    const result = uploadRules({ repo, hash: opts.hash, builtHash, headSha: opts['head-sha'], archive: opts.archive, assetsDir: opts['assets-dir'] });
    writeSummary([`Rules archive: \`rules { http_archive url="${result.url}" sha256="${result.sha256}" }\``]);
    writeOutputs({ tag: result.tag, url: result.url, sha256: result.sha256 });
  } else if (command === 'publish') {
    const opts = parseArgs(rest, ['hash', 'download-dir']);
    const result = publishRules({ repo, hash: (opts.hash || '').trim(), downloadDir: opts['download-dir'] });
    writeSummary([`Rules archive for ${result.tag}: \`rules { http_archive url="${result.url}" sha256="${result.sha256}" }\``]);
    writeOutputs({ tag: result.tag, url: result.url, sha256: result.sha256 });
  } else {
    throw new Error('usage: sindri-rules.mjs plan | upload | publish [options]');
  }
}

const isMain = process.argv[1] && import.meta.url === `file://${path.resolve(process.argv[1]).split(path.sep).join('/')}`;

if (isMain) {
  try {
    main(process.argv.slice(2));
  } catch (error) {
    console.error(`sindri-rules: ${error.message}`);
    process.exit(1);
  }
}
