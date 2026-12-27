#!/usr/bin/env bun
/**
 * Count handwritten production code lines, per file and in total.
 *
 *   bun tests/scripts/loc.ts [--json] [<git-rev>]
 *
 * Counts tracked files at <git-rev>, or the working tree without one.
 * A counted line is neither blank nor comment-only. Excluded: vendored
 * `*.min.js`, `src/fuzz*`, `src/test_root.zig`, and top-level Zig `test`
 * blocks, which zig fmt closes with a column-zero brace.
 */

const ROOT = `${import.meta.dir}/../..`;
const SOURCE = /^(build\.zig|(src|docs\/site)\/.*\.(zig|c|cpp|h|js|css|html))$/;
const EXCLUDED = /\.min\.js$|^src\/fuzz|^src\/test_root\.zig$/;

function git(...args: string[]): string {
  const run = Bun.spawnSync(["git", "-C", ROOT, ...args]);
  if (!run.success) throw new Error(run.stderr.toString());
  return run.stdout.toString();
}

/** Drops top-level `test` declarations, single-line ones included. */
function withoutZigTests(lines: string[]): string[] {
  let inTest = false;
  return lines.filter((line) => {
    if (inTest) {
      if (line.startsWith("}")) inTest = false;
      return false;
    }
    if (!/^test[ {]/.test(line)) return true;
    inTest = !line.endsWith("}");
    return false;
  });
}

export function countLines(path: string, text: string): number {
  const lines = text.split("\n").map((line) => line.trimEnd());
  if (path.endsWith(".zig")) return withoutZigTests(lines).filter((l) => l !== "" && !/^\s*\/\//.test(l)).length;
  const slashComments = /\.(c|cpp|h|js)$/.test(path);
  const [open, close] = path.endsWith(".html") ? ["<!--", "-->"] : ["/*", "*/"];
  let inComment = false;
  return lines.filter((line) => {
    const code = line.trim();
    if (inComment || code.startsWith(open)) {
      const end = code.indexOf(close, inComment ? 0 : open.length);
      inComment = end < 0;
      return !inComment && code.slice(end + close.length).trim() !== "";
    }
    return code !== "" && !(slashComments && code.startsWith("//"));
  }).length;
}

const args = process.argv.slice(2);
const rev = args.find((arg) => !arg.startsWith("--"));
const listed = rev
  ? git("ls-tree", "-r", "--name-only", rev)
  : git("ls-files", "--cached", "--others", "--exclude-standard");
const counts: Record<string, number> = {};
for (const path of listed.split("\n").sort()) {
  if (!SOURCE.test(path) || EXCLUDED.test(path)) continue;
  if (!rev && !(await Bun.file(`${ROOT}/${path}`).exists())) continue;
  counts[path] = countLines(path, rev ? git("show", `${rev}:${path}`) : await Bun.file(`${ROOT}/${path}`).text());
}
const total = Object.values(counts).reduce((sum, n) => sum + n, 0);
if (args.includes("--json")) {
  console.log(JSON.stringify({ rev: rev ?? "worktree", total, files: counts }, null, 1));
} else {
  for (const [path, n] of Object.entries(counts)) console.log(`${String(n).padStart(7)} ${path}`);
  console.log(`${String(total).padStart(7)} total`);
}
