# Host.Logging

`Host.Logging` provides the Cordis `host.logger` capability that configures the active `Write-Log` sink and default log identifier, restoring previous state when the host runtime disposes.

## Configuration

Settings live in `Defaults.psd1` and are validated by `Config.schema.json`:

- `DefaultLevel`: default severity level (`Verbose`, `Log`, `Info`, `Warning`, `Error`; default `Info`).
- `Identifier`: default prefix segments for host messages (default `@('Dumplings')`).

## License

[Apache-2.0](LICENSE).
