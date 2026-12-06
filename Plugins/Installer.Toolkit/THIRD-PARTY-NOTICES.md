# Installer Toolkit third-party notices

These notices cover the files shipped under this owner. See [LICENSE](LICENSE) and [the MIT text](Assets/Licenses/MIT.txt) for the Toolkit's own files. `InstallerDiagnostics.psm1` is available under Apache-2.0 or MIT. The MIT option applies to that module only.

## WiX Toolset DTF 3.14.1

`Assets/Assemblies/Microsoft.Deployment.Compression.dll` and `Assets/Assemblies/Microsoft.Deployment.Compression.Cab.dll` are the WiX Toolset 3.14.1 DTF binaries (file version 3.14.1.8722). Toolkit exports include the [MS-RL text and attribution](Assets/Licenses/WiX-DTF-MS-RL.txt) and the [pinned WiX source ZIP](Source/ThirdParty/WiX-3.14.1-source.zip). The same source ZIP covers the two DTF Windows Installer binaries in `Installer.MSI`. See the [source record](Source/ThirdParty/README.md) for the revision and SHA-256.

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

Also retain the [source header notices](Assets/Licenses/SharpCompress-Source-Notices.txt), [UnRAR terms](Assets/Licenses/SharpCompress-UnRAR.txt), [Microsoft Public License](Assets/Licenses/Microsoft-Public-License.txt), [.NET Foundation MIT text](Assets/Licenses/DotNetFoundation-MIT.txt), and [Apache-2.0 text](LICENSE). The source notices include the ADC, Ant BZip2, Six Labors, DotNetZip, JCraft, zlib, Deflate64 and Junrar attributions.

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

The [upstream Zstandard BSD-3-Clause text](Assets/Licenses/Zstandard-BSD-3-Clause.txt) accompanies the port.
