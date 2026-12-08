import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { renderWorkspaceSteps, ruleLines } from './rule-script.mjs';

const LINES = ruleLines('smoke_test.zig', 'script_lines');
const LABEL = '//t:smoke';

function workspace(t) {
  const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'smoke-test-test-')));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const tmp = path.join(root, 'tmp');
  fs.mkdirSync(tmp);
  return {
    root,
    tmp,
    write(rel, contents, mode = 0o644) {
      const file = path.join(root, rel);
      fs.mkdirSync(path.dirname(file), { recursive: true });
      fs.writeFileSync(file, contents, { mode });
      return rel;
    },
    tool(rel, body) {
      return this.write(rel, `#!/bin/sh\n${body}\n`, 0o755);
    },
    run(bin, { want = 0, check = { KIND: 'none' }, args = [], env = {}, rest = [] } = {}) {
      const vars = { LABEL, BIN: bin, WANT: String(want), ...check };
      const script = renderWorkspaceSteps([{ lines: LINES, vars }, { run: ['smoke_run', ...args] }]);
      return spawnSync('/bin/sh', ['-c', script, '--', ...rest], {
        cwd: tmp,
        env: { PATH: process.env.PATH, TMPDIR: tmp, SINDRI_WORKSPACE_ROOT: root, ...env },
        encoding: 'utf8',
      });
    },
  };
}

function equals(text) {
  return { KIND: 'equals', EXPECTED: text };
}

function matches(pattern) {
  return { KIND: 'matches', PATTERN: pattern };
}

function assertPasses(res, run) {
  assert.equal(res.status, 0, res.stderr);
  assert.equal(res.stdout, `${LABEL}: ok (${run})\n`);
}

function assertFails(res, message) {
  assert.notEqual(res.status, 0);
  assert.equal(res.stdout, '');
  assert.match(res.stderr, message);
}

test('passes when the exit status and the output check match', (t) => {
  const ws = workspace(t);
  const echo = ws.tool('bin/echo-args', 'printf "%s\\n" "$*"');
  assertPasses(ws.run(echo), 'echo-args ');
  assertPasses(ws.run(echo, { check: equals('a b'), args: ['a', 'b'] }), 'echo-args a b');
  assertPasses(ws.run(echo, { check: matches('^v[0-9]+\\.[0-9]+$'), args: ['v1.20'] }), 'echo-args v1.20');

  const colored = ws.tool('bin/colored', 'printf "\\033[1;32mready\\033[0m\\n\\n\\n"');
  assertPasses(ws.run(colored, { check: equals('ready') }), 'colored ');

  const silent = ws.tool('bin/silent', 'exit 3');
  assertPasses(ws.run(silent, { want: 3, check: equals('') }), 'silent ');
});

test('passes each argument as one word and ignores the arguments after --', (t) => {
  const ws = workspace(t);
  const each = ws.tool('bin/each', 'for a in "$@"; do printf "<%s>" "$a"; done');
  const args = ['a b', "it's", '$HOME', '"q"', ''];
  const res = ws.run(each, { check: equals('<a b><it\'s><$HOME><"q"><>'), args, rest: ['--extra', 'x'] });
  assertPasses(res, `each ${args.join(' ')}`);
});

test('fails on an unexpected exit status or output, showing what the executable did', (t) => {
  const ws = workspace(t);
  const crash = ws.tool('bin/crash', 'echo "boom: no config" >&2\nexit 2');
  const res = ws.run(crash, { args: ['--run'] });
  assertFails(res, /^boom: no config\n\/\/t:smoke: 'crash --run' exited with status 2, expected 0\n$/);

  const ok = ws.tool('bin/ok', 'exit 0');
  assertFails(ws.run(ok, { want: 1 }), /'ok ' exited with status 0, expected 1/);

  const hello = ws.tool('bin/hello', 'echo hello');
  assertFails(ws.run(hello, { check: equals('bye') }), /\/\/t:smoke: 'hello ' printed 'hello', expected 'bye'/);
  assertFails(ws.run(hello, { check: equals('') }), /printed 'hello', expected ''/);
  assertFails(ws.run(hello, { check: matches('^h(i|ey)$') }), /'hello ' output does not match \/\^h\(i\|ey\)\$\/: 'hello'/);
});

function jsonCheck(field, file = 'pkg/package.json') {
  return { check: { KIND: 'json', JSON_FILE: file, JSON_FIELD: field }, args: ['--version'] };
}

test('compares the output with a string field of a JSON file', (t) => {
  const ws = workspace(t);
  const version = ws.tool('bin/version', 'echo 1.4.2');
  ws.write('pkg/package.json', JSON.stringify({ name: 'pkg', version: '1.4.2', tag: 'v9', count: 3, empty: '' }));

  assertPasses(ws.run(version, jsonCheck('version')), 'version --version');
  assertFails(ws.run(version, jsonCheck('tag')), /'version --version' printed '1\.4\.2', expected 'v9'/);
  for (const field of ['missing', 'count', 'empty']) {
    assertFails(ws.run(version, jsonCheck(field)), new RegExp(`^//t:smoke: cannot read string field '${field}' from pkg/package\\.json$`, 'm'));
  }
  assertFails(ws.run(version, jsonCheck('version', 'pkg/absent.json')), /cannot read string field 'version' from pkg\/absent\.json$/m);
});

test('fails when the executable is missing, empty or not executable', (t) => {
  const ws = workspace(t);
  assertFails(ws.run('bin/absent'), /^\/\/t:smoke: bin\/absent is missing or empty\n$/);
  assertFails(ws.run(ws.write('bin/empty', '', 0o755)), /bin\/empty is missing or empty/);
  fs.mkdirSync(path.join(ws.root, 'bin/dir'));
  assertFails(ws.run('bin/dir'), /bin\/dir is missing or empty/);
  assertFails(ws.run(ws.write('bin/plain', '#!/bin/sh\nexit 0\n')), /bin\/plain is not executable/);
});

test('runs a workspace-relative executable in a fresh, empty home with a minimal environment', (t) => {
  const ws = workspace(t);
  const report = path.join(ws.root, 'report');
  const probe = ws.tool(
    'bin/probe',
    [
      'out=$1',
      'printf "%s\\n" "PWD=$(pwd -P)" "HOME=$HOME" "XDG_STATE_HOME=$XDG_STATE_HOME" "TMPDIR=$TMPDIR" "PATH=$PATH" >"$out"',
      'printf "%s\\n" "SECRET=${SECRET-unset}" "SINDRI_WORKSPACE_ROOT=${SINDRI_WORKSPACE_ROOT-unset}" >>"$out"',
      'ls -A >>"$out"',
      'touch state',
    ].join('\n'),
  );
  assertPasses(ws.run(probe, { args: [report], env: { SECRET: 'leaked' } }), `probe ${report}`);

  const lines = fs.readFileSync(report, 'utf8').trimEnd().split('\n');
  const values = Object.fromEntries(lines.filter((l) => l.includes('=')).map((l) => l.split(/=(.*)/s).slice(0, 2)));
  const home = values.HOME;
  assert.match(home, new RegExp(`^${ws.tmp}/sindri-smoke\\.[^/]+/home$`));
  assert.deepEqual(values, {
    PWD: home,
    HOME: home,
    XDG_STATE_HOME: home,
    TMPDIR: home,
    PATH: '/usr/bin:/bin',
    SECRET: 'unset',
    SINDRI_WORKSPACE_ROOT: 'unset',
  });
  assert.deepEqual(
    lines.filter((l) => !l.includes('=')),
    [],
    'the home directory starts empty',
  );
  assert.deepEqual(fs.readdirSync(ws.tmp), [], 'the home directory is removed afterwards');
});
