#!/usr/bin/env bun
import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { deflateRawSync, gunzipSync } from 'node:zlib';

export const RECIPE_VERSION = 'sindri-rules-package-v1';
export const HOST_SOURCE = 'platform/host.zig';
export const HOST_OBJECT = 'platform/targets/wasm32/host.wasm';
export const HOST_BUILD_FLAGS = ['-target', 'wasm32-freestanding', '-O', 'ReleaseSmall', '-fstrip', '-fPIC', '-ffunction-sections', '-fdata-sections'];

export type Entry = { path: string; mode: 0o644 | 0o755; data: Uint8Array };

export const ZIG_RULE_LIBRARY = 'sindri-rule';

export function isPackaged(rel: string): boolean {
  const parts = rel.split('/');
  if (parts.some((p) => p.startsWith('.'))) return false;
  if (/\.test\.[^/]+$/.test(rel)) return false;
  if (parts.length === 1) return rel === 'README.md' || rel.endsWith('.roc') || rel.endsWith('.zig');
  if (parts[0] === 'platform') return parts.length === 2 && rel.endsWith('.roc');
  if (parts[0] === ZIG_RULE_LIBRARY) return parts.length === 3 && parts[1] === 'src' && rel.endsWith('.zig');
  return parts[0] === 'scripts';
}

export function normalizedMode(mode: number): 0o644 | 0o755 {
  return mode & 0o111 ? 0o755 : 0o644;
}

function walk(root: string, rel = '', skipLibrary = false): string[] {
  const out: string[] = [];
  for (const dirent of fs.readdirSync(path.join(root, rel), { withFileTypes: true })) {
    if (dirent.name.startsWith('.')) continue;
    const child = rel ? `${rel}/${dirent.name}` : dirent.name;
    if (skipLibrary && child === ZIG_RULE_LIBRARY) continue;
    if (dirent.isDirectory() || (child === ZIG_RULE_LIBRARY && dirent.isSymbolicLink() && fs.statSync(path.join(root, child)).isDirectory()))
      out.push(...walk(root, child));
    else if (dirent.isFile()) out.push(child);
    else if (isPackaged(child)) throw new Error(`${child} in ${root} is not a regular file`);
  }
  return out;
}

const byPath = (a: { path: string }, b: { path: string }) => (a.path < b.path ? -1 : a.path > b.path ? 1 : 0);

function entry(root: string, rel: string, as = rel): Entry {
  const abs = path.join(root, rel);
  return { path: as, mode: normalizedMode(fs.statSync(abs).mode), data: fs.readFileSync(abs) };
}

export function readSources(rulesDir: string, zigLibrary?: string): Entry[] {
  const own = walk(rulesDir, '', Boolean(zigLibrary)).filter(isPackaged);
  const library = zigLibrary
    ? walk(zigLibrary)
        .map((rel) => ({ rel, as: `${ZIG_RULE_LIBRARY}/${rel}` }))
        .filter(({ as }) => isPackaged(as))
    : [];
  return [...own.map((rel) => entry(rulesDir, rel)), ...library.map(({ rel, as }) => entry(zigLibrary!, rel, as))].toSorted(byPath);
}

function lenPrefixed(bytes: Uint8Array): Uint8Array[] {
  const len = Buffer.alloc(8);
  len.writeBigUInt64LE(BigInt(bytes.length));
  return [len, bytes];
}

const text = (s: string) => Buffer.from(s, 'utf8');

export function contentHash(sources: Entry[], hostSource: Uint8Array, zigPin: string): string {
  const hash = createHash('sha256');
  hash.update(text('recipe\0'));
  for (const part of lenPrefixed(text(RECIPE_VERSION))) hash.update(part);
  for (const entry of sources.toSorted(byPath)) {
    hash.update(text('file\0'));
    for (const part of [...lenPrefixed(text(entry.path)), ...lenPrefixed(text(entry.mode.toString(8).padStart(4, '0'))), ...lenPrefixed(entry.data)]) {
      hash.update(part);
    }
  }
  hash.update(text('host\0'));
  for (const part of [...lenPrefixed(text(HOST_SOURCE)), ...lenPrefixed(hostSource), ...lenPrefixed(text(zigPin))]) hash.update(part);
  return hash.digest('hex');
}

function octal(value: number, width: number): string {
  return `${value.toString(8).padStart(width - 1, '0')}\0`;
}

function tarHeader(entry: Entry): Buffer {
  const name = Buffer.from(entry.path, 'utf8');
  if (name.length > 100) throw new Error(`${entry.path}: path longer than 100 bytes`);
  const header = Buffer.alloc(512);
  name.copy(header, 0);
  header.write(octal(entry.mode, 8), 100, 'ascii');
  header.write(octal(0, 8), 108, 'ascii');
  header.write(octal(0, 8), 116, 'ascii');
  header.write(octal(entry.data.length, 12), 124, 'ascii');
  header.write(octal(0, 12), 136, 'ascii');
  header.fill(' ', 148, 156);
  header.write('0', 156, 'ascii');
  header.write('ustar\0', 257, 'ascii');
  header.write('00', 263, 'ascii');
  let sum = 0;
  for (const byte of header) sum += byte;
  header.write(`${sum.toString(8).padStart(6, '0')}\0 `, 148, 'ascii');
  return header;
}

export function tar(entries: Entry[]): Buffer {
  const parts: Buffer[] = [];
  const seen = new Set<string>();
  for (const entry of entries.toSorted(byPath)) {
    if (seen.has(entry.path)) throw new Error(`duplicate archive entry ${entry.path}`);
    seen.add(entry.path);
    parts.push(tarHeader(entry), Buffer.from(entry.data));
    const pad = (512 - (entry.data.length % 512)) % 512;
    if (pad) parts.push(Buffer.alloc(pad));
  }
  parts.push(Buffer.alloc(1024));
  return Buffer.concat(parts);
}

const CRC_TABLE = Array.from({ length: 256 }, (_, n) => {
  let c = n;
  for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
  return c >>> 0;
});

function crc32(data: Uint8Array): number {
  let crc = 0xffffffff;
  for (const byte of data) crc = CRC_TABLE[(crc ^ byte) & 0xff]! ^ (crc >>> 8);
  return (crc ^ 0xffffffff) >>> 0;
}

export function gzip(data: Uint8Array): Buffer {
  const header = Buffer.from([0x1f, 0x8b, 0x08, 0x00, 0, 0, 0, 0, 0x00, 0xff]);
  const trailer = Buffer.alloc(8);
  trailer.writeUInt32LE(crc32(data), 0);
  trailer.writeUInt32LE(data.length >>> 0, 4);
  return Buffer.concat([header, deflateRawSync(data, { level: 9, memLevel: 9, windowBits: 15, strategy: 0 }), trailer]);
}

export function archive(sources: Entry[], hostObject: Uint8Array): Buffer {
  return gzip(tar([...sources, { path: HOST_OBJECT, mode: 0o644, data: hostObject }]));
}

export function untar(archiveBytes: Uint8Array): Map<string, { mode: number; data: Buffer }> {
  const raw = gunzipSync(archiveBytes);
  const files = new Map<string, { mode: number; data: Buffer }>();
  let offset = 0;
  while (offset + 512 <= raw.length) {
    const header = raw.subarray(offset, offset + 512);
    if (header.every((b) => b === 0)) break;
    const name = header.subarray(0, 100).toString('utf8').replace(/\0.*$/s, '');
    const mode = parseInt(header.subarray(100, 108).toString('ascii'), 8);
    const size = parseInt(header.subarray(124, 136).toString('ascii'), 8);
    offset += 512;
    files.set(name, { mode, data: Buffer.from(raw.subarray(offset, offset + size)) });
    offset += Math.ceil(size / 512) * 512;
  }
  return files;
}

export function buildHostObject(rulesDir: string, zig: string): Buffer {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'sindri-rules-host-'));
  try {
    const out = path.join(tmp, 'host.wasm');
    const proc = spawnSync(zig, ['build-obj', 'host.zig', ...HOST_BUILD_FLAGS, `-femit-bin=${out}`], {
      cwd: path.join(rulesDir, 'platform'),
      env: { ...process.env, ZIG_GLOBAL_CACHE_DIR: path.join(tmp, 'global'), ZIG_LOCAL_CACHE_DIR: path.join(tmp, 'local') },
      stdio: 'inherit',
    });
    if (proc.status !== 0) throw new Error(`zig build-obj host.zig failed (${proc.error?.message ?? `exit ${proc.status}`})`);
    return fs.readFileSync(out);
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
}

export function zigVersion(zig: string): string {
  const proc = spawnSync(zig, ['version'], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'inherit'] });
  if (proc.status !== 0) throw new Error(`${zig} version failed (${proc.error?.message ?? `exit ${proc.status}`})`);
  return proc.stdout.trim();
}

function parseArgs(argv: string[]): { command: string; flags: Map<string, string> } {
  const [command = '', ...rest] = argv;
  const flags = new Map<string, string>();
  for (let i = 0; i < rest.length; i++) {
    const match = /^--([a-z-]+)(?:=(.*))?$/.exec(rest[i]!);
    if (!match) throw new Error(`unexpected argument ${JSON.stringify(rest[i])}`);
    const value = match[2] ?? rest[++i];
    if (value === undefined) throw new Error(`--${match[1]} needs a value`);
    flags.set(match[1]!, value);
  }
  return { command, flags };
}

const USAGE = `usage:
  rules-archive.ts hash --zig-version <version> [--rules <dir>] [--zig-library <dir>]
  rules-archive.ts pack --out <file.tar.gz> [--rules <dir>] [--zig-library <dir>] [--zig <zig>] [--hash-out <file>]`;

export function main(argv: string[]): number {
  const { command, flags } = parseArgs(argv);
  const rulesDir = flags.get('rules') ?? import.meta.dirname;
  const sources = () => readSources(rulesDir, flags.get('zig-library'));
  const hostSource = () => fs.readFileSync(path.join(rulesDir, HOST_SOURCE));
  if (command === 'hash') {
    const version = flags.get('zig-version');
    if (!version) throw new Error(USAGE);
    process.stdout.write(`${contentHash(sources(), hostSource(), version)}\n`);
    return 0;
  }
  if (command === 'pack') {
    const out = flags.get('out');
    if (!out) throw new Error(USAGE);
    const zig = flags.get('zig') ?? 'zig';
    const entries = sources();
    fs.writeFileSync(out, archive(entries, buildHostObject(rulesDir, zig)));
    const hashOut = flags.get('hash-out');
    if (hashOut) fs.writeFileSync(hashOut, `${contentHash(entries, hostSource(), zigVersion(zig))}\n`);
    return 0;
  }
  throw new Error(USAGE);
}

if (import.meta.main) {
  try {
    process.exit(main(process.argv.slice(2)));
  } catch (error) {
    process.stderr.write(`rules-archive: ${(error as Error).message}\n`);
    process.exit(1);
  }
}
