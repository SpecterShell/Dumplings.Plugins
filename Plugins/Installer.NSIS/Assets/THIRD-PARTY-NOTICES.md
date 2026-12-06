# NSIS Redistribution Notices

These notices accompany the standalone family export. See its README and
source headers for the parser's own license.

The shared `InstallerDiagnostics.psm1` is available under Apache-2.0 or MIT.
Both license texts are under `Assets/Licenses` in the export.

The following shared compression assemblies are included under
`Assets/Assemblies`.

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

## NSIS raw BZip2 decoder

Source: <https://github.com/adamhathcock/sharpcompress>

`Source/Managed/NSIS/NsisBZip2Stream.cs` adapts SharpCompress's Apache Ant-derived
BZip2 decoder under Apache-2.0. It uses the raw framing of NSIS
`Source/bzip2`; it does not accept or synthesize standard BZip2 headers or CRC fields.

Copyright 2001,2004-2005 The Apache Software Foundation

Retain the attribution in the source header and the complete Apache-2.0
license text (`Assets/Licenses/Apache-2.0.txt` in the NSIS export).
