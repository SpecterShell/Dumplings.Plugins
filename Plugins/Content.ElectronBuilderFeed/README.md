# Content.ElectronBuilderFeed

`ConvertFrom-ElectronBuilderUpdateFeed` parses already fetched electron-updater YAML. `ConvertFrom-ElectronBuilderLatestYaml` is a compatibility wrapper with the same input and output. The caller must make `ConvertFrom-Yaml` from [powershell-yaml](https://github.com/cloudbase/powershell-yaml) available. This plugin does not import it.

The result has `Version`, `Path`, `Sha512`, `ReleaseDate`, `StagingPercentage`, and `Files`. File records preserve feed order and have `Url`, `Sha512`, `Size`, and `BlockMapSize`. URLs stay as authored. The converter does not fetch, resolve, or select installers. A feed's SHA512 is a publisher declaration; it is neither a verified hash of local bytes nor a WinGet `InstallerSha256`.

```powershell
$Feed = $FeedText | ConvertFrom-ElectronBuilderUpdateFeed
```

Use [Source.ElectronBuilder](../Source.ElectronBuilder/README.md) when the runner should fetch the feed.

Licensed under [Apache-2.0](LICENSE). See [NOTICE](NOTICE).
