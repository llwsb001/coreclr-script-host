use anyhow::Result;
use script_host::{find_assembly, find_dotnet_root, find_runtimeconfig, Host};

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
