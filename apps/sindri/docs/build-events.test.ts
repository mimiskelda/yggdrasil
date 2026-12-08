import assert from 'node:assert/strict';
import { readdirSync, readFileSync } from 'node:fs';
import path from 'node:path';
import { describe, test } from 'node:test';

type Fields = Map<string, string>;

type Schema = {
  common: Fields;
  events: Map<string, Fields>;
  objects: Map<string, Fields>;
};

const here = import.meta.dirname;
const goldenDir = path.join(here, '..', 'src', 'engine', 'testdata', 'build_events');

export function parseSchema(markdown: string): Schema {
  const schema: Schema = { common: new Map(), events: new Map(), objects: new Map() };
  let section = '';
  let current: Fields | null = null;
  for (const line of markdown.split('\n')) {
    const h2 = /^## (.+)$/.exec(line);
    if (h2) {
      section = h2[1] ?? '';
      current = section === 'Common fields' ? schema.common : null;
      continue;
    }
    const h3 = /^### `([a-z_]+)`$/.exec(line);
    if (h3) {
      const name = h3[1] ?? '';
      current = new Map();
      if (section === 'Events') schema.events.set(name, current);
      else if (section === 'Object types') schema.objects.set(name, current);
      else current = null;
      continue;
    }
    const row = /^\| `([a-z_0-9]+)` \| `([^`]+)` \|/.exec(line);
    if (row && current) current.set(row[1] ?? '', row[2] ?? '');
  }
  return schema;
}

export function checkValue(schema: Schema, type: string, value: unknown, where: string): void {
  if (type.endsWith('?')) {
    if (value === null) return;
    return checkValue(schema, type.slice(0, -1), value, where);
  }
  assert.notEqual(value, null, `${where}: null where ${type} is documented`);
  if (type.endsWith('[]')) {
    assert.ok(Array.isArray(value), `${where}: expected a list, got ${JSON.stringify(value)}`);
    value.forEach((item, i) => checkValue(schema, type.slice(0, -2), item, `${where}[${i}]`));
    return;
  }
  const choices = /^enum\((.+)\)$/.exec(type);
  if (choices) {
    const allowed = (choices[1] ?? '').split(',').map((c) => c.trim());
    assert.ok(typeof value === 'string' && allowed.includes(value), `${where}: ${JSON.stringify(value)} is not one of ${allowed.join(', ')}`);
    return;
  }
  switch (type) {
    case 'string':
      assert.equal(typeof value, 'string', `${where}: expected a string`);
      return;
    case 'integer':
      assert.ok(Number.isInteger(value), `${where}: expected an integer, got ${JSON.stringify(value)}`);
      return;
    case 'boolean':
      assert.equal(typeof value, 'boolean', `${where}: expected a boolean`);
      return;
  }
  const object = schema.objects.get(type);
  assert.ok(object, `${where}: type ${type} is not documented`);
  checkObject(schema, object, value, where);
}

function checkObject(schema: Schema, fields: Fields, value: unknown, where: string): void {
  assert.ok(typeof value === 'object' && value !== null && !Array.isArray(value), `${where}: expected an object`);
  const keys = Object.keys(value);
  assert.deepEqual(keys, [...fields.keys()], `${where}: fields differ from the documented ones`);
  for (const [name, type] of fields) checkValue(schema, type, (value as Record<string, unknown>)[name], `${where}.${name}`);
}

export function checkStream(schema: Schema, stream: string, name: string): string[] {
  assert.ok(stream.endsWith('\n'), `${name}: the last line has no newline`);
  const lines = stream.slice(0, -1).split('\n');
  const seen: string[] = [];
  lines.forEach((line, i) => {
    const event = JSON.parse(line) as Record<string, unknown>;
    const where = `${name}:${i + 1}`;
    const kind = event.event;
    assert.ok(typeof kind === 'string', `${where}: no event name`);
    const fields = schema.events.get(kind);
    assert.ok(fields, `${where}: event ${kind} is not documented`);
    checkObject(schema, new Map([...schema.common, ...fields]), event, `${where} (${kind})`);
    assert.equal(event.v, 1, `${where}: schema version`);
    assert.equal(event.seq, i, `${where}: seq`);
    seen.push(kind);
  });
  assert.equal(seen[0], 'invocation_started', `${name}: first event`);
  assert.equal(seen.at(-1), 'invocation_finished', `${name}: last event`);
  return seen;
}

const schema = parseSchema(readFileSync(path.join(here, 'build-events.md'), 'utf8'));
const goldens = readdirSync(goldenDir).filter((f) => f.endsWith('.ndjson'));

describe('the documented schema', () => {
  test('documents the common fields, events and object types', () => {
    assert.deepEqual([...schema.common.keys()], ['v', 'seq', 'time_ms', 'event']);
    assert.ok(schema.events.has('invocation_started') && schema.events.has('invocation_finished'));
    assert.ok(schema.objects.has('blob') && schema.objects.has('counts') && schema.objects.has('sindri'));
  });

  test('rejects a stream with an undocumented field, a wrong type or a gap in seq', () => {
    const start =
      '{"v":1,"seq":0,"time_ms":0,"event":"invocation_started","command":"build","args":[],"cwd":null,"workspace":null,"start_unix_ms":0,"sindri":{"executable_sha256":null}}';
    const end = (seq: number, extra = '') =>
      `{"v":1,"seq":${seq},"time_ms":0,"event":"invocation_finished","exit_code":0,"error":null,"duration_ms":0,"actions":{"total":0,"cached":0,"executed":0,"failed":0,"skipped":0,"incompatible":0}${extra}}`;
    assert.deepEqual(checkStream(schema, `${start}\n${end(1)}\n`, 'ok'), ['invocation_started', 'invocation_finished']);
    assert.throws(() => checkStream(schema, `${start}\n${end(1, ',"extra":1')}\n`, 'extra'), /fields differ/);
    assert.throws(() => checkStream(schema, `${start}\n${end(2)}\n`, 'gap'), /seq/);
    assert.throws(() => checkStream(schema, `${start.replace('"command":"build"', '"command":"deploy"')}\n${end(1)}\n`, 'enum'), /not one of/);
    assert.throws(() => checkStream(schema, `${start}\n${end(1).replace('"exit_code":0', '"exit_code":"0"')}\n`, 'type'), /integer/);
  });
});

describe('golden streams', () => {
  test('there are golden streams', () => {
    assert.ok(goldens.length >= 3, `expected golden streams in ${goldenDir}`);
  });

  for (const file of goldens) {
    test(`${file} matches the documented schema`, () => {
      checkStream(schema, readFileSync(path.join(goldenDir, file), 'utf8'), file);
    });
  }

  test('together cover a cache miss, a cache hit, a failing action, a skipped action and a failing test', () => {
    const events = goldens.flatMap((f) =>
      readFileSync(path.join(goldenDir, f), 'utf8')
        .trimEnd()
        .split('\n')
        .map((l) => JSON.parse(l) as Record<string, unknown>),
    );
    const outcomes = new Set(events.filter((e) => e.event === 'action_finished').map((e) => e.outcome));
    for (const o of ['succeeded', 'cached', 'failed']) assert.ok(outcomes.has(o), `no ${o} action`);
    assert.ok(events.some((e) => e.event === 'action_skipped'));
    assert.ok(events.some((e) => e.event === 'test_result' && e.status === 'failed'));
  });

  test('together hold every documented event but sync_result, which needs a sync plugin', () => {
    const seen = new Set(
      goldens.flatMap((f) =>
        readFileSync(path.join(goldenDir, f), 'utf8')
          .trimEnd()
          .split('\n')
          .map((l) => (JSON.parse(l) as { event: string }).event),
      ),
    );
    const missing = [...schema.events.keys()].filter((e) => !seen.has(e));
    assert.deepEqual(missing, ['sync_result']);
  });
});
