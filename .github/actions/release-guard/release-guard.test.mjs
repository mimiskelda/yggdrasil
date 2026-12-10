import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {
  OVERFLOW_MESSAGE,
  RELEASE_BRANCH,
  bodySections,
  breakingNotes,
  commitOverride,
  expectedReleases,
  main,
  missingTagProblems,
  overflowBranch,
  parseCommits,
  parseTags,
  pullRequestProblems,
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

const pr151 = `feat(build-rules)!: align go_test, zig_fmt_check and name checks with the other rules

- go_test writes no <package>/<name>.log; Sindri captures and replays the
  streams, as decision 0126 requires of every action.

BREAKING CHANGE: zig_fmt_check is a cached action and no longer passes
arguments after -- to zig fmt; go_test no longer outputs <name>.log; a
go_workspace store or terraform_validate providers name that WORKSPACE.kdl
could not declare is rejected by the rule.

Refs HM-220.

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`;
const pr151Docs = `docs: drop stale hoddmimir, Roc and resolver references

- plugin-rust, plugin-terraform and plugin-typescript reported
  "<name> resolver: out of memory"; they say plugin, as plugin-go does.

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`;
const pr173 = `feat(plugin-terraform)!: create plan, apply and destroy on every root whenever missing

Add terraform_destroy "destroy" as a default companion of root modules.

BREAKING CHANGE: the next sync adds a destroy target to every root module,
re-creates plan and apply targets deleted by hand, and gives a module that
became a root after it was set up all three. Add
\`skip "terraform_destroy"\` (and \`skip "terraform_plan" "terraform_apply"
in="<glob>"\` where wanted) to the terraform plugin's sync block first.

HM-270`;
const pr132Title = 'fix(sindri): reject single-dash words that are not exclusion patterns; read -j<N> as --jobs';
const pr132 = `${pr132Title}

A bare -word such as -j4 was parsed as an exclusion. -j<N> sets the job count.`;
const reworded = (text) => text.replaceAll('<name>.log', 'NAME.log').replaceAll('<glob>', 'GLOB').replaceAll('-j<N>', '-jN');
const commit = (sha, message) => ({ sha, message });

test("today's breaking-change notes and multi-commit title fail before rewording", () => {
  const notes = pullRequestProblems({
    pr: { title: 'feat(build-rules)!: align go_test, zig_fmt_check and name checks with the other rules', body: '' },
    commits: [commit('15fefb9aaaa', pr151), commit('15fefb9bbbb', pr151Docs)],
  });
  assert.equal(notes.length, 1);
  assert.match(notes[0], /^a BREAKING CHANGE note in commit 15fefb9 has markup "<name>\.log; a": .*NAME\.log.*git commit --amend/);
  const terraform = pullRequestProblems({
    pr: { title: 'feat(plugin-terraform)!: create plan, apply and destroy', body: '' },
    commits: [commit('d4f2d2b0', pr173)],
  });
  assert.equal(terraform.length, 1);
  assert.match(terraform[0], /^a BREAKING CHANGE note in commit d4f2d2b has markup "<glob>\\"` where wanted\) to the terraform "/);
  const title = pullRequestProblems({
    pr: { title: pr132Title, body: '' },
    commits: [commit('74bc1c9a', pr132), commit('74bc1c9b', 'fix(sindri): name --exclude in the error')],
    rerun: 'gh run rerun 42 --failed',
  });
  assert.deepEqual(title.length, 1);
  assert.match(title[0], /^the pull request title has markup "<N> as --jobs": .*edit the title, then re-run this check \(gh run rerun 42 --failed\)/);
});

test("today's notes and titles pass once reworded", () => {
  assert.deepEqual(
    pullRequestProblems({
      pr: { title: reworded(pr132Title), body: 'a description may say <name>.log and skip "<rule>" anywhere outside a commit override' },
      commits: [commit('15fefb9a', reworded(pr151)), commit('15fefb9b', pr151Docs), commit('d4f2d2b0', reworded(pr173)), commit('74bc1c9a', reworded(pr132))],
    }),
    [],
  );
});

test('a single commit is the squash subject, so its subject is checked as well as the title', () => {
  const problems = pullRequestProblems({ pr: null, commits: [commit('74bc1c9a', pr132)] });
  assert.equal(problems.length, 1);
  assert.match(problems[0], /^the subject of commit 74bc1c9 has markup "<N> as --jobs"/);
  assert.deepEqual(pullRequestProblems({ pr: null, commits: [commit('74bc1c9a', pr132), commit('74bc1c9b', 'fix: b')] }), []);
});

test('a commit override replaces the commits, and its subjects and notes are checked', () => {
  const override = (message) => `Fixes HM-1.\n\nBEGIN_COMMIT_OVERRIDE\n${message}\nEND_COMMIT_OVERRIDE\n`;
  const title = 'feat(plugin-terraform)!: create plan, apply and destroy';
  assert.deepEqual(pullRequestProblems({ pr: { title, body: override(reworded(pr173)) }, commits: [commit('d4f2d2b0', pr173)] }), []);
  const problems = pullRequestProblems({
    pr: { title, body: override(`${pr132Title}\n\n${pr173.split('\n\n')[2]}`) },
    commits: [],
    rerun: 'gh run rerun 7 --failed',
  });
  assert.equal(problems.length, 2);
  assert.match(problems[0], /^a commit subject in the commit override has markup "<N> as --jobs": .*edit the commit override.*gh run rerun 7 --failed/);
  assert.match(problems[1], /^a BREAKING CHANGE note in the commit override has markup "<glob>/);
  assert.equal(commitOverride('no override'), null);
});

test('a breaking-change note runs to the end of its paragraph, in either spelling', () => {
  assert.deepEqual(breakingNotes('feat!: x\n\nBREAKING-CHANGE: one\ntwo\n\nnot <b>\nBREAKING CHANGE: three'), [
    'BREAKING-CHANGE: one\ntwo',
    'BREAKING CHANGE: three',
  ]);
});

test('a breaking-change note ends at the next footer', () => {
  assert.deepEqual(breakingNotes('feat!: x\n\nBREAKING CHANGE: one\ntwo\nCo-Authored-By: A <a@example.com>\nRefs #12'), ['BREAKING CHANGE: one\ntwo']);
});

test('git log output yields each commit and its message', () => {
  assert.deepEqual(parseCommits('aaa\x1ffeat: a\n\nbody\n\x1e\nbbb\x1ffix: b\n\x1e\n'), [commit('aaa', 'feat: a\n\nbody'), commit('bbb', 'fix: b')]);
});

test('main pull-request reads the commits since the base and the open pull request', (t) => {
  const root = workspace(t);
  const calls = [];
  const git = (args) => {
    calls.push(args);
    return `d4f2d2b0\x1f${pr173}\n\x1e\n`;
  };
  const gh = (args) => {
    calls.push(args);
    return JSON.stringify([{ title: pr132Title, body: '' }]);
  };
  const env = { BASE_SHA: 'f67a335', GITHUB_REF_NAME: 'topic', GITHUB_REPOSITORY: 'acme/tools', GITHUB_RUN_ID: '9' };
  const problems = main(['pull-request'], { root, env, git, gh });
  assert.equal(problems.length, 2);
  assert.match(problems[0], /^the pull request title has markup "<N> as --jobs"/);
  assert.match(problems[1], /^a BREAKING CHANGE note in commit d4f2d2b/);
  assert.deepEqual(calls[0].slice(-1), ['f67a335..HEAD']);
  assert.deepEqual(calls[1].slice(3, 8), ['repos/acme/tools/pulls', '-f', 'state=open', '-f', 'head=acme:topic']);
});
