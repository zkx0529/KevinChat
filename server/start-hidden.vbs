' KevinChat service hidden launcher: runs node with no console window.
Set shell = CreateObject("WScript.Shell")
shell.CurrentDirectory = "E:\code\KevinChat\server"
shell.Run """C:\Program Files\nodejs\node.exe"" server.js", 0, True
