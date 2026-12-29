# Puts the app's window in the foreground (-Target app) or another program's window in front of it (-Target other), and prints
# which window has the foreground afterwards.
param([string]$Target)
Add-Type @"
using System;
using System.Text;
using System.Runtime.InteropServices;
public static class Front {
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr window);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr window, int command);
    [DllImport("user32.dll")] public static extern void keybd_event(byte key, byte scan, uint flags, IntPtr extra);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr FindWindowW(string name, string title);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassNameW(IntPtr window, StringBuilder text, int size);
    public static string Current() {
        var name = new StringBuilder(256); GetClassNameW(GetForegroundWindow(), name, 256);
        return name.ToString();
    }
    // Windows lets a process that has just had input take the foreground, so a tap of a key with no effect comes first.
    public static void Take(IntPtr window) {
        keybd_event(0xE8, 0, 0, IntPtr.Zero);
        keybd_event(0xE8, 0, 2, IntPtr.Zero);
        SetForegroundWindow(window);
    }
}
"@
Write-Output "FOREGROUND before: $([Front]::Current())"
if ($Target -eq "app") {
    $wanted = "ZiggyNativeAppWindow"
}
else {
    $wanted = "Notepad"
    Start-Process notepad
    Start-Sleep -Seconds 3
}
for ($attempt = 0; $attempt -lt 10; $attempt++) {
    if ([Front]::Current() -eq $wanted) { break }
    [Front]::Take([Front]::FindWindowW($wanted, $null))
    Start-Sleep -Milliseconds 500
}
Write-Output "FOREGROUND after: $([Front]::Current())"
if ([Front]::Current() -ne $wanted) { exit 1 }
