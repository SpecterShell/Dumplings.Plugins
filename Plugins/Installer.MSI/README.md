# Windows Installer

This owner provides database inspection, bounded reads, extraction, copy writers, the `installer.msi` capability, and the `msi` pipeline contribution (`Reader: Native | Managed` and reader limits in `Defaults.psd1`). See the [MSI workflow](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/families/msi-wix/workflow.md) for manifest evidence and validation.

## Inspect an installer

Load the owner using the [store's loading guide](../../README.md#loading). `Get-MsiManagedInstallerInfo` projects builder, ARP, architecture, location, and association evidence from a base database without DTF. It can also read Chromium tags and embedded InstallScript through bounded stream callbacks. It returns the native inspector's metadata shape and throws if the required snapshot is incomplete.

Pass `-Stream`, with optional `-Offset` and `-Length`, for a borrowed MSI member. The reader restores its position and leaves it open. `MaximumReadBytes` defaults to 8 MiB and is capped at 32 MiB. `MaximumBinaryBytes` defaults to 128 MiB per selected binary, with a separate 16 MiB cap for Chromium signature reads. Range-backed streams need a transport budget as well. Temporary selected members are removed after use.

`Get-MsiInstallerInfo` uses Windows Installer through DTF. It applies a supplied `-TransformPath` and then any transforms extracted from `-PatchPath` to the database being inspected. It does not service an installed product or apply patch file deltas. With `-Database`, the caller retains ownership of the supplied database. Neither inspection route verifies the installer hash or executes the installer. Use `Expand-Msp` to export embedded transforms as path strings when you need the files themselves alongside or separate from projected metadata.

## Read a database

`Get-MsiPartialInfo` reads selected properties and optional summary information from a borrowed, seekable stream. `Get-MsiPartialInspection` wraps the same read in the [partial evidence envelope](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/workflows/partial-reads.md). It lists requested, obtained, and unavailable groups. Check `Status` before using `Metadata`.

After loading the owner, read specific fields without projecting the whole database:

```powershell
$stream = [IO.File]::OpenRead((Get-Item -LiteralPath ./setup.msi).FullName)
try {
  $identity = Get-MsiPartialInfo -Stream $stream -IncludeSummaryInformation
  if ($identity.Status -eq 'Complete') { $identity.Metadata }
} finally { $stream.Dispose() }
```

`Metadata` contains the selected Property values. The optional `SummaryInformation` contains the template, its architecture when recognized, the revision number, the package code when identifiable, and the creating application. The ProductCode comes from the Property table.

`Get-MsiTableCatalog` reports persistent table names and columns in `Tables` without reading their rows. Like the property reader, it accepts `-Offset`, `-Length`, and `-MaximumReadBytes` and leaves the borrowed stream open.

`Get-MsiTableData` reads only the requested tables and their strings, sharing one pool per call. Each table has `Columns` and `Rows` in schema order. Cells are strings, integers, nulls or binary references. A reference's `StreamName` identifies a logical stream without loading its payload. A table declared in the catalog without a data stream is empty. A missing table fails the request. The result contains no table data if any requested table fails.

Use a table's `GetValue(row, columnName)` method for exact-name column projection. Binary references do not verify that a payload exists. The reader accepts binary markers 0 (null) and 1 (reference). Other markers return incomplete evidence without inventing a reference.

The row reader caps each table stream at 2 MiB, each table at 65,536 rows and each request at 1,048,576 cells. These limits apply in addition to the logical byte budget. Unknown storage types return incomplete evidence. Column widths, nulls, integer bias and binary stream naming follow the database format, cross-checked against [Wine's implementation](https://github.com/wine-mirror/wine/blob/master/dlls/msi/table.c). No Wine code is incorporated.

## Query one table

`Find-MsiTableRow` handles one-off filters, projection and ordering. Use `New-MsiTableQuery` to build a reusable plan. The pipeline commands take and return plans (without emitting rows directly). Each emits one new plan per input plan and leaves that input unchanged.

Build the plan in this order: filters, sort keys, projection, `.Skip()`, then `.Take()`. Omit any unneeded stage. Out-of-order calls throw. Each `Where-MsiRow` predicate must match. Omit `-Value` for `IsNull` and `IsNotNull`. `Sort-MsiRow -Column A,B` sets both keys in priority order. Use another `Sort-MsiRow -ThenBy` call for secondary keys in a different direction. `Where-MsiRow` and `Sort-MsiRow` are aliases for `Add-MsiRowFilter` and `Add-MsiRowSort`. The corresponding .NET methods are `Where`, `OrderBy`/`ThenBy`, and `Select`.

The plan accepts no PowerShell callbacks and retains no stream or decoded rows. `Read(stream)` uses offset 0, length through the source's end and an 8 MiB logical budget. Pass offset, length and budget positionally for a bounded member. `Read` leaves the source open and restores its position. Check `Status` before using `Tables`. The same bounded decoder as `Find-MsiTableRow` reads the full selected table before filtering or paging, so `Take` does not reduce bytes read. Joins, SQL parsing and `IQueryable` are unsupported.

## List and export root streams

`Get-MsiStreamCatalog -Stream $stream` lists exact names accepted by `Export-MsiStream` and their declared byte lengths. It includes addressable OLE property sets and ordinary streams such as embedded cabinets and Binary payloads. It omits table streams, nested storages and noncanonical names that the exporter cannot address. On success the `Streams` array is sorted by ordinal name. On an incomplete read it contains no entries.

The catalog reads allocation and directory metadata without reading payloads or their chains. It accepts the same member bounds and logical read budget as the table catalog. A catalog entry alone does not establish that the bytes can be exported or that they match a signature.

Use `Export-MsiStream` with the exact `-Name` from the catalog and a new `-DestinationPath`.

## Classifier snapshot

`Get-MsiStaticSnapshot` returns the detached classifier input under `Snapshot`. The native database reader and this managed reader use the same field projector. It includes Property, Directory, Component, Binary names, custom actions, five action sequence tables, launch conditions, registry and association tables, and InstallShield prerequisite tables. Optional absent tables produce empty arrays. A malformed selected table or missing summary produces an incomplete result with no snapshot.

The envelope identifies its `EvidenceScope` as `BaseDatabase` and reports `TransformsApplied: false`. `RequestedTables` records the analysis inputs. `ReadTables` records the selected tables obtained on a complete result. An incomplete result reports no read tables or snapshot. MSP and MST storage classes are rejected.

This projection preserves the native query's string values, including numeric strings and empty strings for null cells. It expands known Property substitutions in registry keys and values while retaining the authored text. `SummaryInfo` contains detached `Template`, `CreatingApp`, `Comments` and `WordCount` values. Use the typed row reader when that string projection would lose distinctions needed for database analysis. `MSIAnalysis.psm1` owns the shared classification rules, independent of the database reader.

For a compressed nested MSI, supply its decompressed member stream or use `Get-MsiZipPartialInfo` to read the properties of a named ZIP entry.

## Extract files

`Expand-MsiManagedInstaller` takes a literal `-Path` and a `-Destination` (alias `-DestinationPath`). `-Name` matches the target-relative path or leaf name and defaults to all files. The command uses long names from the authored target directory tree and returns absolute path strings in File sequence order. It does not resolve runtime directory properties, evaluate feature or component conditions, or run installation actions.

Keep external cabinets and loose source files beside the MSI in their authored source layout, with matching case on case-sensitive filesystems. The managed decoder supports stored and MSZIP cabinets, with up to 128 MiB per embedded cabinet. `MaximumExpandedBytes` defaults to 4 GiB across the selection. `MaximumDecodedBytes` defaults to 4 GiB per cabinet. Linked cabinets, LZX, Quantum, administrative images, MSTs, and MSPs are unsupported. There is no native fallback. A decode or input validation failure publishes no payloads; a filesystem failure during publication can still leave files already written.

## Edit an existing cell

The managed `Copy-MsiWith*` writers edit a new copy of an existing MSI database, independently of the native inspector. They leave the source unchanged, require a new `-DestinationPath`, and support `-WhatIf`. Treat every written copy as unsigned. The writers do not enforce foreign keys or `_Validation` rules during writes; use `Test-MsiDatabaseValidation` for bounded advisory validation. See [managed database internals](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/internals/msi-wix/cfb-database.md#limits-and-gaps) for allocation and transaction details.

`Copy-MsiWithIntegerCellEdit` and `Copy-MsiWithStringCellEdit` require the complete typed primary key and an exact non-key column name.

The row must already exist. String edits accept a nonempty string or explicit null when the column allows it. They validate the code page and column length. New encoded values and the pool/data streams are each capped at 2 MiB. Extended strings, atomic string-ID widening across all persistent tables, and bounded full-census reference recomputation for saturated (`0xFFFF`) or zero-ref string entries are supported.

## Validate `_Validation` rules and foreign keys

`Test-MsiDatabaseValidation` runs a bounded, read-only advisory check of persistent table rows against the database's `_Validation` table metadata. Pass `-Path` for a literal MSI file or `-Stream` (with optional `-Offset` and `-Length`) for a borrowed member. Optional `-Table` limits checks to named persistent tables while still loading referenced foreign-key target tables as needed.

The validator checks nullability (`Nullable = 'N'`), inclusive integer `MinValue`/`MaxValue` ranges, semicolon-delimited `Set` enumerations, and `KeyTable`/`KeyColumn` foreign-key references (including multi-table semicolon lists and `Version`-category companion-file fallback). It respects the 8 MiB default / 32 MiB maximum logical read budget, the 1,048,576 decoded-cell cap, and `-MaximumDiagnostics` (default 1,024). Databases without a `_Validation` table return `Status: Complete`, `HasValidationTable: false`, `IsValid: false`, and a `MissingValidationTable` warning. Malformed or over-budget databases return `Status: Incomplete` with no partial diagnostics.

## Edit a binary cell

`Copy-MsiWithBinaryCellEdit` replaces one existing non-key binary cell from `-PayloadPath`, or clears a nullable cell with `-Clear`. A payload may be empty and is limited to 128 MiB. The open file is streamed into the copy without creating a payload-sized managed array. The writer updates the row marker and its key-derived stream together. Ambiguous shared-stream edits and incomplete primary keys are rejected.

## Insert and delete scalar rows

`Copy-MsiWithInsertedRow` and `Copy-MsiWithDeletedRow` write a new MSI copy with one row added or removed from a declared persistent table. An insertion creates the data stream when a declared empty table has none. Supply exact column names and typed values. Inserts require the complete primary key and all nonnullable fields. Omitted nullable fields become NULL. Deletes require exactly the complete primary key and must match one row. Existing keys are never replaced.

Deleting the last row retains a zero-length table stream, which can receive a subsequent insertion. Unaffected string IDs remain stable.

`Copy-MsiWithInsertedBinaryRow` inserts scalar fields from `-Row` and one file-backed value from `-PayloadPath` into the binary `-Column`. Omit that column from the row dictionary. Include every primary-key field, using explicit null for a nullable key component. Payloads up to 128 MiB stream into the copy, including zero-byte files. Empty declared tables are supported. Duplicate keys, ambiguous shared payload names and occupied unclaimed streams fail without publication. To insert a null binary value, use the scalar-row command instead.

The row writer supports 1 through 32 columns, with at most one non-key binary column. Scalar edits preserve unchanged binary streams. Deleting a binary row removes its unshared payload. Row edits do not change schemas, create undeclared tables or edit system tables. String references widen when needed.

## Apply ordered table changes

`Copy-MsiWithTableChanges` plans all table and string-pool changes before publishing one new MSI copy. Changes run in input order. Each dictionary has an exact `Table` and `Operation`. Use `Values` for `Insert`, `Key` for `Delete`, and both for `Update` or `Rekey`. Keys contain the complete typed primary key. Updates accept only non-key columns. `Rekey` changes the supplied key fields and moves unshared key-derived binary streams with the row. An omitted field stays unchanged, while explicit null clears a nullable cell.

The transaction accepts up to 65,536 changes across 512 tables and 1,048,576 cells. It can edit scalar cells in a table with one non-key binary column but does not accept new payload bytes. Nullable key components must be supplied explicitly. Table, pool and data streams remain capped at 2 MiB each. Unsupported or invalid changes fail without creating a destination.

## Edit table schemas

`Copy-MsiWithSchemaChanges` supports `Create`, `Append`, `Alter` and `Drop`. `Create` supplies the full schema of an absent table. `Append` supplies new trailing columns. `Alter` supplies the complete resulting schema and maps old columns by name or explicit `SourceName`. `Drop` supplies no columns. A table may appear once per call. Optional `-Change` row edits run against the resulting schema and publish in the same transaction.

Column `StorageType` is `Int16`, `Int32`, `String` or `Binary`. Strings accept `Width` from 0 (unbounded) through 255 and optional `Localizable`. `Nullable` defaults to true. `PrimaryKey` and `Localizable` default to false. Use Boolean values for these flags. Created tables require a primary key and support one non-key binary column. Appended columns must be nullable and non-key. Existing rows receive NULL in appended columns. New binary payload bytes use a separate binary-row operation.

`Alter` supports column renaming, removal, reordering, integer-width changes, and revised string widths, nullability or key membership. Existing values must satisfy the new schema and keys must remain unique. New unmatched fields receive NULL. Text/integer/binary coercion is unsupported. The command shares the row writer's bounds and refuses system tables, contradictory declarations and row edits targeting dropped tables.

## Create or compact a database

`New-MsiDatabase -DestinationPath <new> -CodePage <page>` creates a minimal database without a template. Optional `-SchemaChange` and `-Change` author its tables and rows. `-SectorSize` accepts 512 or 4096. It invents no product identity, summary or install actions. A readable database is not necessarily an installable package.

`Copy-MsiWithCompaction -Path <source> -DestinationPath <new>` repacks live streams and nested storages with their directory metadata. It streams payloads through a bounded buffer and removes unreachable allocation bytes from the copy. It does not erase the source or discard bytes within a live stream. Both paths include metadata in the 1 GiB output limit.

## Convert code pages

`Copy-MsiWithCodePage -Path <source> -DestinationPath <new> -CodePage <page>` losslessly transcodes the database string pool while retaining IDs and reference widths. Page `0` means ASCII-only neutral output. Unmappable text, invalid input or oversized output fails without publication.

SummaryInformation has a separate code page. Its bytes stay unchanged unless `-IncludeSummaryInformation` is supplied. That switch requires an existing summary and converts supported text properties and the page together. Opaque encoding-dependent properties and read-only summaries fail explicitly.

## Inspect transforms and patches

`Get-MsiTransformData` takes a borrowed MST stream. Pass the `Tables` from `Get-MsiTableCatalog` on the intended base database as `-BaseSchema`. For an MSP, pass the literal direct substorage name with `-StorageName`. The result distinguishes deletes, masked updates and full-row records. `SchemaChanges` records supported table creation, removal, and nullable non-key column additions. Data records use the resulting column layout. Binary cells retain detached stream references without reading the payload. A presence mask separates explicit nulls from omitted columns. A full row does not prove whether the target already has that primary key.

`Get-MsiPatchMetadata` reads an MSP's summary and its ordered embedded-transform summaries without decoding file deltas. `Get-MsiPatchCatalog` remains the lower-cost structural inventory. Each reader restores the borrowed source position and reports bounded read costs. Unsupported records or schemas return incomplete evidence without partial rows.

`Get-MsiPatchTableData -Stream $stream -Table MsiPatchMetadata,MsiPatchSequence` reads typed rows from the MSP's root tables with the same table, cell and byte limits as the base database reader. It preserves nullable key fields and distinguishes a declared empty table from a missing table. It does not open embedded transforms, determine patch order or establish applicability. Older patches without these tables return incomplete evidence. The ordinary `Get-MsiTableData` command continues to reject patch roots.

`Get-MsiTransformApplicability -Transform $transform -BaseDatabase $base` evaluates supported authored summary conditions against `Get-MsiPartialInfo` evidence from the unmodified base. Its result distinguishes `Applicable`, `Inapplicable` and `Indeterminate`, with the condition evidence retained. Supported checks cover product code, upgrade code, language and version comparison flags. Unknown flags and platform validation remain indeterminate. `Applicable` covers these MST summary conditions only. MSP target screening cannot prove patch sequencing or servicing. No transform is applied and no effective installer identity is produced.

## Apply a transform

`Copy-MsiWithTransform` applies one supported MST in a new MSI copy. It reads the base through the writer's open handle, proves supported authored summary conditions, then preflights the complete transaction before publication. Transform validation, schema/row decoding and selected payload reads share one bounded container context.

The standalone MST must be no larger than 32 MiB, use the base code page, and contain an explicit supported error mask. Missing or unsupported applicability conditions fail. The [supported conflict flags](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/internals/msi-wix/cfb-database.md#limits-and-gaps) govern when a conflicting row or table operation can be skipped. Other bits fail before publication.

For suppressed creation, authored column names, storage layouts and key membership must match a prefix of the existing table. String width, nullability and localization may differ. Target-only trailing columns must be nullable and non-key. Incoming rows use the authored layout, while the target retains its full schema and existing values. Applied values must satisfy the retained target's width and nullability. Native MSI can store over-width text that later fails package validation, but this writer rejects it without truncation or publication. Separate row-conflict flags skip conflicting rows before value validation. `SchemaChanges[].Suppressed` identifies retained authored DDL that the writer does not apply. Missing authored columns and other incompatible definitions remain unsupported.

The supported schema edits are table creation or deletion and nullable non-key column additions. New tables can contain one non-key binary column. Catalog, table, string-pool and payload changes publish together. Unclaimed payloads or missing referenced streams fail before publication.

Nullable key parts retain empty payload-name segments, such as `Blob..1`. Dotted composite keys can share a physical stream. Scalar-only edits preserve it, while ambiguous partial deletion or replacement is unsupported. Removing every selected owner can remove the stream once.

Existing column changes, nonnullable or key-column additions, multiple binary columns, opaque streams and nested transform storages remain unsupported. String references widen atomically when needed. Existing-column changes cannot be represented by Windows Installer transforms.

For a direct MST storage inside an MSP, pass the MSP as `-TransformPath` and give the literal `-StorageName`, including any authored `#` prefix. The MSP may be up to 1 GiB. Selected transform reads still have a 32 MiB logical budget. No storage is selected by default. This does not apply companion transforms, choose a patch sequence, process file deltas, or service a product.

## Edit summary properties

`Copy-MsiWithSummaryProperties` edits SummaryInformation in a new copy. Supply `-CodePage` to create a missing summary stream. On an existing stream it must match the authored code page. `-Property` accepts case-insensitive DTF-style names. Use strings for `Title`, `Subject`, `Author`, `Keywords`, `Comments`, `Template`, `LastSavedBy`, `RevisionNumber` and `CreatingApp`. Use 32-bit integers for `PageCount`, `WordCount` and `Security`, and UTC `DateTime` or `DateTimeOffset` values for `LastPrintTime`, `CreateTime` and `LastSaveTime`. An explicit null removes a property. Omitted properties retain their raw bytes.

Source and output summaries are limited to 64 KiB. New text must round-trip through the selected code page. Neutral code page `0` allows only ASCII for new text. This command does not convert code pages or edit thumbnails and transform-only properties. Use `Copy-MsiWithCodePage` for supported transcoding. An existing `Security` value of 4 blocks editing. The operation does not update table values.

## Apply an ordered transform chain

`Copy-MsiWithTransformChain` accepts one to 32 dictionaries containing `Path` and optional `StorageName`. Each step uses the preceding result for schema and applicability checks. Standalone MSTs and explicitly selected direct MST storages in MSPs can be mixed.

Supply the dictionaries in order via `-Transform`. The chain reuses the single-transform writer and its limits. Each step writes a copy, with at most two additional MSI files staged at once. A failure removes staged copies without publishing the destination.

## Create and delete root streams

`Copy-MsiWithCreatedStream` adds one ordinary root stream from a payload file up to 128 MiB, including an empty file. `Copy-MsiWithDeletedStream` removes an existing ordinary root stream. `Copy-MsiWithStreamReplacement` requires an existing stream and a nonempty replacement.

Names must fit MSI's stream encoding and the 31-unit CFB directory name limit. Table and property-set streams are outside this API. Creating or removing a payload does not update table references. Nested storage records and contents are preserved. Removed bytes are not securely erased and the file is not compacted.

## Generate or view a transform

`New-MsiTransform -BasePath <old> -UpdatedPath <new> -DestinationPath <mst>` generates supported schema, scalar and binary changes without native APIs. Inputs must use the same code page. Unchanged data returns `HasChanges: false` without a file. SummaryInformation differences are excluded by the MST format. Changed opaque streams or nested storages fail (they are never silently omitted). Output is capped at 32 MiB.

Generated summaries validate product, language, version and an authored upgrade code when present. Native comparisons include wide rows, nullable keys, extended strings and a 66,000-string pool. MST tables start with two-byte string references and use a `0x0003` framing record to switch subsequent references to three bytes. The reader handles native markers that appear midway through a table.

`Get-MsiTransformView -Path <base> -TransformPath <mst-or-msp> [-StorageName <name>]` returns detached `_TransformView`-shaped rows. It does not apply the transform or keep cumulative native view state. Repeated field operations fail without silent merging. Low-level native `ApplyTransform` does not prove applicability, so native comparisons check `IsTransformValid` separately.

## Sequence patches

`Get-MsiPatchSequence -Path <base> -PatchPath <msp[]>` returns one metadata-derived order for up to 127 small updates and supported same-product minor upgrades. It advances summary identity between minor upgrades and assigns each small update to the highest compatible version. It pairs normal and declared `#` companions, interprets small-update family sequences and supersedence, and preserves legacy order and obsolescence rules. Equal or unrelated sequences use stable input order, which can differ from another valid native ordering.

`Status: Indeterminate` has no usable `OrderedPaths`. This covers major upgrades, minor-upgrade supersedence affecting another supplied patch, language changes, ambiguous alternatives, absent companions, cycles and conflicting neutral/target-specific family rows whose native behavior is unresolved. Native patch metadata treats a depth-only version flag as no version relationship. The standalone writer retains DTF's stricter equality policy for that case. Native sequencing may include an older target version when authored conditions permit it. Complete sequence results do not validate file deltas, authorize installation or downgrade, apply companions or account for installed patches. See [transform internals](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/internals/msi-wix/transforms-and-patches.md).

## Grow a compound file

Metadata sectors count toward the writer's 1 GiB output limit. Untouched stream contents, including nested and signature streams, retain their bytes. Retained signatures do not make an edited MSI signed. See [compound file allocation](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/internals/msi-wix/cfb-database.md#limits-and-gaps) for FAT, DIFAT, and directory growth.

## License

See [LICENSE](LICENSE), [NOTICE](NOTICE), and the [MSI third-party notices](THIRD-PARTY-NOTICES.md) for file-specific terms. Standard exports carry the [WiX 3.14.1 source archive](../Installer.Toolkit/Source/ThirdParty/README.md) with the Toolkit dependency.
