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
  const maxMs = Math.max(
    ...measured.flatMap(([, medians]) => medians),
  );
  const curves: string[] = [];
  const colors = ["#0b579c", "#12754a"] as const;
  for (let index = 0; index < colors.length; index++) {
    const color = colors[index]!;
    const points: string[] = [];
    for (let power = 0; power < measured.length; power++) {
      const [count, medians] = measured[power]!;
      const x = 65 + power * 58;
      const y = 250 - (medians[index]! / maxMs) * 200;
      points.push(`${x},${y}`);
      curves.push(
        `<circle cx="${x}" cy="${y}" r="4" fill="${color}">` +
          `<title>${count} entries, ${medians[index]!.toFixed(3)} ms</title></circle>`,
      );
    }
    curves.push(
      `<polyline points="${points.join(" ")}" fill="none" stroke="${color}"/>`,
    );
  }
  const ticks = Array.from(
    { length: 12 },
    (_, i) =>
      `<text x="${65 + i * 58}" y="273" text-anchor="middle">10^${i}</text>`,
  );
  const svgPath = resultsPath.replace(/\.[^./]+$/, "") + ".svg";
  writeFileSync(
    svgPath,
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 750 300">' +
      `<title>Native guest startup by number of ${axisLabel}</title>` +
      '<text x="20" y="22">Median startup in ms, baseline blue and candidate green</text>' +
      `<text x="12" y="55">${maxMs.toFixed(0)}</text><text x="30" y="250">0</text>` +
      '<path d="M60 50 V250 H720" fill="none" stroke="black"/>' +
      ticks.join("") +
      curves.join("") +
      "</svg>\n",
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
