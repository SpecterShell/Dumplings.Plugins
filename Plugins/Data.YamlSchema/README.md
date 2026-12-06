# Data.YamlSchema

This owner validates already parsed PowerShell data against a subset of JSON Schema. It checks common object, array, and scalar constraints, plus `oneOf` and `not`. It does not parse YAML, apply schema defaults, or enforce unsupported keywords such as `allOf`. For manifest-specific validation, use [WinGet.Manifest](../WinGet.Manifest/README.md).

`Get-YamlSchemaValidationResult` returns `IsValid` and structured `Diagnostics` with object and schema paths. `Test-YamlObject` returns a Boolean unless `-PassThru` is set. Both validate recursively. Use `-ValidatePropertyNames` to report unknown or incorrectly cased properties. `ConvertTo-SortedYamlObject` is a separate formatting step that preserves unknown keys and array order.

## Reference resolution

Validation resolves local JSON Pointers without network access. Resolve relative JSON files before validation with `Expand-YamlSchema -Path <directory>`. Expansion returns a new schema and stays offline. Only direct calls to `Get-YamlSchemaValue` can opt into HTTP(S) with `-AllowNetworkReference`. Use trusted schemas and paths for expansion.

```powershell
$Result = Get-YamlSchemaValidationResult -InputObject $Catalog -Schema $CatalogSchema -ValidatePropertyNames
```

Licensed under [Apache-2.0](LICENSE). See [NOTICE](NOTICE).
