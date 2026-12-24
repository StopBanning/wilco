"""commands.py: the person's own commands. Say "New command.", and Wilco asks for the words and for what to do when it hears
them; or write them into the Settings window. They lie in commands.json in Wilco's own folder:

    [{"say": "lights out", "do": "Pause the music and close every window."}]

Said as a whole sentence, the words stand for the longer request behind them, and it goes on as if the person had said that
one: what asks before it sends, buys or deletes asks just the same, and an own command is never the yes to that question.
"""
import json
import os
import re

import instant
import plat

# "New command.", "I want to make my own command.", "Let me teach you a command."
NEW = re.compile(r"(?:(?:please|can (?:you|we|i)|could (?:you|we|i)|i (?:want|would like|need)(?: you)? to|i'd like to|let me|let's) )?"
                 r"(?:(?:make|add|create|set up|save|teach you|learn) )?(?:me )?(?:a |an |my |one |another )?(?:(?:new|own|custom|voice) )*command"
                 r"(?: (?:please|now|for me))*")
NEW_NEEDS = re.compile(r"\b(?:new|make|add|create|set up|save|teach|learn|another)\b")      # "Command." and "My command." alone say nothing
CHANGE = re.compile(r"(?:please )?(?:change|edit|update) (?=.*\bcommand\b)(.+?)(?: please)?")
# "When I say lights out, pause the music.": the words, a comma or "then", and what to do.
WHEN = re.compile(r"\W*(?:(?:please|okay|ok|so|and|now|hey)\b\W*)*(?:when(?:ever)?|if|every time) i say\b\W*(.+?)(?:\s*[,;:]\s*(?:then\b)?|\s+then\b)\W*"
                  r"(?:(?:please|just|you should|i want you to|i'd like you to)\s+)*(.*\w.*?)\s*", re.I)
# "When I say bank, I mean Chase." is about this one time: what to do begins with a verb, never with one of these.
NOTHING_TO_DO = re.compile(r"(?:i|it|that|this|he|she|they|we|you|there|nothing|everything|something|the|my|your|a|an|what|why|how|who|is|are|was)\b", re.I)
SAY_LEAD = re.compile(r"\W*(?:when(?:ever)? i say|the (?:words?|phrase) (?:is|are|should be)|i(?:'ll| will| want to| would)? say|it(?:'s| is))\b\W*", re.I)
FORGET = re.compile(r"(?:please )?(?:forget|delete|remove) (.+?)(?: please)?")
BEFORE_NAME = re.compile(r"(?:the|my|own|command|called|named) ")
WHICH = re.compile(r"(?:what|which)(?: are| were)?(?: all)?(?: of)?(?: my)?(?: own)? commands(?: (?:do i have|have i made|did i make|are there))?"
                   r"|(?:list|read|tell me|read me)(?: all)?(?: of)? my(?: own)? commands")
POLITE = {"please", "okay", "ok", "hey", "now", "so", "and", "well", "just", "thanks"}


def letters(ws):
    """How they are compared: "Good night!" is "goodnight", "Light's out." is "lights out", "Mode five" is "mode 5"."""
    ws = list(ws)
    while len(ws) > 1 and ws[0] in POLITE:
        ws.pop(0)
    while len(ws) > 1 and ws[-1] in POLITE:
        ws.pop()
    return re.sub(r"[\W_]+", "", instant.words_to_digits(" ".join(ws)))


class Commands:
    """`plain`: how hear.py takes a sentence apart (small letters, no ums, no name in it). `needed`: whether Wilco has a use
    for these words itself ("yes", "stop"): they never stand for anything else, whoever wrote the file."""

    def __init__(self, path, plain, needed):
        self.path, self.plain, self.needed = path, plain, needed
        self.seen, self.rows, self.by = None, [], {}

    def all(self):
        """Read again whenever the file has changed: the Settings window writes it, too."""
        try:
            now = os.stat(self.path)
            now = (now.st_mtime_ns, now.st_size, now.st_ino)
        except OSError:
            now = None
        if now != self.seen:
            rows = []
            if now:
                try:
                    with open(self.path, encoding="utf-8") as f:
                        rows = json.load(f)
                except (OSError, ValueError):                # half written: what was there before goes on
                    return self.rows
            self.rows = [r for r in rows if isinstance(r, dict) and all(isinstance(r.get(k), str) and r[k].strip() for k in ("say", "do"))
                         and letters(self.plain(r["say"])) and not self.needed(r["say"])] if isinstance(rows, list) else []
            self.by = {letters(self.plain(r["say"])): r for r in self.rows}
            self.seen = now
        return self.rows

    def row(self, text):
        return self.by.get(letters(self.plain(text))) if self.all() else None

    def find(self, text):
        """What these words stand for, or None."""
        r = self.row(text)
        return r and r["do"]

    def write(self, rows):
        os.makedirs(os.path.dirname(self.path), exist_ok=True)
        with open(self.path + "~", "w", encoding="utf-8") as f:
            json.dump(rows, f, ensure_ascii=False, indent=1)
        plat.replace(self.path + "~", self.path)

    def keep(self, say, do):
        old = self.row(say)
        self.write([r for r in self.all() if r is not old] + [dict(old or {}, say=say, do=do.strip())])

    def named(self, text, asks):
        """The command this names: "Forget my mail." is about "My mail", and "Forget my command lights out." about "Lights out"."""
        m = asks.fullmatch(" ".join(self.plain(text)))
        rest = m.group(1) if m else ""
        while rest:
            r = self.row(rest) or self.row(re.sub(r" command$", "", rest))
            shorter = BEFORE_NAME.sub("", rest, count=1) if BEFORE_NAME.match(rest) else ""
            if r:
                return r
            rest = shorter
        return None

    def forget(self, text):
        """"Forget lights out.": that command, taken out; None when it isn't one, and the words mean something else."""
        r = self.named(text, FORGET)
        if r:
            self.write([x for x in self.all() if x is not r])
        return r and r["say"]

    def change(self, text):
        """"Change the command lights out.": the words of that command, or None."""
        r = self.named(text, CHANGE)
        return r and r["say"]


def new(ws):
    said = " ".join(ws)
    return NEW.fullmatch(said) is not None and NEW_NEEDS.search(said) is not None


def in_one(text):
    """("lights out", "Pause the music."), when both are in one sentence."""
    m = WHEN.fullmatch(text)
    say = m.group(1).strip(" \"'\u201c\u201d\u2018\u2019") if m else ""
    if not say or len(say.split()) > 6 or NOTHING_TO_DO.match(m.group(2)):
        return None
    do = m.group(2).strip(" \"'\u201c\u201d")
    return say, do[:1].upper() + do[1:]


def words_for_it(text):
    """What they said when asked for the words: "When I say lights out." is "lights out"."""
    return (SAY_LEAD.sub("", text, count=1) or text).strip(" .!?,\"'\u201c\u201d")


def which(ws):
    return WHICH.fullmatch(" ".join(ws)) is not None
