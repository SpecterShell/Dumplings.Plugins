# Host status report

`Host.StatusReport` collects sanitized per-task outcomes across Inline, ThreadJob, and Process workers, exports the static status dashboard (`status.json` and `index.html`), and provides standalone deterministic history merging (`Merge-DumplingsStatusHistory`) for rolling multi-run analysis.

Use PowerShell 7.6 or later and select `Host.StatusReport` in your preset (included in `Presets/core.yaml`). It activates as an ordinary eager plugin so both the coordinator and worker runspaces participate in task completion, ProcessWorker `status.record-task` RPC forwarding, `worker:process-exited` timeout synthesis, and shutdown report export.

## Configuration

Set limits and retention defaults on the preset row's `config` (defaults in [Defaults.psd1](Defaults.psd1)):

- `TaskStatusLogLimit` (`20`), `TaskStatusTextLimit` (`500`), `TaskStatusErrorLimit` (`1000`), `TaskStatusMaxRecordBytes` (`65536`)
- `HistoryFullRuns` (`24`), `HistoryCompactRuns` (`168`), `HistoryMaxAgeDays` (`7`), `HistoryMaxTotalBytes` (`104857600`)
- `OutputSubdirectory` (`Status`)

`Libraries/Reporting/StatusHistory.psm1` has zero external plugin dependencies so CI deployment jobs can import it standalone without activating task runtimes.

Licensed under [Apache-2.0](LICENSE). See [NOTICE](NOTICE).
