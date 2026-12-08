import assert from 'node:assert/strict';
import fs from 'node:fs';
import { test } from 'node:test';

const readme = fs.readFileSync(new URL('README.md', import.meta.url), 'utf8');
const dir = new URL('testdata/readme/', import.meta.url);

function rocBlocks(markdown: string): string[] {
  return [...markdown.matchAll(/^```roc\n([\s\S]*?)^```$/gm)].map(([, body]) => body!);
}

function asReadmeExample(source: string): string {
  return source.replace('platform "../../platform/main.roc"', 'platform "platform/main.roc"');
}

test('every whole rule in the README is a checked file in testdata/readme', () => {
  const rules = rocBlocks(readme).filter((block) => block.startsWith('app '));
  const files = fs
    .readdirSync(dir)
    .filter((name) => name.endsWith('.roc.example'))
    .sort()
    .map((name) => asReadmeExample(fs.readFileSync(new URL(name, dir), 'utf8')));
  assert.equal(rules.length, 2);
  assert.deepEqual([...rules].sort(), [...files].sort());
});
