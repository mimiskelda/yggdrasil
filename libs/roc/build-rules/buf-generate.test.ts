import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import path from 'node:path';
import { test } from 'node:test';

const script = path.join(import.meta.dirname, 'scripts', 'buf-generate.ts');

test('buf-generate refuses to run without --scope', () => {
  const result = spawnSync(process.execPath, [script, '--check'], { encoding: 'utf8', env: { ...process.env, PATH: '' } });
  assert.equal(result.status, 1);
  assert.match(result.stderr, /^buf_generate: --scope is required\nusage: buf-generate\.ts --scope <org>/);
});

test('buf-generate rejects unknown options', () => {
  const result = spawnSync(process.execPath, [script, '--scope', 'acme', '--vendr', 'proto/vendor'], { encoding: 'utf8', env: { ...process.env, PATH: '' } });
  assert.equal(result.status, 1);
  assert.match(result.stderr, /^buf_generate: .*--vendr/);
});
