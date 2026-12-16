# WinGet.Repository.ReadChain

Publish a `winget.repository.read` service over an ordered list of borrowed readers. Use PowerShell 7.6 or later and select a configured instance through the [plugin store](../../README.md#loading).

```yaml
- id: local-first
  name: WinGet.Repository.ReadChain
  bind:
    sources:
    - local-drafts
    - upstream
```

The referenced instances must already provide `winget.repository.read` in the same service group. `GetVersions` combines their version names, deduplicates them, and sorts with WinGet ordering. `ReadManifests` selects the first complete set for the exact version and retains its provenance. The chain does not own its readers or select a publication destination.

`FallbackOn` in [Defaults.psd1](Defaults.psd1) permits `PackageNotFound`, `VersionNotFound`, and `MissingLocalRoot`. Only configured typed absence permits fallback. API, authorization, malformed-document, and other errors stop the operation. `ListingMode` defaults to `Union` (queries all sources and merges versions); set `ListingMode: FirstFound` to stop at the first source that finds the package without querying later sources.

```powershell
$Listing = $Reader.GetVersions($PackageIdentifier)
if ($Listing.Status -cne 'Found') { throw 'No package versions were found.' }
$Baseline = $Reader.ReadManifests($PackageIdentifier, $Listing.Versions[-1], $Listing.Snapshot)
```

A listing snapshot retains source order, membership, and each reader's revision evidence. A pinned read does not substitute another source after a failure or discover a source that became available later. Local files can still change between listing and reading. Every `GetVersions` and `ReadManifests` result also includes a scalar-only `Trace` array (`Index`, `Kind`, `Source`, `Status`, `Revision`) constructed without extra network calls; format it for diagnostics with `Format-WinGetRepositoryReadTrace` from [WinGet.Repository](../WinGet.Repository/README.md). Direct Core hosts use `New-WinGetRepositoryReadChainDefinition`.

## License

[Apache-2.0](LICENSE).
