#Requires -Version 7.6
# SPDX-License-Identifier: MIT

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
  . (Join-Path $PSScriptRoot '../Support/PartialPeFixture.ps1')
  . (Join-Path $PSScriptRoot '../Support/CabinetFixture.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiTableDataFixture.ps1')
  $Root = $Script:DumplingsPluginRoot
  foreach ($Name in 'Runtime', 'Binary', 'FileSystem', 'PE', 'Cabinet', 'InstallerDiagnostics') {
    Import-Module "$Root/Plugins/Installer.Toolkit/Libraries/Infrastructure/$Name.psm1" -ErrorAction Stop
  }
  Import-Module "$Root/Plugins/Installer.Burn/Libraries/Installers/Burn.psm1" -ErrorAction Stop
  Import-Module "$Root/Plugins/Installer.MSI/Libraries/Installers/MSIPartial.psm1" -ErrorAction Stop

  function New-TestPartialBurn {
    param(
      [byte[]]$Msi, [switch]$MsZip, [switch]$Quantum, [switch]$Lzx, [switch]$BadChecksum, [switch]$WrongSize,
      [string]$RootElement = 'BurnManifest', [string]$AdditionalContainer = '', [string]$SelectedPathXml = 'selected.msi'
    )
    $Decoy = [Text.Encoding]::ASCII.GetBytes('This is not the selected MSI.')
    $FolderData = [byte[]]($Decoy + $Msi)
    $Blocks = @(for ($At = 0; $At -lt $FolderData.Length; $At += 32768) {
        $Count = [Math]::Min(32768, $FolderData.Length - $At)
        $Block = [byte[]]::new($Count)
        [Array]::Copy($FolderData, $At, $Block, 0, $Count)
        if ($MsZip) {
          $Packed = [IO.MemoryStream]::new()
          try {
            $Packed.WriteByte(0x43)
            $Packed.WriteByte(0x4B)
            $Deflate = [IO.Compression.DeflateStream]::new($Packed, [IO.Compression.CompressionLevel]::Fastest, $true)
            try { $Deflate.Write($Block, 0, $Block.Length) } finally { $Deflate.Dispose() }
            $Block = $Packed.ToArray()
          } finally { $Packed.Dispose() }
        }
        @{ Data = $Block; ExpandedLength = $Count }
      })
    $Compression = if ($MsZip) { 1 } elseif ($Quantum) { 2 } elseif ($Lzx) { 0x1503 } else { 0 }
    $Cab = New-TestCabinet -Folders @(@{ Compression = $Compression; Blocks = $Blocks }) -Files @(
      @{ Name = 'a0'; Length = $Decoy.Length; Offset = 0; Folder = 0 }
      @{ Name = 'a3'; Length = $Msi.Length; Offset = $Decoy.Length; Folder = 0 }
    )
    if ($BadChecksum) {
      $Checksum = $Cab.BlockOffsets[0][0]
      $Cab.Bytes[$Checksum] = $Cab.Bytes[$Checksum] -bxor 0x80
    }
    $Declared = $Msi.Length + [int]$WrongSize.IsPresent
    $Xml = [Text.Encoding]::UTF8.GetBytes(@"
<$RootElement xmlns="http://wixtoolset.org/schemas/v4/2008/Burn">
  <UX />
  <Container Id="WixAttachedContainer" FileSize="$($Cab.Bytes.Length)" Attached="yes" AttachedIndex="1" />
  <Container Id="DetachedContainer" Attached="no" FileSize="100" />
  $AdditionalContainer
  <Payload Id="Other" FilePath="other.msi" FileSize="$($Decoy.Length)" Packaging="embedded" SourcePath="a0" Container="WixAttachedContainer" />
  <Payload Id="ChosenMsi" FilePath="$SelectedPathXml" FileSize="$Declared" Packaging="embedded" SourcePath="a3" Container="WixAttachedContainer" />
  <Payload Id="DetachedMsi" FilePath="detached.msi" Packaging="embedded" SourcePath="d0" Container="DetachedContainer" />
  <Payload Id="ExternalMsi" FilePath="external.msi" Packaging="external" SourcePath="external.msi" />
</$RootElement>
"@)
    $Ux = New-TestCabinet -Folders @(@{ Compression = 0; Blocks = @(@{ Data = $Xml; ExpandedLength = $Xml.Length }) }) -Files @(
      @{ Name = '0'; Length = $Xml.Length; Offset = 0; Folder = 0 }
    )

    # Reuse the PE32+ test header. Replace its only section with the Burn size table.
    $Pe = (New-TestPartialPe -UnrelatedBytes 0).Bytes
    $Stub = [byte[]]::new(1024)
    [Array]::Copy($Pe, $Stub, 512)
    $Optional = [BitConverter]::ToInt32($Stub, 0x3C) + 24
    $Section = $Optional + [BitConverter]::ToUInt16($Stub, $Optional - 4)
    [Array]::Clear($Stub, $Optional + 112, 16 * 8)
    [Text.Encoding]::ASCII.GetBytes('.wixburn').CopyTo($Stub, $Section)
    [BitConverter]::GetBytes(512u).CopyTo($Stub, $Section + 8)
    [BitConverter]::GetBytes(512u).CopyTo($Stub, $Section + 16)
    [BitConverter]::GetBytes(0x00F14300u).CopyTo($Stub, 512)
    [BitConverter]::GetBytes(2u).CopyTo($Stub, 512 + 4)
    [BitConverter]::GetBytes([uint32]$Stub.Length).CopyTo($Stub, 512 + 0x18)
    [BitConverter]::GetBytes(1u).CopyTo($Stub, 512 + 0x28)
    [BitConverter]::GetBytes(2u).CopyTo($Stub, 512 + 0x2C)
    [BitConverter]::GetBytes([uint32]$Ux.Bytes.Length).CopyTo($Stub, 512 + 0x30)
    [BitConverter]::GetBytes([uint32]$Cab.Bytes.Length).CopyTo($Stub, 512 + 0x34)
    [pscustomobject]@{
      Bytes            = [byte[]]($Stub + $Ux.Bytes + $Cab.Bytes)
      BurnHeaderOffset = 512
      CabinetOffset    = $Stub.Length + $Ux.Bytes.Length
      CabinetLength    = $Cab.Bytes.Length
    }
  }

  function Get-TestMsiDigest ([IO.Stream]$InputStream) {
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($InputStream))
  }
}

Describe 'Burn selected partial MSI' -Tag Unit {
  BeforeEach {
    $MsiBytes = (New-TestMsiPropertyMember).Bytes
    $Scratch = (New-Item -ItemType Directory (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName
    Mock New-CabinetMemberSpoolPath -ModuleName Cabinet { Join-Path $Scratch ([IO.Path]::GetRandomFileName()) }
    Mock Import-CabinetDependency -ModuleName Cabinet { throw 'Partial inspection must not use native cabinet fallback.' }
    $Source = $null
    $State = @{ Calls = 0 }
    $Options = @{ ContainerId = 'WixAttachedContainer'; PayloadId = 'ChosenMsi'; MaximumSpoolBytes = $MsiBytes.Length }
  }

  AfterEach {
    if ($Source) {
      $Source.CanRead | Should -BeTrue
      $Source.Position | Should -Be 17
      $Source.Dispose()
    }
    @(Get-ChildItem -LiteralPath $Scratch -Force) | Should -HaveCount 0
    Should -Invoke Import-CabinetDependency -ModuleName Cabinet -Times 0 -Exactly
  }

  It 'streams the exact nonfirst <Codec> member and forwards the MSI budget' -ForEach @(
    @{ Codec = 'stored'; MsZip = $false }
    @{ Codec = 'MSZIP'; MsZip = $true }
  ) {
    $Fixture = New-TestPartialBurn -Msi $MsiBytes -MsZip:$MsZip
    $Prefix = 41
    $Envelope = [byte[]]::new($Prefix + $Fixture.Bytes.Length + 47)
    $Fixture.Bytes.CopyTo($Envelope, $Prefix)
    $Source = [IO.MemoryStream]::new($Envelope, $false)
    $Source.Position = 17
    $Result = Get-BurnPartialMsiInfo -Stream $Source -Offset $Prefix -Length $Fixture.Bytes.Length @Options -MaximumMsiReadBytes 64KB -ReadMsi {
      param($Stream, $Offset, $Length, $MaximumReadBytes)
      $State.Calls++
      $State.Stream = $Stream
      $State.Offset = $Offset
      $State.Length = $Length
      $State.Limit = $MaximumReadBytes
      $State.Size = $Stream.Length
      $State.Position = $Stream.Position
      $State.Hash = Get-TestMsiDigest $Stream
      Get-MsiPartialInspection -Stream $Stream -Offset $Offset -Length $Length -MaximumReadBytes $MaximumReadBytes
    }
    $Result.Status | Should -BeExactly 'Complete' -Because $Result.Diagnostic
    $Result.EvidenceOnly | Should -BeTrue
    $Result.WholeFileVerified | Should -BeFalse
    $Result.SourceRange.Offset | Should -Be $Prefix
    $Result.SourceRange.Length | Should -Be $Fixture.Bytes.Length
    $Result.Selection.ContainerId | Should -BeExactly 'WixAttachedContainer'
    $Result.Selection.PayloadId | Should -BeExactly 'ChosenMsi'
    $Result.Selection.SourceName | Should -BeExactly 'a3'
    $Result.Selection.FilePath | Should -BeExactly 'selected.msi'
    $Result.Selection.CabinetOffset | Should -Be ($Prefix + $Fixture.CabinetOffset)
    $Result.Selection.CabinetLength | Should -Be $Fixture.CabinetLength
    $Result.Selection.Acquisition | Should -BeExactly 'DecodedCabinetMember'
    $Result.Metadata.Msi.Metadata.Properties.ProductName | Should -BeExactly 'Portable fixture'
    $Result.MsiBytesRead | Should -Be ($MsiBytes.Length + $Result.Metadata.Msi.BytesRead)
    $State.Calls | Should -Be 1
    $State.Offset | Should -Be 0
    $State.Position | Should -Be 0
    $State.Length | Should -Be $MsiBytes.Length
    $State.Size | Should -Be $MsiBytes.Length
    $State.Limit | Should -Be 64KB
    $State.Hash | Should -BeExactly ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($MsiBytes)))
    $State.Stream.CanRead | Should -BeFalse
    Should -Invoke New-CabinetMemberSpoolPath -ModuleName Cabinet -Times 2 -Exactly
  }

  It 'enforces the bound on callback reads and cleans up after the exception' {
    $Source = [IO.MemoryStream]::new((New-TestPartialBurn -Msi $MsiBytes).Bytes, $false)
    $Source.Position = 17
    $Result = Get-BurnPartialMsiInfo -Stream $Source @Options -MaximumMsiReadBytes 32 -ReadMsi {
      param($Stream, $Offset, $Length, $MaximumReadBytes)
      $State.Stream = $Stream
      $Buffer = [byte[]]::new($MaximumReadBytes)
      $Stream.ReadExactly($Buffer, 0, $Buffer.Length)
      $null = $Stream.ReadByte()
      throw 'The MSI view allowed a read beyond its budget.'
    }
    $Result.Status | Should -BeExactly 'Incomplete'
    $Result.Reason | Should -BeExactly 'LimitExceeded' -Because $Result.Diagnostic
    $Result.Metadata | Should -BeNullOrEmpty
    $Result.MsiBytesRead | Should -Be 32
    $State.Stream.CanRead | Should -BeFalse
  }

  It 'preserves incomplete MSI evidence returned by the portable callback' {
    $Source = [IO.MemoryStream]::new((New-TestPartialBurn -Msi $MsiBytes).Bytes, $false)
    $Source.Position = 17
    $Result = Get-BurnPartialMsiInfo -Stream $Source @Options -ReadMsi {
      param($Stream, $Offset, $Length, $MaximumReadBytes)
      $State.Stream = $Stream
      $State.Info = Get-MsiPartialInspection -Stream $Stream -Offset $Offset -Length $Length -MaximumReadBytes $MaximumReadBytes -IncludeSummaryInformation
      $State.Info
    }
    $State.Info.Status | Should -BeExactly 'Incomplete'
    $Result.Status | Should -BeExactly 'Incomplete'
    $Result.Reason | Should -BeExactly $State.Info.Reason
    $Result.Diagnostic | Should -BeExactly $State.Info.Diagnostic
    $Result.UnavailableFields | Should -BeExactly @('Msi')
    $Result.Metadata | Should -BeNullOrEmpty
    $State.Stream.CanRead | Should -BeFalse
  }

  It 'reads typed Property rows through the selected member callback' {
    $Source = [IO.MemoryStream]::new((New-TestPartialBurn -Msi $MsiBytes).Bytes, $false)
    $Source.Position = 17
    $Result = Get-BurnPartialMsiInfo -Stream $Source @Options -ReadMsi {
      param($Stream, $Offset, $Length, $MaximumReadBytes)
      $Data = Get-MsiTableData -Stream $Stream -Offset $Offset -Length $Length -MaximumReadBytes $MaximumReadBytes -Table Property
      [pscustomobject]@{
        Status = $Data.Status; Reason = $Data.Reason; Diagnostic = $Data.Diagnostic
        EvidenceOnly = $Data.EvidenceOnly; WholeFileVerified = $false; TransformsApplied = $false
        Metadata = if ($Data.Status -ceq 'Complete') { [pscustomobject]@{ Tables = $Data.Tables } }
      }
    }
    $Result.Status | Should -BeExactly 'Complete' -Because $Result.Diagnostic
    $Table = $Result.Metadata.Msi.Metadata.Tables[0]
    $Table.Name | Should -BeExactly 'Property'
    $Table.Rows.Count | Should -Be 2
    $Table.GetValue(1, 'Property') | Should -BeExactly 'ProductName'
    $Table.GetValue(1, 'Value') | Should -BeExactly 'Portable fixture'
  }

  It 'does not treat a selected .msi filename as evidence that its bytes are an MSI' {
    $NotMsi = [byte[]]::new(512)
    [Text.Encoding]::ASCII.GetBytes('Not a compound file or an MSI.').CopyTo($NotMsi, 0)
    $Source = [IO.MemoryStream]::new((New-TestPartialBurn -Msi $NotMsi).Bytes, $false)
    $Source.Position = 17
    $Result = Get-BurnPartialMsiInfo -Stream $Source @Options -ReadMsi {
      param($Stream, $Offset, $Length, $MaximumReadBytes)
      $State.Calls++
      $State.Stream = $Stream
      Get-MsiPartialInspection -Stream $Stream -Offset $Offset -Length $Length -MaximumReadBytes $MaximumReadBytes
    }
    $State.Calls | Should -Be 1
    $State.Stream.CanRead | Should -BeFalse
    $Result.Status | Should -BeExactly 'Incomplete'
    $Result.Reason | Should -BeExactly 'NotMsi' -Because $Result.Diagnostic
    $Result.Selection.FilePath | Should -BeExactly 'selected.msi'
    $Result.Metadata | Should -BeNullOrEmpty
    $Result.ObtainedFields | Should -HaveCount 0
  }

  It 'rejects <Case> from an MSI callback and still closes its selected view' -ForEach @(
    @{ Case = 'whole-file verification'; Callback = @{ Status = 'Complete'; EvidenceOnly = $true; WholeFileVerified = $true; Metadata = @{ ProductName = 'Fixture' } } }
    @{ Case = 'applied transforms'; Callback = @{ Status = 'Complete'; EvidenceOnly = $true; WholeFileVerified = $false; TransformsApplied = $true; Metadata = @{ ProductName = 'Fixture' } } }
    @{ Case = 'an absent transforms flag'; Callback = @{ Status = 'Complete'; EvidenceOnly = $true; WholeFileVerified = $false; Metadata = @{ ProductName = 'Fixture' } } }
    @{ Case = 'a null transforms flag'; Callback = @{ Status = 'Complete'; EvidenceOnly = $true; WholeFileVerified = $false; TransformsApplied = $null; Metadata = @{ ProductName = 'Fixture' } } }
    @{ Case = 'a string transforms flag'; Callback = @{ Status = 'Complete'; EvidenceOnly = $true; WholeFileVerified = $false; TransformsApplied = 'false'; Metadata = @{ ProductName = 'Fixture' } } }
    @{ Case = 'a coercible string transforms flag'; Callback = @{ Status = 'Complete'; EvidenceOnly = $true; WholeFileVerified = $false; TransformsApplied = 'False'; Metadata = @{ ProductName = 'Fixture' } } }
    @{ Case = 'a numeric transforms flag'; Callback = @{ Status = 'Complete'; EvidenceOnly = $true; WholeFileVerified = $false; TransformsApplied = 0; Metadata = @{ ProductName = 'Fixture' } } }
    @{ Case = 'a string evidence-only flag'; Callback = @{ Status = 'Complete'; EvidenceOnly = 'True'; WholeFileVerified = $false; TransformsApplied = $false; Metadata = @{ ProductName = 'Fixture' } } }
    @{ Case = 'a numeric evidence-only flag'; Callback = @{ Status = 'Complete'; EvidenceOnly = 1; WholeFileVerified = $false; TransformsApplied = $false; Metadata = @{ ProductName = 'Fixture' } } }
    @{ Case = 'a string verification flag'; Callback = @{ Status = 'Complete'; EvidenceOnly = $true; WholeFileVerified = 'False'; TransformsApplied = $false; Metadata = @{ ProductName = 'Fixture' } } }
    @{ Case = 'a numeric verification flag'; Callback = @{ Status = 'Complete'; EvidenceOnly = $true; WholeFileVerified = 0; TransformsApplied = $false; Metadata = @{ ProductName = 'Fixture' } } }
    @{ Case = 'an absent verification flag'; Callback = @{ Status = 'Complete'; EvidenceOnly = $true; Metadata = @{ ProductName = 'Fixture' } } }
    @{ Case = 'a completed result without metadata'; Callback = @{ Status = 'Complete'; EvidenceOnly = $true; WholeFileVerified = $false; Metadata = $null } }
    @{ Case = 'metadata in an incomplete result'; Callback = @{ Status = 'Incomplete'; EvidenceOnly = $true; WholeFileVerified = $false; Metadata = @{ ProductName = 'Fixture' } } }
  ) {
    $Source = [IO.MemoryStream]::new((New-TestPartialBurn -Msi $MsiBytes).Bytes, $false)
    $Source.Position = 17
    $Result = Get-BurnPartialMsiInfo -Stream $Source @Options -ReadMsi {
      param($Stream, $Offset, $Length, $MaximumReadBytes)
      $State.Stream = $Stream
      $Callback
    }
    $Result.Status | Should -BeExactly 'Incomplete'
    $Result.Reason | Should -BeExactly 'Malformed' -Because $Result.Diagnostic
    $Result.Diagnostic | Should -BeLike '*did not return atomic partial evidence*'
    $Result.Metadata | Should -BeNullOrEmpty
    $State.Stream.CanRead | Should -BeFalse
  }

  It 'preserves the attached CAB catalog reason and diagnostic without opening its member' {
    $Fixture = New-TestPartialBurn -Msi $MsiBytes
    $Fixture.Bytes[$Fixture.CabinetOffset + 30] = 1 # CAB flag for previous cabinet.
    $Source = [IO.MemoryStream]::new($Fixture.Bytes, $false)
    $Source.Position = 17
    $Cabinet = New-BoundedReadStream -Stream $Source -Offset $Fixture.CabinetOffset -Length $Fixture.CabinetLength -LeaveOpen
    try { $Expected = Get-CabinetPartialInfo -Stream $Cabinet }
    finally { $Cabinet.Dispose(); $Source.Position = 17 }
    $Expected.Status | Should -BeExactly 'Incomplete'
    $Expected.Reason | Should -BeExactly 'Unsupported'

    $Result = Get-BurnPartialMsiInfo -Stream $Source @Options -ReadMsi { $State.Calls++; throw 'Unexpected MSI callback.' }
    $Result.Status | Should -BeExactly 'Incomplete'
    $Result.Reason | Should -BeExactly $Expected.Reason -Because $Result.Diagnostic
    $Result.Diagnostic | Should -BeExactly $Expected.Diagnostic
    $Result.Metadata | Should -BeNullOrEmpty
    $State.Calls | Should -Be 0
    Should -Invoke New-CabinetMemberSpoolPath -ModuleName Cabinet -Times 1 -Exactly
  }

  It 'reports <Case> in well-formed manifest XML as malformed' -ForEach @(
    @{ Case = 'the wrong root'; Manifest = @{ RootElement = 'UnrelatedManifest' }; Pattern = '*not a BurnManifest document*' }
    @{
      Case     = 'the same attached and detached container ID'
      Manifest = @{ AdditionalContainer = '<Container Id="wixattachedcontainer" Attached="no" />' }
      Pattern  = "*container ID 'wixattachedcontainer' is duplicated*"
    }
    @{
      Case     = 'duplicate attached index'
      Manifest = @{ AdditionalContainer = '<Container Id="OtherAttached" Attached="yes" AttachedIndex="1" />' }
      Pattern  = '*uses AttachedIndex 1*'
    }
    @{ Case = 'an alternate data stream'; Manifest = @{ SelectedPathXml = 'selected.msi:stream' }; Pattern = '*invalid Windows path component*' }
    @{ Case = 'an XML-escaped tab'; Manifest = @{ SelectedPathXml = 'selected&#x9;name.msi' }; Pattern = '*invalid Windows path component*' }
    @{ Case = 'a rooted Windows path'; Manifest = @{ SelectedPathXml = '\outside.msi' }; Pattern = '*has a rooted path*' }
    @{ Case = 'a UNC path'; Manifest = @{ SelectedPathXml = '\\host\share\outside.msi' }; Pattern = '*has a rooted path*' }
  ) {
    $Fixture = New-TestPartialBurn -Msi $MsiBytes @Manifest
    $Source = [IO.MemoryStream]::new($Fixture.Bytes, $false)
    $Source.Position = 17
    $Result = Get-BurnPartialMsiInfo -Stream $Source @Options -ReadMsi { $State.Calls++; throw 'Unexpected MSI callback.' }
    $Result.Status | Should -BeExactly 'Incomplete'
    $Result.Reason | Should -BeExactly 'Malformed' -Because $Result.Diagnostic
    $Result.Diagnostic | Should -BeLike $Pattern
    $Result.Selection | Should -BeNullOrEmpty
    $Result.Metadata | Should -BeNullOrEmpty
    $Result.MsiBytesRead | Should -Be 0
    $State.Calls | Should -Be 0
    Should -Invoke New-CabinetMemberSpoolPath -ModuleName Cabinet -Times 1 -Exactly
  }

  It 'classifies <Case> before opening any cabinet member' -ForEach @(
    @{ Case = 'invalid Burn magic'; Field = 0x00; Value = 0; Reason = 'Malformed'; Pattern = '*magic number*' }
    @{ Case = 'attached range outside the bundle'; Field = 0x34; Value = [uint32]::MaxValue; Reason = 'Malformed'; Pattern = '*extends beyond the installer*' }
    @{ Case = 'unsupported section version'; Field = 0x04; Value = 3; Reason = 'Unsupported'; Pattern = '*section version*' }
    @{ Case = 'unsupported container format'; Field = 0x28; Value = 2; Reason = 'Unsupported'; Pattern = '*container format*' }
  ) {
    $Fixture = New-TestPartialBurn -Msi $MsiBytes
    [BitConverter]::GetBytes([uint32]$Value).CopyTo($Fixture.Bytes, $Fixture.BurnHeaderOffset + $Field)
    $Source = [IO.MemoryStream]::new($Fixture.Bytes, $false)
    $Source.Position = 17
    $Result = Get-BurnPartialMsiInfo -Stream $Source @Options -ReadMsi { $State.Calls++; throw 'Unexpected MSI callback.' }
    $Result.Status | Should -BeExactly 'Incomplete'
    $Result.Reason | Should -BeExactly $Reason -Because $Result.Diagnostic
    $Result.Diagnostic | Should -BeLike $Pattern
    $Result.Selection | Should -BeNullOrEmpty
    $Result.Metadata | Should -BeNullOrEmpty
    $State.Calls | Should -Be 0
    Should -Invoke New-CabinetMemberSpoolPath -ModuleName Cabinet -Times 0 -Exactly
  }

  It 'rejects <Case> without invoking the MSI callback' -ForEach @(
    @{ Case = 'spool disabled'; Reason = 'Unsupported'; Pattern = '*MaximumSpoolBytes*'; Spools = 1 }
    @{ Case = 'spool too small'; Reason = 'LimitExceeded'; Pattern = '*MaximumSpoolBytes*'; Spools = 1 }
    @{ Case = 'detached MSI'; Reason = 'Unsupported'; Pattern = '*detached*'; Spools = 1 }
    @{ Case = 'external MSI'; Reason = 'Unsupported'; Pattern = '*external*'; Spools = 1 }
    @{ Case = 'nonexact payload ID'; Reason = 'Malformed'; Pattern = '*ID is absent or ambiguous*'; Spools = 1 }
    @{ Case = 'unsupported Quantum folder'; Reason = 'Unsupported'; Pattern = '*stored, MSZIP, and LZX*'; Spools = 2 }
    @{ Case = 'malformed LZX folder'; Reason = 'Malformed'; Pattern = '*LZX*'; Spools = 2 }
    @{ Case = 'bad CFDATA checksum'; Reason = 'Malformed'; Pattern = '*checksum*'; Spools = 2 }
    @{ Case = 'manifest size mismatch'; Reason = 'Malformed'; Pattern = '*disagrees with the manifest size*'; Spools = 1 }
  ) {
    $Fixture = New-TestPartialBurn -Msi $MsiBytes -Quantum:($Case -eq 'unsupported Quantum folder') -Lzx:($Case -eq 'malformed LZX folder') -BadChecksum:($Case -eq 'bad CFDATA checksum') -WrongSize:($Case -eq 'manifest size mismatch')
    switch ($Case) {
      'spool disabled' { $Options.MaximumSpoolBytes = 0 }
      'spool too small' { $Options.MaximumSpoolBytes-- }
      'detached MSI' { $Options.ContainerId = 'DetachedContainer'; $Options.PayloadId = 'DetachedMsi' }
      'external MSI' { $Options.PayloadId = 'ExternalMsi' }
      'nonexact payload ID' { $Options.PayloadId = 'chosenmsi' }
    }
    $Source = [IO.MemoryStream]::new($Fixture.Bytes, $false)
    $Source.Position = 17
    $Result = Get-BurnPartialMsiInfo -Stream $Source @Options -ReadMsi { $State.Calls++; throw 'Unexpected MSI callback.' }
    $Result.Status | Should -BeExactly 'Incomplete'
    $Result.Reason | Should -BeExactly $Reason -Because $Result.Diagnostic
    $Result.Diagnostic | Should -BeLike $Pattern
    $Result.Metadata | Should -BeNullOrEmpty
    $Result.MsiBytesRead | Should -Be 0
    $State.Calls | Should -Be 0
    Should -Invoke New-CabinetMemberSpoolPath -ModuleName Cabinet -Times $Spools -Exactly
  }
}

Describe 'Pinned Burn MSI payloads' -Tag RealFixture -Skip:(-not $IsWindows) {
  It 'matches full extraction for the authored MSZIP payload in <Name>' -ForEach @(
    @{
      Name = 'JabraDirectSetup.exe'; BundleHash = '5E11F3709FB3327B206B19E2291AA69E74EF08D93E56D826488206D94C8C48D5'
      PayloadId = 'JabraDirect_registry_fix.msi'; FilePath = 'JabraDirect-registry-fix.msi'; MemberLength = 311296
      MemberHash = 'E8EF01BB923DB251EEA0494D959E2225D56DAC8736F595C002F0C00688124437'
    }
    @{
      Name = 'python-3.14.6-amd64.exe'; BundleHash = '14B3E9A710A3FCF0BD9B55AB6B60412BD91227563F813FC49040CABC0209E0BD'
      PayloadId = 'core_AllUsers'; FilePath = 'core.msi'; MemberLength = 2256896
      MemberHash = '17015D877EA07D71F2DA6A57DD3C2F94F737DEE503F28C87F35F700251896E94'
    }
  ) {
    $File = Resolve-DumplingsTestFixturePath (Resolve-DumplingsTestFixtureCatalogPath $Name)
    if (!(Test-Path -LiteralPath $File -PathType Leaf)) { Set-ItResult -Skipped -Because "Missing offline fixture: $File"; return }
    (Get-DumplingsTestFixtureHash -Path $File) | Should -BeExactly $BundleHash
    $Scratch = (New-Item -ItemType Directory (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName
    Mock New-CabinetMemberSpoolPath -ModuleName Cabinet { Join-Path $Scratch ([IO.Path]::GetRandomFileName()) }
    Mock New-TempFolder -ModuleName Burn { (New-Item -ItemType Directory (Join-Path $Scratch 'full-work')).FullName }
    $State = @{}
    $Partial = Get-BurnPartialMsiInfo -Path $File -ContainerId WixAttachedContainer -PayloadId $PayloadId -MaximumSpoolBytes $MemberLength -ReadMsi {
      param($Stream, $Offset, $Length, $MaximumReadBytes)
      $State.Hash = Get-TestMsiDigest $Stream
      Get-MsiPartialInspection -Stream $Stream -Offset $Offset -Length $Length -MaximumReadBytes $MaximumReadBytes -IncludeSummaryInformation
    }
    $Partial.Status | Should -BeExactly 'Complete' -Because $Partial.Diagnostic
    $Partial.Selection.SourceName | Should -BeExactly 'a0'
    $Partial.Selection.FilePath | Should -BeExactly $FilePath
    $Partial.Selection.Length | Should -Be $MemberLength
    $State.Hash | Should -BeExactly $MemberHash

    # The Python manifest projects several entries to the same filename.
    $Destination = Join-Path (Split-Path -Parent $Scratch) ('full-' + $PayloadId)
    $Full = @(Expand-BurnInstaller -Path $File -DestinationPath $Destination -Name a0 -CollisionAction Error -MaximumExpandedBytes $MemberLength -WarningAction SilentlyContinue)
    $Full | Should -HaveCount 1
    [IO.Path]::GetRelativePath($Destination, $Full[0].FullName) | Should -BeExactly (Join-Path 'WixAttachedContainer' $FilePath)
    $Full[0].Length | Should -Be $MemberLength
    (Get-FileHash -LiteralPath $Full[0].FullName).Hash | Should -BeExactly $MemberHash
    $Stream = $Full[0].OpenRead()
    try { $Expected = Get-MsiPartialInspection -Stream $Stream -IncludeSummaryInformation }
    finally { $Stream.Dispose() }
    ($Partial.Metadata.Msi | ConvertTo-Json -Depth 10 -Compress) | Should -BeExactly ($Expected | ConvertTo-Json -Depth 10 -Compress)
    @(Get-ChildItem -LiteralPath $Scratch -Force) | Should -HaveCount 0
  }

  It 'rejects the original LZX bundle and matches full extraction after a controlled stored repack' {
    $File = Resolve-DumplingsTestFixturePath (Resolve-DumplingsTestFixtureCatalogPath 'GrammarlyAddInSetup6.8.263.exe')
    if (!(Test-Path -LiteralPath $File -PathType Leaf)) { Set-ItResult -Skipped -Because "Missing offline fixture: $File"; return }
    (Get-DumplingsTestFixtureHash -Path $File) | Should -BeExactly 'DF9A7D7A30CB6D60D0C5EFC1AC052D664983F04C137A1BE43A477CD08660686C'
    $Scratch = (New-Item -ItemType Directory (Join-Path $TestDrive 'to-clean')).FullName
    Mock New-CabinetMemberSpoolPath -ModuleName Cabinet { Join-Path $Scratch ([IO.Path]::GetRandomFileName()) }
    Mock New-TempFolder -ModuleName Burn { (New-Item -ItemType Directory (Join-Path $Scratch 'full-work')).FullName }
    $NoRead = { throw 'The original unsupported LZX route must not call the MSI reader.' }
    $Original = Get-BurnPartialMsiInfo -Path $File -ContainerId WixAttachedContainer -PayloadId GrammarlyInstallerId_x64 -MaximumSpoolBytes 675840 -ReadMsi $NoRead
    $Original.Status | Should -BeExactly 'Incomplete'
    $Original.Reason | Should -BeExactly 'Unsupported' -Because $Original.Diagnostic
    $Original.Diagnostic | Should -BeLike '*stored and MSZIP*'
    $Original.Selection | Should -BeNullOrEmpty
    $Original.Metadata | Should -BeNullOrEmpty

    $Destination = Join-Path $TestDrive 'full'
    $Full = @(Expand-BurnInstaller -Path $File -DestinationPath $Destination -Name 'GrammarlyInstaller_x64.msi' -CollisionAction Error -WarningAction SilentlyContinue)
    $Full | Should -HaveCount 1
    [IO.Path]::GetRelativePath($Destination, $Full[0].FullName) | Should -Be 'WixAttachedContainer\GrammarlyInstaller_x64.msi'
    $Full[0].Length | Should -Be 675840
    @(Get-ChildItem -LiteralPath $Destination -File -Recurse) | Should -HaveCount 1
    $FullHash = (Get-FileHash -LiteralPath $Full[0].FullName).Hash
    $Direct = $Full[0].OpenRead()
    try { $Expected = Get-MsiPartialInspection -Stream $Direct -IncludeSummaryInformation }
    finally { $Direct.Dispose() }
    $Expected.Status | Should -BeExactly 'Complete' -Because $Expected.Diagnostic

    # Exercise the exact MSI bytes through a supported outer codec without implying LZX parity.
    $Repack = New-TestPartialBurn -Msi ([IO.File]::ReadAllBytes($Full[0].FullName))
    $Borrowed = [IO.MemoryStream]::new($Repack.Bytes, $false)
    $State = @{}
    try {
      $Borrowed.Position = 17
      $Partial = Get-BurnPartialMsiInfo -Stream $Borrowed -ContainerId WixAttachedContainer -PayloadId ChosenMsi -MaximumSpoolBytes 675840 -ReadMsi {
        param($Stream, $Offset, $Length, $MaximumReadBytes)
        $State.Hash = Get-TestMsiDigest $Stream
        Get-MsiPartialInspection -Stream $Stream -Offset $Offset -Length $Length -MaximumReadBytes $MaximumReadBytes -IncludeSummaryInformation
      }
      $Borrowed.Position | Should -Be 17
      $Borrowed.CanRead | Should -BeTrue
    } finally { $Borrowed.Dispose() }
    $Partial.Status | Should -BeExactly 'Complete' -Because $Partial.Diagnostic
    $Partial.Selection.SourceName | Should -BeExactly 'a3'
    $Partial.Selection.Length | Should -Be $Full[0].Length
    $State.Hash | Should -BeExactly $FullHash
    ($Partial.Metadata.Msi | ConvertTo-Json -Depth 10 -Compress) | Should -BeExactly ($Expected | ConvertTo-Json -Depth 10 -Compress)
    @(Get-ChildItem -LiteralPath $Scratch -Force) | Should -HaveCount 0
  }
}
