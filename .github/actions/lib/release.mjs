import { spawnSync } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';

export function run(cmd, args, opts = {}) {
  const res = spawnSync(cmd, args, {
    cwd: opts.cwd,
    env: opts.env || process.env,
    encoding: 'utf8',
    maxBuffer: 64 * 1024 * 1024,
    stdio: opts.capture ? ['ignore', 'pipe', 'pipe'] : 'inherit',
  });
  if (res.error) {
    throw new Error(`${cmd} failed to start: ${res.error.message}`);
  }
  if (res.status !== 0) {
    const detail = (res.stderr || '').trim() || (res.stdout || '').trim() || `exit status ${res.status}`;
    throw new Error(`"${cmd} ${args.join(' ')}" failed: ${detail}`);
  }
  return opts.capture ? res.stdout : '';
}

export function readJsonFile(root, name) {
  const file = path.join(root, name);
  let raw;
  try {
    raw = fs.readFileSync(file, 'utf8');
  } catch (error) {
    throw new Error(`cannot read ${name}: ${error.message}`);
  }
  try {
    return JSON.parse(raw);
  } catch (error) {
    throw new Error(`${name} is not valid JSON: ${error.message}`);
  }
}

export function readConfig(root) {
  return readJsonFile(root, 'release-please-config.json');
}

export function readManifest(root) {
  return readJsonFile(root, '.release-please-manifest.json');
}

export const STABLE_VERSION_RE = /^[0-9]+\.[0-9]+\.[0-9]+$/;

export function tagFor(component, version) {
  return `${component}-v${version}`;
}

export function sindriQuery(selectors, { root = process.cwd() } = {}) {
  const raw = run('./sindri', ['query', '--output=graph', '--allow-empty', ...selectors], { cwd: root, capture: true });
  if (raw.trim() === '') return { roots: [], targets: [] };
  try {
    return JSON.parse(raw);
  } catch (error) {
    throw new Error(`sindri query ${selectors.join(' ')} printed invalid JSON: ${error.message}`);
  }
}

export function releaseAssets(graph) {
  const roots = new Set(graph.roots || []);
  return (graph.targets || [])
    .filter((target) => roots.has(target.label) && target.rule === 'release_asset')
    .map((target) => {
      const project = target.attrs && target.attrs.asset_name;
      if (typeof project !== 'string' || !/^[a-z0-9][a-z0-9_-]*$/.test(project)) {
        throw new Error(`${target.label}: release_asset has no usable asset_name (${JSON.stringify(project)})`);
      }
      return { label: target.label, package: target.package, project };
    });
}

export function bindTagToHead(tag, gitRun) {
  let tagCommit;
  try {
    tagCommit = gitRun(['rev-parse', '-q', '--verify', `${tag}^{commit}`]).trim();
  } catch (error) {
    throw new Error(`release tag ${tag} does not exist; release-please must create it before native assets are attached (${error.message})`);
  }
  const head = gitRun(['rev-parse', 'HEAD']).trim();
  if (tagCommit !== head) {
    throw new Error(`release tag ${tag} points at ${tagCommit} but this checkout is ${head}; refusing to attach assets to a mismatched release`);
  }
}

export const NATIVE_PLATFORMS = ['linux-x64', 'linux-arm64', 'darwin-arm64'];

export function expectedAssets(project) {
  if (typeof project !== 'string' || !/^[a-z0-9][a-z0-9_-]*$/.test(project)) {
    throw new Error(`unsupported native project: ${JSON.stringify(project)}`);
  }
  return NATIVE_PLATFORMS.map((platform) => `${project}-${platform}`);
}

export function sha256Hex(file) {
  return crypto.createHash('sha256').update(fs.readFileSync(file)).digest('hex');
}

export function collectAssets(dir, project) {
  return collectDigests(dir, project).map(({ name }) => name);
}

export function collectDigests(dir, project) {
  const verified = [];
  for (const name of expectedAssets(project)) {
    const file = path.join(dir, name);
    let stat;
    try {
      stat = fs.statSync(file);
    } catch (error) {
      throw new Error(`native asset ${name} is missing (${error.message})`);
    }
    if (!stat.isFile() || stat.size === 0) {
      throw new Error(`native asset ${name} is not a non-empty file`);
    }
    const sidecar = path.join(dir, `${name}.sha256`);
    let expectedDigest;
    try {
      expectedDigest = fs.readFileSync(sidecar, 'utf8').trim().split(/\s+/)[0];
    } catch (error) {
      throw new Error(`checksum file missing for ${name} (${error.message})`);
    }
    if (!/^[0-9a-f]{64}$/i.test(expectedDigest)) {
      throw new Error(`malformed checksum in ${name}.sha256`);
    }
    const digest = sha256Hex(file);
    if (expectedDigest.toLowerCase() !== digest) {
      throw new Error(`checksum mismatch for ${name}`);
    }
    verified.push({ name, sha256: digest });
  }
  return verified;
}

export function attachNative({ tag, version, assetsDir, project, clobber = false, gh = (args) => run('gh', args, { capture: true }) }) {
  const names = expectedAssets(project);
  if (!/^[A-Za-z0-9._-]+-v[0-9]+\.[0-9]+\.[0-9]+$/.test(tag)) {
    throw new Error(`unsafe release tag: ${JSON.stringify(tag)}`);
  }
  if (!version || !tag.endsWith(`-v${version}`)) {
    throw new Error(`release tag ${tag} does not match version ${JSON.stringify(version)}`);
  }
  const verified = collectAssets(assetsDir, project);
  gh(['release', 'view', tag, '--json', 'tagName']);
  const files = [];
  for (const name of names) {
    files.push(path.join(assetsDir, name), path.join(assetsDir, `${name}.sha256`));
  }
  gh(['release', 'upload', tag, ...files, ...(clobber ? ['--clobber'] : [])]);
  const listingRaw = gh(['release', 'view', tag, '--json', 'assets', '--jq', '[.assets[].name]']);
  let listing;
  try {
    listing = JSON.parse(listingRaw);
  } catch (error) {
    throw new Error(`cannot parse release asset listing for ${tag}: ${error.message}`);
  }
  for (const name of names) {
    if (!listing.includes(name)) {
      throw new Error(`asset ${name} not found on release ${tag} after upload`);
    }
  }
  return { tag, version, assets: verified };
}
