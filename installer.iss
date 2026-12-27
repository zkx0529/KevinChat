; KevinChat installer (Inno Setup)
#define MyAppName "KevinChat"
#define MyAppVersion "0.4.2"
#define MyAppExeName "kevin_chat.exe"

[Setup]
AppId={{8F3A2C41-6B7D-4E1A-9C52-1A2B3C4D5E6F}
AppName={#MyAppName}
AppVersion={#MyAppVersion}
DefaultDirName=D:\KevinChat
DefaultGroupName=KevinChat
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
OutputDir=E:\code\KevinChat\releases
OutputBaseFilename=KevinChat-Setup-{#MyAppVersion}
SetupIconFile=E:\code\KevinChat\client\windows\runner\resources\app_icon.ico
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
UninstallDisplayIcon={app}\{#MyAppExeName}

[Tasks]
Name: "desktopicon"; Description: "Create a desktop shortcut"; GroupDescription: "Additional icons:"

[Files]
Source: "E:\code\KevinChat\app\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "E:\code\KevinChat\server\server.js"; DestDir: "{app}\server"; Flags: ignoreversion
Source: "E:\code\KevinChat\server\web\index.html"; DestDir: "{app}\server\web"; Flags: ignoreversion
Source: "E:\code\KevinChat\server\start.bat"; DestDir: "{app}\server"; Flags: ignoreversion skipifsourcedoesntexist

[Icons]
Name: "{group}\KevinChat"; Filename: "{app}\{#MyAppExeName}"
Name: "{autodesktop}\KevinChat"; Filename: "{app}\{#MyAppExeName}"; Tasks: desktopicon

[Run]
Filename: "{app}\{#MyAppExeName}"; Description: "Launch KevinChat"; Flags: nowait postinstall skipifsilent


