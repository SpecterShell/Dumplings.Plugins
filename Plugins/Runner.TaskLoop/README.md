# Runner.TaskLoop

`Runner.TaskLoop` provides the Cordis `host.entrypoint` and `runner.task-loop` capabilities that run scheduled Dumplings tasks through `Core/Libraries/TaskLoop.psm1`.

## Configuration

Settings live in `Defaults.psd1` and are validated by `Config.schema.json`:

- `TaskDirectory`: default folder containing task directories (default `Tasks`).
- `ThrottleLimit`: maximum concurrent task workers (default `1`).
- `MeasurePerformance`: write sanitized aggregate timings to `Outputs/performance.json` (default `false`).
- `PassThru`: return detached task results from the host entrypoint (default `false`).

## License

[Apache-2.0](LICENSE). See [NOTICE](NOTICE).
