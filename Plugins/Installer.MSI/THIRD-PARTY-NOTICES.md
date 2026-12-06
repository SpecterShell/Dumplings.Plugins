# Windows Installer third-party notices

`Assets/Assemblies/Microsoft.Deployment.WindowsInstaller.dll` and `Assets/Assemblies/Microsoft.Deployment.WindowsInstaller.Package.dll` are WiX Toolset 3.14.1 DTF binaries (file version 3.14.1.8722). The export includes `Installer.Toolkit`, which carries the [MS-RL text and attribution](../Installer.Toolkit/Assets/Licenses/WiX-DTF-MS-RL.txt) and the notices for the separate cabinet assemblies.

The shared [WiX 3.14.1 source ZIP](../Installer.Toolkit/Source/ThirdParty/WiX-3.14.1-source.zip) ships under Toolkit and covers both sets of DTF assemblies. See the [source record](../Installer.Toolkit/Source/ThirdParty/README.md) for the pinned revision and SHA-256.

See [LICENSE](LICENSE), the [MIT text in Toolkit](../Installer.Toolkit/Assets/Licenses/MIT.txt), and the file headers for the Dumplings code.

## Managed format references

`Source/Managed/MSI/MsiCfbCaseMapping.cs` contains a generated BMP uppercase table from [UnicodeData 5.0.0](https://www.unicode.org/Public/5.0.0/ucd/UnicodeData.txt), SHA-256 `E458A6CAB52182AF09CB40DEFAB6D00E6927D51EF7291017647E9C10B3E196B9`. The data is distributed under [Unicode License v3](Assets/Licenses/Unicode-3.0.txt). Microsoft's [Windows CFB casing exceptions](https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-cfb/c46d0ecf-3836-4a3b-b379-339ab6a11589) are applied to that table so tree ordering does not depend on the runtime's Unicode version. The lookup implementation is independently written Apache-2.0 code.

The managed string-pool writer and transform reader were implemented independently from format references and checked against Windows Installer output. References include [Wine's string table](https://github.com/wine-mirror/wine/blob/wine-10.0/dlls/msi/string.c) and [transform framing](https://github.com/wine-mirror/wine/blob/wine-10.0/dlls/msi/table.c), [rust-msi's string pool](https://github.com/mdsteele/rust-msi/blob/master/src/internal/stringpool.rs), [MS-OLEPS property sets](https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-oleps/aefcbddf-f299-4f5e-a9da-65ce4ca55075) and [Windows Installer summary properties](https://learn.microsoft.com/en-us/windows/win32/msi/summary-information-stream-property-set). These references are not bundled parser implementations.
