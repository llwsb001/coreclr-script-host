# NativeAOT 原生插件示例

在 Linux 或 macOS 上使用 .NET 10 SDK 和本机 C/C++ 工具链。从仓库根目录运行：

```bash
bash examples/native-aot/run.sh
```

脚本根据宿主架构选择 RID，通过 `dotnet publish` 生成共享库。默认产物在本目录的 `bin/demo/<rid>/` 下，也可把目标目录作为第一个参数。C# 的 `[UnmanagedCallersOnly(EntryPoint = "script_tick")]` 将函数导出为 C ABI。

- `linked-host` 在链接时引用共享库的 `script_tick`，系统装载器启动时解析它。
- `dynamic-host` 通过 `dlopen` 打开同一个共享库，再用 `dlsym` 解析导出。

两个进程都实际调用 `script_tick(40, 2)` 并检查结果为 42。

## 使用边界

| 接入方式 | 交付物 | 更新方式 |
|---|---|---|
| JIT 脚本层 | IL DLL、runtimeconfig 与宿主选择的 CoreCLR | 通过 collectible ALC 重新加载 IL，配合世代号切换实例 |
| NativeAOT 插件 | 针对目标 RID 编译的原生共享库与 C ABI 导出 | 发布新库并更换宿主进程 |

NativeAOT 在发布时编译和裁剪依赖，适合能在发布阶段确定代码和契约的插件。运行时的 `dlopen` 装载原生机器码。需要在运行中装载新的托管程序集时，采用 JIT 脚本层。NativeAOT 共享库的受支持生命周期覆盖整个宿主进程。 [NativeAOT 共享库文档](https://learn.microsoft.com/dotnet/core/deploying/native-aot/libraries) · [JIT 接入示例](../minimal/README.md)
