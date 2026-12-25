"""wake.py: hears the assistant's name at the start of what was said, by sound, for any name the person picks.

The speech model writes a name the way it hears it ("Wilco", "Wilko", "we'll go"), so an exact match misses. The
words after a greeting ("hey", "okay"...) are compared with the name by a rough sound-alike key and an edit distance.
Without a greeting, the name must be followed by a comma or by "wake up", so a sentence that merely starts with a
sound-alike ("We'll go over the slides") does not wake it. "Wake up" on its own always wakes it.

    match(text, name) -> the rest of the sentence after the wake phrase ("" if nothing), or None.
    python3 wake.py            runs the checks below.
"""
import re

GREETINGS = {"hey", "hi", "hay", "hai", "high", "a", "eh", "hei", "k", "kay", "okay", "ok", "yo", "hello", "oi"}   # never "he", "I" or "they": "I will go..." is everyday speech
WORD = re.compile(r"[A-Za-z0-9']+")


def key(s):
    """A rough sound-alike spelling: letters only, c/k/g/q alike, f/ph/v alike, s/z alike, doubled letters once."""
    s = re.sub(r"[^a-z]", "", s.lower())
    for a, b in (("ph", "f"), ("ck", "k"), ("qu", "kw"), ("x", "ks"), ("q", "k"), ("c", "k"), ("g", "k"),
                 ("v", "f"), ("z", "s"), ("y", "i"), ("wh", "w")):
        s = s.replace(a, b)
    return re.sub(r"(.)\1+", r"\1", s)


def similar(a, b):
    """1.0 for the same sound key, falling with each letter that differs."""
    a, b = key(a), key(b)
    if not a or not b:
        return 0.0
    prev = list(range(len(b) + 1))
    for i, ca in enumerate(a, 1):
        cur = [i]
        for j, cb in enumerate(b, 1):
            cur.append(min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (ca != cb)))
        prev = cur
    return 1 - prev[-1] / max(len(a), len(b))


def _rest(text, end):
    return text[end:].lstrip(" ,.!?;:-—").strip()


def name_part(text):
    """What was said in place of the name: the words after a greeting, without a trailing "wake up" (for teaching)."""
    words = [w.group() for w in WORD.finditer(text or "")]
    if words and words[0].lower() in GREETINGS:
        words = words[1:]
    if len(words) >= 2 and " ".join(words[-2:]).lower() == "wake up":
        words = words[:-2]
    return " ".join(words[:3])


def match(text, name, need=0.75, also=()):
    """also: other ways this person's speech has been written for the name, learned by teaching (see hear.py)."""
    text = (text or "").strip()
    m = re.match(r"^\W*wake up\b[\s,.!?]*", text, re.I)
    if m:
        return _rest(text, m.end())
    words = list(WORD.finditer(text))
    if not words:
        return None
    names = [name, *[v for v in also if v]]
    n = max(1, min(3, max(len(v.split()) for v in names) + 1))   # a name may be heard as up to one word more than it has
    start = 1 if words[0].group().lower() in GREETINGS else 0
    # A stutter before the name ("Hey Wil- Wilco, ..."): skip the cut-off start of it (18 Dec).
    if start + 1 < len(words):
        part, nk = key(words[start].group()), key(name)
        if 2 <= len(part) < len(nk) and nk.startswith(part) and similar(words[start + 1].group(), name) >= need:
            start += 1
    best, best_end = 0.0, None
    for k in range(1, n + 1):
        if start + k > len(words):
            break
        heard = "".join(w.group() for w in words[start:start + k])
        # a learned spelling must match almost exactly (the speech model writes one person's voice the same way)
        s = max([similar(heard, name)] + [need if similar(heard, v) >= 0.9 else 0.0 for v in names[1:]])
        if s > best:
            best, best_end = s, words[start + k - 1].end()
    # a greeting run together with the name ("Heinova", "Hein over"): the first one or two words against "hey" + name
    if start == 0:
        for k in (1, 2):
            if k > len(words):
                break
            heard = "".join(w.group() for w in words[:k])
            for g in ("hey", "hi", "okay"):
                s = similar(heard, g + name)
                if s >= need + 0.05 and s > best:
                    return _rest(text, words[k - 1].end())
    if best_end is None:
        return None
    if start == 1:
        return _rest(text, best_end) if best >= need else None
    # no greeting: the name alone, then a comma or "wake up"
    after = text[best_end:]
    if best < need or (best < max(need, 0.85) and not re.match(r"^[\s,]*wake up\b", after, re.I)):
        return None
    wu = re.match(r"^[\s,]*wake up\b", after, re.I)
    if wu and best >= need:
        return _rest(text, best_end + wu.end())
    if after.lstrip().startswith(",") or not after.strip(" .!?"):
        return _rest(text, best_end)
    # The name written as one word, exactly, then a request with no comma: "Wilco open a new tab." (18 Dec). A
    # name heard as two words ("Will go open it") still needs the comma.
    nxt = WORD.match(after.lstrip())
    if best_end == words[0].end() and key(words[0].group()) == key(name) and nxt and nxt.group().lower() in VERBS:
        return _rest(text, best_end)
    return None


def called(text, name, also=()):
    """For a plain command said to one that is awake: what they want, without the name in front ("Wilco. Open a new tab.") or behind ("Scroll down, Wilco."). None: it isn't there.
    Looser than what wakes it, since nothing is woken by it."""
    rest, own = match(text, name, also=also), lambda w: max(similar(w, v) for v in (name, *also)) >= 0.9
    m = re.match(r"^\W*([A-Za-z']+)\s*[.!?]+\s+(\S.*)$", text or "", re.S) if rest is None else None
    if m and own(m.group(1)):
        rest = m.group(2)
    m = re.match(r"^(.*\w)\s*[,.!?]+\s+([A-Za-z']+)\W*$", text if rest is None else rest, re.S)
    return m.group(1) if m and own(m.group(2)) else rest


VERBS = {"open", "go", "search", "scroll", "type", "press", "click", "show", "find", "play", "read", "close", "new",
         "what's", "whats", "what", "switch", "take", "pull", "look", "reload", "refresh", "clear", "stop", "wake"}


if __name__ == "__main__":
    wakes = [("Hey Wilco.", ""), ("Hey Wilko, open a new tab.", "open a new tab."), ("Okay Wilco, what's 12 times 12?", "what's 12 times 12?"),
             ("Wilko, wake up.", ""), ("Hey we'll go.", ""), ("Wilco.", ""), ("wake up", ""), ("Hi Will co, scroll down", "scroll down"),
             ("Hey Jarvis, open Notes.", "open Notes.", "Jarvis"), ("Okay Jarvis.", "", "Jarvis"), ("Hey Nova, new tab", "new tab", "Nova"),
             ("Hey Wil- Wilco, open a new tab.", "open a new tab."), ("Wilco open a new tab.", "open a new tab."),
             ("Hey Wilco open a new tab.", "open a new tab.")]
    stays = ["Hey welcome.", "Hey, welcome everyone.", "We'll go over the slides now.", "Will, come here for a second.",
             "Hey Will, can you share your screen?", "Welcome back, everyone.", "Okay, let's get started.", "Hey Willow, good morning.",
             ("Hey Jason, are you there?", "Jarvis"), ("Hey, no, that's fine.", "Nova"), "Will go later.", "Hey Mike.", "Will go open the door later.", "We'll go search for it tomorrow."]
    bad = 0
    for row in wakes:
        t, want, name = (row + ("Wilco",))[:3]
        got = match(t, name)
        if got != want:
            bad += 1; print("SHOULD WAKE", repr(t), name, "got", repr(got))
    for row in stays:
        t, name = (row, "Wilco") if isinstance(row, str) else row
        if match(t, name) is not None:
            bad += 1; print("SHOULD NOT WAKE", repr(t), name)
    # Awake: also after a pause, and at the end. As a name in the sentence it stays ("Search for Wilco.").
    for t, want in [("Wilco. Open a new tab. And go to Wikipedia.", "Open a new tab. And go to Wikipedia."), ("Scroll down, Wilco.", "Scroll down"), ("Hey Wilco, scroll down.", "scroll down."), ("Wilco, go back, Wilco!", "go back"),
                    ("Scroll down.", None), ("Search for Wilco.", None), ("Will. Come here.", None), ("Welcome. Open the door.", None), ("Play it, Bill.", None)]:
        if called(t, "Wilco") != want:
            bad += 1; print("CALLED", repr(t), "got", repr(called(t, "Wilco")))
    print("failures:", bad)
