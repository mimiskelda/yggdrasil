import assert from 'node:assert/strict';
import { describe, test } from 'node:test';
import { generateFixture, layerSizes, pluginLabel, prng } from './fixture.ts';

describe('generateFixture', () => {
  test('the same seed and size give the same workspace', () => {
    const a = generateFixture({ seed: 7, targets: 400 });
    const b = generateFixture({ seed: 7, targets: 400 });
    assert.deepEqual([...a.files], [...b.files]);
    assert.equal(a.editPath, b.editPath);
    assert.deepEqual(a.stats, b.stats);
  });

  test('a different seed gives a different dependency graph', () => {
    const builds = (seed: number) => [...generateFixture({ seed, targets: 400 }).files].filter(([p]) => p.endsWith('BUILD.kdl'));
    assert.notDeepEqual(builds(1), builds(2));
  });

  test('size sets the number of targets, two per package, plus the label plugin', () => {
    const f = generateFixture({ seed: 1, targets: 3000 });
    const buildFiles = [...f.files.keys()].filter((p) => p.endsWith('/BUILD.kdl'));
    assert.equal(f.stats.targets, 3001);
    assert.equal(buildFiles.length, 1501);
    const declared = [...f.files.values()].join('').match(/^(ts_library|genrule) "/gm) ?? [];
    assert.equal(declared.length, 3001);
  });

  test('WORKSPACE.kdl declares a label plugin whose module target exists and needs a fixture action', () => {
    const f = generateFixture({ seed: 1, targets: 100 });
    const label = /^plugin "bench" wasm="([^"]*)"$/m.exec(f.files.get('WORKSPACE.kdl')!)?.[1];
    assert.equal(label, pluginLabel);
    const [pkg, name] = label!.slice(2).split(':');
    const build = f.files.get(`${pkg}/BUILD.kdl`)!;
    assert.match(build, new RegExp(`^genrule "${name}" \\{`, 'm'));
    assert.match(build, /outs "plugin\.wasm"/);
    const dep = /deps "\/\/([^:]*):gen"/.exec(build)?.[1];
    assert.equal(f.files.has(`${dep}/BUILD.kdl`), true);
  });

  test('every dependency points at an existing package of a lower layer', () => {
    const f = generateFixture({ seed: 3, targets: 600 });
    for (const [path, contents] of f.files) {
      const m = path.match(/^l(\d+)\/p\d+\/BUILD\.kdl$/);
      if (!m) continue;
      for (const [, dep] of contents.matchAll(/"\/\/(l\d+\/p\d+):lib"/g)) {
        assert.equal(f.files.has(`${dep}/BUILD.kdl`), true);
        assert.ok(Number(dep!.match(/^l(\d+)/)![1]) < Number(m[1]));
      }
    }
  });

  test('the graph has hubs and wide targets', () => {
    const { stats } = generateFixture({ seed: 1, targets: 3000 });
    assert.ok(stats.maxFanIn > 20);
    assert.ok(stats.maxFanOut > 4);
    assert.ok(stats.edges > stats.packages);
  });

  test('WORKSPACE.kdl names a rules directory inside the workspace and the edit path is a source', () => {
    const f = generateFixture({ seed: 1, targets: 100 });
    const rulesDir = /^rules_dir "([^"]*)"$/m.exec(f.files.get('WORKSPACE.kdl')!)?.[1];
    assert.ok(rulesDir !== undefined && !rulesDir.startsWith('/') && !rulesDir.startsWith('..'), `rules_dir ${rulesDir}`);
    assert.equal(
      [...f.files.keys()].some((p) => p === rulesDir || p.startsWith(`${rulesDir}/`)),
      false,
    );
    assert.equal(f.files.has(f.editPath), true);
  });

  test('other packages depend on the edited package, so an edit affects more than its own targets', () => {
    const f = generateFixture({ seed: 1, targets: 3000 });
    const pkg = f.editPath.replace(/\/src\.txt$/, '');
    const dependants = [...f.files].filter(([path, contents]) => path.endsWith('/BUILD.kdl') && contents.includes(`"//${pkg}:lib"`));
    assert.ok(dependants.length > 1);
  });
});

describe('layerSizes', () => {
  test('distributes every package, growing towards the top', () => {
    const sizes = layerSizes(1500, 8);
    assert.equal(
      sizes.reduce((a, b) => a + b, 0),
      1500,
    );
    assert.ok(sizes[0]! < sizes[7]!);
  });

  test('never leaves a layer empty', () => {
    assert.deepEqual(layerSizes(3, 8), [1, 1, 1]);
    assert.equal(
      layerSizes(9, 8).every((s) => s >= 1),
      true,
    );
  });
});

test('prng is a pure function of its seed', () => {
  const take = (seed: number) => Array.from({ length: 5 }, prng(seed));
  assert.deepEqual(take(42), take(42));
  assert.notDeepEqual(take(42), take(43));
});
