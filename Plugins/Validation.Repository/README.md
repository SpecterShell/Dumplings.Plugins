# Validation.Repository

Classify a proposed winget-pkgs change from two local Git trees. Select this command owner through the [plugin store](../../README.md#loading) on PowerShell 7.4 or later. It requires `git`.

```powershell
$Change = Get-WinGetRepositoryChange -Repository $RepositoryPath -Base $MergeBase -Head $ProposedHead
$Change | Select-Object IsValid, BaseTree, HeadTree, Versions, Diagnostics
```

For a PR, supply its reviewed merge base explicitly. The command reads Git objects, including in a bare repository, and ignores uncommitted working-tree edits. It does not fetch objects, contact GitHub, parse YAML, or load code from the reviewed tree.

The supported change shapes are one package version added, removed, or modified, or one version added and another removed for the same package. Manifest files must belong to version leaves in the identifier hierarchy. Policy failures return `IsValid: false` and diagnostics. Invalid revisions and Git failures throw, so a validation caller must handle both outcomes.

Use [WinGet.Manifest](../WinGet.Manifest/README.md) separately to validate the changed documents. Repository shape does not establish manifest semantics or installer safety.

## License

[Apache-2.0](LICENSE). See [NOTICE](NOTICE).
