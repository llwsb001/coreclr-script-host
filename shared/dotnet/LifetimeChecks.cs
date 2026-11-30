using System;
using System.Diagnostics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Loader;
using System.Threading;
using System.Threading.Tasks;

namespace ScriptCore;

// 每个可卸载上下文加载一份独立的类型。
public sealed class CollectiblePayload
{
    internal const int Size = 64 * 1024;
    private readonly byte[] _payload = new byte[Size];

    public void Touch() => GC.KeepAlive(_payload);
}

public static class LifetimeChecks
{
    private enum RootKind { StaticEvent, Timer, Thread, PendingTask }

    private static event Action HostEvent;

    [UnmanagedCallersOnly]
    public static int Run()
    {
        try
        {
            Console.WriteLine($"[lifetime] {RuntimeInformation.FrameworkDescription} {RuntimeInformation.ProcessArchitecture}");
            CheckAlcRoots();
            CheckGcHandles();
            return 0;
        }
        catch (InvalidOperationException error)
        {
            Console.Error.WriteLine(error);
            return 1;
        }
    }

    private static void CheckAlcRoots()
    {
        const int rounds = 5;
        foreach (var kind in Enum.GetValues<RootKind>())
        {
            var deltas = new long[rounds];
            var releasedDeltas = new long[rounds];
            for (int i = 0; i < rounds; i++)
            {
                Collect();
                long before = LiveHeapBytes();
                var probe = StartUnload(kind);
                try
                {
                    Collect();
                    Require(probe.Context.IsAlive, $"{kind} 第 {i + 1} 轮没有留住 ALC");
                    deltas[i] = LiveHeapBytes() - before;
                }
                finally
                {
                    probe.Release();
                }

                Collect();
                for (int attempt = 1; attempt < 10 && probe.Context.IsAlive; attempt++) Collect();
                Require(!probe.Context.IsAlive, $"{kind} 第 {i + 1} 轮清理后 ALC 仍存活");
                releasedDeltas[i] = LiveHeapBytes() - before;
            }
            Console.WriteLine($"[alc] {kind}: rooted={rounds}/{rounds} released={rounds}/{rounds}"
                + $" rooted_heap_delta_bytes=[{string.Join(", ", deltas)}]"
                + $" released_heap_delta_bytes=[{string.Join(", ", releasedDeltas)}]");
        }
    }

    private sealed class UnloadProbe(WeakReference context, Action release)
    {
        public WeakReference Context { get; } = context;
        private Action _release = release;

        [MethodImpl(MethodImplOptions.NoInlining)]
        public void Release()
        {
            var action = _release;
            _release = null;
            action();
        }
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static UnloadProbe StartUnload(RootKind kind)
    {
        var context = new AssemblyLoadContext(kind.ToString(), isCollectible: true);
        var assembly = context.LoadFromAssemblyPath(typeof(CollectiblePayload).Assembly.Location);
        var type = assembly.GetType(typeof(CollectiblePayload).FullName, throwOnError: true);
        var target = Activator.CreateInstance(type);
        var method = type.GetMethod(nameof(CollectiblePayload.Touch));
        var callback = method.CreateDelegate<Action>(target);
        var release = kind switch
        {
            RootKind.StaticEvent => Subscribe(callback),
            RootKind.Timer => StartTimer(callback),
            RootKind.Thread => StartThread(callback),
            RootKind.PendingTask => StartTask(callback),
            _ => throw new ArgumentOutOfRangeException(nameof(kind)),
        };
        var weak = new WeakReference(context, trackResurrection: true);
        context.Unload();
        return new UnloadProbe(weak, release);
    }

    private static Action Subscribe(Action callback)
    {
        HostEvent += callback;
        HostEvent.Invoke();
        return static () => HostEvent = null;
    }

    private static Action StartTimer(Action callback)
    {
        var timer = new Timer(static state => ((Action)state)(), callback,
            TimeSpan.FromMinutes(1), TimeSpan.FromMinutes(1));
        return () => timer.DisposeAsync().AsTask().GetAwaiter().GetResult();
    }

    private static Action StartThread(Action callback)
    {
        var stop = new ManualResetEventSlim();
        var started = new ManualResetEventSlim();
        var thread = new Thread(static state =>
        {
            var (tick, stop, started) = ((Action, ManualResetEventSlim, ManualResetEventSlim))state;
            tick();
            started.Set();
            stop.Wait();
            GC.KeepAlive(tick);
        }) { IsBackground = true };
        thread.Start((callback, stop, started));
        started.Wait();
        return () =>
        {
            stop.Set();
            thread.Join();
            started.Dispose();
            stop.Dispose();
        };
    }

    private static Action StartTask(Action callback)
    {
        var gate = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var cancellation = new CancellationTokenSource();
        var pending = WaitForCallback(gate.Task, callback, cancellation.Token);
        return () =>
        {
            cancellation.Cancel();
            pending.GetAwaiter().GetResult();
            cancellation.Dispose();
            GC.KeepAlive(gate);
        };
    }

    private static async Task WaitForCallback(Task ready, Action callback, CancellationToken token)
    {
        try
        {
            await ready.WaitAsync(token);
            callback();
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested)
        {
        }
    }

    private static void CheckGcHandles()
    {
        const int iterations = 1_000_000;
        var target = new object();
        MeasureHandlePairs(target, 1);
        var time = MeasureHandlePairs(target, iterations);
        Console.WriteLine($"[handle] {iterations} pairs: raw_ns/pair={time.Raw:F1} registry_ns/pair={time.Registry:F1}");

        const int count = 32;
        var tokens = new long[count];
        Collect();
        long before = LiveHeapBytes();
        for (int i = 0; i < tokens.Length; i++) tokens[i] = CreateHandle(GCHandleType.Normal);
        Collect();
        foreach (long token in tokens) Require(GcHandles.TargetState(token) == 1, "强句柄丢失了对象");
        long held = LiveHeapBytes();
        foreach (long token in tokens) Require(GcHandles.Free(token), "强句柄释放失败");
        Collect();
        long released = LiveHeapBytes();

        long weak = CreateHandle(GCHandleType.Weak);
        Collect();
        Require(GcHandles.TargetState(weak) == 0, "弱句柄的对象仍存活");
        Require(GcHandles.Free(weak) && !GcHandles.Free(weak) && GcHandles.TargetState(weak) == -1,
            "弱句柄释放后仍有效");
        Console.WriteLine($"[handle] held={held - before} B released_delta={released - before} B weak=collected");
    }

    private static (double Raw, double Registry) MeasureHandlePairs(object target, int iterations)
    {
        long start = Stopwatch.GetTimestamp();
        for (int i = 0; i < iterations; i++) GCHandle.Alloc(target).Free();
        double raw = Stopwatch.GetElapsedTime(start).TotalNanoseconds / iterations;

        start = Stopwatch.GetTimestamp();
        for (int i = 0; i < iterations; i++) GcHandles.Free(GcHandles.Register(target, GCHandleType.Normal));
        return (raw, Stopwatch.GetElapsedTime(start).TotalNanoseconds / iterations);
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static long CreateHandle(GCHandleType kind) => GcHandles.Register(new byte[CollectiblePayload.Size], kind);

    internal static void Collect()
    {
        GC.Collect(GC.MaxGeneration, GCCollectionMode.Forced, blocking: true);
        GC.WaitForPendingFinalizers();
        GC.Collect(GC.MaxGeneration, GCCollectionMode.Forced, blocking: true);
    }

    private static long LiveHeapBytes()
    {
        var heap = GC.GetGCMemoryInfo(GCKind.FullBlocking);
        return heap.HeapSizeBytes - heap.FragmentedBytes;
    }

    private static void Require(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException(message);
    }
}
