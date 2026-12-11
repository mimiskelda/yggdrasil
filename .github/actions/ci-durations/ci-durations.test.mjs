import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {
  appendHistory,
  profileName,
  baseline,
  category,
  compare,
  jobRecord,
  jobRecords,
  main,
  markdown,
  parseHistory,
  quantile,
  runRecord,
  stepPhase,
} from './ci-durations.mjs';

function at(seconds) {
  return new Date(Date.UTC(2026, 11, 10, 12, 0, 0) + seconds * 1000).toISOString();
}

function step(name, start, end, conclusion = 'success') {
  return { name, started_at: at(start), completed_at: at(end), conclusion };
}

const CHECKS_JOB = {
  name: 'checks / checks',
  status: 'completed',
  conclusion: 'success',
  labels: ['ubuntu-24.04'],
  created_at: at(-20),
  started_at: at(0),
  completed_at: at(600),
  steps: [
    step('Set up job', 0, 2),
    step('Run actions/checkout@v7', 2, 10),
    step('Run ./.github/actions/sindri-compile-cache', 10, 15),
    step('Run ./.github/actions/setup-sindri', 15, 75),
    step('Run ./.github/actions/sindri-compile-cache', 75, 75, 'skipped'),
    step('BUILD.kdl deps in sync', 75, 135),
    step('Affected checks', 135, 495),
    step('Sindri profile', 495, 496),
    step('Run actions/upload-artifact@v7', 496, 520),
    step('Run ./.github/actions/sindri-compile-cache', 520, 590),
    step('Complete job', 590, 600),
  ],
};

function record(seconds, { createdAt = at(0), cat = 'sindri', workflow = 'on-pull-request', conclusion = 'success', runId = '1' } = {}) {
  return {
    version: 1,
    workflow,
    runId,
    attempt: 1,
    createdAt,
    category: cat,
    jobs: [{ name: 'checks / checks', conclusion, seconds, phases: { runner: 0, setup: 0, work: seconds, teardown: 0 }, steps: [] }],
    profiles: [],
  };
}

test('steps before the first work step are setup, and the same cache action after it is teardown', () => {
  const job = jobRecord(CHECKS_JOB);
  assert.deepEqual(
    job.steps.map((s) => [s.name, s.phase]),
    [
      ['Set up job', 'runner'],
      ['Run actions/checkout@v7', 'setup'],
      ['Run ./.github/actions/sindri-compile-cache', 'setup'],
      ['Run ./.github/actions/setup-sindri', 'setup'],
      ['BUILD.kdl deps in sync', 'work'],
      ['Affected checks', 'work'],
      ['Sindri profile', 'teardown'],
      ['Run actions/upload-artifact@v7', 'teardown'],
      ['Run ./.github/actions/sindri-compile-cache', 'teardown'],
      ['Complete job', 'runner'],
    ],
  );
  assert.deepEqual(job.phases, { runner: 12, setup: 73, work: 420, teardown: 95 });
  assert.equal(job.seconds, 600);
  assert.equal(job.queuedSeconds, 20);
});

test('setup steps count as setup wherever they run, and the compile cache action after the last work step is teardown', () => {
  const job = jobRecord({
    ...CHECKS_JOB,
    steps: [
      step('Find the pull request', 0, 5),
      step('Run actions/checkout@v7', 5, 10),
      step('Run ./.github/actions/sindri-compile-cache', 10, 20),
      step('Run ./.github/actions/setup-sindri', 20, 50),
      step('Benchmark base and head', 50, 300),
      step('Run ./.github/actions/sindri-compile-cache', 300, 310),
    ],
  });
  assert.deepEqual(
    job.steps.map((s) => s.phase),
    ['work', 'setup', 'setup', 'setup', 'work', 'teardown'],
  );
  assert.equal(stepPhase('Restore the Sindri binary for these sources'), 'setup');
  assert.equal(stepPhase('Save the Sindri binary for these sources'), 'teardown');
});

test('skipped, unfinished and excluded jobs, matched by name prefix, are left out of the run', () => {
  const jobs = [
    CHECKS_JOB,
    { ...CHECKS_JOB, name: 'sindri-bench', conclusion: 'skipped' },
    { ...CHECKS_JOB, name: 'macos', status: 'in_progress', completed_at: null },
    { ...CHECKS_JOB, name: 'ci-durations / ci-durations' },
    { ...CHECKS_JOB, name: 'release / plugins-publish' },
  ];
  assert.deepEqual(
    jobRecords(jobs, ['ci-durations / ', 'release / ']).map((j) => j.name),
    ['checks / checks'],
  );
});

test('a change is docs only when every file is Markdown or under docs, and Sindri wins over both', () => {
  assert.equal(category(['README.md', 'docs/decisions/x.md', 'docs/img.png'], false), 'docs');
  assert.equal(category(['README.md', 'scripts/validate.ts'], false), 'other');
  assert.equal(category(['apps/sindri/README.md'], true), 'sindri');
  assert.equal(category([], false), 'other');
});

test('the history keeps one record per run attempt, in creation order, and drops the oldest past the limit', () => {
  const a = record(100, { createdAt: at(10), runId: 'a' });
  const b = record(200, { createdAt: at(5), runId: 'b' });
  const text = appendHistory('', [a]);
  const twice = appendHistory(text, [a, b]);
  assert.deepEqual(
    parseHistory(twice).map((r) => r.runId),
    ['b', 'a'],
  );
  assert.deepEqual(
    parseHistory(appendHistory(twice, [record(1, { createdAt: at(20), runId: 'c' })], 2)).map((r) => r.runId),
    ['a', 'c'],
  );
});

test('unreadable lines and records of another version are ignored', () => {
  const text = `not json\n${JSON.stringify({ ...record(1), version: 99 })}\n${JSON.stringify(record(5))}\n`;
  assert.deepEqual(
    parseHistory(text).map((r) => r.jobs[0].seconds),
    [5],
  );
});

test('quantiles interpolate between the sorted samples', () => {
  assert.equal(quantile([], 0.5), null);
  assert.equal(quantile([30, 10, 20], 0.5), 20);
  assert.equal(quantile([10, 20, 30, 40], 0.5), 25);
  assert.equal(quantile([0, 100], 0.9), 90);
});

test('the baseline uses only earlier successful runs of the same workflow and category, latest first', () => {
  const history = [
    record(100, { createdAt: at(1) }),
    record(200, { createdAt: at(2) }),
    record(900, { createdAt: at(3), conclusion: 'failure' }),
    record(800, { createdAt: at(4), cat: 'docs' }),
    record(700, { createdAt: at(5), workflow: 'on-push-main' }),
    record(300, { createdAt: at(6) }),
    record(5000, { createdAt: at(100) }),
  ];
  const base = baseline(history, { workflow: 'on-pull-request', job: 'checks / checks', category: 'sindri', before: at(50) });
  assert.deepEqual(base, { count: 3, median: 200, p90: 280 });
  assert.equal(baseline(history, { workflow: 'on-pull-request', job: 'checks / checks', category: 'sindri', before: at(50), runs: 2 }).median, 250);
});

test('a job over its budget is flagged, and above the 90th percentile only once five runs make one', () => {
  const budgets = { 'on-pull-request': { 'checks / checks': { sindri: 10 } } };
  const history = [100, 110, 120, 130, 140].map((s, i) => record(s, { createdAt: at(i) }));
  const slow = compare(record(601, { createdAt: at(50) }), history, budgets);
  assert.equal(slow.overBudget, true);
  assert.equal(slow.rows[0].aboveP90, true);
  const ok = compare(record(135, { createdAt: at(50) }), history, budgets);
  assert.equal(ok.overBudget, false);
  assert.equal(ok.rows[0].aboveP90, false);
  const few = compare(record(500, { createdAt: at(50) }), history.slice(0, 4), budgets);
  assert.equal(few.rows[0].aboveP90, false);
});

test('short jobs without a budget are left out of the report', () => {
  const r = record(30, { cat: 'docs' });
  assert.equal(compare(r, [], {}).rows.length, 0);
  assert.equal(compare(r, [], { 'on-pull-request': { 'checks / checks': { docs: 5 } } }).rows.length, 1);
});

test('the report names the status of each job and says whether the budget blocks', () => {
  const budgets = { 'on-pull-request': { 'checks / checks': { sindri: 5 } } };
  const r = record(600);
  const comparison = compare(r, [], budgets);
  const body = markdown(r, comparison, { runUrl: 'https://example.com/run/1' });
  assert.match(body, /^<!-- ci-durations -->/);
  assert.match(body, /\| checks \/ checks \| 10\.0 \| 0\.0 \| 10\.0 \| 0\.0 \| - \| - \| 5\.0 \| over budget \|/);
  assert.match(body, /only reports it/);
  assert.match(markdown(r, comparison, { enforce: true }), /fails this check/);
});

test('a run record carries the run identity and the wall time from start to last update', () => {
  const run = { id: 7, run_attempt: 2, head_sha: 'abc', head_branch: 'b', event: 'push', created_at: at(0), run_started_at: at(5), updated_at: at(65) };
  const r = runRecord({ run, workflow: 'on-pull-request', category: 'other', jobs: [] });
  assert.equal(r.runId, '7');
  assert.equal(r.attempt, 2);
  assert.equal(r.wallSeconds, 60);
});

test('report exits non-zero over budget only when enforcing', (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'ci-durations-test-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const recordFile = path.join(dir, 'record.json');
  const budgetsFile = path.join(dir, 'budgets.json');
  fs.writeFileSync(recordFile, `${JSON.stringify(record(600))}\n`);
  fs.writeFileSync(budgetsFile, JSON.stringify({ 'on-pull-request': { 'checks / checks': { sindri: 5 } } }));
  const env = {};
  const log = t.mock.method(console, 'log', () => {});
  assert.equal(main(['report', '--record', recordFile, '--budgets', budgetsFile], env), 0);
  assert.equal(main(['report', '--record', recordFile, '--budgets', budgetsFile, '--enforce', 'true'], env), 1);
  assert.ok(log.mock.calls.some((call) => String(call.arguments[0]).startsWith('::warning::checks / checks took 10.0 min')));
});

test('a profile is named by its artifact, without the attempt, and its step file', () => {
  assert.equal(profileName('sindri-trace-profile-2', '2-affected-test.json'), 'sindri-trace/2-affected-test');
  assert.equal(profileName('', '1-sync.json'), '1-sync');
});

test('the report lists each Sindri step with its executed actions and cache hits', () => {
  const r = {
    ...record(60),
    profiles: [
      {
        step: 'sindri-trace/2-affected-test',
        command: 'test',
        phasesMs: { execute: 12345 },
        counters: { actions: 40, actions_executed: 4, action_cache_hits: 36 },
      },
    ],
  };
  const body = markdown(r, compare(r, [], {}));
  assert.match(body, /\| sindri-trace\/2-affected-test \| test \| 40 \| 4 \| 36 \| - \| 12\.3 \|/);
  assert.doesNotMatch(markdown(record(60), compare(record(60), [], {})), /Sindri steps/);
});
