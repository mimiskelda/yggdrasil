import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import { ProtoScriptError, describePlan, isClean, parseTree, planSync, routeGenerated } from './scripts/buf-generate-routing.ts';

const options = { scope: 'acme', protobufRange: '^2.17.0', header: 'Generated from proto/. DO NOT EDIT.', genRoot: 'gen' };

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
    const plan = planSync(generated, committed, 'gen');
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
    assert.equal(isClean(planSync(tree, new Map([...tree, ['generated/x', 'X']]), 'gen')), true);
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
    assert.deepEqual(planSync(tree, committed, 'gen').remove, ['gen/BUILD.kdl', 'gen/ts/a/v1/dist/stale.ts']);
  });

  test('refuses generated files outside gen/', () => {
    assert.throws(() => planSync(new Map([['src/x.ts', 'X']]), new Map(), 'gen'), /outside gen/);
  });
});

describe('a consumer-supplied header and gen root', () => {
  const header = 'Made by //schemas:regen. Hands off.';
  const staging = new Map([
    ['ts/acme/rpc/v1/rpc_pb.ts', '// rpc\n'],
    ['ts/acme/shop/v1/shop_pb.ts', 'import { b } from "../../rpc/v1/rpc_pb.ts";\n'],
    ['lua/shop_v1_client.lua', '-- client\n'],
    ['lua/exec_rpc.lua', '-- runtime\n'],
  ]);
  const routed = routeGenerated(staging, { ...options, header, genRoot: 'out/gen' });

  test('starts every generated index, package description and BUILD.kdl with the header', () => {
    assert.ok(routed.get('out/gen/ts/shop-proto/v1/index.ts')?.startsWith(`// ${header}\n`));
    assert.equal(JSON.parse(routed.get('out/gen/ts/shop-proto/package.json')!).description, header);
    assert.equal(JSON.parse(routed.get('out/gen/lua/shop-client/package.json')!).description, header);
    for (const build of ['out/gen/ts/shop-proto/BUILD.kdl', 'out/gen/lua/exec-rpc/BUILD.kdl', 'out/gen/BUILD.kdl']) {
      assert.equal(routed.get(build)?.split('\n')[0], `// ${header}`);
    }
    assert.equal(
      [...routed.values()].some((text) => text.includes('//proto:generate')),
      false,
    );
  });

  test('routes every file under a multi-segment gen root and labels packages there', () => {
    assert.deepEqual(
      [...routed.keys()].filter((path) => !path.startsWith('out/gen/')),
      [],
    );
    assert.equal(routed.get('out/gen/lua/shop-client/shop_v1_client.lua'), '-- client\n');
    assert.ok(routed.get('out/gen/ts/shop-proto/BUILD.kdl')?.includes('deps "//out/gen/ts/rpc-proto:rpc-proto"'));
    const deps = [...routed.get('out/gen/BUILD.kdl')!.matchAll(/"(\/\/[^"]+)"/g)].map((match) => match[1]);
    assert.deepEqual(deps, [
      '//out/gen/lua/exec-rpc:exec-rpc',
      '//out/gen/lua/shop-client:shop-client',
      '//out/gen/ts/rpc-proto:rpc-proto',
      '//out/gen/ts/shop-proto:shop-proto',
    ]);
    assert.ok(routed.get('out/gen/BUILD.kdl')?.includes('under out/gen/'));
  });

  test('plans writes and removals under that gen root only', () => {
    const committed = new Map([
      ['out/gen/ts/old/v1/old.ts', 'OLD'],
      ['out/gen/ts/shop-proto/dist/v1/index.d.ts', 'D'],
      ['out/gen/ts/shop-proto/node_modules/x/index.js', 'X'],
      ['gen/ts/other/v1/other.ts', 'KEEP'],
      ['out/generated/x.ts', 'KEEP'],
    ]);
    const plan = planSync(routed, committed, 'out/gen');
    assert.equal(plan.write.size, routed.size);
    assert.deepEqual(plan.remove, ['out/gen/ts/old/v1/old.ts']);
    assert.throws(() => planSync(new Map([['gen/ts/a/a.ts', 'A']]), new Map(), 'out/gen'), /gen\/ts\/a\/a\.ts lies outside out\/gen\//);
  });
});

describe('declared trees', () => {
  const trees = [parseTree('zig/proto=zig_library'), parseTree('docs/api=filegroup')];
  const staging = new Map([
    ['zig/proto/acme/shop/v1.pb.zig', 'const validate = @import("../../buf/validate.pb.zig");\n'],
    ['zig/proto/buf/validate.pb.zig', '// validate\n'],
    ['zig/proto/build.zig.zon', '.{}\n'],
    ['docs/api/index.md', '# API\n'],
    ['ts/acme/shop/v1/shop_pb.ts', '// shop\n'],
  ]);
  const routed = routeGenerated(staging, { ...options, trees });

  test('keeps a plugin output tree as one package whose BUILD.kdl names its files, beside the TypeScript packages', () => {
    assert.equal(routed.get('gen/zig/proto/acme/shop/v1.pb.zig'), staging.get('zig/proto/acme/shop/v1.pb.zig'));
    assert.equal(
      routed.get('gen/zig/proto/BUILD.kdl'),
      `// ${options.header}\nzig_library "proto" {\n    srcs "acme/shop/v1.pb.zig" \\\n        "buf/validate.pb.zig" \\\n        "build.zig.zon"\n}\n`,
    );
    assert.equal(routed.get('gen/docs/api/BUILD.kdl'), `// ${options.header}\nfilegroup "api" {\n    srcs "index.md"\n}\n`);
    assert.equal(routed.get('gen/ts/shop-proto/v1/shop_pb.ts'), '// shop\n');
    const deps = [...routed.get('gen/BUILD.kdl')!.matchAll(/"(\/\/gen\/[^"]+)"/g)].map((match) => match[1]);
    assert.deepEqual(deps, ['//gen/docs/api:api', '//gen/ts/shop-proto:shop-proto', '//gen/zig/proto:proto']);
    assert.deepEqual(planSync(routed, new Map([...routed, ['gen/zig/proto/stray.zig', '']]), 'gen').remove, ['gen/zig/proto/stray.zig']);
  });

  test('rejects output it cannot keep whole, and declarations that match no output', () => {
    const route = (files: [string, string][], specs: string[]): unknown => routeGenerated(new Map(files), { ...options, trees: specs.map(parseTree) });
    assert.throws(() => route([['zig/other/a.zig', '']], ['zig/proto=zig_library']), /zig\/other\/a\.zig: unexpected generated file/);
    assert.throws(() => route([['ts/acme/shop/v1/shop_pb.ts', '']], ['zig/proto=zig_library']), /zig\/proto: buf generate wrote no files there/);
    assert.throws(() => route([['zig/proto/sub/BUILD.kdl', '']], ['zig/proto=zig_library']), /a tree is one package/);
    assert.throws(() => route([['zig/proto/dist/a.zig', '']], ['zig/proto=zig_library']), /gen\/zig\/proto\/dist\/a\.zig: the generator leaves dist\//);
    assert.throws(
      () =>
        route(
          [
            ['ts/shop-proto/package.json', '{}'],
            ['ts/acme/shop/v1/shop_pb.ts', ''],
          ],
          ['ts/shop-proto=filegroup'],
        ),
      /gen\/ts\/shop-proto\/(BUILD\.kdl|package\.json): generated twice/,
    );
    assert.throws(() => route([['zig/proto/a.zig', '']], ['zig/proto=zig_library', 'zig/proto=filegroup']), /declared as a tree twice/);
    for (const spec of [
      'zig',
      'zig/proto',
      'zig/a/b=filegroup',
      '../x=filegroup',
      'zig/proto=Zig Library',
      '=filegroup',
      'go/*=filegroup',
      '*/*',
      'go/*-proto',
      'go/**',
    ]) {
      assert.throws(() => parseTree(spec), /a tree is <lang>\/<dir>=<rule>, such as zig\/proto=zig_library, or <lang>\/\*/, spec);
    }
  });
});

describe('pattern trees', () => {
  const trees = [parseTree('go/*'), parseTree('go/shared=filegroup')];
  const staging = new Map([
    ['go/shop-proto/v1/shop.pb.go', 'package shopv1\n'],
    ['go/shop-proto/v1/shopv1connect/shop.connect.go', 'package shopv1connect\n'],
    ['go/rpc-proto/v1/rpc.pb.go', 'package rpcv1\n'],
    ['go/shared/doc.go', 'package shared\n'],
    ['ts/acme/shop/v1/shop_pb.ts', '// shop\n'],
  ]);
  const routed = routeGenerated(staging, { ...options, trees });
  const synced = new Map([
    ['gen/go/shop-proto/v1/BUILD.kdl', 'go_library "v1" {}\n'],
    ['gen/go/shop-proto/v1/shopv1connect/BUILD.kdl', 'go_library "shopv1connect" {}\n'],
    ['gen/go/rpc-proto/BUILD.kdl', 'filegroup "rpc-proto" {}\n'],
  ]);

  test('routes each directory under the language as is and writes no BUILD.kdl there', () => {
    assert.equal(routed.get('gen/go/shop-proto/v1/shop.pb.go'), 'package shopv1\n');
    assert.equal(routed.get('gen/go/shop-proto/v1/shopv1connect/shop.connect.go'), 'package shopv1connect\n');
    assert.equal(routed.get('gen/go/rpc-proto/v1/rpc.pb.go'), 'package rpcv1\n');
    assert.deepEqual(
      [...routed.keys()].filter((path) => path.startsWith('gen/go/') && path.endsWith('/BUILD.kdl')),
      ['gen/go/shared/BUILD.kdl'],
    );
    const deps = [...routed.get('gen/BUILD.kdl')!.matchAll(/"(\/\/gen\/[^"]+)"/g)].map((match) => match[1]);
    assert.deepEqual(deps, ['//gen/go/shared:shared', '//gen/ts/shop-proto:shop-proto']);
  });

  test('leaves the BUILD.kdl files sync writes alone while generated files sit at or below them', () => {
    const committed = new Map([
      ...routed,
      ...synced,
      ['gen/go/shared/sub/BUILD.kdl', ''],
      ['gen/go/gone-proto/v1/BUILD.kdl', ''],
      ['gen/go/shop-proto/v1/stray.go', ''],
    ]);
    const plan = planSync(routed, committed, 'gen', trees);
    assert.equal(plan.write.size, 0);
    assert.deepEqual(plan.remove, ['gen/go/gone-proto/v1/BUILD.kdl', 'gen/go/shared/sub/BUILD.kdl', 'gen/go/shop-proto/v1/stray.go']);
    assert.ok(isClean(planSync(routed, new Map([...routed, ...synced]), 'gen', trees)));
    assert.deepEqual(planSync(routed, new Map([...routed, ...synced]), 'gen').remove, [...synced.keys()].toSorted());
  });

  test('rejects BUILD.kdl and loose files from plugins, a pattern with no output and a pattern declared twice', () => {
    const route = (files: [string, string][], specs: string[]): unknown => routeGenerated(new Map(files), { ...options, trees: specs.map(parseTree) });
    assert.throws(
      () => route([['go/a-proto/v1/BUILD.kdl', '']], ['go/*']),
      /go\/a-proto\/v1\/BUILD\.kdl: the packages of go\/\* get their BUILD\.kdl from `sindri sync`/,
    );
    assert.throws(() => route([['go/a.go', '']], ['go/*']), /go\/a\.go: go\/\* keeps the directories under go\/ as packages/);
    assert.throws(() => route([['go/a-proto/dist/a.go', '']], ['go/*']), /the generator leaves dist\//);
    assert.throws(() => route([['ts/acme/shop/v1/shop_pb.ts', '']], ['go/*']), /go\/\*: buf generate wrote no files there/);
    assert.throws(() => route([['go/a-proto/a.go', '']], ['go/*', 'go/*']), /go\/\*: declared as a tree twice/);
  });

  test('names the trees attribute and the entries to add when no tree takes a file', () => {
    assert.throws(
      () => routeGenerated(new Map([['go/a-proto/v1/a.pb.go', '']]), options),
      (error: Error) =>
        error.message ===
        'go/a-proto/v1/a.pb.go: unexpected generated file; no tree takes it. Add "go/*" (each directory under go/ a package whose BUILD.kdl `sindri sync` writes) or "go/a-proto=<rule>" (one package) to the `trees` attribute of both buf_generate and buf_generate_check',
    );
    assert.throws(
      () => routeGenerated(new Map([['notes.txt', '']]), options),
      /notes\.txt: unexpected generated file; no tree takes it\. Add "<lang>\/\*" or "<lang>\/<dir>=<rule>", after moving the plugin's `out:`/,
    );
  });
});
