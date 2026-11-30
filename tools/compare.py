#!/usr/bin/env python3
"""读取 rust/ 与 zig/ 的 bench.json，输出对比表。

用法：python3 tools/compare.py [根目录]
"""

import json
import sys
from pathlib import Path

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


def load(root: Path, name: str) -> dict:
    path = root / name / "bench.json"
    if not path.exists():
        sys.exit(f"缺少 {path}（先跑对应宿主的基准）")
    return json.loads(path.read_text(encoding="utf-8"))


def sample(data: dict, key: str) -> dict | None:
    return data.get("samples", {}).get(key)


def median_or_snapshot(data: dict, key: str) -> float | None:
    stats = sample(data, key)
    if stats is not None:
        return stats["p50"]
    value = data.get(key)
    return value if isinstance(value, (float, int)) else None


def metric_ratio(rust: dict, zig: dict, key: str) -> str:
    if key.startswith("multithread_"):
        if (sample(rust, key) is None) != (sample(zig, key) is None):
            return "—"
    r, z = median_or_snapshot(rust, key), median_or_snapshot(zig, key)
    return f"{z / r:.2f}x" if r and z is not None else "—"


def fmt(v, precision: int = 1) -> str:
    if v is None:
        return "—"
    if isinstance(v, float):
        return f"{v:,.{precision}f}"
    return f"{v:,}"


def main() -> None:
    root = Path(sys.argv[1] if len(sys.argv) > 1 else ".").resolve()
    rust, zig = load(root, "rust"), load(root, "zig")
    print("\n各指标取 p50，旧格式沿用单次快照。")
    print(f"\n{'指标':<22}{'Rust':>14}{'Zig':>14}{'Zig/Rust':>12}")
    print("-" * 64)
    for key, label, unit in ROWS:
        r, z = median_or_snapshot(rust, key), median_or_snapshot(zig, key)
        ratio = metric_ratio(rust, zig, key)
        precision = 3 if unit == "ms" else 1
        print(f"{label + ' (' + unit + ')':<22}{fmt(r, precision):>14}{fmt(z, precision):>14}{ratio:>12}")

    print("\n热重载（连续 5 轮）")
    for key, label in (("alc_load_ms", "装载"), ("alc_unload_ms", "卸载")):
        r, z = rust.get(key), zig.get(key)
        if r and z:
            print(f"  {label}  Rust 均值 {sum(r)/len(r):.2f} ms | Zig 均值 {sum(z)/len(z):.2f} ms")

    print("\nZig/Rust 为数值比。耗时越低越好，吞吐量越高越好。")


if __name__ == "__main__":
    main()
