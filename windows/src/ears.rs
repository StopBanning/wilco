//! ears: listen, and cut what is said into pieces at the pauses (ears.swift's protocol, line for line).
//!   ears [--pause 800] [--early 0] [--out DIR]                the default microphone, until stdin closes or "quit"
//!   ears --feed file.wav [--pace] [--pause 800] [--out DIR]   a recording instead (for tests); --pace plays it in real time
//! One JSON line per event: ready, speech, early, segment, short, muted, listening, end, error.
//! stdin takes "mute", "unmute" and "quit". While muted nothing is kept, not even the sound level.
//! Each piece is a 16 kHz mono WAV in --out; whoever reads it deletes it. Nothing else is written anywhere.

use crate::cutter::{Cutter, Event, Framer, Rules, RATE};
use serde_json::{json, Value};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

pub fn say(v: Value) {
    let mut o = std::io::stdout().lock();
    let _ = writeln!(o, "{v}");
    let _ = o.flush();
}

pub fn now() -> f64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs_f64()).unwrap_or(0.0)
}

pub fn rules_from(args: &[String]) -> Rules {
    let num = |name: &str, d: usize| crate::opt(args, name).and_then(|v| v.parse().ok()).unwrap_or(d);
    Rules {
        pause_ms: num("--pause", 800),
        early_ms: num("--early", 0),
        min_level: std::env::var("VD_MIN_LEVEL").ok().and_then(|v| v.parse().ok()).unwrap_or(0.004),
        ..Rules::default()
    }
}

/// Turns the cutter's events into ears.swift's JSON lines and WAV files.
pub struct Ears {
    pub cutter: Cutter,
    pub framer: Framer,
    out_dir: PathBuf,
    count: usize,
    overlay: String,
}

impl Ears {
    pub fn new(rules: Rules, out_dir: &Path) -> Ears {
        let _ = std::fs::create_dir_all(out_dir);
        Ears { cutter: Cutter::new(rules), framer: Framer::default(), out_dir: out_dir.to_path_buf(), count: 0,
               overlay: std::env::var("VD_OVERLAY").unwrap_or_default() }
    }

    fn path(&self, n: usize, tail: &str) -> PathBuf {
        self.out_dir.join(format!("piece-{}-{n}{tail}.wav", std::process::id()))
    }

    pub fn take(&mut self, samples: &[f32]) {
        self.framer.take(samples, &mut self.cutter);
        self.flush();
    }

    pub fn flush(&mut self) {
        for l in std::mem::take(&mut self.cutter.levels) {
            crate::notify::send(&self.overlay, &format!("{{\"level\":{l}}}"));
        }
        for ev in self.cutter.drain() {
            match ev {
                Event::Speech => say(json!({"event": "speech"})),
                Event::Short { loud_ms } => say(json!({"event": "short", "loudMs": loud_ms})),
                Event::Muted => say(json!({"event": "muted"})),
                Event::Listening => say(json!({"event": "listening"})),
                Event::Early { samples, silence_ms } => {
                    let p = self.path(self.count + 1, "-early");
                    if crate::wav::write(&p, &samples).is_ok() {
                        say(json!({"event": "early", "path": p.to_string_lossy(), "seconds": samples.len() as f64 / RATE as f64,
                                   "silenceMs": silence_ms, "at": now()}));
                    }
                }
                Event::Piece { samples, silence_ms, rest, rest_speech_ms } => {
                    self.count += 1;
                    let p = self.path(self.count, "");
                    let mut ev = json!({"event": "segment", "path": p.to_string_lossy(), "seconds": samples.len() as f64 / RATE as f64,
                                        "silenceMs": silence_ms, "at": now()});
                    if let Some(rest) = rest {
                        ev["early"] = json!(true);
                        ev["restSpeechMs"] = json!(rest_speech_ms);
                        let rp = self.path(self.count, "-rest");
                        if rest_speech_ms >= 200 && crate::wav::write(&rp, &rest).is_ok() {
                            ev["restPath"] = json!(rp.to_string_lossy());
                        }
                    }
                    if crate::wav::write(&p, &samples).is_ok() {
                        say(ev);
                    }
                }
            }
        }
    }

    pub fn close(&mut self) {
        self.cutter.close();
        self.cutter.new_microphone();
        self.flush();
    }
    pub fn set_muted(&mut self, m: bool) {
        self.cutter.set_muted(m);
        self.flush();
    }
}

/// A recording, read in 100 ms chunks (as fast as possible, or in real time with --pace).
pub fn run_feed(feed: &str, args: &[String], out_dir: &Path) -> i32 {
    let rules = rules_from(args);
    let audio = match crate::wav::read(Path::new(feed)) {
        Ok(a) => a,
        Err(_) => {
            say(json!({"event": "error", "message": format!("cannot read {feed}")}));
            return 2;
        }
    };
    let pace = args.iter().any(|a| a == "--pace");
    say(json!({"event": "ready", "source": "file", "pauseMs": rules.pause_ms}));
    let mut e = Ears::new(rules, out_dir);
    let start = std::time::Instant::now();
    for (i, chunk) in audio.chunks(RATE / 10).enumerate() {
        e.take(chunk);
        if pace {
            let due = std::time::Duration::from_millis((i as u64 + 1) * 100);
            if let Some(w) = due.checked_sub(start.elapsed()) {
                std::thread::sleep(w);
            }
        }
    }
    // The end of a recording is silence that never ends: close what is open.
    e.cutter.finish_feed();
    e.flush();
    say(json!({"event": "end"}));
    0
}

/// stdin for live listening: mute / unmute / quit. Ends the process when stdin closes or says quit.
pub fn watch_stdin(ears: Arc<Mutex<Ears>>) {
    std::thread::spawn(move || {
        let mut line = String::new();
        loop {
            line.clear();
            if std::io::stdin().read_line(&mut line).unwrap_or(0) == 0 {
                break;
            }
            match line.trim() {
                "mute" => ears.lock().unwrap().set_muted(true),
                "unmute" => ears.lock().unwrap().set_muted(false),
                "quit" => break,
                _ => {}
            }
        }
        ears.lock().unwrap().close();
        say(json!({"event": "end"}));
        std::process::exit(0);
    });
}
