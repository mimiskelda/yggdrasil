// Copyright 2026 mimiskelda contributors.
// Licensed under the Apache License, Version 2.0 (see LICENSE).

import { readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';

export const LEGACY_CEILING = 237;
export const DIRECTORY = 'docs/decisions';

const NOT_RECORDS = new Set(['README.md', 'TEMPLATE.md']);
const DATED = /^(\d{4}-\d{2}-\d{2})-[a-z0-9]+(?:-[a-z0-9]+)*\.md$/;
const LEGACY = /^(\d{4})-([a-z0-9]+(?:-[a-z0-9]+)*)\.md$/;
const LINK_TARGET = /\]\(([^)\s]+)\)/g;

export interface Entry {
  name: string;
  content: string | undefined;
}

export interface DecisionRecord {
  name: string;
  kind: 'legacy' | 'dated';
  date: string | undefined;
  title: string;
  status: string;
  supersedes: Supersession[] | undefined;
  supersededBy: Supersession[];
}

export interface Supersession {
  name: string;
  part: string;
}

function header(content: string, key: string): string | undefined {
  return new RegExp(`^- ${key}:[ \\t]*(.*)$`, 'm').exec(content)?.[1]?.trim();
}

function title(content: string, kind: DecisionRecord['kind']): string {
  const heading = /^# (.*)$/m.exec(content)?.[1]?.trim() ?? '';
  return kind === 'legacy' ? heading.replace(/^\d{4}\.\s+/, '') : heading;
}

function linkTargets(line: string): string[] {
  return [...line.matchAll(LINK_TARGET)].map((match) => match[1]!.replace(/^\.\//, '').replace(/#.*$/, ''));
}

function supersessions(line: string): Supersession[] {
  const links = [...line.matchAll(LINK_TARGET)];
  return links.map((match, i) => {
    const end = match.index + match[0].length;
    const next = links[i + 1]?.index;
    const between = line.slice(end, next === undefined ? undefined : line.lastIndexOf('[', next));
    const part = between
      .replace(/^[\s,;]+|[\s,;]+$/g, '')
      .replace(/\s*,?\s*and$/, '')
      .replace(/^\((.*)\)$/, '$1');
    return { name: match[1]!.replace(/^\.\//, '').replace(/#.*$/, ''), part };
  });
}

function parse(entry: Entry): DecisionRecord | undefined {
  if (entry.content === undefined || NOT_RECORDS.has(entry.name)) return undefined;
  const kind = DATED.test(entry.name) ? 'dated' : LEGACY.test(entry.name) ? 'legacy' : undefined;
  if (kind === undefined) return undefined;
  const supersedes = header(entry.content, 'Supersedes');
  return {
    name: entry.name.replace(/\.md$/, ''),
    kind,
    date: header(entry.content, 'Date'),
    title: title(entry.content, kind),
    status: header(entry.content, 'Status') ?? '',
    supersedes: supersedes === undefined ? undefined : supersessions(supersedes),
    supersededBy: [],
  };
}

export function decisionRecords(entries: readonly Entry[]): DecisionRecord[] {
  const records = entries
    .map(parse)
    .filter((record) => record !== undefined)
    .toSorted((a, b) => a.name.localeCompare(b.name));
  const byFile = new Map(records.map((record) => [`${record.name}.md`, record]));
  for (const record of records) {
    for (const { name, part } of record.supersedes ?? []) {
      const superseded = byFile.get(name);
      if (superseded !== undefined && superseded !== record) superseded.supersededBy.push({ name: record.name, part });
    }
  }
  return records;
}

export function derivedStatus(record: DecisionRecord): string {
  const derived = record.supersededBy.map(({ name, part }) => (part === '' ? `superseded by ${name}` : `superseded by ${name} (${part})`));
  return [record.status, ...derived].filter((part) => part !== '').join('; ');
}

function cell(text: string): string {
  return text.replaceAll('|', '\\|');
}

export function listing(records: readonly DecisionRecord[]): string {
  const rows = records.map((record) => `| ${record.name} | ${record.date ?? ''} | ${cell(derivedStatus(record))} | ${cell(record.title)} |`);
  return [`| Record | Date | Status | Title |`, `| --- | --- | --- | --- |`, ...rows].join('\n');
}

function renameAdvice(entry: Entry, slug: string): string {
  const date = entry.content === undefined ? undefined : header(entry.content, 'Date');
  const dated = date !== undefined && /^\d{4}-\d{2}-\d{2}$/.test(date) ? date : 'YYYY-MM-DD';
  return `git mv ${DIRECTORY}/${entry.name} ${DIRECTORY}/${dated}-${slug}.md, drop the number from its "# " heading, and cite it by its new name (see ${DIRECTORY}/README.md)`;
}

export function problems(entries: readonly Entry[], ceiling = LEGACY_CEILING): string[] {
  const found: string[] = [];
  const names = new Set(entries.map((entry) => entry.name));
  for (const entry of entries) {
    const path = `${DIRECTORY}/${entry.name}`;
    if (NOT_RECORDS.has(entry.name) && entry.content !== undefined) continue;
    const dated = DATED.exec(entry.name);
    const legacy = dated === null ? LEGACY.exec(entry.name) : null;
    if (entry.content === undefined || (dated === null && legacy === null)) {
      found.push(`${path}: not a decision record name; name a new record YYYY-MM-DD-short-title.md (lowercase kebab-case title)`);
      continue;
    }
    if (dated !== null) {
      const date = header(entry.content, 'Date');
      if (date !== dated[1]) found.push(`${path}: the file name's date ${dated[1]} differs from its "- Date:" line (${date ?? 'missing'})`);
    }
    if (legacy !== null && Number(legacy[1]) > ceiling) {
      found.push(
        `${path}: numbered records end at ${String(ceiling).padStart(4, '0')}; a new record is named YYYY-MM-DD-short-title.md with no number. Rename it: ${renameAdvice(entry, legacy[2]!)}`,
      );
    }
    const supersedes = header(entry.content, 'Supersedes');
    if (supersedes === undefined) continue;
    const targets = linkTargets(supersedes);
    if (targets.length === 0)
      found.push(`${path}: its "- Supersedes:" line links to no record; link each superseded record, e.g. [0086](0086-local-checks-gate-merges.md)`);
    for (const target of targets) {
      if (target.includes('/') || !names.has(target)) found.push(`${path}: "- Supersedes:" names ${target}, which is not a file in ${DIRECTORY}/`);
    }
  }
  return found;
}

export function readEntries(root: string): Entry[] {
  const directory = join(root, DIRECTORY);
  return readdirSync(directory, { withFileTypes: true }).map((dirent) => ({
    name: dirent.name,
    content: dirent.isFile() ? readFileSync(join(directory, dirent.name), 'utf8') : undefined,
  }));
}

export function checkRepository(root: string): string[] {
  return problems(readEntries(root));
}

if (import.meta.main) {
  const args = process.argv.slice(2);
  const rootAt = args.indexOf('--root');
  const root = rootAt === -1 ? join(import.meta.dirname, '..') : args[rootAt + 1]!;
  const mode = rootAt === -1 ? args[0] : args.find((_, i) => i !== rootAt && i !== rootAt + 1);
  if (mode === '--check') {
    const found = checkRepository(root);
    if (found.length > 0) {
      console.error(found.join('\n'));
      process.exit(1);
    }
  } else if (mode === undefined) {
    console.log(listing(decisionRecords(readEntries(root))));
  } else {
    console.error(`unknown argument ${mode}; expected --check, --root <dir> or nothing`);
    process.exit(2);
  }
}
