# Playwright

Use `Use-PlaywrightPage` for several operations on one leased Chromium page, or `Invoke-PlaywrightFetch` for a detached result with the final URI, navigation status, and rendered content. Return strings or other detached data from a scoped block. Do not retain pages, locators, or responses, or attach PowerShell scriptblocks to asynchronous Playwright callbacks. Use the synchronous helpers or `Wait-PlaywrightTask` inside the lease.

```powershell
$Html = Use-PlaywrightPage -Headless -ScriptBlock {
  param($Page)
  $null = Open-PlaywrightPage -Page $Page -Uri $DownloadPage
  Read-PlaywrightPageContent -Page $Page
}
```

Both modes use the SHA-256-pinned Patchright package and its Windows x64 driver. The first browser call can restore the runtime if it is missing from the cache. Chromium defaults to the installed `msedge` channel, or installed `chrome` with `-Stealth`. Browser installation is separate. The default URL filter blocks media and YouTube requests. Pass `-BlockUrlPattern @()` to clear it.

The preset row accepts `config.LeaseDurationSeconds` (30 by default) and `config.OperationTimeoutMilliseconds` (30,000 by default). See [Browser.Common](../Browser.Common/README.md) for the shared broker and runner cleanup, and the [browser function guide](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/use-dumplings-functions/references/browser.md) for scoped fetch and navigation options.

Licensed under [Apache-2.0](LICENSE). See the [runtime notices](THIRD-PARTY-NOTICES.md).
