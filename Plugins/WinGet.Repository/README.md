# WinGet.Repository

Read and write raw WinGet manifest content on disk or GitHub. Select this command owner through the [plugin store](../../README.md#loading) on PowerShell 7.6 or later.

```powershell
$Content = Read-WinGetLocalManifests -PackageIdentifier $PackageIdentifier -PackageVersion $Version -RootPath $ManifestRoot
$Manifest = ConvertFrom-WinGetManifestYaml -Content $Content
```

`Read-WinGetLocalManifests` and `Read-WinGetGitHubManifests` return a content bundle (they do not build the logical model). Parse once at the [WinGet.Manifest](../WinGet.Manifest/README.md) boundary. GitHub calls use [Network.GitHub](../Network.GitHub/README.md) authentication.

Version-listing and path helpers support [WinGet.Publication](../WinGet.Publication/README.md) and direct repository clients. Mutation commands such as `Add-WinGetLocalManifests` and `Add-WinGetGitHubManifests` write content and are not read-only previews.

This owner has no configured runtime instance. Use [WinGet.Repository.Local](../WinGet.Repository.Local/README.md), [WinGet.Repository.GitHub](../WinGet.Repository.GitHub/README.md), and [WinGet.Repository.ReadChain](../WinGet.Repository.ReadChain/README.md) for explicitly bound services with typed absence and provenance. Importing this owner does not select those services.

## License

[Apache-2.0](LICENSE). See [NOTICE](NOTICE).
