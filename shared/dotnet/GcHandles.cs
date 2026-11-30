using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

namespace ScriptCore;

public static class GcHandles
{
    private static readonly Dictionary<long, GCHandle> Handles = new();
    private static long _lastToken;

    // strength 为 0 时分配强句柄，为 1 时分配弱句柄。无效参数返回 0。
    [UnmanagedCallersOnly]
    public static long Create(int byteCount, int strength)
    {
        if (byteCount < 0 || strength is not (0 or 1)) return 0;
        return Register(new byte[byteCount], strength == 0 ? GCHandleType.Normal : GCHandleType.Weak);
    }

    // 目标存活返回 1，弱引用已回收返回 0，令牌无效返回 -1。
    [UnmanagedCallersOnly]
    public static int IsAlive(long token) => TargetState(token);

    // 成功释放返回 1，令牌无效返回 0。
    [UnmanagedCallersOnly]
    public static int Release(long token) => Free(token) ? 1 : 0;

    internal static long Register(object target, GCHandleType type)
    {
        lock (Handles)
        {
            long token = checked(++_lastToken);
            Handles.Add(token, GCHandle.Alloc(target, type));
            return token;
        }
    }

    internal static int TargetState(long token)
    {
        lock (Handles)
        {
            if (!Handles.TryGetValue(token, out var handle)) return -1;
            return handle.Target is null ? 0 : 1;
        }
    }

    internal static bool Free(long token)
    {
        lock (Handles)
        {
            if (!Handles.Remove(token, out var handle)) return false;
            handle.Free();
            return true;
        }
    }
}
