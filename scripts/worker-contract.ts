import { readFileSync } from 'node:fs';
import { join } from 'node:path';

export const PROPERTY = 'sindri-worker-contract';

export interface ExecutionPlatform {
  label: string;
  properties: Map<string, string>;
}

export function parseExecutionPlatforms(workspace: string): ExecutionPlatform[] {
  const platforms: ExecutionPlatform[] = [];
  let inExecution = false;
  let current: ExecutionPlatform | undefined;
  for (const raw of workspace.split('\n')) {
    const line = raw.replace(/\/\/.*$/, '').trim();
    if (!inExecution) {
      if (/^execution\s*\{$/.test(line)) inExecution = true;
      continue;
    }
    const platform = /^platform\s+(.*?)\s*(\{)?$/.exec(line);
    if (platform) {
      const entry = { label: platform[1]!, properties: new Map<string, string>() };
      platforms.push(entry);
      current = platform[2] ? entry : undefined;
      continue;
    }
    const property = /^property\s+"([^"]*)"\s+"([^"]*)"$/.exec(line);
    if (property && current) {
      current.properties.set(property[1]!, property[2]!);
      continue;
    }
    if (line === '}') {
      if (current) current = undefined;
      else break;
    }
  }
  return platforms;
}

export function readmeVersions(readme: string): string[] {
  const start = readme.indexOf(`**\`${PROPERTY}\`.**`);
  if (start < 0) return [];
  const versions: string[] = [];
  let inTable = false;
  let header = true;
  for (const line of readme.slice(start).split('\n').slice(1)) {
    if (!line.startsWith('|')) {
      if (inTable) break;
      continue;
    }
    inTable = true;
    const cell = line.split('|')[1]!.trim();
    if (header) {
      header = false;
      continue;
    }
    if (/^:?-+:?$/.test(cell)) continue;
    versions.push(cell.replace(/^`(.*)`$/, '$1'));
  }
  return versions;
}

interface NativeLinkConfig {
  schedulers?: { simple?: { supported_platform_properties?: Record<string, string> } }[];
  workers?: { local?: { platform_properties?: Record<string, { values?: string[] }> } }[];
}

export function checkWorkerContract(workspace: string, readme: string, nativelink: NativeLinkConfig): string[] {
  const errors: string[] = [];
  const platforms = parseExecutionPlatforms(workspace);
  if (platforms.length === 0) errors.push('WORKSPACE.kdl: no execution platform');
  const values = new Set<string>();
  for (const p of platforms) {
    const value = p.properties.get(PROPERTY);
    if (value === undefined) errors.push(`WORKSPACE.kdl: execution platform ${p.label} does not set ${PROPERTY}`);
    else values.add(value);
  }
  if (values.size > 1) errors.push(`WORKSPACE.kdl: execution platforms set ${PROPERTY} to different values: ${[...values].join(', ')}`);

  const versions = readmeVersions(readme);
  const current = versions.at(-1);
  if (current === undefined) errors.push(`apps/sindri/README.md: no version table for ${PROPERTY}`);
  versions.forEach((v, i) => {
    if (v !== String(i + 1)) errors.push(`apps/sindri/README.md: ${PROPERTY} version ${v} is listed where ${i + 1} is expected`);
  });
  if (current !== undefined) {
    for (const v of values) {
      if (v !== current) errors.push(`WORKSPACE.kdl sets ${PROPERTY} "${v}", but the README's current version is "${current}"`);
    }
  }

  for (const [i, s] of (nativelink.schedulers ?? []).entries()) {
    const mode = s.simple?.supported_platform_properties?.[PROPERTY];
    if (mode !== 'exact') errors.push(`apps/sindri/nativelink-config.json: scheduler ${i} must match ${PROPERTY} "exact"`);
  }
  for (const [i, w] of (nativelink.workers ?? []).entries()) {
    const advertised = w.local?.platform_properties?.[PROPERTY]?.values ?? [];
    if (current !== undefined && !advertised.includes(current)) {
      errors.push(`apps/sindri/nativelink-config.json: worker ${i} does not advertise ${PROPERTY} "${current}"`);
    }
  }
  return errors;
}

export function checkRepository(root: string): string[] {
  const read = (path: string) => readFileSync(join(root, path), 'utf8');
  return checkWorkerContract(read('WORKSPACE.kdl'), read('apps/sindri/README.md'), JSON.parse(read('apps/sindri/nativelink-config.json')));
}
