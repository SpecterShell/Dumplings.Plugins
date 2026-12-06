# Data.Conversion

`Copy-Object` copies dictionaries, records, and arrays without serializing away dates, nulls, or empty arrays. It throws on a cycle or when nesting exceeds `-Depth` (100 by default). Other values, including scriptblocks and disposable resources, are returned as-is. Copying a record does not make its resources safe to share across runspaces.

`Test-ObjectValueEqual` compares dictionary keys and string values case-sensitively. Dictionary order does not matter, sequence order does, and a missing key differs from a key with a null value.

The [time conversion helpers](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/use-dumplings-functions/references/content-data.md#time-conversion) return UTC `DateTime` values. `ConvertFrom-PropertyList` reads already parsed XML nodes and does not decode binary plists.

Import `Data.Conversion.psm1` directly when working outside Dumplings. It has no plugin dependencies or instance settings. The [owner tests](Tests/Conversion.Tests.ps1) cover direct import and data fidelity.

Licensed under the [Apache License 2.0](LICENSE).
