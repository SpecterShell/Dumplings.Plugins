# WinGet.Download

Provide Windows native installer downloads, response probes, and bounded HTTP range streams on PowerShell 7.4 or later. Select the owner through the [plugin store](../../README.md#loading).

## Native downloads

`Invoke-WinGetInstallerDownload` tries Delivery Optimization, then WinINet after a nonfatal failure. An explicit proxy selects WinINet directly. Fatal policy failures and cancellation do not trigger fallback. Choose a disposable destination: the helper replaces an existing file and removes incomplete output on final failure.

```powershell
$Result = Invoke-WinGetInstallerDownload -Uri $InstallerUrl -DestinationPath $DestinationPath
```

The aggregate helper returns a native `DownloadResult` on success and throws on final failure. The individual `Invoke-WinGetDeliveryOptimizationDownload` and `Invoke-WinGetWinINetDownload` commands expose transport results directly, so inspect `Success`. Progress and cancellation stay on the calling PowerShell pipeline. No command executes the downloaded installer.

Configure the download commands through the owner's preset row. Standalone imports use [Defaults.psd1](Defaults.psd1):

| Setting | Default |
| --- | ---: |
| `ConnectionTimeoutSeconds` | 15 |
| `OperationTimeoutSeconds` | 15 |
| `MaximumRetryCount` | 3 |
| `RetryIntervalSec` | 3 |
| `MaximumRetryDelaySeconds` | 30 |
| `MaximumTotalRetryDelaySeconds` | 60 |

Explicit parameters on the individual download commands override configuration. The aggregate helper uses the configured defaults for both transports. Runtime disposal restores prior module settings. Connection and operation timeouts are not a single whole-download deadline. Delivery Optimization also exposes progress-stall and maximum-duration controls.

HTTP 429 can supply `Retry-After`. A delay beyond either retry bound stops retrying without clamping. The delay budgets apply separately to each transport attempt sequence. Probe, redirect, header, and range commands have their own parameters and defaults.

`Test-WinGetInstallerDownload` reports native download acceptance and hash acceptance separately. It deletes probe files unless `-KeepDownloads` is requested. `Get-WinGetDownloadUserAgent` reuses version information through Core's synchronized storage when available, otherwise resolves it directly, with a fallback if WinGet is unavailable. Native WinGet queries remain serialized.

## Redirects and headers

`Get-WinGetWinINetRedirectedUrl` and `Get-WinGetWinINetResponseHeader` accept GET or HEAD without reading the body. Request headers use `-Header`, singular, and an explicit proxy is supported.

Delivery Optimization has no metadata-only HTTP operation. Its redirect and header helpers start a GET transfer, read available response metadata, abort, and remove partial output. Some initial body bytes may arrive. These probes do not authenticate the whole file. General PowerShell/.NET source retrieval belongs to [Network.Web](../Network.Web/README.md).

## HTTP range transport

`New-WinGetHttpRangeStream` returns a caller-owned read-only seekable stream. It supports ordinary short reads, so use `ReadExactly` when the consumer needs a full buffer. Use one reader per stream and dispose it after inspection.

```powershell
$Stream = New-WinGetHttpRangeStream -Uri $InstallerUrl -MaxRequests 64 -MaxBytes 16MB -TimeoutSec 30 -BlockSize 64KB -RecordRanges
try {
  $Layout = Get-PEPartialInfo -Stream $Stream -Field Layout -MaximumReadBytes 1MB
  $Ranges = $Stream.CompletedRanges
} finally { $Stream.Dispose() }
```

The example uses [Installer.Toolkit](../Installer.Toolkit/README.md). Its logical parser budget is separate from transport limits: rereading cached bytes still counts as a parser read, while a response can fetch more than the immediate request.

The example uses the defaults of 64 GET sends, 16 MiB of response bodies, a 30-second deadline including idle time, and eight cached 64 KiB blocks. The opening one-byte probe can follow up to five redirects without HTTPS downgrade and must provide a strong ETag and total length. Later requests use the final URL and `If-Match`. A changed entity, later redirect, full `200`, or malformed range fails without a full-download fallback.

Request counts include the opening probe and redirects. Each GET has a separate HTTP/1.1 connection. Body-byte accounting excludes headers and framing, and an unframed response needs room for an extra-byte check. `RequestsUsed`, `ResponseBytesRead`, and optional `CompletedRanges` expose counters without source URLs or headers. Failed bodies can consume bytes without producing a completed range. Cache hits issue no request.

The eight-block default cache holds at most 512 KiB. A historical loopback replay of Box 2.51.234 reduced 52 GETs and 3,342,337 body bytes to 26 GETs and 1,638,401 bytes with identical metadata and 45,056 logical parser bytes. That measures the pinned fixture and does not reflect a current publisher endpoint.

ETag consistency does not verify SHA-256 or signature trust. Keep range data out of the complete-file cache. Use [WinGet.Analysis.Partial](../WinGet.Analysis.Partial/README.md) for the explicit partial-analysis contract and a complete artifact when whole-file verification is required.

## License

The owner includes [Apache-2.0 and MIT code](LICENSE). See [NOTICE](NOTICE) and the [third-party notice](THIRD-PARTY-NOTICES.md) before redistribution.
