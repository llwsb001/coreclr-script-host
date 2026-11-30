#!/usr/bin/env python3
"""检查两侧的性能阈值。用法：python3 tools/check_perf.py [根目录]"""

import argparse
import json
import math
import sys
from pathlib import Path

from compare import load


def main() -> int:
    parser = argparse.ArgumentParser(description="检查两侧的性能阈值")
    parser.add_argument("root", nargs="?", type=Path, default=Path("."))
    args = parser.parse_args()
    thresholds = json.loads(Path(__file__).with_name("thresholds.json").read_text(encoding="utf-8"))
    static_max = thresholds["static_ns_max"]
    reflection_max = thresholds["reflection_ns_max"]
    ratio_min = thresholds["reflection_ratio_min"]

    passed = True
    for host in ("rust", "zig"):
        samples = load(args.root, host)["samples"]
        static = samples["static_ns"]["min"]
        reflection = samples["reflection_ns"]["min"]
        if not all(math.isfinite(value) and value > 0 for value in (static, reflection)):
            sys.exit(f"{host} 的静态指针或反射耗时无效")

        ratio = reflection / static
        print(f"{host}: 静态指针 {static:.3f} ns/call（上限 {static_max}），"
              f"反射 {reflection:.3f} ns/call（上限 {reflection_max}），"
              f"反射/静态 {ratio:.4f}x（下限 {ratio_min}）")
        if static > static_max:
            print(f"{host}: 静态指针超过性能阈值")
            passed = False
        if reflection > reflection_max:
            print(f"{host}: 反射调用超过性能阈值")
            passed = False
        if ratio < ratio_min:
            print(f"{host}: 反射相对静态调用低于 {ratio_min}x")
            passed = False
    return 0 if passed else 1


if __name__ == "__main__":
    sys.exit(main())
