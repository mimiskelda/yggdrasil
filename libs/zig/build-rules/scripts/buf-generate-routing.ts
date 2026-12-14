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
  readonly trees?: readonly Tree[];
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

export interface Tree {
  readonly dir: string;
  readonly rule: string | undefined;
}

const TREE = /^([a-z][a-z0-9_-]*\/[a-z][a-z0-9_-]*)=([a-z][a-z0-9_]*)$/;
const PATTERN_TREE = /^([a-z][a-z0-9_-]*)\/\*$/;

export function parseTree(spec: string): Tree {
  const pattern = PATTERN_TREE.exec(spec);
  if (pattern !== null) return { dir: `${pattern[1]!}/*`, rule: undefined };
  const match = TREE.exec(spec);
  if (match === null) throw new ProtoScriptError(`a tree is <lang>/<dir>=<rule>, such as zig/proto=zig_library, or <lang>/*, such as go/*, got '${spec}'`);
  return { dir: match[1]!, rule: match[2]! };
}

function isPattern(tree: Tree): boolean {
  return tree.rule === undefined;
}

function patternLang(tree: Tree): string {
  return tree.dir.slice(0, -'/*'.length);
}

type Router = (files: FileTree, options: RouteOptions) => Map<string, string>;

function routeTs(files: FileTree, options: RouteOptions): Map<string, string> {
  const packages = new Map<string, TsPackage>();
  for (const [path, text] of files) {
    const { pkg: name, vendored, dir, file } = locate(path, options);
    const pkg = packages.get(packageDir(name, 'proto')) ?? { name, vendored, dirs: new Map(), deps: new Set<string>() };
    if (pkg.vendored !== vendored || pkg.name !== name) {
      throw new ProtoScriptError(`${STAGING_TS}/${path}: ${pkg.name} and ${name} would both generate ${options.genRoot}/ts/${packageDir(name, 'proto')}`);
    }
    packages.set(packageDir(name, 'proto'), pkg);
    const sources = pkg.dirs.get(dir) ?? new Map<string, string>();
    pkg.dirs.set(dir, sources);
    sources.set(file, rewriteImports(text, path, options, pkg.deps));
  }
  const routed = new Map<string, string>();
  for (const pkg of [...packages.values()].toSorted((a, b) => a.name.localeCompare(b.name))) {
    for (const [path, text] of tsPackageFiles(pkg, options)) routed.set(path, text);
  }
  return routed;
}

function routeLua(files: FileTree, options: RouteOptions): Map<string, string> {
  const clients = new Map<string, Map<string, string>>();
  let runtime: string | undefined;
  for (const [file, text] of files) {
    if (file.includes('/')) throw new ProtoScriptError(`${STAGING_LUA}/${file}: unexpected generated file`);
    if (file === LUA_RUNTIME) {
      runtime = text;
      continue;
    }
    const clientName = /^([a-z][a-z0-9_]*?)_(v\d+)_client\.lua$/.exec(file)?.[1];
    if (clientName === undefined) throw new ProtoScriptError(`${STAGING_LUA}/${file}: expected <name>_v<N>_client.lua`);
    const client = clients.get(clientName) ?? new Map<string, string>();
    clients.set(clientName, client);
    client.set(file, text);
  }
  const routed = new Map<string, string>();
  const add = (packaged: Map<string, string>): void => {
    for (const [path, text] of packaged) routed.set(path, text);
  };
  for (const [name, client] of [...clients].toSorted(([a], [b]) => a.localeCompare(b)))
    add(luaPackageFiles(packageDir(name, 'client'), `@${options.scope}/${packageDir(name, 'client')}`, client, options));
  if (clients.size > 0) {
    if (runtime === undefined) throw new ProtoScriptError(`generated Lua clients but no ${LUA_RUNTIME} runtime`);
    add(luaPackageFiles('exec-rpc', `@${options.scope}/exec-rpc-lua`, new Map([[LUA_RUNTIME, runtime]]), options));
  }
  return routed;
}

function routeTree(tree: Tree, files: FileTree, options: RouteOptions): Map<string, string> {
  const root = `${options.genRoot}/${tree.dir}`;
  const paths = [...files.keys()].toSorted();
  if (paths.length === 0) throw new ProtoScriptError(`${tree.dir}: buf generate wrote no files there; a tree is the \`out\` of a plugin in buf.gen.yaml`);
  const routed = new Map<string, string>();
  for (const path of paths) {
    if (path.split('/').at(-1) === 'BUILD.kdl') throw new ProtoScriptError(`${tree.dir}/${path}: a tree is one package, whose BUILD.kdl the generator writes`);
    routed.set(`${root}/${path}`, files.get(path)!);
  }
  const srcs = paths.map((path) => JSON.stringify(path)).join(' \\\n        ');
  routed.set(`${root}/BUILD.kdl`, `// ${options.header}\n${tree.rule} "${tree.dir.split('/')[1]}" {\n    srcs ${srcs}\n}\n`);
  return routed;
}

function routeAsIs(tree: Tree, files: FileTree, options: RouteOptions): Map<string, string> {
  const lang = patternLang(tree);
  if (files.size === 0) throw new ProtoScriptError(`${tree.dir}: buf generate wrote no files there; a tree is the \`out\` of a plugin in buf.gen.yaml`);
  const routed = new Map<string, string>();
  for (const path of [...files.keys()].toSorted()) {
    if (!path.includes('/'))
      throw new ProtoScriptError(`${lang}/${path}: ${tree.dir} keeps the directories under ${lang}/ as packages, not files directly in it`);
    if (path.split('/').at(-1) === 'BUILD.kdl')
      throw new ProtoScriptError(`${lang}/${path}: the packages of ${tree.dir} get their BUILD.kdl from \`sindri sync\`, not from a plugin`);
    routed.set(`${options.genRoot}/${lang}/${path}`, files.get(path)!);
  }
  return routed;
}

function unrouted(path: string): ProtoScriptError {
  const [lang, dir] = path.split('/');
  const declare =
    dir !== undefined && path.split('/').length > 2
      ? `"${lang}/*" (each directory under ${lang}/ a package whose BUILD.kdl \`sindri sync\` writes) or "${lang}/${dir}=<rule>" (one package)`
      : '"<lang>/*" or "<lang>/<dir>=<rule>", after moving the plugin\'s `out:` in buf.gen.yaml to such a directory';
  return new ProtoScriptError(
    `${path}: unexpected generated file; no tree takes it. Add ${declare} to the \`trees\` attribute of both buf_generate and buf_generate_check`,
  );
}

const ROUTERS: ReadonlyMap<string, Router> = new Map([
  [STAGING_TS, routeTs],
  [STAGING_LUA, routeLua],
]);

export function routeGenerated(staging: FileTree, options: RouteOptions): Map<string, string> {
  const routers = new Map<string, Router>();
  const patterns = new Map<string, Tree>();
  for (const tree of options.trees ?? []) {
    if (routers.has(tree.dir) || patterns.has(tree.dir)) throw new ProtoScriptError(`${tree.dir}: declared as a tree twice`);
    if (isPattern(tree)) patterns.set(tree.dir, tree);
    else routers.set(tree.dir, (files, routeOptions) => routeTree(tree, files, routeOptions));
  }
  const trees = [...routers.keys()];
  for (const [dir, tree] of patterns) routers.set(dir, (files, routeOptions) => routeAsIs(tree, files, routeOptions));
  for (const [root, router] of ROUTERS) routers.set(root, router);
  const claimed = new Map<string, Map<string, string>>([...trees, ...patterns.keys()].map((dir) => [dir, new Map()]));
  for (const [path, text] of staging) {
    const tree = trees.find((dir) => path.startsWith(`${dir}/`));
    const lang = path.split('/')[0]!;
    const pattern = tree === undefined && patterns.has(`${lang}/*`) ? `${lang}/*` : undefined;
    const root = tree ?? pattern ?? lang;
    const prefix = pattern === undefined ? root : lang;
    if (!routers.has(root) || path === root) throw unrouted(path);
    const files = claimed.get(root) ?? new Map<string, string>();
    claimed.set(root, files);
    files.set(path.slice(prefix.length + 1), text);
  }
  const routed = new Map<string, string>();
  for (const [root, router] of routers) {
    const files = claimed.get(root);
    if (files === undefined) continue;
    for (const [path, text] of router(files, options)) {
      if (routed.has(path)) throw new ProtoScriptError(`${path}: generated twice, by ${root}/ and by another plugin's output`);
      if (!isGeneratedPath(path, options.genRoot))
        throw new ProtoScriptError(`${path}: the generator leaves dist/, node_modules/ and *.tsbuildinfo in a package alone`);
      routed.set(path, text);
    }
  }
  routed.set(`${options.genRoot}/BUILD.kdl`, treeBuildFile(routed.keys(), options));
  return routed;
}

function treeBuildFile(paths: Iterable<string>, options: RouteOptions): string {
  const packages = new Set<string>();
  for (const path of paths) {
    const [lang, dir, file, ...rest] = path.slice(options.genRoot.length + 1).split('/');
    if (lang !== undefined && dir !== undefined && file === 'BUILD.kdl' && rest.length === 0) packages.add(`${lang}/${dir}`);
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

export function isSyncedBuildFile(path: string, generated: FileTree, genRoot: string, trees: readonly Tree[]): boolean {
  if (!isUnder(path, genRoot)) return false;
  const parts = path.slice(genRoot.length + 1).split('/');
  if (parts.length < 3 || parts.at(-1) !== 'BUILD.kdl') return false;
  const [lang, dir] = parts;
  if (!trees.some((tree) => isPattern(tree) && patternLang(tree) === lang)) return false;
  if (trees.some((tree) => !isPattern(tree) && tree.dir === `${lang}/${dir}`)) return false;
  const base = path.slice(0, -'/BUILD.kdl'.length);
  return [...generated.keys()].some((file) => file.startsWith(`${base}/`));
}

export function planSync(generated: FileTree, committed: FileTree, genRoot: string, trees: readonly Tree[] = []): SyncPlan {
  const write = new Map<string, string>();
  for (const [path, text] of [...generated].toSorted(([a], [b]) => a.localeCompare(b))) {
    if (!isUnder(path, genRoot)) throw new ProtoScriptError(`generated ${path} lies outside ${genRoot}/`);
    if (committed.get(path) !== text) write.set(path, text);
  }
  const remove = [...committed.keys()]
    .filter((path) => isGeneratedPath(path, genRoot) && !generated.has(path) && !isSyncedBuildFile(path, generated, genRoot, trees))
    .toSorted();
  return { write, remove };
}

export function isClean(plan: SyncPlan): boolean {
  return plan.write.size === 0 && plan.remove.length === 0;
}

export function describePlan(plan: SyncPlan, committed: FileTree): string[] {
  const lines = [...plan.write.keys()].map((path) => `${committed.has(path) ? '~' : '+'} ${path}`);
  return [...lines, ...plan.remove.map((path) => `- ${path}`)].toSorted((a, b) => a.slice(2).localeCompare(b.slice(2)));
}
