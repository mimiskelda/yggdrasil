// Copyright 2026 mimiskelda contributors.
// Licensed under the Apache License, Version 2.0 (see LICENSE).

import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { describe, test } from 'node:test';

import { checkRepository, workflowTimeoutProblems } from './workflow-timeouts.ts';

const WORKFLOW = `on: push
jobs:
  build:
    runs-on: ubuntu-latest
    timeout-minutes: 10
    steps:
      - run: make
  slow:
    runs-on: ubuntu-latest
    timeout-minutes: \${{ inputs.slow && 60 || 20 }}
    steps:
      - run: make slow
  call:
    uses: ./.github/workflows/reusable.yaml
`;

describe('workflowTimeoutProblems', () => {
  test('accepts numeric and expression timeouts, and reusable workflow calls without one', () => {
    assert.deepEqual(workflowTimeoutProblems('w.yaml', WORKFLOW), []);
  });

  test('reports each job without a timeout by name', () => {
    const text = `${WORKFLOW}  lint:
    runs-on: ubuntu-latest
    steps:
      - run: lint
  matrix:
    runs-on: \${{ matrix.os }}
    strategy:
      matrix:
        os: [a, b]
    steps:
      - run: test
`;
    assert.deepEqual(workflowTimeoutProblems('w.yaml', text), ['w.yaml: job lint has no timeout-minutes', 'w.yaml: job matrix has no timeout-minutes']);
  });

  test('rejects a zero, negative or non-numeric timeout', () => {
    const text = `jobs:
  a: { runs-on: x, timeout-minutes: 0 }
  b: { runs-on: x, timeout-minutes: -5 }
  c: { runs-on: x, timeout-minutes: soon }
`;
    assert.deepEqual(workflowTimeoutProblems('w.yaml', text), [
      'w.yaml: job a has an invalid timeout-minutes 0',
      'w.yaml: job b has an invalid timeout-minutes -5',
      'w.yaml: job c has an invalid timeout-minutes "soon"',
    ]);
  });

  test('rejects a timeout on a reusable workflow call, which GitHub does not allow', () => {
    const text = `jobs:
  call:
    uses: ./.github/workflows/reusable.yaml
    timeout-minutes: 10
`;
    assert.deepEqual(workflowTimeoutProblems('w.yaml', text), ['w.yaml: job call calls a reusable workflow and cannot set timeout-minutes']);
  });

  test('reports a workflow without jobs', () => {
    assert.deepEqual(workflowTimeoutProblems('w.yaml', 'on: push\n'), ['w.yaml: no jobs']);
  });
});

describe('checkRepository', () => {
  test('checks every YAML file in .github/workflows and ignores other files', () => {
    const root = mkdtempSync(join(tmpdir(), 'workflow-timeouts-'));
    const dir = join(root, '.github', 'workflows');
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, 'ok.yaml'), WORKFLOW);
    writeFileSync(join(dir, 'missing.yml'), 'jobs:\n  a:\n    runs-on: x\n');
    writeFileSync(join(dir, 'README.md'), 'jobs: not yaml');
    assert.deepEqual(checkRepository(root), [join('.github', 'workflows', 'missing.yml') + ': job a has no timeout-minutes']);
  });
});

test('every job in this repository sets timeout-minutes', () => {
  assert.deepEqual(checkRepository(join(import.meta.dirname, '..')), []);
});
