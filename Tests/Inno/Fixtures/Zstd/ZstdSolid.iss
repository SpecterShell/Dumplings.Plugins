[Setup]
AppId=Dumplings.Inno.Zstd.Fixture
AppName=Dumplings Inno Zstandard Fixture
AppVersion=1.0.0
DefaultDirName={localappdata}\Dumplings Inno Zstandard Fixture
PrivilegesRequired=lowest
Uninstallable=no
Compression=zstd/3
ZstdNumThreads=1
SolidCompression=yes
SetupArchitecture=x64
OutputBaseFilename=inno-zstd-solid
OutputDir=output
TouchDate=2026-11-23
TouchTime=00:00:00
TimeStampsInUTC=yes

[Files]
Source: "prefix.txt"; DestDir: "{app}"; Flags: touch
Source: "selected.txt"; DestDir: "{app}\nested"; Flags: touch
