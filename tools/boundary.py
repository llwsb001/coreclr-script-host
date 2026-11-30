#!/usr/bin/env python3
"""对照宿主循环、原生间接调用与 CoreCLR 边界。"""

import argparse
import math
import os
import platform
import re
import statistics
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
EVENTS = ("cycles:u", "instructions:u", "branch-misses:u")


def measure(binary: Path, phase: str, count: int, *, perf: bool) -> tuple[float, dict[str, int]]:
    command = [str(binary), "--boundary", phase, str(count)]
    env = None
    if perf:
        command = ["perf", "stat", "--no-inherit", "--no-big-num", "-x", ";",
                   "-e", ",".join(EVENTS), "--", *command]
        env = dict(os.environ, LC_ALL="C")
    result = subprocess.run(command, cwd=ROOT, env=env, capture_output=True, text=True)
    if result.returncode != 0:
        raise RuntimeError(f"{binary} {phase} 失败：\n{result.stdout}{result.stderr}")
    sample = re.search(r"^boundary_ns=([0-9.]+)$", result.stdout, re.MULTILINE)
    if not sample or not math.isfinite(ns := float(sample[1])) or ns <= 0:
        raise RuntimeError(f"{binary} {phase} 缺少有效耗时：\n{result.stdout}")

    counters = {}
    if perf:
        for line in result.stderr.splitlines():
            fields = line.split(";")
            if len(fields) >= 5 and fields[2] in EVENTS:
                if not fields[0].isdigit() or float(fields[4]) < 90.0:
                    raise RuntimeError(f"硬件计数器不可用或运行时间不足 90%：{line}")
                counters[fields[2]] = int(fields[0])
        if counters.keys() != set(EVENTS):
            raise RuntimeError(f"perf 缺少硬件事件：\n{result.stderr}")
    return ns, counters


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--rounds", type=int, default=5)
    parser.add_argument("--iters", type=int)
    parser.add_argument("--perf", action="store_true", help="采集 Linux 用户态硬件计数")
    parser.add_argument("--cpp", type=Path, help="同时对照 C++ 宿主的双向调用")
    args = parser.parse_args()
    count = args.iters if args.iters is not None else (50_000_000 if args.perf else 5_000_000)
    if args.rounds <= 0 or not 2 <= count <= 2_147_483_647:
        parser.error("rounds 须为正数，iters 须在 2 到 2147483647 之间")
    if args.perf and sys.platform != "linux":
        parser.error("--perf 需要 Linux perf stat")

    phases = ["loop", "native", "managed"]
    if platform.machine().lower() in ("x86_64", "amd64"):
        phases.append("native_endbr")
    if args.cpp:
        phases.extend(("static", "hostcall"))
    suffix = ".exe" if sys.platform == "win32" else ""
    binaries = {
        "Rust": ROOT / f"rust/target/release/script-host{suffix}",
        "Zig": ROOT / f"zig/zig-out/bin/script-host{suffix}",
    }
    jobs = [(name, phase) for phase in phases for name in binaries]
    if args.cpp:
        binaries["C++"] = args.cpp.resolve()
        jobs.extend(("C++", phase) for phase in ("static", "hostcall"))

    samples = {job: [] for job in jobs}
    counts = {job: {event: [] for event in EVENTS} for job in jobs}
    low = count // 2
    for round_no in range(args.rounds):
        forward = round_no % 2 == 0
        for name, phase in jobs if forward else reversed(jobs):
            binary = binaries[name]
            if args.perf:
                pair = (low, count) if forward else (count, low)
                runs = {iterations: measure(binary, phase, iterations, perf=True) for iterations in pair}
                ns, total = runs[count]
                _, base = runs[low]
                for event in EVENTS:
                    counts[name, phase][event].append((total[event] - base[event]) / (count - low))
            else:
                ns, _ = measure(binary, phase, count, perf=False)
            samples[name, phase].append(ns)

    print(f"{platform.system()} {platform.machine()}，每轮 {count:,} 次，{args.rounds} 轮")
    print("| 宿主 | 路径 | p50 ns/call（min–max） |"
          + (" cycles/call | instructions/call | branch-misses/call |" if args.perf else ""))
    print("| --- | --- | ---: |" + (" ---: | ---: | ---: |" if args.perf else ""))
    for job, values in samples.items():
        name, phase = job
        row = f"| {name} | {phase} | {statistics.median(values):.3f} ({min(values):.3f}–{max(values):.3f}) |"
        if args.perf:
            row += "".join(f" {statistics.median(counts[job][event]):.4f} |" for event in EVENTS)
        print(row)

    print("\n| 宿主 | 循环 ns | 原生间接调用增量 ns | CLR 边界增量 ns | ENDBR64 增量 ns |")
    print("| --- | ---: | ---: | ---: | ---: |")
    for name in ("Rust", "Zig"):
        loop, native, managed = (samples[name, phase] for phase in ("loop", "native", "managed"))
        indirect = statistics.median(call - base for call, base in zip(native, loop))
        transition = statistics.median(call - base for call, base in zip(managed, native))
        endbr = samples.get((name, "native_endbr"))
        endbr_delta = f"{statistics.median(call - base for call, base in zip(endbr, native)):.3f}" if endbr else "—"
        print(f"| {name} | {statistics.median(loop):.3f} | {indirect:.3f} | {transition:.3f} | {endbr_delta} |")


if __name__ == "__main__":
    try:
        main()
    except (OSError, RuntimeError, ValueError) as error:
        sys.exit(str(error))
