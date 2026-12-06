# SPDX-License-Identifier: Apache-2.0

. (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/TestFixture.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsixHttpRangeTestServer.ps1')
  foreach ($Name in 'Runtime', 'Binary', 'InstallerDiagnostics') {
    Import-Module (Resolve-DumplingsTestModulePath "Plugins/Installer.Toolkit/Libraries/Infrastructure/$Name.psm1") -ErrorAction Stop
  }
  Import-Module (Resolve-DumplingsTestModulePath 'Plugins/Installer.MSIX/Libraries/Installers/MSIX.psm1') -ErrorAction Stop
  Import-Module (Resolve-DumplingsTestModulePath 'Plugins/WinGet.Download/Libraries/WinGet/WinGetDownload.psm1') -ErrorAction Stop
  Get-Command -Name New-WinGetHttpRangeStream -ErrorAction Stop | Out-Null
}

Describe 'MSIX HTTP range inspection' {
  It 'closes its owned stream after both successful and failed parsing' {
    $Path = Join-Path $TestDrive 'owned.msix'
    $Zip = [IO.Compression.ZipFile]::Open($Path, 'Create')
    try {
      $Parts = @{
        '[Content_Types].xml' = 'types'
        'AppxBlockMap.xml'    = 'map'
        'AppxManifest.xml'    = '<Package xmlns="http://schemas.microsoft.com/appx/manifest/foundation/windows10"><Identity Name="Example.App" Publisher="CN=Example" Version="1.2.3.4"/></Package>'
      }
      foreach ($Part in $Parts.GetEnumerator()) {
        $Entry = $Zip.CreateEntry($Part.Key).Open()
        try { $Entry.Write([Text.Encoding]::UTF8.GetBytes($Part.Value)) } finally { $Entry.Dispose() }
      }
    } finally { $Zip.Dispose() }

    $script:Opened = [IO.File]::OpenRead($Path)
    Mock New-WinGetHttpRangeStream -ModuleName MSIX { $script:Opened }
    $Meta = Get-MSIXTopLevelInfo -Uri 'http://127.0.0.1/fixture'
    $Meta.PackageKind | Should -BeExactly 'Package'
    $script:Opened.CanRead | Should -BeFalse
    $script:Opened = [IO.File]::OpenRead($Path)
    { Get-MSIXTopLevelInfo -Uri 'http://127.0.0.1/fixture' -MaximumArchiveReadBytes 32 } | Should -Throw
    $script:Opened.CanRead | Should -BeFalse
    Should -Invoke New-WinGetHttpRangeStream -ModuleName MSIX -Exactly -Times 2 -ParameterFilter { $Uri -eq 'http://127.0.0.1/fixture' }
  }

  It 'does not fall back when the server ignores Range' {
    $Path = Join-Path $TestDrive 'range-ignored.msix'
    [IO.File]::WriteAllBytes($Path, [byte[]]::new(128))
    $Server = Start-MSIXHttpTestServer -Path $Path -IgnoreRange
    try { { Get-MSIXTopLevelInfo -Uri $Server.Uri } | Should -Throw '*returned a full response*' }
    finally { Stop-MSIXHttpTestServer $Server }
    $Gets = @($Server.Requests.ToArray().Where({ $_.Request -like 'GET *' }))
    $Gets.Count | Should -Be 1
    $Gets[0].Range | Should -Match '^bytes='
  }

  It 'matches delivered bytes and full-file metadata for <Name>' -Tag RealFixture -ForEach @(
    @{
      Name     = 'Lamina MSIX'
      Kind     = 'Package'
      Relative = 'Installers/MSIX/Chill-Astro.LaminaCalculator/11.28000.16.0/Lamina_11.28000.16.0_x64.msix'
      Sha256   = '05E143326089C6FCDBB3A061059720BC7CC6B9D860E897FAFA3584531BE98710'
    }
    @{
      Name     = 'NanaZip MSIX bundle'
      Kind     = 'Bundle'
      Relative = 'Installers/MSIX/M2Team.NanaZip/7.0.1882.0/NanaZip_7.0.1882.0.msixbundle'
      Sha256   = 'C32C33E5A59A0D02DB89F1E85889F942CD7B22AD81110289214187C20E2B6168'
    }
  ) {
    $Path = Resolve-DumplingsTestFixturePath -RelativePath $Relative
    if (![IO.File]::Exists($Path)) {
      Set-ItResult -Skipped -Because "Pinned fixture is not cached: $Relative"
      return
    }
    Get-DumplingsTestFixtureHash -Path $Path | Should -BeExactly $Sha256
    $Full = [IO.File]::OpenRead($Path)
    try {
      $Local = Get-MSIXTopLevelInfo -Stream $Full
      $Server = Start-MSIXHttpTestServer -Path $Path
      try { $Remote = Get-MSIXTopLevelInfo -Uri $Server.Uri }
      finally { Stop-MSIXHttpTestServer $Server }

      $Remote.PackageKind | Should -BeExactly $Kind
      $Remote.PackageKind | Should -BeExactly $Local.PackageKind
      $Remote.ManifestPath | Should -BeExactly $Local.ManifestPath
      $Remote.Manifest.OuterXml | Should -BeExactly $Local.Manifest.OuterXml
      $Remote.SignatureSha256 | Should -BeExactly (Get-MSIXSignatureHash -Path $Path)
      $Remote.ArchiveBytesRead | Should -Be $Local.ArchiveBytesRead
      $Gets = @($Server.Requests.ToArray().Where({ $_.Request -like 'GET *' }))
      $Gets.Count | Should -BeGreaterThan 0
      $Gets.Status | Should -Not -Contain '200 OK'
      $Received = ($Gets | Measure-Object -Property BodyBytes -Sum).Sum
      $Received | Should -BeGreaterThan 0
      $Received | Should -BeLessThan $Full.Length
      Write-Verbose "${Name}: $Received response bytes across $($Gets.Count) GETs vs $($Full.Length) whole-file bytes." -Verbose:($env:DUMPLINGS_TEST_RANGE_METRICS -eq '1')

      # Independently read bytes through the transport at the prefix, across a likely page
      # boundary, and at EOF; matching decoded XML alone would not check seek accuracy.
      $Server = Start-MSIXHttpTestServer -Path $Path
      $Stream = $null
      try {
        $Stream = New-WinGetHttpRangeStream -Uri $Server.Uri
        $Stream.Length | Should -Be $Full.Length
        foreach ($Offset in 0L, 65520L, ($Full.Length - 64)) {
          $Full.Position = $Stream.Position = $Offset
          $Expected = [byte[]]::new(64)
          $Actual = [byte[]]::new(64)
          $Full.ReadExactly($Expected)
          $Stream.ReadExactly($Actual)
          [Convert]::ToHexString($Actual) | Should -BeExactly ([Convert]::ToHexString($Expected))
        }
      } finally {
        if ($Stream) { $Stream.Dispose() }
        Stop-MSIXHttpTestServer $Server
      }
    } finally { $Full.Dispose() }
  }
}
