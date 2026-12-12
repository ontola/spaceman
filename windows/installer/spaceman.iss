; Run tool\package_windows.ps1 after flutter build windows --release.

#ifndef AppVersion
  #define AppVersion "0.0.0"
#endif
#define BuildDir "..\..\build\windows\x64\runner\Release"

[Setup]
; Keep AppId fixed: Windows uses it to recognise upgrades and the uninstaller.
AppId={{2B6E8E87-06E4-4A7A-9915-1DE77E8A7F76}
AppName=SpaceMan
AppVersion={#AppVersion}
AppVerName=SpaceMan {#AppVersion}
VersionInfoVersion={#AppVersion}.0
VersionInfoProductName=SpaceMan
AppPublisher=Ontola
AppPublisherURL=https://github.com/ontola/spaceman
AppSupportURL=https://github.com/ontola/spaceman/issues
DefaultDirName={autopf}\SpaceMan
DefaultGroupName=SpaceMan
DisableWelcomePage=yes
DisableDirPage=yes
DisableProgramGroupPage=yes
DisableReadyPage=yes
; Use the current account without an elevation prompt. Administrators can
; still request /ALLUSERS explicitly, including for previous machine installs.
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=commandline
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
SetupIconFile=..\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\SpaceMan.exe
OutputDir=..\..\build\installer
OutputBaseFilename=SpaceMan-Windows-Setup
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
CloseApplications=yes

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked

[Files]
Source: "{#BuildDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{autoprograms}\SpaceMan"; Filename: "{app}\SpaceMan.exe"
Name: "{autoprograms}\SpaceMan Performance"; Filename: "{app}\SpaceMan.exe"; Parameters: "--performance"
Name: "{autodesktop}\SpaceMan"; Filename: "{app}\SpaceMan.exe"; Tasks: desktopicon

[Run]
Filename: "{app}\SpaceMan.exe"; Description: "{cm:LaunchProgram,SpaceMan}"; Flags: nowait postinstall skipifsilent

[Code]
procedure CurPageChanged(CurPageID: Integer);
begin
  if CurPageID = wpSelectTasks then begin
    WizardForm.PageNameLabel.Caption := 'Install SpaceMan {#AppVersion}';
    if IsAdminInstallMode then
      WizardForm.PageDescriptionLabel.Caption := 'Install for all users on this PC.'
    else
      WizardForm.PageDescriptionLabel.Caption := 'Install for your Windows account.';
    WizardForm.NextButton.Caption := SetupMessage(msgButtonInstall);
  end;
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  RunKey, Current, Exe: String;
begin
  if CurUninstallStep <> usUninstall then Exit;
  RunKey := 'Software\Microsoft\Windows\CurrentVersion\Run';
  Exe := '"' + ExpandConstant('{app}\SpaceMan.exe') + '"';
  if RegQueryStringValue(HKCU, RunKey, 'SpaceMan', Current) and
      ((CompareText(Current, Exe) = 0) or (CompareText(Current, Exe + ' --background') = 0)) then
    RegDeleteValue(HKCU, RunKey, 'SpaceMan');
end;
