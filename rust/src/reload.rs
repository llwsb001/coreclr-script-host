use crate::Host;
use anyhow::{bail, Context, Result};
use std::ffi::c_void;
use std::path::Path;

type Reload = unsafe extern "C" fn(*const u8, i32) -> i64;
type Tick = unsafe extern "C" fn(i64, f32, *mut f32) -> i32;
type Unload = unsafe extern "C" fn(i64) -> i32;

/// 通过常驻入口调用一个可热重载的脚本槽位，宿主进程持有上一代的令牌时会收到过期状态。
pub struct ReloadSession<'host> {
    _host: &'host Host,
    reload: Reload,
    tick: Tick,
    unload: Unload,
}

impl<'host> ReloadSession<'host> {
    pub fn new(host: &'host Host) -> Result<Self> {
        const TYPE: &str = "ScriptCore.ReloadableScript";
        // SAFETY: 这些名称只对应本仓库的常驻 C ABI 入口，Host 在整个借用期存活。
        unsafe {
            Ok(Self {
                _host: host,
                reload: std::mem::transmute::<*mut c_void, Reload>(host.function(TYPE, "Reload")?),
                tick: std::mem::transmute::<*mut c_void, Tick>(host.function(TYPE, "Tick")?),
                unload: std::mem::transmute::<*mut c_void, Unload>(host.function(TYPE, "Unload")?),
            })
        }
    }

    /// # Safety
    ///
    /// 装载会在宿主进程内运行程序集代码，调用者必须信任该程序集及其依赖。
    pub unsafe fn reload(&self, assembly: &Path) -> Result<i64> {
        let path = std::path::absolute(assembly)?;
        let utf8 = path.to_str().context("脚本程序集路径需要 UTF-8")?;
        // SAFETY: 路径在调用结束前保持可读，长度按字节传递。
        let generation = unsafe { (self.reload)(utf8.as_ptr(), utf8.len().try_into()?) };
        if generation == 0 {
            bail!("无法装载脚本 {}", path.display());
        }
        Ok(generation)
    }

    pub fn tick(&self, generation: i64, dt: f32) -> Result<Option<f32>> {
        let mut position = 0.0;
        // SAFETY: position 在调用期间可写。常驻入口在调用脚本前检查世代。
        match unsafe { (self.tick)(generation, dt, &mut position) } {
            0 => Ok(Some(position)),
            -1 => Ok(None),
            rc => bail!("脚本 Tick 失败: {rc}"),
        }
    }

    pub fn unload(&self, generation: i64) -> Result<bool> {
        // SAFETY: 入口只接收值类型令牌，Host 仍持有运行时。
        match unsafe { (self.unload)(generation) } {
            0 => Ok(true),
            -1 => Ok(false),
            rc => bail!("脚本卸载请求失败: {rc}"),
        }
    }
}
