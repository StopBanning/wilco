//! "Start listening when Wilco opens": after a restart nobody has to click anything. When something is missing, the setup
//! message shows it as ever, and the app looks again until it is there. The same rules as `Opener` in menubar.swift.

use std::time::Duration;

const EVERY: Duration = Duration::from_secs(5);
const SLOWER: Duration = Duration::from_secs(30);
const SLOW_AFTER: Duration = Duration::from_secs(120);
const SAY_AFTER: Duration = Duration::from_secs(20);

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Next {
    Start,
    /// Something is missing: look again then. `say` is for the voice, once, when it takes long.
    Look { after: Duration, say: Option<String> },
}

#[derive(Debug, Default)]
pub struct Opening {
    said: bool,
}

impl Opening {
    /// Wilco opened `waited` ago, and this is missing, in plain words.
    pub fn next(&mut self, waited: Duration, missing: &[&str]) -> Next {
        if missing.is_empty() {
            return Next::Start;
        }
        let mut say = None;
        if waited >= SAY_AFTER && !self.said {
            self.said = true;
            say = Some(format!("Wilco isn't listening yet. Still to do: {}.", missing.join(", ")));
        }
        Next::Look { after: if waited < SLOW_AFTER { EVERY } else { SLOWER }, say }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn secs(s: u64) -> Duration {
        Duration::from_secs(s)
    }

    #[test]
    fn it_starts_at_once_when_nothing_is_missing() {
        assert_eq!(Opening::default().next(secs(0), &[]), Next::Start);
    }

    #[test]
    fn a_check_that_failed_for_a_moment_is_tried_again_without_a_word() {
        let mut o = Opening::default();
        assert_eq!(o.next(secs(0), &["Microphone"]), Next::Look { after: secs(5), say: None });
        assert_eq!(o.next(secs(5), &["Microphone"]), Next::Look { after: secs(5), say: None });
        assert_eq!(o.next(secs(10), &[]), Next::Start);
    }

    #[test]
    fn missing_for_long_it_says_what_once_and_looks_less_often() {
        let mut o = Opening::default();
        let said = Some("Wilco isn't listening yet. Still to do: Claude Code, Python.".to_string());
        assert_eq!(o.next(secs(20), &["Claude Code", "Python"]), Next::Look { after: secs(5), say: said });
        assert_eq!(o.next(secs(25), &["Claude Code", "Python"]), Next::Look { after: secs(5), say: None });
        assert_eq!(o.next(secs(120), &["Python"]), Next::Look { after: secs(30), say: None });
        assert_eq!(o.next(secs(4000), &[]), Next::Start);
    }
}
