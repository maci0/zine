#!/usr/bin/env bun
/**
 * Compiles Zine's TypeScript web sources to browser JS using Bun's built-in transpiler.
 *
 * Usage:
 *   bun scripts/build_web.ts                   # build docs/ and src/gui/
 *   bun scripts/build_web.ts --docs-out _site  # build docs into _site/ (for GitHub Pages)
 *   bun scripts/build_web.ts --check           # verify src/gui/*.js match src/gui/*.ts
 */
import { rmSync } from "node:fs";
import { basename, join } from "node:path";

const transpiler = new Bun.Transpiler({ loader: "ts" });

const GUI_SOURCES = ["src/gui/app.ts", "src/gui/dialogs.ts", "src/gui/extras.ts", "src/gui/watchdog.ts"] as const;

const DOCS_ROOT_SOURCES = ["docs/coi-sw.ts"] as const;

function parseArgs(argv: string[]) {
  let docsOut = "docs";
  let buildGui = true;
  let buildDocs = true;
  let checkOnly = false;
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i]!;
    if (arg === "--docs-out") {
      const next = argv[++i];
      if (!next) throw new Error("--docs-out requires a directory");
      docsOut = next;
      buildGui = false;
    } else if (arg === "--gui-only") {
      buildDocs = false;
    } else if (arg === "--docs-only") {
      buildGui = false;
    } else if (arg === "--check") {
      checkOnly = true;
    } else {
      throw new Error(`unknown option: ${arg}`);
    }
  }
  return { docsOut, buildGui, buildDocs, checkOnly };
}

async function compileTs(srcPath: string, banner: boolean): Promise<string> {
  const source = await Bun.file(srcPath).text();
  const js = transpiler.transformSync(source);
  if (!banner) return js;
  return `// Generated from ${basename(srcPath)} by scripts/build_web.ts. Do not edit directly.\n${js}`;
}

async function main() {
  const { docsOut, buildGui, buildDocs, checkOnly } = parseArgs(process.argv.slice(2));

  if (checkOnly) {
    let stale = 0;
    for (const src of GUI_SOURCES) {
      const outPath = src.replace(/\.ts$/, ".js");
      const expected = await compileTs(src, true);
      const file = Bun.file(outPath);
      if (!(await file.exists()) || (await file.text()) !== expected) {
        console.error(`build_web: ${outPath} is out of date with ${src}; run 'bun scripts/build_web.ts'`);
        stale++;
      }
    }
    if (stale > 0) process.exit(1);
    console.log(`build_web: ${GUI_SOURCES.length} src/gui script(s) up to date`);
    return;
  }

  let built = 0;
  if (buildGui) {
    for (const src of GUI_SOURCES) {
      const outPath = src.replace(/\.ts$/, ".js");
      await Bun.write(outPath, await compileTs(src, true));
      built++;
    }
  }

  if (buildDocs) {
    for (const src of DOCS_ROOT_SOURCES) {
      const rel = src.replace(/^docs\//, "");
      const outPath = join(docsOut, rel.replace(/\.ts$/, ".js"));
      await Bun.write(outPath, await compileTs(src, false));
      if (docsOut !== "docs") rmSync(join(docsOut, rel), { force: true });
      built++;
    }
    const glob = new Bun.Glob("*.ts");
    for await (const name of glob.scan("docs/site")) {
      const src = join("docs/site", name);
      const outPath = join(docsOut, "site", name.replace(/\.ts$/, ".js"));
      await Bun.write(outPath, await compileTs(src, false));
      if (docsOut !== "docs") rmSync(join(docsOut, "site", name), { force: true });
      built++;
    }
  }

  console.log(`build_web: compiled ${built} TypeScript file(s)`);
}

await main();
