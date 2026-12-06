#Requires -Version 7.4
# SPDX-License-Identifier: MIT

Describe 'Advanced Installer bounded stream MSI selection' {
  BeforeAll {
    . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
    $Root = $Script:DumplingsPluginRoot
    $Infra = Join-Path $Root 'Plugins/Installer.Toolkit/Libraries/Infrastructure'
    foreach ($Module in 'Runtime', 'Binary', 'FileSystem', 'InstallerDiagnostics') { Import-Module (Join-Path $Infra "$Module.psm1") -DisableNameChecking }
    $Parser = Join-Path $Root 'Plugins/Installer.AdvancedInstaller/Libraries/Installers/AdvancedInstaller.psm1'
    $HadParser = [bool](Get-Module -Name AdvancedInstaller -All | Where-Object Path -CEQ $Parser)
    $ParserModule = Import-Module $Parser -PassThru
    $Command = $ParserModule.ExportedFunctions['Get-AdvancedInstallerMsiRange']
    Import-Module (Join-Path $Root 'Plugins/WinGet.Download/Libraries/WinGet/WinGetDownload.psm1') -ErrorAction Stop
    if (!('Dumplings.Tests.HttpRangeFixture' -as [type])) { Add-Type -LiteralPath (Join-Path $Root 'Tests/Services/WinGetHttpRangeFixture.cs') }
    $ZipPath = Resolve-DumplingsTestFixturePath (Resolve-DumplingsTestFixtureCatalogPath 'AccountResetInstaller.zip')
    $ExePath = Join-Path $TestDrive 'AccountResetInstaller.exe'
    if (Test-Path -LiteralPath $ZipPath -PathType Leaf) {
      (Get-DumplingsTestFixtureHash -Path $ZipPath) | Should -BeExactly 'E1E2E1391F6EE398FDE9C1F9282EA1F97E2E51E26E5CACFF31FAFA1174DEAD27'
      $Zip = [IO.Compression.ZipFile]::OpenRead($ZipPath)
      try { [IO.Compression.ZipFileExtensions]::ExtractToFile($Zip.GetEntry('AccountResetInstaller.exe'), $ExePath) }
      finally { $Zip.Dispose() }
    }
    function Open-Fixture {
      if (![IO.File]::Exists($ExePath)) { Set-ItResult -Skipped -Because 'Pinned Cjwdev archive is not cached.'; return }
      $Stream = [IO.File]::OpenRead($ExePath)
      $Stream.Position = 7
      return , $Stream
    }
  }

  AfterAll {
    if (!$HadParser) { Get-Module -Name AdvancedInstaller -All | Where-Object Path -CEQ $Parser | Remove-Module }
  }

  It 'discovers and decodes the selected member without resolving a filesystem path' -Tag RealFixture {
    $Stream = Open-Fixture
    if (!$Stream) { return }
    & $ParserModule {
      Mock Get-Item -ModuleName AdvancedInstaller { throw 'The stream-only parser must not resolve paths.' }
    }
    $Seen = @{}
    try {
      $Reader = {
        param($Stream, $Offset, $Length)
        $Seen.View = $Stream
        $Seen.Offset = $Offset
        $Seen.Length = $Stream.Length
        [pscustomobject]@{
          Status = 'Complete'; EvidenceOnly = $true; WholeFileVerified = $false; TransformsApplied = $false
          Metadata = @{ Sha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Stream)) }
        }
      }.GetNewClosure()
      $R = & $Command -Stream $Stream -Architecture x64 -MaximumReadBytes 2MB -ReadMsi $Reader
      $R.Status | Should -BeExactly 'Supported' -Because $R.Diagnostic
      $R.SelectedMsiPath | Should -BeExactly 'AccountResetInstaller.x64.msi'
      $R.Offset | Should -Be 1015296
      $R.Length | Should -Be 564736
      $R.PrefixXorBytes | Should -Be 512
      $R.Info.Metadata.Sha256 | Should -BeExactly 'B91113D02CEB6C94CF7EF4059183D6923199EDA82885692B2C8A204E60BF1818'
      $R.BytesRead | Should -BeGreaterThan $R.Length
      $R.WholeFileVerified | Should -BeFalse
      $Seen.Offset | Should -Be 0
      $Seen.Length | Should -Be $R.Length
      $Seen.View.CanRead | Should -BeFalse
      $Stream.CanRead | Should -BeTrue
      $Stream.Position | Should -Be 7
    } finally { $Stream.Dispose() }
  }

  It 'preserves LimitExceeded during <Phase> without publishing a mapping' -Tag RealFixture -ForEach @(
    @{ Phase = 'footer search'; Limit = 512 }
    @{ Phase = 'footer candidate validation'; Limit = 1MB }
  ) {
    $Stream = Open-Fixture
    if (!$Stream) { return }
    try {
      $R = & $Command -Stream $Stream -Architecture x86 -MaximumReadBytes $Limit -ReadMsi { throw 'Unexpected callback.' }
      $R.Status | Should -BeExactly 'Incomplete'
      $R.Reason | Should -BeExactly 'LimitExceeded'
      $R.Offset | Should -BeNullOrEmpty
      $R.Info | Should -BeNullOrEmpty
      $R.BytesRead | Should -BeLessOrEqual $Limit
      $Stream.Position | Should -Be 7
    } finally { $Stream.Dispose() }
  }

  It 'charges callback bytes to the same budget and discards partial callback output' -Tag RealFixture {
    $Stream = Open-Fixture
    if (!$Stream) { return }
    $Seen = @{}
    try {
      $Discovery = & $Command -Stream $Stream -Architecture x86
      $Discovery.Status | Should -BeExactly 'Supported'
      $Reader = {
        param($Stream)
        $Seen.View = $Stream
        'uncommitted'
        $null = $Stream.ReadByte()
        $null = $Stream.ReadByte()
      }.GetNewClosure()
      $R = & $Command -Stream $Stream -Architecture x86 -MaximumReadBytes ($Discovery.BytesRead + 1) -ReadMsi $Reader
      $R.Reason | Should -BeExactly 'LimitExceeded'
      $R.BytesRead | Should -Be ($Discovery.BytesRead + 1)
      $R.Offset | Should -BeNullOrEmpty
      $R.Info | Should -BeNullOrEmpty
      $Seen.View.CanRead | Should -BeFalse
      $Stream.Position | Should -Be 7
    } finally { $Stream.Dispose() }
  }

  It 'rejects <Kind> <Flag> without publishing a mapping or metadata' -Tag RealFixture -ForEach @(
    foreach ($Flag in 'EvidenceOnly', 'WholeFileVerified', 'TransformsApplied') {
      foreach ($Kind in 'missing', 'null', 'coercible string', 'coercible number', 'wrong Boolean') {
        @{ Flag = $Flag; Kind = $Kind }
      }
    }
  ) {
    $Stream = Open-Fixture
    if (!$Stream) { return }
    try {
      $Envelope = [ordered]@{ Status = 'Complete'; EvidenceOnly = $true; WholeFileVerified = $false; TransformsApplied = $false; Metadata = @{ ProductCode = 'untrusted' } }
      $Expected = $Envelope[$Flag]
      switch ($Kind) {
        'missing' { $Envelope.Remove($Flag) }
        'null' { $Envelope[$Flag] = $null }
        'coercible string' { $Envelope[$Flag] = $Expected.ToString() }
        'coercible number' { $Envelope[$Flag] = [int]$Expected }
        'wrong Boolean' { $Envelope[$Flag] = !$Expected }
      }
      $Reader = { $Envelope }.GetNewClosure()
      $R = & $Command -Stream $Stream -Architecture x86 -ReadMsi $Reader
      $R.Status | Should -BeExactly 'Incomplete'
      $R.Reason | Should -BeExactly 'Malformed'
      $R.Diagnostic | Should -Match 'atomic partial evidence'
      $R.Offset | Should -BeNullOrEmpty
      $R.Info | Should -BeNullOrEmpty
      $Stream.Position | Should -Be 7
    } finally { $Stream.Dispose() }
  }

  It 'passes valid incomplete MSI evidence through without replacing it' -Tag RealFixture {
    $Stream = Open-Fixture
    if (!$Stream) { return }
    try {
      $Envelope = [ordered]@{ Status = 'Incomplete'; Reason = 'LimitExceeded'; EvidenceOnly = $true; WholeFileVerified = $false; TransformsApplied = $false; Metadata = $null }
      $R = & $Command -Stream $Stream -Architecture x86 -ReadMsi ({ $Envelope }.GetNewClosure())
      $R.Status | Should -BeExactly 'Supported'
      [object]::ReferenceEquals($R.Info, $Envelope) | Should -BeTrue
      $R.Info.Reason | Should -BeExactly 'LimitExceeded'
    } finally { $Stream.Dispose() }
  }

  It 'rejects declared sibling media without resolving local files' -Tag RealFixture {
    $Path = Resolve-DumplingsTestFixturePath 'Builders/AdvancedInstaller/6.4/diehard-external-64.exe'
    if (![IO.File]::Exists($Path)) { Set-ItResult -Skipped -Because 'Pinned external media is not cached.'; return }
    (Get-DumplingsTestFixtureHash -Path $Path) | Should -BeExactly '6F362921FDE3AF4950EAFEAA0F17438D2D7006A3BC20F1B4E5AE108DBC5EEDFE'
    & $ParserModule {
      Mock Get-Item -ModuleName AdvancedInstaller { throw 'The stream-only parser must not resolve paths.' }
    }
    $Stream = [IO.File]::OpenRead($Path)
    try {
      $R = & $Command -Stream $Stream -Architecture x86 -ReadMsi { throw 'Unexpected callback.' }
      $R.Status | Should -BeExactly 'Unsupported'
      $R.Reason | Should -BeExactly 'UnsupportedMedia'
      $R.Offset | Should -BeNullOrEmpty
      $R.Info | Should -BeNullOrEmpty
    } finally { $Stream.Dispose() }
  }

  It 'keeps a changed object atomic through a cold production range stream' -Tag RealFixture {
    if (![IO.File]::Exists($ExePath)) { Set-ItResult -Skipped -Because 'Pinned Cjwdev archive is not cached.'; return }
    $Fixture = [Dumplings.Tests.HttpRangeFixture]::FromFile('ChangedTag', $ExePath)
    $Remote = $null
    try {
      $Remote = New-WinGetHttpRangeStream -Uri $Fixture.Url -RecordRanges
      $Remote.Position = 7
      $R = & $Command -Stream $Remote -Architecture x64 -ReadMsi { throw 'Unexpected callback.' }
      $R.Status | Should -BeExactly 'Incomplete'
      $R.Reason | Should -BeExactly 'ReadError'
      $R.Offset | Should -BeNullOrEmpty
      $R.Info | Should -BeNullOrEmpty
      $Remote.Position | Should -Be 7
      $Remote.ResponseBytesRead | Should -Be 1
      $Remote.RequestsUsed | Should -Be 2
      $Remote.CompletedRanges.Count | Should -Be 1
      $Fixture.Requests.Count | Should -Be 2
    } finally { ${Remote}?.Dispose(); $Fixture.Dispose() }
  }
}
