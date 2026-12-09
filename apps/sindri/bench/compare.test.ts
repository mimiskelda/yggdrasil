import assert from 'node:assert/strict';
import { describe, test } from 'node:test';
import {
  arePaired,
  commentMarker,
  compare,
  differingInputs,
  formatComment,
  isGatedCounter,
  matchSides,
  poolRounds,
  RoundMismatchError,
  signOffLabel,
  type Pooled,
  wallChange,
  wallGatedScenarios,
} from './compare.ts';
import { scenarios, summarize, type BenchResult, type ScenarioResult } from './scenarios.ts';

const fixture = { seed: 1, layers: 8, packages: 5, targets: 10, actions: 5, edges: 7, maxFanIn: 3, maxFanOut: 2 };

function scenario(wall: number[], rss: number[], counters: Record<string, number>, analysis = 5): ScenarioResult {
  return {
    description: 'd',
    args: ['build', '//...'],
    wall_ms: summarize(wall),
    peak_rss_bytes: summarize(rss),
    phases_ms: { analysis },
    counters,
  };
}

function result(results: BenchResult['scenarios']): BenchResult {
  return {
    version: 1,
    sindri: { path: '/s', sha256: 'ab' },
    host: { os: 'linux', arch: 'x64', cpus: 4 },
    fixture,
    runs: 2,
    scenarios: results,
  };
}

const counters = { targets: 10, actions_executed: 0, action_cache_hits: 5, files_hashed: 0 };
const thresholds = { wall: 0.2, rss: 0.2, wallFloorMs: 0 };

function pooled(wall: number[], rss: number[], c: Record<string, number> = counters): Pooled {
  return { 'warm-noop-build': { wallMs: wall, wallRounds: [wall], peakRssBytes: rss, phasesMs: { analysis: 5 }, counters: c } };
}

describe('poolRounds', () => {
  test('pools the samples of every round and takes the median of the phase medians', () => {
    const p = poolRounds([
      result({ 'warm-noop-build': scenario([10, 12], [100, 110], counters, 4) }),
      result({ 'warm-noop-build': scenario([11, 13], [105, 115], counters, 8) }),
    ]);
    assert.deepEqual(p['warm-noop-build'], {
      wallMs: [10, 12, 11, 13],
      wallRounds: [
        [10, 12],
        [11, 13],
      ],
      peakRssBytes: [100, 110, 105, 115],
      phasesMs: { analysis: 6 },
      counters,
    });
  });

  test('rejects rounds whose counters differ', () => {
    assert.throws(
      () =>
        poolRounds([
          result({ 'warm-noop-build': scenario([1], [1], counters) }),
          result({ 'warm-noop-build': scenario([1], [1], { ...counters, files_hashed: 1 }) }),
        ]),
      RoundMismatchError,
    );
  });

  test('rejects rounds of a different fixture or scenario set', () => {
    const a = result({ 'warm-noop-build': scenario([1], [1], counters) });
    assert.throws(() => poolRounds([a, { ...a, fixture: { ...fixture, seed: 2 } }]), RoundMismatchError);
    assert.throws(() => poolRounds([a, result({})]), RoundMismatchError);
  });
});

describe('compare', () => {
  test('equal results have no regression', () => {
    const c = compare(pooled([100, 101], [50, 50]), pooled([100, 101], [50, 50]), thresholds);
    assert.deepEqual(c.regressions, []);
    assert.ok(c.rows.every((r) => r.status === 'unchanged'));
  });

  test('a gated counter that grows by one is a regression', () => {
    const c = compare(pooled([100], [50]), pooled([100], [50], { ...counters, files_hashed: 1 }), thresholds);
    assert.deepEqual(
      c.regressions.map((r) => r.metric),
      [{ kind: 'counter', name: 'files_hashed' }],
    );
  });

  test('a gated counter that shrinks is an improvement', () => {
    const c = compare(pooled([100], [50], { ...counters, actions_executed: 3 }), pooled([100], [50]), thresholds);
    assert.deepEqual(c.regressions, []);
    assert.equal(c.rows.find((r) => r.metric.kind === 'counter' && r.metric.name === 'actions_executed')!.status, 'improvement');
  });

  test('hit counters and the target count are reported but not gated', () => {
    assert.equal(isGatedCounter('action_cache_hits'), false);
    assert.equal(isGatedCounter('targets'), false);
    assert.equal(isGatedCounter('rule_eval_misses'), true);
    const c = compare(pooled([100], [50]), pooled([100], [50], { ...counters, action_cache_hits: 2, targets: 11 }), thresholds);
    assert.deepEqual(c.regressions, []);
    assert.deepEqual(
      c.rows.filter((r) => r.status === 'changed').map((r) => r.metric),
      [
        { kind: 'counter', name: 'targets' },
        { kind: 'counter', name: 'action_cache_hits' },
      ],
    );
  });

  test('wall time and peak RSS regress only beyond their threshold', () => {
    const within = compare(pooled([100, 100], [100]), pooled([119, 120], [119]), thresholds);
    assert.deepEqual(within.regressions, []);
    const beyond = compare(pooled([100, 100], [100]), pooled([121, 121], [121]), thresholds);
    assert.deepEqual(
      beyond.regressions.map((r) => r.metric.kind),
      ['wall', 'rss'],
    );
    const faster = compare(pooled([100], [100]), pooled([70], [100]), thresholds);
    assert.equal(faster.rows.find((r) => r.metric.kind === 'wall')!.status, 'improvement');
  });

  test('a wall-time change within the floor never counts', () => {
    const floored = { ...thresholds, wallFloorMs: 5 };
    assert.deepEqual(compare(pooled([10], [1]), pooled([14], [1]), floored).regressions, []);
    assert.equal(compare(pooled([10], [1]), pooled([6], [1]), floored).rows.find((r) => r.metric.kind === 'wall')!.status, 'unchanged');
    assert.deepEqual(
      compare(pooled([10], [1]), pooled([16], [1]), floored).regressions.map((r) => r.metric.kind),
      ['wall'],
    );
  });

  test('the wall time compares the fastest runs, so runs slowed by a busy runner do not regress', () => {
    const base = Array.from({ length: 20 }, () => 100);
    const noisyHead = [...Array.from({ length: 12 }, () => 100), ...Array.from({ length: 8 }, () => 300)];
    assert.deepEqual(compare(pooled(base, [50]), pooled(noisyHead, [50]), thresholds).regressions, []);
    const slowerHead = base.map((x) => x * 1.3);
    assert.deepEqual(
      compare(pooled(base, [50]), pooled(slowerHead, [50]), thresholds).regressions.map((r) => r.metric.kind),
      ['wall'],
    );
  });

  test('one lucky fast run of the base does not make the head regress', () => {
    const base = [60, ...Array.from({ length: 19 }, () => 100)];
    const head = Array.from({ length: 20 }, () => 100);
    assert.deepEqual(compare(pooled(base, [50]), pooled(head, [50]), thresholds).regressions, []);
  });

  test('with the wall time not gated, a wall-time change is reported but counters and peak RSS still regress', () => {
    const c = compare(pooled([100], [100]), pooled([200], [150], { ...counters, files_hashed: 1 }), thresholds, { gateWall: () => false });
    assert.equal(c.rows.find((r) => r.metric.kind === 'wall')!.status, 'changed');
    assert.deepEqual(
      c.regressions.map((r) => r.metric.kind),
      ['rss', 'counter'],
    );
  });

  test('a scenario or counter on one side only is reported, not gated', () => {
    const head: Pooled = {
      ...pooled([1], [1], { ...counters, new_counter: 4 }),
      'cold-query': { wallMs: [1], wallRounds: [[1]], peakRssBytes: [1], phasesMs: {}, counters: {} },
    };
    const c = compare(pooled([1], [1]), head, thresholds);
    assert.deepEqual(c.regressions, []);
    assert.equal(c.rows.find((r) => r.metric.kind === 'counter' && r.metric.name === 'new_counter')!.status, 'added');
    assert.ok(c.rows.filter((r) => r.scenario === 'cold-query').every((r) => r.status === 'added'));
  });
});

const rounds = (wallRounds: number[][]): Pooled => ({
  'warm-noop-build': { wallMs: wallRounds.flat(), wallRounds, peakRssBytes: [50], phasesMs: {}, counters },
});
const wallStatus = (c: ReturnType<typeof compare>) => c.rows.find((r) => r.metric.kind === 'wall')!.status;

describe('paired rounds', () => {
  test('compare run by run, so a runner that changes speed between rounds does not regress', () => {
    const base = [
      [100, 100, 100, 100],
      [150, 150, 150, 150],
    ];
    const same = base.map((r) => r.map((x) => x * 1.05));
    assert.equal(wallStatus(compare(rounds(base), rounds(same), thresholds, { gateWall: () => true, paired: true })), 'unchanged');
    const slower = base.map((r) => r.map((x) => x * 1.3));
    const c = compare(rounds(base), rounds(slower), thresholds, { gateWall: () => true, paired: true });
    assert.equal(wallStatus(c), 'regression');
    const wall = c.rows.find((r) => r.metric.kind === 'wall')!;
    assert.ok(Math.abs(wall.change! - 0.3) < 1e-9);
    assert.deepEqual([wall.base, wall.head], [125, 162.5]);
  });

  test('take the median of the pairs, so a few runs a busy runner slowed on one side do not regress', () => {
    const base = [[100, 100, 100, 100, 100]];
    const head = [[100, 300, 100, 290, 100]];
    assert.equal(wallStatus(compare(rounds(base), rounds(head), thresholds, { gateWall: () => true, paired: true })), 'unchanged');
  });

  test('keep the floor in milliseconds', () => {
    const c = compare(rounds([[10, 10]]), rounds([[14, 14]]), { ...thresholds, wallFloorMs: 5 }, { gateWall: () => true, paired: true });
    assert.equal(wallStatus(c), 'unchanged');
  });

  test('must have the same number of runs on both sides', () => {
    assert.throws(() => wallChange([[1, 2]], [[1]], true), RoundMismatchError);
  });
});

describe('unpaired rounds', () => {
  test('regress only when every round agrees, so one side running a round on a faster machine does not regress', () => {
    const fastBaseRound = compare(
      rounds([
        [100, 100],
        [130, 130],
      ]),
      rounds([
        [130, 130],
        [130, 130],
      ]),
      thresholds,
    );
    assert.equal(wallStatus(fastBaseRound), 'unchanged');
    const everyRound = compare(rounds([[100], [100]]), rounds([[130], [125]]), thresholds);
    assert.equal(wallStatus(everyRound), 'regression');
  });
});

describe('matchSides', () => {
  const r = result({ 'warm-noop-build': scenario([1], [1], counters) });

  test('accepts sides with the same fixture, runs and round count', () => {
    matchSides([r, r], [r, { ...r }]);
  });

  test('rejects a different round count, fixture or number of runs', () => {
    assert.throws(() => matchSides([r, r], [r]), RoundMismatchError);
    assert.throws(() => matchSides([r], [{ ...r, fixture: { ...fixture, targets: 11 } }]), RoundMismatchError);
    assert.throws(() => matchSides([r], [{ ...r, runs: 3 }]), RoundMismatchError);
    assert.throws(() => matchSides([r], [{ ...r, quick_runs: 30 }]), RoundMismatchError);
  });
});

describe('arePaired', () => {
  const r = result({});
  const side = (id: string, s: 'base' | 'head'): BenchResult => ({ ...r, pair: { id, side: s } });

  test('pairs rounds of one harness run, in order', () => {
    assert.equal(arePaired([side('a', 'base'), side('b', 'base')], [side('a', 'head'), side('b', 'head')]), true);
  });

  test('does not pair rounds of separate runs, unrecorded pairs or swapped sides', () => {
    assert.equal(arePaired([side('a', 'base'), side('b', 'base')], [side('b', 'head'), side('a', 'head')]), false);
    assert.equal(arePaired([r], [r]), false);
    assert.equal(arePaired([side('a', 'head')], [side('a', 'base')]), false);
  });
});

describe('a scenario the base binary skips', () => {
  test('pools on both sides and is reported as new in head, not as a regression', () => {
    const query = scenario([5], [50], { targets: 10, packages_indexed: 5 });
    const provides = scenario([6], [50], { targets: 10, packages_indexed: 5, rule_declarations_read: 2 });
    const base = poolRounds([result({ 'cold-query': query }), result({ 'cold-query': query })]);
    const head = poolRounds([
      result({ 'cold-query': query, 'cold-query-provides': provides }),
      result({ 'cold-query': query, 'cold-query-provides': provides }),
    ]);
    const c = compare(base, head, thresholds);
    assert.deepEqual(c.regressions, []);
    const rows = c.rows.filter((r) => r.scenario === 'cold-query-provides');
    assert.ok(rows.length > 0 && rows.every((r) => r.status === 'added'));
    assert.match(
      formatComment(c, { baseSha: 'a', headSha: 'b', thresholds, differing: ['Sindri binary'], rounds: 2, targets: 10, host: 'h' }),
      /`rule_declarations_read` \| – \| 2 \| {2}\| new in head/,
    );
  });
});

describe('differingInputs', () => {
  const inputs = { 'launcher source hash': 'h1', sindri: 'l1', 'libs/zig/build-rules': 'r1' };
  const withInputs = (i: Record<string, string> | undefined, sha256 = 'ab'): BenchResult => ({ ...result({}), sindri: { path: '/s', sha256 }, inputs: i });

  test('is empty when every round of both sides ran the same binary and inputs', () => {
    assert.deepEqual(differingInputs([withInputs(inputs), withInputs(inputs)], [withInputs(inputs), withInputs({ ...inputs })]), []);
  });

  test('names a different binary or input', () => {
    assert.deepEqual(differingInputs([withInputs(inputs)], [withInputs(inputs, 'cd')]), ['Sindri binary']);
    assert.deepEqual(differingInputs([withInputs(inputs)], [withInputs({ ...inputs, 'libs/zig/build-rules': 'r2' })]), ['libs/zig/build-rules']);
  });

  test('counts an input only one round records, or none recorded, as differing', () => {
    assert.deepEqual(differingInputs([withInputs(inputs)], [withInputs({ ...inputs, 'mise.toml': 'm' })]), ['mise.toml']);
    assert.notDeepEqual(differingInputs([withInputs(undefined)], [withInputs(undefined)]), []);
    assert.notDeepEqual(differingInputs([withInputs({})], [withInputs({})]), []);
  });
});

describe('launcher-startup wall time', () => {
  const inputs = { 'launcher source hash': 'h1', sindri: 'l1', 'mise.toml': 'm1', 'WORKSPACE.kdl': 'w1', 'libs/zig/build-rules': 'r1' };
  const launcher = (wall: number[]) => ({ ...scenario(wall, [1], {}), args: ['--help'] });
  const side = (sha256: string, i: Record<string, string>, launcherWall: number[], queryWall: number[]): BenchResult => ({
    ...result({ 'launcher-startup': launcher(launcherWall), 'cold-query': scenario(queryWall, [50], { targets: 10, packages_indexed: 5 }) }),
    sindri: { path: '/s', sha256 },
    inputs: i,
  });
  const run = (base: BenchResult, head: BenchResult) =>
    compare(
      poolRounds([base]),
      poolRounds([head]),
      { ...thresholds, wallFloorMs: 5 },
      { gateWall: (s) => wallGatedScenarios([base], [head], scenarios).has(s) },
    );
  const status = (c: ReturnType<typeof compare>, name: string) => c.rows.find((r) => r.scenario === name && r.metric.kind === 'wall')!.status;

  test('is not gated when only the binary and the sources it hashes differ, while the other scenarios are', () => {
    const changed = { ...inputs, 'launcher source hash': 'h2', 'libs/zig/build-rules': 'r2' };
    const c = run(side('ab', inputs, [39, 45], [30, 31]), side('cd', changed, [53.6, 60], [40, 41]));
    assert.equal(status(c, 'launcher-startup'), 'changed');
    assert.deepEqual(
      c.regressions.map((r) => r.scenario),
      ['cold-query'],
    );
  });

  test('is gated when the launcher or the pins it reads differ, so a slower launcher regresses', () => {
    for (const changed of [
      { ...inputs, sindri: 'l2' },
      { ...inputs, 'mise.toml': 'm2' },
    ]) {
      const c = run(side('ab', inputs, [35, 36], [30, 31]), side('ab', changed, [50, 51], [30, 31]));
      assert.equal(status(c, 'launcher-startup'), 'regression');
      assert.deepEqual(
        c.regressions.map((r) => r.scenario),
        ['launcher-startup'],
      );
    }
  });

  test('is gated when a round does not record the launcher', () => {
    const { sindri: _, ...withoutLauncher } = inputs;
    assert.ok(wallGatedScenarios([side('ab', inputs, [1], [1])], [side('ab', withoutLauncher, [1], [1])], scenarios).has('launcher-startup'));
  });

  test('nothing is gated when every input agrees', () => {
    assert.deepEqual([...wallGatedScenarios([side('ab', inputs, [1], [1])], [side('ab', { ...inputs }, [1], [1])], scenarios)], []);
  });
});

describe('formatComment', () => {
  const ctx = {
    baseSha: 'a'.repeat(40),
    headSha: 'b'.repeat(40),
    thresholds,
    differing: ['Sindri binary'],
    rounds: 2,
    targets: 3000,
    host: 'linux-x64, 4 CPUs',
  };

  test('starts with the marker the workflow finds the comment by and lists every metric', () => {
    const md = formatComment(compare(pooled([100], [1048576]), pooled([100], [1048576]), thresholds), ctx);
    assert.ok(md.startsWith(`${commentMarker}\n`));
    assert.match(md, /No regression/);
    for (const m of ['wall time', 'peak RSS', '`files_hashed`', '`action_cache_hits`', 'phase `analysis`']) assert.ok(md.includes(`| ${m} |`), m);
    assert.match(md, /\| peak RSS \| 1\.0 MiB ± 0\.0 MiB \| 1\.0 MiB ± 0\.0 MiB \| \+0\.0% \|/);
  });

  test('names the regressions and the sign-off label, and opens the regressed scenario', () => {
    const md = formatComment(compare(pooled([100], [50]), pooled([150], [50], { ...counters, files_hashed: 2 }), thresholds), ctx);
    assert.match(md, /\*\*2 regressions\.\*\*/);
    assert.ok(md.includes(`\`${signOffLabel}\``));
    assert.match(md, /- `warm-noop-build`: wall time 100\.0 ms → 150\.0 ms \(\+50\.0%\)/);
    assert.match(md, /- `warm-noop-build`: `files_hashed` 0 → 2 \(\+2\)/);
    assert.match(md, /<details open><summary><code>warm-noop-build<\/code> \(1 run\): wall time \+50\.0% ❌<\/summary>/);
  });

  test('shows the compared wall time with the median and spread, and the inputs that differ', () => {
    const md = formatComment(compare(pooled([10, 12, 20], [1]), pooled([10, 12, 20], [1]), thresholds), ctx);
    assert.match(md, /\| wall time \| 10\.4 ms \(median 12\.0 ms ± 2\.0 ms\) \|/);
    assert.match(md, /Measured inputs that differ: `Sindri binary`\./);
    assert.doesNotMatch(md, /Wall time not compared/);
  });

  test('says how the wall time was compared', () => {
    const c = compare(pooled([100], [1]), pooled([100], [1]), thresholds);
    assert.match(formatComment(c, { ...ctx, paired: true }), /Each round alternates base and head run by run/);
    assert.match(formatComment(c, ctx), /The rounds were not paired run by run/);
  });

  test('says when the wall time was not compared because nothing measured changed', () => {
    const c = compare(pooled([100], [1]), pooled([150], [1]), thresholds, { gateWall: () => false });
    const md = formatComment(c, { ...ctx, differing: [] });
    assert.match(md, /\*\*No regression\.\*\*/);
    assert.match(md, /\*\*Wall time not compared\.\*\* Base and head ran the same Sindri binary/);
    assert.match(md, /\| wall time \| .* \| \+50\.0% \| changed \(not gated\) \|/);
  });

  test('names a scenario whose wall time was not compared although other inputs differ', () => {
    const md = formatComment(compare(pooled([100], [1]), pooled([100], [1]), thresholds), {
      ...ctx,
      wallNotGated: [{ scenario: 'launcher-startup', inputs: ['sindri', 'mise.toml'] }],
    });
    assert.match(md, /Measured inputs that differ: `Sindri binary`\./);
    assert.match(md, /\*\*`launcher-startup` wall time not compared\.\*\* Base and head ran the same `sindri` and `mise\.toml`/);
  });
});
