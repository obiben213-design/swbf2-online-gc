; Installer for Online Galactic Conquest (Inno Setup 6).
;
; Like the Remaster's installer it installs into the game's GameData folder,
; but it finds that folder by itself: Steam's own folder first, then every
; Steam library listed in libraryfolders.vdf. The player only has to click
; Next (or Browse if the game is somewhere else).
;
; tools\package.ps1 builds it after the zip when Inno Setup 6 is installed:
;   ISCC.exe /DAppVersion=<version> /DStage=<dist\stage> installer\swbf2-online-gc.iss
; Output: dist\swbf2-online-gc-<version>-setup.exe

#ifndef AppVersion
  #define AppVersion "0.0.0"
#endif
#ifndef Stage
  #define Stage "..\dist\stage"
#endif

[Setup]
AppId={{8E1C9A52-3B7D-4C1E-9F2A-6D5B0E4A7C31}
AppName=Online Galactic Conquest
AppVersion={#AppVersion}
AppVerName=Online Galactic Conquest {#AppVersion}
AppPublisher=obiben213-design
AppPublisherURL=https://github.com/obiben213-design/swbf2-online-gc
AppSupportURL=https://github.com/obiben213-design/swbf2-online-gc/issues
UninstallDisplayName=Online Galactic Conquest (Star Wars Battlefront II)
DefaultDirName={code:GameDataDir}
UsePreviousAppDir=yes
AppendDefaultDirName=no
DirExistsWarning=no
DisableProgramGroupPage=yes
PrivilegesRequired=admin
UninstallFilesDir={app}\gct\uninstall
OutputDir=..\dist
OutputBaseFilename=swbf2-online-gc-{#AppVersion}-setup
Compression=lzma2
SolidCompression=yes
WizardStyle=modern

[Messages]
SelectDirDesc=Where is Star Wars Battlefront II installed?
SelectDirLabel3=The mod goes in the game's GameData folder, the one with BattlefrontII.exe in it.
SelectDirBrowseLabel=Setup looked for it in your Steam libraries. If the folder below is not right, click Browse.

[Files]
Source: "{#Stage}\dsound.dll"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#Stage}\gct\*"; DestDir: "{app}\gct"; Flags: ignoreversion recursesubdirs createallsubdirs

[UninstallDelete]
; What the mod made in its folder (settings, logs, the last game); the rest
; is removed as installed, and the folder once empty.
Type: files; Name: "{app}\gct\*.log"
Type: files; Name: "{app}\gct\*.ini"
Type: dirifempty; Name: "{app}\gct"

[Run]
Filename: "steam://rungameid/6060"; Description: "Start Star Wars Battlefront II"; Flags: postinstall shellexec nowait skipifsilent unchecked

[Code]
const
  GameFolder = 'steamapps\common\Star Wars Battlefront II Classic\GameData';
  Backup = 'dsound.dll.before-gct';

function HasGame(const Dir: String): Boolean;
begin
  Result := FileExists(AddBackslash(Dir) + 'BattlefrontII.exe');
end;

{ The game's GameData folder: in Steam's own folder, or in another Steam
  library ("path" lines of steamapps\libraryfolders.vdf). }
function GameDataDir(Param: String): String;
var
  Steam, Line, Path: String;
  Lines: TArrayOfString;
  I: Integer;
begin
  Result := ExpandConstant('{commonpf32}\Steam\') + GameFolder;
  if not RegQueryStringValue(HKCU, 'Software\Valve\Steam', 'SteamPath', Steam) then
    if not RegQueryStringValue(HKLM, 'SOFTWARE\WOW6432Node\Valve\Steam', 'InstallPath', Steam) then
      Exit;
  StringChangeEx(Steam, '/', '\', True);
  if HasGame(AddBackslash(Steam) + GameFolder) then
  begin
    Result := AddBackslash(Steam) + GameFolder;
    Exit;
  end;
  if LoadStringsFromFile(AddBackslash(Steam) + 'steamapps\libraryfolders.vdf', Lines) then
    for I := 0 to GetArrayLength(Lines) - 1 do
    begin
      Line := Trim(Lines[I]);
      if Pos('"path"', Line) = 1 then
      begin
        Delete(Line, 1, 6);
        Line := Trim(Line);
        if Length(Line) > 2 then
        begin
          Path := Copy(Line, 2, Length(Line) - 2);
          StringChangeEx(Path, '\\', '\', True);
          if HasGame(AddBackslash(Path) + GameFolder) then
          begin
            Result := AddBackslash(Path) + GameFolder;
            Exit;
          end;
        end;
      end;
    end;
end;

{ Only a folder with the game in it. }
function NextButtonClick(CurPageID: Integer): Boolean;
begin
  Result := True;
  if (CurPageID = wpSelectDir) and not HasGame(WizardDirValue) then
  begin
    MsgBox('There is no BattlefrontII.exe in this folder.' + #13#10#13#10 +
           'Pick the game''s GameData folder, for example:' + #13#10 +
           'C:\Program Files (x86)\Steam\steamapps\common\Star Wars Battlefront II Classic\GameData',
           mbError, MB_OK);
    Result := False;
  end;
end;

{ Another mod's dsound.dll is kept and put back on uninstall. }
procedure CurStepChanged(CurStep: TSetupStep);
var
  Dir: String;
begin
  if CurStep = ssInstall then
  begin
    Dir := AddBackslash(WizardDirValue);
    if FileExists(Dir + 'dsound.dll') and not FileExists(Dir + 'gct\gct.dll') and not FileExists(Dir + Backup) then
    begin
      RenameFile(Dir + 'dsound.dll', Dir + Backup);
      MsgBox('Another mod''s dsound.dll was in GameData. It was saved as ' + Backup +
             ' and is put back if you uninstall Online Galactic Conquest.', mbInformation, MB_OK);
    end;
  end;
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  Dir: String;
begin
  if CurUninstallStep = usPostUninstall then
  begin
    Dir := AddBackslash(ExpandConstant('{app}'));
    if FileExists(Dir + Backup) and not FileExists(Dir + 'dsound.dll') then
      RenameFile(Dir + Backup, Dir + 'dsound.dll');
  end;
end;
