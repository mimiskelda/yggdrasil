#!/usr/bin/env bun
import fs from 'node:fs';
import path from 'node:path';
import { STABLE_VERSION_RE, bindTagToHead, readConfig, readManifest, run, sha256Hex, tagFor } from '../lib/release.mjs';
import { parseSidecar } from '../sindri-prebuilt/sindri-prebuilt.mjs';

export const RESOLVER_PREFIX = 'libs/zig/sync-';
export const REPO_RE = /^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/;
const WASM_MAGIC = Buffer.from([0x00, 0x61, 0x73, 0x6d]);

export const label = (resolver) => `//${resolver.path}:wasm`;
export const builtPath = (outDir, resolver) => path.join(outDir, resolver.path, resolver.asset);
export const assetUrl = (repo, tag, asset) => `https://github.com/${repo}/releases/download/${tag}/${asset}`;

function repoGh(gh, repo) {
  if (!REPO_RE.test(repo || '')) throw new Error(`unsafe repository: ${JSON.stringify(repo)}`);
  return (args) => gh([...args, '--repo', repo]);
}

const defaultGh = (args) => run('gh', args, { capture: true });
const defaultGit = (root) => (args) => run('git', args, { cwd: root, capture: true });

export function resolversFrom(config) {
  return Object.entries(config?.packages || {})
    .filter(([pkgPath]) => pkgPath.startsWith(RESOLVER_PREFIX))
    .map(([pkgPath, settings]) => {
      const name = path.posix.basename(pkgPath);
      if (pkgPath !== `libs/zig/${name}` || !/^sync-[a-z0-9-]+$/.test(name) || settings?.component !== name) {
        throw new Error(`${pkgPath}: a resolver package must be libs/zig/sync-<language> with component sync-<language>`);
      }
      return { path: pkgPath, asset: `${name}.wasm` };
    })
    .toSorted((a, b) => a.path.localeCompare(b.path));
}

export const resolvers = (root = process.cwd()) => resolversFrom(readConfig(root));

export function releasedResolvers(pathsReleased, all) {
  const released = new Set(pathsReleased || []);
  return all.filter((r) => released.has(r.path));
}

function readModule(file, what) {
  const stat = fs.statSync(file, { throwIfNoEntry: false });
  if (!stat?.isFile() || stat.size === 0) throw new Error(`${what} ${file} is missing or empty`);
  const bytes = fs.readFileSync(file);
  if (!bytes.subarray(0, 4).equals(WASM_MAGIC)) throw new Error(`${what} ${file} is not a WebAssembly module`);
  return bytes;
}

export function stageModule({ resolver, builtDir, checkDir, assetsDir }) {
  const built = readModule(builtPath(builtDir, resolver), 'built module');
  const rebuilt = readModule(builtPath(checkDir, resolver), 'rebuilt module');
  if (!built.equals(rebuilt)) {
    throw new Error(`${label(resolver)} is not reproducible: two builds from fresh stores differ, so its sha256 would mean nothing`);
  }
  fs.mkdirSync(assetsDir, { recursive: true });
  const file = path.join(assetsDir, resolver.asset);
  fs.writeFileSync(file, built);
  const sha256 = sha256Hex(file);
  fs.writeFileSync(`${file}.sha256`, `${sha256}  ${resolver.asset}\n`);
  return { file, sidecar: `${file}.sha256`, sha256 };
}

function listAssets(rgh, tag) {
  return JSON.parse(rgh(['release', 'view', tag, '--json', 'assets', '--jq', '[.assets[].name]']));
}

function publishedSha256(rgh, tag, resolver, downloadDir) {
  const dir = path.join(downloadDir, tag);
  fs.mkdirSync(dir, { recursive: true });
  rgh(['release', 'download', tag, '--dir', dir, '--pattern', resolver.asset, '--clobber']);
  return sha256Hex(path.join(dir, resolver.asset));
}

function sidecarMatches(rgh, tag, resolver, downloadDir, sha256) {
  if (!new Set(listAssets(rgh, tag)).has(`${resolver.asset}.sha256`)) return false;
  const dir = path.join(downloadDir, tag);
  rgh(['release', 'download', tag, '--dir', dir, '--pattern', `${resolver.asset}.sha256`, '--clobber']);
  try {
    return parseSidecar(fs.readFileSync(path.join(dir, `${resolver.asset}.sha256`), 'utf8'), resolver.asset) === sha256;
  } catch {
    return false;
  }
}

export function publishResolver({ repo, resolver, staged, downloadDir, root = process.cwd(), gh = defaultGh, git = defaultGit(root) }) {
  const settings = (readConfig(root).packages || {})[resolver.path] || {};
  const version = readManifest(root)[resolver.path];
  if (typeof settings.component !== 'string' || !STABLE_VERSION_RE.test(version || '')) {
    throw new Error(`${resolver.path}: no released component and stable version to publish`);
  }
  const tag = tagFor(settings.component, version);
  bindTagToHead(tag, git);
  const rgh = repoGh(gh, repo);
  const url = assetUrl(repo, tag, resolver.asset);
  const before = new Set(listAssets(rgh, tag));
  if (before.has(resolver.asset)) {
    const existing = publishedSha256(rgh, tag, resolver, downloadDir);
    if (existing !== staged.sha256) {
      throw new Error(
        `${tag} already carries ${resolver.asset} with sha256 ${existing}, but this build is ${staged.sha256}; refusing to replace a published module`,
      );
    }
    if (!sidecarMatches(rgh, tag, resolver, downloadDir, staged.sha256)) rgh(['release', 'upload', tag, staged.sidecar, '--clobber']);
    return { tag, url, sha256: staged.sha256, uploaded: false };
  }
  rgh(['release', 'upload', tag, staged.file, staged.sidecar, '--clobber']);
  const after = new Set(listAssets(rgh, tag));
  for (const name of [resolver.asset, `${resolver.asset}.sha256`]) {
    if (!after.has(name)) throw new Error(`${tag} lacks ${name} after upload`);
  }
  return { tag, url, sha256: staged.sha256, uploaded: true };
}

export function publishResolvers({
  repo,
  pathsReleased,
  builtDir,
  checkDir,
  assetsDir,
  downloadDir,
  root = process.cwd(),
  gh = defaultGh,
  git = defaultGit(root),
}) {
  return releasedResolvers(pathsReleased, resolvers(root)).map((resolver) => {
    const staged = stageModule({ resolver, builtDir, checkDir, assetsDir });
    return { resolver, ...publishResolver({ repo, resolver, staged, downloadDir, root, gh, git }) };
  });
}

export function pinLine(name, { url, sha256 }) {
  return `resolver "${name}" url="${url}" sha256="${sha256}"`;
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

function writeSummary(lines) {
  if (process.env.GITHUB_STEP_SUMMARY) fs.appendFileSync(process.env.GITHUB_STEP_SUMMARY, `${lines.join('\n')}\n`);
}

export function main(argv, env = process.env) {
  const [command, ...rest] = argv;
  if (command === 'list') {
    parseArgs(rest, []);
    const all = resolvers();
    if (all.length === 0) throw new Error('release-please-config.json names no resolver package');
    for (const resolver of all) console.log(resolver.path);
  } else if (command === 'stage') {
    const opts = parseArgs(rest, ['built-dir', 'check-dir', 'assets-dir']);
    for (const resolver of resolvers()) {
      const staged = stageModule({ resolver, builtDir: opts['built-dir'], checkDir: opts['check-dir'], assetsDir: opts['assets-dir'] });
      console.log(`sync-resolvers: ${staged.file} sha256 ${staged.sha256}`);
    }
  } else if (command === 'publish') {
    const opts = parseArgs(rest, ['paths-released', 'built-dir', 'check-dir', 'assets-dir', 'download-dir']);
    const results = publishResolvers({
      repo: env.GITHUB_REPOSITORY,
      pathsReleased: JSON.parse(opts['paths-released'] || '[]'),
      builtDir: opts['built-dir'],
      checkDir: opts['check-dir'],
      assetsDir: opts['assets-dir'],
      downloadDir: opts['download-dir'],
    });
    const lines = results.map((r) => {
      const name = r.resolver.asset.replace(/^sync-|\.wasm$/g, '');
      return `${r.tag} (${r.uploaded ? 'uploaded' : 'already published'}): \`${pinLine(name, r)}\``;
    });
    for (const line of lines) console.log(`sync-resolvers: ${line}`);
    writeSummary(lines);
  } else {
    throw new Error('usage: sync-resolvers.mjs list | stage | publish [options]');
  }
}

const isMain = process.argv[1] && import.meta.url === `file://${path.resolve(process.argv[1]).split(path.sep).join('/')}`;

if (isMain) {
  try {
    main(process.argv.slice(2));
  } catch (error) {
    console.error(`sync-resolvers: ${error.message}`);
    process.exit(1);
  }
}
