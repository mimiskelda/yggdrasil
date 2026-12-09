import { spawn } from 'node:child_process';
import { createHash } from 'node:crypto';
import { closeSync, constants, fstatSync, mkdirSync, openSync, realpathSync } from 'node:fs';
import { homedir, constants as os } from 'node:os';
import { join } from 'node:path';

type Flock = (fd: number, operation: number) => number;

type Ffi = {
  dlopen: (path: string, symbols: Record<string, { args: string[]; returns: string }>) => { symbols: { flock: Flock } };
};

const lockExclusive = 2;

const forwarded = ['SIGTERM', 'SIGINT', 'SIGHUP'] as const;

const libraries: Record<string, readonly string[]> = {
  darwin: ['libSystem.B.dylib'],
  linux: ['libc.so.6', `libc.musl-${process.arch === 'arm64' ? 'aarch64' : 'x86_64'}.so.1`],
};

function lockPath(workspace: string): string {
  const dir = join(process.env.XDG_CACHE_HOME || join(homedir(), '.cache'), 'sindri', 'workspace-locks');
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  return join(dir, `${createHash('sha256').update(workspace).digest('hex').slice(0, 32)}.lock`);
}

async function loadFlock(failures: string[]): Promise<Flock | undefined> {
  const ffi = (await import('bun:ffi' as string)) as Ffi;
  for (const library of libraries[process.platform] ?? []) {
    try {
      return ffi.dlopen(library, { flock: { args: ['i32', 'i32'], returns: 'i32' } }).symbols.flock;
    } catch (error) {
      failures.push(`${library}: ${error instanceof Error ? error.message : String(error)}`);
    }
  }
  return undefined;
}

function openLock(lock: string): number {
  const fd = openSync(lock, constants.O_WRONLY | constants.O_CREAT | constants.O_APPEND | constants.O_NOFOLLOW, 0o600);
  if (fstatSync(fd).uid !== process.getuid?.()) {
    closeSync(fd);
    throw new Error(`${lock} is not owned by this user`);
  }
  return fd;
}

function exitStatus(status: number | null, signal: NodeJS.Signals | null): number {
  if (status !== null) return status;
  return signal ? 128 + (os.signals[signal] ?? 0) : 1;
}

function run(argv: string[]): Promise<number> {
  return new Promise((resolve) => {
    const child = spawn(argv[0]!, argv.slice(1), { stdio: 'inherit' });
    const forward = (signal: NodeJS.Signals) => child.kill(signal);
    for (const signal of forwarded) process.on(signal, forward);
    child.on('error', (error) => {
      console.error(`workspace-lock: ${error.message}`);
      resolve(127);
    });
    child.on('close', (status, signal) => resolve(exitStatus(status, signal)));
  });
}

async function main(argv: string[]): Promise<number> {
  if (argv.length === 0) {
    console.error('usage: workspace-lock.ts <command> [args...]');
    return 2;
  }
  const failures: string[] = [];
  const flock = await loadFlock(failures);
  const lock = lockPath(realpathSync(process.cwd()));
  const fd = flock ? openLock(lock) : undefined;
  if (fd === undefined)
    console.error(
      `workspace-lock: no flock(2) on ${process.platform}-${process.arch}; running ${argv[0]} without the workspace lock${failures.length ? ` (${failures.join('; ')})` : ''}`,
    );
  else if (flock!(fd, lockExclusive) !== 0) {
    console.error(`workspace-lock: could not lock ${lock}`);
    return 1;
  }
  try {
    return await run(argv);
  } finally {
    if (fd !== undefined) closeSync(fd);
  }
}

if (import.meta.main) process.exit(await main(process.argv.slice(2)));
