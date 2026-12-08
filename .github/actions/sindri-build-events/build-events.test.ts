import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { describe, test } from 'node:test';
import {
  analyze,
  annotationsFor,
  escapeData,
  escapeProperty,
  type Io,
  main,
  MAX_ANNOTATIONS,
  parseStream,
  summaryMarkdown,
  tailOf,
  workflowCommand,
  workflowCommands,
} from './build-events.ts';

const testdata = path.join(import.meta.dirname, 'testdata');
const goldens = path.join(import.meta.dirname, '..', '..', '..', 'apps', 'sindri', 'src', 'engine', 'testdata', 'build_events');
const read = (name: string) => fs.readFileSync(path.join(fs.existsSync(path.join(testdata, name)) ? testdata : goldens, name), 'utf8');
const report = (name: string) => analyze(name.replace(/\.ndjson$/, ''), parseStream(read(name)));

const logs: Record<string, string> = {
  '/workspace/.sindri/logs/lib+bad=0.log': 'compiling bad\nerror: bad.c:3: expected ;\n',
  '/workspace/.sindri/logs/t+smoke=run.attempt-1.log': 'test //t:smoke attempt 1 failed (exit code 3); its output:\nsmoke-out\n',
  '/workspace/.sindri/logs/t+smoke=run.attempt-2.log': 'test //t:smoke attempt 2 failed (exit code 3); its output:\nsmoke-out\n',
  '/workspace/.sindri/logs/t+flaky%5Fbad=0.attempt-2.log': 'flaky_bad attempt 2: assertion failed\n',
};
const fakeIo: Io = {
  tail: (p) => (p in logs ? tailOf(logs[p] ?? '') : null),
  locate: (target) => ({ file: `${target.slice(2, target.indexOf(':'))}/BUILD.kdl`, line: 7 }),
};

describe('parseStream', () => {
  test('reads every complete line of a finished stream', () => {
    const s = parseStream(read('test.ndjson'));
    assert.equal(s.truncated, false);
    assert.deepEqual(s.malformed, []);
    assert.deepEqual(
      s.events.map((e) => e.seq),
      s.events.map((_, i) => i),
    );
    assert.equal(s.events.at(-1)?.event, 'invocation_finished');
  });

  test('drops the incomplete last line of a crashed command', () => {
    const s = parseStream(read('truncated.ndjson'));
    assert.equal(s.truncated, true);
    assert.deepEqual(s.malformed, []);
    assert.equal(
      s.events.some((e) => e.event === 'invocation_finished'),
      false,
    );
  });

  test('stops at an event of a schema version it does not read', () => {
    const s = parseStream(read('v2.ndjson'));
    assert.equal(s.unsupported, 2);
  });

  test('stops at a newer version even when its fields were renamed', () => {
    const s = parseStream('{"v":2,"seq":0,"ts_ms":0,"type":"invocation_started"}\n');
    assert.equal(s.unsupported, 2);
    assert.deepEqual(s.malformed, []);
  });

  test('counts a complete line that is not an event as malformed', () => {
    const s = parseStream('{"v":1,"seq":0,"time_ms":0,"event":"invocation_started"}\nnot json\n[1]\n');
    assert.deepEqual(s.malformed, [2, 3]);
    assert.equal(s.events.length, 1);
  });
});

describe('analyze', () => {
  test('a failed action, with its exit code and log', () => {
    const r = report('build_miss.ndjson');
    assert.deepEqual(r.failures, [
      {
        kind: 'action',
        target: '//lib:bad',
        action: '//lib:bad#0',
        timedOut: false,
        exitCode: 4,
        signal: null,
        attempts: 1,
        log: '/workspace/.sindri/logs/lib+bad=0.log',
      },
    ]);
    assert.equal(r.skipped, 1);
    assert.equal(r.finished?.error, 'BuildFailed');
  });

  test('a failing test is reported once, with the last attempt log, and a failed test action is folded into its test', () => {
    const r = report('test.ndjson');
    const byTarget = Object.fromEntries(r.failures.map((f) => [`${f.kind} ${f.target}`, f]));
    assert.deepEqual(Object.keys(byTarget).toSorted(), ['action //lib:bad', 'test //t:flaky_bad', 'test //t:smoke']);
    assert.deepEqual(byTarget['test //t:smoke'], {
      kind: 'test',
      target: '//t:smoke',
      action: null,
      timedOut: false,
      exitCode: 3,
      signal: null,
      attempts: 2,
      log: '/workspace/.sindri/logs/t+smoke=run.attempt-2.log',
    });
    assert.equal(byTarget['test //t:flaky_bad']?.exitCode, 6);
    assert.equal(byTarget['test //t:flaky_bad']?.log, '/workspace/.sindri/logs/t+flaky%5Fbad=0.attempt-2.log');
    assert.deepEqual(r.flaky, []);
  });

  test('a test that passed on a later attempt is flaky', () => {
    const r = report('flaky.ndjson');
    assert.deepEqual(r.failures, []);
    assert.deepEqual(r.flaky, [{ target: '//t:smoke', attempts: 2, logs: ['/workspace/.sindri/logs/t+smoke=run.attempt-1.log'] }]);
  });

  test('a failed run step outside a test, but not a skipped or passing one', () => {
    const r = report('run.ndjson');
    assert.deepEqual(
      r.failures.map((f) => [f.kind, f.target, f.exitCode]),
      [['run_step', '//r:fail', 7]],
    );
    assert.equal(r.failures[0]?.log, '/workspace/.sindri/logs/r+fail=run.log');
  });

  test('a timed-out action and a run step killed by a signal', () => {
    const r = report('timeout.ndjson');
    assert.deepEqual(
      r.failures.map((f) => [f.target, f.timedOut, f.exitCode, f.signal]),
      [
        ['//lib:slow', true, null, null],
        ['//c:lint', false, null, 9],
      ],
    );
  });

  test('a test with two failed actions keeps the one not folded into the test', () => {
    const ev = (seq: number, event: string, fields: object) => JSON.stringify({ v: 1, seq, time_ms: 0, event, ...fields });
    const failed = (seq: number, n: number, code: number) =>
      ev(seq, 'action_finished', {
        action: `//t:suite#${n}`,
        target: '//t:suite',
        outcome: 'failed',
        attempt: 1,
        cache: null,
        executed: 'local',
        duration_ms: 1,
        exit_code: code,
        signal: null,
        stdout: null,
        stderr: null,
        log: `/l/${n}.log`,
      });
    const text = [
      ev(0, 'invocation_started', {
        command: 'test',
        args: ['test', '//t:suite'],
        cwd: '/w',
        workspace: '/w',
        start_unix_ms: 0,
        sindri: { executable_sha256: null },
      }),
      failed(1, 0, 2),
      failed(2, 1, 5),
      ev(3, 'test_result', { target: '//t:suite', status: 'failed', cached: false, exit_code: null, log: null, attempt_logs: [] }),
      ev(4, 'invocation_finished', {
        exit_code: 1,
        error: null,
        duration_ms: 1,
        actions: { total: 2, cached: 0, executed: 2, failed: 2, skipped: 0, incompatible: 0 },
      }),
      '',
    ].join('\n');
    const r = analyze('suite', parseStream(text));
    assert.deepEqual(
      r.failures.map((f) => [f.kind, f.action, f.exitCode, f.log]),
      [
        ['test', '//t:suite#0', 2, '/l/0.log'],
        ['action', '//t:suite#1', 5, '/l/1.log'],
      ],
    );
  });

  test('a test killed by a signal and a flaky test whose first attempt log was not saved', () => {
    const ev = (seq: number, event: string, fields: object) => JSON.stringify({ v: 1, seq, time_ms: 0, event, ...fields });
    const text = [
      ev(0, 'invocation_started', {
        command: 'test',
        args: ['test', '//t/...'],
        cwd: '/w',
        workspace: '/w',
        start_unix_ms: 0,
        sindri: { executable_sha256: null },
      }),
      ev(1, 'test_result', { target: '//t:killed', status: 'failed', cached: false, exit_code: -9, log: '/l/k.log', attempt_logs: [] }),
      ev(2, 'test_result', { target: '//t:flaky', status: 'flaky', cached: false, exit_code: null, log: null, attempt_logs: [null] }),
      '',
    ].join('\n');
    const r = analyze('mixed', parseStream(text));
    assert.deepEqual(
      r.failures.map((f) => [f.target, f.exitCode, f.signal]),
      [['//t:killed', null, 9]],
    );
    assert.deepEqual(r.flaky, [{ target: '//t:flaky', attempts: 2, logs: [] }]);
    assert.equal(annotationsFor([r], fakeIo)[0]?.title, 'Test //t:killed was killed by signal 9');
  });

  test('a truncated stream has no finish', () => {
    const r = report('truncated.ndjson');
    assert.equal(r.finished, null);
    assert.equal(r.failures.length, 1);
    assert.equal(r.lastSeq, 5);
  });
});

describe('annotations', () => {
  test('one error per failure with the log tail, and one for a command that did not finish', () => {
    const all = annotationsFor([report('build_miss.ndjson'), report('truncated.ndjson')], fakeIo);
    assert.deepEqual(
      all.map((a) => [a.level, a.title]),
      [
        ['error', 'Action //lib:bad#0 failed with exit code 4'],
        ['error', 'Action //t:flaky_bad#0 failed with exit code 6 after 2 attempts'],
        ['error', 'sindri test //t/... --flaky-attempts=2 did not finish'],
      ],
    );
    assert.match(all[0]?.message ?? '', /error: bad\.c:3: expected ;/);
    assert.deepEqual(all[0]?.location, { file: 'lib/BUILD.kdl', line: 7 });
    assert.match(all[2]?.message ?? '', /crashed, was killed or the job was cancelled/);
  });

  test('a stream cut before its first complete event says so', () => {
    const all = annotationsFor([analyze('empty', parseStream('{"v":1,"se'))], fakeIo);
    assert.match(all[0]?.message ?? '', /No complete event was written\./);
  });

  test('a failed command without a failed action or test still gets an error', () => {
    const all = annotationsFor([report('load_error.ndjson')], fakeIo);
    assert.deepEqual(
      all.map((a) => a.title),
      ['sindri build //nope:x failed with exit code 1 (TargetNotFound)'],
    );
  });

  test('a passing command gets none', () => {
    assert.deepEqual(annotationsFor([report('build_hit.ndjson')], fakeIo), []);
  });

  test('a flaky test is a warning', () => {
    const all = annotationsFor([report('flaky.ndjson')], fakeIo);
    assert.deepEqual(
      all.map((a) => [a.level, a.title]),
      [['warning', 'Test //t:smoke is flaky']],
    );
    assert.match(all[0]?.message ?? '', /smoke-out/);
  });

  test('workflow commands escape newlines in messages and separators in properties', () => {
    assert.equal(escapeData('50%\na\r'), '50%25%0Aa%0D');
    assert.equal(escapeProperty('//a:b, c'), '//a%3Ab%2C c');
    const line = workflowCommand({ level: 'error', title: 'Test //t:x failed', message: 'one\ntwo', location: { file: 't/BUILD.kdl', line: 3 } });
    assert.equal(line, '::error title=Test //t%3Ax failed,file=t/BUILD.kdl,line=3::one%0Atwo');
  });

  test('past the per-step limit the last shown annotation points at the summary', () => {
    const many = Array.from({ length: MAX_ANNOTATIONS + 3 }, (_, i) => ({ level: 'error' as const, title: `t${i}`, message: 'm', location: null }));
    const lines = workflowCommands(many);
    assert.equal(lines.length, MAX_ANNOTATIONS);
    assert.match(lines.at(-1) ?? '', /^::error title=4 more Sindri errors::/);
  });
});

describe('summary', () => {
  test('a row per command and the failures with their log tails', () => {
    const md = summaryMarkdown([report('build_miss.ndjson'), report('truncated.ndjson')], fakeIo);
    assert.match(md, /\| build_miss \| `sindri build -k \/\/lib\/\.\.\.` \| failed \(exit code 1, BuildFailed\) \| 3 \| 2 \| 0 \| 1 \| 1 \|/);
    assert.match(md, /\| truncated \| `sindri test \/\/t\/\.\.\. --flaky-attempts=2` \| did not finish \|/);
    assert.match(md, /<summary>Action \/\/lib:bad#0 failed with exit code 4 \(build_miss\)<\/summary>/);
    assert.match(md, /```\ncompiling bad\nerror: bad\.c:3: expected ;\n```/);
    assert.match(md, /truncated: the last line was incomplete and was dropped/);
  });

  test('no event file', () => {
    assert.match(summaryMarkdown([], fakeIo), /No build event file was written/);
  });
});

describe('tailOf', () => {
  test('keeps the last 30 lines without colour codes', () => {
    const text = Array.from({ length: 40 }, (_, i) => `\x1b[31mline ${i}\x1b[0m`).join('\n');
    const tail = tailOf(`${text}\n\n`).split('\n');
    assert.equal(tail.length, 30);
    assert.equal(tail[0], 'line 10');
    assert.equal(tail.at(-1), 'line 39');
  });
});

describe('main', () => {
  function workspace() {
    const root = fs.mkdtempSync(path.join(os.tmpdir(), 'build-events-'));
    fs.mkdirSync(path.join(root, '.sindri', 'logs'), { recursive: true });
    fs.mkdirSync(path.join(root, 'lib'));
    fs.writeFileSync(path.join(root, 'lib', 'BUILD.kdl'), 'zig_compile "gen" {\n    mode "bad"\n}\nrun_binary "bad" {\n}\n');
    fs.writeFileSync(path.join(root, '.sindri', 'logs', 'lib+bad=0.log'), 'error: bad.c:3: expected ;\n');
    const events = path.join(root, 'events');
    fs.mkdirSync(events);
    fs.writeFileSync(path.join(events, '1-build.ndjson'), read('build_miss.ndjson').replaceAll('/workspace', root));
    return { root, events };
  }

  test('annotates the BUILD.kdl line of the failed target and appends the summary', () => {
    const { root, events } = workspace();
    const out: string[] = [];
    const summary = path.join(root, 'summary.md');
    const status = main([events], { GITHUB_WORKSPACE: root, GITHUB_STEP_SUMMARY: summary }, (s) => out.push(s));
    assert.equal(status, 0);
    assert.deepEqual(out.length, 1);
    assert.match(out[0] ?? '', /^::error title=Action \/\/lib%3Abad#0 failed with exit code 4,file=lib\/BUILD.kdl,line=4::/);
    assert.match(out[0] ?? '', /error: bad\.c:3: expected ;/);
    assert.match(fs.readFileSync(summary, 'utf8'), /\| 1-build \|/);
  });

  test('fails on a schema version it does not read', () => {
    const { root, events } = workspace();
    fs.copyFileSync(path.join(testdata, 'v2.ndjson'), path.join(events, '2-next.ndjson'));
    const out: string[] = [];
    const status = main([events], { GITHUB_WORKSPACE: root, GITHUB_STEP_SUMMARY: path.join(root, 's.md') }, (s) => out.push(s));
    assert.equal(status, 1);
    assert.match(out[0] ?? '', /^::error title=Unsupported Sindri build event schema::2-next uses schema version 2; this action reads version 1/);
    assert.match(fs.readFileSync(path.join(root, 's.md'), 'utf8'), /\| 2-next \| `sindri` \| unsupported schema version 2 \|/);
  });

  test('a missing event directory is not an error', () => {
    const out: string[] = [];
    const root = fs.mkdtempSync(path.join(os.tmpdir(), 'build-events-'));
    assert.equal(
      main([path.join(root, 'none')], { GITHUB_STEP_SUMMARY: path.join(root, 's.md') }, (s) => out.push(s)),
      0,
    );
    assert.deepEqual(out, []);
  });
});
