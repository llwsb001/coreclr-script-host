#!/usr/bin/env python3
"""在独立进程中对比 runtimeconfig，或验证指定的 .NET 版本。"""

import argparse
import json
import os
import re
import resource
import subprocess
import sys
from pathlib import Path
from statistics import median


ROOT = Path(__file__).resolve().parent.parent
HOSTS = {
    "rust": ROOT / "rust/target/release/script-host",
    "zig": ROOT / "zig/zig-out/bin/script-host",
}
METRICS = ("static_ns", "reflection_ns", "reflection_bytes", "alc_unload_ms")
HEAP_LIMIT = 256 * 1024 * 1024
CONTROLS = {
    "System.GC.Server": False,
    "System.Runtime.TieredCompilation": True,
    "System.Runtime.TieredPGO": True,
}
VARIANTS = {
    "workstation": {},
    "server": {"System.GC.Server": True},
    "tiered-off": {"System.Runtime.TieredCompilation": False},
    "pgo-off": {"System.Runtime.TieredPGO": False},
    "heap-256-mib": {"System.GC.HeapHardLimit": HEAP_LIMIT},
}
ENV_OVERRIDES = {
    f"{prefix}_{key}"
    for prefix in ("dotnet", "complus")
    for key in ("gcserver", "tieredcompilation", "tieredpgo", "gcheaphardlimit")
}


def run_host(host: str, env: dict[str, str], log: Path, *args: str) -> str:
    result = subprocess.run(
        [HOSTS[host], *args], cwd=ROOT, env=env, stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT, encoding="utf-8", timeout=90,
    )
    log.write_text(result.stdout, encoding="utf-8")
    if result.returncode != 0:
        sys.exit(f"{host} {args} 退出 {result.returncode}\n{result.stdout}")
    return result.stdout


def measure(host: str, config: Path, out: Path, env: dict[str, str], framework: str) -> tuple[dict, str, str]:
    out.mkdir(parents=True, exist_ok=True)
    bench = out / "bench.json"
    env = dict(env, SCRIPTHOST_RUNTIMECONFIG=str(config), SCRIPTHOST_BENCH_OUT=str(bench))
    output = run_host(host, env, out / "bench.log")
    version = re.search(r"\[c#\] \.NET (\d+\.\d+\.\d+)", output)
    gc = re.search(r"runtime gc=(\w+) gc_budget_bytes=(\d+) processors=(\d+)", output)
    if version is None or not version[1].startswith(f"{framework}.") or gc is None:
        sys.exit(f"{host} 运行时与预期的 .NET {framework} 不符，见 {out / 'bench.log'}")
    return json.loads(bench.read_text(encoding="utf-8")), version[1], gc[0]


def framework_checks(config: dict, out: Path, env: dict[str, str], framework: str) -> None:
    config["runtimeOptions"]["framework"]["version"] = f"{framework}.0"
    config["runtimeOptions"]["rollForward"] = "LatestPatch"
    path = out / "GameScripts.runtimeconfig.json"
    path.write_text(json.dumps(config, indent=2), encoding="utf-8")
    env = dict(env, SCRIPTHOST_RUNTIMECONFIG=str(path))
    for host in HOSTS:
        target = out / host
        target.mkdir(exist_ok=True)
        abi_log = run_host(host, env, target / "abi.log", "--check-abi")
        fxr = re.search(r"hostfxr\s*:\s*(.+)", abi_log)
        if fxr is None or not Path(fxr[1].strip()).parent.name.startswith(f"{framework}."):
            sys.exit(f"{host} 未从独立 SDK 根目录选择 {framework}.x hostfxr，见 {target / 'abi.log'}")
        run_host(host, env, target / "lifetimes.log", "--check-lifetimes")
        bench, version, _ = measure(host, path, target, env, framework)
        print(f"{host} hostfxr {Path(fxr[1].strip()).parent.name} / .NET {version} "
              f"ABI、生命周期和完整基准通过，反射 {bench['reflection_bytes']:.1f} B/call")


def variant_checks(config: dict, out: Path, env: dict[str, str], rounds: int) -> None:
    options = config["runtimeOptions"] | {"rollForward": "LatestPatch"}
    framework = options["framework"]["version"].rsplit(".", 1)[0]
    controls = options.get("configProperties", {}) | CONTROLS
    controls.pop("System.GC.HeapHardLimit", None)
    paths = {}
    for name, patch in VARIANTS.items():
        config_properties = controls | patch
        path = out / name / "GameScripts.runtimeconfig.json"
        path.parent.mkdir(exist_ok=True)
        path.write_text(json.dumps({"runtimeOptions": options | {"configProperties": config_properties}}, indent=2),
                        encoding="utf-8")
        paths[name] = path

    cases = list(paths)
    results = {(name, host): [] for name in cases for host in HOSTS}
    for round_number in range(rounds):
        shift = round_number % len(cases)
        hosts = list(HOSTS) if round_number % 2 == 0 else list(reversed(HOSTS))
        for name in cases[shift:] + cases[:shift]:
            for host in hosts:
                target = out / name / f"round-{round_number + 1}" / host
                bench, version, gc = measure(host, paths[name], target, env, framework)
                want_gc = "server" if name == "server" else "workstation"
                if f"gc={want_gc} " not in gc or (
                    name == "heap-256-mib" and f"gc_budget_bytes={HEAP_LIMIT} " not in gc
                ):
                    sys.exit(f"{name} {host} 的运行时设置未生效：{gc}")
                results[name, host].append(bench["samples"])
                print(f"{name} {host} #{round_number + 1} .NET {version} {gc}", flush=True)

    print("\n| 变体 | 宿主 | 静态（ns/call） | 反射（ns/call） | 反射分配（B/call） | ALC 卸载（ms） |")
    print("|---|---|---:|---:|---:|---:|")
    for (name, host), samples in results.items():
        cells = []
        for key, digits in zip(METRICS, (2, 2, 1, 3)):
            values = [item[key]["p50"] for item in samples]
            cell = f"{median(values):.{digits}f}"
            if len(values) > 1 and min(values) != max(values):
                cell += f" ({min(values):.{digits}f}–{max(values):.{digits}f})"
            cells.append(cell)
        print(f"| {name} | {host} | {' | '.join(cells)} |")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--assembly", type=Path, default=ROOT / "shared/dotnet/bin/Release/net10.0/GameScripts.dll")
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--framework", choices=("8.0", "9.0", "10.0"))
    parser.add_argument("--rounds", type=int, default=3)
    args = parser.parse_args()
    if args.rounds < 1:
        parser.error("--rounds 至少为 1")
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    assembly = args.assembly.resolve(strict=True)
    out = args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    config = json.loads(assembly.with_suffix(".runtimeconfig.json").read_text(encoding="utf-8"))
    env = {key: value for key, value in os.environ.items() if key.casefold() not in ENV_OVERRIDES}
    env.update(SCRIPTHOST_ASSEMBLY=str(assembly), SCRIPTHOST_REPORT_RUNTIME="1")
    if args.framework:
        framework_checks(config, out, env, args.framework)
    else:
        variant_checks(config, out, env, args.rounds)


if __name__ == "__main__":
    main()
