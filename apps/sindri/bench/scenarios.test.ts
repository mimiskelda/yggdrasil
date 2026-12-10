import assert from 'node:assert/strict';
import { describe, test } from 'node:test';
import {
  aggregateScenario,
  buildResult,
  CounterMismatchError,
  median,
  quantile,
  rejectedArgs,
  scenarios,
  selectScenarios,
  summarize,
  type Profile,
  type Scenario,
} from './scenarios.ts';

const build = scenarios.find((s) => s.name === 'warm-noop-build')!;
const launcher = scenarios.find((s) => s.name === 'launcher-startup')!;

const profile = (counters: Record<string, number>, analysis: number, rss: number): Profile => ({
  version: 1,
  command: 'build',
  counters,
  phases_ms: { analysis, execute: 1 },
  peak_rss_bytes: rss,
});

const counters = { targets: 10, action_cache_hits: 5, rule_eval_hits: 10, actions_executed: 0 };

describe('quantile', () => {
  test('interpolates between the nearest samples, whatever their order', () => {
    assert.equal(quantile([30, 10, 20, 40, 50], 0), 10);
    assert.equal(quantile([30, 10, 20, 40, 50], 0.5), 30);
    assert.equal(quantile([30, 10, 20, 40, 50], 0.1), 14);
    assert.equal(quantile([7], 0.1), 7);
    assert.throws(() => quantile([], 0.1));
  });
});

describe('summarize', () => {
  test('reports the median and the spread of the samples', () => {
    assert.deepEqual(summarize([30, 10, 20, 100]), { median: 25, min: 10, max: 100, mad: 10, samples: [30, 10, 20, 100] });
    assert.equal(median([3, 1, 2]), 2);
  });
});

describe('aggregateScenario', () => {
  test('reports counters once and phase medians', () => {
    const r = aggregateScenario(build, [
      { wallMs: 12, profile: profile(counters, 4, 100) },
      { wallMs: 10, profile: profile(counters, 2, 300) },
      { wallMs: 11, profile: profile(counters, 3, 200) },
    ]);
    assert.deepEqual(r.counters, counters);
    assert.equal(r.wall_ms.median, 11);
    assert.deepEqual(r.phases_ms, { analysis: 3, execute: 1 });
    assert.deepEqual(r.peak_rss_bytes, { median: 200, min: 100, max: 300, mad: 100, samples: [100, 300, 200] });
  });

  test('rejects runs whose counters differ', () => {
    assert.throws(
      () =>
        aggregateScenario(build, [
          { wallMs: 1, profile: profile(counters, 1, 1) },
          { wallMs: 1, profile: profile({ ...counters, actions_executed: 1 }, 1, 1) },
        ]),
      CounterMismatchError,
    );
  });

  test('rejects a run that did not exercise the scenario', () => {
    assert.throws(() => aggregateScenario(build, [{ wallMs: 1, profile: profile({ ...counters, action_cache_hits: 0 }, 1, 1) }]), /action_cache_hits/);
  });

  test('a scenario without a profile has wall time only', () => {
    const r = aggregateScenario(launcher, [{ wallMs: 5, profile: null }]);
    assert.deepEqual(r.counters, {});
    assert.equal(r.peak_rss_bytes, null);
    assert.deepEqual(r.phases_ms, {});
  });
});

describe('rejectedArgs', () => {
  const provides = scenarios.find((s) => s.name === 'cold-query-provides')!;
  const query = scenarios.find((s) => s.name === 'cold-query')!;
  const unknownFlag = { exitCode: 2, stderr: 'error: UnknownFlag\nUsage: sindri <command> ...\n' };

  test('skips a scenario whose first run hits an unknown flag', () => {
    assert.equal(rejectedArgs(provides, 0, unknownFlag), true);
  });

  test('skips warm-test-select on a binary without the test command', () => {
    const testSelect = scenarios.find((s) => s.name === 'warm-test-select')!;
    assert.equal(rejectedArgs(testSelect, 0, { exitCode: 2, stderr: 'error: UnknownCommand\nUsage:\n  sindri query ...\n' }), true);
  });

  test('skips a scenario whose first run hits a flag or command the binary names as unknown or as another command\'s', () => {
    for (const stderr of [
      'error: unknown flag `--provides`\nrun `sindri help query` for its usage\n',
      'error: unknown command `test`\nrun `sindri help` for usage\n',
      'error: `--affected` is not a flag of `sindri test`; it belongs to `sindri query`\nrun `sindri help test` for its usage\n',
    ]) {
      assert.equal(rejectedArgs(provides, 0, { exitCode: 2, stderr }), true);
    }
  });

  test('fails a scenario that does not opt in, or whose later run hits an unknown flag', () => {
    assert.equal(rejectedArgs(query, 0, unknownFlag), false);
    assert.equal(rejectedArgs(provides, 1, unknownFlag), false);
  });

  test('fails any other error', () => {
    assert.equal(rejectedArgs(provides, 0, { exitCode: 1, stderr: 'error: UnknownFlag\n' }), false);
    assert.equal(rejectedArgs(provides, 0, { exitCode: 2, stderr: 'error: MissingValue\n' }), false);
    assert.equal(rejectedArgs(provides, 0, { exitCode: 2, stderr: 'error: cannot load //l0/p0: UnknownFlagged\n' }), false);
    assert.equal(rejectedArgs(provides, 0, { exitCode: 2, stderr: 'error: cannot load //l0/p0: UnknownCommand\n' }), false);
    assert.equal(rejectedArgs(provides, 0, { exitCode: 2, stderr: 'error: cannot load //l0/p0: unknown flag `x`\n' }), false);
    assert.equal(rejectedArgs(provides, 0, { exitCode: 0, stderr: '' }), false);
  });
});

describe('selectScenarios', () => {
  test('defaults to every scenario in order and rejects unknown names', () => {
    assert.deepEqual(
      selectScenarios([]).map((s: Scenario) => s.name),
      [
        'cold-query',
        'cold-query-provides',
        'affected-query',
        'warm-test-select',
        'warm-noop-build',
        'rebuild-one-source',
        'rule-change-analysis',
        'launcher-startup',
      ],
    );
    assert.deepEqual(
      selectScenarios(['launcher-startup']).map((s) => s.name),
      ['launcher-startup'],
    );
    assert.throws(() => selectScenarios(['nope']), /unknown scenario/);
  });
});

test('the result JSON has a stable shape', () => {
  const r = buildResult(
    {
      sindri: { path: '/bin/sindri', sha256: 'ab' },
      host: { os: 'linux', arch: 'x64', cpus: 4 },
      fixture: { seed: 1, layers: 8, packages: 5, targets: 10, actions: 5, edges: 7, maxFanIn: 3, maxFanOut: 2 },
      runs: 1,
    },
    [['warm-noop-build', aggregateScenario(build, [{ wallMs: 10, profile: profile(counters, 2, 100) }])]],
  );
  const parsed = JSON.parse(JSON.stringify(r));
  assert.deepEqual(Object.keys(parsed), ['version', 'sindri', 'host', 'fixture', 'runs', 'scenarios']);
  assert.equal(parsed.version, 1);
  assert.deepEqual(Object.keys(parsed.scenarios['warm-noop-build']), ['description', 'args', 'wall_ms', 'peak_rss_bytes', 'phases_ms', 'counters']);
  assert.deepEqual(Object.keys(parsed.scenarios['warm-noop-build'].wall_ms), ['median', 'min', 'max', 'mad', 'samples']);
});
