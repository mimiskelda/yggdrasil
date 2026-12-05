#!/usr/bin/env bun
import fs from 'node:fs';
import path from 'node:path';
import { releaseAssets, run, sindriQuery } from '../lib/release.mjs';

export const DEFAULT_PROJECT = 'sindri';
export const OUTPUT_DIR_REL = path.posix.join('dist', 'release-assets');

export const SINDRI_OS = { linux: 'linux', darwin: 'macos' };
export const SINDRI_ARCH = { x64: 'x86_64', arm64: 'aarch64' };

export const RELEASE_ASSET_SELECTORS = ['--kind', 'release_asset'];

export function validateProjectName(project) {
  if (typeof project !== 'string' || !/^[a-z0-9][a-z0-9_-]*$/.test(project)) {
    throw new Error(`unsupported native project: ${JSON.stringify(project)}`);
  }
  return project;
}

export function resolveProject(project, query) {
  validateProjectName(project);
  const assets = releaseAssets(query(RELEASE_ASSET_SELECTORS)).filter((asset) => asset.project === project);
  if (assets.length !== 1) {
    const found = assets.length === 0 ? 'none' : assets.map((asset) => asset.label).join(', ');
    throw new Error(
      `unsupported native project ${JSON.stringify(project)}: expected exactly one release_asset target with asset_name ${JSON.stringify(project)}, found ${found}`,
    );
  }
  return assets[0];
}

export function assetBaseName(os, arch, assetName) {
  if (!Object.hasOwn(SINDRI_OS, os)) {
    throw new Error(`unsupported asset os: ${JSON.stringify(os)}`);
  }
  if (!Object.hasOwn(SINDRI_ARCH, arch)) {
    throw new Error(`unsupported asset arch: ${JSON.stringify(arch)}`);
  }
  return `${assetName}-${os}-${arch}`;
}

export function readSourceVersion(root, packageJson) {
  try {
    const pkg = JSON.parse(fs.readFileSync(path.join(root, packageJson), 'utf8'));
    return typeof pkg.version === 'string' ? pkg.version : '';
  } catch {
    return '';
  }
}

export function buildAsset({
  os,
  arch,
  mode,
  expectedVersion,
  assetDir,
  project = DEFAULT_PROJECT,
  root = process.cwd(),
  query = (selectors) => sindriQuery(selectors, { root }),
  sindri = (args) => run('./sindri', args, { cwd: root }),
  log = (line) => console.log(line),
  now = () => performance.now(),
}) {
  let started = now();
  const asset = resolveProject(project, query);
  log(`native-build: resolved ${asset.label} in ${((now() - started) / 1000).toFixed(1)} s`);
  const buildSpec = asset.label;
  const base = assetBaseName(os, arch, asset.project);
  const packageJsonRel = path.posix.join(asset.package, 'package.json');
  const packageJson = fs.existsSync(path.join(root, ...packageJsonRel.split('/'))) ? packageJsonRel : null;
  if (mode !== 'check' && mode !== 'release') {
    throw new Error(`mode must be 'check' or 'release', got ${JSON.stringify(mode)}`);
  }
  if (mode === 'release' && !expectedVersion) {
    throw new Error('--expected-version is required in release mode');
  }
  let version = expectedVersion || '';
  if (packageJson) {
    version = readSourceVersion(root, packageJson);
    if (!version) throw new Error(`missing source package version in ${packageJson}`);
    if (expectedVersion && expectedVersion !== version) {
      throw new Error(
        `${packageJson} has version ${JSON.stringify(version)}, expected ${JSON.stringify(expectedVersion)}; refusing to ship an ambiguous native version`,
      );
    }
  }
  started = now();
  sindri(['run', '--os', SINDRI_OS[os], '--arch', SINDRI_ARCH[arch], buildSpec]);
  log(`native-build: ran ${buildSpec} in ${((now() - started) / 1000).toFixed(1)} s`);
  const staged = path.join(root, ...OUTPUT_DIR_REL.split('/'));
  for (const name of [base, `${base}.sha256`]) {
    if (!fs.statSync(path.join(staged, name), { throwIfNoEntry: false })?.isFile()) {
      throw new Error(`${buildSpec} did not produce ${OUTPUT_DIR_REL}/${name}; the release asset contract is broken`);
    }
  }
  let assetPath = path.join(staged, base);
  if (assetDir) {
    fs.mkdirSync(assetDir, { recursive: true });
    for (const name of [base, `${base}.sha256`]) {
      fs.copyFileSync(path.join(staged, name), path.join(assetDir, name));
    }
    assetPath = path.join(assetDir, base);
    fs.chmodSync(assetPath, 0o755);
  }
  return { assetName: base, assetPath, version, buildSpec };
}

export function main(argv) {
  const opts = { os: null, arch: null, mode: 'check', expectedVersion: '', assetDir: null, project: DEFAULT_PROJECT };
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    const value = argv[++i];
    if (arg === '--os') opts.os = value;
    else if (arg === '--arch') opts.arch = value;
    else if (arg === '--mode') opts.mode = value;
    else if (arg === '--expected-version') opts.expectedVersion = value;
    else if (arg === '--asset-dir') opts.assetDir = value;
    else if (arg === '--project') opts.project = value || DEFAULT_PROJECT;
    else throw new Error(`unknown option: ${arg}`);
  }
  if (!opts.os || !opts.arch) {
    throw new Error('--os and --arch are required');
  }
  const { buildSpec, ...result } = buildAsset(opts);
  const lines = `asset-name=${result.assetName}\nasset-path=${result.assetPath}\nversion=${result.version}\n`;
  if (process.env.GITHUB_OUTPUT) fs.appendFileSync(process.env.GITHUB_OUTPUT, lines);
  else process.stdout.write(lines);
  console.log(`native-build: ${buildSpec} staged ${result.assetName} (version ${JSON.stringify(result.version)})`);
}

const isMain = process.argv[1] && import.meta.url === `file://${path.resolve(process.argv[1]).split(path.sep).join('/')}`;

if (isMain) {
  try {
    main(process.argv.slice(2));
  } catch (error) {
    console.error(`native-build: ${error.message}`);
    process.exit(1);
  }
}
