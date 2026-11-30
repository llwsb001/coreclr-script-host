# CoreCLR 生命周期与异常边界

先按 [快速开始](../README.md#快速开始) 编译程序集和两个 Release 宿主。下面的命令从仓库根目录运行，使用已配置的 `DOTNET_ROOT`。异常探针另外需要支持 C++17 的 `c++`，可用 `CXX` 指定编译器。

```bash
./rust/target/release/script-host --check-lifetimes
./zig/zig-out/bin/script-host --check-lifetimes
uv run tools/check_exceptions.py
```

## ALC 请求卸载后仍被引用

每个场景运行 5 轮。每轮在一个新的可卸载 ALC 中创建带 64 KiB 负载的脚本实例，把它的回调交给外部对象，然后请求卸载。实验在解除外部引用前后分别执行完整阻塞 GC，记录 ALC 长弱引用与托管堆变化。堆变化使用最近一次完整阻塞 GC 的堆大小减去碎片，并与该轮起点比较。

以下是 macOS ARM64、.NET 10.0.15 的一组实测。Rust 和 Zig 在这组运行中得到相同的字节范围。

| 外部引用 | 清理前仍存活 | 清理前堆增量（B） | 清理后仍存活 | 清理后堆增量（B） |
|---|---:|---:|---:|---:|
| 长寿命对象的静态事件 | 5/5 | 66,120–66,232 | 0/5 | −2,952 至 56 |
| 由宿主持有的 `Timer` | 5/5 | 66,336–69,280 | 0/5 | −120 至 56 |
| 常驻线程捕获的回调 | 5/5 | 66,544–66,672 | 0/5 | 56–184 |
| 等待外部任务的闭包 | 5/5 | 66,728–70,688 | 0/5 | 56–2,584 |

堆差值包含整个进程在两次采样之间的变化。用弱引用判定具体 ALC 是否已回收，用堆差值估计保留大小。复现代码位于 [LifetimeChecks.cs](../shared/dotnet/LifetimeChecks.cs)。

- **事件**　优先保存订阅令牌或委托，在卸载前解除订阅。需要弱事件时，在长期存活的宿主程序集里构造转发闭包，并使用由宿主共享的契约类型。闭包只保留 `WeakReference<IScript>`。
- **定时器**　执行 `await timer.DisposeAsync()` 等待回调结束，再从宿主的资源表移除定时器。
- **线程**　发出取消或停止信号，等待 `Thread.Join()` 完成，再卸载 ALC。
- **任务**　把 `CancellationToken` 传进后台操作，发出取消后等待操作结束。仅对等待方使用 `WaitAsync(token)` 时，底层任务可能仍在执行。

```csharp
static Action<float> MakeWeakTick(IScript script)
{
    var weak = new WeakReference<IScript>(script);
    return dt =>
    {
        if (weak.TryGetTarget(out var live)) live.Tick(dt);
    };
}
```

## GCHandle 生命周期

`ScriptCore.GcHandles` 通过 hostfxr 暴露三个入口。宿主保存一个 64 位令牌，托管侧负责分配和释放对应的 `GCHandle`。

| 入口 | 结果 |
|---|---|
| `Create(int byteCount, int strength)` | 分配指定大小的托管负载并返回令牌。强句柄传 0，弱句柄传 1。无效参数返回 0 |
| `IsAlive(long token)` | 目标存活返回 1，弱目标已回收返回 0，未知或已释放的令牌返回 −1 |
| `Release(long token)` | 成功返回 1，未知或已释放的令牌返回 0 |

两侧原生宿主都验证创建、查询、释放和重复释放。托管探针复用同一个目标，分别计时 100 万次原始分配加释放，以及带令牌登记的分配加释放。时间排除了目标分配和 FFI 调用。

| 宿主（macOS ARM64） | 原始 GCHandle（ns/对） | 带令牌登记（ns/对） |
|---|---:|---:|
| Rust | 9.1 | 25.4 |
| Zig | 9.6 | 24.7 |

泄漏复现先停留在持有 32 个 64 KiB 对象强句柄的阶段，完整 GC 后两侧都多保留了 2,098,872 B。释放全部句柄再 GC 后，增量降至 952 B。弱句柄的令牌仍可查询，但目标已被 GC 回收。诊断真实进程时，可以在一次等量操作前后对比存活对象和句柄数量，再用 SOS 的 `gcroot` 追踪强保留链。

## 异常行为矩阵

以下结果来自 macOS ARM64、.NET 10.0.15。CI 在 Linux 上同样运行三个子进程场景，并记录 C++ 回调的等价性。

| 场景 | Rust | Zig |
|---|---|---|
| C# 入口内部捕获后上报 | 退出 0，上报 3 次 | 退出 0，上报 3 次 |
| `UnmanagedCallersOnly` 入口抛出且未捕获 | `RawThrow` 记录 `InvalidOperationException`，随后收到 `SIGABRT` | 同左 |
| C++ 回调进入托管 `try` 后抛出 `std::runtime_error` | C++ 运行时报告未捕获，收到 `SIGABRT` | 同左 |

独立探针和普通基准都检查未捕获托管异常对应的终止信号与异常类型。Linux 和 macOS 的 `SIGABRT` 编号是 6，Python `subprocess` 返回 −6，shell 通常显示 134。C++ 探针同时放置了托管和原生 catch，以区分异常被捕获的位置。跨语言调用时应在异常产生的一侧捕获，并通过返回值或回调上报。
