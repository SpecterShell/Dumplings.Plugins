# Package tasks

## Task providers

Select `Task.Package` to register the `PackageTask` factory in a Core worker. It creates a fresh context with independent state, logs, and installer ownership. A task declares `Type: PackageTask` in `Config.yaml` and receives the context through `param($Context)`. [Task.Base](../Task.Base/README.md) provides shared fields and [Task.Commands](../Task.Commands/README.md) owns comparison, state, and effects. Use [Task.Simple](../Task.Simple/README.md) for scripts that do not need package state.

Submission requires `EnableSubmit` and a configured WinGet identifier. An explicit `publish` binding can select multiple [publication targets](../WinGet.Publication/README.md), or disable publication with an empty selection. Without that binding, the [legacy submission path](../WinGet.Submission/README.md) claims the effective identifier for the run so two tasks do not submit the same package.

## Numbered snapshots and deferred metadata

By default the writer uses a timestamped release log and a `State.yaml` link. `StateFormat: 2` opts into immutable `Log_<number>.yaml` snapshots, a comparison checkpoint in `State.yaml`, and mutable work in `Data.yaml`, including deferred metadata and late signer observations. `WriteCheckpoint: false` skips the comparison checkpoint without disabling enabled snapshot and data writes.

Ice requires numbered state. Register the lookups before completing the release decision, using only serializable, non-secret request inputs. The `task:before` lifecycle hook retries outstanding metadata before discovery when skip policy permits, even if the run finds no new release. Recovered values are saved before delivery on a write-enabled run. See the [state and deferred metadata guide](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/author-dumplings-task/references/task/state-version-cache.md) for supported fields, handlers, and locale rules.

Numbered state and Ice do not persist task data in dry mode. Legacy state and messaging have separate preference gates. Follow the [dry-run procedure](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/author-dumplings-task/references/task/lifecycle.md#validate-the-task) since `-Dry` alone does not disable legacy effects.

## Versionless installer tracking

`Get-DumplingsTaskUpdate -InstallerTracking` can retain a checked download for manifest generation. Registering a temporary download in `$Context.InstallerFiles[$Url]` transfers ownership to the task. A tracking callback can return a borrowed path by leaving `OwnsFile` false. Core disposes the owner at task exit and `-PassThru` returns detached data. A standalone context constructor's caller must dispose its `ArtifactOwner`.

The `task:after` lifecycle hook observes available cached installers even after a task error. An Authenticode signer change, loss of a previous signature, or Windows verification failure is a warning (not a safety verdict). The observer does not download files just to establish a baseline. See the [state guide](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/author-dumplings-task/references/task/state-version-cache.md) for signature history and the [versionless task guide](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/author-dumplings-task/references/sources/versionless.md) for validators, callbacks, and tracked decisions.

Licensed under [Apache-2.0](LICENSE). See [NOTICE](NOTICE).
