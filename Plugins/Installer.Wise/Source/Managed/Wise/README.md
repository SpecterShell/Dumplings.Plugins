# Wise managed reader assets

See the [asset notices](../../../Assets/THIRD-PARTY-NOTICES.md) for the pinned SabreTools versions, assembly paths and MIT license.

The Serialization asset uses SabreTools.Serialization commit `3798dbcb479f42cd607e0ac8a01ed06ba892fbe3` and the [patch that removes two fallback console messages](SabreTools.Serialization-no-console.patch). The patch does not change parsing decisions or public types.

In an empty scratch directory on Windows, set `$patch` to the absolute path to `SabreTools.Serialization-no-console.patch` and run the following with .NET SDK 10.0.404 installed:

```powershell
dotnet new globaljson --sdk-version 10.0.404 --roll-forward disable
git clone --no-checkout --config core.autocrlf=false --config core.eol=lf https://github.com/SabreTools/SabreTools.Serialization.git Serialization
git -C Serialization checkout --detach 3798dbcb479f42cd607e0ac8a01ed06ba892fbe3
git -C Serialization apply --ignore-space-change -- $patch
$Source = (Resolve-Path -LiteralPath Serialization).Path
dotnet build (Join-Path $Source 'SabreTools.Serialization/SabreTools.Serialization.csproj') -c Release -f net8.0 --nologo --disable-build-servers -p:TargetFrameworks=net8.0 "-p:PathMap=$Source=/_/" -p:Deterministic=true -p:DebugType=portable -p:EnableSourceLink=false -p:PdbFile=SabreTools.Serialization.pdb
Get-FileHash (Join-Path $Source 'SabreTools.Serialization/bin/Release/net8.0/SabreTools.Serialization.dll')
```

The DLL's CodeView name is `/_/SabreTools.Serialization/SabreTools.Serialization.pdb`. Only the Serialization DLL is rebuilt; the IO dependency stays unchanged.

Expected asset hashes:

```text
SabreTools.IO.dll             E99F7006FCC01B4CC459B16B09C9DBFF8E9F8D3CCF6532BD097A92FD770ED077
SabreTools.Serialization.dll 0BF2421EADE6E1BA26FC13555693734F0FD9067A8DD75E8E08B1A776B6786B0A
```
