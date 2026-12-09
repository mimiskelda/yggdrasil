import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {
  OVERFLOW_MESSAGE,
  RELEASE_BRANCH,
  bodySections,
  expectedReleases,
  main,
  missingTagProblems,
  overflowBranch,
  parseTags,
  releasePrProblems,
  strayMarkup,
} from './release-guard.mjs';

const config = {
  packages: {
    'apps/sindri': { component: 'sindri' },
    'libs/zig/build-rules': { component: 'build-rules' },
    'libs/zig/plugin-rust': { component: 'plugin-rust', 'initial-version': '2.0.0' },
    'libs/zig/kdl': { component: 'kdl' },
  },
};
const manifest = {
  'apps/sindri': '3.0.0',
  'libs/zig/build-rules': '4.0.0',
  'libs/zig/plugin-rust': '2.0.0',
  'libs/zig/kdl': '1.4.0',
  'libs/zig/sync-rust': '1.3.0',
};
const before = new Set(['sindri-v2.11.1', 'build-rules-v3.1.0', 'kdl-v1.4.0', 'sync-rust-v1.3.0']);

const note = '* the plugin modules are released under new tags. Releases are tagged plugin-<lang>-v<version> and carry plugin-<lang>.wasm.';
const section = (summary, notes) => `<details><summary>${summary}</summary>\n\n## ${summary}\n\n### ⚠ BREAKING CHANGES\n\n${notes}\n</details>`;
const body = (notes) =>
  [
    ':robot: I have created a release *beep* *boop*',
    '---',
    '',
    section('sindri: 3.0.0', notes),
    '',
    section('build-rules: 4.0.0', notes),
    '',
    section('plugin-rust: 2.0.0', notes),
    '',
    '---',
    'This PR was generated with [Release Please](https://github.com/googleapis/release-please).',
  ].join('\n');
const escapeOnce = (text) => text.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;');
const escaped = (text) => escapeOnce(escapeOnce(text));

test('a breaking-change note with raw angle brackets fails the release PR check', () => {
  const problems = releasePrProblems({ body: body(note), expected: expectedReleases(config, manifest), tags: before });
  assert.equal(problems.length, 9);
  assert.match(problems[0], /markup "<lang>-v<version> and carry plugin-<lang"/);
  assert.match(problems[1], /markup "<version> and carry plugin-<lang>\.wasm\."/);
});

test('a twice-escaped note with a section for every unreleased package passes', () => {
  assert.deepEqual(releasePrProblems({ body: body(escaped(note)), expected: expectedReleases(config, manifest), tags: before }), []);
});

test('a note escaped once, as release-please escapes commit subjects, still fails', () => {
  const problems = releasePrProblems({ body: body(escapeOnce(note)), expected: expectedReleases(config, manifest), tags: before });
  assert.equal(problems.length, 9);
  assert.match(problems[0], /markup "&lt;lang&gt;-v&lt;version&gt;/);
  assert.deepEqual(strayMarkup('&#60;b&gt; &#x3C;i&gt; &LT;u&gt;'), ['&#60;b&gt; &#x3C;i&gt; &LT;u&gt;', '&#x3C;i&gt; &LT;u&gt;', '&LT;u&gt;']);
});

test('a package bumped in the manifest without a section in the body fails', () => {
  const withoutPlugin = body(escaped(note)).replace(/<details><summary>plugin-rust[\s\S]*?<\/details>/, '');
  assert.deepEqual(releasePrProblems({ body: withoutPlugin, expected: expectedReleases(config, manifest), tags: before }), [
    'libs/zig/plugin-rust is at 2.0.0 with no tag plugin-rust-v2.0.0, but the body has no "plugin-rust: 2.0.0" section',
  ]);
});

test('a package whose manifest version is already tagged needs no section', () => {
  const tags = new Set([...before, 'build-rules-v4.0.0', 'plugin-rust-v2.0.0']);
  const onlySindri = body(escaped(note)).replace(/<details><summary>(build-rules|plugin-rust)[\s\S]*?<\/details>/g, '');
  assert.deepEqual(releasePrProblems({ body: onlySindri, expected: expectedReleases(config, manifest), tags }), []);
});

test('comparisons and arrows that are not tag openings are not flagged', () => {
  assert.deepEqual(strayMarkup('a < b, 1<2, x <= y, -> and <details><summary>a: 1.0.0</summary></details>'), []);
  assert.deepEqual(strayMarkup('see <!-- x --> and </lang> and <?xml'), ['<!-- x --> and </lang> and <?xml', '</lang> and <?xml', '<?xml']);
});

test('section tags inside a note or out of order are flagged', () => {
  const nested =
    '<details><summary>sindri: 3.0.0</summary>\n\n* emit <details>\n</details>\n\n<details><summary>build-rules: 4.0.0</summary>\n\n* fix\n</details>';
  assert.deepEqual(strayMarkup(nested), ['<details>']);
  assert.deepEqual(strayMarkup('<details>\n<summary>a: 1.0.0</summary></details>'), [
    '<summary>a: 1.0.0</summary></details>',
    '</summary></details>',
    '</details>',
    'an unclosed <details> section',
  ]);
});

test('sections are read as release-please reads their summaries', () => {
  assert.deepEqual(bodySections(body('')), [
    { component: 'sindri', version: '3.0.0' },
    { component: 'build-rules', version: '4.0.0' },
    { component: 'plugin-rust', version: '2.0.0' },
  ]);
});

test('every configured manifest version without a tag is reported', () => {
  assert.deepEqual(missingTagProblems({ expected: expectedReleases(config, manifest), tags: new Set([...before, 'sindri-v3.0.0']) }), [
    'libs/zig/build-rules is at 4.0.0 in .release-please-manifest.json, but tag build-rules-v4.0.0 does not exist',
    'libs/zig/plugin-rust is at 2.0.0 in .release-please-manifest.json, but tag plugin-rust-v2.0.0 does not exist',
  ]);
});

test('stale manifest entries and packages not yet released are ignored', () => {
  const unreleased = { packages: { ...config.packages, 'libs/zig/new': { component: 'new' } } };
  assert.deepEqual(
    expectedReleases(unreleased, manifest).map((r) => r.tag),
    ['sindri-v3.0.0', 'build-rules-v4.0.0', 'plugin-rust-v2.0.0', 'kdl-v1.4.0'],
  );
});

test('a configured package without a component is an error', () => {
  assert.throws(() => expectedReleases({ packages: { 'libs/zig/kdl': {} } }, manifest), /libs\/zig\/kdl has no component/);
});

test('ls-remote output yields tag names, peeled or not', () => {
  const out = ['a\trefs/tags/kdl-v1.4.0', 'b\trefs/tags/kdl-v1.4.0^{}', 'c\trefs/heads/main', ''].join('\n');
  assert.deepEqual([...parseTags(out)], ['kdl-v1.4.0']);
});

test('an overflowing body names the branch that holds its notes', () => {
  const overflow = `:robot: I have created a release\n---\n\n${OVERFLOW_MESSAGE} https://github.com/acme/tools/blob/${RELEASE_BRANCH}--release-notes/release-notes.md\n---\n`;
  assert.equal(overflowBranch(overflow), `${RELEASE_BRANCH}--release-notes`);
  assert.equal(overflowBranch(body('')), null);
});

function workspace(t) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'release-guard-'));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  fs.writeFileSync(path.join(root, 'release-please-config.json'), JSON.stringify(config));
  fs.writeFileSync(path.join(root, '.release-please-manifest.json'), JSON.stringify(manifest));
  return root;
}

const lsRemote = (tags) => () => [...tags].map((tag) => `0\trefs/tags/${tag}`).join('\n');

test('main tags reads the manifest and the remote tags', (t) => {
  const root = workspace(t);
  const problems = main(['tags'], { root, git: lsRemote(new Set([...before, 'sindri-v3.0.0', 'build-rules-v4.0.0'])) });
  assert.deepEqual(problems, ['libs/zig/plugin-rust is at 2.0.0 in .release-please-manifest.json, but tag plugin-rust-v2.0.0 does not exist']);
});

test('main release-pr checks the overflowed release notes', (t) => {
  const root = workspace(t);
  const calls = [];
  const gh = (args) => {
    calls.push(args);
    if (args[0] === 'pr') return `${OVERFLOW_MESSAGE} https://github.com/acme/tools/blob/${RELEASE_BRANCH}--release-notes/release-notes.md`;
    return body(note);
  };
  const problems = main(['release-pr'], { root, env: { GITHUB_REPOSITORY: 'acme/tools' }, git: lsRemote(before), gh });
  assert.equal(problems.filter((p) => p.startsWith('markup')).length, 9);
  assert.deepEqual(calls[1].slice(-1), [`repos/acme/tools/contents/release-notes.md?ref=${encodeURIComponent(`${RELEASE_BRANCH}--release-notes`)}`]);
});
