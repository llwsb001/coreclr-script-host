# 最小 JIT 接入示例

用 .NET 10 SDK 和 Rust 从仓库根目录运行：

```bash
dotnet build -c Release shared/dotnet
cargo run --release --locked --manifest-path rust/Cargo.toml --example minimal
```

示例先通过 `hostfxr` 启动 CoreCLR，再调用 `Bootstrap.Init`。托管侧通过 `HostApi.register_script` 交回函数指针，宿主调用刚注册的静态入口。

接下来用 `ReloadSession` 加载可卸载的 `Spinner`，连跑三帧。位置依次是 0.125、0.25、0.375。热重载创建新实例，旧世代被拒绝，新世代的第一帧从 0.125 开始。最后显式卸载新世代。

## 接入检查清单

- 用可信的 .NET 安装和程序集初始化宿主。保留 DLL、runtimeconfig 和运行依赖。需要覆盖路径时设置 `DOTNET_ROOT`、`SCRIPTHOST_ASSEMBLY` 和 `SCRIPTHOST_RUNTIMECONFIG`。
- 让入口和回调的 C ABI、指针参数、结构体字段顺序与 `HostApi` 一致。
- 保持 `Host` 和本地回调在调用期间存活。用 `Init` 的返回值和注册结果确认启动完成。
- 每帧调用常驻入口并传入当前世代。新程序集装载成功后替换令牌，处理过期返回值。
- 卸载前解除脚本的外部订阅、定时器和后台工作。需要确认回收时，在卸载请求返回后观察 ALC 的弱引用。

Rust 宿主与示例共用 [hostfxr 装载实现](../../rust/src/lib.rs) 和 [世代号包装](../../rust/src/reload.rs)。[热重载实测与返回约定](../../docs/hot-reload.md)

自己的 Rust 项目可以用 Cargo 路径依赖复用装载层：

```toml
[dependencies]
script-host = { path = "/path/to/coreclr-script-host/rust" }
```
