"""chatgpt_account.py: the person's sign-in with ChatGPT, the way OpenAI offers it to open-source apps on one's own computer
("Sign in with ChatGPT", https://developers.openai.com/siwc/token-sharing-open-source, a preview, read on 23 Dec 2026).

  chatgpt_account.py sign-in    opens the browser, waits for the person, keeps the sign-in
  chatgpt_account.py status     signed in? "yes" or "no", without asking anybody
  chatgpt_account.py token      a key that is good for at least the next KEEPS seconds; codex asks for it by itself (chatgpt.py)
  chatgpt_account.py models     the names of the models this plan may use, one in a line
  chatgpt_account.py sign-out   takes the permission back at OpenAI and forgets it here

It ends with 0 when that worked, 1 when somebody has to sign in, 2 when OpenAI can't be reached, 3 for anything else, 4 when the
person said no. What it prints then is a word for the log, never what OpenAI said: that could name the person.

OpenAI's page is where the password goes; Wilco never sees it. What Wilco gets is a permission to send requests on the person's
plan, not to read their chats. It is in one file only the person can read (0600, and left out of Time Machine), without a name or
an address. No secret is ever an argument of a program: everybody on the Mac could read it there.

For tests: VD_OPENAI is a stand-in for both of OpenAI's servers (only on this Mac), VD_BROWSER opens the page instead of the browser.
"""
import base64, contextlib, fcntl, hashlib, hmac, http.server, json, os, re, secrets, subprocess, sys, threading, time, urllib.error, urllib.parse, urllib.request, uuid

HERE = os.path.dirname(os.path.abspath(__file__))
HOME = os.environ.get("VD_HOME") or os.path.join(HERE, "run")         # like hear.py; git leaves run/ alone
FILE = os.path.join(HOME, "chatgpt-sign-in.json")
TEST = os.environ.get("VD_OPENAI", "")
if TEST and not re.fullmatch(r"http://127\.0\.0\.1:\d+", TEST):      # nobody's sign-in may be led to another computer
    sys.exit("VD_OPENAI has to be on this Mac")
AUTH, API = TEST or "https://auth.openai.com", (TEST or "https://api.openai.com") + "/v1"
RESOURCE = "https://api.openai.com/v1"
MAY = "chatgpt.tokens.use.direct"                # the permission that counts; a sign-in without it is only a name
SCOPE = "openid profile email offline_access resource.invoke " + MAY
KEEPS = 45 * 60                                  # codex asks again after this long; a key is good for an hour
PATIENCE = float(os.environ.get("VD_SIGN_IN_WAIT", 600))

class Problem(Exception):
    def __init__(self, code, word):
        super().__init__(word)
        self.code = code

SIGN_IN, NO_LINE, OTHER, SAID_NO = 1, 2, 3, 4

# ---- the file
@contextlib.contextmanager
def alone():
    """One at a time: a used refresh token is worth nothing, so two programs may not use the same one."""
    os.makedirs(HOME, exist_ok=True)
    with open(FILE + ".lock", "a") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        yield

def kept():
    try:
        with open(FILE, encoding="utf-8") as f:
            d = json.load(f)
        return d if isinstance(d, dict) else {}
    except (OSError, ValueError):
        return {}

def keep(d):
    new = "%s.%d" % (FILE, os.getpid())
    with contextlib.suppress(OSError):
        os.remove(new)
    with os.fdopen(os.open(new, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w", encoding="utf-8") as f:
        json.dump(d, f)
        f.flush()
        os.fsync(f.fileno())                     # the old refresh token is used up: this one has to survive a power cut
    os.replace(new, FILE)
    with contextlib.suppress(OSError, subprocess.SubprocessError):       # the mark stays with the file, so it is set each time
        subprocess.run(["/usr/bin/tmutil", "addexclusion", FILE], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5)

def forget(d):
    """What is left is no secret: the number OpenAI gave this Wilco, and the one that stands for this Mac."""
    keep({k: d[k] for k in ("client_id", "host") if d.get(k)})

# ---- OpenAI
class NoWay(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *_):              # a secret goes to the address it was meant for and nowhere else
        return None

opener = urllib.request.build_opener(NoWay)

def call(url, form=None, key=None):
    """(status, answer). An answer that isn't JSON is an empty one."""
    r = urllib.request.Request(url, data=urllib.parse.urlencode(form).encode() if form is not None else None, headers={"Accept": "application/json", "User-Agent": "Wilco"})
    if key:
        r.add_header("Authorization", "Bearer " + key)
    try:
        with opener.open(r, timeout=20) as f:
            status, body = f.status, f.read()
    except urllib.error.HTTPError as e:
        status, body = e.code, e.read()
    except (OSError, ValueError) as e:           # no internet, no answer, half an answer
        raise Problem(NO_LINE, "no answer: " + type(e).__name__)
    try:
        j = json.loads(body)
    except ValueError:
        j = {}
    return status, j if isinstance(j, dict) else {}

def refused(status, j, what):
    """OpenAI's own words stay out of it, but for the name of the error."""
    word = j.get("error")
    word = word.get("code") or word.get("type") if isinstance(word, dict) else word
    word = word if isinstance(word, str) and re.fullmatch(r"[a-z_]{3,60}", word) else ""
    if status >= 500 or status == 429:
        return Problem(NO_LINE, "%s: %d %s" % (what, status, word))
    return Problem(SIGN_IN if word in ("invalid_grant", "invalid_client", "subscription_sharing_invalid_user") or status == 401 else OTHER, "%s: %d %s" % (what, status, word))

unpad = lambda s: base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))
pad = lambda b: base64.urlsafe_b64encode(b).decode().rstrip("=")
SHA256 = bytes.fromhex("3031300d060960864801650304020105000420")     # RFC 8017, 9.2: what stands before a SHA-256 in a signature

def signed_by_openai(token, keys):
    """RS256, the only one OpenAI names. macOS's Python has no library for it, but it is one power and one comparison."""
    try:
        head, body, signature = token.split(".")
        h = json.loads(unpad(head))
        if h.get("alg") != "RS256":
            return None
        for k in keys:
            if k.get("kty") == "RSA" and k.get("kid") == h.get("kid"):
                n, e, sig = int.from_bytes(unpad(k["n"]), "big"), int.from_bytes(unpad(k["e"]), "big"), unpad(signature)
                size = (n.bit_length() + 7) // 8
                if size < 256 or len(sig) != size:
                    return None
                tail = b"\x00" + SHA256 + hashlib.sha256((head + "." + body).encode()).digest()
                want = b"\x00\x01" + b"\xff" * (size - 2 - len(tail)) + tail
                got = pow(int.from_bytes(sig, "big"), e, n).to_bytes(size, "big")
                return json.loads(unpad(body)) if hmac.compare_digest(got, want) else None
    except (ValueError, KeyError, TypeError, AttributeError):
        pass
    return None

def who(token, client, nonce):
    """The person's number at OpenAI, if this really is OpenAI's word about this sign-in. Their name and address are in there too:
    they are not kept."""
    status, j = call(AUTH + "/.well-known/jwks.json")
    c = signed_by_openai(token or "", j.get("keys") or [])
    aud = (c or {}).get("aud")
    if (not c or c.get("iss") != "https://auth.openai.com" or client not in (aud if isinstance(aud, list) else [aud])
            or not isinstance(c.get("exp"), (int, float)) or c["exp"] < time.time() - 60 or c.get("nonce") != nonce or not c.get("sub")):
        raise Problem(OTHER, "the ID token isn't right")
    return c["sub"]

def take(d, j, now):
    """What a sign-in or a refresh brought, into d."""
    if not isinstance(j.get("access_token"), str) or not j["access_token"]:
        raise Problem(OTHER, "no key in the answer")
    lives = j.get("expires_in")
    d.update(key=j["access_token"], until=now + (lives if isinstance(lives, (int, float)) else 3600), given={})
    if j.get("refresh_token"):
        d.update(refresh=j["refresh_token"], since=now)

# ---- signing in
DONE = """<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width"><title>Wilco</title>
<body style="font: 20px -apple-system, sans-serif; margin: 20vh auto; max-width: 30em; padding: 0 1em"><h1>%s</h1><p>%s</p></body></html>"""

def sign_in():
    with alone():
        d = kept()
        d.setdefault("host", "urn:uuid:%s" % uuid.uuid4())
        keep(d)
    state, nonce, verifier = (secrets.token_urlsafe(48) for _ in range(3))
    back, came = {}, threading.Event()

    class Page(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            url = urllib.parse.urlsplit(self.path)
            q = {k: v[0] for k, v in urllib.parse.parse_qs(url.query).items()}
            mine = url.path == "/auth/callback" and hmac.compare_digest(q.get("state", "").encode(), state.encode())
            if mine and not came.is_set():
                back.update(q)
                came.set()
            title, text = ("Not signed in", "You can close this page.") if not mine or q.get("error") else ("Back to Wilco", "Wilco takes it from here. You can close this page.")
            body = (DONE % (title, text)).encode()
            self.send_response(200 if mine else 404)
            for k, v in (("Content-Type", "text/html; charset=utf-8"), ("Content-Length", str(len(body))), ("Cache-Control", "no-store"), ("Referrer-Policy", "no-referrer")):
                self.send_header(k, v)
            self.end_headers()
            self.wfile.write(body)
        def log_message(self, *_):               # the address holds the code
            pass

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Page)     # listening first, then the browser
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()
    here = "http://127.0.0.1:%d/auth/callback" % server.server_address[1]
    ask = dict(client_id=d.get("client_id") or "dynamic_agent_client", ext_agent_host_id=d["host"], response_type="code", redirect_uri=here, scope=SCOPE,
               resource=RESOURCE, state=state, nonce=nonce, code_challenge_method="S256", code_challenge=pad(hashlib.sha256(verifier.encode()).digest()))
    if not d.get("client_id"):
        ask["agent_name_hint"] = "Wilco"
    try:
        subprocess.run([os.environ.get("VD_BROWSER") or "/usr/bin/open", AUTH + "/api/accounts/authorize?" + urllib.parse.urlencode(ask)], check=True, timeout=30,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        app, end = os.getppid(), time.time() + PATIENCE
        while not came.wait(0.5):
            if time.time() > end or os.getppid() != app:     # or Wilco was closed meanwhile
                raise Problem(SIGN_IN, "nobody came back from the browser")
    except (OSError, subprocess.SubprocessError):
        raise Problem(OTHER, "the browser didn't open")
    finally:
        threading.Thread(target=server.shutdown, daemon=True).start()
    if back.get("error"):
        raise Problem(SAID_NO if back["error"] == "access_denied" else OTHER, "said no" if back["error"] == "access_denied" else "the page came back with an error")
    client = back.get("client_id") or d.get("client_id")
    if not client or not back.get("code"):
        raise Problem(OTHER, "the page came back without a code")
    now = time.time()
    status, j = call(AUTH + "/api/accounts/oauth/token", dict(grant_type="authorization_code", code=back["code"], code_verifier=verifier, redirect_uri=here, client_id=client, resource=RESOURCE))
    if status != 200:
        raise refused(status, j, "sign-in")
    sub = who(j.get("id_token"), client, nonce)
    if MAY not in str(j.get("scope") or back.get("scope") or "").split():
        with alone():
            forget(dict(d, client_id=client))
        raise Problem(SAID_NO, "signed in, but without the plan")
    if not j.get("refresh_token"):
        raise Problem(OTHER, "no refresh token")
    new = dict(host=d["host"], client_id=client, sub=sub)
    take(new, j, now)
    with alone():
        keep(new)
    return "yes"

# ---- using it
def signed_in(d):
    return bool(d.get("refresh") and d.get("client_id") and time.time() - d.get("since", 0) < 30 * 86400)

def token():
    """codex asks when it starts and every KEEPS seconds, and at once when OpenAI turned the key away. It can't say which of these
    it is. So: the same codex again before its time means that the key is worth nothing any more, however young it is."""
    with alone():
        d = kept()
        if not signed_in(d):
            raise Problem(SIGN_IN, "nobody is signed in")
        now, asks = time.time(), str(os.getppid())
        given = {p: t for p, t in (d.get("given") or {}).items() if 0 <= now - t < 3600}
        again = now - given.get(asks, 0) < KEEPS - 60
        if again or not d.get("key") or d.get("until", 0) - now < KEEPS + 60:
            status, j = call(AUTH + "/api/accounts/oauth/token", dict(grant_type="refresh_token", refresh_token=d["refresh"], client_id=d["client_id"], resource=RESOURCE))
            if status != 200:
                e = refused(status, j, "refresh")
                if e.code == SIGN_IN:            # taken back in ChatGPT's settings, or too old
                    forget(d)
                raise e
            take(d, j, now)
            given = {}
        d["given"] = dict(given, **{asks: now})
        keep(d)
        return d["key"]

def models():
    status, j = call(API + "/models", key=token())
    if status != 200:
        raise refused(status, j, "models")
    found = j.get("data") or j.get("models") or []
    return "\n".join(m["slug"] for m in found if isinstance(m, dict) and m.get("visibility") == "list" and isinstance(m.get("slug"), str))

def sign_out():
    with alone():
        d = kept()
        if d.get("refresh"):
            try:
                status, _ = call(AUTH + "/api/accounts/oauth/revoke", dict(token=d["refresh"], token_type_hint="refresh_token", client_id=d.get("client_id", "")))
            except Problem:
                status = 0
            forget(d)                            # here it is gone in any case
            if status != 200:
                raise Problem(NO_LINE, "forgotten here; OpenAI didn't confirm")
    return "yes"

if __name__ == "__main__":
    do = {"sign-in": sign_in, "status": lambda: "yes" if signed_in(kept()) else "no", "token": token, "models": models, "sign-out": sign_out}.get(" ".join(sys.argv[1:]))
    if not do:
        sys.exit(__doc__)
    try:
        said = do()
    except Problem as e:
        print(e, file=sys.stderr)
        sys.exit(e.code)
    except OSError as e:                         # a full disk, a folder nobody may write in
        print(type(e).__name__, file=sys.stderr)
        sys.exit(OTHER)
    print(said)
    sys.exit(SIGN_IN if said == "no" else 0)
