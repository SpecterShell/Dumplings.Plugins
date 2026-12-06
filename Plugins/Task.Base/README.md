# Task context data

[Task.Package](../Task.Package/README.md) and [Task.Simple](../Task.Simple/README.md) use `New-DumplingsTaskContextData -Properties` to build their common fields. The factory input needs a nonempty `Name` and a directory `Path` containing `Script.ps1`. Pass a `Config` dictionary to override the on-disk `Config.yaml`. The returned ordered dictionary includes invocation flags and a read-only map of borrowed services. The map does not take ownership of those services or expose Core's registry.

`Read-DumplingsTaskDictionary -Path` uses `powershell-yaml` 0.4.12 to read an ordered YAML mapping. It warns and emits no data if the file cannot be read as a mapping. This plugin does not register a task provider. See the [Core runner guide](https://github.com/SpecterShell/Dumplings.Core#providers-and-resource-ownership) for provider registration and lifetimes.

Licensed under [Apache-2.0](LICENSE). See [NOTICE](NOTICE).
