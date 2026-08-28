$src = @"
using System;
using System.Runtime.InteropServices;
using System.Collections.Generic;

public struct RECT { public int Left, Top, Right, Bottom; }
public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

public static class WinHelper {
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);

    public static RECT? FindVisibleWindowForPid(uint targetPid) {
        RECT? found = null;
        EnumWindows((hWnd, lParam) => {
            uint procId;
            GetWindowThreadProcessId(hWnd, out procId);
            if (procId == targetPid && IsWindowVisible(hWnd)) {
                RECT r;
                GetWindowRect(hWnd, out r);
                if (r.Right > r.Left && r.Bottom > r.Top) { found = r; }
            }
            return true;
        }, IntPtr.Zero);
        return found;
    }
}
"@
Add-Type -TypeDefinition $src -Language CSharp
[WinHelper]::SetProcessDPIAware() | Out-Null

Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Windows.Forms

$targetPid = [uint32]$args[0]
$outPath = $args[1]
$pad = 20

$r = [WinHelper]::FindVisibleWindowForPid($targetPid)
if ($null -eq $r) { Write-Output "WINDOW_NOT_FOUND"; exit 1 }

$x = $r.Left - $pad
$y = $r.Top - $pad
$w = ($r.Right - $r.Left) + ($pad * 2)
$h = ($r.Bottom - $r.Top) + ($pad * 2)

$bmp = New-Object System.Drawing.Bitmap $w, $h
$g = [System.Drawing.Graphics]::FromImage($bmp)
$g.CopyFromScreen($x, $y, 0, 0, (New-Object System.Drawing.Size($w, $h)))
$bmp.Save($outPath, [System.Drawing.Imaging.ImageFormat]::Png)
$g.Dispose()
$bmp.Dispose()
Write-Output "SAVED rect=($($r.Left),$($r.Top))-($($r.Right),$($r.Bottom)) captured=($x,$y,$w,$h)"
