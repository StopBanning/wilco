//! vd for Windows: the screen tool (look / do / use_app over MCP, on UI Automation), the pill, and `vd say`.
fn main() {
    #[cfg(windows)]
    std::process::exit(wilco::win::vd_main::main());
    #[cfg(not(windows))]
    {
        eprintln!("vd for Windows runs on Windows only; on a Mac, build vd.swift (./build.sh)");
        std::process::exit(2);
    }
}
