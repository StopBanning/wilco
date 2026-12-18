//! Words for people: a few plain words for a list of steps (the pill shows them), clipping, and markdown removed.

use serde_json::Value;

/// One line, at most `n` characters, with an ellipsis when cut.
pub fn clip(s: &str, n: usize) -> String {
    let one = s.lines().map(str::trim).filter(|l| !l.is_empty()).collect::<Vec<_>>().join(" ");
    let one = one.trim().to_string();
    if one.chars().count() > n {
        let cut: String = one.chars().take(n.saturating_sub(1)).collect();
        format!("{}\u{2026}", cut.trim_end())
    } else {
        one
    }
}

/// Markdown marks read badly as plain text on the screen.
pub fn plain(s: &str) -> String {
    s.replace("**", "").replace('`', "").trim().to_string()
}

/// "Working out 12 × 12", "Typing “red pandas”", "Opening a new tab": never key codes or button ids.
pub fn steps_in_words(steps: &[Value]) -> String {
    let mut presses: Vec<String> = vec![];
    let mut other: Vec<String> = vec![];
    // By the key's Windows name, whichever words the agent used (cmd+t and ctrl+t are both Ctrl+T).
    let key_words = |k: &str| -> Option<&'static str> {
        let canon = crate::gates::parse_key(k).ok()?.0;
        Some(match canon.as_str() {
            "ctrl+t" => "Opening a new tab",
            "ctrl+n" => "Opening a new window",
            "ctrl+w" | "ctrl+f4" => "Closing the tab",
            "alt+f4" => "Closing the window",
            "alt+left" => "Going back",
            "alt+right" => "Going forward",
            "ctrl+r" | "f5" => "Reloading the page",
            "ctrl+l" => "Going to the address bar",
            "ctrl+f" => "Finding on the page",
            "ctrl+z" => "Undoing",
            "ctrl+c" => "Copying",
            "ctrl+v" => "Pasting",
            "ctrl+s" => "Saving",
            "ctrl+=" => "Zooming in",
            "ctrl+-" => "Zooming out",
            "f11" => "Going full screen",
            "return" => "Pressing Return",
            "escape" => "Clearing",
            "tab" => "Moving to the next field",
            "pagedown" => "Scrolling down",
            "pageup" => "Scrolling up",
            "space" => "Pressing Space",
            _ => return None,
        })
    };
    let show = |v: &Value| match v {
        Value::String(s) => s.clone(),
        other => other.to_string(),
    };
    for st in steps {
        if let Some(p) = st.get("press") {
            match p {
                Value::Array(ps) => presses.extend(ps.iter().map(show)),
                v => presses.push(show(v)),
            }
        } else if let (Some(t), Some(_)) = (st.get("text").and_then(Value::as_str), st.get("type")) {
            other.push(format!("Typing \u{201C}{}\u{201D}", clip(t, 28)));
        } else if let Some(t) = st.get("text").and_then(Value::as_str) {
            other.push(format!("Typing \u{201C}{}\u{201D}", clip(t, 28)));
        } else if let Some(k) = st.get("key").and_then(Value::as_str) {
            if let Some(w) = key_words(k) {
                other.push(w.into());
            }
        } else if let Some(m) = st.get("menu").and_then(Value::as_str) {
            let last = m.rsplit('>').next().unwrap_or(m).trim();
            other.push(format!("Choosing {}", clip(last, 34)));
        } else if let Some(w) = st.get("window").and_then(Value::as_str) {
            other.push(match crate::session::Place::parse(w) {
                Some(crate::session::Place::Minimize) => "Minimizing the window".into(),
                Some(crate::session::Place::FullScreen) => "Going full screen".into(),
                Some(crate::session::Place::ExitFullScreen) => "Leaving full screen".into(),
                Some(crate::session::Place::NextDisplay) => "Moving the window to the other screen".into(),
                _ => "Moving the window".into(),
            });
        } else if let Some(o) = st.get("open").and_then(Value::as_str) {
            let o = o.trim().trim_start_matches("https://").trim_start_matches("http://").trim_end_matches('/');
            let o = o.rsplit(['\\', '/']).next().filter(|_| o.contains('\\')).unwrap_or(o);
            other.push(format!("Opening {}", clip(o, 36)));
        } else if let Some(v) = st.get("volume") {
            other.push(match v.as_str().map(str::to_lowercase).as_deref() {
                Some("up") => "Turning the volume up".into(),
                Some("down") => "Turning the volume down".into(),
                Some("mute") => "Muting the sound".into(),
                Some("unmute") => "Turning the sound back on".into(),
                _ => "Setting the volume".into(),
            });
        } else if st.get("right_click").is_some() {
            other.push("Right-clicking".into());
        } else if st.get("double_click").is_some() {
            other.push("Double-clicking".into());
        } else if st.get("drag").is_some() {
            other.push("Dragging".into());
        } else if let Some(d) = st.get("scroll").and_then(Value::as_str) {
            other.push(format!("Scrolling {d}"));
        } else if st.get("click").is_some() {
            other.push("Clicking".into());
        }
    }
    // Calculator keys read as the sum: ["1","2","Multiply","1","2","Equals"] -> "Working out 12 × 12".
    let op = |p: &str| -> Option<&'static str> {
        Some(match p {
            "Add" | "Plus" => "+",
            "Subtract" | "Minus" => "\u{2212}",
            "Multiply" | "Multiply by" => "\u{00D7}",
            "Divide" | "Divide by" => "\u{00F7}",
            "Decimal" | "Decimal separator" => ".",
            _ => return None,
        })
    };
    let ends = ["Equals", "All Clear", "Clear", "AC", "C", "Clear entry"];
    // Windows Calculator names its digit buttons in words ("One").
    const WORDS: [&str; 10] = ["Zero", "One", "Two", "Three", "Four", "Five", "Six", "Seven", "Eight", "Nine"];
    let digit_of = |p: &str| -> Option<char> {
        if p.chars().count() == 1 && p.chars().next().unwrap().is_ascii_digit() {
            return p.chars().next();
        }
        WORDS.iter().position(|w| *w == p).map(|i| (b'0' + i as u8) as char)
    };
    let digit = |p: &str| digit_of(p).is_some();
    let calcish = presses.iter().all(|p| digit(p) || op(p).is_some() || ends.contains(&p.as_str()));
    if !presses.is_empty() && calcish && presses.iter().any(|p| digit(p)) {
        let mut sum = String::new();
        for p in presses.iter().filter(|p| !ends.contains(&p.as_str())) {
            match op(p) {
                Some(".") => sum.push('.'),
                Some(o) => sum.push_str(&format!(" {o} ")),
                None => sum.extend(digit_of(p)),
            }
        }
        return clip(&format!("Working out {}", sum.trim()), 46);
    }
    if !presses.is_empty() {
        let list: Vec<String> = presses.iter().map(|p| format!("\u{201C}{p}\u{201D}")).collect();
        return clip(&format!("Pressing {}", list.join(", ")), 46);
    }
    let pick = other.iter().find(|o| o.starts_with("Typing")).or(other.last()).cloned().unwrap_or_else(|| "Working".into());
    clip(&pick, 46)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn sums_and_typing() {
        let s = json!([{"press": ["1", "2", "Multiply", "1", "2", "Equals"]}]);
        assert_eq!(steps_in_words(s.as_array().unwrap()), "Working out 12 \u{00D7} 12");
        let s = json!([{"press": ["One", "Two", "Multiply by", "Three", "Decimal separator", "Five", "Equals"]}]);
        assert_eq!(steps_in_words(s.as_array().unwrap()), "Working out 12 \u{00D7} 3.5");
        let s = json!([{"key": "cmd+t"}, {"type": "Address", "text": "red pandas"}, {"key": "return"}]);
        assert_eq!(steps_in_words(s.as_array().unwrap()), "Typing \u{201C}red pandas\u{201D}");
        let w = |v: Value| steps_in_words(v.as_array().unwrap());
        assert_eq!(w(json!([{"menu": "View > Zoom In"}])), "Choosing Zoom In");
        assert_eq!(w(json!([{"open": "https://bbc.co.uk/"}])), "Opening bbc.co.uk");
        assert_eq!(w(json!([{"open": r"C:\Users\Ann\report.pdf"}])), "Opening report.pdf");
        assert_eq!(w(json!([{"window": "next display"}])), "Moving the window to the other screen");
        assert_eq!(w(json!([{"key": "cmd+["}])), "Going back");
        assert_eq!(w(json!([{"text": "00:15"}])), "Typing \u{201C}00:15\u{201D}");
        assert_eq!(w(json!([{"volume": "up"}])), "Turning the volume up");
        let s = json!([{"key": "cmd+t"}]);
        assert_eq!(steps_in_words(s.as_array().unwrap()), "Opening a new tab");
        assert_eq!(clip("a\nb", 10), "a b");
        assert_eq!(clip("abcdefghij", 5), "abcd\u{2026}");
    }
}
