//! `vd` on Windows: vd.swift's command line, command for command.
//!
//!   vd apps                                   running apps with windows: pid, program, name (tab-separated)
//!   vd look --app A [--out f.jpg]             the window's elements, and its picture
//!   vd do --app A [--pid P=Name] [--to Name] [--log f] [--no-look] --steps '[...]'
//!   vd mcp --app A [--app B] [--pid P=Name] [--any] [--log f.jsonl] [--do-text-only]
//!   vd show --id X [--state s] [--status w] [--answer w] [--json j] [--quit] | --hook (a Claude Code hook on stdin)
//!   vd overlay --id X [--parent PID]          the pill
//!   vd stopkey [--key esc]                    the key that stops it: "on" and "off" come in, "pressed" goes out
//!   vd focused --app A                        what has the app's keyboard, as the gates see it (JSON; for tests)
//!   vd say [-v Voice] [-r words-per-minute] [--list] [--] text      speaks with Windows' own voices (SAPI)
//!   vd python                                 the Python that hear.py runs on (for talk.ps1)

use super::{apps, overlay, uia::Uia};
use crate::session::{Session, Shared};
use crate::signals::Signals;
use crate::words::{clip, plain};
use crate::{mcp, notify, opt};
use serde_json::{json, Value};
use std::io::Read;
use windows::core::{BSTR, PCWSTR, PWSTR};
use windows::Win32::Media::Speech::*;
use windows::Win32::System::Com::{CoCreateInstance, CoInitializeEx, CoTaskMemFree, CLSCTX_ALL, COINIT_MULTITHREADED};

fn args() -> Vec<String> {
    std::env::args().collect()
}

/// --app, --pid P=Name, as vd.swift's sharedArgs().
fn shared_args(args: &[String], b: &mut Uia) -> Vec<Shared> {
    use crate::session::Backend;
    let any = args.iter().any(|a| a == "--any");
    let mut out = vec![];
    let mut i = 1;
    while i + 1 < args.len() {
        if args[i] == "--app" {
            let r = b.running(&args[i + 1]);
            out.push(Shared { name: r.as_ref().map(|a| a.name.clone()).unwrap_or_else(|| args[i + 1].clone()), pid: r.map(|a| a.pid), by_pid: false });
        }
        if args[i] == "--pid" {
            let mut parts = args[i + 1].splitn(2, '=');
            if let Some(p) = parts.next().and_then(|p| p.parse::<u32>().ok()) {
                let name = parts.next().map(String::from).or_else(|| apps::main_window(p).map(|w| w.name)).unwrap_or_else(|| format!("pid {p}"));
                out.push(Shared { name, pid: Some(p), by_pid: true });
            }
        }
        i += 1;
    }
    if out.is_empty() && !any {
        eprintln!("need --app \"Name\", --pid P or --any");
        std::process::exit(2);
    }
    out
}

fn session(args: &[String], log: Option<String>) -> Session<Uia> {
    let mut b = match Uia::new() {
        Ok(b) => b,
        Err(e) => {
            eprintln!("UI Automation is not available: {e}");
            std::process::exit(3);
        }
    };
    let shared = shared_args(args, &mut b);
    let any = args.iter().any(|a| a == "--any");
    let mut sig = Signals::from_env(None);
    apps::asker_gone(); // takes hold of the program that asked, while it runs
    sig.asker_gone = Some(apps::asker_gone);
    Session::new(b, shared, any, sig, log)
}

pub fn main() -> i32 {
    apps::dpi_aware();
    unsafe {
        let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
    }
    let args = args();
    let cmd = args.get(1).cloned().unwrap_or_default();
    match cmd.as_str() {
        "overlay" => {
            let id = opt(&args, "--id").unwrap_or_default();
            let parent = opt(&args, "--parent").and_then(|p| p.parse().ok());
            overlay::run(&id, parent)
        }
        "stopkey" => super::stopkey::run(&opt(&args, "--key").unwrap_or_else(|| "esc".into())),
        "show" => show(&args),
        "apps" => {
            for w in apps::app_windows() {
                println!("{}\t{}\t{}", w.pid, w.exe, w.name);
            }
            0
        }
        "look" => {
            let mut s = session(&args, None);
            let Some((text, jpeg)) = s.look() else {
                println!("no window");
                return 1;
            };
            println!("{text}");
            if let (Some(out), Some(j)) = (opt(&args, "--out"), jpeg) {
                if std::fs::write(&out, &j).is_ok() {
                    println!("picture: {out} ({} bytes)", j.len());
                }
            }
            0
        }
        "do" => {
            let mut s = session(&args, opt(&args, "--log"));
            let steps: Vec<Value> = match opt(&args, "--steps").and_then(|r| serde_json::from_str::<Value>(&r).ok()) {
                Some(Value::Array(a)) if !a.is_empty() => a,
                _ => {
                    println!("no steps");
                    return 2;
                }
            };
            if let Some(to) = opt(&args, "--to") {
                if to.to_lowercase() != s.app_name().to_lowercase() {
                    if let Some(why) = s.use_app(&to) {
                        println!("{why} Nothing was done.");
                        return 1;
                    }
                }
            }
            let (report, good) = s.run(&steps);
            println!("{report}");
            if !args.iter().any(|a| a == "--no-look") {
                if let Some((text, _)) = s.look() {
                    println!("{text}");
                }
            }
            if good { 0 } else { 1 }
        }
        "mcp" => {
            let mut s = session(&args, opt(&args, "--log"));
            mcp::serve(&mut s, args.iter().any(|a| a == "--do-text-only"));
            0
        }
        "focused" => {
            // For tests and bug reports: what UI Automation says has this app's keyboard, as the gates see it.
            use crate::session::Backend;
            let mut s = session(&args, None);
            let pid = s.pid();
            match s.b.focused(pid) {
                Some(f) => {
                    println!("{}", json!({"label": f.label, "text_box": f.text_box, "search_kind": f.search_kind, "password": f.password,
                                          "in_web_page": f.in_web_page, "multi_line": f.multi_line, "form_field": f.form_field, "kind": f.kind, "id": f.id,
                                          "document": f.document,
                                          "return_question": crate::gates::key_question("return", &f)}));
                    0
                }
                None => {
                    println!("{}", json!({"unreadable": true}));
                    1
                }
            }
        }
        "say" => say(&args),
        "python" => match crate::python::find() {
            Some(p) => {
                println!("{}", p.path.display());
                0
            }
            None => {
                eprintln!("Wilco's listening runs on Python 3.9 or newer, and there is none on this PC that starts. Get it from https://www.python.org/downloads/windows/");
                1
            }
        },
        _ => {
            println!("usage: vd apps | look --app A [--out f.jpg] | do --app A --steps '[...]' | mcp --app A [--app B] [--pid P=Name] [--any] [--log f.jsonl] | show --id X ... | overlay --id X | say [-v Voice] [-r WPM] text");
            2
        }
    }
}

/// vd show: tells the pill something. With --hook, turns a Claude Code hook's JSON into what the pill shows.
fn show(args: &[String]) -> i32 {
    let id = opt(args, "--id").unwrap_or_default();
    let sig = Signals::from_env(Some(&id));
    let mut d = serde_json::Map::new();
    if args.iter().any(|a| a == "--hook") {
        let mut raw = String::new();
        let _ = std::io::stdin().read_to_string(&mut raw);
        let m: Value = serde_json::from_str(&raw).unwrap_or(json!({}));
        match m["hook_event_name"].as_str().unwrap_or("") {
            "UserPromptSubmit" => {
                // The request in its own words, without the notes in brackets that ride in front of it (instant commands
                // already done, a new start of Claude's program).
                let mut said = m["prompt"].as_str().unwrap_or("Working").to_string();
                while let Some(i) = said.find(".)\n").filter(|_| said.starts_with('(')) {
                    said = said[i + 3..].to_string();
                }
                sig.clear_stop();
                d.insert("state".into(), json!("busy"));
                d.insert("status".into(), json!(clip(&said, 44)));
                d.insert("answer".into(), json!(""));
                d.insert("reset".into(), json!(true));
            }
            "Stop" => {
                let said = plain(m["last_assistant_message"].as_str().unwrap_or(""));
                let answer = if ["-", "…", "..."].contains(&said.as_str()) { String::new() } else { said };
                d.insert("state".into(), json!("ready"));
                d.insert("status".into(), json!("Ready"));
                d.insert("answer".into(), json!(answer));
            }
            "SessionEnd" => {
                d.insert("quit".into(), json!(true));
            }
            _ => {}
        }
    } else {
        for k in ["state", "status", "answer"] {
            if let Some(v) = opt(args, &format!("--{k}")) {
                d.insert(k.into(), json!(v));
            }
        }
        if args.iter().any(|a| a == "--quit") {
            d.insert("quit".into(), json!(true));
        }
        if let Some(Value::Object(o)) = opt(args, "--json").and_then(|j| serde_json::from_str::<Value>(&j).ok()) {
            d.extend(o);
        }
    }
    if !d.is_empty() {
        notify::send_value(&id, &Value::Object(d));
    }
    0
}

/// The installed voices: (name, token).
pub fn voices() -> Vec<(String, ISpObjectToken)> {
    let mut out = vec![];
    unsafe {
        let Ok(cat) = CoCreateInstance::<_, ISpObjectTokenCategory>(&SpObjectTokenCategory, None, CLSCTX_ALL) else { return out };
        if cat.SetId(SPCAT_VOICES, false).is_err() {
            return out;
        }
        let Ok(list) = cat.EnumTokens(PCWSTR::null(), PCWSTR::null()) else { return out };
        loop {
            let mut tok: Option<ISpObjectToken> = None;
            let mut got = 0u32;
            if list.Next(1, &mut tok, Some(&mut got)).is_err() || got == 0 {
                break;
            }
            let Some(t) = tok else { break };
            // The default value of a voice token is its display name ("Microsoft Zira Desktop - English (United States)").
            if let Ok(p) = t.GetStringValue(PCWSTR::null()) {
                let name = pwstr(p);
                out.push((name, t));
            }
        }
    }
    out
}

fn pwstr(p: PWSTR) -> String {
    unsafe {
        let s = p.to_string().unwrap_or_default();
        CoTaskMemFree(Some(p.0 as *const _));
        s
    }
}

/// vd say: macOS's `say` flags, on SAPI. -r is words per minute like say's; SAPI's rate runs -10..10 around about
/// 180 words a minute, a step being roughly 10 % faster or slower.
fn say(args: &[String]) -> i32 {
    if args.iter().any(|a| a == "--list" || a == "?") {
        for (name, _) in voices() {
            println!("{name}");
        }
        return 0;
    }
    let voice = opt(args, "-v");
    let rate = opt(args, "-r").and_then(|r| r.parse::<f64>().ok());
    let text = match args.iter().position(|a| a == "--") {
        Some(i) => args[i + 1..].join(" "),
        None => {
            let mut rest = vec![];
            let mut i = 2;
            while i < args.len() {
                if args[i] == "-v" || args[i] == "-r" {
                    i += 2;
                    continue;
                }
                rest.push(args[i].clone());
                i += 1;
            }
            rest.join(" ")
        }
    };
    if text.trim().is_empty() {
        return 0;
    }
    unsafe {
        let Ok(sp) = CoCreateInstance::<_, ISpVoice>(&SpVoice, None, CLSCTX_ALL) else {
            eprintln!("no speech on this PC");
            return 1;
        };
        if let Some(v) = voice.filter(|v| !v.is_empty()) {
            let want = v.to_lowercase();
            if let Some((_, t)) = voices().into_iter().find(|(n, _)| n.to_lowercase().contains(&want)) {
                let _ = sp.SetVoice(&t);
            }
        }
        if let Some(wpm) = rate {
            let steps = ((wpm / 180.0).ln() / 1.1f64.ln()).round().clamp(-10.0, 10.0) as i32;
            let _ = sp.SetRate(steps);
        }
        let w = BSTR::from(text.as_str());
        if sp.Speak(PCWSTR(w.as_ptr()), (SPF_DEFAULT.0 | SPF_IS_NOT_XML.0) as u32, None).is_err() {
            return 1;
        }
    }
    0
}
