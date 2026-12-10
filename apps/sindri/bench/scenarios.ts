import type { FixtureStats } from './fixture.ts';

export type ScenarioName =
  | 'cold-query'
  | 'cold-query-provides'
  | 'affected-query'
  | 'warm-test-select'
  | 'warm-noop-build'
  | 'rebuild-one-source'
  | 'rule-change-analysis'
  | 'launcher-startup';

type Prepare = 'clear-caches' | 'none' | 'edit-source' | 'invalidate-rules';

export interface Scenario {
  name: ScenarioName;
  description: string;
  runner: 'sindri' | 'launcher';
  args: string[];
  prepare: Prepare;
  settle: boolean;
  expectNonZero: string[];
  quick: boolean;
  skipIfUnsupported?: boolean;
  wallInputs?: readonly string[];
}

export const scenarios: readonly Scenario[] = [
  {
    name: 'cold-query',
    description:
      'sindri query //... with no .sindri directory: workspace discovery, parse-only BUILD.kdl indexing of every package, and reading the declaration of each used rule (wildcards skip publish and serve targets).',
    runner: 'sindri',
    args: ['query', '//...'],
    prepare: 'clear-caches',
    settle: false,
    expectNonZero: ['targets', 'packages_indexed'],
    quick: true,
  },
  {
    name: 'cold-query-provides',
    description:
      "sindri query --provides DefaultInfo //... with no .sindri directory: cold-query plus reading every used rule's declared providers and filtering every target by them.",
    runner: 'sindri',
    args: ['query', '--provides', 'DefaultInfo', '//...'],
    prepare: 'clear-caches',
    settle: false,
    expectNonZero: ['targets', 'packages_indexed', 'rule_declarations_read'],
    quick: true,
    skipIfUnsupported: true,
  },
  {
    name: 'affected-query',
    description:
      'sindri query --affected=HEAD //... after one mid-layer source file changes against the committed fixture: git diff against the merge base, loading the dependency graph of every target and keeping those that depend on the changed file.',
    runner: 'sindri',
    args: ['query', '--affected=HEAD', '//...'],
    prepare: 'edit-source',
    settle: false,
    expectNonZero: ['targets', 'packages_indexed', 'packages_loaded'],
    quick: true,
  },
  {
    name: 'warm-test-select',
    description:
      "sindri test --allow-empty //... with every cache warm in a workspace without a test: picking the tests from the rules' declared providers, without evaluating a rule.",
    runner: 'sindri',
    args: ['test', '--allow-empty', '//...'],
    prepare: 'none',
    settle: true,
    skipIfUnsupported: true,
    expectNonZero: [],
    quick: false,
  },
  {
    name: 'warm-noop-build',
    description:
      'sindri build //... with every cache warm and nothing changed: graph load, stat-cache source checks, memoized rule evaluations and action cache hits.',
    runner: 'sindri',
    args: ['build', '//...'],
    prepare: 'none',
    settle: true,
    expectNonZero: ['action_cache_hits', 'rule_eval_hits'],
    quick: false,
  },
  {
    name: 'rebuild-one-source',
    description:
      'sindri build //... after one mid-layer source file changes: re-hashes that file, re-evaluates the targets whose inputs changed and re-runs the actions downstream of it.',
    runner: 'sindri',
    args: ['build', '//...'],
    prepare: 'edit-source',
    settle: true,
    expectNonZero: ['files_hashed', 'actions_executed'],
    quick: false,
  },
  {
    name: 'rule-change-analysis',
    description:
      'sindri build //... after the rule caches are dropped, as a rules_dir edit does: recompiles every rule with zig, recompiles their Wasm modules and re-runs every rule evaluation; actions still hit the action cache.',
    runner: 'sindri',
    args: ['build', '//...'],
    prepare: 'invalidate-rules',
    settle: true,
    expectNonZero: ['rule_compile_misses', 'module_compiles', 'rule_eval_misses'],
    quick: false,
  },
  {
    name: 'launcher-startup',
    description:
      "./sindri --help from the repository root with the binary under test in the launcher's cache: source hashing, binary lookup and process start.",
    runner: 'launcher',
    args: ['--help'],
    prepare: 'none',
    settle: false,
    expectNonZero: [],
    quick: true,
    wallInputs: ['sindri', 'mise.toml'],
  },
];

function scenarioNames(): ScenarioName[] {
  return scenarios.map((s) => s.name);
}

export function selectScenarios(names: readonly string[]): Scenario[] {
  if (names.length === 0) return [...scenarios];
  const unknown = names.filter((n) => !scenarios.some((s) => s.name === n));
  if (unknown.length > 0) throw new Error(`unknown scenario(s): ${unknown.join(', ')} (known: ${scenarioNames().join(', ')})`);
  return scenarios.filter((s) => names.includes(s.name));
}

export function rejectedArgs(scenario: Scenario, runIndex: number, run: { exitCode: number; stderr: string }): boolean {
  return (
    scenario.skipIfUnsupported === true &&
    runIndex === 0 &&
    run.exitCode === 2 &&
    /^error: (Unknown(Command|Flag)$|unknown (command|flag) `|`[^`]+` is not a flag of `)/m.test(run.stderr)
  );
}

export function editedSource(path: string, run: number): string {
  return `${path} edit ${run}\n`;
}

interface Spread {
  median: number;
  min: number;
  max: number;
  mad: number;
}

interface SampleSummary extends Spread {
  samples: number[];
}

export function median(values: readonly number[]): number {
  if (values.length === 0) throw new Error('median of no values');
  const s = values.toSorted((a, b) => a - b);
  const mid = Math.floor(s.length / 2);
  return s.length % 2 === 1 ? s[mid]! : (s[mid - 1]! + s[mid]!) / 2;
}

export function quantile(values: readonly number[], p: number): number {
  if (values.length === 0) throw new Error('quantile of no values');
  const s = values.toSorted((a, b) => a - b);
  const i = p * (s.length - 1);
  const lo = Math.floor(i);
  const hi = Math.ceil(i);
  return s[lo]! + (s[hi]! - s[lo]!) * (i - lo);
}

const round3 = (x: number) => Math.round(x * 1000) / 1000;

export function mad(values: readonly number[]): number {
  const m = median(values);
  return median(values.map((v) => Math.abs(v - m)));
}

export function summarize(values: readonly number[]): SampleSummary {
  const m = median(values);
  return {
    median: round3(m),
    min: round3(Math.min(...values)),
    max: round3(Math.max(...values)),
    mad: round3(mad(values)),
    samples: values.map(round3),
  };
}

export interface Profile {
  version: number;
  command: string;
  counters: Record<string, number>;
  phases_ms: Record<string, number>;
  peak_rss_bytes: number;
}

export interface RunSample {
  wallMs: number;
  profile: Profile | null;
}

export interface ScenarioResult {
  description: string;
  args: string[];
  wall_ms: SampleSummary;
  peak_rss_bytes: SampleSummary | null;
  phases_ms: Record<string, number>;
  counters: Record<string, number>;
}

export class CounterMismatchError extends Error {}

export function sameCounters(a: Record<string, number>, b: Record<string, number>): boolean {
  const ka = Object.keys(a).toSorted();
  const kb = Object.keys(b).toSorted();
  return ka.length === kb.length && ka.every((k, i) => k === kb[i] && a[k] === b[k]);
}

export function aggregateScenario(scenario: Scenario, runs: readonly RunSample[]): ScenarioResult {
  if (runs.length === 0) throw new Error(`${scenario.name}: no runs`);
  const profiles = runs.map((r) => r.profile).filter((p): p is Profile => p !== null);
  const counters = profiles[0]?.counters ?? {};
  for (const [i, p] of profiles.entries()) {
    if (!sameCounters(counters, p.counters)) {
      throw new CounterMismatchError(
        `${scenario.name}: counters of run ${i + 1} differ from run 1: ${JSON.stringify(p.counters)} vs ${JSON.stringify(counters)}`,
      );
    }
  }
  const zero = scenario.expectNonZero.filter((k) => !(counters[k]! > 0));
  if (profiles.length > 0 && zero.length > 0) {
    throw new Error(`${scenario.name}: expected non-zero ${zero.join(', ')}; counters: ${JSON.stringify(counters)}`);
  }
  const phaseNames = profiles.length > 0 ? Object.keys(profiles[0]!.phases_ms) : [];
  const rss = profiles.length > 0 ? summarize(profiles.map((p) => p.peak_rss_bytes)) : null;
  return {
    description: scenario.description,
    args: scenario.args,
    wall_ms: summarize(runs.map((r) => r.wallMs)),
    peak_rss_bytes: rss,
    phases_ms: Object.fromEntries(phaseNames.map((n) => [n, round3(median(profiles.map((p) => p.phases_ms[n] ?? 0)))])),
    counters: { ...counters },
  };
}

const resultVersion = 1;

export interface BenchResult {
  version: number;
  sindri: { path: string; sha256: string };
  host: { os: string; arch: string; cpus: number };
  fixture: FixtureStats;
  runs: number;
  quick_runs?: number;
  inputs?: Record<string, string>;
  pair?: { id: string; side: 'base' | 'head' };
  scenarios: Partial<Record<ScenarioName, ScenarioResult>>;
}

export function buildResult(input: Omit<BenchResult, 'version' | 'scenarios'>, results: ReadonlyArray<[ScenarioName, ScenarioResult]>): BenchResult {
  return { version: resultVersion, ...input, scenarios: Object.fromEntries(results) };
}

export function formatSummary(result: BenchResult): string {
  const rows = Object.entries(result.scenarios).map(([name, r]) => {
    const rss = r.peak_rss_bytes ? `${(r.peak_rss_bytes.median / (1024 * 1024)).toFixed(1)} MiB` : '-';
    return `${name.padEnd(22)} ${r.wall_ms.median.toFixed(1).padStart(10)} ms  ±${r.wall_ms.mad.toFixed(1).padStart(7)} ms  ${rss.padStart(10)}`;
  });
  return [`${'scenario'.padEnd(22)} ${'median'.padStart(13)}  ${'mad'.padStart(10)}  ${'peak rss'.padStart(10)}`, ...rows].join('\n');
}
