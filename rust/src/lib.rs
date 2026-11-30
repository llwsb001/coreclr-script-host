//! Rust 宿主与接入示例共用的 hostfxr 装载和 ABI。

use anyhow::{anyhow, bail, Result};
use libloading::Library;
use std::ffi::{c_int, c_void, OsStr};
use std::mem::{offset_of, size_of};
#[cfg(windows)]
use std::os::windows::ffi::OsStrExt;
use std::path::{Path, PathBuf};

mod reload;
pub use reload::ReloadSession;

// ---------------------------------------------------------------- FFI

#[cfg(windows)]
type HostChar = u16;
#[cfg(not(windows))]
type HostChar = std::ffi::c_char;

#[cfg(windows)]
fn host_string(input: &OsStr) -> Result<Vec<HostChar>> {
    let mut units: Vec<_> = input.encode_wide().collect();
    if units.contains(&0) {
        bail!("hostfxr 字符串中有 NUL");
    }
    units.push(0);
    Ok(units)
}

#[cfg(not(windows))]
fn host_string(input: &OsStr) -> Result<std::ffi::CString> {
    Ok(std::ffi::CString::new(input.as_encoded_bytes())?)
}

type InitForRuntimeConfig =
    unsafe extern "C" fn(*const HostChar, *const c_void, *mut *mut c_void) -> c_int;
type GetRuntimeDelegate = unsafe extern "C" fn(*mut c_void, c_int, *mut *mut c_void) -> c_int;
type CloseHostContext = unsafe extern "C" fn(*mut c_void) -> c_int;
type LoadAsmGetFnPtr = unsafe extern "system" fn(
    *const HostChar,
    *const HostChar,
    *const HostChar,
    *const HostChar,
    *mut c_void,
    *mut *mut c_void,
) -> c_int;
pub type ScriptFn = unsafe extern "C" fn(c_int, f32);

const HDT_LOAD_ASSEMBLY_AND_GET_FUNCTION_POINTER: c_int = 5;
const SUCCESS_HOST_ALREADY_INITIALIZED: c_int = 1;
/// `UNMANAGEDCALLERSONLY_METHOD`：告诉 hostfxr 目标是 UnmanagedCallersOnly 方法
const UNMANAGEDCALLERSONLY: *const HostChar = -1isize as *const HostChar;

/// 传给托管侧的函数指针表；顺序必须与 `shared/dotnet/Bootstrap.cs` 中的
/// `HostApi` 结构体逐字段一致。
#[repr(C)]
pub struct HostApi {
    pub log: unsafe extern "C" fn(*const u8, c_int),
    pub elapsed: unsafe extern "C" fn() -> f64,
    pub register_script: unsafe extern "C" fn(c_int, *mut c_void) -> c_int,
    pub report_error: unsafe extern "C" fn(c_int, *const u8, c_int),
    pub touch: unsafe extern "C" fn(i64) -> i64,
}

// ---------------------------------------------------------------- 宿主

pub struct Host {
    /// 必须保活：卸载动态库会让函数指针全部失效
    _lib: Library,
    load: LoadAsmGetFnPtr,
    assembly: PathBuf,
}

impl Host {
    /// # Safety
    ///
    /// 安装目录和程序集必须可信，且程序集须实现本库使用的 GameScripts ABI。
    pub unsafe fn start(dotnet_root: &Path, assembly: &Path, runtimeconfig: &Path) -> Result<Self> {
        let fxr = newest_hostfxr(dotnet_root)?;
        println!("  hostfxr : {}", fxr.display());

        let lib = unsafe { Library::new(&fxr) }
            .map_err(|e| anyhow!("dlopen {} 失败: {e}", fxr.display()))?;
        let init: InitForRuntimeConfig = unsafe {
            *lib.get::<InitForRuntimeConfig>(b"hostfxr_initialize_for_runtime_config\0")?
        };
        let get_delegate: GetRuntimeDelegate =
            unsafe { *lib.get::<GetRuntimeDelegate>(b"hostfxr_get_runtime_delegate\0")? };
        let close: CloseHostContext = unsafe { *lib.get::<CloseHostContext>(b"hostfxr_close\0")? };

        let cfg = host_string(runtimeconfig.as_os_str())?;
        let mut handle: *mut c_void = std::ptr::null_mut();
        let rc = unsafe { init(cfg.as_ptr(), std::ptr::null(), &mut handle) };
        if rc < 0 || handle.is_null() {
            bail!("hostfxr_initialize_for_runtime_config 失败: 0x{rc:x}");
        }
        if !matches!(rc, 0 | SUCCESS_HOST_ALREADY_INITIALIZED) {
            // 已启动的 CoreCLR 无法应用这份配置里的不同属性。
            unsafe { close(handle) };
            bail!("已启动的 CoreCLR 与请求的运行时属性不一致: 0x{rc:x}");
        }

        let mut load_ptr: *mut c_void = std::ptr::null_mut();
        let rc = unsafe {
            get_delegate(
                handle,
                HDT_LOAD_ASSEMBLY_AND_GET_FUNCTION_POINTER,
                &mut load_ptr,
            )
        };
        let close_rc = unsafe { close(handle) };
        if rc != 0 || load_ptr.is_null() {
            bail!("hostfxr_get_runtime_delegate 失败: 0x{rc:x}");
        }
        if close_rc != 0 {
            bail!("hostfxr_close 失败: 0x{close_rc:x}");
        }

        Ok(Host {
            _lib: lib,
            // SAFETY: hostfxr 返回的委托类型与请求的 HDT 对应。
            load: unsafe { std::mem::transmute::<*mut c_void, LoadAsmGetFnPtr>(load_ptr) },
            assembly: assembly.to_path_buf(),
        })
    }

    pub fn function(&self, type_name: &str, method: &str) -> Result<*mut c_void> {
        let asm = host_string(self.assembly.as_os_str())?;
        let ty = host_string(OsStr::new(&format!("{type_name}, GameScripts")))?;
        let m = host_string(OsStr::new(method))?;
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

    pub fn bootstrap(&self, method: &str) -> Result<*mut c_void> {
        self.function("ScriptCore.Bootstrap", method)
    }

    pub fn check_abi_layout(&self) -> Result<()> {
        let layout = [
            size_of::<HostApi>(),
            offset_of!(HostApi, log),
            offset_of!(HostApi, elapsed),
            offset_of!(HostApi, register_script),
            offset_of!(HostApi, report_error),
            offset_of!(HostApi, touch),
        ];
        // SAFETY: 指针来自同名 C ABI 的托管入口，layout 在调用期间有效。
        let rc = unsafe {
            let check: unsafe extern "C" fn(*const usize, c_int) -> c_int =
                std::mem::transmute(self.bootstrap("CheckHostApiLayout")?);
            check(layout.as_ptr(), layout.len() as c_int)
        };
        if rc != 0 {
            bail!("Rust 与 C# 的 HostApi 布局不一致");
        }
        println!("Rust / C# HostApi 大小和字段偏移一致：{layout:?}");
        Ok(())
    }
}

// ---------------------------------------------------------------- 路径

fn newest_hostfxr(dotnet_root: &Path) -> Result<PathBuf> {
    let dir = dotnet_root.join("host").join("fxr");
    let mut versions: Vec<(Vec<u64>, PathBuf)> = Vec::new();
    for entry in std::fs::read_dir(&dir).map_err(|e| anyhow!("读取 {} 失败: {e}", dir.display()))?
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

pub fn find_dotnet_root() -> Result<PathBuf> {
    let mut candidates: Vec<PathBuf> = Vec::new();
    if let Ok(p) = std::env::var("DOTNET_ROOT") {
        candidates.push(PathBuf::from(p));
    }
    if let Ok(home) = std::env::var("HOME") {
        candidates.push(PathBuf::from(home).join(".dotnet"));
    }
    #[cfg(windows)]
    if let Some(program_files) = std::env::var_os("ProgramFiles") {
        candidates.push(PathBuf::from(program_files).join("dotnet"));
    }
    #[cfg(target_os = "macos")]
    candidates.push(PathBuf::from("/usr/local/share/dotnet"));
    candidates.push(PathBuf::from("/usr/share/dotnet"));
    candidates.push(PathBuf::from("/usr/lib/dotnet"));
    // 从 PATH 里的 dotnet 反推安装根目录
    if let Some(path) = std::env::var_os("PATH") {
        for dir in std::env::split_paths(&path) {
            let exe = dir.join(if cfg!(windows) {
                "dotnet.exe"
            } else {
                "dotnet"
            });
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
        .ok_or_else(|| {
            anyhow!("找不到 .NET 安装（试过 DOTNET_ROOT / ~/.dotnet / /usr/share/dotnet）")
        })
}

pub fn find_assembly() -> Result<PathBuf> {
    if let Some(p) = std::env::var_os("SCRIPTHOST_ASSEMBLY") {
        return Ok(std::path::absolute(p)?);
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

pub fn find_runtimeconfig(assembly: &Path) -> Result<PathBuf> {
    let runtimeconfig = match std::env::var_os("SCRIPTHOST_RUNTIMECONFIG") {
        Some(path) => std::path::absolute(path)?,
        None => assembly.with_file_name("GameScripts.runtimeconfig.json"),
    };
    if !runtimeconfig.exists() {
        bail!("缺少 {}", runtimeconfig.display());
    }
    Ok(runtimeconfig)
}
