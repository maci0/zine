#!/usr/bin/env bun
/**
 * Gate validator for tracked TypeScript scripts, YAML workflows/dependabot,
 * menu JSON, registry TOML, GUI/docs SVGs, tracked HTML tag balance, and
 * shipped CSS brace balance. Uses Bun built-ins with zero external packages.
 */

const tsTranspiler = new Bun.Transpiler({ loader: "ts" });

function gitLsFiles(pattern: string): string[] {
  const proc = Bun.spawnSync(["git", "ls-files", pattern], {
    stdout: "pipe",
    stderr: "pipe",
  });
  if (proc.exitCode !== 0) {
    throw new Error(`git ls-files ${pattern} failed: ${proc.stderr.toString()}`);
  }
  return proc.stdout
    .toString()
    .split("\n")
    .map((line) => line.trim())
    .filter((line) => line.length > 0);
}

function globFiles(pattern: string): string[] {
  return [...new Bun.Glob(pattern).scanSync(".")].sort();
}

let status = 0;

// Check all tracked TypeScript files plus any standalone scripts under tests/scripts
// and tests/performance (even before git add, so local edits are validated).
const tsSet = new Set<string>([
  ...gitLsFiles("*.ts"),
  ...globFiles("tests/scripts/*.ts"),
  ...globFiles("tests/performance/*.ts"),
]);
const tsFiles = [...tsSet].sort();
if (tsFiles.length === 0) {
  console.error("check_scripts: no TypeScript files found, so nothing was checked");
  process.exit(1);
}

for (const path of tsFiles) {
  try {
    tsTranspiler.transformSync(await Bun.file(path).text());
  } catch (err) {
    console.error(`check_scripts: ${path}: ${String(err)}`);
    status = 1;
  }
}

const ciText = await Bun.file(".github/workflows/ci.yml").text();
const depText = await Bun.file(".github/dependabot.yml").text();
const workflow = Bun.YAML.parse(ciText) as Record<string, unknown>;
Bun.YAML.parse(depText);
Bun.YAML.parse(await Bun.file(".github/workflows/macos-tests.yml").text());

const menuText = await Bun.file("src/gui/menu.json").text();
JSON.parse(menuText);

const regText = await Bun.file("src/win32/advapi32/registry.toml").text();
Bun.TOML.parse(regText);

const svgs = globFiles("src/gui/assets/*.svg");
if (svgs.length === 0) {
  throw new Error("no GUI SVGs found under src/gui/assets, so nothing was checked");
}
const docsSvgs = globFiles("docs/*.svg");
if (docsSvgs.length === 0) {
  throw new Error("no docs SVGs found under docs/, so nothing was checked");
}

function checkXmlBalance(path: string, xml: string): void {
  const cleaned = xml
    .replace(/<!--[\s\S]*?-->/g, "")
    .replace(/<\?[\s\S]*?\?>/g, "")
    .replace(/<!DOCTYPE[\s\S]*?>/gi, "")
    .replace(/<!\[CDATA\[[\s\S]*?\]\]>/g, "");
  const stack: string[] = [];
  const tagRe = /<(\/?)([A-Za-z_][\w:.-]*)(?:\s+(?:[^>"']|"[^"]*"|'[^']*')*)?>/g;
  for (const m of cleaned.matchAll(tagRe)) {
    const isClose = m[1] === "/";
    const tag = m[2]!;
    const selfClose = m[0].endsWith("/>");
    if (selfClose) continue;
    if (!isClose) {
      stack.push(tag);
    } else if (stack.length === 0 || stack[stack.length - 1] !== tag) {
      throw new Error(`${path}: mismatched or stray XML close </${tag}>`);
    } else {
      stack.pop();
    }
  }
  if (stack.length > 0) {
    throw new Error(`${path}: unclosed XML tags: ${stack.join(", ")}`);
  }
}

for (const svg of [...svgs, ...docsSvgs]) {
  checkXmlBalance(svg, await Bun.file(svg).text());
}

const VOID = new Set([
  "area",
  "base",
  "br",
  "col",
  "embed",
  "hr",
  "img",
  "input",
  "link",
  "meta",
  "param",
  "source",
  "track",
  "wbr",
]);
const OPTIONAL = new Set([
  "p",
  "li",
  "dt",
  "dd",
  "tr",
  "td",
  "th",
  "thead",
  "tbody",
  "option",
  "optgroup",
  "caption",
  "colgroup",
]);

function checkHtmlBalance(path: string, html: string): void {
  const cleaned = html
    .replace(/<!--[\s\S]*?-->/g, "")
    .replace(/<script\b[^>]*>[\s\S]*?<\/script>/gi, "")
    .replace(/<style\b[^>]*>[\s\S]*?<\/style>/gi, "");
  const stack: string[] = [];
  const errors: string[] = [];
  const tagRe = /<(\/?)([A-Za-z][A-Za-z0-9:-]*)(?:\s+(?:[^>"']|"[^"]*"|'[^']*')*)?>/g;
  for (const m of cleaned.matchAll(tagRe)) {
    const isClose = m[1] === "/";
    const tag = m[2]!.toLowerCase();
    const selfClose = m[0].endsWith("/>");
    if (VOID.has(tag) || selfClose) continue;
    if (!isClose) {
      stack.push(tag);
    } else {
      while (stack.length > 0 && OPTIONAL.has(stack[stack.length - 1]!) && stack[stack.length - 1] !== tag) {
        stack.pop();
      }
      if (stack.length === 0) {
        errors.push(`stray close for ${tag}`);
      } else if (stack[stack.length - 1] === tag) {
        stack.pop();
      } else {
        errors.push(`mismatched close for ${tag}`);
      }
    }
  }
  const unclosed = stack.filter((t) => !OPTIONAL.has(t));
  if (errors.length > 0 || unclosed.length > 0) {
    throw new Error(`${path}: ${JSON.stringify(errors)} unclosed=${JSON.stringify(unclosed)}`);
  }
}

const htmls = [...globFiles("src/**/*.html"), ...globFiles("tests/*.html")].sort();
if (htmls.length === 0) {
  throw new Error("no tracked HTML found, so nothing was checked");
}
for (const path of htmls) {
  checkHtmlBalance(path, await Bun.file(path).text());
}

const cssFiles = globFiles("src/**/*.css");
if (cssFiles.length === 0) {
  throw new Error("no shipped stylesheet found under src/, so nothing was checked");
}
for (const path of cssFiles) {
  const css = await Bun.file(path).text();
  let depth = 0;
  let state: null | "comment" | "'" | '"' = null;
  let i = 0;
  while (i < css.length) {
    const c = css[i]!;
    if (state === "comment") {
      if (css.slice(i, i + 2) === "*/") {
        state = null;
        i += 2;
        continue;
      }
    } else if (state === "'" || state === '"') {
      if (c === "\\") {
        i += 2;
        continue;
      }
      if (c === state) state = null;
    } else if (css.slice(i, i + 2) === "/*") {
      state = "comment";
      i += 2;
      continue;
    } else if (c === "'" || c === '"') {
      state = c;
    } else if (c === "{") {
      depth += 1;
    } else if (c === "}") {
      depth -= 1;
      if (depth < 0) throw new Error(`${path}: stray close brace`);
    }
    i += 1;
  }
  if (depth !== 0 || state !== null) {
    throw new Error(`${path}: unbalanced braces or unterminated string/comment`);
  }
}

function* walkStrings(node: unknown): Generator<string> {
  if (typeof node === "string") {
    yield node;
  } else if (Array.isArray(node)) {
    for (const v of node) yield* walkStrings(v);
  } else if (node && typeof node === "object") {
    for (const v of Object.values(node)) yield* walkStrings(v);
  }
}

const envDefined = new Set<string>(Object.keys((workflow.env as Record<string, unknown>) ?? {}));
const outputsWritten = new Map<string, Set<string>>();
const stepsById = new Map<string, Record<string, unknown>>();
const jobs = (workflow.jobs as Record<string, Record<string, unknown>>) ?? {};
for (const job of Object.values(jobs)) {
  for (const k of Object.keys((job.env as Record<string, unknown>) ?? {})) {
    envDefined.add(k);
  }
  for (const step of (job.steps as Array<Record<string, unknown>>) ?? []) {
    for (const k of Object.keys((step.env as Record<string, unknown>) ?? {})) {
      envDefined.add(k);
    }
    if (typeof step.id === "string") {
      stepsById.set(step.id, step);
      const written = new Set<string>();
      const runText = typeof step.run === "string" ? step.run : "";
      for (const m of runText.matchAll(/["']([A-Za-z_][A-Za-z0-9_-]*)=/g)) {
        written.add(m[1]!);
      }
      if (typeof step.uses === "string" && step.uses.startsWith("actions/cache@")) {
        written.add("cache-hit");
        written.add("cache-matched-key");
        written.add("cache-primary-key");
      }
      outputsWritten.set(step.id, written);
    }
  }
}

for (const text of walkStrings(workflow)) {
  for (const m of text.matchAll(/\$\{\{\s*steps\.([A-Za-z0-9_-]+)\.outputs\.([A-Za-z0-9_-]+)\s*\}\}/g)) {
    if (!outputsWritten.get(m[1]!)?.has(m[2]!)) {
      throw new Error(`workflow reads steps.${m[1]!}.outputs.${m[2]!} but that step never writes it`);
    }
  }
  for (const m of text.matchAll(/\$\{\{\s*env\.([A-Za-z_][A-Za-z0-9_]*)\s*\}\}/g)) {
    if (!envDefined.has(m[1]!)) {
      throw new Error(`workflow reads env.${m[1]!} but no env: block defines it, so it expands empty`);
    }
  }
}

for (const job of Object.values(jobs)) {
  for (const step of (job.steps as Array<Record<string, unknown>>) ?? []) {
    const cond = step.if;
    if (typeof cond === "string" && cond.includes("cache-matched-key")) {
      for (const m of cond.matchAll(/steps\.([A-Za-z0-9_-]+)\.outputs\.cache-matched-key/g)) {
        const cacheStep = stepsById.get(m[1]!) ?? {};
        const withBlock = (cacheStep.with as Record<string, unknown>) ?? {};
        if (!("restore-keys" in withBlock)) {
          throw new Error(
            `step ${String(step.name)} compares cache-matched-key of ${m[1]!}, which sets no restore-keys, so the comparison can never fire`,
          );
        }
      }
    }
  }
}

if (status !== 0) {
  process.exit(1);
}

console.log(
  `check_scripts: ${tsFiles.length} TypeScript file(s) parse, and the workflow, dependabot config, menu JSON, registry TOML, GUI/docs SVGs, HTML tag balance and stylesheet braces pass`,
);
