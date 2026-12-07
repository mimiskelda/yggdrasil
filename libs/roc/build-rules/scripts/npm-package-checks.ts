import { spawnSync } from 'node:child_process';
import { isAbsolute, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

export type Policy = { scope: string; registry: string };

const policyScope = /^@[a-z0-9][a-z0-9._-]*\/$/;
const semver = /^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$/;
const unscopedName = /^[a-z0-9][a-z0-9._-]*$/;

export type PackageManifest = { name: string; version: string; [field: string]: unknown };

export type Tarball = { entries: string[]; manifest: unknown };

export type Archive = { name: string; tarballs: readonly string[]; entries: readonly string[]; manifest: unknown; policy: Policy };

export function validVersion(value: unknown): boolean {
  const match = typeof value === 'string' && semver.exec(value);
  return !!match && (!match[4] || match[4].split('.').every((part) => !/^\d+$/.test(part) || part === '0' || !part.startsWith('0')));
}

export function validPackageName(value: unknown, scope: string): boolean {
  return typeof value === 'string' && value.startsWith(scope) && unscopedName.test(value.slice(scope.length));
}

const dependencyFields = ['dependencies', 'optionalDependencies', 'peerDependencies', 'devDependencies'];
const privateAccess: ReadonlySet<unknown> = new Set(['restricted', 'private']);

function fields(value: unknown): Record<string, unknown> {
  return typeof value === 'object' && value !== null ? (value as Record<string, unknown>) : {};
}

export function manifestProblems(pkg: unknown, name: string, policy: Policy): string[] {
  if (!pkg || typeof pkg !== 'object' || Array.isArray(pkg)) return ['package.json is not a JSON object'];
  const manifest = fields(pkg);
  const problems: string[] = [];
  if (!validPackageName(name, policy.scope)) problems.push(`invalid package name for scope ${policy.scope}: ${name}`);
  if (manifest.name !== name) problems.push(`archive is named ${JSON.stringify(manifest.name)}, expected ${JSON.stringify(name)}`);
  if (!validVersion(manifest.version)) problems.push(`archive has an invalid version: ${JSON.stringify(manifest.version)}`);
  if (manifest.private === true) problems.push('archive is marked private: true and cannot be published');
  const publishConfig = fields(manifest.publishConfig);
  if (publishConfig.registry && publishConfig.registry !== policy.registry)
    problems.push(`archive specifies a different publish registry: ${String(publishConfig.registry)}`);
  if (publishConfig.access && !privateAccess.has(publishConfig.access)) problems.push(`archive requests non-private access: ${String(publishConfig.access)}`);
  for (const field of dependencyFields) {
    for (const [dep, range] of Object.entries(fields(manifest[field]))) {
      if (typeof range === 'string' && range.startsWith('workspace:')) problems.push(`${field}.${dep} keeps an unresolved ${range} range`);
    }
  }
  return problems;
}

const secretFile = /(^|\/)(\.npmrc|\.env(\..*)?|.*\.pem|.*\.key)$/i;
const testFile = /(^|\/)(__tests__\/|.*\.(test|spec)\.[cm]?[jt]sx?$)/;
const tsSource = /\.[cm]?tsx?$/;
const declaration = /\.d\.[cm]?ts$/;

export function contentProblems(entries: readonly string[]): string[] {
  const problems: string[] = [];
  const files = entries.filter((entry) => !entry.endsWith('/'));
  for (const file of files) {
    if (!file.startsWith('package/') || file.split('/').includes('..')) {
      problems.push(`unexpected archive entry outside package/: ${file}`);
      continue;
    }
    const rel = file.slice('package/'.length);
    if (secretFile.test(rel)) problems.push(`archive contains a credentials file: ${rel}`);
    else if (testFile.test(rel)) problems.push(`archive contains a test file: ${rel}`);
    else if (tsSource.test(rel) && !declaration.test(rel)) problems.push(`archive contains a TypeScript source: ${rel}`);
  }
  if (!files.includes('package/package.json')) problems.push('archive has no package/package.json');
  return problems;
}

export function archiveCountProblems(tarballs: readonly string[]): string[] {
  return tarballs.length === 1 ? [] : [`expected exactly one package tarball; found ${tarballs.length}`];
}

export function archiveProblems({ name, tarballs, entries, manifest, policy }: Archive): string[] {
  const count = archiveCountProblems(tarballs);
  if (count.length) return count;
  return [...contentProblems(entries), ...manifestProblems(manifest, name, policy)];
}

function errorMessage(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
}

export function readTarball(tarball: string): Tarball {
  const tar = (args: string[]): string => {
    const result = spawnSync('tar', args, { encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 });
    if (result.error) throw new Error(`tar: ${result.error.message}`);
    if (result.status !== 0) throw new Error(`tar failed on ${tarball}: ${(result.stderr || `exit ${result.status}`).trim()}`);
    return result.stdout;
  };
  const entries = tar(['-tzf', tarball]).split('\n').filter(Boolean);
  if (!entries.includes('package/package.json')) return { entries, manifest: null };
  let manifest: unknown;
  try {
    manifest = JSON.parse(tar(['-xOzf', tarball, 'package/package.json']));
  } catch (error) {
    throw new Error(`${tarball}: package/package.json is not valid JSON: ${errorMessage(error)}`, { cause: error });
  }
  return { entries, manifest };
}

export function checkTarball(tarball: string, name: string, policy: Policy): PackageManifest {
  const { entries, manifest } = readTarball(tarball);
  const problems = archiveProblems({ name, tarballs: [tarball], entries, manifest, policy });
  if (problems.length) throw new Error(`invalid archive for ${name}:\n  ${problems.join('\n  ')}`);
  return manifest as PackageManifest;
}

export function policyProblems(exports: Record<string, unknown>): string[] {
  const problems: string[] = [];
  const { scope, registry } = exports;
  if (typeof scope !== 'string' || !policyScope.test(scope)) problems.push(`scope must be a string like "@org/", got ${JSON.stringify(scope)}`);
  let url: URL | undefined;
  try {
    if (typeof registry === 'string') url = new URL(registry);
  } catch {
    url = undefined;
  }
  if (url?.protocol !== 'https:') problems.push(`registry must be an https: URL, got ${JSON.stringify(registry)}`);
  return problems;
}

async function importPolicy(modulePath: string): Promise<Record<string, unknown>> {
  const absolute = isAbsolute(modulePath) ? modulePath : resolve(process.cwd(), modulePath);
  try {
    return (await import(pathToFileURL(absolute).href)) as Record<string, unknown>;
  } catch (error) {
    throw new Error(`cannot load the npm package policy ${modulePath}: ${errorMessage(error)}`, { cause: error });
  }
}

export async function loadPolicy(modulePath: string): Promise<Policy> {
  const exports = await importPolicy(modulePath);
  const problems = policyProblems(exports);
  if (problems.length) throw new Error(`invalid npm package policy ${modulePath}:\n  ${problems.join('\n  ')}`);
  return { scope: exports.scope as string, registry: exports.registry as string };
}

export async function loadPackageNames(modulePath: string): Promise<string[]> {
  const { packageNames } = await importPolicy(modulePath);
  if (packageNames === undefined)
    throw new Error(
      `npm package policy ${modulePath} exports no packageNames: export the package names to check for privacy (a string array, or a function returning one); npm_publish no longer reads release-please-config.json`,
    );
  let names: unknown;
  try {
    names = typeof packageNames === 'function' ? await (packageNames as () => unknown)() : packageNames;
  } catch (error) {
    throw new Error(`npm package policy ${modulePath}: packageNames failed: ${errorMessage(error)}`, { cause: error });
  }
  if (!Array.isArray(names) || !names.every((name) => typeof name === 'string'))
    throw new Error(`npm package policy ${modulePath}: packageNames must be a string array or a function returning one, got ${JSON.stringify(names)}`);
  return names;
}

const usage = 'usage: npm-package-checks.ts --policy <module> <tarball> <package name>';

if (import.meta.main) {
  try {
    const [flag, policyPath, tarball, name, ...rest] = process.argv.slice(2);
    if (flag !== '--policy' || !policyPath || !tarball || !name || rest.length) throw new Error(usage);
    const manifest = checkTarball(tarball, name, await loadPolicy(policyPath));
    console.log(`Valid archive: ${manifest.name}@${manifest.version} (${tarball})`);
  } catch (error) {
    console.error(`npm package checks: ${errorMessage(error)}`);
    process.exitCode = 1;
  }
}
