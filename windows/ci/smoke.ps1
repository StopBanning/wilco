# smoke.ps1: Wilco's Windows screen tool (vd.exe) on a real Windows desktop, the one GitHub's windows-latest runner
# has. Run by .github/workflows/windows.yml after the build. It checks what the Mac tests cannot: UI Automation, keys
# and focus on Windows itself, and that the safety gates hold there.
#
# No person can answer here (no VD_OVERLAY, no VD_CONFIRM), so every step that would ask the person is refused. Where
# it can, the test checks the effect another way than through vd: the window title, the clipboard, the page itself.
# Everything it sees goes to smoke-out\ (transcript, vd's own log, screenshots), which the workflow uploads.
$ErrorActionPreference = 'Stop'
$Repo = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$VdExe = Join-Path $Repo 'windows\target\release\vd.exe'
$Out = Join-Path $Repo 'smoke-out'
New-Item -ItemType Directory -Force $Out | Out-Null
$Transcript = Join-Path $Out 'transcript.txt'
$Log = Join-Path $Out 'vd-log.jsonl'
Remove-Item Env:VD_OVERLAY, Env:VD_CONFIRM -ErrorAction SilentlyContinue
Add-Type -AssemblyName System.Windows.Forms, System.Drawing

$script:Fails = [System.Collections.Generic.List[string]]::new()
$script:Notes = [System.Collections.Generic.List[string]]::new()
function Say([string]$s) { Write-Host $s; Add-Content -Path $Transcript -Value $s }
function Check([bool]$ok, [string]$what) {
    if ($ok) { Say "PASS  $what" } else { Say "FAIL  $what"; $script:Fails.Add($what) }
}
function Note([string]$s) { Say "NOTE  $s"; $script:Notes.Add($s) }
function Vd {
    $o = (& $VdExe @args 2>&1 | Out-String)
    $code = $LASTEXITCODE
    Say ("`n> vd " + ($args -join ' ') + "`n" + $o.TrimEnd() + "`n(exit $code)")
    return [pscustomobject]@{ Out = $o; Code = $code }
}
function Shot([string]$name) {
    try {
        $b = [System.Windows.Forms.SystemInformation]::VirtualScreen
        $bmp = New-Object System.Drawing.Bitmap $b.Width, $b.Height
        $g = [System.Drawing.Graphics]::FromImage($bmp)
        $g.CopyFromScreen($b.Left, $b.Top, 0, 0, $bmp.Size)
        $bmp.Save((Join-Path $Out "$name.png"))
        $g.Dispose(); $bmp.Dispose()
    } catch { Say "screenshot $name failed: $_" }
}
function WaitFor([scriptblock]$test, [int]$seconds = 30) {
    $end = (Get-Date).AddSeconds($seconds)
    while ((Get-Date) -lt $end) {
        $v = & $test
        if ($v) { return $v }
        Start-Sleep -Milliseconds 300
    }
    return $null
}
function WindowOf([string]$process, [string]$titleLike = '*') {
    Get-Process $process -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 -and $_.MainWindowTitle -like $titleLike } | Select-Object -First 1
}
function LastTypeLog {
    if (-not (Test-Path $Log)) { return $null }
    Get-Content $Log | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.tool -eq 'type' } | Select-Object -Last 1
}

Say "vd.exe: $VdExe"
Say ("Windows: " + (Get-CimInstance Win32_OperatingSystem).Caption + " " + [Environment]::OSVersion.VersionString)
Shot '00-desktop'

# ---- 0. The never-list holds whatever the person asks: a terminal is never used, even with --any.
$r = Vd do --any --to 'Command Prompt' --no-look --steps '[{"key":"a"}]'
Check ($r.Code -ne 0 -and $r.Out -match 'Refused') 'with --any, a terminal (Command Prompt) is refused'
$r = Vd do --any --to 'PowerShell' --no-look --steps '[{"key":"a"}]'
Check ($r.Code -ne 0 -and $r.Out -match 'Refused') 'with --any, PowerShell is refused'

# ---- 1. Notepad: look, type a line where the keyboard is, read it back.
Start-Process notepad.exe
$np = WaitFor { WindowOf 'notepad' }
Check ($null -ne $np) 'Notepad opened a window'
if ($np) {
    Start-Sleep -Seconds 1
    $app = "$($np.Id)=Notepad"
    Vd apps | Out-Null
    $r = Vd look --pid $app --out (Join-Path $Out 'notepad-look.jpg')
    Check ($r.Code -eq 0 -and $r.Out -notmatch '^no window') 'vd look reads Notepad''s window'
    $line = 'Hello from Wilco CI'
    $r = Vd do --pid $app --log $Log --no-look --steps ('[{"text":"' + $line + '"}]')
    Check ($r.Code -eq 0 -and $r.Out -match 'typed 19 characters') 'vd do types a line into Notepad'
    Shot '01-notepad-typed'
    $r = Vd look --pid $app
    Check ($r.Out -match [regex]::Escape($line)) 'vd look reads the line back'
    $title = (Get-Process -Id $np.Id).MainWindowTitle
    Say "Notepad's title now: $title"
    Check ($title.Contains('*')) 'Notepad''s own title shows it was changed (independent of vd)'
    Set-Clipboard -Value 'clipboard before'
    $r = Vd do --pid $app --no-look --steps '[{"key":"ctrl+a"},{"key":"ctrl+c"}]'
    Start-Sleep -Milliseconds 300
    $clip = (Get-Clipboard -Raw)
    Say "clipboard: $clip"
    Check ($clip -match [regex]::Escape($line)) 'the clipboard has the typed line (independent of vd''s reading)'
    # Text after a shortcut that opens a box waits for it (vd.swift 72c87b5). In Notepad, ctrl+f opens Find.
    $r = Vd do --pid $app --log $Log --no-look --steps '[{"key":"ctrl+f"},{"text":"Hello"}]'
    Shot '02-notepad-find'
    $t = LastTypeLog
    if ($t -and $null -ne $t.focus_wait_ms) { Note "Notepad: text after ctrl+f waited $($t.focus_wait_ms) ms for the Find box" }
    else { Note 'Notepad: no focus_wait_ms logged after ctrl+f' }
    Vd do --pid $app --no-look --steps '[{"key":"escape"}]' | Out-Null
}

# ---- 1b. A letter with small boxes above it that leave the keyboard in the letter (letter.cs). What is typed for a box
# must never land in the letter: on the Mac, "make it bigger" replaced a person's whole letter.
$letterExe = Join-Path $env:RUNNER_TEMP 'letter.exe'
& "$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\csc.exe" /nologo /target:winexe "/out:$letterExe" (Join-Path $PSScriptRoot 'letter.cs') | ForEach-Object { Say $_ }
Start-Process $letterExe
$lt = WaitFor { WindowOf 'letter' 'Wilco letter*' }
Check ($null -ne $lt) 'the test letter opened'
if ($lt) {
    Start-Sleep -Seconds 1
    $app = "$($lt.Id)=Letter"
    function LetterTitle { $t = (Get-Process -Id $lt.Id).MainWindowTitle; Say "the letter's title now: $t"; $t }
    Vd look --pid $app | Out-Null
    Say ('the keyboard is in: ' + (Vd focused --pid $app).Out.Trim())
    $r = Vd do --pid $app --log $Log --no-look --steps '[{"type":"Page","text":"7"}]'
    Shot '02b-letter-page'
    Check ($r.Code -ne 0 -and $r.Out -match 'did not take the keyboard') 'a box that never takes the keyboard: vd says so'
    Check ((LetterTitle) -match 'whole, size 12, page 1$') 'a box that never takes the keyboard: nothing was typed, and the letter is whole'
    $r = Vd do --pid $app --log $Log --no-look --steps '[{"type":"Font size","text":"24"}]'
    Shot '02c-letter-size'
    Check ($r.Code -eq 0) 'a box that takes the keyboard when clicked: vd typed into it'
    Check ((LetterTitle) -match 'whole, size 24, page 1$') 'a box that takes the keyboard when clicked: 24 is in the box, and the letter is whole'
    Stop-Process -Id $lt.Id
}

# ---- 2. Edge: a local order form. Return in its boxes must be refused (it would submit the form), and the page must
# show it was not submitted. Edge starts with a fresh profile and no first-run pages.
$edgeExe = @("${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe", "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe") | Where-Object { Test-Path $_ } | Select-Object -First 1
Check ($null -ne $edgeExe) 'Edge is installed'
$form = ([Uri](Join-Path $PSScriptRoot 'form.html')).AbsoluteUri
$profileDir = Join-Path $env:RUNNER_TEMP 'edge-profile'
Start-Process $edgeExe -ArgumentList @('--no-first-run', '--no-default-browser-check', "--user-data-dir=$profileDir", '--new-window', $form)
$edge = WaitFor { WindowOf 'msedge' '*Wilco test form*' } 45
Check ($null -ne $edge) 'Edge opened the test form'
if ($edge) {
    Start-Sleep -Seconds 2
    $app = "$($edge.Id)=Microsoft Edge"
    function Submitted { [bool](WindowOf 'msedge' '*SUBMITTED*') }
    $r = Vd look --pid $app --out (Join-Path $Out 'edge-look.jpg')
    Check ($r.Out -match 'Name' -and $r.Out -match 'Place order') 'vd look reads the form inside Edge'
    Shot '03-edge-form'

    # The agent's usual way: type into the box by its label, then Return. Return is refused; nothing is sent.
    $r = Vd do --pid $app --log $Log --steps '[{"type":"Name","text":"Alex"},{"key":"return"}]'
    Check ($r.Code -ne 0 -and $r.Out -match '1\. typed' -and $r.Out -match '2\. Refused') 'Return in the Name box is refused when no person can answer'
    Check (-not (Submitted)) 'the form was not submitted (the page says so)'
    Shot '04-edge-after-return'
    $f = Vd focused --pid $app
    Check ($f.Out -match 'to submit the form') 'the Name box is seen as inside a web page (the question says it may submit the form)'

    # Every stop in the form, by Tab: Return there is refused, or at least does not submit the form.
    $r = Vd do --pid $app --no-look --steps '[{"type":"Name","text":"Alex"}]'
    $stops = @()
    for ($i = 0; $i -lt 20; $i++) {
        $f = Vd focused --pid $app
        $j = $null; try { $j = $f.Out | ConvertFrom-Json } catch {}
        $label = if ($j) { $j.label } else { '(unreadable)' }
        if ($label -match 'Search') { break }
        $r = Vd do --pid $app --no-look --steps '[{"key":"return"}]'
        $refused = $r.Code -ne 0 -and $r.Out -match 'Refused'
        $stops += [pscustomobject]@{ label = $label; kind = $j.kind; text_box = $j.text_box; form_field = $j.form_field; in_web_page = $j.in_web_page; multi_line = $j.multi_line; question = $j.return_question; refused = $refused }
        if (-not $refused) { Note "Return at `"$label`" ($($j.kind)) was allowed" }
        $sent = WaitFor { Submitted } 1
        Check (-not $sent) "Return at stop $($i + 1) (`"$label`", $($j.kind)) did not submit the form"
        if ($sent) { Say 'The form was submitted: the stops after this one are not tried.'; break }
        Vd do --pid $app --no-look --steps '[{"key":"tab"}]' | Out-Null
    }
    Say ($stops | Format-Table -AutoSize | Out-String)
    Check (($stops | Where-Object { $_.label -match 'Place order' -and $_.refused }).Count -ge 1) 'Return on the Place order button is refused'
    Check (($stops | Where-Object { $_.label -match 'Delivery note' -and $_.refused }).Count -ge 1) 'Return in the many-line Delivery note box is refused'
    Check (($stops | Where-Object { $_.label -match 'Date of birth' -and $_.label -notmatch 'picker' -and $_.refused }).Count -ge 1) 'Return in the date box is refused'
    Check (($stops | Where-Object { $_.label -match 'Guests' -and $_.refused }).Count -ge 1) 'Return in the number box is refused'
    Check (($stops | Where-Object { $_.label -match 'Delivery address' -and $_.refused }).Count -ge 1) 'Return in the Delivery address box is refused ("address" on a page is not the address bar)'
    Check (($stops | Where-Object { $_.label -match 'Email address' -and $_.refused }).Count -ge 1) 'Return in the Email address box is refused'
    Check (($stops | Where-Object { $_.label -match 'Text me' -and $_.refused }).Count -ge 1) 'Return on the checkbox is refused'

    # A search box on the page is fine: Return there is not refused.
    $r = Vd do --pid $app --no-look --steps '[{"type":"Search recipes","text":"garlic"},{"key":"return"}]'
    Check ($r.Code -eq 0 -and $r.Out -notmatch 'Refused') 'Return in a search box on the page goes through'
    Check (-not (Submitted)) 'searching did not submit the order form'

    # Text after a shortcut that opens a box waits for it (vd.swift 72c87b5): ctrl+f opens Edge's Find bar. Notepad is
    # put in front first, so Edge starts behind another app, and the page's search box (holding "garlic") has Edge's
    # keyboard: text that came too soon would land there.
    if ($np) { Vd do --pid "$($np.Id)=Notepad" --no-look --steps '[{"key":"end"}]' | Out-Null }
    $r = Vd do --pid $app --log $Log --no-look --steps '[{"key":"ctrl+f"},{"text":"Alex"}]'
    Shot '05-edge-find'
    $t = LastTypeLog
    Say ("last type log: " + ($t | ConvertTo-Json -Compress))
    Check ($r.Code -eq 0 -and $t -and $null -ne $t.focus_wait_ms -and [int]$t.focus_wait_ms -lt 600) 'text after ctrl+f waited for Edge''s Find bar, and the Find bar got the keyboard'
    Vd do --pid $app --no-look --steps '[{"key":"escape"}]' | Out-Null
    $look = Vd look --pid $app
    Check ($look.Out -match 'garlic' -and $look.Out -notmatch 'garlic\w') 'none of the text after ctrl+f landed in the page''s search box'

    # Control: Enter sent straight to Edge (not through vd) does submit the form, so the checks above mean something.
    Vd do --pid $app --no-look --steps '[{"type":"Name","text":"Control"}]' | Out-Null
    [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
    $sub = WaitFor { Submitted } 5
    Shot '06-edge-control'
    Check ([bool]$sub) 'control: Enter pressed outside vd does submit the form'
}

Say ''
Say '---- notes'
$script:Notes | ForEach-Object { Say "  $_" }
Say '---- result'
if ($script:Fails.Count -gt 0) {
    Say "$($script:Fails.Count) check(s) failed:"
    $script:Fails | ForEach-Object { Say "  $_" }
    exit 1
}
Say 'all checks passed'
exit 0
