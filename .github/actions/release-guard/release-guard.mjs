#!/usr/bin/env bun
import path from 'node:path';
import { readConfig, readManifest, run, tagFor } from '../lib/release.mjs';

export const RELEASE_BRANCH = 'release-please--branches--main';
export const OVERFLOW_MESSAGE = 'This release is too large to preview in the pull request body. View the full release notes here:';
const RELEASE_NOTES_FILE = 'release-notes.md';
const ALLOWED_MARKUP = ['<details>', '<summary>', '</summary>', '</details>'];
const MARKUP_START_RE = /(?:<|&lt;|&#0*60;|&#x0*3c;)(?=[A-Za-z/!?])/gi;
const SECTION_RE = /<details><summary>([^<]*)<\/summary>/g;
const SUMMARY_RE = /^(?<component>.*[^:]):? (?<version>\d+\.\d+\.\d+.*)$/;
const BREAKING_RE = /^BREAKING[ -]CHANGE:/;
const FOOTER_RE = /^[A-Za-z][\w-]*(?:: | #)/;
const HEADER_RE = /^[A-Za-z]+(?:\([^)]*\))?!?: \S/;
const OVERRIDE_RE = /BEGIN_COMMIT_OVERRIDE([\s\S]*?)END_COMMIT_OVERRIDE/;
const REWORD =
  'release-please copies a commit subject and its BREAKING CHANGE notes into the release PR, whose release-pr job rejects markup there and blocks the release; reword it without angle brackets, for example -jN for -j<N>, NAME.log for <name>.log, "a glob" for <glob>';

export function expectedReleases(config, manifest) {
  return Object.entries(config.packages || {})
    .filter(([packagePath]) => typeof manifest[packagePath] === 'string')
    .map(([packagePath, settings]) => {
      if (typeof settings.component !== 'string' || settings.component === '') {
        throw new Error(`release-please-config.json: ${packagePath} has no component, so its tag is unknown`);
      }
      const version = manifest[packagePath];
      return { path: packagePath, component: settings.component, version, tag: tagFor(settings.component, version) };
    });
}

export function untagged(expected, tags) {
  return expected.filter((release) => !tags.has(release.tag));
}

export function parseTags(lsRemote) {
  const tags = new Set();
  for (const line of lsRemote.split('\n')) {
    const ref = line.split('\t')[1];
    if (ref?.startsWith('refs/tags/')) tags.add(ref.slice('refs/tags/'.length).replace(/\^\{\}$/, ''));
  }
  return tags;
}

export function strayMarkup(body) {
  const stray = [];
  let next = 0;
  for (const match of body.matchAll(MARKUP_START_RE)) {
    const tag = ALLOWED_MARKUP.find((allowed) => body.startsWith(allowed, match.index));
    if (tag === ALLOWED_MARKUP[next] && (tag !== '<summary>' || body.startsWith('<details><summary>', match.index - '<details>'.length))) {
      next = (next + 1) % ALLOWED_MARKUP.length;
      continue;
    }
    stray.push(body.slice(match.index, match.index + 40).split('\n')[0]);
  }
  if (next !== 0) stray.push(`an unclosed ${ALLOWED_MARKUP[next - 1]} section`);
  return stray;
}

export function bodySections(body) {
  const sections = [];
  for (const match of body.matchAll(SECTION_RE)) {
    const summary = SUMMARY_RE.exec(match[1].trim());
    if (summary) sections.push({ component: summary.groups.component, version: summary.groups.version });
  }
  return sections;
}

export function overflowBranch(body) {
  const index = body.indexOf(OVERFLOW_MESSAGE);
  if (index < 0) return null;
  const url = body
    .slice(index + OVERFLOW_MESSAGE.length)
    .trim()
    .split(/\s/)[0];
  const match = /\/blob\/(.+)\/release-notes\.md$/.exec(url);
  if (!match) throw new Error(`the release PR body overflowed, but its release notes link is not a release-notes.md blob: ${url}`);
  return match[1];
}

export function breakingNotes(message) {
  const notes = [];
  let note = null;
  for (const line of message.split('\n')) {
    if (BREAKING_RE.test(line)) {
      note = [line];
      notes.push(note);
    } else if (note && line.trim() !== '' && !FOOTER_RE.test(line)) {
      note.push(line);
    } else {
      note = null;
    }
  }
  return notes.map((lines) => lines.join('\n'));
}

export function commitOverride(body) {
  const match = OVERRIDE_RE.exec(body ?? '');
  return match ? match[1] : null;
}

export function releaseNoteTexts({ pr, commits }) {
  const texts = [];
  if (pr) texts.push({ source: 'the pull request title', fix: 'edit the title', text: pr.title });
  const override = pr ? commitOverride(pr.body) : null;
  if (override !== null) {
    const fix = 'edit the commit override in the pull request description';
    for (const line of override.split('\n').filter((line) => HEADER_RE.test(line))) {
      texts.push({ source: 'a commit subject in the commit override', fix, text: line });
    }
    for (const note of breakingNotes(override)) texts.push({ source: 'a BREAKING CHANGE note in the commit override', fix, text: note });
    return texts;
  }
  const fix = 'reword the commit (git commit --amend, or git rebase with reword) and push it with --force-with-lease';
  if (commits.length === 1) {
    texts.push({ source: `the subject of commit ${commits[0].sha.slice(0, 7)}`, fix, text: commits[0].message.split('\n')[0] });
  }
  for (const { sha, message } of commits) {
    for (const note of breakingNotes(message)) texts.push({ source: `a BREAKING CHANGE note in commit ${sha.slice(0, 7)}`, fix, text: note });
  }
  return texts;
}

export function pullRequestProblems({ pr, commits, rerun }) {
  return releaseNoteTexts({ pr, commits }).flatMap(({ source, fix, text }) =>
    strayMarkup(text).map((snippet) => {
      const then = rerun && !fix.startsWith('reword the commit') ? `, then re-run this check (${rerun}), since an edit starts no run` : '';
      return `${source} has markup ${JSON.stringify(snippet)}: ${REWORD}. To fix it, ${fix}${then}.`;
    }),
  );
}

export function parseCommits(log) {
  return log
    .split('\x1e')
    .map((entry) => entry.replace(/^\n/, ''))
    .filter((entry) => entry.includes('\x1f'))
    .map((entry) => {
      const [sha, message] = entry.split('\x1f');
      return { sha, message: message.trimEnd() };
    });
}

export function releasePrProblems({ body, expected, tags }) {
  const problems = strayMarkup(body).map(
    (snippet) =>
      `markup ${JSON.stringify(snippet)}: when it tags the merged PR, release-please parses this body as HTML, writes the decoded notes back and parses them again, so markup other than <details> and <summary>, raw or escaped once, can hide the sections after it and their releases are never created; escape it twice (&amp;lt;) or leave it out`,
  );
  const sections = new Set(bodySections(body).map(({ component, version }) => `${component}: ${version}`));
  for (const release of untagged(expected, tags)) {
    if (!sections.has(`${release.component}: ${release.version}`)) {
      problems.push(
        `${release.path} is at ${release.version} with no tag ${release.tag}, but the body has no "${release.component}: ${release.version}" section`,
      );
    }
  }
  return problems;
}

export function missingTagProblems({ expected, tags }) {
  return untagged(expected, tags).map(
    (release) => `${release.path} is at ${release.version} in .release-please-manifest.json, but tag ${release.tag} does not exist`,
  );
}

const defaultGit = (args) => run('git', args, { capture: true });
const defaultGh = (args) => run('gh', args, { capture: true });

function remoteTags(git) {
  return parseTags(git(['ls-remote', '--tags', 'origin']));
}

function pullRequest({ env, git, gh }) {
  if (!env.BASE_SHA) throw new Error('BASE_SHA is not set');
  const commits = parseCommits(git(['log', '--format=%H%x1f%B%x1e', `${env.BASE_SHA}..HEAD`]));
  const open = JSON.parse(
    gh([
      'api',
      '-X',
      'GET',
      `repos/${env.GITHUB_REPOSITORY}/pulls`,
      '-f',
      'state=open',
      '-f',
      `head=${env.GITHUB_REPOSITORY.split('/')[0]}:${env.GITHUB_REF_NAME}`,
      '--jq',
      '[.[0] // empty | {title, body}]',
    ]),
  );
  return { pr: open[0] ?? null, commits };
}

function releasePrBody({ repo, gh }) {
  const body = gh(['pr', 'view', RELEASE_BRANCH, '--repo', repo, '--json', 'body', '--jq', '.body']);
  const branch = overflowBranch(body);
  if (branch === null) return body;
  return gh(['api', '-H', 'Accept: application/vnd.github.raw', `repos/${repo}/contents/${RELEASE_NOTES_FILE}?ref=${encodeURIComponent(branch)}`]);
}

export function main(argv, { root = process.cwd(), env = process.env, git = defaultGit, gh = defaultGh } = {}) {
  const [command, ...rest] = argv;
  if (rest.length > 0) throw new Error(`unexpected arguments: ${rest.join(' ')}`);
  const expected = () => expectedReleases(readConfig(root), readManifest(root));
  if (command === 'tags') return missingTagProblems({ expected: expected(), tags: remoteTags(git) });
  if (command === 'release-pr') {
    return releasePrProblems({ body: releasePrBody({ repo: env.GITHUB_REPOSITORY, gh }), expected: expected(), tags: remoteTags(git) });
  }
  if (command === 'pull-request') {
    const { pr, commits } = pullRequest({ env, git, gh });
    if (!pr) console.log(`release-guard: ${env.GITHUB_REF_NAME} has no open pull request yet, so only its commits are checked`);
    const rerun = env.GITHUB_RUN_ID ? `gh run rerun ${env.GITHUB_RUN_ID} --failed` : null;
    return pullRequestProblems({ pr, commits, rerun });
  }
  throw new Error('usage: release-guard.mjs tags | release-pr | pull-request');
}

const isMain = process.argv[1] && import.meta.url === `file://${path.resolve(process.argv[1]).split(path.sep).join('/')}`;

if (isMain) {
  try {
    const problems = main(process.argv.slice(2));
    for (const problem of problems) console.error(`::error::release-guard: ${problem}`);
    if (problems.length > 0) process.exit(1);
    console.log('release-guard: ok');
  } catch (error) {
    console.error(`release-guard: ${error.message}`);
    process.exit(1);
  }
}
