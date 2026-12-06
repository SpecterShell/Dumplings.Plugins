# Host.Secrets

`Host.Secrets` provides the Cordis `host.secrets` capability that loads `DUMPLINGS_SECRET` and `Secret.yaml` into the host context and clears or restores globals when the host runtime disposes.

## Configuration

Settings live in `Defaults.psd1` and are validated by `Config.schema.json`:

- `EnvVariable`: environment variable name containing YAML secrets (default `DUMPLINGS_SECRET`).
- `SecretPath`: path to `Secret.yaml` relative to the host root (default `Secret.yaml`).

## License

[Apache-2.0](LICENSE).
