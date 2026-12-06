# Electron-builder update source

`electron-builder` reads a YAML update feed from an absolute HTTP(S) `Uri` without credentials or a fragment. Select `Source.ElectronBuilder` in the preset to register the reader at runner startup. The source plugin exports no commands.

```yaml
Source:
  Provider: electron-builder
  Options:
    Uri: https://updates.example.org/desktop/latest.yml
```

`Invoke-DumplingsTaskSource` returns the result of the [feed converter](../Content.ElectronBuilderFeed/README.md) with file order and relative URLs intact. The task chooses the installers. The run scope owns the default HTTP client with a 1 MiB buffer limit, and the reader uses `powershell-yaml` 0.4.12.

See the [task source guide](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/author-dumplings-task/references/task/dependencies-and-providers.md#using-a-registered-source-reader) for preset and task wiring.

Licensed under [Apache 2.0](LICENSE). See [NOTICE](NOTICE).
