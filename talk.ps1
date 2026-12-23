# talk.ps1 "App" ["Another app" ...]       talk.sh for Windows. For example:  .\talk.ps1 "Calculator" "Google Chrome"
# Opens a Claude Code session whose ONLY tools are look / do / use_app on the apps you name here. It can switch between
# the apps you named and nothing else. Things that delete, send, pay or agree to something wait for your yes (said
# out loud, or the Yes button beside the question); without it they are not done.
#   $env:VD_ANY = 1            any app on this PC except terminals and password managers (no names needed)
#   $env:VD_LISTEN = 1         hands-free: hear.py listens, and what you say is sent when you pause (listen.ps1)
#   $env:VD_MODEL = "haiku"    or  .\talk.ps1 --model haiku "Notepad"      (Sonnet by default)
#   $env:VD_PILL = 0           no pill;  $env:VD_ONCE = "a request"  runs one request and ends (tests)
# Run it with:  powershell -NoProfile -ExecutionPolicy Bypass -File talk.ps1 "App"   (the tray app, Wilco.exe, does).

$ErrorActionPreference = 'Stop'
$Here = $PSScriptRoot
$Rest = @($args)
$Model = if ($env:VD_MODEL) { $env:VD_MODEL } else { 'sonnet' }
if ($Rest.Count -ge 2 -and $Rest[0] -eq '--model') { $Model = $Rest[1]; $Rest = @($Rest | Select-Object -Skip 2) }
$Any = $env:VD_ANY -eq '1'
if ($Rest.Count -lt 1 -and -not $Any) {
    Write-Output 'usage: talk.ps1 "App" ["Another app" ...]   (or $env:VD_ANY=1: any app)'
    exit 2
}
$Pill = if ($env:VD_PILL) { $env:VD_PILL } else { '1' }
$Id = if ($env:VD_ID) { $env:VD_ID } else { "vd$PID" }
# Logs and sound pieces: VD_HOME\run (the tray app sets VD_HOME to %APPDATA%\Wilco), else next to the scripts.
$Run = if ($env:VD_HOME) { Join-Path $env:VD_HOME 'run' } else { Join-Path $Here 'run' }
New-Item -ItemType Directory -Force -Path $Run | Out-Null
# The stop, confirm and answer files: vd (started by Claude Code) and hear.py must look in the same folder.
if (-not $env:VD_RUNDIR) { $env:VD_RUNDIR = $Run }
$Tmp = Join-Path ([IO.Path]::GetTempPath()) ("wilco-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $Tmp | Out-Null
$Cfg = Join-Path $Tmp 'mcp.json'
$Set = Join-Path $Tmp 'settings.json'
$Utf8 = New-Object System.Text.UTF8Encoding $false
function Write-Utf8($path, $text) { [IO.File]::WriteAllText($path, $text, $Utf8) }

# The screen tool, as an MCP server: only the named apps (pid:123=Name is one window by its process, for tests).
$Vd = Join-Path $Here 'vd.exe'
$VdArgs = @('mcp')
if ($Any) { $VdArgs += '--any' }
foreach ($a in $Rest) {
    if ($a.StartsWith('pid:')) { $VdArgs += @('--pid', $a.Substring(4)) } else { $VdArgs += @('--app', $a) }
}
if ($env:VD_NO_LOG -ne '1') { $VdArgs += @('--log', (Join-Path $Run 'talk.jsonl')) }
$ServerEnv = @{ VD_RUNDIR = $env:VD_RUNDIR }
if ($env:VD_LOG_WORDS -eq '1') { $ServerEnv.VD_LOG_WORDS = '1' }
$Hooks = @{}
if ($Pill -ne '0') {
    $ServerEnv.VD_OVERLAY = $Id
    # Claude Code runs hook commands in a shell: a quoted path with forward slashes works in all of them.
    $Tell = @(@{ hooks = @(@{ type = 'command'; command = ('"' + ($Vd -replace '\\', '/') + '" show --id ' + $Id + ' --hook') }) })
    $Hooks = @{ UserPromptSubmit = $Tell; Stop = $Tell }
}
$Server = @{ command = $Vd; args = $VdArgs; env = $ServerEnv }
Write-Utf8 $Cfg (@{ mcpServers = @{ screen = $Server } } | ConvertTo-Json -Depth 10)
Write-Utf8 $Set (@{ hooks = $Hooks } | ConvertTo-Json -Depth 10)

if ($Pill -ne '0') {   # the pill; it ends when this script ends
    Start-Process -FilePath $Vd -ArgumentList @('overlay', '--id', $Id, '--parent', $PID) -WindowStyle Hidden
}

# The system prompt: the apps by name, or the any-app rule.
$Names = @($Rest | ForEach-Object { if ($_ -match '^pid:[^=]*=(.*)$') { $Matches[1] } else { $_ } })
$AppsText = if ($Any) { 'any app on this PC (open one by giving do or look its name), except terminals and password managers, which are refused' } else { $Names -join ', ' }
$Prompt = [IO.File]::ReadAllText((Join-Path $Here 'prompt.txt'), $Utf8).Trim()
# prompt.txt is written for the Mac: its Mac words, in the old version and the new (07ab7be), said for Windows.
$Prompt = $Prompt.Replace('Mac apps', 'Windows apps').Replace('use the Mac', 'use the PC').Replace('ctrl+cmd+f, option+left, f5', 'ctrl+shift+t, alt+left, f5').Replace('{APPS}', $AppsText)
Remove-Item Env:CLAUDECODE -ErrorAction SilentlyContinue

if ($env:VD_LISTEN -eq '1') {
    # Hands-free (hear.py): what you say is sent when you pause. Speech may not all be meant for it, so it is told so.
    $Prompt += ' You hear the person through a microphone that is always on, cut into messages where they pause. Some of what arrives may not be meant for you (they are talking to someone else, or the TV is on), and a long sentence may arrive in two parts. Act only on clear requests for you. If a message is not a request for you, reply with just - and do nothing. If it is plainly the first half of one, or only tells you something there is nothing to do with yet, reply with just ... and do nothing; use it when the rest comes. An answer to a form that is open is a request too (a name, a number, a choice): if you do not know whether one is open, look.'
    $PromptFile = Join-Path $Tmp 'prompt.txt'
    Write-Utf8 $PromptFile $Prompt
    $Extra = @()
    if ($env:VD_FEED) { $Extra += @('--feed', $env:VD_FEED) }
    if ($env:VD_HEAR_LOG) { $Extra += @('--log', $env:VD_HEAR_LOG) }
    if ($env:VD_EARLY) { $Extra += @('--early', $env:VD_EARLY) }
    if ($env:VD_EARS) { $Extra += @('--ears', $env:VD_EARS) }
    if ($Pill -ne '0') { $Extra += @('--overlay-id', $Id) }
    $Pause = if ($env:VD_PAUSE) { $env:VD_PAUSE } else { '800' }
    # Which Python: the one the tray app found, else vd.exe looks for one that really starts.
    $Py = $env:VD_PYTHON
    if (-not $Py) {
        $Was = [Console]::OutputEncoding
        try { [Console]::OutputEncoding = $Utf8 } catch { }     # for a path with an accent in it
        $Py = & $Vd python
        $Found = $LASTEXITCODE -eq 0
        try { [Console]::OutputEncoding = $Was } catch { }
        if (-not $Found) { exit 3 }
    }
    $PyArgs = @()
    if ((Split-Path $Py -Leaf) -eq 'py.exe') { $PyArgs = @('-3') }
    # -I: nothing from the current folder or PYTHON* variables; -X utf8: pipes and files in UTF-8.
    & $Py @PyArgs -I -X utf8 (Join-Path $Here 'hear.py') --mcp-config $Cfg --settings $Set --model $Model `
        --prompt-file $PromptFile --pause $Pause @Extra
    exit $LASTEXITCODE
}

# Typing (no microphone): Claude Code in this window, with the two settings that hear.py gives it: no copy of the talk
# stays, and long windows arrive whole.
$env:CLAUDE_CODE_SKIP_PROMPT_HISTORY = '1'
$env:MAX_MCP_OUTPUT_TOKENS = '60000'
$PromptFile = Join-Path $Tmp 'prompt.txt'
Write-Utf8 $PromptFile $Prompt
$Claude = Join-Path $env:USERPROFILE '.local\bin\claude.exe'
if (-not (Test-Path $Claude)) { $Claude = (Get-Command claude -ErrorAction Stop).Source }
$Once = @()
if ($env:VD_ONCE) { $Once = @('-p', $env:VD_ONCE) + @(($env:VD_ONCE_FLAGS -split ' ') | Where-Object { $_ }) }
# '""' is an empty argument: PowerShell 5.1 drops a plain '' when it starts a program.
& $Claude --no-chrome --mcp-config $Cfg --strict-mcp-config --tools '""' `
    --allowedTools 'mcp__screen__look,mcp__screen__do,mcp__screen__use_app' `
    --setting-sources project --settings $Set --model $Model --system-prompt-file $PromptFile @Once
exit $LASTEXITCODE
