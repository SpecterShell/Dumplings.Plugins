# Selenium WebDriver

Use `Use-EdgeDriver` or `Use-FirefoxDriver` to run a block with a leased driver. The wrapper releases the lease even if the block throws. Return detached data; do not keep the driver or an element after the block. Live calls require a compatible installed browser and Windows driver executable. The plugin resolves `msedgedriver.exe` and `geckodriver.exe` through `EDGEWEBDRIVER` or `GECKOWEBDRIVER`, respectively, or looks for the executable on PATH.

```powershell
$Title = Use-EdgeDriver -Headless -ScriptBlock {
  param($Driver)
  $Driver.Navigate().GoToUrl($DownloadPage)
  $Driver.Title
}
```

The preset row accepts `config.LeaseDurationSeconds` (30 by default). This sets the contention quantum and does not impose a hard limit on block execution. A positive Core `Timeout` bounds waiting for a lease. The module defaults also apply on standalone import, without runner hooks.

[Browser.Common](../Browser.Common/README.md) supplies the managed broker and lifecycle helpers shared with [Playwright](../Browser.Playwright/README.md). The two plugins maintain separate runner pools. Task hooks complete outstanding leases, forced worker stop closes the pool, and runner shutdown removes it. See [plugin loading](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/use-dumplings-functions/references/plugin-loading.md) for command loading versus activation.

Licensed under [Apache-2.0](LICENSE). See [NOTICE](NOTICE).
