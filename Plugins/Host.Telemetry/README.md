# Host.Telemetry

`Host.Telemetry` provides the unified Cordis `host.telemetry` capability, collecting stage timings, per-installer parser breakdowns, top slowest tasks, process and system-wide memory/GC counters, CPU usage, thread-pool/handle metrics, descendant child-process memory totals, and free disk space without capturing URLs or credentials.

When enabled (via `Enabled = $true` or `-MeasurePerformance`):
- Starts a bounded background `Dumplings.Host.TelemetrySampler` on `host:bootstrap` (with incremental JSONL flushing to `telemetry-samples.jsonl` when `WriteSamples` is enabled).
- Optionally streams compact stdout heartbeats (`[Telemetry]`) and immediate high-memory alerts (`[Telemetry][HIGH-MEM]`) so resource pressure remains visible in CI logs even if a hosted runner terminates abruptly before artifact upload.
- Stops cleanly on `host:stopping`, writes unified `performance.json` (stages, breakdowns, top slowest tasks, system info, baseline/final/peaks, GC deltas, CPU summary, disk summary) under `OutputPath`, and guarantees timer/file cleanup through `$Context.Effect(...)`.

## Configuration

Settings live in `Defaults.psd1` and are validated by `Config.schema.json`:

- `Enabled`: enable telemetry even without `-MeasurePerformance` (default `false`; enabled in `Presets/core.yaml`).
- `SampleIntervalMs`: milliseconds between background resource samples (`100`–`300000`, default `5000`).
- `MaxSamples`: maximum retained/flushed time-series samples (`10`–`100000`, default `2000`); running peaks continue updating if capped.
- `WriteSamples`: incrementally flush time-series samples to `SamplesFileName` (default `true`).
- `OutputFileName`: unified summary JSON file name under `OutputPath` (default `performance.json`).
- `SamplesFileName`: time-series JSONL file name under `OutputPath` (default `telemetry-samples.jsonl`).
- `ConsoleHeartbeat`: emit periodic compact stdout heartbeats and high-memory alerts (default `false`; enabled in `Presets/core.yaml`).
- `ConsoleHeartbeatIntervalMs`: milliseconds between routine stdout heartbeats (`1000`–`3600000`, default `60000`).
- `MemoryWarningPercent`: system-wide memory load percentage threshold triggering immediate `[Telemetry][HIGH-MEM]` alerts (with active slow-task summary), throttled to at most once every 10s (`1`–`100`, default `80`).
- `TopSlowTasksCount`: maximum number of slowest completed tasks recorded in `performance.json` (`0`–`200`, default `20`; set to `0` to omit task names).
- `SlowTaskHeartbeatThresholdMs`: elapsed milliseconds before a long-running task emits `[DumplingsWokN][TaskName] [Heartbeat] Still running (<elapsed>s)` when `ConsoleHeartbeat` is enabled (`0`–`3600000`, default `30000`; `0` disables).
- `SlowTaskHeartbeatIntervalMs`: interval in milliseconds between repeated slow-task `[Heartbeat]` lines for the same running task (`100`–`3600000`, default `30000`).
- `TelegramHeartbeat`: stream a single live-updating Telegram telemetry message when `EnableMessage` is active, `TG_BOT_TOKEN`/`TG_CHAT_ID` are set, and `Messaging.Telegram` binds the shared rate limiter on `runner:starting` (default `false`; enabled in `Presets/core.yaml`).
- `TelegramHeartbeatIntervalMs`: minimum interval in milliseconds between routine in-place Telegram message edits (`1000`–`3600000`, default `60000`).
- `TelegramHighMemoryIntervalMs`: minimum interval in milliseconds between Telegram edits while memory load is at or above `MemoryWarningPercent` (`1000`–`3600000`, default `30000`).
- `TelegramRequestTimeoutMs`: per-request HTTP timeout in milliseconds for Telegram telemetry requests (`1000`–`60000`, default `10000`).
- `TelegramShutdownTimeoutMs`: unified shutdown deadline in milliseconds for flushing the final Telegram edit during `host:stopping` (`100`–`30000`, default `5000`).

## License

[Apache-2.0](LICENSE).
