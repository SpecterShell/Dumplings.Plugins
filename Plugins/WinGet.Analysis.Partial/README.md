# WinGet.Analysis.Partial

On PowerShell 7.4 or later, select this command owner through the [plugin store](../../README.md#loading). It has no preset runtime factory. The opt-in consumer uses a supplied installer-family registry and bounded stream factory. It does not enable a family or download a complete installer. MSI/WiX projection contains base ProductCode and UpgradeCode. MSIX/AppX projection contains the outer signature-part hash. Final ARP identity, applied transforms and whole-file verification require separate evidence.

Create the command-map service after selecting the families and a transport budget. The HTTP example also needs [WinGet.Download](../WinGet.Download/README.md), which is not a dependency of this owner.

```powershell
$partial = New-WinGetPartialInstallerService -Registry $registry -OpenStream { param($Uri) New-WinGetHttpRangeStream -Uri $Uri -MaxBytes 8MB -MaxRequests 64 -TimeoutSec 30 }
$evidence = & $partial.InspectPartial -Installer $installer
```

The service owns each stream returned by the factory. An optional Path uses an already acquired local file instead and leaves it in place. Direct identity fields are projected only if the reported range covers that entire file and the same open stream matches `InstallerSha256`. Remote reads and subranges keep their evidence but produce no update fields. Source failures do not trigger complete downloads. The service envelope keeps `WholeFileVerified` false even when its direct-field hash gate qualifies a local projection; this is not a full inspection or signature-trust result. Reports retain the family evidence, non-leaking source and member identities, and response-byte/range counters without storing the source URL.

## Verified artifact binding

Use `Resolve-WinGetPartialArtifactBinding` (or `$partial.BindArtifact`) to bind a prior remote partial observation to a complete local file acquired later:

```powershell
$binding = & $partial.BindArtifact -Observation $evidence -Installer $installer -Path $acquiredPath -ExpectedSha256 $verifiedSha256 -PreviousBinding $priorAttempt
```

HTTP partial observations stay evidence-only (`WholeFileVerified = $false`) until bound to a complete acquired file whose computed whole-file SHA-256 matches the submitted artifact. Declared hashes and HTTP validators (`ETag`, `Last-Modified`) never authenticate unread bytes. Binding preserves `SourceIdentity`, `MemberIdentity`, `Transport` counters, and prior retry failure lineage across acquisition retries, and rejects hash mismatches, incomplete ranges, incomplete transfer evidence, source/member identity mismatches, or local re-verification drift. Wrapper observations remain `EvidenceOnly = $true` with empty `Metadata` and `AvailableFields` even after whole-file binding; nested wrapper MSI codes never promote to outer wrapper identity.

## Selected MSI in a wrapper

Supply `-Family` to opt in for an `exe` entry (or a `burn` entry for Burn). The registry must contain that family. Pass the aggregate MSI reader explicitly in `Options.ReadMsi`. The example uses [Installer.MSI](../Installer.MSI/README.md), which must also be loaded. The reader borrows a bounded member stream for the call and returns detached base-database evidence.

```powershell
$options = @{
  ContainerId = 'WixAttachedContainer'
  PayloadId = 'core_AllUsers'
  MaximumSpoolBytes = 2256896
  ReadMsi = {
    param($Stream, $Offset, $Length, $MaximumReadBytes)
    Get-MsiPartialInspection -Stream $Stream -Offset $Offset -Length $Length -MaximumReadBytes $MaximumReadBytes
  }
}
$evidence = Read-WinGetPartialInstallerMetadata -Installer $installer -Registry $registry -Family burn -Path $path -Options $options
```

Burn supports an exact authored payload and attached container with stored or MSZIP CAB members. InstallShield supports the type-4 overlay with an MSI selected by root `Setup.ini`. Both require an explicit MSI spool limit. Advanced Installer supports a directly stored embedded MSI with its optional prefix XOR. Supply `Options.Architecture` when its configuration selects by architecture. No route fetches detached or external media.

The result retains member selection, logical read counts and the grouped MSI result under `Evidence`. The inner code values never become wrapper update fields, even when the source is local and passes a whole-file hash check. `New-WinGetPartialInstallerService` accepts the same explicit family and options.

## Manifest updates

Pass the service explicitly through [WinGet.Update](../WinGet.Update/README.md)'s `-Services` map. Acquisition and analysis are separate choices.

```powershell
$observations = [Collections.Generic.List[object]]::new()
$updated = Update-WinGetManifest -Manifest $manifest -PackageVersion $version -InstallerEntries $installers -InstallerAnalysisMode Partial -InstallerAcquisitionPolicy CachedOnly -Services @{ 'WinGet.Update.Partial' = $partial } -InstallerAnalysisEvidence $observations
```

Without a complete hash-checked artifact, remote observations stay in the evidence list and do not change identity fields. A declared SHA-256 or a server ETag does not authenticate unread bytes. With a checked artifact, the updater can refresh existing native MSI ProductCode references, an unambiguous MSI-owned entry's UpgradeCode and matching ProductCode, or an existing MSIX signature-part hash. It preserves custom ARP identities, display metadata, scope and installation behavior. Manifest transforms remain unqualified. It does not add fields or claim a full family match.

`Full` acquisition still obtains complete bytes for whole-file hash and signer handling. `CachedOnly` forbids a complete download, but the explicitly supplied factory can perform bounded range reads. `SkipInstallerAnalysis` suppresses both partial and full analysis. Partial mode does not fall back to ambient header requests or a full parser. An explicitly bound header service retains its own transport policy.

Use [bounded-read guidance](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/workflows/partial-reads.md) for budgets and interpretation. The registry is borrowed and must outlive the returned service.

## License

[Apache-2.0](LICENSE). See [NOTICE](NOTICE).
