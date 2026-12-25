#!/usr/bin/env bun
/** Compare two native Zine builds on the same minimal PE import workload. */

import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { delimiter, join, resolve } from "node:path";

type Row =
  | {
      path_entries?: number;
      directory_files?: number;
      label: "N/A";
      reason: string;
    }
  | {
      path_entries?: number;
      directory_files?: number;
      label: "M";
      elapsed_ms: [number[], number[]];
      median_ms: [number, number];
    };

function median(values: number[]): number {
  const sorted = [...values].sort((a, b) => a - b);
  const mid = Math.floor(sorted.length / 2);
  return sorted.length % 2 === 1
    ? sorted[mid]!
    : (sorted[mid - 1]! + sorted[mid]!) / 2;
}

/** Writes `<results>.svg`: medians on a log scale, with their values below. */
function plotResults(resultsPath: string): void {
  const rows = JSON.parse(readFileSync(resultsPath, "utf8")) as Row[];
  const scale: "directory_files" | "path_entries" =
    "directory_files" in rows[0]! ? "directory_files" : "path_entries";
  const axisLabel =
    scale === "directory_files"
      ? "files in one PATH directory"
      : "PATH entries";
  const measured: Array<[number, [number, number]]> = [];
  for (const row of rows) {
    if (row.label === "M") {
      measured.push([row[scale]!, row.median_ms]);
    }
  }
  const medians = measured.flatMap(([, pair]) => pair);
  const low = Math.floor(Math.log10(Math.min(...medians)));
  const high = Math.max(low + 1, Math.ceil(Math.log10(Math.max(...medians))));

  const left = 104;
  const right = 624;
  const top = 80;
  const bottom = 260;
  const column = (right - left) / measured.length;
  const xOf = (index: number) => Math.round(left + column * (index + 0.5));
  const yOf = (ms: number) =>
    Math.round(
      bottom - ((Math.log10(ms) - low) / (high - low)) * (bottom - top),
    );
  const text = (x: number, y: number, body: string, css = "") =>
    `<text x="${x}" y="${y}"${css ? ` class="${css}"` : ""}>${Bun.escapeHTML(body)}</text>`;
  const rule = (y: number, x: number, color: string, height = 1) =>
    `<path fill="${color}" d="M${x} ${y}H${right}v${height}H${x}z"/>`;

  const parts: string[] = [];
  for (let power = low; power <= high; power++) {
    const y = yOf(10 ** power);
    parts.push(
      rule(y, left, power === low ? "#808080" : "#D4D0C8"),
      text(left - 8, y + 5, (10 ** power).toLocaleString("en-US"), "end"),
    );
  }
  parts.push(text(16, bottom + 20, "Entries"), rule(bottom + 28, 16, "#808080"));
  measured.forEach(([count], index) => {
    parts.push(
      text(xOf(index), bottom + 20, count.toLocaleString("en-US"), "mid"),
    );
  });

  // The curves overlap at most sizes: the baseline marker is a frame around
  // the candidate's.
  const series = [
    { name: "Baseline", color: "#3A6EA5", size: 14, frame: true },
    { name: "Candidate", color: "#5C7A0A", size: 6, frame: false },
  ] as const;
  const square = (x: number, y: number, size: number, color: string) =>
    `<path fill="${color}" d="M${x - size / 2} ${y - size / 2}h${size}v${size}h-${size}z"/>`;
  const marker = (
    x: number,
    y: number,
    { color, size, frame }: (typeof series)[number],
  ) =>
    square(x, y, size, color) +
    (frame ? square(x, y, size - 4, "#FFF") : "");
  series.forEach((entry, index) => {
    const points = measured.map(
      ([, pair], at) => `${xOf(at)},${yOf(pair[index]!)}`,
    );
    parts.push(
      `<polyline points="${points.join(" ")}" fill="none" stroke="${entry.color}" stroke-width="2"/>`,
    );
  });
  series.forEach((entry, index) => {
    const y = bottom + 48 + index * 24;
    parts.push(marker(24, y - 4, entry), text(38, y, entry.name));
    measured.forEach(([count, pair], at) => {
      const ms = pair[index]!;
      parts.push(
        `<g><title>${entry.name}, ${count} entries: ${ms.toFixed(3)} ms</title>` +
          marker(xOf(at), yOf(ms), entry) +
          "</g>",
        text(xOf(at), y, ms.toFixed(2), "mid"),
      );
    });
    parts.push(rule(y + 8, 16, "#D4D0C8"));
  });
  const missing = rows.find((row) => row.label === "N/A");
  if (missing) {
    const from = missing[scale]!.toLocaleString("en-US");
    parts.push(
      text(16, bottom + 104, `Not measured from ${from} up: ${missing.reason}`),
    );
  }

  const title = `Native guest startup by number of ${axisLabel}`;
  const svgPath = resultsPath.replace(/\.[^./]+$/, "") + ".svg";
  writeFileSync(
    svgPath,
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 640 380" width="640" height="380" shape-rendering="crispEdges">\n' +
      `<title>${title}</title>\n` +
      '<style>text { font: 13px Tahoma, Verdana, "DejaVu Sans", sans-serif } .mid { text-anchor: middle } .end { text-anchor: end } .title { font-size: 15px; font-weight: bold; fill: #0A246A }</style>\n' +
      '<path fill="#FFF" d="M0 0h640v380H0z"/>\n' +
      rule(12, 16, "#0A246A", 4) +
      `\n${text(16, 36, title, "title")}\n${rule(44, 16, "#808080")}\n` +
      `${text(16, 66, "Median in ms, log scale")}\n` +
      parts.join("\n") +
      "\n</svg>\n",
  );
}

function usage(): never {
  console.error(
    "Usage:\n" +
      "  bun tests/performance/loader-startup.ts measure [--directory-files] <baseline> <candidate> <output>\n" +
      "  bun tests/performance/loader-startup.ts plot <results.json>",
  );
  process.exit(2);
}

function main(): void {
  const argv = Bun.argv.slice(2);
  const command = argv[0];
  if (command === "plot") {
    if (argv.length !== 2) usage();
    plotResults(resolve(argv[1]!));
    return;
  }
  if (command !== "measure") usage();

  let directoryFiles = false;
  const positional: string[] = [];
  for (const arg of argv.slice(1)) {
    if (arg === "--directory-files") {
      directoryFiles = true;
    } else if (arg.startsWith("-")) {
      usage();
    } else {
      positional.push(arg);
    }
  }
  if (positional.length !== 3) usage();

  const binaries = [resolve(positional[0]!), resolve(positional[1]!)];
  const output = resolve(positional[2]!);
  mkdirSync(output, { recursive: true });

  const sourcePath = join(output, "main.c");
  writeFileSync(
    sourcePath,
    "__declspec(dllimport) void __stdcall ExitProcess(unsigned);\n" +
      "void entry(void) { ExitProcess(0); }\n",
  );

  const cc = Bun.spawnSync(
    [
      "i686-w64-mingw32-gcc",
      "-Os",
      "-s",
      "-nostdlib",
      "-Wl,-e,_entry",
      "main.c",
      "-lkernel32",
      "-o",
      "main.exe",
    ],
    { cwd: output, stdout: "inherit", stderr: "inherit" },
  );
  if (cc.exitCode !== 0) {
    process.exit(cc.exitCode || 1);
  }

  const rows: Row[] = [];
  const scale: "directory_files" | "path_entries" = directoryFiles
    ? "directory_files"
    : "path_entries";

  for (let power = 0; power < 12; power++) {
    const count = 10 ** power;
    if (count > 1000) {
      rows.push({
        [scale]: count,
        label: "N/A",
        reason: "1,000-entry fixture limit",
      });
      continue;
    }
    const dirs = directoryFiles
      ? [join(output, "files", String(count))]
      : Array.from({ length: count }, (_, i) => join(output, "paths", String(i)));
    for (const dir of dirs) {
      mkdirSync(dir, { recursive: true });
    }
    if (directoryFiles) {
      for (let i = 0; i < count; i++) {
        writeFileSync(
          join(dirs[0]!, `fixture-${String(i).padStart(4, "0")}.dat`),
          "",
        );
      }
    }
    const env = { ...process.env, PATH: dirs.join(delimiter) };
    const samples: [number[], number[]] = [[], []];
    for (let pair = 0; pair < 18; pair++) {
      for (const index of [pair % 2, 1 - (pair % 2)] as const) {
        const start = Bun.nanoseconds();
        const run = Bun.spawnSync(
          [binaries[index]!, "--quiet", "--no-gui", "--", "main.exe"],
          { cwd: output, env, stdout: "pipe", stderr: "pipe", timeout: 10_000 },
        );
        if (run.exitCode !== 0) {
          process.stderr.write(run.stderr);
          process.exit(run.exitCode || 1);
        }
        if (pair >= 2) {
          samples[index]!.push((Bun.nanoseconds() - start) / 1e6);
        }
      }
    }
    const medians: [number, number] = [median(samples[0]), median(samples[1])];
    rows.push({
      [scale]: count,
      label: "M",
      elapsed_ms: samples,
      median_ms: medians,
    });
  }

  const resultsPath = join(output, "startup.json");
  writeFileSync(resultsPath, JSON.stringify(rows, null, 2) + "\n");
  plotResults(resultsPath);
}

main();
