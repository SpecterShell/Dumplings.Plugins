# Package tasks

## Task providers

Select `Task.Package` to register the `PackageTask` factory in a Core worker. It creates a fresh context with independent state, logs, and installer ownership. A task declares `Type: PackageTask` in `Config.yaml` and receives the context through `param($Context)`. [Task.Base](../Task.Base/README.md) provides shared fields and [Task.Commands](../Task.Commands/README.md) owns comparison, state, and effects. Use [Task.Simple](../Task.Simple/README.md) for scripts that do not need package state.

Submission requires `EnableSubmit`, a configured WinGet identifier, and bound [publication targets](../WinGet.Publication/README.md) on `publish` (an explicit empty array disables publication).

## Numbered snapshots and deferred metadata

Package tasks use immutable `Log_<number>.yaml` snapshots, a comparison checkpoint in `State.yaml`, and mutable work in `Data.yaml`, including deferred metadata, publication receipts, pending publication plans, and late signer observations. `WriteCheckpoint: false` skips the comparison checkpoint without disabling enabled snapshot and data writes.

Register `Ice.ps1` lookups before completing the release decision, using only serializable, non-secret request inputs. The `task:before` lifecycle hook retries outstanding metadata and pending publication plans before discovery when skip policy permits, even if the run finds no new release. Recovered values are saved before delivery on a write-enabled run. See the [state and deferred metadata guide](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/author-dumplings-task/references/task/state-version-cache.md) for supported fields, handlers, and locale rules.

Numbered state and Ice do not persist task data in dry mode. State writes and messaging have separate preference gates. Follow the [dry-run procedure](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/author-dumplings-task/references/task/lifecycle.md#validate-the-task) since `-Dry` alone does not disable messaging.

## Versionless installer tracking

`Get-DumplingsTaskUpdate -InstallerTracking` can retain a checked download for manifest generation. Registering a temporary download in `$Context.InstallerFiles[$Url]` transfers ownership to the task. A tracking callback can return a borrowed path by leaving `OwnsFile` false. Core disposes the owner at task exit and `-PassThru` returns detached data. A standalone context constructor's caller must dispose its `ArtifactOwner`.

The `task:after` lifecycle hook observes available cached installers even after a task error. An Authenticode signer change, loss of a previous signature, or Windows verification failure is a warning (not a safety verdict). The observer does not download files just to establish a baseline. See the [state guide](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/author-dumplings-task/references/task/state-version-cache.md) for signature history and the [versionless task guide](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/author-dumplings-task/references/sources/versionless.md) for validators, callbacks, and tracked decisions.

Licensed under [Apache-2.0](LICENSE). See [NOTICE](NOTICE).
