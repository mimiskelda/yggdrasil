// Copyright 2026 mimiskelda contributors.
// Licensed under the Apache License, Version 2.0 (see LICENSE).

import { readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';

const EXPRESSION = /^\$\{\{.*\}\}$/s;

function validTimeout(value: unknown): boolean {
  if (typeof value === 'number') return Number.isFinite(value) && value > 0;
  return typeof value === 'string' && EXPRESSION.test(value.trim());
}

export function workflowTimeoutProblems(file: string, text: string): string[] {
  const workflow = Bun.YAML.parse(text) as { jobs?: unknown } | null;
  const jobs = workflow?.jobs;
  if (jobs === null || typeof jobs !== 'object') return [`${file}: no jobs`];
  const problems: string[] = [];
  for (const [id, job] of Object.entries(jobs as Record<string, unknown>)) {
    if (job === null || typeof job !== 'object') {
      problems.push(`${file}: job ${id} is not a mapping`);
      continue;
    }
    const { uses, 'timeout-minutes': timeout } = job as { uses?: unknown; 'timeout-minutes'?: unknown };
    if (uses !== undefined) {
      if (timeout !== undefined) problems.push(`${file}: job ${id} calls a reusable workflow and cannot set timeout-minutes`);
      continue;
    }
    if (timeout === undefined) problems.push(`${file}: job ${id} has no timeout-minutes`);
    else if (!validTimeout(timeout)) problems.push(`${file}: job ${id} has an invalid timeout-minutes ${JSON.stringify(timeout)}`);
  }
  return problems;
}

export function checkRepository(root: string): string[] {
  const dir = join(root, '.github', 'workflows');
  return readdirSync(dir)
    .filter((name) => /\.ya?ml$/.test(name))
    .toSorted()
    .flatMap((name) => workflowTimeoutProblems(join('.github', 'workflows', name), readFileSync(join(dir, name), 'utf8')));
}
