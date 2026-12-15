Option Explicit
Dim shell, fso, scriptDir, psScript, arg, argsStr, cmd, rc
Set shell = CreateObject("WScript.Shell")
Set fso = CreateObject("Scripting.FileSystemObject")
scriptDir = fso.GetParentFolderName(WScript.ScriptFullName)
psScript = fso.BuildPath(scriptDir, "DualNet-AutoTun.ps1")

argsStr = ""
For Each arg In WScript.Arguments
    If arg = "-Mode" Or arg = "Event" Or arg = "Reconcile" Or arg = "Watch" Or arg = "Retry" Then
        argsStr = argsStr & " " & arg
    End If
Next
If argsStr = "" Then
    argsStr = " -Mode Event"
End If

cmd = "powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File """ & psScript & """" & argsStr
rc = shell.Run(cmd, 0, True)
WScript.Quit rc
