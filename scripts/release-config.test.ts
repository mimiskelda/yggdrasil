import assert from 'node:assert/strict';
import { afterEach, describe, test } from 'node:test';
import { mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';

import {
  BOOTSTRAP_SHA,
  CARGO_MANIFEST,
  CONFIG_FILENAME,
  EXPLICIT_MARKER,
  NODE_MARKER,
  type Project,
  ReleaseConfigError,
  generateConfig,
} from './release-config-generator.ts';
import { main, readSnapshot } from './release-config.ts';

const roots: string[] = [];

afterEach(() => {
  for (const root of roots.splice(0)) rmSync(root, { recursive: true, force: true });
});

function fakeRoot(): string {
  const root = mkdtempSync(join(tmpdir(), 'release-config-'));
  roots.push(root);
  return root;
}

function write(root: string, relpath: string, content: unknown): void {
  const path = join(root, relpath);
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, typeof content === 'string' ? content : JSON.stringify(content));
}

function nodeProject(root: string, relpath: string, name: string): void {
  write(root, `${relpath}/${NODE_MARKER}`, { name });
}

function generate(build: (root: string) => void): { text: string; projects: Project[] } {
  const root = fakeRoot();
  build(root);
  return generateConfig(readSnapshot(root));
}

function throwsWith(run: () => unknown, message: string): void {
  assert.throws(run, (error: unknown) => error instanceof ReleaseConfigError && error.message.includes(message));
}

function packages(text: string): Record<string, Record<string, unknown>> {
  return (JSON.parse(text) as { packages: Record<string, Record<string, unknown>> }).packages;
}

function crate(root: string, name: string, releaseType: string, fields = ['version = "0.1.0"', 'publish = false'], dir = `libs/rust/${name}`): void {
  write(root, `${dir}/${EXPLICIT_MARKER}`, { 'release-type': releaseType, component: `rust-${name}` });
  write(root, `${dir}/${CARGO_MANIFEST}`, ['[package]', `name = "${name}"`, ...fields, ''].join('\n'));
}

function plugins(text: string): unknown {
  return (JSON.parse(text) as { plugins?: unknown }).plugins;
}

describe('generateConfig over a fake build root', () => {
  test('existing components cannot collide', () => {
    throwsWith(
      () =>
        generate((root) => {
          nodeProject(root, 'libs/ts/first', '@example/first');
          nodeProject(root, 'libs/ts/second', '@example/second');
          write(root, CONFIG_FILENAME, {
            packages: {
              'libs/ts/first': { component: 'same', 'release-type': 'node' },
              'libs/ts/second': { component: 'same', 'release-type': 'node' },
            },
          });
        }),
      'component collision',
    );
  });

  test('a project named build is registered', () => {
    const { text } = generate((root) => nodeProject(root, 'libs/ts/build', '@example/build'));
    assert.deepEqual(packages(text)['libs/ts/build'], { component: 'build', 'release-type': 'node' });
  });

  test('source directories need not be valid project paths', () => {
    const { text } = generate((root) => {
      nodeProject(root, 'apps/web', '@example/web');
      write(root, 'apps/web/src/[slug]/index.ts', 'export const x = 1;\n');
    });
    assert.equal(packages(text)['apps/web']?.['component'], 'web');
  });

  test('a nested marker inside an app project is registered', () => {
    const { text, projects } = generate((root) => {
      nodeProject(root, 'apps/web', '@example/web');
      nodeProject(root, 'apps/web/tools/helper', '@example/helper');
    });
    assert.deepEqual(Object.keys(packages(text)).toSorted(), ['apps/web', 'apps/web/tools/helper']);
    assert.equal(projects.length, 2);
  });

  test('app discovery does not follow directory symlinks', () => {
    const { text } = generate((root) => {
      nodeProject(root, 'apps/web', '@example/web');
      nodeProject(root, 'outside/helper', '@example/helper');
      symlinkSync(join(root, 'outside/helper'), join(root, 'apps/web/linked'), 'dir');
    });
    assert.deepEqual(Object.keys(packages(text)), ['apps/web']);
  });

  test('artifact and hidden directories inside an app are not projects', () => {
    const { text } = generate((root) => {
      nodeProject(root, 'apps/web', '@example/web');
      nodeProject(root, 'apps/web/node_modules/dep', 'dep');
      nodeProject(root, 'apps/web/dist/copy', '@example/copy');
      nodeProject(root, 'apps/web/.cache/copy', '@example/hidden');
    });
    assert.deepEqual(Object.keys(packages(text)), ['apps/web']);
  });

  test('an unmarked apps tree fails', () => {
    throwsWith(() => generate((root) => write(root, 'apps/web/src/index.ts', 'export const x = 1;\n')), 'no project found');
  });

  test('an apps tree with only skipped directories fails', () => {
    throwsWith(() => generate((root) => write(root, 'apps/web/dist/bundle.js', '// built\n')), 'no project found');
  });

  test('an unmarked libs name fails', () => {
    throwsWith(() => generate((root) => write(root, 'libs/ts/foo/src/index.ts', 'export const x = 1;\n')), 'no release marker');
  });

  test('a marker nested in a lib is not a project', () => {
    const { text, projects } = generate((root) => {
      nodeProject(root, 'libs/ts/result', '@example/result');
      nodeProject(root, 'libs/ts/result/tools/helper', '@example/helper');
    });
    assert.deepEqual(Object.keys(packages(text)), ['libs/ts/result']);
    assert.equal(projects.length, 1);
  });

  test('infra packages are discovered at exactly infra/<provider>/<name>', () => {
    const { text } = generate((root) => {
      nodeProject(root, 'infra/aws/kms-key', '@example/infra-aws-kms-key');
      nodeProject(root, 'infra/aws/kms-key/examples/basic', '@example/basic');
    });
    assert.deepEqual(packages(text), { 'infra/aws/kms-key': { component: 'infra-aws-kms-key', 'release-type': 'node' } });
  });

  test('an unmarked infra name fails', () => {
    throwsWith(() => generate((root) => write(root, 'infra/aws/vpc/index.ts', 'export const x = 1;\n')), 'exactly infra/<provider>/<name>');
  });

  test('both markers fail', () => {
    throwsWith(
      () =>
        generate((root) => {
          nodeProject(root, 'apps/web', '@example/web');
          write(root, `apps/web/${EXPLICIT_MARKER}`, { 'release-type': 'node', component: 'web' });
        }),
      'exactly one marker',
    );
  });

  test('an explicit marker registers its release-type and component', () => {
    const { text } = generate((root) => write(root, `apps/tool/${EXPLICIT_MARKER}`, { 'release-type': 'simple', component: 'tool' }));
    assert.deepEqual(packages(text)['apps/tool'], { component: 'tool', 'release-type': 'simple' });
  });

  test('a rust package adds the cargo-workspace plugin after the existing plugins', () => {
    const { text } = generate((root) => {
      crate(root, 'core', 'rust');
      write(root, CONFIG_FILENAME, { plugins: [{ type: 'node-workspace' }], packages: {} });
    });
    assert.deepEqual(packages(text)['libs/rust/core'], { component: 'rust-core', 'release-type': 'rust' });
    assert.deepEqual(plugins(text), [{ type: 'node-workspace' }, { type: 'cargo-workspace' }]);
  });

  test('a rust package outside libs/rust, nested in an application, is registered and checked', () => {
    const { text } = generate((root) => {
      nodeProject(root, 'apps/tool', '@example/tool');
      crate(root, 'tool-client', 'rust', undefined, 'apps/tool/client');
    });
    assert.deepEqual(packages(text)['apps/tool/client'], { component: 'rust-tool-client', 'release-type': 'rust' });
    assert.deepEqual(plugins(text), [{ type: 'cargo-workspace' }]);
    throwsWith(
      () =>
        generate((root) => {
          nodeProject(root, 'apps/tool', '@example/tool');
          crate(root, 'tool-client', 'rust', ['version = "0.1.0"'], 'apps/tool/client');
        }),
      "set 'publish = false'",
    );
  });

  test('an existing cargo-workspace plugin keeps its options and is not repeated', () => {
    const existing = [{ type: 'cargo-workspace', merge: false }];
    const { text } = generate((root) => {
      crate(root, 'core', 'rust');
      write(root, CONFIG_FILENAME, { plugins: existing, packages: {} });
    });
    assert.deepEqual(plugins(text), existing);
  });

  test('crates of another release-type add no plugin', () => {
    const { text } = generate((root) => crate(root, 'fixture', 'simple'));
    assert.equal(plugins(text), undefined);
  });

  test('a crate without publish = false fails, whatever its release-type', () => {
    throwsWith(() => generate((root) => crate(root, 'core', 'rust', ['version = "0.1.0"'])), "set 'publish = false'");
    throwsWith(() => generate((root) => crate(root, 'fixture', 'simple', ['version = "0.1.0"', 'publish = true'])), "set 'publish = false'");
    throwsWith(() => generate((root) => crate(root, 'fixture', 'simple', ['version = "0.1.0"', 'publish.workspace = true'])), "set 'publish = false'");
  });

  test('a rust package needs a literal version', () => {
    throwsWith(() => generate((root) => crate(root, 'core', 'rust', ['version.workspace = true', 'publish = false'])), "literal string 'version'");
    assert.doesNotThrow(() => generate((root) => crate(root, 'fixture', 'simple', ['version.workspace = true', 'publish = false'])));
  });

  test('a fixture directory is never a component', () => {
    const { text } = generate((root) => {
      nodeProject(root, 'apps/tool', '@example/tool');
      nodeProject(root, 'apps/tool/web-fixture', '@example/web-fixture');
      nodeProject(root, 'libs/ts/bun-fixture', '@example/bun-fixture');
      write(root, 'libs/go/greeting-fixture/greeting.go', 'package greeting\n');
      write(root, 'apps/cli-fixture/main.go', 'package main\n');
    });
    assert.deepEqual(Object.keys(packages(text)), ['apps/tool']);
  });

  test('a fixture with a release-please.json fails', () => {
    throwsWith(() => generate((root) => crate(root, 'library-fixture', 'simple')), 'libs/rust/library-fixture: a test fixture');
    throwsWith(
      () =>
        generate((root) => {
          nodeProject(root, 'apps/tool', '@example/tool');
          write(root, `apps/tool/testdata/cli-fixture/${EXPLICIT_MARKER}`, { 'release-type': 'simple', component: 'cli-fixture' });
        }),
      'apps/tool/testdata/cli-fixture: a test fixture',
    );
  });

  test('a registered fixture must be removed from the config by hand', () => {
    throwsWith(
      () =>
        generate((root) => {
          write(root, 'libs/go/quote-fixture/main.go', 'package main\n');
          write(root, CONFIG_FILENAME, { packages: { 'libs/go/quote-fixture': { component: 'go-quote-fixture', 'release-type': 'simple' } } });
        }),
      'no matching project root: libs/go/quote-fixture',
    );
  });

  test('a fixture crate still needs publish = false', () => {
    const fixtureCrate = (fields: string[]) => (root: string) =>
      write(root, `libs/rust/binary-fixture/${CARGO_MANIFEST}`, ['[package]', 'name = "binary-fixture"', ...fields, ''].join('\n'));
    throwsWith(() => generate(fixtureCrate(['version = "0.0.0"'])), "set 'publish = false'");
    assert.doesNotThrow(() => generate(fixtureCrate(['version.workspace = true', 'publish = false'])));
  });

  test('a rust package needs a crate manifest', () => {
    throwsWith(
      () => generate((root) => write(root, `libs/rust/core/${EXPLICIT_MARKER}`, { 'release-type': 'rust', component: 'core' })),
      `needs a ${CARGO_MANIFEST}`,
    );
  });

  test('a manifest below a project root is not checked', () => {
    assert.doesNotThrow(() =>
      generate((root) => {
        nodeProject(root, 'apps/tool', '@example/tool');
        write(root, `apps/tool/testdata/${CARGO_MANIFEST}`, '[package]\nname = "testdata"\n');
      }),
    );
  });

  test('malformed crate TOML fails', () => {
    throwsWith(
      () =>
        generate((root) => {
          crate(root, 'core', 'rust');
          write(root, `libs/rust/core/${CARGO_MANIFEST}`, '[package\n');
        }),
      'cannot parse TOML',
    );
  });

  test('an explicit marker with an unsupported key fails', () => {
    throwsWith(
      () => generate((root) => write(root, `apps/tool/${EXPLICIT_MARKER}`, { 'release-type': 'simple', component: 'tool', extra: 1 })),
      'unsupported key',
    );
  });

  test('an explicit marker missing a field fails', () => {
    throwsWith(() => generate((root) => write(root, `apps/tool/${EXPLICIT_MARKER}`, { 'release-type': 'simple' })), "'component' field");
  });

  test('an unsafe path segment fails', () => {
    throwsWith(() => generate((root) => nodeProject(root, 'apps/web app', '@example/web')), 'unsafe path component');
  });

  test('an unsafe component fails', () => {
    throwsWith(() => generate((root) => nodeProject(root, 'apps/web', '@example/web name')), 'not a safe release-please component');
  });

  test('a missing package name fails', () => {
    throwsWith(() => generate((root) => write(root, `apps/web/${NODE_MARKER}`, { version: '1.0.0' })), "'name' field");
  });

  test('malformed marker JSON fails', () => {
    throwsWith(() => generate((root) => write(root, `libs/ts/broken/${NODE_MARKER}`, '{')), 'libs/ts/broken/package.json: cannot read/parse JSON');
  });

  test('preserves top-level and per-package options', () => {
    const { text } = generate((root) => {
      nodeProject(root, 'apps/web', '@example/web');
      write(root, CONFIG_FILENAME, {
        plugins: ['node-workspace'],
        packages: { 'apps/web': { component: 'web', 'release-type': 'node', 'extra-files': ['README.md'], draft: true } },
      });
    });
    const data = JSON.parse(text) as Record<string, unknown>;
    assert.deepEqual(data['plugins'], ['node-workspace']);
    assert.deepEqual(packages(text)['apps/web'], { component: 'web', 'release-type': 'node', 'extra-files': ['README.md'], draft: true });
  });

  test('replaces a hand-edited bootstrap-sha with the generated one', () => {
    const build = (config: Record<string, unknown>) => (root: string) => {
      nodeProject(root, 'apps/web', '@example/web');
      write(root, CONFIG_FILENAME, config);
    };
    const edited = generate(build({ 'bootstrap-sha': 'edited-by-hand', plugins: ['node-workspace'], packages: {} })).text;
    const untouched = generate(build({ plugins: ['node-workspace'], packages: {} })).text;
    assert.equal(edited, untouched);
  });

  test('an existing component wins over the derived one', () => {
    const { text } = generate((root) => {
      nodeProject(root, 'apps/web', '@example/web');
      write(root, CONFIG_FILENAME, { packages: { 'apps/web': { component: 'legacy-web', 'release-type': 'node' } } });
    });
    assert.equal(packages(text)['apps/web']?.['component'], 'legacy-web');
  });

  test('a removed registration fails', () => {
    throwsWith(
      () =>
        generate((root) => {
          nodeProject(root, 'libs/ts/result', '@example/result');
          write(root, CONFIG_FILENAME, { packages: { 'libs/ts/gone': { component: 'gone', 'release-type': 'node' } } });
        }),
      'no matching project root',
    );
  });

  test('packages that are not an object fail', () => {
    throwsWith(
      () =>
        generate((root) => {
          nodeProject(root, 'apps/web', '@example/web');
          write(root, CONFIG_FILENAME, { packages: [] });
        }),
      "'packages' must be a JSON object",
    );
  });

  test('output is deterministic and sorted by path', () => {
    const build = (root: string): void => {
      nodeProject(root, 'apps/zed', '@example/zed');
      nodeProject(root, 'apps/alpha', '@example/alpha');
      nodeProject(root, 'libs/ts/mid', '@example/mid');
    };
    const first = generate(build).text;
    assert.equal(generate(build).text, first);
    assert.deepEqual(Object.keys(packages(first)), ['apps/alpha', 'apps/zed', 'libs/ts/mid']);
  });

  test('renders two-space JSON with a trailing newline', () => {
    const { text } = generate((root) => nodeProject(root, 'apps/web', '@example/web'));
    assert.equal(
      text,
      `{\n  "bootstrap-sha": "${BOOTSTRAP_SHA}",\n  "packages": {\n    "apps/web": {\n      "component": "web",\n      "release-type": "node"\n    }\n  }\n}\n`,
    );
  });

  test('no projects generates empty packages', () => {
    const { text, projects } = generate(() => {});
    assert.deepEqual(JSON.parse(text), { 'bootstrap-sha': BOOTSTRAP_SHA, packages: {} });
    assert.deepEqual(projects, []);
  });

  test('without an existing config, generates from discovery', () => {
    const { text } = generate((root) => {
      nodeProject(root, 'apps/web', '@example/web');
      nodeProject(root, 'libs/ts/result', '@example/result');
    });
    assert.deepEqual(Object.keys(packages(text)), ['apps/web', 'libs/ts/result']);
  });
});

describe('release-config CLI', () => {
  function quietly(run: (stderr: (text: string) => void) => number): { code: number; stderr: string } {
    let stderr = '';
    const code = run((text) => {
      stderr += text;
    });
    return { code, stderr };
  }

  test('writes the config, after which --check passes', () => {
    const root = fakeRoot();
    nodeProject(root, 'apps/web', '@example/web');
    assert.equal(quietly((err) => main(['--root', root], {}, err)).code, 0);
    assert.deepEqual(packages(readFileSync(join(root, CONFIG_FILENAME), 'utf8')), { 'apps/web': { component: 'web', 'release-type': 'node' } });
    assert.deepEqual(
      quietly((err) => main(['--check', '--root', root], {}, err)),
      { code: 0, stderr: '' },
    );
  });

  test('--check reports drift as a diff without writing', () => {
    const root = fakeRoot();
    nodeProject(root, 'apps/web', '@example/web');
    nodeProject(root, 'apps/zed', '@example/zed');
    const stale = `{\n  "bootstrap-sha": "${BOOTSTRAP_SHA}",\n  "packages": {\n    "apps/web": {\n      "component": "web",\n      "release-type": "node"\n    }\n  }\n}\n`;
    write(root, CONFIG_FILENAME, stale);

    const { code, stderr } = quietly((err) => main(['--check', '--root', root], {}, err));
    assert.equal(code, 1);
    assert.equal(
      stderr,
      [
        '--- a/release-please-config.json',
        '+++ b/release-please-config.json',
        '@@ -4,6 +4,10 @@',
        '     "apps/web": {',
        '       "component": "web",',
        '       "release-type": "node"',
        '+    },',
        '+    "apps/zed": {',
        '+      "component": "zed",',
        '+      "release-type": "node"',
        '     }',
        '   }',
        ' }',
        "release-config: release-please-config.json is out of date; run './sindri run //:release-config'.",
        '',
      ].join('\n'),
    );
    assert.equal(readFileSync(join(root, CONFIG_FILENAME), 'utf8'), stale);
  });

  test('defaults the root to SINDRI_WORKSPACE_ROOT', () => {
    const root = fakeRoot();
    nodeProject(root, 'libs/ts/result', '@example/result');
    assert.equal(quietly((err) => main([], { SINDRI_WORKSPACE_ROOT: root }, err)).code, 0);
    assert.deepEqual(Object.keys(packages(readFileSync(join(root, CONFIG_FILENAME), 'utf8'))), ['libs/ts/result']);
  });

  test('reports discovery errors and exits 1', () => {
    const root = fakeRoot();
    write(root, 'apps/web/src/index.ts', '');
    const { code, stderr } = quietly((err) => main(['--root', root], {}, err));
    assert.equal(code, 1);
    assert.ok(stderr.startsWith('release-config: apps/web: no project found'), stderr);
  });
});
