use anyhow::{ensure, Result};
use script_host::{find_assembly, find_dotnet_root, find_runtimeconfig, Host, ReloadSession};
use std::io::{self, Write};
#[cfg(unix)]
use std::os::unix::process::ExitStatusExt;
use std::process::Command;

const CHECKS: &str = "ScriptCore.ReloadChecks";
const STALE_MARKER: &str = "[reload] 原 ALC 和程序集已回收，调用旧 Tick";
const RETURN_MARKER: &str = "[reload] 旧 Tick 返回 ";

fn main() -> Result<()> {
    let assembly = find_assembly()?;
    let root = find_dotnet_root()?;
    let config = find_runtimeconfig(&assembly)?;
    // SAFETY: 探针加载已知的 GameScripts 测试程序集。
    let host = unsafe { Host::start(&root, &assembly, &config)? };
    if std::env::args().nth(1).as_deref() == Some("--stale-child") {
        return stale_child(&host);
    }

    // SAFETY: CheckIdentity 是常驻程序集中的测试 ABI。
    let identity: unsafe extern "C" fn() -> i32 =
        unsafe { std::mem::transmute(host.function(CHECKS, "CheckIdentity")?) };
    ensure!(unsafe { identity() } == 0, "跨 ALC 类型身份检查失败");

    let slot = ReloadSession::new(&host)?;
    // SAFETY: 使用已知的测试 DLL。
    let old = unsafe { slot.reload(&assembly)? };
    ensure!(
        // SAFETY: assembly 是前面已装载的文件，拼接后的子路径无法装载。
        unsafe { slot.reload(&assembly.join("missing.dll")) }.is_err(),
        "无效程序集路径装载成功"
    );
    ensure!(slot.tick(old, 0.5)? == Some(0.5), "失败的重载丢失了旧实例");
    // SAFETY: 使用同一个可信的测试 DLL。
    let current = unsafe { slot.reload(&assembly)? };
    ensure!(
        !slot.unload(old)? && slot.tick(old, 0.5)?.is_none(),
        "旧令牌仍能修改槽位"
    );
    ensure!(slot.tick(current, 0.5)? == Some(0.5) && slot.unload(current)?);
    println!("[reload] 装载失败保留旧实例，过期令牌无法调用或卸载新实例");

    let output = Command::new(std::env::current_exe()?)
        .arg("--stale-child")
        .output()?;
    let stdout = String::from_utf8_lossy(&output.stdout);
    let stderr = String::from_utf8_lossy(&output.stderr);
    #[cfg(unix)]
    let invalid_address = output.status.signal() == Some(11);
    #[cfg(windows)]
    let invalid_address = output.status.code() == Some(0xc0000005_u32 as i32);
    let returned = output.status.success() && stdout.contains(RETURN_MARKER);
    ensure!(
        (invalid_address || returned) && stdout.contains(STALE_MARKER),
        "旧指针实验返回了意外的状态 {}\n{stdout}\n{stderr}",
        output.status
    );
    println!("{stdout}子进程状态 {}", output.status);
    Ok(())
}

fn stale_child(host: &Host) -> Result<()> {
    // SAFETY: 测试入口具有如下 C ABI，LoadRawTick 暂时保活自己的 ALC。
    let load: unsafe extern "C" fn() -> usize =
        unsafe { std::mem::transmute(host.function(CHECKS, "LoadRawTick")?) };
    let unload: unsafe extern "C" fn() -> i32 =
        unsafe { std::mem::transmute(host.function(CHECKS, "UnloadRawTick")?) };
    let pointer = unsafe { load() };
    ensure!(pointer != 0, "测试入口为空");
    // SAFETY: 指针来自保活的 RawTick 测试方法，签名为 (int) -> int。
    let tick: unsafe extern "C" fn(i32) -> i32 = unsafe { std::mem::transmute(pointer) };
    ensure!(unsafe { tick(42) } == 42, "卸载前 Tick 未通过");
    ensure!(unsafe { unload() } == 0, "旧 ALC 或程序集仍有强引用");
    println!("{STALE_MARKER}");
    io::stdout().flush()?;
    // 故意向隔离子进程中的失效入口发出调用，父进程记录实际终止状态。
    println!("{RETURN_MARKER}{}", unsafe { tick(1) });
    Ok(())
}
