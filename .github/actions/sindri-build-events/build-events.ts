#!/usr/bin/env bun
import fs from 'node:fs';
import path from 'node:path';

export const SUPPORTED_VERSIONS: readonly number[] = [1];

export type Event = { v: number; seq: number; time_ms: number; event: string } & Record<string, unknown>;

export type Stream = {
  events: Event[];
  truncated: boolean;
  malformed: number[];
  unsupported: number | null;
};

export type Failure = {
  kind: 'action' | 'test' | 'run_step';
  target: string;
  action: string | null;
  timedOut: boolean;
  exitCode: number | null;
  signal: number | null;
  attempts: number;
  log: string | null;
};

export type Flaky = { target: string; attempts: number; logs: string[] };

export type Finished = {
  exitCode: number;
  error: string | null;
  durationMs: number;
  actions: { total: number; cached: number; executed: number; failed: number; skipped: number; incompatible: number };
};

export type Report = {
  name: string;
  command: string;
  args: string[];
  workspace: string | null;
  finished: Finished | null;
  lastSeq: number;
  lastTimeMs: number;
  truncated: boolean;
  malformed: number[];
  failures: Failure[];
  flaky: Flaky[];
  skipped: number;
  unsupported: number | null;
};

export type Location = { file: string; line: number | null };

export type Io = {
  tail(logPath: string): string | null;
  locate(target: string, workspace: string | null): Location | null;
};

export const MAX_ANNOTATIONS = 10;
const TAIL_LINES = 30;
const TAIL_CHARS = 4000;
const SUMMARY_DETAILS = 20;
const ANSI_ESCAPE = new RegExp(`${String.fromCharCode(27)}\\[[0-?]*[ -/]*[@-~]`, 'g');

export function parseStream(text: string): Stream {
  const lines = text.split('\n');
  const last = lines.pop() ?? '';
  const stream: Stream = { events: [], truncated: last !== '', malformed: [], unsupported: null };
  for (const [i, line] of lines.entries()) {
    if (line === '') continue;
    let value: unknown;
    try {
      value = JSON.parse(line);
    } catch {
      stream.malformed.push(i + 1);
      continue;
    }
    const v = typeof value === 'object' && value !== null && !Array.isArray(value) ? (value as Record<string, unknown>).v : undefined;
    if (typeof v === 'number' && !SUPPORTED_VERSIONS.includes(v)) {
      stream.unsupported = v;
      return stream;
    }
    if (!isEvent(value)) {
      stream.malformed.push(i + 1);
      continue;
    }
    stream.events.push(value);
  }
  return stream;
}

function isEvent(value: unknown): value is Event {
  if (typeof value !== 'object' || value === null) return false;
  const e = value as Record<string, unknown>;
  return typeof e.v === 'number' && typeof e.seq === 'number' && typeof e.time_ms === 'number' && typeof e.event === 'string';
}

const str = (e: Event, key: string): string | null => (typeof e[key] === 'string' ? (e[key] as string) : null);
const num = (e: Event, key: string): number | null => (typeof e[key] === 'number' ? (e[key] as number) : null);

export function analyze(name: string, stream: Stream): Report {
  const report: Report = {
    name,
    command: 'sindri',
    args: [],
    workspace: null,
    finished: null,
    lastSeq: -1,
    lastTimeMs: 0,
    truncated: stream.truncated,
    malformed: stream.malformed,
    failures: [],
    flaky: [],
    skipped: 0,
    unsupported: stream.unsupported,
  };
  const failedActions: Failure[] = [];
  const lastRunStep = new Map<string, Event>();
  const tests = new Map<string, Event>();
  for (const e of stream.events) {
    report.lastSeq = e.seq;
    report.lastTimeMs = e.time_ms;
    switch (e.event) {
      case 'invocation_started':
        report.command = str(e, 'command') ?? report.command;
        report.args = Array.isArray(e.args) ? e.args.filter((a): a is string => typeof a === 'string') : [];
        report.workspace = str(e, 'workspace');
        break;
      case 'action_finished': {
        const outcome = str(e, 'outcome');
        if (outcome !== 'failed' && outcome !== 'timed_out') break;
        failedActions.push({
          kind: 'action',
          target: str(e, 'target') ?? '?',
          action: str(e, 'action'),
          timedOut: outcome === 'timed_out',
          exitCode: num(e, 'exit_code'),
          signal: num(e, 'signal'),
          attempts: num(e, 'attempt') ?? 1,
          log: str(e, 'log'),
        });
        break;
      }
      case 'action_skipped':
        if (str(e, 'reason') === 'dependency_failed') report.skipped += 1;
        break;
      case 'run_step_finished': {
        const target = str(e, 'target');
        if (target) lastRunStep.set(target, e);
        break;
      }
      case 'test_result': {
        const target = str(e, 'target');
        if (target) tests.set(target, e);
        break;
      }
      case 'invocation_finished': {
        const actions = (typeof e.actions === 'object' && e.actions !== null ? e.actions : {}) as Record<string, unknown>;
        const count = (key: string) => (typeof actions[key] === 'number' ? (actions[key] as number) : 0);
        report.finished = {
          exitCode: num(e, 'exit_code') ?? 0,
          error: str(e, 'error'),
          durationMs: num(e, 'duration_ms') ?? 0,
          actions: {
            total: count('total'),
            cached: count('cached'),
            executed: count('executed'),
            failed: count('failed'),
            skipped: count('skipped'),
            incompatible: count('incompatible'),
          },
        };
        break;
      }
    }
  }

  const folded = new Set<Failure>();
  for (const [target, t] of tests) {
    const status = str(t, 'status');
    const priorAttempts = Array.isArray(t.attempt_logs) ? t.attempt_logs.length : 0;
    const attemptLogs = Array.isArray(t.attempt_logs) ? t.attempt_logs.filter((l): l is string => typeof l === 'string') : [];
    if (status === 'flaky') {
      report.flaky.push({ target, attempts: priorAttempts + 1, logs: attemptLogs });
      continue;
    }
    if (status !== 'failed' && status !== 'timed_out') continue;
    const step = lastRunStep.get(target);
    const action = step ? undefined : failedActions.find((a) => a.target === target);
    if (action) folded.add(action);
    const rawExit = num(t, 'exit_code') ?? (step ? num(step, 'exit_code') : null);
    report.failures.push({
      kind: 'test',
      target,
      action: action?.action ?? null,
      timedOut: status === 'timed_out' || action?.timedOut === true,
      exitCode: rawExit !== null ? (rawExit >= 0 ? rawExit : null) : (action?.exitCode ?? null),
      signal: rawExit !== null ? (rawExit < 0 ? -rawExit : null) : (action?.signal ?? null),
      attempts: action ? action.attempts : priorAttempts + 1,
      log: str(t, 'log') ?? (step ? str(step, 'log') : null) ?? action?.log ?? null,
    });
  }
  for (const a of failedActions) if (!folded.has(a)) report.failures.push(a);
  for (const [target, step] of lastRunStep) {
    if (tests.has(target)) continue;
    const exit = num(step, 'exit_code');
    const timedOut = step.timed_out === true;
    if (!timedOut && exit === 0) continue;
    report.failures.push({
      kind: 'run_step',
      target,
      action: null,
      timedOut,
      exitCode: exit !== null && exit >= 0 ? exit : null,
      signal: exit !== null && exit < 0 ? -exit : null,
      attempts: num(step, 'attempt') ?? 1,
      log: str(step, 'log'),
    });
  }
  return report;
}

export function invocation(report: Report): string {
  return ['sindri', ...report.args].join(' ');
}

function how(f: Failure): string {
  if (f.timedOut) return 'timed out';
  if (f.signal !== null) return `was killed by signal ${f.signal}`;
  if (f.exitCode !== null) return `failed with exit code ${f.exitCode}`;
  return 'failed';
}

export function failureTitle(f: Failure): string {
  const what = f.kind === 'test' ? 'Test' : f.kind === 'action' ? 'Action' : 'Run step';
  const subject = f.kind === 'action' && f.action ? f.action : f.target;
  const attempts = f.attempts > 1 ? ` after ${f.attempts} attempts` : '';
  return `${what} ${subject} ${how(f)}${attempts}`;
}

export function stripAnsi(text: string): string {
  return text.replace(ANSI_ESCAPE, '');
}

export function tailOf(text: string): string {
  const lines = stripAnsi(text).replace(/\s+$/, '').split('\n');
  let tail = lines.slice(-TAIL_LINES).join('\n');
  if (tail.length > TAIL_CHARS) tail = tail.slice(-TAIL_CHARS);
  return tail;
}

function failureMessage(report: Report, f: Failure, io: Io): string {
  const lines = [`${failureTitle(f)} in \`${invocation(report)}\`.`];
  const tail = f.log ? io.tail(f.log) : null;
  if (f.log && tail !== null) lines.push(`Last lines of ${f.log}:`, tail);
  else if (f.log) lines.push(`Log: ${f.log} (not readable here).`);
  else lines.push('Its output is in the step log.');
  return lines.join('\n');
}

export type Annotation = { level: 'error' | 'warning'; title: string; message: string; location: Location | null };

export function annotationsFor(reports: Report[], io: Io): Annotation[] {
  const unsupported: Annotation[] = [];
  const out: Annotation[] = [];
  for (const report of reports) {
    if (report.unsupported !== null) {
      unsupported.push({
        level: 'error',
        title: 'Unsupported Sindri build event schema',
        message: `${report.name} uses schema version ${report.unsupported}; this action reads version ${SUPPORTED_VERSIONS.join(', ')}. Update the sindri-build-events action to the Sindri release that wrote it.`,
        location: null,
      });
      continue;
    }
    for (const f of report.failures) {
      out.push({ level: 'error', title: failureTitle(f), message: failureMessage(report, f, io), location: io.locate(f.target, report.workspace) });
    }
    for (const f of report.flaky) {
      const first = f.logs[0];
      const tail = first ? io.tail(first) : null;
      const message = [`Test ${f.target} passed only after ${f.attempts} attempts in \`${invocation(report)}\`.`];
      if (first && tail !== null) message.push(`Last lines of ${first}:`, tail);
      out.push({ level: 'warning', title: `Test ${f.target} is flaky`, message: message.join('\n'), location: io.locate(f.target, report.workspace) });
    }
    if (!report.finished) {
      out.push({
        level: 'error',
        title: `${invocation(report)} did not finish`,
        message: `Sindri wrote no invocation_finished event: it crashed, was killed or the job was cancelled. ${report.lastSeq >= 0 ? `The last event was #${report.lastSeq} at ${(report.lastTimeMs / 1000).toFixed(1)} s.` : 'No complete event was written.'}`,
        location: null,
      });
    } else if (report.finished.exitCode !== 0 && report.failures.length === 0) {
      const error = report.finished.error ? ` (${report.finished.error})` : '';
      out.push({
        level: 'error',
        title: `${invocation(report)} failed with exit code ${report.finished.exitCode}${error}`,
        message: 'No action, test or run step failed; the error is in the step log.',
        location: null,
      });
    }
  }
  return [...unsupported, ...out];
}

export function escapeData(s: string): string {
  return s.replace(/%/g, '%25').replace(/\r/g, '%0D').replace(/\n/g, '%0A');
}

export function escapeProperty(s: string): string {
  return escapeData(s).replace(/:/g, '%3A').replace(/,/g, '%2C');
}

export function workflowCommand(a: Annotation): string {
  const props = [`title=${escapeProperty(a.title)}`];
  if (a.location) {
    props.push(`file=${escapeProperty(a.location.file)}`);
    if (a.location.line !== null) props.push(`line=${a.location.line}`);
  }
  return `::${a.level} ${props.join(',')}::${escapeData(a.message)}`;
}

export function workflowCommands(annotations: Annotation[]): string[] {
  const out: string[] = [];
  for (const level of ['error', 'warning'] as const) {
    const all = annotations.filter((a) => a.level === level);
    const shown = all.length > MAX_ANNOTATIONS ? all.slice(0, MAX_ANNOTATIONS - 1) : all;
    out.push(...shown.map(workflowCommand));
    if (shown.length < all.length) {
      out.push(
        workflowCommand({
          level,
          title: `${all.length - shown.length} more Sindri ${level}s`,
          message: 'GitHub shows ten annotations of a kind per step; the job summary lists them all.',
          location: null,
        }),
      );
    }
  }
  return out;
}

function cell(s: string): string {
  return s.replace(/\|/g, '\\|').replace(/\n/g, ' ');
}

function result(report: Report): string {
  if (report.unsupported !== null) return `unsupported schema version ${report.unsupported}`;
  if (!report.finished) return 'did not finish';
  const f = report.finished;
  if (f.exitCode === 0) return 'passed';
  return `failed (exit code ${f.exitCode}${f.error ? `, ${f.error}` : ''})`;
}

function fence(text: string): string {
  const longest = Math.max(2, ...[...text.matchAll(/`+/g)].map((m) => m[0].length));
  const ticks = '`'.repeat(longest + 1);
  return `${ticks}\n${text}\n${ticks}`;
}

export function summaryMarkdown(reports: Report[], io: Io): string {
  const lines = ['### Sindri build events', ''];
  if (reports.length === 0) return [...lines, 'No build event file was written.', ''].join('\n');
  lines.push('| step | command | result | actions | executed | cached | failed | skipped |', '|:--|:--|:--|--:|--:|--:|--:|--:|');
  for (const r of reports) {
    const a = r.finished?.actions;
    const counts = a ? [a.total, a.executed, a.cached, a.failed, a.skipped].map(String) : ['-', '-', '-', '-', String(r.skipped)];
    lines.push(`| ${cell(r.name)} | \`${cell(invocation(r))}\` | ${result(r)} | ${counts.join(' | ')} |`);
  }
  lines.push('');
  const problems = reports.flatMap((r) => [
    ...r.failures.map((f) => ({ r, title: failureTitle(f), log: f.log })),
    ...r.flaky.map((f) => ({ r, title: `Test ${f.target} is flaky (${f.attempts} attempts)`, log: f.logs[0] ?? null })),
  ]);
  for (const [i, p] of problems.entries()) {
    if (i === SUMMARY_DETAILS) {
      lines.push(`${problems.length - SUMMARY_DETAILS} more not shown; the step logs have them.`, '');
      break;
    }
    const tail = p.log ? io.tail(p.log) : null;
    lines.push(`<details><summary>${p.title} (${p.r.name})</summary>`, '');
    if (p.log) lines.push(`\`${p.log}\``, '');
    lines.push(tail !== null ? fence(tail) : 'The output is in the step log.', '', '</details>', '');
  }
  for (const r of reports) {
    if (r.truncated) lines.push(`${r.name}: the last line was incomplete and was dropped.`, '');
    if (r.malformed.length > 0) lines.push(`${r.name}: lines ${r.malformed.join(', ')} are not events and were skipped.`, '');
  }
  return lines.join('\n');
}

export function streamFiles(target: string): string[] {
  if (!fs.existsSync(target)) return [];
  if (!fs.statSync(target).isDirectory()) return [target];
  return fs
    .readdirSync(target)
    .filter((f) => f.endsWith('.ndjson'))
    .toSorted()
    .map((f) => path.join(target, f));
}

export function fileIo(root: string): Io {
  return {
    tail(logPath) {
      try {
        const fd = fs.openSync(logPath, 'r');
        try {
          const size = fs.fstatSync(fd).size;
          const length = Math.min(size, 64 * 1024);
          const buf = Buffer.alloc(length);
          fs.readSync(fd, buf, 0, length, size - length);
          return tailOf(buf.toString('utf8'));
        } finally {
          fs.closeSync(fd);
        }
      } catch {
        return null;
      }
    },
    locate(target, workspace) {
      const m = /^\/\/([^:]*):(.+)$/.exec(target);
      if (!m || !workspace) return null;
      const build = path.join(workspace, m[1] ?? '', 'BUILD.kdl');
      const file = path.relative(root, build);
      if (file.startsWith('..') || path.isAbsolute(file)) return null;
      let text: string;
      try {
        text = fs.readFileSync(build, 'utf8');
      } catch {
        return null;
      }
      const name = JSON.stringify(m[2] ?? '');
      const index = text.split('\n').findIndex((line) => new RegExp(`^[\\w-]+\\s+${escapeRegExp(name)}(?:\\s|\\{|$)`).test(line));
      return { file: file.split(path.sep).join('/'), line: index >= 0 ? index + 1 : null };
    },
  };
}

function escapeRegExp(s: string): string {
  return s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

export function main(argv = process.argv.slice(2), env = process.env, out = (s: string) => console.log(s)): number {
  if (argv.length === 0) {
    console.error('usage: build-events.ts <event file or directory>...');
    return 2;
  }
  const io = fileIo(env.GITHUB_WORKSPACE ?? process.cwd());
  const reports = argv.flatMap(streamFiles).map((file) => analyze(path.basename(file, '.ndjson'), parseStream(fs.readFileSync(file, 'utf8'))));
  for (const line of workflowCommands(annotationsFor(reports, io))) out(line);
  const markdown = summaryMarkdown(reports, io);
  if (env.GITHUB_STEP_SUMMARY) fs.appendFileSync(env.GITHUB_STEP_SUMMARY, `${markdown}\n`);
  else out(markdown);
  return reports.some((r) => r.unsupported !== null) ? 1 : 0;
}

if (import.meta.main) process.exit(main());
