//! One Wilco at a time: two would answer the same voice. The one that is open holds a lock until it ends, however it
//! ends. A second one asks it to show itself, and ends. Quit and opened again in the same moment is not a second one:
//! then the new one waits for the old one to be gone.

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Other {
    /// No other Wilco has a window.
    None,
    /// One is open, and shows itself now.
    ShowsItself,
    /// One is open and says nothing: it is just ending, it belongs to an older version, or it can't be asked.
    Silent,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Verdict {
    /// This is the only one.
    GoOn,
    /// The one that is open has been asked to show itself.
    End,
    /// Another one is open and could not be asked: say so, then end.
    SayAndEnd,
}

/// `more`: whether there is time for another try. `free`: whether the lock is ours now (it waits a moment itself).
/// `other`: asks the Wilco that is open, if any.
pub fn verdict(mut more: impl FnMut() -> bool, mut free: impl FnMut() -> bool, mut other: impl FnMut() -> Other) -> Verdict {
    while more() {
        let ours = free();
        match other() {
            Other::ShowsItself => return Verdict::End,
            Other::None if ours => return Verdict::GoOn,
            _ => {}
        }
    }
    Verdict::SayAndEnd
}

#[cfg(test)]
mod tests {
    use super::*;

    /// What `verdict` says when the lock and the other one answer like this, one try after the other.
    fn with(tries: &[(bool, Other)]) -> (Verdict, usize) {
        let (mut f, mut o, mut n) = (tries.iter(), tries.iter(), 0);
        let v = verdict(|| { n += 1; n <= tries.len() }, || f.next().unwrap().0, || o.next().unwrap().1);
        (v, n.min(tries.len()))
    }

    #[test]
    fn the_first_one_opens_at_once() {
        assert_eq!(with(&[(true, Other::None)]), (Verdict::GoOn, 1));
    }

    #[test]
    fn a_second_one_ends_and_the_first_shows_itself() {
        assert_eq!(with(&[(false, Other::ShowsItself), (false, Other::Silent)]), (Verdict::End, 1));
        // Both opened in the same moment: the first has the lock and no window yet.
        assert_eq!(with(&[(false, Other::None), (false, Other::ShowsItself)]), (Verdict::End, 2));
    }

    #[test]
    fn quit_and_opened_again_in_the_same_moment_it_opens() {
        assert_eq!(with(&[(false, Other::Silent), (false, Other::None), (true, Other::None)]), (Verdict::GoOn, 3));
        // An older version holds no lock: its window is what says it is still there.
        assert_eq!(with(&[(true, Other::Silent), (true, Other::Silent), (true, Other::None)]), (Verdict::GoOn, 3));
    }

    #[test]
    fn one_that_never_answers_is_named_to_the_person() {
        assert_eq!(with(&[(true, Other::Silent); 5]), (Verdict::SayAndEnd, 5));
        assert_eq!(with(&[(false, Other::None); 5]), (Verdict::SayAndEnd, 5));
    }
}
