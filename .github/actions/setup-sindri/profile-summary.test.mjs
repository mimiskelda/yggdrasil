import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { main, readProfiles, summaryMarkdown } from './profile-summary.mjs';

const profile = {
  version: 1,
  command: 'run',
  counters: {
    actions: 40,
    actions_executed: 4,
    action_cache_hits: 36,
    remote_cache_hits: 30,
    remote_cache_uploads: 4,
    remote_blobs_downloaded: 120,
    remote_blobs_uploaded: 9,
  },
  phases_ms: { execute: 12345.6 },
};

test('a row carries the action and remote counters and the execute phase in seconds', () => {
  const md = summaryMarkdown([{ name: 'checks', profile }], true);
  assert.match(md, /remote cache on/);
  assert.match(md, /\| checks \| run \| 40 \| 4 \| 36 \| 30 \| 4 \| 120 \| 9 \| 12\.3 \|/);
});

test('a profile without remote counters (cache off) shows dashes, not zeros', () => {
  const local = { command: 'run', counters: { actions: 2, actions_executed: 2, action_cache_hits: 0 }, phases_ms: {} };
  const md = summaryMarkdown([{ name: 'checks', profile: local }], false);
  assert.match(md, /remote cache off/);
  assert.match(md, /\| checks \| run \| 2 \| 2 \| 0 \| - \| - \| - \| - \| - \|/);
});

test('unreadable files and an empty directory are reported, not thrown', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'profile-summary-'));
  try {
    assert.match(summaryMarkdown(readProfiles(dir), false), /No Sindri profile was written/);
    fs.writeFileSync(path.join(dir, 'b-run.json'), JSON.stringify(profile));
    fs.writeFileSync(path.join(dir, 'a-broken.json'), '{');
    fs.writeFileSync(path.join(dir, 'notes.txt'), 'ignored');
    const rows = readProfiles(dir);
    assert.deepEqual(
      rows.map((r) => [r.name, r.profile === null]),
      [
        ['a-broken', true],
        ['b-run', false],
      ],
    );
    assert.match(summaryMarkdown(rows, true), /\| a-broken \| unreadable \|/);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('main appends the table to the job summary', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'profile-summary-'));
  try {
    fs.mkdirSync(path.join(dir, 'p'));
    fs.writeFileSync(path.join(dir, 'p', 'checks.json'), JSON.stringify(profile));
    const summary = path.join(dir, 'summary.md');
    const log = console.log;
    console.log = () => {};
    try {
      assert.equal(main([path.join(dir, 'p')], { GITHUB_STEP_SUMMARY: summary, SINDRI_REMOTE_CACHE: 'https://cache' }), 0);
    } finally {
      console.log = log;
    }
    assert.match(fs.readFileSync(summary, 'utf8'), /\| checks \| run \| 40 \|/);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});
