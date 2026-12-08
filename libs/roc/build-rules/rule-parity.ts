#!/usr/bin/env bun
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

export const ZIG_RULE_FLAGS = [
  '-target',
  'wasm32-freestanding',
  '-O',
  'ReleaseSmall',
  '-fno-entry',
  '-fstrip',
  '--export=sindri_alloc',
  '--export=sindri_eval',
];

export type Evaluation = { output: string; error?: string; micros: number };

export type RuleModule = { evaluate(input: Uint8Array): Evaluation; bytes: number };

export function loadRule(wasm: Uint8Array): RuleModule {
  const module = new WebAssembly.Module(wasm);
  return {
    bytes: wasm.length,
    evaluate(input) {
      let memory: WebAssembly.Memory | undefined;
      let error: string | undefined;
      const instance = new WebAssembly.Instance(module, {
        sindri: {
          rule_error(ptr: number, len: number) {
            error = new TextDecoder().decode(new Uint8Array(memory!.buffer, ptr >>> 0, len >>> 0));
          },
        },
      });
      memory = instance.exports.memory as WebAssembly.Memory;
      const alloc = instance.exports.sindri_alloc as (len: number) => number;
      const evaluate = instance.exports.sindri_eval as (ptr: number, len: number) => bigint;
      const start = performance.now();
      try {
        const ptr = alloc(input.length) >>> 0;
        new Uint8Array(memory.buffer, ptr, input.length).set(input);
        const packed = BigInt.asUintN(64, evaluate(ptr, input.length));
        const out = new Uint8Array(memory.buffer, Number(packed >> 32n), Number(packed & 0xffffffffn));
        return { output: new TextDecoder().decode(out), micros: (performance.now() - start) * 1000 };
      } catch (e) {
        return { output: '', error: error ?? String(e), micros: (performance.now() - start) * 1000 };
      }
    },
  };
}

export type Mismatch = { fixture: string; roc: Evaluation; zig: Evaluation };

export function compare(fixtures: { name: string; input: Uint8Array }[], roc: RuleModule, zig: RuleModule): Mismatch[] {
  const mismatches: Mismatch[] = [];
  for (const { name, input } of fixtures) {
    const a = roc.evaluate(input);
    const b = zig.evaluate(input);
    if (a.output !== b.output || a.error !== b.error) mismatches.push({ fixture: name, roc: a, zig: b });
  }
  return mismatches;
}

export function readFixtures(dir: string): { name: string; input: Uint8Array }[] {
  if (!fs.existsSync(dir)) return [];
  return fs
    .readdirSync(dir)
    .filter((f) => f.endsWith('.json'))
    .toSorted()
    .map((f) => ({ name: f, input: new Uint8Array(fs.readFileSync(path.join(dir, f))) }));
}

export function goldenName(fixture: string): string {
  return `${fixture.slice(0, -'.json'.length)}.out`;
}

function writeGolden(dir: string, fixtures: { name: string; input: Uint8Array }[], roc: RuleModule): void {
  for (const f of fixtures) {
    const result = roc.evaluate(f.input);
    if (result.error !== undefined) throw new Error(`${f.name}: the Roc rule trapped (${result.error}); a golden output needs a result`);
    fs.writeFileSync(path.join(dir, goldenName(f.name)), result.output);
  }
}

function run(cmd: string, args: string[], env: NodeJS.ProcessEnv = process.env): number {
  const start = performance.now();
  const proc = spawnSync(cmd, args, { encoding: 'utf8', env });
  if (proc.status !== 0) throw new Error(`${cmd} ${args.join(' ')} failed:\n${proc.stderr || proc.stdout || proc.error?.message}`);
  return performance.now() - start;
}

export function rocSource(rulesDir: string, rule: string, ref: string): string {
  const file = path.join(rulesDir, `${rule}.roc`);
  if (fs.existsSync(file)) return fs.readFileSync(file, 'utf8');
  const top = spawnSync('git', ['rev-parse', '--show-toplevel'], { cwd: rulesDir, encoding: 'utf8' }).stdout.trim();
  const rel = path.relative(top, fs.realpathSync(rulesDir));
  const shown = spawnSync('git', ['show', `${ref}:${rel}/${rule}.roc`], { cwd: top, encoding: 'utf8' });
  if (shown.status !== 0) throw new Error(`no ${rule}.roc in ${rulesDir} or at ${ref}: ${shown.stderr.trim()}`);
  return shown.stdout;
}

export type Built = { roc: Uint8Array; zig: Uint8Array; rocMillis: number; zigMillis: number };

export function build(rulesDir: string, rule: string, opts: { ref: string; roc: string; zig: string; cold: boolean }): Built {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), `rule-parity-${rule}-`));
  try {
    fs.writeFileSync(path.join(tmp, `${rule}.roc`), rocSource(rulesDir, rule, opts.ref));
    fs.symlinkSync(path.join(fs.realpathSync(rulesDir), 'platform'), path.join(tmp, 'platform'));
    const env = opts.cold ? { ...process.env, XDG_CACHE_HOME: path.join(tmp, 'xdg'), HOME: path.join(tmp, 'home') } : process.env;
    const rocMillis = run(opts.roc, ['build', '--target=wasm32', `--output=${path.join(tmp, 'roc.wasm')}`, path.join(tmp, `${rule}.roc`)], env);
    const lib = path.join(rulesDir, 'sindri-rule', 'src');
    const cache = opts.cold
      ? ['--cache-dir', path.join(tmp, 'zig-local'), '--global-cache-dir', path.join(tmp, 'zig-global')]
      : ['--cache-dir', path.join(tmp, 'zig-local')];
    const zigMillis = run(opts.zig, [
      'build-exe',
      ...ZIG_RULE_FLAGS,
      '--dep',
      'rule',
      '--dep',
      'sindri_rule',
      `-Mroot=${path.join(lib, 'entry.zig')}`,
      '--dep',
      'sindri_rule',
      `-Mrule=${path.join(rulesDir, `${rule}.zig`)}`,
      `-Msindri_rule=${path.join(lib, 'root.zig')}`,
      `-femit-bin=${path.join(tmp, 'zig.wasm')}`,
      ...cache,
    ]);
    return { roc: fs.readFileSync(path.join(tmp, 'roc.wasm')), zig: fs.readFileSync(path.join(tmp, 'zig.wasm')), rocMillis, zigMillis };
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
}

function sourceLines(text: string): number {
  return text.split('\n').filter((l) => l.trim() !== '').length;
}

function median(xs: number[]): number {
  const s = xs.toSorted((a, b) => a - b);
  return s[Math.floor(s.length / 2)] ?? 0;
}

const USAGE = 'usage: rule-parity.ts [--ref <git ref>] [--measure] [--golden] <rule>...';

export function main(argv: string[]): number {
  const rulesDir = import.meta.dirname;
  let ref = 'origin/main';
  let measure = false;
  let golden = false;
  const rules: string[] = [];
  for (let i = 0; i < argv.length; i++) {
    if (argv[i] === '--ref') ref = argv[++i] ?? '';
    else if (argv[i] === '--measure') measure = true;
    else if (argv[i] === '--golden') golden = true;
    else if (argv[i]!.startsWith('-')) throw new Error(USAGE);
    else rules.push(argv[i]!);
  }
  if (rules.length === 0 || !ref) throw new Error(USAGE);
  const tools = { roc: process.env.SINDRI_ROC || 'roc', zig: process.env.SINDRI_ZIG || 'zig' };
  let failed = 0;
  for (const rule of rules) {
    const fixtures = readFixtures(path.join(rulesDir, 'testdata', 'parity', rule));
    if (fixtures.length === 0) throw new Error(`no fixtures in testdata/parity/${rule}`);
    const built = build(rulesDir, rule, { ref, ...tools, cold: measure });
    const roc = loadRule(built.roc);
    const zig = loadRule(built.zig);
    const mismatches = compare(fixtures, roc, zig);
    for (const m of mismatches) {
      process.stdout.write(`${rule}: ${m.fixture} differs\n  roc: ${m.roc.error ?? m.roc.output}\n  zig: ${m.zig.error ?? m.zig.output}\n`);
    }
    failed += mismatches.length;
    if (golden && mismatches.length === 0) writeGolden(path.join(rulesDir, 'testdata', 'parity', rule), fixtures, roc);
    process.stdout.write(`${rule}: ${fixtures.length - mismatches.length}/${fixtures.length} fixtures byte-identical\n`);
    if (measure) {
      const times = (m: RuleModule) => median(fixtures.flatMap((f) => Array.from({ length: 20 }, () => m.evaluate(f.input).micros)));
      const rocLines = sourceLines(rocSource(rulesDir, rule, ref).split('\nexpect')[0]!);
      const zigLines = sourceLines(fs.readFileSync(path.join(rulesDir, `${rule}.zig`), 'utf8').split('\nconst testing')[0]!);
      process.stdout.write(
        `${rule}\tlines roc ${rocLines} zig ${zigLines}\tcold compile roc ${built.rocMillis.toFixed(0)} ms zig ${built.zigMillis.toFixed(0)} ms\twasm roc ${roc.bytes} zig ${zig.bytes} bytes\teval median roc ${times(roc).toFixed(0)} µs zig ${times(zig).toFixed(0)} µs\n`,
      );
    }
  }
  return failed === 0 ? 0 : 1;
}

if (import.meta.main) {
  try {
    process.exit(main(process.argv.slice(2)));
  } catch (error) {
    process.stderr.write(`rule-parity: ${(error as Error).message}\n`);
    process.exit(1);
  }
}
