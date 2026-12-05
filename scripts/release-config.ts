// Copyright 2026 mimiskelda contributors.
// Licensed under the Apache License, Version 2.0 (see LICENSE).

import { lstatSync, readdirSync, readFileSync, statSync, writeFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { parseArgs } from 'node:util';

import {
  CARGO_MANIFEST,
  CONFIG_FILENAME,
  EXPLICIT_MARKER,
  NODE_MARKER,
  ReleaseConfigError,
  type Snapshot,
  generateConfig,
  isAlwaysSkippedDirname,
  unifiedDiff,
} from './release-config-generator.ts';

const SCANNED_ROOTS = ['apps', 'libs', 'infra'];
const READ_FILES: ReadonlySet<string> = new Set([NODE_MARKER, EXPLICIT_MARKER, CARGO_MANIFEST]);

export function readSnapshot(root: string): Snapshot {
  const dirs: string[] = [];
  const files = new Map<string, string>();
  const readText = (relpath: string): void => {
    try {
      files.set(relpath, readFileSync(join(root, relpath), 'utf8'));
    } catch (error) {
      throw new ReleaseConfigError(`${relpath}: cannot read: ${error instanceof Error ? error.message : String(error)}`);
    }
  };
  const walk = (relpath: string): void => {
    dirs.push(relpath);
    for (const entry of readdirSync(join(root, relpath), { withFileTypes: true })) {
      const child = `${relpath}/${entry.name}`;
      if (entry.isDirectory()) {
        if (!isAlwaysSkippedDirname(entry.name)) walk(child);
      } else if (READ_FILES.has(entry.name) && isFile(join(root, child))) {
        readText(child);
      }
    }
  };
  for (const top of SCANNED_ROOTS) {
    if (isRealDir(join(root, top))) walk(top);
  }
  if (isFile(join(root, CONFIG_FILENAME))) readText(CONFIG_FILENAME);
  return { dirs, files };
}

function isRealDir(path: string): boolean {
  try {
    return lstatSync(path).isDirectory();
  } catch {
    return false;
  }
}

function isFile(path: string): boolean {
  try {
    return statSync(path).isFile();
  } catch {
    return false;
  }
}

function readIfFile(path: string): string {
  return isFile(path) ? readFileSync(path, 'utf8') : '';
}

export function main(
  argv: readonly string[],
  env: Readonly<Record<string, string | undefined>> = process.env,
  stderr: (text: string) => void = (text) => process.stderr.write(text),
): number {
  let values: { check?: boolean; root?: string; help?: boolean };
  try {
    ({ values } = parseArgs({
      args: [...argv],
      options: { check: { type: 'boolean' }, root: { type: 'string' }, help: { type: 'boolean', short: 'h' } },
      strict: true,
    }));
  } catch (error) {
    stderr(`release-config: ${error instanceof Error ? error.message : String(error)}\n`);
    return 2;
  }
  if (values.help) {
    console.log(
      [
        'usage: release-config [--check] [--root <dir>]',
        '',
        'Generate or verify release-please-config.json.',
        '',
        '  --check       Fail with a diff if release-please-config.json is out of date instead of writing.',
        '  --root <dir>  Repository root directory (defaults to SINDRI_WORKSPACE_ROOT or cwd).',
      ].join('\n'),
    );
    return 0;
  }

  const root = resolve(values.root ?? (env['SINDRI_WORKSPACE_ROOT'] || process.cwd()));
  const configPath = join(root, CONFIG_FILENAME);

  let rendered: string;
  try {
    rendered = generateConfig(readSnapshot(root)).text;
  } catch (error) {
    if (!(error instanceof ReleaseConfigError)) throw error;
    stderr(`release-config: ${error.message}\n`);
    return 1;
  }

  const existing = readIfFile(configPath);
  if (existing === rendered) return 0;

  if (values.check) {
    stderr(unifiedDiff(existing, rendered, `a/${CONFIG_FILENAME}`, `b/${CONFIG_FILENAME}`));
    stderr(`release-config: ${CONFIG_FILENAME} is out of date; run './sindri run //:release-config'.\n`);
    return 1;
  }

  writeFileSync(configPath, rendered, 'utf8');
  return 0;
}

if (import.meta.main) {
  process.exitCode = main(process.argv.slice(2));
}
