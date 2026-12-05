// Copyright 2026 mimiskelda contributors.
// Licensed under the Apache License, Version 2.0 (see LICENSE).

import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import { comments, languageOf, ratchetProblems, stripped, tally, tightened } from './comments.ts';

const lines = (src: string, language: Parameters<typeof comments>[1]) =>
  comments(src, language).map((comment) => [comment.line, comment.endLine, comment.text]);

describe('comments', () => {
  test('finds line, block and trailing comments in TypeScript', () => {
    const src = ['// one', 'const a = 1; // two', '/**', ' * three', ' */', 'const b = 2;'].join('\n');
    assert.deepEqual(lines(src, 'js'), [
      [1, 1, '// one'],
      [2, 2, '// two'],
      [3, 5, '/**\n * three\n */'],
    ]);
    assert.deepEqual(tally(comments(src, 'js')), { lines: 5, ownLines: 4 });
  });

  test('leaves comment markers inside strings, templates and regular expressions alone', () => {
    const src = ["const a = 'http://x';", 'const b = `// ${a /* in */} /* t */ ${`#${a}`}`;', 'const c = /[/]\\/\\/x/.test(a) ? 1 / 2 : 3; // real'].join('\n');
    assert.deepEqual(lines(src, 'js'), [
      [2, 2, '/* in */'],
      [3, 3, '// real'],
    ]);
  });

  test('does not count the license header, a shebang or tool directives', () => {
    const src = [
      '#!/usr/bin/env bun',
      '// Copyright 2026 mimiskelda contributors.',
      '// Licensed under the Apache License, Version 2.0 (see LICENSE).',
      '// eslint-disable-next-line no-await-in-loop -- in order',
      '// @ts-expect-error missing types',
      '/// <reference types="x" />',
      'f(); // counted',
    ].join('\n');
    assert.deepEqual(lines(src, 'js'), [[7, 7, '// counted']]);
    assert.deepEqual(lines('// zig fmt: off\nconst a = 1; // counted', 'zig'), [[2, 2, '// counted']]);
  });

  test('reads each language by its own string and comment syntax', () => {
    assert.deepEqual(lines(['const a = "//";', "const b = '/';", '    \\\\ // text', '/// doc', 'fn f() void {}'].join('\n'), 'zig'), [[4, 4, '/// doc']]);
    assert.deepEqual(lines(['a = "# no"', 'b = """', '# no', '"""', '## doc', 'c = 1 # yes'].join('\n'), 'roc'), [
      [5, 5, '## doc'],
      [6, 6, '# yes'],
    ]);
    assert.deepEqual(
      lines(['let a = "// no"; // yes', 'let b = r#"/* " no */"#;', "fn f<'a>(x: &'a str) {} /* yes */", 'let c = \'"\'; let d = "// no";'].join('\n'), 'rust'),
      [
        [1, 1, '// yes'],
        [3, 3, '/* yes */'],
      ],
    );
    assert.deepEqual(lines(['local a = "-- no"', 'local b = [[', '-- no', ']]', '--[[ yes', 'yes ]]', 'local c = 1 -- yes'].join('\n'), 'lua'), [
      [5, 6, '--[[ yes\nyes ]]'],
      [7, 7, '-- yes'],
    ]);
  });

  test('reads a slash after postfix ++ or -- as division', () => {
    assert.deepEqual(lines('x++ / 2; // note\ny-- /* c */ / 2; // also', 'js'), [
      [1, 1, '// note'],
      [2, 2, '/* c */'],
      [2, 2, '// also'],
    ]);
  });

  test('reads a slash after the condition of if, while or for as a regular expression, and after a call as division', () => {
    assert.deepEqual(lines('if (ok) /[//]/.test(s);\nwhile (f(a)) /\\/*x/.exec(s);\nif /* c */ (ok) /[//]/.test(s);\nconst r = f(a) / 2; // real', 'js'), [
      [3, 3, '/* c */'],
      [4, 4, '// real'],
    ]);
  });

  test('reads JSX text and attributes in .tsx files as JSX, not code', () => {
    const src = [
      'const a = <p title="//x">https://example.com</p>; // one',
      'const b = (',
      '  <>',
      "    <a href='/*'>{/* two */ x} don't</a>",
      '    <br />',
      '  </>',
      ');',
      'const c = <T,>(x: T) => x; // three',
      'const d = a < b; // four',
      'const e = <List<Item> items={[]} />; // five',
    ].join('\n');
    assert.deepEqual(lines(src, 'jsx'), [
      [1, 1, '// one'],
      [4, 4, '/* two */'],
      [8, 8, '// three'],
      [9, 9, '// four'],
      [10, 10, '// five'],
    ]);
  });

  test('reads nested Rust block comments to their outer end', () => {
    assert.deepEqual(lines('let a = 1; /* x /* y */ z */ let b = 2;', 'rust'), [[1, 1, '/* x /* y */ z */']]);
  });

  test('does not count LuaLS annotations', () => {
    const src = ['---@class A', '---@field b integer', '--- prose', 'local a = f() --[[@as A]]', '-- prose', '--[[@todo prose]]'].join('\n');
    assert.deepEqual(lines(src, 'lua'), [
      [3, 3, '--- prose'],
      [5, 5, '-- prose'],
      [6, 6, '--[[@todo prose]]'],
    ]);
  });

  test('does not count Rust safety comments on unsafe code, and counts the rest of a doc comment', () => {
    const src = [
      '/// Sums the values.',
      '///',
      '/// # Safety',
      '///',
      '/// `p` must be valid.',
      '/// # Examples',
      '#[unsafe(no_mangle)]',
      'pub unsafe extern "C" fn f(p: *const u8) -> i32 {',
      '    // SAFETY: the caller guarantees `p`.',
      '    // It is aligned.',
      '    let a = unsafe { *p };',
      '    // SAFETY: not on unsafe code.',
      '    let b = 1;',
      '    0',
      '}',
      '/// # Safety',
      '#[unsafe(no_mangle)]',
      'pub fn g() {}',
      '// SAFETY: a string.',
      'let s = "unsafe";',
    ].join('\n');
    assert.deepEqual(
      lines(src, 'rust').map(([line]) => line),
      [1, 2, 6, 12, 16, 19],
    );
  });

  test('maps file extensions to languages and skips the rest', () => {
    assert.deepEqual(['a.ts', 'a.tsx', 'a.mjs', 'a.zig', 'a.roc', 'a.rs', 'a.lua', 'a.md', 'BUILD.kdl'].map(languageOf), [
      'js',
      'jsx',
      'js',
      'zig',
      'roc',
      'rust',
      'lua',
      undefined,
      undefined,
    ]);
  });
});

describe('stripped', () => {
  test('removes whole comment lines and the tail of a code line, keeping uncounted comments', () => {
    const src = ['// Copyright 2026 mimiskelda contributors.', '', '/** doc', ' */', 'const a = 1; // tail', '  // own', 'const b = 2;', ''].join('\n');
    assert.equal(stripped(src, 'js'), ['// Copyright 2026 mimiskelda contributors.', '', 'const a = 1;', 'const b = 2;', ''].join('\n'));
  });

  test('keeps tokens apart where an inline comment separated them', () => {
    assert.equal(stripped('return /* note */value;', 'js'), 'return value;');
    assert.equal(stripped('a = b +/* x */+c;', 'js'), 'a = b + +c;');
    assert.equal(stripped('f(/* x */a);', 'js'), 'f(a);');
    assert.equal(stripped('return/* x */π;', 'js'), 'return π;');
    assert.equal(stripped('1/* x */.toString();', 'js'), '1 .toString();');
    assert.equal(stripped('return /* x\n*/ value;', 'js'), 'return\n value;');
    assert.equal(stripped('x = 1 - --[[c]]-1', 'lua'), 'x = 1 - -1');
  });

  test('leaves code alone that holds comment markers outside comments', () => {
    for (const [src, language] of [
      ['if (ok) /[//]/.test(s);\n', 'js'],
      ['const a = <p>https://example.com</p>;\n', 'jsx'],
    ] as const)
      assert.equal(stripped(src, language), src);
    assert.equal(stripped('let a = 1; /* x /* y */ z */\nlet b = 2;\n', 'rust'), 'let a = 1;\nlet b = 2;\n');
  });
});

describe('ratchetProblems', () => {
  test('accepts counts that match the baseline, with files it does not list at zero', () => {
    assert.deepEqual(ratchetProblems({ 'a.ts': 3, 'b.ts': 0 }, { 'a.ts': 3 }), []);
  });

  test('reports a file with more comment lines than its baseline, and a new file with any', () => {
    const problems = ratchetProblems({ 'a.ts': 4, 'new.zig': 1 }, { 'a.ts': 3 });
    assert.equal(problems.length, 2);
    assert.match(problems[0]!, /^a\.ts: 4 comment lines, the baseline allows 3;/);
    assert.match(problems[1]!, /^new\.zig: 1 comment lines, the baseline allows 0;/);
  });

  test('reports a baseline left above the count, for a file that shed comments or is gone', () => {
    const problems = ratchetProblems({ 'a.ts': 1 }, { 'a.ts': 3, 'gone.ts': 2 });
    assert.equal(problems.length, 2);
    assert.match(problems[0]!, /^a\.ts: 1 comment lines, the baseline still allows 3; run `bun scripts\/comment-ratchet\.ts --update`/);
    assert.match(problems[1]!, /^gone\.ts: 0 comment lines, the baseline still allows 2;/);
  });
});

describe('tightened', () => {
  test('lowers what fell, drops what reached zero or is gone, and never raises', () => {
    assert.deepEqual(tightened({ 'a.ts': 1, 'b.ts': 0, 'c.ts': 9 }, { 'a.ts': 3, 'b.ts': 2, 'c.ts': 5, 'gone.ts': 4 }), { 'a.ts': 1, 'c.ts': 5 });
  });

  test('carries the allowance of a moved file to its new path', () => {
    assert.deepEqual(tightened({ 'new/a.ts': 3 }, { 'old/a.ts': 3 }), { 'new/a.ts': 3 });
    assert.deepEqual(tightened({ 'new/a.ts': 5 }, { 'old/a.ts': 3 }), { 'new/a.ts': 3 });
  });

  test('carries no allowance when the moved file is ambiguous', () => {
    assert.deepEqual(tightened({ 'a/index.ts': 3, 'b/index.ts': 3 }, { 'old/index.ts': 3 }), {});
    assert.deepEqual(tightened({ 'new/index.ts': 3 }, { 'x/index.ts': 3, 'y/index.ts': 2 }), {});
  });
});
