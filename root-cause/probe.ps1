# Prints what the clipboard holds, which windows own the clipboard and the foreground, and the versions of Windows and WebView2.
Add-Type @"
using System;
using System.Text;
using System.Runtime.InteropServices;
public static class Probe {
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern IntPtr GetOpenClipboardWindow();
    [DllImport("user32.dll")] public static extern IntPtr GetClipboardOwner();
    [DllImport("user32.dll")] public static extern uint GetClipboardSequenceNumber();
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr window, out uint process);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassNameW(IntPtr window, StringBuilder text, int size);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr window, StringBuilder text, int size);
    public static string Describe(IntPtr window) {
        if (window == IntPtr.Zero) return "none";
        uint process; GetWindowThreadProcessId(window, out process);
        var name = new StringBuilder(256); GetClassNameW(window, name, 256);
        var title = new StringBuilder(256); GetWindowTextW(window, title, 256);
        return "class=" + name + " title=" + title + " pid=" + process;
    }
}
"@
function Show-Window($label, $window) {
    $text = [Probe]::Describe($window)
    $name = ""
    if ($text -match 'pid=(\d+)$') { $name = (Get-Process -Id $Matches[1]).ProcessName }
    Write-Output "PROBE $label $text process=$name"
}
Write-Output "PROBE sequence $([Probe]::GetClipboardSequenceNumber())"
Show-Window "foreground" ([Probe]::GetForegroundWindow())
Show-Window "clipboard-open-by" ([Probe]::GetOpenClipboardWindow())
Show-Window "clipboard-owner" ([Probe]::GetClipboardOwner())
Write-Output "PROBE clipboard-text [$(Get-Clipboard -Raw)]"
Write-Output "PROBE windows $([Environment]::OSVersion.Version)"
$key = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}'
Write-Output "PROBE webview2 $((Get-ItemProperty $key).pv)"
