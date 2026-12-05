// Copyright 2026 mimiskelda contributors.
// Licensed under the Apache License, Version 2.0 (see LICENSE).

import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { test } from 'node:test';

import { checkRepository, repositoryCounts, sourceFiles } from './comment-ratchet.ts';

function repository(files: Record<string, string>): string {
  const root = mkdtempSync(join(tmpdir(), 'comment-ratchet-'));
  for (const [file, content] of Object.entries(files)) {
    mkdirSync(dirname(join(root, file)), { recursive: true });
    writeFileSync(join(root, file), content);
  }
  for (const args of [
    ['init', '-q'],
    ['add', '.'],
  ])
    assert.equal(spawnSync('git', args, { cwd: root }).status, 0);
  return root;
}

test('no file holds more comment lines than scripts/comment-baseline.json allows', () => {
  assert.deepEqual(checkRepository(join(import.meta.dirname, '..')), []);
});

test('skips a tracked file deleted from the working tree', () => {
  const root = repository({ 'a.ts': '// one\n', 'b.ts': '// two\n' });
  try {
    rmSync(join(root, 'a.ts'));
    assert.deepEqual(repositoryCounts(root), { 'b.ts': 1 });
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test('skips generated code and test fixtures that hold generator output', () => {
  const files = [
    'gen/ts/a-proto/a.ts',
    'libs/ts/p/testdata/golden/client.lua',
    'libs/roc/r/testdata/consumer/gen/ts/a.ts',
    'libs/ts/p/testdata/lua/spec.lua',
    'libs/ts/p/src/gen/a.ts',
    'libs/ts/p/golden/a.ts',
    'apps/x/gen/a.ts',
  ];
  const root = repository(Object.fromEntries(files.map((file) => [file, '-- x\n'])));
  try {
    assert.deepEqual(sourceFiles(root).toSorted(), ['apps/x/gen/a.ts', 'libs/ts/p/golden/a.ts', 'libs/ts/p/src/gen/a.ts', 'libs/ts/p/testdata/lua/spec.lua']);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});
