//! Wilco for Windows. The parts that are not Windows-only (the pause rule, WAV files, the safety rules, the
//! confirm-file protocol, the MCP server and the screen session) are plain Rust with tests that run anywhere;
//! `win` holds the Windows code (WASAPI, UI Automation, the pill, the tray).

pub mod again;
pub mod alone;
pub mod cutter;
pub mod ears;
pub mod gates;
pub mod mcp;
pub mod notify;
pub mod opening;
pub mod pill;
pub mod python;
pub mod session;
pub mod signals;
pub mod stopkey;
pub mod wav;
pub mod words;

#[cfg(windows)]
pub mod win;

/// The value after `name` in the command line, as vd.swift's opt().
pub fn opt(args: &[String], name: &str) -> Option<String> {
    let i = args.iter().position(|a| a == name)?;
    args.get(i + 1).cloned()
}
