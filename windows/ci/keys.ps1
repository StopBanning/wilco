# keys.ps1: a person's key presses, and a window that counts the keys it gets (keys.cs), for stopkey.ps1 and whole.ps1. The
# one that uses it has common.ps1 already.
Add-Type @'
using System; using System.Runtime.InteropServices;
public static class Person {
    [DllImport("user32.dll")] static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);
    public static void Down(byte vk) { keybd_event(vk, 0, 0, UIntPtr.Zero); }
    public static void Up(byte vk) { keybd_event(vk, 0, 2, UIntPtr.Zero); }
}
'@
$VK_ESC = [byte]0x1B
$VK_F13 = [byte]0x7C
function Press([byte]$vk) { [Person]::Down($vk); Start-Sleep -Milliseconds 60; [Person]::Up($vk); Start-Sleep -Milliseconds 200 }
function Open-Keys {
    $exe = Join-Path $Work 'keys.exe'
    & "$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\csc.exe" /nologo /target:winexe "/out:$exe" (Join-Path $PSScriptRoot 'keys.cs') | ForEach-Object { Say "      $_" }
    $script:KeysApp = Open-Mine $exe
    $null = WaitFor { Keys-Title }
    return $script:KeysApp
}
function Keys-Title { [Win]::Top() | Where-Object { $_.Title -like 'Wilco keys:*' -and $_.Pid -eq $script:KeysApp.Id } | ForEach-Object Title | Select-Object -First 1 }
# How often that key went down in it.
function Got([string]$key) {
    Start-Sleep -Milliseconds 100
    if ((Keys-Title) -match "$key (\d+)") { return [int]$Matches[1] }
    return -1
}
