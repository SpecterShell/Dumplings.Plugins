# Host.Preferences

`Host.Preferences` provides the Cordis `host.preferences` capability that reads `Preference.yaml`, overlays CLI `-Params` overrides, and applies `DefaultParameterValues`, restoring previous globals on runtime disposal.

## Configuration

Settings live in `Defaults.psd1` and are validated by `Config.schema.json`:

- `PreferencePath`: path to `Preference.yaml` relative to the host root (default `Preference.yaml`).
- `ApplyDefaultParameterValues`: populate `DumplingsDefaultParameterValues` from `Preference.DefaultParameterValues` (default `true`).
- `InstallMissingModules`: install missing modules listed under `Preference.PowerShellModules` (default `true`).

## License

[Apache-2.0](LICENSE).
