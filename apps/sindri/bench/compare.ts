import { median, quantile, type BenchResult, type Scenario } from './scenarios.ts';

export interface PooledScenario {
  wallMs: number[];
  wallRounds: number[][];
  peakRssBytes: number[];
  phasesMs: Record<string, number>;
  counters: Record<string, number>;
}

export type Pooled = Record<string, PooledScenario>;

export class RoundMismatchError extends Error {}

function sameCounters(a: Record<string, number>, b: Record<string, number>): boolean {
  const ka = Object.keys(a).toSorted();
  const kb = Object.keys(b).toSorted();
  return ka.length === kb.length && ka.every((k, i) => k === kb[i] && a[k] === b[k]);
}

export function poolRounds(rounds: readonly BenchResult[]): Pooled {
  if (rounds.length === 0) throw new Error('no benchmark results');
  const first = rounds[0]!;
  const pooled: Pooled = {};
  for (const [name, s] of Object.entries(first.scenarios)) {
    pooled[name] = { wallMs: [], wallRounds: [], peakRssBytes: [], phasesMs: {}, counters: { ...s!.counters } };
  }
  const phaseRounds: Record<string, Record<string, number[]>> = {};
  for (const [i, r] of rounds.entries()) {
    if (JSON.stringify(r.fixture) !== JSON.stringify(first.fixture)) {
      throw new RoundMismatchError(`round ${i + 1} ran a different fixture than round 1`);
    }
    if (Object.keys(r.scenarios).toSorted().join() !== Object.keys(first.scenarios).toSorted().join()) {
      throw new RoundMismatchError(`round ${i + 1} ran different scenarios than round 1`);
    }
    for (const [name, s] of Object.entries(r.scenarios)) {
      const p = pooled[name]!;
      if (!sameCounters(p.counters, s!.counters)) {
        throw new RoundMismatchError(
          `${name}: counters of round ${i + 1} differ from round 1: ${JSON.stringify(s!.counters)} vs ${JSON.stringify(p.counters)}`,
        );
      }
      p.wallMs.push(...s!.wall_ms.samples);
      p.wallRounds.push([...s!.wall_ms.samples]);
      if (s!.peak_rss_bytes) p.peakRssBytes.push(...s!.peak_rss_bytes.samples);
      for (const [phase, ms] of Object.entries(s!.phases_ms)) ((phaseRounds[name] ??= {})[phase] ??= []).push(ms);
    }
  }
  for (const [name, phases] of Object.entries(phaseRounds)) {
    pooled[name]!.phasesMs = Object.fromEntries(Object.entries(phases).map(([phase, ms]) => [phase, median(ms)]));
  }
  return pooled;
}

export function matchSides(base: readonly BenchResult[], head: readonly BenchResult[]): void {
  if (base.length !== head.length) throw new RoundMismatchError(`base ran ${base.length} round(s), head ${head.length}`);
  const fixture = JSON.stringify(base[0]?.fixture);
  for (const [side, rounds] of [
    ['base', base],
    ['head', head],
  ] as const) {
    for (const [i, r] of rounds.entries()) {
      if (JSON.stringify(r.fixture) !== fixture) throw new RoundMismatchError(`${side} round ${i + 1} ran a different fixture than base round 1`);
      if (r.runs !== base[0]!.runs || r.quick_runs !== base[0]!.quick_runs) {
        throw new RoundMismatchError(`${side} round ${i + 1} ran ${r.runs}/${r.quick_runs} runs, base round 1 ${base[0]!.runs}/${base[0]!.quick_runs}`);
      }
    }
  }
}

export function arePaired(base: readonly BenchResult[], head: readonly BenchResult[]): boolean {
  return (
    base.length > 0 &&
    base.length === head.length &&
    base.every((b, i) => {
      const h = head[i]!;
      return b.pair?.side === 'base' && h.pair?.side === 'head' && b.pair.id === h.pair.id;
    })
  );
}

export function isGatedCounter(name: string): boolean {
  return !name.endsWith('_hits') && name !== 'targets' && name !== 'universe_targets';
}

export const wallQuantile = 0.1;

export function differingInputs(base: readonly BenchResult[], head: readonly BenchResult[], only?: readonly string[]): string[] {
  const all = [...base, ...head];
  const names = new Set(only ?? all.flatMap((r) => Object.keys(r.inputs ?? {})));
  const differing: string[] = [];
  if (only === undefined && new Set(all.map((r) => r.sindri.sha256)).size > 1) differing.push('Sindri binary');
  if (names.size === 0) differing.push('measured inputs (not recorded)');
  for (const name of [...names].toSorted()) {
    const values = all.map((r) => r.inputs?.[name]);
    if (values.some((v) => v === undefined) || new Set(values).size > 1) differing.push(name);
  }
  return differing;
}

export function wallGatedScenarios(
  base: readonly BenchResult[],
  head: readonly BenchResult[],
  scenarios: readonly Pick<Scenario, 'name' | 'wallInputs'>[],
): Set<string> {
  const anyDiffers = differingInputs(base, head).length > 0;
  const names = new Set([...base, ...head].flatMap((r) => Object.keys(r.scenarios)));
  const own = new Map(scenarios.map((s) => [s.name as string, s.wallInputs]));
  return new Set(
    [...names].filter((name) => {
      const inputs = own.get(name);
      return inputs === undefined ? anyDiffers : differingInputs(base, head, inputs).length > 0;
    }),
  );
}

export interface Thresholds {
  wall: number;
  rss: number;
  wallFloorMs: number;
}

export type Metric = { kind: 'wall' } | { kind: 'rss' } | { kind: 'phase'; name: string } | { kind: 'counter'; name: string };

export type Status = 'regression' | 'improvement' | 'unchanged' | 'changed' | 'added' | 'removed';

export interface Sampled {
  median: number;
  mad: number;
  runs: number;
}

export interface Row {
  scenario: string;
  metric: Metric;
  base: number | null;
  head: number | null;
  baseSampled: Sampled | null;
  headSampled: Sampled | null;
  status: Status;
  change?: number;
}

export interface CompareOptions {
  gateWall: (scenario: string) => boolean;
  paired?: boolean;
}

export interface Comparison {
  rows: Row[];
  regressions: Row[];
}

function mad(values: readonly number[]): number {
  const m = median(values);
  return median(values.map((v) => Math.abs(v - m)));
}

function relativeStatus(base: number, head: number, threshold: number, floor: number): Status {
  if (Math.abs(head - base) <= floor) return 'unchanged';
  if (head > base * (1 + threshold)) return 'regression';
  if (head < base * (1 - threshold)) return 'improvement';
  return 'unchanged';
}

const sampled = (values: readonly number[]): Sampled | null => (values.length > 0 ? { median: median(values), mad: mad(values), runs: values.length } : null);

function sampledRow(
  scenario: string,
  metric: Metric,
  base: number[],
  head: number[],
  rule: { statistic: (values: readonly number[]) => number; threshold: number; floor: number; gated: boolean },
): Row | null {
  if (base.length === 0 && head.length === 0) return null;
  const b = base.length > 0 ? rule.statistic(base) : null;
  const h = head.length > 0 ? rule.statistic(head) : null;
  let status: Status = b === null ? 'added' : h === null ? 'removed' : relativeStatus(b, h, rule.threshold, rule.floor);
  if (!rule.gated && (status === 'regression' || status === 'improvement')) status = 'changed';
  return { scenario, metric, base: b, head: h, baseSampled: sampled(base), headSampled: sampled(head), status };
}

export interface WallChange {
  relative: number;
  ms: number;
  consistent: (threshold: number) => boolean;
}

export function wallChange(base: readonly (readonly number[])[], head: readonly (readonly number[])[], paired: boolean): WallChange {
  if (paired) {
    if (base.length !== head.length || base.some((b, i) => b.length !== head[i]!.length)) {
      throw new RoundMismatchError('paired rounds ran different numbers of runs');
    }
    const logs = base.flatMap((b, i) => b.map((x, j) => Math.log(head[i]![j]! / x)));
    const diffs = base.flatMap((b, i) => b.map((x, j) => head[i]![j]! - x));
    return { relative: Math.exp(median(logs)) - 1, ms: median(diffs), consistent: () => true };
  }
  const b = quantile(base.flat(), wallQuantile);
  const h = quantile(head.flat(), wallQuantile);
  const relative = h / b - 1;
  const rounds = Math.min(base.length, head.length);
  const perRound = Array.from({ length: rounds }, (_, i) => quantile(head[i]!, wallQuantile) / quantile(base[i]!, wallQuantile) - 1);
  return {
    relative,
    ms: h - b,
    consistent: (threshold) => perRound.every((r) => (relative > 0 ? r > threshold : r < -threshold)),
  };
}

function wallRow(scenario: string, b: PooledScenario, h: PooledScenario, thresholds: Thresholds, gated: boolean, paired: boolean): Row | null {
  const row = sampledRow(scenario, { kind: 'wall' }, b.wallMs, h.wallMs, {
    statistic: paired ? median : (v) => quantile(v, wallQuantile),
    threshold: thresholds.wall,
    floor: thresholds.wallFloorMs,
    gated,
  });
  if (row === null || row.base === null || row.head === null) return row;
  const c = wallChange(b.wallRounds, h.wallRounds, paired);
  let status: Status = 'unchanged';
  if (Math.abs(c.ms) > thresholds.wallFloorMs && Math.abs(c.relative) > thresholds.wall && c.consistent(thresholds.wall)) {
    status = !gated ? 'changed' : c.relative > 0 ? 'regression' : 'improvement';
  }
  return { ...row, status, change: c.relative };
}

function exactRow(scenario: string, metric: Metric, base: number | undefined, head: number | undefined, gated: boolean): Row {
  let status: Status;
  if (base === undefined) status = 'added';
  else if (head === undefined) status = 'removed';
  else if (head === base) status = 'unchanged';
  else if (!gated) status = 'changed';
  else status = head > base ? 'regression' : 'improvement';
  return { scenario, metric, base: base ?? null, head: head ?? null, baseSampled: null, headSampled: null, status };
}

const union = (a: Record<string, unknown>, b: Record<string, unknown>) => [...new Set([...Object.keys(a), ...Object.keys(b)])];

export function compare(base: Pooled, head: Pooled, thresholds: Thresholds, options: CompareOptions = { gateWall: () => true }): Comparison {
  const rows: Row[] = [];
  for (const scenario of union(base, head)) {
    const b = base[scenario];
    const h = head[scenario];
    const empty: PooledScenario = { wallMs: [], wallRounds: [], peakRssBytes: [], phasesMs: {}, counters: {} };
    const bs = b ?? empty;
    const hs = h ?? empty;
    for (const row of [
      wallRow(scenario, bs, hs, thresholds, options.gateWall(scenario), options.paired ?? false),
      sampledRow(scenario, { kind: 'rss' }, bs.peakRssBytes, hs.peakRssBytes, { statistic: median, threshold: thresholds.rss, floor: 0, gated: true }),
    ]) {
      if (row) rows.push(row);
    }
    for (const name of union(bs.counters, hs.counters)) {
      rows.push(exactRow(scenario, { kind: 'counter', name }, bs.counters[name], hs.counters[name], isGatedCounter(name)));
    }
    for (const name of union(bs.phasesMs, hs.phasesMs)) {
      const bp = bs.phasesMs[name];
      const hp = hs.phasesMs[name];
      rows.push({
        scenario,
        metric: { kind: 'phase', name },
        base: bp ?? null,
        head: hp ?? null,
        baseSampled: null,
        headSampled: null,
        status: bp === undefined ? 'added' : hp === undefined ? 'removed' : 'unchanged',
      });
    }
  }
  return { rows, regressions: rows.filter((r) => r.status === 'regression') };
}

export const commentMarker = '<!-- sindri-bench -->';

export const signOffLabel = 'perf-regression-accepted';

export interface CommentContext {
  baseSha: string;
  headSha: string;
  thresholds: Thresholds;
  differing: readonly string[];
  wallNotGated?: readonly { scenario: string; inputs: readonly string[] }[];
  rounds: number;
  paired?: boolean;
  targets: number;
  host: string;
}

export function metricLabel(m: Metric): string {
  switch (m.kind) {
    case 'wall':
      return 'wall time';
    case 'rss':
      return 'peak RSS';
    case 'phase':
      return `phase \`${m.name}\``;
    case 'counter':
      return `\`${m.name}\``;
  }
}

const mib = (bytes: number) => `${(bytes / (1024 * 1024)).toFixed(1)} MiB`;
const ms = (x: number) => `${x.toFixed(1)} ms`;

function formatValue(m: Metric, v: number | null, spread: Sampled | null): string {
  if (v === null) return '–';
  switch (m.kind) {
    case 'wall':
      if (spread === null) return ms(v);
      return v === spread.median ? `${ms(v)} ± ${ms(spread.mad)}` : `${ms(v)} (median ${ms(spread.median)} ± ${ms(spread.mad)})`;
    case 'rss':
      return spread === null ? mib(v) : `${mib(v)} ± ${mib(spread.mad)}`;
    case 'phase':
      return ms(v);
    case 'counter':
      return String(v);
  }
}

function formatChange(r: Row): string {
  if (r.base === null || r.head === null) return '';
  if (r.metric.kind === 'counter') {
    const d = r.head - r.base;
    return d === 0 ? '0' : `${d > 0 ? '+' : ''}${d}`;
  }
  if (r.change !== undefined) return `${r.change >= 0 ? '+' : ''}${(r.change * 100).toFixed(1)}%`;
  if (r.base === 0) return r.head === 0 ? '0%' : '';
  const pct = ((r.head - r.base) / r.base) * 100;
  return `${pct >= 0 ? '+' : ''}${pct.toFixed(1)}%`;
}

const statusText: Record<Status, string> = {
  regression: '❌ regression',
  improvement: '✅ better',
  unchanged: '',
  changed: 'changed (not gated)',
  added: 'new in head',
  removed: 'not in head',
};

const pct = (x: number) => `${Math.round(x * 100)}%`;
const ordinal = (q: number) => `${Math.round(q * 100)}th`;
const short = (sha: string) => sha.slice(0, 12);

export function formatComment(c: Comparison, ctx: CommentContext): string {
  const lines = [commentMarker, '## Sindri benchmark: base against head', ''];
  if (c.regressions.length > 0) {
    lines.push(
      `**${c.regressions.length} regression${c.regressions.length === 1 ? '' : 's'}.** The performance gate fails until the owner adds the \`${signOffLabel}\` label. A new push removes the label.`,
      '',
      ...c.regressions.map(
        (r) =>
          `- \`${r.scenario}\`: ${metricLabel(r.metric)} ${formatValue(r.metric, r.base, null)} → ${formatValue(r.metric, r.head, null)} (${formatChange(r)})`,
      ),
    );
  } else {
    lines.push('**No regression.**');
  }
  lines.push('');
  if (ctx.differing.length === 0) {
    lines.push(
      '**Wall time not compared.** Base and head ran the same Sindri binary with the same launcher, launcher source hash, build rules and toolchain pins (`mise.toml`, `WORKSPACE.kdl`), so a wall-time difference can only be runner noise. ' +
        'The wall times are shown but not gated; counters and peak RSS are still gated.',
    );
  } else {
    lines.push(`Measured inputs that differ: ${ctx.differing.map((d) => `\`${d}\``).join(', ')}.`);
    for (const { scenario, inputs } of ctx.wallNotGated ?? []) {
      lines.push(
        '',
        `**\`${scenario}\` wall time not compared.** Base and head ran the same ${inputs.map((i) => `\`${i}\``).join(' and ')}, the only inputs its wall time is gated on, so a difference there can only be runner noise.`,
      );
    }
  }
  lines.push(
    '',
    `Base \`${short(ctx.baseSha)}\`, head \`${short(ctx.headSha)}\`, on ${ctx.host}. ${ctx.targets} targets; ${ctx.rounds} round${ctx.rounds === 1 ? '' : 's'} per binary. ` +
      (ctx.paired
        ? 'Each round alternates base and head run by run, and the wall-time change is the median of the head/base ratios of runs that ran next to each other, so a runner that is slow for minutes slows both sides alike. '
        : `The rounds were not paired run by run: the wall-time change compares the ${ordinal(wallQuantile)} percentile of all runs, and counts only when every round's own change agrees. `) +
      (ctx.paired
        ? 'Wall time shows the median ± median absolute deviation of the runs'
        : `Wall time shows the ${ordinal(wallQuantile)} percentile of the runs with the median ± median absolute deviation`) +
      '; peak RSS compares medians ± median absolute deviation. ' +
      `A regression is any gated counter that grows, or wall time worse by more than ${pct(ctx.thresholds.wall)} (and ${ctx.thresholds.wallFloorMs} ms) or peak RSS by more than ${pct(ctx.thresholds.rss)}; ` +
      'phase times, `*_hits` and `targets` are not gated.',
  );
  for (const scenario of new Set(c.rows.map((r) => r.scenario))) {
    const rows = c.rows.filter((x) => x.scenario === scenario);
    const wall = rows.find((r) => r.metric.kind === 'wall');
    const regressed = rows.some((r) => r.status === 'regression');
    const n = wall?.headSampled?.runs;
    const runs = n === undefined ? '' : ` (${n} run${n === 1 ? '' : 's'})`;
    const summary = `<code>${scenario}</code>${runs}${wall ? `: wall time ${formatChange(wall)}` : ''}${regressed ? ' ❌' : ''}`;
    lines.push('', `<details${regressed ? ' open' : ''}><summary>${summary}</summary>`, '', '| Metric | Base | Head | Change | |', '|:--|--:|--:|--:|:--|');
    for (const r of rows) {
      lines.push(
        `| ${metricLabel(r.metric)} | ${formatValue(r.metric, r.base, r.baseSampled)} | ${formatValue(r.metric, r.head, r.headSampled)} | ${formatChange(r)} | ${statusText[r.status]} |`,
      );
    }
    lines.push('', '</details>');
  }
  return `${lines.join('\n')}\n`;
}
