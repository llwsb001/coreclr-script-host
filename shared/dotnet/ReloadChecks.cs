using System;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Loader;

namespace ScriptCore;

public static class ReloadChecks
{
    private static AssemblyLoadContext _rawContext;
    private static WeakReference _rawAssembly;
    private static int _rawPosition;

    [UnmanagedCallersOnly]
    public static int CheckIdentity()
    {
        var (left, right, distinct) = CompareLoadedTypes();
        if (!distinct || !WasUnloaded(left) || !WasUnloaded(right)) return 1;
        Console.WriteLine("[reload] 同名 Spinner 的类型身份不同，双向强转均失败，两个 ALC 均已回收");
        return 0;
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static (WeakReference Left, WeakReference Right, bool Distinct) CompareLoadedTypes()
    {
        var left = new AssemblyLoadContext("identity-left", isCollectible: true);
        var right = new AssemblyLoadContext("identity-right", isCollectible: true);
        try
        {
            string path = typeof(Spinner).Assembly.Location;
            string name = typeof(Spinner).FullName;
            var a = left.LoadFromAssemblyPath(path).GetType(name, throwOnError: true);
            var b = right.LoadFromAssemblyPath(path).GetType(name, throwOnError: true);
            bool distinct = a.AssemblyQualifiedName == b.AssemblyQualifiedName && a != b
                && !a.IsAssignableFrom(b) && !b.IsAssignableFrom(a)
                && CastFails(a, Activator.CreateInstance(b)) && CastFails(b, Activator.CreateInstance(a));
            return (new WeakReference(left, true), new WeakReference(right, true), distinct);
        }
        finally
        {
            left.Unload();
            right.Unload();
        }
    }

    private static bool CastFails(Type type, object value)
    {
        var cast = typeof(ReloadChecks).GetMethod(nameof(Cast), BindingFlags.NonPublic | BindingFlags.Static)
            .MakeGenericMethod(type);
        try
        {
            cast.Invoke(null, [value]);
            return false;
        }
        catch (TargetInvocationException error) when (error.InnerException is InvalidCastException)
        {
            return true;
        }
    }

    private static T Cast<T>(object value) => (T)value;

    [UnmanagedCallersOnly]
    public static nint LoadRawTick()
    {
        // 该入口由独立实验子进程调用，保持 ALC 存活直到显式释放。
        _rawContext = new AssemblyLoadContext("stale-tick", isCollectible: true);
        var assembly = _rawContext.LoadFromAssemblyPath(typeof(ReloadChecks).Assembly.Location);
        _rawAssembly = new WeakReference(assembly, trackResurrection: true);
        var type = assembly.GetType(typeof(ReloadChecks).FullName, throwOnError: true);
        return type.GetMethod(nameof(RawTick)).MethodHandle.GetFunctionPointer();
    }

    [UnmanagedCallersOnly]
    public static int UnloadRawTick() => WasUnloaded(RequestRawUnload()) && WasUnloaded(_rawAssembly) ? 0 : 1;

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static WeakReference RequestRawUnload()
    {
        var context = _rawContext;
        _rawContext = null;
        var weak = new WeakReference(context, trackResurrection: true);
        context.Unload();
        return weak;
    }

    private static bool WasUnloaded(WeakReference weak)
    {
        for (int attempt = 0; attempt < 10 && weak.IsAlive; attempt++) LifetimeChecks.Collect();
        return !weak.IsAlive;
    }

    [UnmanagedCallersOnly]
    public static int RawTick(int delta) => _rawPosition += delta;
}
