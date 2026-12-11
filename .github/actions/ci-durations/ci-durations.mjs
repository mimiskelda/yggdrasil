#!/usr/bin/env bun
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';

export const RECORD_VERSION = 1;
export const COMMENT_MARKER = '<!-- ci-durations -->';
export const BASELINE_RUNS = 20;
export const HISTORY_LIMIT = 2000;

const SETUP_STEP = /actions\/checkout|setup-sindri|mise-action|sync-cache|^Locate |^Restore |^Install |^Expose |^Ensure /i;
const TEARDOWN_STEP = /^Post |upload-artifact|cache\/save|^Save |^Stage |^Find a Sindri binary to save|^Sindri profile$|^Sindri failures$/i;
const RUNNER_STEP = /^(Set up job|Complete job)$/;
const CACHE_STEP = /sindri-compile-cache/i;

function seconds(start, end) {
  if (!start || !end) return null;
  const value = (Date.parse(end) - Date.parse(start)) / 1000;
  return Number.isFinite(value) && value >= 0 ? value : null;
}

export function stepPhase(name, afterLastWork = false) {
  if (RUNNER_STEP.test(name)) return 'runner';
  if (CACHE_STEP.test(name)) return afterLastWork ? 'teardown' : 'setup';
  if (TEARDOWN_STEP.test(name)) return 'teardown';
  if (SETUP_STEP.test(name)) return 'setup';
  return 'work';
}

export function jobRecord(job) {
  const ran = (job.steps ?? [])
    .map((step) => ({ name: step.name, seconds: seconds(step.started_at, step.completed_at), conclusion: step.conclusion }))
    .filter((step) => step.seconds !== null && step.conclusion !== 'skipped');
  const lastWork = ran.findLastIndex((step) => stepPhase(step.name) === 'work');
  const phases = { runner: 0, setup: 0, work: 0, teardown: 0 };
  const steps = ran.map((step, index) => {
    const phase = stepPhase(step.name, index > lastWork);
    phases[phase] += step.seconds;
    return { name: step.name, phase, seconds: step.seconds };
  });
  return {
    name: job.name,
    conclusion: job.conclusion,
    runner: job.labels?.[0] ?? null,
    queuedSeconds: seconds(job.created_at, job.started_at),
    seconds: seconds(job.started_at, job.completed_at),
    phases,
    steps,
  };
}

export function jobRecords(jobs, exclude = []) {
  return jobs
    .filter((job) => job.status === 'completed' && job.conclusion !== 'skipped' && job.started_at && job.completed_at)
    .filter((job) => !exclude.some((prefix) => job.name.startsWith(prefix)))
    .map(jobRecord)
    .filter((job) => job.seconds !== null);
}

export function category(files, sindri) {
  if (sindri) return 'sindri';
  if (files.length > 0 && files.every((file) => file.endsWith('.md') || file.startsWith('docs/'))) return 'docs';
  return 'other';
}

export function profileRecord(profiles) {
  return profiles
    .filter(({ profile }) => profile && typeof profile === 'object')
    .map(({ name, profile }) => ({
      step: name,
      command: profile.command ?? null,
      phasesMs: profile.phases_ms ?? {},
      counters: profile.counters ?? {},
    }));
}

export function runRecord({ run, workflow, category: cat, jobs, profiles = [] }) {
  return {
    version: RECORD_VERSION,
    workflow,
    runId: String(run.id),
    attempt: run.run_attempt ?? 1,
    sha: run.head_sha,
    branch: run.head_branch,
    event: run.event,
    createdAt: run.created_at,
    category: cat,
    wallSeconds: seconds(run.run_started_at ?? run.created_at, run.updated_at),
    jobs,
    profiles,
  };
}

export function parseHistory(text) {
  return String(text)
    .split('\n')
    .filter((line) => line.trim() !== '')
    .flatMap((line) => {
      try {
        const record = JSON.parse(line);
        return record && typeof record === 'object' && record.version === RECORD_VERSION ? [record] : [];
      } catch {
        return [];
      }
    });
}

export function appendHistory(text, records, limit = HISTORY_LIMIT) {
  const history = parseHistory(text);
  const known = new Set(history.map((r) => `${r.workflow} ${r.runId} ${r.attempt}`));
  const added = records.filter((r) => !known.has(`${r.workflow} ${r.runId} ${r.attempt}`));
  return [...history, ...added]
    .toSorted((a, b) => (a.createdAt < b.createdAt ? -1 : a.createdAt > b.createdAt ? 1 : 0))
    .slice(-limit)
    .map((r) => `${JSON.stringify(r)}\n`)
    .join('');
}

export function quantile(values, q) {
  if (values.length === 0) return null;
  const sorted = values.toSorted((a, b) => a - b);
  const pos = (sorted.length - 1) * q;
  const lo = Math.floor(pos);
  const hi = Math.ceil(pos);
  return sorted[lo] + (sorted[hi] - sorted[lo]) * (pos - lo);
}

export function baseline(history, { workflow, job, category: cat, before, runs = BASELINE_RUNS }) {
  const samples = history
    .filter((r) => r.workflow === workflow && r.category === cat && (before === undefined || r.createdAt < before))
    .flatMap((r) => r.jobs.filter((j) => j.name === job && j.conclusion === 'success').map((j) => j.seconds))
    .slice(-runs);
  return { count: samples.length, median: quantile(samples, 0.5), p90: quantile(samples, 0.9) };
}

export function budgetFor(budgets, workflow, job, cat) {
  const value = budgets?.[workflow]?.[job]?.[cat];
  return typeof value === 'number' ? value * 60 : null;
}

export function compare(record, history, budgets) {
  const reported = record.jobs.filter((job) => budgetFor(budgets, record.workflow, job.name, record.category) !== null || job.seconds >= 60);
  const rows = reported.map((job) => {
    const base = baseline(history, { workflow: record.workflow, job: job.name, category: record.category, before: record.createdAt });
    const budget = budgetFor(budgets, record.workflow, job.name, record.category);
    return {
      job: job.name,
      seconds: job.seconds,
      phases: job.phases,
      conclusion: job.conclusion,
      baseline: base,
      budget,
      overBudget: budget !== null && job.seconds > budget,
      aboveP90: base.count >= 5 && base.p90 !== null && job.seconds > base.p90,
    };
  });
  return { rows, overBudget: rows.some((row) => row.overBudget) };
}

function minutes(secs) {
  return secs === null || secs === undefined ? '-' : (secs / 60).toFixed(1);
}

function slowestSteps(job, count = 3) {
  return job.steps
    .filter((step) => step.phase !== 'runner')
    .toSorted((a, b) => b.seconds - a.seconds)
    .slice(0, count)
    .map((step) => `${step.name} ${minutes(step.seconds)}`)
    .join('; ');
}

export function markdown(record, comparison, { runUrl, enforce = false } = {}) {
  const lines = [
    COMMENT_MARKER,
    '### CI duration',
    '',
    `Run ${runUrl ? `[${record.runId}](${runUrl})` : record.runId} (\`${record.workflow}\`, change category \`${record.category}\`). Minutes; the baseline is the median and 90th percentile of the last ${BASELINE_RUNS} successful runs of the same workflow and category on the \`ci-durations\` branch.`,
    '',
    '| job | minutes | setup | work | teardown | baseline median | baseline p90 | budget | status |',
    '|:--|--:|--:|--:|--:|--:|--:|--:|:--|',
  ];
  for (const row of comparison.rows) {
    const status = row.overBudget ? 'over budget' : row.aboveP90 ? 'above p90' : 'ok';
    const base = row.baseline.count > 0 ? row.baseline : { median: null, p90: null };
    lines.push(
      `| ${row.job} | ${minutes(row.seconds)} | ${minutes(row.phases.setup)} | ${minutes(row.phases.work)} | ${minutes(row.phases.teardown)} | ${minutes(base.median)} | ${row.baseline.count >= 5 ? minutes(base.p90) : '-'} | ${minutes(row.budget)} | ${status} |`,
    );
  }
  lines.push('', '<details><summary>Slowest steps</summary>', '');
  const shown = new Set(comparison.rows.map((row) => row.job));
  for (const job of record.jobs.filter((j) => shown.has(j.name))) lines.push(`- **${job.name}**: ${slowestSteps(job)}`);
  lines.push('', '</details>', '');
  if (record.profiles.length > 0) {
    lines.push(
      '<details><summary>Sindri steps</summary>',
      '',
      '| step | command | actions | executed | cache hits | remote hits | execute (s) |',
      '|:--|:--|--:|--:|--:|--:|--:|',
    );
    for (const p of record.profiles) {
      const c = (key) => (key in p.counters ? String(p.counters[key]) : '-');
      const exec = typeof p.phasesMs.execute === 'number' ? (p.phasesMs.execute / 1000).toFixed(1) : '-';
      lines.push(
        `| ${p.step} | ${p.command ?? '-'} | ${c('actions')} | ${c('actions_executed')} | ${c('action_cache_hits')} | ${c('remote_cache_hits')} | ${exec} |`,
      );
    }
    lines.push('', '</details>', '');
  }
  if (comparison.overBudget) {
    lines.push(
      enforce
        ? 'A job ran over its budget (`.github/actions/ci-durations/budgets.json`), which fails this check.'
        : 'A job ran over its budget (`.github/actions/ci-durations/budgets.json`). The check only reports it.',
      '',
    );
  }
  return lines.join('\n');
}

function gh(args) {
  return execFileSync('gh', args, { encoding: 'utf8', maxBuffer: 256 * 1024 * 1024 });
}

function git(args) {
  return execFileSync('git', args, { encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 });
}

function changedFiles(base, head) {
  return git(['diff', '--name-only', base, head])
    .split('\n')
    .filter((line) => line !== '');
}

function sindriChanged(base, head, pathspecFile) {
  const specs = fs
    .readFileSync(pathspecFile, 'utf8')
    .split('\n')
    .map((line) => line.trim())
    .filter((line) => line !== '');
  try {
    execFileSync('git', ['diff', '--quiet', base, head, '--', ...specs]);
    return false;
  } catch {
    return true;
  }
}

export function profileName(artifact, file) {
  const step = file.slice(0, -'.json'.length);
  return artifact === '' ? step : `${artifact.replace(/-profile-[0-9]+$/, '')}/${step}`;
}

function readProfileDir(dir, artifact = '') {
  if (!dir || !fs.existsSync(dir)) return [];
  return fs
    .readdirSync(dir, { withFileTypes: true })
    .toSorted((a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0))
    .flatMap((entry) => {
      const file = path.join(dir, entry.name);
      if (entry.isDirectory()) return artifact === '' ? readProfileDir(file, entry.name) : [];
      if (!entry.name.endsWith('.json')) return [];
      try {
        return [{ name: profileName(artifact, entry.name), profile: JSON.parse(fs.readFileSync(file, 'utf8')) }];
      } catch {
        return [{ name: profileName(artifact, entry.name), profile: null }];
      }
    });
}

function fetchRecord(repo, runId, { workflow, base, head, pathspec, exclude, profileDir }) {
  const run = JSON.parse(gh(['api', `repos/${repo}/actions/runs/${runId}`]));
  const pages = JSON.parse(gh(['api', '--paginate', '--slurp', `repos/${repo}/actions/runs/${runId}/attempts/${run.run_attempt ?? 1}/jobs?per_page=100`]));
  const jobs = pages.flatMap((page) => page.jobs ?? []);
  const cat = category(changedFiles(base, head), sindriChanged(base, head, pathspec));
  return runRecord({ run, workflow, category: cat, jobs: jobRecords(jobs, exclude), profiles: profileRecord(readProfileDir(profileDir)) });
}

function parseArgs(argv) {
  const [command, ...rest] = argv;
  const options = { exclude: [] };
  for (let i = 0; i < rest.length; i += 2) {
    const key = rest[i].replace(/^--/, '');
    if (key === 'exclude') options.exclude.push(rest[i + 1]);
    else options[key] = rest[i + 1];
  }
  return { command, options };
}

export function main(argv = process.argv.slice(2), env = process.env) {
  const { command, options } = parseArgs(argv);
  if (command === 'record') {
    const record = fetchRecord(options.repo ?? env.GITHUB_REPOSITORY, options['run-id'], {
      workflow: options.workflow,
      base: options.base,
      head: options.head ?? 'HEAD',
      pathspec: options.pathspec,
      exclude: options.exclude,
      profileDir: options.profiles,
    });
    fs.writeFileSync(options.out, `${JSON.stringify(record)}\n`);
    console.log(`Recorded run ${record.runId} (${record.workflow}, ${record.category}): ${record.jobs.length} jobs.`);
    return 0;
  }
  if (command === 'append') {
    const historyText = fs.existsSync(options.history) ? fs.readFileSync(options.history, 'utf8') : '';
    const records = options.records
      .split(',')
      .filter((file) => fs.existsSync(file))
      .flatMap((file) => parseHistory(fs.readFileSync(file, 'utf8')));
    fs.writeFileSync(options.history, appendHistory(historyText, records));
    console.log(`Appended ${records.length} record(s) to ${options.history}.`);
    return 0;
  }
  if (command === 'report') {
    const [record] = parseHistory(fs.readFileSync(options.record, 'utf8'));
    if (!record) {
      console.error(`no record in ${options.record}`);
      return 2;
    }
    const history = options.history && fs.existsSync(options.history) ? parseHistory(fs.readFileSync(options.history, 'utf8')) : [];
    const budgets = JSON.parse(fs.readFileSync(options.budgets, 'utf8'));
    const enforce = options.enforce === 'true';
    const comparison = compare(record, history, budgets);
    const body = markdown(record, comparison, { runUrl: options['run-url'], enforce });
    console.log(body);
    if (options.out) fs.writeFileSync(options.out, body);
    if (env.GITHUB_STEP_SUMMARY) fs.appendFileSync(env.GITHUB_STEP_SUMMARY, `${body}\n`);
    for (const row of comparison.rows.filter((r) => r.overBudget)) {
      console.log(`::warning::${row.job} took ${minutes(row.seconds)} min, over its ${minutes(row.budget)} min budget for ${record.category} changes.`);
    }
    return comparison.overBudget && enforce ? 1 : 0;
  }
  console.error('usage: ci-durations.mjs record|append|report --option value ...');
  return 2;
}

const isMain = process.argv[1] && import.meta.url === `file://${path.resolve(process.argv[1]).split(path.sep).join('/')}`;

if (isMain) process.exit(main());
