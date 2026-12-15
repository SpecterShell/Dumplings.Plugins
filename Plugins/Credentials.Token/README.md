# Credentials.Token

`Credentials.Token` provides `credential.token` to an explicitly bound consumer in Core's plugin runtime. Use PowerShell 7.6 or later. The preset contains only a backend and its lookup settings, never the token. Each instance reads once on activation and owns its copy until runtime disposal. Rebuild the runtime to pick up changes.

Use the [plugin store loading workflow](../../README.md#loading) and select the provider in the application's `Preset.yaml`. An instance without configuration uses the anonymous backend from `Defaults.psd1`. A code dependency imports the credential commands without activating an instance.

```yaml
- id: plugins
  name: core:plugin-store
  config: { path: Modules/Dumplings.Plugins }
- id: github-token
  name: Credentials.Token
  config: { Backend: Environment, EnvironmentVariable: GH_DUMPLINGS_TOKEN }
```

For standalone command use, import `Credentials.Token.psm1` directly. Import does not read credentials or activate a service. `New-DumplingsTokenCredentialDefinition` builds a definition for a trusted Core runtime catalog. `New-DumplingsTokenCredential -Token $SecureToken` transfers ownership of that `SecureString` to the returned disposable credential.

| Backend | Instance configuration |
| --- | --- |
| Environment | `Backend: Environment`, `EnvironmentVariable` (exact process env var name), and optional `AllowMissing: true` (activates with null token when absent/empty; whitespace or control characters still fail) |
| Local YAML | `Backend: LocalYaml`, `Path` to a dedicated absolute local YAML file (not a UNC path), and `Key` naming a top-level string in that file |
| Anonymous | `Backend: Anonymous` with no other configuration |

Missing or invalid credentials fail activation unless `Backend: Environment` enables `AllowMissing: true` and the environment variable is unset or empty. The provider never consults Core's secret globals or falls back to another backend. A consumer calls `GetToken()` and disposes the returned `SecureString` copy; `GetToken()` returns null for an anonymous instance or for an `Environment` instance with `AllowMissing: true` when unset or empty.

Keep the dedicated YAML outside the checkout and restrict access to it. It is plaintext at rest. Use a quoted token value so YAML does not coerce it to another type. This module does not create, modify, or remove the file. The runtime and its catalog are trusted code and do not form a secret-isolation sandbox.

YAML parsing runs in a private PowerShell runspace because parser exceptions can quote secret values. Only the selected value or a sanitized failure reaches the caller. The reader neither clears nor rewrites the caller's `$Error` history.

## Consumers

Bind this instance's `credential.token` capability explicitly. [WinGet.Repository.GitHub](../WinGet.Repository.GitHub/README.md) consumes it. The ordinary [Network.GitHub](../Network.GitHub/README.md) command proxy instead uses its own token parameter or environment contract and does not resolve this service automatically.

The [credential conformance cases](https://github.com/SpecterShell/Dumplings/blob/HEAD/conformance/flat-plugins/GitHubReleaseCredentialStage.Tests.ps1) use synthetic values. Do not put real secrets in fixtures or examples.

## License

[Apache-2.0](LICENSE). See [NOTICE](NOTICE).
