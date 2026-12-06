# GitLab release source

`gitlab-release` reads the latest public release from GitLab.com. Select `Source.GitLabRelease` in the preset to register the reader at runner startup. It exports no commands.

```yaml
Source:
  Provider: gitlab-release
  Options:
    ProjectId: 4207231
```

`ProjectId` must be a positive YAML integer. `Invoke-DumplingsTaskSource` returns the release object and preserves asset links in API order, including generic package links. The runner owns the default HTTP client with a 1 MiB buffer limit. The reader does not fetch assets or support private projects, self-managed GitLab, project paths, tags, or pagination.

See the [task source guide](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/author-dumplings-task/references/task/dependencies-and-providers.md#using-a-registered-source-reader) for preset and task wiring.

Licensed under [Apache 2.0](LICENSE). See [NOTICE](NOTICE).
