# Tauri updater source

`tauri-updater` reads public static updater JSON. Select `Source.TauriUpdater` in the preset to register the reader at runner startup. It exports no commands and does not load the [Tauri executable inspector](../Provider.Tauri/README.md).

```yaml
Source:
  Provider: tauri-updater
  Options:
    Uri: https://releases.shuitunapp.com/latest.json
```

`Uri` must be an absolute HTTP(S) feed URL without credentials, a fragment, or endpoint templates. `Invoke-DumplingsTaskSource` preserves `Version` as published after a SemVer check that allows a leading lowercase `v`. It returns optional `Published` and `Notes` strings and a case-sensitive `Platforms` map. Each platform has an absolute HTTP(S) `Url`, optional `Signature`, and suffix-based `ArtifactKind`: `WindowsInstallerCandidate` for `.exe` or `.msi`, `Archive` for `.zip`, `.tar.gz`, or `.tgz`, or `Other`.

The default HTTP client buffers at most 1 MiB. The reader does not infer architecture or confirm that an asset is a full installer. It does not rewrite URLs, verify signatures, or support dynamic updater responses or authentication.

See the [task source guide](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/author-dumplings-task/references/task/dependencies-and-providers.md#using-a-registered-source-reader) for preset and task wiring.

Licensed under [Apache 2.0](LICENSE). See [NOTICE](NOTICE).
