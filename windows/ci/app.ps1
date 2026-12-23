# app.ps1: Wilco.exe and the pill on a real Windows desktop, the one GitHub's windows-latest runner has. Run by
# .github/workflows/windows.yml after the build. It checks what the first person to try Wilco on a PC of their own
# found on 22 December 2026:
#   #51  Wilco.exe could be open twice at the same time
#   #52  setup said Python was missing on a PC that has one, but not the `py` launcher
#   #53  while paused, the pill had a green dot and a Stop button that did nothing
# Nothing here talks, listens or needs a Claude account. Pictures and words go to smoke-out\, which is uploaded.
$ErrorActionPreference = 'Stop'
$Repo = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$Rel = Join-Path $Repo 'windows\target\release'
$VdExe = Join-Path $Rel 'vd.exe'
$Wilco = Join-Path $Rel 'wilco.exe'
$Out = Join-Path $Repo 'smoke-out'
New-Item -ItemType Directory -Force $Out | Out-Null
$Transcript = Join-Path $Out 'app-transcript.txt'
$Work = Join-Path $env:RUNNER_TEMP ('wilco-app-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force $Work | Out-Null
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
Add-Type @'
using System; using System.Collections.Generic; using System.Runtime.InteropServices; using System.Text;
public static class Win {
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, R, B; }
    public class W { public IntPtr H; public string Class, Title; public uint Pid; public bool Visible; public RECT R; }
    delegate bool Each(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] static extern bool EnumWindows(Each e, IntPtr l);
    [DllImport("user32.dll")] static extern bool EnumChildWindows(IntPtr p, Each e, IntPtr l);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassNameW(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool PostMessageW(IntPtr h, uint m, IntPtr w, IntPtr l);
    static W Of(IntPtr h) {
        var t = new StringBuilder(512); var c = new StringBuilder(256); uint p; RECT r;
        GetWindowTextW(h, t, 512); GetClassNameW(h, c, 256); GetWindowThreadProcessId(h, out p); GetWindowRect(h, out r);
        return new W { H = h, Class = c.ToString(), Title = t.ToString(), Pid = p, Visible = IsWindowVisible(h), R = r };
    }
    public static List<W> Top() { var l = new List<W>(); EnumWindows((h, x) => { l.Add(Of(h)); return true; }, IntPtr.Zero); return l; }
    public static List<W> In(IntPtr p) { var l = new List<W>(); EnumChildWindows(p, (h, x) => { l.Add(Of(h)); return true; }, IntPtr.Zero); return l; }
}
'@

$script:Fails = [System.Collections.Generic.List[string]]::new()
function Say([string]$s) { Write-Host $s; Add-Content -Path $Transcript -Value $s -Encoding utf8 }
function Check([bool]$ok, [string]$what) {
    if ($ok) { Say "PASS  $what" } else { Say "FAIL  $what"; $script:Fails.Add($what) }
}
function Part([string]$name, [scriptblock]$do) {
    Say "`n---- $name"
    try { & $do } catch { Say "FAIL  $name stopped: $_ ($($_.InvocationInfo.ScriptLineNumber))"; $script:Fails.Add("$name stopped: $_") }
}
function WaitFor([scriptblock]$test, [int]$seconds = 15) {
    $end = (Get-Date).AddSeconds($seconds)
    while ((Get-Date) -lt $end) { $v = & $test; if ($v) { return $v }; Start-Sleep -Milliseconds 100 }
    return $null
}
function Picture($r, [string]$name) {
    $bmp = New-Object System.Drawing.Bitmap ($r.R - $r.L), ($r.B - $r.T)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.CopyFromScreen($r.L, $r.T, 0, 0, $bmp.Size); $g.Dispose()
    $bmp.Save((Join-Path $Out "$name.png"))
    return $bmp
}
# Only programs this script started, each by its own process.
$script:Mine = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
function Open-Mine([string]$exe, [string[]]$with = @()) {
    $p = if ($with.Count) { Start-Process -FilePath $exe -ArgumentList $with -PassThru } else { Start-Process -FilePath $exe -PassThru }
    $script:Mine.Add($p); return $p
}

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
$RealPy = (Get-Command python.exe).Source
$RealDir = Split-Path $RealPy
$None = Join-Path $Work 'nothing'; New-Item -ItemType Directory -Force $None | Out-Null
$Alias = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\python.exe'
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

# A Python that is an app package, as the Microsoft Store's is: Windows keeps the files such a program makes in AppData
# apart from other programs, and Wilco's "stop" and "yes" are small files that hear.py makes for vd.exe.
Part 'a Python like the Store''s' {
    $pkg = Join-Path $Work 'package'; New-Item -ItemType Directory -Force $pkg | Out-Null
    robocopy $RealDir $pkg /E /XD site-packages test Scripts Doc include libs tcl __pycache__ /NFL /NDL /NJH /NJS | Out-Null
    $logo = New-Object System.Drawing.Bitmap 150, 150; $logo.Save((Join-Path $pkg 'logo.png')); $logo.Dispose()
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
    New-Item -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\AppModelUnlock' -Force | Out-Null
    Set-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\AppModelUnlock' -Name AllowDevelopmentWithoutDevLicense -Value 1 -Type DWord
    $reg = powershell.exe -NoProfile -Command "try { Add-AppxPackage -Register '$pkg\AppxManifest.xml' -ErrorAction Stop; 'registered' } catch { `$_.Exception.Message }"
    Say "      $($reg -join ' ')"
    if (-not (Test-Path $Alias)) { Say 'NOTE  this Windows did not take the test package: nothing measured'; return }
    $real = Join-Path $env:APPDATA 'WilcoTest\run'; New-Item -ItemType Directory -Force $real | Out-Null
    $own = Join-Path $env:USERPROFILE '.wilco-test'; New-Item -ItemType Directory -Force $own | Out-Null
    Set-Content (Join-Path $real 'made-outside') 'x'; Set-Content (Join-Path $real 'made-outside-2') 'x'
    $py = Join-Path $Work 'packaged.py'
    @'
import os, subprocess, sys
print("version", sys.version.split()[0], "at", sys.executable)
for d in sys.argv[1:]:
    p = os.path.join(d, "from-python")
    open(p, "w").write("x")
    print("wrote", p, "->", os.path.realpath(p))
    open(p + ".new", "w").write("y")
    os.replace(p + ".new", p + "-replaced")
    subprocess.run('cmd /c echo x > "%s-child"' % p)
run = sys.argv[1]
print("sees the file made outside:", os.path.exists(os.path.join(run, "made-outside")))
os.remove(os.path.join(run, "made-outside"))
os.replace(os.path.join(run, "from-python"), os.path.join(run, "made-outside-2"))
'@ | Set-Content -Path $py -Encoding utf8
    & $Alias -I $py $real $env:TEMP $own | ForEach-Object { Say "      $_" }
    Say "      its exit code: $LASTEXITCODE"
    foreach ($d in $real, $env:TEMP, $own) {
        foreach ($f in 'from-python', 'from-python-replaced', 'from-python-child') {
            Say "      other programs see $f in ${d}: $(Test-Path (Join-Path $d $f))"
        }
    }
    Say "      the file made outside and deleted by Python is gone: $(-not (Test-Path (Join-Path $real 'made-outside')))"
    Say "      the file made outside and replaced by Python holds: $(Get-Content (Join-Path $real 'made-outside-2'))"
    Say "      Wilco with only this Python: $(PythonLine $None $env:LOCALAPPDATA @((Split-Path $Alias)))"
}

foreach ($p in $script:Mine) { if (-not $p.HasExited) { $p.Kill() } }
Say "`n---- result"
if ($script:Fails.Count) { Say "$($script:Fails.Count) check(s) failed:"; $script:Fails | ForEach-Object { Say "  $_" }; exit 1 }
Say 'all checks passed'
exit 0
