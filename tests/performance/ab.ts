#!/usr/bin/env bun
/**
 * Alternating A/B process benchmark: wall time, CPU time, context switches, peak RSS.
 *
 *   bun tests/performance/ab.ts [--rounds <n>] [--json <file>] <baseline-bin> <candidate-bin> -- <args...>
 *
 * CPU time and voluntary context switches (sleeps and wakeups) stand in for
 * energy on hosts without RAPL; they are proxies, not watts. Both binaries get
 * the same arguments and must agree on stdout and exit status. Order flips each
 * round, so drift cancels in the paired ratios. Linux carries the peak RSS of
 * the spawning Bun process across exec, so rssKiB cannot read below ~18 MiB.
 */

const argv = process.argv.slice(2);
const split = argv.indexOf("--");
const head = argv.slice(0, split < 0 ? argv.length : split);
const guest = split < 0 ? [] : argv.slice(split + 1);

function option(name: string): string | undefined {
  const at = head.indexOf(name);
  return at < 0 ? undefined : head.splice(at, 2)[1];
}
const rounds = Number(option("--rounds") ?? 10);
const jsonPath = option("--json");
if (head.length !== 2 || !Number.isInteger(rounds) || rounds < 1) {
  console.error("usage: ab.ts [--rounds <n>] [--json <file>] <baseline-bin> <candidate-bin> -- <args...>");
  process.exit(2);
}

type Sample = { wallMs: number; cpuMs: number; voluntary: number; involuntary: number; rssKiB: number };
const METRICS = ["wallMs", "cpuMs", "voluntary", "involuntary", "rssKiB"] as const;

function run(bin: string): { sample: Sample; output: string } {
  const start = Bun.nanoseconds();
  const child = Bun.spawnSync([bin, ...guest], { stdin: "ignore", stdout: "pipe", stderr: "ignore" });
  const wallMs = (Bun.nanoseconds() - start) / 1e6;
  const usage = child.resourceUsage!;
  return {
    sample: {
      wallMs,
      cpuMs: Number(usage.cpuTime.total) / 1e3,
      voluntary: Number(usage.contextSwitches.voluntary),
      involuntary: Number(usage.contextSwitches.involuntary),
      rssKiB: usage.maxRSS / 1024,
    },
    output: `${child.exitCode}\n${child.stdout.toString()}`,
  };
}

function quantile(values: number[], q: number): number {
  const sorted = values.toSorted((a, b) => a - b);
  const at = (sorted.length - 1) * q;
  const low = Math.floor(at);
  return sorted[low]! + (sorted[Math.ceil(at)]! - sorted[low]!) * (at - low);
}

const samples: [Sample[], Sample[]] = [[], []];
const reference = run(head[0]!).output; // Doubles as the page-cache warmup.
run(head[1]!);
for (let round = 0; round < rounds; round++) {
  for (const side of round % 2 ? [1, 0] : [0, 1]) {
    const { sample, output } = run(head[side]!);
    if (output !== reference) throw new Error(`${head[side]} output differs from the baseline`);
    samples[side]!.push(sample);
  }
}

const summary = Object.fromEntries(
  METRICS.map((metric) => {
    const [base, candidate] = samples.map((side) => side.map((s) => s[metric])) as [number[], number[]];
    const ratios = candidate.map((value, i) => (base[i] ? value / base[i]! : NaN)).filter(Number.isFinite);
    const ratio = ratios.length ? [0.25, 0.5, 0.75].map((q) => quantile(ratios, q)) : null;
    return [metric, { baseline: quantile(base, 0.5), candidate: quantile(candidate, 0.5), ratioQuartiles: ratio }];
  }),
);
console.log(
  `${"metric".padEnd(12)}${"baseline".padStart(12)}${"candidate".padStart(12)}   ratio p50 [p25, p75]  n=${rounds}`,
);
for (const [metric, row] of Object.entries(summary)) {
  const [low, mid, high] = row.ratioQuartiles ?? [NaN, NaN, NaN];
  console.log(
    `${metric.padEnd(12)}${row.baseline.toFixed(2).padStart(12)}${row.candidate.toFixed(2).padStart(12)}   ${mid!.toFixed(3)} [${low!.toFixed(3)}, ${high!.toFixed(3)}]`,
  );
}
if (jsonPath)
  await Bun.write(
    jsonPath,
    `${JSON.stringify({ baseline: head[0], candidate: head[1], args: guest, rounds, summary, samples }, null, 1)}\n`,
  );
