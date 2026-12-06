# AtomGit release source

`atomgit-release` reads the latest public release from `api.atomgit.com`. Its only option is `Repository`, an `owner/name` pair. Select `Source.AtomGitRelease` in the preset to register the reader at runner startup. It exports no commands.

```yaml
Source:
  Provider: atomgit-release
  Options:
    Repository: atomgit_atomcode/atomcode
```

`Invoke-DumplingsTaskSource` returns the API release object after checking for a nonempty `tag_name` and an `assets` array. The runner owns the HTTP client, which buffers at most 1 MiB by default. The reader does not fetch assets or support private repositories, tagged queries, or release history.

See the [task source guide](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/author-dumplings-task/references/task/dependencies-and-providers.md#using-a-registered-source-reader) for preset and task wiring.

Licensed under [Apache 2.0](LICENSE). See [NOTICE](NOTICE).
