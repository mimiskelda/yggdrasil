import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { after, describe, test } from 'node:test';
import { summarize, type BenchResult } from './scenarios.ts';

const fixture = { seed: 1, layers: 8, packages: 5, targets: 10, actions: 5, edges: 7, maxFanIn: 3, maxFanOut: 2 };

function result(overrides: Partial<BenchResult> = {}): BenchResult {
  return {
    version: 1,
    sindri: { path: '/s', sha256: 'ab' },
    host: { os: 'linux', arch: 'x64', cpus: 4 },
    fixture,
    runs: 2,
    scenarios: {
      'warm-noop-build': {
        description: 'd',
        args: ['build', '//...'],
        wall_ms: summarize([10, 11]),
        peak_rss_bytes: summarize([100, 100]),
        phases_ms: { analysis: 5 },
        counters: { targets: 10, actions_executed: 0 },
      },
    },
    ...overrides,
  };
}

const dir = mkdtempSync(join(tmpdir(), 'compare-main-'));
after(() => rmSync(dir, { recursive: true, force: true }));
let n = 0;

function file(r: BenchResult): string {
  const p = join(dir, `r${n++}.json`);
  writeFileSync(p, JSON.stringify(r));
  return p;
}

function compareMain(base: BenchResult[], head: BenchResult[]) {
  const args = [...base.flatMap((r) => ['--base', file(r)]), ...head.flatMap((r) => ['--head', file(r)])];
  return spawnSync(process.execPath, [join(import.meta.dirname, 'compare-main.ts'), ...args], { encoding: 'utf8' });
}

describe('compare-main', () => {
  test('compares sides that ran the same fixture, runs and round count', () => {
    const r = compareMain([result(), result()], [result(), result()]);
    assert.equal(r.status, 0, r.stderr);
  });

  test('fails when the sides ran a different fixture, number of runs or round count', () => {
    for (const [base, head, message] of [
      [[result()], [result({ fixture: { ...fixture, targets: 11 } })], 'different fixture'],
      [[result()], [result({ runs: 3 })], 'runs'],
      [[result(), result()], [result()], 'base ran 2 round(s), head 1'],
    ] as const) {
      const r = compareMain([...base], [...head]);
      assert.equal(r.status, 1);
      assert.match(r.stderr, new RegExp(`bench-compare: .*${message.replace(/[()]/g, '\\$&')}`));
    }
  });
});
