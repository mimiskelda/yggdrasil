// Copyright 2026 mimiskelda contributors.
// Licensed under the Apache License, Version 2.0 (see LICENSE).

import { spawnSync } from 'node:child_process';
import { existsSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';

import { type Baseline, type Comment, comments, languageOf, ratchetProblems, stripped, tally, tightened } from './comments.ts';

const BASELINE = 'scripts/comment-baseline.json';
const GENERATED = /^(gen|libs\/[^/]+\/[^/]+\/testdata\/(golden|[^/]+\/gen))\//;

export function sourceFiles(root: string): string[] {
  const listed = spawnSync('git', ['ls-files', '-z'], { cwd: root, encoding: 'utf8', maxBuffer: 1 << 28 });
  if (listed.status !== 0) throw new Error(`git ls-files failed: ${listed.stderr}`);
  return listed.stdout.split('\0').filter((file) => file !== '' && !GENERATED.test(file) && languageOf(file) !== undefined && existsSync(join(root, file)));
}

export function fileComments(root: string, file: string): Comment[] {
  return comments(readFileSync(join(root, file), 'utf8'), languageOf(file)!);
}

export function repositoryCounts(root: string): Baseline {
  const counts: Baseline = {};
  for (const file of sourceFiles(root)) counts[file] = tally(fileComments(root, file)).lines;
  return counts;
}

export function readBaseline(root: string): Baseline {
  return JSON.parse(readFileSync(join(root, BASELINE), 'utf8')) as Baseline;
}

export function checkRepository(root: string): string[] {
  return ratchetProblems(repositoryCounts(root), readBaseline(root));
}

function report(root: string, prefix: string): string {
  const rows = new Map<string, { files: number; lines: number; ownLines: number }>();
  for (const file of sourceFiles(root)) {
    if (!file.startsWith(prefix)) continue;
    const { lines, ownLines } = tally(fileComments(root, file));
    const key = file.slice(file.lastIndexOf('.') + 1);
    const row = rows.get(key) ?? { files: 0, lines: 0, ownLines: 0 };
    rows.set(key, { files: row.files + 1, lines: row.lines + lines, ownLines: row.ownLines + ownLines });
  }
  const total = [...rows.values()].reduce(
    (sum, row) => ({ files: sum.files + row.files, lines: sum.lines + row.lines, ownLines: sum.ownLines + row.ownLines }),
    { files: 0, lines: 0, ownLines: 0 },
  );
  return [...rows, ['total', total] as const]
    .map(([key, row]) => `${key}\tfiles=${row.files}\tcomment lines=${row.lines}\tlines shed=${row.ownLines}`)
    .join('\n');
}

function list(root: string, prefix: string): string {
  return sourceFiles(root)
    .filter((file) => file.startsWith(prefix))
    .flatMap((file) => fileComments(root, file).map((comment) => `${file}:${comment.line}: ${comment.text.replaceAll(/\s*\n\s*/g, ' ')}`))
    .join('\n');
}

if (import.meta.main) {
  const root = join(import.meta.dirname, '..');
  const [mode, prefix = ''] = process.argv.slice(2);
  if (mode === '--report') console.log(report(root, prefix));
  else if (mode === '--list') console.log(list(root, prefix));
  else if (mode === '--strip') {
    if (prefix === '') throw new Error('--strip needs a path');
    for (const file of sourceFiles(root).filter((path) => path.startsWith(prefix))) {
      const src = readFileSync(join(root, file), 'utf8');
      const next = stripped(src, languageOf(file)!);
      if (next !== src) writeFileSync(join(root, file), next);
    }
  } else if (mode === '--init' || mode === '--update') {
    const counts = repositoryCounts(root);
    const next = mode === '--init' ? tightened(counts, counts) : tightened(counts, readBaseline(root));
    writeFileSync(join(root, BASELINE), `${JSON.stringify(next, null, 2)}\n`);
    const left = ratchetProblems(counts, next);
    if (left.length > 0) {
      console.error(left.join('\n'));
      process.exit(1);
    }
  } else if (mode === undefined) {
    const problems = checkRepository(root);
    if (problems.length > 0) {
      console.error(problems.join('\n'));
      process.exit(1);
    }
  } else {
    console.error(`unknown argument ${mode}; expected --update, --report [path], --list [path], --strip <path> or nothing`);
    process.exit(2);
  }
}
