# Network.Web

## Header and redirect probes

`Get-WebResponseHeader` defaults to GET, follows redirects, and does not buffer the body. It requires a successful HTTP status and returns `StatusCode`, `ReasonPhrase`, the final absolute `RequestUri`, and a case-insensitive `Headers` dictionary of value arrays.

`Get-RedirectedUrl` wraps `Invoke-WebRequest` with HEAD and returns the final URL. It forwards native arguments other than `-Method`. `Get-RedirectedUrls` defaults to HEAD but accepts `-Method GET`. It emits absolute redirect targets in order, or the original URL when there are no redirects. `Get-RedirectedUrl1st` stops after the first result. The chain probe sends `-Headers` on every hop and does not require a successful final status. Do not pass sensitive headers through untrusted redirects.

The .NET header and chain probes use plural `-Headers` and have no per-call `-Proxy` parameter. An omitted or zero `-ConnectionTimeoutSeconds` leaves their client timeout unbounded. For native WinINet probes with `-Proxy` and singular `-Header`, use [WinGet.Download](../WinGet.Download/README.md).

```powershell
$Response = Get-WebResponseHeader -Uri $InstallerUrl -Method HEAD -ConnectionTimeoutSeconds 15
```

## Response content

`Read-ResponseContent` rewinds a seekable response stream and reads to EOF without a byte limit. It detects BOMs and defaults to UTF-8 unless `-Encoding` is supplied. It leaves the stream open at EOF. Use [Content.Text](../Content.Text/README.md) for bounded, position-preserving reads.

`Get-EmbeddedLinks` emits one array, even if empty. Assign it before filtering individual links. It extracts anchors only (without returning a full HTML document). The [networking guide](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/use-dumplings-functions/references/networking.md) covers embedded JSON and URI composition.

Licensed under [Apache-2.0](LICENSE). See [NOTICE](NOTICE).
