#!/usr/bin/env bun
/**
 * Gate validator for tracked web TypeScript/JS files and inline <script> blocks in tracked HTML.
 * Verifies TS parsing, src/gui/*.js sync with src/gui/*.ts, bun check, and inline HTML scripts.
 */
import { basename } from "node:path";

const tsTranspiler = new Bun.Transpiler({ loader: "ts" });
const jsTranspiler = new Bun.Transpiler({ loader: "js" });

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

const tsWebFiles: string[] = [];
if (await Bun.file("docs/coi-sw.ts").exists()) tsWebFiles.push("docs/coi-sw.ts");
for (const dir of ["docs/site", "src/gui"]) {
  for await (const name of new Bun.Glob("*.ts").scan(dir)) {
    if (!name.endsWith(".d.ts")) tsWebFiles.push(`${dir}/${name}`);
  }
}
tsWebFiles.sort();

if (tsWebFiles.length === 0) {
  console.error("check_web: no tracked web TypeScript files found");
  process.exit(1);
}

let status = 0;
for (const path of tsWebFiles) {
  try {
    tsTranspiler.transformSync(await Bun.file(path).text());
  } catch (err) {
    console.error(`check_web: ${path}: ${String(err)}`);
    status = 1;
  }
}

const jsFiles = gitLsFiles("*.js");
for (const path of jsFiles) {
  if (path.startsWith("docs/") && !path.startsWith("docs/site/win2kcss/")) {
    console.error(
      `check_web: ${path}: plain JS in docs/ is disallowed; author as .ts and compile with scripts/build_web.ts`,
    );
    status = 1;
  }
  try {
    jsTranspiler.transformSync(await Bun.file(path).text());
  } catch (err) {
    console.error(`check_web: ${path}: ${String(err)}`);
    status = 1;
  }
}

for (const src of ["src/gui/app.ts", "src/gui/dialogs.ts", "src/gui/extras.ts", "src/gui/watchdog.ts"]) {
  const outPath = src.replace(/\.ts$/, ".js");
  const expected = `// Generated from ${basename(src)} by scripts/build_web.ts. Do not edit directly.\n${tsTranspiler.transformSync(await Bun.file(src).text())}`;
  const outFile = Bun.file(outPath);
  if (!(await outFile.exists()) || (await outFile.text()) !== expected) {
    console.error(`check_web: ${outPath} is out of date with ${src}; run 'bun scripts/build_web.ts'`);
    status = 1;
  }
}

const allTsFiles: string[] = [...tsWebFiles];
for (const dir of ["scripts", "tests/scripts", "tests/performance"]) {
  for await (const name of new Bun.Glob("*.ts").scan(dir)) {
    if (!name.endsWith(".d.ts")) allTsFiles.push(`${dir}/${name}`);
  }
}
allTsFiles.sort();

function runTool(label: string, cmd: string[]): boolean {
  const proc = Bun.spawnSync(cmd, { stdout: "pipe", stderr: "pipe" });
  if (proc.exitCode !== 0) {
    console.error(`check_web: ${label} failed:\n${proc.stdout.toString()}${proc.stderr.toString()}`);
    status = 1;
    return false;
  }
  return true;
}

const ranTools: string[] = [];
if (runTool("bun check", ["bun", "check", "--no-script", "--no-pretty"])) ranTools.push("bun check");
if (runTool("bun lint", ["bun", "lint", "--quiet", "--no-script", ...allTsFiles])) ranTools.push("bun lint");
if (runTool("bun fmt", ["bun", "fmt", "--check", "--no-script", ...allTsFiles])) ranTools.push("bun fmt");
if (Bun.which("biome")) {
  if (runTool("biome", ["biome", "check", "--diagnostic-level=error"])) ranTools.push("biome");
}
if (Bun.which("oxlint")) {
  if (runTool("oxlint", ["oxlint", "--quiet", ...allTsFiles])) ranTools.push("oxlint");
}
if (Bun.which("oxfmt")) {
  if (runTool("oxfmt", ["oxfmt", "--check", ...allTsFiles])) ranTools.push("oxfmt");
}

const htmlFiles = gitLsFiles("*.html");
if (htmlFiles.length === 0) {
  console.error("check_web: no tracked HTML found, so no inline scripts were checked");
  process.exit(1);
}

const inlineRe = /<script(?![^>]*\bsrc\s*=)[^>]*>([\s\S]*?)<\/script>/gi;
let inlineCount = 0;
for (const htmlPath of htmlFiles) {
  const html = await Bun.file(htmlPath).text();
  let blockIdx = 0;
  for (const m of html.matchAll(inlineRe)) {
    inlineCount += 1;
    try {
      jsTranspiler.transformSync(`${m[1]!}\n`);
    } catch (err) {
      console.error(`check_web: ${htmlPath} inline script #${blockIdx}: ${String(err)}`);
      status = 1;
    }
    blockIdx += 1;
  }
}

if (inlineCount === 0) {
  console.error("check_web: no inline scripts found in tracked HTML, so nothing was checked");
  process.exit(1);
}

if (status !== 0) {
  process.exit(1);
}

const total = tsWebFiles.length + jsFiles.length + inlineCount;
console.log(
  `check_web: ${tsWebFiles.length} TS, ${jsFiles.length} JS, and ${inlineCount} inline scripts pass (${total} total, ${ranTools.join(" + ")} ok)`,
);
