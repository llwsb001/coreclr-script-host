# 跨 ALC 类型身份与热重载令牌

## 复现

从仓库根目录构建共享程序集，在独立子进程记录旧指针的调用结果。macOS 和 Linux 可用下面的命令。

```bash
dotnet build -c Release shared/dotnet
ulimit -c 0
cargo run --release --locked --manifest-path rust/Cargo.toml --example reload-probe
```

### 同名类型的身份

两个 collectible ALC 各装载一次同一个 DLL。两个 `ScriptCore.Spinner` 的程序集限定名相同，运行时 `Type` 不相等。双向 `IsAssignableFrom` 返回 false，双向实际强转都产生 `InvalidCastException`。两侧上下文清理后都经过长弱引用确认回收。需要跨 ALC 交换类型时，把接口或 DTO 放在由宿主统一解析的契约程序集里。 [ALC 类型隔离](https://learn.microsoft.com/en-us/dotnet/fundamentals/runtime-libraries/system-runtime-loader-assemblyloadcontext#type-identity-issues)

### ALC 回收后的裸指针

探针从 collectible ALC 中的 `[UnmanagedCallersOnly]` 测试方法提取 `MethodHandle.GetFunctionPointer()`。卸载前传入 42，脚本把它累加到静态位置并返回 42。随后释放强引用并运行完整 GC，只有 ALC 和程序集的长弱引用都已失效，才在子进程中向原地址传入 1。

在 macOS ARM64 的 .NET 10.0.15 上，旧地址仍返回 43，子进程以 0 退出。这说明本次调用仍访问到了前一代的状态。父进程核验回收标记，并记录返回值或地址异常信号。即使旧地址偶尔仍能执行，宿主也需要通过世代号判定入口的有效期。

## 世代号入口

`ScriptCore.ReloadableScript` 常驻在宿主装载的程序集里。可卸载实例、Tick 委托和 ALC 由一个槽位持有。重载成功后替换槽位并请求卸载前一代，失败时保留当前实例。调用、重载和卸载共用一把锁，从验证令牌到调用完成都保护当前实例。

| 操作 | 返回约定 |
|---|---|
| `Reload(utf8Path, length)` | 成功返回递增世代，失败返回 0 |
| `Tick(generation, dt, position)` | 成功返回 0 并写出当前位置，过期返回 −1，失败返回 −2 |
| `Unload(generation)` | 已请求卸载返回 0，过期返回 −1，请求失败返回 −2 |

宿主只保存世代号和常驻入口的指针。旧世代在重载成功时立即失效，ALC 可在 GC 确认无根引用后完成回收。Rust 包装使用 `Option` 表示过期调用，并保留其他错误。 [托管实现](../shared/dotnet/ReloadableScript.cs) · [Rust 包装](../rust/src/reload.rs) · [最小接入](../examples/minimal/README.md)

部署带私有托管依赖的脚本时，将脚本 DLL、其 `.deps.json` 和依赖一起部署。每代脚本的加载上下文按该脚本的依赖清单解析程序集。
