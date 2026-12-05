#!/usr/bin/env bun
import { execFileSync } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';

export const KEY_VERSION = 1;

export const EXTRA_KEY_FILES = ['mise.toml', 'WORKSPACE.kdl', '.github/workflows/reusable-sindri-bench.yaml'];

const RESULT_PREFIX = '<!-- sindri-bench-result ';
const RESULT_SUFFIX = ' -->';
const NOTE_START = '<!-- sindri-bench-reused -->';
const NOTE_END = '<!-- /sindri-bench-reused -->';

export function readPathspecs(text) {
  return String(text)
    .split('\n')
    .map((line) => line.trim())
    .filter((line) => line !== '');
}

export function benchSettings(env) {
  return Object.fromEntries(
    Object.entries(env)
      .filter(([name]) => /^(BENCH|WALL|RSS)_[A-Z0-9_]+$/.test(name))
      .sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0)),
  );
}

export function benchKey({ launcherHash, index, settings }) {
  if (!/^[0-9a-f]{64}$/.test(launcherHash)) throw new Error(`launcher hash must be 64 hex digits, got ${JSON.stringify(launcherHash)}`);
  if (String(index).trim() === '') throw new Error('no key files are tracked');
  const hash = crypto.createHash('sha256');
  hash.update(`sindri-bench-key ${KEY_VERSION}\nlauncher ${launcherHash}\n`);
  for (const [name, value] of Object.entries(benchSettings(settings))) hash.update(`setting ${name}=${value}\n`);
  hash.update(String(index));
  return hash.digest('hex');
}

function resultLine(line) {
  return line.startsWith(RESULT_PREFIX) && line.endsWith(RESULT_SUFFIX);
}

export function parseResult(body) {
  const line = String(body).split('\n').filter(resultLine).at(-1);
  if (line === undefined) return null;
  try {
    const result = JSON.parse(line.slice(RESULT_PREFIX.length, -RESULT_SUFFIX.length));
    return result !== null && typeof result === 'object' ? result : null;
  } catch {
    return null;
  }
}

export function reusableRun(body, key) {
  const result = parseResult(body);
  if (result === null || result.key !== key || result.passed !== true) return null;
  if (typeof result.runId !== 'string' || !/^[0-9]+$/.test(result.runId) || typeof result.runUrl !== 'string') return null;
  return { runId: result.runId, runUrl: result.runUrl };
}

export function withResult(body, { key, verdict, runId, runUrl }) {
  if (typeof verdict?.regression !== 'boolean') throw new Error('the verdict has no boolean "regression"');
  const kept = String(body)
    .replace(/\n+$/, '')
    .split('\n')
    .filter((line) => !resultLine(line));
  const result = { key, passed: verdict.regression === false, runId: String(runId), runUrl };
  return `${kept.join('\n')}\n\n${RESULT_PREFIX}${JSON.stringify(result)}${RESULT_SUFFIX}\n`;
}

function withoutNote(lines) {
  const start = lines.indexOf(NOTE_START);
  const end = lines.indexOf(NOTE_END);
  if (start === -1 || end < start) return lines;
  return [...lines.slice(0, start), ...lines.slice(end + 1)];
}

export function withReuseNote(body, { reused, runId, runUrl, headSha }) {
  const lines = withoutNote(String(body).split('\n'));
  const note = [
    NOTE_START,
    `> **Reused.** Run [${runId}](${runUrl}) did not benchmark head \`${headSha}\`: its Sindri sources, Zig libraries, build rules, ` +
      `harness and gate settings are the ones run [${reused.runId}](${reused.runUrl}) benchmarked, and that run passed the gate. ` +
      `The comparison below is run ${reused.runId}'s.`,
    NOTE_END,
  ];
  return [lines[0], ...note, ...lines.slice(1)].join('\n');
}

function git(root, args) {
  return execFileSync('git', args, { cwd: root, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] });
}

export function keyOf(root, env = process.env) {
  const pathspecs = readPathspecs(fs.readFileSync(path.join(import.meta.dirname, 'inputs.pathspec'), 'utf8'));
  const index = git(root, ['ls-files', '-s', '--', ...pathspecs, ...EXTRA_KEY_FILES]);
  const launcherHash = execFileSync(path.join(root, 'sindri'), ['--launcher-hash'], { cwd: root, encoding: 'utf8' }).trim();
  return benchKey({ launcherHash, index, settings: env });
}

function parseArgs(argv) {
  const names = { '--comment': 'comment', '--key': 'key', '--verdict': 'verdict', '--run-id': 'runId', '--run-url': 'runUrl', '--head-sha': 'headSha' };
  const opts = {};
  for (let i = 0; i < argv.length; i += 2) {
    const name = names[argv[i]];
    if (name === undefined) throw new Error(`unknown option: ${argv[i]}`);
    if (argv[i + 1] === undefined) throw new Error(`${argv[i]} needs a value`);
    opts[name] = argv[i + 1];
  }
  return opts;
}

function need(opts, ...names) {
  for (const name of names) if (!opts[name]) throw new Error(`missing --${name.replace(/[A-Z]/g, (c) => `-${c.toLowerCase()}`)}`);
}

function output(values) {
  const text = Object.entries(values)
    .map(([name, value]) => `${name}=${value}\n`)
    .join('');
  if (process.env.GITHUB_OUTPUT) fs.appendFileSync(process.env.GITHUB_OUTPUT, text);
  else process.stdout.write(text);
}

function readOrEmpty(file) {
  try {
    return fs.readFileSync(file, 'utf8');
  } catch (error) {
    if (error.code === 'ENOENT') return '';
    throw error;
  }
}

export function main(argv, root = process.cwd()) {
  const [command, ...rest] = argv;
  const opts = parseArgs(rest);
  if (command === 'key') {
    output({ key: keyOf(root) });
  } else if (command === 'find') {
    need(opts, 'comment', 'key');
    const run = reusableRun(readOrEmpty(opts.comment), opts.key);
    output({ 'run-id': run?.runId ?? '', 'run-url': run?.runUrl ?? '' });
  } else if (command === 'record') {
    need(opts, 'comment', 'key', 'verdict', 'runId', 'runUrl');
    const verdict = JSON.parse(fs.readFileSync(opts.verdict, 'utf8'));
    fs.writeFileSync(opts.comment, withResult(fs.readFileSync(opts.comment, 'utf8'), { key: opts.key, verdict, runId: opts.runId, runUrl: opts.runUrl }));
  } else if (command === 'reuse') {
    need(opts, 'comment', 'runId', 'runUrl', 'headSha');
    const body = fs.readFileSync(opts.comment, 'utf8');
    const reused = parseResult(body);
    if (reused === null) throw new Error(`${opts.comment} records no benchmark result`);
    fs.writeFileSync(opts.comment, withReuseNote(body, { reused, runId: opts.runId, runUrl: opts.runUrl, headSha: opts.headSha }));
  } else {
    throw new Error('usage: sindri-bench-reuse.mjs key | find | record | reuse (see the header)');
  }
}

const isMain = process.argv[1] && import.meta.url === `file://${path.resolve(process.argv[1]).split(path.sep).join('/')}`;

if (isMain) {
  try {
    main(process.argv.slice(2));
  } catch (error) {
    console.error(`sindri-bench-reuse: ${error.message}`);
    process.exit(1);
  }
}
