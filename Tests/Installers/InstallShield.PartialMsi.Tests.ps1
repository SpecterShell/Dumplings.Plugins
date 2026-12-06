#Requires -Version 7.4
# SPDX-License-Identifier: MIT
. (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
  . (Join-Path $PSScriptRoot '../Support/PartialPeFixture.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiTableDataFixture.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsixHttpRangeTestServer.ps1')
  $Root = $Script:DumplingsPluginRoot
  foreach ($Name in 'Runtime', 'Binary', 'FileSystem', 'Archive', 'PE') {
    Import-Module "$Root/Plugins/Installer.Toolkit/Libraries/Infrastructure/$Name.psm1" -ErrorAction Stop
  }
  Import-Module "$Root/Plugins/Content.Text/Libraries/Data/Text.psm1" -ErrorAction Stop
  Import-Module "$Root/Plugins/Data.Object/Libraries/Data/Object.psm1" -ErrorAction Stop
  Import-Module "$Root/Plugins/Installer.InstallShield/Libraries/Installers/InstallShieldContainer.psm1" -ErrorAction Stop
  Import-Module "$Root/Plugins/Installer.MSI/Libraries/Installers/MSIPartial.psm1" -ErrorAction Stop

  function New-TestInstallShieldType4 {
    param ([object[]]$Entries, [uint32]$Type = 4)

    $Overlay = [IO.MemoryStream]::new()
    try {
      $Header = [byte[]]::new(46)
      [Text.Encoding]::ASCII.GetBytes('ISSetupStream').CopyTo($Header, 0)
      [BitConverter]::GetBytes([uint16]$Entries.Count).CopyTo($Header, 14)
      [BitConverter]::GetBytes($Type).CopyTo($Header, 16)
      $Overlay.Write($Header)
      $Offsets = @(foreach ($Entry in $Entries) {
          $Magic = [byte[]](0x13, 0x35, 0x86, 0x07)
          $Name = [Text.Encoding]::Unicode.GetBytes($Entry.Name + [char]0)
          $Seed = [Text.Encoding]::UTF8.GetBytes($Entry.Name)
          $Packed = [IO.MemoryStream]::new()
          try {
            $Zlib = [IO.Compression.ZLibStream]::new($Packed, [IO.Compression.CompressionLevel]::Fastest, $true)
            try { $Zlib.Write([byte[]]$Entry.Data) } finally { $Zlib.Dispose() }
            $Bytes = $Packed.ToArray()
          } finally { $Packed.Dispose() }
          if ($Entry.Truncate) { $Bytes = $Bytes[0..($Bytes.Length - 3)] }
          if ($Entry.BadChecksum) { $Bytes[-1] = $Bytes[-1] -bxor 0x80 }

          # Invert the observed type-4 nibble transform to make a fixture, not a decoder.
          for ($I = 0; $I -lt $Bytes.Length; $I++) {
            $KeyIndex = ($I % 1024) % $Seed.Length
            $V = (0xff -bxor $Bytes[$I]) -bxor $Seed[$KeyIndex] -bxor $Magic[$KeyIndex % $Magic.Length]
            $Bytes[$I] = (($V -shl 4) -bor ($V -shr 4)) -band 0xff
          }
          $Attribute = [byte[]]::new(48)
          [BitConverter]::GetBytes([uint32]$Name.Length).CopyTo($Attribute, 0)
          [BitConverter]::GetBytes([uint32]($Entry.Flags ?? 6)).CopyTo($Attribute, 4)
          [BitConverter]::GetBytes([uint32]$Bytes.Length).CopyTo($Attribute, 10)
          [BitConverter]::GetBytes([uint16]1).CopyTo($Attribute, 22)
          $Overlay.Write($Attribute)
          $Overlay.Write($Name)
          $Overlay.Position
          $Overlay.Write([byte[]]$Bytes)
        })
      $Pe = (New-TestPartialPe -UnrelatedBytes 0).Bytes
      [pscustomobject]@{ Bytes = [byte[]]($Pe + $Overlay.ToArray()); OverlayOffset = $Pe.Length; DataOffsets = @($Offsets | ForEach-Object { $Pe.Length + $_ }) }
    } finally { $Overlay.Dispose() }
  }

  if (-not ('InstallShieldPartialTestRestoreStream' -as [type])) {
    Add-Type -TypeDefinition @'
using System.IO;
public sealed class InstallShieldPartialTestRestoreStream : MemoryStream
{
    public bool RejectRestore { get; set; }
    public InstallShieldPartialTestRestoreStream(byte[] data) : base(data, false) { }
    public override long Position
    {
        get => base.Position;
        set
        {
            if (RejectRestore && value == 17) throw new IOException("Fixture launcher position restore failed.");
            base.Position = value;
        }
    }
}
'@
  }

  $FixtureRelativePath = 'Builders/InstallShield/2026R1/Differential/InstallScriptMSI/setup.exe'
  $PinnedHash = '42006EE3052B93960DFB3E126A846A18072E8A47C3D2C142D1D30EEE1E2F4B4B'
  $DecodedHash = 'DB89B49B22076115E567934CACCB8AA04705EB3B1B9FE48B0B58CFF26EA4E283'
  $SpoolCommand = Get-Command New-InstallerSeekableStream -ErrorAction Stop
}

Describe 'InstallShield type-4 selected MSI partial evidence' -Tag Offline {
  BeforeEach {
    $Msi = (New-TestMsiPropertyMember).Bytes
    $Ini = "[Startup]`nPackageName=chosen.msi`n[chosen.msi]`nLocation=media\chosen.msi`n"
    $Entries = @(
      @{ Name = 'chosen.msi'; Data = [byte[]](1, 2, 3); Flags = 0 }
      @{ Name = 'media\chosen.msi'; Data = $Msi }
      @{ Name = 'Setup.ini'; Data = [Text.Encoding]::ASCII.GetBytes($Ini) }
    )
    $Trace = @{ Calls = 0; Spools = [Collections.Generic.List[string]]::new() }
    Mock New-InstallerSeekableStream -ModuleName InstallShieldContainer {
      $Context = & $SpoolCommand -SourceStream $SourceStream -MaximumBytes $MaximumBytes -MemoryThresholdBytes $MemoryThresholdBytes
      if ($Context.TemporaryPath) { $Trace.Spools.Add($Context.TemporaryPath) }
      $Context
    }
    Mock Invoke-InstallShieldExtraction -ModuleName InstallShieldContainer { throw 'Partial inspection must not call full extraction.' }
    $Source = $null
    $Reader = {
      param ($Stream, $Offset, $Length, $MaximumReadBytes)
      $Trace.Calls++
      $Trace.ReaderStream = $Stream
      $Trace.ReaderBudget = $MaximumReadBytes
      $Trace.ReaderOffset = $Offset
      $Trace.ReaderPosition = $Stream.Position
      $Trace.ReaderLength = $Length
      Get-MsiPartialInspection -Stream $Stream -Offset $Offset -Length $Length -MaximumReadBytes $MaximumReadBytes
    }
  }

  AfterEach {
    if ($Source) {
      $Source.CanRead | Should -BeTrue
      $Source.Position | Should -Be 17
      $Source.Dispose()
    }
    foreach ($Spool in $Trace.Spools) { [IO.File]::Exists($Spool) | Should -BeFalse }
    if ($Trace.ReaderStream) { $Trace.ReaderStream.CanRead | Should -BeFalse }
    Should -Invoke Invoke-InstallShieldExtraction -ModuleName InstallShieldContainer -Times 0 -Exactly
  }

  It 'uses the authored nonfirst member in an exact borrowed launcher range' {
    $Fixture = New-TestInstallShieldType4 $Entries
    $Prefix = 47
    $Bytes = [byte[]]::new($Prefix + $Fixture.Bytes.Length + 23)
    $Fixture.Bytes.CopyTo($Bytes, $Prefix)
    $Source = [IO.MemoryStream]::new($Bytes, $false)
    $Source.Position = 17
    $Actual = Get-InstallShieldPartialMsiInfo -Stream $Source -Offset $Prefix -Length $Fixture.Bytes.Length `
      -MaximumSpoolBytes $Msi.Length -MaximumMsiReadBytes 64KB -ReadMsi $Reader
    $Actual.Status | Should -BeExactly 'Complete' -Because $Actual.Diagnostic
    $Actual.Selection.FilePath | Should -BeExactly 'media\chosen.msi'
    $Actual.Selection.RecordIndex | Should -Be 1
    $Actual.Selection.SetupIniRecordIndex | Should -Be 2
    $Actual.Selection.CatalogOffset | Should -Be ($Prefix + $Fixture.OverlayOffset)
    $Actual.Selection.EncodedOffset | Should -Be ($Prefix + $Fixture.DataOffsets[1])
    $Actual.Selection.DecodedLength | Should -Be $Msi.Length
    $Actual.Metadata.Msi.Metadata.Properties.ProductName | Should -BeExactly 'Portable fixture'
    $Actual.WholeFileVerified | Should -BeFalse
    $Actual.BytesRead | Should -BeLessThan $Fixture.Bytes.Length
    $Trace.Calls | Should -Be 1
    $Trace.Spools | Should -HaveCount 1
    $Trace.ReaderBudget | Should -Be 64KB
    $Trace.ReaderOffset | Should -Be 0
    $Trace.ReaderPosition | Should -Be 0
    $Trace.ReaderLength | Should -Be $Msi.Length
  }

  It 'accepts typed base tables from an injected callback with explicit Boolean claims' {
    $Source = [IO.MemoryStream]::new((New-TestInstallShieldType4 $Entries).Bytes, $false)
    $Source.Position = 17
    $Actual = Get-InstallShieldPartialMsiInfo -Stream $Source -MaximumSpoolBytes $Msi.Length -ReadMsi {
      param ($Stream, $Offset, $Length, $MaximumReadBytes)
      $Trace.ReaderStream = $Stream
      $Data = Get-MsiTableData -Stream $Stream -Offset $Offset -Length $Length -MaximumReadBytes $MaximumReadBytes -Table Property
      [pscustomobject]@{
        Status = $Data.Status; Reason = $Data.Reason; Diagnostic = $Data.Diagnostic
        EvidenceOnly = $Data.EvidenceOnly; WholeFileVerified = $false; TransformsApplied = $false
        Metadata = if ($Data.Status -ceq 'Complete') { [pscustomobject]@{ Tables = $Data.Tables } }
      }
    }
    $Actual.Status | Should -BeExactly 'Complete' -Because $Actual.Diagnostic
    $Table = $Actual.Metadata.Msi.Metadata.Tables[0]
    $Table.Name | Should -BeExactly 'Property'
    $Table.GetValue(1, 'Value') | Should -BeExactly 'Portable fixture'
  }

  It 'fails closed before reading MSI for <Case>' -ForEach @(
    @{ Case = 'other overlay type'; Expected = 'Unsupported' }
    @{ Case = 'no root Setup.ini'; Expected = 'Unsupported' }
    @{ Case = 'external location'; Expected = 'Unsupported' }
    @{ Case = 'missing authored location'; Expected = 'Malformed' }
    @{ Case = 'traversing location'; Expected = 'Malformed' }
    @{ Case = 'wildcard location'; Expected = 'Malformed' }
    @{ Case = 'duplicate MSI name'; Expected = 'Malformed' }
    @{ Case = 'duplicate root Setup.ini'; Expected = 'Malformed' }
    @{ Case = 'duplicate authored location'; Expected = 'Malformed' }
    @{ Case = 'unproven transform'; Expected = 'Unsupported' }
    @{ Case = 'truncated catalog'; Expected = 'Malformed' }
    @{ Case = 'truncated zlib trailer'; Expected = 'Malformed' }
    @{ Case = 'bad zlib checksum'; Expected = 'Malformed' }
    @{ Case = 'record count limit'; Expected = 'LimitExceeded' }
    @{ Case = 'source read limit'; Expected = 'LimitExceeded' }
    @{ Case = 'INI expanded limit'; Expected = 'LimitExceeded' }
    @{ Case = 'MSI expanded limit'; Expected = 'LimitExceeded' }
    @{ Case = 'no spool permission'; Expected = 'Unsupported' }
  ) {
    $Options = @{ MaximumSpoolBytes = $Msi.Length; ReadMsi = $Reader }
    $Type = 4
    switch ($Case) {
      'other overlay type' { $Type = 3 }
      'no root Setup.ini' { $Entries[2].Name = 'media\Setup.ini' }
      'external location' { $Ini = $Ini.Replace('media\chosen.msi', 'https://example.invalid/setup.msi') }
      'missing authored location' { $Ini = $Ini.Replace('media\chosen.msi', 'missing\chosen.msi') }
      'traversing location' { $Ini = $Ini.Replace('media\chosen.msi', '..\chosen.msi') }
      'wildcard location' { $Ini = $Ini.Replace('media\chosen.msi', 'media\*.msi') }
      'duplicate MSI name' { $Entries += @{ Name = 'MEDIA/chosen.MSI'; Data = $Msi } }
      'duplicate root Setup.ini' { $Entries += @{ Name = 'setup.INI'; Data = [Text.Encoding]::ASCII.GetBytes($Ini) } }
      'duplicate authored location' { $Ini += "Location=other.msi`n" }
      'unproven transform' { $Entries[1].Flags = 0 }
      'truncated zlib trailer' { $Entries[1].Truncate = $true }
      'bad zlib checksum' { $Entries[1].BadChecksum = $true }
      'record count limit' { $Options.MaximumRecords = 2 }
      'source read limit' { $Options.MaximumReadBytes = 5 }
      'INI expanded limit' { $Options.MaximumSetupIniBytes = 16 }
      'MSI expanded limit' { $Options.MaximumSpoolBytes = $Msi.Length - 1 }
      'no spool permission' { $Options.Remove('MaximumSpoolBytes') }
    }
    $Entries[2].Data = [Text.Encoding]::ASCII.GetBytes($Ini)
    $Fixture = New-TestInstallShieldType4 $Entries -Type $Type
    $Source = [IO.MemoryStream]::new($Fixture.Bytes, $false)
    $Source.Position = 17
    if ($Case -eq 'truncated catalog') { $Options.Length = $Fixture.Bytes.Length - 1 }
    $Actual = Get-InstallShieldPartialMsiInfo -Stream $Source @Options
    $Actual.Status | Should -BeExactly 'Incomplete'
    $Actual.Reason | Should -BeExactly $Expected -Because $Actual.Diagnostic
    $Actual.Metadata | Should -BeNullOrEmpty
    $Trace.Calls | Should -Be 0
  }

  It 'cleans up a decoded temporary MSI after a <Case>' -ForEach @(
    @{ Case = 'throwing callback'; Expected = 'ReadError' }
    @{ Case = 'callback read limit'; Expected = 'LimitExceeded' }
    @{ Case = 'non-atomic callback result'; Expected = 'Malformed' }
    @{ Case = 'missing transform flag'; Expected = 'Malformed' }
    @{ Case = 'null transform flag'; Expected = 'Malformed' }
    @{ Case = 'string transform flag'; Expected = 'Malformed' }
    @{ Case = 'numeric transform flag'; Expected = 'Malformed' }
    @{ Case = 'true transform flag'; Expected = 'Malformed' }
    @{ Case = 'string evidence flag'; Expected = 'Malformed' }
    @{ Case = 'numeric evidence flag'; Expected = 'Malformed' }
    @{ Case = 'string whole-file flag'; Expected = 'Malformed' }
    @{ Case = 'numeric whole-file flag'; Expected = 'Malformed' }
    @{ Case = 'shared reader rejects non-MSI bytes'; Expected = 'NotMsi' }
  ) {
    if ($Case -eq 'shared reader rejects non-MSI bytes') { $Entries[1].Data = [byte[]]::new(512) }
    $Source = [IO.MemoryStream]::new((New-TestInstallShieldType4 $Entries).Bytes, $false)
    $Source.Position = 17
    $Callback = if ($Case -eq 'shared reader rejects non-MSI bytes') { $Reader } else {
      {
        param ($Stream, $Offset, $Length, $MaximumReadBytes)
        $Trace.Calls++
        $Trace.ReaderStream = $Stream
        $Evidence = @{ Status = 'Complete'; EvidenceOnly = $true; WholeFileVerified = $false; TransformsApplied = $false; Metadata = @{ ProductName = 'Not trusted' } }
        switch ($Case) {
          'throwing callback' { throw [IO.IOException]::new('Fixture callback failure.') }
          'callback read limit' { $Stream.ReadExactly([byte[]]::new($MaximumReadBytes + 1)) }
          'non-atomic callback result' { $Evidence.Status = 'Incomplete'; $Evidence.Reason = 'ReadError'; $Evidence }
          'missing transform flag' { $Evidence.Remove('TransformsApplied'); $Evidence }
          'null transform flag' { $Evidence.TransformsApplied = $null; $Evidence }
          'string transform flag' { $Evidence.TransformsApplied = 'False'; $Evidence }
          'numeric transform flag' { $Evidence.TransformsApplied = 0; $Evidence }
          'true transform flag' { $Evidence.TransformsApplied = $true; $Evidence }
          'string evidence flag' { $Evidence.EvidenceOnly = 'True'; $Evidence }
          'numeric evidence flag' { $Evidence.EvidenceOnly = 1; $Evidence }
          'string whole-file flag' { $Evidence.WholeFileVerified = 'False'; $Evidence }
          'numeric whole-file flag' { $Evidence.WholeFileVerified = 0; $Evidence }
        }
      }
    }
    $ReadLimit = $Case -eq 'callback read limit' ? 32 : 64KB
    $Actual = Get-InstallShieldPartialMsiInfo -Stream $Source -MaximumSpoolBytes $Msi.Length -MaximumMsiReadBytes $ReadLimit -ReadMsi $Callback
    $Actual.Status | Should -BeExactly 'Incomplete'
    $Actual.Reason | Should -BeExactly $Expected -Because $Actual.Diagnostic
    $Actual.Metadata | Should -BeNullOrEmpty
    $Actual.Selection.DecodedLength | Should -Be $Entries[1].Data.Length
    $Trace.Calls | Should -Be 1
    $Trace.Spools | Should -HaveCount 1
  }

  It 'discards successful metadata or preserves the earlier failure when final launcher restoration fails (<Case>)' -ForEach @(
    @{ Case = 'otherwise successful'; Reason = 'ReadError'; Diagnostic = '*launcher position restore failed*' }
    @{ Case = 'callback threw'; Reason = 'ReadError'; Diagnostic = 'Primary callback error.' }
    @{ Case = 'callback returned incomplete'; Reason = 'NotMsi'; Diagnostic = 'Primary callback diagnostic.' }
  ) {
    $Source = [InstallShieldPartialTestRestoreStream]::new((New-TestInstallShieldType4 $Entries).Bytes)
    $Source.Position = 17
    try {
      $Actual = Get-InstallShieldPartialMsiInfo -Stream $Source -MaximumSpoolBytes $Msi.Length -ReadMsi {
        param ($Stream, $Offset, $Length, $MaximumReadBytes)
        $Trace.Calls++
        $Trace.ReaderStream = $Stream
        $Source.RejectRestore = $true
        if ($Case -eq 'callback threw') { throw [IO.IOException]::new('Primary callback error.') }
        if ($Case -eq 'callback returned incomplete') {
          return @{ Status = 'Incomplete'; Reason = 'NotMsi'; Diagnostic = 'Primary callback diagnostic.'; EvidenceOnly = $true; WholeFileVerified = $false; TransformsApplied = $false; Metadata = $null }
        }
        Get-MsiPartialInspection -Stream $Stream -Offset $Offset -Length $Length -MaximumReadBytes $MaximumReadBytes
      }
      $Actual.Status | Should -BeExactly 'Incomplete'
      $Actual.Reason | Should -BeExactly $Reason
      $Actual.Diagnostic | Should -BeLike $Diagnostic
      $Actual.Metadata | Should -BeNullOrEmpty
      $Source.CanRead | Should -BeTrue
      $Source.Position | Should -Not -Be 17
      $Trace.Calls | Should -Be 1
      $Trace.Spools | Should -HaveCount 1
    } finally {
      $Source.RejectRestore = $false
      $Source.Position = 17
    }
  }
}

Describe 'Controlled InstallShield 2026 R1 partial MSI parity' -Tag RealFixture {
  It 'matches the pinned MSI and its shared metadata locally and on a cold loopback stream' {
    $Fixture = Resolve-DumplingsTestFixturePath -RelativePath $FixtureRelativePath
    if (![IO.File]::Exists($Fixture)) {
      Set-ItResult -Skipped -Because "Pinned fixture is not cached: $FixtureRelativePath"
      return
    }
    Get-DumplingsTestFixtureHash -Path $Fixture | Should -BeExactly $PinnedHash
    Import-Module "$Root/Plugins/WinGet.Download/Libraries/WinGet/WinGetDownload.psm1" -ErrorAction Stop
    $Trace = @{}
    $Reader = {
      param ($Stream, $Offset, $Length, $MaximumReadBytes)
      $Trace.Hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Stream))
      Get-MsiPartialInspection -Stream $Stream -Offset $Offset -Length $Length -MaximumReadBytes $MaximumReadBytes -IncludeSummaryInformation
    }
    $Local = Get-InstallShieldPartialMsiInfo -Path $Fixture -MaximumSpoolBytes 2MB -ReadMsi $Reader
    $Local.Status | Should -BeExactly 'Complete' -Because $Local.Diagnostic
    $Local.Selection.FilePath | Should -BeExactly 'Dumplings InstallScript MSI.msi'
    $Local.Selection.EncodedOffset | Should -Be 4048719
    $Local.Selection.EncodedLength | Should -Be 526355
    $Local.Selection.DecodedLength | Should -Be 1230848
    $Trace.Hash | Should -BeExactly $DecodedHash
    $Local.Metadata.Msi.Metadata.Properties.ProductCode | Should -BeExactly '{E350569F-5A50-4E9F-9026-C093B09104B0}'
    $Local.Metadata.Msi.Metadata.Properties.UpgradeCode | Should -BeExactly '{59C4D1B9-7F4A-4271-91FF-CAB03961A9B8}'
    $Local.Metadata.Msi.Metadata.Properties.ProductName | Should -BeExactly 'Dumplings InstallScript MSI'
    $Local.Metadata.Msi.Metadata.Properties.ProductVersion | Should -BeExactly '1.2.3'

    $Server = Start-MSIXHttpTestServer -Path $Fixture
    $RemoteSource = $null
    try {
      $RemoteSource = New-WinGetHttpRangeStream -Uri $Server.Uri -MaxRequests 64 -MaxBytes 1MB -TimeoutSec 15
      $RemoteSource.Position = 17
      $Remote = Get-InstallShieldPartialMsiInfo -Stream $RemoteSource -MaximumSpoolBytes 2MB -ReadMsi $Reader
      $Remote.Status | Should -BeExactly 'Complete' -Because $Remote.Diagnostic
      $Trace.Hash | Should -BeExactly $DecodedHash
      ($Remote | ConvertTo-Json -Depth 12 -Compress) | Should -BeExactly ($Local | ConvertTo-Json -Depth 12 -Compress)
      $RemoteSource.Position | Should -Be 17
    } finally {
      if ($RemoteSource) { $RemoteSource.Dispose() }
      Stop-MSIXHttpTestServer $Server
    }
    $Requests = @($Server.Requests.ToArray() | Where-Object Request -Like 'GET *')
    $Requests.Count | Should -BeGreaterThan 0
    @($Requests | Where-Object Status -NE '206 Partial Content') | Should -HaveCount 0
    $Received = ($Requests | Measure-Object -Property BodyBytes -Sum).Sum
    $Received | Should -BeLessThan 1MB
    Write-Verbose "Cold InstallShield loopback: $Received response bytes over $($Requests.Count) ranged GETs." -Verbose:($env:DUMPLINGS_TEST_RANGE_METRICS -eq '1')
  }
}
