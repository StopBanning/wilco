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
# ---- the request itself, without how it is wrapped (25 Dec 2026). "Could you go back a page, please?", "Uh, can you, uh, go back?" and "Would you mind turning
# it up a little?" are "go back a page", "go back" and "turn it up a little". Of 1,050 ways to say 35 plain commands, as Sonnet wrote them down for thirty
# different people, 67 were known before this (release/speed/ways.py in the kit).
UH = re.compile(r"(?<![\w'])(?:u+h+m*|u+m+|erm+|hmm+)(?![\w'])[,.]*\s*", re.I)
SOFT = r"(?:(?:please|just|kindly|maybe|perhaps|possibly|now|quickly)\b,?\s+)*"
LEAD = re.compile(
    r"(?:hey|hi|hello|ok|okay|so|now|and|then|also|alright|all right|please|just|kindly|quickly|oh|well|actually|go ahead and|try to|try and|let's|let us)\b[,.!]?\s+"
    r"|(?:yeah|sorry|next|first|right(?!, click)),\s+|(?:wait|hang on|hold on|good|great|perfect|cool|thanks|thank you)[,.!]\s+"
    r"|(?:can|could|would|will) (?:you|we)\b,?\s+(?!(?:mind|be|do me)\b)" + SOFT + r"|do you think (?:you|we) (?:can|could)\s+"
    r"|(?:i'd|i would) (?:like|love|prefer)(?: (?:you|it if you))? to\s+|i (?:want|need)(?: you)? to\s+|i wanna\s+"
    r"|(?:(?:can|could|would|will) you )?be (?:so |very )?(?:kind|good|nice)(?: enough)?(?: as)? to\s+"
    r"|(?:(?:can|could|would|will) you )?be a (?:dear|love|star|sweetheart|pal|darling),? and\s+"
    r"|(?:(?:can|could|would|will) you )?do me a favou?r,?(?: and)?\s+|if you (?:can|could|would|will|don't mind)(?: please)?,?\s+", re.I)
MIND = re.compile(r"(?:can|could|would|will|do) you mind(?: please)?,?\s+" + SOFT + r"(?=\w+ing\b)", re.I)
TAIL = re.compile(r"(?:,?\s+(?:for me|please|now|right now|right away|straight away|real quick|quick|quickly|thanks(?: a lot| so much)?|thank you(?: very much| so much)?"
                  r"|then|okay|ok|for a (?:moment|second|sec|minute|bit)|a (?:moment|second|sec|minute)|if you (?:can|could|would|will|may|please|don't mind)"
                  r"|(?:can|could|would|will) you))*\s*[,.?!]*$", re.I)
ING = {}
for _v in ("go scroll move take bring get put make turn open close shut pause play stop start resume load reload refresh copy paste select highlight press click hit tap push zoom search look "
           "switch minimize minimise mute unmute skip show tell give launch restore reopen create raise lower increase decrease reduce google jump enlarge pop send run pull crank boost shrink set find").split():
    ING[(_v[:-1] if _v.endswith("e") else _v) + "ing"] = ING[_v + _v[-1] + "ing"] = _v
PAUSES = re.compile(r"(?<=\w)[,.!?]+\s+(?=\w)")


def polite(part):
    """"Thanks.", "Please.", "Okay?": nothing of the request."""
    return bare("x " + part) == "x"


def bare(text):
    t = UH.sub("", text.strip())
    for _ in range(8):
        m = LEAD.match(t) or MIND.match(t)
        if not m:
            break
        t = t[m.end():]
        w = re.match(r"\w+", t) if m.re is MIND else None
        if w:                                        # "Would you mind turning ..."
            t = ING.get(w.group().lower(), w.group()) + t[w.end():]
    return TAIL.sub("", t).strip()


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
        m = CALC.fullmatch(t) or CALC.fullmatch(re.sub(r"^what ", "what's ", words_to_digits(t)).replace(" ?", "").strip())
        return None if m and m.group(2) == "over" and not re.match(r"what|work|calc|comp|do ", t) else m      # "120 over 80." is a blood pressure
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
    low = bare(text).lower()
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
# is left to the AI, and so is everything the hands can't do for sure (two buttons of that name, nothing selected to copy), and what could mean two things.
PRESS_KEYS = {"enter": "return", "return": "return", "escape": "escape", "esc": "escape", "tab": "tab", "space": "space", "space bar": "space", "spacebar": "space",
              "up": "up", "down": "down", "left": "left", "right": "right", "page up": "pageup", "page down": "pagedown", "shift tab": "shift+tab"}
COMMANDS = {"c": {"copy": True}, "v": {"paste": True}, "a": {"key": "cmd+a"}}            # "Command C.", by people who know the keys
TIMES = {"once": 1, "twice": 2, **{w + " times": n for w, n in list(ONES.items())[2:11]}, **{str(n) + " times": n for n in range(2, 11)}}
BIT = (r"(?: (?:(?:just |only |by )?(?:a (?:little|tiny|wee|small)(?: bit)?|a bit|a notch|a touch|slightly|some)(?: (?:more|further))?|more|again|further|once(?: more)?|one more time|a lot(?: more)?))?")
WANT = r"(?:(?:can|could|may) i (?:have|get|see)|i(?:'d| would) like|i (?:want|need)|(?:give|get|show|bring|find|fetch) me|let me (?:see|have)|let's (?:see|have)|see|have)"
MEDIA = r"(?:(?: on)? (?:it|this|that|(?:the |this |that |my )?(?:video|music|song|movie|film|show|podcast|audio|clip|track)))?"
A_FILM = r"(?:the |this |that |my )?(?:video|movie|film|clip|show)"
PAUSE = ["Pause", "Pause (k)", "Pause keyboard shortcut k"]
PLAY = ["Play", "Play (k)", "Play keyboard shortcut k", "Resume"]
FULL = ["Full screen", "Full screen (f)", "Full screen keyboard shortcut f", "Enter full screen", "Enter full screen (f)"]
SMALL = ["Exit full screen", "Exit full screen (f)", "Exit full screen keyboard shortcut f"]
CAPTIONS = ["Captions", "Closed captions", "Subtitles", "Subtitles/closed captions", "Subtitles/closed captions (c)", "Subtitles/closed captions keyboard shortcut c", "Captions (c)", "CC"]
WRITING = r"(?:(?:the |this |that |all (?:of )?the )?(?:web ?page|page|text|writing|words|letters|lettering|print|font|type|web ?site|site)(?: size)?)"
A_FEW = r"(?:(?:a (?:little|tiny)(?: bit)?|a bit|much|even|a lot|slightly|some|way|far) )?"
THIS_TAB = r"(?:(?:this|that|the|my)(?: current| open)? )?(?:current |browser )*tab"
LAST_TAB = r"(?:the |that |my )?(?:(?:last|closed|recently|just) )*(?:browser )?tab"
WE_CLOSED = r"(?: (?:that )?(?:i|we)(?:'ve| have)? (?:just )?(?:closed|shut))"
KIND = re.compile(r" (?:button|link|tab|icon|option|menu)$")
CLICK = re.compile(r"(?:click|press|tap|hit|push|activate)(?: on)?(?: the)? (?!(?:it|that|this|them|those|these|there|here|on|in|up|down)$)(.+?)|give (?:the )?(.+?) a (?:click|press|tap)|(?:the )?(next)(?: button)?")
# "Click done when you've read it.", "Press the button next to Cancel.", "Click the first link.": no button is called that.
NO_NAME = re.compile(r",|\w[.!?]+ \w|\b(?:if|when|until|till|unless|whenever|that says|which says|labell?ed|next to|after (?:i|you|he|she|it|that|the|my)|on the (?:left|right|remote|top|bottom)|(?:under|below|above|beside|near) (?:the|that|this|it)|at the (?:top|bottom)|in the (?:corner|middle)|(?:twice|times))\b"
                     r"|^(?:first|second|third|fourth|fifth|last|top|bottom|left|right|blue|red|green|yellow|big|little|small|other|same)\b.* (?:link|button|one|video|result|item|picture|image|story|article|email|box|icon|tab)$"
                     r"|^(?:command|cmd|control|ctrl|shift|alt) |^(?:new tab|charges|the|a|an|my|button|link|box|both boxes|check ?box|one|ones|something|anything|anywhere|somewhere|nothing|outside|away|both|out|me|me up)$", re.I)
TICK = re.compile(r"(select|choose|pick|tick|check|untick|uncheck)(?: the)? (.+?)(?: box| check ?box| option)?")
# "Check my email.", "Pick up milk.", "Select the last paragraph.": no box to tick.
NO_BOX = re.compile(r"(?:all|everything|it|that|this|them|those|these|up|out|in|on|for|if|whether|with|again|my|your|his|her|their|what|how|when|who|where|why|whole|entire|every|some|one|lot|first|second|third|last|next|previous|weather|news|time|mail|email|text|word|words"
                    r"|line|sentence|paragraph|page)\b", re.I)
FOLDER = re.compile(r"(?:open(?: up)?|show me|pull up|bring up) (?:(?:the |my )?(downloads|documents|desktop|pictures|movies) folder|my (downloads|documents|pictures|movies))")
NEW = re.compile(rf"(?:(make|create|start|open|begin|add|set up|{WANT})(?: me)?(?: up)? )?(?:(?:a|an|one) )?(?:(another|one more|(?:brand )?new|blank|empty|fresh|clean)(?: blank| empty| new)? )?"
                 r"(document|doc|file|text file|page|note|message|email|e-mail|window|folder)(?: to (?:write|type) in)?")
SHOWN = re.compile(r"\b(?:see|show|find|fetch)\b|\bbring me\b|^(?:go|switch) to$")      # "Show me another document.": one that is there already


def new_one(m):
    """"Create a document.", "New note." and "I need a new folder.", not "Open a document." (which one?), "Add a file." (to a form) or "Show me new email."."""
    verb, new, what = m[1] or "", m[2], KINDS.get(m[3], m[3])
    if new in ("another", "one more") and SHOWN.search(verb):
        return False
    if re.fullmatch(WANT, verb):
        return new is not None and what != "message" and re.search(r"\b(?:a|an|another|one) ", m[0]) is not None
    return new is not None or (verb in ("make", "create", "start", "begin", "set up", "add") and m[3] not in ("page", "window") and (verb != "add" or what == "note") and (verb in ("make", "create") or " a " in m[0]))


KINDS = {"file": "document", "text file": "document", "doc": "document", "page": "document", "email": "message", "e-mail": "message"}

# ---- which app is meant. "Go back to the music.", "Start the clock." and "Open the news." aren't about an app, though there is one called so: most names of
# apps are everyday words. The hands also look whether something in the window is called that, and leave it to the AI then.
STRONG = r"open(?: up)?|launch|run|fire up|bring up|pull up|switch(?: back| over)? to|change to"
OPENS = re.compile(rf"(?:(?P<open>{STRONG})|(?P<want>{WANT})|(?P<go>go(?: back| over)? to|back to|(?:take|bring|get) me(?: back)? to)|(?P<start>start(?: up)?)) (?:(?P<whose>the|my) )?(?P<name>.+?)(?P<app> app| application| program)?(?: on (?:the|my) screen)?"
                   r"|(?P<put>put|pop) (?:(?P<whose2>the|my) )?(?P<name2>.+?)(?P<app2> app| application| program)? (?:up )?(?:on (?:the|my) screen|up)|(?P<bare>.+?)(?P<app3> app| application| program)?")
PROPER = {"safari", "chrome", "googlechrome", "firefox", "brave", "edge", "textedit", "calculator", "facetime", "finder", "spotify", "slack", "discord", "zoom", "whatsapp", "telegram", "notion", "excel", "powerpoint", "keynote",
          "photoshop", "illustrator", "imovie", "garageband", "vlc", "skype", "evernote", "dropbox", "onenote", "xcode"}
ALONE = {"safari", "chrome", "googlechrome", "firefox", "textedit", "calculator", "facetime", "spotify", "whatsapp", "powerpoint", "photoshop"}      # "Calculator.", and nothing more
MINE = {"calendar", "notes", "photos", "messages", "reminders", "contacts", "music", "stickies", "shortcuts", "podcasts"}            # "Open my calendar."
ONLY = {"calendar", "dictionary", "weather", "clock"}                                                                                # "Open the calendar."
# Said to the AI as often as to an app of that name.
VAGUE = {"mail", "maps", "phone", "files", "settings", "search", "home", "passwords"}


def letters(s):
    return re.sub(r"[^a-z0-9]", "", s.lower())


def app_called(said, names):
    """The app they mean: its name, however it is written ("text edit"), also without its maker's ("Chrome", "Word"). None: no app, or two."""
    want = letters(said)
    if not want:
        return None
    exact = [n for n in names if letters(n) == want]
    short = [n for n in names if letters(re.sub(r"^(?:google|microsoft|adobe|apple) |\.us$", "", n, flags=re.I)) == want]
    hits = exact or short
    return hits[0] if len(set(hits)) == 1 else None


def means_app(m, said, app, running):
    """Is it the app they mean, with these words around its name?"""
    if m["app"] or m["app2"] or m["app3"]:
        return True
    if said in VAGUE:
        return False
    own = letters(said) in PROPER or letters(app) in PROPER or re.search(r"[a-z][A-Z]|[0-9.]", app) is not None
    whose = m["whose"] or m["whose2"]
    if m["bare"]:
        return letters(said) in ALONE                # not "Notes."
    if own:
        return True
    if m["start"]:
        return False                                 # "Start the music."
    if " " in said:
        return True                                  # "Voice Memos", "App Store"
    if m["go"]:
        return whose is None and app in running      # "Go back to Notes."
    if m["want"] or m["put"]:
        return whose == "my" and said in MINE        # "Show me my photos."
    return whose is None or said in (MINE if whose == "my" else ONLY)


def clock(now=None):
    now = now or time.localtime()
    return "It's %d:%02d %s" % ((now.tm_hour + 11) % 12 + 1, now.tm_min, "AM" if now.tm_hour < 12 else "PM")


def date(now=None):
    now = now or time.localtime()
    return "It's %s, %s %d" % (time.strftime("%A", now), time.strftime("%B", now), now.tm_mday)


def to_press(t):
    """What they want pressed, when that is all they say: "Click Sign in." -> ("Sign in", None). The second is for a box: ticked or not."""
    if re.search(r"\bthen\b", t.lower()):             # "Click Save and then go back.": two things
        return None
    m = re.fullmatch(CLICK.pattern, t, re.I)
    name = m and next(g for g in m.groups() if g)
    if name and name.lower() not in PRESS_KEYS and len(name.split()) <= 8 and not NO_NAME.search(name):
        return name, None
    m = re.fullmatch(TICK.pattern, t, re.I)
    if m and len(m.group(2).split()) <= 8 and not NO_BOX.match(m.group(2)) and not NO_NAME.search(m.group(2)):
        return m.group(2), m.group(1).lower() not in ("untick", "uncheck")
    return None


def by_hand(t, low, apps, can_open):
    """All of it is for the window in front of them, so none of it says which app would do instead ("or"): with one in front that Wilco may not use (a password
    manager), "Close this tab." closed one of the browser behind it."""
    def full(*patterns):
        return next(filter(None, (re.fullmatch(p, low) for p in patterns)), None)
    web = {"need": "browser"}
    if full(r"(?:what time is it|(?:what's|what is) the time|(?:do you have|have you got|got|tell me|read me|say|give me) the time|(?:the )?current time|time|(?:(?:tell me|do you know|say) )?what time it is|how late is it)(?: right)?"):
        return None, [], clock(), {}
    if full(r"(?:(?:what's|what is|tell me|say) )?(?:the date(?: today)?|today's date)|(?:what's|what is) today|(?:what day|what date) is (?:it|today|it today)|(?:what's|what is) the day today"):
        return None, [], date(), {}
    m = full(r"(?:(?:(?:scroll|go|jump|skip|move|get)(?: back)?|(?:take|bring|get|send) (?:me|us)(?: back)?) )?(?:(?:right|straight|all the way|back|up|down) )*(?:to )?(?:the )?(?:very |absolute )?"
             r"(top|bottom|(?:beginning|start|end)(?= of))(?: part)?(?: of (?:the |this |my )?(?:web ?page|page|window|document|list|article|file|screen|web ?site|site|text|email|letter))?",
             r"scroll (?:(?:right|straight|all the way|back|up|down) )*to the (?:very )?(beginning|start|end)", r"page (top|bottom)",
             r"(?:(?:scroll|go|move) )?(?:all the way|right|fully) (up|down)(?: to the (?:top|bottom))?")
    if m:
        end = {"up": "top", "beginning": "top", "start": "top", "down": "bottom", "end": "bottom"}.get(m[1], m[1])
        return None, [{"scroll": end}], "At the " + end, {}
    m = full(r"zoom(?: (?:the )?page)? (in|out)" + BIT, r"zoom(?: (?:the )?page)? (in|out) closer|zoom (?:in )?(closer)|zoom further (out)|(increase|decrease|reduce) the (?:zoom|magnification)", r"zoom way (in|out)")
    if m:
        way = "out" if next(g for g in m.groups() if g) in ("out", "decrease", "reduce") else "in"
        return None, [{"zoom": way}], "Zoomed " + way, web              # a map's own button, if there is one: else the page
    m = full(rf"(?:make|get) {WRITING} (?:look )?{A_FEW}(bigger|larger|smaller)(?: again)?", rf"(enlarge|magnify|increase|shrink|reduce|decrease) (?:the size of )?{WRITING}",
             rf"{WRITING}(?:'s| is| are) {A_FEW}too (small|tiny|little|big|large)(?: for me)?(?: to read)?", rf"i (?:want|need) {WRITING} {A_FEW}(bigger|larger|smaller)")
    it = None if m else full(rf"(?:make|get) (?:it|this|that|everything) (?:look )?{A_FEW}(bigger|larger|smaller)(?: again)?", rf"{A_FEW}(bigger|larger|smaller)", r"(enlarge|magnify|shrink) (?:it|this|that)")
    if m or it:
        said = (m or it)[1]
        way = "out" if said in ("smaller", "shrink", "reduce", "decrease", "big", "large") else "in"
        # "it" may be a picture, a video or the words being written, and so may "the font": the hands look
        return None, [{"zoom": way, **({"page": True} if m else {}), **({} if m and re.search(r"\b(?:web ?)?(?:page|site)\b", low) else {"it": True})}], "Zoomed " + way, web
    if full(r"reset (?:the )?zoom|zoom (?:back )?to (?:normal|100(?: ?%| percent)?)|zoom (?:back )?normal|(?:the )?(?:actual|normal|original|default) (?:size|zoom)|(?:go )?back to (?:the )?(?:normal|original) (?:size|zoom)"):
        return None, [{"key": "cmd+0"}], "Back to normal size", web
    # A tab comes back ("Reopen the tab."), so this needs no yes, whoever does it. In any other app the same key closes the window: not here.
    if full(rf"(?:close|shut|exit|remove|kill|lose|get rid of|dismiss)(?: down)? {THIS_TAB}(?: (?:that )?(?:i'm|i am) (?:on|in|at|looking at|reading))?(?: down)?|tab close|(?:i'm|i am) (?:done|finished) with (?:this|the) tab"):
        return None, [{"key": "cmd+w"}], "Closed the tab", web
    if full(rf"(?:re-? ?open|restore|recover|un-? ?close|bring back)(?: up)? {LAST_TAB}{WE_CLOSED}?(?: again| back)?", rf"(?:bring|get|put|give me) {LAST_TAB}{WE_CLOSED}? back", rf"open (?:the |that |my )?(?:last )?closed tab(?: again)?|(?:get|bring|give|show) me (?:back )?(?:the |that |my )?(?:last |recently |just )+closed (?:browser )?tab|open {LAST_TAB}{WE_CLOSED}(?: again)?",
            r"undo (?:the )?(?:close tab|tab close|closing (?:the|that|my) tab)"):
        return None, [{"key": "cmd+shift+t"}], "The tab is back", web
    if full(r"minimi[sz]e(?: (?:it|this|that|(?:the|this|my)(?: current)? window))?|mini mi[sz]e|put (?:this|the|my) window (?:away|in the dock)|send (?:it|this|(?:this|the) window) to the dock|collapse (?:this|the) window"):
        return None, [{"window": "minimize"}], "Minimized", {}
    if full(r"(?:select|highlight|choose) (?:all(?: (?:of (?:it|this|that|the text)|(?:the |this )?text))?|everything(?: here| on (?:the|this) page)?|it all|(?:the|this) (?:lot|(?:whole|entire) (?:thing|lot|page|document|text)))|do a select all"):
        return None, [{"key": "cmd+a"}], "Everything is selected", {}
    if full(r"copy(?: (?:it|this|these|those|(?:the )?(?:selection|selected text|highlighted text)|what(?:'s| is) (?:selected|highlighted)|(?:what|the text|the bit) i(?:'ve| have)?(?: just)? (?:selected|highlighted)))?(?: to (?:the |my )?clipboard)?|do a copy|put (?:it|this|that) (?:on|in|onto) (?:the|my) clipboard"):
        return None, [{"copy": True}], "Copied", {}
    if full(r"paste(?: (?:it|this|that|(?:what|the (?:thing|text)) i(?:'ve| have)?(?: just)? copied|the clipboard|the text))?(?: here| in(?: here| there)?| there)?|do a paste"):
        return None, [{"paste": True}], "Pasted", {}
    m = full(r"(?:press |hit |type )?(?:command|cmd) ([a-z])")
    if m and m[1] in COMMANDS:
        return None, [COMMANDS[m[1]]], {"c": "Copied", "v": "Pasted", "a": "Everything is selected"}[m[1]], {}
    m = full(r"(press|hit|push|tap|strike|do|use)(?: (the|a|an|one))?(?: (?:button|key))? (.+?)( arrow)?( key| button)?(?: on (?:the|my) keyboard)?(?: (%s))?" % "|".join(TIMES), r"()()(enter|return|escape|esc|tab|space bar|spacebar|(?:up|down|left|right)(?= arrow))( arrow)?( key)?()")
    arrow = m and m[3] in ("up", "down", "left", "right")                # "Press up." and "Press the left button." may be about something else
    if m and m[3] in PRESS_KEYS and (m[4] or m[5] == " key" if arrow else m[5] or not (m[3] == "tab" and (m[2] == "the" or not m[1])) and not (m[3] == "return" and not m[1])):
        return None, [{"key": PRESS_KEYS[m[3]]}] * TIMES.get(m[6], 1), "Pressed " + m[3] + (" " + m[6] if m[6] else ""), {}
    m = full(r"(?:turn|crank|pump) (?:it|that|(?:the )?(?:volume|sound|audio|music|video)) (up|down)" + BIT, r"(?:(?:turn|bring|put) )?(?:the )?(?:volume|sound|audio) (up|down)" + BIT, r"(?:(?:turn|crank|pump|bring) )?(up|down) (?:with )?the (?:volume|sound|audio|music)" + BIT,
             r"(increase|raise|boost|lower|reduce|decrease|drop) the (?:volume|sound)" + BIT, rf"(?:(?:make|play) (?:it|that|this|the (?:\w+)) )?{A_FEW}(louder|quieter|softer)", r"(higher|lower|more|less) volume|volume (higher|lower)", r"(?:not so|less|it's too|that's too|too) (loud|noisy)")
    if m:
        way = "up" if next(g for g in m.groups() if g) in ("up", "increase", "raise", "boost", "louder", "higher", "more") else "down"
        return None, [{"volume": way}], "Volume " + way, {}
    # "Mute my audio." is for the AI: in a call the button for the microphone is called so.
    m = full(r"(un)?mute (?:the |my )?(?:sound|volume|computer|mac)", r"(un)?mute the audio", r"(?:turn |switch )?(?:the )?(?:sound|audio) (on|off)|(?:turn|switch) (on|off) the (?:sound|audio)")
    if m:
        on = m[0].startswith("unmute") or "on" in m.groups()
        return None, [{"volume": "unmute" if on else "mute"}], "Sound on" if on else "Sound off", {}
    m = re.fullmatch(r"(?:(?:set|turn|put|bring) )?(?:the )?volume(?: up| down)? (?:to |at )(\d{1,3})(?: ?%| percent)?", words_to_digits(low) if low.startswith(("set", "turn", "put", "bring", "the volume", "volume")) else "")
    if m and int(m[1]) <= 100:
        return None, [{"volume": m[1]}], "Volume " + m[1], {}
    # A player's button says what it is about to do, so "Pause" is only there while something plays.
    if full(r"(?:(?:press|hit|click) )?(?:pause|freeze)" + MEDIA, rf"(?:stop|hold) {A_FILM}|stop (?:the )?(?:music|song|playing|playback)(?: {A_FILM})?|put (?:it|this|that|{A_FILM}) on pause"):
        return None, [{"tap": PAUSE}], "Paused", {}
    if full(r"(?:(?:press|hit|click) )?(?:play|resume|unpause|un-pause|(?:continue|keep|start) playing)" + MEDIA, rf"(?:start|continue|carry on)(?: with)? {A_FILM}(?: again)?|take (?:it|this|{A_FILM}) off pause|let (?:it|{A_FILM}) (?:play|run)"):
        return None, [{"tap": PLAY}], "Playing", {}
    if full(r"skip(?: the| this| that)? ad(?:vert)?s?"):
        return None, [{"tap": ["Skip", "Skip ad", "Skip ads"]}], "Skipped it", {}
    if full(rf"(?:(?:go|enter|turn on|switch to|make (?:it|this|{A_FILM})|(?:put|open|watch) (?:it|this|{A_FILM}) (?:in|on|into)|(?:expand|blow up) (?:it|{A_FILM}) to|(?:expand|blow) (?:it|{A_FILM}) up to) )?(?:the )?full ?-?screen(?: mode)?(?: (?:on|this|{A_FILM}|this {A_FILM}))?",
            rf"make (?:it|this|{A_FILM}) fill the (?:whole |entire )?screen|fill the (?:whole )?screen(?: with (?:it|{A_FILM}))?|maximi[sz]e {A_FILM}|(?:stretch|spread) {A_FILM} (?:over|across|to) the (?:whole|full|entire) screen|{A_FILM} full ?-?screen"):
        return None, [{"tap": FULL}], "Full screen", {}
    if full(r"(?:exit|leave|close|quit|end|stop|turn off|(?:get|go|come) out of) (?:the )?full ?-?screen(?: mode)?"):
        return None, [{"tap": SMALL}], "Out of full screen", {}
    m = full(rf"(?:(?:turn|switch|put) (on|off)|(show|display|add|activate|enable|start|hide|remove|disable|stop|{WANT}))(?: the| some)? (?:closed )?(?:captions?|captioning|subtitles?)(?: (?:on|for) {A_FILM})?",
             r"(?:turn |switch |put )?(?:the )?(?:closed )?(?:captions?|subtitles?) (on|off|up)", r"(no )?(?:closed )?(?:captions|subtitles)")
    if m:
        on = not {"off", "hide", "remove", "disable", "stop", "no "} & {g for g in m.groups() if g}
        return None, [{"tap": CAPTIONS, "on": on}], "Captions " + ("on" if on else "off"), {}
    m = FOLDER.fullmatch(low)
    if m and any(n.lower() == "finder" for n in can_open):
        where = (m[1] or m[2]).capitalize()
        return None, [{"open": "~/" + where}], where + " is open", {}
    m = NEW.fullmatch(low)
    if m and new_one(m):
        return None, [{"make": KINDS.get(m[3], m[3])}], "New " + m[3], {}
    m = OPENS.fullmatch(low)
    said = m and (m["name"] or m["name2"] or m["bare"])
    app = said and app_called(said, can_open)
    if app and means_app(m, said, app, apps):
        return None, [{"open": app}], app + " is open", {"free": said}
    what = to_press(t)
    if what:
        name, on = what
        names = [name] + ([KIND.sub("", name)] if KIND.search(name.lower()) else [])
        return None, [{"tap": names, **({} if on is None else {"on": on})}], "Pressed {label}" if on is None else "{label} is %s" % ("ticked" if on else "not ticked"), {}
    return None


# "Search for salt and pepper." is one thing to look for, "Search for wheelchairs and open the first one." is two to do.
GOES_ON = re.compile(r"\bthen\b|(?:\band\b|[,.?!]) (?:also |please |now |just )?(?:open|click|press|tap|hit|select|choose|pick|tell|read|show|give|find|go|get|play|pause|scroll|zoom|copy|paste|type|write|"
                     r"add|save|send|buy|order|put|make|create|close|switch|turn|check|look|see|let|compare|sort|filter|summari[sz]e|explain|describe|count|list|download|print|share|email|search|google|"
                     r"start|stop|bring|take|move|drag|enter|fill|submit|book|reserve|call|text|message|watch|listen|remember|remind|set|use|try|run|delete|remove|clear|highlight|translate|"
                     r"which|what|who|how|where|when|why|is|are|do|does|can|could|will|would|i|you|we|it|that|this|if|so)\b|\band$")
PARTS = re.compile(r"(?<=[.?!])\s+(?:(?:and then|and|then),?\s+)?|,?\s+(?:and then|and|then),?\s+|,\s+(?!(?:please|thanks|thank you|okay|ok|now|right|if you|for me)\b)(?=[^\s,]+ [^\s,])", re.I)
# Another tab, another window, another app is in front after these; and these are about the one they see now.
MOVES_ON = {"cmd+t", "ctrl+tab", "ctrl+shift+tab", "cmd+shift+t", "cmd+w"}
ABOUT_THIS = {"cmd+w", "cmd+[", "cmd+]", "cmd+r"}


def one_by_one(text, known):
    """"Open TextEdit and make a new document.": two or three plain commands in one sentence, as [(words, hit, all from there on)]. None when even one
    of them isn't plain (`known` gives the hit of one): then the AI gets the whole sentence."""
    out, at, twice = [], 0, False
    for m in [*PARTS.finditer(text), None]:
        part = text[at:m.start() if m else len(text)].strip()
        if m is None and out and part and polite(part):             # "Go back and scroll down. Thank you."
            break
        hit = part.strip(" .,?!") and known(part)
        # An answer (a sum, the time) only comes last: the next one would talk over it.
        if not hit or len(out) == 3 or (m and (not hit[1] or hit[2] is None)):
            return None
        if out and hit[1]:
            was, word = out[-1][1][1], bare(part).lower()
            # "Open Wikipedia and close this tab.": the one they were on, or the new one?
            if hit[1][0].get("key") in ABOUT_THIS and any(s.get("key") in MOVES_ON or {"make", "window", "open"} & set(s) for _, h, _ in out for s in h[1]):
                return None
            # "Volume up. Up.", "Next tab. Next.": more of the same, and no scrolling and no button
            if word in ("up", "down", "back", "forward", "forwards", "backwards", "next", "top", "bottom") and not (word in ("up", "down") and "scroll" in was[0]):
                return None
            # "Back. Go back.", "That's too big, make it smaller.": one wish, said twice. "Scroll down. Down." is two, and what is said the same way three times is meant three times.
            before = bare(out[-1][0]).lower(); more = next((k for k in ("scroll", "volume", "zoom") if k in was[0]), None)
            if word != before and (was[0][more] == hit[1][0].get(more) and re.search(r"\btoo\b", before) if more else hit[1] == was):
                at, twice = m.end() if m else 0, True
                continue
        out.append((part, hit, text[at:].strip()))
        at = m.end() if m else 0
    if len(out) < 2 and not twice:
        return None
    # "Open a new tab and go to Wikipedia.": that opens one anyway, and a search in a new tab is one of the web.
    i = 0
    while i + 1 < len(out):
        words, hit, rest = out[i + 1]
        web = hit[1] and hit[1][0].get("else", hit[1])
        if out[i][1][1] == [{"key": "cmd+t"}] and web and web[0] == {"key": "cmd+t"} and len(web) > 1:
            both = out[i][2][:len(out[i][2]) - len(rest)] + words
            out[i:i + 2] = [(both, (hit[0] or (hit[3] or {}).get("or"), web, hit[2].replace("{label}", "the web")), out[i][2])]
        elif "make" in out[i][1][1][0] and web and web[0] == {"key": "cmd+t"}:
            return None                          # "Open a new window and go to Wikipedia.": in that window's own empty tab. The AI sees it
        i += 1
    return out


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


def in_app(hit, app):
    """The next one after "Open Notes and ...": for that app, also while it is still on its way to the front. What only a browser does stays as it is."""
    o = order(hit) if hit[1] else {}
    if "search" in (hit[1] or [{}])[0] and not browser_of([app]):      # "Open Notes and search for biopsy.": in there, or else the AI. Never on the web
        return None, [{"search": hit[1][0]["search"], "wait": 2}], hit[2], {"to": app}
    return (*hit[:3], {"to": app}) if o and not {"in", "need", "to"} & set(o) and not {"open", "volume"} & set(hit[1][0]) else hit


def may_answer(hit, text):
    """Could it be the answer to what the AI has just asked? "Select the blue one.", "The top.", "YouTube.", and "Turn it down." about an invitation. Not
    "Scroll down.", which only changes how the window is looked at, and not "Open a new tab."."""
    low = bare(text).lower()
    if len(low.split()) < 2:
        return hit[2] is not None and answer(text) is None
    if not hit[1] and answer(text) is None:
        return not low.startswith(("what", "tell"))      # "The date.", to "Which column shall I sort by?"
    looks = all("scroll" in s or "volume" in s or "zoom" in s or s.get("key") == "cmd+0" for s in hit[1]) and (not hit[1] or re.search(r"scroll|zoom|volume|sound|mute", low))
    return len(hit) > 3 and not looks


# What does no harm when there is more to come: "Scroll down" ... "to the reviews." The others can't be taken back, or become something else: "Close the tab" ...
# "with the recipe", "Paste it" ... "in the subject line", "Press enter" ... "twice", "Select everything" ... "and delete it". They wait until the sentence is over.
SAFE_KEYS = {"cmd+t", "cmd+[", "cmd+]", "cmd+r", "cmd+0", "ctrl+tab", "ctrl+shift+tab", "cmd+shift+t"}


def can_go_early(hit, text):
    if hit[2] is None or answer(text) is not None:   # a sum
        return True
    if len(bare(text).split()) < 2:                  # "Scroll." ... "Down.", "Back." ... "To the top."
        return False
    return len(hit) < 4 or bool(hit[1]) and all({"scroll", "zoom", "open", "make", "search", "volume", "window"} & set(s) or s.get("key") in SAFE_KEYS for s in hit[1])


def shows(hit):
    """They see that it was done: the window looks different, or it gets louder."""
    return bool(hit[1]) and hit[2] is not None and not any("copy" in s for s in hit[1])


def goes_on(hit, low):
    """"A little more." after a scroll, "Again." after "Press tab.": is there more of what was done last?"""
    more = all("scroll" in s or "zoom" in s or s.get("volume") in ("up", "down") for s in hit[1])
    if any(w in low and not any(w in s for s in hit[1]) for w in ("scroll", "zoom")):      # "Zoom in." ... "Keep scrolling.": not more of that
        return False
    same = all(("tap" in s and "on" not in s) or s.get("key") in ("tab", "left", "right", "up", "down", "pageup", "pagedown", "ctrl+tab", "ctrl+shift+tab", "cmd+[", "cmd+]") for s in hit[1])
    return bool(hit[1]) and (more or (same and re.search(r"\bagain\b|once more", low) is not None))


GO = r"(?:go|move|switch|flip|jump|skip|change)"
TO_IT = rf"(?:(?:(?:{GO}|show me|take me|bring me|get|give me|open|pull up|bring up)(?: me)?(?: over| on| across| along| up| back)?(?: to)?) )?"
OVER = r"(?:(?:over|across|along) )?"
SITE = re.compile(rf"(?:open(?: up)?|(?:go|head|jump|hop|pop)(?: over)?(?: to| on| onto)|visit|browse(?: to)?|navigate to|pull up|bring up|load(?: up)?|(?:take|bring|get) me(?: over)?(?: to| on| onto)|{WANT})(?: up)? (.+)|(?:put|bring|get|pull) (.+?) (?:up|on)(?: (?:the|my) screen)?|(.+)")
FAMOUS = {"youtube", "gmail", "wikipedia", "netflix", "facebook", "instagram", "reddit", "github", "amazon"}                      # "YouTube.", and nothing more
SEARCHED = "youtube|wikipedia|google|amazon|reddit|github"
# "Search my email for the invoice.", "Search for the invoice in my email.", "Search this.": not the web.
ELSEWHERE = re.compile(r"\b(?:in|on|through|inside) (?:my|the|this|that|these|those|here|mail|photos|notes|messages|finder|files|spotify|music|maps)\b|,? but\b|^(?:bar|box|button|field|results?|engine)$|^(?:me|us|you|your|his|her|their|our|my|this|that|these|those|it|them|again|here|there|in|on|through|for|and|the (?:page|web|internet|site|document|list|file|mail|computer|mac))\b", re.I)


# "And search YouTube for", and then nothing came: the search isn't all there ("vitamin A" is).
CUT_OFF = re.compile(r"(?:^|\s)(?:for|the|an|of|to|and|or|with|in|on|at|from|by|about|my|your|than)$|^(?:a|some)$|\b(?:for|of|to|and|or|with|in|on|at|from|by|about) a$")


def plainly(t, apps, can_open=None):
    """One plain request, already bare."""
    low = t.lower()
    br, calc = browser_of(apps), calc_of(apps)
    full = lambda *patterns: next(filter(None, (re.fullmatch(p, low) for p in patterns)), None)
    if br:
        m = full(rf"(?:(open(?: up)?|make|create|add|start|pull up|bring up|get|go to|switch to|{WANT}) (?:me )?(?:up )?)?(?:(a|an|another|one more|one) )?(?:(new|fresh|blank|empty|clean)(?: new| blank| empty)? )?(?:browser |page |web )?tab(?: up| open)?(?: (?:in|on) (?:the |my )?(?:browser|chrome|safari))?")
        if m and (m[3] or (not SHOWN.search(m[1] or "") and (m[2] in ("another", "one more") or (m[1] and m[2] in ("a", "an"))))):
            return br, [{"key": "cmd+t"}], "Opened a new tab"
        if full(r"(?:(?:go|take me|bring me|navigate|browser) )?(?:back|backwards?)(?: (?:(?:a|one|1) (?:page|step|screen)|one))?(?: to the (?:previous|last) (?:page|site|website|screen))?(?: in (?:the|my) browser)?", r"(?:a|one|1) page back(?:wards?)?", r"return to the (?:previous|last) page",
                r"(?:move|step) (?:back|backwards?)(?: (?:a|one|1) page| to the (?:previous|last) (?:page|site|website)| in (?:the|my) browser)+"):      # "Step back." is for whoever pushes the wheelchair
            return br, [{"key": "cmd+["}], "Went back"
        if full(r"(?:(?:go|take me|bring me|navigate|browser) )?forwards?(?: (?:(?:a|one|1) (?:page|step|screen)|one))?(?: to the next page)?(?: again)?(?: in (?:the|my) browser)?", r"(?:a|one|1) page forwards?",
                r"(?:move|step) forwards?(?: (?:a|one|1) page| to the next page| in (?:the|my) browser)+"):
            return br, [{"key": "cmd+]"}], "Went forward"
        if full(r"(?:re-? ?load|refresh)(?: (?:(?:the|this|that|my)(?: (?:web ?page|page|site|web ?site|tab|browser))?|it|page))?(?: again| once more)?", r"load (?:it|this|that|(?:the|this|that) (?:web ?page|page|site|web ?site))(?: up)? (?:again|once more|once again|one more time)",
                r"(?:page|browser) (?:reload|refresh)|(?:do|give (?:it|(?:the|this) page)) a (?:quick )?(?:reload|refresh)|(?:hit|press|click) (?:the )?(?:refresh|reload)(?: button)?"):
            return br, [{"key": "cmd+r"}], "Reloaded the page"
        # Searches: "search for X", "google X", "search YouTube for X", "open Wikipedia and search for X".
        m = full(rf"(?:open(?: up)? |go to |pull up |bring up |visit )({SEARCHED})(?:[.,]? (?:and then|and|then)|\.) (?:search(?: it)? for|look up|find) (.+)", rf"search (?:on |through )?({SEARCHED}) for (.+)")
        if m:
            where, what = m[1], m[2]
        else:
            m = full(rf"(?:search|look up|google|(?:do|run) a (?:quick )?search)(?: for)? (.+?) on ({SEARCHED})")
            what, where = (m[1], m[2]) if m else (None, None)
        own = None
        if not m:
            m = full(r"(?:(?:do|run) a (?:quick )?)?(?:google )?(?:web )?search (?:google |the web |the internet |online )?(?:for|up|about) (.+)", r"(?:google|look up(?! (?:at|from|to|towards?|over|behind|under|into|out|when|while|if)\b)) (.+)", r"search (.+)", r"search (?:this (?:site|page|website)|here) for (.+)")
            what, where = (m[1], "google") if m else (None, None)
            if what and re.match(r"(?:(?:do|run) a (?:quick )?)?search (?!google|the web|the internet|online|up |about )", low):
                own = re.fullmatch(r"(?:(?:do|run) a (?:quick )?)?search (?:(this (?:site|page|website)|here) )?(?:for )?(.+?)(?: (on this (?:site|page|website)|here))?", t, re.I)
                what = own[2].lower() if not re.match(r"(?:(?:do|run) a (?:quick )?)?search (?:the|a|an) ", low) else None      # "Search the drawer."
        # "Search for red pandas. The weather is nice.": a second sentence is no part of the search ("St. Louis" is).
        if what and len(what.split()) <= 8 and not GOES_ON.search(what) and not ELSEWHERE.search(what) and not CUT_OFF.search(what) and not re.search(r"\w{4}[.!?]+\s+\w", what):
            q = quote_plus(what.strip())
            url = {"youtube": f"youtube.com/results?search_query={q}", "wikipedia": f"en.wikipedia.org/w/index.php?search={q}",
                   "google": f"google.com/search?q={q}", "amazon": f"amazon.com/s?k={q}",
                   "reddit": f"reddit.com/search/?q={q}", "github": f"github.com/search?q={q}"}[where]
            web = [{"key": "cmd+t"}, {"key": "cmd+l"}, {"type": "Address and search bar", "text": url}, {"key": "return"}]
            if own and can_open is not None:      # with a page open that has a search box of its own, that one is meant; "Google ..." is always the web
                here = re.sub(r"^(?:the|an?|some) (?=\S+ \S)", "", own[2].strip(), flags=re.I)      # a map finds no "the Golden Gate Bridge"
                return None, [{"search": here, **({} if own[1] or own[3] else {"else": web})}], "Searched {label} for " + here, {"or": br, "in": "browser"}
            if not (own and (own[1] or own[3])):
                return br, web, f"Searched {where.capitalize()} for {what.strip()}"
        m = SITE.fullmatch(low)
        site = m and site_of(m[1] or m[2] or m[3])
        if site and (not m[3] or m[3] in FAMOUS or site == m[3]) and not (can_open and low.startswith("open") and m[1] and m[1] not in VAGUE and app_called(m[1], can_open)):
            return br, [{"key": "cmd+t"}, {"key": "cmd+l"}, {"type": "Address and search bar", "text": site},
                        {"key": "return"}], f"Opened {site}"
    # 18 Dec: "a little", "more", "again" and "page down" went to the AI (6 to 9 s) for a one-step scroll.
    m = full(r"(?:(?:keep|continue) )?scroll(?:ing)?(?: (?:it|this|(?:the|this) (?:web ?page|page|screen|window)))?(?: (?:further|on|back))?(?: (down|up)(?:wards?)?)?(?: (?:the|this) page)?(?: (?:a|one)(?: more)? (?:page|screen))?" + BIT,
             r"(?:page|go|move|keep going|carry on)(?: further| back)? (down|up)(?: (?:the|this) page)?(?: (?:a|one)(?: more)? (?:page|screen))?" + BIT, r"(?:move|slide|bring) (?:the|this) page (down|up)" + BIT, r"make (?:the|this) page (?:go|scroll|move) (down|up)" + BIT,
             r"(?:(?:a (?:little )?bit|a little|further) )?(down|up)" + BIT, r"scroll (lower|higher)")
    if m:
        app, way = br or (apps[0] if apps else None), {"up": "up", "higher": "up"}.get(m[1], "down")
        if app:
            return app, [{"scroll": way}], f"Scrolled {way}"
    if br:
        m = full(rf"{TO_IT}(?:the )?(next|following|previous|prior|last|other|preceding) (?:browser |open )?tab(?: along| over| up| across)?", rf"(?:{GO} )?{OVER}(?:one|a|1) tab {OVER}(?:to the )?(right|left|forwards?|back|backwards|on)",
                 rf"{TO_IT}(?:the )?(?:tab (?:to|on) the (right|left)|(right|left)[- ]hand tab|(right|left) tab)", rf"{TO_IT}the tab (after|before) (?:this(?: one)?|it)", r"tab (right|left)", r"(?:switch|change|flip) (tabs?)", r"(?:go |flip |move )?(back) a tab")
        if m and not re.match(r"(?:open|give me|pull up|bring up) (?:up )?(?:the )?last", low):      # that may be the one that was closed
            if next(g for g in m.groups() if g) in ("next", "following", "right", "forward", "forwards", "on", "after", "tab", "tabs"):
                return br, [{"key": "ctrl+tab"}], "Next tab"
            return br, [{"key": "ctrl+shift+tab"}], "Previous tab"
    if not calc and answer(t) is not None:
        return None, [], "It's " + answer(t)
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


# ---- few words, in any order (25 Dec): "Tab, close it.", "Page bigger.", "Volume, up.", "Everything, select.". For somebody who is short of breath or tired
# every word costs something, and none of it needs an AI. Each line: words of which one has to be there (a group per blank-separated set, "|" between the
# choices), the words that may be there too, and what it does. One word that is in neither list, and the sentence is for the AI: "Close the other tab.".
FEW = [
    ("tab closed|reopen|undo|restore|unclose", "the that my last it want need get bring back again oops i just one open closing close recently return a", {"key": "cmd+shift+t"}, "The tab is back", 1),
    ("tab close|shut|kill|exit|dump|x", "this the it down my current browser that now out", {"key": "cmd+w"}, "Closed the tab", 1),
    ("tab next|right|forward|forwards|following|after", "the one this go show to a me move over hand browser on", {"key": "ctrl+tab"}, "Next tab", 1),
    ("tab previous|before|left|backward|backwards|prior", "the one this go show to a me move over hand browser on", {"key": "ctrl+shift+tab"}, "Previous tab", 1),
    ("tab new|another|open|add|create|blank|fresh|make", "browser a one need want up get me empty page some", {"key": "cmd+t"}, "Opened a new tab", 1),
    ("reload|refresh", "the page this it one site tab browser website do a again hit quick it's stuck frozen screen my", {"key": "cmd+r"}, "Reloaded the page", 1),
    ("load|loading again|fresh", "the page this it try once site website a", {"key": "cmd+r"}, "Reloaded the page", 1),
    ("back page", "go a one the up browser take me to step web", {"key": "cmd+["}, "Went back", 1),
    ("forward|forwards|ahead page", "go a one the browser take me to step web", {"key": "cmd+]"}, "Went forward", 1),
    ("full|whole|entire screen", "make the video it go put this on in to mode big fill movie film show size a into player open", {"tap": FULL}, "Full screen", 0),
    ("fullscreen", "make the video it go put this on in to mode", {"tap": FULL}, "Full screen", 0),
    ("captions|caption|subtitles|subtitle|cc off|hide|no|remove|disable|stop", "the turn closed of get rid video on them switch take", {"tap": CAPTIONS, "on": False}, "Captions off", 0),
    ("captions|caption|subtitles|subtitle|cc", "on the turn show want video put closed some need give me add for with switch i words read", {"tap": CAPTIONS, "on": True}, "Captions on", 0),
    ("top", "go scroll page the of all way up very show back to jump skip take me right web site list", {"scroll": "top"}, "At the top", 0),
    ("bottom", "go scroll page the of all way down very show to jump skip take me right web site list", {"scroll": "bottom"}, "At the bottom", 0),
    ("end page|scroll|document|very", "go the of all way down show to jump skip take me right web list", {"scroll": "bottom"}, "At the bottom", 0),
    ("all up way|scroll", "go scroll page the to", {"scroll": "top"}, "At the top", 0),
    ("all down way|scroll", "go scroll page the to", {"scroll": "bottom"}, "At the bottom", 0),
    ("bigger|larger|enlarge|magnify|increase|big page|zoom|website|site", "make the a bit little much this look need want way even can't see read of on more size text words letters writing print font type web", {"zoom": "in", "page": True}, "Zoomed in", 1),
    ("bigger|larger|enlarge|magnify|increase|big text|words|letters|writing|print|font|type", "make the a bit little much this look need want way even can't see read of on more size", {"zoom": "in", "page": True, "it": True}, "Zoomed in", 1),
    ("bigger|larger|enlarge|magnify", "make the a bit little much this look need want way it can't see read even more", {"zoom": "in", "it": True}, "Zoomed in", 1),
    ("too small|tiny", "it it's that's this the is for me a bit way much", {"zoom": "in", "it": True}, "Zoomed in", 1),
    ("smaller|shrink|reduce|decrease|less|littler page|zoom|website|site", "make the a bit little much this look need want way even big of on size text words letters writing print font type web", {"zoom": "out", "page": True}, "Zoomed out", 1),
    ("smaller|shrink|reduce|decrease|less|littler text|words|letters|writing|print|font|type", "make the a bit little much this look need want way even big of on size", {"zoom": "out", "page": True, "it": True}, "Zoomed out", 1),
    ("smaller|littler|shrink", "make the a bit little much this look need want way it even", {"zoom": "out", "it": True}, "Zoomed out", 1),
    ("too big|large|huge", "it it's that's this the is for me a bit way much smaller", {"zoom": "out", "it": True}, "Zoomed out", 1),
    ("zoom in|more|closer|up", "a bit little much some page the back further again way", {"zoom": "in"}, "Zoomed in", 1),
    ("zoom out|less", "a bit little much some page the back further again way more", {"zoom": "out"}, "Zoomed out", 1),
    ("volume|sound|louder up|increase|raise|boost|higher|more|louder|loud", "the a bit little much make turn some it want need my way put", {"volume": "up"}, "Volume up", 0),
    ("volume|sound|quieter|softer|soft down|decrease|reduce|lower|less|quieter|softer|soft", "the a bit little much make turn some it want need my way put", {"volume": "down"}, "Volume down", 0),
    ("louder", "a bit little much make it way please need", {"volume": "up"}, "Volume up", 0),
    ("quieter|softer", "a bit little much make it way please need", {"volume": "down"}, "Volume down", 0),
    ("too quiet", "it it's that's is a bit way much the my sound sound's volume volume's", {"volume": "up"}, "Volume up", 0),
    ("too loud|noisy", "it it's that's is a bit way much the my sound sound's volume volume's", {"volume": "down"}, "Volume down", 0),
    ("volume|sound|volume's|sound's too low|soft|weak", "the my is it it's that's a bit way much", {"volume": "up"}, "Volume up", 0),
    ("volume|sound|volume's|sound's too high", "the my is it it's that's a bit way much", {"volume": "down"}, "Volume down", 0),
    ("turn up", "the sound volume music video a bit little more", {"volume": "up"}, "Volume up", 0),
    ("turn down", "the sound volume music video a bit little more", {"volume": "down"}, "Volume down", 0),
    ("pause|halt|freeze", "the video music it this that movie song playing playback here there film show podcast right now", {"tap": PAUSE}, "Paused", 0),
    ("stop video|movie|music|playing|playback|song|film", "the it this that right now there", {"tap": PAUSE}, "Paused", 0),
    ("play|resume|unpause", "the video music it this that movie song playback playing film show podcast now", {"tap": PLAY}, "Playing", 0),
    ("start|continue|go video|movie|playback|playing|film", "the it this that", {"tap": PLAY}, "Playing", 0),
    ("document|doc|document's new|start|make|create|another|add|blank|fresh", "a one me need want page open up", {"make": "document"}, "New document", 0),
    ("copy selected|selection|highlighted|clipboard|copy|text", "it this the part bit to do on onto what's what is", {"copy": True}, "Copied", 0),
    ("clipboard put|send|onto", "it this on the my onto to in text", {"copy": True}, "Copied", 0),
    ("paste", "it this that here in the text clipboard from do copied put drop stick what i there now", {"paste": True}, "Pasted", 0),
    ("insert|put copied", "the text what i here in my it", {"paste": True}, "Pasted", 0),
    ("insert|put clipboard from|insert|here", "the text what i here my it", {"paste": True}, "Pasted", 0),
    ("select|highlight all|everything|whole|entire", "the text page thing it of do document here lot this", {"key": "cmd+a"}, "Everything is selected", 0),
    ("minimize|minimise", "the this that it my window one now down current to dock", {"window": "minimize"}, "Minimized", 0),
    ("window hide|away|dock|tuck", "the this that it my to in down put send shrink lower drop get into current", {"window": "minimize"}, "Minimized", 0),
    ("dock send|put", "it this in to the into window down", {"window": "minimize"}, "Minimized", 0),
    ("down|below scroll|roll|more|below|little|bit|further|screen|page", "a the next me some again move go what's is see show look rest little bit of keep", {"scroll": "down"}, "Scrolled down", 0),
    ("up|above scroll|roll|more|above|little|bit|further|screen|page", "a the me some again move go what's is see show look little bit of keep", {"scroll": "up"}, "Scrolled up", 0),
]
FEW = [([set(g.split("|")) for g in need.split()], {w for g in need.split() for w in g.split("|")} | set(may.split()), step, said, web) for need, may, step, said, web in FEW]
# The same few words, and something else: "The top site.", "Top right.", "Type bigger.", "Enter my key.", what is asked ("Is it too big?", "What's below?", "What do I paste?") and "I closed the tab.", told and not asked for.
NOT_FEW = re.compile(r"\b(?:top|bottom|end) (?!(?:of|go|scroll|jump|skip|show|take|page$)\b)\w|^(?:type|write|say) |^enter (?:the|a|an|my|your|his|her)\b|^(?:is|are|was|were|isn't|aren't|does|did)\b|^what(?:'s| is) (?:(?:further|more|there|a bit) )*(?:above|below|up|down)\b|^(?:what|which|where|how|when|why|who) (?:do|does|did|should|can|could|am|are|shall|will|would)\b|^i (?:just )?(?:closed|did|have|had|was)\b(?!.*\b(?:back|again|reopen|undo|restore|want|need|get)\b)")
KEY_WORDS = {"press", "hit", "push", "key", "button", "keystroke", "keyboard", "type", "send", "the", "a", "tap", "on", "give", "it", "now", "strike"}


def in_few_words(low, apps):
    words = re.findall(r"[a-z']+", low)
    if re.search(r"\btab (?:is |was |got )?(?:closed|shut)$", low) and not set(words) & {"back", "again", "reopen", "undo", "restore", "unclose", "open", "bring", "return", "last"}:
        return None                                       # "That tab closed.": told, or a wish? The AI sees which
    if not 1 <= len(words) <= 7 or re.search(r"\d", low) or NOT_FEW.search(low) and not re.match(r"type (?:the )?(?:enter|escape|tab)\b", low):
        return None
    have = set(words)
    for need, may, step, said, web in FEW:
        if have <= may and all(have & g for g in need):
            return None, [dict(step)], said, {"need": "browser"} if web else {}
    # The keys: "Enter, press.", "Key Escape.", "Send Tab key.". A tab is a tab, unless they say it's the key; and "Click Enter." may be a button on the page.
    for name in ("enter", "escape", "tab"):
        if name in have and have <= KEY_WORDS | {name} and (name != "tab" or have & {"key", "keystroke", "keyboard"} or (have & {"press", "type"} and not have & {"the", "a"})):
            return None, [{"key": PRESS_KEYS[name]}], "Pressed " + name, {}
    if "time" in have and have <= set("what what's the is it time now tell me check right current do you know have got say".split()) and (have <= {"the", "time"} or have & set("what what's tell check current know say".split()) or {"the", "have"} <= have or {"the", "got"} <= have):
        return None, [], clock(), {}
    return None


VERB_LAST = re.compile(r"(?P<what>[^,.!?]+?)(?P<pause>[,.!?]*) (?P<verb>open|launch|go|press|click|tap|hit|push|search|close|shut)(?: it| that| for it)?(?: up| now)?", re.I)


def turned(t):
    """The thing first, then what to do with it: "Calculator, open it." -> "open Calculator". Without a pause only for what gets opened: "Advanced search." and "Next click" are names."""
    m = VERB_LAST.fullmatch(t)
    if not m or len(m["what"].split()) > 4 or not m["pause"] and m["verb"].lower() not in ("open", "launch", "go") or re.search(r"\b(?:is|are|was|to|not|can|does|did|don't|keep|leave|let|if|when|and|or)\b", m["what"], re.I):
        return None
    return m["verb"] + " " + ("to " if m["verb"].lower() == "go" else "") + m["what"]


WANT_SHUT = re.compile(rf"^(?:(?:i|i'd|i would) )?(?:just )?(?:want|need|like|get|have) ({THIS_TAB}) (?:closed|shut|gone)(?: now)?(?:,? please)?[.!]?$", re.I)


def settled(t):
    """A restart, or a word said twice, counts once: "Cl, close tab.", "Close, close tab.", "Press the, the tab key.", "Zoom zoom in.". Three times may be meant: "Tab, tab, tab."."""
    t = WANT_SHUT.sub(r"Close \1.", t.strip())           # not the tab that was closed
    t = re.sub(r"^(\w+),? please, (?=\w)", r"\1 ", t, flags=re.I)
    if re.search(r"\b(\w+)(?:[,.]* \1\b){2,}", t, re.I):
        return t
    t = re.sub(r"\b(\w{1,5})(?:[,.…]+|-) +(?=\1\w)", "", t, flags=re.I)
    t = re.sub(r"\b(\w+)[,.…]+ \1\b", r"\1", t, flags=re.I)
    t = re.sub(r"^(\w+ \w+)[,.…]+ \1\b", r"\1", t, flags=re.I)
    t = re.sub(r"^(\w+) \1\b", r"\1", t, flags=re.I)
    return re.sub(r"\b(the|a|an|my|to|for|of)[,.…]+ (?=\w)", r"\1 ", t, flags=re.I)


# "Let's go back.", "Can we go up?": they are on their way somewhere, with somebody. "Let's go back a page." is about the page.
TOGETHER = re.compile(r"\b(?:let's|let us|we)\b[^.?!]*\b(?:go|move|step|come|head|get|keep going|carry on)(?: (?:all the way|right|straight|further))* (?:back|backwards?|forwards?|up|down|to the (?:top|bottom))"
                      r"(?:,? (?:a (?:little|bit|little bit)|again|now|please|then))*[.?!]*$", re.I)


def match(text, apps, can_open=None):
    """What they said, when it is one plain request: (app, steps, what to say, how) or None, for the AI."""
    if TOGETHER.search(text):
        return None
    if can_open is None:
        return one_way(text, apps, None)
    text = settled(text)
    hit = one_way(text, apps, can_open)
    if hit is None:
        t = bare(text)
        for said in (text.strip(" .?!,"), t):                 # "Next, click.": there "Next" isn't one of the words people begin with
            round_ = turned(said)
            hit = hit or (round_ and one_way(round_, apps, can_open)) or None
        parts = [p for p in PAUSES.split(text) if bare(p) and not polite(p)]
        if hit is None and not (len(parts) > 1 and any(len(p.split()) > 1 for p in parts) and all(one_way(p, apps, can_open) for p in parts)):      # "Copy this. Paste it there.": see one_by_one
            hit = in_few_words(re.sub(r"[,.!?;]", "", t.lower()), apps)
    return hit


def one_way(text, apps, can_open=None):
    hit = plainly(bare(text), apps, can_open)
    if hit or not PAUSES.search(text):
        return hit
    # Said slowly, with pauses in it: "Next. Tab.", "Pause. The video.", "Search for. Red pandas." Not when it begins with a whole request: then what follows is more.
    parts = [p for p in PAUSES.split(text) if bare(p) and not polite(p)]
    first = parts[0] if parts else ""
    if not 1 <= len(parts) <= 3 or (len(parts) > 1 and len(first.split()) > 1 and any(len(p.split()) > 1 for p in parts) and plainly(bare(first), apps, can_open)):
        return None
    hit = plainly(bare(PAUSES.sub(" ", text)), apps, can_open)
    return None if hit and len(parts) > 2 and any("search" in s or "type" in s for s in hit[1]) else hit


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
           "Next tab.": "ctrl+tab", "Go to the previous tab.": "ctrl+shift+tab",
           # how people wrap it, and how they say it
           "Could you go back a page, please?": "cmd+[", "Uh, can you, uh, go forward?": "cmd+]", "Would you mind loading the page again?": "cmd+r", "Would you be so kind as to scroll down a bit?": "down",
           "Do me a favor and open YouTube, would you?": "youtube.com", "Can I have a new tab?": "cmd+t", "I'd like another tab, please.": "cmd+t", "Keep scrolling.": "down", "Move the page up.": "up", "Down.": "down",
           "Next. Tab.": "ctrl+tab", "Go. Back.": "cmd+[", "Scroll. Down.": "down", "Would you mind. Going back?": "cmd+[", "Open a new tab. Thanks.": "cmd+t", "Search. Red pandas.": "q=red+pandas",
           "Move one tab over to the right.": "ctrl+tab", "The tab before this one.": "ctrl+shift+tab", "Show me the tab to the left.": "ctrl+shift+tab", "Visit Wikipedia.": "wikipedia.org", "Put YouTube on.": "youtube.com", "YouTube.": "youtube.com",
           "Take me to Netflix, please.": "netflix.com", "Do a search for red pandas.": "q=red+pandas", "Refresh, please.": "cmd+r", "Take me back.": "cmd+["}
    no = ["That tab closed.", "The tab was closed.", "My tab closed by itself.", "I want that tab closed and the next one open.", "Now multiply that by 3.", "Hey, we're getting there, big dog.",
          "Go to example.com and follow the more information link on it.", "Can you do 500 times 632 for me and then go to Wikipedia?",
          "What's 12 times 4, no, 5?", "Open the settings.", "Go back to the main agent.",
          "That was awesome, I went back to the main agent.", "Open my email and delete everything.", "Open a new tab and search for cats.",
          "Search for cats and then open the first one.", "Look up how to delete my account and do it.", "Scroll down to the reviews.", "Open the next tab with Gmail.",
          "Go back to the last tab I had open and close it.",
          "Don't go back.", "No, go back.", "Did you go back?", "Switch to another tab.", "Open the last tab.", "Go back to YouTube.", "Google.", "Maps.", "Search YouTube for.", "Search for a.", "Look up the best places to eat in.", "Search my email for the invoice.", "Search for the invoice in my email.", "Search again.", "Search this.", "Search me.", "Search your coat pockets.",
          "Search for red pandas, but not the movie.", "Search for red pandas. The weather is nice.", "Open a new tab. With Wikipedia.", "Go back to where I was before.", "Move it down.", "Put it at the top of the page.", "Back up.", "Return.", "Load it.", "The tab.", "Tab."]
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
    can = ["Calculator", "TextEdit", "Google Chrome", "Safari", "Notes", "Mail", "Finder", "Microsoft Word", "Books", "System Settings", "FaceTime", "Music", "Calendar", "Photos", "Clock", "Numbers", "News", "Voice Memos", "Preview", "Maps", "zoom.us"]
    yes = {"Open calculator.": "Calculator", "Open text edit.": "TextEdit", "Go back to Chrome.": "Google Chrome", "Open up Word for me.": "Microsoft Word",
           "Launch Face Time.": "FaceTime", "Zoom in.": "'zoom': 'in'", "Zoom out a bit.": "'zoom': 'out'", "Reset the zoom.": "cmd+0", "Scroll to the top.": "top",
           "Go to the bottom of the page.": "bottom", "Scroll all the way down.": "bottom", "Select all.": "cmd+a", "Copy.": "copy", "Paste it here.": "paste",
           "Press enter.": "return", "Press tab three times.": "'tab'}, {'key': 'tab'}, {'key': 'tab'}]", "Press the down arrow twice.": "down", "Turn it down.": "down",
           "Set the volume to 40 percent.": "40", "Mute the sound.": "mute", "Pause the video.": "Pause", "Play.": "Play", "Skip the ad.": "Skip",
           "Click sign in.": "sign in", "Click on the save button.": "'save'", "Select Other.": "Other", "Tick bacon.": "'on': True", "Uncheck mushroom.": "'on': False",
           "Open my downloads.": "~/Downloads", "What time is it?": "[]", "What's today's date?": "[]", "Minimize the window.": "minimize", "Close this tab.": "cmd+w",
           "Make a new document.": "'make': 'document'", "Start a new note.": "'make': 'note'", "Open a new email.": "'make': 'message'", "Create a new folder.": "'make': 'folder'",
           "Give me a blank page.": "'make': 'document'", "Open another window.": "'make': 'window'", "Reopen the closed tab.": "cmd+shift+t", "Bring that tab back.": "cmd+shift+t",
           "Search for the Golden Gate Bridge.": "{'search': 'Golden Gate Bridge', 'else': [{'key': 'cmd+t'}", "And search for The Who.": "{'search': 'The Who', 'else'",
           "Search for shoes on this site.": "[{'search': 'shoes'}]", "Search for a reading stand here.": "[{'search': 'reading stand'}]", "Google red pandas.": "[{'key': 'cmd+t'}", "Search for salt and pepper shakers.": "[{'search': 'salt and pepper shakers'", "Google Bonnie and Clyde.": "google.com/search?q=bonnie+and+clyde", "Look up genes.": "[{'key': 'cmd+t'}",
           "Search the web for red pandas.": "[{'key': 'cmd+t'}", "Search Google for red pandas.": "[{'key': 'cmd+t'}", "Do a web search for red pandas.": "[{'key': 'cmd+t'}",
           # the third review (25 Dec)
           "Volume too loud.": "'volume': 'down'", "Sound, too loud.": "'volume': 'down'", "The volume is way too high.": "'volume': 'down'", "Volume too soft.": "'volume': 'up'", "The sound is too low.": "'volume': 'up'", "Sound too quiet.": "'volume': 'up'", "Volume loud.": "'volume': 'up'",
           "Move back a page.": "cmd+[", "Go back one step.": "cmd+[", "Show me what's below.": "'scroll': 'down'", "Text smaller.": "[{'zoom': 'out', 'page': True, 'it': True}]", "Page smaller.": "[{'zoom': 'out', 'page': True}]", "The page size, bigger.": "[{'zoom': 'in', 'page': True}]", "Make the font bigger.": "[{'zoom': 'in', 'page': True, 'it': True}]", "Make the page bigger.": "[{'zoom': 'in', 'page': True}]",
           "Give me another document.": "'make': 'document'", "Make another note.": "'make': 'note'", "I'd like another tab.": "cmd+t", "The enter key.": "[{'key': 'return'}]", "Mute the audio.": "'volume': 'mute'", "I copied it, paste it.": "paste", "What's 120 over 80?": "[]", "Look up the word ataxia.": "google.com/search?q=the+word+ataxia",
           "I want that tab closed.": "cmd+w", "Get that tab closed.": "cmd+w", "I just need this tab closed.": "cmd+w", "I'd like that tab closed, please.": "cmd+w", "Get me the last closed tab.": "cmd+shift+t", "I want the closed tab back.": "cmd+shift+t", "That closed tab, open it again.": "cmd+shift+t",
           "Search please, red pandas.": "'search': 'red pandas'", "Next, click.": "[{'tap': ['Next']}]", "Calculator, open it.": "'open': 'Calculator'", "Close, close tab.": "cmd+w", "Back, back.": "cmd+[", "Press the, the tab key.": "[{'key': 'tab'}]", "Zoom zoom in.": "'zoom': 'in'",
           "Go to Wikipedia and look up red pandas.": "en.wikipedia.org/w/index.php?search=red+pandas", "Open YouTube, then search for seated yoga.": "youtube.com/results?search_query=seated+yoga",
           "Go to YouTube. And search for seated yoga.": "youtube.com/results?search_query=seated+yoga", "Search for red pandas on Wikipedia.": "[{'key': 'cmd+t'}, {'key': 'cmd+l'}, {'type': 'Address and search bar', 'text': 'en.wikipedia.org/w/index.php?search=red+pandas'}",
           # how people wrap it, and how they say it
           "Would you mind turning it up a little?": "'volume': 'up'", "Could you press Enter, please?": "[{'key': 'return'}]", "Hang on, pause it.": "Pause", "Stop the video.": "Pause", "Keep playing.": "Play", "Louder.": "'volume': 'up'", "It's too loud.": "'volume': 'down'",
           "Turn the volume up to seventy percent.": "[{'volume': '70'}]", "Turn off the sound.": "'volume': 'mute'", "Make it bigger.": "[{'zoom': 'in', 'it': True}]", "Make the writing a bit bigger, please.": "[{'zoom': 'in', 'page': True, 'it': True}]", "The text is too small for me to read.": "[{'zoom': 'in', 'page': True, 'it': True}]",
           "Shrink the page.": "'zoom': 'out', 'page'", "Take me to the very top.": "top", "Bottom.": "bottom", "The end of the page.": "bottom", "Shut this tab.": "cmd+w", "I'm done with this tab.": "cmd+w", "Open the tab I just closed.": "cmd+shift+t", "Undo close tab.": "cmd+shift+t",
           "New document.": "'make': 'document'", "Create document.": "'make': 'document'", "I need a new folder.": "'make': 'folder'", "Highlight everything.": "cmd+a", "Select the whole page.": "cmd+a", "Copy what I've selected.": "copy", "Paste what I copied.": "paste", "Command C.": "copy",
           "Escape.": "escape", "Hit the escape key.": "escape", "Enter.": "return", "Press shift tab.": "shift+tab", "Press the button enter.": "return", "Down arrow.": "[{'key': 'down'}]", "Next.": "[{'tap': ['Next']}]", "Go ahead and click Next.": "[{'tap': ['Next']}]", "Give Next a click.": "[{'tap': ['Next']}]",
           "Put this window in the dock.": "minimize", "Do you have the time?": "[]", "Make the video full screen.": "Full screen (f)", "Full. Screen.": "Full screen (f)", "Get out of full screen.": "Exit full screen", "Turn on the captions.": "'on': True", "Subtitles, please.": "'on': True", "Turn the subtitles off.": "'on': False",
           "Calculator.": "Calculator", "Put the calculator on the screen.": "Calculator", "Show me my photos.": "Photos", "Open my calendar.": "Calendar", "Open Music.": "Music", "Open the Music app.": "Music", "Start the Clock app.": "Clock", "Open Numbers.": "Numbers", "Open voice memos.": "Voice Memos", "Open Zoom.": "zoom.us", "Oops, I closed my tab.": "cmd+shift+t", "Put the text in the clipboard.": "copy", "Put the text from the clipboard here.": "paste", "Look further down.": "[{'scroll': 'down'}]", "See below.": "[{'scroll': 'down'}]", "Page, top.": "[{'scroll': 'top'}]", "Search red pandas.": "[{'search': 'red pandas', 'else'", "Search this site for red pandas.": "[{'search': 'red pandas'}]"}
    no = ["Open the book.", "Open my email.", "Open mail.", "Open settings.", "Undo that.", "Close the window.", "Delete it.", "Go back to the search results.",
          "Click the first one and then go back.", "Press Save and then close it.", "Copy that.", "Copy the second paragraph.", "Pause the music on Spotify and open Mail.",
          "Open Calculator and add 5 and 7.", "What time is it in Tokyo?", "What time is the meeting?", "Mute.", "Go to sleep.", "Play the second video.",
          "Select all of the pictures and move them.", "Quit Chrome.", "Open a document.", "Start the document.", "Make a page.", "Turn it off.", "Zoom in on the picture.", "Open Notes and write milk.", "Search for wheelchairs and open the first one.", "Search for wheelchairs and tell me the price.", "Google the weather and then read it.", "Search for rain and", "Click it.",
          "Press that.", "Select it all and delete it.", "Close it.", "Send it.",
          # everyday words that are apps too, and what only sounds like one of these
          "Go back to the music.", "Start the music.", "Start the clock.", "Open the news.", "Pull up the numbers.", "Go to the preview.", "Go back to my notes.", "Notes.", "Music.", "Zoom.", "Open the music.", "Show me the photos.", "Go to Books.",
          "Push up.", "Press up.", "Hit the tab.", "Press the left button.", "Tell me today.", "Check my email.", "Check the weather.", "Pick up milk.", "Click here.", "Click the first link.", "Press the button next to Cancel.", "Press enter when it's done.", "Press enter, that's what it says.", "Click done when you've read it.",
          "Show me new email.", "Add a file.", "Turn it up to eleven.", "Lower.", "Higher.", "Put it down.", "Continue.", "Carry on.", "Stop it.", "Play it again.", "Close the other tab.", "Close all the tabs.", "Copy me on that.", "Make a copy.", "Select the last paragraph.", "Return.", "Tab.", "Press Command Tab.", "Click the new tab.", "Get to the bottom of this.", "The captions are wrong.",
          # said to somebody in the room, or about something else (the third review, 25 Dec)
          "It's too low.", "Is it too big?", "Is it too small?", "Is the volume too loud?", "What's below?", "What's above?", "What is further down?", "Can you turn the TV down?", "Turn the TV up.", "Look up at me.", "Look up from your phone.", "Look up here.", "Look up to the left.", "Search the car.", "Search the drawer.",
          "Move back.", "Step back.", "Step forward.", "Move forward.", "Move back a bit.", "Let's go back.", "Can we go back?", "Shall we go back?", "Let's go up.", "Can we go down?", "Let's move forward.",
          "Mute my audio.", "Unmute my audio.", "Mute audio.", "Unmute audio.", "Show me another document.", "Can I see another file?", "Find me another note.", "Show me another window.", "Can I see another tab?", "Show me another tab.",
          "Small print.", "The small print.", "Small text.", "The larger size.", "A smaller size.", "Put the window down.", "Lower the window.", "Enter my key.", "Enter the key.", "What do I paste?", "What should I copy?", "Where do I scroll?", "Copy paste.", "120 over 80.", "A hundred and twenty over eighty.",
          # two things, so not one of them alone
          "Copy this. Paste it there.", "Copy it, paste it here.", "Stop the video. Captions on.", "Go back. Go to the top.", "Scroll down. Next.", "Next tab. Next tab. Next tab.", "Scroll down. Scroll down. Scroll down.", "Zoom in. Scroll down.",
          "And look up.", "Look down.", "Show up.", "Load more.", "Window, down.", "Top right.", "Go to the top right.", "Show me the top site.", "The bottom one.", "Type bigger.", "The tab before last.", "I closed the tab.", "Return, tab."]
    for t, want in yes.items():
        r = match(t, ["Google Chrome", "TextEdit"], can)
        ok = r is not None and (str(r[1]).startswith(want) if want.startswith("[{") else want in str(r[1]))
        bad += not ok
        print("YES" if ok else "MISS", repr(t), r and r[1:])
    # Several in one sentence: what each part becomes, "|" between them.
    known = lambda part: match(part, ["Google Chrome", "TextEdit"], can)
    for t, want in {"Open text edit and make a new document.": "'open': 'TextEdit'}] | [{'make': 'document'}]", "Open text edit. And make a new document.": "'open': 'TextEdit'}] | [{'make': 'document'}]",
                    "Scroll down, then click next.": "[{'scroll': 'down'}] | [{'tap': ['next']}]", "Select all and copy.": "[{'key': 'cmd+a'}] | [{'copy': True}]", "Open Notes and mute the sound and zoom in.": "'open': 'Notes'}] | [{'volume': 'mute'}] | [{'zoom': 'in'}]",
                    "Open a new tab and go to Wikipedia.": "[{'key': 'cmd+t'}, {'key': 'cmd+l'}, {'type': 'Address and search bar', 'text': 'wikipedia.org'}, {'key': 'return'}]",
                    "Could you go back, please, and then scroll down a bit for me? Thank you.": "[{'key': 'cmd+['}] | [{'scroll': 'down'}]",
                    "Open a new tab and search for red pandas.": "[{'key': 'cmd+t'}, {'key': 'cmd+l'}, {'type': 'Address and search bar', 'text': 'google.com/search?q=red+pandas'}, {'key': 'return'}]", "Zoom in. What's 5 plus 5?": "[{'zoom': 'in'}] | []",
                    "Open text edit and write milk.": None, "Click next and tell me what it says.": None, "Zoom in, then scroll down and tell me what it says.": None, "What's 5 plus 5 and zoom in.": None, "Search for salt and open Notes.": "[{'search': 'salt', 'else': [{'key': 'cmd+t'}, {'key': 'cmd+l'}, {'type': 'Address and search bar', 'text': 'google.com/search?q=salt'}, {'key': 'return'}]}] | [{'open': 'Notes'}]", "Press Save and then close it.": None, "Zoom in.": None, "Open Notes and Mail.": None,
                    "Copy this. Paste it there.": "[{'copy': True}] | [{'paste': True}]", "Copy it, paste it here.": "[{'copy': True}] | [{'paste': True}]", "Stop the video. Captions on.": "[{'tap': %s}] | [{'tap': %s, 'on': True}]" % (PAUSE, CAPTIONS), "Go back. Go to the top.": "[{'key': 'cmd+['}] | [{'scroll': 'top'}]", "Next tab. Next tab. Next tab.": "[{'key': 'ctrl+tab'}] | [{'key': 'ctrl+tab'}] | [{'key': 'ctrl+tab'}]",
                    "That's too big, make it smaller.": "[{'zoom': 'out', 'it': True}]", "It's too loud, turn it down.": "[{'volume': 'down'}]", "The text is too small, zoom in.": "[{'zoom': 'in', 'page': True, 'it': True}]", "Back. Go back.": "[{'key': 'cmd+['}]", "Zoom in, zoom in a bit more.": "[{'zoom': 'in'}] | [{'zoom': 'in'}]",
                    "Scroll down. Scroll down. Scroll down.": "[{'scroll': 'down'}] | [{'scroll': 'down'}] | [{'scroll': 'down'}]", "Select everything. Copy.": "[{'key': 'cmd+a'}] | [{'copy': True}]", "Scroll down. Down.": "[{'scroll': 'down'}] | [{'scroll': 'down'}]", "Close this tab and open a new tab.": "[{'key': 'cmd+w'}] | [{'key': 'cmd+t'}]", "Reload the page and close this tab.": "[{'key': 'cmd+r'}] | [{'key': 'cmd+w'}]",
                    # which tab is "this" one, and what would "back" be?
                    "Open Wikipedia and close this tab.": None, "Open a new tab and close this tab.": None, "Go to the next tab and close this tab.": None, "Close this tab and go back.": None, "Close this tab and reload the page.": None, "Open a new window and close this tab.": None, "Minimize the window and close this tab.": None, "Next tab, then go back.": None,
                    # "up" after "volume up" is no scroll, "next" after "next tab" is no button
                    "Volume up. Up.": None, "Next tab. Next.": None, "Zoom in. Back.": None,
                    "Zoom in and scroll down and scroll up and zoom out.": None}.items():
        r = one_by_one(t, known); got = r and " | ".join(str(h[1]) for _, h, _ in r); ok = got == want if want is None else bool(got) and got.endswith(want) and got.count("|") == want.count("|"); bad += not ok
        print(("YES" if want else "no ") if ok else "WRONG", repr(t), got)
    for t in no:
        r = match(t, ["Google Chrome", "TextEdit"], can)
        bad += r is not None
        print("no " if r is None else "WRONG", repr(t), r and r[1:])
    # What the AI has just asked may be answered with it; and what waits until the sentence is over.
    for t, want in {"Turn it down.": True, "The top.": True, "YouTube.": True, "Next.": True, "Select Other.": True, "Open Notes.": True, "Paste it here.": True, "The date.": True, "Down.": True, "Scroll down.": False, "Turn the volume down.": False, "Zoom in.": False, "Open a new tab.": False, "Go back.": False, "What time is it?": False}.items():
        ok = may_answer(known(t), t) is want; bad += not ok; print("YES" if ok else "WRONG", "after a question", repr(t), "for the AI" if want else "by hand")
    for t, want in {"Scroll down.": True, "Go back.": True, "Zoom in.": True, "Open Notes.": True, "Make a new document.": True, "Search for red pandas.": True, "Turn the volume up.": True, "Minimize the window.": True,
                    "Close the tab.": False, "Could you close the tab, please?": False, "Paste it here.": False, "Copy this.": False, "Press the down arrow.": False, "Select everything.": False, "What time is it?": False, "Louder.": False, "Next.": False}.items():
        ok = can_go_early(known(t), t) is want; bad += not ok; print("YES" if ok else "WRONG", "at the first pause", repr(t), "at once" if want else "waits")
    print("failures:", bad)
