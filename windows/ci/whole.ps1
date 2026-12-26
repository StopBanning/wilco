# whole.ps1 <folder>: the download from start to finish on GitHub's Windows, the way a person uses it. Wilco.exe starts
# talk.ps1; that starts the pill and hear.py; hear.py starts the microphone's program, the speech recognizer and Claude
# Code; and vd.exe presses the keys in Notepad. The microphone and Claude are stand-ins (stand-ins.py): GitHub has no
# person in front of a microphone, and no account.
# Three times. With this PC's Python. With one that is an app package, as the Microsoft Store's is: what such a program
# makes straight in AppData, Windows keeps apart from all other programs, and hear.py's "stop", "yes" and Claude's
# instructions are files in %APPDATA%\Wilco\run, a folder that Wilco.exe and talk.ps1 make before Python starts. In these
# two the recognizer is a stand-in too, so that nothing is misheard. And with real speech: Windows' own voice speaks,
# ears.exe cuts it, and stt.ps1 has Windows' own recognizer turn it into words.
param([Parameter(Mandatory)][string]$Download)
$Transcript = 'whole-transcript.txt'
. (Join-Path $PSScriptRoot 'common.ps1')
. (Join-Path $PSScriptRoot 'keys.ps1')
$Utf8 = New-Object System.Text.UTF8Encoding $false

# GitHub's Windows has the microphone's switch off, and then Wilco.exe waits until somebody turns it on.
foreach ($root in 'HKLM:\SOFTWARE', 'HKCU:\Software') {
    foreach ($k in 'microphone', 'microphone\NonPackaged') {
        $key = "$root\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\$k"
        if (Test-Path $key) { Set-ItemProperty -Path $key -Name Value -Value 'Allow' }
    }
}

function Notepad { Get-Process notepad -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1 }
if (-not (Notepad)) { Start-Process notepad.exe }
$np = WaitFor { Notepad }

# A folder with the stand-ins for one test, and what they and this script tell each other there.
function New-Test([string]$name) {
    $script:H = Join-Path $Work $name; $script:Said = 0
    New-Item -ItemType Directory -Force "$H\bin", "$H\say" | Out-Null
    foreach ($r in 'ears', 'larynx', 'claude') {
        Set-Content "$H\bin\$r.cmd" "@`"$RealPy`" -I -X utf8 `"$PSScriptRoot\stand-ins.py`" $r `"$H`" %*" -Encoding ascii
    }
}
function Notes {
    foreach ($n in @(Get-ChildItem "$H\notes-*.txt" -ErrorAction SilentlyContinue)) {
        $f = [IO.File]::Open($n.FullName, 'Open', 'Read', 'ReadWrite')     # also while a stand-in is writing in it
        $r = New-Object IO.StreamReader $f, $Utf8
        try { $r.ReadToEnd() -split "`r?`n" | Where-Object { $_ } } finally { $r.Dispose() }
    }
}
function Noted([string]$like, [int]$seconds = 20, [int]$times = 1) {
    WaitFor { $n = @(Notes | Where-Object { $_ -like $like }); if ($n.Count -ge $times) { $n[-1] } } $seconds
}
# Windows' own voice, into a file of the kind that ears.exe writes, with quiet before and after the words.
function Voice {
    if (-not $script:TheVoice) { Add-Type -AssemblyName System.Speech; $script:TheVoice = New-Object System.Speech.Synthesis.SpeechSynthesizer }
    return $script:TheVoice
}
function Say-Into([string]$file, [string]$words) {
    $v = Voice
    $b = New-Object System.Speech.Synthesis.PromptBuilder
    $b.AppendBreak([TimeSpan]::FromMilliseconds(300)); $b.AppendText($words); $b.AppendBreak([TimeSpan]::FromMilliseconds(1200))
    $v.SetOutputToWaveFile($file, (New-Object System.Speech.AudioFormat.SpeechAudioFormatInfo 16000, 'Sixteen', 'Mono'))
    $v.Speak($b); $v.SetOutputToNull()
}
function Speak([string]$words) {
    $script:Said++
    if (-not $script:Aloud) { [IO.File]::WriteAllText("$H\say\next", $words, $Utf8); Rename-Item "$H\say\next" "$($script:Said).txt"; return }
    Say-Into "$H\say\next" $words
    Rename-Item "$H\say\next" "$($script:Said).wav"
}
function Begin([string]$exe, [string]$with, [hashtable]$env2, [bool]$typed = $false) {
    $i = New-Object System.Diagnostics.ProcessStartInfo $exe, $with
    $i.UseShellExecute = $false; $i.WorkingDirectory = $Download; $i.CreateNoWindow = $true; $i.RedirectStandardInput = $typed
    $all = @{ PATH = "$H\bin;$env:PATH"; VD_EARS = "$H\bin\ears.cmd"; VD_LARYNX = "$H\bin\larynx.cmd"; VD_SPEAK = '0'; VD_SOUNDS = '0'; WHOLE_APP = "$($np.Id)=Notepad"; REAL_EARS = "$Download\ears.exe" } + $env2
    if ($script:Aloud) { $all.Remove('VD_LARYNX') }        # then hear.py takes stt.ps1, Windows' own recognizer
    foreach ($k in $all.Keys) { $i.EnvironmentVariables[$k] = $all[$k] }
    $p = [System.Diagnostics.Process]::Start($i); $script:Mine.Add($p); return $p
}
function Running { @(Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -like "*$H*" -or $_.CommandLine -like '*hear.py*' -or $_.CommandLine -like '*talk.ps1*' }) }

function Whole([string]$python, [string]$name, [bool]$aloud = $false) {
    $script:Aloud = $aloud
    New-Test ($name -replace '\W', '-')
    New-Item -ItemType Directory -Force "$env:APPDATA\Wilco" | Out-Null
    [IO.File]::WriteAllText("$env:APPDATA\Wilco\settings.json", '{"listenOnOpening": true}', $Utf8)
    $w = Begin (Join-Path $Download 'Wilco.exe') '' @{ VD_PYTHON = $python }
    $id = "wilco$($w.Id)"
    $starts = [bool](Noted 'claude starts*' 25)
    Check $starts 'opened, it listens by itself, and starts Claude Code'
    if (-not $starts) {
        $null = Start-Process (Join-Path $Download 'Wilco.exe') '--check' -NoNewWindow -Wait -PassThru -RedirectStandardOutput "$H\check.txt"
        Get-Content "$H\check.txt", "$env:APPDATA\Wilco\wilco.log" -ErrorAction SilentlyContinue | ForEach-Object { Say "      $_" }
        Say '      -- what the stand-ins saw:'; Notes | ForEach-Object { Say "      $_" }
        Say '      -- what runs:'; Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -match 'claude|hear\.py|stand-ins' } | ForEach-Object { Say "      $($_.ProcessId) from $($_.ParentProcessId): $($_.CommandLine)" }
        Say '      -- its own log:'; Get-ChildItem "$env:APPDATA\Wilco\run" -Recurse | ForEach-Object { Say "      $($_.FullName) $($_.Length)" }
        Get-Content "$env:APPDATA\Wilco\run\hear-live.jsonl" -Tail 12 -ErrorAction SilentlyContinue | ForEach-Object { Say "      $_" }
        $w.Kill(); return
    }
    Say "      hear.py runs on: $((Running | Where-Object { $_.CommandLine -like '*hear.py*' -and $_.Name -like 'py*' } | Select-Object -First 1).ExecutablePath)"
    Check ([bool](Noted 'claude: its instructions are there*' 5)) 'Claude Code gets its instructions'
    Check ([bool](Noted 'ears: the folder for sound is there' 10)) 'the microphone''s program finds the folder for sound'
    $folder = "$(Noted 'claude: the hands'' folder is *' 5)" -replace '^.*? folder is ', ''
    Say "      the folder they share: $folder"
    $pill = WaitFor { [Win]::Top() | Where-Object { $_.Title -eq "vd.overlay.$id" -and $_.Visible } | Select-Object -First 1 }
    Check ([bool]$pill) 'the pill is there'

    Speak 'Press return for me.'
    $r = Noted 'claude is asked: *' 10
    Say "      $r"
    Check ($r -like '*Press return for me.') 'what is said reaches Claude Code'
    $asks = $folder -and (WaitFor { Test-Path (Join-Path $folder "vd-confirm-$id") } 10)
    Check ([bool]$asks) 'the hands ask before they press Return'
    Start-Sleep -Milliseconds 1500
    $pill = [Win]::Top() | Where-Object { $_.Title -eq "vd.overlay.$id" } | Select-Object -First 1
    if ($pill -and $pill.R.B -gt $pill.R.T) { (Picture $pill.R "whole-$($name -replace '\W', '-')-question").Dispose() }
    Speak 'Yes.'
    $r = Noted 'hands: *' 8
    Say "      $r"
    Check ($r -match 'key return') 'a spoken "yes" reaches the hands'
    $null = Noted 'hands: *' 30       # without it, the question ends by itself after 25 s

    Speak 'Keep going for me.'
    Say "      $(Noted 'claude is asked: *' 10 2)"
    Start-Sleep -Milliseconds 1500
    $t = Get-Date; Speak 'Stop.'
    $r = Noted 'hands: *' 10 2
    $took = '{0:N1}' -f ((Get-Date) - $t).TotalSeconds
    Say "      $r"
    Check ($r -match 'the person said stop') "a spoken `"stop`" reaches the hands ($took s)"
    Check ([bool](Noted 'claude: interrupted' 3)) 'and interrupts Claude Code'

    # The stop key: the person's Esc stops it, and one that Wilco presses itself does not.
    Start-Sleep -Milliseconds 800
    Speak 'Press escape for me.'
    $r = Noted 'hands: *' 15 3
    Say "      $r"
    Check ($r -match 'key escape' -and $r -notmatch 'the person said stop') 'an Esc that Wilco presses itself does not stop it'
    Speak 'Keep going for me.'
    Say "      $(Noted 'claude is asked: *' 10 4)"
    Start-Sleep -Milliseconds 1500
    $t = Get-Date; Press $VK_ESC
    $r = Noted 'hands: *' 10 4
    $took = '{0:N1}' -f ((Get-Date) - $t).TotalSeconds
    Say "      $r"
    Check ($r -match 'the person said stop') "the person's Esc does ($took s)"
    Check ([bool](Noted 'claude: interrupted' 3 2)) 'and interrupts Claude Code too'

    # What stays on the PC: while Wilco is open, only the menu's own file has the words; afterwards nothing has.
    function With-Words { @(Get-ChildItem "$env:APPDATA\Wilco" -Recurse -File | Where-Object { Select-String -LiteralPath $_.FullName -SimpleMatch 'Press return for me', 'Keep going for me' -Quiet } | ForEach-Object Name) }
    $while = With-Words
    Check ("$while" -eq 'what-it-heard.log') "while it is open, 'Show what it heard' has the words, and no other file: $while"
    $tray = [Win]::Top() | Where-Object { $_.Class -eq 'WilcoTray' -and $_.Pid -eq $w.Id } | Select-Object -First 1
    if ($tray) { $null = [Win]::PostMessageW($tray.H, 0x10, [IntPtr]::Zero, [IntPtr]::Zero) }     # WM_CLOSE
    Check ($w.WaitForExit(8000)) 'Wilco closes'
    $none = WaitFor { (Running).Count -eq 0 } 10
    Check ([bool]$none) "and everything it had started ends with it$(if (-not $none) { ': ' + ((Running | ForEach-Object Name) -join ', ') })"
    $after = With-Words
    Check ($after.Count -eq 0 -and (Test-Path "$env:APPDATA\Wilco\wilco.log")) "closed, no file of Wilco's holds a word of the talk: $after"
    Notes | Where-Object { $_ -match 'not there' } | ForEach-Object { Say "      $_" }
}

Part 'the whole program, with this PC''s Python' { Whole $RealPy 'this PC' }

Part 'the whole program, with a Python like the Store''s' {
    $pkg = Join-Path $Work 'package'; New-Item -ItemType Directory -Force $pkg | Out-Null
    robocopy $RealDir $pkg /E /XD site-packages test Scripts Doc include libs tcl __pycache__ /NFL /NDL /NJH /NJS | Out-Null
    $logo = New-Object System.Drawing.Bitmap 150, 150; $logo.Save((Join-Path $pkg 'logo.png')); $logo.Dispose()
    # What matters is as in Python's own package (cpython, PC/layout/support/appxmanifest.py).
    @'
<?xml version="1.0" encoding="utf-8"?>
<Package xmlns="http://schemas.microsoft.com/appx/manifest/foundation/windows10" xmlns:uap="http://schemas.microsoft.com/appx/manifest/uap/windows10" xmlns:uap5="http://schemas.microsoft.com/appx/manifest/uap/windows10/5" xmlns:desktop4="http://schemas.microsoft.com/appx/manifest/desktop/windows10/4" xmlns:rescap="http://schemas.microsoft.com/appx/manifest/foundation/windows10/restrictedcapabilities" IgnorableNamespaces="uap uap5 desktop4 rescap">
  <Identity Name="WilcoTest.Python" Publisher="CN=WilcoTest" Version="1.0.0.0" ProcessorArchitecture="x64"/>
  <Properties><DisplayName>Wilco test Python</DisplayName><PublisherDisplayName>Wilco test</PublisherDisplayName><Logo>logo.png</Logo></Properties>
  <Dependencies><TargetDeviceFamily Name="Windows.Desktop" MinVersion="10.0.17763.0" MaxVersionTested="10.0.26100.0"/></Dependencies>
  <Resources><Resource Language="en-us"/></Resources>
  <Applications>
    <Application Id="Python" Executable="python.exe" EntryPoint="Windows.FullTrustApplication" desktop4:Subsystem="console" desktop4:SupportsMultipleInstances="true">
      <uap:VisualElements DisplayName="Wilco test Python" Description="For Wilco's tests" BackgroundColor="transparent" Square150x150Logo="logo.png" Square44x44Logo="logo.png" AppListEntry="none"/>
      <Extensions>
        <uap5:Extension Category="windows.appExecutionAlias" Executable="python.exe" EntryPoint="Windows.FullTrustApplication">
          <uap5:AppExecutionAlias desktop4:Subsystem="console"><uap5:ExecutionAlias Alias="python.exe"/></uap5:AppExecutionAlias>
        </uap5:Extension>
      </Extensions>
    </Application>
  </Applications>
  <Capabilities><rescap:Capability Name="runFullTrust"/></Capabilities>
</Package>
'@ | Set-Content -Path (Join-Path $pkg 'AppxManifest.xml') -Encoding utf8
    # Windows' own python.exe has the same name: this one takes its place, as the Store's does.
    if (Test-Path $Alias) { Remove-Item -Force $Alias }
    $key = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\AppModelUnlock'
    New-Item -Path $key -Force | Out-Null
    Set-ItemProperty -Path $key -Name AllowDevelopmentWithoutDevLicense -Value 1 -Type DWord
    $reg = powershell.exe -NoProfile -Command "try { Add-AppxPackage -Register '$pkg\AppxManifest.xml' -ErrorAction Stop; 'registered' } catch { `$_.Exception.Message }"
    if ("$reg" -ne 'registered') { Say "      $reg" }
    # The control: without this, the rest would prove nothing. Then the same in a folder that is there already.
    $there = Join-Path $env:APPDATA 'WilcoProbe'; New-Item -ItemType Directory -Force $there | Out-Null
    @'
import ctypes, os, sys
n = ctypes.c_uint32(0)
ctypes.windll.kernel32.GetCurrentPackageFullName(ctypes.byref(n), None)
name = ctypes.create_unicode_buffer(max(1, n.value))
ctypes.windll.kernel32.GetCurrentPackageFullName(ctypes.byref(n), name)
print("runs as", name.value or "no package", "| administrator:", bool(ctypes.windll.shell32.IsUserAnAdmin()))
for p in sys.argv[1:]:
    with open(p, "w") as f:
        f.write("x")
    print("made", p, "-> really", os.path.realpath(p))
'@ | Set-Content -Path "$Work\probe.py" -Encoding utf8
    & $Alias -I "$Work\probe.py" "$env:APPDATA\wilco-probe.txt" "$there\probe.txt" | ForEach-Object { Say "      $_" }
    Check (-not (Test-Path "$env:APPDATA\wilco-probe.txt")) 'control: no other program sees what it makes straight in AppData'
    Check (Test-Path "$there\probe.txt") 'but what it makes in a folder that was there already, they do'
    Whole $Alias 'the Store''s'
}

Part 'the whole program, with real speech and Windows'' own recognizer' {
    Whole $RealPy 'real speech' $true
    $script:Aloud = $false
}

Part 'what Windows'' own recognizer makes of short sentences' {
    # Once with Wilco's own words (stt.ps1) and once without (VD_STT_WORDS=0). What is checked: nine in ten of the ways to
    # say stop are heard, and none of the other sentences, and no sound without a voice, becomes one of those words. How many
    # of the rest it gets right is only noted ("Forget it" is one of them: "For get it", with all three voices).
    $both = foreach ($words in '1', '0') {
        $i = New-Object System.Diagnostics.ProcessStartInfo 'powershell.exe', "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$Download\stt.ps1`""
        $i.UseShellExecute = $false; $i.CreateNoWindow = $true; $i.RedirectStandardInput = $true; $i.RedirectStandardOutput = $true
        $i.EnvironmentVariables['VD_STT_WORDS'] = $words
        $p = [System.Diagnostics.Process]::Start($i); $script:Mine.Add($p); $p
    }
    function Answer($p) { $l = $p.StandardOutput.ReadLineAsync(); if ($l.Wait(15000)) { $l.Result } else { throw 'stt.ps1 does not answer' } }
    foreach ($p in $both) { Say "      $(Answer $p)" }
    $script:Wrong = @(); $asked = 0; $missed = @()
    $stops = 'Stop.', 'Stop it.', 'Wilco, stop.', 'Stop that.', 'Cancel.', 'Never mind.', 'Please stop.', 'Stop, please.', 'Okay, stop.', 'Wait, stop.', 'Stop now.',
        'Stop right there.', 'Cancel that.', 'Hold on.'
    function Plain($t) { ("$t" -replace '[^A-Za-z ]', '').ToLower() }
    function Ask-Both([string]$file, [string]$what, [bool]$other) {
        $t = foreach ($p in $both) {
            $clock = [System.Diagnostics.Stopwatch]::StartNew()
            $p.StandardInput.WriteLine((@{ cmd = 'transcribe'; path = $file; mode = 'ai'; id = 1 } | ConvertTo-Json -Compress)); $p.StandardInput.Flush()
            $r = Answer $p | ConvertFrom-Json
            if ($p -eq $both[0]) { $script:Heard = "$($r.text)" }
            if ($other -and "$($r.sure)" -match 'own|its name') { $script:Wrong += "$what -> $($r.text)" }
            '{0,-46}' -f "$($r.text) [$($r.sure)]$($r.error) $($clock.ElapsedMilliseconds) ms"
        }
        Say ('        {0,-30} {1} | {2}' -f $what, $t[0], $t[1])
    }
    foreach ($v in (Voice).GetInstalledVoices() | ForEach-Object { $_.VoiceInfo.Name } | Where-Object { $_ -match 'Desktop|Mark' }) {
        (Voice).SelectVoice($v); Say "      $v says:"; $other = $false
        foreach ($words in 'Yes.', 'No.', 'Stop.', 'Stop it.', 'Wilco, stop.', 'Hey Wilco.', 'Wake up.', 'Wilco, wake up.', 'Hey Wilco, open Notepad.',
                'Hey Wilco, what time is it?', 'Stop that.', 'Cancel.', 'Never mind.', 'Stop listening.', 'Yes, send.', 'No, don''t send it.', 'Open Notepad.', 'Type hello in Notepad.', 'Scroll down.',
                'Please stop.', 'Stop, please.', 'Okay, stop.', 'Wait, stop.', 'Stop now.', 'Stop right there.', 'Cancel that.', 'Forget it.', 'Hold on.', '--',
                'They will go.', 'They will go home.', 'We''ll go over it later.', 'Hey, will you come here?', 'Hey Willow.', 'I know.', 'I don''t know.', 'Now.', 'So.',
                'Go.', 'Snow.', 'Shop.', 'Step.', 'Top of the page.', 'Go to the top.', 'Don''t stop the music.', 'What''s up?', 'Make up.', 'Okay.', 'Thank you.',
                'Start listening.', 'Start again.', 'Stop the video.', 'Stock prices.', 'Cancel my order.', 'I can sell it.', 'I never mind the rain.', 'Is it still listening?',
                'All done.', 'Go on.', 'Get it.', 'Order it.', 'Hold on to it.', 'Wait for it.', 'Forget it ever happened.', 'Please start.', 'Okay, start.', 'Right there.',
                'Cancel that order.', 'Please stop the music.', 'Stop now and then.', 'Wait for the next stop.') {
            if ($words -eq '--') { Say '        -- other words:'; $other = $true; continue }
            Say-Into "$Work\said.wav" $words
            Ask-Both "$Work\said.wav" $words $other
            if ($words -in $stops) { $asked++; if ((Plain $script:Heard) -notin 'stop', (Plain $words)) { $missed += "$words -> $($script:Heard)" } }
        }
    }
    Say '      no voice at all:'
    $chance = New-Object Random 22
    foreach ($sound in 'rush, soft', 'rush, loud', 'hum', 'beeps', 'breaths', 'knocks') {
        $f = [IO.File]::Create("$Work\said.wav"); $w = New-Object IO.BinaryWriter $f; $n = 32000
        $w.Write([Text.Encoding]::ASCII.GetBytes('RIFF')); $w.Write([int](36 + 2 * $n)); $w.Write([Text.Encoding]::ASCII.GetBytes('WAVEfmt ')); $w.Write([int]16)
        $w.Write([int16]1); $w.Write([int16]1); $w.Write([int]16000); $w.Write([int]32000); $w.Write([int16]2); $w.Write([int16]16)
        $w.Write([Text.Encoding]::ASCII.GetBytes('data')); $w.Write([int](2 * $n))
        for ($k = 0; $k -lt $n; $k++) {
            $r = $chance.NextDouble() * 2 - 1; $s = $k / 16000
            $x = switch ($sound) {
                'rush, soft' { 900 * $r }
                'rush, loud' { 9000 * $r }
                'hum' { 5000 * [Math]::Sin(754 * $s) + 2500 * [Math]::Sin(2262 * $s) }
                'beeps' { if ($s % 0.6 -lt 0.18) { 8000 * [Math]::Sin(5655 * $s) } else { 60 * $r } }
                'breaths' { 6000 * $r * [Math]::Pow([Math]::Max(0, [Math]::Sin(6.283 * $s)), 2) + 60 * $r }
                'knocks' { if ($s % 0.5 -lt 0.03) { 15000 * $r * (1 - ($s % 0.5) / 0.03) } else { 60 * $r } }
            }
            $w.Write([int16]$x)
        }
        $w.Dispose()
        Ask-Both "$Work\said.wav" $sound $true
    }
    Check ($asked -gt 0 -and $missed.Count -le $asked / 10) "the ways to say stop are heard: $($asked - $missed.Count) of $asked $($missed -join ' / ')"
    Check ($script:Wrong.Count -eq 0) "none of the other sentences or sounds is taken for one of Wilco's own words $($script:Wrong -join ' / ')"
    foreach ($p in $both) { $p.StandardInput.Close() }
}

Part 'Pause and Listen again' {
    # The tray's menu writes an empty line to talk.ps1, and only Windows PowerShell can pass that on to hear.py.
    New-Test 'pause'
    $p = Begin 'powershell.exe' "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$Download\talk.ps1`"" @{ VD_PYTHON = $RealPy; VD_ANY = '1'; VD_LISTEN = '1'; VD_LISTEN_NOW = '1'; VD_HOME = "$H\home"; VD_ID = 'pause' } $true
    $state = "$H\home\run\wilco-state-pause"
    function State([string]$is, [int]$seconds) { [bool](WaitFor { (Test-Path $state) -and (Get-Content -Raw $state) -eq $is } $seconds) }
    Check (State 'listening' 40) 'it listens'
    Check ([bool](Noted 'claude starts*' 5)) 'and Claude Code runs'
    # Something else has hear.py's small state file open just then, as a virus scanner may. Windows doesn't let anyone replace
    # it meanwhile, so hear.py has to try again: "paused" was lost that way once (22 Dec), because this script was reading it.
    $held = [IO.File]::Open($state, 'Open', 'Read', 'ReadWrite')
    $p.StandardInput.Write("`n"); $p.StandardInput.Flush()
    Start-Sleep -Milliseconds 100; $held.Dispose()
    Check (State 'paused' 5) 'Pause: hear.py gets it, and says so in its state file'
    Check ([bool](Noted 'ears is told: quit' 5)) 'and the microphone''s program ends'
    $p.StandardInput.Write("`n"); $p.StandardInput.Flush()
    Check (State 'listening' 5) 'Listen again: it listens'
    $p.StandardInput.Close()
    Check ($p.WaitForExit(10000)) 'when Wilco.exe is gone, it ends by itself'
}

Part 'typing instead of talking' {
    New-Test 'typing'
    $p = Begin 'powershell.exe' "-NoProfile -ExecutionPolicy Bypass -File `"$Download\talk.ps1`" Notepad" @{ VD_HOME = "$H\home" } $true
    $line = Noted "claude's arguments: *" 30
    Say "      $line"
    $given = @(("$line" -replace "^claude's arguments: ", '') | ConvertFrom-Json)
    $at = [array]::IndexOf($given, '--tools')
    Check ($at -ge 0 -and $given[$at + 1] -eq '' -and $given[$at + 2] -eq '--allowedTools') 'Claude Code gets no tools but Wilco''s'
    Check ([bool](Noted 'claude: its instructions are there*' 5)) 'and its instructions'
    $p.StandardInput.Close()
    Check ($p.WaitForExit(10000)) 'and ends when the window closes'
}

Finish
