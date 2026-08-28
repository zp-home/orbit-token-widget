' Starts the widget with no console window.
' Looks for widget.ps1 next to this file first (install dir), then falls back to
' the standard install location -- that fallback is what the Startup copy uses.
' NOTE: keep this file pure ASCII. VBScript reads .vbs as ANSI, so non-ASCII
' characters here break parsing with a compile error.
Option Explicit

Dim fso, shell, scriptDir, target, fallback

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

shell.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -File """ & target & """", 0, False
