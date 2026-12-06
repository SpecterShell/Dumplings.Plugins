# Installer Toolkit

The toolkit owns shared binary, PE, cabinet, archive, and installer registry commands. Family owners supply format interpretation. See [store loading](../../README.md#loading) for the toolkit's command modules.

## Registry dispatch

`Installer.Toolkit` provides the Cordis `installer.pipeline` capability (`EnabledFamilies`, `DisabledFamilies`, and `DisabledTiers` in `Defaults.psd1`, validated by `Config.schema.json`). Enabled parser plugins register themselves via `$Context.Effect(...)` using `New-InstallerPipelinePluginDefinition`.

Optional families require explicit selection. `Enable-InstallerParserPreset -Catalog` uses trusted runtime definitions supplied by the caller and never scans a checkout for undeclared parsers. Use `Disable-InstallerParserPreset` to dispose the runtime it owns. `Import-InstallerFamilyPlugin` instead loads one exact native manifest without changing the enabled registry. See the [native family guide](Libraries/NativeFamily/README.md).

`Invoke-InstallerFamilyOperation` wraps native results with applicability, candidate, and diagnostic evidence. `Detect` probes recognition, while `Inspect` reads metadata. `Expand` is available only for families that declare it and leaves their native output type under `Result`. Use an explicit `-Family` for `InspectPartial`. That operation skips the full-file probe, leaves applicability indeterminate, and does not acquire missing bytes or fall back to another parser.

## Read partial metadata

Use `Get-PEPartialInfo` for PE headers and selected resources. It reads `Layout`, `VersionStrings` and `ExecutionLevel` by default. Request `-Field Layout` to skip the resource directory. `ResourceCatalog` lists resources without reading their payloads. PE version strings can come from the outer launcher and differ from the installed application.

Use `Get-CabinetPartialInfo` to list entries in a single cabinet. It does not decompress payloads or use the Windows cabinet fallback. Linked cabinets and continued files return `Unsupported`. An entry's `FolderOffset` points into the decompressed folder (separate from any offset in the source file).

```powershell
$pe = Get-PEPartialInfo -Path $ExecutablePath -Field Layout,VersionStrings -MaximumReadBytes 1MB
```

Both commands accept a path or a readable, seekable stream. Use `-Offset` and `-Length` for a known member inside a larger source. The offset is absolute and the length defaults to the source remainder. The commands restore a supplied stream's position and leave it open.

`-MaximumReadBytes` defaults to 1 MiB for these Toolkit readers. `BytesRead` counts logical reads, including cached rereads. For remote sources, set independent [HTTP request, byte and time limits](../WinGet.Download/README.md).

Check `Status` before using `Metadata`. `Complete` applies only to the selected fields, and optional values may still be absent. `Incomplete` leaves `Metadata` null and gives a `Reason` and `Diagnostic`. For example, exceeding a parser cap reports `LimitExceeded`. These results always report `EvidenceOnly = $true` and `WholeFileVerified = $false`. Neither reader downloads a fallback or verifies the installer's hash or signature.

`PE.VersionString.TerminatedLengthMismatch` in `Notices` marks a recovered, locally terminated text value whose declared length overruns its record. It does not indicate reads into adjacent records or repair of binary values. See [bounded installer reads](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/workflows/partial-reads.md) for interpreting provisional results.

## Cabinet and archive ownership

Full cabinet extraction uses the managed decoder for supported single-cabinet folders. Linked cabinet sets and codecs outside that route need the Windows DTF backend. Malformed supported cabinets do not fall back. `Get-CabinetPartialInfo` uses neither DTF nor decompression. `Open-CabinetMemberStream` returns a read-only spool stream that deletes its temporary file on disposal. The caller must dispose the returned stream and still owns the original source.

`Get-InstallerArchive` returns a disposable archive. When opened from a supplied stream, it leaves that stream open. Close a context from `Open-InstallerArchiveRange` with `Close-InstallerArchiveRange`, which owns the archive and both streams. `Export-InstallerArchiveSelection` returns a result containing written `Files`. `Expand-TempArchive` instead returns a destination path string that the caller owns. See the [file and archive helper reference](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/use-dumplings-functions/references/files.md).

## WiX DTF source

Toolkit exports include the [WiX 3.14.1 source ZIP](Source/ThirdParty/WiX-3.14.1-source.zip) for the bundled DTF cabinet DLLs and the DTF Windows Installer DLLs in `Installer.MSI`. See the [source record](Source/ThirdParty/README.md) and [third-party notices](THIRD-PARTY-NOTICES.md).
