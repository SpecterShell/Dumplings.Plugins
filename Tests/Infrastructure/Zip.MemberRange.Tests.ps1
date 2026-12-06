#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

BeforeDiscovery {
  $Bundles = @(
    @{ Package = 'NanaZip'; File = 'Installers/MSIX/M2Team.NanaZip/7.0.1882.0/NanaZip_7.0.1882.0.msixbundle'; Sha = 'C32C33E5A59A0D02DB89F1E85889F942CD7B22AD81110289214187C20E2B6168'; Names = @('NanaZipPackage_7.0.1882.0_x64.msix', 'NanaZipPackage_7.0.1882.0_arm64.msix') }
    @{ Package = 'App Installer'; File = 'Installers/MSIX/Microsoft.AppInstaller/2026.917.151.0/Microsoft.DesktopAppInstaller_8wekyb3d8bbwe.msixbundle'; Sha = '65DEA9C01CE08EE7B763366B27C0E651F97DB857C11CA9B9C301826C10092F2E'; Names = @('AppInstaller_x86.msix', 'AppInstaller_x64.msix', 'AppInstaller_arm64.msix') }
    @{ Package = 'Windows Terminal'; File = 'Installers/MSIX/Microsoft.WindowsTerminal/3001.25.3131.0/Microsoft.WindowsTerminal_1.25.3131.0_8wekyb3d8bbwe.msixbundle'; Sha = '86DA5797D0CD1C5FB6F93391517EE13B4FAD546C8AA31C7CD46D26684DD6D72F'; Names = @('CascadiaPackage_1.25.3131.0_x86.msix', 'CascadiaPackage_1.25.3131.0_x64.msix', 'CascadiaPackage_1.25.3131.0_ARM64.msix') }
  )
}

Describe 'Exact stored ZIP member ranges' {
  BeforeAll {
    . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
    $PluginRoot = $Script:DumplingsPluginRoot
    Import-Module (Join-Path $PluginRoot 'Plugins/Installer.Toolkit/Libraries/Infrastructure/Zip.psm1')
    Import-Module (Join-Path $PluginRoot 'Plugins/WinGet.Download/Libraries/WinGet/WinGetDownload.psm1')
    if (!('Dumplings.Tests.HttpRangeFixture' -as [type])) { Add-Type -LiteralPath (Join-Path $PluginRoot 'Tests/Services/WinGetHttpRangeFixture.cs') }

    function Set-U16([byte[]]$Bytes, [int]$Offset, [uint16]$Value) { [BitConverter]::GetBytes($Value).CopyTo($Bytes, $Offset) }
    function Set-U32([byte[]]$Bytes, [int]$Offset, [uint32]$Value) { [BitConverter]::GetBytes($Value).CopyTo($Bytes, $Offset) }
    function Set-U64([byte[]]$Bytes, [int]$Offset, [uint64]$Value) { [BitConverter]::GetBytes($Value).CopyTo($Bytes, $Offset) }

    function New-TestZip([string[]]$Names = @('app.msix'), [switch]$Zip64, [switch]$Sentinels, [ValidateSet('None', 'Bare', 'Signed')][string]$Descriptor = 'None') {
      $Archive = [IO.MemoryStream]::new()
      $Entries = @()
      $Flags = $Descriptor -eq 'None' ? 0x800 : 0x808
      $Payload = [byte[]](3, 7, 19, 71)
      $Crc = 0xAD9A8B4Fu # Declared test value; lookup does not verify the payload CRC.
      try {
        foreach ($Name in $Names) {
          $Record = @{ Local = [int]$Archive.Position; Name = [Text.Encoding]::UTF8.GetBytes($Name) }
          $Header = [byte[]]::new(30)
          Set-U32 $Header 0 0x04034b50
          Set-U16 $Header 6 $Flags
          if ($Descriptor -eq 'None') {
            Set-U32 $Header 14 $Crc
            Set-U32 $Header 18 $Payload.Length
            Set-U32 $Header 22 $Payload.Length
          }
          Set-U16 $Header 26 $Record.Name.Length
          $Archive.Write($Header)
          $Archive.Write($Record.Name)
          $Record.Data = [int]$Archive.Position
          $Archive.Write($Payload)
          $Record.Descriptor = [int]$Archive.Position
          if ($Descriptor -ne 'None') {
            if ($Descriptor -eq 'Signed') { $Archive.Write([BitConverter]::GetBytes([uint32]0x08074b50)) }
            $Archive.Write([BitConverter]::GetBytes($Crc))
            if ($Zip64) { $Size = [BitConverter]::GetBytes([uint64]$Payload.Length) }
            else { $Size = [BitConverter]::GetBytes([uint32]$Payload.Length) }
            $Archive.Write($Size)
            $Archive.Write($Size)
          }
          $Entries += $Record
        }
        $Directory = [int]$Archive.Position
        foreach ($Record in $Entries) {
          $Record.Central = [int]$Archive.Position
          $Header = [byte[]]::new(46)
          Set-U32 $Header 0 0x02014b50
          Set-U16 $Header 8 $Flags
          Set-U32 $Header 16 $Crc
          Set-U32 $Header 20 $Payload.Length
          Set-U32 $Header 24 $Payload.Length
          Set-U16 $Header 28 $Record.Name.Length
          Set-U32 $Header 42 $Record.Local
          $Archive.Write($Header)
          $Archive.Write($Record.Name)
        }
        $DirectorySize = [int]$Archive.Position - $Directory
        $Zip64End = [int]$Archive.Position
        if ($Zip64) {
          $End = [byte[]]::new(56)
          Set-U32 $End 0 0x06064b50
          Set-U64 $End 4 44
          Set-U64 $End 24 $Entries.Count
          Set-U64 $End 32 $Entries.Count
          Set-U64 $End 40 $DirectorySize
          Set-U64 $End 48 $Directory
          $Archive.Write($End)
          $Locator = [byte[]]::new(20)
          Set-U32 $Locator 0 0x07064b50
          Set-U64 $Locator 8 $Zip64End
          Set-U32 $Locator 16 1
          $Archive.Write($Locator)
        }
        $Eocd = [int]$Archive.Position
        $End = [byte[]]::new(22)
        Set-U32 $End 0 0x06054b50
        $Count = $Sentinels ? [uint16]::MaxValue : $Entries.Count
        Set-U16 $End 8 $Count
        Set-U16 $End 10 $Count
        Set-U32 $End 12 ($Sentinels ? [uint32]::MaxValue : $DirectorySize)
        Set-U32 $End 16 ($Sentinels ? [uint32]::MaxValue : $Directory)
        $Archive.Write($End)
        [pscustomobject]@{ Bytes = $Archive.ToArray(); Entries = $Entries; Eocd = $Eocd; Zip64End = $Zip64End; Crc = $Crc; Payload = $Payload }
      } finally { $Archive.Dispose() }
    }

    function Assert-LocatorError([byte[]]$Bytes, [string]$Type, [string]$Message, [string]$Name = 'app.msix', [int]$Budget = 8MB) {
      $Source = [IO.MemoryStream]::new($Bytes, $false)
      $Source.Position = 3
      try {
        $Error = try { $null = Get-InstallerZipMemberRange $Source $Name -MaximumReadBytes $Budget; $null }
        catch { $_.Exception.GetBaseException() }
        $Error.GetType().FullName | Should -BeExactly $Type
        $Error.Message | Should -BeLike $Message
        $Source.Position | Should -Be 3
        $Source.CanRead | Should -BeTrue
      } finally { $Source.Dispose() }
    }
  }

  It 'locates <Route> without taking ownership' -ForEach @(
    @{ Route = 'classic'; Options = @{} }
    @{ Route = 'classic with unsigned descriptor'; Options = @{ Descriptor = 'Bare' } }
    @{ Route = 'classic with signed descriptor'; Options = @{ Descriptor = 'Signed' } }
    @{ Route = 'ZIP64 with sentinels and signed descriptor'; Options = @{ Zip64 = $true; Sentinels = $true; Descriptor = 'Signed' } }
    @{ Route = 'ZIP64 with ordinary EOCD fields and unsigned descriptor'; Options = @{ Zip64 = $true; Descriptor = 'Bare' } }
  ) {
    $Zip = New-TestZip @Options
    $Source = [IO.MemoryStream]::new($Zip.Bytes, $false)
    $Source.Position = 5
    try {
      $Range = Get-InstallerZipMemberRange $Source 'app.msix'
      $Range.Name | Should -BeExactly 'app.msix'
      $Range.Offset | Should -Be $Zip.Entries[0].Data
      $Range.Length | Should -Be $Zip.Payload.Length
      $Range.Crc32 | Should -Be $Zip.Crc
      $Range.UsesZip64Footer | Should -Be ([bool]$Options.Zip64)
      $Source.Position | Should -Be 5
      $Source.CanRead | Should -BeTrue
      $Source.Position = $Range.Offset
      $Payload = [byte[]]::new($Range.Length)
      $Source.ReadExactly($Payload)
      [Convert]::ToHexString($Payload) | Should -BeExactly ([Convert]::ToHexString($Zip.Payload))
      Assert-LocatorError $Zip.Bytes 'Dumplings.InstallerInfrastructure.ReadBudgetExceededException' '*budget*' -Budget ($Range.BytesRead - 1)
    } finally { $Source.Dispose() }
  }

  It 'requires exact case and refuses duplicate or case-alias paths' {
    Assert-LocatorError (New-TestZip).Bytes 'System.IO.FileNotFoundException' '*not found*' -Name 'APP.msix'
    foreach ($Alias in 'app.msix', 'APP.msix') {
      Assert-LocatorError (New-TestZip -Names @('app.msix', $Alias)).Bytes 'System.IO.InvalidDataException' '*Ambiguous*'
    }
  }

  It 'follows the ZIP64 locator immediately before a maximum-length EOCD comment' {
    $Zip = New-TestZip -Zip64 -Sentinels -Descriptor Signed
    Set-U16 $Zip.Bytes ($Zip.Eocd + 20) ([uint16]::MaxValue)
    $Source = [IO.MemoryStream]::new($Zip.Bytes + [byte[]]::new([uint16]::MaxValue), $false)
    try {
      $Range = Get-InstallerZipMemberRange $Source 'app.msix' -MaximumReadBytes 128KB
      $Range.UsesZip64Footer | Should -BeTrue
      $Range.Offset | Should -Be $Zip.Entries[0].Data
      $Range.Length | Should -Be $Zip.Payload.Length
    } finally { $Source.Dispose() }
  }

  It 'checks the local CRC when there is no data descriptor' {
    $Zip = New-TestZip
    Set-U32 $Zip.Bytes ($Zip.Entries[0].Local + 14) 0
    Assert-LocatorError $Zip.Bytes 'System.IO.InvalidDataException' '*local CRC*'
  }

  It 'fails closed for <Case>' -ForEach @(
    @{ Case = 'missing ZIP64 locator'; Modify = { param($z) Set-U32 $z.Bytes ($z.Eocd - 20) 0 }; Type = 'System.IO.InvalidDataException'; Message = '*locator*' }
    @{ Case = 'overflowing ZIP64 pointer'; Modify = { param($z) Set-U64 $z.Bytes ($z.Eocd - 12) ([uint64]::MaxValue) }; Type = 'System.IO.InvalidDataException'; Message = '*footer range*' }
    @{ Case = 'wrong ZIP64 record length'; Modify = { param($z) Set-U64 $z.Bytes ($z.Zip64End + 4) 45 }; Type = 'System.IO.InvalidDataException'; Message = '*end record or length*' }
    @{ Case = 'disagreeing EOCD counts'; Modify = { param($z) Set-U16 $z.Bytes ($z.Eocd + 10) 7 }; Type = 'System.IO.InvalidDataException'; Message = '*records disagree*' }
    @{ Case = 'split footer'; Modify = { param($z) Set-U32 $z.Bytes ($z.Eocd - 4) 2 }; Type = 'System.NotSupportedException'; Message = '*Split ZIP*' }
    @{ Case = 'entry-level ZIP64 sentinel'; Modify = { param($z) Set-U32 $z.Bytes ($z.Entries[0].Central + 42) ([uint32]::MaxValue) }; Type = 'System.NotSupportedException'; Message = '*ZIP64 member*' }
    @{ Case = 'deflated selected file'; Modify = { param($z) Set-U16 $z.Bytes ($z.Entries[0].Central + 10) 8 }; Type = 'System.NotSupportedException'; Message = '*stored ZIP*' }
    @{ Case = 'malformed central extra length'; Modify = { param($z) Set-U16 $z.Bytes ($z.Entries[0].Central + 30) ([uint16]::MaxValue) }; Type = 'System.IO.InvalidDataException'; Message = '*entry length*' }
    @{ Case = 'selected header alias'; Modify = { param($z) Set-U32 $z.Bytes ($z.Entries[1].Central + 42) $z.Entries[0].Local }; Type = 'System.IO.InvalidDataException'; Message = '*multiple ZIP entries*' }
    @{ Case = 'overlapping member'; Modify = { param($z) Set-U32 $z.Bytes ($z.Entries[1].Central + 42) ($z.Entries[0].Data + 2) }; Type = 'System.IO.InvalidDataException'; Message = '*member range*' }
    @{ Case = 'different local name'; Modify = { param($z) $z.Bytes[$z.Entries[0].Local + 30] = 0x62 }; Type = 'System.IO.InvalidDataException'; Message = '*local name*' }
    @{ Case = 'different local flags'; Modify = { param($z) Set-U16 $z.Bytes ($z.Entries[0].Local + 6) 0 }; Type = 'System.IO.InvalidDataException'; Message = '*local header*' }
    @{ Case = 'present streaming local sizes'; Modify = { param($z) Set-U32 $z.Bytes ($z.Entries[0].Local + 18) 4 }; Type = 'System.IO.InvalidDataException'; Message = '*defer*' }
    @{ Case = 'incorrect descriptor CRC'; Modify = { param($z) Set-U32 $z.Bytes ($z.Entries[0].Descriptor + 4) 0 }; Type = 'System.IO.InvalidDataException'; Message = '*descriptor*disagrees*' }
  ) {
    $Zip = New-TestZip -Names 'app.msix', 'other.msix' -Zip64 -Sentinels -Descriptor Signed
    & $Modify $Zip
    Assert-LocatorError $Zip.Bytes $Type $Message
  }

  It 'matches local ZIP entry bytes for every pinned <Package> application over cold HTTP' -Tag RealFixture -ForEach $Bundles {
    $Path = Resolve-DumplingsTestFixturePath $File
    if (![IO.File]::Exists($Path)) { Set-ItResult -Skipped -Because 'Pinned bundle is not cached.'; return }
    (Get-DumplingsTestFixtureHash -Path $Path) | Should -BeExactly $Sha
    $Oracle = [IO.Compression.ZipFile]::OpenRead($Path)
    try {
      foreach ($Name in $Names) {
        $Server = [Dumplings.Tests.HttpRangeFixture]::FromFile('Normal', $Path)
        $Stream = $null
        try {
          $Stream = New-WinGetHttpRangeStream -Uri $Server.Url -MaxBytes 512KB -MaxRequests 32 -RecordRanges
          $Stream.Position = 11
          $Member = Get-InstallerZipMemberRange -Stream $Stream -RelativeFilePath $Name -MaximumReadBytes 128KB
          $Entry = $Oracle.GetEntry($Name)
          $Member.UsesZip64Footer | Should -BeTrue
          $Member.Length | Should -Be $Entry.Length
          $Member.Crc32 | Should -Be $Entry.Crc32
          $Stream.Position | Should -Be 11
          $Stream.ResponseBytesRead | Should -BeLessOrEqual 512KB
          $Member.BytesRead | Should -BeLessOrEqual 128KB
          $LocationBytes = $Stream.ResponseBytesRead
          $LocationRequests = $Stream.RequestsUsed
          $Expected = $Entry.Open()
          try {
            $Prefix = [byte[]]::new(64)
            $Expected.ReadExactly($Prefix)
            $Stream.Position = $Member.Offset
            $Actual = [byte[]]::new($Prefix.Length)
            $Stream.ReadExactly($Actual)
            [Convert]::ToHexString($Actual) | Should -BeExactly ([Convert]::ToHexString($Prefix))
          } finally { $Expected.Dispose() }
          Write-Verbose "ZIP member $Name : offset=$($Member.Offset), length=$($Member.Length), logical=$($Member.BytesRead), locatorHTTP=$LocationBytes, GETs=$LocationRequests." -Verbose:($env:DUMPLINGS_TEST_RANGE_METRICS -eq '1')
        } finally { ${Stream}?.Dispose(); $Server.Dispose() }
        @($Server.Requests.ToArray().Where({ !$_.Headers['Range'] -or $_.StatusCode -ne 206 })).Count | Should -Be 0
      }
    } finally { $Oracle.Dispose() }
  }

  It 'rejects the pinned XmlNotepad entry-level ZIP64 member' -Tag RealFixture {
    $Path = Resolve-DumplingsTestFixturePath 'Installers/MSIX/Microsoft.XMLNotepad/2.9.0.17/XmlNotepadPackage_2.9.0.17_AnyCPU.msixbundle'
    if (![IO.File]::Exists($Path)) { Set-ItResult -Skipped -Because 'Pinned bundle is not cached.'; return }
    (Get-DumplingsTestFixtureHash -Path $Path) | Should -BeExactly 'F7F9AA72597AD7FF4C7ECBF3A9ABC0072180357E36581869E2758477FFDA921C'
    $Source = [IO.File]::OpenRead($Path)
    try {
      $Failure = try { $null = Get-InstallerZipMemberRange $Source 'XmlNotepadPackage_2.9.0.17_AnyCPU.msix'; $null }
      catch { $_.Exception.GetBaseException() }
      $Failure | Should -BeOfType [NotSupportedException]
      $Failure.Message | Should -Match 'ZIP64 member'
    } finally { $Source.Dispose() }
  }
}

