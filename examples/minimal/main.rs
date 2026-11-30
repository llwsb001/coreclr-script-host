use anyhow::{ensure, Context, Result};
use script_host::{
    find_assembly, find_dotnet_root, find_runtimeconfig, Host, HostApi, ReloadSession, ScriptFn,
};
use std::ffi::c_void;
use std::sync::OnceLock;
use std::time::Instant;

static SCRIPT: OnceLock<ScriptFn> = OnceLock::new();
static START: OnceLock<Instant> = OnceLock::new();
const SCRIPT_ID: i32 = 1;

fn main() -> Result<()> {
    let assembly = find_assembly()?;
    let root = find_dotnet_root()?;
    let config = find_runtimeconfig(&assembly)?;
    // SAFETY: 使用可信的 .NET 安装和本仓库构建的 GameScripts。
    let host = unsafe { Host::start(&root, &assembly, &config)? };
    register_scripts(&host)?;

    let dt = 0.125;
    let script = SCRIPT.get().context("托管侧未注册脚本")?;
    // SAFETY: Init 注册的 id=1 指针具有 ScriptFn ABI，host 仍然有效。
    unsafe { script(SCRIPT_ID, dt) };

    let slot = ReloadSession::new(&host)?;
    // SAFETY: 使用本仓库构建的可信脚本程序集。
    let old = unsafe { slot.reload(&assembly)? };
    for frame in 1..=3 {
        let position = slot.tick(old, dt)?.context("旧世代未装载")?;
        ensure!(position == frame as f32 * dt, "脚本状态未累加");
        println!("frame {frame}: generation={old} position={position}");
    }

    // SAFETY: 重新装载同一个可信的 DLL。
    let current = unsafe { slot.reload(&assembly)? };
    ensure!(
        current > old && slot.tick(old, dt)?.is_none(),
        "旧世代仍可调用"
    );
    ensure!(
        slot.tick(current, dt)? == Some(dt),
        "热重载未创建独立的脚本状态"
    );
    println!("reload: generation={current} position={dt}; generation {old} expired");
    ensure!(
        slot.unload(current)? && slot.tick(current, dt)?.is_none(),
        "卸载未使令牌失效"
    );
    Ok(())
}

fn register_scripts(host: &Host) -> Result<()> {
    let api = HostApi {
        log,
        elapsed,
        register_script,
        report_error,
        touch,
    };
    // SAFETY: Bootstrap.Init 复制此 ABI 表，表中的回调在进程生命周期内有效。
    let init: unsafe extern "C" fn(*const HostApi) -> i32 =
        unsafe { std::mem::transmute(host.bootstrap("Init")?) };
    ensure!(unsafe { init(&api) } == 0, "脚本注册失败");
    Ok(())
}

unsafe extern "C" fn log(bytes: *const u8, length: i32) {
    if length > 0 {
        // SAFETY: ABI 约定长度为正时指针在本次调用中有效。
        let message = std::slice::from_raw_parts(bytes, length as usize);
        println!("[script] {}", String::from_utf8_lossy(message));
    }
}

unsafe extern "C" fn elapsed() -> f64 {
    START.get_or_init(Instant::now).elapsed().as_secs_f64()
}

unsafe extern "C" fn register_script(id: i32, entry: *mut c_void) -> i32 {
    if id != SCRIPT_ID || entry.is_null() {
        return 0;
    }
    // SAFETY: Bootstrap 为 SCRIPT_ID 注册的入口签名为 ScriptFn。
    let script = std::mem::transmute::<*mut c_void, ScriptFn>(entry);
    i32::from(SCRIPT.set(script).is_ok())
}

unsafe extern "C" fn report_error(id: i32, bytes: *const u8, length: i32) {
    eprintln!("script error {id}");
    log(bytes, length);
}

unsafe extern "C" fn touch(value: i64) -> i64 {
    value.wrapping_add(1)
}
