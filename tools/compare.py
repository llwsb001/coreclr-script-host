#!/usr/bin/env python3
"""读取 rust/ 与 zig/ 的 bench.json，输出对比表。

用法：python3 tools/compare.py [根目录]
"""

import json
import sys
from pathlib import Path

ROOT = Path(sys.argv[1] if len(sys.argv) > 1 else ".").resolve()

ROWS = [
    ("runtime_init_ms", "运行时初始化", "ms"),
    ("load_asm_ms", "加载程序集 + Init", "ms"),
    ("first_call_ms", "首次进入脚本（含 JIT）", "ms"),
    ("static_ns", "静态函数指针", "ns/call"),
    ("trampoline_ns", "跳板 + 字典", "ns/call"),
    ("reflection_ns", "反射 Invoke", "ns/call"),
    ("reflection_bytes", "反射每次分配", "B/call"),
    ("hostcall_ns", "C# → 宿主", "ns/call"),
    ("multithread_ns", "4 线程并发", "ns/call"),
    ("multithread_mops", "4 线程吞吐", "M 调用/秒"),
]


def load(name: str) -> dict:
    path = ROOT / name / "bench.json"
    if not path.exists():
        sys.exit(f"缺少 {path}（先跑对应宿主的基准）")
    return json.loads(path.read_text())


def fmt(v) -> str:
    if v is None:
        return "—"
    if isinstance(v, float):
        return f"{v:,.1f}"
    return f"{v:,}"


def main() -> None:
    rust, zig = load("rust"), load("zig")
    print(f"\n{'指标':<22}{'Rust':>14}{'Zig':>14}{'Zig/Rust':>12}")
    print("-" * 64)
    for key, label, unit in ROWS:
        r, z = rust.get(key), zig.get(key)
        if r is None or z is None:
            ratio = "—"
        elif r == 0:
            ratio = "—"
        else:
            ratio = f"{z / r:.2f}x"
        print(f"{label + ' (' + unit + ')':<22}{fmt(r):>14}{fmt(z):>14}{ratio:>12}")

    print("\n热重载（连续 5 轮）")
    for key, label in (("alc_load_ms", "装载"), ("alc_unload_ms", "卸载")):
        r, z = rust.get(key), zig.get(key)
        if r and z:
            print(f"  {label}  Rust 均值 {sum(r)/len(r):.2f} ms | Zig 均值 {sum(z)/len(z):.2f} ms")

    print("\n注：比值 > 1 表示 Zig 更慢，< 1 表示 Zig 更快；同机同程序集，可直接横向比。\n")


if __name__ == "__main__":
    main()
