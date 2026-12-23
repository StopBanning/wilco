# stt.ps1: speech to text for Wilco on Windows, speaking `larynx serve`'s JSON lines, until Larynx for Windows has
# its own `serve` (Larynx's W10). It uses Windows' own on-device recognizer (System.Speech, in every Windows 10 and 11
# with a speech language installed: Settings > Time & language > Speech). Nothing leaves the PC.
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File stt.ps1
#   in:  {"cmd":"transcribe","path":"C:\\...\\piece-1-1.wav","mode":"ai","id":1}
#   out: {"event":"ready","engine":"System.Speech","culture":"en-US"}   once, at the start
#        {"id":1,"text":"Open Notepad."}                                 one line per request
#        {"event":"error","error":"..."}                                 when no recognizer is installed
#
# Larynx writes sentences with a capital and a full stop, and hear.py's "does it sound finished?" rule needs the full
# stop: dictation here has none, so one is added. VD_STT_CULTURE picks the language (for example en-GB).
# VD_STT_WORDS=0 leaves out Wilco's own words (see below), for tests.

$ErrorActionPreference = 'Stop'
$utf8 = New-Object System.Text.UTF8Encoding $false
[Console]::OutputEncoding = $utf8
[Console]::InputEncoding = $utf8

function Say-Line($obj) {
    [Console]::Out.WriteLine(($obj | ConvertTo-Json -Compress))
    [Console]::Out.Flush()
}

try {
    Add-Type -AssemblyName System.Speech
    $all = [System.Speech.Recognition.SpeechRecognitionEngine]::InstalledRecognizers()
    if ($all.Count -eq 0) { throw 'no speech recognizer is installed (Settings > Time & language > Speech)' }
    $want = if ($env:VD_STT_CULTURE) { $env:VD_STT_CULTURE } else { [System.Globalization.CultureInfo]::CurrentUICulture.Name }
    $info = $all | Where-Object { $_.Culture.Name -eq $want } | Select-Object -First 1
    if (-not $info) { $info = $all | Where-Object { $_.Culture.TwoLetterISOLanguageName -eq $want.Substring(0, 2) } | Select-Object -First 1 }
    if (-not $info) { $info = $all[0] }
    $engine = New-Object System.Speech.Recognition.SpeechRecognitionEngine $info
    $engine.LoadGrammar((New-Object System.Speech.Recognition.DictationGrammar))
    # The few words that Wilco itself acts on, and its name, which no dictionary has: the dictionary alone made "They will
    # go" of "Hey Wilco", and "To stop" of "Stop" (22 Dec, Windows' own voices). Each one is a whole phrase, because with
    # "stop" alone in here "Stop it" came out as "To stop it", and "Wait, stop" as "Way to stop" (23 Dec). "Yes" isn't one
    # of them: the dictionary gets it right, and a wrong "yes" could do the most harm.
    if ($info.Culture.TwoLetterISOLanguageName -eq 'en' -and $env:VD_STT_WORDS -ne '0') {
        try {
            $name = if ("$env:VD_NAME".Trim()) { "$env:VD_NAME".Trim() } else { 'Wilco' }
            foreach ($more in $false, $true) {
                $c = New-Object System.Speech.Recognition.Choices
                $c.Add([string[]]$(if ($more) { "hey $name", "okay $name" } else {
                    'stop', "$name stop", 'stop it', 'stop that', 'please stop', 'stop please', 'okay stop', 'wait stop', 'stop now', 'stop right there',
                    'cancel', 'cancel that', 'never mind', 'forget it', 'hold on', 'stop listening', 'no', "hey $name", $name, 'wake up', "$name wake up" }))
                $b = New-Object System.Speech.Recognition.GrammarBuilder
                $b.Culture = $info.Culture
                $b.Append($c)
                if ($more) { $b.AppendDictation() }          # "Hey Wilco, open Notepad"
                $g = New-Object System.Speech.Recognition.Grammar $b
                $g.Name = if ($more) { 'its name, and more' } else { 'own' }
                $engine.LoadGrammar($g)
            }
        } catch { }                                          # the dictionary alone still hears most of what is said
    }
    $engine.BabbleTimeout = [TimeSpan]::FromSeconds(0)
    $engine.InitialSilenceTimeout = [TimeSpan]::FromSeconds(0)
    $engine.EndSilenceTimeout = [TimeSpan]::FromMilliseconds(500)
} catch {
    Say-Line @{ event = 'error'; error = "$($_.Exception.Message)" }
    exit 1
}

Say-Line @{ event = 'ready'; engine = 'System.Speech'; culture = $info.Culture.Name }

while ($true) {
    $line = [Console]::In.ReadLine()
    if ($null -eq $line) { break }
    if (-not $line.Trim()) { continue }
    $id = $null
    try {
        $req = $line | ConvertFrom-Json
        $id = $req.id
        if ($req.cmd -ne 'transcribe') { Say-Line @{ id = $id; error = "unknown cmd $($req.cmd)" }; continue }
        $engine.SetInputToWaveFile($req.path)
        $parts = @(); $sure = @(); $stops = $false
        # A piece can hold more than one phrase: read until the file ends. Then the recognizer has no input any more, and
        # Recognize says so with an error (22 Dec: that error threw away the words of every piece). Nothing back for one
        # phrase means that it understood nothing there; the next one may still come.
        for ($n = 0; $n -lt 50; $n++) {
            try { $r = $engine.Recognize() } catch { if ($n -gt 0) { break }; throw }
            if ($r -and $r.Text) {
                $own = $r.Grammar.Name -eq 'own'
                # "Stop, please" came out as "Stop" and "east", and it was 0.19 sure of that one (23 Dec). A stop counts more.
                if ($stops -and -not $own -and $r.Confidence -lt 0.3) { $sure += ('left out {0:N2}' -f $r.Confidence); continue }
                $stops = $own -and $r.Text -match 'stop|cancel|never mind|forget it|hold on'
                $parts += $(if ($own -and $r.Text -like '* stop') { 'stop' } else { $r.Text })
                $sure += ('{0} {1:N2}' -f $r.Grammar.Name, $r.Confidence).Trim()
            }
        }
        $engine.SetInputToNull()
        $text = ($parts -join ' ').Trim()
        if ($text) {
            $text = $text.Substring(0, 1).ToUpper() + $text.Substring(1)
            if ($text -notmatch '[.?!]$') { $text += '.' }
        }
        Say-Line @{ id = $id; text = $text; sure = ($sure -join ', ') }
    } catch {
        try { $engine.SetInputToNull() } catch {}
        Say-Line @{ id = $id; text = ''; error = "$($_.Exception.Message)" }
    }
}
