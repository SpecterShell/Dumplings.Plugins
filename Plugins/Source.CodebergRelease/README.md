# Codeberg release source

`codeberg-release` reads the latest public release from Codeberg's Forgejo API. Select `Source.CodebergRelease` in the preset to register the reader at runner startup. It exports no commands.

```yaml
Source:
  Provider: codeberg-release
  Options:
    Repository: librewolf/bsys6
```

`Repository` takes an `owner/name` pair. `Invoke-DumplingsTaskSource` returns the release object with its asset order and URLs intact, including URLs on other hosts. The runner owns the default HTTP client, which buffers at most 1 MiB. The reader does not fetch assets or support private repositories, other Forgejo hosts, tags, or pagination.

See the [task source guide](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/author-dumplings-task/references/task/dependencies-and-providers.md#using-a-registered-source-reader) for preset and task wiring.

Licensed under [Apache 2.0](LICENSE). See [NOTICE](NOTICE).
