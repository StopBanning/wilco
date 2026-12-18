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
    let key_words = |k: &str| -> Option<&'static str> {
        Some(match k {
            "cmd+t" | "ctrl+t" => "Opening a new tab",
            "cmd+n" => "Opening a new window",
            "cmd+w" => "Closing the tab",
            "cmd+[" | "alt+left" => "Going back",
            "cmd+]" | "alt+right" => "Going forward",
            "cmd+r" | "ctrl+r" => "Reloading the page",
            "cmd+l" | "ctrl+l" => "Going to the address bar",
            "cmd+f" | "ctrl+f" => "Finding on the page",
            "return" | "enter" => "Pressing Return",
            "escape" | "esc" => "Clearing",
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
        } else if let Some(k) = st.get("key").and_then(Value::as_str) {
            if let Some(w) = key_words(&k.to_lowercase().replace(' ', "")) {
                other.push(w.into());
            }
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
        let s = json!([{"key": "cmd+t"}]);
        assert_eq!(steps_in_words(s.as_array().unwrap()), "Opening a new tab");
        assert_eq!(clip("a\nb", 10), "a b");
        assert_eq!(clip("abcdefghij", 5), "abcd\u{2026}");
    }
}
