"""instant.py: simple requests the listener runs itself, with no AI turn (idea from freefall's local browser
shortcuts, MIT). A whole message has to match; anything else, or anything that leans on what came before ("multiply
that by 3"), goes to the agent as usual. The steps go through `vd do`, the same fence as the agent's own tool.

match(text, apps) -> (app, steps, said) or None
match(text, apps, can_open) -> the same, or (app, steps, said, what else `vd hands` has to know). can_open: the names of the
apps it may open; given only when those hands are there.
"""
import os
import re
import time
from urllib.parse import quote_plus

SITES = {"youtube": "youtube.com", "gmail": "mail.google.com", "google": "google.com", "wikipedia": "wikipedia.org",
         "reddit": "reddit.com", "github": "github.com", "amazon": "amazon.com", "netflix": "netflix.com",
         "twitter": "x.com", "x": "x.com", "instagram": "instagram.com", "facebook": "facebook.com",
         "maps": "maps.google.com", "google maps": "maps.google.com", "example": "example.com"}
BROWSERS = ("chrome", "safari", "arc", "brave", "edge", "firefox")
LEAD = re.compile(r"^(?:(?:hey|ok|okay|so|um|uh|now|and|then|alright|all right)[,.]?\s+)*"
                  r"(?:(?:can|could|would) you\s+|please\s+)?", re.I)
TAIL = re.compile(r"(?:\s+(?:for me|please|now|real quick))*\s*[.?!]*$", re.I)
NUM = r"-?\d[\d,]*(?:\.\d+)?"
OPS = {"plus": "Add", "+": "Add", "add": "Add", "minus": "Subtract", "-": "Subtract", "times": "Multiply",
       "x": "Multiply", "multiplied by": "Multiply", "*": "Multiply", "divided by": "Divide", "over": "Divide",
       "/": "Divide"}
CALC = re.compile(rf"^(?:what's|what is|whats|work out|calculate|compute|do)?\s*({NUM})\s+"
                  rf"(plus|\+|minus|-|times|x|\*|multiplied by|divided by|over|/)\s+({NUM})\s*(?:equals)?$", re.I)


ONES = {w: i for i, w in enumerate("zero one two three four five six seven eight nine ten eleven twelve thirteen "
                                   "fourteen fifteen sixteen seventeen eighteen nineteen".split())}
TENS = {w: 10 * i for i, w in enumerate("_ _ twenty thirty forty fifty sixty seventy eighty ninety".split()) if w != "_"}


def words_to_digits(text):
    """'seven times eight' -> '7 times 8'; up to the thousands, whole numbers only."""
    def num(ws):
        total, cur = 0, 0
        for w in ws:
            if w in ONES: cur += ONES[w]
            elif w in TENS: cur += TENS[w]
            elif w == "hundred": cur = max(cur, 1) * 100
            elif w == "thousand": total += max(cur, 1) * 1000; cur = 0
            else: return None
        return total + cur
    words = re.findall(r"[a-z']+|\d[\d,.]*\d|\d|\S", text.lower().replace("-", " "))
    out, run = [], []
    for w in words + [""]:
        if w in ONES or w in TENS or (run and w in ("hundred", "thousand", "and")):
            run.append(w); continue
        if run:
            while run and run[-1] == "and": run.pop(); out.append("and") if False else None
            n = num([x for x in run if x != "and"])
            out.append(str(n) if n is not None else " ".join(run)); run = []
        if w: out.append(w)
    return " ".join(out)


def browser_of(apps):
    return next((a for a in apps if any(b in a.lower() for b in BROWSERS)), None)


def calc_of(apps):
    return next((a for a in apps if a.lower() == "calculator"), None)


# Windows Calculator names its buttons in words ("One", "Multiply by"); macOS's Calculator in digits and verbs.
WIN_CALC = {"0": "Zero", "1": "One", "2": "Two", "3": "Three", "4": "Four", "5": "Five", "6": "Six", "7": "Seven",
            "8": "Eight", "9": "Nine", "Decimal": "Decimal separator", "Add": "Plus", "Subtract": "Minus",
            "Multiply": "Multiply by", "Divide": "Divide by"}

def calc_names(keys):
    return [WIN_CALC.get(k, k) for k in keys] if os.name == "nt" else keys


def digits(n):
    n = n.replace(",", "")
    out = ["Subtract"] if n.startswith("-") else []   # Calculator has no sign key worth guessing: refuse negatives
    return None if out else [c if c != "." else "Decimal" for c in n]


def site_of(words):
    w = words.lower().strip().removeprefix("the ").removesuffix(" website").removesuffix(" site").strip()
    w = re.sub(r"\s+dot\s+", ".", w)
    if w in SITES:
        return SITES[w]
    if re.fullmatch(r"[a-z0-9-]+(\.[a-z0-9-]+)*\.(com|org|net|io|dev|edu|gov|co|ai|app|tv|me|us|uk|ca)", w):
        return w
    return None


def calc_match(low):
    """The CALC match for a spoken sum, or None. A self-correction counts from the correction on:
    "what's 15? no, 16 times 3" is 16 times 3. Never guesses: "12 times 4, no, 5" is left to the model."""
    def one(t):
        t = t.strip(" ,.?!")
        return CALC.fullmatch(t) or CALC.fullmatch(re.sub(r"^what ", "what's ", words_to_digits(t)).replace(" ?", "").strip())
    m = one(low)
    if m:
        return m
    parts = re.split(r"(?:^|[\s,.?!])(?:no|sorry|wait|i mean|actually)[,.]?\s+", low)
    return one(parts[-1]) if len(parts) > 1 else None


def answer(text):
    """The exact result of a spoken two-number sum ("what's 12 times 12"), worked out here with no model and no
    app: '144', '17,468,913', '3.333333333'. None when it is not a plain sum. (A question gets its
    answer first, as fast as possible; Calculator, when it is shared, then shows the same number.)"""
    from decimal import Decimal, getcontext
    getcontext().prec = 40
    low = TAIL.sub("", LEAD.sub("", text.strip())).strip().lower()
    m = calc_match(low)
    if not m:
        return None
    try:
        a, b = Decimal(m.group(1).replace(",", "")), Decimal(m.group(3).replace(",", ""))
    except Exception:
        return None
    op = OPS[m.group(2)]
    if op == "Divide" and b == 0:
        return None
    r = {"Add": a + b, "Subtract": a - b, "Multiply": a * b, "Divide": a / b if b else None}[op]
    r = r.quantize(Decimal("0.000000001")).normalize() if r != r.to_integral_value() else r.to_integral_value()
    whole, _, frac = format(r, "f").partition(".")
    neg = whole.startswith("-"); whole = whole.lstrip("-")
    return ("-" if neg else "") + f"{int(whole):,}" + ("." + frac if frac else "")


# ---- more whole commands, for hands that are kept ready (vd hands, 25 Dec 2026). In the full test "Open Calculator." took 7.3 s, "Zoom
# in." 4.1 and "Go back to Chrome." 3.2, all through the AI. None of these asks anything, closes, deletes, buys or sends: what does
# is left to the AI, and so is everything the hands can't do for sure (two buttons of that name, nothing selected to copy).
PRESS_KEYS = {"enter": "return", "return": "return", "escape": "escape", "tab": "tab", "space": "space", "space bar": "space", "spacebar": "space",
              "up": "up", "down": "down", "left": "left", "right": "right", "page up": "pageup", "page down": "pagedown"}
TIMES = {"once": 1, "twice": 2, **{w + " times": n for w, n in list(ONES.items())[2:11]}, **{str(n) + " times": n for n in range(2, 11)}}
MEDIA = r"(?: it| this| that| the (?:video|music|song|movie|film|show|podcast|audio))?"
OPENS = re.compile(r"(?:open(?: up)?|launch|start(?: up)?|bring up|pull up|switch(?: back| over)? to|go(?: back| over)? to|back to) (?:the |my )?(.+?)(?: app| application)?")
CLICK = re.compile(r"(?:click|press|tap|hit|push)(?: on)?(?: the)? (?!(?:it|that|this|them|those|these|there)$)(.+?)")
TICK = re.compile(r"(select|choose|pick|tick|check|untick|uncheck)(?: the)? (.+?)(?: box| check ?box| option)?")
KIND = re.compile(r" (?:button|link|tab|icon|box|check ?box|option|menu)$")
FOLDER = re.compile(r"open(?: up)? (?:the |my )?(downloads|documents|desktop|pictures|movies) folder|open(?: up)? my (downloads|documents|pictures|movies)")
# Said to the AI as often as to an app of that name.
VAGUE = {"mail", "maps", "phone", "files", "settings", "search", "home", "passwords"}


def app_called(said, names):
    """The app they mean: its name, however it is written ("text edit"), also without its maker's ("Chrome", "Word"). None: no app, or two."""
    plain = lambda s: re.sub(r"[^a-z0-9]", "", s.lower())
    want = plain(said)
    if not want or said.lower() in VAGUE:
        return None
    exact = [n for n in names if plain(n) == want]
    short = [n for n in names if plain(re.sub(r"^(?:google|microsoft|adobe|apple) ", "", n, flags=re.I)) == want]
    hits = exact or short
    return hits[0] if len(set(hits)) == 1 else None


def clock(now=None):
    now = now or time.localtime()
    return "It's %d:%02d %s" % ((now.tm_hour + 11) % 12 + 1, now.tm_min, "AM" if now.tm_hour < 12 else "PM")


def date(now=None):
    now = now or time.localtime()
    return "It's %s, %s %d" % (time.strftime("%A", now), time.strftime("%B", now), now.tm_mday)


def to_press(text):
    """What they want pressed, when that is all they say: "Click Sign in." -> ("Sign in", None). The second is for a box: ticked or not."""
    low = TAIL.sub("", LEAD.sub("", text.strip())).strip()
    if re.search(r"\bthen\b", low.lower()):          # "Click Save and then go back.": two things
        return None
    m = CLICK.fullmatch(low.lower()) and re.fullmatch(CLICK.pattern, low, re.I)
    if m and m.group(1).lower() not in PRESS_KEYS and len(m.group(1).split()) <= 8:
        return m.group(1), None
    m = re.fullmatch(TICK.pattern, low, re.I)
    if m and len(m.group(2).split()) <= 8 and not re.match(r"(?:all|everything|it|that|this|them|those|these)\b", m.group(2).lower()):
        return m.group(2), m.group(1).lower() not in ("untick", "uncheck")
    return None


def by_hand(t, low, apps, can_open):
    br = browser_of(apps)
    web, front = {"need": "browser"}, {"or": br or (apps[0] if apps else None)}
    if re.fullmatch(r"(?:what time is it|what's the time|what is the time|tell me the time)(?: right)?", low):
        return None, [], clock()
    if re.fullmatch(r"(?:what's|what is|tell me) (?:the date|today's date|the date today|today)|what day is (?:it|today|it today)|what's the day today", low):
        return None, [], date()
    m = re.fullmatch(r"(?:(?:scroll|go|jump|take me|get)(?: back)?(?: all the way)?(?: up| down)? to|back to) the (?:very )?(top|bottom)(?: of (?:the |this )?(?:page|window|document|list|article|file|screen))?", low) \
        or re.fullmatch(r"(?:scroll|go) all the way (up|down)", low)
    if m:
        end = {"up": "top", "down": "bottom"}.get(m.group(1), m.group(1))
        return None, [{"scroll": end}], "At the " + end, front
    m = re.fullmatch(r"zoom (in|out)(?: (?:a (?:little |tiny )?bit|a little|some|more|again|once|a bit more))?", low)
    if m:
        return None, [{"key": "cmd+=" if m.group(1) == "in" else "cmd+-"}], "Zoomed " + m.group(1), {**front, **web}
    if re.fullmatch(r"reset (?:the )?zoom|zoom (?:back )?to (?:normal|100(?: ?%| percent)?)|zoom (?:back )?normal|actual size", low):
        return None, [{"key": "cmd+0"}], "Back to normal size", {**front, **web}
    # A tab comes back ("Reopen the tab."), so this needs no yes, whoever does it. In any other app the same key closes the window: not here.
    if re.fullmatch(r"close (?:this |the |that |the current |my )?tab", low):
        return None, [{"key": "cmd+w"}], "Closed the tab", {**front, **web}
    if re.fullmatch(r"(?:re-?open|bring back)(?: up)? (?:the |that |my )?(?:last |closed |last closed )?tab(?: again| i (?:just )?closed)?"
                    r"|(?:bring|get) (?:the |that |my )(?:last |closed |last closed )?tab back", low):
        return None, [{"key": "cmd+shift+t"}], "The tab is back", {**front, **web}
    if re.fullmatch(r"minimi[sz]e(?: (?:it|this|that|the window|this window))?", low):
        return None, [{"window": "minimize"}], "Minimized", front
    if re.fullmatch(r"select (?:all|everything|it all|all of it)(?: of the text| the text)?", low):
        return None, [{"key": "cmd+a"}], "Everything is selected", front
    if re.fullmatch(r"copy(?: it| this| the selection)?", low):
        return None, [{"copy": True}], "Copied", front
    if re.fullmatch(r"paste(?: it| this| that)?(?: here| in(?: here)?)?", low):
        return None, [{"paste": True}], "Pasted", front
    m = re.fullmatch(r"(?:press|hit|push) (?:the )?(.+?)(?: arrow)?(?: key)?(?: (%s))?" % "|".join(TIMES), low)
    if m and m.group(1) in PRESS_KEYS:
        return None, [{"key": PRESS_KEYS[m.group(1)]}] * TIMES.get(m.group(2), 1), "Pressed " + m.group(1) + (" " + m.group(2) if m.group(2) else ""), front
    m = re.fullmatch(r"(?:turn )?(?:the )?(?:volume|sound) (up|down)(?: (?:a (?:little )?bit|a little|some|more))?|turn (?:it|the (?:volume|sound)) (up|down)(?: (?:a (?:little )?bit|a little|some|more))?"
                     r"|turn (up|down) the (?:volume|sound)", low)
    if m:
        way = next(g for g in m.groups() if g)
        return None, [{"volume": way}], "Volume " + way, front
    m = re.fullmatch(r"(un)?mute (?:the )?(?:sound|volume|computer|mac|audio)", low)
    if m:
        return None, [{"volume": (m.group(1) or "") + "mute"}], "Sound on" if m.group(1) else "Sound off", front
    m = re.fullmatch(r"(?:set |turn |put )?(?:the )?volume (?:to |at )(\d{1,3})(?: ?%| percent)?", low)
    if m and int(m.group(1)) <= 100:
        return None, [{"volume": m.group(1)}], "Volume " + m.group(1), front
    # A player's button says what it is about to do, so "Pause" is only there while something plays.
    if re.fullmatch(r"(?:(?:press|hit|click) )?pause" + MEDIA, low):
        return None, [{"tap": ["Pause", "Pause (k)", "Pause keyboard shortcut k"]}], "Paused", front
    if re.fullmatch(r"(?:(?:press|hit|click) )?(?:play|resume|unpause|continue playing)" + MEDIA, low):
        return None, [{"tap": ["Play", "Play (k)", "Play keyboard shortcut k", "Resume"]}], "Playing", front
    if re.fullmatch(r"skip(?: the| this| that)? ads?", low):
        return None, [{"tap": ["Skip", "Skip ad", "Skip ads"]}], "Skipped it", front
    m = FOLDER.fullmatch(low)
    if m and any(n.lower() == "finder" for n in can_open):
        where = (m.group(1) or m.group(2)).capitalize()
        return None, [{"open": "~/" + where}], where + " is open", front
    m = OPENS.fullmatch(low)
    app = m and app_called(m.group(1), can_open)
    if app:
        return None, [{"open": app}], app + " is open", {"or": app, "free": m.group(1)}
    what = to_press(t)
    if what:
        name, on = what
        names = [name] + ([KIND.sub("", name)] if KIND.search(name.lower()) else [])
        return None, [{"tap": names, **({} if on is None else {"on": on})}], "Pressed {label}" if on is None else "{label} is %s" % ("ticked" if on else "not ticked"), front
    return None


def order(hit):
    """What `vd hands` is told. The app in front does it, if it can; the one given here is the next best."""
    app, steps, said = hit[:3]
    if len(hit) > 3:
        where = {k: v for k, v in hit[3].items() if v}
    elif "scroll" in steps[0]:
        where = {"or": app}
    else:
        where = {"or": app, "in": "browser"} if browser_of([app]) else {"to": app}
    return dict(where, steps=steps, read=said is None)


def moves_nothing(hit):
    """Only the time, how loud it is, or how the window is looked at: never the answer to what the AI has asked."""
    return all("scroll" in s or "volume" in s or s.get("key") in ("cmd+=", "cmd+-", "cmd+0") for s in hit[1])


def shows(hit):
    """They see that it was done: the window looks different, or it gets louder."""
    return bool(hit[1]) and hit[2] is not None and not any("copy" in s for s in hit[1])


def goes_on(hit, low):
    """"A little more." after a scroll, "Again." after "Press tab.": is there more of what was done last?"""
    more = all("scroll" in s or s.get("volume") in ("up", "down") or s.get("key") in ("cmd+=", "cmd+-") for s in hit[1])
    same = all(("tap" in s and "on" not in s) or s.get("key") in ("tab", "left", "right", "up", "down", "pageup", "pagedown", "ctrl+tab", "ctrl+shift+tab", "cmd+[", "cmd+]") for s in hit[1])
    return bool(hit[1]) and (more or (same and re.search(r"\bagain\b|once more", low) is not None))


def match(text, apps, can_open=None):
    t = TAIL.sub("", LEAD.sub("", text.strip())).strip()
    low = t.lower()
    br, calc = browser_of(apps), calc_of(apps)
    if br:
        if re.fullmatch(r"(?:open(?: up)? |make |give me |pull up )?(?:a |another )?new tab", low):
            return br, [{"key": "cmd+t"}], "Opened a new tab"
        if re.fullmatch(r"(?:go )?back(?: a page| one page)?", low):
            return br, [{"key": "cmd+["}], "Went back"
        if re.fullmatch(r"(?:go )?forward(?: a page| one page)?", low):
            return br, [{"key": "cmd+]"}], "Went forward"
        if re.fullmatch(r"(?:reload|refresh)(?: the page| this page| it)?", low):
            return br, [{"key": "cmd+r"}], "Reloaded the page"
        # Searches: "search for X", "google X", "search YouTube for X", "open Wikipedia and search for X".
        m = (re.fullmatch(r"(?:open |go to |pull up )(youtube|wikipedia|google|amazon|reddit|github) and search(?: it)? for (.+)", low)
             or re.fullmatch(r"search (youtube|wikipedia|google|amazon|reddit|github) for (.+)", low))
        if m:
            where, what = m.group(1), m.group(2)
        else:
            m = (re.fullmatch(r"(?:search|look up|google)(?: for)? (.+?) on (youtube|wikipedia|google|amazon|reddit|github)", low)
                 or re.fullmatch(r"(?:search(?: google)? for|google|look up) (.+)", low))
            what, where = (m.group(1), m.group(2) if m.lastindex == 2 else "google") if m else (None, None)
        if what and len(what.split()) <= 8 and not re.search(r"\b(and|then)\b", what):
            q = quote_plus(what.strip())
            url = {"youtube": f"youtube.com/results?search_query={q}", "wikipedia": f"en.wikipedia.org/w/index.php?search={q}",
                   "google": f"google.com/search?q={q}", "amazon": f"amazon.com/s?k={q}",
                   "reddit": f"reddit.com/search/?q={q}", "github": f"github.com/search?q={q}"}[where]
            return br, [{"key": "cmd+t"}, {"key": "cmd+l"}, {"type": "Address and search bar", "text": url},
                        {"key": "return"}], f"Searched {where.capitalize()} for {what.strip()}"
        m = re.fullmatch(r"(?:open|go to|pull up|bring up|take me to|load)(?: up)? (.+)", low)
        if m and (site := site_of(m.group(1))):
            return br, [{"key": "cmd+t"}, {"key": "cmd+l"}, {"type": "Address and search bar", "text": site},
                        {"key": "return"}], f"Opened {site}"
    # 18 Dec: "a little", "more", "again" and "page down" went to the AI (6 to 9 s) for a one-step scroll.
    m = re.fullmatch(r"(?:scroll|page|go) (down|up)(?: (?:a (?:little )?bit|a little|some|more|again|a bit more|further))?"
                     r"(?: please)?", low) or re.fullmatch(r"(?:scroll )?(?:a (?:little )?bit |a little )?(down|up) (?:a (?:little )?bit|a little|more|again)", low)
    if m:
        app = br or (apps[0] if apps else None)
        if app:
            return app, [{"scroll": m.group(1)}], f"Scrolled {m.group(1)}"
    if br:
        if re.fullmatch(r"(?:go to |switch to |show me )?(?:the )?next tab(?: please)?|(?:switch|change) tabs?", low):
            return br, [{"key": "ctrl+tab"}], "Next tab"
        if re.fullmatch(r"(?:go to |switch to |go back to |show me )?(?:the )?(?:previous|last|other) tab(?: please)?|(?:go )?back a tab", low):
            return br, [{"key": "ctrl+shift+tab"}], "Previous tab"
    if not calc and answer(text) is not None:
        return None, [], "It's " + answer(text)
    if calc:
        if re.fullmatch(r"clear(?: it| that| the calculator)?", low):
            return calc, [{"key": "escape"}, {"key": "escape"}], "Cleared"
        m = calc_match(low)
        if m:
            a, op, b = digits(m.group(1)), OPS[m.group(2)], digits(m.group(3))
            if a is not None and b is not None:
                # Escape twice clears whatever is there (the key reads "AC" or "C" depending on the display).
                return calc, [{"key": "escape"}, {"key": "escape"}, {"press": calc_names(a + [op] + b + ["Equals"])}], None
    return by_hand(t, low, apps, can_open) if can_open is not None else None


if __name__ == "__main__":
    apps = ["Calculator", "Test Chrome"]
    yes = {"Open a new tab.": "cmd+t", "Could you open up a new tab for me?": "cmd+t", "New tab": "cmd+t",
           "Go back.": "cmd+[", "Okay, now open example.com.": "example.com", "Open YouTube.": "youtube.com",
           "Go to example dot com.": "example.com", "Pull up Gmail please.": "mail.google.com",
           "Can you do 12 times 12 for me?": "Multiply", "What's 81 divided by 9?": "Divide",
           "What's 2,112 minus 1,221?": "Subtract", "Reload the page.": "cmd+r", "Scroll down.": "down",
           "Clear it.": "escape", "Hey, open Wikipedia.": "wikipedia.org",
           "Open Wikipedia and search for red pandas.": "search=red+pandas", "Search YouTube for lo-fi beats.": "lo-fi+beats",
           "Google best pizza near me.": "q=best+pizza+near+me", "What seven times eight?": "Multiply",
           "What's eighty-one divided by nine?": "Divide", "Two thousand one hundred twelve minus twelve twenty-one": None, "Look up red pandas on Wikipedia.": "search=red+pandas",
           "Um, what's, what's fifteen, no, sixteen times three?": "'1', '6', 'Multiply', '3'",
           "What's 15? No, 16 times three?": "'1', '6', 'Multiply', '3'", "What is 7 times 8, sorry, 9 times 8": "'9', 'Multiply', '8'",
           "Scroll down a little.": "down", "Scroll up a bit.": "up", "Page down.": "down", "Scroll down again.": "down",
           "Next tab.": "ctrl+tab", "Go to the previous tab.": "ctrl+shift+tab"}
    no = ["Now multiply that by 3.", "Hey, we're getting there, big dog.",
          "Go to example.com and follow the more information link on it.", "Can you do 500 times 632 for me and then go to Wikipedia?",
          "What's 12 times 4, no, 5?", "Open the settings.", "Go back to the main agent.",
          "That was awesome, I went back to the main agent.", "Open my email and delete everything.", "Open a new tab and search for cats.",
          "Search for cats and then open the first one.", "Look up how to delete my account and do it.", "Scroll down to the reviews.", "Open the next tab with Gmail.",
          "Go back to the last tab I had open and close it."]
    bad = 0
    for t, want in yes.items():
        if want is None: continue
        r = match(t, apps)
        ok = r is not None and want in str(r[1])
        bad += not ok
        print("YES" if ok else "MISS", repr(t), r and r[1])
    for t in no:
        r = match(t, apps)
        bad += r is not None
        print("no " if r is None else "WRONG", repr(t), r and r[1])
    # With the hands that are kept ready (by_hand).
    can = ["Calculator", "TextEdit", "Google Chrome", "Safari", "Notes", "Mail", "Finder", "Microsoft Word", "Books", "System Settings", "FaceTime"]
    yes = {"Open calculator.": "Calculator", "Open text edit.": "TextEdit", "Go back to Chrome.": "Google Chrome", "Open up Word for me.": "Microsoft Word",
           "Launch Face Time.": "FaceTime", "Zoom in.": "cmd+=", "Zoom out a bit.": "cmd+-", "Reset the zoom.": "cmd+0", "Scroll to the top.": "top",
           "Go to the bottom of the page.": "bottom", "Scroll all the way down.": "bottom", "Select all.": "cmd+a", "Copy.": "copy", "Paste it here.": "paste",
           "Press enter.": "return", "Press tab three times.": "'tab'}, {'key': 'tab'}, {'key': 'tab'}]", "Press the down arrow twice.": "down", "Turn it down.": "down",
           "Set the volume to 40 percent.": "40", "Mute the sound.": "mute", "Pause the video.": "Pause", "Play.": "Play", "Skip the ad.": "Skip",
           "Click sign in.": "sign in", "Click on the save button.": "'save'", "Select Other.": "Other", "Tick bacon.": "'on': True", "Uncheck mushroom.": "'on': False",
           "Open my downloads.": "~/Downloads", "What time is it?": "[]", "What's today's date?": "[]", "Minimize the window.": "minimize", "Close this tab.": "cmd+w",
           "Reopen the closed tab.": "cmd+shift+t", "Bring that tab back.": "cmd+shift+t"}
    no = ["Open the book.", "Open my email.", "Open mail.", "Open settings.", "Undo that.", "Close the window.", "Delete it.", "Go back to the search results.",
          "Click the first one and then go back.", "Press Save and then close it.", "Copy that.", "Copy the second paragraph.", "Pause the music on Spotify and open Mail.",
          "Open Calculator and add 5 and 7.", "What time is it in Tokyo?", "What time is the meeting?", "Mute.", "Go to sleep.", "Make it bigger.", "Play the second video.",
          "Select all of the pictures and move them.", "Quit Chrome.", "Start a new document.", "Turn it off.", "Zoom in on the picture.", "Open Notes and write milk.", "Click it.",
          "Press that.", "Select it all and delete it.", "Close it.", "Send it."]
    for t, want in yes.items():
        r = match(t, ["Google Chrome", "TextEdit"], can)
        ok = r is not None and want in str(r[1])
        bad += not ok
        print("YES" if ok else "MISS", repr(t), r and r[1:])
    for t in no:
        r = match(t, ["Google Chrome", "TextEdit"], can)
        bad += r is not None
        print("no " if r is None else "WRONG", repr(t), r and r[1:])
    print("failures:", bad)
