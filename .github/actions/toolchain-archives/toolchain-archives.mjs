#!/usr/bin/env bun
import fs from 'node:fs';
import path from 'node:path';

export const KEY_VERSION = 1;

const RUNNER_OS = { Linux: 'linux', macOS: 'macos' };
const RUNNER_ARCH = { X64: 'x86_64', ARM64: 'aarch64' };

export function platformOf(runnerOs, runnerArch) {
  const os = RUNNER_OS[runnerOs];
  const arch = RUNNER_ARCH[runnerArch];
  if (!os || !arch) throw new Error(`no toolchain platform for runner ${runnerOs}/${runnerArch}`);
  return { os, arch };
}

function toolchainBlock(workspaceKdl, name) {
  const lines = String(workspaceKdl).split('\n');
  const start = lines.findIndex((line) => new RegExp(`^toolchain\\s+"${name}"\\s`).test(line));
  if (start < 0) throw new Error(`WORKSPACE.kdl declares no toolchain "${name}"`);
  const end = lines.findIndex((line, i) => i > start && line.startsWith('}'));
  return lines.slice(start, end < 0 ? lines.length : end);
}

function attr(line, key) {
  return new RegExp(`\\s${key}="([^"]*)"`).exec(line)?.[1];
}

export function archiveSha256(workspaceKdl, name, { os, arch }) {
  const matches = toolchainBlock(workspaceKdl, name)
    .map((line) => line.trim())
    .filter((line) => line.startsWith('platform ') && attr(line, 'os') === os && attr(line, 'arch') === arch);
  if (matches.length !== 1 || !attr(matches[0], 'url')) {
    throw new Error(`toolchain "${name}" has no single url= archive for ${os}/${arch}`);
  }
  const sha256 = attr(matches[0], 'sha256');
  if (!/^[0-9a-f]{64}$/.test(sha256 ?? '')) throw new Error(`toolchain "${name}" has no valid sha256 for ${os}/${arch}`);
  return sha256;
}

export function plan(workspaceKdl, names, platform) {
  if (names.length === 0) throw new Error('name at least one toolchain');
  const shas = names.map((name) => archiveSha256(workspaceKdl, name, platform));
  return {
    key: `sindri-toolchain-archives-v${KEY_VERSION}-${platform.os}-${platform.arch}-${names.join('-')}-${shas.map((s) => s.slice(0, 16)).join('-')}`,
    paths: shas.map((sha) => `.sindri/cas/blobs/${sha}`),
  };
}

export function main(argv, env, cwd) {
  const [command, ...names] = argv;
  if (command !== 'plan') throw new Error('usage: toolchain-archives.mjs plan <toolchain>...');
  const platform = platformOf(env.RUNNER_OS, env.RUNNER_ARCH);
  const { key, paths } = plan(fs.readFileSync(path.join(cwd, 'WORKSPACE.kdl'), 'utf8'), names, platform);
  return [`key=${key}`, 'paths<<EOF', ...paths, 'EOF'];
}

if (import.meta.main) {
  const lines = main(process.argv.slice(2), process.env, process.cwd());
  fs.appendFileSync(process.env.GITHUB_OUTPUT, `${lines.join('\n')}\n`);
}
