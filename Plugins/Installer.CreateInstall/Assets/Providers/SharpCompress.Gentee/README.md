# SharpCompress Gentee PPMd provider

`SharpCompress.Gentee.dll` decodes the modified PPMd-I streams in Gentee GEA archives and CreateInstall installers. It uses SharpCompress's PPMd-I object model and exposes `SharpCompress.Compressors.PPMd.Gentee.GenteePpmdDecoder`.

The provider builds its adapted PPMd-I sources into a separate AnyCPU assembly. It does not depend on the unmodified [SharpCompress.dll](../../../../Installer.Toolkit/Assets/Assemblies/SharpCompress.dll) owned by Installer.Toolkit or register a codec with it. Standard H, H7Z, and I1 decoding is unaffected. The [CreateInstall archive reader](../../../Libraries/Installers/CreateInstallArchive.psm1) loads the provider when it first decodes a PPMd block.

## Decoder use

Create one `GenteePpmdDecoder(allocatorSize)` for a GEA archive, using the model memory from its header in bytes. Call `DecodeBlock(input, compressedSize, outputSize, modelOrder)` with the input positioned at the block's range-coded bytes and pass the exact compressed and expanded sizes. The method returns the expanded bytes and advances the caller-owned stream without closing or rewinding it. Dispose the decoder after the archive operation.

## Format differences

GEA modifies the binary-summary QTable, suffix frequency updates, escape-frequency classification, previous-success comparison, model restart behavior, and allocator glue interval. Order-1 records retain the statistical model and start an independent range stream.

Each range stream is bounded by the GEA record's declared compressed size. The decoder requires the exact expanded byte count, a PPMd end marker, and complete consumption of the compressed bytes. A malformed size cannot extend the read into the next record.

## Sources and license

- The PPMd-I sources are based on SharpCompress 0.39.0 at commit `6f3124b386d188baef9dbe15847532d804905650` (MIT).
- Gentee compatibility behavior is based on pyppmd-gentee 1.4.0 at commit `a6e4dbcf8b600664c4b8ff47ec090e42588f9f14` and was cross-checked against the CreateInstall 8.11.2 GEA reader (LGPL-2.1-or-later modifications).

CreateInstall ships the provider and its complete corresponding [source](Source/) together under `LGPL-2.1-or-later`. See the [license](LICENSE) and [third-party notices](../../THIRD-PARTY-NOTICES.md).

## Reproducible build

From this directory with the .NET 8 SDK or later:

```powershell
dotnet build .\Source\SharpCompress.Gentee.csproj -c Release
Copy-Item .\Source\bin\Release\net8.0\SharpCompress.Gentee.dll . -Force
```
