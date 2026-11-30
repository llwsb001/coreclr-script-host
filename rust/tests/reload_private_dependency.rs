use anyhow::Result;
use script_host::{find_assembly, find_dotnet_root, find_runtimeconfig, Host, ReloadSession};
use std::path::Path;

#[test]
fn reloaded_script_uses_its_private_dependency_on_the_first_tick() -> Result<()> {
    let assembly = find_assembly()?;
    let root = find_dotnet_root()?;
    let config = find_runtimeconfig(&assembly)?;
    let plugin = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures/reload/plugin/bin/Release/net10.0/ReloadFixture.dll");

    // SAFETY: CoreCLR、宿主 DLL 和插件都来自可信的本地构建。
    let host = unsafe { Host::start(&root, &assembly, &config)? };
    let slot = ReloadSession::new(&host)?;
    let old = unsafe { slot.reload(&assembly)? };
    assert_eq!(slot.tick(old, 0.5)?, Some(0.5));

    let current = unsafe { slot.reload(&plugin)? };
    assert_eq!(slot.tick(old, 0.5)?, None);
    assert_eq!(slot.tick(current, 0.5)?, Some(1.0));
    assert!(slot.unload(current)?);
    Ok(())
}
