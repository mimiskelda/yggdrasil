// Copyright 2026 mimiskelda contributors.
// Licensed under the Apache License, Version 2.0 (see LICENSE).

import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { describe, test } from 'node:test';

import { type Entry, checkRepository, decisionRecords, derivedStatus, listing, problems } from './decisions.ts';

function record(heading: string, lines: Record<string, string>): string {
  const header = Object.entries(lines).map(([key, value]) => `- ${key}: ${value}`);
  return [`# ${heading}`, '', ...header, '', '## Context', '', 'Text.', ''].join('\n');
}

const OLD = { name: '0010-old-rule.md', content: record('0010. The old rule', { Status: 'Accepted', Date: '2026-11-28' }) };
const RETIRED = { name: '0011-retired.md', content: record('0011. Retired', { Status: 'Superseded by 0012', Date: '2026-11-28' }) };
const DOCS = [
  { name: 'README.md', content: '# Decision records\n' },
  { name: 'TEMPLATE.md', content: '# Title\n' },
];

function dated(name: string, date: string, supersedes?: string): Entry {
  const lines: Record<string, string> = { Status: 'Accepted', Date: date };
  if (supersedes !== undefined) lines.Supersedes = supersedes;
  return { name, content: record('A new rule', lines) };
}

describe('problems', () => {
  test('accepts legacy and dated records with the README and template', () => {
    const entries = [
      ...DOCS,
      OLD,
      RETIRED,
      dated('2026-12-07-new-rule.md', '2026-12-07', '[0010](0010-old-rule.md) (its second part), [0011](./0011-retired.md)'),
    ];
    assert.deepEqual(problems(entries, 11), []);
  });

  test('rejects a file that matches neither name pattern', () => {
    const entries = [OLD, { name: 'Notes.md', content: '# Notes\n' }, { name: '2026-12-07-Mixed_Case.md', content: record('x', { Date: '2026-12-07' }) }];
    const found = problems(entries, 11);
    assert.equal(found.length, 2);
    assert.match(found[0]!, /^docs\/decisions\/Notes\.md: not a decision record name/);
    assert.match(found[1]!, /^docs\/decisions\/2026-12-07-Mixed_Case\.md: not a decision record name/);
  });

  test('rejects a directory', () => {
    assert.match(problems([{ name: 'drafts', content: undefined }], 11).join('\n'), /drafts: not a decision record name/);
  });

  test('rejects a dated record whose Date line differs from its file name', () => {
    assert.deepEqual(problems([dated('2026-12-07-new-rule.md', '2026-12-06')], 11), [
      'docs/decisions/2026-12-07-new-rule.md: the file name\'s date 2026-12-07 differs from its "- Date:" line (2026-12-06)',
    ]);
  });

  test('rejects a dated record with no Date line', () => {
    assert.match(problems([{ name: '2026-12-07-new-rule.md', content: '# A new rule\n\n- Status: Accepted\n' }], 11).join('\n'), /\(missing\)/);
  });

  test('rejects a Supersedes target that does not exist', () => {
    const found = problems([OLD, dated('2026-12-07-new-rule.md', '2026-12-07', '[0010](0010-old-rule.md), [0099](0099-missing.md)')], 11);
    assert.deepEqual(found, ['docs/decisions/2026-12-07-new-rule.md: "- Supersedes:" names 0099-missing.md, which is not a file in docs/decisions/']);
  });

  test('rejects a Supersedes target outside the directory', () => {
    const found = problems([...DOCS, dated('2026-12-07-new-rule.md', '2026-12-07', '[root](../../README.md)')], 11);
    assert.match(found.join('\n'), /names \.\.\/\.\.\/README\.md, which is not a file/);
  });

  test('rejects a Supersedes line that links to nothing', () => {
    assert.match(problems([OLD, dated('2026-12-07-new-rule.md', '2026-12-07', '0010')], 11).join('\n'), /links to no record/);
  });

  test('rejects a numbered record beyond the ceiling and says how to rename it', () => {
    const late = { name: '0012-late-rule.md', content: record('0012. Late rule', { Status: 'Accepted', Date: '2026-12-08' }) };
    const found = problems([OLD, RETIRED, late], 11);
    assert.equal(found.length, 1);
    assert.match(found[0]!, /^docs\/decisions\/0012-late-rule\.md: numbered records end at 0011/);
    assert.match(found[0]!, /git mv docs\/decisions\/0012-late-rule\.md docs\/decisions\/2026-12-08-late-rule\.md/);
  });

  test('suggests a placeholder date when the late record has none', () => {
    const late = { name: '0012-late-rule.md', content: '# 0012. Late rule\n' };
    assert.match(problems([late], 11).join('\n'), /docs\/decisions\/YYYY-MM-DD-late-rule\.md/);
  });
});

describe('decisionRecords', () => {
  test('derives superseded by from the superseding record without reading the old one', () => {
    const records = decisionRecords([
      ...DOCS,
      dated('2026-12-08-newer.md', '2026-12-08', '[2026-12-07-new-rule](2026-12-07-new-rule.md)'),
      dated('2026-12-07-new-rule.md', '2026-12-07', '[0010](0010-old-rule.md) (decision 2 only)'),
      OLD,
      RETIRED,
    ]);
    assert.deepEqual(
      records.map((r) => [r.name, r.title, r.date, derivedStatus(r)]),
      [
        ['0010-old-rule', 'The old rule', '2026-11-28', 'Accepted; superseded by 2026-12-07-new-rule (decision 2 only)'],
        ['0011-retired', 'Retired', '2026-11-28', 'Superseded by 0012'],
        ['2026-12-07-new-rule', 'A new rule', '2026-12-07', 'Accepted; superseded by 2026-12-08-newer'],
        ['2026-12-08-newer', 'A new rule', '2026-12-08', 'Accepted'],
      ],
    );
  });

  test('names each part a record supersedes and keeps a dated title that starts with a number', () => {
    const records = decisionRecords([
      OLD,
      RETIRED,
      {
        name: '2026-12-07-review.md',
        content: record('2026. A year in review', {
          Status: 'Accepted',
          Date: '2026-12-07',
          Supersedes: '[0010](0010-old-rule.md) (its merge gate), and [0011](0011-retired.md)',
        }),
      },
    ]);
    assert.deepEqual(
      records.map((r) => [r.title, derivedStatus(r)]),
      [
        ['The old rule', 'Accepted; superseded by 2026-12-07-review (its merge gate)'],
        ['Retired', 'Superseded by 0012; superseded by 2026-12-07-review'],
        ['2026. A year in review', 'Accepted'],
      ],
    );
  });

  test('lists records as a table, escaping pipes in titles', () => {
    const table = listing(decisionRecords([{ name: '0010-old-rule.md', content: record('0010. `a | b`', { Status: 'Accepted', Date: '2026-11-28' }) }]));
    assert.equal(table.split('\n')[2], '| 0010-old-rule | 2026-11-28 | Accepted | `a \\| b` |');
  });
});

test('the repository passes the check', () => {
  assert.deepEqual(checkRepository(join(import.meta.dirname, '..')), []);
});

test('the command lists the repository, passes --check and rejects an unknown argument', () => {
  const script = join(import.meta.dirname, 'decisions.ts');
  const list = spawnSync(process.execPath, [script], { encoding: 'utf8' });
  assert.equal(list.status, 0);
  assert.match(list.stdout, /^\| 0003-bun-actions-network-install \| 2026-11-28 \| Superseded by 0021 \| /m);
  const check = spawnSync(process.execPath, [script, '--check'], { encoding: 'utf8' });
  assert.equal(check.status, 0, check.stderr);
  assert.equal(spawnSync(process.execPath, [script, '--bogus'], { encoding: 'utf8' }).status, 2);
});

test('the command fails --check on an invalid record and names it', () => {
  const root = mkdtempSync(join(tmpdir(), 'decisions-'));
  try {
    mkdirSync(join(root, 'docs/decisions/drafts'), { recursive: true });
    writeFileSync(join(root, 'docs/decisions/README.md'), '# Decision records\n');
    writeFileSync(join(root, 'docs/decisions/0300-late.md'), record('0300. Late', { Status: 'Accepted', Date: '2026-12-09' }));
    const check = spawnSync(process.execPath, [join(import.meta.dirname, 'decisions.ts'), '--check', '--root', root], { encoding: 'utf8' });
    assert.equal(check.status, 1);
    assert.match(check.stderr, /docs\/decisions\/0300-late\.md: numbered records end at 0237/);
    assert.match(check.stderr, /docs\/decisions\/drafts: not a decision record name/);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});
