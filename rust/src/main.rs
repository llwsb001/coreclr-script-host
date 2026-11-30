//! CoreCLR 脚本层宿主（Rust 实现）
//!
//! 生命周期：dlopen hostfxr → 初始化运行时 → 取
//! `load_assembly_and_get_function_pointer` 委托 → 加载 GameScripts.dll →
//! 调 `Bootstrap.Init(HostApi*)` 把宿主函数指针交给托管侧 → 拿回脚本的
//! `[UnmanagedCallersOnly]` 函数指针，之后每帧直接调用。
//!
//! 与 zig/ 实现共用同一份 C# 程序集与同一个 C ABI，指标字段保持一致。

use anyhow::{anyhow, bail, Result};
use libloading::Library;
use std::ffi::{c_char, c_int, c_void, CString};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};
use std::time::Instant;

// ---------------------------------------------------------------- FFI

type InitForRuntimeConfig =
    unsafe extern "C" fn(*const c_char, *const c_void, *mut *mut c_void) -> c_int;
type GetRuntimeDelegate = unsafe extern "C" fn(*mut c_void, c_int, *mut *mut c_void) -> c_int;
type LoadAsmGetFnPtr = unsafe extern "C" fn(
    *const c_char,
    *const c_char,
    *const c_char,
    *const c_char,
    *mut c_void,
    *mut *mut c_void,
) -> c_int;
type ScriptFn = unsafe extern "C" fn(c_int, f32);

const HDT_LOAD_ASSEMBLY_AND_GET_FUNCTION_POINTER: c_int = 5;
/// `UNMANAGEDCALLERSONLY_METHOD`：告诉 hostfxr 目标是 UnmanagedCallersOnly 方法
const UNMANAGEDCALLERSONLY: *const c_char = -1isize as *const c_char;

/// 传给托管侧的函数指针表；顺序必须与 `shared/dotnet/Bootstrap.cs` 中的
/// `HostApi` 结构体逐字段一致。
#[repr(C)]
struct HostApi {
    log: unsafe extern "C" fn(*const u8, c_int),
    elapsed: unsafe extern "C" fn() -> f64,
    register_script: unsafe extern "C" fn(c_int, *mut c_void) -> c_int,
    report_error: unsafe extern "C" fn(c_int, *const u8, c_int),
    touch: unsafe extern "C" fn(i64) -> i64,
}

static START: OnceLock<Instant> = OnceLock::new();
static SCRIPTS: Mutex<Vec<(i32, usize)>> = Mutex::new(Vec::new());
static ERROR_COUNT: AtomicU64 = AtomicU64::new(0);

unsafe extern "C" fn host_log(msg: *const u8, len: c_int) {
    let s = std::slice::from_raw_parts(msg, len as usize);
    println!("    [c#] {}", String::from_utf8_lossy(s));
}

unsafe extern "C" fn host_elapsed() -> f64 {
    START.get_or_init(Instant::now).elapsed().as_secs_f64()
}

unsafe extern "C" fn host_register(id: c_int, fp: *mut c_void) -> c_int {
    let mut v = SCRIPTS.lock().unwrap();
    v.push((id, fp as usize));
    println!("    [host] register id={} ptr=0x{:x}", id, fp as usize);
    v.len() as c_int
}

unsafe extern "C" fn host_report_error(id: c_int, msg: *const u8, len: c_int) {
    let s = String::from_utf8_lossy(std::slice::from_raw_parts(msg, len as usize)).to_string();
    ERROR_COUNT.fetch_add(1, Ordering::Relaxed);
    println!("    [error] id={} {}", id, s);
}

/// C# → 宿主方向的最小可测函数：只做一次加法，避免测到别的东西。
unsafe extern "C" fn host_touch(v: i64) -> i64 {
    v.wrapping_add(1)
}

// ---------------------------------------------------------------- 宿主

struct Host {
    /// 必须保活：卸载动态库会让函数指针全部失效
    _lib: Library,
    _handle: *mut c_void,
    load: LoadAsmGetFnPtr,
    assembly: PathBuf,
    type_prefix: String,
}

impl Host {
    fn start(dotnet_root: &Path, assembly: &Path, runtimeconfig: &Path) -> Result<Self> {
        let fxr = newest_hostfxr(dotnet_root)?;
        println!("  hostfxr : {}", fxr.display());

        let lib = unsafe { Library::new(&fxr) }
            .map_err(|e| anyhow!("dlopen {} 失败: {e}", fxr.display()))?;
        let init: InitForRuntimeConfig = unsafe {
            *lib.get::<InitForRuntimeConfig>(b"hostfxr_initialize_for_runtime_config\0")?
        };
        let get_delegate: GetRuntimeDelegate =
            unsafe { *lib.get::<GetRuntimeDelegate>(b"hostfxr_get_runtime_delegate\0")? };

        let cfg = CString::new(runtimeconfig.to_string_lossy().as_bytes())?;
        let mut handle: *mut c_void = std::ptr::null_mut();
        let rc = unsafe { init(cfg.as_ptr(), std::ptr::null(), &mut handle) };
        if rc != 0 || handle.is_null() {
            bail!("hostfxr_initialize_for_runtime_config 失败: 0x{rc:x}");
        }

        let mut load_ptr: *mut c_void = std::ptr::null_mut();
        let rc = unsafe {
            get_delegate(
                handle,
                HDT_LOAD_ASSEMBLY_AND_GET_FUNCTION_POINTER,
                &mut load_ptr,
            )
        };
        if rc != 0 || load_ptr.is_null() {
            bail!("hostfxr_get_runtime_delegate 失败: 0x{rc:x}");
        }

        Ok(Host {
            _lib: lib,
            _handle: handle,
            load: unsafe { std::mem::transmute(load_ptr) },
            assembly: assembly.to_path_buf(),
            type_prefix: "ScriptCore.Bootstrap".to_string(),
        })
    }

    fn function(&self, type_name: &str, method: &str) -> Result<*mut c_void> {
        let asm = CString::new(self.assembly.to_string_lossy().as_bytes())?;
        let ty = CString::new(format!("{}, GameScripts", type_name))?;
        let m = CString::new(method)?;
        let mut fp: *mut c_void = std::ptr::null_mut();
        let rc = unsafe {
            (self.load)(
                asm.as_ptr(),
                ty.as_ptr(),
                m.as_ptr(),
                UNMANAGEDCALLERSONLY,
                std::ptr::null_mut(),
                &mut fp,
            )
        };
        if rc != 0 || fp.is_null() {
            bail!("取函数指针 {method} 失败: 0x{rc:x}");
        }
        Ok(fp)
    }

    fn bootstrap(&self, method: &str) -> Result<*mut c_void> {
        self.function(&self.type_prefix, method)
    }
}

// ---------------------------------------------------------------- 路径

fn newest_hostfxr(dotnet_root: &Path) -> Result<PathBuf> {
    let dir = dotnet_root.join("host").join("fxr");
    let mut versions: Vec<(Vec<u64>, PathBuf)> = Vec::new();
    for entry in std::fs::read_dir(&dir)
        .map_err(|e| anyhow!("读取 {} 失败: {e}", dir.display()))?
    {
        let entry = entry?;
        if !entry.file_type()?.is_dir() {
            continue;
        }
        let name = entry.file_name().to_string_lossy().to_string();
        let parts: Vec<u64> = name.split('.').filter_map(|p| p.parse().ok()).collect();
        if parts.len() >= 2 {
            versions.push((parts, entry.path().join(libhostfxr_name())));
        }
    }
    // 按数值而不是字典序排序，"10.0.15" 要排在 "8.0.34" 之后
    versions.sort_by(|a, b| a.0.cmp(&b.0));
    versions
        .pop()
        .map(|(_, p)| p)
        .ok_or_else(|| anyhow!("{} 下没有 hostfxr", dir.display()))
}

fn libhostfxr_name() -> &'static str {
    if cfg!(target_os = "windows") {
        "hostfxr.dll"
    } else if cfg!(target_os = "macos") {
        "libhostfxr.dylib"
    } else {
        "libhostfxr.so"
    }
}

fn find_dotnet_root() -> Result<PathBuf> {
    let mut candidates: Vec<PathBuf> = Vec::new();
    if let Ok(p) = std::env::var("DOTNET_ROOT") {
        candidates.push(PathBuf::from(p));
    }
    if let Ok(home) = std::env::var("HOME") {
        candidates.push(PathBuf::from(home).join(".dotnet"));
    }
    candidates.push(PathBuf::from("/usr/share/dotnet"));
    candidates.push(PathBuf::from("/usr/lib/dotnet"));
    // 从 PATH 里的 dotnet 反推安装根目录
    if let Some(path) = std::env::var_os("PATH") {
        for dir in std::env::split_paths(&path) {
            let exe = dir.join(if cfg!(windows) { "dotnet.exe" } else { "dotnet" });
            if exe.exists() {
                let real = std::fs::canonicalize(&exe).unwrap_or(exe);
                if let Some(parent) = real.parent() {
                    candidates.push(parent.to_path_buf());
                }
            }
        }
    }
    candidates
        .into_iter()
        .find(|p| p.join("host").join("fxr").is_dir())
        .ok_or_else(|| anyhow!("找不到 .NET 安装（试过 DOTNET_ROOT / ~/.dotnet / /usr/share/dotnet）"))
}

fn find_assembly() -> Result<PathBuf> {
    if let Ok(p) = std::env::var("SCRIPTHOST_ASSEMBLY") {
        return Ok(PathBuf::from(p));
    }
    let rel = Path::new("shared/dotnet/bin/Release/net10.0/GameScripts.dll");
    let mut dir = std::env::current_dir()?;
    for _ in 0..6 {
        let candidate = dir.join(rel);
        if candidate.exists() {
            return Ok(candidate);
        }
        if !dir.pop() {
            break;
        }
    }
    bail!("找不到 {rel:?}，请先在仓库根执行 `dotnet build -c Release shared/dotnet`")
}

// ---------------------------------------------------------------- 测量

fn call_fn(fp: usize, id: i32, dt: f32) {
    let f: ScriptFn = unsafe { std::mem::transmute(fp) };
    unsafe { f(id, dt) };
}

fn alloc_now(snapshot: usize) -> i64 {
    let f: unsafe extern "C" fn() -> i64 = unsafe { std::mem::transmute(snapshot) };
    unsafe { f() }
}

/// 返回 (每次调用纳秒, 每次调用字节)。预热一次以排除首调用 JIT。
fn bench(label: &str, iters: u64, snap: usize, mut body: impl FnMut(u64)) -> (f64, f64) {
    body(0);
    let a0 = alloc_now(snap);
    let t = Instant::now();
    for i in 0..iters {
        body(i);
    }
    let ns = t.elapsed().as_nanos() as f64 / iters as f64;
    let bytes = alloc_now(snap) - a0;
    println!(
        "  {:<28} {:>8.1} ns/call   {:>7.1} B/call",
        label,
        ns,
        bytes as f64 / iters as f64
    );
    (ns, bytes as f64 / iters as f64)
}

// ---------------------------------------------------------------- 主流程

fn main() -> Result<()> {
    START.get_or_init(Instant::now);
    let failfast = std::env::args().any(|a| a == "--failfast");

    let dotnet_root = find_dotnet_root()?;
    let assembly = find_assembly()?;
    let runtimeconfig = assembly.with_file_name("GameScripts.runtimeconfig.json");
    if !runtimeconfig.exists() {
        bail!("缺少 {}", runtimeconfig.display());
    }

    println!("\n=== 1. 启动 CoreCLR ===");
    let t = Instant::now();
    let host = Host::start(&dotnet_root, &assembly, &runtimeconfig)?;
    let runtime_init_ms = ms(t);

    let t = Instant::now();
    let init: unsafe extern "C" fn(*mut HostApi) -> i32 =
        unsafe { std::mem::transmute(host.bootstrap("Init")?) };
    let mut api = HostApi {
        log: host_log,
        elapsed: host_elapsed,
        register_script: host_register,
        report_error: host_report_error,
        touch: host_touch,
    };
    let rc = unsafe { init(&mut api) };
    let load_asm_ms = ms(t);
    println!("  runtime init                {:>9.2} ms", runtime_init_ms);
    println!("  load asm + Init             {:>9.2} ms (rc={rc})", load_asm_ms);
    if rc != 0 {
        bail!("托管侧 Init 返回 {rc}，脚本没装上");
    }

    if failfast {
        println!("\n=== 危险实验：未捕获异常穿过托管/原生边界 ===");
        std::io::stdout().flush().ok();
        call_fn(host.bootstrap("RawThrow")? as usize, 0, 0.016);
        println!("  进程存活（不符合预期）");
        return Ok(());
    }

    let scripts = SCRIPTS.lock().unwrap().clone();
    let find = |id: i32| -> usize {
        scripts
            .iter()
            .find(|(sid, _)| *sid == id)
            .map(|(_, p)| *p)
            .expect("脚本未注册")
    };
    let (p_static, p_tramp, p_reflect, p_throw) = (find(1), find(2), find(3), find(4));

    let snap = host.bootstrap("AllocSnapshot")? as usize;
    let heap: unsafe extern "C" fn() -> i64 =
        unsafe { std::mem::transmute(host.bootstrap("ManagedHeap")?) };
    let collect: unsafe extern "C" fn() -> i32 =
        unsafe { std::mem::transmute(host.bootstrap("CollectAll")?) };

    println!("\n=== 2. 首次进入脚本（含 JIT）===");
    let t = Instant::now();
    call_fn(p_static, 1, 0.016);
    let first_call_ms = ms(t);
    println!("  第一次调用                  {:>9.3} ms", first_call_ms);
    // 防回归：首次调用只是一次跨边界调用 + 一点点 JIT，不该比整段程序集装载还慢。
    if first_call_ms > load_asm_ms {
        bail!(
            "first_call_ms ({first_call_ms:.3} ms) 比 load_asm_ms ({load_asm_ms:.2} ms) 还大，\
             取样区间可能被别的阶段污染了"
        );
    }

    println!("\n=== 3. 宿主 → C#（含跨边界）===");
    const N: u64 = 2_000_000;
    bench("空循环（基线）", N, snap, |_| {
        std::hint::black_box(1.0f64);
    });
    let (static_ns, _) = bench("[1] 静态 UnmanagedCallersOnly", N, snap, |_| {
        call_fn(p_static, 1, 0.016)
    });
    let (trampoline_ns, _) = bench("[2] 跳板 + 字典查实例", N, snap, |_| {
        call_fn(p_tramp, 2, 0.016)
    });
    let (reflection_ns, reflection_bytes) = bench("[3] MethodInfo.Invoke", N / 20, snap, |_| {
        call_fn(p_reflect, 3, 0.016)
    });

    println!("\n=== 4. C# → 宿主（函数指针表）===");
    let hostcall: unsafe extern "C" fn(c_int) -> i64 =
        unsafe { std::mem::transmute(host.bootstrap("HostCallBench")?) };
    let t = Instant::now();
    let checksum = unsafe { hostcall(N as c_int) };
    let hostcall_ns = t.elapsed().as_nanos() as f64 / N as f64;
    println!(
        "  {N} 次托管→原生              {:>9.1} ns/call (checksum {checksum})",
        hostcall_ns
    );

    println!("\n=== 5. 异常边界 ===");
    let before = ERROR_COUNT.load(Ordering::Relaxed);
    for _ in 0..3 {
        call_fn(p_throw, 4, 0.016);
    }
    println!(
        "  捕获 {} 条，进程存活",
        ERROR_COUNT.load(Ordering::Relaxed) - before
    );

    println!("\n=== 6. 多线程并发 ===");
    let (workers, per) = (4u64, 250_000u64);
    let t = Instant::now();
    let handles: Vec<_> = (0..workers)
        .map(|_| {
            std::thread::spawn(move || {
                for _ in 0..per {
                    call_fn(p_static, 1, 0.016);
                }
            })
        })
        .collect();
    for h in handles {
        h.join().unwrap();
    }
    let total = (workers * per) as f64;
    let secs = t.elapsed().as_secs_f64();
    let multithread_ns = secs * 1e9 / total;
    let multithread_mops = total / secs / 1e6;
    println!(
        "  {workers} 线程 × {per} 次：{:.1} ms，{multithread_ns:.1} ns/次，{multithread_mops:.1} M 调用/秒",
        secs * 1000.0
    );

    println!("\n=== 7. 可卸载 ALC 热重载 ===");
    let load_alc: unsafe extern "C" fn(*const u8, c_int, *const u8, c_int) -> c_int =
        unsafe { std::mem::transmute(host.bootstrap("LoadCollectible")?) };
    let unload_alc: unsafe extern "C" fn() -> c_int =
        unsafe { std::mem::transmute(host.bootstrap("UnloadCollectible")?) };
    let alive: unsafe extern "C" fn() -> c_int =
        unsafe { std::mem::transmute(host.bootstrap("AlcAlive")?) };

    let asm_bytes = assembly.to_string_lossy().as_bytes().to_vec();
    let ty_bytes = b"ScriptCore.Spinner".to_vec();
    unsafe { collect() };
    let heap_before = unsafe { heap() };
    let mut alc_load_ms = Vec::new();
    let mut alc_unload_ms = Vec::new();
    let mut max_drift: i64 = 0;
    let mut all_dead = true;
    for round in 0..5 {
        let t = Instant::now();
        let rc_load = unsafe {
            load_alc(
                asm_bytes.as_ptr(),
                asm_bytes.len() as c_int,
                ty_bytes.as_ptr(),
                ty_bytes.len() as c_int,
            )
        };
        let load_ms = ms(t);
        let t = Instant::now();
        let rc_unload = unsafe { unload_alc() };
        let unload_ms = ms(t);
        unsafe { collect() };
        let still = unsafe { alive() };
        let drift = unsafe { heap() } - heap_before;
        max_drift = max_drift.max(drift);
        if still != 0 {
            all_dead = false;
        }
        println!(
            "  第 {} 轮：装载 {:>6.2} ms (rc={rc_load}) | 卸载 {:>6.2} ms (rc={rc_unload}) | 存活={still} | 堆漂移={} KiB",
            round + 1,
            load_ms,
            unload_ms,
            drift / 1024
        );
        if rc_load != 0 || rc_unload != 0 {
            bail!("第 {} 轮 ALC 装载/卸载失败", round + 1);
        }
        alc_load_ms.push(load_ms);
        alc_unload_ms.push(unload_ms);
    }
    let heap_after = unsafe { heap() };
    println!(
        "  托管堆 {:.1} MB → {:.1} MB（5 轮最大漂移 {} KiB）",
        heap_before as f64 / 1048576.0,
        heap_after as f64 / 1048576.0,
        max_drift / 1024
    );
    // PLAN 验收标准 5：卸载后弱引用必须为 dead，5 轮托管堆不增长。
    if !all_dead {
        bail!("ALC 卸载后弱引用仍存活：托管类型没被卸载干净");
    }
    if max_drift > 4 * 1024 * 1024 {
        bail!("5 轮热重载后托管堆增长 {} KiB，超过 4 MiB 阈值", max_drift / 1024);
    }

    println!("\n=== 8. 未捕获异常（子进程验证）===");
    let out = std::process::Command::new(std::env::current_exe()?)
        .arg("--failfast")
        .output()?;
    println!(
        "  退出码 {:?}（None = 被信号终止）| 末行：{}",
        out.status.code(),
        String::from_utf8_lossy(&out.stderr).lines().last().unwrap_or("")
    );
    // PLAN 验收标准 4：未捕获异常必须让进程终止，不能静默吞掉。
    // 只看打印不断言的话，RawThrow 被吞掉 CI 也是绿的。
    if out.status.code() == Some(0) {
        bail!("未捕获异常被吞掉：子进程正常退出（0），进程没有终止");
    }

    println!("\n=== 汇总 ===");
    println!("  静态函数指针 {:>8.1} ns/call", static_ns);
    println!("  跳板 + 字典  {:>8.1} ns/call", trampoline_ns);
    println!(
        "  反射 Invoke  {:>8.1} ns/call（{:.0} B/call，{:.1}x）",
        reflection_ns,
        reflection_bytes,
        reflection_ns / static_ns
    );

    let json = format!(
        concat!(
            "{{\n",
            "  \"runtime_init_ms\": {:.2},\n",
            "  \"load_asm_ms\": {:.2},\n",
            "  \"first_call_ms\": {:.3},\n",
            "  \"static_ns\": {:.1},\n",
            "  \"trampoline_ns\": {:.1},\n",
            "  \"reflection_ns\": {:.1},\n",
            "  \"reflection_bytes\": {:.1},\n",
            "  \"hostcall_ns\": {:.1},\n",
            "  \"multithread_ns\": {:.1},\n",
            "  \"multithread_mops\": {:.1},\n",
            "  \"alc_load_ms\": [{:.2}, {:.2}, {:.2}, {:.2}, {:.2}],\n",
            "  \"alc_unload_ms\": [{:.2}, {:.2}, {:.2}, {:.2}, {:.2}]\n",
            "}}\n"
        ),
        runtime_init_ms,
        load_asm_ms,
        first_call_ms,
        static_ns,
        trampoline_ns,
        reflection_ns,
        reflection_bytes,
        hostcall_ns,
        multithread_ns,
        multithread_mops,
        alc_load_ms[0], alc_load_ms[1], alc_load_ms[2], alc_load_ms[3], alc_load_ms[4],
        alc_unload_ms[0], alc_unload_ms[1], alc_unload_ms[2], alc_unload_ms[3], alc_unload_ms[4]
    );
    // 与 zig/ 对齐：默认写 rust/bench.json，可用 SCRIPTHOST_BENCH_OUT 覆盖
    let out = std::env::var("SCRIPTHOST_BENCH_OUT")
        .map(PathBuf::from)
        .unwrap_or_else(|_| Path::new(env!("CARGO_MANIFEST_DIR")).join("bench.json"));
    std::fs::write(&out, json)?;
    println!("\n  指标已写入 {}", out.display());
    Ok(())
}

fn ms(t: Instant) -> f64 {
    t.elapsed().as_secs_f64() * 1000.0
}
