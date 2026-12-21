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
        $parts = @()
        # A piece can hold more than one phrase: read until the file ends.
        while ($true) {
            $r = $engine.Recognize()
            if ($null -eq $r) { break }
            if ($r.Text) { $parts += $r.Text }
        }
        $engine.SetInputToNull()
        $text = ($parts -join ' ').Trim()
        if ($text) {
            $text = $text.Substring(0, 1).ToUpper() + $text.Substring(1)
            if ($text -notmatch '[.?!]$') { $text += '.' }
        }
        Say-Line @{ id = $id; text = $text }
    } catch {
        try { $engine.SetInputToNull() } catch {}
        Say-Line @{ id = $id; text = ''; error = "$($_.Exception.Message)" }
    }
}
