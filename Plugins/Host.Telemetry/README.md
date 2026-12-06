# Host.Telemetry

`Host.Telemetry` provides the Cordis `host.telemetry` capability that records sanitized aggregate performance metrics and writes `performance.json` under the host output directory on `host:stopping`.

## Configuration

Settings live in `Defaults.psd1` and are validated by `Config.schema.json`:

- `Enabled`: enable performance recording even without `-MeasurePerformance` (default `false`).
- `OutputFileName`: output JSON file name under `OutputPath` (default `performance.json`).

## License

[Apache-2.0](LICENSE).
