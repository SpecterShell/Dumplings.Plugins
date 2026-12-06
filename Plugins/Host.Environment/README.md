# Host.Environment

`Host.Environment` provides the Cordis `host.environment` capability that loads `.env` values and configures UTF-8 console encoding for the host runspace, restoring previous values when the host runtime disposes.

## Configuration

Settings live in `Defaults.psd1` and are validated by `Config.schema.json`:

- `DotEnvPath`: path to the `.env` file relative to the host root (default `.env`).
- `ForceUtf8Console`: set console input and output encoding to UTF-8 during the run (default `true`).
- `OverrideExisting`: overwrite existing process environment variables from `.env` (default `false`).

## License

[Apache-2.0](LICENSE).
