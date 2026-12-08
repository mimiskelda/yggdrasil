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

function releasePrBody({ repo, gh }) {
  const body = gh(['pr', 'view', RELEASE_BRANCH, '--repo', repo, '--json', 'body', '--jq', '.body']);
  const branch = overflowBranch(body);
  if (branch === null) return body;
  return gh(['api', '-H', 'Accept: application/vnd.github.raw', `repos/${repo}/contents/${RELEASE_NOTES_FILE}?ref=${encodeURIComponent(branch)}`]);
}

export function main(argv, { root = process.cwd(), env = process.env, git = defaultGit, gh = defaultGh } = {}) {
  const [command, ...rest] = argv;
  if (rest.length > 0) throw new Error(`unexpected arguments: ${rest.join(' ')}`);
  const expected = expectedReleases(readConfig(root), readManifest(root));
  let problems;
  if (command === 'tags') {
    problems = missingTagProblems({ expected, tags: remoteTags(git) });
  } else if (command === 'release-pr') {
    problems = releasePrProblems({ body: releasePrBody({ repo: env.GITHUB_REPOSITORY, gh }), expected, tags: remoteTags(git) });
  } else {
    throw new Error('usage: release-guard.mjs tags | release-pr');
  }
  return problems;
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
