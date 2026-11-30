# coreclr-script-host

在同一份 C# 脚本程序集之上，用 **Rust** 与 **Zig** 各实现一遍「嵌入 CoreCLR 跑 C#」的脚本层，用同一套指标对比两种宿主语言的真实差异。

这不是引擎，只有脚本层：运行时装载、脚本注册、双向调用、异常边界、多线程、可卸载 ALC 热重载。

[踩坑清单](docs/pitfalls.md) · [运行时语义实验](docs/runtime-semantics.md) · [平台差异](docs/platforms.md) · [运行时矩阵](docs/runtime-matrix.md)

[最小 JIT 接入示例](examples/minimal/README.md) · [NativeAOT 原生库示例](examples/native-aot/README.md)

[原生调用基线、C++ 对照和实例分派实验](docs/benchmark-experiments.md)

## 为什么值得做

「Unity 为什么能跑 C#」在工程上只有三个真问题：

1. 原生宿主怎么把 CoreCLR 装进自己的进程（hostfxr）
2. 引擎每帧调脚本，一次跨边界要花多少纳秒、分配多少字节
3. 脚本热重载怎么做到卸载干净

这三件事与宿主语言无关，所以两种实现共用**同一份 C# 程序集**和**同一个 C ABI 契约**，差异只落在宿主侧。

## 目录

```
shared/dotnet/   C# 脚本程序集（唯一 ABI 真源，两宿主共用）
rust/            Rust 宿主
zig/             Zig 宿主
tools/compare.py 读取两侧 bench.json 输出对比表
PLAN.md          任务、指标矩阵与验收标准
```

## 快速开始

```bash
# 1. 编译脚本程序集
dotnet build -c Release shared/dotnet

# 2. Rust 宿主
cargo build --release --manifest-path rust/Cargo.toml
./rust/target/release/script-host

# 3. Zig 宿主
cd zig && zig build -Doptimize=ReleaseFast && cd ..
./zig/zig-out/bin/script-host

# 4. 对比
uv run tools/compare.py
uv run tools/ab.py
```

需要 .NET 10 SDK。宿主会自动在 `$DOTNET_ROOT`、`~/.dotnet`、`/usr/share/dotnet` 中寻找 hostfxr。

## 测量口径

- 两个宿主各自写 `bench.json`（Rust 写 `rust/`，Zig 写 `zig/`，可用 `SCRIPTHOST_BENCH_OUT` 覆盖）。稳态指标在一次进程内采 20 轮，`samples` 记录轮数、min、p50 和 p95。热重载记录原有 5 轮，启动、装载程序集和首次调用各记录一次。字段与单位见 `PLAN.md`。
- 两个宿主共用关闭分层编译的运行时配置，避免采样期间切换 JIT 优化级别。首次调用耗时包含该配置下的首次 JIT。
- **干净机器上第一个进程要付整份 CoreCLR 的页缓存冷启动**：实测同一台 runner 上第一个进程 `runtime_init_ms` 679 ms，第二个 21 ms。CI 因此让每个宿主先空跑一遍再取第二遍数字，本地对比也要先跑一遍热机。
- `tools/compare.py` 比较 p50，`tools/ab.py` 展示 min、p50 和 p95。两个脚本直接读取同一批 JSON。宿主间的细小差异仍需在同一台机器上交错启动进程复测，以控制随时间变化的负载。
- 4 线程基准每轮让线程先完成 CoreCLR 附着与入口预热，然后统一放行。用最后一个线程完成的时间计算总吞吐，每个线程只更新自己的栈上累加器。并发 ns/call 等于整轮耗时除以总调用次数。
- Linux CI 按各宿主的最小样本检查性能。静态调用超过 12 ns/call、反射超过 75 ns/call 或反射与静态调用的耗时比低于 3.8×，都会使 CI 失败。Rust 和 Zig 还会逐轮断言静态调用的托管分配为零。 [阈值配置](tools/thresholds.json) · [校准依据](docs/benchmark-experiments.md#性能门禁)

## 对比结论（M3）

同机同日、.NET 10.0.15、4 vCPU，**交错采样** R Z R Z … 共 5 轮，取中位数（括号内为最小–最大）。交错是必需的：顺序跑时两侧相隔上百秒，机器频率与调度漂移足以造出 2 倍的假差异，见下。

| 指标 | Rust | Zig | Zig/Rust |
|---|---|---|---|
| 运行时初始化 (ms) | 66.0 (63.6–73.0) | 70.3 (68.9–73.5) | 1.07x |
| 加载程序集 + Init (ms) | 43.9 (43.2–44.4) | 44.3 (43.4–45.2) | 1.01x |
| 静态函数指针 (ns/call) | 7.2 (7.2–8.3) | 7.3 (7.2–8.4) | 1.01x |
| 跳板 + 字典 (ns/call) | 14.0 (13.0–16.4) | 13.8 (13.6–14.8) | 0.99x |
| 反射 Invoke (ns/call) | 131.4 (127.8–158.3) | 121.3 (121.1–132.2) | 0.92x |
| 反射每次分配 (B/call) | 56.0 | 56.0 | 1.00x |
| C# → 宿主 (ns/call) | 7.7 (7.6–8.1) | 7.6 (7.6–7.7) | 0.99x |
| 4 线程并发 (ns/call) | 7.9 (6.2–8.6) | 8.4 (6.9–9.4) | 1.06x |

每一行的区间都重叠，**没有一项能判定为语言差异**。

### 四条结论

1. **这组样本未检出 Rust 与 Zig 的跨边界成本差异。** 静态函数指针 7.2 vs 7.3 ns，反向调用 7.7 vs 7.6 ns，区间均重叠。后续实验把循环、原生间接调用和 CLR 边界分别计时，并用 C++ 加入同机对照。 [后续实测](docs/benchmark-experiments.md)
2. **真正的分水岭是调用形式，不是语言。** 反射 121–131 ns 且每次分配 56 B，比函数指针慢约 17 倍。Unity 要 IL2CPP 生成代码、Godot 把反射换成 source generator，本质都是这一条。
3. **热重载是 ms 级开销，稳态更低。** 首轮装载 5–8 ms（含首次 JIT 与程序集读取），之后 0.15–0.3 ms；卸载 1 ms 量级（首轮 2.4 ms）。5 轮后弱引用全部 dead、托管堆无增长——这两个断言写在宿主里，不满足就非零退出。按 F5 重载脚本在工程上完全可行，两侧差异被噪声淹没。
4. **顺序采样会骗人，必须交错。** CI 上先跑 Rust（07:24:58）再跑 Zig（07:26:37），得到静态指针 9.0 vs 12.7、反向调用 6.2 vs 12.8（2.06x）；本机同样顺序跑也会复现这个假象。同一台机器交错采样后，两侧立刻落回同一区间。任何「某边快 N%」的说法，先确认它不是漂移。

### 历史数据的采样命令

上表使用 `d4fcdcf` 中的 `tools/ab.py 5` 交错启动宿主。该版本的 4 线程指标包含线程创建与共享字段争用。

共享 runner 上噪声更大：某次 CI 只跑 3 轮时出现过静态指针中位数 15.4 vs 7.8，但区间是 7.7–18.6 vs 7.4–14.7——中位数被少数几轮卡顿拉偏，最小值反而都落在 7.5 附近。所以**噪声大时先看两侧最小值是否贴在一起，再看中位数**；单看中位数容易把调度抖动当成差异。

绝对数值也随机器负载漂移：同一台 4 vCPU 机器上，`runtime_init_ms` 在安静时约 30 ms，被别的进程抢占时能到 66 ms（上表就是后者）。表里可比的是比值和区间是否重叠，不是绝对值。

## ABI 契约

宿主 → C# 只有一次入口调用，之后所有交互都走函数指针：

```c
// 宿主传给脚本侧的函数指针表（顺序即布局）
struct HostApi {
    void (*log)(const uint8_t *msg, int32_t len);
    double (*elapsed)(void);
    int32_t (*register_script)(int32_t id, void *fn);
    void (*report_error)(int32_t id, const uint8_t *msg, int32_t len);
    int64_t (*touch)(int64_t v);
};
```

C# 侧用 `[UnmanagedCallersOnly] static int Init(HostApi* api)` 接收，脚本用 `delegate* unmanaged` 调用回去；脚本向宿主注册 `[UnmanagedCallersOnly] static void Tick(int id, float dt)` 的函数指针。

`register_script` 返回正值表示接受入口，零表示忽略该入口，负值会使 `Init` 失败并停止注册。

`HostApi` 的布局或签名变更需要同步到使用它的宿主。CI 在运行基准前，用两个宿主的 `--check-abi` 命令分别与 C# 核对结构体大小和每个字段的偏移。
