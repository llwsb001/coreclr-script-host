#!/usr/bin/env python3
"""交错采样：R Z R Z ... 消除机器随时间漂移带来的假差异。

顺序跑（先 Rust 后 Zig）会把「机器此刻快不快」混进结论：
同一台 runner 上，两个进程相隔 100 秒，实测能差出 2 倍。
交错采样让两侧共享同一段时间窗口，取中位数比较。

用法：python3 tools/ab.py [轮数]
"""

import json
import statistics
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ROUNDS = int(sys.argv[1]) if len(sys.argv) > 1 else 5

METRICS = [
    ("runtime_init_ms", "运行时初始化", "ms"),
    ("load_asm_ms", "加载程序集 + Init", "ms"),
    ("static_ns", "静态函数指针", "ns/call"),
    ("trampoline_ns", "跳板 + 字典", "ns/call"),
    ("reflection_ns", "反射 Invoke", "ns/call"),
    ("reflection_bytes", "反射每次分配", "B/call"),
    ("hostcall_ns", "C# → 宿主", "ns/call"),
    ("multithread_ns", "4 线程并发", "ns/call"),
]


def run(host: str) -> dict:
    if host == "rust":
        cmd, cwd = [str(ROOT / "rust/target/release/script-host")], ROOT
        bench = ROOT / "rust/bench.json"
    else:
        cmd, cwd = [str(ROOT / "zig/zig-out/bin/script-host")], ROOT / "zig"
        bench = ROOT / "zig/bench.json"
    subprocess.run(cmd, cwd=cwd, stdout=subprocess.DEVNULL,
                   stderr=subprocess.DEVNULL, check=True)
    return json.loads(bench.read_text())


def main() -> None:
    # 先各热机一遍，丢掉
    for h in ("rust", "zig"):
        run(h)

    samples = {"rust": [], "zig": []}
    for i in range(ROUNDS):
        for h in ("rust", "zig"):
            samples[h].append(run(h))
        print(f"  第 {i + 1}/{ROUNDS} 轮完成", file=sys.stderr)

    print(f"\n交错采样 {ROUNDS} 轮，中位数（括号内为最小–最大）\n")
    print(f"{'指标':<24}{'Rust':>22}{'Zig':>22}{'Zig/Rust':>10}")
    print("-" * 80)
    for key, label, unit in METRICS:
        cells = []
        for h in ("rust", "zig"):
            vals = [s[key] for s in samples[h]]
            cells.append((statistics.median(vals), min(vals), max(vals)))
        (rmed, rmin, rmax), (zmed, zmin, zmax) = cells
        ratio = f"{zmed / rmed:.2f}x" if rmed else "—"
        print(f"{label + ' (' + unit + ')':<24}"
              f"{f'{rmed:,.1f} ({rmin:,.1f}–{rmax:,.1f})':>22}"
              f"{f'{zmed:,.1f} ({zmin:,.1f}–{zmax:,.1f})':>22}{ratio:>10}")

    print("\n判读：区间重叠就说明差异落在噪声里；区间不重叠才值得追。\n")


if __name__ == "__main__":
    main()
