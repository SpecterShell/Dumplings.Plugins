# Third-Party Notices

Dumplings.PackageModule is distributed primarily under Apache-2.0. The
components and source-derived portions below retain their stated licenses and
attribution requirements. File-level SPDX headers take precedence over the
repository default for the files they accompany.

See the [parser licenses](Licenses/Installers/README.md) and
[parser third-party notices](Licenses/Installers/THIRD-PARTY-NOTICES.md).
Each standalone export carries the notices for the files it includes.

The shared `InstallerDiagnostics.psm1` is available under
[Apache-2.0](LICENSE) or [MIT](Licenses/Installers/Assets/Licenses/MIT.txt).
The MIT option applies to that module only. It does not change the terms
for any parser or third-party component.

The following files use MIT where marked: Toolkit parser infrastructure
(`Libraries/ParserSupport/FileSystem.psm1` and `BinaryIO.cs`, `PatternSearch.cs`,
and `PEImageReader.cs` in `Assets/Source/InstallerInfrastructure`),
`Tests/Support/TestFixture.ps1` and `TestBootstrap.ps1`,
`Plugins/Installer.MSI/Libraries/Installers/MSI.psm1`,
`Plugins/Installer.CreateInstall/Source/Managed/CreateInstall/GenteeLzgeDecoder.cs`,
and `Plugins/WinGet.Download/Source/Managed/WinGet/WinGetDownloadProbe.cs`.
Keep the embedded upstream notices for the portions they apply to. The licenses
for pinned assemblies and the SharpCompress.Gentee provider are listed below
or accompany those files.

## Windows Package Manager (winget-cli)

Source: <https://github.com/microsoft/winget-cli>

The native call sequence in the `WinGet.Download` plugin's `Assets/Source/WinGet/WinGetDownloadProbe.cs` follows the MIT-licensed
`Downloader.cpp` and `DODownloader.cpp` implementations.

The vendored files in the `WinGet.Manifest` plugin's `Assets/Schemas/WinGetManifest` are the official manifest JSON
schemas. The PowerShell manifest validator follows the MIT-licensed
`YamlParser.cpp`, `ManifestSchemaValidation.cpp`, `ManifestYamlPopulator.cpp`,
`ManifestValidation.cpp`, `ManifestCommon.cpp`, `MsiExecArguments.cpp`, and `Locale.cpp`
implementations.

Copyright (c) Microsoft Corporation

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in
all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
THE SOFTWARE.

## Metakit

Source: <https://github.com/jcw/metakit>

`Plugins/Installer.InstallBuilder/Source/Managed/InstallBuilder/InstallBuilderMetakitReader.cs` independently implements the documented Metakit storage framing and the TclKit VFS schema used by legacy InstallBuilder media. Metakit's X/MIT-licensed source was used to cross-check adaptive integers, column layouts, memo records, and commit boundaries. PackageModule does not distribute or load Metakit.

Copyright (c) 1996-2015 Jean-Claude Wippler

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in
all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
THE SOFTWARE.

## setup30

Source: <https://github.com/ostrich/setup30>

`Plugins/Installer.InstallShield/Source/Managed/InstallShield/InstallShieldClassicReader.cs` adapts the
InstallShield 3 Setup30 footer catalog, multipart-media, and TTCOMP framing
behavior from setup30.

Copyright (c) 2026 contributors

MIT License

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

## zlib blast

Source: <https://github.com/madler/zlib/tree/develop/contrib/blast>

The bounded TTCOMP decoder in
`Plugins/Installer.InstallShield/Source/Managed/InstallShield/InstallShieldClassicReader.cs` adapts the PKWARE
implode decoding tables and state machine from `blast.c`.

Copyright (C) 2003, 2012, 2013 Mark Adler

This software is provided 'as-is', without any express or implied warranty.
In no event will the authors be held liable for any damages arising from the
use of this software.

Permission is granted to anyone to use this software for any purpose,
including commercial applications, and to alter it and redistribute it
freely, subject to the following restrictions:

1. The origin of this software must not be misrepresented; you must not claim
   that you wrote the original software. If you use this software in a
   product, an acknowledgment in the product documentation would be
   appreciated but is not required.
2. Altered source versions must be plainly marked as such, and must not be
   misrepresented as being the original software.
3. This notice may not be removed or altered from any source distribution.

## InstallScript Decompiler

Source: <https://github.com/jte/installscript-decompiler>

InstallScript header families, old INS operand framing, OBS object-module
tables, and OBL member catalogs were adapted from or cross-checked against this
project. Dumplings does not distribute or execute the decompiler.

Copyright (c) 2018 jte

MIT License

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

## MicaSetup

Source: <https://github.com/lemutec/MicaSetup>

In the checkout, `Plugins/Installer.MicaSetup` owns `Assets/Source/MicaSetup/MicaSetupReader.cs` and `Libraries/Installers/MicaSetup.psm1`. They independently implement the compiled Pack/Option configuration, WPF resource, payload, scope, ARP, and system-effect behavior documented by MicaSetup's MIT-licensed source. PackageModule does not distribute or load a MicaSetup assembly.

## Standart.Hash.xxHash

Source: <https://github.com/uranium62/xxHash>

The source-shipped files under `Plugins/Installer.Kachina/Assets/Source/Kachina` provide the XXH3-128 implementation used to validate Kachina payloads. Dumplings compiles this source in memory and does not require a separate hashing package or executable.

Copyright (c) 2018 Melnik Alexander

The complete MIT license is included at `Assets/Source/Kachina/LICENSE` relative to the `Installer.Kachina` source or export root.

Copyright (c) 2023-2026 Contributors

## SabreTools.IO and SabreTools.Serialization

Sources: <https://github.com/SabreTools/SabreTools.IO> and <https://github.com/SabreTools/SabreTools.Serialization>

`Assets/Assemblies/SabreTools.IO.dll` 2.3.0 and `Assets/Assemblies/SabreTools.Serialization.dll` 3.2.0 provide the bounded New Executable and WiseScript object readers used by `Libraries/Installers/Wise.psm1`. These paths are relative to the `Plugins/Installer.Wise` checkout directory or the assembled family module. The Serialization assembly is rebuilt from the corresponding source with its two unconditional `Console.WriteLine` diagnostics removed so parser calls remain side-effect free; parsing behavior and public types are otherwise unchanged.

Copyright (c) Matt Nadareski 2019-2026

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

## Tauri

Source: <https://github.com/tauri-apps/tauri>

`Libraries/Installers/Tauri.psm1` and `Assets/Source/Tauri/TauriExecutableScanner.cs`
under `Plugins/Provider.Tauri` independently implement the embedded-asset layout
documented by Tauri's Apache-2.0/MIT source. No Tauri binary or Rust crate is
distributed as a PackageModule runtime dependency.

Copyright 2019-2024 Tauri Programme within The Commons Conservancy

## tauri-dumper

Source: <https://github.com/Mas0nShi/tauri-dumper>

tauri-dumper is an MIT-licensed behavioral reference for locating Rust
pointer-sized asset records. PackageModule does not copy or distribute its code
and does not invoke its executable.

Copyright (c) 2025 Mas0nShi

## WiX Toolset DTF 3.14.1

Corresponding source: <https://github.com/wixtoolset/wix3/tree/wix3141rtm/src/DTF>

The following assemblies are distributed from WiX Toolset 3.14.1. Paths here
are relative to the assembled module that includes each assembly. In the
PackageModule checkout, the compression assemblies live under
`Plugins/Installer.Toolkit/Assets/Assemblies` and the Windows Installer
assemblies under `Plugins/Installer.MSI/Assets/Assemblies`.

- `Assets/Assemblies/Microsoft.Deployment.Compression.Cab.dll`
- `Assets/Assemblies/Microsoft.Deployment.Compression.dll`
- `Assets/Assemblies/Microsoft.Deployment.WindowsInstaller.dll`
- `Assets/Assemblies/Microsoft.Deployment.WindowsInstaller.Package.dll`

Copyright (c) .NET Foundation and contributors.

This software is released under the Microsoft Reciprocal License (MS-RL) (the
"License"); you may not use the software except in compliance with the License.

Microsoft Reciprocal License (MS-RL)

This license governs use of the accompanying software. If you use the
software, you accept this license. If you do not accept the license, do not
use the software.

1. Definitions

The terms "reproduce," "reproduction," "derivative works," and
"distribution" have the same meaning here as under U.S. copyright law.

A "contribution" is the original software, or any additions or changes to the
software.

A "contributor" is any person that distributes its contribution under this
license.

"Licensed patents" are a contributor's patent claims that read directly on
its contribution.

2. Grant of Rights

(A) Copyright Grant - Subject to the terms of this license, including the
license conditions and limitations in section 3, each contributor grants you
a non-exclusive, worldwide, royalty-free copyright license to reproduce its
contribution, prepare derivative works of its contribution, and distribute its
contribution or any derivative works that you create.

(B) Patent Grant - Subject to the terms of this license, including the license
conditions and limitations in section 3, each contributor grants you a
non-exclusive, worldwide, royalty-free license under its licensed patents to
make, have made, use, sell, offer for sale, import, and/or otherwise dispose of
its contribution in the software or derivative works of the contribution in
the software.

3. Conditions and Limitations

(A) Reciprocal Grants - For any file you distribute that contains code from
the software (in source code or binary format), you must provide recipients
the source code to that file along with a copy of this license, which license
will govern that file. You may license other files that are entirely your own
work and do not contain code from the software under any terms you choose.

(B) No Trademark License - This license does not grant you rights to use any
contributors' name, logo, or trademarks.

(C) If you bring a patent claim against any contributor over patents that you
claim are infringed by the software, your patent license from such contributor
to the software ends automatically.

(D) If you distribute any portion of the software, you must retain all
copyright, patent, trademark, and attribution notices that are present in the
software.

(E) If you distribute any portion of the software in source code form, you may
do so only under this license by including a complete copy of this license
with your distribution. If you distribute any portion of the software in
compiled or object code form, you may only do so under a license that complies
with this license.

(F) The software is licensed "as-is." You bear the risk of using it. The
contributors give no express warranties, guarantees or conditions. You may
have additional consumer rights under your local laws which this license
cannot change. To the extent permitted under your local laws, the contributors
exclude the implied warranties of merchantability, fitness for a particular
purpose and non-infringement.

## Selenium WebDriver .NET 4.54.0 (4.28.0 offline fallback)

Source: <https://github.com/SeleniumHQ/selenium>

The pinned NuGet package [Selenium.WebDriver 4.54.0](https://www.nuget.org/packages/Selenium.WebDriver/4.54.0) (`lib/net8.0/Selenium.WebDriver.dll`) is cached outside the repository under `$env:DUMPLINGS_NUGET_CACHE` with SHA-256 verification via `Plugins/Installer.Toolkit/Assets/NuGetPackages.psd1`. The bundled offline fallback `Plugins/Browser.WebDriver/Assets/Assemblies/WebDriver.dll` (4.28.0) and the cached NuGet assembly are both licensed under Apache-2.0. The complete license text is included in the PackageModule `LICENSE` file.

Copyright 2011-2026 Software Freedom Conservancy

Copyright 2004-2011 Selenium committers

## Patchright for .NET 1.61.0

Sources:

- <https://github.com/DevEnterpriseSoftware/patchright-dotnet/tree/v1.61.0>
- <https://github.com/Kaliiiiiiiiii-Vinyzu/patchright/tree/v1.61.0>
- <https://github.com/microsoft/playwright-dotnet/tree/v1.61.0>

The runtime restored from the official `Patchright` NuGet package is licensed
under Apache-2.0. It is stored in the local or GitHub Actions cache and is not
committed to this repository. Package and driver license/notice files are
retained beside the cached runtime. Patchright's modifications are Apache-2.0;
it is an API-compatible derivative of MIT-licensed Microsoft Playwright and
retains the upstream notices.

## Scrapling

Source: <https://github.com/D4Vinci/Scrapling>

Scrapling's BSD-3-Clause `StealthyFetcher` is a behavioral reference for the
Patchright-backed PowerShell workflow. Scrapling code is not bundled or copied;
the implementation uses the documented Playwright/Patchright APIs directly.

## SharpCompress 0.42.1

The pinned NuGet assembly and bundled offline fallback DLL match [NuGet's net8.0 build](https://www.nuget.org/packages/SharpCompress/0.42.1).
The upstream project license (<https://github.com/adamhathcock/sharpcompress/blob/master/LICENSE.txt>)
is MIT. The binary also contains code with separate source notices:
Apache-2.0 BZip2, Six Labors Adler32, DotNetZip Deflate (MS-PL, JCraft BSD-style, and zlib terms),
Deflate64 (.NET Foundation MIT and zlib terms), and Junrar-derived code with an UnRAR restriction.
The MIT text below is not the full set of terms for this binary.

Copyright (c) 2014 Adam Hathcock

The MIT License (MIT)

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in
all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
THE SOFTWARE.

## Gentee 3.6.1 GEA/LZGE

Source: <https://www.gentee.com/download/gentee3.6.1.zip>

The `Plugins/Installer.CreateInstall/Source/Managed/CreateInstall/GenteeLzgeDecoder.cs` implementation is an MIT-licensed adaptation of
the GEA archive and LZGE/Huffman decoder sources distributed with Gentee.

Copyright (c) 2006-2009 The Gentee Group. All rights reserved.

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in
all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
THE SOFTWARE.

## SharpCompress.Gentee / pyppmd-gentee 1.4.0

Source: <https://github.com/puigru/pyppmd-gentee>

The source-shipped `Plugins/Installer.CreateInstall/Assets/Providers/SharpCompress.Gentee` managed companion provider
uses SharpCompress 0.39.0's MIT-licensed PPMd-I object model and Gentee variant
behavior from pyppmd-gentee at commit
`a6e4dbcf8b600664c4b8ff47ec090e42588f9f14`. It is dynamically loaded as a
separate AnyCPU assembly and distributed under LGPL-2.1-or-later. Its complete
corresponding C# source and reproducible build instructions are included beside
the binary. The standard `SharpCompress.dll` remains unmodified.

Copyright (C) 2020-2021 Hiroshi Miura
Copyright (C) 2026 Joel Puig Rubio

The complete GNU Lesser General Public License version 2.1 is available in
`Plugins/Installer.CreateInstall/Assets/Providers/SharpCompress.Gentee/LICENSE` and at <https://www.gnu.org/licenses/old-licenses/lgpl-2.1.html>.

## ZstdSharp.Port 0.9.1

The pinned NuGet assembly and bundled offline fallback DLL match [NuGet's net8.0 build](https://www.nuget.org/packages/ZstdSharp.Port/0.9.1).
The upstream MIT port (<https://github.com/oleg-st/ZstdSharp>) wraps Zstandard (<https://github.com/facebook/zstd>),
which offers BSD-3-Clause or GPLv2 for the underlying code.
The port's MIT notice does not replace those upstream terms.

Copyright Oleg Stepanischev 2024-2026

The MIT License (MIT)

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in
all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
THE SOFTWARE.

## NativeMemoryArray 1.2.2

Source: <https://github.com/Cysharp/NativeMemoryArray>

The pinned NuGet assembly and bundled offline fallback `Plugins/Installer.Inno/Assets/Assemblies/NativeMemoryArray.dll` match [NuGet's net6.0 build](https://www.nuget.org/packages/NativeMemoryArray/1.2.2) and are licensed under the MIT License.

Copyright (c) 2022 Cysharp, Inc.

## Unshield

Source: <https://github.com/twogood/unshield>

`Assets/Source/InstallShield/InstallShieldCabinetModel.cs` and
`Assets/Source/InstallShield/InstallShieldCabinetReader.cs` under
`Plugins/Installer.InstallShield` adapt the
InstallShield 6+ cabinet catalog and Deflate framing behavior from Unshield.

Copyright (c) 2003 David Eriksson <twogood@users.sourceforge.net>

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in
all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
THE SOFTWARE.

## BouncyCastle.Cryptography 2.7.0

Source: <https://github.com/bcgit/bc-csharp>

The pinned NuGet assembly `BouncyCastle.Cryptography.dll` matches [NuGet's net6.0 build](https://www.nuget.org/packages/BouncyCastle.Cryptography/2.7.0) and is used on demand by `Network.InstallerTracking` for RFC 8032 Ed25519 and RFC 7693 BLAKE2b-512 Minisign verification.

Copyright (c) 2000-2026 The Legion of the Bouncy Castle Inc. (<https://www.bouncycastle.org>)

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
