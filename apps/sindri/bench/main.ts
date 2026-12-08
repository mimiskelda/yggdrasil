import { spawnSync } from 'node:child_process';
import { createHash, randomUUID } from 'node:crypto';
import { cpus, tmpdir } from 'node:os';
import {
  existsSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readlinkSync,
  realpathSync,
  rmSync,
  symlinkSync,
  utimesSync,
  writeFileSync,
} from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { parseArgs } from 'node:util';
import { defaultSeed, defaultTargets, generateFixture, rulesLink, type Fixture } from './fixture.ts';
import {
  aggregateScenario,
  buildResult,
  editedSource,
  formatSummary,
  rejectedArgs,
  selectScenarios,
  type Profile,
  type RunSample,
  type BenchResult,
  type Scenario,
  type ScenarioName,
  type ScenarioResult,
} from './scenarios.ts';

const usage = `Usage: ./sindri run //apps/sindri:bench -- [options]

  --sindri <path>     Sindri binary to measure (default: the binary ./sindri runs)
  --out <path>        result file (default: dist/sindri-bench.json)
  --base-root <dir>   also measure the checkout <dir> as the base, alternating it with
                      this one (the head) run by run; needs --base-out
  --base-sindri <path>
                      the base's Sindri binary (default: the binary <dir>/sindri runs)
  --base-out <path>   the base's result file
  --runs <n>          measured runs per scenario (default: 5)
  --quick-runs <n>    measured runs per millisecond scenario (default: 30)
  --targets <n>       fixture size in targets (default: ${defaultTargets})
  --seed <n>          fixture seed (default: ${defaultSeed})
  --scenario <name>   run only this scenario (repeatable)
  --jobs <n>          -j passed to sindri build
  --work-dir <dir>    where to generate the fixture (default: a new temporary directory)
  --keep              keep the work directory
`;

const racyMarginMs = 2000;

function fail(message: string): never {
  console.error(`bench: ${message}`);
  process.exit(1);
}

function positiveInt(name: string, value: string | undefined, fallback: number): number {
  if (value === undefined) return fallback;
  const n = Number(value);
  if (!Number.isInteger(n) || n <= 0) fail(`--${name} must be a positive integer, got ${value}`);
  return n;
}

const platform = () => `${process.platform}-${process.arch}`;

function run(argv: string[], opts: { cwd: string; env: NodeJS.ProcessEnv }): { exitCode: number; stdout: string; stderr: string } {
  const p = spawnSync(argv[0]!, argv.slice(1), { cwd: opts.cwd, env: opts.env, encoding: 'utf8', maxBuffer: 256 * 1024 * 1024 });
  if (p.error) fail(`cannot run ${argv[0]}: ${p.error.message}`);
  return { exitCode: p.status ?? -1, stdout: p.stdout, stderr: p.stderr };
}

function sha256(data: string | Buffer): string {
  return createHash('sha256').update(data).digest('hex');
}

function treeDigest(repo: string, dir: string): string | null {
  const r = run(['git', 'ls-files', '-z', '--cached', '--others', '--exclude-standard', '--', dir], { cwd: repo, env: process.env });
  if (r.exitCode !== 0) return null;
  const h = createHash('sha256');
  for (const path of [...new Set(r.stdout.split('\0').filter(Boolean))].toSorted()) {
    const abs = join(repo, path);
    if (!existsSync(abs)) continue;
    const contents = lstatSync(abs).isSymbolicLink() ? `link\0${readlinkSync(abs)}` : readFileSync(abs);
    h.update(`${path}\0${sha256(contents)}\n`);
  }
  return h.digest('hex');
}

function measuredInputs(repo: string): Record<string, string> {
  const inputs: Record<string, string> = { 'launcher source hash': launcherHash(repo) };
  for (const file of ['sindri', 'mise.toml', 'WORKSPACE.kdl']) {
    if (existsSync(join(repo, file))) inputs[file] = sha256(readFileSync(join(repo, file)));
  }
  for (const dir of ['libs/roc/build-rules', 'libs/zig/sindri-rule']) {
    const digest = treeDigest(repo, dir);
    if (digest !== null) inputs[dir] = digest;
  }
  return inputs;
}

function launcherHash(repo: string): string {
  const r = run([join(repo, 'sindri'), '--launcher-hash'], { cwd: repo, env: process.env });
  if (r.exitCode !== 0) fail(`./sindri --launcher-hash failed: ${r.stderr}`);
  return r.stdout.trim();
}

function launcherBinary(repo: string): string {
  const env = process.env;
  const cacheRoot =
    env.SINDRI_LAUNCHER_CACHE || (env.XDG_CACHE_HOME ? join(env.XDG_CACHE_HOME, 'sindri/launcher') : join(env.HOME ?? '', '.cache/sindri/launcher'));
  const entry = join(cacheRoot, `${launcherHash(repo)}-${platform()}`);
  const fromSource = !['', '0', 'false', undefined].includes(env.SINDRI_BUILD_FROM_SOURCE);
  for (const name of fromSource ? ['sindri-compiled'] : ['sindri-prebuilt', 'sindri-compiled']) {
    if (existsSync(join(entry, name))) return join(entry, name);
  }
  fail(`no launcher binary in ${entry}; run ./sindri --help once or pass --sindri <path>`);
}

const fixtureMtime = new Date('2000-01-01T00:00:00Z');

function writeFixture(root: string, fixture: Fixture): void {
  for (const [path, contents] of fixture.files) {
    mkdirSync(dirname(join(root, path)), { recursive: true });
    writeFileSync(join(root, path), contents);
    utimesSync(join(root, path), fixtureMtime, fixtureMtime);
  }
}

function commitFixture(root: string): void {
  const env = {
    ...Object.fromEntries(Object.entries(process.env).filter(([k]) => !k.startsWith('GIT_'))),
    GIT_CONFIG_GLOBAL: '/dev/null',
    GIT_CONFIG_NOSYSTEM: '1',
    GIT_AUTHOR_DATE: '2000-01-01T00:00:00Z',
    GIT_COMMITTER_DATE: '2000-01-01T00:00:00Z',
  };
  const config = ['-c', 'user.name=bench', '-c', 'user.email=bench@example.invalid', '-c', 'commit.gpgsign=false', '-c', 'core.hooksPath=/dev/null'];
  for (const args of [
    ['init', '-q', '-b', 'main'],
    ['add', '-A'],
    ['commit', '-q', '--no-verify', '-m', 'fixture'],
  ]) {
    const r = run(['git', ...config, ...args], { cwd: root, env });
    if (r.exitCode !== 0) throw new Error(`git ${args.join(' ')} in ${root} exited ${r.exitCode}:\n${r.stderr}`);
  }
  mkdirSync(join(root, '.git/info'), { recursive: true });
  writeFileSync(join(root, '.git/info/exclude'), '/.sindri/\n/sindri-out/\n');
}

function sleepUntil(t: number): void {
  const ms = t - Date.now();
  if (ms > 0) Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);
}

interface Context {
  repo: string;
  sindri: string;
  workspace: string;
  launcherCache: string;
  profilePath: string;
  fixture: Fixture;
  jobs: string[];
  env: NodeJS.ProcessEnv;
  lastSourceWrite: number;
}

function prepare(ctx: Context, scenario: Scenario, runIndex: number): void {
  switch (scenario.prepare) {
    case 'clear-caches':
      rmSync(join(ctx.workspace, '.sindri'), { recursive: true, force: true });
      rmSync(join(ctx.workspace, 'sindri-out'), { recursive: true, force: true });
      return;
    case 'edit-source':
      writeFileSync(join(ctx.workspace, ctx.fixture.editPath), editedSource(ctx.fixture.editPath, runIndex));
      ctx.lastSourceWrite = Date.now();
      return;
    case 'invalidate-rules':
      for (const dir of ['rules', 'eval', 'modules']) rmSync(join(ctx.workspace, '.sindri/cache', dir), { recursive: true, force: true });
      return;
    case 'none':
      return;
  }
}

function sindriArgs(ctx: Context, scenario: Scenario): string[] {
  return scenario.args[0] === 'build' ? [...scenario.args, ...ctx.jobs] : scenario.args;
}

function runSindri(
  ctx: Context,
  args: string[],
  unsupported: (r: { exitCode: number; stderr: string }) => boolean = () => false,
): { wallMs: number; profile: Profile } | null {
  rmSync(ctx.profilePath, { force: true });
  const start = performance.now();
  const r = run([ctx.sindri, ...args], { cwd: ctx.workspace, env: { ...ctx.env, SINDRI_PROFILE: '0', SINDRI_PROFILE_JSON: ctx.profilePath } });
  const wallMs = performance.now() - start;
  if (unsupported(r)) return null;
  if (r.exitCode !== 0) fail(`sindri ${args.join(' ')} exited ${r.exitCode}:\n${r.stdout}${r.stderr}`);
  if (!existsSync(ctx.profilePath)) fail(`sindri ${args.join(' ')} wrote no profile to SINDRI_PROFILE_JSON; is ${ctx.sindri} too old?`);
  return { wallMs, profile: JSON.parse(readFileSync(ctx.profilePath, 'utf8')) as Profile };
}

function settle(ctx: Context): void {
  sleepUntil(ctx.lastSourceWrite + racyMarginMs + 200);
  runSindri(ctx, ['build', '//...', ...ctx.jobs]);
}

function runLauncher(ctx: Context, args: string[]): number {
  const start = performance.now();
  const r = run([join(ctx.repo, 'sindri'), ...args], {
    cwd: ctx.repo,
    env: { ...ctx.env, SINDRI_LAUNCHER_CACHE: ctx.launcherCache, SINDRI_BUILD_FROM_SOURCE: '1' },
  });
  const wallMs = performance.now() - start;
  if (r.exitCode !== 0) fail(`./sindri ${args.join(' ')} exited ${r.exitCode}:\n${r.stderr}`);
  return wallMs;
}

function runOnce(ctx: Context, scenario: Scenario, runIndex: number, first: boolean): RunSample | null {
  prepare(ctx, scenario, runIndex);
  if (scenario.runner === 'launcher') return { wallMs: runLauncher(ctx, scenario.args), profile: null };
  return runSindri(ctx, sindriArgs(ctx, scenario), (r) => rejectedArgs(scenario, first ? 0 : 1, r));
}

function measure(sides: readonly Context[], scenario: Scenario, runs: number): (ScenarioResult | null)[] {
  for (const ctx of sides) if (scenario.settle) settle(ctx);
  const samples: (RunSample[] | null)[] = sides.map(() => []);
  const warmUp = scenario.quick ? 1 : 0;
  for (let i = -warmUp; i < runs; i++) {
    const order = i % 2 === 0 ? sides.map((_, k) => k) : sides.map((_, k) => sides.length - 1 - k);
    for (const k of order) {
      if (samples[k] === null) continue;
      const sample = runOnce(sides[k]!, scenario, i, i === -warmUp);
      if (sample === null) samples[k] = null;
      else if (i >= 0) samples[k]!.push(sample);
    }
  }
  return samples.map((s) => (s === null ? null : aggregateScenario(scenario, s)));
}

function toolEnv(tree: string): NodeJS.ProcessEnv {
  const which = (tool: string) => {
    const r = spawnSync('mise', ['which', tool], { cwd: tree, encoding: 'utf8' });
    return r.status === 0 ? r.stdout.trim() : null;
  };
  const env: NodeJS.ProcessEnv = {};
  const roc = which('roc');
  const bun = which('bun');
  if (roc) env.SINDRI_ROC = roc;
  if (bun) env.PATH = `${dirname(bun)}:${process.env.PATH ?? ''}`;
  return env;
}

interface Side {
  repo: string;
  sindri: string;
  out: string;
  pair?: NonNullable<BenchResult['pair']>;
}

function setUp(side: Side, dir: string, opts: { seed: number; targets: number; jobs: string[]; launcher: boolean; toolEnv: boolean }): Context {
  const rulesDir = join(side.repo, 'libs/roc/build-rules');
  const workspace = join(dir, 'workspace');
  rmSync(workspace, { recursive: true, force: true });
  mkdirSync(workspace, { recursive: true });
  const fixture = generateFixture({ seed: opts.seed, targets: opts.targets });
  writeFixture(workspace, fixture);
  symlinkSync(rulesDir, join(workspace, rulesLink));
  commitFixture(workspace);
  const ctx: Context = {
    repo: side.repo,
    sindri: side.sindri,
    workspace: realpathSync(workspace),
    launcherCache: join(dir, 'launcher-cache'),
    profilePath: join(dir, 'profile.json'),
    fixture,
    jobs: opts.jobs,
    env: {
      ...Object.fromEntries(
        Object.entries(process.env).filter(
          ([k]) => k !== 'SINDRI_PROFILE' && k !== 'SINDRI_PROFILE_JSON' && !k.startsWith('SINDRI_REMOTE_') && !k.startsWith('GIT_'),
        ),
      ),
      ...(opts.toolEnv ? toolEnv(side.repo) : {}),
      SINDRI_CACHE_DIR: 'workspace',
    },
    lastSourceWrite: Date.now(),
  };
  if (opts.launcher) {
    const entry = join(ctx.launcherCache, `${launcherHash(side.repo)}-${platform()}`);
    rmSync(ctx.launcherCache, { recursive: true, force: true });
    mkdirSync(entry, { recursive: true });
    symlinkSync(side.sindri, join(entry, 'sindri-compiled'));
  }
  return ctx;
}

function main(): void {
  const { values } = parseArgs({
    args: process.argv.slice(2),
    options: {
      sindri: { type: 'string' },
      out: { type: 'string' },
      'base-root': { type: 'string' },
      'base-sindri': { type: 'string' },
      'base-out': { type: 'string' },
      runs: { type: 'string' },
      'quick-runs': { type: 'string' },
      targets: { type: 'string' },
      seed: { type: 'string' },
      scenario: { type: 'string', multiple: true },
      jobs: { type: 'string' },
      'work-dir': { type: 'string' },
      keep: { type: 'boolean' },
      help: { type: 'boolean', short: 'h' },
    },
  });
  if (values.help) {
    process.stdout.write(usage);
    return;
  }
  const repo = process.env.SINDRI_WORKSPACE_ROOT || resolve(dirname(fileURLToPath(import.meta.url)), '../../..');
  const runs = positiveInt('runs', values.runs, 5);
  const quickRuns = positiveInt('quick-runs', values['quick-runs'], 30);
  const targets = positiveInt('targets', values.targets, defaultTargets);
  const seed = positiveInt('seed', values.seed, defaultSeed);
  let selected: Scenario[];
  try {
    selected = selectScenarios(values.scenario ?? []);
  } catch (e) {
    fail((e as Error).message);
  }
  const paired = values['base-root'] !== undefined;
  if (paired !== (values['base-out'] !== undefined)) fail('--base-root and --base-out go together');
  if (!paired && values['base-sindri'] !== undefined) fail('--base-sindri needs --base-root');

  const head: Side = {
    repo,
    sindri: realpathSync(resolve(values.sindri ?? launcherBinary(repo))),
    out: resolve(values.out ?? join(repo, 'dist/sindri-bench.json')),
  };
  const sides: Side[] = [head];
  if (paired) {
    const baseRepo = resolve(values['base-root']!);
    const id = randomUUID();
    sides.unshift({
      repo: baseRepo,
      sindri: realpathSync(resolve(values['base-sindri'] ?? launcherBinary(baseRepo))),
      out: resolve(values['base-out']!),
      pair: { id, side: 'base' },
    });
    head.pair = { id, side: 'head' };
  }

  for (const side of sides) {
    const rulesDir = join(side.repo, 'libs/roc/build-rules');
    if (!existsSync(join(rulesDir, 'platform/targets/wasm32/host.wasm'))) {
      fail(`${rulesDir}/platform/targets/wasm32/host.wasm is missing; run ./sindri --help once to build it`);
    }
  }
  const work = values['work-dir'] ? resolve(values['work-dir']) : mkdtempSync(join(tmpdir(), 'sindri-bench-'));
  const cleanUp = () => {
    if (!values.keep && !values['work-dir']) rmSync(work, { recursive: true, force: true });
  };
  const opts = {
    seed,
    targets,
    jobs: values.jobs ? ['-j', String(positiveInt('jobs', values.jobs, 1))] : [],
    launcher: selected.some((s) => s.runner === 'launcher'),
    toolEnv: paired,
  };
  let contexts: Context[];
  try {
    contexts = sides.map((side) => setUp(side, paired ? join(work, side.pair!.side) : work, opts));
  } catch (e) {
    cleanUp();
    fail((e as Error).message);
  }

  const { stats } = contexts[0]!.fixture;
  for (const ctx of contexts) console.error(`bench: ${stats.targets} targets (${stats.packages} packages, seed ${seed}) in ${ctx.workspace}`);
  const measured = sides.map((s) => s.sindri).join(' and ');
  console.error(`bench: measuring ${measured}${paired ? ', alternating run by run' : ''}, ${runs} runs per scenario (${quickRuns} for the millisecond ones)`);
  const results: Array<Array<[ScenarioName, ScenarioResult]>> = sides.map(() => []);
  try {
    for (const scenario of selected) {
      console.error(`bench: ${scenario.name}`);
      const r = measure(contexts, scenario, scenario.quick ? quickRuns : runs);
      for (const [k, side] of sides.entries()) {
        if (r[k] === null) console.error(`bench: ${scenario.name}: skipped, ${side.sindri} rejects ${scenario.args.join(' ')}`);
        else results[k]!.push([scenario.name, r[k]!]);
      }
    }
  } finally {
    cleanUp();
  }

  for (const [k, side] of sides.entries()) {
    const result = buildResult(
      {
        sindri: { path: side.sindri, sha256: sha256(readFileSync(side.sindri)) },
        host: { os: process.platform, arch: process.arch, cpus: cpus().length },
        fixture: stats,
        runs,
        quick_runs: quickRuns,
        inputs: measuredInputs(side.repo),
        ...(side.pair ? { pair: side.pair } : {}),
      },
      results[k]!,
    );
    mkdirSync(dirname(side.out), { recursive: true });
    writeFileSync(side.out, `${JSON.stringify(result, null, 2)}\n`);
    if (paired) console.log(`\n${side.pair!.side}:`);
    console.log(formatSummary(result));
    console.log(`\nwrote ${side.out}`);
  }
}

main();
