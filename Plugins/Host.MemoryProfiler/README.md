# Host.MemoryProfiler

`Host.MemoryProfiler` provides the Cordis `host.memory-profiler` capability that periodically samples sanitized process working set, private committed bytes, managed GC heap, GC collection counts, and thread/handle counts on a bounded background timer without capturing task names, URLs, or credentials.

When enabled (via `Enabled = $true` or `-MeasurePerformance`), it starts sampling on `host:bootstrap`, stops and writes `memory-profile.json` (plus optional `memory-samples.jsonl`) under the host `OutputPath` on `host:stopping`, and guarantees timer disposal through `$Context.Effect(...)`.

## Configuration

Settings live in `Defaults.psd1` and are validated by `Config.schema.json`:

- `Enabled`: enable periodic memory sampling even without `-MeasurePerformance` (default `false`).
- `SampleIntervalMs`: milliseconds between periodic background samples (`100`–`300000`, default `5000`).
- `MaxSamples`: maximum retained time-series samples (`10`–`100000`, default `2000`); running peak counters continue updating if the cap is reached.
- `WriteSamples`: write retained samples as JSONL to `SamplesFileName` alongside the summary JSON (default `true`).
- `OutputFileName`: summary JSON file name written under `OutputPath` (default `memory-profile.json`).
- `SamplesFileName`: time-series JSONL file name written under `OutputPath` (default `memory-samples.jsonl`).

## License

[Apache-2.0](LICENSE).
