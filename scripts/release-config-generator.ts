// Copyright 2026 mimiskelda contributors.
// Licensed under the Apache License, Version 2.0 (see LICENSE).

export const CONFIG_FILENAME = 'release-please-config.json';
export const NODE_MARKER = 'package.json';
export const EXPLICIT_MARKER = 'release-please.json';
export const CARGO_MANIFEST = 'Cargo.toml';
export const RUST_RELEASE_TYPE = 'rust';
export const CARGO_WORKSPACE_PLUGIN = 'cargo-workspace';
export const FIXTURE_SUFFIX = '-fixture';

export const BOOTSTRAP_SHA = 'af6015e886e1eab40764289b3fabafb78ba3be38';

const APPS_DIR = 'apps';
const LIBS_DIR = 'libs';
const INFRA_DIR = 'infra';

const SKIPPED_DIRNAMES: ReadonlySet<string> = new Set(['node_modules', 'dist', 'build', 'coverage', 'out', 'target', '__pycache__', 'zig-out', 'sindri-out']);

const SKIPPED_PROJECT_ROOT_NAMES: ReadonlySet<string> = new Set(['node_modules', '__pycache__']);

export function isAlwaysSkippedDirname(name: string): boolean {
  return name.startsWith('.') || SKIPPED_PROJECT_ROOT_NAMES.has(name);
}

export function isFixtureDirname(name: string): boolean {
  return name.endsWith(FIXTURE_SUFFIX);
}

const SEGMENT_RE = /^[A-Za-z0-9_][A-Za-z0-9._-]*$/;
const COMPONENT_RE = /^[A-Za-z0-9._-]+$/;

const EXPLICIT_SUPPORTED_KEYS: readonly string[] = ['component', 'release-type'];

export class ReleaseConfigError extends Error {
  override name = 'ReleaseConfigError';
}

export interface Snapshot {
  readonly dirs: Iterable<string>;
  readonly files: ReadonlyMap<string, string>;
}

export interface Project {
  readonly relpath: string;
  readonly releaseType: string;
  readonly component: string;
  readonly marker: typeof NODE_MARKER | typeof EXPLICIT_MARKER;
}

type JsonObject = Record<string, unknown>;

export function generateConfig(snapshot: Snapshot): { text: string; projects: Project[] } {
  const tree = indexTree(snapshot);
  const fixtures: string[] = [];
  const projects = discoverProjects(tree, fixtures);
  const existing = loadExistingConfig(tree);

  const existingPackages = 'packages' in existing ? existing['packages'] : {};
  if (!isObject(existingPackages)) {
    throw new ReleaseConfigError(`${CONFIG_FILENAME}: 'packages' must be a JSON object mapping project paths to per-package settings.`);
  }

  const discovered = new Set(projects.map((project) => project.relpath));
  const removed = Object.keys(existingPackages)
    .filter((path) => !discovered.has(path))
    .toSorted(compare);
  if (removed.length > 0) {
    throw new ReleaseConfigError(
      `${CONFIG_FILENAME} registers ${removed.length} project(s) with no matching project root: ${removed.join(', ')}. ` +
        'Registrations are never removed automatically; restore or rename the project marker to match the registered path, ' +
        'or, once you have confirmed the project is gone, delete those entries manually.',
    );
  }

  const packages: Record<string, JsonObject> = {};
  for (const project of projects.toSorted((a, b) => compare(a.relpath, b.relpath))) {
    const prior = Object.hasOwn(existingPackages, project.relpath) ? existingPackages[project.relpath] : {};
    if (!isObject(prior)) {
      throw new ReleaseConfigError(`${CONFIG_FILENAME}: settings for ${repr(project.relpath)} must be an object.`);
    }
    const settings: JsonObject = { ...prior };
    if (!('component' in settings)) settings['component'] = project.component;
    if (!('release-type' in settings)) settings['release-type'] = project.releaseType;
    packages[project.relpath] = settings;
  }

  checkCollisions(packages);
  checkCargoManifests(tree, [
    ...Object.entries(packages).map(([path, settings]) => ({ path, releaseType: settings['release-type'] })),
    ...fixtures.map((path) => ({ path, releaseType: undefined })),
  ]);

  const { 'bootstrap-sha': _bootstrapSha, packages: _owned, ...rest } = existing;
  if (Object.values(packages).some((settings) => settings['release-type'] === RUST_RELEASE_TYPE)) {
    rest['plugins'] = withCargoWorkspacePlugin(rest['plugins']);
  }
  return { text: serializeConfig({ ...rest, 'bootstrap-sha': BOOTSTRAP_SHA, packages }), projects };
}

export function serializeConfig(config: JsonObject): string {
  return `${JSON.stringify(config, null, 2)}\n`;
}

interface Tree {
  readonly children: ReadonlyMap<string, readonly string[]>;
  readonly files: ReadonlyMap<string, string>;
}

function indexTree(snapshot: Snapshot): Tree {
  const children = new Map<string, string[]>();
  for (const dir of snapshot.dirs) {
    if (!children.has(dir)) children.set(dir, []);
    const slash = dir.lastIndexOf('/');
    if (slash < 0) continue;
    const parent = dir.slice(0, slash);
    const siblings = children.get(parent);
    if (siblings) siblings.push(dir.slice(slash + 1));
    else children.set(parent, [dir.slice(slash + 1)]);
  }
  for (const names of children.values()) names.sort(compare);
  return { children, files: snapshot.files };
}

function childDirs(tree: Tree, dir: string): readonly string[] {
  return tree.children.get(dir) ?? [];
}

function discoverProjects(tree: Tree, fixtures: string[]): Project[] {
  return [
    ...discoverApps(tree, fixtures),
    ...discoverTwoLevel(tree, LIBS_DIR, '<lang>', fixtures),
    ...discoverTwoLevel(tree, INFRA_DIR, '<provider>', fixtures),
  ];
}

function requireUnreleasedFixture(tree: Tree, relpath: string): void {
  if (markerFiles(tree, relpath).explicit) {
    throw new ReleaseConfigError(
      `${relpath}: a test fixture (a directory named *${FIXTURE_SUFFIX}) is never a release-please component; ` +
        `remove its ${EXPLICIT_MARKER}, or rename the directory if it is a project to release.`,
    );
  }
}

function discoverApps(tree: Tree, fixtures: string[]): Project[] {
  const projects: Project[] = [];
  if (!tree.children.has(APPS_DIR)) return projects;
  for (const name of childDirs(tree, APPS_DIR)) {
    if (isAlwaysSkippedDirname(name)) continue;
    const child = `${APPS_DIR}/${name}`;
    if (isFixtureDirname(name)) {
      requireUnreleasedFixture(tree, child);
      fixtures.push(child);
      continue;
    }
    if (!scanAppsDir(tree, child, projects, fixtures)) {
      throw new ReleaseConfigError(
        `${child}: no project found under ${APPS_DIR}/; this directory tree contains neither ${NODE_MARKER} nor ${EXPLICIT_MARKER}. ` +
          'Add a release marker at a project root (or inside each nested project) or remove the directory.',
      );
    }
  }
  return projects;
}

function scanAppsDir(tree: Tree, dir: string, projects: Project[], fixtures: string[]): boolean {
  if (isFixtureDirname(dir.slice(dir.lastIndexOf('/') + 1))) {
    requireUnreleasedFixture(tree, dir);
    fixtures.push(dir);
    return false;
  }
  const { node, explicit } = markerFiles(tree, dir);
  let found = node || explicit;
  if (found) {
    requireSafeSegments(dir);
    projects.push(projectFrom(tree, dir));
  }
  for (const name of childDirs(tree, dir)) {
    if (name.startsWith('.') || SKIPPED_DIRNAMES.has(name)) continue;
    if (scanAppsDir(tree, `${dir}/${name}`, projects, fixtures)) found = true;
  }
  return found;
}

function discoverTwoLevel(tree: Tree, top: string, groupLabel: string, fixtures: string[]): Project[] {
  const projects: Project[] = [];
  if (!tree.children.has(top)) return projects;
  for (const groupName of childDirs(tree, top)) {
    if (isAlwaysSkippedDirname(groupName)) continue;
    const group = `${top}/${groupName}`;
    requireSafeSegments(group);
    for (const name of childDirs(tree, group)) {
      if (isAlwaysSkippedDirname(name)) continue;
      const relpath = `${group}/${name}`;
      requireSafeSegments(relpath);
      if (isFixtureDirname(name)) {
        requireUnreleasedFixture(tree, relpath);
        fixtures.push(relpath);
        continue;
      }
      const { node, explicit } = markerFiles(tree, relpath);
      if (!node && !explicit) {
        throw new ReleaseConfigError(
          `${relpath}: project root under ${top}/ has no release marker; a project must sit at exactly ${top}/${groupLabel}/<name> ` +
            `and contain ${NODE_MARKER} (Node: component from the unscoped package name) or ${EXPLICIT_MARKER} ` +
            '(explicit release-type/component). Add a marker or remove the directory.',
        );
      }
      projects.push(projectFrom(tree, relpath));
    }
  }
  return projects;
}

function projectFrom(tree: Tree, relpath: string): Project {
  const { node, explicit } = markerFiles(tree, relpath);
  if (node && explicit) {
    throw new ReleaseConfigError(
      `${relpath}: both ${NODE_MARKER} and ${EXPLICIT_MARKER} are present; a project root must use exactly one marker. ` +
        'Remove the one that does not describe this project.',
    );
  }
  if (node) return nodeProject(tree, relpath);
  if (explicit) return explicitProject(tree, relpath);
  throw new ReleaseConfigError(`${relpath}: internal error — project has no marker.`);
}

function nodeProject(tree: Tree, relpath: string): Project {
  const context = `${relpath}/${NODE_MARKER}`;
  const data = loadJson(tree, context);
  if (!isObject(data)) {
    throw new ReleaseConfigError(`${context}: expected a JSON object, got ${jsonTypeName(data)}.`);
  }
  const name = data['name'];
  if (typeof name !== 'string' || name === '') {
    throw new ReleaseConfigError(`${context}: missing a non-empty string 'name' field; a Node project must declare its package name.`);
  }
  const component = name.slice(name.lastIndexOf('/') + 1);
  if (!COMPONENT_RE.test(component)) {
    throw new ReleaseConfigError(
      `${context}: package name ${repr(name)} yields component ${repr(component)}, which is not a safe release-please component; ` +
        'components must match [A-Za-z0-9._-]+.',
    );
  }
  return { relpath, releaseType: 'node', component, marker: NODE_MARKER };
}

function explicitProject(tree: Tree, relpath: string): Project {
  const context = `${relpath}/${EXPLICIT_MARKER}`;
  const data = loadJson(tree, context);
  if (!isObject(data)) {
    throw new ReleaseConfigError(`${context}: expected a JSON object, got ${jsonTypeName(data)}.`);
  }
  const extra = Object.keys(data)
    .filter((key) => !EXPLICIT_SUPPORTED_KEYS.includes(key))
    .toSorted(compare);
  if (extra.length > 0) {
    throw new ReleaseConfigError(
      `${context}: unsupported key(s) ${extra.map(repr).join(', ')}; only ${EXPLICIT_SUPPORTED_KEYS.join(', ')} are supported. ` +
        'Put any additional package settings in release-please-config.json instead.',
    );
  }
  const releaseType = data['release-type'];
  const component = data['component'];
  if (typeof releaseType !== 'string' || releaseType === '') {
    throw new ReleaseConfigError(`${context}: missing a non-empty string 'release-type' field.`);
  }
  if (typeof component !== 'string' || component === '') {
    throw new ReleaseConfigError(`${context}: missing a non-empty string 'component' field.`);
  }
  if (!COMPONENT_RE.test(component)) {
    throw new ReleaseConfigError(`${context}: component ${repr(component)} is not safe; components must match [A-Za-z0-9._-]+.`);
  }
  return { relpath, releaseType, component, marker: EXPLICIT_MARKER };
}

function loadExistingConfig(tree: Tree): JsonObject {
  if (!tree.files.has(CONFIG_FILENAME)) return {};
  const data = loadJson(tree, CONFIG_FILENAME);
  if (!isObject(data)) {
    throw new ReleaseConfigError(`${CONFIG_FILENAME}: expected a JSON object at the top level, got ${jsonTypeName(data)}.`);
  }
  return data;
}

function loadJson(tree: Tree, path: string): unknown {
  const text = tree.files.get(path);
  if (text === undefined) throw new ReleaseConfigError(`${path}: cannot read/parse JSON: file is missing.`);
  try {
    return JSON.parse(text) as unknown;
  } catch (error) {
    throw new ReleaseConfigError(`${path}: cannot read/parse JSON: ${error instanceof Error ? error.message : String(error)}`);
  }
}

function markerFiles(tree: Tree, dir: string): { node: boolean; explicit: boolean } {
  return { node: tree.files.has(`${dir}/${NODE_MARKER}`), explicit: tree.files.has(`${dir}/${EXPLICIT_MARKER}`) };
}

function requireSafeSegments(relpath: string): void {
  for (const segment of relpath.split('/')) {
    if (segment === '.' || segment === '..' || !SEGMENT_RE.test(segment)) {
      throw new ReleaseConfigError(
        `${relpath}: unsafe path component ${repr(segment)}; project path segments must start with [A-Za-z0-9_] and continue with ` +
          '[A-Za-z0-9._-] (e.g. apps/regent, libs/ts/rex). Rename the directory or move the project.',
      );
    }
  }
}

function checkCollisions(packages: Readonly<Record<string, JsonObject>>): void {
  const byComponent = new Map<string, string>();
  for (const [path, settings] of Object.entries(packages)) {
    const component = settings['component'];
    if (typeof component !== 'string' || !COMPONENT_RE.test(component)) {
      throw new ReleaseConfigError(`${CONFIG_FILENAME}: invalid component ${repr(component)} for ${path}.`);
    }
    const releaseType = settings['release-type'];
    if (typeof releaseType !== 'string' || releaseType === '') {
      throw new ReleaseConfigError(`${CONFIG_FILENAME}: invalid release-type ${repr(releaseType)} for ${path}.`);
    }
    const prior = byComponent.get(component);
    if (prior !== undefined) {
      throw new ReleaseConfigError(`component collision: "${path}" and "${prior}" both use ${repr(component)}.`);
    }
    byComponent.set(component, path);
  }
}

function checkCargoManifests(tree: Tree, roots: readonly { path: string; releaseType: unknown }[]): void {
  for (const { path, releaseType } of roots) {
    const context = `${path}/${CARGO_MANIFEST}`;
    const isRust = releaseType === RUST_RELEASE_TYPE;
    const text = tree.files.get(context);
    if (text === undefined) {
      if (isRust) {
        throw new ReleaseConfigError(
          `${path}: release-type '${RUST_RELEASE_TYPE}' needs a ${CARGO_MANIFEST} at the project root; ` +
            `add the crate there (a member of the root Cargo workspace) or use another release-type.`,
        );
      }
      continue;
    }
    let manifest: unknown;
    try {
      manifest = Bun.TOML.parse(text);
    } catch (error) {
      throw new ReleaseConfigError(`${context}: cannot parse TOML: ${error instanceof Error ? error.message : String(error)}`);
    }
    const crate = isObject(manifest) ? manifest['package'] : undefined;
    if (!isObject(crate)) {
      if (isRust) throw new ReleaseConfigError(`${context}: release-type '${RUST_RELEASE_TYPE}' needs a [package] table.`);
      continue;
    }
    if (crate['publish'] !== false) {
      throw new ReleaseConfigError(
        `${context}: set 'publish = false' in [package]; no crate is published to crates.io, ` +
          'and the setting must be in the crate manifest itself (not inherited from the workspace).',
      );
    }
    if (!isRust) continue;
    for (const key of ['name', 'version']) {
      const value = crate[key];
      if (typeof value !== 'string' || value === '') {
        throw new ReleaseConfigError(
          `${context}: release-type '${RUST_RELEASE_TYPE}' needs a literal string '${key}' in [package] ` +
            `(release-please reads and rewrites it; '${key}.workspace = true' is not supported).`,
        );
      }
    }
  }
}

function withCargoWorkspacePlugin(plugins: unknown): unknown[] {
  if (plugins === undefined) return [{ type: CARGO_WORKSPACE_PLUGIN }];
  if (!Array.isArray(plugins)) {
    throw new ReleaseConfigError(`${CONFIG_FILENAME}: 'plugins' must be an array.`);
  }
  const present = plugins.some((plugin) => plugin === CARGO_WORKSPACE_PLUGIN || (isObject(plugin) && plugin['type'] === CARGO_WORKSPACE_PLUGIN));
  return present ? plugins : [...plugins, { type: CARGO_WORKSPACE_PLUGIN }];
}

function isObject(value: unknown): value is JsonObject {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

function jsonTypeName(value: unknown): string {
  if (value === null) return 'null';
  if (Array.isArray(value)) return 'array';
  return typeof value;
}

function repr(value: unknown): string {
  return typeof value === 'string' ? `'${value}'` : (JSON.stringify(value) ?? String(value));
}

function compare(a: string, b: string): number {
  return a < b ? -1 : a > b ? 1 : 0;
}

export function unifiedDiff(before: string, after: string, fromFile: string, toFile: string): string {
  if (before === after) return '';
  const a = splitLines(before);
  const b = splitLines(after);
  const ops = diffLines(a, b);
  const context = 3;
  const out = [`--- ${fromFile}\n`, `+++ ${toFile}\n`];
  let i = 0;
  while (i < ops.length) {
    if (ops[i]!.kind === ' ') {
      i += 1;
      continue;
    }
    const start = Math.max(0, i - context);
    let end = i;
    let equalRun = 0;
    for (let j = i; j < ops.length; j += 1) {
      if (ops[j]!.kind === ' ') {
        equalRun += 1;
        if (equalRun > 2 * context) break;
      } else {
        equalRun = 0;
        end = j;
      }
    }
    const stop = Math.min(ops.length, end + 1 + context);
    const hunk = ops.slice(start, stop);
    const first = ops[start]!;
    const aLen = hunk.filter((op) => op.kind !== '+').length;
    const bLen = hunk.filter((op) => op.kind !== '-').length;
    out.push(`@@ -${range(first.aIndex, aLen)} +${range(first.bIndex, bLen)} @@\n`);
    for (const op of hunk) out.push(`${op.kind}${op.line.endsWith('\n') ? op.line : `${op.line}\n\\ No newline at end of file\n`}`);
    i = stop;
  }
  return out.join('');
}

interface DiffOp {
  readonly kind: ' ' | '-' | '+';
  readonly line: string;
  readonly aIndex: number;
  readonly bIndex: number;
}

function splitLines(text: string): string[] {
  return text.match(/[^\n]*\n|[^\n]+$/g) ?? [];
}

function diffLines(a: readonly string[], b: readonly string[]): DiffOp[] {
  const rows = a.length + 1;
  const cols = b.length + 1;
  const lcs = new Uint32Array(rows * cols);
  for (let i = a.length - 1; i >= 0; i -= 1) {
    for (let j = b.length - 1; j >= 0; j -= 1) {
      lcs[i * cols + j] = a[i] === b[j] ? lcs[(i + 1) * cols + j + 1]! + 1 : Math.max(lcs[(i + 1) * cols + j]!, lcs[i * cols + j + 1]!);
    }
  }
  const ops: DiffOp[] = [];
  let i = 0;
  let j = 0;
  while (i < a.length || j < b.length) {
    if (i < a.length && j < b.length && a[i] === b[j]) {
      ops.push({ kind: ' ', line: a[i]!, aIndex: i, bIndex: j });
      i += 1;
      j += 1;
    } else if (i < a.length && (j === b.length || lcs[(i + 1) * cols + j]! >= lcs[i * cols + j + 1]!)) {
      ops.push({ kind: '-', line: a[i]!, aIndex: i, bIndex: j });
      i += 1;
    } else {
      ops.push({ kind: '+', line: b[j]!, aIndex: i, bIndex: j });
      j += 1;
    }
  }
  return ops;
}

function range(index: number, length: number): string {
  if (length === 0) return `${index},0`;
  return length === 1 ? `${index + 1}` : `${index + 1},${length}`;
}
