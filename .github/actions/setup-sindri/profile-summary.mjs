#!/usr/bin/env bun
import fs from 'node:fs';
import path from 'node:path';

const COLUMNS = [
  ['actions', 'actions'],
  ['executed', 'actions_executed'],
  ['cache hits', 'action_cache_hits'],
  ['remote hits', 'remote_cache_hits'],
  ['remote uploads', 'remote_cache_uploads'],
  ['blobs down', 'remote_blobs_downloaded'],
  ['blobs up', 'remote_blobs_uploaded'],
];

export function summaryMarkdown(profiles, remoteCache) {
  const lines = [`### Sindri profile (remote cache ${remoteCache ? 'on' : 'off'})`, ''];
  if (profiles.length === 0) return [...lines, 'No Sindri profile was written.', ''].join('\n');
  lines.push(`| step | command | ${COLUMNS.map(([title]) => title).join(' | ')} | execute (s) |`);
  lines.push(`|:--|:--|${COLUMNS.map(() => '--:|').join('')}--:|`);
  for (const { name, profile } of profiles) {
    if (!profile) {
      lines.push(`| ${name} | unreadable |${COLUMNS.map(() => ' |').join('')} |`);
      continue;
    }
    const counters = profile.counters ?? {};
    const cells = COLUMNS.map(([, key]) => (key in counters ? String(counters[key]) : '-'));
    const execMs = profile.phases_ms?.execute;
    const exec = typeof execMs === 'number' ? (execMs / 1000).toFixed(1) : '-';
    lines.push(`| ${name} | ${profile.command ?? '-'} | ${cells.join(' | ')} | ${exec} |`);
  }
  return [...lines, ''].join('\n');
}

export function readProfiles(dir) {
  if (!fs.existsSync(dir)) return [];
  return fs
    .readdirSync(dir)
    .filter((file) => file.endsWith('.json'))
    .sort()
    .map((file) => {
      const name = file.slice(0, -'.json'.length);
      try {
        return { name, profile: JSON.parse(fs.readFileSync(path.join(dir, file), 'utf8')) };
      } catch {
        return { name, profile: null };
      }
    });
}

export function main(argv = process.argv.slice(2), env = process.env) {
  const dir = argv[0];
  if (!dir) {
    console.error('usage: profile-summary.mjs <dir>');
    return 2;
  }
  const markdown = summaryMarkdown(readProfiles(dir), Boolean(env.SINDRI_REMOTE_CACHE));
  console.log(markdown);
  if (env.GITHUB_STEP_SUMMARY) fs.appendFileSync(env.GITHUB_STEP_SUMMARY, `${markdown}\n`);
  return 0;
}

const isMain = process.argv[1] && import.meta.url === `file://${path.resolve(process.argv[1]).split(path.sep).join('/')}`;

if (isMain) process.exit(main());
