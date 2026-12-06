# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

BeforeAll {
  $Script:PluginsRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../..'))
  Import-Module (Join-Path $Script:PluginsRoot 'Plugins/Installer.Toolkit/Libraries/Infrastructure/Runtime.psm1') -Force -ErrorAction Stop
  Import-Module (Join-Path $Script:PluginsRoot 'Plugins/Installer.Toolkit/Libraries/Infrastructure/Binary.psm1') -Force -ErrorAction Stop
  Import-Module (Join-Path $Script:PluginsRoot 'Plugins/Installer.Toolkit/Libraries/Infrastructure/FileSystem.psm1') -Force -ErrorAction Stop
  Import-Module (Join-Path $Script:PluginsRoot 'Plugins/Installer.Toolkit/Libraries/Infrastructure/Cabinet.psm1') -Force -ErrorAction Stop
  Import-Module (Join-Path $Script:PluginsRoot 'Plugins/WinGet.Manifest/Libraries/WinGet/WinGetManifestValidation.psm1') -Force -ErrorAction Stop
  Import-Module (Join-Path $Script:PluginsRoot 'Plugins/WinGet.Analysis/Libraries/Infrastructure/InstallerAnalyzer.psm1') -Force -ErrorAction Stop
  Import-Module (Join-Path $Script:PluginsRoot 'Plugins/Browser.Common/Libraries/Browser/BrowserCommon.psm1') -Force -ErrorAction Stop
  Import-Module (Join-Path $Script:PluginsRoot 'Plugins/WinGet.Download/Libraries/WinGet/WinGetDownload.psm1') -Force -ErrorAction Stop
}

Describe 'Cross-platform portability fallbacks' {
  It 'validates BCP-47 / RFC 5646 locales in pure C# without Windows bcp47 DLL P/Invokes' {
    $ValSrc = Get-Content -LiteralPath (Join-Path $Script:PluginsRoot 'Plugins/WinGet.Manifest/Libraries/WinGet/WinGetManifestValidation.psm1') -Raw
    $ValSrc | Should -Not -Match 'bcp47mrm\.dll|bcp47langs\.dll'

    foreach ($Valid in @('en', 'en-US', 'zh-Hans-CN', 'es-419', 'sr-Cyrl-RS', 'en-US-x-twain', 'x-custom-tag', 'i-klingon', 'zh-min-nan', 'de-CH-1996', 'en-u-ca-gregory')) {
      [Dumplings.WinGet.ManifestLocale]::IsWellFormed($Valid) | Should -BeTrue -Because "'$Valid' is a well-formed RFC 5646 tag"
    }
    foreach ($Invalid in @('', 'en-a', 'en_US', '123', 'en--US', '-en', 'en-', 'en-u-ca-u-tz', 'en-1996-1996', 'abcdefghi', 'x-', 'en-x')) {
      [Dumplings.WinGet.ManifestLocale]::IsWellFormed($Invalid) | Should -BeFalse -Because "'$Invalid' is not a well-formed RFC 5646 tag"
    }
  }

  It 'keeps ManagedCabinet free of kernel32.dll P/Invokes' {
    $CabSrc = Get-Content -LiteralPath (Join-Path $Script:PluginsRoot 'Plugins/Installer.Toolkit/Source/Managed/InstallerInfrastructure/ManagedCabinet.cs') -Raw
    $CabSrc | Should -Not -Match 'DllImport\s*\(\s*"kernel32\.dll"'
  }

  It 'extracts PE version info and Authenticode signer metadata portably on a signed PE' -Skip:(-not $IsWindows) {
    $PwshExe = Get-Item -LiteralPath (Get-Process -Id $PID).Path
    $Mod = Get-Module -Name InstallerAnalyzer | Select-Object -First 1
    $NativeVer = & $Mod { param($f) Get-InstallerFileVersionEvidence -File $f } $PwshExe
    $PortableVer = & $Mod { param($f) Get-InstallerFileVersionEvidence -File $f -PortableOnly } $PwshExe
    $PortableVer.ProductName | Should -BeExactly $NativeVer.ProductName
    $PortableVer.CompanyName | Should -BeExactly $NativeVer.CompanyName
    $PortableVer.OriginalName | Should -BeExactly $NativeVer.OriginalName

    $NativeAuth = & $Mod { param($p) Get-InstallerAuthenticodeEvidence -Path $p } $PwshExe.FullName
    $PortableAuth = & $Mod { param($p) Get-InstallerAuthenticodeEvidence -Path $p -PortableOnly } $PwshExe.FullName
    if ($null -ne $NativeAuth.SignerCertificate) {
      $PortableAuth.Status | Should -BeExactly 'UnverifiedPortable'
      $PortableAuth.SignerCertificate | Should -Not -BeNullOrEmpty
      $PortableAuth.SignerCertificate.Subject | Should -BeExactly $NativeAuth.SignerCertificate.Subject
      $PortableAuth.SignerCertificate.Thumbprint | Should -BeExactly $NativeAuth.SignerCertificate.Thumbprint
    }
  }

  It 'loads Browser.Common WebDriverLeasePool with guarded Windows P/Invokes and POSIX fallback' {
    Import-DumplingsBrowserLeasePool
    ([Management.Automation.PSTypeName]'Dumplings.WebDriver.WebDriverLeasePool').Type | Should -Not -BeNullOrEmpty
    $PoolSrc = Get-Content -LiteralPath (Join-Path $Script:PluginsRoot 'Plugins/Browser.Common/Source/Managed/Browser/WebDriverLeasePool.cs') -Raw
    $PoolSrc | Should -Match 'OperatingSystem\.IsWindows\(\)'
    $PoolSrc | Should -Match 'BuildPosixProcessChildrenMap'
  }

  It 'downloads and resolves redirects via PortableHttpDownloader (SocketsHttpHandler) with expected headers and SHA-256' {
    $Payload = [Text.Encoding]::UTF8.GetBytes(('PortableHttpDownloader payload test ' * 128))
    $ExpectedSha = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Payload))

    # Pick a free ephemeral loopback port.
    $Tcp = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $Tcp.Start()
    $Port = $Tcp.LocalEndpoint.Port
    $Tcp.Stop()

    $Prefix = "http://127.0.0.1:${Port}/"
    $Listener = [Net.HttpListener]::new()
    $Listener.Prefixes.Add($Prefix)
    $Listener.Start()
    $CapturedHeaders = @{}
    try {
      $Dest = Join-Path $TestDrive 'portable-download.bin'
      $Headers = [Collections.Generic.Dictionary[string, string]]::new()
      $Headers['X-Custom'] = 'DumplingsTest'
      $Ua = 'winget-cli WindowsPackageManager/1.10.0 DesktopAppInstaller/Microsoft.DesktopAppInstaller v1.25.0.0'

      # PortableHttpDownloader runs on a background task; serve the 2-hop redirect + GET on the test thread.
      $Op = [Dumplings.WinGetDownload.PortableHttpDownloader]::StartDownload('WinINet', "${Prefix}redirect", $Dest, $Ua, $Headers, $null, $false, 10, 10, 0, 30)
      try {
        $Ctx1 = $Listener.GetContext()
        $Ctx1.Response.StatusCode = 302
        $Ctx1.Response.Headers['Location'] = "${Prefix}installer.bin"
        $Ctx1.Response.Close()

        $Ctx2 = $Listener.GetContext()
        $CapturedHeaders['User-Agent'] = [string]$Ctx2.Request.Headers['User-Agent']
        $CapturedHeaders['Accept'] = [string]$Ctx2.Request.Headers['Accept']
        $CapturedHeaders['X-Custom'] = [string]$Ctx2.Request.Headers['X-Custom']
        $Ctx2.Response.StatusCode = 200
        $Ctx2.Response.ContentType = 'application/octet-stream'
        $Ctx2.Response.ContentLength64 = $Payload.Length
        $Ctx2.Response.OutputStream.Write($Payload, 0, $Payload.Length)
        $Ctx2.Response.Close()

        $Result = $Op.Result
      } finally { $Op.Dispose() }

      $Result.Success | Should -BeTrue -Because $Result.ErrorMessage
      $Result.HttpStatusCode | Should -Be 200
      $Result.FinalUri | Should -BeExactly "${Prefix}installer.bin"
      $Result.BytesDownloaded | Should -Be $Payload.Length
      $Result.Sha256 | Should -BeExactly $ExpectedSha
      $CapturedHeaders['User-Agent'] | Should -BeExactly $Ua
      $CapturedHeaders['Accept'] | Should -BeExactly '*/*'
      $CapturedHeaders['X-Custom'] | Should -BeExactly 'DumplingsTest'

      $HeadOp = [Dumplings.WinGetDownload.PortableHttpDownloader]::StartRedirectResolution('WinINet', "${Prefix}installer.bin", 'HEAD', $Ua, $Headers, $null, 10, 10)
      try {
        $Ctx3 = $Listener.GetContext()
        $Ctx3.Response.StatusCode = 200
        $Ctx3.Response.ContentType = 'application/octet-stream'
        $Ctx3.Response.ContentLength64 = $Payload.Length
        $Ctx3.Response.Close()
        $HeadRes = $HeadOp.Result
      } finally { $HeadOp.Dispose() }
      $HeadRes.Success | Should -BeTrue -Because $HeadRes.ErrorMessage
      $HeadRes.HttpStatusCode | Should -Be 200
      $HeadRes.ContentLength | Should -Be $Payload.Length
    } finally {
      try { $Listener.Stop() } catch { $null = $_ }
      try { $Listener.Close() } catch { $null = $_ }
    }
  }
}
