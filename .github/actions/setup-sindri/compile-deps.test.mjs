import { test } from 'node:test';
import assert from 'node:assert/strict';
import { parseSelections, compilingTargets, decideCompileDeps } from './compile-deps.mjs';

const node = (label, rule, deps = []) => {
  const [pkg, name] = label.slice(2).split(':');
  return { label, package: pkg, name, rule, deps, tags: [], attrs: {} };
};

const sindriTestGraph = {
  roots: ['//apps/sindri:test'],
  targets: [
    node('//apps/sindri:sindri', 'zig_binary', ['//libs/zig/kdl:lib']),
    node('//libs/zig/kdl:lib', 'zig_library'),
    node('//apps/sindri:test', 'zig_test', ['//apps/sindri:sindri']),
  ],
};

const fmtOnlyGraph = {
  roots: ['//apps/sindri:fmt-check', '//libs/rust/library-fixture:test'],
  targets: [node('//apps/sindri:fmt-check', 'zig_fmt'), node('//libs/rust/library-fixture:test', 'rust_test')],
};

const emptyGraph = { roots: [], targets: [] };

test('parseSelections splits one selection per line and skips blanks and comments', () => {
  assert.deepEqual(parseSelections('--provides TestInfo //...\n\n  --provides CheckInfo   --affected //...  \n# note\n'), [
    ['--provides', 'TestInfo', '//...'],
    ['--provides', 'CheckInfo', '--affected', '//...'],
  ]);
  assert.deepEqual(parseSelections(''), []);
  assert.deepEqual(parseSelections(undefined), []);
});

test('a selection whose graph reaches the Sindri binary needs the compile deps', () => {
  assert.deepEqual(compilingTargets(sindriTestGraph), ['//apps/sindri:sindri', '//apps/sindri:test']);
  const decision = decideCompileDeps([['--provides', 'TestInfo', '--affected', '//...']], () => sindriTestGraph);
  assert.equal(decision.needed, true);
  assert.match(decision.reason, /\/\/apps\/sindri:test/);
});

test('a target that depends on Sindri from another package still needs them', () => {
  const graph = {
    roots: ['//tools/e2e:test'],
    targets: [
      node('//tools/e2e:test', 'bun_test', ['//apps/sindri:native']),
      node('//apps/sindri:native', 'zig_compile', ['//apps/sindri:sindri']),
      node('//apps/sindri:sindri', 'zig_binary'),
    ],
  };
  assert.equal(decideCompileDeps([['//tools/e2e:test']], () => graph).needed, true);
});

test('zig fmt on the Sindri sources and unrelated targets do not need them', () => {
  assert.deepEqual(compilingTargets(fmtOnlyGraph), []);
  const decision = decideCompileDeps(
    [
      ['--provides', 'CheckInfo', '//...'],
      ['--provides', 'TestInfo', '--affected', '//...'],
    ],
    (selectors) => (selectors.includes('--affected') ? fmtOnlyGraph : emptyGraph),
  );
  assert.deepEqual(decision, { needed: false, reason: 'no selected target compiles a Wasmtime host' });
});

test('the zig_fmt_check target of Sindri does not need them', () => {
  const graph = {
    roots: ['//apps/sindri:fmt-check'],
    targets: [node('//apps/sindri:fmt-check', 'zig_fmt_check')],
  };
  assert.deepEqual(compilingTargets(graph), []);
  assert.equal(decideCompileDeps([['--provides', 'CheckInfo', '//...']], () => graph).needed, false);
});

test('an empty selection list or empty graphs do not need them', () => {
  assert.equal(decideCompileDeps([], () => sindriTestGraph).needed, false);
  assert.equal(decideCompileDeps([['--provides', 'TestInfo', '--provides', 'CheckInfo', '//...']], () => emptyGraph).needed, false);
});

test('any selection that compiles Sindri decides it, in any position', () => {
  const graphs = [emptyGraph, fmtOnlyGraph, sindriTestGraph];
  const decision = decideCompileDeps([['a'], ['b'], ['c']], () => graphs.shift());
  assert.equal(decision.needed, true);
});

test('a failed query installs the compile deps rather than risk a failing job', () => {
  const decision = decideCompileDeps([['--provides', 'TestInfo', '--provides', 'CheckInfo', '//...']], () => {
    throw new Error('exit 1');
  });
  assert.equal(decision.needed, true);
  assert.match(decision.reason, /exit 1/);
});
