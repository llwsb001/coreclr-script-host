//! CoreCLR 脚本层宿主（Zig 实现）
//!
//! 与 rust/ 实现共用同一份 C# 程序集与同一个 C ABI：
//! dlopen hostfxr → 初始化运行时 → 取 load_assembly_and_get_function_pointer →
//! 加载 GameScripts.dll → Init(HostApi*) → 拿回脚本 Tick 的函数指针。
//!
//! 目标 Zig 版本：0.17.0（新版 std.Io 模型，main 接收 std.process.Init）。

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

// ---------------------------------------------------------------- ABI

const HostApi = extern struct {
    log: *const fn ([*]const u8, i32) callconv(.c) void,
    elapsed: *const fn () callconv(.c) f64,
    register_script: *const fn (i32, ?*anyopaque) callconv(.c) i32,
    report_error: *const fn (i32, [*]const u8, i32) callconv(.c) void,
    touch: *const fn (i64) callconv(.c) i64,
};

const InitForRuntimeConfig = *const fn ([*:0]const u8, ?*const anyopaque, *?*anyopaque) callconv(.c) i32;
const GetRuntimeDelegate = *const fn (?*anyopaque, i32, *?*anyopaque) callconv(.c) i32;
const LoadAsmGetFnPtr = *const fn (
    [*:0]const u8,
    [*:0]const u8,
    [*:0]const u8,
    ?[*:0]const u8,
    ?*anyopaque,
    *?*anyopaque,
) callconv(.c) i32;

const InitScripts = *const fn (*HostApi) callconv(.c) i32;
const TickFn = *const fn (i32, f32) callconv(.c) void;
const HostCallFn = *const fn (i32) callconv(.c) i64;
const LoadAlcFn = *const fn ([*]const u8, i32, [*]const u8, i32) callconv(.c) i32;
const SimpleI64 = *const fn () callconv(.c) i64;
const SimpleI32 = *const fn () callconv(.c) i32;

const HDT_LOAD_ASSEMBLY_AND_GET_FUNCTION_POINTER: i32 = 5;
/// `UNMANAGEDCALLERSONLY_METHOD`
const unmanaged_callers_only: ?[*:0]const u8 = @ptrFromInt(std.math.maxInt(usize));

// ---------------------------------------------------------------- 全局

var g_io: ?Io = null;
var g_writer: ?*Io.File.Writer = null;
var g_start_ns: i128 = 0;
var g_errors: u32 = 0;

const Script = struct { id: i32, ptr: usize };
var g_scripts: [16]Script = undefined;
var g_script_count: usize = 0;

fn wprint(comptime fmt: []const u8, args: anytype) void {
    const fw = g_writer orelse return;
    fw.interface.print(fmt, args) catch {};
    fw.flush() catch {};
}

fn nowNs() i128 {
    const ts = Io.Clock.awake.now(g_io.?);
    return @intCast(ts.nanoseconds);
}

fn msSince(t0: i128) f64 {
    const d: f64 = @floatFromInt(nowNs() - t0);
    return d / 1_000_000.0;
}

// ---------------------------------------------------------------- 回调

fn apiLog(msg: [*]const u8, len: i32) callconv(.c) void {
    const s = msg[0..@intCast(len)];
    wprint("    [c#] {s}\n", .{s});
}

fn apiElapsed() callconv(.c) f64 {
    const d: f64 = @floatFromInt(nowNs() - g_start_ns);
    return d / 1e9;
}

fn apiRegister(id: i32, fp: ?*anyopaque) callconv(.c) i32 {
    if (g_script_count >= g_scripts.len) return -1; // 定长表，不静默越界
    g_scripts[g_script_count] = .{ .id = id, .ptr = @intFromPtr(fp) };
    g_script_count += 1;
    wprint("    [host] register id={d} ptr=0x{x}\n", .{ id, @intFromPtr(fp) });
    return @intCast(g_script_count);
}

fn apiReportError(id: i32, msg: [*]const u8, len: i32) callconv(.c) void {
    g_errors += 1;
    wprint("    [error] id={d} {s}\n", .{ id, msg[0..@intCast(len)] });
}

fn apiTouch(v: i64) callconv(.c) i64 {
    return v +% 1;
}

// ---------------------------------------------------------------- 路径

fn hasFxr(io: Io, alloc: Allocator, root: []const u8) bool {
    const p = std.fmt.allocPrint(alloc, "{s}/host/fxr", .{root}) catch return false;
    Io.Dir.accessAbsolute(io, p, .{}) catch return false;
    return true;
}

fn findDotnetRoot(io: Io, alloc: Allocator, env: *std.process.Environ.Map) ![]const u8 {
    if (env.get("DOTNET_ROOT")) |v| {
        if (hasFxr(io, alloc, v)) return v;
    }
    if (env.get("HOME")) |home| {
        const cand = try std.fmt.allocPrint(alloc, "{s}/.dotnet", .{home});
        if (hasFxr(io, alloc, cand)) return cand;
    }
    const fixed = [_][]const u8{ "/usr/share/dotnet", "/usr/lib/dotnet" };
    for (fixed) |c| {
        if (hasFxr(io, alloc, c)) return c;
    }
    return error.DotnetRootNotFound;
}

fn newestHostfxr(io: Io, alloc: Allocator, root: []const u8) ![]const u8 {
    const fxr_path = try std.fmt.allocPrint(alloc, "{s}/host/fxr", .{root});
    var dir = try Io.Dir.openDirAbsolute(io, fxr_path, .{ .iterate = true });
    defer dir.close(io);

    var it = dir.iterate();
    var best: ?[]const u8 = null;
    var best_ver = [_]u64{ 0, 0, 0 };
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        var ver = [_]u64{ 0, 0, 0 };
        var parts = std.mem.splitScalar(u8, entry.name, '.');
        var i: usize = 0;
        while (parts.next()) |p| : (i += 1) {
            if (i >= ver.len) break;
            ver[i] = std.fmt.parseUnsigned(u64, p, 10) catch break;
        }
        if (best == null or std.mem.order(u64, &ver, &best_ver) == .gt) {
            best_ver = ver;
            best = try alloc.dupe(u8, entry.name);
        }
    }
    const name = best orelse return error.HostfxrNotFound;
    return std.fmt.allocPrint(alloc, "{s}/{s}/{s}", .{ fxr_path, name, libhostfxrName() });
}

fn libhostfxrName() []const u8 {
    return switch (@import("builtin").os.tag) {
        .windows => "hostfxr.dll",
        .macos => "libhostfxr.dylib",
        else => "libhostfxr.so",
    };
}

const Located = struct { dll: []const u8, repo_root: []const u8 };

fn findAssembly(io: Io, alloc: Allocator) !Located {
    var buf: [4096]u8 = undefined;
    const n = try std.process.currentPath(io, &buf);
    var dir: []const u8 = buf[0..n];
    var depth: usize = 0;
    while (depth < 6) : (depth += 1) {
        const cand = try std.fmt.allocPrint(
            alloc,
            "{s}/shared/dotnet/bin/Release/net10.0/GameScripts.dll",
            .{dir},
        );
        if (Io.Dir.accessAbsolute(io, cand, .{})) |_| {
            // dir 是仓库根，bench.json 的输出位置靠它定位，跟 Rust 的
            // CARGO_MANIFEST_DIR 对齐，这样从任何目录运行结果都落在 zig/ 下。
            // 注意 dir 指向函数栈上的 buf，必须 dupe 出去。
            return .{ .dll = cand, .repo_root = try alloc.dupe(u8, dir) };
        } else |_| {
            dir = std.fs.path.dirname(dir) orelse return error.AssemblyNotFound;
        }
    }
    return error.AssemblyNotFound;
}

// ---------------------------------------------------------------- 装载

const Host = struct {
    lib: std.DynLib,
    load: LoadAsmGetFnPtr,
    assembly: []const u8,
    repo_root: []const u8,
    alloc: Allocator,

    fn function(self: *Host, type_name: []const u8, method: []const u8) !*anyopaque {
        const asm_z = try std.fmt.allocPrintSentinel(self.alloc, "{s}", .{self.assembly}, 0);
        const ty_z = try std.fmt.allocPrintSentinel(self.alloc, "{s}, GameScripts", .{type_name}, 0);
        const m_z = try std.fmt.allocPrintSentinel(self.alloc, "{s}", .{method}, 0);
        var fp: ?*anyopaque = null;
        const rc = self.load(asm_z.ptr, ty_z.ptr, m_z.ptr, unmanaged_callers_only, null, &fp);
        if (rc != 0 or fp == null) {
            wprint("  取函数指针 {s} 失败: 0x{x}\n", .{ method, rc });
            return error.FunctionPointerFailed;
        }
        return fp.?;
    }
};

fn startHost(
    io: Io,
    alloc: Allocator,
    env: *std.process.Environ.Map,
) !struct { host: Host, init_ms: f64 } {
    const t0 = nowNs();
    const root = try findDotnetRoot(io, alloc, env);
    const fxr = try newestHostfxr(io, alloc, root);
    wprint("  hostfxr : {s}\n", .{fxr});

    var lib = try std.DynLib.open(fxr);
    errdefer lib.close();
    const init_fn = lib.lookup(InitForRuntimeConfig, "hostfxr_initialize_for_runtime_config") orelse
        return error.SymbolMissing;
    const get_delegate = lib.lookup(GetRuntimeDelegate, "hostfxr_get_runtime_delegate") orelse
        return error.SymbolMissing;

    const located = try findAssembly(io, alloc);
    const cfg = try std.fmt.allocPrintSentinel(alloc, "{s}", .{try dirOf(alloc, located.dll, "GameScripts.runtimeconfig.json")}, 0);

    var handle: ?*anyopaque = null;
    const rc = init_fn(cfg.ptr, null, &handle);
    if (rc != 0 or handle == null) {
        wprint("  hostfxr_initialize_for_runtime_config 失败: 0x{x}\n", .{rc});
        return error.RuntimeInitFailed;
    }

    var load_ptr: ?*anyopaque = null;
    const rc2 = get_delegate(handle, HDT_LOAD_ASSEMBLY_AND_GET_FUNCTION_POINTER, &load_ptr);
    if (rc2 != 0 or load_ptr == null) return error.DelegateFailed;

    return .{
        .host = .{
            .lib = lib,
            .load = @ptrCast(load_ptr.?),
            .assembly = located.dll,
            .repo_root = located.repo_root,
            .alloc = alloc,
        },
        .init_ms = msSince(t0),
    };
}

fn dirOf(alloc: Allocator, file: []const u8, name: []const u8) ![]const u8 {
    const d = std.fs.path.dirname(file) orelse ".";
    return std.fmt.allocPrint(alloc, "{s}/{s}", .{ d, name });
}

// ---------------------------------------------------------------- 基准

const Bench = struct { ns: f64, bytes: f64 };

fn benchTicks(
    label: []const u8,
    iters: u64,
    tick: TickFn,
    id: i32,
    snap: SimpleI64,
) Bench {
    tick(id, 0.016); // 预热
    const a0 = snap();
    const t0 = nowNs();
    var i: u64 = 0;
    while (i < iters) : (i += 1) tick(id, 0.016);
    const dt: f64 = @floatFromInt(nowNs() - t0);
    const a1 = snap();
    const n: f64 = @floatFromInt(iters);
    const b = Bench{
        .ns = dt / n,
        .bytes = @as(f64, @floatFromInt(a1 - a0)) / n,
    };
    wprint("  {s}  {d:.1} ns/call   {d:.1} B/call\n", .{ label, b.ns, b.bytes });
    return b;
}

fn worker(tick: TickFn, per: u64) void {
    var i: u64 = 0;
    while (i < per) : (i += 1) tick(1, 0.016);
}

// ---------------------------------------------------------------- 主流程

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    g_io = io;
    g_start_ns = nowNs();

    var stdout_buffer: [1 << 16]u8 = undefined;
    var stdout_writer = Io.File.stdout().writerStreaming(io, &stdout_buffer);
    g_writer = &stdout_writer;

    const args = try init.minimal.args.toSlice(arena);
    const failfast = for (args) |a| {
        if (std.mem.eql(u8, a, "--failfast")) break true;
    } else false;

    wprint("\n=== 1. 启动 CoreCLR ===\n", .{});
    var started = try startHost(io, arena, init.environ_map);
    const host = &started.host;
    wprint("  runtime init  {d:.2} ms\n", .{started.init_ms});

    var api = HostApi{
        .log = &apiLog,
        .elapsed = &apiElapsed,
        .register_script = &apiRegister,
        .report_error = &apiReportError,
        .touch = &apiTouch,
    };

    const t0 = nowNs();
    const init_call: InitScripts = @ptrCast(try host.function("ScriptCore.Bootstrap", "Init"));
    const rc_init = init_call(&api);
    const load_ms = msSince(t0);
    wprint("  load asm + Init  {d:.2} ms (rc={d})\n", .{ load_ms, rc_init });

    if (failfast) {
        wprint("\n=== 危险实验：未捕获异常穿越边界 ===\n", .{});
        const raw: TickFn = @ptrCast(try host.function("ScriptCore.Bootstrap", "RawThrow"));
        raw(0, 0.016);
        wprint("  进程存活（不符合预期）\n", .{});
        return;
    }

    const p_static: TickFn = @ptrCast(try host.function("ScriptCore.Bootstrap", "StaticTick"));
    const p_tramp: TickFn = @ptrCast(try host.function("ScriptCore.Bootstrap", "TrampolineTick"));
    const p_reflect: TickFn = @ptrCast(try host.function("ScriptCore.Bootstrap", "ReflectTick"));
    const p_throw: TickFn = @ptrCast(try host.function("ScriptCore.Bootstrap", "GuardedThrowTick"));
    const snap: SimpleI64 = @ptrCast(try host.function("ScriptCore.Bootstrap", "AllocSnapshot"));
    const heap: SimpleI64 = @ptrCast(try host.function("ScriptCore.Bootstrap", "ManagedHeap"));
    const collect: SimpleI32 = @ptrCast(try host.function("ScriptCore.Bootstrap", "CollectAll"));

    wprint("\n=== 2. 首次进入脚本（含 JIT）===\n", .{});
    const t_first = nowNs();
    p_static(1, 0.016);
    // 必须立刻取值：后面再算 msSince(t_first) 会把这中间跑的几十毫秒也算进去，
    // 写进 bench.json 就成了假数据。
    const first_call_ms = msSince(t_first);
    wprint("  第一次调用  {d:.3} ms\n", .{first_call_ms});
    // 防回归：首次调用只是一次跨边界调用 + 一点点 JIT，不该比整段程序集装载还慢。
    if (first_call_ms > load_ms) return error.FirstCallMeasurementSuspect;

    wprint("\n=== 3. 宿主 → C#（含跨边界）===\n", .{});
    const N: u64 = 2_000_000;

    // 空循环基线
    {
        const t = nowNs();
        var i: u64 = 0;
        var acc: f64 = 0;
        while (i < N) : (i += 1) {
            acc += @as(f64, @floatFromInt(i));
        }
        std.mem.doNotOptimizeAway(acc);
        const dt: f64 = @floatFromInt(nowNs() - t);
        wprint("  空循环（基线）  {d:.1} ns/call\n", .{dt / @as(f64, @floatFromInt(N))});
    }

    const b_static = benchTicks("[1] 静态 UnmanagedCallersOnly", N, p_static, 1, snap);
    const b_tramp = benchTicks("[2] 跳板 + 字典查实例", N, p_tramp, 2, snap);
    const b_reflect = benchTicks("[3] MethodInfo.Invoke", N / 20, p_reflect, 3, snap);

    wprint("\n=== 4. C# → 宿主（函数指针表）===\n", .{});
    const hostcall: HostCallFn = @ptrCast(try host.function("ScriptCore.Bootstrap", "HostCallBench"));
    const t_hc = nowNs();
    const checksum = hostcall(@intCast(N));
    const hostcall_ns: f64 = @floatFromInt(nowNs() - t_hc);
    const hostcall_per = hostcall_ns / @as(f64, @floatFromInt(N));
    wprint("  {d} 次托管→原生  {d:.1} ns/call (checksum {d})\n", .{ N, hostcall_per, checksum });

    wprint("\n=== 5. 异常边界 ===\n", .{});
    const before = g_errors;
    var e: usize = 0;
    while (e < 3) : (e += 1) p_throw(4, 0.016);
    wprint("  捕获 {d} 条，进程存活\n", .{g_errors - before});

    wprint("\n=== 6. 多线程并发 ===\n", .{});
    const workers: usize = 4;
    const per: u64 = 250_000;
    const t_mt = nowNs();
    var threads: [4]std.Thread = undefined;
    var ti: usize = 0;
    while (ti < workers) : (ti += 1) {
        threads[ti] = try std.Thread.spawn(.{}, worker, .{ p_static, per });
    }
    for (threads[0..workers]) |th| th.join();
    const mt_total: f64 = @floatFromInt(workers * per);
    const mt_secs: f64 = @floatFromInt(nowNs() - t_mt);
    const mt_ns = mt_secs / mt_total;
    const mt_mops = mt_total / (mt_secs / 1e9) / 1e6;
    wprint("  {d} 线程 × {d} 次：{d:.1} ms，{d:.1} ns/次，{d:.1} M 调用/秒\n", .{
        workers, per, mt_secs / 1e6, mt_ns, mt_mops,
    });

    wprint("\n=== 7. 可卸载 ALC 热重载 ===\n", .{});
    const load_alc: LoadAlcFn = @ptrCast(try host.function("ScriptCore.Bootstrap", "LoadCollectible"));
    const unload_alc: SimpleI32 = @ptrCast(try host.function("ScriptCore.Bootstrap", "UnloadCollectible"));
    const alive: SimpleI32 = @ptrCast(try host.function("ScriptCore.Bootstrap", "AlcAlive"));

    const ty = "ScriptCore.Spinner";
    _ = collect();
    const heap_before = heap();
    var alc_load: [5]f64 = undefined;
    var alc_unload: [5]f64 = undefined;
    var max_drift: i64 = 0;
    var all_dead = true;
    var round: usize = 0;
    while (round < 5) : (round += 1) {
        const t1 = nowNs();
        const rc_load = load_alc(host.assembly.ptr, @intCast(host.assembly.len), ty.ptr, @intCast(ty.len));
        alc_load[round] = msSince(t1);
        const t2 = nowNs();
        const rc_unload = unload_alc();
        alc_unload[round] = msSince(t2);
        _ = collect();
        const still = alive();
        const drift = heap() - heap_before;
        if (drift > max_drift) max_drift = drift;
        if (still != 0) all_dead = false;
        wprint("  第 {d} 轮：装载 {d:.2} ms (rc={d}) | 卸载 {d:.2} ms (rc={d}) | 存活={d} | 堆漂移={d} KiB\n", .{
            round + 1, alc_load[round], rc_load, alc_unload[round], rc_unload, still, @divTrunc(drift, 1024),
        });
        if (rc_load != 0 or rc_unload != 0) return error.AlcRoundFailed;
    }
    wprint("  托管堆 {d:.1} MB → {d:.1} MB（5 轮最大漂移 {d} KiB）\n", .{
        @as(f64, @floatFromInt(heap_before)) / 1048576.0,
        @as(f64, @floatFromInt(heap())) / 1048576.0,
        @divTrunc(max_drift, 1024),
    });
    // PLAN 验收标准 5：卸载后弱引用必须为 dead，5 轮托管堆不增长。
    // 只打印不断言的话，CI 绿也不代表达标。
    if (!all_dead) return error.AlcNotUnloaded;
    if (max_drift > 4 * 1024 * 1024) return error.ManagedHeapGrew;

    wprint("\n=== 8. 未捕获异常（子进程验证）===\n", .{});
    // RawThrow 不带 catch，异常穿过托管/原生边界时运行时必须直接终止进程。
    // 用子进程验证，父进程才活得下来把结论写进报告。
    const exe = try std.process.executablePathAlloc(io, arena);
    var child = try std.process.spawn(io, .{
        .argv = &.{ exe, "--failfast" },
        .stdout = .ignore,
        .stderr = .pipe,
    });
    var err_buf: [1 << 16]u8 = undefined;
    var err_reader = child.stderr.?.readerStreaming(io, &err_buf);
    const err_text = err_reader.interface.allocRemaining(arena, .limited(1 << 20)) catch "";
    const term = try child.wait(io);
    const died = switch (term) {
        .exited => |code| code != 0,
        else => true, // 被信号带走（CoreCLR failfast 通常是 SIGABRT）
    };
    wprint("  终止方式：{f} | 末行：{s}\n", .{ term, lastLine(err_text) });
    if (!died) return error.UncaughtExceptionDidNotTerminate;

    wprint("\n=== 汇总 ===\n", .{});
    wprint("  静态函数指针 {d:.1} ns/call\n", .{b_static.ns});
    wprint("  跳板 + 字典  {d:.1} ns/call\n", .{b_tramp.ns});
    wprint("  反射 Invoke  {d:.1} ns/call（{d:.0} B/call，{d:.1}x）\n", .{
        b_reflect.ns, b_reflect.bytes, b_reflect.ns / b_static.ns,
    });

    const json = try std.fmt.allocPrint(arena,
        \\{{
        \\  "runtime_init_ms": {d:.2},
        \\  "load_asm_ms": {d:.2},
        \\  "first_call_ms": {d:.3},
        \\  "static_ns": {d:.1},
        \\  "trampoline_ns": {d:.1},
        \\  "reflection_ns": {d:.1},
        \\  "reflection_bytes": {d:.1},
        \\  "hostcall_ns": {d:.1},
        \\  "multithread_ns": {d:.1},
        \\  "multithread_mops": {d:.1},
        \\  "alc_load_ms": [{d:.2}, {d:.2}, {d:.2}, {d:.2}, {d:.2}],
        \\  "alc_unload_ms": [{d:.2}, {d:.2}, {d:.2}, {d:.2}, {d:.2}]
        \\}}
        \\
    , .{
        started.init_ms,
        load_ms,
        first_call_ms,
        b_static.ns,
        b_tramp.ns,
        b_reflect.ns,
        b_reflect.bytes,
        hostcall_per,
        mt_ns,
        mt_mops,
        alc_load[0], alc_load[1], alc_load[2], alc_load[3], alc_load[4],
        alc_unload[0], alc_unload[1], alc_unload[2], alc_unload[3], alc_unload[4],
    });
    // 默认写到 <仓库根>/zig/bench.json，与 tools/compare.py 的期望一致；
    // 否则从仓库根直接跑二进制时，bench.json 会掉在仓库根上。
    const out_path = if (init.environ_map.get("SCRIPTHOST_BENCH_OUT")) |p|
        p
    else
        try std.fmt.allocPrint(arena, "{s}/zig/bench.json", .{host.repo_root});
    var out_file = try Io.Dir.createFileAbsolute(io, out_path, .{});
    defer out_file.close(io);
    try out_file.writeStreamingAll(io, json);
    wprint("\n  指标已写入 {s}\n", .{out_path});
}

fn lastLine(text: []const u8) []const u8 {
    var it = std.mem.splitBackwardsScalar(u8, text, '\n');
    while (it.next()) |line| {
        const t = std.mem.trim(u8, line, " \t\r");
        if (t.len != 0) return t;
    }
    return "";
}
