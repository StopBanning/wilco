//! When Wilco's own program ends without being asked to, someone who can't use their hands can't start it again. So the
//! app does: at once, then a little later each time it ends soon, and in the state it was in. The same rules as `Runner`
//! in menubar.swift. (What the program had started ends with its job object.)

use std::time::Duration;

const WAITS: [u64; 5] = [1, 5, 15, 60, 300];
/// It ran this long: earlier ends no longer count.
const SETTLED: Duration = Duration::from_secs(120);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Next {
    pub wait: Duration,
    /// hear.py's VD_CAME_BACK: "listening", "quiet" (the same, but it ended soon more than twice: no more words about it
    /// yet), "asleep" or "paused" (the microphone was turned off, and stays off).
    pub back: &'static str,
    /// The fourth time in a row: the person is told that it keeps ending, this once (not when it was asleep or off).
    pub say_so: bool,
}

#[derive(Debug)]
pub struct Again {
    soon: usize,
    was: &'static str,
}

impl Default for Again {
    fn default() -> Self {
        Again { soon: 0, was: "listening" }
    }
}

impl Again {
    /// A person started it: a clean slate.
    pub fn by_hand(&mut self) {
        *self = Again::default();
    }

    /// It ended by itself after `ran`, with this status in the menu.
    pub fn next(&mut self, ran: Duration, status: &str) -> Next {
        self.soon = if ran < SETTLED { self.soon + 1 } else { 1 };
        let s = status.to_lowercase();
        if s.starts_with("asleep") {
            self.was = "asleep";
        } else if s == "not listening" {
            self.was = "paused";
        } else if !s.starts_with("starting") {
            self.was = "listening"; // had it not got that far, it is still what it was before
        }
        Next {
            wait: Duration::from_secs(WAITS[self.soon.min(WAITS.len()) - 1]),
            back: if self.was == "listening" && self.soon > 2 { "quiet" } else { self.was },
            say_so: self.soon == 4 && self.was == "listening",
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const SOON: Duration = Duration::from_secs(3);
    const LONG: Duration = Duration::from_secs(3600);

    #[test]
    fn it_starts_again_as_it_was() {
        assert_eq!(Again::default().next(LONG, "Listening").back, "listening");
        assert_eq!(Again::default().next(LONG, "Opening Notes").back, "listening");
        assert_eq!(Again::default().next(LONG, "Asleep: say \u{201C}Hey Wilco\u{201D}").back, "asleep");
        assert_eq!(Again::default().next(LONG, "Not listening").back, "paused");
        // nobody turned that one off
        assert_eq!(Again::default().next(LONG, "Not listening: no microphone").back, "listening");
    }

    #[test]
    fn it_stays_asleep_or_off_when_it_ends_again_while_it_starts() {
        for (status, back) in [("Asleep", "asleep"), ("Not listening", "paused")] {
            let mut a = Again::default();
            a.next(LONG, status);
            for _ in 0..5 {
                let next = a.next(SOON, "Starting\u{2026}");
                assert_eq!((next.back, next.say_so), (back, false));
            }
        }
    }

    #[test]
    fn it_tries_later_each_time_and_says_so_once() {
        let mut a = Again::default();
        let all: Vec<Next> = (0..7).map(|_| a.next(SOON, "Listening")).collect();
        assert_eq!(all.iter().map(|n| n.wait.as_secs()).collect::<Vec<_>>(), [1, 5, 15, 60, 300, 300, 300]);
        assert_eq!(all.iter().map(|n| n.back).collect::<Vec<_>>(), ["listening", "listening", "quiet", "quiet", "quiet", "quiet", "quiet"]);
        assert_eq!(all.iter().map(|n| n.say_so).collect::<Vec<_>>(), [false, false, false, true, false, false, false]);
    }

    #[test]
    fn a_long_run_or_a_person_starts_the_count_anew() {
        let mut a = Again::default();
        for _ in 0..3 {
            a.next(SOON, "Listening");
        }
        assert_eq!(a.next(LONG, "Listening"), Next { wait: Duration::from_secs(1), back: "listening", say_so: false });
        for _ in 0..3 {
            a.next(SOON, "Asleep");
        }
        a.by_hand();
        assert_eq!(a.next(SOON, "Starting\u{2026}"), Next { wait: Duration::from_secs(1), back: "listening", say_so: false });
    }
}
