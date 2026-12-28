#!/usr/bin/env bun
/**
 * Linux eBPF, perf, and system-level profiler for Zine (Prompt Section 3.1).
 *
 * Automatically detects available kernel/user profiling tools (`bpftrace`, `perf`,
 * BCC, `strace`, `/usr/bin/time`) and permissions without weakening kernel security.
 * Scopes collection to the benchmark child process tree and writes machine-readable
 * JSON plus folded on-CPU / off-CPU stacks compatible with `generate_charts.ts`.
 *
 * Usage:
 *   bun tests/performance/profile_linux.ts --out-dir <dir> --name <label> [--freq 999] -- <cmd...>
 *   bun tests/performance/profile_linux.ts --detect-only [--out-dir <dir>]
 */

import { existsSync, mkdirSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";

interface ToolCapabilities {
  platform: string;
  arch: string;
  kernel: string;
  perf_event_paranoid: number | null;
  kptr_restrict: number | null;
  kallsyms_readable: boolean;
  perf_path: string | null;
  perf_prefix: string[];
  perf_version: string | null;
  perf_stat_ok: boolean;
  perf_hw_pmu_ok: boolean;
  perf_stat_error: string | null;
  perf_record_ok: boolean;
  perf_record_event: string | null;
  perf_record_error: string | null;
  bpftrace_path: string | null;
  bpftrace_prefix: string[];
  bpftrace_version: string | null;
  bpftrace_ok: boolean;
  bpftrace_error: string | null;
  bcc_tools: string[];
  strace_path: string | null;
  strace_version: string | null;
  valgrind_path: string | null;
  gnu_time_path: string | null;
  gaps: string[];
}

interface SyscallEntry {
  syscall: string;
  pct_time: number;
  seconds: number;
  usecs_per_call: number;
  calls: number;
  errors: number;
}

interface StackRank {
  fn: string;
  samples: number;
  pct: number;
}

function cmdProbe(cmd: string[], timeoutMs = 5000): { ok: boolean; stdout: string; stderr: string; exitCode: number } {
  try {
    const p = Bun.spawnSync({ cmd, stdout: "pipe", stderr: "pipe", timeout: timeoutMs });
    return {
      ok: p.exitCode === 0,
      stdout: p.stdout.toString("utf8").trim(),
      stderr: p.stderr.toString("utf8").trim(),
      exitCode: p.exitCode,
    };
  } catch (err) {
    return { ok: false, stdout: "", stderr: String(err), exitCode: -1 };
  }
}

function readSysctlInt(path: string): number | null {
  try {
    if (!existsSync(path)) return null;
    const raw = readFileSync(path, "utf8").trim();
    const v = Number.parseInt(raw, 10);
    return Number.isFinite(v) ? v : null;
  } catch {
    return null;
  }
}

function isKallsymsReadable(): boolean {
  try {
    if (!existsSync("/proc/kallsyms")) return false;
    const sample = readFileSync("/proc/kallsyms", "utf8").slice(0, 512);
    for (const line of sample.split("\n")) {
      const m = /^([0-9a-fA-F]+)\s/.exec(line);
      if (m && m[1] !== "0000000000000000" && m[1] !== "00000000") return true;
    }
    return false;
  } catch {
    return false;
  }
}

export function detectCapabilities(tmpDir: string): ToolCapabilities {
  const gaps: string[] = [];
  const kernel = cmdProbe(["uname", "-srm"]).stdout || `${process.platform} ${process.arch}`;
  const perfEventParanoid = readSysctlInt("/proc/sys/kernel/perf_event_paranoid");
  const kptrRestrict = readSysctlInt("/proc/sys/kernel/kptr_restrict");
  const kallsymsReadable = isKallsymsReadable();

  const perfPath = Bun.which("perf");
  const sudoPath = Bun.which("sudo");
  const canSudo = sudoPath !== null && cmdProbe([sudoPath, "-n", "true"]).ok;
  let perfPrefix: string[] = perfPath ? [perfPath] : [];
  let perfVersion: string | null = null;
  let perfStatOk = false;
  let perfHwPmuOk = false;
  let perfStatError: string | null = null;
  let perfRecordOk = false;
  let perfRecordEvent: string | null = null;
  let perfRecordError: string | null = null;

  if (perfPath) {
    perfVersion = cmdProbe([perfPath, "--version"]).stdout || null;
    const tryPrefixes = canSudo ? [[perfPath], [sudoPath!, "-n", perfPath]] : [[perfPath]];
    for (const prefix of tryPrefixes) {
      const hwRes = cmdProbe([...prefix, "stat", "-x,", "-e", "instructions,cycles", "--", "true"]);
      const hwParsed = parsePerfStatCsv(hwRes.stderr);
      if (hwRes.ok && hwParsed.instructions && hwParsed.instructions > 0) {
        perfPrefix = prefix;
        perfStatOk = true;
        perfHwPmuOk = true;
        perfStatError = null;
        break;
      }
      const swRes = cmdProbe([...prefix, "stat", "-x,", "-e", "task-clock,page-faults,context-switches", "--", "true"]);
      if (swRes.ok) {
        perfPrefix = prefix;
        perfStatOk = true;
        perfHwPmuOk = false;
        perfStatError = "hardware PMU counters unavailable (<not supported> in VM); using software perf events";
        break;
      }
      perfStatError = hwRes.stderr.split("\n")[0] || swRes.stderr.split("\n")[0] || `exit ${swRes.exitCode}`;
    }
    if (!perfStatOk) {
      gaps.push(`perf stat unavailable (${perfStatError ?? "unknown"})`);
    } else if (!perfHwPmuOk) {
      gaps.push(
        "vPMU hardware counters (instructions/cycles/cache-misses) unavailable in VM; using perf SW events + optional callgrind Ir",
      );
    }

    const recFile = join(tmpDir, ".probe_perf.data");
    const recAttempts: Array<{ prefix: string[]; event: string | null }> = [];
    for (const prefix of tryPrefixes) {
      if (perfHwPmuOk) recAttempts.push({ prefix, event: null });
      recAttempts.push({ prefix, event: "cpu-clock" });
    }
    for (const attempt of recAttempts) {
      const evArgs = attempt.event ? ["-e", attempt.event] : [];
      const recRes = cmdProbe([
        ...attempt.prefix,
        "record",
        ...evArgs,
        "-F",
        "99",
        "-o",
        recFile,
        "--",
        "sleep",
        "0.03",
      ]);
      const recSize = existsSync(recFile) ? statSync(recFile).size : 0;
      Bun.spawnSync(attempt.prefix.length > 1 ? ["sudo", "-n", "rm", "-f", recFile] : ["rm", "-f", recFile]);
      if (recRes.ok && recSize > 256) {
        perfPrefix = attempt.prefix;
        perfRecordOk = true;
        perfRecordEvent = attempt.event ?? "cycles";
        perfRecordError = null;
        break;
      }
      perfRecordError =
        recRes.stderr.split("\n")[0] || (recSize <= 256 ? "empty perf.data" : `exit ${recRes.exitCode}`);
    }
    if (!perfRecordOk) {
      gaps.push(`perf record unavailable (${perfRecordError ?? "unknown"})`);
    }
  } else {
    gaps.push("perf binary not installed");
  }

  const bpftracePath = Bun.which("bpftrace");
  let bpftracePrefix: string[] = bpftracePath ? [bpftracePath] : [];
  let bpftraceVersion: string | null = null;
  let bpftraceOk = false;
  let bpftraceError: string | null = null;
  if (bpftracePath) {
    bpftraceVersion = cmdProbe([bpftracePath, "--version"]).stdout || null;
    const btPrefixes = canSudo ? [[bpftracePath], [sudoPath!, "-n", bpftracePath]] : [[bpftracePath]];
    for (const prefix of btPrefixes) {
      const probe = cmdProbe([...prefix, "-e", "BEGIN { exit(); }"]);
      if (probe.ok) {
        bpftracePrefix = prefix;
        bpftraceOk = true;
        bpftraceError = null;
        break;
      }
      bpftraceError = probe.stderr.split("\n")[0] || `exit ${probe.exitCode}`;
    }
    if (!bpftraceOk) {
      gaps.push(`bpftrace eBPF unavailable without elevated capabilities (${bpftraceError ?? "unknown"})`);
    }
  } else {
    gaps.push("bpftrace not installed");
  }

  const bccCandidates = [
    "offcputime-bpfcc",
    "offcputime",
    "syscount-bpfcc",
    "syscount",
    "funclatency-bpfcc",
    "funclatency",
    "profile-bpfcc",
  ];
  const bccTools = bccCandidates.filter((t) => Bun.which(t) !== null);
  if (bccTools.length === 0) {
    gaps.push("BCC tools not installed");
  }

  const stracePath = Bun.which("strace");
  const straceVersion = stracePath ? cmdProbe([stracePath, "-V"]).stdout.split("\n")[0] || null : null;
  if (!stracePath) gaps.push("strace not installed");

  const valgrindPath = Bun.which("valgrind");
  const gnuTimePath = existsSync("/usr/bin/time") ? "/usr/bin/time" : Bun.which("time");
  if (!kallsymsReadable) {
    gaps.push(`kernel symbols restricted (kptr_restrict=${String(kptrRestrict)}); stacks will be user-space only`);
  }

  return {
    platform: process.platform,
    arch: process.arch,
    kernel,
    perf_event_paranoid: perfEventParanoid,
    kptr_restrict: kptrRestrict,
    kallsyms_readable: kallsymsReadable,
    perf_path: perfPath,
    perf_prefix: perfPrefix,
    perf_version: perfVersion,
    perf_stat_ok: perfStatOk,
    perf_hw_pmu_ok: perfHwPmuOk,
    perf_stat_error: perfStatError,
    perf_record_ok: perfRecordOk,
    perf_record_event: perfRecordEvent,
    perf_record_error: perfRecordError,
    bpftrace_path: bpftracePath,
    bpftrace_prefix: bpftracePrefix,
    bpftrace_version: bpftraceVersion,
    bpftrace_ok: bpftraceOk,
    bpftrace_error: bpftraceError,
    bcc_tools: bccTools,
    strace_path: stracePath,
    strace_version: straceVersion,
    valgrind_path: valgrindPath,
    gnu_time_path: gnuTimePath,
    gaps,
  };
}

/** Collapse `perf script` output into `a;b;c count` folded stacks. */
export function collapsePerfScript(scriptText: string): {
  folded: Record<string, number>;
  totalSamples: number;
  unresolvedFrames: number;
  totalFrames: number;
} {
  const folded: Record<string, number> = {};
  let currentFrames: string[] = [];
  let totalSamples = 0;
  let unresolvedFrames = 0;
  let totalFrames = 0;

  const flush = (): void => {
    if (currentFrames.length === 0) return;
    // perf script prints leaf first; reverse to root->leaf for flamegraphs
    const stack = currentFrames.reverse().join(";");
    folded[stack] = (folded[stack] ?? 0) + 1;
    totalSamples += 1;
    currentFrames = [];
  };

  for (const raw of scriptText.split(/\r?\n/)) {
    if (raw.trim().length === 0) {
      flush();
      continue;
    }
    if (/^\s+/.test(raw)) {
      // Frame line: `        7f123456 func_name+0x12 (/path/to/bin)`
      const trimmed = raw.trim();
      const parts = trimmed.split(/\s+/);
      if (parts.length < 2) continue;
      let sym = parts.slice(1).join(" ");
      // Strip trailing `(/path/to/binary)` module annotation and `+0x...` offset
      sym = sym.replace(/\s+\([^)]*\)\s*$/, "").trim();
      sym = sym.replace(/\+0x[0-9a-fA-F]+$/, "").trim();
      sym = sym.replaceAll(";", ":");
      totalFrames += 1;
      if (!sym || sym === "[unknown]" || sym.startsWith("0x")) {
        unresolvedFrames += 1;
        sym = "[unknown]";
      }
      currentFrames.push(sym);
    } else {
      // New sample header line
      flush();
    }
  }
  flush();

  return { folded, totalSamples, unresolvedFrames, totalFrames };
}

function rankFolded(folded: Record<string, number>): {
  topSelf: StackRank[];
  topInclusive: StackRank[];
  total: number;
} {
  const selfByFn: Record<string, number> = {};
  const inclByFn: Record<string, number> = {};
  let total = 0;
  for (const [stack, count] of Object.entries(folded)) {
    total += count;
    const frames = stack.split(";");
    const leaf = frames[frames.length - 1]!;
    selfByFn[leaf] = (selfByFn[leaf] ?? 0) + count;
    for (const f of new Set(frames)) {
      inclByFn[f] = (inclByFn[f] ?? 0) + count;
    }
  }
  const toRank = (rec: Record<string, number>): StackRank[] =>
    Object.entries(rec)
      .sort((a, b) => b[1] - a[1])
      .slice(0, 20)
      .map(([fn, samples]) => ({
        fn,
        samples,
        pct: total > 0 ? Number(((100 * samples) / total).toFixed(2)) : 0,
      }));
  return { topSelf: toRank(selfByFn), topInclusive: toRank(inclByFn), total };
}

/** Parse `perf stat -x,` CSV lines into numeric counters. */
export function parsePerfStatCsv(csvText: string): Record<string, number> {
  const out: Record<string, number> = {};
  for (const raw of csvText.split(/\r?\n/)) {
    const line = raw.trim();
    if (!line || line.startsWith("#")) continue;
    const cols = line.split(",");
    if (cols.length < 3) continue;
    const rawVal = cols[0]!.trim();
    const rawEvent = cols[2]!.trim().replace(/:[ukHG]+$/, "");
    if (!rawVal || rawVal === "<not supported>" || rawVal === "<not counted>") continue;
    const num = Number.parseFloat(rawVal);
    if (!Number.isFinite(num)) continue;
    out[rawEvent] = (out[rawEvent] ?? 0) + num;
  }
  if (out.instructions && out.cycles) {
    out.ipc = Number((out.instructions / out.cycles).toFixed(4));
  }
  if (out["cache-references"] && out["cache-misses"]) {
    out.cache_miss_rate_pct = Number(((100 * out["cache-misses"]) / out["cache-references"]).toFixed(3));
  }
  if (out.branches && out["branch-misses"]) {
    out.branch_miss_rate_pct = Number(((100 * out["branch-misses"]) / out.branches).toFixed(3));
  }
  return out;
}

/** Parse `strace -f -c -w` summary table into structured entries. */
function parseStraceSummary(text: string): { total_time_s: number; total_calls: number; syscalls: SyscallEntry[] } {
  const syscalls: SyscallEntry[] = [];
  let totalTime = 0;
  let totalCalls = 0;
  for (const raw of text.split(/\r?\n/)) {
    const line = raw.trim();
    if (!line || line.startsWith("%") || line.startsWith("-")) continue;
    // Format: `% time   seconds  usecs/call   calls  [errors] syscall`
    const m = /^([0-9.]+)\s+([0-9.]+)\s+(\d+)\s+(\d+)\s+(?:(\d+)\s+)?([A-Za-z0-9_]+)$/.exec(line);
    if (!m) continue;
    const entry: SyscallEntry = {
      pct_time: Number.parseFloat(m[1]!),
      seconds: Number.parseFloat(m[2]!),
      usecs_per_call: Number.parseInt(m[3]!, 10),
      calls: Number.parseInt(m[4]!, 10),
      errors: m[5] ? Number.parseInt(m[5], 10) : 0,
      syscall: m[6]!,
    };
    if (entry.syscall === "total") {
      totalTime = entry.seconds;
      totalCalls = entry.calls;
    } else {
      syscalls.push(entry);
    }
  }
  syscalls.sort((a, b) => b.seconds - a.seconds || b.calls - a.calls);
  return { total_time_s: totalTime, total_calls: totalCalls, syscalls };
}

/** Parse bpftrace off-CPU output blocks (`@[stack]: ns`) into folded stacks (microseconds). */
function parseBpftraceOffCpu(text: string): Record<string, number> {
  const folded: Record<string, number> = {};
  let currentStack: string[] | null = null;
  for (const raw of text.split(/\r?\n/)) {
    const start = /^@offcpu\[/.exec(raw);
    if (start) {
      currentStack = [];
      continue;
    }
    if (currentStack !== null) {
      const endMatch = /^\]:\s*(\d+)/.exec(raw.trim());
      if (endMatch) {
        const ns = Number.parseInt(endMatch[1]!, 10);
        const us = Math.max(1, Math.round(ns / 1000));
        if (currentStack.length > 0 && ns > 0) {
          const key = [...currentStack].reverse().join(";");
          folded[key] = (folded[key] ?? 0) + us;
        }
        currentStack = null;
      } else {
        let frame = raw
          .trim()
          .replace(/\+0x[0-9a-fA-F]+$/, "")
          .replaceAll(";", ":");
        if (frame.endsWith(",")) frame = frame.slice(0, -1).trim();
        if (frame) currentStack.push(frame);
      }
    }
  }
  return folded;
}

/** Parse GNU `/usr/bin/time -v` output for child peak RSS, page faults, and context switches. */
function parseGnuTimeV(text: string): Record<string, number> {
  const out: Record<string, number> = {};
  const patterns: Array<[string, RegExp, number]> = [
    ["user_s", /User time \(seconds\):\s+([0-9.]+)/, 1],
    ["sys_s", /System time \(seconds\):\s+([0-9.]+)/, 1],
    ["max_rss_bytes", /Maximum resident set size \(kbytes\):\s+(\d+)/, 1024],
    ["page_faults", /Major \(requiring I\/O\) page faults:\s+(\d+)/, 1],
    ["page_reclaims", /Minor \(reclaiming a frame\) page faults:\s+(\d+)/, 1],
    ["voluntary_csw", /Voluntary context switches:\s+(\d+)/, 1],
    ["involuntary_csw", /Involuntary context switches:\s+(\d+)/, 1],
    ["fs_inputs", /File system inputs:\s+(\d+)/, 1],
    ["fs_outputs", /File system outputs:\s+(\d+)/, 1],
  ];
  for (const [key, re, scale] of patterns) {
    const m = re.exec(text);
    if (m) out[key] = Number.parseFloat(m[1]!) * scale;
  }
  return out;
}

function cleanEnv(): Record<string, string | undefined> {
  const env: Record<string, string | undefined> = { ...process.env };
  for (const k of ["ZINE_VIRTUAL_CLOCK_NS", "ZINE_CLOCK_STEP_NS", "ZINE_TRACE", "ZINE_TRACE_INSN", "ZINE_PROFILE"]) {
    delete env[k];
  }
  return env;
}

async function runProfile(
  cmd: string[],
  outDir: string,
  name: string,
  freq: number,
  runCallgrind: boolean,
  caps: ToolCapabilities,
): Promise<void> {
  mkdirSync(outDir, { recursive: true });
  const env = cleanEnv();

  const report: Record<string, unknown> = {
    name,
    cmd,
    timestamp_utc: new Date().toISOString().replace(/\.\d{3}Z$/, "Z"),
    capabilities: caps,
    perf_stat: null,
    time_v: null,
    on_cpu: null,
    off_cpu: null,
    ebpf: null,
    syscalls: null,
    callgrind_simulated: null,
    notes: [] as string[],
  };
  const notes = report.notes as string[];

  // 1. Hardware/software counters via perf stat + GNU /usr/bin/time -v (clean, separate run)
  if (caps.gnu_time_path) {
    const t0 = Bun.nanoseconds();
    const res = Bun.spawnSync({
      cmd: [caps.gnu_time_path, "-v", ...cmd],
      env,
      stdout: "ignore",
      stderr: "pipe",
      timeout: 120_000,
    });
    const wallMs = Number(((Bun.nanoseconds() - t0) / 1e6).toFixed(3));
    if (res.exitCode === 0) {
      report.time_v = { wall_ms: wallMs, ...parseGnuTimeV(res.stderr.toString("utf8")) };
    } else {
      notes.push(`time -v run failed with exit ${res.exitCode}`);
    }
  }

  if (caps.perf_path && caps.perf_stat_ok) {
    const csvPath = join(outDir, `${name}_perf_stat.csv`);
    writeFileSync(csvPath, "");
    const events = caps.perf_hw_pmu_ok
      ? "instructions,cycles,cache-references,cache-misses,branches,branch-misses,page-faults,context-switches,cpu-migrations,task-clock"
      : "task-clock,page-faults,minor-faults,major-faults,context-switches,cpu-migrations";
    const res = Bun.spawnSync({
      cmd: [...caps.perf_prefix, "stat", "-x,", "-o", csvPath, "-e", events, "--", ...cmd],
      env,
      stdout: "ignore",
      stderr: "pipe",
      timeout: 120_000,
    });
    if (res.exitCode === 0 && existsSync(csvPath)) {
      report.perf_stat = parsePerfStatCsv(readFileSync(csvPath, "utf8"));
    } else {
      notes.push(`perf stat failed (exit ${res.exitCode}): ${res.stderr.toString("utf8").trim().split("\n")[0] ?? ""}`);
    }
  } else {
    notes.push(`perf stat skipped: ${caps.perf_stat_error ?? "unavailable"}`);
  }

  // 2. On-CPU call-stack sampling via perf record + perf script -> folded stacks
  if (caps.perf_path && caps.perf_record_ok) {
    const perfData = join(outDir, `${name}_perf.data`);
    const evArgs = caps.perf_record_event && caps.perf_record_event !== "cycles" ? ["-e", caps.perf_record_event] : [];
    let rec = Bun.spawnSync({
      cmd: [
        ...caps.perf_prefix,
        "record",
        ...evArgs,
        "-F",
        String(freq),
        "-g",
        "--call-graph",
        "dwarf,16384",
        "-o",
        perfData,
        "--",
        ...cmd,
      ],
      env,
      stdout: "ignore",
      stderr: "pipe",
      timeout: 180_000,
    });
    let callGraphMode = "dwarf,16384";
    if (rec.exitCode !== 0) {
      callGraphMode = "fp";
      rec = Bun.spawnSync({
        cmd: [...caps.perf_prefix, "record", ...evArgs, "-F", String(freq), "-g", "-o", perfData, "--", ...cmd],
        env,
        stdout: "ignore",
        stderr: "pipe",
        timeout: 180_000,
      });
    }
    if (rec.exitCode === 0 && existsSync(perfData)) {
      const script = Bun.spawnSync({
        cmd: [...caps.perf_prefix, "script", "-i", perfData],
        env,
        stdout: "pipe",
        stderr: "pipe",
        timeout: 120_000,
      });
      if (script.exitCode === 0) {
        const { folded, totalSamples, unresolvedFrames, totalFrames } = collapsePerfScript(
          script.stdout.toString("utf8"),
        );
        const foldedPath = join(outDir, `${name}.folded`);
        const sorted = Object.keys(folded)
          .sort()
          .map((k) => `${k} ${folded[k]}\n`)
          .join("");
        await Bun.write(foldedPath, sorted);
        const ranked = rankFolded(folded);
        const recStderr = rec.stderr.toString("utf8");
        const lostMatch = /LOST\s+(\d+)/i.exec(recStderr);
        report.on_cpu = {
          profiler: `Linux perf record -e ${caps.perf_record_event ?? "cycles"} -F ${freq} --call-graph ${callGraphMode}`,
          event: caps.perf_record_event ?? "cycles",
          sampling_hz: freq,
          total_samples: totalSamples,
          unresolved_frames: unresolvedFrames,
          total_frames: totalFrames,
          dropped_events: lostMatch ? Number.parseInt(lostMatch[1]!, 10) : 0,
          folded_path: foldedPath,
          top_self: ranked.topSelf,
          top_inclusive: ranked.topInclusive,
        };
      } else {
        notes.push(`perf script failed: ${script.stderr.toString("utf8").trim().split("\n")[0] ?? ""}`);
      }
      Bun.spawnSync(caps.perf_prefix.length > 1 ? ["sudo", "-n", "rm", "-f", perfData] : ["rm", "-f", perfData]);
    } else {
      notes.push(`perf record failed: ${rec.stderr.toString("utf8").trim().split("\n")[0] ?? ""}`);
    }
  } else {
    notes.push(`perf record skipped: ${caps.perf_record_error ?? "unavailable"}`);
  }

  // 3. eBPF off-CPU + syscall/futex latency histograms via bpftrace (in-kernel aggregation, PID-scoped)
  if (caps.bpftrace_path && caps.bpftrace_ok) {
    const btScriptPath = join(outDir, `${name}_ebpf.bt`);
    const btOutPath = join(outDir, `${name}_ebpf.txt`);
    const btScript = String.raw`
tracepoint:sched:sched_switch /args->prev_pid == cpid/ {
  @off_start[tid] = nsecs;
}
tracepoint:sched:sched_switch /args->next_pid == cpid && @off_start[tid]/ {
  $dur = nsecs - @off_start[tid];
  @offcpu[ustack(12)] = sum($dur);
  @offcpu_ns = hist($dur);
  delete(@off_start[tid]);
}
tracepoint:raw_syscalls:sys_enter /pid == cpid/ {
  @sys_start[tid] = nsecs;
  @sys_id[tid] = args->id;
  @sys_cnt[args->id] = count();
}
tracepoint:raw_syscalls:sys_exit /pid == cpid && @sys_start[tid]/ {
  $d = nsecs - @sys_start[tid];
  @sys_lat_ns = hist($d);
  @sys_total_ns[@sys_id[tid]] = sum($d);
  delete(@sys_start[tid]);
  delete(@sys_id[tid]);
}
tracepoint:syscalls:sys_enter_futex /pid == cpid/ {
  @futex_start[tid] = nsecs;
}
tracepoint:syscalls:sys_exit_futex /pid == cpid && @futex_start[tid]/ {
  @futex_lat_ns = hist(nsecs - @futex_start[tid]);
  delete(@futex_start[tid]);
}
END {
  clear(@off_start);
  clear(@sys_start);
  clear(@sys_id);
  clear(@futex_start);
}
`;
    await Bun.write(btScriptPath, btScript);
    // bpftrace -c parses argv directly (not via /bin/sh), so avoid single-quoting simple paths.
    const btCmd = cmd.some((c) => /\s|['"]/.test(c))
      ? `/bin/sh -c "${cmd
          .map((c) => `'${c.replaceAll("'", "'\\''")}'`)
          .join(" ")
          .replaceAll('"', '\\"')}"`
      : cmd.join(" ");
    const btRes = Bun.spawnSync({
      cmd: [...caps.bpftrace_prefix, "-c", btCmd, btScriptPath],
      env,
      stdout: "pipe",
      stderr: "pipe",
      timeout: 180_000,
    });
    const btText = btRes.stdout.toString("utf8");
    await Bun.write(
      btOutPath,
      btText + (btRes.stderr.length ? `\n--- stderr ---\n${btRes.stderr.toString("utf8")}` : ""),
    );
    if (btRes.exitCode === 0) {
      const offFolded = parseBpftraceOffCpu(btText);
      const offCount = Object.values(offFolded).reduce((a, b) => a + b, 0);
      let offFoldedPath: string | null = null;
      if (offCount > 0) {
        offFoldedPath = join(outDir, `${name}_offcpu.folded`);
        await Bun.write(
          offFoldedPath,
          Object.keys(offFolded)
            .sort()
            .map((k) => `${k} ${offFolded[k]}\n`)
            .join(""),
        );
      }
      report.off_cpu = {
        profiler: "bpftrace tracepoint:sched:sched_switch (PID-scoped, microseconds)",
        total_us: offCount,
        folded_path: offFoldedPath,
        top_stacks: rankFolded(offFolded).topSelf,
      };
      report.ebpf = {
        tool: caps.bpftrace_version ?? "bpftrace",
        raw_output_path: btOutPath,
      };
    } else {
      notes.push(
        `bpftrace run failed (exit ${btRes.exitCode}): ${btRes.stderr.toString("utf8").trim().split("\n")[0] ?? ""}`,
      );
    }
  } else {
    notes.push(`bpftrace eBPF skipped: ${caps.bpftrace_error ?? "not installed"}`);
  }

  // 4. Syscall breakdown via strace -f -c -w (separate run; works even without eBPF privileges)
  if (caps.strace_path) {
    const straceOut = join(outDir, `${name}_strace.txt`);
    const stRes = Bun.spawnSync({
      cmd: [caps.strace_path, "-f", "-c", "-w", "-o", straceOut, "--", ...cmd],
      env,
      stdout: "ignore",
      stderr: "pipe",
      timeout: 120_000,
    });
    if (stRes.exitCode === 0 && existsSync(straceOut)) {
      const parsed = parseStraceSummary(readFileSync(straceOut, "utf8"));
      report.syscalls = {
        tool: caps.strace_version ?? "strace -f -c -w",
        raw_output_path: straceOut,
        ...parsed,
      };
    } else {
      notes.push(
        `strace failed (exit ${stRes.exitCode}): ${stRes.stderr.toString("utf8").trim().split("\n")[0] ?? ""}`,
      );
    }
  } else {
    notes.push("strace skipped: not installed");
  }

  // 5. Optional Callgrind simulated instruction count (Ir) when vPMU HW counters are absent
  if (runCallgrind && caps.valgrind_path) {
    const cgOut = join(outDir, `${name}_callgrind.out`);
    const cgRes = Bun.spawnSync({
      cmd: [caps.valgrind_path, "--tool=callgrind", `--callgrind-out-file=${cgOut}`, "--", ...cmd],
      env,
      stdout: "ignore",
      stderr: "pipe",
      timeout: 300_000,
    });
    const cgStderr = cgRes.stderr.toString("utf8");
    const irMatch = /Collected\s*:\s*([0-9,]+)/.exec(cgStderr);
    if (cgRes.exitCode === 0 && irMatch) {
      report.callgrind_simulated = {
        measurement_type: "simulated (valgrind --tool=callgrind Ir)",
        ir_total: Number.parseInt(irMatch[1]!.replaceAll(",", ""), 10),
        raw_output_path: cgOut,
      };
    } else {
      notes.push(`callgrind failed (exit ${cgRes.exitCode})`);
    }
  }

  const outJson = join(outDir, `${name}_profile.json`);
  await Bun.write(outJson, JSON.stringify(report, null, 2) + "\n");
  console.log(`Wrote Linux profile report to ${outJson}`);
  if (report.perf_stat) {
    const ps = report.perf_stat as Record<string, number>;
    console.log(
      `  perf stat: insns=${((ps.instructions ?? 0) / 1e6).toFixed(1)}M cycles=${((ps.cycles ?? 0) / 1e6).toFixed(1)}M IPC=${(ps.ipc ?? 0).toFixed(2)} cache_miss=${(ps.cache_miss_rate_pct ?? 0).toFixed(2)}%`,
    );
  }
  if (report.on_cpu) {
    const oc = report.on_cpu as { total_samples: number; top_self: StackRank[] };
    const top = oc.top_self
      .slice(0, 5)
      .map((e) => `${e.fn} (${e.pct}%)`)
      .join(", ");
    console.log(`  on-CPU (${oc.total_samples} samples): ${top}`);
  }
  if (report.syscalls) {
    const sc = report.syscalls as { total_calls: number; total_time_s: number; syscalls: SyscallEntry[] };
    const top = sc.syscalls
      .slice(0, 5)
      .map((s) => `${s.syscall}:${s.calls}(${(s.seconds * 1e3).toFixed(2)}ms)`)
      .join(", ");
    console.log(`  syscalls (${sc.total_calls} total, ${(sc.total_time_s * 1e3).toFixed(2)} ms): ${top}`);
  }
  if (notes.length > 0) {
    console.log(`  notes: ${notes.join("; ")}`);
  }
}

function usage(): never {
  console.error(
    "Usage:\n" +
      "  bun tests/performance/profile_linux.ts --detect-only [--out-dir <dir>]\n" +
      "  bun tests/performance/profile_linux.ts --out-dir <dir> --name <label> [--freq 999] [--callgrind] -- <cmd...>",
  );
  process.exit(2);
}

async function main(): Promise<void> {
  const argv = Bun.argv.slice(2);
  const split = argv.indexOf("--");
  const head = split < 0 ? argv : argv.slice(0, split);
  const cmd = split < 0 ? [] : argv.slice(split + 1);

  let outDir = ".scratch/profiles";
  let name = "workload";
  let freq = 999;
  let detectOnly = false;
  let runCallgrind = false;

  for (let i = 0; i < head.length; i++) {
    const a = head[i]!;
    if (a === "-h" || a === "--help") usage();
    else if (a === "--detect-only") detectOnly = true;
    else if (a === "--callgrind") runCallgrind = true;
    else if (a === "--out-dir") outDir = head[++i] ?? usage();
    else if (a.startsWith("--out-dir=")) outDir = a.slice("--out-dir=".length);
    else if (a === "--name") name = head[++i] ?? usage();
    else if (a.startsWith("--name=")) name = a.slice("--name=".length);
    else if (a === "--freq") freq = Number.parseInt(head[++i] ?? "", 10);
    else if (a.startsWith("--freq=")) freq = Number.parseInt(a.slice("--freq=".length), 10);
    else usage();
  }
  if (!Number.isInteger(freq) || freq < 1) usage();

  const resolvedOut = resolve(outDir);
  mkdirSync(resolvedOut, { recursive: true });
  const caps = detectCapabilities(resolvedOut);
  await Bun.write(join(resolvedOut, "capabilities.json"), JSON.stringify(caps, null, 2) + "\n");

  if (detectOnly) {
    console.log(JSON.stringify(caps, null, 2));
    return;
  }
  if (cmd.length === 0) usage();
  await runProfile(cmd, resolvedOut, name, freq, runCallgrind, caps);
}

if (import.meta.main) {
  await main();
}
