Set shell = CreateObject("WScript.Shell")
Set files = CreateObject("Scripting.FileSystemObject")
folder = files.GetParentFolderName(WScript.ScriptFullName)
ps1 = folder & "\Rahgozar.ps1"
command = "powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -STA -File """ & ps1 & """"
shell.Run command, 0, False
