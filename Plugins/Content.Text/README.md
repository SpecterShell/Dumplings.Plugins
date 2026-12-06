# Content.Text

## Bounded text reads

`Read-BoundedTextStream` requires a readable, seekable stream and an explicit `-MaximumBytes` limit. It reads from the current position to EOF, returns one string, and restores the original position even on failure. The caller retains the open stream. The read is bounded but the decoded string is materialized.

Both readers detect BOMs and try strict UTF-8 on ordinary BOM-less input before using `-FallbackEncoding`, which defaults to .NET's default encoding. The stream reader can infer BOM-less UTF-16 with `-DetectBomlessUnicode`. Malformed inferred UTF-16 fails unless `-AllowUnicodeFallback` is set. `Read-BoundedTextFile` enables inference, owns its file stream, and defaults to 16 MiB. Neither reader accepts input larger than `Int32.MaxValue` bytes as one document.

```powershell
$Changelog = Read-BoundedTextFile -Path $ChangelogPath -MaximumBytes 1MB -FallbackEncoding 'windows-1252'
```

The [text helpers guide](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/use-dumplings-functions/references/content-data.md) covers line splitting, Base64, URI text, and list formatting. Despite its name, `ConvertFrom-Base64 -AsByteStream` emits raw bytes (it does not return a .NET stream).

Licensed under [Apache-2.0](LICENSE). See [NOTICE](NOTICE).
