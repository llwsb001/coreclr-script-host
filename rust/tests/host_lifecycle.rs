use anyhow::Result;
use script_host::{find_assembly, find_dotnet_root, find_runtimeconfig, Host, HostApi};
use std::ffi::c_void;
use std::sync::atomic::{AtomicUsize, Ordering};

#[test]
fn starts_a_new_host_with_the_existing_runtime() -> Result<()> {
    let assembly = find_assembly()?;
    let root = find_dotnet_root()?;
    let config = find_runtimeconfig(&assembly)?;

    // SAFETY: CI 提供可信的 .NET 和本仓库构建的 GameScripts。
    let first = unsafe { Host::start(&root, &assembly, &config)? };
    first.check_abi_layout()?;
    let second = unsafe { Host::start(&root, &assembly, &config)? };
    second.check_abi_layout()?;
    drop(first);
    second.check_abi_layout()
}

#[test]
fn bootstrap_reports_a_failed_registration_and_stops() -> Result<()> {
    static REGISTRATIONS: AtomicUsize = AtomicUsize::new(0);
    static ERRORS: AtomicUsize = AtomicUsize::new(0);

    unsafe extern "C" fn log(_: *const u8, _: i32) {}
    unsafe extern "C" fn elapsed() -> f64 {
        0.0
    }
    unsafe extern "C" fn register(id: i32, _: *mut c_void) -> i32 {
        REGISTRATIONS.fetch_add(1, Ordering::Relaxed);
        if id == 1 {
            0
        } else {
            -42
        }
    }
    unsafe extern "C" fn report(_: i32, _: *const u8, _: i32) {
        ERRORS.fetch_add(1, Ordering::Relaxed);
    }
    unsafe extern "C" fn touch(value: i64) -> i64 {
        value
    }

    let assembly = find_assembly()?;
    let root = find_dotnet_root()?;
    let config = find_runtimeconfig(&assembly)?;
    let api = HostApi {
        log,
        elapsed,
        register_script: register,
        report_error: report,
        touch,
    };
    // SAFETY: 测试程序集来自仓库，Init 与 HostApi 使用相同的 C ABI。
    unsafe {
        let host = Host::start(&root, &assembly, &config)?;
        let init = std::mem::transmute::<*mut c_void, unsafe extern "C" fn(*const HostApi) -> i32>(
            host.bootstrap("Init")?,
        );
        assert_eq!(init(&api), -1);
    }
    assert_eq!(REGISTRATIONS.load(Ordering::Relaxed), 2);
    assert_eq!(ERRORS.load(Ordering::Relaxed), 1);
    Ok(())
}
