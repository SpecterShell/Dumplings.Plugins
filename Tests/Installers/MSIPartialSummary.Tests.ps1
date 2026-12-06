#Requires -Version 7.4
# SPDX-License-Identifier: MIT

. (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
  $Plugins = Join-Path $Script:DumplingsPluginRoot 'Plugins'
  $Parser = Join-Path $Plugins 'Installer.MSI/Libraries/Installers'
  Import-Module (Join-Path $Parser 'MSIPartial.psm1') -ErrorAction Stop
  $Empty = [IO.MemoryStream]::new()
  try { $null = Get-MsiPartialInfo $Empty } finally { $Empty.Dispose() }
  $SummaryType = ([type]'Dumplings.WindowsInstaller.Partial.MsiPartialReader').Assembly.GetType('Dumplings.WindowsInstaller.Partial.MsiSummaryInformation')
  $Parse = $SummaryType.GetMethod('Parse', [Reflection.BindingFlags]'Static,NonPublic')
  $ParseSnapshot = $SummaryType.GetMethod('ParseSnapshot', [Reflection.BindingFlags]'Static,NonPublic')
  $Screen = Resolve-DumplingsTestFixturePath 'Installers/MSI/NickeManarin.ScreenToGif/2.43.2/ScreenToGif-2.43.2-x64.msi'
  $Beid = Resolve-DumplingsTestFixturePath 'Installers/MSI/BelgianGovernment.eIDViewer/5.1.31.6342/BeidViewer-5.1.31.6342.msi'

  function Assert-MsiSummaryPin([string]$Path) {
    $Pin = Get-Content -LiteralPath "$Path.fixture.json" -Raw | ConvertFrom-Json
    (Get-DumplingsTestFixtureHash -Path $Path) | Should -BeExactly $Pin.Sha256
    (Get-Item -LiteralPath $Path).Length | Should -Be $Pin.Length
  }

  function Set-MsiSummaryWord([byte[]]$Bytes, [int]$Offset, [uint32]$Value) {
    [BitConverter]::GetBytes($Value).CopyTo($Bytes, $Offset)
  }

  function New-TestMsiSummary {
    param (
      [string]$Template = 'Intel;1033',
      [string]$Revision = '{730ab29f-226e-431a-aecc-fa484fd96b85}',
      [uint16]$CodePage = 1252,
      [string]$Comments,
      [int]$WordCount
    )

    $Bytes = [byte[]]::new(512)
    Set-MsiSummaryWord $Bytes 0 0xfffe
    Set-MsiSummaryWord $Bytes 24 1
    ([guid]'f29f85e0-4ff9-1068-ab91-08002b27b3d9').ToByteArray().CopyTo($Bytes, 28)
    Set-MsiSummaryWord $Bytes 44 48
    $Encoding = $CodePage -eq 1200 ? [Text.Encoding]::Unicode : [Text.Encoding]::Latin1
    $Fields = [ordered]@{ '7' = $Template; '9' = $Revision; '18' = ('Caf' + [char]233) }
    if ($PSBoundParameters.ContainsKey('Comments')) { $Fields.Add('6', $Comments) }
    if ($PSBoundParameters.ContainsKey('WordCount')) { $Fields.Add('15', $WordCount) }
    $Offset = 64 + 8 * $Fields.Count
    Set-MsiSummaryWord $Bytes 52 ($Fields.Count + 1)
    Set-MsiSummaryWord $Bytes 56 1
    Set-MsiSummaryWord $Bytes 60 ($Offset - 48)
    Set-MsiSummaryWord $Bytes $Offset 2
    Set-MsiSummaryWord $Bytes ($Offset + 4) $CodePage
    $Offset += 8
    $Index = 64
    foreach ($Field in $Fields.GetEnumerator()) {
      Set-MsiSummaryWord $Bytes $Index ([uint32]$Field.Key)
      Set-MsiSummaryWord $Bytes ($Index + 4) ($Offset - 48)
      if ($Field.Key -eq '15') {
        Set-MsiSummaryWord $Bytes $Offset 3
        [BitConverter]::GetBytes([int]$Field.Value).CopyTo($Bytes, $Offset + 4)
        $Offset += 8
      } else {
        $Text = $Encoding.GetBytes($Field.Value + "`0`0")
        Set-MsiSummaryWord $Bytes $Offset 30
        Set-MsiSummaryWord $Bytes ($Offset + 4) $Text.Length
        $Text.CopyTo($Bytes, $Offset + 8)
        $Offset += 8 + (($Text.Length + 3) -band (-bnot 3))
      }
      $Index += 8
    }
    Set-MsiSummaryWord $Bytes 48 ($Offset - 48)
    return , ([byte[]]$Bytes[0..($Offset - 1)])
  }
}

Describe 'Portable MSI SummaryInformation property set' {
  It 'reads <CodePage> text and preserves the authored revision separately from the canonical package code' -ForEach @(
    @{ CodePage = 1252 }, @{ CodePage = 1200 }
  ) {
    $Bytes = New-TestMsiSummary -CodePage $CodePage
    $Summary = $Parse.Invoke($null, @((, $Bytes)))
    $Summary.Template | Should -BeExactly 'Intel;1033'
    $Summary.Architecture | Should -BeExactly 'x86'
    $Summary.RevisionNumber | Should -BeExactly '{730ab29f-226e-431a-aecc-fa484fd96b85}'
    $Summary.PackageCode | Should -BeExactly '{730AB29F-226E-431A-AECC-FA484FD96B85}'
    $Summary.CreatingApplication | Should -BeExactly ('Caf' + [char]233)
    $Summary.CreatingApplicationDecodingLossy | Should -BeFalse
  }

  It 'reports only the platform evidence supported by template <Template>' -ForEach @(
    @{ Template = ';1033'; Architecture = 'x86' }
    @{ Template = 'x64;1033'; Architecture = 'x64' }
    @{ Template = 'Arm64;0'; Architecture = 'arm64' }
    @{ Template = 'Arm;0'; Architecture = 'arm' }
    @{ Template = 'Intel64;1033'; Architecture = 'ia64' }
    @{ Template = 'Intel,x64;1033'; Architecture = $null }
  ) {
    $Bytes = New-TestMsiSummary -Template $Template -Revision 'unrecognized revision'
    $Summary = $Parse.Invoke($null, @((, $Bytes)))
    $Summary.Template | Should -BeExactly $Template
    $Summary.Architecture | Should -BeExactly $Architecture
    $Summary.RevisionNumber | Should -BeExactly 'unrecognized revision'
    $Summary.PackageCode | Should -BeNullOrEmpty
  }

  It 'rejects <Fault> before exposing summary values' -ForEach @(
    @{ Fault = 'a different property-set FMTID'; Offset = 28; Value = 0; Message = '*invalid property-set header*' }
    @{ Fault = 'a section offset outside the stream'; Offset = 44; Value = 4294967292; Message = '*property-set offset*' }
    @{ Fault = 'a section size outside the stream'; Offset = 48; Value = 4294967295; Message = '*property-set size*' }
    @{ Fault = 'an overflowing property count'; Offset = 52; Value = 4294967295; Message = '*index count*' }
    @{ Fault = 'a property offset into the index'; Offset = 60; Value = 4; Message = '*outside the value area*' }
    @{ Fault = 'a duplicate property ID'; Offset = 64; Value = 1; Message = '*duplicate property ID*' }
    @{ Fault = 'a duplicate value offset'; Offset = 68; Value = 40; Message = '*duplicate property offset*' }
    @{ Fault = 'a code page with the wrong variant type'; Offset = 88; Value = 3; Message = '*invalid VT_I2 code page*' }
    @{ Fault = 'a string with an unexpected variant type'; Offset = 96; Value = 31; Message = '*expected VT_LPSTR*' }
    @{ Fault = 'a string spanning the next property'; Offset = 100; Value = 4294967295; Message = '*crosses the next property*' }
    @{ Fault = 'a string without a terminator'; Offset = 112; Value = 1094795585; Message = '*lacks its declared null terminator*' }
  ) {
    $Bytes = New-TestMsiSummary
    Set-MsiSummaryWord $Bytes $Offset $Value
    { $Parse.Invoke($null, @((, $Bytes))) } | Should -Throw $Message
  }

  It 'rejects malformed UTF-8 in the template even for a descriptive evidence read' {
    $Bytes = New-TestMsiSummary -CodePage 65001
    $Bytes[104] = 0xff
    { $Parse.Invoke($null, @((, $Bytes))) } | Should -Throw '*Unable to translate bytes*'
  }
}

Describe 'Snapshot-only MSI SummaryInformation' {
  It 'reads Comments in code page <CodePage> and a signed VT_I4 WordCount' -ForEach @(
    @{ CodePage = 1252; Suffix = 233; WordCount = [int]::MaxValue }
    @{ CodePage = 1200; Suffix = 0x5b57; WordCount = [int]::MinValue }
  ) {
    $Text = 'Comment ' + [char]$Suffix
    $Bytes = New-TestMsiSummary -CodePage $CodePage -Comments $Text -WordCount $WordCount
    $Summary = $ParseSnapshot.Invoke($null, @((, $Bytes)))
    $Summary.GetType().Name | Should -BeExactly 'MsiSnapshotSummary'
    $Summary.Template | Should -BeExactly 'Intel;1033'
    $Summary.CreatingApp | Should -BeExactly ('Caf' + [char]233)
    $Summary.RevisionNumber | Should -BeExactly '{730ab29f-226e-431a-aecc-fa484fd96b85}'
    $Summary.PackageCode | Should -BeExactly '{730AB29F-226E-431A-AECC-FA484FD96B85}'
    $Summary.Comments | Should -BeExactly $Text
    $Summary.WordCount | Should -BeOfType ([int])
    $Summary.WordCount | Should -Be $WordCount
  }

  It 'defaults missing WordCount to zero and leaves missing Comments unset' {
    $Bytes = New-TestMsiSummary
    $Summary = $ParseSnapshot.Invoke($null, @((, $Bytes)))
    $Summary.WordCount | Should -Be 0
    $Summary.Comments | Should -BeNullOrEmpty
  }

  It 'rejects <Fault> without changing the legacy summary JSON' -ForEach @(
    @{ Fault = 'a WordCount of the wrong variant type'; Variant = 2; Trim = 0 }
    @{ Fault = 'a WordCount with nonzero variant padding'; Variant = 0x10003; Trim = 0 }
    @{ Fault = 'a WordCount missing its four-byte value'; Variant = 3; Trim = 4 }
  ) {
    $Bytes = New-TestMsiSummary -WordCount 7
    Set-MsiSummaryWord $Bytes ($Bytes.Length - 8) $Variant
    if ($Trim) {
      $Bytes = [byte[]]$Bytes[0..($Bytes.Length - $Trim - 1)]
      Set-MsiSummaryWord $Bytes 48 ($Bytes.Length - 48)
    }
    { $ParseSnapshot.Invoke($null, @((, $Bytes))) } | Should -Throw '*complete VT_I4 WordCount*'
    $Legacy = New-TestMsiSummary
    (ConvertTo-Json -InputObject ($Parse.Invoke($null, @((, $Bytes)))) -Compress) |
      Should -BeExactly (ConvertTo-Json -InputObject ($Parse.Invoke($null, @((, $Legacy)))) -Compress)
  }

  It 'rejects a Comments string that exceeds its property bounds, only in the snapshot' {
    $Bytes = New-TestMsiSummary -Comments ('Caf' + [char]233)
    $LastIndex = 56 + 8 * ([BitConverter]::ToUInt32($Bytes, 52) - 1)
    [BitConverter]::ToUInt32($Bytes, $LastIndex) | Should -Be 6
    $At = 48 + [BitConverter]::ToUInt32($Bytes, $LastIndex + 4)
    Set-MsiSummaryWord $Bytes ($At + 4) 4294967295
    { $ParseSnapshot.Invoke($null, @((, $Bytes))) } | Should -Throw '*string length crosses the next property*'
    $Legacy = New-TestMsiSummary
    (ConvertTo-Json -InputObject ($Parse.Invoke($null, @((, $Bytes)))) -Compress) |
      Should -BeExactly (ConvertTo-Json -InputObject ($Parse.Invoke($null, @((, $Legacy)))) -Compress)
  }
}

Describe 'MSI SummaryInformation opt-in read path' {
  It 'does not read a declared oversized or absent summary on the default path' {
    if (!(Test-Path -LiteralPath $Beid -PathType Leaf)) { Set-ItResult -Skipped -Because "Missing fixture: $Beid"; return }
    Assert-MsiSummaryPin $Beid
    $Bytes = [IO.File]::ReadAllBytes($Beid)
    # The pinned fixture stores this name as a root CFB stream directory entry.
    $Name = [string][char]5 + 'SummaryInformation'
    $Entry = 2 * [Text.Encoding]::Unicode.GetString($Bytes).IndexOf($Name, [StringComparison]::Ordinal)
    ($Entry % 128) | Should -Be 0
    $Bytes[$Entry + 66] | Should -Be 2
    [BitConverter]::ToUInt16($Bytes, $Entry + 64) | Should -Be (2 * ($Name.Length + 1))
    $Stream = [IO.MemoryStream]::new($Bytes, $false)
    try {
      $Stream.Position = 77
      $Default = Get-MsiPartialInfo $Stream | ConvertTo-Json -Compress -Depth 8
      Set-MsiSummaryWord $Bytes ($Entry + 120) (64KB + 1)
      $Result = Get-MsiPartialInfo $Stream -IncludeSummaryInformation
      $Result.Status | Should -BeExactly 'Incomplete'
      $Result.Reason | Should -BeExactly 'LimitExceeded'
      $Result.Metadata | Should -BeNullOrEmpty
      (Get-MsiPartialInfo $Stream | ConvertTo-Json -Compress -Depth 8) | Should -BeExactly $Default
      $Bytes[$Entry + 2] = [byte][char]'X'
      $Result = Get-MsiPartialInfo $Stream -IncludeSummaryInformation
      $Result.Reason | Should -BeExactly 'MissingSummaryInformation'
      (Get-MsiPartialInfo $Stream | ConvertTo-Json -Compress -Depth 8) | Should -BeExactly $Default
      $Stream.Position | Should -Be 77
    } finally { $Stream.Dispose() }
  }

  It 'shares the base-MSI byte budget and exposes no summary by default' {
    if (!(Test-Path -LiteralPath $Screen -PathType Leaf)) { Set-ItResult -Skipped -Because "Missing fixture: $Screen"; return }
    Assert-MsiSummaryPin $Screen
    $Stream = [IO.File]::OpenRead($Screen)
    try {
      $Stream.Position = 57
      $Default = Get-MsiPartialInfo $Stream
      $Default.Status | Should -BeExactly 'Complete'
      ($Default.PSObject.Properties.Name -contains 'SummaryInformation') | Should -BeFalse
      $Bounded = Get-MsiPartialInfo $Stream -IncludeSummaryInformation -MaximumReadBytes $Default.BytesRead
      $Bounded.Status | Should -BeExactly 'Incomplete'
      $Bounded.Reason | Should -BeExactly 'LimitExceeded'
      $Bounded.BytesRead | Should -Be $Default.BytesRead
      $Bounded.Metadata | Should -BeNullOrEmpty
      $Complete = Get-MsiPartialInfo $Stream -IncludeSummaryInformation
      $Complete.Status | Should -BeExactly 'Complete' -Because $Complete.Diagnostic
      $Complete.SummaryInformation.Architecture | Should -BeExactly 'x64'
      $Complete.BytesRead | Should -BeGreaterThan $Default.BytesRead
      $Stream.Position | Should -Be 57
    } finally { $Stream.Dispose() }
  }

  It 'forwards the SummaryInformation opt-in through a <Mode> ZIP member' -ForEach @(
    @{ Mode = 'NoCompression' }, @{ Mode = 'Optimal' }
  ) {
    if (!(Test-Path -LiteralPath $Beid -PathType Leaf)) { Set-ItResult -Skipped -Because "Missing fixture: $Beid"; return }
    Assert-MsiSummaryPin $Beid
    $Zip = [IO.MemoryStream]::new()
    try {
      $Archive = [IO.Compression.ZipArchive]::new($Zip, [IO.Compression.ZipArchiveMode]::Create, $true)
      try { $null = [IO.Compression.ZipFileExtensions]::CreateEntryFromFile($Archive, $Beid, 'nested/pinned.msi', [IO.Compression.CompressionLevel]$Mode) }
      finally { $Archive.Dispose() }
      $Zip.Position = 17
      $Result = Get-MsiZipPartialInfo -Stream $Zip -RelativeFilePath 'nested/pinned.msi' -MaximumSpoolBytes 2MB -IncludeSummaryInformation
      $Result.Status | Should -BeExactly 'Complete' -Because $Result.Diagnostic
      $Result.SummaryInformation.Template | Should -Not -BeNullOrEmpty
      $Zip.Position | Should -Be 17
    } finally { $Zip.Dispose() }
  }
}
