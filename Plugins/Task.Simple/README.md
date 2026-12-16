# Simple tasks

Declare `Type: SimpleTask` for a script that does not need package comparison, installer ownership, or WinGet submission. The initializer registers `New-DumplingsSimpleTaskContext` when Core's worker registry is active. Importing the command module on its own makes the factory callable but does not register it or invoke the script.

The factory returns a fresh data context using [Task.Base](../Task.Base/README.md). It includes task configuration, invocation fields, a task `Logs` list (seeded with `Config.Notes` when configured), and borrowed service bindings, without package release state or messaging sessions. The script receives it through `param($Context)`. See the [task lifecycle guide](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/author-dumplings-task/references/task/lifecycle.md) for invocation and dependency rules.

Licensed under [Apache-2.0](LICENSE). See [NOTICE](NOTICE).
