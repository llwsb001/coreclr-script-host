//! CoreCLR 脚本层宿主（Zig 实现）
//!
//! 与 rust/ 实现共用同一份 C# 程序集与同一个 C ABI：
//! dlopen hostfxr → 初始化运行时 → 取 load_assembly_and_get_function_pointer →
//! 加载 GameScripts.dll → Init(HostApi*) → 拿回脚本 Tick 的函数指针。
//!
//! 目标 Zig 版本：0.17.0（新版 std.Io 模型，main 接收 std.process.Init）。

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Path = std.fs.path;

// ---------------------------------------------------------------- ABI

const HostApi = extern struct {
    log: *const fn ([*]const u8, i32) callconv(.c) void,
    elapsed: *const fn () callconv(.c) f64,
    register_script: *const fn (i32, ?*anyopaque) callconv(.c) i32,
    report_error: *const fn (i32, [*]const u8, i32) callconv(.c) void,
    touch: *const fn (i64) callconv(.c) i64,
};

const HostChar = if (builtin.os.tag == .windows) u16 else u8;
// UNMANAGEDCALLERSONLY_METHOD 是 -1，Windows 上也必须能表示这个非对齐标记。
const DelegateName = ?[*:0]align(1) const HostChar;
const CallingConvention = std.lang.CallingConvention;
const delegate_abi = if (builtin.os.tag == .windows) CallingConvention.winapi else CallingConvention.c;

fn hostString(alloc: Allocator, value: []const u8) ![:0]HostChar {
    if (builtin.os.tag == .windows) return std.unicode.wtf8ToWtf16LeAllocZ(alloc, value);
    return alloc.dupeSentinel(u8, value, 0);
}

const InitForRuntimeConfig = *const fn ([*:0]const HostChar, ?*const anyopaque, *?*anyopaque) callconv(.c) i32;
const GetRuntimeDelegate = *const fn (?*anyopaque, i32, *?*anyopaque) callconv(.c) i32;
const CloseHostContext = *const fn (*anyopaque) callconv(.c) i32;
const LoadAsmGetFnPtr = *const fn (
    [*:0]const HostChar,
    [*:0]const HostChar,
    [*:0]const HostChar,
    DelegateName,
    ?*anyopaque,
    *?*anyopaque,
) callconv(delegate_abi) i32;

const InitScripts = *const fn (*HostApi) callconv(.c) i32;
const TickFn = *const fn (i32, f32) callconv(.c) void;
const ParallelTick = *const fn (*f32, f32) callconv(.c) void;
const HostCallFn = *const fn (i32) callconv(.c) i64;
const LoadAlcFn = *const fn ([*]const u8, i32, [*]const u8, i32) callconv(.c) i32;
const SimpleI64 = *const fn () callconv(.c) i64;
const SimpleI32 = *const fn () callconv(.c) i32;

const HDT_LOAD_ASSEMBLY_AND_GET_FUNCTION_POINTER: i32 = 5;
const success_host_already_initialized: i32 = 1;
/// `UNMANAGEDCALLERSONLY_METHOD`
const unmanaged_callers_only: DelegateName = @ptrFromInt(std.math.maxInt(usize));

// ---------------------------------------------------------------- 全局

var g_io: ?Io = null;
var g_writer: ?*Io.File.Writer = null;
var g_start_ns: i128 = 0;
var g_errors: u32 = 0;

const Script = struct { id: i32, tick: TickFn };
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
    const entry = fp orelse return -1;
    for (g_scripts[0..g_script_count]) |script| {
        if (script.id == id) return -1;
    }
    if (g_script_count >= g_scripts.len) return -1; // 定长表，不静默越界
    g_scripts[g_script_count] = .{ .id = id, .tick = @ptrCast(@alignCast(entry)) };
    g_script_count += 1;
    wprint("    [host] register id={d} ptr=0x{x}\n", .{ id, @intFromPtr(entry) });
    return @intCast(g_script_count);
}

fn registeredTick(id: i32) !TickFn {
    for (g_scripts[0..g_script_count]) |script| {
        if (script.id == id) return script.tick;
    }
    wprint("  脚本 {d} 未注册\n", .{id});
    return error.ScriptNotRegistered;
}

fn apiReportError(id: i32, msg: [*]const u8, len: i32) callconv(.c) void {
    g_errors += 1;
    wprint("    [error] id={d} {s}\n", .{ id, msg[0..@intCast(len)] });
}

fn apiTouch(v: i64) callconv(.c) i64 {
    return v +% 1;
}

// ---------------------------------------------------------------- 路径

fn hasFxr(io: Io, alloc: Allocator, root: []const u8) !bool {
    const p = try Path.join(alloc, &.{ root, "host", "fxr" });
    Io.Dir.accessAbsolute(io, p, .{}) catch return false;
    return true;
}

fn findDotnetRoot(io: Io, alloc: Allocator, env: *std.process.Environ.Map) ![]const u8 {
    if (env.get("DOTNET_ROOT")) |v| {
        if (try hasFxr(io, alloc, v)) return v;
    }
    if (env.get("HOME")) |home| {
        const cand = try Path.join(alloc, &.{ home, ".dotnet" });
        if (try hasFxr(io, alloc, cand)) return cand;
    }
    if (builtin.os.tag == .windows) {
        if (env.get("ProgramFiles")) |program_files| {
            const cand = try Path.join(alloc, &.{ program_files, "dotnet" });
            if (try hasFxr(io, alloc, cand)) return cand;
        }
    }
    const fixed: []const []const u8 = switch (builtin.os.tag) {
        .windows => &.{},
        .macos => &.{ "/usr/local/share/dotnet", "/usr/share/dotnet", "/usr/lib/dotnet" },
        else => &.{ "/usr/share/dotnet", "/usr/lib/dotnet" },
    };
    for (fixed) |c| {
        if (try hasFxr(io, alloc, c)) return c;
    }
    return error.DotnetRootNotFound;
}

fn newestHostfxr(io: Io, alloc: Allocator, root: []const u8) ![]const u8 {
    const fxr_path = try Path.join(alloc, &.{ root, "host", "fxr" });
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
    return Path.join(alloc, &.{ fxr_path, name, libhostfxrName() });
}

fn libhostfxrName() []const u8 {
    return switch (builtin.os.tag) {
        .windows => "hostfxr.dll",
        .macos => "libhostfxr.dylib",
        else => "libhostfxr.so",
    };
}

const Located = struct { dll: []const u8, repo_root: ?[]const u8 };

fn absoluteOverride(alloc: Allocator, cwd: []const u8, path: []const u8) ![]const u8 {
    if (builtin.os.tag == .windows) return Path.resolve(alloc, &.{ cwd, path });
    // Unix 的 .. 必须在文件系统解析完前面的符号链接后处理。
    if (Path.isAbsolute(path)) return path;
    return Path.join(alloc, &.{ cwd, path });
}

fn findAssembly(io: Io, alloc: Allocator, cwd: []const u8, override: ?[]const u8) !Located {
    const assembly = if (override) |path| try absoluteOverride(alloc, cwd, path) else null;
    var dir = cwd;
    var depth: usize = 0;
    while (depth < 6) : (depth += 1) {
        const marker = if (assembly == null)
            try Path.join(alloc, &.{ dir, "shared", "dotnet", "bin", "Release", "net10.0", "GameScripts.dll" })
        else
            try Path.join(alloc, &.{ dir, "shared", "dotnet", "GameScripts.csproj" });
        if (Io.Dir.accessAbsolute(io, marker, .{})) |_| {
            return .{ .dll = assembly orelse marker, .repo_root = dir };
        } else |_| {
            dir = Path.dirname(dir) orelse break;
        }
    }
    if (assembly) |dll| return .{ .dll = dll, .repo_root = null };
    return error.AssemblyNotFound;
}

// ---------------------------------------------------------------- 装载

const NativeLibrary = if (builtin.os.tag == .windows) WindowsLibrary else std.DynLib;

const WindowsLibrary = struct {
    handle: *anyopaque,

    extern "kernel32" fn LoadLibraryExW([*:0]const u16, ?*anyopaque, u32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GetProcAddress(*anyopaque, [*:0]const u8) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn FreeLibrary(*anyopaque) callconv(.winapi) i32;

    fn close(self: *WindowsLibrary) void {
        _ = FreeLibrary(self.handle);
    }

    fn lookup(self: *WindowsLibrary, comptime T: type, name: [:0]const u8) ?T {
        const symbol = GetProcAddress(self.handle, name.ptr) orelse return null;
        return @ptrCast(@alignCast(symbol));
    }
};

fn openLibrary(alloc: Allocator, path: []const u8) !NativeLibrary {
    if (builtin.os.tag == .windows) {
        const filename = try hostString(alloc, path);
        const search_dll_load_dir = 0x00000100;
        const search_default_dirs = 0x00001000;
        const handle = WindowsLibrary.LoadLibraryExW(filename.ptr, null, search_dll_load_dir | search_default_dirs) orelse
            return error.DynamicLibraryOpenFailed;
        return .{ .handle = handle };
    }
    return std.DynLib.open(path);
}

const Host = struct {
    lib: NativeLibrary,
    load: LoadAsmGetFnPtr,
    assembly: []const u8,
    repo_root: ?[]const u8,
    alloc: Allocator,

    fn deinit(self: *Host) void {
        self.lib.close();
    }

    fn function(self: *Host, type_name: []const u8, method: []const u8) !*align(@alignOf(TickFn)) anyopaque {
        const asm_z = try hostString(self.alloc, self.assembly);
        const type_name_qualified = try std.fmt.allocPrint(self.alloc, "{s}, GameScripts", .{type_name});
        const ty_z = try hostString(self.alloc, type_name_qualified);
        const m_z = try hostString(self.alloc, method);
        var fp: ?*anyopaque = null;
        const rc = self.load(asm_z.ptr, ty_z.ptr, m_z.ptr, unmanaged_callers_only, null, &fp);
        if (rc != 0 or fp == null) {
            wprint("  取函数指针 {s} 失败: 0x{x}\n", .{ method, rc });
            return error.FunctionPointerFailed;
        }
        return @alignCast(fp.?);
    }

    fn checkAbiLayout(self: *Host) !void {
        const layout = [_]usize{
            @sizeOf(HostApi),
            @offsetOf(HostApi, "log"),
            @offsetOf(HostApi, "elapsed"),
            @offsetOf(HostApi, "register_script"),
            @offsetOf(HostApi, "report_error"),
            @offsetOf(HostApi, "touch"),
        };
        comptime std.debug.assert(layout.len == @typeInfo(HostApi).@"struct".field_names.len + 1);
        const Check = *const fn ([*]const usize, i32) callconv(.c) i32;
        const check: Check = @ptrCast(try self.function("ScriptCore.Bootstrap", "CheckHostApiLayout"));
        if (check(&layout, layout.len) != 0) return error.HostApiLayoutMismatch;
        wprint("Zig / C# HostApi 大小和字段偏移一致：{any}\n", .{layout});
    }
};

fn startHost(
    io: Io,
    alloc: Allocator,
    env: *std.process.Environ.Map,
) !struct { host: Host, init_ms: f64 } {
    const root = try findDotnetRoot(io, alloc, env);
    var cwd_buf: [4096]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    const cwd = try alloc.dupe(u8, cwd_buf[0..cwd_len]);
    const located = try findAssembly(io, alloc, cwd, env.get("SCRIPTHOST_ASSEMBLY"));
    const assembly_dir = Path.dirname(located.dll) orelse return error.AssemblyPathMissingDirectory;
    const config_path = if (env.get("SCRIPTHOST_RUNTIMECONFIG")) |path|
        try absoluteOverride(alloc, cwd, path)
    else
        try Path.join(alloc, &.{ assembly_dir, "GameScripts.runtimeconfig.json" });

    const t0 = nowNs();
    const fxr = try newestHostfxr(io, alloc, root);
    wprint("  hostfxr : {s}\n", .{fxr});
    var lib = try openLibrary(alloc, fxr);
    errdefer lib.close();
    const init_fn = lib.lookup(InitForRuntimeConfig, "hostfxr_initialize_for_runtime_config") orelse
        return error.SymbolMissing;
    const get_delegate = lib.lookup(GetRuntimeDelegate, "hostfxr_get_runtime_delegate") orelse
        return error.SymbolMissing;
    const close_context = lib.lookup(CloseHostContext, "hostfxr_close") orelse
        return error.SymbolMissing;
    const cfg = try hostString(alloc, config_path);

    var handle: ?*anyopaque = null;
    const rc = init_fn(cfg.ptr, null, &handle);
    if (rc < 0 or handle == null) {
        wprint("  hostfxr_initialize_for_runtime_config 失败: 0x{x}\n", .{rc});
        return error.RuntimeInitFailed;
    }
    const context = handle.?;
    if (rc != 0 and rc != success_host_already_initialized) {
        _ = close_context(context);
        wprint("  已启动的 CoreCLR 与请求的运行时属性不一致: 0x{x}\n", .{rc});
        return error.RuntimePropertiesMismatch;
    }

    var load_ptr: ?*anyopaque = null;
    const rc2 = get_delegate(context, HDT_LOAD_ASSEMBLY_AND_GET_FUNCTION_POINTER, &load_ptr);
    const close_rc = close_context(context);
    if (rc2 != 0 or load_ptr == null) return error.DelegateFailed;
    if (close_rc != 0) {
        wprint("  hostfxr_close 失败: 0x{x}\n", .{close_rc});
        return error.CloseHostContextFailed;
    }

    return .{
        .host = .{
            .lib = lib,
            .load = @ptrCast(@alignCast(load_ptr.?)),
            .assembly = located.dll,
            .repo_root = located.repo_root,
            .alloc = alloc,
        },
        .init_ms = msSince(t0),
    };
}

fn checkHostReuse(io: Io, alloc: Allocator, env: *std.process.Environ.Map) !void {
    var second: Host = undefined;
    {
        var first = (try startHost(io, alloc, env)).host;
        defer first.deinit();
        try first.checkAbiLayout();
        second = (try startHost(io, alloc, env)).host;
    }
    defer second.deinit();
    try second.checkAbiLayout();
    wprint("  第二个宿主复用 CoreCLR，释放第一个宿主后仍可调用\n", .{});
}

// ---------------------------------------------------------------- 基准

const sample_count = 20;
const parallel_workers = 4;
const parallel_calls = 250_000;
const parallel_dt: f32 = 1.0 / 64.0;

const Percentiles = struct {
    count: usize,
    min: f64,
    p50: f64,
    p95: f64,
    max: f64,

    fn measure(samples: []f64) Percentiles {
        std.mem.sort(f64, samples, {}, comptime std.sort.asc(f64));
        const count = samples.len;
        return .{
            .count = count,
            .min = samples[0],
            .p50 = (samples[(count - 1) / 2] + samples[count / 2]) / 2.0,
            .p95 = samples[(count * 95 + 99) / 100 - 1],
            .max = samples[count - 1],
        };
    }

    pub fn format(self: Percentiles, writer: *Io.Writer) Io.Writer.Error!void {
        try writer.print("{{\"count\": {d}, \"min\": {d:.3}, \"p50\": {d:.3}, \"p95\": {d:.3}}}", .{
            self.count, self.min, self.p50, self.p95,
        });
    }
};

const Bench = struct { ns: Percentiles, bytes: Percentiles };

const BoundaryPhase = enum { loop, native, native_endbr, managed, static, hostcall };

noinline fn nativeTick(_: i32, _: f32) callconv(.c) void {
    asm volatile ("");
}

fn nativeTickX64() callconv(.naked) void {
    asm volatile ("retq");
}

fn nativeEndbrTick() callconv(.naked) void {
    asm volatile ("endbr64\n\tretq");
}

fn boundaryReport(start: i128, iterations: i32) void {
    const elapsed: f64 = @floatFromInt(nowNs() - start);
    wprint("boundary_ns={d:.6}\n", .{elapsed / @as(f64, @floatFromInt(iterations))});
}

noinline fn boundaryTick(tick: TickFn, iterations: i32) void {
    std.mem.doNotOptimizeAway(tick);
    for (0..100_000) |_| tick(1, 0.016);
    const start = nowNs();
    for (0..@intCast(iterations)) |_| tick(1, 0.016);
    boundaryReport(start, iterations);
}

fn runNativeBoundary(phase: BoundaryPhase, iterations: i32) !bool {
    switch (phase) {
        .loop => {
            const start = nowNs();
            for (0..@intCast(iterations)) |_| asm volatile ("");
            boundaryReport(start, iterations);
        },
        .native => boundaryTick(if (builtin.cpu.arch == .x86_64) @ptrCast(&nativeTickX64) else &nativeTick, iterations),
        .native_endbr => {
            if (builtin.cpu.arch != .x86_64) return error.EndbrNeedsX86_64;
            // 两个裸函数忽略 C ABI 的输入，直接返回。
            boundaryTick(@ptrCast(&nativeEndbrTick), iterations);
        },
        else => return false,
    }
    return true;
}

fn runManagedBoundary(host: *Host, phase: BoundaryPhase, iterations: i32) !void {
    switch (phase) {
        .managed => boundaryTick(@ptrCast(try host.function("ScriptCore.Bootstrap", "BoundaryTick")), iterations),
        .static => boundaryTick(try registeredTick(1), iterations),
        .hostcall => {
            const call: HostCallFn = @ptrCast(try host.function("ScriptCore.Bootstrap", "HostCallBench"));
            _ = call(100_000);
            const start = nowNs();
            const checksum = call(iterations);
            const n: i64 = iterations;
            if (checksum != @divExact(n * (n + 1), 2)) return error.BoundaryChecksumMismatch;
            boundaryReport(start, iterations);
        },
        else => unreachable,
    }
}

fn benchTicks(
    label: []const u8,
    iters: u64,
    tick: TickFn,
    id: i32,
    snap: SimpleI64,
) Bench {
    tick(id, 0.016); // 预热
    const n: f64 = @floatFromInt(iters);
    var ns: [sample_count]f64 = undefined;
    var bytes: [sample_count]f64 = undefined;
    for (&ns, &bytes) |*ns_sample, *bytes_sample| {
        const a0 = snap();
        const t0 = nowNs();
        for (0..iters) |_| tick(id, 0.016);
        const dt: f64 = @floatFromInt(nowNs() - t0);
        ns_sample.* = dt / n;
        bytes_sample.* = @as(f64, @floatFromInt(snap() - a0)) / n;
    }
    const b = Bench{
        .ns = Percentiles.measure(&ns),
        .bytes = Percentiles.measure(&bytes),
    };
    wprint("  {s}  {d:.1} ns/call   {d:.1} B/call（p50）\n", .{ label, b.ns.p50, b.bytes.p50 });
    return b;
}

const Phase = enum(u8) { waiting, running, cancelled };
const ParallelStart = struct {
    ready: std.atomic.Value(usize) = .init(0),
    phase: std.atomic.Value(Phase) = .init(.waiting),
};
const WorkerResult = struct { end: i128, accumulator: f32 };

fn parallelWorker(tick: ParallelTick, start: *ParallelStart, result: *WorkerResult) void {
    // 每个线程在自己的栈上累加，并在放行前完成 CLR 线程附着和入口预热。
    var accumulator: f32 = 0;
    tick(&accumulator, parallel_dt);
    accumulator = 0;
    _ = start.ready.fetchAdd(1, .release);
    var phase = start.phase.load(.acquire);
    while (phase == .waiting) {
        std.atomic.spinLoopHint();
        phase = start.phase.load(.acquire);
    }
    if (phase == .cancelled) return;
    for (0..parallel_calls) |_| tick(&accumulator, parallel_dt);
    result.* = .{ .end = nowNs(), .accumulator = accumulator };
}

fn parallelSample(tick: ParallelTick) !f64 {
    var start: ParallelStart = .{};
    var threads: [parallel_workers]std.Thread = undefined;
    var results: [parallel_workers]WorkerResult = undefined;
    for (&threads, &results, 0..) |*thread, *result, index| {
        thread.* = std.Thread.spawn(.{}, parallelWorker, .{ tick, &start, result }) catch |err| {
            start.phase.store(.cancelled, .release);
            for (threads[0..index]) |spawned| spawned.join();
            return err;
        };
    }
    while (start.ready.load(.acquire) < parallel_workers) {
        std.Thread.yield() catch std.atomic.spinLoopHint();
    }
    const started = nowNs();
    start.phase.store(.running, .release);
    for (threads) |thread| thread.join();

    var end = started;
    for (results) |result| {
        if (result.accumulator != parallel_calls * parallel_dt) return error.ParallelChecksumMismatch;
        end = @max(end, result.end);
    }
    return @floatFromInt(end - started);
}

// ---------------------------------------------------------------- 主流程

fn checkLifetimes(host: *Host) !void {
    const handles = "ScriptCore.GcHandles";
    const Create = *const fn (i32, i32) callconv(.c) i64;
    const HandleOperation = *const fn (i64) callconv(.c) i32;
    const create: Create = @ptrCast(try host.function(handles, "Create"));
    const state: HandleOperation = @ptrCast(try host.function(handles, "IsAlive"));
    const release: HandleOperation = @ptrCast(try host.function(handles, "Release"));
    const run: SimpleI32 = @ptrCast(try host.function("ScriptCore.LifetimeChecks", "Run"));
    const token = create(1024, 0);
    const live = state(token);
    const released = release(token);
    if (token == 0 or live != 1 or released != 1 or state(token) != -1 or release(token) != 0) {
        return error.HandleRoundtripFailed;
    }
    wprint("[handle] native roundtrip=ok\n", .{});
    if (run() != 0) return error.LifetimeChecksFailed;
}

fn tryNativeThrow(host: *Host, env: *std.process.Environ.Map) !void {
    const path = env.get("SCRIPTHOST_THROW_LIBRARY") orelse return error.ThrowLibraryMissing;
    const Callback = *const fn () callconv(.c) void;
    const ManagedProbe = *const fn (Callback) callconv(.c) i32;
    const NativeProbe = *const fn (ManagedProbe) callconv(.c) i32;
    var library = try openLibrary(host.alloc, path);
    defer library.close();
    const probe = library.lookup(NativeProbe, "probe_native_throw") orelse return error.SymbolMissing;
    const managed: ManagedProbe = @ptrCast(try host.function("ScriptCore.Bootstrap", "TryNativeThrow"));
    wprint("[exception] returned={d}\n", .{probe(managed)});
}

fn checkGuardedThrow(tick: TickFn) !void {
    const before = g_errors;
    for (0..3) |_| tick(4, 0.016);
    const caught = g_errors - before;
    wprint("  捕获 {d} 条，进程存活\n", .{caught});
    if (caught != 3) return error.GuardedExceptionReportMismatch;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    g_io = io;
    g_start_ns = nowNs();

    var stdout_buffer: [1 << 16]u8 = undefined;
    var stdout_writer = Io.File.stdout().writerStreaming(io, &stdout_buffer);
    g_writer = &stdout_writer;

    const args = try init.minimal.args.toSlice(arena);
    var boundary_phase: ?BoundaryPhase = null;
    var boundary_iterations: i32 = undefined;
    if (args.len > 1 and std.mem.eql(u8, args[1], "--boundary")) {
        if (args.len != 4) return error.ExpectedBoundaryPhaseAndIterations;
        const phase = std.meta.stringToEnum(BoundaryPhase, args[2]) orelse return error.InvalidBoundaryPhase;
        boundary_iterations = try std.fmt.parseInt(i32, args[3], 10);
        if (boundary_iterations <= 0) return error.InvalidBoundaryIterations;
        if (try runNativeBoundary(phase, boundary_iterations)) return;
        boundary_phase = phase;
    }
    const mode = for (args[1..]) |arg| {
        const modes = [_][]const u8{ "--check-abi", "--check-host-reuse", "--check-lifetimes", "--guarded-throw", "--failfast", "--native-throw" };
        for (modes) |candidate| {
            if (std.mem.eql(u8, arg, candidate)) break;
        } else continue;
        break arg;
    } else "";
    if (std.mem.eql(u8, mode, "--check-host-reuse")) return checkHostReuse(io, arena, init.environ_map);

    wprint("\n=== 1. 启动 CoreCLR ===\n", .{});
    var started = try startHost(io, arena, init.environ_map);
    const host = &started.host;
    defer host.deinit();
    wprint("  runtime init  {d:.2} ms\n", .{started.init_ms});
    if (std.mem.eql(u8, mode, "--check-abi")) return host.checkAbiLayout();
    if (std.mem.eql(u8, mode, "--check-lifetimes")) return checkLifetimes(host);
    if (std.mem.eql(u8, mode, "--native-throw")) return tryNativeThrow(host, init.environ_map);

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
    if (rc_init != 0) return error.ScriptInitFailed;
    if (boundary_phase) |phase| return runManagedBoundary(host, phase, boundary_iterations);

    if (std.mem.eql(u8, mode, "--failfast")) {
        wprint("\n=== 危险实验：未捕获异常穿越边界 ===\n", .{});
        const raw: TickFn = @ptrCast(try host.function("ScriptCore.Bootstrap", "RawThrow"));
        raw(0, 0.016);
        wprint("  进程存活（不符合预期）\n", .{});
        return;
    }

    const p_static = try registeredTick(1);
    const p_tramp = try registeredTick(2);
    const p_reflect = try registeredTick(3);
    const p_throw = try registeredTick(4);
    if (std.mem.eql(u8, mode, "--guarded-throw")) return checkGuardedThrow(p_throw);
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
    if (b_static.bytes.max != 0) {
        wprint("  静态调用发生托管分配，单轮最高 {d:.9} B/call\n", .{b_static.bytes.max});
        return error.StaticCallAllocated;
    }
    const b_tramp = benchTicks("[2] 跳板 + 字典查实例", N, p_tramp, 2, snap);
    const b_reflect = benchTicks("[3] MethodInfo.Invoke", N / 20, p_reflect, 3, snap);

    wprint("\n=== 4. C# → 宿主（函数指针表）===\n", .{});
    const hostcall: HostCallFn = @ptrCast(try host.function("ScriptCore.Bootstrap", "HostCallBench"));
    _ = hostcall(1);
    var checksum: i64 = 0;
    var hostcall_rounds: [sample_count]f64 = undefined;
    for (&hostcall_rounds) |*sample| {
        const t_hc = nowNs();
        checksum = hostcall(@intCast(N));
        const elapsed: f64 = @floatFromInt(nowNs() - t_hc);
        sample.* = elapsed / @as(f64, @floatFromInt(N));
    }
    const hostcall_samples = Percentiles.measure(&hostcall_rounds);
    wprint("  {d} 次托管→原生  {d:.1} ns/call（p50，checksum {d}）\n", .{ N, hostcall_samples.p50, checksum });

    wprint("\n=== 5. 异常边界 ===\n", .{});
    try checkGuardedThrow(p_throw);

    wprint("\n=== 6. 多线程并发 ===\n", .{});
    const parallel_tick: ParallelTick = @ptrCast(try host.function("ScriptCore.Bootstrap", "ParallelTick"));
    const total: f64 = parallel_workers * parallel_calls;
    var mt_rounds: [sample_count]f64 = undefined;
    var throughput_rounds: [sample_count]f64 = undefined;
    for (&mt_rounds, &throughput_rounds) |*ns, *mops| {
        const elapsed = try parallelSample(parallel_tick);
        ns.* = elapsed / total;
        mops.* = total * 1000.0 / elapsed;
    }
    const multithread_samples = Percentiles.measure(&mt_rounds);
    const throughput_samples = Percentiles.measure(&throughput_rounds);
    wprint("  {d} 线程 × {d} 次 × {d} 轮：p50 {d:.1}、p95 {d:.1} ns/call，吞吐 p50 {d:.1} M 调用/秒\n", .{
        parallel_workers, parallel_calls, sample_count, multithread_samples.p50, multithread_samples.p95, throughput_samples.p50,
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
    const aborted = switch (term) {
        .signal => |signal| signal == .ABRT,
        else => false,
    };
    wprint("  终止方式：{f} | 末行：{s}\n", .{ term, lastLine(err_text) });
    if (!aborted or std.mem.find(u8, err_text, "InvalidOperationException: uncaught across boundary") == null) {
        return error.UnexpectedManagedExceptionResult;
    }

    var alc_load_rounds = alc_load;
    var alc_unload_rounds = alc_unload;
    const alc_load_samples = Percentiles.measure(&alc_load_rounds);
    const alc_unload_samples = Percentiles.measure(&alc_unload_rounds);

    wprint("\n=== 汇总 ===\n", .{});
    wprint("  静态函数指针 {d:.1} ns/call\n", .{b_static.ns.p50});
    wprint("  跳板 + 字典  {d:.1} ns/call\n", .{b_tramp.ns.p50});
    wprint("  反射 Invoke  {d:.1} ns/call（{d:.0} B/call，{d:.1}x）\n", .{
        b_reflect.ns.p50, b_reflect.bytes.p50, b_reflect.ns.p50 / b_static.ns.p50,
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
        \\  "alc_unload_ms": [{d:.2}, {d:.2}, {d:.2}, {d:.2}, {d:.2}],
        \\  "samples": {{
        \\    "static_ns": {f},
        \\    "trampoline_ns": {f},
        \\    "reflection_ns": {f},
        \\    "reflection_bytes": {f},
        \\    "hostcall_ns": {f},
        \\    "multithread_ns": {f},
        \\    "multithread_mops": {f},
        \\    "alc_load_ms": {f},
        \\    "alc_unload_ms": {f}
        \\  }}
        \\}}
        \\
    , .{
        started.init_ms,
        load_ms,
        first_call_ms,
        b_static.ns.p50,
        b_tramp.ns.p50,
        b_reflect.ns.p50,
        b_reflect.bytes.p50,
        hostcall_samples.p50,
        multithread_samples.p50,
        throughput_samples.p50,
        alc_load[0],
        alc_load[1],
        alc_load[2],
        alc_load[3],
        alc_load[4],
        alc_unload[0],
        alc_unload[1],
        alc_unload[2],
        alc_unload[3],
        alc_unload[4],
        b_static.ns,
        b_tramp.ns,
        b_reflect.ns,
        b_reflect.bytes,
        hostcall_samples,
        multithread_samples,
        throughput_samples,
        alc_load_samples,
        alc_unload_samples,
    });
    // 仓库外持有程序集路径覆盖的调用者可以直接在工作目录取结果。
    const out_path = if (init.environ_map.get("SCRIPTHOST_BENCH_OUT")) |p|
        p
    else if (host.repo_root) |root|
        try Path.join(arena, &.{ root, "zig", "bench.json" })
    else
        "bench.json";
    var out_file = try Io.Dir.cwd().createFile(io, out_path, .{});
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
