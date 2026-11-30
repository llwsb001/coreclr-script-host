import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

CHECK = Path(__file__).resolve().with_name("check_perf.py")


class PerformanceGateTest(unittest.TestCase):
    def test_each_threshold_blocks_a_regression(self) -> None:
        cases = [
            (12, 54, ""),
            (10, 38, ""),
            (8, 75, ""),
            (12.1, 55, "静态指针超过性能阈值"),
            (8, 75.1, "反射调用超过性能阈值"),
            (10, 37.9, "反射相对静态调用低于"),
        ]
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            for host in ("rust", "zig"):
                (root / host).mkdir()
            for static, reflection, failure in cases:
                with self.subTest(static=static, reflection=reflection):
                    normal = {"samples": {"static_ns": {"min": 8}, "reflection_ns": {"min": 46}}}
                    fixture = {"samples": {"static_ns": {"min": static}, "reflection_ns": {"min": reflection}}}
                    (root / "rust/bench.json").write_text(json.dumps(normal), encoding="utf-8")
                    (root / "zig/bench.json").write_text(json.dumps(fixture), encoding="utf-8")
                    result = subprocess.run([sys.executable, CHECK, root], capture_output=True, text=True)
                    self.assertEqual(result.returncode, int(bool(failure)), result.stdout + result.stderr)
                    if failure:
                        self.assertIn(failure, result.stdout)


if __name__ == "__main__":
    unittest.main()
