# coreclr-script-host

在同一份 C# 脚本程序集之上，用 **Rust** 与 **Zig** 各实现一遍「嵌入 CoreCLR 跑 C#」的脚本层，用同一套指标对比两种宿主语言的真实差异。

这不是引擎，只有脚本层：运行时装载、脚本注册、双向调用、异常边界、多线程、可卸载 ALC 热重载。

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
python3 tools/compare.py
```

需要 .NET 10 SDK。宿主会自动在 `$DOTNET_ROOT`、`~/.dotnet`、`/usr/share/dotnet` 中寻找 hostfxr。

## 测量口径

- 两个宿主各自写 `bench.json`（Rust 写 `rust/`，Zig 写 `zig/`，可用 `SCRIPTHOST_BENCH_OUT` 覆盖），字段与单位见 `PLAN.md` 指标矩阵。
- **干净机器上第一个进程要付整份 CoreCLR 的页缓存冷启动**：实测同一台 runner 上第一个进程 `runtime_init_ms` 679 ms，第二个 21 ms。CI 因此让每个宿主先空跑一遍再取第二遍数字，本地对比也要先跑一遍热机。
- 数字只在同机同日横向比才有意义，跨机、跨运行比会混进运行时版本与机器噪声。
- 4 线程吞吐受同一 cache line 争用限制（`_sink` 是共享静态字段），不代表跨边界调用的吞吐上限。

## 对比结论（M3）

同机同日、.NET 10.0.15、4 vCPU，每侧先空跑一遍热机，再连续采 3 次取中位数。

| 指标 | Rust | Zig | 差值是否可信 |
|---|---|---|---|
| 静态函数指针 | 7.3 ns/call | 7.3 ns/call | 不可分辨 |
| 跳板 + 字典查实例 | 13.5 ns/call | 13.2 ns/call | 不可分辨 |
| C# → 宿主 | 7.7 ns/call | 7.7 ns/call | 不可分辨 |
| 反射 `MethodInfo.Invoke` | 144.9 ns/call | 123.8 ns/call | 区间重叠（130–177 / 124–131），不可分辨 |
| 反射每次分配 | 56 B/call | 56 B/call | 完全一致 |
| ALC 装载 / 卸载（热） | ~1.6 / ~1.6 ms | ~1.3 / ~1.5 ms | 噪声大于差异 |
| 4 线程并发 | 7.4 ns/call | 10.4 ns/call | **不可用**，见下 |

### 四条结论

1. **宿主语言不改变跨边界成本。** 静态函数指针与反向调用两侧都是 7.3–7.7 ns，差异落在噪声里。跨边界那 ~7 ns 买的是「一次间接跳转 + 一次 ABI 匹配」，跟谁写的宿主无关。
2. **真正的分水岭是调用形式，不是语言。** 反射比函数指针慢约 18 倍，还每次分配 56 B。Unity 要 IL2CPP 生成代码、Godot 要把反射换成 source generator，本质都是这一条。
3. **热重载是 ms 级开销**，装载 ~1.5 ms、卸载 ~1.5 ms，5 轮弱引用全部 dead。按 F5 重载脚本在工程上完全可行，语言差异可以忽略。
4. **单次采样会骗人。** 干净机器上第一个进程要付整份 CoreCLR 的页缓存冷启动，`runtime_init_ms` 能从 21 ms 涨到 679 ms；我最初测到 Zig 10.0 / Rust 8.3，热机后收敛为 7.3 / 7.3。这个项目里所有「某边快 N%」的说法，都必须先确认不是冷启动或单次抖动。

### 已知不可靠项

`multithread_*` 目前把线程创建开销也算进了计时，且两侧都撞在同一个托管静态字段上（cache line 争用），所以 7.4 vs 10.4 这组数字不能当结论。要得到可信值，需要加启动屏障、分离创建与调用、每线程独立累加变量。已记为后续项，不在 M3 范围。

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

`HostApi` 一旦变更，两侧必须同步，CI 会跑通实际调用作为契约测试。
