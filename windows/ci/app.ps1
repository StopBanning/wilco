# app.ps1: Wilco.exe and the pill on a real Windows desktop, the one GitHub's windows-latest runner has. Run by
# .github/workflows/windows.yml after the build. It checks what the first person to try Wilco on a PC of their own
# found on 22 December 2026:
#   #51  Wilco.exe could be open twice at the same time
#   #52  setup said Python was missing on a PC that has one, but not the `py` launcher
#   #53  while paused, the pill had a green dot and a Stop button that did nothing
# Nothing here talks, listens or needs a Claude account. Pictures and words go to smoke-out\, which is uploaded.
$Transcript = 'app-transcript.txt'
. (Join-Path $PSScriptRoot 'common.ps1')
$Rel = Join-Path $Repo 'windows\target\release'
$VdExe = Join-Path $Rel 'vd.exe'
$Wilco = Join-Path $Rel 'wilco.exe'

# ------------------------------------------------------------------------------------------------ #53, the pill
Part 'the pill says what is true' {
    $id = "ci$PID"
    $p = Open-Mine $VdExe @('overlay', '--id', $id, '--parent', "$PID")
    $pill = WaitFor { [Win]::Top() | Where-Object { $_.Title -eq "vd.overlay.$id" -and $_.Visible } }
    Check ([bool]$pill) 'the pill opens'
    $cases = @(
        @{ name = 'listening'; state = 'ready'; status = 'Listening'; dot = 'green'; stop = $true },
        @{ name = 'paused'; state = 'ready'; status = 'Not listening'; dot = 'grey'; stop = $false },
        @{ name = 'asleep'; state = 'ready'; status = ('Asleep ' + [char]0xB7 + ' say ' + [char]0x201C + 'Wilco, wake up' + [char]0x201D); dot = 'grey'; stop = $false },
        @{ name = 'working'; state = 'busy'; status = 'Open a new tab'; dot = 'blue'; stop = $true },
        @{ name = 'no-microphone'; state = 'warn'; status = 'Not listening: no microphone'; dot = 'orange'; stop = $true },
        @{ name = 'listening-again'; state = 'busy'; status = 'Working'; dot = 'blue'; stop = $true }
    )
    $named = @{ '77,219,120' = 'green'; '92,176,255' = 'blue'; '255,168,51' = 'orange'; '158,158,158' = 'grey' }
    $height = @{}
    foreach ($c in $cases) {
        & $VdExe show --id $id --state $c.state --status $c.status
        Start-Sleep -Milliseconds 400
        $w = [Win]::Top() | Where-Object { $_.Title -eq "vd.overlay.$id" } | Select-Object -First 1
        $stop = [Win]::In($w.H) | Where-Object { $_.Title -eq 'Stop' } | Select-Object -First 1
        $bmp = Picture $w.R "pill-$($c.name)"
        $px = $bmp.GetPixel(20, 23); $bmp.Dispose()     # the middle of the dot, at 100% size
        $rgb = "$($px.R),$($px.G),$($px.B)"
        $dot = if ($named[$rgb]) { $named[$rgb] } else { $rgb }
        $height[$c.name] = $w.R.B - $w.R.T
        Say "      $($c.name): dot $dot, Stop button $(if ($stop.Visible) { 'shown' } else { 'hidden' }), $($height[$c.name]) high"
        Check ($dot -eq $c.dot) "$($c.name): the dot is $($c.dot)"
        Check ($stop.Visible -eq $c.stop) "$($c.name): the Stop button is $(if ($c.stop) { 'there' } else { 'not there, because there is nothing to stop' })"
    }
    Check ($height['paused'] -lt $height['listening']) 'without buttons the pill has no empty row under the words'
    & $VdExe show --id $id --quit
    Check ($p.WaitForExit(5000)) 'the pill closes'
}

# ------------------------------------------------------------------------------------------------ #51, one at a time
Part 'one Wilco at a time' {
    $env:VD_HOME = Join-Path $Work 'home'
    function Tray($p) { WaitFor { [Win]::Top() | Where-Object { $_.Class -eq 'WilcoTray' -and $_.Pid -eq $p.Id } | Select-Object -First 1 } }
    function Boxes($p) { @([Win]::Top() | Where-Object { $_.Class -eq '#32770' -and $_.Pid -eq $p.Id -and $_.Visible }) }
    $a = Open-Mine $Wilco
    Check ([bool](Tray $a)) 'the first one opens'
    $null = WaitFor { (Boxes $a).Count } 5
    Say "      the first one shows: $((Boxes $a | ForEach-Object Title) -join ' | ')"
    $b = Open-Mine $Wilco
    Check ($b.WaitForExit(12000)) 'a second one ends by itself'
    Check (-not $a.HasExited) 'the first one stays'
    Start-Sleep -Milliseconds 500
    Check ((Boxes $a).Count -eq 1) "the first one has one window open, not two ($((Boxes $a).Count))"
    Say "      in front now: $([Win]::Top() | Where-Object { $_.H -eq [Win]::GetForegroundWindow() } | ForEach-Object { $_.Title + ' (process ' + $_.Pid + ')' }); the first one is process $($a.Id)"
    if (-not $b.HasExited) { $b.Kill(); $b.WaitForExit() }

    # Closed and opened again in the same moment: that is a restart, not a second one.
    $t = Tray $a
    $null = [Win]::PostMessageW($t.H, 0x10, [IntPtr]::Zero, [IntPtr]::Zero)      # WM_CLOSE
    $c = Open-Mine $Wilco
    Check ($a.WaitForExit(8000)) 'the first one can be closed'
    Start-Sleep -Seconds 3
    Check (-not $c.HasExited) 'opened again while the old one was closing: the new one stays'
    # Ended by force, as after a crash: nothing keeps the next one out.
    if (-not $c.HasExited) { $c.Kill(); $c.WaitForExit() }
    $d = Open-Mine $Wilco
    Start-Sleep -Seconds 3
    Check (-not $d.HasExited) 'after one that crashed, the next one opens'
    if (-not $d.HasExited) { $d.Kill(); $d.WaitForExit() }
}

# ------------------------------------------------------------------------------------------------ #52, Python
# `Wilco.exe --check` with a changed WINDIR, LOCALAPPDATA and PATH, for that one program only.
function PythonLine([string]$windir, [string]$local, [string[]]$path) {
    $i = New-Object System.Diagnostics.ProcessStartInfo $Wilco, '--check'
    $i.UseShellExecute = $false; $i.RedirectStandardOutput = $true
    $i.EnvironmentVariables['WINDIR'] = $windir
    $i.EnvironmentVariables['LOCALAPPDATA'] = $local
    $i.EnvironmentVariables['PATH'] = ($path + "$env:SystemRoot\System32") -join ';'
    $i.EnvironmentVariables['VD_HOME'] = Join-Path $Work 'home'
    $p = [System.Diagnostics.Process]::Start($i)
    $all = $p.StandardOutput.ReadToEnd(); $p.WaitForExit()
    $line = ($all -split "`r?`n" | Where-Object { $_ -like 'python:*' }) -join ' / '
    Say "      $line"
    return $line
}
$None = Join-Path $Work 'nothing'; New-Item -ItemType Directory -Force $None | Out-Null
Part 'the Python that is there is found' {
    Say "      this PC: $RealPy; launcher: $(Test-Path "$env:SystemRoot\py.exe")"
    # What Windows has without Python: a python.exe that only names the Store.
    $fake = Join-Path $Work 'placeholder'; New-Item -ItemType Directory -Force $fake | Out-Null
    $src = 'class P { static int Main() { System.Console.Error.WriteLine("Python was not found; run without arguments to install from the Microsoft Store"); return 9009; } }'
    powershell.exe -NoProfile -Command "Add-Type -TypeDefinition '$src' -OutputAssembly '$fake\python.exe' -OutputType ConsoleApplication"
    Check (Test-Path "$fake\python.exe") 'the stand-in for Windows'' own python.exe was made'

    Check ((PythonLine $env:SystemRoot $None @()) -match 'py\.exe') 'the launcher for everybody'
    Check ((PythonLine $None $None @($RealDir)) -match 'python\.exe') 'no launcher, python.exe on the PATH'
    Check ((PythonLine $None $None @()) -match 'missing') 'no Python at all: missing'
    Check ((PythonLine $None $None @($fake)) -match 'missing') 'only Windows'' own python.exe, which leads to the Store: missing'
    Check ((PythonLine $None $None @($fake, $RealDir)) -match [regex]::Escape($RealPy)) 'Windows'' own python.exe first on the PATH, a real one after it: the real one'
    if (Test-Path $Alias) { Check ((PythonLine $None $None @((Split-Path $Alias))) -match 'missing') 'the same with this Windows'' own' }
    if (Test-Path "$env:SystemRoot\py.exe") {
        $local = Join-Path $Work 'local'; $dir = Join-Path $local 'Programs\Python\Launcher'
        New-Item -ItemType Directory -Force $dir | Out-Null
        Copy-Item "$env:SystemRoot\py.exe" $dir
        Check ((PythonLine $None $local @()) -match 'Launcher\\py\.exe') 'the launcher for one person, not on this program''s PATH yet'
    }
}

Part 'talk.ps1 starts hear.py with that Python' {
    $dir = Join-Path $Work 'a folder'; New-Item -ItemType Directory -Force $dir | Out-Null
    Copy-Item (Join-Path $Repo 'talk.ps1'), (Join-Path $Repo 'prompt.txt'), $VdExe $dir
    # In hear.py's place: it writes down which Python it runs on and how it was started.
    "import sys; open(sys.argv[0] + '.txt', 'w').write('%s isolated=%d utf8=%d' % (sys.executable, sys.flags.isolated, sys.flags.utf8_mode))" |
        Set-Content -Path (Join-Path $dir 'hear.py') -Encoding utf8
    function Started([string]$python) {
        $note = Join-Path $dir 'hear.py.txt'
        if (Test-Path $note) { Remove-Item $note }
        $i = New-Object System.Diagnostics.ProcessStartInfo 'powershell.exe', "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$dir\talk.ps1`" Notepad"
        $i.UseShellExecute = $false; $i.RedirectStandardOutput = $true
        $i.EnvironmentVariables['VD_LISTEN'] = '1'; $i.EnvironmentVariables['VD_PILL'] = '0'
        $i.EnvironmentVariables['VD_HOME'] = Join-Path $Work 'home'
        if ($python) { $i.EnvironmentVariables['VD_PYTHON'] = $python }
        $p = [System.Diagnostics.Process]::Start($i)
        $all = $p.StandardOutput.ReadToEnd(); $p.WaitForExit()
        $got = if (Test-Path $note) { Get-Content -Raw $note } else { "not started; exit $($p.ExitCode); $all" }
        Say "      $got"
        return $got
    }
    Check ((Started $RealPy) -eq "$RealPy isolated=1 utf8=1") 'the one the tray app found'
    Check ((Started '') -match 'python\.exe isolated=1 utf8=1$') 'started by hand, vd.exe finds one'
}

Finish
