//! The key that stops Wilco, as on the Mac (vd.swift's StopKey): Esc, or the one chosen in the settings. Windows itself
//! tells this program when that one key goes down and tells it about no other key, and only from "on" to "off", which
//! hear.py says while there is something to stop. The rest of the time the key is the front app's.
//!
//! One thing is different from the Mac. There the keys that Wilco presses go straight to an app. Here they go through the
//! same door as the person's (SendInput), so an Esc of Wilco's own would stop Wilco. So the screen tool says it before it
//! presses that key, and the key is let go of for a moment.
//!
//! This is the rule alone, without Windows, so its tests run anywhere. win/stopkey.rs does what it says.

use std::time::{Duration, Instant};

/// Held down, the key is kept until it is up again, for this long at the most: a key that is held repeats, and the app in
/// front would get the rest of it (an Esc that closes something).
pub const HELD: Duration = Duration::from_secs(3);
/// How long it is let go of when Wilco presses it itself.
pub const OWN: Duration = Duration::from_millis(300);

#[derive(Default)]
pub struct StopKey {
    wanted: bool,
    down: Option<Instant>,
    own: Option<Instant>,
}

impl StopKey {
    /// hear.py's "on" and "off".
    pub fn want(&mut self, on: bool) {
        self.wanted = on;
    }

    /// Windows says that it went down.
    pub fn pressed(&mut self, now: Instant) {
        self.down = Some(now + HELD);
    }

    /// Whether it is still down, looked up every so often while `waits`.
    pub fn looked(&mut self, down: bool) {
        if !down {
            self.down = None;
        }
    }

    /// Wilco is about to press it itself.
    pub fn own_press(&mut self, now: Instant) {
        self.own = Some(now + OWN);
    }

    /// Whether the key should be this program's now, and not the front app's.
    pub fn ours(&self, now: Instant) -> bool {
        !until(self.own, now) && (self.wanted || until(self.down, now))
    }

    /// Whether that can change without anybody saying so: then look again soon.
    pub fn waits(&self, now: Instant) -> bool {
        until(self.own, now) || until(self.down, now)
    }
}

fn until(end: Option<Instant>, now: Instant) -> bool {
    end.is_some_and(|t| now < t)
}

#[cfg(test)]
mod tests {
    use super::*;

    const MS: Duration = Duration::from_millis(1);

    fn on(now: Instant) -> StopKey {
        let mut k = StopKey::default();
        k.want(true);
        assert!(k.ours(now), "with something to stop, the key is Wilco's");
        k
    }

    #[test]
    fn it_is_the_front_apps_until_there_is_something_to_stop() {
        let now = Instant::now();
        let mut k = StopKey::default();
        assert!(!k.ours(now) && !k.waits(now));
        k.want(true);
        assert!(k.ours(now) && !k.waits(now), "nothing to look up while it waits for the press");
        k.want(false);
        assert!(!k.ours(now) && !k.waits(now));
    }

    #[test]
    fn a_key_that_is_held_down_is_kept_until_it_is_up() {
        let now = Instant::now();
        let mut k = on(now);
        k.pressed(now);
        k.want(false); // it stopped
        k.looked(true);
        assert!(k.ours(now + 900 * MS), "still down: what it repeats is not for the app in front");
        assert!(k.waits(now + 900 * MS));
        k.looked(false);
        assert!(!k.ours(now + 930 * MS), "up again: the front app's");
        assert!(!k.waits(now + 930 * MS));
    }

    #[test]
    fn a_key_that_never_comes_up_is_given_back_after_three_seconds() {
        let now = Instant::now();
        let mut k = on(now);
        k.pressed(now);
        k.want(false);
        k.looked(true);
        assert!(k.ours(now + 2999 * MS));
        assert!(!k.ours(now + HELD));
        assert!(!k.waits(now + HELD));
    }

    #[test]
    fn it_stays_wilcos_after_a_press_while_there_is_more_to_stop() {
        let now = Instant::now();
        let mut k = on(now);
        k.pressed(now);
        k.looked(false);
        assert!(k.ours(now + 60 * MS));
        assert!(!k.waits(now + 60 * MS));
    }

    #[test]
    fn wilcos_own_press_goes_to_the_app_and_the_key_comes_back() {
        let now = Instant::now();
        let mut k = on(now);
        k.own_press(now);
        assert!(!k.ours(now), "at once, before the press");
        assert!(!k.ours(now + 299 * MS));
        assert!(k.waits(now + 299 * MS), "somebody has to take it back");
        assert!(k.ours(now + OWN), "and then it stops Wilco again");
        assert!(!k.waits(now + OWN));
    }

    #[test]
    fn wilcos_own_press_wins_over_a_key_that_is_held() {
        let now = Instant::now();
        let mut k = on(now);
        k.pressed(now);
        k.own_press(now + 100 * MS);
        assert!(!k.ours(now + 100 * MS));
        k.want(false);
        k.looked(false);
        assert!(!k.ours(now + 500 * MS), "and with nothing left to stop it stays the app's");
    }

    #[test]
    fn a_second_own_press_starts_the_moment_again() {
        let now = Instant::now();
        let mut k = on(now);
        k.own_press(now);
        k.own_press(now + 200 * MS);
        assert!(!k.ours(now + 450 * MS));
        assert!(k.ours(now + 500 * MS));
    }
}
