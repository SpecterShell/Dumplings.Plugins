# Gitee release source

`gitee-release` reads the latest release from Gitee's v5 API. Select `Source.GiteeRelease` in the preset to register the reader at runner startup. It exports no commands.

```yaml
Source:
  Provider: gitee-release
  Options:
    Repository: devcpp/cterm
```

`Repository` takes an `owner/name` pair. The startup hook adapts `GiteeToken` from the runner's secrets to a run-owned [token credential](../Credentials.Token/README.md). A trusted composition can instead supply a registered `credential.token` service ID through the hook's `-CredentialProviderId` parameter. Unrelated sources still start when a token is absent; this reader fails before HTTP without a valid bound token. Keep tokens out of task YAML.

`Invoke-DumplingsTaskSource` sends the bound token as a Bearer header to the fixed Gitee HTTPS endpoint and returns the release object. The default client disables redirects and cookies and limits buffering to 1 MiB. The reader does not fetch assets, query tags, or list releases.

See the [task source guide](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/author-dumplings-task/references/task/dependencies-and-providers.md#using-a-registered-source-reader) for preset and task wiring.

Licensed under [Apache 2.0](LICENSE). See [NOTICE](NOTICE).
