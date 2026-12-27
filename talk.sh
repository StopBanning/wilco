#!/bin/zsh
# talk.sh "App" ["Another app" ...]      e.g.  talk.sh "Calculator"      or  talk.sh "Calculator" "Google Chrome"
# Opens a Claude Code session whose ONLY tools are look / do / use_app on the apps you name here.
# Talk to it with Larynx (hold the key, speak, let go, press Enter) or type. It can switch between the apps you
# named and nothing else. Things that delete, send, pay or agree to something wait for your yes (said out loud, or the
# Yes button beside the question); without it they are not done.
# Model: Sonnet unless you set VD_MODEL (for example  VD_MODEL=haiku talk.sh "Notes").
# VD_AI=gemini lets Google's Gemini do the work instead, VD_AI=chatgpt OpenAI's ChatGPT (both hands-free only). They need the company's
# own program and one sign-in: Google's agy with `agy login`, OpenAI's codex with `python3 chatgpt_account.py sign-in`.
# Run it from the Claude app's terminal, or grant Terminal "Accessibility" and "Screen Recording" first
# (the helper borrows the permissions of the app it is started from).
[[ $# -ge 1 || "$VD_ANY" == 1 ]] || { echo 'usage: talk.sh "App" ["Another app" ...]   (or VD_ANY=1 talk.sh: any app)'; exit 2; }
HERE="${0:A:h}"; AI="${VD_AI:-claude}"; MODEL="$VD_MODEL"
if [[ "$1" == --model ]]; then MODEL="$2"; shift 2; fi   # talk.sh --model haiku "Calculator" (or set VD_MODEL)   # Sonnet: fastest in our races
[[ "$AI" == claude ]] && MODEL="${MODEL:-sonnet}"
[[ "$AI" == claude || "$VD_LISTEN" == 1 ]] || { echo "VD_AI=$AI needs VD_LISTEN=1: without the microphone, talk.sh is a Claude Code session."; exit 2; }
# On screen: a small pill at the top says what it heard and what it is doing, and the
# answer is written under it. Hands-free (VD_LISTEN=1), answers and questions are also said out loud, with the
# microphone shut while it speaks (VD_SPEAK=0: silent). VD_PILL=0 turns the pill off. VD_ONCE="a request" runs one request and
# exits (for tests).
PILL="${VD_PILL:-1}"; ID="${VD_ID:-vd$$}"
RUN="${VD_HOME:+$VD_HOME/run}"; RUN="${RUN:-$HERE/run}"      # the Mac app sets VD_HOME: its own folder is not for writing
mkdir -p "$RUN"
TMP="$(mktemp -d)"; CFG="$TMP/mcp.json"; SET="$TMP/settings.json"
python3 -I -c 'import json,os,sys
here, cfg, sett, pill, ident, run, anyapp = sys.argv[1:8]
args=["mcp"] + (["--any"] if anyapp == "1" else [])
for a in sys.argv[8:]: args += (["--pid", a[4:]] if a.startswith("pid:") else ["--app", a])   # pid:123=Name: a window with no app bundle (tests)
server={"command":here+"/vd","args":args+([] if os.environ.get("VD_NO_LOG")=="1" else ["--log",run+"/talk.jsonl"])}
hooks={}
if pill != "0":
    server["env"]={"VD_OVERLAY":ident}
    tell=[{"hooks":[{"type":"command","command":"\x27"+here+"/vd\x27 show --id "+ident+" --hook"}]}]
    hooks={"UserPromptSubmit":tell,"Stop":tell}
if os.environ.get("VD_LOG_WORDS")=="1": server.setdefault("env",{})["VD_LOG_WORDS"]="1"
if os.environ.get("VD_LISTEN")=="1" and os.environ.get("VD_AI","claude")=="claude" and os.environ.get("VD_SAY")!="0": server.setdefault("env",{})["VD_SAY"]="1"   # its closing words come with its last step
json.dump({"mcpServers":{"screen":server}}, open(cfg,"w"))
json.dump({"hooks":hooks}, open(sett,"w"))' "$HERE" "$CFG" "$SET" "$PILL" "$ID" "$RUN" "${VD_ANY:-0}" "$@"
[[ "$PILL" != 0 ]] && "$HERE/vd" overlay --id "$ID" --parent $$ </dev/null >/dev/null 2>&1 &!     # ends when this session ends
ONCE=(); [[ -n "$VD_ONCE" ]] && ONCE=(-p "$VD_ONCE" ${=VD_ONCE_FLAGS})
PROMPT="$(<"$HERE/prompt.txt")"
NAMES=(); for x in "$@"; do NAMES+=("${x#pid:*=}"); done; set -- "${NAMES[@]}"
# Any app (VD_ANY=1): the prompt names the rule instead of a list.
[[ "$VD_ANY" == 1 ]] && set -- "any app on this Mac (open one by giving do or look its name), except terminals and password managers, which are refused"
if [[ "$VD_LISTEN" == 1 ]]; then
  # Hands-free (hear.py): what you say is sent when you pause. Speech may not all be meant for it, so it is told so.
  PROMPT="${PROMPT//\{APPS\}/${(j:, :)@}} You hear the person through a microphone that is always on, cut into messages where they pause. Some of what arrives may not be meant for you (they are talking to someone else, or the TV is on), and a long sentence may arrive in two parts. Act only on clear requests for you. If a message is not a request for you, reply with just - and do nothing. If it is plainly the first half of one, or only tells you something there is nothing to do with yet, reply with just ... and do nothing; use it when the rest comes. An answer to a form that is open is a request too (a name, a number, a choice): if you do not know whether one is open, look."
  EXTRA=(); [[ -n "$VD_FEED" ]] && EXTRA+=(--feed "$VD_FEED"); [[ -n "$VD_HEAR_LOG" ]] && EXTRA+=(--log "$VD_HEAR_LOG")
  [[ -n "$VD_EARLY" ]] && EXTRA+=(--early "$VD_EARLY"); [[ -n "$VD_EARS" ]] && EXTRA+=(--ears "$VD_EARS")
  [[ "$PILL" != 0 ]] && EXTRA+=(--overlay-id "$ID")
  exec python3 -I "$HERE/hear.py" --mcp-config "$CFG" --settings "$SET" --ai "$AI" --model "$MODEL" --prompt "$PROMPT" \
    --pause "${VD_PAUSE:-800}" "${EXTRA[@]}"
fi
# Typing instead of talking, with the two settings that hear.py gives it: no copy of the talk stays, and long windows arrive whole.
exec env -u CLAUDECODE CLAUDE_CODE_SKIP_PROMPT_HISTORY=1 MAX_MCP_OUTPUT_TOKENS=60000 claude --no-chrome --mcp-config "$CFG" --strict-mcp-config --tools "" \
  --allowedTools "mcp__screen__look,mcp__screen__do,mcp__screen__use_app" \
  --setting-sources project --settings "$SET" --model "$MODEL" \
  --system-prompt "${PROMPT//\{APPS\}/${(j:, :)@}}" "${ONCE[@]}"
