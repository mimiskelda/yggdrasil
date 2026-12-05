#!/usr/bin/env bun
import fs from 'node:fs';
import path from 'node:path';
import { sindriQuery } from '../lib/release.mjs';

export const WASMTIME_PACKAGES = new Set(['apps/sindri']);

export const NON_COMPILING_RULES = new Set(['zig_fmt', 'zig_fmt_check']);

export function parseSelections(text) {
  return String(text || '')
    .split('\n')
    .map((line) => line.trim())
    .filter((line) => line !== '' && !line.startsWith('#'))
    .map((line) => line.split(/\s+/));
}

export function compilingTargets(graph) {
  return (graph.targets || []).filter((target) => WASMTIME_PACKAGES.has(target.package) && !NON_COMPILING_RULES.has(target.rule)).map((target) => target.label);
}

export function decideCompileDeps(selections, query) {
  for (const selectors of selections) {
    let graph;
    try {
      graph = query(selectors);
    } catch (error) {
      return { needed: true, reason: `query ${selectors.join(' ')} failed (${error.message}); installing to be safe` };
    }
    const labels = compilingTargets(graph);
    if (labels.length > 0) {
      return { needed: true, reason: `${selectors.join(' ')} compiles a Wasmtime host (${labels.join(', ')})` };
    }
  }
  return { needed: false, reason: 'no selected target compiles a Wasmtime host' };
}

export function main(env = process.env) {
  const selections = parseSelections(env.COMPILE_FOR);
  const { needed, reason } = decideCompileDeps(selections, (selectors) => sindriQuery(selectors));
  console.log(`compile-deps: ${needed ? 'needed' : 'not needed'}: ${reason}`);
  if (env.GITHUB_OUTPUT) {
    fs.appendFileSync(env.GITHUB_OUTPUT, `needed=${needed}\n`);
  }
}

const isMain = process.argv[1] && import.meta.url === `file://${path.resolve(process.argv[1]).split(path.sep).join('/')}`;

if (isMain) {
  try {
    main();
  } catch (error) {
    console.error(`compile-deps: ${error.message}; installing to be safe`);
    if (process.env.GITHUB_OUTPUT) fs.appendFileSync(process.env.GITHUB_OUTPUT, 'needed=true\n');
  }
}
