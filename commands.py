"""commands.py: the person's own commands. Say "New command.", and Wilco asks for the words and for what to do when it hears
them; or write them into the Settings window. They lie in commands.json in Wilco's own folder:

    [{"say": "lights out", "do": "Pause the music and close every window."}]

Said as a whole sentence, the words stand for the longer request behind them, and it goes on as if the person had said that
one: what asks before it sends, buys or deletes asks just the same, and an own command is never the yes to that question.
"""
import json
import os
import re
import shutil

import instant
import plat

# "New command.", "I want to make my own command.", "Let me teach you a command."
NEW = re.compile(r"(?:(?:please|can (?:you|we|i)|could (?:you|we|i)|i (?:want|would like|need)(?: you)? to|i'd like to|let me|let's) )?"
                 r"(?:(?:make|add|create|set up|save|teach you|learn) )?(?:me )?(?:a |an |my |one |another )?(?:(?:new|own|custom|voice) )*command"
                 r"(?: (?:please|now|for me))*")
NEW_NEEDS = re.compile(r"\b(?:new|make|add|create|set up|save|teach|learn|another)\b")      # "Command." and "My command." alone say nothing
CHANGE = re.compile(r"(?:please )?(?:change|edit|update) (?=.*\bcommand\b)(.+?)(?: please)?")
# "New command, lights out.", "Make a command called lights out.": the words come with it.
NEW_CALLED = re.compile(r"(.*?\bcommand)(?:\s*[,.:;]\s*(?:(?:called|named)\b)?|\s+(?:called|named)\b)\W*(\w.*)", re.I | re.S)
_WHEN = r"\W*(?:(?:please|okay|ok|so|and|now|hey|no|sorry|wait|actually|i said|i meant|i mean)\b\W*)*(?:when(?:ever)?|if|every time) i say\b\W*"
BEGINS = re.compile(_WHEN, re.I)
# "When I say lights out, pause the music.": the words, a comma or "then", and what to do. The speech engine may write a full
# stop or a dash for the pause.
WHEN = re.compile(_WHEN + r"(.+?)(?:\s*[,;:.!?\u2014]\s*(?:then\b)?|\s+[-\u2013]\s+(?:then\b)?|\s+then\b)\W*"
                  r"(?:(?:please|just|you should|i want you to|i'd like you to)\s+)*(.*\w.*?)\s*", re.I | re.S)
# Or nothing at all: "When I say lights out pause the music." There what to do begins with one of these.
DOES = set("open close pause play stop start turn press click type scroll search read send show hide mute unmute switch quit minimize make put delete "
           "write call email check find undo copy paste save skip lower raise bring".split())
# "When I say something it doesn't open the page." and "When I say so.": no words for a command.
NO_NAME = set("it this that so something anything nothing what i you we they he she is isn't are aren't was does doesn't don't do did didn't can can't will won't".split())
# "When I say bank, I mean Chase." is about this one time: what to do begins with a verb, never with one of these.
NOTHING_TO_DO = re.compile(r"(?:please(?=\W*$)|not|i|it|that|this|he|she|they|we|you|there|nothing|everything|something|the|my|your|a|an|what|why|how|who|is|are|was)\b", re.I)
SAY_LEAD = re.compile(r"\W*(?:when(?:ever)? i say|the (?:words?|phrase) (?:is|are|should be)|i(?:'ll| will| want to| would)? say|it(?:'s| is))\b\W*", re.I)
# "Delete the mail." is about the letter on the screen: with "delete" and "remove" they have to say "command".
FORGET = re.compile(r"(?:please )?(?:forget |(?:delete|remove) (?=.*\bcommand\b))(.+?)(?: please)?")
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
        self.seen, self.raw, self.rows, self.by = None, [], [], {}

    def all(self):
        """Read again whenever the file has changed: the Settings window writes it, too."""
        try:
            now = os.stat(self.path)
            now = (now.st_mtime_ns, now.st_size, now.st_ino)
        except OSError:
            now = None
        if now != self.seen:
            raw = []
            if now:
                raw = self.read()
                if raw is None:                              # it can't be read: what was there before goes on
                    return self.rows
            self.raw = raw                                   # with the ones that are of no use here: they stay in the file
            self.rows = [r for r in raw if isinstance(r, dict) and all(isinstance(r.get(k), str) and r[k].strip() for k in ("say", "do"))
                         and letters(self.plain(r["say"])) and not self.needed(r["say"])]
            self.by = {letters(self.plain(r["say"])): r for r in self.rows}
            self.seen = now
        return self.rows

    def read(self):
        """All that is in the file, or None when it isn't a list."""
        try:
            with open(self.path, encoding="utf-8") as f:
                raw = json.load(f)
        except (OSError, ValueError):
            return None
        return raw if isinstance(raw, list) else None

    def row(self, text):
        return self.by.get(letters(self.plain(text))) if self.all() else None

    def find(self, text):
        """What these words stand for, or None. That may be another command of theirs: "Good night." is "Lights out." """
        r, been = self.row(text), []
        while r and not any(r is b for b in been):
            been.append(r)
            r = self.row(r["do"])
        return been[-1]["do"] if been else None

    def write(self, rows):
        os.makedirs(os.path.dirname(self.path), exist_ok=True)
        if os.path.exists(self.path) and self.read() is None:            # somebody wrote it by hand, and a comma is wrong: theirs is kept
            shutil.copyfile(self.path, self.path[:-5] + " (unreadable).json")
        with open(self.path + "~", "w", encoding="utf-8") as f:
            json.dump(rows, f, ensure_ascii=False, indent=1)
        plat.replace(self.path + "~", self.path)

    def keep(self, say, do):
        old = self.row(say)
        self.write([r for r in self.raw if r is not old] + [dict(old or {}, say=say, do=do.strip())])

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
            self.write([x for x in self.raw if x is not r])
        return r and r["say"]

    def change(self, text):
        """"Change the command lights out.": the words of that command, or None."""
        r = self.named(text, CHANGE)
        return r and r["say"]


def new(ws):
    said = " ".join(ws)
    return NEW.fullmatch(said) is not None and NEW_NEEDS.search(said) is not None


def new_called(text, plain):
    """"New command, lights out.": what comes after it, or None."""
    m = NEW_CALLED.fullmatch(text.strip())
    return m.group(2) if m and new(plain(m.group(1))) and set(plain(m.group(2))) - POLITE else None


def begins(text):
    """"When I say ...": more is to come, and what comes is for later, not for now."""
    return BEGINS.match(text) is not None


AROUND = " .!?,;:\"'\u201c\u201d\u2018\u2019"
UM_FIRST = re.compile(r"(?:(?:u+[mh]+|er+m?|a+h+|h+m+|please|okay|so|and|then|called|named)\b\W*)+(?=\w)", re.I)
AND_LAST = re.compile(r"(?<=\w)\W+(?:please|and|then|um+|uh+)$", re.I)


def _name(text):
    """The words for it, without what goes with them: "um, lights out, please" is "lights out"."""
    say, was = text.strip(AROUND), None
    while say != was:
        was, say = say, AND_LAST.sub("", UM_FIRST.sub("", say, count=1)).strip(AROUND)
    ws = say.lower().replace("\u2019", "'").split()
    return say if 0 < len(ws) <= 6 and set(ws) - NO_NAME - POLITE else ""


YOU_DO = re.compile(r"\b(?:you should|i want you to|i'd like you to|please|just)\s+(?=(?:%s)\b)" % "|".join(DOES), re.I)


def in_one(text):
    """("lights out", "Pause the music."), when both are in one sentence."""
    m = WHEN.fullmatch(text)
    say, do = (_name(m.group(1)), m.group(2)) if m else ("", "")
    if (not say or NOTHING_TO_DO.match(do)) and BEGINS.match(text):
        say, ws = "", YOU_DO.sub("", text[BEGINS.match(text).end():], count=1).split()
        i = next((i for i in range(1, min(len(ws), 6)) if ws[i].lower() in DOES), 0)
        if i and i < len(ws) - 1 and not NO_NAME & {w.lower().replace("\u2019", "'") for w in ws[:i]}:
            say, do = _name(" ".join(ws[:i])), " ".join(ws[i:])
    if not say:
        return None
    do = do.strip(" \"'\u201c\u201d")
    return say, do[:1].upper() + do[1:]


def only_words(text):
    """"When I say lights out.", and nothing more: the words. Not "If I say lights out", which is about something else."""
    m = BEGINS.match(text)
    say = _name(text[m.end():]) if m and " if i say" not in " " + m.group().lower() else ""
    return say if say and not re.search(r"[,;:.!?]", say) and not NO_NAME & set(say.lower().replace("\u2019", "'").split()) and len(say.split()) <= 4 else None


def words_for_it(text):
    """What they said when asked for the words: "When I say lights out." is "lights out"."""
    say = (SAY_LEAD.sub("", text, count=1) or text).strip(AROUND)
    return _name(say) or say


def which(ws):
    return WHICH.fullmatch(" ".join(ws)) is not None
