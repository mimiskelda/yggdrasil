import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { closeSync, openSync, realpathSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

type Flock = (fd: number, operation: number) => number;

type Ffi = {
  dlopen: (path: string, symbols: Record<string, { args: string[]; returns: string }>) => { symbols: { flock: Flock } };
};

const lockExclusive = 2;

const libraries: Record<string, readonly string[]> = {
  darwin: ['libSystem.B.dylib'],
  linux: ['libc.so.6', `libc.musl-${process.arch === 'arm64' ? 'aarch64' : 'x86_64'}.so.1`],
};

function lockPath(workspace: string): string {
  return join(tmpdir(), `sindri-workspace-${createHash('sha256').update(workspace).digest('hex').slice(0, 16)}.lock`);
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

async function main(argv: string[]): Promise<number> {
  if (argv.length === 0) {
    console.error('usage: workspace-lock.ts <command> [args...]');
    return 2;
  }
  const failures: string[] = [];
  const flock = await loadFlock(failures);
  const lock = lockPath(realpathSync(process.cwd()));
  const fd = flock ? openSync(lock, 'a', 0o600) : undefined;
  if (fd === undefined)
    console.error(
      `workspace-lock: no flock(2) on ${process.platform}-${process.arch}; running ${argv[0]} without the workspace lock${failures.length ? ` (${failures.join('; ')})` : ''}`,
    );
  else if (flock!(fd, lockExclusive) !== 0) {
    console.error(`workspace-lock: could not lock ${lock}`);
    return 1;
  }
  try {
    const result = spawnSync(argv[0]!, argv.slice(1), { stdio: 'inherit' });
    if (result.error) {
      console.error(`workspace-lock: ${result.error.message}`);
      return 127;
    }
    return result.status ?? 1;
  } finally {
    if (fd !== undefined) closeSync(fd);
  }
}

if (import.meta.main) process.exit(await main(process.argv.slice(2)));
