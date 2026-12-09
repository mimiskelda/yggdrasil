import assert from 'node:assert/strict';
import { describe, test } from 'node:test';
import { join } from 'node:path';

import { checkRepository, comparePins, compareWasmtime, parseWorkspaceKdl } from './toolchain-pins.ts';

const SHA_A = 'a'.repeat(64);
const SHA_B = 'b'.repeat(64);
const SHA_C = 'c'.repeat(64);

function miseToml({ bun = '1.0.0', zig = '0.17.1', buf = '1.0.0', rust = '1.100.0', opentofu = '1.13.11', go = '1.27.5', armSha = SHA_A } = {}): string {
  return `[tools]
zig = "${zig}"
buf = "${buf}"
opentofu = "${opentofu}"
go = "${go}"
rust = { version = "${rust}", components = "rustfmt,clippy", targets = "x86_64-unknown-linux-gnu" }

# comment
[tools."http:bun"]
version = "${bun}"
bin_path = "package/bin"

[tools."http:bun".platforms]
macos-arm64 = { url = "https://example.invalid/bun-darwin-aarch64.tgz", checksum = "sha256:${armSha}" }
linux-x64 = { url = "https://example.invalid/bun-linux-x64.tgz", checksum = "sha256:${SHA_B}" }

[tools."http:extra"]
version = "2.16.3"

[tools."http:extra".platforms]
linux-x64 = { url = "https://example.invalid/spacetime-linux-x64.tar.gz", checksum = "sha256:${SHA_C}" }
`;
}

function workspaceKdl({
  bun = '1.0.0',
  zig = '0.17.1',
  buf = '1.0.0',
  rust = '1.100.0',
  opentofu = '1.13.11',
  go = '1.27.5',
  linuxUrl = 'https://example.invalid/bun-linux-x64.tgz',
} = {}): string {
  return `workspace "w"
// toolchain "bun" version="ignored"
toolchain "bun" version="${bun}" strip_components=1 {
    path "bin"
    platform os="macos" arch="aarch64" url="https://example.invalid/bun-darwin-aarch64.tgz" sha256="${SHA_A}"
    platform os="linux" arch="x86_64" url="${linuxUrl}" sha256="${SHA_B}"
}
toolchain "zig" version="${zig}" strip_components=1 {
    platform os="linux" arch="x86_64" url="https://example.invalid/zig.tar.xz" sha256="${SHA_C}"
}
toolchain "rust" version="${rust}" strip_components=2 {
    path "bin"
    platform os="linux" arch="x86_64" {
        archive url="https://example.invalid/rustc.tar.xz" sha256="${SHA_A}" {
            exclude "manifest.in"
        }
        archive url="https://example.invalid/cargo.tar.xz" sha256="${SHA_B}" { exclude "manifest.in"; }
    }
    platform os="macos" arch="aarch64" {
        archive url="https://example.invalid/rustc-mac.tar.xz" sha256="${SHA_C}"
    }
}
toolchain "buf" version="${buf}" strip_components=1 {
    platform os="linux" arch="x86_64" url="https://example.invalid/buf.tar.gz" sha256="${SHA_C}"
}
toolchain "opentofu" version="${opentofu}" {
    platform os="linux" arch="x86_64" url="https://example.invalid/tofu.tar.gz" sha256="${SHA_A}"
}
toolchain "go" version="${go}" strip_components=1 {
    path "bin"
    platform os="linux" arch="x86_64" url="https://example.invalid/go.tar.gz" sha256="${SHA_B}"
}
`;
}

describe('comparePins', () => {
  test('accepts matching pins', () => {
    assert.deepEqual(comparePins(miseToml(), workspaceKdl()), []);
  });

  test('reports version drift for each toolchain', () => {
    const problems = comparePins(miseToml({ bun: '1.0.1', zig: '0.18.0', rust: '1.101.0' }), workspaceKdl({ buf: '1.1.0', opentofu: '1.14.0', go: '1.28.0' }));
    assert.equal(problems.length, 6);
    assert.match(problems[0]!, /^bun: version 1\.0\.1 in mise\.toml, 1\.0\.0 in WORKSPACE\.kdl$/);
    assert.match(problems[1]!, /^zig: /);
    assert.match(problems[2]!, /^buf: version 1\.0\.0 in mise\.toml, 1\.1\.0 in WORKSPACE\.kdl$/);
    assert.match(problems[3]!, /^rust: version 1\.101\.0 in mise\.toml, 1\.100\.0 in WORKSPACE\.kdl$/);
    assert.match(problems[4]!, /^opentofu: version 1\.13\.11 in mise\.toml, 1\.14\.0 in WORKSPACE\.kdl$/);
    assert.match(problems[5]!, /^go: version 1\.27\.5 in mise\.toml, 1\.28\.0 in WORKSPACE\.kdl$/);
  });

  test('reads a mise inline-table version and a multi-archive WORKSPACE.kdl toolchain', () => {
    assert.deepEqual(comparePins(miseToml({ rust: '1.101.0' }), workspaceKdl()), ['rust: version 1.101.0 in mise.toml, 1.100.0 in WORKSPACE.kdl']);
    assert.deepEqual(comparePins(miseToml(), workspaceKdl({ buf: '1.1.0' })), ['buf: version 1.0.0 in mise.toml, 1.1.0 in WORKSPACE.kdl']);
    const platforms = parseWorkspaceKdl(workspaceKdl()).get('rust')?.platforms;
    assert.deepEqual([...(platforms?.keys() ?? [])], ['linux/x86_64', 'macos/aarch64']);
  });

  test('reports Bun sha256 and url drift per platform', () => {
    const problems = comparePins(miseToml({ armSha: SHA_C }), workspaceKdl({ linuxUrl: 'https://example.invalid/other.tgz' }));
    assert.deepEqual(problems, [
      `bun linux/x86_64: url https://example.invalid/bun-linux-x64.tgz in mise.toml, https://example.invalid/other.tgz in WORKSPACE.kdl`,
      `bun macos/aarch64: sha256 ${SHA_C} in mise.toml, ${SHA_A} in WORKSPACE.kdl`,
    ]);
  });

  test('reports a Bun platform pinned in only one file', () => {
    const extra = miseToml().replace(
      '\n\n[tools."http:extra"]',
      `\nlinux-arm64 = { url = "https://example.invalid/arm.tgz", checksum = "sha256:${SHA_C}" }\n\n[tools."http:extra"]`,
    );
    assert.deepEqual(comparePins(extra, workspaceKdl()), ['bun linux/aarch64: only in mise.toml']);
  });

  test('reports a toolchain missing from WORKSPACE.kdl', () => {
    const withoutOpentofu = workspaceKdl().replace(/toolchain "opentofu"[\s\S]*?\n}\n/, '');
    assert.deepEqual(comparePins(miseToml(), withoutOpentofu), ['opentofu: no toolchain "opentofu" in WORKSPACE.kdl']);
  });
});

describe('compareWasmtime', () => {
  const kdl = (version: string, release: string) => `toolchain "wasmtime" version="${version}" strip_components=1 {
    platform os="macos" arch="aarch64" url="https://example.invalid/download/v${release}/wasmtime-v${release}-aarch64-macos-c-api.tar.xz" sha256="${SHA_A}"
    platform os="linux" arch="x86_64" url="https://example.invalid/download/v50.0.2/wasmtime-v50.0.2-x86_64-linux-c-api.tar.xz" sha256="${SHA_B}"
    platform os="linux" arch="aarch64" url="https://example.invalid/download/v50.0.2/wasmtime-v${release}-aarch64-linux-c-api.tar.xz" sha256="${SHA_C}"
}
`;

  test('accepts a toolchain matching the version file', () => {
    assert.deepEqual(compareWasmtime('50.0.2\n', kdl('50.0.2', '50.0.2')), []);
  });

  test('reports a version or a platform URL of another release', () => {
    assert.deepEqual(compareWasmtime('50.0.2', kdl('51.0.0', '51.0.0')), [
      'wasmtime: version 50.0.2 in apps/sindri/wasmtime.version, 51.0.0 in WORKSPACE.kdl',
      'wasmtime linux/aarch64: url https://example.invalid/download/v50.0.2/wasmtime-v51.0.0-aarch64-linux-c-api.tar.xz is not release v50.0.2',
      'wasmtime macos/aarch64: url https://example.invalid/download/v51.0.0/wasmtime-v51.0.0-aarch64-macos-c-api.tar.xz is not release v50.0.2',
    ]);
  });

  test('reports a missing toolchain', () => {
    assert.deepEqual(compareWasmtime('50.0.2', workspaceKdl()), ['wasmtime: no toolchain "wasmtime" in WORKSPACE.kdl']);
  });
});

test('mise.toml and WORKSPACE.kdl pin the same toolchains', () => {
  assert.deepEqual(checkRepository(join(import.meta.dirname, '..')), []);
});
