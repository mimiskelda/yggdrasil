// Copyright 2026 mimiskelda contributors.
// Licensed under the Apache License, Version 2.0 (see LICENSE).

export type Language = 'js' | 'jsx' | 'zig' | 'roc' | 'rust' | 'lua';

export interface Comment {
  start: number;
  end: number;
  line: number;
  endLine: number;
  text: string;
  ownLines: boolean;
}

export interface Tally {
  lines: number;
  ownLines: number;
}

const LANGUAGES: Record<string, Language> = { ts: 'js', tsx: 'jsx', mjs: 'js', zig: 'zig', roc: 'roc', rs: 'rust', lua: 'lua' };

const DIRECTIVE = /^(\/\/|\/\*|#|--)\s*(eslint-|oxlint-|@ts-(expect-error|ignore|nocheck)|zig fmt: (on|off)|\/ <reference )/;
const LICENSE = /^(\/\/|#|--)\s*(Copyright \d{4} |Licensed under )/;
const LUA_ANNOTATION = /^(---@|--\[\[@as\s)/;
const REGEX_AFTER_WORD = new Set(['return', 'typeof', 'case', 'in', 'of', 'void', 'delete', 'throw', 'new', 'do', 'else', 'yield', 'await']);
const CONDITION = new Set(['if', 'while', 'for', 'with']);

export function languageOf(path: string): Language | undefined {
  return LANGUAGES[path.slice(path.lastIndexOf('.') + 1)];
}

interface Span {
  start: number;
  end: number;
}

function quoted(src: string, i: number, quote: string): number {
  i++;
  while (i < src.length && src[i] !== quote && src[i] !== '\n') i += src[i] === '\\' ? 2 : 1;
  return i + 1;
}

function lineEnd(src: string, i: number): number {
  const end = src.indexOf('\n', i);
  return end === -1 ? src.length : end;
}

function closing(src: string, i: number, close: string): number {
  const end = src.indexOf(close, i);
  return end === -1 ? src.length : end + close.length;
}

function wordBefore(src: string, end: number): string | undefined {
  let start = end;
  while (start > 0 && /[\w$]/.test(src[start - 1]!)) start--;
  if (start === end || src[start - 1] === '.') return undefined;
  return src.slice(start, end);
}

function regexLiteral(src: string, i: number): number {
  let inClass = false;
  i++;
  while (i < src.length && src[i] !== '\n') {
    if (src[i] === '\\') i++;
    else if (src[i] === '[') inClass = true;
    else if (src[i] === ']') inClass = false;
    else if (src[i] === '/' && !inClass) return i + 1;
    i++;
  }
  return i;
}

function jsSpans(src: string, jsx: boolean): Span[] {
  const spans: Span[] = [];
  const conditions = new Set<number>();
  const commentAt = new Map<number, number>();
  const add = (start: number, end: number): void => {
    spans.push({ start, end });
    commentAt.set(end, start);
  };
  const previous = (i: number): number => {
    let j = i - 1;
    for (;;) {
      while (j >= 0 && /\s/.test(src[j]!)) j--;
      const start = commentAt.get(j + 1);
      if (start === undefined) return j;
      j = start - 1;
    }
  };
  const regexAllowed = (i: number): boolean => {
    const j = previous(i);
    if (j < 0) return true;
    const c = src[j]!;
    if (/[\w$]/.test(c)) return REGEX_AFTER_WORD.has(wordBefore(src, j + 1) ?? '');
    if (c === ')') return conditions.has(j);
    if (c === ']') return false;
    if ((c === '+' || c === '-') && src[j - 1] === c) return false;
    return true;
  };
  const template = (from: number): number => {
    let i = from;
    while (i < src.length && src[i] !== '`') {
      if (src[i] === '$' && src[i + 1] === '{') i = code(i + 2, true);
      else i += src[i] === '\\' ? 2 : 1;
    }
    return i + 1;
  };
  const tag = (from: number): { end: number; selfClosing: boolean } => {
    let i = from;
    while (i < src.length) {
      const c = src[i]!;
      if (c === '>') return { end: i + 1, selfClosing: false };
      if (c === '<') {
        let depth = 0;
        do {
          if (src[i] === '<') depth++;
          else if (src[i] === '>') depth--;
          i++;
        } while (i < src.length && depth > 0);
        continue;
      }
      if (c === '/' && src[i + 1] === '>') return { end: i + 2, selfClosing: true };
      if (c === '/' && (src[i + 1] === '/' || src[i + 1] === '*')) {
        const end = src[i + 1] === '/' ? lineEnd(src, i) : closing(src, i + 2, '*/');
        add(i, end);
        i = end;
      } else if (c === '"' || c === "'") i = closing(src, i + 1, c);
      else if (c === '{') i = code(i + 1, true);
      else i++;
    }
    return { end: i, selfClosing: false };
  };
  const element = (from: number): number | undefined => {
    let i = from;
    let depth = 0;
    while (i < src.length) {
      const closingTag = src[i + 1] === '/';
      const { end, selfClosing } = tag(i + (closingTag ? 2 : 1));
      if (closingTag) depth--;
      else if (!selfClosing) depth++;
      i = end;
      if (depth === 0) return i;
      while (i < src.length && src[i] !== '<') i = src[i] === '{' ? code(i + 1, true) : i + 1;
    }
    return undefined;
  };
  const jsxStart = (i: number): boolean => {
    const head = src.slice(i, i + 64);
    return /^<(>|[A-Za-z_$])/.test(head) && !/^<[\w$]+\s*(,|extends\s)/.test(head) && regexAllowed(i);
  };
  const code = (from: number, closeBrace: boolean): number => {
    const parens: boolean[] = [];
    let depth = 0;
    let i = from;
    while (i < src.length) {
      const c = src[i]!;
      const next = src[i + 1];
      if (c === '/' && next === '/') {
        const end = lineEnd(src, i);
        add(i, end);
        i = end;
      } else if (c === '/' && next === '*') {
        const end = closing(src, i + 2, '*/');
        add(i, end);
        i = end;
      } else if (c === '/' && regexAllowed(i)) i = regexLiteral(src, i);
      else if (c === '"' || c === "'") i = quoted(src, i, c);
      else if (c === '`') i = template(i + 1);
      else if (c === '<' && jsx && jsxStart(i)) {
        const kept = spans.length;
        const end = element(i);
        if (end === undefined) {
          for (const span of spans.splice(kept)) commentAt.delete(span.end);
          i++;
        } else i = end;
      } else if (c === '(') {
        parens.push(CONDITION.has(wordBefore(src, previous(i) + 1) ?? ''));
        i++;
      } else if (c === ')') {
        if (parens.pop() === true) conditions.add(i);
        i++;
      } else if (c === '{') {
        depth++;
        i++;
      } else if (c === '}') {
        if (depth === 0 && closeBrace) return i + 1;
        depth--;
        i++;
      } else i++;
    }
    return i;
  };
  code(0, false);
  return spans;
}

function lineSpans(src: string, marker: string, skip: (src: string, i: number) => number | undefined): Span[] {
  const spans: Span[] = [];
  let i = 0;
  while (i < src.length) {
    if (src.startsWith(marker, i)) {
      const end = lineEnd(src, i);
      spans.push({ start: i, end });
      i = end;
    } else i = skip(src, i) ?? i + 1;
  }
  return spans;
}

function zigSkip(src: string, i: number): number | undefined {
  if (src[i] === '"') return quoted(src, i, '"');
  if (src[i] === "'") return quoted(src, i, "'");
  if (src[i] === '\\' && src[i + 1] === '\\') return lineEnd(src, i);
  return undefined;
}

function rocSkip(src: string, i: number): number | undefined {
  if (src.startsWith('"""', i)) return closing(src, i + 3, '"""');
  if (src[i] === '"') return quoted(src, i, '"');
  if (src[i] === "'") return quoted(src, i, "'");
  return undefined;
}

function rustSpans(src: string): Span[] {
  const spans: Span[] = [];
  let i = 0;
  while (i < src.length) {
    const raw = /^b?r(#*)"/.exec(src.slice(i, i + 12));
    if (src.startsWith('//', i)) {
      const end = lineEnd(src, i);
      spans.push({ start: i, end });
      i = end;
    } else if (src.startsWith('/*', i)) {
      let depth = 0;
      let end = i;
      while (end < src.length) {
        if (src.startsWith('/*', end)) {
          depth++;
          end += 2;
        } else if (src.startsWith('*/', end)) {
          depth--;
          end += 2;
          if (depth === 0) break;
        } else end++;
      }
      spans.push({ start: i, end });
      i = end;
    } else if (raw && !/[\w]/.test(src[i - 1] ?? '')) i = closing(src, i + raw[0].length, `"${raw[1]}`);
    else if (src[i] === '"') {
      i++;
      while (i < src.length && src[i] !== '"') i += src[i] === '\\' ? 2 : 1;
      i++;
    } else if (src[i] === "'" && (src[i + 1] === '\\' || src[i + 2] === "'")) i = quoted(src, i, "'");
    else i++;
  }
  return spans;
}

function luaSpans(src: string): Span[] {
  const spans: Span[] = [];
  let i = 0;
  while (i < src.length) {
    const long = /^\[(=*)\[/.exec(src.slice(i, i + 8));
    if (src.startsWith('--', i)) {
      const block = /^--\[(=*)\[/.exec(src.slice(i, i + 10));
      const end = block ? closing(src, i, `]${block[1]}]`) : lineEnd(src, i);
      spans.push({ start: i, end });
      i = end;
    } else if (long) i = closing(src, i, `]${long[1]}]`);
    else if (src[i] === '"' || src[i] === "'") i = quoted(src, i, src[i]!);
    else i++;
  }
  return spans;
}

function spansOf(src: string, language: Language): Span[] {
  if (language === 'js' || language === 'jsx') return jsSpans(src, language === 'jsx');
  if (language === 'zig') return lineSpans(src, '//', zigSkip);
  if (language === 'roc') return lineSpans(src, '#', rocSkip);
  if (language === 'rust') return rustSpans(src);
  return luaSpans(src);
}

function itemAfter(src: string, from: number): string {
  let i = from;
  for (;;) {
    const start = src.indexOf('\n', i) + 1;
    if (start === 0) return '';
    const line = src.slice(start, lineEnd(src, start)).trim();
    i = start;
    if (line !== '' && !line.startsWith('//')) break;
  }
  const end = src.slice(i).search(/[{;]/);
  return src.slice(i, end === -1 ? src.length : i + end + 1);
}

const UNSAFE = /\bunsafe\s*(\{|fn\b|impl\b|trait\b|extern\b)/;

function rustSafety(src: string, found: readonly Comment[]): Set<Comment> {
  const exempt = new Set<Comment>();
  let k = 0;
  while (k < found.length) {
    const first = found[k]!;
    const inline = /^\/\/\s*SAFETY:/.test(first.text);
    const section = /^\/\/\/\s*#\s*Safety\s*$/.test(first.text);
    if (!(inline || section) || !first.ownLines) {
      k++;
      continue;
    }
    const run = [first];
    while (k + run.length < found.length) {
      const next = found[k + run.length]!;
      const follows = next.ownLines && next.line === run.at(-1)!.endLine + 1;
      const same = inline ? /^\/\/(?![/!])/.test(next.text) : /^\/\/\/(?!\s*#)/.test(next.text);
      if (!follows || !same) break;
      run.push(next);
    }
    if (UNSAFE.test(itemAfter(src, run.at(-1)!.end))) for (const comment of run) exempt.add(comment);
    k += run.length;
  }
  return exempt;
}

export function comments(src: string, language: Language): Comment[] {
  const starts = [0];
  for (let i = src.indexOf('\n'); i !== -1; i = src.indexOf('\n', i + 1)) starts.push(i + 1);
  const lineOf = (offset: number): number => {
    let low = 0;
    let high = starts.length - 1;
    while (low < high) {
      const mid = (low + high + 1) >> 1;
      if (starts[mid]! <= offset) low = mid;
      else high = mid - 1;
    }
    return low + 1;
  };
  const found: Comment[] = [];
  for (const { start, end } of spansOf(src, language)) {
    const text = src.slice(start, end);
    if (start === 0 && text.startsWith('#!')) continue;
    if (DIRECTIVE.test(text) || LICENSE.test(text)) continue;
    if (language === 'lua' && LUA_ANNOTATION.test(text)) continue;
    const line = lineOf(start);
    const endLine = lineOf(Math.max(start, end - 1));
    const before = src.slice(starts[line - 1], start);
    const after = src.slice(end, lineEnd(src, end));
    found.push({ start, end, line, endLine, text, ownLines: before.trim() === '' && after.trim() === '' });
  }
  if (language !== 'rust') return found;
  const exempt = rustSafety(src, found);
  return found.filter((comment) => !exempt.has(comment));
}

export function tally(found: readonly Comment[]): Tally {
  const lines = new Set<number>();
  let ownLines = 0;
  for (const comment of found) {
    for (let line = comment.line; line <= comment.endLine; line++) lines.add(line);
    if (comment.ownLines) ownLines += comment.endLine - comment.line + 1;
  }
  return { lines: lines.size, ownLines };
}

const WORD = /[\p{L}\p{N}_$.]/u;
const OPERATOR = /[-+*/%&|^!~<>=?.:@#]/;

function fuses(left: string | undefined, right: string | undefined): boolean {
  if (left === undefined || right === undefined) return false;
  return (WORD.test(left) && WORD.test(right)) || (OPERATOR.test(left) && OPERATOR.test(right));
}

export function stripped(src: string, language: Language): string {
  let out = src;
  for (const comment of comments(src, language).toReversed()) {
    if (comment.ownLines) {
      const from = src.lastIndexOf('\n', comment.start - 1) + 1;
      out = out.slice(0, from) + out.slice(Math.min(src.length, lineEnd(src, comment.end) + 1));
    } else {
      const left = out.slice(0, comment.start).replace(/[ \t]+$/, '');
      const right = out.slice(comment.end);
      const glue = comment.text.includes('\n') ? '\n' : fuses(left.at(-1), right[0]) ? ' ' : '';
      out = left + glue + right;
    }
  }
  return out;
}

export type Baseline = Record<string, number>;

export function ratchetProblems(counts: Baseline, baseline: Baseline): string[] {
  const problems: string[] = [];
  for (const file of Object.keys({ ...baseline, ...counts }).toSorted()) {
    const now = counts[file] ?? 0;
    const allowed = baseline[file] ?? 0;
    if (now > allowed)
      problems.push(`${file}: ${now} comment lines, the baseline allows ${allowed}; delete the new comments (docs/decisions/0160-no-code-comments.md)`);
    else if (now < allowed)
      problems.push(`${file}: ${now} comment lines, the baseline still allows ${allowed}; run \`bun scripts/comment-ratchet.ts --update\``);
  }
  return problems;
}

function basename(file: string): string {
  return file.slice(file.lastIndexOf('/') + 1);
}

function byBasename(files: readonly string[]): Map<string, string[]> {
  const groups = new Map<string, string[]>();
  for (const file of files) groups.set(basename(file), [...(groups.get(basename(file)) ?? []), file]);
  return groups;
}

export function tightened(counts: Baseline, baseline: Baseline): Baseline {
  const added = byBasename(Object.keys(counts).filter((file) => !(file in baseline)));
  const moved = new Map<string, number>();
  for (const [name, from] of byBasename(Object.keys(baseline).filter((file) => !(file in counts)))) {
    const to = added.get(name);
    if (from.length === 1 && to?.length === 1) moved.set(to[0]!, baseline[from[0]!]!);
  }
  const next: Baseline = {};
  for (const file of Object.keys(counts).toSorted()) {
    const kept = Math.min(counts[file]!, baseline[file] ?? moved.get(file) ?? 0);
    if (kept > 0) next[file] = kept;
  }
  return next;
}
