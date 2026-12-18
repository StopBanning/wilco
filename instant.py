"""instant.py: simple requests the listener runs itself, with no AI turn (idea from freefall's local browser
shortcuts, MIT). A whole message has to match; anything else, or anything that leans on what came before ("multiply
that by 3"), goes to the agent as usual. The steps go through `vd do`, the same fence as the agent's own tool.

match(text, apps) -> (app, steps, said) or None
"""
import os
import re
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


def match(text, apps):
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
    return None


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
    print("failures:", bad)
