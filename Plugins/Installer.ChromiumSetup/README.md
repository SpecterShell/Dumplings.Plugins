# Installer.ChromiumSetup

Classifies Chromium mini-installers, Chromium Updater packages, and Omaha wrappers by their resources and local payload evidence. `Get-ChromiumSetupInfo` reports tags and offline or online evidence. An updater `appguid` is not an ARP ProductCode, and a failed offline payload probe does not prove the package is online-only.

```powershell
$info = Get-ChromiumSetupInfo -Path $SetupPath
```

`Expand-ChromiumSetupInstaller` returns the selected local `FileInfo` objects and throws if no payload matches `-Name`. It does not fetch the files an online bootstrapper would download. See [Chromium setup internals](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/analyze-winget-installer/references/internals/chromium-setup/overview.md).

See [store loading](../../README.md#loading) for command imports and the [native family guide](../Installer.Toolkit/Libraries/NativeFamily/README.md) for standalone registry use.

See [LICENSE](LICENSE) and [NOTICE](NOTICE) for the applicable file terms.
