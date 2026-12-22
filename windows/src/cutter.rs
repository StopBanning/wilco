//! The pause rule, the same as ears.swift's Cutter: plain sound level against a moving floor. Fed 10 ms frames of
//! 16 kHz mono samples, in order. Nothing here is Windows-only, so it is tested on any machine.

pub const RATE: usize = 16_000;
pub const FRAME: usize = 160; // 10 ms at 16 kHz

#[derive(Clone, Debug)]
pub struct Rules {
    pub pause_ms: usize,       // this much quiet ends a piece
    pub early_ms: usize,       // after this much quiet, hand over what was said so far once per piece; 0 = off
    pub min_level: f32,        // the quietest sound that can be speech (VD_MIN_LEVEL)
    pub start_ms: usize,       // this much sound, within start_window_ms, starts one
    pub start_window_ms: usize,
    pub pre_roll_ms: usize,    // kept from just before the sound started
    pub min_speech_ms: usize,  // as much as starts a piece
    pub max_piece_ms: usize,   // a piece never runs longer than this
}

impl Default for Rules {
    fn default() -> Rules {
        Rules { pause_ms: 800, early_ms: 0, min_level: 0.004, start_ms: 80, start_window_ms: 120, pre_roll_ms: 250,
                min_speech_ms: 80, max_piece_ms: 30_000 }
    }
}

/// What the cutter says, in order.
#[derive(Debug, Clone, PartialEq)]
pub enum Event {
    Speech,
    Short { loud_ms: usize },
    /// A finished piece; `rest` is what came after the early cut, when there was one.
    Piece { samples: Vec<f32>, silence_ms: usize, rest: Option<Vec<f32>>, rest_speech_ms: usize },
    Early { samples: Vec<f32>, silence_ms: usize },
    Muted,
    Listening,
}

pub struct Cutter {
    pub rules: Rules,
    loudness: Loudness,
    floor: f32,
    in_speech: bool,
    quiet_run: usize,
    speech_frames: usize,
    recent: Vec<bool>,
    ring: Vec<f32>,
    piece: Vec<f32>,
    pub muted: bool,
    early_at: Option<usize>,
    speech_at_early: usize,
    level_frames: usize,
    pub events: Vec<Event>,
    /// Every third frame's level, for the pill's waveform (about 30 a second).
    pub levels: Vec<f32>,
}

/// How loud 10 ms of sound are, without a constant that the microphone adds.
///
/// A webcam's turned out to add one (22 Dec, a Logitech C270: 0.0078 on every sample, in a room whose own sound was
/// 0.0016). That is no sound at all, but it counted as one that never stops, so a voice 12 dB softer than usual was
/// never heard: 0 of 120 requests, where the same room without the constant gave 117. The constant is the average of
/// about the last second. Only the measuring leaves it out; the recording stays as it is. (Taking away everything
/// below 20 Hz did as much, but made every click longer; below 80 Hz cost deep, soft voices 9 of 120.)
/// The same in ears.swift: change both.
#[derive(Default)]
struct Loudness {
    constant: f64,
    n: f64,
}

impl Loudness {
    fn of(&mut self, f: &[f32]) -> f32 {
        let mut sum = 0.0;
        for v in f {
            self.n = (self.n + 1.0).min(RATE as f64);
            self.constant += (*v as f64 - self.constant) / self.n;
            let x = *v as f64 - self.constant;
            sum += x * x;
        }
        (sum / f.len().max(1) as f64).sqrt() as f32
    }
}

impl Cutter {
    pub fn new(rules: Rules) -> Cutter {
        Cutter { rules, loudness: Loudness::default(), floor: 0.003, in_speech: false, quiet_run: 0, speech_frames: 0, recent: vec![],
                 ring: vec![], piece: vec![], muted: false, early_at: None, speech_at_early: 0, level_frames: 0,
                 events: vec![], levels: vec![] }
    }

    /// Takes what the cutter has said since the last call.
    pub fn drain(&mut self) -> Vec<Event> {
        std::mem::take(&mut self.events)
    }

    pub fn feed(&mut self, f: &[f32]) {
        if self.muted {
            return;
        }
        let r = self.rules.clone();
        let rms = self.loudness.of(f);
        self.level_frames += 1;
        if self.level_frames % 3 == 0 {
            self.levels.push(rms);
        }
        // Speech is well above the floor and above an absolute minimum; the floor follows quiet stretches only.
        let loud = rms > (self.floor * 2.8).max(r.min_level);
        if !loud {
            self.floor = self.floor * 0.995 + rms * 0.005;
            self.floor = self.floor.min(0.05).max(0.0008);
        }
        if !self.in_speech {
            self.ring.extend_from_slice(f);
            let keep = RATE * r.pre_roll_ms / 1000;
            if self.ring.len() > keep {
                let extra = self.ring.len() - keep;
                self.ring.drain(..extra);
            }
            self.recent.push(loud);
            if self.recent.len() > r.start_window_ms / 10 {
                self.recent.remove(0);
            }
            let loud_run = self.recent.iter().filter(|x| **x).count(); // a short dip no longer resets it
            if loud && loud_run * 10 >= r.start_ms {
                self.in_speech = true;
                self.piece = std::mem::take(&mut self.ring);
                self.quiet_run = 0;
                self.speech_frames = loud_run;
                self.recent.clear();
                self.events.push(Event::Speech);
            }
            return;
        }
        self.piece.extend_from_slice(f);
        if loud {
            self.quiet_run = 0;
            self.speech_frames += 1;
        } else {
            self.quiet_run += 1;
        }
        if r.early_ms > 0 && r.early_ms < r.pause_ms && self.early_at.is_none() && self.quiet_run * 10 == r.early_ms
            && self.speech_frames * 10 >= r.min_speech_ms
        {
            let keep_tail = RATE * 300 / 1000;
            let trailing = self.quiet_run * FRAME;
            self.early_at = Some(self.piece.len());
            self.speech_at_early = self.speech_frames;
            let cut = self.piece.len() - trailing.saturating_sub(keep_tail);
            self.events.push(Event::Early { samples: self.piece[..cut].to_vec(), silence_ms: self.quiet_run * 10 });
        }
        if self.quiet_run * 10 >= r.pause_ms || self.piece.len() >= RATE * r.max_piece_ms / 1000 {
            self.close();
        }
    }

    pub fn close(&mut self) {
        if !self.in_speech {
            return;
        }
        self.in_speech = false;
        self.recent.clear();
        // Keep a little of the quiet at the end; the speech model likes a clean stop.
        let keep_tail = RATE * 300 / 1000;
        let trailing = self.quiet_run * FRAME;
        if trailing > keep_tail {
            let n = self.piece.len().saturating_sub(trailing - keep_tail);
            self.piece.truncate(n);
        }
        let (mut rest, mut rest_speech) = (None, 0);
        if let Some(at) = self.early_at {
            rest_speech = (self.speech_frames.saturating_sub(self.speech_at_early)) * 10;
            rest = Some(if at < self.piece.len() { self.piece[at..].to_vec() } else { vec![] });
        }
        if self.speech_frames * 10 >= self.rules.min_speech_ms {
            self.events.push(Event::Piece { samples: std::mem::take(&mut self.piece), silence_ms: self.quiet_run * 10, rest,
                                            rest_speech_ms: rest_speech });
        } else {
            self.events.push(Event::Short { loud_ms: self.speech_frames * 10 });
        }
        self.piece.clear();
        self.speech_frames = 0;
        self.quiet_run = 0;
        self.early_at = None;
        self.speech_at_early = 0;
    }

    pub fn set_muted(&mut self, m: bool) {
        if m {
            self.close();
            self.ring.clear();
            self.recent.clear();
        }
        self.muted = m;
        self.events.push(if m { Event::Muted } else { Event::Listening });
    }

    /// Another microphone adds another constant, or none.
    pub fn new_microphone(&mut self) {
        self.loudness = Loudness::default();
    }

    /// The end of a recording is silence that never ends: close what is open.
    pub fn finish_feed(&mut self) {
        let quiet = [self.loudness.constant as f32; FRAME];
        for _ in 0..(self.rules.pause_ms / 10 + 1) {
            self.feed(&quiet);
        }
    }
}

/// Hands any length of 16 kHz samples to the cutter in 10 ms frames, carrying the remainder.
#[derive(Default)]
pub struct Framer {
    carry: Vec<f32>,
}

impl Framer {
    pub fn take(&mut self, samples: &[f32], cutter: &mut Cutter) {
        self.carry.extend_from_slice(samples);
        let mut i = 0;
        while i + FRAME <= self.carry.len() {
            cutter.feed(&self.carry[i..i + FRAME]);
            i += FRAME;
        }
        self.carry.drain(..i);
    }
    pub fn reset(&mut self) {
        self.carry.clear();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tone(ms: usize, amp: f32) -> Vec<f32> {
        (0..RATE * ms / 1000).map(|i| amp * ((i as f32) * 0.07).sin()).collect()
    }

    fn run(rules: Rules, audio: &[f32]) -> Vec<Event> {
        let mut c = Cutter::new(rules);
        let mut f = Framer::default();
        f.take(audio, &mut c);
        c.finish_feed();
        c.drain()
    }

    #[test]
    fn one_sentence_is_one_piece() {
        let mut a = tone(500, 0.0);
        a.extend(tone(1200, 0.2));
        a.extend(tone(1500, 0.0));
        let ev = run(Rules::default(), &a);
        assert_eq!(ev[0], Event::Speech);
        assert!(matches!(&ev[1], Event::Piece { silence_ms: 800, rest: None, .. }), "{:?}", &ev[1..].iter().map(|e| format!("{e:?}").chars().take(40).collect::<String>()).collect::<Vec<_>>());
        assert_eq!(ev.len(), 2);
    }

    #[test]
    fn a_short_pause_does_not_cut() {
        let mut a = tone(300, 0.0);
        a.extend(tone(600, 0.2));
        a.extend(tone(400, 0.0)); // under 800 ms
        a.extend(tone(600, 0.2));
        a.extend(tone(1200, 0.0));
        let ev = run(Rules::default(), &a);
        assert_eq!(ev.iter().filter(|e| matches!(e, Event::Piece { .. })).count(), 1);
    }

    #[test]
    fn early_cut_then_rest() {
        let mut a = tone(300, 0.0);
        a.extend(tone(600, 0.2));
        a.extend(tone(500, 0.0)); // past 400 ms early, under 800 ms pause
        a.extend(tone(600, 0.2));
        a.extend(tone(1200, 0.0));
        let ev = run(Rules { early_ms: 400, ..Rules::default() }, &a);
        assert!(matches!(ev[1], Event::Early { silence_ms: 400, .. }));
        match &ev[2] {
            Event::Piece { rest: Some(r), rest_speech_ms, .. } => {
                assert!(!r.is_empty());
                assert!(*rest_speech_ms >= 500, "{rest_speech_ms}");
            }
            e => panic!("{e:?}"),
        }
    }

    #[test]
    fn a_click_is_short_or_nothing() {
        let mut a = tone(300, 0.0);
        a.extend(tone(90, 0.3));
        a.extend(tone(1200, 0.0));
        let ev = run(Rules { min_speech_ms: 200, ..Rules::default() }, &a);
        assert!(matches!(ev.last(), Some(Event::Short { .. })), "{:?}", ev.len());
    }

    #[test]
    fn muted_keeps_nothing() {
        let mut c = Cutter::new(Rules::default());
        c.set_muted(true);
        let mut f = Framer::default();
        f.take(&tone(1000, 0.3), &mut c);
        c.set_muted(false);
        assert_eq!(c.drain(), vec![Event::Muted, Event::Listening]);
        assert!(c.levels.is_empty());
    }

    /// Steady noise, a little different in every frame, the same every time.
    fn hum(ms: usize, amp: f32) -> Vec<f32> {
        let mut seed = 1u32;
        (0..RATE * ms / 1000).map(|_| {
            seed = seed.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
            amp * 1.732 * ((seed >> 8) as f32 / 8_388_608.0 - 1.0)
        }).collect()
    }

    fn over(noise: Vec<f32>, voices: &[(usize, usize, f32)]) -> Vec<f32> {
        let mut a = noise;
        for &(from, ms, amp) in voices {
            for (i, v) in tone(ms, amp).into_iter().enumerate() {
                a[from * RATE / 1000 + i] += v;
            }
        }
        a
    }

    fn pieces(ev: &[Event]) -> Vec<f32> {
        ev.iter().filter_map(|e| if let Event::Piece { samples, .. } = e { Some(samples.len() as f32 / RATE as f32) } else { None }).collect()
    }

    #[test]
    fn a_microphone_that_adds_a_constant_hears_a_soft_voice() {
        // As a webcam gave it: 0.0078 on every sample. The voice's level is 0.0106, under 2.8 times that.
        let mut a = over(hum(6_000, 0.0016), &[(3_000, 1_000, 0.015)]);
        let plain = pieces(&run(Rules::default(), &a));
        a.iter_mut().for_each(|x| *x += 0.0078);
        let p = pieces(&run(Rules::default(), &a));
        assert_eq!(p.len(), 1, "{p:?}");
        assert_eq!(p, plain, "the constant changes nothing");
        assert!(matches!(run(Rules::default(), &a).last(), Some(Event::Piece { .. })), "the end of the recording is no sound");
    }

    #[test]
    fn another_microphone_is_not_a_sound() {
        let mut c = Cutter::new(Rules::default());
        let mut f = Framer::default();
        f.take(&hum(3_000, 0.0016).iter().map(|x| x + 0.0078).collect::<Vec<_>>(), &mut c);
        c.close();
        c.new_microphone();
        f.take(&hum(3_000, 0.0016), &mut c);
        assert!(c.drain().is_empty());
    }

    #[test]
    fn a_constant_is_not_loud_but_a_deep_voice_is() {
        let level = |hz: f32, constant: f32| {
            let mut l = Loudness::default();
            let x: Vec<f32> = (0..RATE * 3).map(|i| constant + 0.1 * (i as f32 * hz * 2.0 * std::f32::consts::PI / RATE as f32).sin()).collect();
            x.chunks(FRAME).map(|f| l.of(f)).skip(100).fold((1.0f32, 0.0f32), |m, v| (m.0.min(v), m.1.max(v)))
        };
        let (low, high) = level(200.0, 0.3);
        assert!(low > 0.0700 && high < 0.0712, "{low} {high}: 0.1 loud at its peaks is 0.0707, whatever is added");
        let mut l = Loudness::default();
        let still: Vec<f32> = vec![0.0078; RATE];
        assert!(still.chunks(FRAME).all(|f| l.of(f) < 1e-6), "not at the start either");
    }

    #[test]
    fn quiet_voice_under_min_level_is_not_speech() {
        let ev = run(Rules::default(), &tone(1000, 0.003));
        assert!(ev.is_empty());
    }
}
