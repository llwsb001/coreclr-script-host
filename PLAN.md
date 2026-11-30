# 计划

## 目标

用两种宿主语言（Rust、Zig）各实现一遍 CoreCLR 脚本层，产出可复现的实测数据，回答三个问题：

1. hostfxr 嵌入 CoreCLR 的最小可行调用链是什么
2. 每次「宿主 → C#」与「C# → 宿主」的跨边界代价是多少
3. 可卸载 AssemblyLoadContext 的热重载是否真的能把内存与类型卸载干净

## 非目标

- 不做渲染、场景、物理、ECS
- 不做 IL2CPP / AOT 后端（留给后续阶段）
- 不做编辑器、资产管理

## 架构

```
┌────────────────────────────┐        ┌──────────────────────┐
│ 宿主 (Rust / Zig)           │        │ CoreCLR (.NET 10)    │
│                            │        │                      │
│  主循环 / 基准              │  Init  │ GameScripts.dll      │
│  HostApi 函数指针表  ───────┼───────>│  Bootstrap.Init      │
│                            │        │   ├ StaticTick       │
│  脚本函数指针表   <─────────┼────────┤   ├ TrampolineTick   │
│     每帧调用 Tick(id, dt)   │        │   ├ ReflectTick      │
│                            │<───────┤   └ GuardedThrowTick │
└────────────────────────────┘ 调用回  └──────────────────────┘
```

唯一 ABI 真源：`shared/dotnet/Bootstrap.cs` 里的 `HostApi` 结构体与 `[UnmanagedCallersOnly]` 入口。

## 指标矩阵

两侧必须输出同名同单位指标，写入各自 `bench.json`：

| 指标 | 单位 | 说明 |
|---|---|---|
| `runtime_init_ms` | ms | `hostfxr_initialize_for_runtime_config` 到拿到 handle |
| `load_asm_ms` | ms | 加载程序集并执行 `Init` |
| `first_call_ms` | ms | 首次进入脚本（含 JIT） |
| `static_ns` | ns/call | 静态 `UnmanagedCallersOnly` 直接调用 |
| `trampoline_ns` | ns/call | 静态跳板 + 字典查实例 |
| `reflection_ns` | ns/call | `MethodInfo.Invoke` 对照组 |
| `reflection_bytes` | B/call | 反射路线每次分配 |
| `hostcall_ns` | ns/call | C# → 宿主函数指针 |
| `multithread_ns` / `multithread_mops` | ns/call, M/s | 4 线程并发调用的总耗时摊销与吞吐 |
| `alc_load_ms[]` | ms | 可卸载 ALC 连续 5 轮装载 |
| `alc_unload_ms[]` | ms | 同上，卸载 |

启动相关的 3 项指标在每个进程中测一次。稳态指标测 20 轮，ALC 指标测 5 轮。重复指标在 `samples` 下记录同名对象，包含 `count`、`min`、`p50` 和 `p95`。p50 取中位数，p95 取排序后第 `ceil(0.95 × count)` 个样本。顶层稳态指标保留 p50，ALC 数组保留原始顺序。

## 里程碑

- **M0 骨架**（main）：目录、C# 程序集、CI、本计划
- **M1 Rust 宿主**（PR）：`rust/` 实现全部指标，CI 绿
- **M2 Zig 宿主**（PR）：`zig/` 实现全部指标，CI 绿
- **M3 对比**（已完成）：`tools/compare.py` 输出两侧差异表，结论写回 README「对比结论」

## 补充实验

- C++ 宿主复用 HostApi，和 Rust、Zig 交错测量同一对托管入口。
- Rust、Zig 的边界实验拆分空循环、原生间接调用和 CLR 转换，并提供 Linux 硬件计数与 x86-64 ENDBR64 对照。
- 实例分派实验对比字典、生成的 switch 和每实例生成桩的耗时、JIT 指令体积。

[复现命令与实测](docs/benchmark-experiments.md)

## 验收标准

1. CI 在干净 runner 上能编译 C#、编译宿主、跑完整基准且不崩溃
2. 两侧 `bench.json` 字段齐全，单位一致
3. 静态函数指针路线分配为 0 B/call（否则说明跨边界有隐式装箱）
4. 未捕获异常必须复现「进程被终止」，不能静默吞掉
5. ALC 卸载后弱引用必须为 dead，连续 5 轮托管堆不增长

## 协作约定

- 所有改动走 PR，不直接推 main
- PR 必须等 CI 绿；合并由人决定，Agent 不自行合并
- 每个 PR 只动一个宿主目录，避免两侧互相污染
