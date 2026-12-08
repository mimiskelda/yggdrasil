// Copyright 2026 mimiskelda contributors.
// Licensed under the Apache License, Version 2.0 (see LICENSE).

export type FileTree = ReadonlyMap<string, string>;

export interface SyncPlan {
  readonly write: ReadonlyMap<string, string>;
  readonly remove: readonly string[];
}

export class ProtoScriptError extends Error {
  override name = 'ProtoScriptError';
}

export const STAGING_TS = 'ts';
export const STAGING_LUA = 'lua';
export const LUA_RUNTIME = 'exec_rpc.lua';

export interface RouteOptions {
  readonly scope: string;
  readonly protobufRange: string;
  readonly header: string;
  readonly genRoot: string;
  readonly vendored?: ReadonlyMap<string, string>;
}

const SEGMENT = /^[a-z][a-z0-9_]*$/;
const VERSION = /^v\d+$/;

interface TsPackage {
  readonly name: string;
  readonly vendored: boolean;
  readonly dirs: Map<string, Map<string, string>>;
  readonly deps: Set<string>;
}

interface Location {
  readonly pkg: string;
  readonly vendored: boolean;
  readonly dir: string;
  readonly file: string;
}

function locate(path: string, options: RouteOptions): Location {
  const parts = path.split('/');
  const file = parts.at(-1) ?? '';
  if (!file.endsWith('_pb.ts')) throw new ProtoScriptError(`${STAGING_TS}/${path}: unexpected generated file`);
  const upstream = options.vendored?.get(`${path.slice(0, -'_pb.ts'.length)}.proto`);
  if (upstream !== undefined) {
    if (parts.length < 2) throw new ProtoScriptError(`${STAGING_TS}/${path}: vendored protos must live in a directory`);
    return { pkg: upstream, vendored: true, dir: parts.slice(0, -1).join('/'), file };
  }
  const [org, name, version, , ...extra] = parts;
  if (
    extra.length > 0 ||
    org === undefined ||
    name === undefined ||
    version === undefined ||
    parts.length !== 4 ||
    !SEGMENT.test(org) ||
    !SEGMENT.test(name) ||
    !VERSION.test(version)
  ) {
    throw new ProtoScriptError(`${STAGING_TS}/${path}: protos must live at <org>/<name>/v<N>/<file>.proto in the buf module`);
  }
  if (org !== options.scope)
    throw new ProtoScriptError(`${STAGING_TS}/${path}: package ${org}.${name}.${version} is outside the ${options.scope} organization`);
  return { pkg: name, vendored: false, dir: version, file };
}

function packageDir(name: string, kind: 'proto' | 'client'): string {
  return `${name.replaceAll('_', '-')}-${kind}`;
}

function json(value: unknown): string {
  return `${JSON.stringify(value, null, 2)}\n`;
}

function posixJoin(base: string, relative: string): string {
  const parts = base.split('/').filter(Boolean);
  for (const part of relative.split('/')) {
    if (part === '..') parts.pop();
    else if (part !== '.' && part !== '') parts.push(part);
  }
  return parts.join('/');
}

function rewriteImports(text: string, path: string, options: RouteOptions, deps: Set<string>): string {
  const self = locate(path, options).pkg;
  return text.replace(/(from\s+|import\s+)(["'])(\.{1,2}\/[^"']+)\2/g, (whole, keyword: string, quote: string, specifier: string) => {
    let target: Location;
    try {
      target = locate(posixJoin(path.split('/').slice(0, -1).join('/'), specifier), options);
    } catch {
      throw new ProtoScriptError(`${STAGING_TS}/${path}: cannot route import ${specifier}`);
    }
    if (target.pkg === self) return whole;
    deps.add(target.pkg);
    return `${keyword}${quote}@${options.scope}/${packageDir(target.pkg, 'proto')}/${target.dir}${quote}`;
  });
}

function tsPackageFiles(pkg: TsPackage, options: RouteOptions): Map<string, string> {
  const root = `${options.genRoot}/ts/${packageDir(pkg.name, 'proto')}`;
  const files = new Map<string, string>();
  const dirs = [...pkg.dirs.keys()].toSorted();
  const deps = [...pkg.deps].toSorted().map((dep) => packageDir(dep, 'proto'));
  for (const dir of dirs) {
    const sources = [...pkg.dirs.get(dir)!].toSorted(([a], [b]) => a.localeCompare(b));
    for (const [file, text] of sources) files.set(`${root}/${dir}/${file}`, text);
    const exports = sources.map(([file]) => `export * from './${file}';\n`).join('');
    files.set(`${root}/${dir}/index.ts`, `// ${options.header}\n\n${exports}`);
  }
  files.set(
    `${root}/package.json`,
    json({
      name: `@${options.scope}/${packageDir(pkg.name, 'proto')}`,
      version: '0.0.0',
      private: true,
      description: options.header,
      type: 'module',
      exports: Object.fromEntries(dirs.map((dir) => [`./${dir}`, `./${dir}/index.ts`])),
      dependencies: Object.fromEntries([['@bufbuild/protobuf', options.protobufRange], ...deps.map((dep) => [`@${options.scope}/${dep}`, 'workspace:*'])]),
    }),
  );
  const glob = dirs.map((dir) => `"${dir}/*.ts"`).join(' ');
  const buildDeps = deps.length > 0 ? `\n    deps ${deps.map((dep) => `"//${options.genRoot}/ts/${dep}:${dep}"`).join(' ')}` : '';
  files.set(
    `${root}/BUILD.kdl`,
    `// ${options.header}\nts_library "${packageDir(pkg.name, 'proto')}" {\n    srcs "package.json" "tsconfig.json" {\n        glob ${glob}\n    }${buildDeps}\n}\n`,
  );
  files.set(
    `${root}/tsconfig.json`,
    json({
      compilerOptions: {
        target: 'ES2024',
        module: 'NodeNext',
        moduleResolution: 'NodeNext',
        ...(deps.length > 0 ? { paths: Object.fromEntries(deps.map((dep) => [`@${options.scope}/${dep}/*`, [`../${dep}/dist/*/index.d.ts`]])) } : {}),
        strict: true,
        composite: true,
        declaration: true,
        outDir: 'dist',
        rootDir: '.',
        rewriteRelativeImportExtensions: true,
        types: [],
      },
      ...(deps.length > 0 ? { references: deps.map((dep) => ({ path: `../${dep}` })) } : {}),
      include: dirs.map((dir) => `${dir}/*.ts`),
    }),
  );
  return files;
}

function luaPackageFiles(dir: string, packageName: string, files: Map<string, string>, options: RouteOptions): Map<string, string> {
  const root = `${options.genRoot}/lua/${dir}`;
  const out = new Map<string, string>();
  for (const [file, text] of [...files].toSorted(([a], [b]) => a.localeCompare(b))) out.set(`${root}/${file}`, text);
  out.set(`${root}/BUILD.kdl`, `// ${options.header}\nts_library "${dir}" {\n    srcs "package.json" {\n        glob (keep)"*.lua"\n    }\n}\n`);
  out.set(
    `${root}/package.json`,
    json({
      name: packageName,
      version: '0.0.0',
      private: true,
      description: options.header,
      exports: Object.fromEntries([...files.keys()].toSorted().map((file) => [`./${file}`, `./${file}`])),
    }),
  );
  return out;
}

export function routeGenerated(staging: FileTree, options: RouteOptions): Map<string, string> {
  const ts = new Map<string, TsPackage>();
  const lua = new Map<string, Map<string, string>>();
  let runtime: string | undefined;
  for (const [path, text] of staging) {
    const [root, ...rest] = path.split('/');
    if (root === STAGING_TS) {
      const relativePath = rest.join('/');
      const { pkg: name, vendored, dir, file } = locate(relativePath, options);
      const pkg = ts.get(packageDir(name, 'proto')) ?? { name, vendored, dirs: new Map(), deps: new Set<string>() };
      if (pkg.vendored !== vendored || pkg.name !== name) {
        throw new ProtoScriptError(`${path}: ${pkg.name} and ${name} would both generate ${options.genRoot}/ts/${packageDir(name, 'proto')}`);
      }
      ts.set(packageDir(name, 'proto'), pkg);
      const files = pkg.dirs.get(dir) ?? new Map<string, string>();
      pkg.dirs.set(dir, files);
      files.set(file, rewriteImports(text, relativePath, options, pkg.deps));
    } else if (root === STAGING_LUA && rest.length === 1) {
      const file = rest[0] ?? '';
      if (file === LUA_RUNTIME) {
        runtime = text;
        continue;
      }
      const match = /^([a-z][a-z0-9_]*?)_(v\d+)_client\.lua$/.exec(file);
      const clientName = match?.[1];
      if (clientName === undefined) throw new ProtoScriptError(`${path}: expected <name>_v<N>_client.lua`);
      const files = lua.get(clientName) ?? new Map<string, string>();
      lua.set(clientName, files);
      files.set(file, text);
    } else {
      throw new ProtoScriptError(`${path}: unexpected generated file`);
    }
  }
  const routed = new Map<string, string>();
  const add = (files: Map<string, string>): void => {
    for (const [path, text] of files) routed.set(path, text);
  };
  for (const pkg of [...ts.values()].toSorted((a, b) => a.name.localeCompare(b.name))) add(tsPackageFiles(pkg, options));
  for (const [name, files] of [...lua].toSorted(([a], [b]) => a.localeCompare(b)))
    add(luaPackageFiles(packageDir(name, 'client'), `@${options.scope}/${packageDir(name, 'client')}`, files, options));
  if (lua.size > 0) {
    if (runtime === undefined) throw new ProtoScriptError(`generated Lua clients but no ${LUA_RUNTIME} runtime`);
    add(luaPackageFiles('exec-rpc', `@${options.scope}/exec-rpc-lua`, new Map([[LUA_RUNTIME, runtime]]), options));
  }
  routed.set(treeBuildPath(options.genRoot), treeBuildFile(routed.keys(), options));
  return routed;
}

export function treeBuildPath(genRoot: string): string {
  return `${genRoot}/BUILD.kdl`;
}

function treeBuildFile(paths: Iterable<string>, options: RouteOptions): string {
  const packages = new Set<string>();
  for (const path of paths) {
    const [lang, dir] = path.slice(options.genRoot.length + 1).split('/');
    if (lang !== undefined && dir !== undefined) packages.add(`${lang}/${dir}`);
  }
  const deps = [...packages].toSorted().map((pkg) => `"//${options.genRoot}/${pkg}:${pkg.split('/')[1]}"`);
  return [
    `// ${options.header}`,
    `// The committed files under ${options.genRoot}/, as one input of the`,
    '// buf_generate_check target, which compares them with fresh `buf generate`',
    '// output. The excludes match what the generator leaves alone in the',
    "// packages (tsc's dist/ and build info; globs never enter node_modules/),",
    '// so a stray or missing file fails the check. The deps let `--affected` see',
    "// edits to the packages' own BUILD.kdl and deleted files, which belong to",
    '// those packages.',
    'ts_library "tree" {',
    '    srcs {',
    '        glob "**" {',
    '            exclude "*/*/dist/**" "**/*.tsbuildinfo"',
    '        }',
    '    }',
    ...(deps.length > 0 ? [`    deps ${deps.join(' \\\n        ')}`] : []),
    '}',
    '',
  ].join('\n');
}

export function isUnder(path: string, dir: string): boolean {
  return path === dir || path.startsWith(`${dir}/`);
}

const NOT_GENERATED = new Set(['dist', 'node_modules']);

export function isGeneratedPath(path: string, genRoot: string): boolean {
  if (!isUnder(path, genRoot) || path.endsWith('.tsbuildinfo')) return false;
  const inPackage = path.slice(genRoot.length + 1).split('/')[2];
  return inPackage === undefined || !NOT_GENERATED.has(inPackage);
}

export function planSync(generated: FileTree, committed: FileTree, genRoot: string): SyncPlan {
  const write = new Map<string, string>();
  for (const [path, text] of [...generated].toSorted(([a], [b]) => a.localeCompare(b))) {
    if (!isUnder(path, genRoot)) throw new ProtoScriptError(`generated ${path} lies outside ${genRoot}/`);
    if (committed.get(path) !== text) write.set(path, text);
  }
  const remove = [...committed.keys()].filter((path) => isGeneratedPath(path, genRoot) && !generated.has(path)).toSorted();
  return { write, remove };
}

export function isClean(plan: SyncPlan): boolean {
  return plan.write.size === 0 && plan.remove.length === 0;
}

export function describePlan(plan: SyncPlan, committed: FileTree): string[] {
  const lines = [...plan.write.keys()].map((path) => `${committed.has(path) ? '~' : '+'} ${path}`);
  return [...lines, ...plan.remove.map((path) => `- ${path}`)].toSorted((a, b) => a.slice(2).localeCompare(b.slice(2)));
}
