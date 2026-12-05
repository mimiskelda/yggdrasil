import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { parseArgs } from 'node:util';
import { arePaired, compare, differingInputs, formatComment, matchSides, metricLabel, poolRounds, wallGatedScenarios } from './compare.ts';
import { scenarios, type BenchResult } from './scenarios.ts';

const usage = `Usage: bun apps/sindri/bench/compare-main.ts --base <json> --head <json> [options]

  --base <json>         a result of the base binary (repeat once per round)
  --head <json>         a result of the head binary (repeat once per round, in the
                        order of --base: a paired harness run's two results pair up)
  --wall-threshold <x>  relative wall-time increase that is a regression (default: 0.2)
  --rss-threshold <x>   relative peak-RSS increase that is a regression (default: 0.2)
  --wall-floor-ms <ms>  wall-time changes up to this many ms never count (default: 0)
  --base-sha <sha>      shown in the comment
  --head-sha <sha>      shown in the comment
  --comment <path>      write the Markdown comment here (default: stdout)
  --verdict <path>      write {"regression": bool, "regressions": [...]} here
`;

function fail(message: string): never {
  console.error(`bench-compare: ${message}`);
  process.exit(1);
}

function nonNegative(name: string, value: string | undefined, fallback: number): number {
  if (value === undefined) return fallback;
  const x = Number(value);
  if (!Number.isFinite(x) || x < 0) fail(`--${name} must be a non-negative number, got ${value}`);
  return x;
}

function write(path: string, contents: string): void {
  const p = resolve(path);
  mkdirSync(dirname(p), { recursive: true });
  writeFileSync(p, contents);
}

const read = (p: string) => JSON.parse(readFileSync(p, 'utf8')) as BenchResult;

function main(): void {
  const { values } = parseArgs({
    args: process.argv.slice(2),
    options: {
      base: { type: 'string', multiple: true },
      head: { type: 'string', multiple: true },
      'wall-threshold': { type: 'string' },
      'rss-threshold': { type: 'string' },
      'wall-floor-ms': { type: 'string' },
      'base-sha': { type: 'string' },
      'head-sha': { type: 'string' },
      comment: { type: 'string' },
      verdict: { type: 'string' },
      help: { type: 'boolean', short: 'h' },
    },
  });
  if (values.help) {
    process.stdout.write(usage);
    return;
  }
  if (!values.base?.length || !values.head?.length) fail('need at least one --base and one --head result');
  const baseRounds = values.base.map(read);
  const headRounds = values.head.map(read);
  const thresholds = {
    wall: nonNegative('wall-threshold', values['wall-threshold'], 0.2),
    rss: nonNegative('rss-threshold', values['rss-threshold'], 0.2),
    wallFloorMs: nonNegative('wall-floor-ms', values['wall-floor-ms'], 0),
  };

  const differing = differingInputs(baseRounds, headRounds);
  const wallGated = wallGatedScenarios(baseRounds, headRounds, scenarios);
  const ran = new Set([...baseRounds, ...headRounds].flatMap((r) => Object.keys(r.scenarios)));
  const wallNotGated =
    differing.length === 0
      ? []
      : scenarios
          .filter((s) => s.wallInputs !== undefined && ran.has(s.name) && !wallGated.has(s.name))
          .map((s) => ({ scenario: s.name, inputs: s.wallInputs! }));
  const paired = arePaired(baseRounds, headRounds);
  let comparison;
  try {
    matchSides(baseRounds, headRounds);
    comparison = compare(poolRounds(baseRounds), poolRounds(headRounds), thresholds, { gateWall: (s) => wallGated.has(s), paired });
  } catch (e) {
    fail((e as Error).message);
  }
  const first = headRounds[0]!;
  const comment = formatComment(comparison, {
    baseSha: values['base-sha'] ?? 'base',
    headSha: values['head-sha'] ?? 'head',
    thresholds,
    differing,
    wallNotGated,
    rounds: headRounds.length,
    paired,
    targets: first.fixture.targets,
    host: `${first.host.os}-${first.host.arch}, ${first.host.cpus} CPUs`,
  });
  if (values.comment) write(values.comment, comment);
  else process.stdout.write(comment);
  if (values.verdict) {
    const regressions = comparison.regressions.map((r) => `${r.scenario}: ${metricLabel(r.metric)} ${r.base} -> ${r.head}`);
    write(values.verdict, `${JSON.stringify({ regression: regressions.length > 0, regressions }, null, 2)}\n`);
  }
  for (const r of comparison.regressions) console.error(`bench-compare: regression in ${r.scenario}: ${metricLabel(r.metric)} ${r.base} -> ${r.head}`);
}

main();
