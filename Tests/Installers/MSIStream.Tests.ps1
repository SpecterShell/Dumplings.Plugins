#Requires -Version 7.4
# SPDX-License-Identifier: MIT

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiTableDataFixture.ps1')
  $MsiRoot = Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI'
  Import-Module (Join-Path $MsiRoot 'Libraries/Installers/MSIPartial.psm1') -ErrorAction Stop
  Initialize-TestMsiTableDataGuard

  function New-TestMsiStreamMember {
    $MiniName = 'Odd-Name Caf' + [char]233 + ' (one).bin'
    $MiniBytes = [Text.Encoding]::ASCII.GetBytes(('mini-stream contents. ' * 4))
    $Member = New-TestMsiTableDataCompoundMember -Entries @(
      @{ Name = 'Root Entry'; Start = 5; Size = 1024 }
      @{ Name = $MiniName; Start = 0; Data = $MiniBytes; NonTable = $true }
      @{ Name = 'Empty'; Start = [uint32]4294967294; Size = 0; NonTable = $true }
      @{ Name = 'Binary.Sample'; Start = 7; Size = 4096; NonTable = $true }
      @{ Name = 'Unrelated'; Start = 15; Size = 4096; NonTable = $true }
    )
    $Regular = [byte[]]::new(4096)
    for ($i = 0; $i -lt $Regular.Length; $i++) { $Regular[$i] = (($i * 17 + ($i -shr 6)) -band 255) }
    $Regular.CopyTo($Member.Bytes, $Member.RegularStreamsOffset)
    [pscustomobject]@{ Compound = $Member; MiniName = $MiniName; MiniBytes = $MiniBytes; RegularBytes = $Regular }
  }
}

Describe 'Bounded MSI root stream export' {
  It 'exports only the selected regular stream from a wrapped member and restores the caller position' {
    $Fixture = New-TestMsiStreamMember
    $Member = $Fixture.Compound
    $Offset = 47
    $Bytes = [byte[]]::new($Offset + $Member.Bytes.Length + 11)
    $Member.Bytes.CopyTo($Bytes, $Offset)
    $Stream = [Dumplings.Tests.MsiTableDataReadGuard]::new($Bytes, $Offset, $Offset + $Member.RegularStreamsOffset + $Fixture.RegularBytes.Length)
    $Destination = Join-Path $TestDrive 'regular.bin'
    try {
      $Stream.Position = 13
      Export-MsiStream -Stream $Stream -Name 'Binary.Sample' -DestinationPath $Destination -Offset $Offset -Length $Member.Bytes.Length -MaximumBytes 4096 -MaximumReadBytes 8KB |
        Should -BeExactly $Destination
      (Get-FileHash -LiteralPath $Destination).Hash | Should -BeExactly ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Fixture.RegularBytes)))
      $Stream.Position | Should -Be 13
      $Stream.CanRead | Should -BeTrue
      $Stream.BytesRead | Should -BeLessOrEqual 8KB
    } finally { $Stream.Dispose() }
  }

  It 'exports a mini stream with punctuation and resolves a literal relative path in the PowerShell location' {
    $Fixture = New-TestMsiStreamMember
    $Root = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'provider-location')).FullName
    $Stream = [IO.MemoryStream]::new($Fixture.Compound.Bytes, $false)
    Push-Location -LiteralPath $Root
    try {
      [Environment]::CurrentDirectory | Should -Not -Be $Root
      $Path = Join-Path $Root 'out[1].bin'
      Export-MsiStream -Stream $Stream -Name $Fixture.MiniName -DestinationPath 'out[1].bin' | Should -BeExactly $Path
      (Get-FileHash -LiteralPath $Path).Hash | Should -BeExactly ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Fixture.MiniBytes)))
      Export-MsiStream -Stream $Stream -Name 'Empty' -DestinationPath 'empty.bin' | Should -BeExactly (Join-Path $Root 'empty.bin')
      (Get-Item -LiteralPath 'empty.bin').Length | Should -Be 0
    } finally {
      Pop-Location
      $Stream.Dispose()
    }
  }

  It 'never overwrites an existing destination and rejects non-filesystem providers' {
    $Fixture = New-TestMsiStreamMember
    $Path = Join-Path $TestDrive 'existing.bin'
    Set-Content -LiteralPath $Path -Value 'keep'
    $Hash = (Get-FileHash -LiteralPath $Path).Hash
    $Stream = [IO.MemoryStream]::new($Fixture.Compound.Bytes, $false)
    try {
      $Stream.Position = 73
      { Export-MsiStream -Stream $Stream -Name 'Binary.Sample' -DestinationPath $Path } | Should -Throw
      (Get-FileHash -LiteralPath $Path).Hash | Should -BeExactly $Hash
      { Export-MsiStream -Stream $Stream -Name 'Binary.Sample' -DestinationPath 'Variable:DoNotWrite' } | Should -Throw '*not in the FileSystem provider*'
      $Stream.Position | Should -Be 73
      $Stream.CanRead | Should -BeTrue
    } finally { $Stream.Dispose() }
  }

  It 'allows only absent root streams to produce no output with AllowMissing' {
    $Fixture = New-TestMsiStreamMember
    $Stream = [IO.MemoryStream]::new($Fixture.Compound.Bytes, $false)
    $Path = Join-Path $TestDrive 'absent.bin'
    try {
      $Stream.Position = 27
      { Export-MsiStream -Stream $Stream -Name 'binary.Sample' -DestinationPath $Path } | Should -Throw '*was not found*'
      @(Export-MsiStream -Stream $Stream -Name 'binary.Sample' -DestinationPath $Path -AllowMissing).Count | Should -Be 0
      Test-Path -LiteralPath $Path | Should -BeFalse
      $Stream.Position | Should -Be 27
      $Stream.CanRead | Should -BeTrue
    } finally { $Stream.Dispose() }
  }

  It 'fails closed for <Problem> even with AllowMissing, without leaving output' -ForEach @(
    @{ Problem = 'the output size limit'; Reason = 'LimitExceeded'; Options = @{ MaximumBytes = 4095 } }
    @{ Problem = 'the source read budget'; Reason = 'LimitExceeded'; Options = @{ MaximumReadBytes = 4096 } }
    @{ Problem = 'member truncation before the last stream sector'; Reason = 'Truncated'; Options = @{ Length = 6144 } }
    @{ Problem = 'a cyclic final allocation link'; Reason = 'Malformed'; Options = @{}; Cycle = $true }
    @{ Problem = 'a transform root'; Reason = 'NotMsi'; Options = @{}; Transform = $true }
  ) {
    $Fixture = New-TestMsiStreamMember
    $Member = $Fixture.Compound
    if ($Cycle) { Set-TestMsiTableDataUInt $Member.Bytes (512 + 14 * 4) 7 4 }
    if ($Transform) { Set-TestMsiTableDataUInt $Member.Bytes $Member.RootClsidOffset 0x000c1082 4 }
    $Stream = [IO.MemoryStream]::new($Member.Bytes, $false)
    $Path = Join-Path $TestDrive 'rejected.bin'
    try {
      $Stream.Position = 31
      { Export-MsiStream -Stream $Stream -Name 'Binary.Sample' -DestinationPath $Path -AllowMissing @Options } | Should -Throw "*${Reason}:*"
      Test-Path -LiteralPath $Path | Should -BeFalse
      $Stream.Position | Should -Be 31
      $Stream.CanRead | Should -BeTrue
    } finally { $Stream.Dispose() }
  }
}

Describe 'Bounded MSI root stream catalog' {
  It 'lists exportable names and declared sizes from directory metadata alone' {
    $OleName = [string][char]5 + 'SummaryInformation'
    $MiniName = 'Odd-Name Caf' + [char]233 + ' (one).bin'
    $Member = New-TestMsiTableDataCompoundMember -Entries @(
      @{ Name = 'Root Entry'; Start = 5; Size = 1024 }
      @{ Name = $OleName; Start = 0; Data = [byte[]](1, 2); LiteralName = $true }
      @{ Name = $MiniName; Start = 1; Data = [byte[]](3, 4, 5); NonTable = $true }
      @{ Name = 'cab1.cab'; Start = 7; Size = 4096; NonTable = $true }
      @{ Name = 'Empty'; Start = [uint32]4294967294; Size = 0; NonTable = $true }
      @{ Name = 'Property'; Start = 2; Data = [byte[]](6, 7) }
      @{ Name = 'RawName'; Start = 3; Data = [byte[]](8); LiteralName = $true }
      @{ Name = 'EmbeddedStorage'; Start = 0; Size = 0; LiteralName = $true }
      @{ Name = 'Nested'; Start = 4; Data = [byte[]](42); NonTable = $true }
    )
    $StorageEntry = $Member.SizeOffsets.EmbeddedStorage - 120
    $Member.Bytes[$StorageEntry + 66] = 1
    Set-TestMsiTableDataUInt $Member.Bytes ($StorageEntry + 72) ([uint32]::MaxValue) 4
    Set-TestMsiTableDataUInt $Member.Bytes ($StorageEntry + 76) 8 4
    $Offset = 47
    $Wrapped = [byte[]]::new($Offset + $Member.Bytes.Length + 11)
    $Member.Bytes.CopyTo($Wrapped, $Offset)
    # Header, FAT and directory only. The miniFAT, mini stream and payload sectors cannot be read.
    $Stream = [Dumplings.Tests.MsiTableDataReadGuard]::new($Wrapped, $Offset, $Offset + 2560)
    try {
      $Stream.Position = 13
      $Result = Get-MsiStreamCatalog -Stream $Stream -Offset $Offset -Length $Member.Bytes.Length -MaximumReadBytes 2560
      $Result.Status | Should -BeExactly 'Complete' -Because $Result.Diagnostic
      $Result.EvidenceOnly | Should -BeTrue
      $Result.WholeFileVerified | Should -BeFalse
      $Result.Streams.Name | Should -BeExactly @($OleName, 'Empty', $MiniName, 'cab1.cab')
      $Result.Streams.ForEach({ $_.Length }) | Should -Be @(2, 0, 3, 4096)
      $Result.BytesRead | Should -Be $Stream.BytesRead
      $Result.BytesRead | Should -BeLessOrEqual 2560
      $Stream.Position | Should -Be 13
      $Stream.CanRead | Should -BeTrue
    } finally { $Stream.Dispose() }

    $Stream = [IO.MemoryStream]::new($Member.Bytes, $false)
    try {
      foreach ($Entry in $Result.Streams) {
        $Destination = Join-Path $TestDrive "$($Entry.Length).bin"
        Export-MsiStream -Stream $Stream -Name $Entry.Name -DestinationPath $Destination | Should -BeExactly $Destination
        (Get-Item -LiteralPath $Destination).Length | Should -Be $Entry.Length
      }
    } finally { $Stream.Dispose() }
  }

  It 'returns no streams and restores position for <Problem>' -ForEach @(
    @{ Problem = 'budget exhaustion'; Reason = 'LimitExceeded'; Options = @{ MaximumReadBytes = 512 } }
    @{ Problem = 'a transform'; Reason = 'NotMsi'; Clsid = 0x000c1082; Options = @{} }
    @{ Problem = 'a patch'; Reason = 'NotMsi'; Clsid = 0x000c1086; Options = @{} }
    @{ Problem = 'a directory loop'; Reason = 'Malformed'; Cycle = $true; Options = @{} }
    @{ Problem = 'an out-of-member stream length'; Reason = 'Truncated'; Oversize = $true; Options = @{} }
  ) {
    $Member = (New-TestMsiStreamMember).Compound
    if ($Clsid) { Set-TestMsiTableDataUInt $Member.Bytes $Member.RootClsidOffset $Clsid 4 }
    if ($Cycle) { Set-TestMsiTableDataUInt $Member.Bytes ($Member.SizeOffsets.Unrelated - 48) 4 4 }
    if ($Oversize) { Set-TestMsiTableDataUInt $Member.Bytes $Member.SizeOffsets.Unrelated ($Member.Bytes.Length + 1) 4 }
    $Stream = [IO.MemoryStream]::new($Member.Bytes, $false)
    try {
      $Stream.Position = 23
      $Result = Get-MsiStreamCatalog -Stream $Stream @Options
      $Result.Status | Should -BeExactly 'Incomplete'
      $Result.Reason | Should -BeExactly $Reason -Because $Result.Diagnostic
      $Result.Streams | Should -BeNullOrEmpty
      $Stream.Position | Should -Be 23
      $Stream.CanRead | Should -BeTrue
    } finally { $Stream.Dispose() }
  }
}

Describe 'Portable MSI stream bytes match Windows Installer' -Skip:(-not $IsWindows) {
  BeforeAll {
    if (!('Microsoft.Deployment.WindowsInstaller.Database' -as [type])) {
      $null = [Reflection.Assembly]::LoadFrom((Join-Path $MsiRoot 'Assets/Assemblies/Microsoft.Deployment.WindowsInstaller.dll'))
    }

    function Get-TestNativeMsiStreamHash ([string]$Path, [string]$Table, [string]$Key) {
      $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Path, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
      try {
        $View = $Database.OpenView(('SELECT `Data` FROM `{0}` WHERE `Name` = ?' -f $Table))
        try {
          $Parameter = [Microsoft.Deployment.WindowsInstaller.Record]::new(1)
          try {
            $Parameter.SetString(1, $Key)
            $View.Execute($Parameter)
            $Record = $View.Fetch()
            if (!$Record) { throw "Missing native fixture record: $Table/$Key" }
            try {
              $Payload = $Record.GetStream(1)
              try {
                [pscustomobject]@{ Length = $Payload.Length; Hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Payload)) }
              } finally { $Payload.Dispose() }
            } finally { $Record.Dispose() }
          } finally { $Parameter.Dispose() }
        } finally { $View.Dispose() }
      } finally { $Database.Dispose() }
    }
  }

  It 'matches the DTF <Table> stream in <FileName>' -ForEach @(
    @{ FileName = 'Cisco.NetworkRecordingPlayer.x86.msi'; Table = 'Binary'; Key = 'ISSELFREG.DLL'; RootName = 'Binary.ISSELFREG.DLL' }
    @{
      FileName = 'GoogleChromeStandaloneEnterprise-current-x64.msi'; Table = '_Streams'
      Key = ([char]5 + 'DigitalSignature'); RootName = ([char]5 + 'DigitalSignature')
    }
  ) {
    $Path = Resolve-DumplingsTestFixturePath (Resolve-DumplingsTestFixtureCatalogPath $FileName)
    if (!(Test-Path -LiteralPath $Path -PathType Leaf)) { Set-ItResult -Skipped -Because "Missing offline fixture: $Path"; return }
    $Pin = Get-Content -LiteralPath "$Path.fixture.json" -Raw -ErrorAction Stop | ConvertFrom-Json
    (Get-DumplingsTestFixtureHash -Path $Path) | Should -BeExactly $Pin.Sha256
    (Get-Item -LiteralPath $Path).Length | Should -Be $Pin.Length
    $Native = Get-TestNativeMsiStreamHash -Path $Path -Table $Table -Key $Key
    $Native.Length | Should -BeGreaterThan 0
    $Stream = [IO.File]::OpenRead($Path)
    try {
      $Destination = Join-Path $TestDrive "$Table.bin"
      Export-MsiStream -Stream $Stream -Name $RootName -DestinationPath $Destination | Should -BeExactly $Destination
      (Get-Item -LiteralPath $Destination).Length | Should -Be $Native.Length
      (Get-FileHash -LiteralPath $Destination).Hash | Should -BeExactly $Native.Hash
    } finally { $Stream.Dispose() }
  }
}
