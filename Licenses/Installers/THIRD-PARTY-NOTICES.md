# Third-Party Notices

Paths refer to the family plugin or its standalone export. See the [license inventory](README.md) for the terms of the Dumplings sources.

The shared `InstallerDiagnostics.psm1` is available under
[Apache-2.0](Assets/Licenses/Apache-2.0.txt) or [MIT](Assets/Licenses/MIT.txt).
This choice applies only to Diagnostics.
The Advanced Installer parser is GPL-2.0-or-later and is an independent
opt-in plugin.

## Lhasa

Source: <https://github.com/fragglet/lhasa>

License: ISC.

`Assets/Source/SetupFactory/CrusherLh5Decoder.cs` is an independently adapted, bounded C# implementation based on Lhasa's LH5 decoder. Setup Factory 3.1 uses one LH5-compatible profile for Crusher ARQ method 2 records and an extended profile for its standalone companion payload streams. The implementation restores caller-owned stream positions and enforces packed-input, expanded-output, history-window, and malformed-Huffman limits.

```text
Copyright (c) 2011-2025, Simon Howard
Copyright (c) 2026, Dumplings contributors

Permission to use, copy, modify, and/or distribute this software for any
purpose with or without fee is hereby granted, provided that the above
copyright notice and this permission notice appear in all copies.

THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES
WITH REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF
MERCHANTABILITY AND FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR ANY
SPECIAL, DIRECT, INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES
WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER IN AN ACTION
OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT OF OR IN
CONNECTION WITH THE USE OR PERFORMANCE OF THIS SOFTWARE.
```

## sfextract

Source: <https://github.com/CybercentreCanada/sfextract>

License: MIT.

Setup Factory overlay, entry-table, compression-marker, and script-record behavior was studied for the GPL Setup Factory parser. No Python code or executable is included or required.

## SFUnpacker

Source: <https://github.com/Puyodead1/SFUnpacker>

License: LGPL-3.0-or-later.

Setup Factory 9 format behavior was studied as an additional independent reference. SFUnpacker is not included or required at runtime.

## defactory

Source: <https://codeberg.org/CYBERDEV/defactory>

License: GPL-3.0-or-later.

Setup Factory 4 through 7 catalog framing, fixed-width names, and generation-specific `irsetup.dat` structures were studied for the GPL Setup Factory parser. No defactory executable is included or required at runtime.

## blast / zlib

Source: <https://github.com/madler/zlib/tree/master/contrib/blast>

License: zlib.

The Setup Factory 4 through 7 PKWARE implode decoder in
`Assets/Source/SetupFactory/PkwareBlast.cs` is an altered, bounded C#
implementation derived from the public `blast` algorithm. It validates headers,
Huffman codes, back-references, end markers, and expanded-output limits. No
external decoder is invoked.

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

## SharpCompress 0.39.0

The bundled DLL matches [NuGet's net8.0 build](https://www.nuget.org/packages/SharpCompress/0.39.0).
The [pinned project license](https://github.com/adamhathcock/sharpcompress/blob/6f3124a84f314fa3c13d7b1a0101b6fad1e9d51a/LICENSE.txt)
is MIT. The binary also contains code with separate source notices:
[Apache-2.0 BZip2](https://github.com/adamhathcock/sharpcompress/blob/6f3124a84f314fa3c13d7b1a0101b6fad1e9d51a/src/SharpCompress/Compressors/BZip2/BZip2Constants.cs)
and [Six Labors Adler32](https://github.com/adamhathcock/sharpcompress/blob/6f3124a84f314fa3c13d7b1a0101b6fad1e9d51a/src/SharpCompress/Algorithms/Adler32.cs),
[DotNetZip Deflate](https://github.com/adamhathcock/sharpcompress/blob/6f3124a84f314fa3c13d7b1a0101b6fad1e9d51a/src/SharpCompress/Compressors/Deflate/DeflateManager.cs)
with MS-PL, JCraft BSD-style, and zlib terms,
[Deflate64](https://github.com/adamhathcock/sharpcompress/blob/6f3124a84f314fa3c13d7b1a0101b6fad1e9d51a/src/SharpCompress/Compressors/Deflate64/InflaterManaged.cs)
with .NET Foundation MIT and zlib terms, and
[Junrar-derived code](https://github.com/adamhathcock/sharpcompress/blob/6f3124a84f314fa3c13d7b1a0101b6fad1e9d51a/src/SharpCompress/Compressors/Rar/UnpackV1/Unpack15.cs)
with an [UnRAR restriction](https://github.com/adamhathcock/sharpcompress/blob/6f3124a84f314fa3c13d7b1a0101b6fad1e9d51a/reference/unrar/license.txt).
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

## NSIS raw BZip2 decoder

Source: <https://github.com/adamhathcock/sharpcompress>

`Assets/Source/NSIS/NsisBZip2Stream.cs` adapts SharpCompress's Apache Ant-derived
BZip2 decoder under Apache-2.0. It uses the raw framing of NSIS
`Source/bzip2`; it does not accept or synthesize standard BZip2 headers or CRC fields.

Copyright 2001,2004-2005 The Apache Software Foundation

Retain the attribution in the source header and the complete Apache-2.0
license text (`Assets/Licenses/Apache-2.0.txt` in NSIS exports).

## ZstdSharp.Port 0.8.4

The bundled DLL matches [NuGet's net8.0 build](https://www.nuget.org/packages/ZstdSharp.Port/0.8.4).
The [pinned MIT port](https://github.com/oleg-st/ZstdSharp/blob/b66b28d40a67cd40b5876f8e9b8aaeb591683fc4/README.md)
identifies its upstream version as [Zstandard 1.5.6](https://github.com/oleg-st/ZstdSharp/blob/b66b28d40a67cd40b5876f8e9b8aaeb591683fc4/src/ZstdSharp/Unsafe/ZstdCommon.cs).
The [matching Meta source](https://github.com/meta/zstd/blob/794ea1b0afca0f020f4e57b6732332231fb23c70/lib/common/zstd_common.c)
offers [BSD-3-Clause](https://github.com/meta/zstd/blob/794ea1b0afca0f020f4e57b6732332231fb23c70/LICENSE)
or [GPLv2](https://github.com/meta/zstd/blob/794ea1b0afca0f020f4e57b6732332231fb23c70/COPYING) for the underlying code.
The port's MIT notice does not replace those upstream terms.

Copyright Oleg Stepanischev 2024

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

## IFPSTools.NET / IFPSLib

Source: <https://github.com/Wack0/IFPSTools.NET>

Commit: `5c56d48f5d56da8ada888bff08de80058cf9d531`. License: MIT.

The pinned `IFPSLib.dll` is built from this revision and is used to read and
disassemble the `CompiledCodeText` Pascal Script program in Inno Setup headers.
Only structural bytecode evidence is consumed; the assembler and compiler tools
are not included. The upstream license is distributed as
`Assets/Licenses/IFPSTools.NET.txt`.

IFPSLib's pinned `NativeMemoryArray` 1.2.0 and `SharpFloatLibrary` 1.0.4 runtime
dependencies are distributed beside it. Their complete notices are in
`Assets/Licenses/IFPSLibDependencies.txt`.

`Assets/IFPSLibAssets.psd1` records the source revision, assembly versions, and
SHA-256 values. In the checkout, `Installer.Inno.InProcess/Utilities/Update-IFPSLibAssets.ps1`
rebuilds that revision and checks the redistributed files without running an
installer or bytecode.
