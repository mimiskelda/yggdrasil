import { readFileSync } from 'node:fs';
import { join } from 'node:path';

export interface PlatformPin {
  url: string;
  sha256: string;
}

export interface ToolchainPin {
  version: string;
  platforms: Map<string, PlatformPin>;
}

export type Pins = Map<string, ToolchainPin>;

export const TOOLCHAINS = ['bun', 'zig', 'roc', 'buf', 'rust', 'opentofu'] as const;

const MISE_TOOLS: Record<string, string> = {
  bun: 'http:bun',
  zig: 'zig',
  roc: 'github:roc-lang/roc',
  buf: 'buf',
  rust: 'rust',
  opentofu: 'opentofu',
};

const MISE_PLATFORMS: Record<string, string> = {
  'macos-arm64': 'macos/aarch64',
  'macos-x64': 'macos/x86_64',
  'linux-arm64': 'linux/aarch64',
  'linux-x64': 'linux/x86_64',
};

const unquote = (key: string): string => key.replace(/^"(.*)"$/, '$1');

function stringField(text: string, key: string): string | undefined {
  return new RegExp(`(?:^|[\\s{,])${key}\\s*=\\s*"([^"]*)"`).exec(text)?.[1];
}

function pin(pins: Pins, name: string): ToolchainPin {
  let entry = pins.get(name);
  if (!entry) {
    entry = { version: '', platforms: new Map() };
    pins.set(name, entry);
  }
  return entry;
}

export function parseMiseToml(text: string): Pins {
  const byTool = new Map(Object.entries(MISE_TOOLS).map(([name, tool]) => [tool, name]));
  const pins: Pins = new Map();
  let section = '';
  for (const raw of text.split('\n')) {
    const line = raw.trim();
    if (line === '' || line.startsWith('#')) continue;
    const header = /^\[(.+)\]$/.exec(line);
    if (header) {
      section = header[1]!;
      continue;
    }
    const kv = /^("[^"]+"|[\w.-]+)\s*=\s*(.+)$/.exec(line);
    if (!kv) continue;
    const key = unquote(kv[1]!);
    const value = kv[2]!;
    if (section === 'tools') {
      const name = byTool.get(key);
      const version = /^"([^"]*)"/.exec(value)?.[1] ?? (value.startsWith('{') ? stringField(value, 'version') : undefined);
      if (name && version !== undefined) pin(pins, name).version = version;
      continue;
    }
    const tool = /^tools\.("[^"]+"|[\w-]+)(\.platforms)?$/.exec(section);
    const name = tool ? byTool.get(unquote(tool[1]!)) : undefined;
    if (!tool || !name) continue;
    if (!tool[2]) {
      if (key === 'version') pin(pins, name).version = /^"([^"]*)"/.exec(value)?.[1] ?? '';
      continue;
    }
    const platform = MISE_PLATFORMS[key] ?? key;
    const url = stringField(value, 'url') ?? '';
    const sha256 = (stringField(value, 'checksum') ?? '').replace(/^sha256:/, '');
    pin(pins, name).platforms.set(platform, { url, sha256 });
  }
  return pins;
}

export function parseWorkspaceKdl(text: string): Pins {
  const pins: Pins = new Map();
  let current: ToolchainPin | undefined;
  let depth = 0;
  for (const raw of text.split('\n')) {
    const line = raw.trim();
    if (line.startsWith('//')) continue;
    const toolchain = /^toolchain\s+"([^"]+)"(.*)$/.exec(line);
    const opened = depth;
    depth += (line.match(/{/g)?.length ?? 0) - (line.match(/}/g)?.length ?? 0);
    if (toolchain) {
      current = pin(pins, toolchain[1]!);
      current.version = stringField(toolchain[2]!, 'version') ?? '';
      continue;
    }
    if (depth <= 0) {
      current = undefined;
      continue;
    }
    if (!current || opened !== 1 || !/^platform\s/.test(line)) continue;
    const os = stringField(line, 'os') ?? '';
    const arch = stringField(line, 'arch') ?? '';
    current.platforms.set(`${os}/${arch}`, { url: stringField(line, 'url') ?? '', sha256: stringField(line, 'sha256') ?? '' });
  }
  return pins;
}

export function comparePins(miseText: string, workspaceText: string): string[] {
  const mise = parseMiseToml(miseText);
  const workspace = parseWorkspaceKdl(workspaceText);
  const problems: string[] = [];
  for (const name of TOOLCHAINS) {
    const m = mise.get(name);
    const w = workspace.get(name);
    if (!m?.version) problems.push(`${name}: no version in mise.toml`);
    if (!w?.version) problems.push(`${name}: no toolchain "${name}" in WORKSPACE.kdl`);
    if (!m?.version || !w?.version) continue;
    if (m.version !== w.version) problems.push(`${name}: version ${m.version} in mise.toml, ${w.version} in WORKSPACE.kdl`);
    if (m.platforms.size === 0) continue;
    const platforms = [...new Set([...m.platforms.keys(), ...w.platforms.keys()])].toSorted();
    for (const platform of platforms) {
      const mp = m.platforms.get(platform);
      const wp = w.platforms.get(platform);
      if (!mp || !wp) {
        problems.push(`${name} ${platform}: only in ${mp ? 'mise.toml' : 'WORKSPACE.kdl'}`);
        continue;
      }
      if (mp.url !== wp.url) problems.push(`${name} ${platform}: url ${mp.url} in mise.toml, ${wp.url} in WORKSPACE.kdl`);
      if (mp.sha256 !== wp.sha256) problems.push(`${name} ${platform}: sha256 ${mp.sha256} in mise.toml, ${wp.sha256} in WORKSPACE.kdl`);
    }
  }
  return problems;
}

export function compareWasmtime(versionFile: string, workspaceText: string): string[] {
  const version = versionFile.trim();
  const toolchain = parseWorkspaceKdl(workspaceText).get('wasmtime');
  if (!toolchain?.version) return ['wasmtime: no toolchain "wasmtime" in WORKSPACE.kdl'];
  const problems: string[] = [];
  if (toolchain.version !== version) problems.push(`wasmtime: version ${version} in apps/sindri/wasmtime.version, ${toolchain.version} in WORKSPACE.kdl`);
  for (const [platform, { url }] of [...toolchain.platforms].toSorted(([a], [b]) => a.localeCompare(b))) {
    if (!url.includes(`/v${version}/wasmtime-v${version}-`)) problems.push(`wasmtime ${platform}: url ${url} is not release v${version}`);
  }
  return problems;
}

export function checkRepository(root: string): string[] {
  const workspace = readFileSync(join(root, 'WORKSPACE.kdl'), 'utf8');
  return [
    ...comparePins(readFileSync(join(root, 'mise.toml'), 'utf8'), workspace),
    ...compareWasmtime(readFileSync(join(root, 'apps/sindri/wasmtime.version'), 'utf8'), workspace),
  ];
}
