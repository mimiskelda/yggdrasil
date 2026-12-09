import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { createHash } from 'node:crypto';
import { chmodSync, copyFileSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { createServer, type IncomingHttpHeaders, type Server } from 'node:http';
import type { AddressInfo } from 'node:net';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { after, afterEach, before, describe, test } from 'node:test';

const LAUNCHER = join(import.meta.dirname, '..', 'sindri');
const PLATFORM = `${process.platform}-${process.arch}`;
const PREBUILT = '#!/bin/sh\necho "prebuilt $*"\n';

type Request = { url: string; headers: IncomingHttpHeaders };
type Route = { status?: number; type?: string; body: string | Buffer };

let server: Server;
let base = '';
let routes = new Map<string, Route>();
let requests: Request[] = [];
const roots: string[] = [];

before(async () => {
  server = createServer((req, res) => {
    requests.push({ url: req.url ?? '', headers: req.headers });
    const route = routes.get(req.url ?? '');
    res.writeHead(route ? (route.status ?? 200) : 404, { 'content-type': route?.type ?? 'application/octet-stream' });
    res.end(route ? route.body : 'not found');
  });
  await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve));
  base = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
});

after(() => {
  server.close();
});

afterEach(() => {
  routes = new Map();
  requests = [];
  for (const root of roots.splice(0)) rmSync(root, { recursive: true, force: true });
});

function write(path: string, content: string, mode?: number): void {
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, content);
  if (mode !== undefined) chmodSync(path, mode);
}

const sha256 = (data: string | Buffer): string => createHash('sha256').update(data).digest('hex');

type Workspace = { root: string; env: Record<string, string>; compiles: () => number; curlArgs: () => string };

function workspace(): Workspace {
  const dir = mkdtempSync(join(tmpdir(), 'sindri-launcher-test-'));
  roots.push(dir);
  const root = join(dir, 'repo');
  write(join(root, 'WORKSPACE.kdl'), 'workspace "test"\n');
  write(join(root, 'mise.toml'), '[tools]\nzig = "0.17.1"\n');
  write(join(root, 'apps/sindri/build.zig'), '// build\n');
  write(join(root, 'apps/sindri/build.zig.zon'), '.{ .dependencies = .{ .kdl = .{ .path = "../../libs/zig/kdl" } } }\n');
  write(join(root, 'apps/sindri/wasmtime.version'), '50.0.2\n');
  write(join(root, 'apps/sindri/src/main.zig'), 'pub fn main() void {}\n');
  write(join(root, 'libs/zig/kdl/build.zig'), '// kdl build\n');
  write(join(root, 'libs/zig/kdl/build.zig.zon'), '.{}\n');
  write(join(root, 'libs/zig/kdl/src/root.zig'), '// kdl\n');
  copyFileSync(LAUNCHER, join(root, 'sindri'));
  chmodSync(join(root, 'sindri'), 0o755);
  const log = join(dir, 'zig.log');
  const zig = join(dir, 'tools/zig');
  write(
    zig,
    [
      '#!/bin/sh',
      `echo "$*" >> '${log}'`,
      'while [ $# -gt 0 ]; do if [ "$1" = --prefix ]; then prefix=$2; fi; shift; done',
      'mkdir -p "$prefix/bin"',
      `printf '#!/bin/sh\\necho "compiled $*"\\n' > "$prefix/bin/sindri"`,
    ].join('\n') + '\n',
    0o755,
  );
  const curlLog = join(dir, 'curl.log');
  write(join(dir, 'tools/bun'), '#!/bin/sh\n', 0o755);
  write(join(dir, 'tools/curl'), `#!/bin/sh\nprintf '%s\\n' "$*" >> '${curlLog}'\nexec /usr/bin/curl "$@"\n`, 0o755);
  const env: Record<string, string> = {
    PATH: '/usr/bin:/bin',
    HOME: join(dir, 'home'),
    XDG_CACHE_HOME: join(dir, 'cache'),
    SINDRI_ZIG: zig,
    SINDRI_BUN: join(dir, 'tools/bun'),
    SINDRI_GITHUB_API: base,
    SINDRI_PREBUILT_REPO: 'acme/repo',
    GH_CONFIG_DIR: join(dir, 'gh'),
  };
  const compiles = () => (existsSync(log) ? readFileSync(log, 'utf8').trim().split('\n').length : 0);
  const curlArgs = () => (existsSync(curlLog) ? readFileSync(curlLog, 'utf8') : '');
  return { root, env, compiles, curlArgs };
}

type Result = { code: number | null; stdout: string; stderr: string };

function launch(ws: Workspace, args: string[], extraEnv: Record<string, string> = {}): Promise<Result> {
  return new Promise((resolve, reject) => {
    const child = spawn(join(ws.root, 'sindri'), args, { cwd: join(ws.root, 'apps'), env: { ...ws.env, ...extraEnv } });
    let stdout = '';
    let stderr = '';
    child.stdout.on('data', (chunk: Buffer) => (stdout += chunk));
    child.stderr.on('data', (chunk: Buffer) => (stderr += chunk));
    child.on('error', reject);
    child.on('close', (code) => resolve({ code, stdout, stderr }));
  });
}

async function sourceHash(ws: Workspace): Promise<string> {
  const { code, stdout } = await launch(ws, ['--launcher-hash']);
  assert.equal(code, 0);
  assert.match(stdout, /^[0-9a-f]{64}\n$/);
  return stdout.trim();
}

function writeManifest(ws: Workspace, hash: string, asset: { sha256: string; url: string }, platform = PLATFORM): void {
  const manifest = { tag: 'sindri-v1.2.0', hash, assets: [{ platform, sha256: asset.sha256, url: asset.url }] };
  write(join(ws.root, 'apps/sindri/prebuilt.json'), `${JSON.stringify(manifest, null, 2)}\n`);
}

async function publish(ws: Workspace, body: string | Buffer = PREBUILT, digest = sha256(body)): Promise<void> {
  routes.set('/assets/sindri', { body });
  writeManifest(ws, await sourceHash(ws), { sha256: digest, url: `${base}/assets/sindri` });
}

async function publishByHash(
  ws: Workspace,
  { body = PREBUILT, digest = sha256(body), platform = PLATFORM }: { body?: string; digest?: string; platform?: string } = {},
): Promise<string> {
  const hash = await sourceHash(ws);
  const name = `sindri-${platform}`;
  const asset = (id: number, assetName: string) => ({
    url: `${base}/repos/acme/repo/releases/assets/${id}`,
    id,
    name: assetName,
    browser_download_url: `https://github.com/acme/repo/releases/download/sindri-prebuilt-${hash}/${assetName}`,
    uploader: { url: `${base}/users/bot` },
  });
  const release = { url: `${base}/repos/acme/repo/releases/1`, tag_name: `sindri-prebuilt-${hash}`, assets: [asset(11, name), asset(12, `${name}.sha256`)] };
  routes.set(`/repos/acme/repo/releases/tags/sindri-prebuilt-${hash}`, { type: 'application/json', body: JSON.stringify(release) });
  routes.set('/repos/acme/repo/releases/assets/11', { body });
  routes.set('/repos/acme/repo/releases/assets/12', { body: `${digest}  ${name}\n` });
  return hash;
}

const TOKEN = { GH_TOKEN: 'secret-token' };

describe('./sindri launcher', () => {
  test('runs the prebuilt binary when the manifest lists the source hash, without compiling', async () => {
    const ws = workspace();
    await publish(ws);
    const first = await launch(ws, ['query', '//...']);
    assert.deepEqual([first.code, first.stdout, first.stderr], [0, 'prebuilt query //...\n', '']);
    assert.equal(ws.compiles(), 0);
    const downloads = requests.length;
    const second = await launch(ws, ['build']);
    assert.equal(second.stdout, 'prebuilt build\n');
    assert.equal(requests.length, downloads);
  });

  test('finds zig and bun in the first mise bin directory that has each, asking mise once, and puts them first on PATH', async () => {
    const ws = workspace();
    const dir = dirname(ws.root);
    const miseLog = join(dir, 'mise.log');
    const canary = join(dir, 'mise/bun-canary');
    const tools = join(dir, 'tools');
    write(join(canary, 'bun'), '#!/bin/sh\n', 0o755);
    write(join(dir, 'mise/not-executable/zig'), '#!/bin/sh\n', 0o644);
    write(
      join(dir, 'mise-bin/mise'),
      `#!/bin/sh\necho "$*" >> '${miseLog}'\nprintf '%s\\n' '${join(dir, 'mise/missing')}' '${join(dir, 'mise/not-executable')}' '${canary}' '${tools}'\n`,
      0o755,
    );
    const env = { SINDRI_ZIG: '', SINDRI_BUN: '', PATH: `${join(dir, 'mise-bin')}:/usr/bin:/bin` };
    await publish(ws, '#!/bin/sh\necho "$(command -v zig) $(command -v bun)"\n');
    writeFileSync(miseLog, '');
    const result = await launch(ws, ['query'], env);
    assert.deepEqual([result.code, result.stdout], [0, `${join(tools, 'zig')} ${join(canary, 'bun')}\n`]);
    assert.equal(readFileSync(miseLog, 'utf8'), 'bin-paths\n');

    writeFileSync(miseLog, '');
    const overridden = await launch(ws, ['query'], { ...env, SINDRI_ZIG: join(tools, 'zig'), SINDRI_BUN: join(tools, 'bun') });
    assert.deepEqual([overridden.code, overridden.stdout], [0, `${join(tools, 'zig')} ${join(tools, 'bun')}\n`]);
    assert.equal(readFileSync(miseLog, 'utf8'), '');
  });

  test('compiles when the manifest lists a different hash, and caches the compiled binary', async () => {
    const ws = workspace();
    routes.set('/assets/sindri', { body: PREBUILT });
    writeManifest(ws, '0'.repeat(64), { sha256: sha256(PREBUILT), url: `${base}/assets/sindri` });
    const first = await launch(ws, ['query']);
    assert.equal(first.code, 0);
    assert.equal(first.stdout, 'compiled query\n');
    assert.equal(requests.length, 0);
    assert.equal(ws.compiles(), 1);
    assert.match(readFileSync(join(dirname(ws.root), 'zig.log'), 'utf8'), /^build -Doptimize=ReleaseFast --prefix \S+ -Dwasmtime-link=static -Dcpu=baseline/);
    assert.equal((await launch(ws, ['query'])).stdout, 'compiled query\n');
    assert.equal(ws.compiles(), 1);
  });

  for (const { target, mode } of [
    { target: 'native', mode: {} },
    { target: 'native-debug', mode: { SINDRI_LAUNCHER_OPTIMIZE: 'Debug' } },
  ]) {
    test(`compiles with exactly the flags apps/sindri/BUILD.kdl's :${target} uses, on every platform`, async () => {
      const build = readFileSync(join(import.meta.dirname, '..', 'apps/sindri/BUILD.kdl'), 'utf8');
      const start = build.indexOf(`zig_compile "${target}"`);
      assert.ok(start >= 0, `BUILD.kdl has zig_compile "${target}"`);
      const block = build.slice(start);
      const body = block.slice(0, block.indexOf('\n}\n'));
      const optimize = body.match(/^\s*optimize "(\w+)"/m)?.[1] ?? 'ReleaseFast';
      const common = [...body.slice(0, body.indexOf('select')).matchAll(/"(-D[^"]+)"/g)].map((m) => m[1]);
      const arms = [...body.matchAll(/os="(\w+)" arch="(\w+)" "(-Dtarget=[^"]+)"/g)].map(([, os = '', arch = '', flag = '']) => ({ os, arch, flag }));
      assert.ok(arms.length >= 3, 'BUILD.kdl selects a -Dtarget per release platform');
      const uname = { linux: 'Linux', macos: 'Darwin' } as Record<string, string>;
      const machine = { x86_64: 'x86_64', aarch64: 'arm64' } as Record<string, string>;
      const cases = [
        ...arms.map(({ os, arch, flag }) => ({ name: `${os}-${arch}`, s: uname[os], m: machine[arch], glibc: true, target: [flag] })),
        { name: 'macos-x86_64 (no release target)', s: 'Darwin', m: 'x86_64', glibc: false, target: [] },
        { name: 'linux-x86_64 without glibc', s: 'Linux', m: 'x86_64', glibc: false, target: [] },
      ];
      for (const c of cases) {
        assert.ok(c.s && c.m, `BUILD.kdl selects an unknown platform: ${c.name}`);
        const ws = workspace();
        const bin = join(dirname(ws.root), 'host-bin');
        write(join(bin, 'uname'), `#!/bin/sh\ncase "$1" in -s) echo ${c.s} ;; -m) echo ${c.m} ;; esac\n`, 0o755);
        write(join(bin, 'getconf'), c.glibc ? '#!/bin/sh\necho "glibc 2.39"\n' : '#!/bin/sh\nexit 1\n', 0o755);
        write(join(bin, 'bun'), '#!/bin/sh\n', 0o755);
        // eslint-disable-next-line no-await-in-loop -- each launch writes zig.log, which is read before the next
        assert.equal((await launch(ws, ['query'], { SINDRI_BUN: join(bin, 'bun'), ...mode })).stdout, 'compiled query\n', c.name);
        const call = readFileSync(join(dirname(ws.root), 'zig.log'), 'utf8').trim();
        assert.equal(call.replace(/ --prefix \S+/, ''), ['build', `-Doptimize=${optimize}`, ...common, ...c.target].join(' '), c.name);
      }
    });
  }

  test('SINDRI_LAUNCHER_OPTIMIZE=Debug compiles a Debug binary that a ReleaseFast launch never runs, and the reverse', async () => {
    const ws = workspace();
    const debug = { SINDRI_LAUNCHER_OPTIMIZE: 'Debug' };
    const first = await launch(ws, ['query'], debug);
    assert.deepEqual([first.code, first.stdout, first.stderr], [0, 'compiled query\n', 'sindri: building sindri (Debug) from apps/sindri...\n']);
    assert.match(readFileSync(join(dirname(ws.root), 'zig.log'), 'utf8'), /^build -Doptimize=Debug --prefix \S+ -Dwasmtime-link=dynamic -Dcpu=baseline/);
    assert.equal((await launch(ws, ['query'], debug)).stdout, 'compiled query\n');
    assert.equal(ws.compiles(), 1);
    const release = await launch(ws, ['query']);
    assert.equal(release.stderr, 'sindri: building sindri from apps/sindri...\n');
    assert.equal(ws.compiles(), 2);
    assert.match(readFileSync(join(dirname(ws.root), 'zig.log'), 'utf8').split('\n')[1] ?? '', /^build -Doptimize=ReleaseFast /);
    await launch(ws, ['query'], { SINDRI_LAUNCHER_OPTIMIZE: 'ReleaseFast' });
    await launch(ws, ['query'], debug);
    assert.equal(ws.compiles(), 2);
  });

  test('SINDRI_LAUNCHER_OPTIMIZE=Debug runs the prebuilt release binary when one matches, without compiling', async () => {
    const ws = workspace();
    await publish(ws);
    assert.equal((await launch(ws, ['query'], { SINDRI_LAUNCHER_OPTIMIZE: 'Debug' })).stdout, 'prebuilt query\n');
    assert.equal(ws.compiles(), 0);
    const fetched = workspace();
    await publishByHash(fetched);
    assert.equal((await launch(fetched, ['--launcher-fetch'], { ...TOKEN, SINDRI_LAUNCHER_OPTIMIZE: 'Debug' })).code, 0);
    assert.equal((await launch(fetched, ['query'], { SINDRI_LAUNCHER_OPTIMIZE: 'Debug' })).stdout, 'prebuilt query\n');
    assert.equal(fetched.compiles(), 0);
  });

  test('SINDRI_LAUNCHER_OPTIMIZE=Debug keeps SINDRI_WASMTIME_LINK, and an unknown mode fails before anything runs', async () => {
    const ws = workspace();
    await launch(ws, ['query'], { SINDRI_LAUNCHER_OPTIMIZE: 'Debug', SINDRI_WASMTIME_LINK: 'static' });
    assert.match(readFileSync(join(dirname(ws.root), 'zig.log'), 'utf8'), /^build -Doptimize=Debug --prefix \S+ -Dwasmtime-link=static /);
    const unknown = await launch(ws, ['query'], { SINDRI_LAUNCHER_OPTIMIZE: 'ReleaseSmall' });
    assert.deepEqual([unknown.code, unknown.stdout], [1, '']);
    assert.match(unknown.stderr, /SINDRI_LAUNCHER_OPTIMIZE must be ReleaseFast or Debug, not 'ReleaseSmall'/);
    assert.equal(ws.compiles(), 1);
  });

  test('compiles when a Sindri source changes after the manifest was written', async () => {
    const ws = workspace();
    await publish(ws);
    write(join(ws.root, 'libs/zig/kdl/src/root.zig'), '// kdl, edited\n');
    assert.equal((await launch(ws, ['run'])).stdout, 'compiled run\n');
    assert.equal(ws.compiles(), 1);
  });

  test('falls back to compiling, silently, when the download does not match its sha256', async () => {
    const ws = workspace();
    await publish(ws, PREBUILT.replace('prebuilt', 'tampered'), sha256(PREBUILT));
    const quiet = await launch(ws, ['query']);
    assert.equal(quiet.code, 0);
    assert.equal(quiet.stdout, 'compiled query\n');
    assert.doesNotMatch(quiet.stderr, /sha256|prebuilt/);

    const verbose = workspace();
    await publish(verbose, PREBUILT.replace('prebuilt', 'tampered'), sha256(PREBUILT));
    const noisy = await launch(verbose, ['query'], { SINDRI_VERBOSE: '1' });
    assert.equal(noisy.stdout, 'compiled query\n');
    assert.match(noisy.stderr, /has sha256 [0-9a-f]{64}, expected [0-9a-f]{64}\n/);
  });

  test('falls back to compiling when the download fails or the binary does not run', async () => {
    const missing = workspace();
    writeManifest(missing, await sourceHash(missing), { sha256: sha256(PREBUILT), url: `${base}/assets/gone` });
    assert.equal((await launch(missing, ['query'])).stdout, 'compiled query\n');

    const broken = workspace();
    await publish(broken, '#!/bin/sh\nexit 3\n');
    assert.equal((await launch(broken, ['query'])).stdout, 'compiled query\n');
    assert.equal((await launch(broken, ['query'])).stdout, 'compiled query\n');
    assert.equal(broken.compiles(), 1);
  });

  test('SINDRI_VERBOSE=1 says why a download failed or a prebuilt binary does not run', async () => {
    const missing = workspace();
    writeManifest(missing, await sourceHash(missing), { sha256: sha256(PREBUILT), url: `${base}/assets/gone` });
    const gone = await launch(missing, ['query'], { SINDRI_VERBOSE: '1' });
    assert.equal(gone.stdout, 'compiled query\n');
    assert.match(gone.stderr, /curl: \(22\)[^\n]*404/);
    assert.match(gone.stderr, /could not download [^\n]*\/assets\/gone\n/);

    const failing = workspace();
    await publish(failing, '#!/bin/sh\necho "libcurl.so.4: cannot open shared object file" >&2\nexit 127\n');
    const failed = await launch(failing, ['query'], { SINDRI_VERBOSE: '1' });
    assert.equal(failed.stdout, 'compiled query\n');
    assert.match(failed.stderr, /does not run here: `--help` exited with status 127\nsindri: {3}libcurl\.so\.4: cannot open shared object file\n/);

    const crashing = workspace();
    await publish(crashing, '#!/bin/sh\nkill -ILL $$\n');
    const crashed = await launch(crashing, ['--launcher-fetch'], { SINDRI_VERBOSE: '1' });
    assert.equal(crashed.code, 1);
    assert.match(crashed.stderr, /does not run here: `--help` was killed by signal SIGILL \(exit status 132\)/);
    assert.equal(crashing.compiles(), 0);
  });

  test('ignores manifest entries for other platforms', async () => {
    const ws = workspace();
    routes.set('/assets/sindri', { body: PREBUILT });
    writeManifest(ws, await sourceHash(ws), { sha256: sha256(PREBUILT), url: `${base}/assets/sindri` }, 'plan9-mips');
    assert.equal((await launch(ws, ['query'])).stdout, 'compiled query\n');
  });

  test('downloads private GitHub release assets through the API with GH_TOKEN', async () => {
    const ws = workspace();
    const name = `sindri-${PLATFORM}`;
    const release = {
      url: `${base}/repos/acme/repo/releases/1`,
      assets: [
        { url: `${base}/repos/acme/repo/releases/assets/7`, id: 7, name: `${name}.sha256`, uploader: { url: `${base}/users/bot` } },
        { url: `${base}/repos/acme/repo/releases/assets/8`, id: 8, name, uploader: { url: `${base}/users/bot` } },
      ],
    };
    routes.set('/repos/acme/repo/releases/tags/sindri-v1.2.0', { type: 'application/json', body: JSON.stringify(release) });
    routes.set('/repos/acme/repo/releases/assets/8', { body: PREBUILT });
    writeManifest(ws, await sourceHash(ws), {
      sha256: sha256(PREBUILT),
      url: `https://github.com/acme/repo/releases/download/sindri-v1.2.0/${name}`,
    });
    const result = await launch(ws, ['query'], { GH_TOKEN: 'secret-token' });
    assert.equal(result.stdout, 'prebuilt query\n');
    assert.deepEqual(
      requests.map((r) => [r.url, r.headers.authorization, r.headers.accept]),
      [
        ['/repos/acme/repo/releases/tags/sindri-v1.2.0', 'Bearer secret-token', 'application/vnd.github+json'],
        ['/repos/acme/repo/releases/assets/8', 'Bearer secret-token', 'application/octet-stream'],
      ],
    );
  });

  test('never puts the GitHub token on the curl command line', async () => {
    const ws = workspace();
    const name = `sindri-${PLATFORM}`;
    const release = { assets: [{ url: `${base}/repos/acme/repo/releases/assets/8`, id: 8, name }] };
    routes.set('/repos/acme/repo/releases/tags/sindri-v1.2.0', { type: 'application/json', body: JSON.stringify(release) });
    writeManifest(ws, await sourceHash(ws), {
      sha256: sha256(PREBUILT),
      url: `https://github.com/acme/repo/releases/download/sindri-v1.2.0/${name}`,
    });
    await publishByHash(ws);
    assert.equal((await launch(ws, ['query'], TOKEN)).stdout, 'prebuilt query\n');
    assert.deepEqual(
      requests.map((r) => [r.url, r.headers.authorization]),
      [
        ['/repos/acme/repo/releases/tags/sindri-v1.2.0', 'Bearer secret-token'],
        ['/repos/acme/repo/releases/assets/8', 'Bearer secret-token'],
        [`/repos/acme/repo/releases/tags/sindri-prebuilt-${await sourceHash(ws)}`, 'Bearer secret-token'],
        ['/repos/acme/repo/releases/assets/12', 'Bearer secret-token'],
        ['/repos/acme/repo/releases/assets/11', 'Bearer secret-token'],
      ],
    );
    assert.match(ws.curlArgs(), /releases\/assets\/11/);
    assert.doesNotMatch(ws.curlArgs(), /secret-token/);
  });

  test('SINDRI_LAUNCHER_KEEP keeps that many cache entries, and a value that is not a number fails before anything runs', async () => {
    const ws = workspace();
    const cache = join(ws.env.XDG_CACHE_HOME!, 'sindri/launcher');
    const entries = () => readdirSync(cache).filter((e) => /^[0-9a-f]{64}-/.test(e) && !e.endsWith('.lock'));
    assert.equal((await launch(ws, ['a'], { SINDRI_LAUNCHER_KEEP: '1' })).stdout, 'compiled a\n');
    write(join(ws.root, 'apps/sindri/src/main.zig'), 'pub fn main() void { _ = 1; }\n');
    assert.equal((await launch(ws, ['b'], { SINDRI_LAUNCHER_KEEP: '1' })).stdout, 'compiled b\n');
    assert.deepEqual(entries(), [`${await sourceHash(ws)}-${PLATFORM}`]);
    const bads = await Promise.all(['1d;e touch pwned', '-1', 'eight'].map((keep) => launch(ws, ['c'], { SINDRI_LAUNCHER_KEEP: keep })));
    for (const bad of bads) {
      assert.equal(bad.code, 1);
      assert.equal(bad.stdout, '');
      assert.match(bad.stderr, /SINDRI_LAUNCHER_KEEP must be a number/);
    }
    assert.equal(ws.compiles(), 2);
  });

  test('sends no token to download hosts other than the GitHub API', async () => {
    const ws = workspace();
    await publish(ws);
    assert.equal((await launch(ws, ['query'], { GH_TOKEN: 'secret-token' })).stdout, 'prebuilt query\n');
    assert.deepEqual(
      requests.map((r) => r.headers.authorization),
      [undefined],
    );
  });

  test('SINDRI_BUILD_FROM_SOURCE=1 compiles even when a prebuilt binary matches', async () => {
    const ws = workspace();
    await publish(ws);
    assert.equal((await launch(ws, ['query'])).stdout, 'prebuilt query\n');
    assert.equal((await launch(ws, ['query'], { SINDRI_BUILD_FROM_SOURCE: '1' })).stdout, 'compiled query\n');
    assert.equal(ws.compiles(), 1);
  });

  test('--launcher-fetch readies a prebuilt binary and fails, without compiling, when there is none', async () => {
    const ws = workspace();
    await publish(ws);
    const fetched = await launch(ws, ['--launcher-fetch']);
    assert.deepEqual([fetched.code, fetched.stdout], [0, '']);
    assert.equal((await launch(ws, ['query'])).stdout, 'prebuilt query\n');

    const unlisted = workspace();
    const missed = await launch(unlisted, ['--launcher-fetch']);
    assert.equal(missed.code, 1);
    assert.equal(unlisted.compiles(), 0);
  });

  test('on a manifest miss, uses the binary published for the source hash, verified by its sidecar, and caches it', async () => {
    const ws = workspace();
    const hash = await publishByHash(ws);
    const first = await launch(ws, ['query'], TOKEN);
    assert.deepEqual([first.code, first.stdout, first.stderr], [0, 'prebuilt query\n', '']);
    assert.equal(ws.compiles(), 0);
    assert.deepEqual(
      requests.map((r) => [r.url, r.headers.authorization, r.headers.accept]),
      [
        [`/repos/acme/repo/releases/tags/sindri-prebuilt-${hash}`, 'Bearer secret-token', 'application/vnd.github+json'],
        ['/repos/acme/repo/releases/assets/12', 'Bearer secret-token', 'application/octet-stream'],
        ['/repos/acme/repo/releases/assets/11', 'Bearer secret-token', 'application/octet-stream'],
      ],
    );
    const lookups = requests.length;
    assert.equal((await launch(ws, ['build'], TOKEN)).stdout, 'prebuilt build\n');
    assert.equal(requests.length, lookups);
  });

  test('prefers the manifest, and falls back to the hash release when the manifest asset cannot be downloaded', async () => {
    const listed = workspace();
    await publish(listed);
    await publishByHash(listed, { body: PREBUILT.replace('prebuilt', 'by-hash') });
    assert.equal((await launch(listed, ['query'], TOKEN)).stdout, 'prebuilt query\n');
    assert.deepEqual(
      requests.map((r) => r.url),
      ['/assets/sindri'],
    );

    const unreleased = workspace();
    writeManifest(unreleased, await sourceHash(unreleased), { sha256: sha256(PREBUILT), url: `${base}/assets/not-yet` });
    await publishByHash(unreleased);
    assert.equal((await launch(unreleased, ['query'], TOKEN)).stdout, 'prebuilt query\n');
    assert.equal(unreleased.compiles(), 0);
  });

  test('compiles when no release exists for the source hash or it has no binary for this platform', async () => {
    const missing = workspace();
    const result = await launch(missing, ['query'], { ...TOKEN, SINDRI_VERBOSE: '1' });
    assert.equal(result.stdout, 'compiled query\n');
    assert.match(result.stderr, /no release sindri-prebuilt-[0-9a-f]{64} in acme\/repo/);
    assert.equal(requests.length, 1);

    const other = workspace();
    await publishByHash(other, { platform: 'plan9-mips' });
    assert.equal((await launch(other, ['query'], TOKEN)).stdout, 'compiled query\n');
    assert.equal(requests.length, 2);
  });

  test('compiles, silently, when the hash release binary does not match its sidecar or does not run', async () => {
    const tampered = workspace();
    await publishByHash(tampered, { body: PREBUILT.replace('prebuilt', 'tampered'), digest: sha256(PREBUILT) });
    const quiet = await launch(tampered, ['query'], TOKEN);
    assert.deepEqual([quiet.code, quiet.stdout, quiet.stderr], [0, 'compiled query\n', 'sindri: building sindri from apps/sindri...\n']);

    const noisy = workspace();
    await publishByHash(noisy, { body: PREBUILT.replace('prebuilt', 'tampered'), digest: sha256(PREBUILT) });
    assert.match((await launch(noisy, ['query'], { ...TOKEN, SINDRI_VERBOSE: '1' })).stderr, /has sha256 [0-9a-f]{64}, expected [0-9a-f]{64}/);

    const malformed = workspace();
    await publishByHash(malformed, { digest: 'not-a-digest' });
    assert.equal((await launch(malformed, ['query'], TOKEN)).stdout, 'compiled query\n');

    const broken = workspace();
    await publishByHash(broken, { body: '#!/bin/sh\nexit 3\n' });
    assert.equal((await launch(broken, ['query'], TOKEN)).stdout, 'compiled query\n');
    assert.equal((await launch(broken, ['query'], TOKEN)).stdout, 'compiled query\n');
    assert.equal(broken.compiles(), 1);
  });

  test('skips the lookup by source hash without a token, and gives up at once when the API is unreachable', async () => {
    const tokenless = workspace();
    await publishByHash(tokenless);
    const missed = await launch(tokenless, ['--launcher-fetch']);
    assert.equal(missed.code, 1);
    assert.equal(requests.length, 0);

    const closed = createServer();
    await new Promise<void>((resolve) => closed.listen(0, '127.0.0.1', resolve));
    const offlineApi = `http://127.0.0.1:${(closed.address() as AddressInfo).port}`;
    await new Promise<void>((resolve) => closed.close(() => resolve()));
    const offline = workspace();
    const started = Date.now();
    const result = await launch(offline, ['query'], { ...TOKEN, SINDRI_GITHUB_API: offlineApi });
    assert.equal(result.stdout, 'compiled query\n');
    assert.ok(Date.now() - started < 3000, `the offline lookup took ${Date.now() - started} ms`);
  });

  test('the source hash covers Sindri sources, Zig dependencies, release build flags and pinned versions, but not the manifest', async () => {
    const ws = workspace();
    const initial = await sourceHash(ws);
    writeManifest(ws, initial, { sha256: sha256(PREBUILT), url: `${base}/assets/sindri` });
    write(join(ws.root, 'apps/sindri/CHANGELOG.md'), '# Changelog\n');
    write(join(ws.root, 'README.md'), 'unrelated\n');
    assert.equal(await sourceHash(ws), initial);

    const changes: [string, string][] = [
      ['apps/sindri/src/cli.zig', '// new file\n'],
      ['apps/sindri/build.zig.zon', '.{ .dependencies = .{ .kdl = .{ .path = "../../libs/zig/kdl" } }, .v = 2 }\n'],
      ['libs/zig/kdl/build.zig', '// kdl build, edited\n'],
      ['apps/sindri/wasmtime.version', '51.0.0\n'],
      ['apps/sindri/BUILD.kdl', 'zig_compile "native" { flags "-Dcpu=baseline" }\n'],
      ['libs/zig/build-rules/zig_compile.zig', '// zig build\n'],
      ['libs/zig/sindri-rule/src/rust.zig', '// -D options for Rust archives\n'],
      ['mise.toml', '[tools]\nzig = "0.18.0"\n'],
    ];
    const seen = new Set([initial]);
    for (const [path, content] of changes) {
      write(join(ws.root, path), content);
      // eslint-disable-next-line no-await-in-loop -- each change is hashed after the previous one is written
      const next = await sourceHash(ws);
      assert.ok(!seen.has(next), `${path} changes the hash`);
      seen.add(next);
    }
  });
});
