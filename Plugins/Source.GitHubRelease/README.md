# GitHub release source

`github-release` reads the latest release for a GitHub `Repository` in `owner/name` form. The startup hook registers the task reader with the [Network.GitHub](../Network.GitHub/README.md) client. `Invoke-DumplingsTaskSource` passes through the release object so the task can select assets.

```yaml
Source:
  Provider: github-release
  Options:
    Repository: microsoft/PowerToys
```

The command module also exports `New-GitHubReleaseServiceDefinition` and `New-GitHubReleaseHttpDefinition` for standalone composition. They return definitions, and loading them does not register the task source. Bind `credential.token` and `github.release-http` explicitly for the `github.release` callback, then pass the repository at call time. The supplied transport accepts only the official HTTPS latest-release endpoint, disables redirects, and sends no Bearer header when the credential returns null.

See the [task source guide](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/author-dumplings-task/references/task/dependencies-and-providers.md#using-a-registered-source-reader) for preset and task wiring.

Licensed under [Apache 2.0](LICENSE). See [NOTICE](NOTICE).
