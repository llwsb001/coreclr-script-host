# CoreCLR 宿主踩坑清单

## 冷启动页缓存

- **现象**　同机第一次运行的 `runtime_init_ms` 达到约 680 ms，下一进程约 22 ms。
- **原因**　首个进程需要把 CoreCLR 和相关文件读入系统页缓存。后续进程可以复用这些页。
- **解法**　对比热启动时，先空跑两侧宿主，再采样并记录顺序。需要测冷启动时，单独记录冷缓存条件和首次调用的 JIT 耗时。[首次 CI 对比](https://github.com/llwsb001/coreclr-script-host/pull/6)

## Zig 的 `DynLib` 未链接 libc

- **现象**　Linux 上库能打开，`lookup` 却拿不到 hostfxr 导出。
- **原因**　Zig 根据目标和链接选项选择动态库后端。该项目在未链接 libc 的 Linux 配置中走 Zig 的 ELF 加载器。
- **解法**　把 `link_libc = true` 设在包含宿主入口的模块上，使用系统 `dlopen` 和 `dlsym`。查符号失败时同时检查加载路径和入口名称。[Zig 宿主实现记录](https://github.com/llwsb001/coreclr-script-host/pull/5)

## Zig 0.17 的 `std.Io`

- **现象**　旧版的 stdout、目录和文件示例无法直接编译。
- **原因**　0.17 的 I/O 操作需要显式传入 `std.Io`，流式读写器也需要缓冲区。
- **解法**　让 `main` 接收 `std.process.Init`，将 `init.io` 传给目录和文件操作。使用 `Io.File.stdout().writerStreaming(io, &buffer)` 写 stdout，有缓冲时及时 flush。[本仓库的 Zig 宿主](../zig/src/main.zig)

## hostfxr 的 `char_t`

- **现象**　同一份原生声明在 Linux 可用，到了 Windows 却打不开 runtimeconfig，或取不到托管方法。
- **原因**　hostfxr 在 Windows 使用宽字符，在 Unix 使用 `char`。程序集路径、类型名和方法名也使用该平台的 `char_t`。
- **解法**　在 FFI 边界上为 Windows 传入以 NUL 结尾的 UTF-16，为 Unix 传入以 NUL 结尾的 UTF-8 字节串。跟随头文件里的函数类型声明和调用约定。[hostfxr.h](https://github.com/dotnet/runtime/blob/v10.0.15/src/native/corehost/hostfxr.h) · [coreclr_delegates.h](https://github.com/dotnet/runtime/blob/v10.0.15/src/native/corehost/coreclr_delegates.h)

## `UnmanagedCallersOnly` 入口

- **现象**　托管代码直接调用时报编译错误。native 侧取指针成功后，签名或调用约定错配仍可能使进程崩溃。
- **原因**　该特性要求静态非泛型入口，所在类型也不能是泛型。边界签名需要使用与原生侧布局匹配的 blittable 类型。
- **解法**　把可复用脚本逻辑放进普通托管方法，以一个静态入口接收原生实参。通过 hostfxr 获取入口时使用 `UNMANAGEDCALLERSONLY_METHOD`，并在两侧核对函数类型与结构体字段偏移。[.NET 入口限制](https://learn.microsoft.com/en-us/dotnet/api/system.runtime.interopservices.unmanagedcallersonlyattribute?view=net-10.0)

## ALC 请求卸载后仍存活

- **现象**　`Unload()` 返回后，长弱引用在完整 GC 后仍存活。多轮重载可同时出现托管堆增长。
- **原因**　卸载需要等待外部强引用和仍在运行的脚本栈帧退出。事件订阅、定时器回调、后台线程、挂起的 continuation 和强 GCHandle 都可能留住脚本。
- **解法**　把加载和卸载请求放在不可内联的辅助方法里，退出该方法后通过弱引用观察结果。卸载前解除订阅、释放定时器、取消并等待后台工作、释放强句柄。需要定位时，在 dump 中用 SOS 的 `gcroot` 查找保留链。[卸载诊断文档](https://learn.microsoft.com/en-us/dotnet/standard/assembly/unloadability) · [可复现实验](runtime-semantics.md)
