use anyhow::{anyhow, bail, Result};
use script_host::{Host, ScriptFn};
use std::hint::black_box;
use std::time::Instant;

#[derive(Clone, Copy)]
enum Phase {
    Loop,
    Native,
    #[cfg(target_arch = "x86_64")]
    NativeEndbr,
    Managed,
    Static,
    Hostcall,
}

pub(crate) struct Experiment {
    phase: Phase,
    iterations: i32,
}

impl Experiment {
    pub(crate) fn parse(mut args: impl Iterator<Item = String>) -> Result<Self> {
        let phase = match args.next().as_deref() {
            Some("loop") => Phase::Loop,
            Some("native") => Phase::Native,
            #[cfg(target_arch = "x86_64")]
            Some("native_endbr") => Phase::NativeEndbr,
            Some("managed") => Phase::Managed,
            Some("static") => Phase::Static,
            Some("hostcall") => Phase::Hostcall,
            _ => bail!(
                "--boundary 需要 loop、native、native_endbr（x86-64）、managed、static 或 hostcall"
            ),
        };
        let iterations = args
            .next()
            .ok_or_else(|| anyhow!("缺少调用次数"))?
            .parse()?;
        if iterations <= 0 || args.next().is_some() {
            bail!("--boundary 需要一个正的 32 位调用次数");
        }
        Ok(Self { phase, iterations })
    }

    pub(crate) fn run_native(&self) -> bool {
        match self.phase {
            Phase::Loop => {
                let start = Instant::now();
                for _ in 0..self.iterations {
                    black_box(());
                }
                self.report(start.elapsed());
            }
            Phase::Native => self.run_tick(native_tick),
            #[cfg(target_arch = "x86_64")]
            Phase::NativeEndbr => self.run_tick(native_endbr_tick),
            _ => return false,
        }
        true
    }

    pub(crate) fn run_managed(&self, host: &Host, registered_static: usize) -> Result<()> {
        match self.phase {
            Phase::Managed | Phase::Static => {
                let address = if matches!(self.phase, Phase::Managed) {
                    host.bootstrap("BoundaryTick")? as usize
                } else {
                    registered_static
                };
                // SAFETY: 两个入口都使用 ScriptFn 的 ABI，宿主在整个调用期间存活。
                self.run_tick(unsafe { std::mem::transmute::<usize, ScriptFn>(address) });
            }
            Phase::Hostcall => {
                // SAFETY: HostCallBench 的声明是 C ABI (int) -> long。
                let call: unsafe extern "C" fn(i32) -> i64 =
                    unsafe { std::mem::transmute(host.bootstrap("HostCallBench")?) };
                unsafe { call(100_000) };
                let start = Instant::now();
                let checksum = unsafe { call(self.iterations) };
                let elapsed = start.elapsed();
                let n = i64::from(self.iterations);
                if checksum != n * (n + 1) / 2 {
                    bail!("反向调用校验和不符：{checksum}");
                }
                self.report(elapsed);
            }
            _ => unreachable!("原生测量不启动 CoreCLR"),
        }
        Ok(())
    }

    #[inline(never)]
    fn run_tick(&self, entry: ScriptFn) {
        let entry = black_box(entry);
        // SAFETY: 内部调用者提供存活的 C ABI Tick 入口。
        let call = || unsafe { entry(1, 0.016) };
        for _ in 0..100_000 {
            call();
        }
        let start = Instant::now();
        for _ in 0..self.iterations {
            call();
        }
        self.report(start.elapsed());
    }

    fn report(&self, elapsed: std::time::Duration) {
        println!(
            "boundary_ns={:.6}",
            elapsed.as_secs_f64() * 1e9 / f64::from(self.iterations)
        );
    }
}

#[cfg(not(target_arch = "x86_64"))]
#[inline(never)]
extern "C" fn native_tick(_: i32, _: f32) {
    black_box(());
}

#[cfg(target_arch = "x86_64")]
#[unsafe(naked)]
extern "C" fn native_tick(_: i32, _: f32) {
    std::arch::naked_asm!("ret");
}

#[cfg(target_arch = "x86_64")]
#[unsafe(naked)]
extern "C" fn native_endbr_tick(_: i32, _: f32) {
    // IBT 检查间接入口处的第一条指令。
    std::arch::naked_asm!("endbr64", "ret");
}
