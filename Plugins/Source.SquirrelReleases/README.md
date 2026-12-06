# Squirrel RELEASES source

`squirrel-releases` reads a public Squirrel.Windows `RELEASES` feed from an absolute HTTP(S) `Uri` without credentials or a fragment. Select `Source.SquirrelReleases` in the preset to register the reader at runner startup. It exports no commands and does not depend on the [Squirrel installer parser](../Installer.Squirrel/README.md).

```yaml
Source:
  Provider: squirrel-releases
  Options:
    Uri: https://clients.chime.aws/win-nme/RELEASES
```

`Invoke-DumplingsTaskSource` emits release records in feed order. Records preserve version, SHA-1, filename, declared size, delta flag, and any URL base, query, or staging fraction. The feed is read as UTF-8 unless it has a byte order mark, and the default HTTP client buffers at most 1 MiB.

The task chooses the release and an actual installer. The reader does not verify hashes, resolve or fetch links, evaluate staging eligibility, or turn a `.nupkg` into an installer URL.

See the [task source guide](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/author-dumplings-task/references/task/dependencies-and-providers.md#using-a-registered-source-reader) for preset and task wiring.

Licensed under [Apache 2.0](LICENSE). See [NOTICE](NOTICE).
