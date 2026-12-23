//! The stop file and asking the person first: the same files and the same contents as vd.swift, so hear.py answers
//! both unchanged.
//!
//! - Stop: the pill's stop button or a spoken "stop" makes `vd-stop-<id>`; every step checks for it first, and typing and
//!   waiting do in between. The next request takes that file away, so hear.py also touches `vd-stopped-<id>`: what was
//!   begun before the last stop stays stopped.
//! - Asking: vd writes `vd-confirm-<id>` = {"nonce","question","word","hint"} and waits. Only `vd-answer-<id>` holding
//!   "<that nonce> yes" counts as yes (hear.py writes it from what the microphone heard; the pill's Yes and No write it
//!   too). The yes is for that one step; "no", "stop" or no answer in time means it is not done.
//!
//! Where the files live: VD_RUNDIR when set (talk.ps1 sets it, and hear.py reads the same variable, because Python and
//! Win32 pick the temp folder from TEMP and TMP in different orders), else the system temp folder.

use std::path::{Path, PathBuf};
use std::time::{Duration, Instant, SystemTime};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Answer {
    Yes,
    No,
    Timeout,
    Stopped,
    /// hear.py's "moved": the person said a new request while the question waited (vd.swift d98a04b). Not done, and
    /// not a no either.
    MovedOn,
}

impl Answer {
    pub fn as_str(&self) -> &'static str {
        match self {
            Answer::Yes => "yes",
            Answer::No => "no",
            Answer::Timeout => "timeout",
            Answer::Stopped => "stopped",
            Answer::MovedOn => "moved",
        }
    }
}

#[derive(Clone, Debug)]
pub struct Signals {
    pub overlay_id: String,
    pub stop: Option<PathBuf>,
    pub mark: Option<PathBuf>,
    pub confirm: Option<PathBuf>,
    pub answer: Option<PathBuf>,
    /// Asking is on only with a listener to answer (an overlay id) and VD_CONFIRM not "0".
    pub confirm_on: bool,
    pub wait: Duration,
    pub yes_named: bool,
    /// Whether the program that asked (Claude Code) has ended. Wilco then starts another one and asks the person to say
    /// it again, so what is left of the old request is never done, also after the new one removed the stop file.
    pub asker_gone: Option<fn() -> bool>,
}

pub fn run_dir() -> PathBuf {
    match std::env::var("VD_RUNDIR") {
        Ok(d) if !d.is_empty() => PathBuf::from(d),
        _ => std::env::temp_dir(),
    }
}

impl Signals {
    pub fn new(overlay_id: &str, dir: &Path, confirm_env: Option<&str>, wait_s: f64, yes_named: bool) -> Signals {
        let f = |name: &str| if overlay_id.is_empty() { None } else { Some(dir.join(format!("{name}-{overlay_id}"))) };
        Signals {
            overlay_id: overlay_id.to_string(),
            stop: f("vd-stop"),
            mark: f("vd-stopped"),
            confirm: f("vd-confirm"),
            answer: f("vd-answer"),
            confirm_on: !overlay_id.is_empty() && confirm_env != Some("0"),
            wait: Duration::from_secs_f64(wait_s.max(0.0)),
            yes_named,
            asker_gone: None,
        }
    }

    /// From the environment, as vd.swift reads it: VD_OVERLAY (or --id), VD_CONFIRM, VD_CONFIRM_S, VD_YES.
    pub fn from_env(id_flag: Option<&str>) -> Signals {
        let env = |k: &str| std::env::var(k).ok();
        let id = env("VD_OVERLAY").filter(|s| !s.is_empty()).or(id_flag.map(String::from)).unwrap_or_default();
        let wait = env("VD_CONFIRM_S").and_then(|s| s.parse().ok()).unwrap_or(25.0);
        Signals::new(&id, &run_dir(), env("VD_CONFIRM").as_deref(), wait, env("VD_YES").as_deref() == Some("named"))
    }

    pub fn stopped(&self) -> bool {
        self.asker_gone.is_some_and(|gone| gone()) || self.stop.as_ref().map(|p| p.exists()).unwrap_or(false)
    }

    /// Stopped now, or at any time after `began`.
    pub fn stopped_since(&self, began: SystemTime) -> bool {
        self.stopped() || self.mark.as_ref().and_then(|p| std::fs::metadata(p).ok()?.modified().ok()).is_some_and(|at| at > began)
    }

    pub fn clear_stop(&self) {
        if let Some(p) = &self.stop {
            remove(p);
        }
    }

    pub fn press_stop(&self, why: &str) {
        if let Some(p) = &self.stop {
            let _ = std::fs::write(p, why);
        }
    }

    pub fn tell(&self, v: serde_json::Value) {
        crate::notify::send_value(&self.overlay_id, &v);
    }

    pub fn hint(&self, word: &str) -> String {
        if self.yes_named && !word.is_empty() {
            format!("Say \u{201C}yes, {word}\u{201D} or no.")
        } else {
            "Say yes or no.".into()
        }
    }

    /// Asks the person and waits for the answer to this one question.
    pub fn ask(&self, question: &str, at: Option<[f64; 2]>) -> Answer {
        let (Some(confirm), Some(answer)) = (&self.confirm, &self.answer) else { return Answer::No };
        let nonce = nonce();
        let word = crate::gates::risky_word(question);
        let hint = self.hint(&word);
        remove(answer);
        let body = serde_json::json!({"nonce": nonce, "question": question, "word": word, "hint": hint}).to_string();
        if write_atomic(confirm, &body).is_err() {
            return Answer::No;
        }
        if let Some(c) = at {
            self.tell(serde_json::json!({"point": c, "press": false}));
        }
        self.tell(serde_json::json!({"confirm": question, "nonce": nonce, "hint": hint}));
        let (asked, end) = (SystemTime::now(), Instant::now() + self.wait);
        let mut got = Answer::Timeout;
        while Instant::now() < end {
            if self.stopped_since(asked) {
                got = Answer::Stopped;
                break;
            }
            if let Ok(s) = std::fs::read_to_string(answer) {
                let p: Vec<&str> = s.split_whitespace().collect();
                if p.len() == 2 && p[0] == nonce {
                    got = match p[1] {
                        "yes" => Answer::Yes,
                        "moved" => Answer::MovedOn,
                        _ => Answer::No,
                    };
                    break;
                }
            }
            std::thread::sleep(Duration::from_millis(50));
        }
        remove(confirm);
        remove(answer);
        self.tell(serde_json::json!({"confirm": ""}));
        got
    }

    /// The pill's Yes and No: write the answer the way hear.py does.
    pub fn answer(&self, nonce: &str, yes: bool) {
        if let Some(a) = &self.answer {
            let _ = write_atomic(a, &format!("{nonce} {}", if yes { "yes" } else { "no" }));
        }
    }
}

/// Written to a side file and renamed into place, so a reader never sees half of it.
pub fn write_atomic(path: &Path, body: &str) -> std::io::Result<()> {
    let tmp = path.with_extension("tmp");
    std::fs::write(&tmp, body)?;
    std::fs::rename(&tmp, path)
}

/// Removing a file Windows still has open in another process fails for a moment: try a few times.
pub fn remove(path: &Path) {
    for _ in 0..10 {
        match std::fs::remove_file(path) {
            Ok(()) => return,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return,
            Err(_) => std::thread::sleep(Duration::from_millis(20)),
        }
    }
}

/// A fresh nonce: not guessable by anything that can't read our memory, which is all it has to be.
pub fn nonce() -> String {
    use std::collections::hash_map::RandomState;
    use std::hash::{BuildHasher, Hasher};
    let mut parts = vec![];
    for i in 0..2u64 {
        let mut h = RandomState::new().build_hasher();
        h.write_u64(i);
        h.write_u128(std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_nanos()).unwrap_or(0));
        h.write_u32(std::process::id());
        parts.push(h.finish());
    }
    let s = format!("{:016X}{:016X}", parts[0], parts[1]);
    format!("{}-{}-{}-{}-{}", &s[0..8], &s[8..12], &s[12..16], &s[16..20], &s[20..32])
}

#[cfg(test)]
mod tests {
    use super::*;

    pub fn temp(tag: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("wilco-test-{tag}-{}", std::process::id()));
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    /// Answers the next question the way hear.py does, from another thread.
    pub fn answer_next(s: &Signals, yes: bool) -> std::thread::JoinHandle<String> {
        let (c, a) = (s.confirm.clone().unwrap(), s.answer.clone().unwrap());
        std::thread::spawn(move || {
            for _ in 0..200 {
                if let Ok(body) = std::fs::read_to_string(&c) {
                    let v: serde_json::Value = serde_json::from_str(&body).unwrap();
                    let n = v["nonce"].as_str().unwrap().to_string();
                    write_atomic(&a, &format!("{n} {}", if yes { "yes" } else { "no" })).unwrap();
                    return v["question"].as_str().unwrap().to_string();
                }
                std::thread::sleep(Duration::from_millis(10));
            }
            String::new()
        })
    }

    #[test]
    fn yes_with_the_right_nonce_only() {
        let d = temp("ask");
        let s = Signals::new("t1", &d, None, 3.0, false);
        // A stale answer with another nonce is not a yes.
        std::fs::write(s.answer.as_ref().unwrap(), "OLD yes").unwrap();
        let h = answer_next(&s, true);
        assert_eq!(s.ask("Press \u{201C}Delete account\u{201D} in Test?", None), Answer::Yes);
        assert!(h.join().unwrap().contains("Delete account"));
        assert!(!s.confirm.as_ref().unwrap().exists() && !s.answer.as_ref().unwrap().exists());
        let h = answer_next(&s, false);
        assert_eq!(s.ask("Press \u{201C}Send\u{201D} in Test?", None), Answer::No);
        h.join().unwrap();
    }

    #[test]
    fn moved_on_is_not_yes_and_not_no() {
        let d = temp("moved");
        let s = Signals::new("t3", &d, None, 3.0, false);
        let a = s.answer.clone().unwrap();
        let c = s.confirm.clone().unwrap();
        let h = std::thread::spawn(move || loop {
            if let Ok(body) = std::fs::read_to_string(&c) {
                let v: serde_json::Value = serde_json::from_str(&body).unwrap();
                std::fs::write(&a, format!("{} moved", v["nonce"].as_str().unwrap())).unwrap();
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        });
        assert_eq!(s.ask("Press \u{201C}Agree\u{201D} in Test?", None), Answer::MovedOn);
        h.join().unwrap();
    }

    #[test]
    fn silence_is_not_yes_and_stop_wins() {
        let d = temp("silence");
        let s = Signals::new("t2", &d, None, 0.3, false);
        assert_eq!(s.ask("Press \u{201C}Pay\u{201D}?", None), Answer::Timeout);
        s.press_stop("test");
        assert_eq!(s.ask("Press \u{201C}Pay\u{201D}?", None), Answer::Stopped);
        s.clear_stop();
        assert!(!s.stopped());
    }

    #[test]
    fn what_began_before_the_last_stop_stays_stopped() {
        let d = temp("mark");
        let s = Signals::new("t4", &d, None, 0.3, false);
        let before = SystemTime::now();
        std::thread::sleep(Duration::from_millis(30));
        s.press_stop("voice");
        std::fs::write(s.mark.as_ref().unwrap(), "voice").unwrap();
        s.clear_stop(); // the next request
        assert!(!s.stopped() && s.stopped_since(before));
        std::thread::sleep(Duration::from_millis(30));
        assert!(!s.stopped_since(SystemTime::now()));
        assert_eq!(s.ask("Press \u{201C}Pay\u{201D}?", None), Answer::Timeout); // asked after it: not stopped
    }

    #[test]
    fn nothing_more_is_done_for_an_asker_that_has_ended() {
        let d = temp("gone");
        let mut s = Signals::new("t3", &d, None, 5.0, false);
        assert!(!s.stopped());
        s.asker_gone = Some(|| true);
        assert_eq!(s.ask("Press \u{201C}Pay\u{201D}?", None), Answer::Stopped);
        s.press_stop("claude ended");
        s.clear_stop(); // the person said it again, and the new request removes the stop file
        assert!(s.stopped());
    }

    #[test]
    fn no_overlay_means_no_asking() {
        let s = Signals::new("", Path::new("."), None, 1.0, false);
        assert!(!s.confirm_on);
        assert_eq!(s.ask("anything", None), Answer::No);
        let s = Signals::new("x", Path::new("."), Some("0"), 1.0, false);
        assert!(!s.confirm_on);
    }

    #[test]
    fn the_confirm_file_is_what_hear_py_reads() {
        let d = temp("shape");
        let s = Signals::new("t3", &d, None, 2.0, true);
        let c = s.confirm.clone().unwrap();
        let h = std::thread::spawn(move || {
            for _ in 0..200 {
                if let Ok(b) = std::fs::read_to_string(&c) {
                    return b;
                }
                std::thread::sleep(Duration::from_millis(10));
            }
            String::new()
        });
        let _ = s.ask("Press \u{201C}Delete account\u{201D} in Test?", None);
        let v: serde_json::Value = serde_json::from_str(&h.join().unwrap()).unwrap();
        assert_eq!(v["word"], "delete");
        assert_eq!(v["hint"], "Say \u{201C}yes, delete\u{201D} or no.");
        assert_eq!(v["nonce"].as_str().unwrap().len(), 36);
    }
}

#[cfg(test)]
pub use tests::{answer_next, temp};
