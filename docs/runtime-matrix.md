# Runtimeconfig 与 .NET 版本矩阵

## 同一个程序集运行在 .NET 8、9、10

日常构建使用 `net10.0`。CI 另外将 `GameScripts.dll` 编译成 `net8.0` 一次，然后把 DLL、配套配置和同一组双宿主二进制分发给三个作业。共享的 Zig 二进制使用 x86-64 基础指令集。各作业只安装目标版本的 .NET 运行时，打印 DLL 的 SHA-256，并把框架滚动策略限定为同一主次版本下的最新补丁。

```bash
dotnet build -c Release shared/dotnet -p:ScriptTargetFramework=net8.0 -o /tmp/coreclr-net8
DOTNET_ROOT=/path/to/isolated/dotnet8 uv run tools/runtime_matrix.py \
  --framework 8.0 --assembly /tmp/coreclr-net8/GameScripts.dll --out /tmp/coreclr-result-8
```

按同样方式用独立的 .NET 9 和 .NET 10 根目录运行 `--framework 9.0` 与 `--framework 10.0`。检查读取实际 hostfxr 路径和托管运行时版本，并运行 ABI、生命周期和完整基准。编译的 TFM 仍保留在生成的配置里，三个作业仅替换框架版本和滚动策略。

以下是在同一台 macOS ARM64 上使用同一个 DLL 的实际结果。耗时是单进程内的 p50，表中每项依次为 Rust / Zig。

| 选择的 hostfxr 与运行时 | ABI / 生命周期 / 异常检查 | 静态（ns/call） | 反射（ns/call） | 反射分配（B/call） | ALC 卸载（ms） |
|---|---|---:|---:|---:|---:|
| 8.0.34 | 双侧通过 | 2.58 / 2.60 | 35.37 / 35.19 | 56 / 56 | 0.583 / 0.559 |
| 9.0.23 | 双侧通过 | 2.70 / 2.63 | 39.67 / 40.46 | 56 / 56 | 0.706 / 0.646 |
| 10.0.15 | 双侧通过 | 2.76 / 2.64 | 31.47 / 30.84 | 56 / 56 | 0.763 / 0.735 |

三个版本的布局、ALC 回收、句柄状态与现有托管异常检查一致。时间随版本和负载变化，表中单次快照用于记录本轮观察。

## .NET 10 runtimeconfig 变体

```bash
uv run tools/runtime_matrix.py --out /tmp/coreclr-variants
```

脚本通过 `SCRIPTHOST_RUNTIMECONFIG` 为每个进程提供独立配置，复用同一个 DLL，单次只改变一个选项。基线显式启用分层编译和 PGO，使用 Workstation GC。项目常规配置禁用分层编译，因此 `tiered-off` 复现了这个设置。脚本记录实际 GC 模式和可用堆预算，并保留各轮的 JSON 与日志。 [编译选项](https://learn.microsoft.com/en-us/dotnet/core/runtime-config/compilation) · [GC 选项](https://learn.microsoft.com/en-us/dotnet/core/runtime-config/garbage-collector)

macOS ARM64、.NET 10.0.15、10 个逻辑处理器。每个变体和宿主各跑三个进程，表中为各进程 p50 的中位数，括号为进程间最小值到最大值。

| 变体 | 宿主 | 静态（ns/call） | 反射（ns/call） | 反射分配（B/call） | ALC 卸载（ms） |
|---|---|---:|---:|---:|---:|
| Workstation GC | Rust | 2.83 (2.68–3.06) | 31.71 (31.55–33.46) | 56 | 0.781 (0.771–0.791) |
| Workstation GC | Zig | 2.79 (2.72–2.79) | 31.71 (31.23–33.94) | 56 | 0.827 (0.782–0.842) |
| Server GC | Rust | 2.83 (2.67–2.88) | 33.75 (33.41–34.72) | 56 | 7.143 (7.115–7.183) |
| Server GC | Zig | 2.77 (2.67–2.85) | 34.59 (34.49–35.08) | 56 | 7.108 (7.081–7.204) |
| 分层编译关 | Rust | 2.72 (2.69–2.99) | 31.93 (30.86–32.86) | 56 | 0.783 (0.748–0.888) |
| 分层编译关 | Zig | 2.79 (2.69–2.90) | 31.46 (30.87–31.80) | 56 | 0.733 (0.727–0.865) |
| 分层 PGO 关 | Rust | 2.73 (2.71–2.84) | 31.48 (31.40–32.03) | 56 | 0.841 (0.830–0.898) |
| 分层 PGO 关 | Zig | 2.75 (2.67–2.79) | 31.38 (30.71–32.05) | 56 | 0.783 (0.777–0.901) |
| 256 MiB 堆上限 | Rust | 2.81 (2.75–2.90) | 33.21 (31.31–33.97) | 56 | 0.826 (0.797–0.892) |
| 256 MiB 堆上限 | Zig | 2.77 (2.67–2.93) | 31.99 (31.25–32.04) | 56 | 0.786 (0.772–0.935) |

- **Server GC**　两侧 ALC 卸载约慢 9 倍。本仓库的卸载例程会重复触发完整 GC 并等待终结器，因此结果包含这部分 GC 开销。反射中位数高约 6–9%，Rust 的取值区间仍与基线重叠。
- **分层编译、分层 PGO 和堆上限**　这组短负载里，两侧静态、反射或卸载时间未出现一致的变化。256 MiB 配置把报告的堆预算从 16 GiB 降至 256 MiB，本实验未把堆推到上限。
- **分配**　所有变体都测到 56 B/次反射调用。两侧静态调用耗时的取值区间与各自基线重叠。
