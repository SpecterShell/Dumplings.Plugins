# Data.ProtocolBuffers

`ConvertFrom-ProtoBuf` reads one Protocol Buffers message from `-Path`, `-Content` (bytes), or `-RawContentStream`. A supplied stream must be readable and seekable. The decoder consumes it from the current position to EOF and leaves it open.

The result is an ordered dictionary keyed by field number as text. Repeated fields preserve source order. Varint, fixed64, and fixed32 fields default to signed integers. Use `-VarintType`, `-Fixed64Type`, and `-Fixed32Type` to select a different representation.

Length-delimited values are interpreted as strict UTF-8 first, then as a nested message, then as byte data. This heuristic cannot reconstruct schema types such as packed arrays or distinguish every string from a submessage. Invalid lengths and unsupported wire types fail. Bound untrusted input before passing it in because the decoder has no caller-configurable message limit.

```powershell
$Fields = ConvertFrom-ProtoBuf -Path $MessagePath -VarintType UInt64
```

Licensed under [Apache-2.0](LICENSE). See [NOTICE](NOTICE).
