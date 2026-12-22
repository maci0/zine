#!/usr/bin/env bun
/**
 * Gate validator for tracked JS files and inline <script> blocks in tracked HTML.
 * Uses Bun.Transpiler({ loader: "js" }) with zero external dependencies.
 */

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

const jsFiles = gitLsFiles("*.js");
if (jsFiles.length === 0) {
  console.error("check_web: no tracked scripts found, so nothing was checked");
  process.exit(1);
}

let status = 0;
for (const path of jsFiles) {
  try {
    jsTranspiler.transformSync(await Bun.file(path).text());
  } catch (err) {
    console.error(`check_web: ${path}: ${String(err)}`);
    status = 1;
  }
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

const total = jsFiles.length + inlineCount;
console.log(`check_web: every tracked script parses (${total}, including ${inlineCount} inline)`);
