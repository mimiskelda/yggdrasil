#!/usr/bin/env bun
import fs from 'node:fs';
import path from 'node:path';
import { STABLE_VERSION_RE, bindTagToHead, readConfig, readManifest, run, sha256Hex, tagFor } from '../lib/release.mjs';
import { parseSidecar } from '../sindri-prebuilt/sindri-prebuilt.mjs';

export const PLUGIN_PREFIX = 'libs/zig/plugin-';
export const REPO_RE = /^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/;
const WASM_MAGIC = Buffer.from([0x00, 0x61, 0x73, 0x6d]);

export const label = (plugin) => `//${plugin.path}:wasm`;
export const builtPath = (outDir, plugin) => path.join(outDir, plugin.path, plugin.asset);
export const assetUrl = (repo, tag, asset) => `https://github.com/${repo}/releases/download/${tag}/${asset}`;

function repoGh(gh, repo) {
  if (!REPO_RE.test(repo || '')) throw new Error(`unsafe repository: ${JSON.stringify(repo)}`);
  return (args) => gh([...args, '--repo', repo]);
}

const defaultGh = (args) => run('gh', args, { capture: true });
const defaultGit = (root) => (args) => run('git', args, { cwd: root, capture: true });

export function pluginsFrom(config) {
  return Object.entries(config?.packages || {})
    .filter(([pkgPath]) => pkgPath.startsWith(PLUGIN_PREFIX))
    .map(([pkgPath, settings]) => {
      const name = path.posix.basename(pkgPath);
      if (pkgPath !== `libs/zig/${name}` || !/^plugin-[a-z0-9-]+$/.test(name) || settings?.component !== name) {
        throw new Error(`${pkgPath}: a plugin package must be libs/zig/plugin-<language> with component plugin-<language>`);
      }
      return { path: pkgPath, asset: `${name}.wasm` };
    })
    .toSorted((a, b) => a.path.localeCompare(b.path));
}

export const plugins = (root = process.cwd()) => pluginsFrom(readConfig(root));

export function releasedPlugins(pathsReleased, all) {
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

export function stageModule({ plugin, builtDir, checkDir, assetsDir }) {
  const built = readModule(builtPath(builtDir, plugin), 'built module');
  const rebuilt = readModule(builtPath(checkDir, plugin), 'rebuilt module');
  if (!built.equals(rebuilt)) {
    throw new Error(`${label(plugin)} is not reproducible: two builds from fresh stores differ, so its sha256 would mean nothing`);
  }
  fs.mkdirSync(assetsDir, { recursive: true });
  const file = path.join(assetsDir, plugin.asset);
  fs.writeFileSync(file, built);
  const sha256 = sha256Hex(file);
  fs.writeFileSync(`${file}.sha256`, `${sha256}  ${plugin.asset}\n`);
  return { file, sidecar: `${file}.sha256`, sha256 };
}

function listAssets(rgh, tag) {
  return JSON.parse(rgh(['release', 'view', tag, '--json', 'assets', '--jq', '[.assets[].name]']));
}

function publishedSha256(rgh, tag, plugin, downloadDir) {
  const dir = path.join(downloadDir, tag);
  fs.mkdirSync(dir, { recursive: true });
  rgh(['release', 'download', tag, '--dir', dir, '--pattern', plugin.asset, '--clobber']);
  return sha256Hex(path.join(dir, plugin.asset));
}

function sidecarMatches(rgh, tag, plugin, downloadDir, sha256) {
  if (!new Set(listAssets(rgh, tag)).has(`${plugin.asset}.sha256`)) return false;
  const dir = path.join(downloadDir, tag);
  rgh(['release', 'download', tag, '--dir', dir, '--pattern', `${plugin.asset}.sha256`, '--clobber']);
  try {
    return parseSidecar(fs.readFileSync(path.join(dir, `${plugin.asset}.sha256`), 'utf8'), plugin.asset) === sha256;
  } catch {
    return false;
  }
}

export function publishPlugin({ repo, plugin, staged, downloadDir, root = process.cwd(), gh = defaultGh, git = defaultGit(root) }) {
  const settings = (readConfig(root).packages || {})[plugin.path] || {};
  const version = readManifest(root)[plugin.path];
  if (typeof settings.component !== 'string' || !STABLE_VERSION_RE.test(version || '')) {
    throw new Error(`${plugin.path}: no released component and stable version to publish`);
  }
  const tag = tagFor(settings.component, version);
  bindTagToHead(tag, git);
  const rgh = repoGh(gh, repo);
  const url = assetUrl(repo, tag, plugin.asset);
  const before = new Set(listAssets(rgh, tag));
  if (before.has(plugin.asset)) {
    const existing = publishedSha256(rgh, tag, plugin, downloadDir);
    if (existing !== staged.sha256) {
      throw new Error(
        `${tag} already carries ${plugin.asset} with sha256 ${existing}, but this build is ${staged.sha256}; refusing to replace a published module`,
      );
    }
    if (!sidecarMatches(rgh, tag, plugin, downloadDir, staged.sha256)) rgh(['release', 'upload', tag, staged.sidecar, '--clobber']);
    return { tag, url, sha256: staged.sha256, uploaded: false };
  }
  rgh(['release', 'upload', tag, staged.file, staged.sidecar, '--clobber']);
  const after = new Set(listAssets(rgh, tag));
  for (const name of [plugin.asset, `${plugin.asset}.sha256`]) {
    if (!after.has(name)) throw new Error(`${tag} lacks ${name} after upload`);
  }
  return { tag, url, sha256: staged.sha256, uploaded: true };
}

export function publishPlugins({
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
  return releasedPlugins(pathsReleased, plugins(root)).map((plugin) => {
    const staged = stageModule({ plugin, builtDir, checkDir, assetsDir });
    return { plugin, ...publishPlugin({ repo, plugin, staged, downloadDir, root, gh, git }) };
  });
}

export function planPlugins({ repo, all = false, root = process.cwd(), gh = defaultGh, git = defaultGit(root) }) {
  const config = readConfig(root);
  const manifest = readManifest(root);
  const rgh = repoGh(gh, repo);
  const pending = [];
  for (const plugin of plugins(root)) {
    const version = manifest[plugin.path];
    if (!STABLE_VERSION_RE.test(version || '')) continue;
    const tag = tagFor(config.packages[plugin.path].component, version);
    let sha;
    try {
      sha = git(['rev-parse', '-q', '--verify', `${tag}^{commit}`]).trim();
    } catch (error) {
      throw new Error(`release tag ${tag} for ${plugin.path} ${version} does not exist (${error.message})`);
    }
    const assets = new Set(listAssets(rgh, tag));
    const missing = [plugin.asset, `${plugin.asset}.sha256`].filter((name) => !assets.has(name));
    if (all || missing.length > 0) pending.push({ path: plugin.path, tag, sha, missing });
  }
  const groups = new Map();
  for (const release of pending) {
    if (!groups.has(release.sha)) groups.set(release.sha, { sha: release.sha, paths: [] });
    groups.get(release.sha).paths.push(release.path);
  }
  return { pending, groups: [...groups.values()] };
}

export function pinLine(name, { url, sha256 }) {
  return `plugin "${name}" url="${url}" sha256="${sha256}"`;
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
  const lines = Object.entries(values)
    .map(([key, value]) => `${key}=${value}\n`)
    .join('');
  if (process.env.GITHUB_OUTPUT) fs.appendFileSync(process.env.GITHUB_OUTPUT, lines);
}

function writeSummary(lines) {
  if (process.env.GITHUB_STEP_SUMMARY) fs.appendFileSync(process.env.GITHUB_STEP_SUMMARY, `${lines.join('\n')}\n`);
}

export function main(argv, env = process.env) {
  const [command, ...rest] = argv;
  if (command === 'list') {
    parseArgs(rest, []);
    const all = plugins();
    if (all.length === 0) throw new Error('release-please-config.json names no plugin package');
    for (const plugin of all) console.log(plugin.path);
  } else if (command === 'stage') {
    const opts = parseArgs(rest, ['built-dir', 'check-dir', 'assets-dir']);
    for (const plugin of plugins()) {
      const staged = stageModule({ plugin, builtDir: opts['built-dir'], checkDir: opts['check-dir'], assetsDir: opts['assets-dir'] });
      console.log(`plugins: ${staged.file} sha256 ${staged.sha256}`);
    }
  } else if (command === 'plan' || command === 'check') {
    const opts = parseArgs(rest, command === 'plan' ? ['all'] : []);
    const plan = planPlugins({ repo: env.GITHUB_REPOSITORY, all: opts.all === 'true' });
    const lines = plan.pending.map((r) =>
      r.missing.length > 0 ? `${r.tag} at ${r.sha} lacks ${r.missing.join(' and ')}` : `${r.tag} at ${r.sha} is rebuilt to check its module`,
    );
    for (const line of lines) console.log(`plugins: ${line}`);
    if (command === 'plan') {
      if (lines.length === 0) console.log('plugins: every plugin release at its manifest version carries its module');
      writeOutputs({ groups: JSON.stringify(plan.groups) });
    } else if (lines.length > 0) {
      writeSummary(lines);
      throw new Error(`${lines.length} plugin release(s) lack their module; the next release pipeline run publishes them (CONTRIBUTING.md, Releases)`);
    } else {
      console.log('plugins: every plugin release at its manifest version carries its module');
    }
  } else if (command === 'publish') {
    const opts = parseArgs(rest, ['paths-released', 'built-dir', 'check-dir', 'assets-dir', 'download-dir']);
    const results = publishPlugins({
      repo: env.GITHUB_REPOSITORY,
      pathsReleased: JSON.parse(opts['paths-released'] || '[]'),
      builtDir: opts['built-dir'],
      checkDir: opts['check-dir'],
      assetsDir: opts['assets-dir'],
      downloadDir: opts['download-dir'],
    });
    const lines = results.map((r) => {
      const name = r.plugin.asset.replace(/^plugin-|\.wasm$/g, '');
      return `${r.tag} (${r.uploaded ? 'uploaded' : 'already published'}): \`${pinLine(name, r)}\``;
    });
    for (const line of lines) console.log(`plugins: ${line}`);
    writeSummary(lines);
  } else {
    throw new Error('usage: plugins.mjs list | plan | check | stage | publish [options]');
  }
}

const isMain = process.argv[1] && import.meta.url === `file://${path.resolve(process.argv[1]).split(path.sep).join('/')}`;

if (isMain) {
  try {
    main(process.argv.slice(2));
  } catch (error) {
    console.error(`plugins: ${error.message}`);
    process.exit(1);
  }
}
