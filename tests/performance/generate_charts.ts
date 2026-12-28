#!/usr/bin/env bun
/**
 * Generates offline interactive HTML & SVG performance charts for Zine.
 *
 * Reads the saved baseline and optimized E2E JSONs, 1-100B scaling JSONs, and
 * Linux `perf`/`bpftrace` or macOS `sample` folded stacks + syscall summaries,
 * then produces:
 *   - scaling_sweeps.svg              (multi-panel 10^0..10^11 log-log scaling comparison, M/P/N/A)
 *   - e2e_summary.svg                 (wall/instruction speedups, retired insns, binary sizes)
 *   - memory_allocs.svg               (Peak RSS, physical footprint, CountingAllocator counts)
 *   - latency_percentiles.svg         (p50/p90/p95/p99[/p99.9] latency comparison across E2E workloads)
 *   - hw_counters.svg                 (IPC, cache/branch miss rates, page faults & csw when present)
 *   - syscalls_<name>.svg             (top syscall time & call counts when Linux strace/eBPF data present)
 *   - flamegraph_<profile>_{baseline,optimized,diff}.svg (on-CPU and off-CPU auto-discovered)
 *   - index.html                      (self-contained offline interactive dashboard)
 *
 * Usage:
 *   bun tests/performance/generate_charts.ts
 *   bun tests/performance/generate_charts.ts --campaign-dir docs/performance/campaign
 * */

import { existsSync, mkdirSync, readdirSync } from "node:fs";
import { basename, join, resolve } from "node:path";

const REPO_ROOT = resolve(import.meta.dir, "..", "..");

interface SummaryStats {
  n: number;
  min?: number;
  p50?: number;
  p90?: number;
  p95?: number;
  p99?: number;
  p999?: number;
  max?: number;
  mean?: number;
  stdev?: number;
  iqr?: number;
}

interface WorkloadEntry {
  name: string;
  runs: number;
  warmup: number;
  checksums: string[];
  cold: Record<string, number>;
  warm_summary: Record<string, SummaryStats>;
  rates_summary?: Record<string, SummaryStats>;
}

interface AbComparison {
  name: string;
  pairs: number;
  baseline_p50_wall_ms: number;
  optimized_p50_wall_ms: number;
  wall_speedup: number;
  baseline_p50_insns: number;
  optimized_p50_insns: number;
  insns_reduction_pct: number;
  baseline_p50_rss_bytes: number;
  optimized_p50_rss_bytes: number;
  rss_reduction_pct: number;
  paired_wall_ratio_p50: number;
  paired_wall_ratio_iqr: number;
  checksums_match: boolean;
}

interface BinaryInfo {
  path: string;
  bytes: number;
  segments?: Record<string, number>;
  sections?: Record<string, number>;
}

interface E2eReport {
  meta: Record<string, unknown>;
  binaries: Record<string, BinaryInfo>;
  wasmtime_compile_ms: number | null;
  workloads: WorkloadEntry[];
  ab_comparisons?: AbComparison[];
  profiles?: Record<string, unknown>;
}

interface ScalingRow {
  n: number;
  label: "M" | "P" | "N/A";
  p50_ns?: number;
  min_ns?: number;
  max_ns?: number;
  iqr_ns?: number;
  ns_per_op?: number;
  ops_per_sec?: number;
  alloc_count?: number;
  alloc_bytes?: number;
  peak_live_bytes?: number;
  reason?: string;
}

interface ScalingBench {
  title: string;
  unit: string;
  fit: {
    model: string;
    exponent: number;
    fit_range: [number, number];
    holdout_rel_err_pct: number | null;
    assumptions: string;
  };
  rows: ScalingRow[];
}

interface ScalingReport {
  label: string;
  git_rev: string;
  optimize: string;
  timestamp_utc: string;
  benchmarks: Record<string, ScalingBench>;
}

interface FlameNode {
  name: string;
  value: number;
  selfValue: number;
  delta?: number;
  children: Map<string, FlameNode>;
}

const FONT = "-apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, Helvetica, Arial, sans-serif";
const MONO = "ui-monospace, 'SFMono-Regular', Menlo, Monaco, Consolas, monospace";

const COLORS = {
  bg: "#ffffff",
  panelBg: "#f8fafc",
  border: "#cbd5e1",
  grid: "#e2e8f0",
  text: "#0f172a",
  muted: "#475569",
  subtext: "#64748b",
  baseline: "#dc2626",
  baselineLight: "#fca5a5",
  baselineFill: "#ef4444",
  optimized: "#0284c7",
  optimizedLight: "#7dd3fc",
  optimizedFill: "#0ea5e9",
  accent: "#0d9488",
  amber: "#d97706",
  naShade: "#f1f5f9",
};

function escXml(s: string): string {
  return s
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;")
    .replaceAll("'", "&#39;");
}

function fmtNum(v: number, digits = 2): string {
  if (!Number.isFinite(v)) return "-";
  return v.toFixed(digits);
}

function fmtNs(ns: number): string {
  if (ns < 1e3) return `${ns.toFixed(0)} ns`;
  if (ns < 1e6) return `${(ns / 1e3).toFixed(2)} us`;
  if (ns < 1e9) return `${(ns / 1e6).toFixed(2)} ms`;
  if (ns < 60e9) return `${(ns / 1e9).toFixed(2)} s`;
  if (ns < 3600e9) return `${(ns / 60e9).toFixed(1)} min`;
  return `${(ns / 3600e9).toFixed(1)} hr`;
}

function fmtBytes(bytes: number): string {
  if (bytes >= 1024 * 1024) return `${(bytes / (1024 * 1024)).toFixed(2)} MiB`;
  if (bytes >= 1024) return `${(bytes / 1024).toFixed(1)} KiB`;
  return `${bytes} B`;
}

function fmtPower(n: number): string {
  const exp = Math.round(Math.log10(n));
  if (exp === 0) return "1";
  if (exp === 3) return "1K";
  if (exp === 6) return "1M";
  if (exp === 9) return "1B";
  if (exp === 11) return "100B";
  return `10^${exp}`;
}

function niceWorkloadLabel(name: string): string {
  const exact: Record<string, string> = {
    startup_wasm32_wasmtime: "Startup (wasm32)",
    startup_native_path200: "Startup PATH=200",
    cpubench_fixed_wasm32_wasmtime: "CPU Fixed (wasm32)",
    gdi_bench_wasm32_wasmtime: "GDI Blit (wasm32)",
    io_bench_wasm32_wasmtime: "Win32 I/O (wasm32)",
  };
  if (exact[name]) return exact[name]!;
  if (name.startsWith("startup_native_")) return `Startup (${name.slice("startup_native_".length)})`;
  if (name.startsWith("cpubench_fixed_native_")) return `CPU Fixed (${name.slice("cpubench_fixed_native_".length)})`;
  if (name.startsWith("cpubench_fixed_interp_")) return `CPU Interp (${name.slice("cpubench_fixed_interp_".length)})`;
  if (name.startsWith("cpubench_rates_native_")) return `CPU Rates (${name.slice("cpubench_rates_native_".length)})`;
  if (name.startsWith("gdi_bench_native_")) return `GDI Blit (${name.slice("gdi_bench_native_".length)})`;
  if (name.startsWith("io_bench_native_")) return `Win32 I/O (${name.slice("io_bench_native_".length)})`;
  return name;
}

function niceBinaryLabel(key: string): string {
  const map: Record<string, string> = {
    zine_x86_64: "zine.x86_64 (Linux x86_64)",
    zine_x86: "zine.x86 (Linux x86)",
    zine_aarch64_linux: "zine.aarch64-linux (Linux aarch64)",
    zine_aarch64: "zine.aarch64 (macOS native)",
    zine_wasm32: "zine.wasm32.wasm (WASI CLI)",
    zine_wasm32_browser: "zine.wasm32-browser.wasm (Browser + JIT host)",
    zine_wasm64: "zine.wasm64.wasm (WASM64)",
  };
  return map[key] ?? key;
}

function profilerLabel(meta: Record<string, unknown>, fallback = "CPU sampling"): string {
  const osStr = String(meta.os ?? "");
  if (meta.platform === "linux" || osStr.toLowerCase().includes("linux")) {
    return "Linux perf record / bpftrace";
  }
  if (meta.platform === "darwin" || osStr.toLowerCase().includes("darwin")) {
    return "macOS /usr/bin/sample (1 ms)";
  }
  return fallback;
}

function p50Of(w: WorkloadEntry | undefined, key: string): number {
  const s = w?.warm_summary[key];
  return s && typeof s.p50 === "number" ? s.p50 : 0;
}

function statOf(w: WorkloadEntry | undefined, key: string, stat: keyof SummaryStats): number {
  const s = w?.warm_summary[key];
  const v = s ? s[stat] : undefined;
  return typeof v === "number" ? v : 0;
}

function svgHeader(width: number, height: number, title: string): string {
  return (
    `<?xml version="1.0" encoding="UTF-8"?>\n` +
    `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${width} ${height}" width="${width}" height="${height}" role="img" aria-label="${escXml(title)}">\n` +
    `  <title>${escXml(title)}</title>\n` +
    `  <style>\n` +
    `    text { font-family: ${FONT}; fill: ${COLORS.text}; }\n` +
    `    .mono { font-family: ${MONO}; }\n` +
    `    .muted { fill: ${COLORS.muted}; }\n` +
    `    .sub { fill: ${COLORS.subtext}; }\n` +
    `    .frame:hover rect { stroke: #0f172a; stroke-width: 1.2; }\n` +
    `  </style>\n` +
    `  <rect x="0" y="0" width="${width}" height="${height}" fill="${COLORS.bg}"/>\n`
  );
}

/** 1. Multi-panel 10^0..10^11 log-log scaling chart (baseline vs optimized, M vs P vs N/A). */
function renderScalingSweepsSvg(base: ScalingReport, opt: ScalingReport): string {
  const keys = Object.keys(opt.benchmarks);
  const cols = 3;
  const rowsCount = Math.ceil(keys.length / cols);
  const panelW = 430;
  const panelH = 265;
  const gapX = 24;
  const gapY = 24;
  const marginL = 32;
  const marginT = 92;
  const marginB = 36;
  const width = marginL * 2 + cols * panelW + (cols - 1) * gapX;
  const height = marginT + rowsCount * panelH + (rowsCount - 1) * gapY + marginB;

  const out: string[] = [];
  out.push(svgHeader(width, height, "Zine 1 to 100B Scaling Sweeps: Baseline vs Optimized"));
  out.push(
    `  <text x="${marginL}" y="36" font-size="22" font-weight="700">Zine 1 to 100B Scaling Sweeps (ReleaseSafe)</text>`,
  );
  out.push(
    `  <text x="${marginL}" y="58" font-size="13" class="muted">Baseline (${escXml(base.git_rev.slice(0, 7))}) vs Optimized (${escXml(opt.git_rev.slice(0, 7))}) across ${keys.length} core subsystems. Solid line + filled circle = Measured (M); dashed line + hollow diamond = Projected (P); shaded region = N/A.</text>`,
  );

  // Legend
  const lx = marginL;
  const ly = 76;
  out.push(`  <line x1="${lx}" y1="${ly}" x2="${lx + 24}" y2="${ly}" stroke="${COLORS.baseline}" stroke-width="2.5"/>`);
  out.push(`  <circle cx="${lx + 12}" cy="${ly}" r="3.5" fill="${COLORS.baseline}"/>`);
  out.push(`  <text x="${lx + 30}" y="${ly + 4}" font-size="12" class="muted">Baseline (M)</text>`);

  out.push(
    `  <line x1="${lx + 126}" y1="${ly}" x2="${lx + 150}" y2="${ly}" stroke="${COLORS.baseline}" stroke-width="2" stroke-dasharray="4 3"/>`,
  );
  out.push(`  <text x="${lx + 156}" y="${ly + 4}" font-size="12" class="muted">Baseline (P)</text>`);

  out.push(
    `  <line x1="${lx + 250}" y1="${ly}" x2="${lx + 274}" y2="${ly}" stroke="${COLORS.optimized}" stroke-width="2.5"/>`,
  );
  out.push(`  <circle cx="${lx + 262}" cy="${ly}" r="3.5" fill="${COLORS.optimized}"/>`);
  out.push(`  <text x="${lx + 280}" y="${ly + 4}" font-size="12" class="muted">Optimized (M)</text>`);

  out.push(
    `  <line x1="${lx + 388}" y1="${ly}" x2="${lx + 412}" y2="${ly}" stroke="${COLORS.optimized}" stroke-width="2" stroke-dasharray="4 3"/>`,
  );
  out.push(`  <text x="${lx + 418}" y="${ly + 4}" font-size="12" class="muted">Optimized (P)</text>`);

  out.push(
    `  <rect x="${lx + 522}" y="${ly - 7}" width="16" height="12" fill="${COLORS.naShade}" stroke="${COLORS.border}"/>`,
  );
  out.push(`  <text x="${lx + 544}" y="${ly + 4}" font-size="12" class="muted">N/A domain bound</text>`);

  for (let idx = 0; idx < keys.length; idx++) {
    const key = keys[idx]!;
    const ob = opt.benchmarks[key]!;
    const bb = base.benchmarks[key];
    const col = idx % cols;
    const row = Math.floor(idx / cols);
    const px = marginL + col * (panelW + gapX);
    const py = marginT + row * (panelH + gapY);

    out.push(
      `  <rect x="${px}" y="${py}" width="${panelW}" height="${panelH}" rx="8" fill="${COLORS.panelBg}" stroke="${COLORS.border}"/>`,
    );

    // Find max measured point speedup
    const optM = ob.rows.filter((r) => r.label === "M" && typeof r.p50_ns === "number");
    const baseM = (bb?.rows ?? []).filter((r) => r.label === "M" && typeof r.p50_ns === "number");
    const topOpt = optM[optM.length - 1];
    const topBase = baseM.find((r) => topOpt && r.n === topOpt.n);
    let badgeText = "";
    let badgeColor = COLORS.accent;
    if (topOpt && topBase && topOpt.p50_ns && topBase.p50_ns) {
      const sp = topBase.p50_ns / topOpt.p50_ns;
      badgeText = `${sp >= 10 ? sp.toFixed(1) : sp.toFixed(2)}x @ ${fmtPower(topOpt.n)}`;
      badgeColor = sp >= 1.05 ? COLORS.accent : COLORS.muted;
    }

    out.push(`  <text x="${px + 12}" y="${py + 21}" font-size="12.5" font-weight="700">${escXml(ob.title)}</text>`);
    if (badgeText) {
      const bw = Math.max(84, badgeText.length * 6.8 + 14);
      out.push(
        `  <rect x="${px + panelW - bw - 10}" y="${py + 8}" width="${bw.toFixed(0)}" height="19" rx="9" fill="${badgeColor}"/>`,
      );
      out.push(
        `  <text x="${(px + panelW - bw / 2 - 10).toFixed(1)}" y="${py + 21}" font-size="10.5" font-weight="700" text-anchor="middle" fill="#ffffff">${escXml(badgeText)}</text>`,
      );
    }

    // Plot box
    const plotL = px + 56;
    const plotR = px + panelW - 16;
    const plotT = py + 36;
    const plotB = py + panelH - 44;
    const plotW = plotR - plotL;
    const plotH = plotB - plotT;

    out.push(
      `  <rect x="${plotL}" y="${plotT}" width="${plotW}" height="${plotH}" fill="#ffffff" stroke="${COLORS.grid}"/>`,
    );

    // Gather all valid y values (M and P) across baseline and optimized
    const allY: number[] = [];
    for (const r of [...ob.rows, ...(bb?.rows ?? [])]) {
      if ((r.label === "M" || r.label === "P") && typeof r.p50_ns === "number" && r.p50_ns > 0) {
        allY.push(r.p50_ns);
      }
    }
    const minExpY = Math.floor(Math.log10(Math.max(1, Math.min(...allY))));
    const maxExpY = Math.ceil(Math.log10(Math.max(10, Math.max(...allY))));
    const spanY = Math.max(1, maxExpY - minExpY);

    const xOf = (n: number): number => plotL + (Math.log10(n) / 11) * plotW;
    const yOf = (ns: number): number => {
      const lyVal = Math.log10(Math.max(ns, 1));
      return plotB - ((lyVal - minExpY) / spanY) * plotH;
    };

    // Shade N/A upper region if applicable
    const firstUpperNa = ob.rows.find((r) => r.label === "N/A" && r.n > 10);
    if (firstUpperNa) {
      const naX = xOf(firstUpperNa.n) - plotW / 22;
      const sx = Math.max(plotL, naX);
      out.push(
        `  <rect x="${sx.toFixed(1)}" y="${plotT}" width="${(plotR - sx).toFixed(1)}" height="${plotH}" fill="${COLORS.naShade}"/>`,
      );
      out.push(
        `  <text x="${((sx + plotR) / 2).toFixed(1)}" y="${plotT + 14}" font-size="9.5" text-anchor="middle" class="sub">N/A</text>`,
      );
    }

    // X grid & labels (10^0, 10^3, 10^6, 10^9, 10^11)
    for (const exp of [0, 3, 6, 9, 11]) {
      const gx = plotL + (exp / 11) * plotW;
      out.push(
        `  <line x1="${gx.toFixed(1)}" y1="${plotT}" x2="${gx.toFixed(1)}" y2="${plotB}" stroke="${COLORS.grid}" stroke-width="1"/>`,
      );
      out.push(
        `  <text x="${gx.toFixed(1)}" y="${plotB + 14}" font-size="9.5" text-anchor="middle" class="sub">${fmtPower(10 ** exp)}</text>`,
      );
    }

    // Y grid & labels (up to 5 ticks)
    const stepY = spanY <= 5 ? 1 : spanY <= 10 ? 2 : 3;
    for (let e = minExpY; e <= maxExpY; e += stepY) {
      const gy = plotB - ((e - minExpY) / spanY) * plotH;
      out.push(
        `  <line x1="${plotL}" y1="${gy.toFixed(1)}" x2="${plotR}" y2="${gy.toFixed(1)}" stroke="${COLORS.grid}" stroke-width="1"/>`,
      );
      const tickLbl =
        e < 3 ? `10^${e}ns` : e === 3 ? "1us" : e === 6 ? "1ms" : e === 9 ? "1s" : e === 12 ? "10^3s" : `10^${e}ns`;
      out.push(
        `  <text x="${plotL - 5}" y="${(gy + 3).toFixed(1)}" font-size="9" text-anchor="end" class="sub">${tickLbl}</text>`,
      );
    }

    // Helper to plot series (solid for M, dashed for P connecting from last M)
    const plotSeries = (rows: ScalingRow[], stroke: string): void => {
      const mPts = rows.filter((r) => r.label === "M" && typeof r.p50_ns === "number");
      const pPts = rows.filter((r) => r.label === "P" && typeof r.p50_ns === "number");
      if (mPts.length >= 2) {
        const d = mPts
          .map((r, i) => `${i === 0 ? "M" : "L"}${xOf(r.n).toFixed(1)},${yOf(r.p50_ns!).toFixed(1)}`)
          .join(" ");
        out.push(`  <path d="${d}" fill="none" stroke="${stroke}" stroke-width="2.2"/>`);
      }
      if (pPts.length >= 1) {
        const chain = mPts.length > 0 ? [mPts[mPts.length - 1]!, ...pPts] : pPts;
        if (chain.length >= 2) {
          const d = chain
            .map((r, i) => `${i === 0 ? "M" : "L"}${xOf(r.n).toFixed(1)},${yOf(r.p50_ns!).toFixed(1)}`)
            .join(" ");
          out.push(
            `  <path d="${d}" fill="none" stroke="${stroke}" stroke-width="1.8" stroke-dasharray="4 3" opacity="0.85"/>`,
          );
        }
      }
      for (const r of mPts) {
        const cx = xOf(r.n).toFixed(1);
        const cy = yOf(r.p50_ns!).toFixed(1);
        out.push(
          `  <circle cx="${cx}" cy="${cy}" r="3" fill="${stroke}"><title>${escXml(ob.title)} N=${r.n} (M): ${fmtNs(r.p50_ns!)}</title></circle>`,
        );
      }
      for (const r of pPts) {
        const cx = xOf(r.n);
        const cy = yOf(r.p50_ns!);
        const pts = `${cx.toFixed(1)},${(cy - 3.2).toFixed(1)} ${(cx + 3.2).toFixed(1)},${cy.toFixed(1)} ${cx.toFixed(1)},${(cy + 3.2).toFixed(1)} ${(cx - 3.2).toFixed(1)},${cy.toFixed(1)}`;
        out.push(
          `  <polygon points="${pts}" fill="#ffffff" stroke="${stroke}" stroke-width="1.3"><title>${escXml(ob.title)} N=${r.n} (P): ${fmtNs(r.p50_ns!)}</title></polygon>`,
        );
      }
    };

    if (bb) plotSeries(bb.rows, COLORS.baseline);
    plotSeries(ob.rows, COLORS.optimized);

    // Footer metadata line
    const foot = `unit: ${ob.unit} | opt b=${ob.fit.exponent.toFixed(2)}${bb ? ` (base b=${bb.fit.exponent.toFixed(2)})` : ""}`;
    out.push(`  <text x="${px + 12}" y="${py + panelH - 12}" font-size="10" class="muted">${escXml(foot)}</text>`);
  }

  out.push("</svg>\n");
  return out.join("\n");
}

/** 2. E2E Speedup, Retired Instructions, and Binary Size Summary SVG. */
function renderE2eSummarySvg(base: E2eReport, opt: E2eReport): string {
  const width = 1240;
  const height = 780;
  const out: string[] = [];
  out.push(svgHeader(width, height, "Zine End-to-End Speedup, Retired Instructions, and Binary Sizes"));

  out.push(
    `  <text x="32" y="38" font-size="22" font-weight="700">End-to-End Workload Gains &amp; Binary Size Reduction</text>`,
  );
  out.push(
    `  <text x="32" y="60" font-size="13" class="muted">Baseline (${escXml(String(base.meta.git_short ?? "baseline"))}) vs Optimized (${escXml(String(opt.meta.git_short ?? "optimized"))}) on ${escXml(String(opt.meta.cpu ?? "host"))} (${escXml(String(opt.meta.os ?? ""))}).</text>`,
  );

  // Build aligned workload rows
  const baseByName = new Map(base.workloads.map((w) => [w.name, w]));
  const abByName = new Map((opt.ab_comparisons ?? []).map((a) => [a.name, a]));
  const rows = opt.workloads
    .filter((w) => !w.name.startsWith("cpubench_rates_") && baseByName.has(w.name))
    .map((w) => {
      const b = baseByName.get(w.name)!;
      const ab = abByName.get(w.name);
      const baseWall = ab ? ab.baseline_p50_wall_ms : p50Of(b, "wall_ms");
      const optWall = ab ? ab.optimized_p50_wall_ms : p50Of(w, "wall_ms");
      const baseIns = ab ? ab.baseline_p50_insns : p50Of(b, "instructions_retired");
      const optIns = ab ? ab.optimized_p50_insns : p50Of(w, "instructions_retired");
      return {
        name: w.name,
        label: niceWorkloadLabel(w.name),
        baseWall,
        optWall,
        wallSpeedup: optWall > 0 ? baseWall / optWall : 1,
        baseIns,
        optIns,
        insSpeedup: optIns > 0 ? baseIns / optIns : 1,
        fromAb: Boolean(ab),
      };
    });

  // Panel A (top-left): Speedup bars (Wall time & Retired Instructions)
  const paX = 32;
  const paY = 84;
  const paW = 580;
  const paH = 380;
  out.push(
    `  <rect x="${paX}" y="${paY}" width="${paW}" height="${paH}" rx="8" fill="${COLORS.panelBg}" stroke="${COLORS.border}"/>`,
  );
  out.push(
    `  <text x="${paX + 16}" y="${paY + 26}" font-size="14.5" font-weight="700">A. Speedup Factor (higher is better)</text>`,
  );
  out.push(`  <rect x="${paX + 340}" y="${paY + 14}" width="12" height="10" fill="${COLORS.optimizedFill}"/>`);
  out.push(`  <text x="${paX + 358}" y="${paY + 23}" font-size="11" class="muted">Wall time</text>`);
  out.push(`  <rect x="${paX + 430}" y="${paY + 14}" width="12" height="10" fill="${COLORS.accent}"/>`);
  out.push(`  <text x="${paX + 448}" y="${paY + 23}" font-size="11" class="muted">Insns retired</text>`);

  const maxSp = Math.max(3.5, ...rows.flatMap((r) => [r.wallSpeedup, r.insSpeedup])) * 1.15;
  const barLeftA = paX + 185;
  const barW_A = paW - 245;
  const rowStepA = (paH - 70) / Math.max(1, rows.length);

  // 1.0x reference line
  const x1A = barLeftA + (1.0 / maxSp) * barW_A;
  out.push(
    `  <line x1="${x1A.toFixed(1)}" y1="${paY + 42}" x2="${x1A.toFixed(1)}" y2="${paY + paH - 20}" stroke="${COLORS.muted}" stroke-dasharray="3 3" stroke-width="1"/>`,
  );
  out.push(
    `  <text x="${x1A.toFixed(1)}" y="${paY + paH - 6}" font-size="10" text-anchor="middle" class="sub">1.0x</text>`,
  );

  for (let i = 0; i < rows.length; i++) {
    const r = rows[i]!;
    const ry = paY + 48 + i * rowStepA;
    out.push(
      `  <text x="${barLeftA - 10}" y="${(ry + 15).toFixed(1)}" font-size="11.5" text-anchor="end">${escXml(r.label)}</text>`,
    );
    const wWall = Math.max(2, (r.wallSpeedup / maxSp) * barW_A);
    const wIns = Math.max(2, (r.insSpeedup / maxSp) * barW_A);
    out.push(
      `  <rect x="${barLeftA}" y="${ry.toFixed(1)}" width="${wWall.toFixed(1)}" height="12" rx="2" fill="${COLORS.optimizedFill}"/>`,
    );
    out.push(
      `  <text x="${(barLeftA + wWall + 6).toFixed(1)}" y="${(ry + 10).toFixed(1)}" font-size="10.5" font-weight="600">${r.wallSpeedup.toFixed(2)}x</text>`,
    );
    out.push(
      `  <rect x="${barLeftA}" y="${(ry + 15).toFixed(1)}" width="${wIns.toFixed(1)}" height="12" rx="2" fill="${COLORS.accent}"/>`,
    );
    out.push(
      `  <text x="${(barLeftA + wIns + 6).toFixed(1)}" y="${(ry + 25).toFixed(1)}" font-size="10.5" font-weight="600" fill="${COLORS.accent}">${r.insSpeedup.toFixed(2)}x</text>`,
    );
  }

  // Panel B (top-right): Retired instructions before vs after (millions)
  const pbX = 632;
  const pbY = 84;
  const pbW = 576;
  const pbH = 380;
  out.push(
    `  <rect x="${pbX}" y="${pbY}" width="${pbW}" height="${pbH}" rx="8" fill="${COLORS.panelBg}" stroke="${COLORS.border}"/>`,
  );
  out.push(
    `  <text x="${pbX + 16}" y="${pbY + 26}" font-size="14.5" font-weight="700">B. Retired Instructions (Millions, lower is better)</text>`,
  );
  out.push(`  <rect x="${pbX + 390}" y="${pbY + 14}" width="12" height="10" fill="${COLORS.baselineFill}"/>`);
  out.push(`  <text x="${pbX + 408}" y="${pbY + 23}" font-size="11" class="muted">Baseline</text>`);
  out.push(`  <rect x="${pbX + 474}" y="${pbY + 14}" width="12" height="10" fill="${COLORS.optimizedFill}"/>`);
  out.push(`  <text x="${pbX + 492}" y="${pbY + 23}" font-size="11" class="muted">Optimized</text>`);

  const maxInsM = Math.max(100, ...rows.flatMap((r) => [r.baseIns / 1e6, r.optIns / 1e6])) * 1.15;
  const barLeftB = pbX + 185;
  const barW_B = pbW - 265;
  for (let i = 0; i < rows.length; i++) {
    const r = rows[i]!;
    const ry = pbY + 48 + i * rowStepA;
    out.push(
      `  <text x="${barLeftB - 10}" y="${(ry + 15).toFixed(1)}" font-size="11.5" text-anchor="end">${escXml(r.label)}</text>`,
    );
    const bM = r.baseIns / 1e6;
    const oM = r.optIns / 1e6;
    const wb = Math.max(2, (bM / maxInsM) * barW_B);
    const wo = Math.max(2, (oM / maxInsM) * barW_B);
    out.push(
      `  <rect x="${barLeftB}" y="${ry.toFixed(1)}" width="${wb.toFixed(1)}" height="12" rx="2" fill="${COLORS.baselineFill}" opacity="0.85"/>`,
    );
    out.push(
      `  <text x="${(barLeftB + wb + 6).toFixed(1)}" y="${(ry + 10).toFixed(1)}" font-size="10.5" class="muted">${bM.toFixed(1)}M</text>`,
    );
    out.push(
      `  <rect x="${barLeftB}" y="${(ry + 15).toFixed(1)}" width="${wo.toFixed(1)}" height="12" rx="2" fill="${COLORS.optimizedFill}"/>`,
    );
    const pctDrop = bM > 0 ? ((bM - oM) / bM) * 100 : 0;
    out.push(
      `  <text x="${(barLeftB + wo + 6).toFixed(1)}" y="${(ry + 25).toFixed(1)}" font-size="10.5" font-weight="600">${oM.toFixed(1)}M (-${pctDrop.toFixed(1)}%)</text>`,
    );
  }

  // Panel C (bottom full-width): Binary sizes before vs after
  const pcX = 32;
  const pcY = 486;
  const pcW = 1176;
  const pcH = 262;
  out.push(
    `  <rect x="${pcX}" y="${pcY}" width="${pcW}" height="${pcH}" rx="8" fill="${COLORS.panelBg}" stroke="${COLORS.border}"/>`,
  );
  out.push(
    `  <text x="${pcX + 16}" y="${pcY + 26}" font-size="14.5" font-weight="700">C. Shipped Binary Sizes (ReleaseSafe, stripped)</text>`,
  );

  const binEntries = Object.keys(opt.binaries)
    .filter((k) => Boolean(base.binaries[k] && opt.binaries[k]))
    .map((key) => ({ key, label: niceBinaryLabel(key) }));

  const maxBytes =
    Math.max(1, ...binEntries.flatMap((e) => [base.binaries[e.key]!.bytes, opt.binaries[e.key]!.bytes])) * 1.12;
  const barLeftC = pcX + 310;
  const barW_C = pcW - 560;
  const rowStepC = (pcH - 64) / Math.max(1, binEntries.length);

  for (let i = 0; i < binEntries.length; i++) {
    const e = binEntries[i]!;
    const bB = base.binaries[e.key]!.bytes;
    const oB = opt.binaries[e.key]!.bytes;
    const deltaB = oB - bB;
    const pct = bB > 0 ? (deltaB / bB) * 100 : 0;
    const ry = pcY + 50 + i * rowStepC;
    out.push(
      `  <text x="${barLeftC - 14}" y="${(ry + 22).toFixed(1)}" font-size="12.5" font-weight="600" text-anchor="end">${escXml(e.label)}</text>`,
    );
    const wb = (bB / maxBytes) * barW_C;
    const wo = (oB / maxBytes) * barW_C;
    out.push(
      `  <rect x="${barLeftC}" y="${ry.toFixed(1)}" width="${wb.toFixed(1)}" height="16" rx="3" fill="${COLORS.baselineFill}" opacity="0.85"/>`,
    );
    out.push(
      `  <text x="${(barLeftC + wb + 10).toFixed(1)}" y="${(ry + 12).toFixed(1)}" font-size="11.5" class="muted">${fmtBytes(bB)} (${bB.toLocaleString()} B)</text>`,
    );
    out.push(
      `  <rect x="${barLeftC}" y="${(ry + 20).toFixed(1)}" width="${wo.toFixed(1)}" height="16" rx="3" fill="${COLORS.optimizedFill}"/>`,
    );
    out.push(
      `  <text x="${(barLeftC + wo + 10).toFixed(1)}" y="${(ry + 32).toFixed(1)}" font-size="11.5" font-weight="700" fill="${COLORS.accent}">${fmtBytes(oB)} (${deltaB >= 0 ? "+" : ""}${(deltaB / 1024).toFixed(0)} KiB, ${pct.toFixed(1)}%)</text>`,
    );
  }

  out.push("</svg>\n");
  return out.join("\n");
}

/** 3. Memory (Peak RSS + Footprint) and CountingAllocator Allocations SVG. */
function renderMemoryAllocsSvg(
  e2eBase: E2eReport,
  e2eOpt: E2eReport,
  scBase: ScalingReport,
  scOpt: ScalingReport,
): string {
  const width = 1240;
  const height = 560;
  const out: string[] = [];
  out.push(svgHeader(width, height, "Zine Peak RSS, Physical Footprint, and Heap Allocation Reductions"));
  out.push(
    `  <text x="32" y="38" font-size="22" font-weight="700">Memory Footprint &amp; Heap Allocation Reductions</text>`,
  );
  const rssSource = String(
    e2eOpt.meta.counters ?? (e2eOpt.meta.platform === "linux" ? "GNU /usr/bin/time -v" : "macOS /usr/bin/time -l"),
  );
  out.push(
    `  <text x="32" y="60" font-size="13" class="muted">Process peak RSS (${escXml(rssSource)}) and per-operation heap allocation counts (CountingAllocator at top measured scale).</text>`,
  );

  // Panel A: Peak RSS (MiB)
  const paX = 32;
  const paY = 84;
  const paW = 580;
  const paH = 440;
  out.push(
    `  <rect x="${paX}" y="${paY}" width="${paW}" height="${paH}" rx="8" fill="${COLORS.panelBg}" stroke="${COLORS.border}"/>`,
  );
  out.push(
    `  <text x="${paX + 16}" y="${paY + 26}" font-size="14.5" font-weight="700">A. Peak Process RSS (MiB, lower is better)</text>`,
  );
  out.push(`  <rect x="${paX + 390}" y="${paY + 14}" width="12" height="10" fill="${COLORS.baselineFill}"/>`);
  out.push(`  <text x="${paX + 408}" y="${paY + 23}" font-size="11" class="muted">Baseline</text>`);
  out.push(`  <rect x="${paX + 474}" y="${paY + 14}" width="12" height="10" fill="${COLORS.optimizedFill}"/>`);
  out.push(`  <text x="${paX + 492}" y="${paY + 23}" font-size="11" class="muted">Optimized</text>`);

  const baseByName = new Map(e2eBase.workloads.map((w) => [w.name, w]));
  const rssRows = e2eOpt.workloads
    .filter((w) => !w.name.startsWith("cpubench_rates_") && baseByName.has(w.name))
    .map((w) => {
      const b = baseByName.get(w.name)!;
      const bMiB = p50Of(b, "max_rss_bytes") / (1024 * 1024);
      const oMiB = p50Of(w, "max_rss_bytes") / (1024 * 1024);
      const pct = bMiB > 0 ? ((bMiB - oMiB) / bMiB) * 100 : 0;
      return { label: niceWorkloadLabel(w.name), bMiB, oMiB, pct };
    });

  const maxMiB = Math.max(180, ...rssRows.flatMap((r) => [r.bMiB, r.oMiB])) * 1.15;
  const barLeftA = paX + 185;
  const barW_A = paW - 285;
  const stepA = (paH - 64) / Math.max(1, rssRows.length);

  for (let i = 0; i < rssRows.length; i++) {
    const r = rssRows[i]!;
    const ry = paY + 50 + i * stepA;
    out.push(
      `  <text x="${barLeftA - 10}" y="${(ry + 17).toFixed(1)}" font-size="11.5" text-anchor="end">${escXml(r.label)}</text>`,
    );
    const wb = Math.max(2, (r.bMiB / maxMiB) * barW_A);
    const wo = Math.max(2, (r.oMiB / maxMiB) * barW_A);
    out.push(
      `  <rect x="${barLeftA}" y="${ry.toFixed(1)}" width="${wb.toFixed(1)}" height="13" rx="2" fill="${COLORS.baselineFill}" opacity="0.85"/>`,
    );
    out.push(
      `  <text x="${(barLeftA + wb + 6).toFixed(1)}" y="${(ry + 10.5).toFixed(1)}" font-size="10.5" class="muted">${r.bMiB.toFixed(1)} MiB</text>`,
    );
    out.push(
      `  <rect x="${barLeftA}" y="${(ry + 16).toFixed(1)}" width="${wo.toFixed(1)}" height="13" rx="2" fill="${COLORS.optimizedFill}"/>`,
    );
    out.push(
      `  <text x="${(barLeftA + wo + 6).toFixed(1)}" y="${(ry + 26.5).toFixed(1)}" font-size="10.5" font-weight="700" fill="${COLORS.accent}">${r.oMiB.toFixed(1)} MiB (-${r.pct.toFixed(1)}%)</text>`,
    );
  }

  // Panel B: CountingAllocator Heap Allocations (log10 scale)
  const pbX = 632;
  const pbY = 84;
  const pbW = 576;
  const pbH = 440;
  out.push(
    `  <rect x="${pbX}" y="${pbY}" width="${pbW}" height="${pbH}" rx="8" fill="${COLORS.panelBg}" stroke="${COLORS.border}"/>`,
  );
  out.push(
    `  <text x="${pbX + 16}" y="${pbY + 26}" font-size="14.5" font-weight="700">B. Heap Allocation Count at Max Measured Scale (log10)</text>`,
  );

  const allocRows = Object.keys(scOpt.benchmarks)
    .filter((k) => scBase.benchmarks[k] && scOpt.benchmarks[k])
    .map((k) => {
      const bm = scBase.benchmarks[k]!.rows.filter((r) => r.label === "M");
      const om = scOpt.benchmarks[k]!.rows.filter((r) => r.label === "M");
      const topB = bm[bm.length - 1];
      const topO = om[om.length - 1];
      return {
        label: topO ? `${k} (${fmtPower(topO.n)})` : k,
        baseAllocs: topB?.alloc_count ?? 0,
        optAllocs: topO?.alloc_count ?? 0,
        baseBytes: topB?.alloc_bytes ?? 0,
        optBytes: topO?.alloc_bytes ?? 0,
      };
    })
    .filter((r) => r.baseAllocs > 0 || r.optAllocs > 0)
    .sort((a, b) => Math.max(b.baseAllocs, b.optAllocs) - Math.max(a.baseAllocs, a.optAllocs))
    .slice(0, 8);

  const maxLog = Math.ceil(Math.log10(Math.max(100, ...allocRows.flatMap((r) => [r.baseAllocs, r.optAllocs]))));
  const barLeftB = pbX + 175;
  const barW_B = pbW - 315;
  const stepB = (pbH - 80) / Math.max(1, allocRows.length);

  for (let e = 0; e <= maxLog; e++) {
    const gx = barLeftB + (e / maxLog) * barW_B;
    out.push(
      `  <line x1="${gx.toFixed(1)}" y1="${pbY + 46}" x2="${gx.toFixed(1)}" y2="${pbY + pbH - 28}" stroke="${COLORS.grid}"/>`,
    );
    out.push(
      `  <text x="${gx.toFixed(1)}" y="${pbY + pbH - 12}" font-size="10" text-anchor="middle" class="sub">10^${e}</text>`,
    );
  }

  for (let i = 0; i < allocRows.length; i++) {
    const r = allocRows[i]!;
    const ry = pbY + 56 + i * stepB;
    out.push(
      `  <text x="${barLeftB - 10}" y="${(ry + 20).toFixed(1)}" font-size="11.5" text-anchor="end">${escXml(r.label)}</text>`,
    );
    const wb = r.baseAllocs > 0 ? Math.max(4, (Math.log10(r.baseAllocs) / maxLog) * barW_B) : 2;
    const wo = r.optAllocs > 0 ? Math.max(4, (Math.log10(r.optAllocs) / maxLog) * barW_B) : 2;
    out.push(
      `  <rect x="${barLeftB}" y="${ry.toFixed(1)}" width="${wb.toFixed(1)}" height="15" rx="2" fill="${COLORS.baselineFill}" opacity="0.85"/>`,
    );
    out.push(
      `  <text x="${(barLeftB + wb + 6).toFixed(1)}" y="${(ry + 11.5).toFixed(1)}" font-size="10.5" class="muted">${r.baseAllocs.toLocaleString()} (${fmtBytes(r.baseBytes)})</text>`,
    );
    out.push(
      `  <rect x="${barLeftB}" y="${(ry + 19).toFixed(1)}" width="${wo.toFixed(1)}" height="15" rx="2" fill="${COLORS.optimizedFill}"/>`,
    );
    const ratio = r.optAllocs > 0 ? r.baseAllocs / r.optAllocs : 0;
    const ratioStr = ratio >= 1.5 ? ` (${ratio >= 10 ? Math.round(ratio) : ratio.toFixed(1)}x fewer)` : "";
    out.push(
      `  <text x="${(barLeftB + wo + 6).toFixed(1)}" y="${(ry + 30.5).toFixed(1)}" font-size="10.5" font-weight="700" fill="${COLORS.accent}">${r.optAllocs.toLocaleString()} (${fmtBytes(r.optBytes)})${ratioStr}</text>`,
    );
  }

  out.push("</svg>\n");
  return out.join("\n");
}

/** 4. Latency Percentiles (p50 / p90 / p95 / p99 [/ p99.9]) before vs after SVG. */
function renderLatencyPercentilesSvg(base: E2eReport, opt: E2eReport): string {
  const width = 1200;
  const baseByName = new Map(base.workloads.map((w) => [w.name, w]));
  const rows = opt.workloads
    .filter((w) => !w.name.startsWith("cpubench_rates_") && baseByName.has(w.name))
    .map((w) => {
      const b = baseByName.get(w.name)!;
      return {
        label: niceWorkloadLabel(w.name),
        runs: w.runs,
        b50: statOf(b, "wall_ms", "p50"),
        b90: statOf(b, "wall_ms", "p90"),
        b95: statOf(b, "wall_ms", "p95"),
        b99: statOf(b, "wall_ms", "p99"),
        b999: statOf(b, "wall_ms", "p999"),
        o50: statOf(w, "wall_ms", "p50"),
        o90: statOf(w, "wall_ms", "p90"),
        o95: statOf(w, "wall_ms", "p95"),
        o99: statOf(w, "wall_ms", "p99"),
        o999: statOf(w, "wall_ms", "p999"),
        oIqr: statOf(w, "wall_ms", "iqr"),
      };
    });
  const has999 = rows.some((r) => r.b999 > 0 || r.o999 > 0);
  const height = Math.max(470, 160 + rows.length * 46);
  const out: string[] = [];
  out.push(svgHeader(width, height, "Zine E2E Wall-Time Latency Percentiles (p50, p90, p95, p99)"));
  out.push(
    `  <text x="32" y="38" font-size="22" font-weight="700">End-to-End Wall-Time Latency Distribution (p50 / p90 / p95 / p99${has999 ? " / p99.9" : ""})</text>`,
  );
  out.push(
    `  <text x="32" y="60" font-size="13" class="muted">Filled circle = p50; thick bar = p50..p95 (tick at p90); thin whisker = p95..${has999 ? "p99.9" : "p99"}. Warm runs on ${escXml(String(opt.meta.cpu ?? "host"))}.</text>`,
  );

  // Legend
  out.push(`  <circle cx="42" cy="82" r="5" fill="${COLORS.baseline}"/>`);
  out.push(`  <text x="54" y="86" font-size="12" class="muted">Baseline</text>`);
  out.push(`  <circle cx="152" cy="82" r="5" fill="${COLORS.optimized}"/>`);
  out.push(`  <text x="164" y="86" font-size="12" class="muted">Optimized</text>`);

  const plotL = 220;
  const plotR = width - 270;
  const plotT = 104;
  const plotB = height - 46;
  const plotW = plotR - plotL;
  const maxMs = Math.max(100, ...rows.flatMap((r) => [r.b999 || r.b99, r.o999 || r.o99])) * 1.1;

  out.push(
    `  <rect x="${plotL}" y="${plotT}" width="${plotW}" height="${plotB - plotT}" fill="${COLORS.panelBg}" stroke="${COLORS.border}"/>`,
  );

  const ticks = 6;
  for (let t = 0; t <= ticks; t++) {
    const val = (maxMs / ticks) * t;
    const gx = plotL + (val / maxMs) * plotW;
    out.push(
      `  <line x1="${gx.toFixed(1)}" y1="${plotT}" x2="${gx.toFixed(1)}" y2="${plotB}" stroke="${COLORS.grid}"/>`,
    );
    out.push(
      `  <text x="${gx.toFixed(1)}" y="${plotB + 18}" font-size="11" text-anchor="middle" class="sub">${val.toFixed(0)} ms</text>`,
    );
  }

  const xOf = (ms: number): number => plotL + (ms / maxMs) * plotW;
  const step = (plotB - plotT - 20) / Math.max(1, rows.length);

  for (let i = 0; i < rows.length; i++) {
    const r = rows[i]!;
    const cyB = plotT + 22 + i * step;
    const cyO = cyB + 15;
    out.push(
      `  <text x="${plotL - 12}" y="${(cyB + 11).toFixed(1)}" font-size="12" font-weight="600" text-anchor="end">${escXml(r.label)} (n=${r.runs})</text>`,
    );

    const bTop = r.b999 || r.b99;
    const oTop = r.o999 || r.o99;
    // Baseline whisker
    out.push(
      `  <line x1="${xOf(r.b50).toFixed(1)}" y1="${cyB.toFixed(1)}" x2="${xOf(bTop).toFixed(1)}" y2="${cyB.toFixed(1)}" stroke="${COLORS.baselineLight}" stroke-width="2"/>`,
    );
    out.push(
      `  <line x1="${xOf(r.b50).toFixed(1)}" y1="${cyB.toFixed(1)}" x2="${xOf(r.b95).toFixed(1)}" y2="${cyB.toFixed(1)}" stroke="${COLORS.baseline}" stroke-width="4.5"/>`,
    );
    if (r.b90 > 0) {
      out.push(
        `  <line x1="${xOf(r.b90).toFixed(1)}" y1="${(cyB - 4).toFixed(1)}" x2="${xOf(r.b90).toFixed(1)}" y2="${(cyB + 4).toFixed(1)}" stroke="#ffffff" stroke-width="1.4"/>`,
      );
    }
    out.push(`  <circle cx="${xOf(r.b50).toFixed(1)}" cy="${cyB.toFixed(1)}" r="4.5" fill="${COLORS.baseline}"/>`);
    out.push(`  <circle cx="${xOf(bTop).toFixed(1)}" cy="${cyB.toFixed(1)}" r="2.5" fill="${COLORS.baseline}"/>`);

    // Optimized whisker
    out.push(
      `  <line x1="${xOf(r.o50).toFixed(1)}" y1="${cyO.toFixed(1)}" x2="${xOf(oTop).toFixed(1)}" y2="${cyO.toFixed(1)}" stroke="${COLORS.optimizedLight}" stroke-width="2"/>`,
    );
    out.push(
      `  <line x1="${xOf(r.o50).toFixed(1)}" y1="${cyO.toFixed(1)}" x2="${xOf(r.o95).toFixed(1)}" y2="${cyO.toFixed(1)}" stroke="${COLORS.optimized}" stroke-width="4.5"/>`,
    );
    if (r.o90 > 0) {
      out.push(
        `  <line x1="${xOf(r.o90).toFixed(1)}" y1="${(cyO - 4).toFixed(1)}" x2="${xOf(r.o90).toFixed(1)}" y2="${(cyO + 4).toFixed(1)}" stroke="#ffffff" stroke-width="1.4"/>`,
      );
    }
    out.push(`  <circle cx="${xOf(r.o50).toFixed(1)}" cy="${cyO.toFixed(1)}" r="4.5" fill="${COLORS.optimized}"/>`);
    out.push(`  <circle cx="${xOf(oTop).toFixed(1)}" cy="${cyO.toFixed(1)}" r="2.5" fill="${COLORS.optimized}"/>`);

    const bTail = r.b999 > 0 ? ` / ${r.b999.toFixed(1)}` : "";
    const oTail = r.o999 > 0 ? ` / ${r.o999.toFixed(1)}` : "";
    out.push(
      `  <text x="${plotR + 12}" y="${(cyB + 4).toFixed(1)}" font-size="10.2" class="muted">B: ${r.b50.toFixed(1)} / ${r.b90.toFixed(1)} / ${r.b95.toFixed(1)} / ${r.b99.toFixed(1)}${bTail} ms</text>`,
    );
    out.push(
      `  <text x="${plotR + 12}" y="${(cyO + 4).toFixed(1)}" font-size="10.2" font-weight="700" fill="${COLORS.optimized}">O: ${r.o50.toFixed(1)} / ${r.o90.toFixed(1)} / ${r.o95.toFixed(1)} / ${r.o99.toFixed(1)}${oTail} ms (IQR ${r.oIqr.toFixed(1)})</text>`,
    );
  }

  out.push("</svg>\n");
  return out.join("\n");
}

/** 4b. Hardware Counters (IPC, Cache/Branch Misses or Page Faults/CSW) SVG. */
function renderHwCountersSvg(base: E2eReport, opt: E2eReport): string | null {
  const baseByName = new Map(base.workloads.map((w) => [w.name, w]));
  const rows = opt.workloads
    .filter((w) => !w.name.startsWith("cpubench_rates_") && baseByName.has(w.name))
    .map((w) => {
      const b = baseByName.get(w.name)!;
      return {
        label: niceWorkloadLabel(w.name),
        bIpc: p50Of(b, "ipc"),
        oIpc: p50Of(w, "ipc"),
        bCacheMiss: p50Of(b, "cache_miss_rate_pct"),
        oCacheMiss: p50Of(w, "cache_miss_rate_pct"),
        bBranchMiss: p50Of(b, "branch_miss_rate_pct"),
        oBranchMiss: p50Of(w, "branch_miss_rate_pct"),
        bFaults: p50Of(b, "page_reclaims"),
        oFaults: p50Of(w, "page_reclaims"),
      };
    });
  const hasIpc = rows.some((r) => r.bIpc > 0 || r.oIpc > 0);
  const hasCache = rows.some((r) => r.bCacheMiss > 0 || r.oCacheMiss > 0);
  const hasFaults = rows.some((r) => r.bFaults > 0 || r.oFaults > 0);
  if (!hasIpc && !hasCache && !hasFaults) return null;

  const width = 1240;
  const height = Math.max(420, 160 + rows.length * 44);
  const out: string[] = [];
  out.push(svgHeader(width, height, "Zine Hardware Counters: IPC, Cache Misses, and Page Reclaims"));
  out.push(
    `  <text x="32" y="38" font-size="22" font-weight="700">Hardware Counters &amp; Microarchitectural Efficiency</text>`,
  );
  out.push(
    `  <text x="32" y="60" font-size="13" class="muted">Baseline vs Optimized IPC and ${hasCache ? "Cache Miss Rate (%)" : "Minor Page Faults (Reclaims)"} on ${escXml(String(opt.meta.cpu ?? "host"))}.</text>`,
  );

  // Panel A: IPC
  const paX = 32;
  const paY = 84;
  const paW = 580;
  const paH = height - 110;
  out.push(
    `  <rect x="${paX}" y="${paY}" width="${paW}" height="${paH}" rx="8" fill="${COLORS.panelBg}" stroke="${COLORS.border}"/>`,
  );
  out.push(
    `  <text x="${paX + 16}" y="${paY + 26}" font-size="14.5" font-weight="700">A. Instructions Per Cycle (IPC, higher is better)</text>`,
  );
  const maxIpc = Math.max(1, ...rows.flatMap((r) => [r.bIpc, r.oIpc])) * 1.2;
  const barLeftA = paX + 185;
  const barWA = paW - 265;
  const step = (paH - 60) / Math.max(1, rows.length);
  for (let i = 0; i < rows.length; i++) {
    const r = rows[i]!;
    const ry = paY + 48 + i * step;
    out.push(
      `  <text x="${barLeftA - 10}" y="${(ry + 15).toFixed(1)}" font-size="11.5" text-anchor="end">${escXml(r.label)}</text>`,
    );
    if (hasIpc) {
      const wb = Math.max(2, (r.bIpc / maxIpc) * barWA);
      const wo = Math.max(2, (r.oIpc / maxIpc) * barWA);
      out.push(
        `  <rect x="${barLeftA}" y="${ry.toFixed(1)}" width="${wb.toFixed(1)}" height="12" rx="2" fill="${COLORS.baselineFill}" opacity="0.85"/>`,
      );
      out.push(
        `  <text x="${(barLeftA + wb + 6).toFixed(1)}" y="${(ry + 10).toFixed(1)}" font-size="10.5" class="muted">${r.bIpc.toFixed(2)}</text>`,
      );
      out.push(
        `  <rect x="${barLeftA}" y="${(ry + 15).toFixed(1)}" width="${wo.toFixed(1)}" height="12" rx="2" fill="${COLORS.optimizedFill}"/>`,
      );
      out.push(
        `  <text x="${(barLeftA + wo + 6).toFixed(1)}" y="${(ry + 25).toFixed(1)}" font-size="10.5" font-weight="700">${r.oIpc.toFixed(2)}</text>`,
      );
    } else {
      out.push(
        `  <text x="${barLeftA}" y="${(ry + 15).toFixed(1)}" font-size="11" class="sub">PMU counters unavailable</text>`,
      );
    }
  }

  // Panel B: Cache Miss % (when perf stat hardware events present) OR Page Reclaims
  const pbX = 632;
  const pbY = 84;
  const pbW = 576;
  const pbH = height - 110;
  out.push(
    `  <rect x="${pbX}" y="${pbY}" width="${pbW}" height="${pbH}" rx="8" fill="${COLORS.panelBg}" stroke="${COLORS.border}"/>`,
  );
  out.push(
    `  <text x="${pbX + 16}" y="${pbY + 26}" font-size="14.5" font-weight="700">B. ${hasCache ? "Cache Miss Rate (%, lower is better)" : "Minor Page Faults / Reclaims (lower is better)"}</text>`,
  );
  const barLeftB = pbX + 185;
  const barWB = pbW - 285;
  const maxB = hasCache
    ? Math.max(5, ...rows.flatMap((r) => [r.bCacheMiss, r.oCacheMiss])) * 1.2
    : Math.max(100, ...rows.flatMap((r) => [r.bFaults, r.oFaults])) * 1.15;
  for (let i = 0; i < rows.length; i++) {
    const r = rows[i]!;
    const ry = pbY + 48 + i * step;
    out.push(
      `  <text x="${barLeftB - 10}" y="${(ry + 15).toFixed(1)}" font-size="11.5" text-anchor="end">${escXml(r.label)}</text>`,
    );
    const bv = hasCache ? r.bCacheMiss : r.bFaults;
    const ov = hasCache ? r.oCacheMiss : r.oFaults;
    const wb = Math.max(2, (bv / maxB) * barWB);
    const wo = Math.max(2, (ov / maxB) * barWB);
    const fmt = (v: number): string => (hasCache ? `${v.toFixed(2)}%` : Math.round(v).toLocaleString());
    out.push(
      `  <rect x="${barLeftB}" y="${ry.toFixed(1)}" width="${wb.toFixed(1)}" height="12" rx="2" fill="${COLORS.baselineFill}" opacity="0.85"/>`,
    );
    out.push(
      `  <text x="${(barLeftB + wb + 6).toFixed(1)}" y="${(ry + 10).toFixed(1)}" font-size="10.5" class="muted">${fmt(bv)}</text>`,
    );
    out.push(
      `  <rect x="${barLeftB}" y="${(ry + 15).toFixed(1)}" width="${wo.toFixed(1)}" height="12" rx="2" fill="${COLORS.optimizedFill}"/>`,
    );
    const brNote = hasCache && r.oBranchMiss > 0 ? ` (br ${r.oBranchMiss.toFixed(2)}%)` : "";
    out.push(
      `  <text x="${(barLeftB + wo + 6).toFixed(1)}" y="${(ry + 25).toFixed(1)}" font-size="10.5" font-weight="700">${fmt(ov)}${brNote}</text>`,
    );
  }

  out.push("</svg>\n");
  return out.join("\n");
}

interface SyscallReportEntry {
  syscall: string;
  seconds: number;
  calls: number;
  usecs_per_call: number;
}

/** 4c. Syscall Latency & Count Breakdown SVG (from profile_linux.ts strace/eBPF JSON). */
function renderSyscallsSvg(label: string, syscalls: SyscallReportEntry[]): string {
  const top = syscalls.slice(0, 12);
  const width = 1120;
  const height = Math.max(320, 120 + top.length * 28);
  const out: string[] = [];
  out.push(svgHeader(width, height, `Syscall Time and Count Breakdown: ${label}`));
  out.push(`  <text x="32" y="36" font-size="20" font-weight="700">Syscall Breakdown: ${escXml(label)}</text>`);
  out.push(
    `  <text x="32" y="56" font-size="12.5" class="muted">Top syscalls by cumulative wall time (ms) and call count (scoped to benchmark process tree).</text>`,
  );

  const plotL = 170;
  const plotW = 600;
  const maxMs = Math.max(0.1, ...top.map((s) => s.seconds * 1000)) * 1.15;
  for (let i = 0; i < top.length; i++) {
    const s = top[i]!;
    const y = 84 + i * 26;
    const ms = s.seconds * 1000;
    const bw = Math.max(2, (ms / maxMs) * plotW);
    out.push(
      `  <text x="${plotL - 10}" y="${y + 13}" font-size="11.5" class="mono" text-anchor="end">${escXml(s.syscall)}</text>`,
    );
    out.push(
      `  <rect x="${plotL}" y="${y}" width="${bw.toFixed(1)}" height="18" rx="3" fill="${COLORS.optimizedFill}"/>`,
    );
    out.push(
      `  <text x="${(plotL + bw + 8).toFixed(1)}" y="${y + 13}" font-size="11" class="muted">${ms.toFixed(2)} ms | ${s.calls.toLocaleString()} calls (${s.usecs_per_call} us/call)</text>`,
    );
  }
  out.push("</svg>\n");
  return out.join("\n");
}

/** Parse folded stack lines (`a;b;c 42`) into a map. */
function parseFolded(text: string): Map<string, number> {
  const m = new Map<string, number>();
  for (const raw of text.split(/\r?\n/)) {
    const line = raw.trim();
    if (!line) continue;
    const sp = line.lastIndexOf(" ");
    if (sp <= 0) continue;
    const stack = line.slice(0, sp);
    const cnt = Number.parseInt(line.slice(sp + 1), 10);
    if (!Number.isFinite(cnt) || cnt <= 0) continue;
    m.set(stack, (m.get(stack) ?? 0) + cnt);
  }
  return m;
}

function buildFlameTree(folded: Map<string, number>, diffBase?: Map<string, number>): FlameNode {
  const root: FlameNode = { name: "all", value: 0, selfValue: 0, delta: 0, children: new Map() };
  const totalCur = [...folded.values()].reduce((a, b) => a + b, 0);
  const totalBase = diffBase ? [...diffBase.values()].reduce((a, b) => a + b, 0) : 0;

  // Compute inclusive counts per prefix for diff coloring
  const basePrefix = new Map<string, number>();
  if (diffBase) {
    for (const [stack, cnt] of diffBase.entries()) {
      const parts = stack.split(";");
      let p = "";
      for (const part of parts) {
        p = p ? `${p};${part}` : part;
        basePrefix.set(p, (basePrefix.get(p) ?? 0) + cnt);
      }
    }
  }

  for (const [stack, cnt] of folded.entries()) {
    const parts = stack.split(";");
    root.value += cnt;
    let cur = root;
    let prefix = "";
    for (let i = 0; i < parts.length; i++) {
      const name = parts[i]!;
      prefix = prefix ? `${prefix};${name}` : name;
      let child = cur.children.get(name);
      if (!child) {
        child = { name, value: 0, selfValue: 0, children: new Map() };
        cur.children.set(name, child);
      }
      child.value += cnt;
      if (i === parts.length - 1) child.selfValue += cnt;
      cur = child;
    }
  }

  if (diffBase && totalCur > 0 && totalBase > 0) {
    const assignDelta = (node: FlameNode, prefix: string): void => {
      const curPct = node.value / totalCur;
      const basePct = (basePrefix.get(prefix) ?? 0) / totalBase;
      // Normalized percentage-point shift (positive = hotter in optimized, negative = cooler/faster)
      node.delta = curPct - basePct;
      for (const child of node.children.values()) {
        assignDelta(child, prefix ? `${prefix};${child.name}` : child.name);
      }
    };
    for (const child of root.children.values()) {
      assignDelta(child, child.name);
    }
  }

  return root;
}

function hashColorWarm(name: string): string {
  let h = 2166136261;
  for (let i = 0; i < name.length; i++) {
    h ^= name.charCodeAt(i);
    h = Math.imul(h, 16777619);
  }
  const u = (h >>> 0) / 0xffffffff;
  const r = Math.round(212 + u * 40);
  const g = Math.round(96 + (((h >>> 8) & 0xff) / 255) * 118);
  const b = Math.round(48 + (((h >>> 16) & 0xff) / 255) * 55);
  return `rgb(${r},${g},${b})`;
}

function diffColor(delta: number): string {
  // delta in [-0.5, +0.5]: negative = blue (reduced share), positive = red (increased share)
  const clamped = Math.max(-0.25, Math.min(0.25, delta)) / 0.25;
  if (clamped < 0) {
    const t = -clamped;
    const r = Math.round(240 - t * 190);
    const g = Math.round(244 - t * 110);
    const b = Math.round(252 - t * 12);
    return `rgb(${r},${g},${b})`;
  }
  const t = clamped;
  const r = Math.round(250 - t * 20);
  const g = Math.round(240 - t * 165);
  const b = Math.round(238 - t * 170);
  return `rgb(${r},${g},${b})`;
}

/** 5. Render standalone SVG Flamegraph (standard or differential). */
function renderFlamegraphSvg(
  title: string,
  subtitle: string,
  folded: Map<string, number>,
  diffBase?: Map<string, number>,
): string {
  const tree = buildFlameTree(folded, diffBase);
  const total = Math.max(1, tree.value);

  // Measure max depth
  let maxDepth = 0;
  const measureDepth = (node: FlameNode, depth: number): void => {
    if (depth > maxDepth) maxDepth = depth;
    for (const c of node.children.values()) measureDepth(c, depth + 1);
  };
  measureDepth(tree, 0);

  const width = 1200;
  const padX = 20;
  const headerH = 68;
  const footerH = 26;
  const rowH = 19;
  const usableW = width - padX * 2;
  const height = headerH + (maxDepth + 1) * rowH + footerH;

  const out: string[] = [];
  out.push(svgHeader(width, height, title));
  out.push(`  <text x="${padX}" y="30" font-size="18" font-weight="700">${escXml(title)}</text>`);
  out.push(
    `  <text x="${padX}" y="50" font-size="12" class="muted">${escXml(subtitle)} (${total.toLocaleString()} samples)</text>`,
  );

  if (diffBase) {
    out.push(
      `  <rect x="${width - 310}" y="16" width="14" height="12" fill="rgb(50,134,240)" stroke="${COLORS.border}"/>`,
    );
    out.push(`  <text x="${width - 290}" y="26" font-size="11" class="muted">Cooler (reduced share)</text>`);
    out.push(
      `  <rect x="${width - 155}" y="16" width="14" height="12" fill="rgb(230,75,68)" stroke="${COLORS.border}"/>`,
    );
    out.push(`  <text x="${width - 135}" y="26" font-size="11" class="muted">Hotter (higher share)</text>`);
  }

  const baseBottomY = height - footerH;

  const drawNode = (node: FlameNode, depth: number, x: number, w: number): void => {
    if (w < 0.8) return;
    const y = baseBottomY - (depth + 1) * rowH;
    const pct = (node.value / total) * 100;
    const fill = depth === 0 ? "#e2e8f0" : diffBase ? diffColor(node.delta ?? 0) : hashColorWarm(node.name);
    const deltaStr =
      diffBase && depth > 0 && typeof node.delta === "number"
        ? `, delta=${node.delta >= 0 ? "+" : ""}${(node.delta * 100).toFixed(2)} pp`
        : "";
    const tip = `${node.name} (${node.value} samples, ${pct.toFixed(2)}%${deltaStr})`;

    out.push(`  <g class="frame">`);
    out.push(`    <title>${escXml(tip)}</title>`);
    out.push(
      `    <rect x="${x.toFixed(2)}" y="${y}" width="${Math.max(0.8, w - 0.6).toFixed(2)}" height="${rowH - 1.5}" rx="2" fill="${fill}" stroke="#ffffff" stroke-width="0.5"/>`,
    );
    if (w >= 38) {
      const maxChars = Math.max(3, Math.floor((w - 8) / 6.3));
      const label = node.name.length > maxChars ? `${node.name.slice(0, maxChars - 1)}..` : node.name;
      out.push(
        `    <text x="${(x + 4).toFixed(2)}" y="${y + 13}" font-size="10.5" class="mono">${escXml(label)}</text>`,
      );
    }
    out.push(`  </g>`);

    const sortedChildren = [...node.children.values()].sort((a, b) => a.name.localeCompare(b.name));
    let curX = x;
    for (const child of sortedChildren) {
      const cw = (child.value / node.value) * w;
      drawNode(child, depth + 1, curX, cw);
      curX += cw;
    }
  };

  drawNode(tree, 0, padX, usableW);
  out.push(
    `  <text x="${padX}" y="${height - 8}" font-size="10.5" class="sub">Hover any frame for sample counts and percentage. Bottom-up call stacks (root at bottom, hot leaf at top).</text>`,
  );
  out.push("</svg>\n");
  return out.join("\n");
}

/** 6. Offline self-contained interactive HTML dashboard (strictly tag-balanced, zero external deps). */
function renderInteractiveDashboardHtml(
  e2eBase: E2eReport,
  e2eOpt: E2eReport,
  scBase: ScalingReport,
  scOpt: ScalingReport,
  profiles: Record<string, { baseline: Record<string, number>; optimized: Record<string, number> }>,
  extraCharts: { hwCounters: boolean; syscallSvgs: string[] },
): string {
  const payload = {
    e2e_baseline: e2eBase,
    e2e_optimized: e2eOpt,
    scaling_baseline: scBase,
    scaling_optimized: scOpt,
    profiles,
  };
  // Escape '<' so embedded JSON can never prematurely terminate <script> or trigger HTML checkers
  const safeJson = JSON.stringify(payload).replaceAll("<", "\\u003c").replaceAll(">", "\\u003e");

  return `<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>Zine Performance Optimization Campaign Dashboard</title>
  <style>
    :root {
      --bg: #f8fafc;
      --card: #ffffff;
      --border: #cbd5e1;
      --text: #0f172a;
      --muted: #475569;
      --base: #dc2626;
      --opt: #0284c7;
      --accent: #0d9488;
    }
    * { box-sizing: border-box; }
    body {
      margin: 0;
      font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, Helvetica, Arial, sans-serif;
      background: var(--bg);
      color: var(--text);
      line-height: 1.45;
    }
    header {
      background: #0f172a;
      color: #f8fafc;
      padding: 20px 28px;
      border-bottom: 3px solid var(--opt);
    }
    header h1 { margin: 0 0 6px 0; font-size: 22px; }
    header p { margin: 0; color: #cbd5e1; font-size: 13px; }
    main { max-width: 1360px; margin: 0 auto; padding: 20px 24px 48px 24px; }
    .kpi-grid {
      display: grid;
      grid-template-columns: repeat(auto-fit, minmax(210px, 1fr));
      gap: 14px;
      margin-bottom: 20px;
    }
    .kpi {
      background: var(--card);
      border: 1px solid var(--border);
      border-radius: 8px;
      padding: 14px 16px;
    }
    .kpi-label { font-size: 12px; color: var(--muted); text-transform: uppercase; letter-spacing: 0.04em; }
    .kpi-val { font-size: 26px; font-weight: 700; color: var(--opt); margin: 4px 0; }
    .kpi-sub { font-size: 12px; color: var(--muted); }
    .tabs {
      display: flex;
      gap: 8px;
      flex-wrap: wrap;
      margin-bottom: 18px;
      border-bottom: 1px solid var(--border);
      padding-bottom: 10px;
    }
    .tab-btn {
      padding: 8px 14px;
      border: 1px solid var(--border);
      background: var(--card);
      color: var(--text);
      border-radius: 6px;
      cursor: pointer;
      font-size: 13px;
      font-weight: 600;
    }
    .tab-btn.active {
      background: var(--opt);
      color: #ffffff;
      border-color: var(--opt);
    }
    .section { display: none; }
    .section.active { display: block; }
    .card {
      background: var(--card);
      border: 1px solid var(--border);
      border-radius: 8px;
      padding: 16px 18px;
      margin-bottom: 18px;
    }
    .card h2 { margin: 0 0 10px 0; font-size: 16px; }
    .controls {
      display: flex;
      gap: 12px;
      flex-wrap: wrap;
      align-items: center;
      margin-bottom: 14px;
    }
    select, input[type="text"], button.ctrl-btn {
      padding: 6px 10px;
      border: 1px solid var(--border);
      border-radius: 6px;
      font-size: 13px;
      background: #ffffff;
      color: var(--text);
    }
    button.ctrl-btn { cursor: pointer; font-weight: 600; }
    table {
      width: 100%;
      border-collapse: collapse;
      font-size: 12.5px;
    }
    th, td {
      text-align: left;
      padding: 7px 10px;
      border-bottom: 1px solid #e2e8f0;
    }
    th {
      background: #f1f5f9;
      font-weight: 700;
      color: var(--muted);
    }
    td.num, th.num { text-align: right; font-variant-numeric: tabular-nums; }
    .badge-m { background: #dbeafe; color: #1d4ed8; padding: 2px 6px; border-radius: 4px; font-weight: 700; font-size: 11px; }
    .badge-p { background: #fef3c7; color: #b45309; padding: 2px 6px; border-radius: 4px; font-weight: 700; font-size: 11px; }
    .badge-na { background: #e2e8f0; color: #475569; padding: 2px 6px; border-radius: 4px; font-weight: 700; font-size: 11px; }
    .good { color: #0f766e; font-weight: 700; }
    .svg-wrap { width: 100%; overflow-x: auto; }
    .svg-wrap img { max-width: 100%; height: auto; display: block; border: 1px solid #e2e8f0; border-radius: 6px; }
    .tooltip-bar {
      font-family: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace;
      font-size: 12px;
      background: #f1f5f9;
      border: 1px solid var(--border);
      border-radius: 6px;
      padding: 8px 12px;
      margin-top: 10px;
      min-height: 34px;
    }
    .flame-rect { cursor: pointer; }
    .flame-rect:hover { stroke: #0f172a; stroke-width: 1.4; }
  </style>
</head>
<body>
  <header>
    <h1>Zine Performance Optimization Campaign Dashboard</h1>
    <p id="meta-line">Loading embedded campaign data...</p>
  </header>
  <main>
    <div id="kpi-grid" class="kpi-grid"></div>
    <div class="tabs" role="tablist">
      <button type="button" class="tab-btn active" data-tab="overview">Overview &amp; E2E</button>
      <button type="button" class="tab-btn" data-tab="scaling">1-100B Scaling Explorer</button>
      <button type="button" class="tab-btn" data-tab="flamegraphs">Interactive Flamegraphs</button>
      <button type="button" class="tab-btn" data-tab="memory">Memory &amp; Allocations</button>
    </div>

    <section id="tab-overview" class="section active">
      <div class="card">
        <h2>End-to-End Workload Comparison (Baseline vs Optimized)</h2>
        <div id="e2e-table-wrap"></div>
      </div>
      <div class="card">
        <h2>Alternating A/B Verification (Paired Trials)</h2>
        <div id="ab-table-wrap"></div>
      </div>
      <div class="card">
        <h2>Visual Summary Charts</h2>
        <div class="svg-wrap">
          <img src="e2e_summary.svg" alt="E2E summary chart">
        </div>
        <div class="svg-wrap" style="margin-top:16px;">
          <img src="latency_percentiles.svg" alt="Latency percentiles chart">
        </div>${extraCharts.hwCounters ? `\n        <div class="svg-wrap" style="margin-top:16px;">\n          <img src="hw_counters.svg" alt="Hardware counters chart">\n        </div>` : ""}${extraCharts.syscallSvgs.map((f) => `\n        <div class="svg-wrap" style="margin-top:16px;">\n          <img src="${escXml(f)}" alt="Syscall breakdown chart">\n        </div>`).join("")}
      </div>
    </section>

    <section id="tab-scaling" class="section">
      <div class="card">
        <h2>Interactive 1-100B Subsystem Scaling Explorer</h2>
        <div class="controls">
          <label for="bench-select">Subsystem:</label>
          <select id="bench-select"></select>
          <label for="metric-select">Y-Axis Metric:</label>
          <select id="metric-select">
            <option value="p50_ns">Total Latency (p50 ns)</option>
            <option value="ns_per_op">Per-Operation Cost (ns/op)</option>
            <option value="ops_per_sec">Throughput (ops/sec)</option>
          </select>
        </div>
        <div id="scaling-svg-host" class="svg-wrap"></div>
        <div id="scaling-tooltip" class="tooltip-bar">Hover any point on the chart to inspect exact baseline vs optimized measurements or projections.</div>
        <p id="scaling-fit-note" style="font-size:12.5px;color:#475569;margin-top:10px;"></p>
        <div id="scaling-table-wrap" style="margin-top:12px;"></div>
      </div>
      <div class="card">
        <h2>All Subsystems Overview (10^0 to 10^11)</h2>
        <div class="svg-wrap">
          <img src="scaling_sweeps.svg" alt="Multi-panel scaling sweeps">
        </div>
      </div>
    </section>

    <section id="tab-flamegraphs" class="section">
      <div class="card">
        <h2>Interactive On-CPU &amp; Off-CPU Flamegraph Viewer</h2>
        <div class="controls">
          <label for="fg-workload">Workload:</label>
          <select id="fg-workload"></select>
          <label for="fg-mode">View:</label>
          <select id="fg-mode">
            <option value="optimized">Optimized</option>
            <option value="baseline">Baseline</option>
            <option value="diff">Differential (Blue = Faster, Red = Hotter)</option>
          </select>
          <label for="fg-search">Search:</label>
          <input id="fg-search" type="text" placeholder="Filter function substring...">
          <button type="button" id="fg-reset" class="ctrl-btn">Reset Zoom</button>
          <span id="fg-match-info" style="font-size:12px;color:#475569;"></span>
        </div>
        <div id="fg-host" class="svg-wrap"></div>
        <div id="fg-status" class="tooltip-bar">Click any frame to zoom in. Hover a frame to inspect stack, sample count, and share.</div>
      </div>
    </section>

    <section id="tab-memory" class="section">
      <div class="card">
        <h2>Peak Process RSS, Physical Footprint &amp; CountingAllocator Reductions</h2>
        <div class="svg-wrap">
          <img src="memory_allocs.svg" alt="Memory and allocation reductions">
        </div>
      </div>
      <div class="card">
        <h2>Shipped Binary Size Deltas</h2>
        <div id="bin-table-wrap"></div>
      </div>
    </section>
  </main>

  <script>
    (function () {
      const SVG_NS = "http://www.w3.org/2000/svg";
      const DATA = ${safeJson};
      const e2eBase = DATA.e2e_baseline;
      const e2eOpt = DATA.e2e_optimized;
      const scBase = DATA.scaling_baseline;
      const scOpt = DATA.scaling_optimized;
      const PROFILES = DATA.profiles || {};

      function el(tag, attrs, text) {
        const node = document.createElement(tag);
        if (attrs) {
          for (const [k, v] of Object.entries(attrs)) {
            node.setAttribute(k, String(v));
          }
        }
        if (text !== undefined) node.textContent = String(text);
        return node;
      }

      function svgEl(tag, attrs, text) {
        const node = document.createElementNS(SVG_NS, tag);
        if (attrs) {
          for (const [k, v] of Object.entries(attrs)) {
            node.setAttribute(k, String(v));
          }
        }
        if (text !== undefined) node.textContent = String(text);
        return node;
      }

      function fmtNs(ns) {
        if (ns < 1e3) return ns.toFixed(0) + " ns";
        if (ns < 1e6) return (ns / 1e3).toFixed(2) + " us";
        if (ns < 1e9) return (ns / 1e6).toFixed(2) + " ms";
        if (ns < 60e9) return (ns / 1e9).toFixed(2) + " s";
        if (ns < 3600e9) return (ns / 60e9).toFixed(1) + " min";
        return (ns / 3600e9).toFixed(1) + " hr";
      }

      function fmtPower(n) {
        const e = Math.round(Math.log10(n));
        if (e === 0) return "1";
        if (e === 3) return "1K";
        if (e === 6) return "1M";
        if (e === 9) return "1B";
        if (e === 11) return "100B";
        return "10^" + e;
      }

      function p50(w, key) {
        return w && w.warm_summary && w.warm_summary[key] ? Number(w.warm_summary[key].p50 || 0) : 0;
      }

      // Header metadata
      document.getElementById("meta-line").textContent =
        "Baseline " + (e2eBase.meta.git_short || "") +
        " -> Optimized " + (e2eOpt.meta.git_short || "") +
        " | Host: " + (e2eOpt.meta.cpu || "") + " (" + (e2eOpt.meta.os || "") + ")" +
        " | Zig " + (e2eOpt.meta.zig || "");

      // KPI cards (platform-agnostic lookup)
      const baseMap = new Map(e2eBase.workloads.map((w) => [w.name, w]));
      const optMap = new Map(e2eOpt.workloads.map((w) => [w.name, w]));
      const findNative = (map, prefix) => {
        for (const [k, v] of map.entries()) {
          if (k.startsWith(prefix) && !k.includes("path200")) return v;
        }
        return undefined;
      };
      const stB = findNative(baseMap, "startup_native_");
      const stO = findNative(optMap, "startup_native_");
      const gdiB = findNative(baseMap, "gdi_bench_native_");
      const gdiO = findNative(optMap, "gdi_bench_native_");
      const cpuB = findNative(baseMap, "cpubench_fixed_interp_") || findNative(baseMap, "cpubench_fixed_native_");
      const cpuO = findNative(optMap, "cpubench_fixed_interp_") || findNative(optMap, "cpubench_fixed_native_");

      const rssDrop = stB && stO ? ((p50(stB, "max_rss_bytes") - p50(stO, "max_rss_bytes")) / p50(stB, "max_rss_bytes")) * 100 : 0;
      const gdiInsSp = gdiB && gdiO ? p50(gdiB, "instructions_retired") / p50(gdiO, "instructions_retired") : 0;
      const cpuInsSp = cpuB && cpuO ? p50(cpuB, "instructions_retired") / p50(cpuO, "instructions_retired") : 0;

      let bestSubName = "";
      let bestSubSp = 0;
      for (const [k, ob] of Object.entries(scOpt.benchmarks)) {
        const bb = scBase.benchmarks[k];
        if (!bb) continue;
        const om = ob.rows.filter((r) => r.label === "M");
        const topO = om[om.length - 1];
        const topB = bb.rows.find((r) => r.label === "M" && r.n === topO.n);
        if (topO && topB && topO.p50_ns > 0) {
          const sp = topB.p50_ns / topO.p50_ns;
          if (sp > bestSubSp) { bestSubSp = sp; bestSubName = k; }
        }
      }
      const binB = e2eBase.binaries.zine_wasm32 ? e2eBase.binaries.zine_wasm32.bytes : 0;
      const binO = e2eOpt.binaries.zine_wasm32 ? e2eOpt.binaries.zine_wasm32.bytes : 0;
      const binDrop = binB > 0 ? ((binB - binO) / binB) * 100 : 0;

      const kpis = [
        { label: "Native Startup RSS", val: "-" + rssDrop.toFixed(1) + "%", sub: (p50(stB, "max_rss_bytes") / 1048576).toFixed(1) + " -> " + (p50(stO, "max_rss_bytes") / 1048576).toFixed(1) + " MiB" },
        { label: "GDI Retired Insns", val: gdiInsSp.toFixed(2) + "x fewer", sub: (p50(gdiB, "instructions_retired") / 1e6).toFixed(0) + "M -> " + (p50(gdiO, "instructions_retired") / 1e6).toFixed(0) + "M" },
        { label: "CPU Fixed Retired Insns", val: cpuInsSp.toFixed(2) + "x fewer", sub: (p50(cpuB, "instructions_retired") / 1e6).toFixed(0) + "M -> " + (p50(cpuO, "instructions_retired") / 1e6).toFixed(0) + "M" },
        { label: "Top Subsystem Speedup", val: bestSubSp.toFixed(1) + "x", sub: bestSubName + " (max measured M)" },
        { label: "WASM32 Binary Size", val: "-" + binDrop.toFixed(1) + "%", sub: (binB / 1048576).toFixed(2) + " -> " + (binO / 1048576).toFixed(2) + " MiB" }
      ];
      const kpiHost = document.getElementById("kpi-grid");
      for (const k of kpis) {
        const card = el("div", { class: "kpi" });
        card.appendChild(el("div", { class: "kpi-label" }, k.label));
        card.appendChild(el("div", { class: "kpi-val" }, k.val));
        card.appendChild(el("div", { class: "kpi-sub" }, k.sub));
        kpiHost.appendChild(card);
      }

      // Tabs
      const tabBtns = document.querySelectorAll(".tab-btn");
      for (const btn of tabBtns) {
        btn.addEventListener("click", () => {
          for (const b of tabBtns) b.classList.remove("active");
          btn.classList.add("active");
          for (const s of document.querySelectorAll(".section")) s.classList.remove("active");
          document.getElementById("tab-" + btn.getAttribute("data-tab")).classList.add("active");
        });
      }

      // E2E Table
      function buildTable(headers, rows, numCols) {
        const tbl = el("table");
        const thead = el("thead");
        const hr = el("tr");
        headers.forEach((h, i) => hr.appendChild(el("th", numCols.has(i) ? { class: "num" } : null, h)));
        thead.appendChild(hr);
        tbl.appendChild(thead);
        const tbody = el("tbody");
        for (const r of rows) {
          const tr = el("tr");
          r.forEach((cell, i) => {
            const td = el("td", numCols.has(i) ? { class: "num" } : null);
            if (cell instanceof Node) td.appendChild(cell);
            else td.textContent = String(cell);
            tr.appendChild(td);
          });
          tbody.appendChild(tr);
        }
        tbl.appendChild(tbody);
        return tbl;
      }

      const e2eRows = [];
      for (const w of e2eOpt.workloads) {
        const b = baseMap.get(w.name);
        if (!b || w.name.startsWith("cpubench_rates_")) continue;
        const bw = p50(b, "wall_ms"), ow = p50(w, "wall_ms");
        const bi = p50(b, "instructions_retired") / 1e6, oi = p50(w, "instructions_retired") / 1e6;
        const br = p50(b, "max_rss_bytes") / 1048576, orss = p50(w, "max_rss_bytes") / 1048576;
        const wSp = ow > 0 ? bw / ow : 0;
        const iSp = oi > 0 ? bi / oi : 0;
        e2eRows.push([
          w.name,
          bw.toFixed(2) + " ms",
          ow.toFixed(2) + " ms",
          el("span", { class: wSp >= 1.05 ? "good" : "" }, wSp.toFixed(2) + "x"),
          bi.toFixed(1) + "M",
          oi.toFixed(1) + "M",
          el("span", { class: iSp >= 1.05 ? "good" : "" }, iSp.toFixed(2) + "x"),
          br.toFixed(1) + " -> " + orss.toFixed(1) + " MiB"
        ]);
      }
      document.getElementById("e2e-table-wrap").appendChild(
        buildTable(
          ["Workload", "Base p50", "Opt p50", "Wall Speedup", "Base Insns", "Opt Insns", "Insn Ratio", "Peak RSS"],
          e2eRows,
          new Set([1, 2, 3, 4, 5, 6, 7])
        )
      );

      // Alternating A/B Table
      const abList = e2eOpt.ab_comparisons || [];
      if (abList.length > 0) {
        const abRows = abList.map((a) => [
          a.name,
          String(a.pairs),
          a.baseline_p50_wall_ms.toFixed(2) + " ms",
          a.optimized_p50_wall_ms.toFixed(2) + " ms",
          el("span", { class: "good" }, a.paired_wall_ratio_p50.toFixed(2) + "x (IQR " + a.paired_wall_ratio_iqr.toFixed(2) + ")"),
          "-" + a.insns_reduction_pct.toFixed(1) + "%",
          "-" + a.rss_reduction_pct.toFixed(1) + "%",
          a.checksums_match ? "Exact match" : "Mismatch"
        ]);
        document.getElementById("ab-table-wrap").appendChild(
          buildTable(
            ["Workload", "Pairs", "Base p50", "Opt p50", "Paired Speedup", "Insns Delta", "RSS Delta", "Validation"],
            abRows,
            new Set([1, 2, 3, 4, 5, 6])
          )
        );
      }

      // Binary size table
      const binRows = Object.keys(e2eOpt.binaries).map((k) => {
        const b = e2eBase.binaries[k];
        const o = e2eOpt.binaries[k];
        const diff = b ? o.bytes - b.bytes : 0;
        const pct = b && b.bytes > 0 ? (diff / b.bytes) * 100 : 0;
        return [
          k,
          b ? b.bytes.toLocaleString() + " B" : "-",
          o.bytes.toLocaleString() + " B",
          el("span", { class: diff < 0 ? "good" : "" }, (diff >= 0 ? "+" : "") + (diff / 1024).toFixed(1) + " KiB (" + pct.toFixed(1) + "%)")
        ];
      });
      document.getElementById("bin-table-wrap").appendChild(
        buildTable(["Binary", "Baseline", "Optimized", "Delta"], binRows, new Set([1, 2, 3]))
      );

      // Scaling Explorer
      const benchSel = document.getElementById("bench-select");
      const metricSel = document.getElementById("metric-select");
      for (const [k, b] of Object.entries(scOpt.benchmarks)) {
        benchSel.appendChild(el("option", { value: k }, b.title + " (" + k + ")"));
      }

      function renderScalingExplorer() {
        const key = benchSel.value;
        const metric = metricSel.value;
        const ob = scOpt.benchmarks[key];
        const bb = scBase.benchmarks[key];
        const host = document.getElementById("scaling-svg-host");
        const tip = document.getElementById("scaling-tooltip");
        host.textContent = "";

        const W = 980, H = 340, pL = 78, pR = W - 28, pT = 26, pB = H - 46;
        const pW = pR - pL, pH = pB - pT;
        const svg = svgEl("svg", { viewBox: "0 0 " + W + " " + H, width: W, height: H });
        svg.appendChild(svgEl("rect", { x: 0, y: 0, width: W, height: H, fill: "#ffffff" }));
        svg.appendChild(svgEl("rect", { x: pL, y: pT, width: pW, height: pH, fill: "#f8fafc", stroke: "#cbd5e1" }));

        const vals = [];
        for (const r of [...ob.rows, ...(bb ? bb.rows : [])]) {
          if ((r.label === "M" || r.label === "P") && typeof r[metric] === "number" && r[metric] > 0) {
            vals.push(r[metric]);
          }
        }
        const minE = Math.floor(Math.log10(Math.max(1e-4, Math.min(...vals))));
        const maxE = Math.ceil(Math.log10(Math.max(10, Math.max(...vals))));
        const spanE = Math.max(1, maxE - minE);
        const xOf = (n) => pL + (Math.log10(n) / 11) * pW;
        const yOf = (v) => pB - ((Math.log10(Math.max(v, 1e-4)) - minE) / spanE) * pH;

        for (let e = 0; e <= 11; e++) {
          const gx = pL + (e / 11) * pW;
          svg.appendChild(svgEl("line", { x1: gx, y1: pT, x2: gx, y2: pB, stroke: "#e2e8f0" }));
          svg.appendChild(svgEl("text", { x: gx, y: pB + 18, "font-size": 11, "text-anchor": "middle", fill: "#64748b" }, fmtPower(10 ** e)));
        }
        for (let e = minE; e <= maxE; e++) {
          const gy = pB - ((e - minE) / spanE) * pH;
          svg.appendChild(svgEl("line", { x1: pL, y1: gy, x2: pR, y2: gy, stroke: "#e2e8f0" }));
          svg.appendChild(svgEl("text", { x: pL - 8, y: gy + 4, "font-size": 10.5, "text-anchor": "end", fill: "#64748b" }, "10^" + e));
        }

        function drawCurve(rows, color, seriesName) {
          const mPts = rows.filter((r) => r.label === "M" && typeof r[metric] === "number" && r[metric] > 0);
          const pPts = rows.filter((r) => r.label === "P" && typeof r[metric] === "number" && r[metric] > 0);
          if (mPts.length >= 2) {
            const d = mPts.map((r, i) => (i === 0 ? "M" : "L") + xOf(r.n).toFixed(1) + "," + yOf(r[metric]).toFixed(1)).join(" ");
            svg.appendChild(svgEl("path", { d, fill: "none", stroke: color, "stroke-width": 2.6 }));
          }
          if (pPts.length >= 1) {
            const chain = mPts.length > 0 ? [mPts[mPts.length - 1], ...pPts] : pPts;
            if (chain.length >= 2) {
              const d = chain.map((r, i) => (i === 0 ? "M" : "L") + xOf(r.n).toFixed(1) + "," + yOf(r[metric]).toFixed(1)).join(" ");
              svg.appendChild(svgEl("path", { d, fill: "none", stroke: color, "stroke-width": 2, "stroke-dasharray": "5 4" }));
            }
          }
          for (const r of [...mPts, ...pPts]) {
            const cx = xOf(r.n), cy = yOf(r[metric]);
            const pt = svgEl("circle", {
              cx, cy, r: r.label === "M" ? 4.5 : 3.5,
              fill: r.label === "M" ? color : "#ffffff",
              stroke: color, "stroke-width": 1.8, style: "cursor:pointer"
            });
            pt.addEventListener("mouseenter", () => {
              tip.textContent =
                seriesName + " | N=" + r.n.toLocaleString() + " " + ob.unit + " [" + r.label + "]" +
                " | p50=" + fmtNs(r.p50_ns) +
                " | " + r.ns_per_op.toFixed(3) + " ns/op" +
                " | " + Math.round(r.ops_per_sec).toLocaleString() + " ops/s" +
                (typeof r.alloc_count === "number" ? " | allocs=" + r.alloc_count.toLocaleString() : "");
            });
            svg.appendChild(pt);
          }
        }

        if (bb) drawCurve(bb.rows, "#dc2626", "Baseline");
        drawCurve(ob.rows, "#0284c7", "Optimized");
        host.appendChild(svg);

        document.getElementById("scaling-fit-note").textContent =
          "Optimized fit: " + ob.fit.model + " (holdout error: " + (ob.fit.holdout_rel_err_pct ?? "n/a") + "%)" +
          (bb ? " | Baseline fit: " + bb.fit.model + " (holdout error: " + (bb.fit.holdout_rel_err_pct ?? "n/a") + "%)" : "");

        const tblHost = document.getElementById("scaling-table-wrap");
        tblHost.textContent = "";
        const tRows = ob.rows.map((r, i) => {
          const br = bb ? bb.rows[i] : null;
          const badgeClass = r.label === "M" ? "badge-m" : r.label === "P" ? "badge-p" : "badge-na";
          if (r.label === "N/A") {
            return [r.n.toLocaleString(), el("span", { class: badgeClass }, "N/A"), "-", "-", "-", r.reason || ""];
          }
          const sp = br && br.p50_ns && r.p50_ns ? br.p50_ns / r.p50_ns : null;
          return [
            r.n.toLocaleString(),
            el("span", { class: badgeClass }, r.label),
            br && br.p50_ns ? fmtNs(br.p50_ns) : "-",
            fmtNs(r.p50_ns),
            sp !== null ? el("span", { class: sp >= 1.05 ? "good" : "" }, sp.toFixed(2) + "x") : "-",
            r.ns_per_op.toFixed(3) + " ns/op" + (typeof r.alloc_count === "number" ? " | allocs: " + r.alloc_count.toLocaleString() : "")
          ];
        });
        tblHost.appendChild(
          buildTable(["N (" + ob.unit + ")", "Label", "Baseline p50", "Optimized p50", "Speedup", "Details / Reason"], tRows, new Set([0, 2, 3, 4]))
        );
      }

      benchSel.addEventListener("change", renderScalingExplorer);
      metricSel.addEventListener("change", renderScalingExplorer);
      renderScalingExplorer();

      // Interactive Flamegraph Viewer (dynamically populated from discovered profiles)
      const fgWorkload = document.getElementById("fg-workload");
      for (const key of Object.keys(PROFILES)) {
        fgWorkload.appendChild(el("option", { value: key }, key));
      }
      const fgMode = document.getElementById("fg-mode");
      const fgSearch = document.getElementById("fg-search");
      const fgReset = document.getElementById("fg-reset");
      const fgHost = document.getElementById("fg-host");
      const fgStatus = document.getElementById("fg-status");
      const fgMatchInfo = document.getElementById("fg-match-info");
      let zoomPath = "";

      function buildTree(foldedObj, baseObj) {
        const root = { name: "all", path: "", value: 0, delta: 0, children: new Map() };
        const totalCur = Object.values(foldedObj).reduce((a, b) => a + b, 0) || 1;
        const totalBase = baseObj ? (Object.values(baseObj).reduce((a, b) => a + b, 0) || 1) : 1;
        const basePrefix = new Map();
        if (baseObj) {
          for (const [st, cnt] of Object.entries(baseObj)) {
            let p = "";
            for (const part of st.split(";")) {
              p = p ? p + ";" + part : part;
              basePrefix.set(p, (basePrefix.get(p) || 0) + cnt);
            }
          }
        }
        for (const [st, cnt] of Object.entries(foldedObj)) {
          root.value += cnt;
          let cur = root;
          let p = "";
          for (const part of st.split(";")) {
            p = p ? p + ";" + part : part;
            let ch = cur.children.get(part);
            if (!ch) {
              ch = { name: part, path: p, value: 0, delta: 0, children: new Map() };
              cur.children.set(part, ch);
            }
            ch.value += cnt;
            cur = ch;
          }
        }
        if (baseObj) {
          const walk = (n) => {
            if (n.path) n.delta = n.value / totalCur - (basePrefix.get(n.path) || 0) / totalBase;
            for (const c of n.children.values()) walk(c);
          };
          walk(root);
        }
        return root;
      }

      function warmColor(name) {
        let h = 2166136261;
        for (let i = 0; i < name.length; i++) { h ^= name.charCodeAt(i); h = Math.imul(h, 16777619); }
        const u = (h >>> 0) / 0xffffffff;
        return "rgb(" + Math.round(212 + u * 40) + "," + Math.round(96 + (((h >>> 8) & 255) / 255) * 118) + "," + Math.round(48 + (((h >>> 16) & 255) / 255) * 55) + ")";
      }

      function deltaColor(d) {
        const c = Math.max(-0.25, Math.min(0.25, d)) / 0.25;
        if (c < 0) {
          const t = -c;
          return "rgb(" + Math.round(240 - t * 190) + "," + Math.round(244 - t * 110) + "," + Math.round(252 - t * 12) + ")";
        }
        const t = c;
        return "rgb(" + Math.round(250 - t * 20) + "," + Math.round(240 - t * 165) + "," + Math.round(238 - t * 170) + ")";
      }

      function renderFlamegraph() {
        const wl = fgWorkload.value;
        const mode = fgMode.value;
        const query = fgSearch.value.trim().toLowerCase();
        const entry = PROFILES[wl];
        fgHost.textContent = "";
        if (!entry) return;

        const folded = mode === "baseline" ? entry.baseline : entry.optimized;
        const diffBase = mode === "diff" ? entry.baseline : null;
        const tree = buildTree(folded, diffBase);

        let focus = tree;
        if (zoomPath) {
          const parts = zoomPath.split(";");
          let cur = tree;
          for (const p of parts) {
            if (cur.children.has(p)) cur = cur.children.get(p);
            else { cur = tree; zoomPath = ""; break; }
          }
          focus = cur;
        }

        let maxD = 0;
        const getDepth = (n, d) => { if (d > maxD) maxD = d; for (const c of n.children.values()) getDepth(c, d + 1); };
        getDepth(focus, 0);

        const W = 1180, rowH = 20, padX = 12, H = (maxD + 2) * rowH + 16;
        const svg = svgEl("svg", { viewBox: "0 0 " + W + " " + H, width: W, height: H });
        svg.appendChild(svgEl("rect", { x: 0, y: 0, width: W, height: H, fill: "#ffffff" }));

        let matchedSamples = 0;
        const total = Math.max(1, tree.value);
        const focusVal = Math.max(1, focus.value);

        const draw = (n, depth, x, w) => {
          if (w < 1.0) return;
          const y = H - 10 - (depth + 1) * rowH;
          const isMatch = query.length > 0 && n.name.toLowerCase().includes(query);
          if (isMatch) matchedSamples += n.value;
          const fill = isMatch ? "#a855f7" : (n === tree ? "#e2e8f0" : (diffBase ? deltaColor(n.delta) : warmColor(n.name)));
          const g = svgEl("g");
          const rect = svgEl("rect", {
            x: x.toFixed(1), y, width: Math.max(1, w - 0.6).toFixed(1), height: rowH - 1.5, rx: 2,
            fill, stroke: "#ffffff", "stroke-width": 0.6, class: "flame-rect"
          });
          g.appendChild(rect);
          if (w >= 40) {
            const maxC = Math.max(3, Math.floor((w - 8) / 6.3));
            const lbl = n.name.length > maxC ? n.name.slice(0, maxC - 1) + ".." : n.name;
            g.appendChild(svgEl("text", {
              x: (x + 4).toFixed(1), y: y + 13.5, "font-size": 10.5,
              "font-family": "ui-monospace, SFMono-Regular, Menlo, monospace",
              fill: isMatch ? "#ffffff" : "#0f172a", style: "pointer-events:none"
            }, lbl));
          }
          rect.addEventListener("mouseenter", () => {
            const pct = ((n.value / total) * 100).toFixed(2);
            const dTxt = diffBase && n.path ? " | delta=" + (n.delta >= 0 ? "+" : "") + (n.delta * 100).toFixed(2) + " pp" : "";
            fgStatus.textContent = n.name + " | " + n.value + " samples (" + pct + "% of total)" + dTxt + (n.path ? " | stack: " + n.path : "");
          });
          rect.addEventListener("click", () => {
            zoomPath = n.path;
            renderFlamegraph();
          });
          svg.appendChild(g);

          const kids = [...n.children.values()].sort((a, b) => a.name.localeCompare(b.name));
          let cx = x;
          for (const k of kids) {
            const kw = (k.value / n.value) * w;
            draw(k, depth + 1, cx, kw);
            cx += kw;
          }
        };

        draw(focus, 0, padX, W - padX * 2);
        fgHost.appendChild(svg);
        fgMatchInfo.textContent = query ? "Matched: " + ((Math.min(matchedSamples, focusVal) / total) * 100).toFixed(1) + "% of total" : (zoomPath ? "Zoomed: " + focus.name : "");
      }

      fgWorkload.addEventListener("change", () => { zoomPath = ""; renderFlamegraph(); });
      fgMode.addEventListener("change", () => { zoomPath = ""; renderFlamegraph(); });
      fgSearch.addEventListener("input", renderFlamegraph);
      fgReset.addEventListener("click", () => { zoomPath = ""; fgSearch.value = ""; renderFlamegraph(); });
      renderFlamegraph();
    })();
  </script>
</body>
</html>
`;
}

async function main(): Promise<void> {
  const argv = Bun.argv.slice(2);
  let campaignDir = join(REPO_ROOT, "docs", "performance", "campaign");
  let outDir: string | null = null;

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i]!;
    if (arg === "-h" || arg === "--help") {
      console.log(
        "usage: generate_charts.ts [--campaign-dir DIR] [--out-dir DIR]\n\n" +
          "Generate standalone SVGs, flamegraphs, and offline interactive dashboard from campaign data.",
      );
      process.exit(0);
    } else if (arg === "--campaign-dir") {
      campaignDir = resolve(argv[++i]!);
    } else if (arg.startsWith("--campaign-dir=")) {
      campaignDir = resolve(arg.slice("--campaign-dir=".length));
    } else if (arg === "--out-dir") {
      outDir = resolve(argv[++i]!);
    } else if (arg.startsWith("--out-dir=")) {
      outDir = resolve(arg.slice("--out-dir=".length));
    } else {
      console.error(`Unknown argument: ${arg}`);
      process.exit(2);
    }
  }

  const chartsDir = outDir ?? join(campaignDir, "charts");
  mkdirSync(chartsDir, { recursive: true });

  const e2eBasePath = join(campaignDir, "e2e_baseline.json");
  const e2eOptPath = join(campaignDir, "e2e_optimized.json");
  const scBasePath = join(campaignDir, "scaling_baseline.json");
  const scOptPath = join(campaignDir, "scaling_optimized.json");

  for (const p of [e2eBasePath, e2eOptPath, scBasePath, scOptPath]) {
    if (!existsSync(p)) {
      throw new Error(`Missing required campaign data file: ${p}`);
    }
  }

  const e2eBase = (await Bun.file(e2eBasePath).json()) as E2eReport;
  const e2eOpt = (await Bun.file(e2eOptPath).json()) as E2eReport;
  const scBase = (await Bun.file(scBasePath).json()) as ScalingReport;
  const scOpt = (await Bun.file(scOptPath).json()) as ScalingReport;

  await Bun.write(join(chartsDir, "scaling_sweeps.svg"), renderScalingSweepsSvg(scBase, scOpt));
  await Bun.write(join(chartsDir, "e2e_summary.svg"), renderE2eSummarySvg(e2eBase, e2eOpt));
  await Bun.write(join(chartsDir, "memory_allocs.svg"), renderMemoryAllocsSvg(e2eBase, e2eOpt, scBase, scOpt));
  await Bun.write(join(chartsDir, "latency_percentiles.svg"), renderLatencyPercentilesSvg(e2eBase, e2eOpt));

  const hwSvg = renderHwCountersSvg(e2eBase, e2eOpt);
  if (hwSvg) {
    await Bun.write(join(chartsDir, "hw_counters.svg"), hwSvg);
  }

  // Auto-discover all `.folded` profiles (on-CPU and off-CPU) under profiles/optimized & profiles/baseline
  const profBaseDir = join(campaignDir, "profiles", "baseline");
  const profOptDir = join(campaignDir, "profiles", "optimized");
  const profKeys = new Set<string>();
  for (const dir of [profBaseDir, profOptDir]) {
    if (!existsSync(dir)) continue;
    for (const f of readdirSync(dir)) {
      if (f.endsWith(".folded")) {
        profKeys.add(basename(f, ".folded"));
      }
    }
  }

  const embeddedProfiles: Record<string, { baseline: Record<string, number>; optimized: Record<string, number> }> = {};
  const profToolLabel = profilerLabel(e2eOpt.meta);
  const shortAlias: Record<string, string> = { cpubench_fixed: "cpubench", gdi_bench: "gdi" };

  for (const key of [...profKeys].sort()) {
    const baseFoldedPath = join(profBaseDir, `${key}.folded`);
    const optFoldedPath = join(profOptDir, `${key}.folded`);
    const hasBase = existsSync(baseFoldedPath);
    const hasOpt = existsSync(optFoldedPath);
    if (!hasBase && !hasOpt) continue;

    const baseMap = hasBase ? parseFolded(await Bun.file(baseFoldedPath).text()) : new Map<string, number>();
    const optMap = hasOpt ? parseFolded(await Bun.file(optFoldedPath).text()) : new Map<string, number>();
    embeddedProfiles[key] = {
      baseline: Object.fromEntries(baseMap),
      optimized: Object.fromEntries(optMap),
    };

    const short = shortAlias[key] ?? key;
    const isOffCpu = key.endsWith("_offcpu");
    const kindLabel = isOffCpu ? "Off-CPU Flamegraph" : "CPU Flamegraph";
    if (hasBase && baseMap.size > 0) {
      await Bun.write(
        join(chartsDir, `flamegraph_${short}_baseline.svg`),
        renderFlamegraphSvg(
          `${kindLabel} (Baseline): ${key}`,
          `${profToolLabel} on baseline ${String(e2eBase.meta.git_short ?? "")}`,
          baseMap,
        ),
      );
    }
    if (hasOpt && optMap.size > 0) {
      await Bun.write(
        join(chartsDir, `flamegraph_${short}_optimized.svg`),
        renderFlamegraphSvg(
          `${kindLabel} (Optimized): ${key}`,
          `${profToolLabel} on optimized ${String(e2eOpt.meta.git_short ?? "")}`,
          optMap,
        ),
      );
    }
    if (hasBase && hasOpt && baseMap.size > 0 && optMap.size > 0) {
      await Bun.write(
        join(chartsDir, `flamegraph_${short}_diff.svg`),
        renderFlamegraphSvg(
          `Differential ${kindLabel}: ${key}`,
          `Optimized vs Baseline normalized stack share`,
          optMap,
          baseMap,
        ),
      );
    }
  }

  // Render syscall breakdown SVGs if Linux profile JSONs exist under profiles/optimized
  const syscallSvgs: string[] = [];
  if (existsSync(profOptDir)) {
    for (const f of readdirSync(profOptDir).sort()) {
      if (!f.endsWith("_profile.json")) continue;
      const data = (await Bun.file(join(profOptDir, f)).json()) as {
        name?: string;
        syscalls?: { syscalls?: SyscallReportEntry[] };
      };
      if (data.syscalls?.syscalls && data.syscalls.syscalls.length > 0) {
        const lbl = data.name ?? basename(f, "_profile.json");
        const svgName = `syscalls_${lbl}.svg`;
        await Bun.write(join(chartsDir, svgName), renderSyscallsSvg(lbl, data.syscalls.syscalls));
        syscallSvgs.push(svgName);
      }
    }
  }

  await Bun.write(
    join(chartsDir, "index.html"),
    renderInteractiveDashboardHtml(e2eBase, e2eOpt, scBase, scOpt, embeddedProfiles, {
      hwCounters: Boolean(hwSvg),
      syscallSvgs,
    }),
  );

  console.log(`Generated charts, flamegraphs, and interactive dashboard in ${chartsDir}`);
}

await main();
