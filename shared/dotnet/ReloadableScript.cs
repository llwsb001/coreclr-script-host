using System;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Runtime.Loader;
using System.Text;

namespace ScriptCore;

public static unsafe class ReloadableScript
{
    private sealed record Slot(long Generation, AssemblyLoadContext Context, Action<float> Tick,
        Func<float> Position);

    private sealed class ScriptLoadContext(string name, AssemblyDependencyResolver resolver)
        : AssemblyLoadContext(name, isCollectible: true)
    {
        protected override Assembly Load(AssemblyName assemblyName) =>
            resolver.ResolveAssemblyToPath(assemblyName) is { } path ? LoadFromAssemblyPath(path) : null;
    }

    private static readonly object Gate = new();
    private static Slot _active;
    private static long _lastGeneration;

    [UnmanagedCallersOnly]
    public static long Reload(byte* path, int length)
    {
        if (path == null || length <= 0) return 0;
        lock (Gate)
        {
            Slot next;
            try
            {
                string assembly = Encoding.UTF8.GetString(path, length);
                next = Load(assembly, checked(_lastGeneration + 1));
            }
            catch (Exception error)
            {
                Console.Error.WriteLine($"[reload] 装载失败: {error.Message}");
                return 0;
            }

            var previous = _active;
            _active = next;
            _lastGeneration = next.Generation;
            if (previous != null) RequestUnload(previous.Context);
            return next.Generation;
        }
    }

    private static Slot Load(string path, long generation)
    {
        var context = new ScriptLoadContext($"script-{generation}", new AssemblyDependencyResolver(path));
        try
        {
            var type = context.LoadFromAssemblyPath(path).GetType(typeof(Spinner).FullName, throwOnError: true);
            var instance = Activator.CreateInstance(type);
            var tick = type.GetMethod(nameof(Spinner.Tick)).CreateDelegate<Action<float>>(instance);
            var position = type.GetProperty(nameof(Spinner.Position)).GetMethod.CreateDelegate<Func<float>>(instance);
            return new Slot(generation, context, tick, position);
        }
        catch
        {
            RequestUnload(context);
            throw;
        }
    }

    [UnmanagedCallersOnly]
    public static int Tick(long generation, float dt, float* position)
    {
        lock (Gate)
        {
            var active = _active;
            if (active == null || active.Generation != generation) return -1;
            if (position == null) return -2;
            try
            {
                active.Tick(dt);
                *position = active.Position();
                return 0;
            }
            catch (Exception error)
            {
                Console.Error.WriteLine($"[reload] Tick 失败: {error.Message}");
                return -2;
            }
        }
    }

    [UnmanagedCallersOnly]
    public static int Unload(long generation)
    {
        lock (Gate)
        {
            var active = _active;
            if (active == null || active.Generation != generation) return -1;
            _active = null;
            return RequestUnload(active.Context) ? 0 : -2;
        }
    }

    private static bool RequestUnload(AssemblyLoadContext context)
    {
        try
        {
            context.Unload();
            return true;
        }
        catch (Exception error)
        {
            Console.Error.WriteLine($"[reload] 请求卸载失败: {error.Message}");
            return false;
        }
    }
}
