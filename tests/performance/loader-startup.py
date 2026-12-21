#!/usr/bin/env python3
"""Compare two native Zine builds on the same minimal PE import workload."""

import argparse
import json
import os
from pathlib import Path
import statistics
import subprocess
import time


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    bench = commands.add_parser("measure")
    bench.add_argument("baseline", type=Path)
    bench.add_argument("candidate", type=Path)
    bench.add_argument("output", type=Path)
    plot = commands.add_parser("plot")
    plot.add_argument("results", type=Path)
    args = parser.parse_args()
    if args.command == "plot":
        plot_results(args.results)
        return
    binaries = [args.baseline.resolve(), args.candidate.resolve()]
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    source = output / "main.c"
    source.write_text(
        "__declspec(dllimport) void __stdcall ExitProcess(unsigned);\n"
        "void entry(void) { ExitProcess(0); }\n"
    )
    subprocess.run(
        ["i686-w64-mingw32-gcc", "-Os", "-s", "-nostdlib", "-Wl,-e,_entry",
         source.name, "-lkernel32", "-o", "main.exe"],
        cwd=output, check=True,
    )

    rows: list[dict[str, object]] = []
    for power in range(12):
        count = 10**power
        if count > 1000:
            rows.append(dict(path_entries=count, label="N/A", reason="1,000-directory fixture limit"))
            continue
        dirs = [output / "paths" / str(i) for i in range(count)]
        for directory in dirs:
            directory.mkdir(parents=True, exist_ok=True)
        env = dict(os.environ, PATH=os.pathsep.join(map(str, dirs)))
        samples = [[], []]
        for pair in range(18):
            for index in (pair % 2, 1 - pair % 2):
                start = time.perf_counter_ns()
                subprocess.run(
                    [binaries[index], "--quiet", "--no-gui", "--", "main.exe"],
                    cwd=output, env=env, check=True, capture_output=True, timeout=10,
                )
                if pair >= 2:
                    samples[index].append((time.perf_counter_ns() - start) / 1e6)
        medians = list(map(statistics.median, samples))
        rows.append(dict(path_entries=count, label="M", elapsed_ms=samples, median_ms=medians))

    results = output / "startup.json"
    results.write_text(json.dumps(rows, indent=2) + "\n")
    plot_results(results)


def plot_results(results: Path):
    rows = json.loads(results.read_text())
    measured: list[tuple[int, list[float]]] = [
        (row["path_entries"], row["median_ms"]) for row in rows if row["label"] == "M"
    ]
    max_ms = max(max(medians) for _, medians in measured)
    curves = []
    colors = ("#0b579c", "#12754a")
    for index, color in enumerate(colors):
        points = []
        for power, (count, medians) in enumerate(measured):
            x = 65 + power * 58
            y = 250 - medians[index] / max_ms * 200
            points.append(f"{x},{y}")
            curves.append(f'<circle cx="{x}" cy="{y}" r="4" fill="{color}">'
                          f'<title>{count} entries, '
                          f'{medians[index]:.3f} ms</title></circle>')
        curves.append(f'<polyline points="{" ".join(points)}" fill="none" stroke="{color}"/>')
    ticks = [f'<text x="{65 + i * 58}" y="273" text-anchor="middle">10^{i}</text>'
             for i in range(12)]
    results.with_suffix(".svg").write_text(
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 750 300">'
        '<title>Native guest startup by number of PATH entries</title>'
        '<text x="20" y="22">Median startup in ms, baseline blue and candidate green</text>'
        f'<text x="12" y="55">{max_ms:.0f}</text><text x="30" y="250">0</text>'
        '<path d="M60 50 V250 H720" fill="none" stroke="black"/>'
        + "".join(ticks + curves) + "</svg>\n"
    )


if __name__ == "__main__":
    main()
