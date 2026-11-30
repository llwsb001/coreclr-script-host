# 宿主平台差异

| CI 平台 | hostfxr 文件 | `char_t` | 验证范围 |
|---|---|---|---|
| Linux x64 | `libhostfxr.so` | NUL 结尾的 UTF-8 | 双宿主 ABI、生命周期、异常、完整基准和 .NET 版本矩阵 |
| macOS ARM64 | `libhostfxr.dylib` | NUL 结尾的 UTF-8 | 双宿主 ABI 和 .NET 10 完整基准 |
| Windows x64 | `hostfxr.dll` | NUL 结尾的 UTF-16 | Unicode 路径下的 ABI 与 Zig 宿主复用，双宿主生命周期与已捕获异常检查，Rust JIT 接入与私有依赖热重载 |

runtimeconfig 路径、程序集路径、程序集限定类型名和方法名都走同一平台编码转换。hostfxr 的导出符号仍按 ASCII 查找。在 Windows 上，`HOSTFXR_CALLTYPE` 与 CoreCLR 加载委托各自遵循相应头文件的调用约定。 [hostfxr.h](https://github.com/dotnet/runtime/blob/v10.0.15/src/native/corehost/hostfxr.h) · [coreclr_delegates.h](https://github.com/dotnet/runtime/blob/v10.0.15/src/native/corehost/coreclr_delegates.h)

- **Rust**　路径使用 `OsStr`。Windows 在 FFI 边界编码为 UTF-16，其余平台传窄字符串。
- **Zig**　Windows 把进程路径的 WTF-8 表示转为 UTF-16，动态库使用 `LoadLibraryExW` 和 `GetProcAddress`。Linux 和 macOS 仍使用链接 libc 的 `std.DynLib`。
- **脚本 ABI**　`HostApi` 的字段布局与脚本日志和 ALC 参数的 UTF-8 契约保持一致。hostfxr 字符串的宽度仅属于装载边界。
- **安装路径**　两个宿主优先检查 `DOTNET_ROOT`。macOS 也检查 `/usr/local/share/dotnet`，Windows 也检查 `%ProgramFiles%\dotnet`。需要固定实际加载的 hostfxr 时，将 `DOTNET_ROOT` 指向所需版本的独立安装目录。
- **进程终止**　未捕获异常探针以 POSIX 信号为依据，由 Linux CI 验证。

排查路径问题时，可为两侧宿主设置 `SCRIPTHOST_ASSEMBLY` 和 `SCRIPTHOST_RUNTIMECONFIG`。省略后者时，宿主从 DLL 同一目录读取 `GameScripts.runtimeconfig.json`。在仓库内运行 Zig 基准时，输出默认写到仓库的 `zig/bench.json`。在仓库外显式指定程序集时，Zig 默认写到当前目录的 `bench.json`。可用 `SCRIPTHOST_BENCH_OUT` 覆盖输出位置。
