# Task state and effects

`Task.Commands` owns the state, update, logging, and deferred metadata commands used by [package tasks](../Task.Package/README.md). `Get-DumplingsTaskUpdate` returns a detached candidate with status and action flags. An ordinary comparison does no installer I/O. `-RecordCheck` records comparison diagnostics without applying the candidate or running effects. Use `-InstallerTracking` for a check that may probe or download installers.

```powershell
$Update = Get-DumplingsTaskUpdate -Context $Context -CurrentState $Candidate -RecordCheck
Complete-DumplingsTaskUpdate -Context $Context -Update $Update
```

Enrich the decision's candidate before completing it. Only the most recent decision from the same task context can be completed, and its effects are not replayed if completion is called twice. Recheck if the version or installer URLs change. A tracked candidate must retain the checked tracking record and hashes.

The effect commands honor the runner's write, message, and submit preferences. `-Dry` alone does not block legacy state writes or messaging. For a dry run without those effects, explicitly set `-EnableWrite $false -EnableMessage $false -EnableSubmit $false`. See the [task lifecycle guide](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/author-dumplings-task/references/task/lifecycle.md#validate-the-task) and the [state and deferred metadata guide](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/author-dumplings-task/references/task/state-version-cache.md) for the full authoring workflow.

Licensed under [Apache-2.0](LICENSE). See [NOTICE](NOTICE).
