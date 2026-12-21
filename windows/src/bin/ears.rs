//! ears for Windows: see src/ears.rs. The microphone is WASAPI (src/win/mic.rs); --feed works anywhere.
fn main() {
    let args: Vec<String> = std::env::args().collect();
    let out = wilco::opt(&args, "--out").map(std::path::PathBuf::from).unwrap_or_else(std::env::temp_dir);
    if let Some(feed) = wilco::opt(&args, "--feed") {
        std::process::exit(wilco::ears::run_feed(&feed, &args, &out));
    }
    #[cfg(windows)]
    std::process::exit(wilco::win::mic::run_live(&args, &out));
    #[cfg(not(windows))]
    {
        wilco::ears::say(serde_json::json!({"event": "error", "message": "this ears listens to a microphone on Windows only; use --feed file.wav here"}));
        std::process::exit(4);
    }
}
