# stopkey.ps1: the key that stops Wilco (vd stopkey) on a real Windows desktop, GitHub's. It is Wilco's only while there is
# something to stop, the rest of the time the app in front gets it, and an Esc that Wilco presses itself reaches the app and
# never sets it off. The "person" here is this script: it presses keys the way any other program does (keybd_event).
$Transcript = 'stopkey-transcript.txt'
. (Join-Path $PSScriptRoot 'common.ps1')
. (Join-Path $PSScriptRoot 'keys.ps1')
$VdExe = Join-Path $Repo 'windows\target\release\vd.exe'
$app = Open-Keys
Check ([bool]$app) 'the window that counts keys is there'

# vd stopkey, as hear.py starts it.
$script:Reading = @{}
function Open-StopKey([string]$key = 'esc') {
    $i = New-Object System.Diagnostics.ProcessStartInfo $VdExe, "stopkey --key $key"
    $i.UseShellExecute = $false; $i.CreateNoWindow = $true; $i.RedirectStandardInput = $true; $i.RedirectStandardOutput = $true
    $p = [System.Diagnostics.Process]::Start($i); $script:Mine.Add($p); $p.StandardInput.AutoFlush = $true
    return $p
}
function Tell($p, [string]$word) { $p.StandardInput.WriteLine($word); Start-Sleep -Milliseconds 250 }
# The next thing it says within this time, or nothing.
function Heard($p, [int]$ms = 1000) {
    if (-not $script:Reading[$p.Id]) { $script:Reading[$p.Id] = $p.StandardOutput.ReadLineAsync() }
    if (-not $script:Reading[$p.Id].Wait($ms)) { return '' }
    $line = $script:Reading[$p.Id].Result; $script:Reading[$p.Id] = $null
    return "$line"
}
# Wilco's own press, through the screen tool.
function Own([string]$key) {
    $o = (& $VdExe do --pid "$($app.Id)=Keys" --no-look --steps ('[{"key":"' + $key + '"}]') 2>&1 | Out-String).Trim()
    Say "      vd do: $o"
}

Part 'nothing to stop: the key is the app''s' {
    Own 'escape'                                    # which also puts the window in front
    Check ((Got 'Esc') -eq 1) 'control: the window counts an Esc'
    $script:k = Open-StopKey
    Start-Sleep -Milliseconds 700
    Press $VK_ESC
    Check ((Got 'Esc') -eq 2) 'an Esc reaches the app in front'
    Check ((Heard $k 500) -eq '') 'and Wilco is not told'
}
Part 'something to stop: the key stops Wilco' {
    Tell $k 'on'
    $n = Got 'Esc'
    Press $VK_ESC
    Check ((Heard $k) -eq 'pressed') 'Wilco is told'
    Check ((Got 'Esc') -eq $n) 'and the app in front does not get it'
    Press $VK_F13
    Check ((Got 'F13') -eq 1) 'any other key is the app''s'
    Tell $k 'off'
    Press $VK_ESC
    Check ((Got 'Esc') -eq $n + 1) 'afterwards an Esc reaches the app again'
    Check ((Heard $k 500) -eq '') 'and Wilco is not told'
}
Part 'an Esc that Wilco presses itself' {
    Tell $k 'on'
    $n = Got 'Esc'
    Own 'escape'
    Check ((Got 'Esc') -eq $n + 1) 'it reaches the app'
    Check ((Heard $k 700) -eq '') 'and does not stop Wilco'
    Press $VK_ESC
    Check ((Heard $k) -eq 'pressed') 'after that the person''s Esc stops Wilco again'
    Check ((Got 'Esc') -eq $n + 1) 'and does not reach the app'
    Tell $k 'off'
}
Part 'a key that is held down' {
    Tell $k 'on'
    $n = Got 'Esc'
    [Person]::Down($VK_ESC)
    Check ((Heard $k) -eq 'pressed') 'Wilco is told at once'
    Tell $k 'off'                                   # it has stopped
    1..10 | ForEach-Object { [Person]::Down($VK_ESC); Start-Sleep -Milliseconds 50 }
    Check ((Got 'Esc') -eq $n) 'what it repeats does not reach the app'
    Check ((Heard $k 300) -eq '') 'and Wilco is told once'
    [Person]::Up($VK_ESC); Start-Sleep -Milliseconds 300
    Press $VK_ESC
    Check ((Got 'Esc') -eq $n + 1) 'once it is up, the next press is the app''s'
    # A key that sticks: after three seconds it is the app's all the same.
    Tell $k 'on'
    $n = Got 'Esc'
    [Person]::Down($VK_ESC); $null = Heard $k; Tell $k 'off'
    Start-Sleep -Milliseconds 3300
    [Person]::Down($VK_ESC)
    Check ((Got 'Esc') -eq $n + 1) 'a key that never comes up is given back after three seconds'
    [Person]::Up($VK_ESC); Start-Sleep -Milliseconds 200
}
Part 'a key that another program has' {
    Tell $k 'on'
    $second = Open-StopKey
    Start-Sleep -Milliseconds 700
    Tell $second 'on'
    $said = Heard $second
    Say "      it says: $said"
    Check ($said -like 'Windows did not give it the key*') 'it says so, once'
    Check ((Heard $second 1500) -eq '') 'and not every second'
    $k.StandardInput.Close()
    Check ($k.WaitForExit(3000)) 'the first one ends when its listener does'
    Start-Sleep -Milliseconds 1300
    $n = Got 'Esc'
    Press $VK_ESC
    Check ((Heard $second) -eq 'pressed') 'then the second one gets the key'
    Check ((Got 'Esc') -eq $n) 'and the app does not'
    $second.StandardInput.Close(); $null = $second.WaitForExit(3000)
    Press $VK_ESC
    Check ((Got 'Esc') -eq $n + 1) 'with nobody there, the key is the app''s'
}
Part 'the key from the settings' {
    $f = Open-StopKey 'f13'
    Start-Sleep -Milliseconds 700
    Tell $f 'on'
    $esc = Got 'Esc'; $n = Got 'F13'
    Press $VK_F13
    Check ((Heard $f) -eq 'pressed') 'F13 stops Wilco'
    Check ((Got 'F13') -eq $n) 'and does not reach the app'
    Press $VK_ESC
    Check ((Got 'Esc') -eq $esc + 1) 'and Esc is the app''s'
    $f.StandardInput.Close()
    $none = Open-StopKey 'nosuchkey'
    Check ($none.WaitForExit(3000) -and $none.ExitCode -eq 2) 'a key that is none: it says so and ends'
}
Finish
