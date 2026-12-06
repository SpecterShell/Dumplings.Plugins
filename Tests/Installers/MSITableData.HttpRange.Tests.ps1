#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

. (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')

Describe 'MSI table rows over HTTP ranges' -Tag RealFixture {
  BeforeAll {
    . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
    $Root = $Script:DumplingsPluginRoot
    Import-Module "$Root/Plugins/Installer.MSI/Libraries/Installers/MSIPartial.psm1" -ErrorAction Stop
    Import-Module "$Root/Plugins/WinGet.Download/Libraries/WinGet/WinGetDownload.psm1" -ErrorAction Stop
    if (!('Dumplings.Tests.HttpRangeFixture' -as [type])) {
      Add-Type -LiteralPath "$Root/Tests/Services/WinGetHttpRangeFixture.cs"
    }
    $Path = Resolve-DumplingsTestFixturePath (Resolve-DumplingsTestFixtureCatalogPath 'ScreenToGif-2.43.2-x64.msi')
  }

  It 'preserves the first transport error and reports an already failed stream as incomplete' {
    $Server = [Dumplings.Tests.HttpRangeFixture]::new('LaterFull', 8192, $null)
    $Remote = $null
    try {
      $Remote = New-WinGetHttpRangeStream -Uri $Server.Url
      $First = Get-MsiTableData $Remote -Table Property
      $First.Status | Should -BeExactly 'Incomplete'
      $First.Reason | Should -BeExactly 'ReadError'
      $First.Diagnostic | Should -Not -BeLike '*after a failed*'
      $First.Tables | Should -BeNullOrEmpty
      $Second = Get-MsiTableData $Remote -Table Property
      $Second.Status | Should -BeExactly 'Incomplete'
      $Second.Reason | Should -BeExactly 'ReadError'
      $Second.Tables | Should -BeNullOrEmpty
    } finally {
      ${Remote}?.Dispose()
      $Server.Dispose()
    }
  }

  It 'matches local rows without fetching the complete installer' {
    if (!(Test-Path -LiteralPath $Path)) { Set-ItResult -Skipped -Because 'Offline ScreenToGif MSI is unavailable.'; return }
    $Bytes = [IO.File]::ReadAllBytes($Path)
    $Server = [Dumplings.Tests.HttpRangeFixture]::new('Normal', $Bytes.Length, $Bytes)
    $Local = [IO.File]::OpenRead($Path)
    $Remote = $null
    try {
      $Remote = New-WinGetHttpRangeStream -Uri $Server.Url -MaxBytes 1MB -MaxRequests 64
      $Expected = Get-MsiTableData $Local -Table Property, Directory, Component
      $Remote.Position = 17
      $Actual = Get-MsiTableData $Remote -Table Property, Directory, Component
      $Actual.Status | Should -BeExactly 'Complete' -Because $Actual.Diagnostic
      ($Actual.Tables | ConvertTo-Json -Depth 15 -Compress) | Should -BeExactly ($Expected.Tables | ConvertTo-Json -Depth 15 -Compress)
      $Remote.Position | Should -Be 17
      $Remote.CanRead | Should -BeTrue
      $Remote.ResponseBytesRead | Should -BeLessThan $Bytes.Length
      $Remote.ResponseBytesRead | Should -BeLessOrEqual 1MB
      $Remote.RequestsUsed | Should -BeLessOrEqual 64
      $Actual.BytesRead | Should -BeLessThan $Bytes.Length
      $Failed = Get-MsiTableData $Remote -Table Property -MaximumReadBytes 512
      $Failed.Status | Should -BeExactly 'Incomplete'
      $Failed.Reason | Should -BeExactly 'LimitExceeded'
      $Failed.Tables | Should -BeNullOrEmpty
      $Remote.Position | Should -Be 17
    } finally {
      ${Remote}?.Dispose()
      $Local.Dispose()
      $Server.Dispose()
    }
  }
}
