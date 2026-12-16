# Network.InstallerTracking

## Versionless installer tracking

Use [Task.Commands](../Task.Commands/README.md) to prepare and complete a tracked task update. Its decision engine here, `Get-PackageTaskInstallerUpdate -Task ... -Options ...`, produces a candidate state, artifact evidence, and action flags. It does not publish the release. The initializer requires `powershell-yaml` 0.4.12, and the built-in probe and downloader use the Windows transport from [WinGet.Download](../WinGet.Download/README.md).

An HTTP validator match can reuse previously accepted SHA256 and version evidence without a local file. It does not verify today's bytes. On download, the tracker records SHA256 from complete bytes and learns HTTP validators from the download response (ignoring the probe). When upstream metadata already provides a non-secret change token (such as a release API SHA-256 digest or build ID), set `Validator = 'Value'` with `ValidatorValue = '<token>'` to skip HTTP probes and react whenever the token changes (using ordinal string comparison). Values are persisted verbatim in state and must be non-secret. If a new `ValidatorValue` arrives while downloaded bytes match the previous SHA256 (for example during CDN propagation lag or validator migration), the unconfirmed token is not cached until installer bytes actually update; first-observation tasks have no prior byte baseline to compare against. Unchanged bytes with an unchanged `ReadVersion` reuse the prior version unless `-Force` is set. Vendor checksum headers remain opaque validators, and custom callback hashes are ignored. [WinGet.Update](../WinGet.Update/README.md) owns manifest hash comparison and only reuses cached file hashes when the file identity still matches. That identity is a cache invalidation stamp based on path, size, and timestamps (it is not a content hash).

The tracker cleans up its own failed or unused downloads. A custom callback's separate path is borrowed unless it returns `OwnsFile = $true`. Completion adopts retained files into the task's URL-keyed installer cache. See the [versionless source workflow](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/author-dumplings-task/references/sources/versionless.md) for options, callback contracts, and state migration.

## Authenticode evidence

`Get-InstallerSignatureObservation` uses Windows Authenticode on an existing file without executing, changing, or removing it. It reports the signer selected by the host API, which may prefer the catalog signature, plus verification status. Extraction failures stay unknown and are distinct from unsigned files. The certificate SHA256 identifies the signer certificate without hashing the installer itself.

Task integration observes complete local files without downloading solely for signatures. The updater can record a downloaded container and its selected nested installer separately. Signer changes only warn, and inconclusive observations preserve the last comparable baseline. History belongs to task data for v2 tasks or the release state log for v1 tasks; it never goes into the manifest. [Task.Package](../Task.Package/README.md) owns the task cache lifecycle.

## Detached checksum and cryptographic signature verification

InstallerVerification.psm1 validates acquired installer files against upstream checksum artifacts (.sha256, .sha384, .sha512, SHA256SUMS, sha256: API digests, SRI sha256-/sha512-, and explicit Base64 digests such as Electron-Builder latest.yml) and detached cryptographic signatures:

- **OpenPGP v4** (.asc/.sig/.gpg and clearsigned SHA256SUMS.asc) via isolated gpg against committed keyrings and pinned PrimaryFingerprints/SigningKeyFingerprints, checking signature/subkey/primary key expirations and known revocations.
- **Minisign / Tauri** (.minisig and Tauri base64-wrapped public-key + signature documents) via pinned MIT BouncyCastle.Cryptography 2.7.0 (ED prehashed BLAKE2b-512 default; legacy Ed opt-in via AllowLegacyEd).
- **Keyed PEM PublicKey** (Cosign --key ECDSA P-256/P-384/P-521 with named-curve OID validation, RSA-PSS, and RSA-PKCS1) via explicit named profiles in native .NET BCL.

Pin trust roots statically in task Config.yaml under InstallerVerification.TrustRoots (or task-local key files validated with full component-walking containment) and register per-installer obligations lazily via Register-DumplingsInstallerVerification. Static Enforce policy and required stages cannot be downgraded at runtime; verification runs before adopting candidate state, persisting State.yaml/Log_*.yaml, sending release notifications, running ReadVersion, or submitting manifests.
Licensed under [Apache-2.0](LICENSE). See [NOTICE](NOTICE).
