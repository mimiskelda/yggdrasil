// Copyright 2026 mimiskelda contributors.
// Licensed under the Apache License, Version 2.0 (see LICENSE).

import { spawnSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join, relative, sep } from 'node:path';
import { parseArgs } from 'node:util';

import { type FileTree, ProtoScriptError, STAGING_TS, type Tree, describePlan, isClean, parseTree, planSync, routeGenerated } from './buf-generate-routing.ts';

type Options = {
  scope: string;
  header: string;
  genRoot: string;
  vendor: string | undefined;
  buildPlugins: readonly string[];
  trees: readonly Tree[];
  check: boolean;
};

const root = process.env.SINDRI_WORKSPACE_ROOT ?? process.cwd();

function run(command: string, args: readonly string[], options: { cwd?: string; capture?: boolean } = {}): { status: number; stdout: string } {
  const result = spawnSync(command, args, { cwd: options.cwd ?? root, stdio: options.capture ? ['ignore', 'pipe', 'inherit'] : 'inherit', encoding: 'utf8' });
  if (result.error) throw new ProtoScriptError(`could not run ${command}: ${result.error.message}`);
  return { status: result.status ?? 1, stdout: result.stdout ?? '' };
}

function readTree(base: string, dirs: readonly string[]): Map<string, string> {
  const files = new Map<string, string>();
  const walk = (absolute: string): void => {
    let entries;
    try {
      entries = readdirSync(absolute, { withFileTypes: true });
    } catch {
      return;
    }
    for (const entry of entries) {
      const child = join(absolute, entry.name);
      if (entry.isDirectory()) walk(child);
      else if (entry.isFile()) files.set(relative(base, child).split(sep).join('/'), readFileSync(child, 'utf8'));
    }
  };
  for (const dir of dirs) walk(join(base, dir));
  return files;
}

function removeEmptyDirs(dir: string): void {
  let entries;
  try {
    entries = readdirSync(dir, { withFileTypes: true });
  } catch {
    return;
  }
  for (const entry of entries) if (entry.isDirectory()) removeEmptyDirs(join(dir, entry.name));
  if (readdirSync(dir).length === 0) rmSync(dir, { recursive: true });
}

function vendoredProtos(vendor: string | undefined): Map<string, string> {
  const vendored = new Map<string, string>();
  if (vendor === undefined) return vendored;
  for (const upstream of readdirSync(join(root, vendor), { withFileTypes: true })) {
    if (!upstream.isDirectory()) continue;
    for (const path of readTree(join(root, vendor, upstream.name), ['.']).keys()) if (path.endsWith('.proto')) vendored.set(path, upstream.name);
  }
  return vendored;
}

function protobufRange(): string {
  const manifest = JSON.parse(readFileSync(join(root, 'node_modules/@bufbuild/protoc-gen-es/package.json'), 'utf8')) as { version: string };
  return `^${manifest.version}`;
}

function generate({ scope, header, genRoot, vendor, buildPlugins, trees, check }: Options): number {
  for (const plugin of buildPlugins) {
    if (run('bun', ['run', '--filter', `${plugin}...`, '--filter', `!${plugin}`, 'build'], { capture: true }).status !== 0) {
      throw new ProtoScriptError(`building the workspace dependencies of ${plugin} failed`);
    }
  }
  const scratch = mkdtempSync(join(tmpdir(), 'proto-generate-'));
  try {
    if (run('buf', ['generate', '--output', scratch]).status !== 0) throw new ProtoScriptError('buf generate failed');
    const staging = readTree(scratch, ['.']);
    const generated: FileTree = routeGenerated(staging, {
      scope,
      protobufRange: [...staging.keys()].some((path) => path.startsWith(`${STAGING_TS}/`)) ? protobufRange() : '',
      header,
      genRoot,
      vendored: vendoredProtos(vendor),
      trees,
    });
    const committed: FileTree = readTree(root, [genRoot]);
    const plan = planSync(generated, committed, genRoot, trees);
    if (isClean(plan)) return 0;
    if (check) {
      console.error(`Generated code under ${genRoot}/ is out of date:`);
      for (const line of describePlan(plan, committed)) console.error(`  ${line}`);
      console.error('Run the buf_generate target and commit the result.');
      return 1;
    }
    for (const [path, text] of plan.write) {
      mkdirSync(dirname(join(root, path)), { recursive: true });
      writeFileSync(join(root, path), text);
    }
    for (const path of plan.remove) rmSync(join(root, path));
    removeEmptyDirs(join(root, genRoot));
    for (const line of describePlan(plan, committed)) console.log(line);
    return 0;
  } finally {
    rmSync(scratch, { recursive: true, force: true });
  }
}

const usage =
  'usage: buf-generate.ts --scope <org> --header <text> --gen-root <dir> [--vendor <dir>] [--build-plugin <package>]... [--tree <lang>/<dir>=<rule> | --tree <lang>/*]... [--check]';

function validGenRoot(dir: string): boolean {
  return dir !== '' && !dir.includes('\\') && dir.split('/').every((segment) => segment !== '' && segment !== '.' && segment !== '..');
}

function main(argv: readonly string[]): number {
  let values;
  try {
    ({ values } = parseArgs({
      args: [...argv],
      options: {
        scope: { type: 'string' },
        header: { type: 'string' },
        'gen-root': { type: 'string' },
        vendor: { type: 'string' },
        'build-plugin': { type: 'string', multiple: true },
        tree: { type: 'string', multiple: true },
        check: { type: 'boolean', default: false },
      },
    }));
  } catch (error) {
    throw new ProtoScriptError(`${error instanceof Error ? error.message : String(error)}\n${usage}`);
  }
  if (!values.scope) throw new ProtoScriptError(`--scope is required\n${usage}`);
  if (!values.header) throw new ProtoScriptError(`--header is required\n${usage}`);
  if (/[\r\n]/.test(values.header)) throw new ProtoScriptError(`--header must be one line\n${usage}`);
  const genRoot = values['gen-root'];
  if (genRoot === undefined) throw new ProtoScriptError(`--gen-root is required\n${usage}`);
  if (!validGenRoot(genRoot)) {
    throw new ProtoScriptError(`--gen-root must be a workspace-relative directory without empty, '.' or '..' segments, got '${genRoot}'\n${usage}`);
  }
  return generate({
    scope: values.scope,
    header: values.header,
    genRoot,
    vendor: values.vendor,
    buildPlugins: values['build-plugin'] ?? [],
    trees: (values.tree ?? []).map(parseTree),
    check: values.check,
  });
}

if (import.meta.main) {
  try {
    process.exitCode = main(process.argv.slice(2));
  } catch (error) {
    console.error(`buf_generate: ${error instanceof Error ? error.message : String(error)}`);
    process.exitCode = 1;
  }
}
