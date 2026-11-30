#!/usr/bin/env python3
"""读取两侧采样分布。用法：python3 tools/ab.py [根目录]"""

import sys
from pathlib import Path

from compare import ROWS, fmt, load, median_or_snapshot, metric_ratio, sample


def distribution(data: dict, key: str, precision: int) -> str:
    stats = sample(data, key)
    if stats is None:
        return fmt(median_or_snapshot(data, key), precision)
    p50, minimum, p95 = (fmt(stats[stat], precision) for stat in ("p50", "min", "p95"))
    return f"{p50} ({minimum}–{p95})"


def main() -> None:
    root = Path(sys.argv[1] if len(sys.argv) > 1 else ".").resolve()
    rust, zig = load(root, "rust"), load(root, "zig")
    print("\n各指标显示 p50（min–p95）。单个数值来自一次进程启动或旧格式快照。\n")
    print(f"{'指标':<24}  {'Rust':>24}  {'Zig':>24}  {'Zig/Rust':>10}")
    print("-" * 88)
    for key, label, unit in [
        *ROWS,
        ("alc_load_ms", "ALC 装载", "ms"),
        ("alc_unload_ms", "ALC 卸载", "ms"),
    ]:
        precision = 3 if unit == "ms" else 1
        print(f"{label + ' (' + unit + ')':<24}  "
              f"{distribution(rust, key, precision):>24}  {distribution(zig, key, precision):>24}  "
              f"{metric_ratio(rust, zig, key):>10}")


if __name__ == "__main__":
    main()
