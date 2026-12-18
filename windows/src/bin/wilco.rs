//! Wilco's tray app for Windows: the notification-area icon with the same menu and settings as the Mac's menu bar.
#![cfg_attr(windows, windows_subsystem = "windows")]
fn main() {
    #[cfg(windows)]
    std::process::exit(wilco::win::tray::main());
    #[cfg(not(windows))]
    {
        eprintln!("the tray app runs on Windows only");
        std::process::exit(2);
    }
}
