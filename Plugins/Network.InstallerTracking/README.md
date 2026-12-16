# Network.InstallerTracking

## Versionless installer tracking

Use [Task.Commands](../Task.Commands/README.md) to prepare and complete a tracked task update. Its decision engine here, `Get-PackageTaskInstallerUpdate -Task ... -Options ...`, produces a candidate state, artifact evidence, and action flags. It does not publish the release. The initializer requires `powershell-yaml` 0.4.12, and the built-in probe and downloader use the Windows transport from [WinGet.Download](../WinGet.Download/README.md).

An HTTP validator match can reuse previously accepted SHA256 and version evidence without a local file. It does not verify today's bytes. On download, the tracker records SHA256 from complete bytes and learns HTTP validators from the download response (ignoring the probe). When upstream metadata already provides a non-secret change token (such as a release API SHA-256 digest or build ID), set `Validator = 'Value'` with `ValidatorValue = '<token>'` to skip HTTP probes and react whenever the token changes (using ordinal string comparison). Values are persisted verbatim in state and must be non-secret. If a new `ValidatorValue` arrives while downloaded bytes match the previous SHA256 (for example during CDN propagation lag or validator migration), the unconfirmed token is not cached until installer bytes actually update; first-observation tasks have no prior byte baseline to compare against. Unchanged bytes with an unchanged `ReadVersion` reuse the prior version unless `-Force` is set. Vendor checksum headers remain opaque validators, and custom callback hashes are ignored. [WinGet.Update](../WinGet.Update/README.md) owns manifest hash comparison and only reuses cached file hashes when the file identity still matches. That identity is a cache invalidation stamp based on path, size, and timestamps (it is not a content hash).

The tracker cleans up its own failed or unused downloads. A custom callback's separate path is borrowed unless it returns `OwnsFile = $true`. Completion adopts retained files into the task's URL-keyed installer cache. See the [versionless source workflow](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/author-dumplings-task/references/sources/versionless.md) for options, callback contracts, and state migration.

## Authenticode evidence

`Get-InstallerSignatureObservation` uses Windows Authenticode on an existing file without executing, changing, or removing it. It reports the signer selected by the host API, which may prefer the catalog signature, plus verification status. Extraction failures stay unknown and are distinct from unsigned files. The certificate SHA256 identifies the signer certificate without hashing the installer itself.

Task integration observes complete local files without downloading solely for signatures. The updater can record a downloaded container and its selected nested installer separately. Signer changes only warn, and inconclusive observations preserve the last comparable baseline. History belongs to task data for v2 tasks or the release state log for v1 tasks; it never goes into the manifest. [Task.Package](../Task.Package/README.md) owns the task cache lifecycle.

Licensed under [Apache-2.0](LICENSE). See [NOTICE](NOTICE).
