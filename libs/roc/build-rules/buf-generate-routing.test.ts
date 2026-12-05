import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import { ProtoScriptError, describePlan, isClean, planSync, routeGenerated } from './scripts/buf-generate-routing.ts';

const options = { scope: 'acme', protobufRange: '^2.17.0' };

describe('routeGenerated', () => {
  const staging = new Map([
    ['ts/acme/rpc/v1/rpc_pb.ts', "import { x } from '@bufbuild/protobuf';\n"],
    ['ts/acme/shop_cart/v1/cart_pb.ts', 'import { a } from "./item_pb.ts";\nimport { b } from "../../rpc/v1/rpc_pb.ts";\n'],
    ['ts/acme/shop_cart/v1/item_pb.ts', '// item\n'],
    ['ts/acme/shop_cart/v2/cart_pb.ts', 'import { c } from "../v1/item_pb.ts";\n'],
    ['lua/shop_cart_v1_client.lua', '-- v1 client\n'],
    ['lua/shop_cart_v2_client.lua', '-- v2 client\n'],
    ['lua/exec_rpc.lua', '-- runtime\n'],
  ]);
  const routed = routeGenerated(staging, options);

  test('puts each proto package in gen/ts/<name>-proto/v<N> with an index per version', () => {
    assert.equal(routed.get('gen/ts/shop-cart-proto/v1/item_pb.ts'), '// item\n');
    assert.ok(routed.get('gen/ts/shop-cart-proto/v1/index.ts')?.endsWith("export * from './cart_pb.ts';\nexport * from './item_pb.ts';\n"));
    assert.ok(routed.get('gen/ts/shop-cart-proto/v2/index.ts')?.endsWith("export * from './cart_pb.ts';\n"));
    assert.equal(routed.get('gen/ts/shop-cart-proto/v2/cart_pb.ts'), 'import { c } from "../v1/item_pb.ts";\n');
  });

  test('rewrites imports of other proto packages to their generated workspace packages', () => {
    assert.equal(routed.get('gen/ts/shop-cart-proto/v1/cart_pb.ts'), 'import { a } from "./item_pb.ts";\nimport { b } from "@acme/rpc-proto/v1";\n');
    const { name, private: isPrivate, exports, dependencies } = JSON.parse(routed.get('gen/ts/shop-cart-proto/package.json')!);
    assert.deepEqual(
      { name, private: isPrivate, exports, dependencies },
      {
        name: '@acme/shop-cart-proto',
        private: true,
        exports: { './v1': './v1/index.ts', './v2': './v2/index.ts' },
        dependencies: { '@bufbuild/protobuf': '^2.17.0', '@acme/rpc-proto': 'workspace:*' },
      },
    );
    const tsconfig = JSON.parse(routed.get('gen/ts/shop-cart-proto/tsconfig.json')!);
    assert.deepEqual(tsconfig.references, [{ path: '../rpc-proto' }]);
    assert.deepEqual(tsconfig.compilerOptions.paths, { '@acme/rpc-proto/*': ['../rpc-proto/dist/*/index.d.ts'] });
    assert.ok(routed.get('gen/ts/shop-cart-proto/BUILD.kdl')?.includes('glob "v1/*.ts" "v2/*.ts"'));
    assert.ok(routed.get('gen/ts/shop-cart-proto/BUILD.kdl')?.includes('deps "//gen/ts/rpc-proto:rpc-proto"'));
    assert.deepEqual(JSON.parse(routed.get('gen/ts/rpc-proto/package.json')!).dependencies, { '@bufbuild/protobuf': '^2.17.0' });
  });

  test('groups Lua clients per proto name and ships the shared runtime once', () => {
    assert.equal(routed.get('gen/lua/shop-cart-client/shop_cart_v2_client.lua'), '-- v2 client\n');
    const { name, private: isPrivate, exports } = JSON.parse(routed.get('gen/lua/shop-cart-client/package.json')!);
    assert.deepEqual(
      { name, private: isPrivate, exports },
      {
        name: '@acme/shop-cart-client',
        private: true,
        exports: { './shop_cart_v1_client.lua': './shop_cart_v1_client.lua', './shop_cart_v2_client.lua': './shop_cart_v2_client.lua' },
      },
    );
    assert.equal(routed.get('gen/lua/exec-rpc/exec_rpc.lua'), '-- runtime\n');
    assert.equal(JSON.parse(routed.get('gen/lua/exec-rpc/package.json')!).name, '@acme/exec-rpc-lua');
  });

  test('writes //gen:tree with one dep per generated package', () => {
    const tree = routed.get('gen/BUILD.kdl')!;
    assert.ok(tree.includes('ts_library "tree" {'));
    assert.ok(tree.includes('glob "**" {\n            exclude "*/*/dist/**" "**/*.tsbuildinfo"'));
    const deps = [...tree.matchAll(/"(\/\/gen\/[^"]+)"/g)].map((match) => match[1]);
    assert.deepEqual(deps, [
      '//gen/lua/exec-rpc:exec-rpc',
      '//gen/lua/shop-cart-client:shop-cart-client',
      '//gen/ts/rpc-proto:rpc-proto',
      '//gen/ts/shop-cart-proto:shop-cart-proto',
    ]);
    assert.equal(routeGenerated(new Map(), options).get('gen/BUILD.kdl')?.includes('\n    deps '), false);
  });

  test('rejects protos outside <org>/<name>/v<N>, other organizations and unknown files', () => {
    assert.throws(() => routeGenerated(new Map([['ts/acme/cart/cart_pb.ts', '']]), options), ProtoScriptError);
    assert.throws(() => routeGenerated(new Map([['ts/other/cart/v1/cart_pb.ts', '']]), options), /outside the acme organization/);
    assert.throws(() => routeGenerated(new Map([['lua/cart.lua', '']]), options), /_client\.lua/);
    assert.throws(() => routeGenerated(new Map([['docs/x.md', '']]), options), /unexpected/);
    assert.throws(() => routeGenerated(new Map([['lua/cart_v1_client.lua', '']]), options), /runtime/);
  });
});

describe('routeGenerated with vendored protos', () => {
  const vendored = new Map([
    ['build/bazel/remote/execution/v2/remote_execution.proto', 'remote-apis'],
    ['build/bazel/semver/semver.proto', 'remote-apis'],
    ['google/rpc/status.proto', 'googleapis'],
  ]);
  const staging = new Map([
    [
      'ts/build/bazel/remote/execution/v2/remote_execution_pb.ts',
      'import { a } from "../../../semver/semver_pb.ts";\nimport { b } from "../../../../../google/rpc/status_pb.ts";\nimport { c } from "@bufbuild/protobuf/wkt";\n',
    ],
    ['ts/build/bazel/semver/semver_pb.ts', '// semver\n'],
    ['ts/google/rpc/status_pb.ts', '// status\n'],
    ['ts/acme/cache/v1/cache_pb.ts', 'import { d } from "../../../google/rpc/status_pb.ts";\n'],
  ]);
  const routed = routeGenerated(staging, { ...options, vendored });

  test('keeps each upstream tree in gen/ts/<upstream>-proto with an index per directory', () => {
    assert.equal(routed.get('gen/ts/googleapis-proto/google/rpc/status_pb.ts'), '// status\n');
    assert.ok(routed.get('gen/ts/remote-apis-proto/build/bazel/semver/index.ts')?.endsWith("export * from './semver_pb.ts';\n"));
    const { name, exports } = JSON.parse(routed.get('gen/ts/remote-apis-proto/package.json')!);
    assert.deepEqual(
      { name, exports },
      {
        name: '@acme/remote-apis-proto',
        exports: {
          './build/bazel/remote/execution/v2': './build/bazel/remote/execution/v2/index.ts',
          './build/bazel/semver': './build/bazel/semver/index.ts',
        },
      },
    );
  });

  test('imports across upstreams and from own packages go through the generated packages', () => {
    assert.equal(
      routed.get('gen/ts/remote-apis-proto/build/bazel/remote/execution/v2/remote_execution_pb.ts'),
      'import { a } from "../../../semver/semver_pb.ts";\nimport { b } from "@acme/googleapis-proto/google/rpc";\nimport { c } from "@bufbuild/protobuf/wkt";\n',
    );
    assert.equal(routed.get('gen/ts/cache-proto/v1/cache_pb.ts'), 'import { d } from "@acme/googleapis-proto/google/rpc";\n');
    assert.deepEqual(JSON.parse(routed.get('gen/ts/remote-apis-proto/tsconfig.json')!).references, [{ path: '../googleapis-proto' }]);
    assert.deepEqual(JSON.parse(routed.get('gen/ts/cache-proto/package.json')!).dependencies, {
      '@bufbuild/protobuf': '^2.17.0',
      '@acme/googleapis-proto': 'workspace:*',
    });
  });

  test('rejects unvendored third-party protos and an upstream that shadows an own package', () => {
    assert.throws(() => routeGenerated(new Map([['ts/google/api/http_pb.ts', '']]), { ...options, vendored }), ProtoScriptError);
    assert.throws(
      () => routeGenerated(new Map([['ts/google/rpc/status_pb.ts', 'import { x } from "../api/http_pb.ts";\n']]), { ...options, vendored }),
      /cannot route import/,
    );
    const shadowing = new Map([['google/rpc/status.proto', 'rpc']]);
    assert.throws(
      () =>
        routeGenerated(
          new Map([
            ['ts/acme/rpc/v1/rpc_pb.ts', ''],
            ['ts/google/rpc/status_pb.ts', ''],
          ]),
          { ...options, vendored: shadowing },
        ),
      /would both generate/,
    );
  });
});

describe('planSync', () => {
  test('writes new and changed files and removes stale ones under gen/ only', () => {
    const generated = new Map([
      ['gen/ts/a/a.ts', 'A2'],
      ['gen/ts/a/b.ts', 'B'],
      ['gen/lua/c/c.lua', 'C'],
    ]);
    const committed = new Map([
      ['gen/ts/a/a.ts', 'A1'],
      ['gen/ts/a/b.ts', 'B'],
      ['gen/ts/old/old.ts', 'OLD'],
      ['libs/keep.ts', 'KEEP'],
    ]);
    const plan = planSync(generated, committed);
    assert.deepEqual(
      [...plan.write],
      [
        ['gen/lua/c/c.lua', 'C'],
        ['gen/ts/a/a.ts', 'A2'],
      ],
    );
    assert.deepEqual(plan.remove, ['gen/ts/old/old.ts']);
    assert.deepEqual(describePlan(plan, committed), ['+ gen/lua/c/c.lua', '~ gen/ts/a/a.ts', '- gen/ts/old/old.ts']);
    assert.equal(isClean(plan), false);
  });

  test('is clean when the committed tree matches, and ignores look-alike directories', () => {
    const tree = new Map([['gen/ts/a/a.ts', 'A']]);
    assert.equal(isClean(planSync(tree, new Map([...tree, ['generated/x', 'X']]))), true);
  });

  test('leaves build output and installs alone', () => {
    const tree = new Map([['gen/ts/a/v1/a.ts', 'A']]);
    const committed = new Map([
      ...tree,
      ['gen/BUILD.kdl', 'ts_library "tree" {}'],
      ['gen/ts/a/dist/v1/a.d.ts', 'D'],
      ['gen/ts/a/node_modules/x/index.js', 'X'],
      ['gen/ts/a/tsconfig.tsbuildinfo', '{}'],
      ['gen/ts/a/v1/dist/stale.ts', 'S'],
    ]);
    assert.deepEqual(planSync(tree, committed).remove, ['gen/BUILD.kdl', 'gen/ts/a/v1/dist/stale.ts']);
  });

  test('refuses generated files outside gen/', () => {
    assert.throws(() => planSync(new Map([['src/x.ts', 'X']]), new Map()), /outside gen/);
  });
});
