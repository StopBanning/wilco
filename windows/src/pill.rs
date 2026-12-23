//! What the pill shows for a state and its words. The same rules as `mood` and `showStop` in vd.swift, so that both
//! pills say the same thing.

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Dot {
    /// The microphone is on and it hears you.
    Green,
    /// Busy with a request.
    Blue,
    /// Needs you: a question, or something is wrong.
    Orange,
    /// Paused, asleep, or not started: talking does nothing.
    Grey,
}

/// hear.py says "ready" for "Listening", for "Not listening" and for "Asleep": only the words tell them apart.
fn hears(status: &str) -> bool {
    !["Asleep", "Not listening", "Press Enter to listen", "Starting", "Ended"].iter().any(|s| status.starts_with(s))
}

pub fn dot(state: &str, status: &str, asking: bool) -> Dot {
    match state {
        _ if asking => Dot::Orange,
        "warn" | "needs" => Dot::Orange,
        "busy" => Dot::Blue,
        "hearing" => Dot::Green,
        "ready" if hears(status) => Dot::Green,
        _ => Dot::Grey,
    }
}

/// Stop is there while it can do something: it stops a request, or puts the listening to sleep.
pub fn shows_stop(state: &str, status: &str, asking: bool) -> bool {
    asking || ["busy", "warn", "needs", "hearing"].contains(&state) || status == "Listening"
}

#[cfg(test)]
mod tests {
    use super::*;

    const ASLEEP: &str = "Asleep \u{B7} say \u{201C}Wilco, wake up\u{201D}";

    #[test]
    fn green_only_while_it_hears_you() {
        assert_eq!(dot("ready", "Listening", false), Dot::Green);
        assert_eq!(dot("hearing", "Listening", false), Dot::Green);
        assert_eq!(dot("ready", "Ready", false), Dot::Green); // typed requests (talk.ps1)
        for paused in ["Not listening", ASLEEP, "Press Enter to listen", "Starting", "Ended"] {
            assert_eq!(dot("ready", paused, false), Dot::Grey, "{paused}");
        }
        assert_eq!(dot("busy", "Open a new tab", false), Dot::Blue);
        assert_eq!(dot("warn", "Not listening: no microphone", false), Dot::Orange);
        assert_eq!(dot("busy", "Open a new tab", true), Dot::Orange);
    }

    #[test]
    fn stop_is_there_only_when_there_is_something_to_stop() {
        for (state, status) in [("ready", "Listening"), ("busy", "Working"), ("busy", "Hearing you"), ("warn", "Can't reach Claude")] {
            assert!(shows_stop(state, status, false), "{state} {status}");
        }
        for status in ["Not listening", ASLEEP, "Press Enter to listen", "Starting", "Stopped", "Ready", "Ended"] {
            assert!(!shows_stop("ready", status, false), "{status}");
        }
        assert!(shows_stop("ready", "Listening", true));
    }
}
