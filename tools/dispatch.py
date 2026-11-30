#!/usr/bin/env python3
"""生成实例分派代码，比较每次调用耗时和 JIT 代码大小。"""

import argparse
import os
import re
import shutil
import subprocess
import tempfile
from pathlib import Path

SOURCE = Path(__file__).resolve().parents[1] / "experiments/dispatch"
SIZES = (1, 8, 32, 128, 512, 1024)
STRATEGIES = ("dictionary", "switch", "stubs")


def generate(path: Path) -> None:
    lines = ["static unsafe partial class DispatchBench", "{",
             f"    static readonly int[] ScriptCounts = [{', '.join(map(str, SIZES))}];",
             "    static Routes CreateRoutes(int count) => count switch", "    {"]
    lines.extend(f"        {size} => Generated{size}.Create()," for size in SIZES)
    lines.extend(['        _ => throw new System.ArgumentOutOfRangeException(nameof(count)),',
                  "    };"])
    for size in SIZES:
        lines.extend([f"    static class Generated{size}", "    {",
                      "        public static Routes Create() => new(&SwitchTick,", "        ["])
        lines.extend(f"            &Stub{id}," for id in range(size))
        lines.extend(["        ]);", "        static void SwitchTick(int id, int delta)",
                      "        {", "            switch (id)", "            {"])
        lines.extend(f"                case {id}: Instances[{id}].Tick(delta); break;" for id in range(size))
        lines.extend(["                default: throw new System.ArgumentOutOfRangeException(nameof(id));",
                      "            }", "        }"])
        lines.extend(f"        static void Stub{id}(int _, int delta) => Instances[{id}].Tick(delta);"
                     for id in range(size))
        lines.append("    }")
    lines.append("}")
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")


def jit_sizes(disasm: str) -> dict[tuple[int, str], int]:
    bodies = {}
    method = None
    for line in disasm.splitlines():
        header = re.match(r"; Assembly listing for method (DispatchBench(?:[.+]Generated\d+)?):(\w+)\(", line)
        if header:
            method = header.groups()
        size = re.match(r"; Total bytes of code (\d+)", line)
        if method and size:
            if method in bodies:
                raise RuntimeError(f"方法被重复编译：{method}")
            bodies[method] = int(size[1])
            method = None

    results = {}
    for count in SIZES:
        name = f"DispatchBench+Generated{count}"
        # 不同平台的 JIT 可能用 + 或 . 打印嵌套类型。
        if (name, "SwitchTick") not in bodies:
            name = f"DispatchBench.Generated{count}"
        try:
            results[count, "dictionary"] = bodies["DispatchBench", "DictionaryTick"]
            results[count, "switch"] = bodies[name, "SwitchTick"]
            results[count, "stubs"] = sum(bodies[name, f"Stub{id}"] for id in range(count))
        except KeyError as error:
            raise RuntimeError(f"缺少 {count} 个实例的 JIT 代码大小：{error.args[0]}") from error
    return results


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--rounds", type=int, default=15)
    parser.add_argument("--repeats", type=int, default=32, help="每轮重复 65536 次调用序列的次数")
    args = parser.parse_args()
    if args.rounds <= 0 or not 1 <= args.repeats <= 32_767:
        parser.error("rounds 须为正数，repeats 须在 1 到 32767 之间")

    with tempfile.TemporaryDirectory(prefix="coreclr-dispatch-") as temp:
        work = Path(temp)
        for name in ("Dispatch.csproj", "Program.cs"):
            shutil.copyfile(SOURCE / name, work / name)
        generate(work / "Generated.cs")
        subprocess.run(["dotnet", "build", "-c", "Release", "-o", str(work / "app")], cwd=work, check=True)
        app = ["dotnet", str(work / "app/Dispatch.dll")]
        timing = subprocess.check_output([*app, str(args.rounds), str(args.repeats)], text=True)
        disasm = work / "jit.log"
        env = dict(os.environ, DOTNET_JitDisasm="DictionaryTick SwitchTick Stub*",
                   DOTNET_JitStdOutFile=str(disasm))
        subprocess.run([*app, "0", "1"], env=env, check=True)
        sizes = jit_sizes(disasm.read_text(encoding="utf-8"))

    samples = {}
    for line in timing.splitlines():
        size, strategy, low, median, high = line.split("\t")
        samples[int(size), strategy] = f"{median} ({low}–{high})"
    print(f"每轮 {65_536 * args.repeats:,} 次，{args.rounds} 轮")
    print("| 实例数 | 分派方式 | p50 ns/call（min–max） | JIT 指令字节数 |")
    print("| ---: | --- | ---: | ---: |")
    for size in SIZES:
        for strategy in STRATEGIES:
            print(f"| {size} | {strategy} | {samples[size, strategy]} | {sizes[size, strategy]} |")


if __name__ == "__main__":
    main()
