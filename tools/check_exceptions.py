#!/usr/bin/env python3
"""在独立进程中检查 Rust 和 Zig 的三个异常边界场景。"""

import os
import resource
import signal
import subprocess
import sys
import tempfile
from pathlib import Path


ROOT = Path(__file__).resolve().parent.parent
HOSTS = {
    "rust": ROOT / "rust/target/release/script-host",
    "zig": ROOT / "zig/zig-out/bin/script-host",
}


def probe(binary: Path, mode: str, env: dict[str, str]) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [binary, mode], cwd=ROOT, env=env, capture_output=True, text=True, timeout=30
    )


def expect(out: subprocess.CompletedProcess[str], condition: bool) -> None:
    if not condition:
        sys.exit(f"{out.args}: 终止状态 {out.returncode}\n{out.stdout}\n{out.stderr}")


def native_outcome(out: subprocess.CompletedProcess[str]) -> str:
    expect(out, "[exception] C++ callback entered" in out.stderr)
    if out.returncode == -signal.SIGABRT:
        expect(out, "native callback threw" in out.stderr)
        return "SIGABRT (6)，C++ 运行时报告未捕获"
    expect(out, out.returncode == 0)
    if "[exception] returned=1" in out.stdout and "[exception] managed catch:" in out.stderr:
        return "退出 0，托管 catch"
    expect(out, "[exception] returned=2" in out.stdout and "[exception] C++ catch:" in out.stderr)
    return "退出 0，原生 catch"


def main() -> None:
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    with tempfile.TemporaryDirectory(prefix="coreclr-exceptions-") as tmp:
        library = Path(tmp) / ("probe.dylib" if sys.platform == "darwin" else "probe.so")
        subprocess.run(
            [os.environ.get("CXX", "c++"), "-std=c++17", "-shared", "-fPIC",
             ROOT / "tools/native_throw.cpp", "-o", library],
            check=True,
        )
        env = dict(os.environ, SCRIPTHOST_THROW_LIBRARY=str(library))
        native_results = {}
        for host, binary in HOSTS.items():
            guarded = probe(binary, "--guarded-throw", env)
            expect(guarded, guarded.returncode == 0 and guarded.stdout.count("[error] id=4") == 3)
            print(f"{host} guarded: 退出 0，上报 3 次")

            uncaught = probe(binary, "--failfast", env)
            expect(uncaught, uncaught.returncode == -signal.SIGABRT
                   and "InvalidOperationException: uncaught across boundary" in uncaught.stderr)
            print(f"{host} managed uncaught: SIGABRT (6)，InvalidOperationException")

            native_results[host] = native_outcome(probe(binary, "--native-throw", env))
            print(f"{host} native callback: {native_results[host]}")
        if len(set(native_results.values())) != 1:
            sys.exit(f"两侧原生回调行为不一致：{native_results}")


if __name__ == "__main__":
    main()
