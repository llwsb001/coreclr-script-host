# 跨边界与实例分派实验

## 性能门禁

门禁调整前，10 次 Linux CI 的反射倍率落在 5.01×–6.65×，反射耗时的最小样本约为 33–55 ns/call。后续一次 CI 测得 Rust 静态 7.90 ns、反射 34.06 ns，倍率为 4.31×，两项绝对耗时均在已观察到的正常范围内。最终把倍率下限设为 3.8×，比这次样本低约 12%。门禁保留静态调用的 12 ns/call 上限，并把反射上限设为 75 ns/call。每侧取 20 轮的最小值，减少调度尖峰的影响。 [阈值配置](../tools/thresholds.json) · [低倍率 CI 样本](https://github.com/llwsb001/coreclr-script-host/actions/runs/46418345739/job/141846751248) · [正常及退化样本测试](../tools/test_check_perf.py)

两侧在每轮静态调用前后读取当前托管线程的分配字节数。任一轮分配量非零时，宿主以失败退出。

## 原生调用基线和 C++ 对照

从仓库根目录执行。C++ 对照需要 Linux 或 macOS、.NET 10 SDK 和 C++17 编译器。用非系统路径安装 SDK 时，将该目录设为 `DOTNET_ROOT`。

```bash
dotnet build -c Release shared/dotnet
cargo build --release --locked --manifest-path rust/Cargo.toml
zig build --build-file zig/build.zig -Doptimize=ReleaseFast
bash cpp/build.sh
cpp/bin/script-host --check-abi
uv run tools/boundary.py --rounds 9 --cpp cpp/bin/script-host
```

三条基线路径依次执行空循环、经 C ABI 函数指针调用原生空函数、经同签名指针调用托管空入口。计时从预热结束开始。每轮 Rust、Zig 交错取样，下一轮反转顺序。两条相邻路径的同轮差值分别估计原生间接调用和 CLR 转换的增量。

Apple M4、macOS ARM64、.NET 10.0.15、Rust 1.98.0 与 Zig 0.17.1。每轮 500 万次，9 轮。

| 宿主 | 空循环 ns/call | 原生间接调用增量 ns/call | CLR 转换增量 ns/call |
| --- | ---: | ---: | ---: |
| Rust | 0.227 | 0.469 | 1.859 |
| Zig | 0.228 | 0.906 | 1.460 |

C++ 通过 hostfxr 加载同一份 `GameScripts.dll`。它用托管入口对照 `HostApi` 的大小和字段偏移，从注册回调取得 `StaticTick`，并调用同一 `HostCallBench` 验证反向累加结果。下表是同一批测量的中位数和样本区间。

| 宿主 | 宿主 → C#，ns/call | C# → 宿主，ns/call |
| --- | ---: | ---: |
| Rust | 2.757（2.582–2.819） | 2.700（2.604–2.746） |
| Zig | 2.779（2.620–2.841） | 3.173（3.113–3.295） |
| C++ | 2.660（2.604–3.417） | 2.702（2.687–2.783） |

三者的正向区间重叠。反向路径里 Zig 比 Rust 和 C++ 多约 0.5 ns/call。反汇编显示，Zig 的 `Touch` 保存并恢复帧指针和返回地址，Rust 和 C++ 的 `Touch` 都只做一次加法后返回。给 Zig 加上 `-fomit-frame-pointer` 后，反向中位数从 3.109 降至 2.695 ns/call，落回 Rust 和 C++ 的区间。共享 ABI 给三者提供相同的调用契约，编译选项仍会影响回调生成的指令。

```bash
zig build-exe -O ReleaseFast -lc -fomit-frame-pointer zig/src/main.zig \
  -femit-bin=zig/zig-out/bin/script-host-no-frame
zig/zig-out/bin/script-host-no-frame --boundary hostcall 5000000
```

### Linux 硬件计数和 ENDBR64

```bash
uv run tools/boundary.py --perf --rounds 5
```

`perf stat` 只统计主线程的用户态 cycles、instructions 和 branch misses。每个样本分别运行完整和一半调用次数，用计数差除以调用次数差，抵消大部分进程启动和固定预热开销。脚本遇到缺失事件或计数器运行时间不足 90% 时会失败。 [perf stat 文档](https://github.com/torvalds/linux/blob/master/tools/perf/Documentation/perf-stat.txt)

x86-64 另外运行两条经过同一间接调用循环的原生入口，分别执行 `ret` 和 `endbr64; ret`。两者的差值估计额外指令的成本。启用 IBT 时，CPU 检查间接跳转目标的第一条指令，实际启用状态由目标系统决定。 [Linux CET 文档](https://www.kernel.org/doc/html/v6.10/arch/x86/shstk.html)

GitHub Actions 的 Linux x86-64 runner 使用 AMD EPYC 7763，虚拟化平台报告为 Microsoft。每轮 500 万次，共 5 轮。两侧的间接调用约为 1.25 ns，CLR 转换约为 6.23 ns。 [Linux CI 日志](https://github.com/llwsb001/coreclr-script-host/actions/runs/46416780561/job/141841393851)

| 宿主 | 空循环 ns/call | 原生间接调用增量 ns/call | CLR 转换增量 ns/call | ENDBR64 增量 ns/call |
| --- | ---: | ---: | ---: | ---: |
| Rust | 0.319 | 1.256 | 6.233 | −0.005 |
| Zig | 0.316 | 1.250 | 6.231 | −0.001 |

普通原生入口与 ENDBR64 入口的耗时区间重叠，这批样本未分辨出额外指令的开销。该 AMD runner 和开发机虚拟机均未暴露 CPU PMU。

另一次 CI 使用 Intel Xeon 6975P-C（KVM）和 .NET 10.0.15。使用 2,500 万和 5,000 万次调用的差值计算计数，每条路径取 3 轮的中位数。下表每个单元格依次给出 Rust 和 Zig 的每次调用计数。 [PMU 采集日志](https://github.com/llwsb001/coreclr-script-host/actions/runs/46418953154/job/141848874062)

| 路径 | cycles/call | instructions/call | branch-misses/call |
| --- | ---: | ---: | ---: |
| 空循环 | 1.0017 / 1.0048 | 2.0000 / 2.0000 | ≈0 / ≈0 |
| 原生间接调用 | 4.0081 / 4.0025 | 6.0000 / 6.0000 | ≈0 / 0.0001 |
| 托管空入口 | 19.1935 / 14.9844 | 54.0001 / 54.0003 | ≈0 / 0.0001 |
| 原生间接调用 + ENDBR64 | 4.0096 / 4.1643 | 7.0000 / 7.0000 | 0.0001 / ≈0 |

按指令差分，空循环约 2 条指令，原生间接调用再增加 4 条，进入 CoreCLR 再增加约 48 条。ENDBR64 对照两侧都多 1 条指令。Intel runner 单独进行的 5 轮计时中，两种原生入口的区间重叠，Rust 和 Zig 的 ENDBR64 配对差分别为 −0.008 和 0.007 ns/call。两台 runner 的结果均未观察到稳定的 ENDBR64 耗时增量。

## 实例分派

```bash
uv run tools/dispatch.py
```

三个分派方式都经过同一个托管间接调用循环。字典按 ID 找实例，生成的 `switch` 按连续 ID 进入对应 case，生成桩在排程时绑定入口并直接访问固定下标的实例。每轮重复同一套打乱顺序的 ID，每个实例都有独立计数器，计时后逐个校验。JIT 大小取各分派入口的指令字节数，字典内部方法、数据表及每个对象占用的堆内存在此口径之外。

Apple M4、macOS ARM64、.NET 10.0.15，关闭分层编译。每轮 2,097,152 次，15 轮。单元格依次为 p50 ns/call 和 JIT 指令字节数。

| 实例数 | 字典 | 生成 switch | 生成桩 |
| ---: | ---: | ---: | ---: |
| 1 | 11.425 / 124 | 1.200 / 172 | 0.965 / 64 |
| 8 | 11.414 / 124 | 5.918 / 536 | 5.199 / 540 |
| 32 | 11.394 / 124 | 6.103 / 1,688 | 5.616 / 2,172 |
| 128 | 11.374 / 124 | 6.278 / 6,296 | 5.805 / 8,700 |
| 512 | 11.409 / 124 | 6.580 / 24,752 | 6.469 / 34,812 |
| 1,024 | 11.348 / 124 | 61.524 / 63,376 | 6.769 / 69,628 |

这批样本从 1 个实例起就观察到生成桩的调用收益。512 个实例时，`switch` 比生成桩少约 10 KiB 指令，两者的耗时区间重叠。1,024 个实例时，大 `switch` 仍使用跳转表，JIT 的函数序言每次清零约 8 KiB 的栈帧，增加了每次调用的固定工作。生成桩在该点仍约 6.8 ns/call，代价是每实例一个方法以及合计约 68 KiB 的指令。字典的分派入口体积在所有规模下都是 124 B。
