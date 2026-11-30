using System;
using System.Collections.Generic;
using System.Reflection;
using System.Runtime;
using System.Runtime.InteropServices;
using System.Runtime.Loader;
using System.Text;

namespace ScriptCore
{
    // 宿主传进来的函数指针表（Rust 侧 struct 必须同序同型）
    [StructLayout(LayoutKind.Sequential)]
    public unsafe struct HostApi
    {
        public delegate* unmanaged<byte*, int, void> Log;
        public delegate* unmanaged<double> Elapsed;
        // 负值表示注册失败，零允许宿主跳过不需要的入口。
        public delegate* unmanaged<int, void*, int> RegisterScript;
        public delegate* unmanaged<int, byte*, int, void> ReportError;
        public delegate* unmanaged<long, long> Touch;
    }

    public interface IScript
    {
        string Name { get; }
        void Tick(float dt);
    }

    public sealed class Spinner : IScript
    {
        float _x;
        public string Name => "Spinner";
        public float Position => _x;
        public void Tick(float dt) => _x += dt;
    }

    public sealed class Thrower : IScript
    {
        public string Name => "Thrower";
        public void Tick(float dt) => throw new InvalidOperationException("script blew up at dt=" + dt);
    }

    public static unsafe class Bootstrap
    {
        public const int IdStatic = 1;
        public const int IdTrampoline = 2;
        public const int IdReflect = 3;
        public const int IdThrow = 4;

        static HostApi Api;
        static readonly Dictionary<int, IScript> Instances = new();
        static float _sink;
        static MethodInfo _reflectTarget;
        static object _reflectInstance;

        static AssemblyLoadContext _alc;
        static WeakReference _alcRef;

        [UnmanagedCallersOnly]
        public static int Init(HostApi* api)
        {
            try
            {
                Api = *api;
                Log($"{RuntimeInformation.FrameworkDescription}");
                Log($"os: {RuntimeInformation.OSDescription} | arch: {RuntimeInformation.ProcessArchitecture}");
                if (Environment.GetEnvironmentVariable("SCRIPTHOST_REPORT_RUNTIME") == "1")
                {
                    string gc = GCSettings.IsServerGC ? "server" : "workstation";
                    Log($"runtime gc={gc} gc_budget_bytes={GC.GetGCMemoryInfo().TotalAvailableMemoryBytes} processors={Environment.ProcessorCount}");
                }
                Log($"assemblies loaded: {AppDomain.CurrentDomain.GetAssemblies().Length}");
                Log($"types in script asm: {typeof(Bootstrap).Assembly.GetTypes().Length}");

                // 1) 静态 UnmanagedCallersOnly：零查找、零分配，最接近 IL2CPP 生成物的形态
                Register(IdStatic, &StaticTick);

                // 2) 静态跳板 + 字典查实例：Unity 那类"生成桩函数"的手工版
                Instances[IdTrampoline] = new Spinner();
                Register(IdTrampoline, &TrampolineTick);

                // 3) 反射 Invoke：对照组，看托管侧反射的真实代价
                _reflectInstance = new Spinner();
                _reflectTarget = typeof(Spinner).GetMethod(nameof(IScript.Tick));
                Register(IdReflect, &ReflectTick);

                // 4) 会抛异常的脚本，外面包了 try/catch + 上报
                Instances[IdThrow] = new Thrower();
                Register(IdThrow, &GuardedThrowTick);

                return 0;
            }
            catch (Exception ex)
            {
                Report(-1, ex.ToString());
                return -1;
            }
        }

        [UnmanagedCallersOnly]
        public static void StaticTick(int id, float dt) => _sink += dt;

        [UnmanagedCallersOnly]
        public static void TrampolineTick(int id, float dt)
        {
            if (Instances.TryGetValue(id, out var s)) s.Tick(dt);
        }

        [UnmanagedCallersOnly]
        public static void ReflectTick(int id, float dt)
        {
            _reflectTarget.Invoke(_reflectInstance, new object[] { dt });
        }

        [UnmanagedCallersOnly]
        public static void GuardedThrowTick(int id, float dt)
        {
            try
            {
                Instances[id].Tick(dt);
            }
            catch (Exception ex)
            {
                Report(id, ex.GetType().Name + ": " + ex.Message);
            }
        }

        // ---- 测量支持 ----

        [UnmanagedCallersOnly]
        public static int CheckHostApiLayout(nuint* nativeLayout, int length)
        {
            ReadOnlySpan<string> fields =
            [
                nameof(HostApi.Log),
                nameof(HostApi.Elapsed),
                nameof(HostApi.RegisterScript),
                nameof(HostApi.ReportError),
                nameof(HostApi.Touch),
            ];
            int fieldCount = typeof(HostApi).GetFields(BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic).Length;
            if (fieldCount != fields.Length || length != fields.Length + 1)
            {
                Console.Error.WriteLine($"HostApi 字段数不符：宿主 {length - 1}，C# {fieldCount}，断言覆盖 {fields.Length}");
                return 1;
            }

            bool matches = CheckLayoutValue("sizeof(HostApi)", nativeLayout[0], (nuint)Marshal.SizeOf<HostApi>());
            for (int i = 0; i < fields.Length; i++)
            {
                string field = fields[i];
                matches &= CheckLayoutValue(field, nativeLayout[i + 1], (nuint)Marshal.OffsetOf<HostApi>(field));
            }
            return matches ? 0 : 1;
        }

        static bool CheckLayoutValue(string name, nuint nativeValue, nuint managedValue)
        {
            if (nativeValue == managedValue) return true;
            Console.Error.WriteLine($"{name}：宿主 {nativeValue}，C# {managedValue}");
            return false;
        }

        [UnmanagedCallersOnly]
        public static void ParallelTick(float* accumulator, float dt) => *accumulator += dt;

        [UnmanagedCallersOnly]
        public static void BoundaryTick(int id, float dt) { }

        [UnmanagedCallersOnly]
        public static long AllocSnapshot() => GC.GetAllocatedBytesForCurrentThread();

        // 托管 -> 原生方向的基准：循环调用宿主函数指针
        [UnmanagedCallersOnly]
        public static long HostCallBench(int iters)
        {
            long acc = 0;
            for (int i = 0; i < iters; i++) acc += Api.Touch(i);
            return acc;
        }

        [UnmanagedCallersOnly]
        public static long ManagedHeap() => GC.GetTotalMemory(false);

        [UnmanagedCallersOnly]
        public static int CollectAll()
        {
            GC.Collect();
            GC.WaitForPendingFinalizers();
            GC.Collect();
            return 0;
        }

        [UnmanagedCallersOnly]
        public static int Gen0Collections() => GC.CollectionCount(0);

        [UnmanagedCallersOnly]
        public static int GetSinkHash() => _sink.GetHashCode();

        // ---- 热重载：可卸载 ALC ----

        [UnmanagedCallersOnly]
        public static int LoadCollectible(byte* pathUtf8, int pathLen, byte* typeUtf8, int typeLen)
        {
            try
            {
                var path = Encoding.UTF8.GetString(pathUtf8, pathLen);
                var typeName = Encoding.UTF8.GetString(typeUtf8, typeLen);

                _alc = new AssemblyLoadContext("hotreload", isCollectible: true);
                _alcRef = new WeakReference(_alc, trackResurrection: true);
                var asm = _alc.LoadFromAssemblyPath(path);
                var t = asm.GetType(typeName, throwOnError: true);
                var m = t.GetMethod("Tick", new[] { typeof(float) });
                Log($"ALC loaded: {asm.GetName().Name} type={t.FullName} tick={m.Name} collectible={_alc.IsCollectible}");
                return 0;
            }
            catch (Exception ex)
            {
                Report(-2, ex.ToString());
                return -1;
            }
        }

        [UnmanagedCallersOnly]
        public static int UnloadCollectible()
        {
            try
            {
                var alc = _alc;
                _alc = null;
                if (alc == null) return -1;
                alc.Unload();
                for (int i = 0; i < 12; i++)
                {
                    GC.Collect();
                    GC.WaitForPendingFinalizers();
                }
                return 0;
            }
            catch (Exception ex)
            {
                Report(-3, ex.ToString());
                return -1;
            }
        }

        [UnmanagedCallersOnly]
        public static int AlcAlive() => (_alcRef != null && _alcRef.IsAlive) ? 1 : 0;

        // ---- 危险实验：不带 catch 的异常穿过托管/原生边界 ----

        [UnmanagedCallersOnly]
        public static void RawThrow(int id, float dt)
        {
            throw new InvalidOperationException("uncaught across boundary");
        }

        [UnmanagedCallersOnly]
        public static int TryNativeThrow(delegate* unmanaged<void> callback)
        {
            try
            {
                callback();
                return 0;
            }
            catch (Exception error)
            {
                Console.Error.WriteLine($"[exception] managed catch: {error.GetType().FullName}");
                return 1;
            }
        }

        // ---- 内部 ----

        static void Register(int id, delegate* unmanaged<int, float, void> entry)
        {
            int status = Api.RegisterScript(id, (void*)entry);
            if (status < 0)
                throw new InvalidOperationException($"宿主拒绝注册脚本 {id}，返回 {status}");
        }

        static void Log(string s)
        {
            var b = Encoding.UTF8.GetBytes(s);
            fixed (byte* p = b) Api.Log(p, b.Length);
        }

        static void Report(int id, string s)
        {
            var b = Encoding.UTF8.GetBytes(s);
            fixed (byte* p = b) Api.ReportError(id, p, b.Length);
        }
    }
}
