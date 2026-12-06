# Advanced Installer Redistribution Notices

These notices accompany the standalone family export. See its README and
source headers for the parser's own license.

The shared `InstallerDiagnostics.psm1` is available under [Apache-2.0](../../Installer.Toolkit/LICENSE) or [MIT](../../Installer.Toolkit/Assets/Licenses/MIT.txt). This standalone family uses the MIT option for that module. The rights holder licenses the Advanced Installer parser, its adapter, manifest, and format catalog under GPL-2.0-or-later. The GPL version 2 text is `LICENSE.GPL2` at the plugin root.

## Parser Provenance

The [April 27, 2026 move into InstallerParsers](https://github.com/SpecterShell/Dumplings.InstallerParsers/blob/e792f1613d387992ef3b89ee3d46bbd63c12fe61/Libraries/AdvancedInstaller.psm1#L1) already labels the PowerShell file GPL-2.0. The commit does not explain why version 2 was chosen or identify an upstream requirement to use that version only.

The [first Dumplings implementation](https://github.com/SpecterShell/Dumplings.PackageModule/blob/b21a0c6f76531c8172faa047fb051aadf406f00d/Libraries/AdvancedInstaller.psm1#L339-L405)
cites [HydraDragon's Python extractor](https://github.com/HydraDragonAntivirus/HydraDragonAntivirus/blob/53adfa8e1a3b5c1aeed2ccb091e2c30b5426c41b/hydradragon/decompilers/advancedInstallerExtractor.py).
That file predates the Dumplings implementation and declares itself public
domain. It credits [Kaspar Nagu's earlier extractor](https://gist.githubusercontent.com/KasparNagu/9ee02cb62d81d9e4c7a833518a710d6e/raw/1673de1f31bc3229b5ac68052b1684522503e2d1/advancedInstallerExtractor.py),
which also declares itself public domain and cites
[Luigi Auriemma's QuickBMS script](https://aluigi.altervista.org/bms/advanced_installer.bms)
as inspiration. The QuickBMS script itself has no file-level license statement.

The [August parser refactor](https://github.com/SpecterShell/Dumplings.InstallerParsers/commit/36b235367588ce411b723a8b91046f1d9872e4b1)
also cites [Komac's format implementation](https://github.com/russellbanks/Komac/tree/19403b74a9687646ba49024813fe737ff60911a9/src/analysis/installers/advanced)
and [SabreTools' footer model](https://github.com/SabreTools/SabreTools.Serialization/blob/7689c6dd0719bcc63c58da930be522f56490b957/SabreTools.Data.Models/AdvancedInstaller/Footer.cs).
These are format references; neither project is shipped or loaded by this
plugin. The source comparison found shared on-disk fields and selector
values, but no surviving third-party GPL-2.0-only source. The original
QuickBMS extraction branch differs from the 512-byte transform in the
public-domain Python sources and the Dumplings parser.

## Nested 7z decoder

`AdvancedInstaller7z.dll` uses the extraction-only C decoder from Igor Pavlov's
[LZMA SDK 26.06](https://www.7-zip.org/sdk.html). Igor Pavlov placed the SDK in
the public domain. The [original SDK notice](Licenses/LZMA-SDK.txt) also credits
Dmitry Shkarin's public-domain PPMd code.

The [upstream SDK archive](https://github.com/ip7z/7zip/releases/download/26.06/lzma2606.7z)
has SHA-256 `1D9DA340870B12712E9068BE178A4436FBAD785486B62AED6E2AA88EA1E3BB65`.
[LzmaSdk-26.06.zip](../Source/Native/AdvancedInstaller7z/LzmaSdk-26.06.zip) holds the
unmodified C files used in the build. The GPL-2.0-or-later family source and
[build script](../Source/Native/AdvancedInstaller7z/Build.ps1) sit beside that archive.
The DLLs link to the Windows SDK and Microsoft Visual C runtime; this export
does not redistribute either runtime.

## Toolkit dependency

The standard archive also ships the entire `Installer.Toolkit` owner, including SharpCompress, ZstdSharp and the two WiX DTF cabinet assemblies. They are shipped even when the Advanced Installer decoder does not use them. See [Toolkit's third-party notices](../../Installer.Toolkit/THIRD-PARTY-NOTICES.md) for the applicable terms and the corresponding WiX source reference. The separate MSI host and its Windows Installer assemblies are not part of the default archive.
