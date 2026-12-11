interface FixtureOptions {
  seed: number;
  targets: number;
  layers?: number;
}

export const rulesLink = 'rules';
export const pluginLabel = '//plugin:wasm';

export interface Fixture {
  files: Map<string, string>;
  editPath: string;
  stats: FixtureStats;
}

export interface FixtureStats {
  seed: number;
  layers: number;
  packages: number;
  targets: number;
  actions: number;
  edges: number;
  maxFanIn: number;
  maxFanOut: number;
}

export const defaultSeed = 1;
export const defaultTargets = 3000;
const defaultLayers = 8;

export function prng(seed: number): () => number {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

export function layerSizes(packages: number, layers: number): number[] {
  const n = Math.max(1, Math.min(layers, packages));
  const weights = Array.from({ length: n }, (_, l) => l + 1);
  const total = weights.reduce((a, b) => a + b, 0);
  const sizes = weights.map((w) => Math.max(1, Math.floor((packages * w) / total)));
  let rest = packages - sizes.reduce((a, b) => a + b, 0);
  for (let l = n - 1; rest > 0; l = (l - 1 + n) % n, rest--) sizes[l]! += 1;
  for (let l = n - 1; rest < 0; l = (l - 1 + n) % n) {
    if (sizes[l]! > 1) {
      sizes[l]! -= 1;
      rest++;
    }
  }
  return sizes;
}

const pkgPath = (layer: number, index: number) => `l${layer}/p${index}`;

export function generateFixture(opts: FixtureOptions): Fixture {
  const packages = Math.max(1, Math.floor(opts.targets / 2));
  const sizes = layerSizes(packages, opts.layers ?? defaultLayers);
  const rand = prng(opts.seed);

  const deps: string[][][] = sizes.map((size, layer) =>
    Array.from({ length: size }, () => {
      if (layer === 0) return [];
      const want = rand() < 0.1 ? 5 + Math.floor(rand() * 6) : 1 + Math.floor(rand() * 4);
      const picked = new Set<string>();
      for (let k = 0; k < want; k++) {
        const dl = rand() < 0.7 ? layer - 1 : Math.floor(rand() * layer);
        const di = Math.floor(rand() * rand() * sizes[dl]!);
        picked.add(pkgPath(dl, di));
      }
      return [...picked].toSorted();
    }),
  );

  const files = new Map<string, string>();
  files.set('WORKSPACE.kdl', `workspace "bench"\nrules_dir ${kdlString(rulesLink)}\nplugin "bench" wasm=${kdlString(pluginLabel)}\n`);
  files.set('plugin/BUILD.kdl', pluginBuildFile(pkgPath(0, 0)));
  const fanIn = new Map<string, number>();
  let edges = 0;
  let maxFanOut = 0;
  sizes.forEach((size, layer) => {
    for (let index = 0; index < size; index++) {
      const pkg = pkgPath(layer, index);
      const d = deps[layer]![index]!;
      edges += d.length;
      maxFanOut = Math.max(maxFanOut, d.length);
      for (const dep of d) fanIn.set(dep, (fanIn.get(dep) ?? 0) + 1);
      files.set(`${pkg}/BUILD.kdl`, buildFile(pkg, d));
      files.set(`${pkg}/src.txt`, `${pkg} ${Math.floor(rand() * 1e9).toString(36)}\n`);
    }
  });

  const mid = Math.floor(sizes.length / 2);
  return {
    files: new Map([...files].toSorted(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0))),
    editPath: `${pkgPath(mid, 0)}/src.txt`,
    stats: {
      seed: opts.seed,
      layers: sizes.length,
      packages,
      targets: packages * 2 + 1,
      actions: packages + 1,
      edges,
      maxFanIn: Math.max(0, ...fanIn.values()),
      maxFanOut,
    },
  };
}

function buildFile(pkg: string, deps: string[]): string {
  const depList = (target: string) => (deps.length === 0 ? '' : `    deps ${deps.map((d) => kdlString(`//${d}:${target}`)).join(' ')}\n`);
  const inputs = [`${pkg}/src.txt`, ...deps.map((d) => `${d}/gen.out`)].join(' ');
  return (
    `ts_library "lib" {\n    srcs "src.txt"\n${depList('lib')}}\n\n` +
    `genrule "gen" {\n    srcs "src.txt"\n${depList('gen')}    outs "gen.out"\n    cmd ${kdlString(`cat ${inputs} | cksum > ${pkg}/gen.out`)}\n}\n`
  );
}

function pluginBuildFile(dep: string): string {
  return `genrule "wasm" {\n    deps ${kdlString(`//${dep}:gen`)}\n    outs "plugin.wasm"\n    cmd ${kdlString(`cat ${dep}/gen.out > plugin/plugin.wasm`)}\n}\n`;
}

function kdlString(s: string): string {
  return JSON.stringify(s);
}
