# Browser.Common

`Browser.Common` owns the shared browser task lease hooks and the managed `WebDriverLeasePool` broker used by `Browser.WebDriver` and `Browser.Playwright`.

## Capabilities

- `browser.lease-coordinator`: exposes `Initialize-DumplingsBrowserHookTask`, `Complete-DumplingsBrowserHookTask`, and `Close-DumplingsBrowserHookPool`.
- `Import-DumplingsBrowserLeasePool`: compiles and caches the shared `Dumplings.WebDriver.WebDriverLeasePool` type once per process.

## License

[Apache-2.0](LICENSE). See [NOTICE](NOTICE).
