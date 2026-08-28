' Restarts the widget with no console window: kills any running instance first,
' then starts a fresh one. Same target resolution as launch_hidden.vbs -- widget.ps1
' next to this file, otherwise the standard install location.
' NOTE: keep this file pure ASCII. VBScript reads .vbs as ANSI, so non-ASCII
' characters here break parsing with a compile error.
Option Explicit

Dim fso, shell, scriptDir, target, fallback
Dim wmi, procs, p, cmd, marker

Set fso = CreateObject("Scripting.FileSystemObject")
Set shell = CreateObject("WScript.Shell")

scriptDir = fso.GetParentFolderName(WScript.ScriptFullName)
target = fso.BuildPath(scriptDir, "widget.ps1")

If Not fso.FileExists(target) Then
    fallback = shell.ExpandEnvironmentStrings("%USERPROFILE%") & "\.orbit-token-widget"
    target = fso.BuildPath(fallback, "widget.ps1")
End If

If Not fso.FileExists(target) Then
    MsgBox "widget.ps1 not found. Please run install.bat again.", 16, "Token Usage Widget"
    WScript.Quit 1
End If

' Kill running instances. Match on "\widget.ps1" so shoot_widget.ps1 is left alone.
marker = "\widget.ps1"
On Error Resume Next
Set wmi = GetObject("winmgmts:\\.\root\cimv2")
If Err.Number = 0 Then
    Set procs = wmi.ExecQuery("SELECT ProcessId, CommandLine FROM Win32_Process WHERE Name = 'powershell.exe'")
    For Each p In procs
        cmd = LCase("" & p.CommandLine)
        If InStr(cmd, marker) > 0 Then
            p.Terminate()
        End If
    Next
End If
Err.Clear
On Error GoTo 0

' Give the old process a moment to release its window and log handle.
WScript.Sleep 800

shell.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -File """ & target & """", 0, False
