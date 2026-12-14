import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import path from 'node:path';
import { test } from 'node:test';

const script = path.join(import.meta.dirname, 'scripts', 'buf-generate.ts');

test('buf-generate refuses to run without --scope', () => {
  const result = spawnSync(process.execPath, [script, '--check'], { encoding: 'utf8', env: { ...process.env, PATH: '' } });
  assert.equal(result.status, 1);
  assert.match(result.stderr, /^buf_generate: --scope is required\nusage: buf-generate\.ts --scope <org> --header <text> --gen-root <dir>/);
});

test('buf-generate rejects unknown options', () => {
  const result = spawnSync(process.execPath, [script, '--scope', 'acme', '--header', 'H', '--gen-root', 'gen', '--vendr', 'proto/vendor'], {
    encoding: 'utf8',
    env: { ...process.env, PATH: '' },
  });
  assert.equal(result.status, 1);
  assert.match(result.stderr, /^buf_generate: .*--vendr/);
});

function runScript(args: readonly string[]): { status: number | null; stderr: string } {
  return spawnSync(process.execPath, [script, ...args], { encoding: 'utf8', env: { ...process.env, PATH: '' } });
}

test('buf-generate refuses to run without --header or --gen-root', () => {
  const noHeader = runScript(['--scope', 'acme', '--gen-root', 'gen', '--check']);
  assert.equal(noHeader.status, 1);
  assert.match(noHeader.stderr, /^buf_generate: --header is required\nusage: /);
  const noGenRoot = runScript(['--scope', 'acme', '--header', 'H', '--check']);
  assert.equal(noGenRoot.status, 1);
  assert.match(noGenRoot.stderr, /^buf_generate: --gen-root is required\nusage: /);
});

test('buf-generate rejects a gen root that is not a plain workspace-relative directory', () => {
  for (const genRoot of ['../x', '/abs', 'gen/', 'a/./b', 'a//b', 'a\\b', '']) {
    const result = runScript(['--scope', 'acme', '--header', 'H', '--gen-root', genRoot, '--check']);
    assert.equal(result.status, 1, genRoot);
    assert.match(result.stderr, /^buf_generate: --gen-root must be a workspace-relative directory/, genRoot);
  }
});

test('buf-generate refuses a header of more than one line, and takes option values that start with a dash', () => {
  const multiLine = runScript(['--scope', 'acme', '--header', 'one\ntwo', '--gen-root', 'gen', '--check']);
  assert.notEqual(multiLine.status, 0);
  assert.match(multiLine.stderr, /^buf_generate: --header must be one line\nusage: /);
  const dashed = runScript(['--scope', 'acme', '--header=-- made --', '--gen-root=-gen', '--vendr', 'x']);
  assert.match(dashed.stderr, /Unknown option '--vendr'/);
});

test('buf-generate refuses a tree that is neither <lang>/<dir>=<rule> nor <lang>/* before it runs anything', () => {
  const result = runScript(['--scope', 'acme', '--header', 'H', '--gen-root', 'gen', '--tree', 'zig/proto', '--check']);
  assert.equal(result.status, 1);
  assert.match(result.stderr, /^buf_generate: a tree is <lang>\/<dir>=<rule>, such as zig\/proto=zig_library, or <lang>\/\*, such as go\/\*, got 'zig\/proto'/);
});
