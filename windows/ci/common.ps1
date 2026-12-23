# common.ps1: what app.ps1 and whole.ps1 share. The one that uses it sets $Transcript, the file for its words, first.
$ErrorActionPreference = 'Stop'
$Repo = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$Out = Join-Path $Repo 'smoke-out'                             # pictures and words, uploaded with every run
New-Item -ItemType Directory -Force $Out | Out-Null
$Transcript = Join-Path $Out $Transcript
$Work = Join-Path $env:RUNNER_TEMP ('wilco-ci-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force $Work | Out-Null
$RealPy = (Get-Command python.exe).Source
$RealDir = Split-Path $RealPy
$Alias = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\python.exe'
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

function Finish {
    foreach ($p in $script:Mine) { if (-not $p.HasExited) { $p.Kill() } }
    Say "`n---- result"
    if ($script:Fails.Count) { Say "$($script:Fails.Count) check(s) failed:"; $script:Fails | ForEach-Object { Say "  $_" }; exit 1 }
    Say 'all checks passed'
    exit 0
}
