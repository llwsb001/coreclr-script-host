#!/usr/bin/env python3
"""检查两侧的性能阈值。用法：python3 tools/check_perf.py [根目录]"""

import json
import math
import sys
from pathlib import Path

from compare import load


def main() -> int:
    root = Path(sys.argv[1] if len(sys.argv) > 1 else ".").resolve()
    thresholds = json.loads(Path(__file__).with_name("thresholds.json").read_text(encoding="utf-8"))
    static_max = thresholds["static_ns_max"]
    ratio_min = thresholds["reflection_ratio_min"]

    passed = True
    for host in ("rust", "zig"):
        samples = load(root, host)["samples"]
        static = samples["static_ns"]["min"]
        reflection = samples["reflection_ns"]["min"]
        if not all(math.isfinite(value) and value > 0 for value in (static, reflection)):
            sys.exit(f"{host} 的静态指针或反射耗时无效")

        ratio = reflection / static
        within_limits = static <= static_max and ratio >= ratio_min
        status = "通过" if within_limits else "超过性能阈值"
        print(f"{host}: 静态指针 {static:.3f} ns/call（上限 {static_max}），"
              f"反射 {ratio:.2f}x（下限 {ratio_min}）｜{status}")
        passed &= within_limits
    return 0 if passed else 1


if __name__ == "__main__":
    sys.exit(main())
