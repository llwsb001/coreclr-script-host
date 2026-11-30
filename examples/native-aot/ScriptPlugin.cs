using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;

public static class ScriptPlugin
{
    [UnmanagedCallersOnly(EntryPoint = "script_tick", CallConvs = [typeof(CallConvCdecl)])]
    public static int Tick(int position, int delta) => unchecked(position + delta);
}
