import fs from 'node:fs';

export function ruleScript(file) {
  const source = fs.readFileSync(new URL(file, import.meta.url), 'utf8');
  const start = source.indexOf('\nscript =\n');
  const end = source.indexOf('\n\t\t],\n\t\t"\\n",\n\t)', start);
  if (start < 0 || end < start) throw new Error(`${file} does not define \`script\` as a joined list of string literals`);
  return source
    .slice(start, end)
    .split('\n')
    .map((line) => /^\t{3}"(.*)",$/.exec(line))
    .filter(Boolean)
    .map(([, literal]) => literal.replace(/\\(["\\$])/g, '$1'))
    .join('\n');
}

export function ruleLines(file, name) {
  const source = fs.readFileSync(new URL(file, import.meta.url), 'utf8');
  if (file.endsWith('.zig')) return zigScriptLines(file, source, name);
  const start = source.indexOf(`\n${name} = [\n`);
  const end = source.indexOf('\n]\n', start);
  if (start < 0 || end < start) throw new Error(`${file} does not define \`${name}\` as a list of string literals`);
  return source
    .slice(start, end)
    .split('\n')
    .map((line) => /^\t"(.*)",$/.exec(line))
    .filter(Boolean)
    .map(([, literal]) => literal.replace(/\\(["\\$])/g, '$1'));
}

function zigScriptLines(file, source, name) {
  const match = new RegExp(`\\n(?:pub )?const ${name} = (?:sr\\.)?action\\.scriptLines\\(\\n`).exec(source);
  const start = match ? match.index : -1;
  const end = source.indexOf('\n);\n', start);
  if (start < 0 || end < start) throw new Error(`${file} does not define \`${name}\` as sr.action.scriptLines of a multiline string literal`);
  return source
    .slice(start, end)
    .split('\n')
    .map((line) => /^\s*\\\\(.*)$/.exec(line))
    .filter(Boolean)
    .map(([, text]) => text);
}

export function shellQuote(s) {
  return `'${s.replaceAll("'", "'\\''")}'`;
}

export function renderWorkspaceScript(lines, vars) {
  return renderWorkspaceSteps([{ lines, vars }]);
}

export function renderWorkspaceSteps(steps) {
  const body = steps.flatMap((step) =>
    'run' in step ? [step.run.map(shellQuote).join(' ')] : [...Object.entries(step.vars).map(([name, value]) => `${name}=${shellQuote(value)}`), ...step.lines],
  );
  return ['set -eu', 'cd "$SINDRI_WORKSPACE_ROOT"', ...body].join('\n');
}
