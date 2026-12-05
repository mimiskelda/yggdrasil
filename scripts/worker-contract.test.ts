import assert from 'node:assert/strict';
import { describe, test } from 'node:test';
import { join } from 'node:path';

import { checkRepository, checkWorkerContract, parseExecutionPlatforms, readmeVersions } from './worker-contract.ts';

function workspace(x86 = '1', arm: string | null = '1', extra = ''): string {
  const armLine = arm === null ? '' : `\n        property "sindri-worker-contract" "${arm}"`;
  return `toolchain "bun" {
    version "1.0.0"
}
// execution { platform os="ignored" { } }
execution {
    platform os="linux" arch="x86_64" {
        property "OSFamily" "linux"
        property "sindri-worker-contract" "${x86}"
    }
    platform os="linux" arch="aarch64" {
        property "OSFamily" "linux"${armLine}
    }${extra}
}
package_store "npm" {
    platform os="linux" arch="x86_64" {
        property "sindri-worker-contract" "9"
    }
}
`;
}

function readme(...versions: string[]): string {
  return `### Worker contract

**\`sindri-worker-contract\`.** Prose.

| Value | Host tools |
|:--|:--|
${versions.map((v) => `| \`${v}\` | tools |`).join('\n')}

| \`99\` | another table |
`;
}

function nativelink(mode = 'exact', values = ['1']) {
  return {
    schedulers: [{ simple: { supported_platform_properties: { ISA: 'exact', 'sindri-worker-contract': mode } } }],
    workers: [{ local: { platform_properties: { 'sindri-worker-contract': { values } } } }],
  };
}

describe('parseExecutionPlatforms', () => {
  test('reads the properties of each platform in the execution block only', () => {
    const platforms = parseExecutionPlatforms(workspace('1', '2'));
    assert.deepEqual(
      platforms.map((p) => [p.label, Object.fromEntries(p.properties)]),
      [
        ['os="linux" arch="x86_64"', { OSFamily: 'linux', 'sindri-worker-contract': '1' }],
        ['os="linux" arch="aarch64"', { OSFamily: 'linux', 'sindri-worker-contract': '2' }],
      ],
    );
  });
});

describe('readmeVersions', () => {
  test('lists the first table after the property heading', () => {
    assert.deepEqual(readmeVersions(readme('1', '2')), ['1', '2']);
  });
  test('reads a version written without backticks', () => {
    assert.deepEqual(readmeVersions(`${readme('1').split('\n\n| `99`')[0]}\n| 2 | new contract |\n`), ['1', '2']);
  });
  test('is empty without the heading', () => {
    assert.deepEqual(readmeVersions('| `1` | tools |'), []);
  });
});

describe('checkWorkerContract', () => {
  test('accepts one value everywhere that is the README current version', () => {
    assert.deepEqual(checkWorkerContract(workspace('2', '2'), readme('1', '2'), nativelink('exact', ['2'])), []);
  });

  test('names a platform without the property', () => {
    assert.deepEqual(checkWorkerContract(workspace('1', null), readme('1'), nativelink()), [
      'WORKSPACE.kdl: execution platform os="linux" arch="aarch64" does not set sindri-worker-contract',
    ]);
  });

  test('names a platform declared without properties', () => {
    assert.deepEqual(checkWorkerContract(workspace('1', '1', '\n    platform os="linux" arch="riscv64"'), readme('1'), nativelink()), [
      'WORKSPACE.kdl: execution platform os="linux" arch="riscv64" does not set sindri-worker-contract',
    ]);
  });

  test('rejects platforms that disagree', () => {
    const errors = checkWorkerContract(workspace('1', '2'), readme('1', '2'), nativelink('exact', ['2']));
    assert.ok(errors.includes('WORKSPACE.kdl: execution platforms set sindri-worker-contract to different values: 1, 2'));
    assert.ok(errors.includes('WORKSPACE.kdl sets sindri-worker-contract "1", but the README\'s current version is "2"'));
  });

  test('rejects a bump the README does not document', () => {
    assert.deepEqual(checkWorkerContract(workspace('2', '2'), readme('1'), nativelink('exact', ['1'])), [
      'WORKSPACE.kdl sets sindri-worker-contract "2", but the README\'s current version is "1"',
    ]);
  });

  test('requires README versions to count up from 1', () => {
    assert.deepEqual(checkWorkerContract(workspace('3', '3'), readme('1', '3'), nativelink('exact', ['3'])), [
      'apps/sindri/README.md: sindri-worker-contract version 3 is listed where 2 is expected',
    ]);
  });

  test('requires the dev cluster to match it exact and its worker to advertise the current version', () => {
    assert.deepEqual(checkWorkerContract(workspace('2', '2'), readme('1', '2'), nativelink('priority', ['1'])), [
      'apps/sindri/nativelink-config.json: scheduler 0 must match sindri-worker-contract "exact"',
      'apps/sindri/nativelink-config.json: worker 0 does not advertise sindri-worker-contract "2"',
    ]);
  });
});

test('the repository sends one documented worker-contract version that the dev cluster accepts', () => {
  assert.deepEqual(checkRepository(join(import.meta.dirname, '..')), []);
});
