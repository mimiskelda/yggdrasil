#!/usr/bin/env bun
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';

export const KEY_VERSION = 1;

export const PACKAGES = ['libs/zig/plugin-typescript', 'libs/zig/plugin-rust', 'libs/zig/kdl'];

export const EXTRA_KEY_FILES = [
  'apps/sindri/src/cas/action_cache.zig',
  'apps/sindri/src/cas/merkle.zig',
  'apps/sindri/src/engine/toolchains.zig',
  'apps/sindri/src/ir/action_key.zig',
  'libs/zig/build-rules/genrule.zig',
  'libs/zig/build-rules/zig_library.zig',
];

export const EXTRA_KEY_DIRS = ['libs/zig/sindri-rule/src'];

const PACKAGE_FILES = ['BUILD.kdl', 'build.zig', 'build.zig.zon'];

export function keyFiles(listDir, packages = PACKAGES, extra = EXTRA_KEY_FILES, extraDirs = EXTRA_KEY_DIRS) {
  const files = new Set(extra);
  for (const dir of extraDirs) for (const rel of listDir(dir)) files.add(rel);
  for (const pkg of packages) {
    for (const name of PACKAGE_FILES) files.add(path.posix.join(pkg, name));
    for (const rel of listDir(path.posix.join(pkg, 'src'))) files.add(rel);
  }
  return [...files].sort();
}

export function cacheKey({ platform, zigVersion, files }) {
  if (typeof platform !== 'string' || !/^[a-z0-9-]+$/.test(platform)) {
    throw new Error(`platform must be a lowercase word, got ${JSON.stringify(platform)}`);
  }
  if (typeof zigVersion !== 'string' || zigVersion === '') throw new Error('zigVersion is required');
  const hash = crypto.createHash('sha256');
  hash.update(`sync-cache ${KEY_VERSION}\nzig ${zigVersion}\n`);
  for (const rel of Object.keys(files).sort()) {
    const content = files[rel];
    const digest = content === null ? 'missing' : crypto.createHash('sha256').update(content).digest('hex');
    hash.update(`${rel} ${digest}\n`);
  }
  return `sindri-sync-v${KEY_VERSION}-${platform}-${hash.digest('hex').slice(0, 32)}`;
}

export function zigPin(miseToml) {
  const match = /^zig\s*=\s*"([^"]+)"/m.exec(String(miseToml));
  if (!match) throw new Error('mise.toml pins no zig version');
  return match[1];
}

export function blobsToKeep(blobNames, workspaceKdl) {
  const archives = new Set([...String(workspaceKdl).matchAll(/sha256="([0-9a-f]{64})"/g)].map((match) => match[1]));
  return blobNames.filter((name) => !archives.has(name)).sort();
}

function listFiles(root, rel) {
  const dir = path.join(root, ...rel.split('/'));
  if (!fs.existsSync(dir)) return [];
  return fs
    .readdirSync(dir, { recursive: true, withFileTypes: true })
    .filter((entry) => entry.isFile())
    .map((entry) => path.relative(root, path.join(entry.parentPath, entry.name)).split(path.sep).join('/'));
}

function readOrNull(root, rel) {
  try {
    return fs.readFileSync(path.join(root, ...rel.split('/')), 'utf8');
  } catch (error) {
    if (error.code === 'ENOENT') return null;
    throw error;
  }
}

function parseArgs(argv) {
  const opts = {};
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    const value = argv[++i];
    if (value === undefined) throw new Error(`${arg} needs a value`);
    if (arg === '--platform') opts.platform = value;
    else if (arg === '--disk') opts.disk = value;
    else throw new Error(`unknown option: ${arg}`);
  }
  return opts;
}

export function main(argv, root = process.cwd()) {
  const [command, ...rest] = argv;
  const opts = parseArgs(rest);
  if (command === 'key') {
    const files = Object.fromEntries(keyFiles((rel) => listFiles(root, rel)).map((rel) => [rel, readOrNull(root, rel)]));
    const key = cacheKey({ platform: opts.platform, zigVersion: zigPin(readOrNull(root, 'mise.toml')), files });
    console.log(`sync-cache: key ${key} from ${Object.keys(files).length} files`);
    if (process.env.GITHUB_OUTPUT) fs.appendFileSync(process.env.GITHUB_OUTPUT, `key=${key}\n`);
    else console.log(`key=${key}`);
  } else if (command === 'save') {
    if (!opts.disk) throw new Error('save needs --disk');
    const cas = path.join(root, '.sindri', 'cas');
    const target = path.join(opts.disk, 'cas');
    fs.cpSync(path.join(cas, 'ac'), path.join(target, 'ac'), { recursive: true, preserveTimestamps: true });
    const blobs = fs.readdirSync(path.join(cas, 'blobs'));
    const kept = blobsToKeep(blobs, readOrNull(root, 'WORKSPACE.kdl'));
    fs.mkdirSync(path.join(target, 'blobs'), { recursive: true });
    for (const name of kept) fs.copyFileSync(path.join(cas, 'blobs', name), path.join(target, 'blobs', name));
    console.log(`sync-cache: saved ${fs.readdirSync(path.join(cas, 'ac')).length} action results and ${kept.length} of ${blobs.length} blobs`);
  } else {
    throw new Error('usage: sync-cache.mjs key --platform <os>-<arch> | save --disk <dir>');
  }
}

const isMain = process.argv[1] && import.meta.url === `file://${path.resolve(process.argv[1]).split(path.sep).join('/')}`;

if (isMain) {
  try {
    main(process.argv.slice(2));
  } catch (error) {
    console.error(`sync-cache: ${error.message}`);
    process.exit(1);
  }
}
