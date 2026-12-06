#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiRowWriteFixture.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiCompoundStorageFixture.ps1')
  Import-Module (Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI/Libraries/Installers/MSIPartial.psm1')
  if (!('Microsoft.Deployment.WindowsInstaller.Database' -as [type])) {
    $null = [Reflection.Assembly]::LoadFrom((Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI/Assets/Assemblies/Microsoft.Deployment.WindowsInstaller.dll'))
  }
  Initialize-TestCompoundStorage

  function Read-NativeStreamNames ([string]$Path) {
    $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Path, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
    try { @($Database.ExecuteStringQuery('SELECT `Name` FROM `_Streams`')) }
    finally { $Database.Dispose() }
  }

  function Read-NativeStreamHash ([string]$Path, [string]$Name) {
    $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Path, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
    try {
      $View = $Database.OpenView('SELECT `Data` FROM `_Streams` WHERE `Name` = ?')
      $Parameter = [Microsoft.Deployment.WindowsInstaller.Record]::new(1)
      try {
        $Parameter.SetString(1, $Name)
        $View.Execute($Parameter)
        $Record = $View.Fetch()
        if (!$Record) { throw "Missing stream $Name" }
        try {
          $Stream = $Record.GetStream(1)
          try { [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Stream)) }
          finally { $Stream.Dispose() }
        } finally { $Record.Dispose() }
      } finally { $Parameter.Dispose(); $View.Dispose() }
    } finally { $Database.Dispose() }
  }
}

Describe 'Managed MSI root stream creation and deletion' -Tag WindowsOnly, Unit -Skip:(-not $IsWindows) {
  BeforeEach {
    $Case = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $null = New-Item $Case -ItemType Directory
    $Source = Join-Path $Case 'source[1].msi'
    $Output = Join-Path $Case 'output[1].msi'
    $Payload = Join-Path $Case 'payload[1].bin'
    New-RowWriteDatabase $Source
    $Hash = (Get-FileHash -LiteralPath $Source).Hash
  }

  It 'round-trips a new <Size>-byte stream and preserves database rows' -ForEach @(
    @{Size = 0 }, @{Size = 1 }, @{Size = 4095 }, @{Size = 4096 }, @{Size = 65537 }
  ) {
    $Bytes = [byte[]]::new($Size)
    [Random]::new(291).NextBytes($Bytes)
    [IO.File]::WriteAllBytes($Payload, $Bytes)
    $null = Copy-MsiWithCreatedStream $Source -DestinationPath $Output -Name Payload -PayloadPath $Payload -WarningAction SilentlyContinue
    @(Read-NativeStreamNames $Output) | Should -Contain Payload
    (Read-NativeStreamHash $Output Payload) | Should -BeExactly (Get-FileHash -LiteralPath $Payload).Hash
    (ConvertTo-Json -InputObject @(Read-NativeRows $Output) -Compress) | Should -BeExactly (ConvertTo-Json -InputObject @(Read-NativeRows $Source) -Compress)
    $Deleted = Join-Path $Case 'deleted.msi'
    $null = Copy-MsiWithDeletedStream $Output -DestinationPath $Deleted -Name Payload -WarningAction SilentlyContinue
    @(Read-NativeStreamNames $Deleted) | Should -Not -Contain Payload
    (Read-ManagedRows $Deleted).Status | Should -BeExactly Complete
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Hash
  }

  It 'grows a v<Version> directory and preserves native lookup and all new hashes' -ForEach @(
    @{Version = 3; SectorSize = 512 }, @{Version = 4; SectorSize = 4096 }
  ) {
    $Base = Join-Path $Case 'base.msi'
    [Dumplings.Tests.CompoundStorage]::Copy($Source, $Base, $SectorSize)
    [IO.File]::WriteAllBytes($Payload, [byte[]]@(1, 3, 5, 7, 9))
    $Names = @('z', 'aa', 'A.Mixed', 'unicode' + [char]0x4E2D) + @(1..36 | ForEach-Object { "payload$_" })
    $Current = $Base
    for ($i = 0; $i -lt $Names.Count; $i++) {
      $Next = Join-Path $Case "step-$i.msi"
      $null = Copy-MsiWithCreatedStream $Current -DestinationPath $Next -Name $Names[$i] -PayloadPath $Payload -WarningAction SilentlyContinue
      $Current = $Next
    }
    $Actual = @(Read-NativeStreamNames $Current)
    foreach ($Name in $Names) {
      $Actual | Should -Contain $Name
      (Read-NativeStreamHash $Current $Name) | Should -BeExactly (Get-FileHash -LiteralPath $Payload).Hash
    }
    (Read-ManagedRows $Current).Status | Should -BeExactly Complete
    $null = Copy-MsiWithDeletedStream $Current -DestinationPath $Output -Name $Names[0] -WarningAction SilentlyContinue
    @(Read-NativeStreamNames $Output) | Should -Not -Contain $Names[0]
    foreach ($Name in $Names | Select-Object -Skip 1) { @(Read-NativeStreamNames $Output) | Should -Contain $Name }
  }

  It 'preserves native lookup for U+023A and U+0400 after rebuilding the root' {
    $Accent = [string][char]0x023A
    $AccentLower = [string][char]0x2C65
    $Cyrillic = [string][char]0x0400
    [Dumplings.Tests.CompoundStorage]::AddRootByte($Source, $Accent, 11)
    [Dumplings.Tests.CompoundStorage]::AddRootByte($Source, $Cyrillic, 22)
    [Dumplings.Tests.CompoundStorage]::ReadRootByte($Source, $Accent) | Should -Be 11
    [Dumplings.Tests.CompoundStorage]::ReadRootByte($Source, $AccentLower) | Should -Be 11
    [Dumplings.Tests.CompoundStorage]::ReadRootByte($Source, $Cyrillic) | Should -Be 22

    [IO.File]::WriteAllBytes($Payload, [byte[]]@(33))
    $null = Copy-MsiWithCreatedStream $Source -DestinationPath $Output -Name Plain -PayloadPath $Payload -WarningAction SilentlyContinue
    [Dumplings.Tests.CompoundStorage]::ReadRootByte($Output, $Accent) | Should -Be 11
    [Dumplings.Tests.CompoundStorage]::ReadRootByte($Output, $AccentLower) | Should -Be 11
    [Dumplings.Tests.CompoundStorage]::ReadRootByte($Output, $Cyrillic) | Should -Be 22
  }

  It 'keeps supplementary case variants as distinct CFB siblings' {
    $Upper = [char]::ConvertFromUtf32(0x10400)
    $Lower = [char]::ConvertFromUtf32(0x10428)
    [Dumplings.Tests.CompoundStorage]::AddRootByte($Source, $Upper, 11)
    [Dumplings.Tests.CompoundStorage]::AddRootByte($Source, $Lower, 22)
    [Dumplings.Tests.CompoundStorage]::ReadRootByte($Source, $Upper) | Should -Be 11
    [Dumplings.Tests.CompoundStorage]::ReadRootByte($Source, $Lower) | Should -Be 22

    [IO.File]::WriteAllBytes($Payload, [byte[]]@(33))
    $null = Copy-MsiWithCreatedStream $Source -DestinationPath $Output -Name Plain -PayloadPath $Payload -WarningAction SilentlyContinue
    [Dumplings.Tests.CompoundStorage]::ReadRootByte($Output, $Upper) | Should -Be 11
    [Dumplings.Tests.CompoundStorage]::ReadRootByte($Output, $Lower) | Should -Be 22
  }

  It 'rejects a new encoded stream that aliases a literal MSI root stream' {
    $Name = 'PlainName'
    [Dumplings.Tests.CompoundStorage]::AddRootByte($Source, $Name, 11)
    @(Read-NativeStreamNames $Source) | Should -Contain $Name
    [Dumplings.Tests.CompoundStorage]::ReadRootByte($Source, $Name) | Should -Be 11
    $OriginalHash = (Get-FileHash -LiteralPath $Source).Hash

    [IO.File]::WriteAllBytes($Payload, [byte[]]@(22))
    { Copy-MsiWithCreatedStream $Source -DestinationPath $Output -Name $Name -PayloadPath $Payload -WarningAction SilentlyContinue } | Should -Throw
    $Output | Should -Not -Exist
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $OriginalHash
    @(Read-NativeStreamNames $Source) | Should -Contain $Name
    @(Get-ChildItem -LiteralPath $Case -Filter '.dumplings-msi-*.tmp' -Force) | Should -HaveCount 0
  }

  It 'rejects duplicate and missing streams without leaving output' {
    [IO.File]::WriteAllBytes($Payload, [byte[]]@(1, 2, 3))
    $null = Copy-MsiWithCreatedStream $Source -DestinationPath $Output -Name Existing -PayloadPath $Payload -WarningAction SilentlyContinue
    $Other = Join-Path $Case 'other.msi'
    { Copy-MsiWithCreatedStream $Output -DestinationPath $Other -Name Existing -PayloadPath $Payload } | Should -Throw '*already exists*'
    { Copy-MsiWithDeletedStream $Output -DestinationPath $Other -Name Missing } | Should -Throw '*was not found*'
    $Other | Should -Not -Exist
    @(Get-ChildItem $Case -Filter '.dumplings-msi-*.tmp' -Force) | Should -HaveCount 0
  }

  It 'rejects invalid logical or CFB names before publication' -ForEach @(
    @{Name = 'bad/name' }, @{Name = 'bad\name' }, @{Name = 'bad:name' }, @{Name = 'bad!name' }, @{NameKind = 'PropertySet' }, @{NameKind = 'InvalidUtf16' }
  ) {
    if ($NameKind -eq 'PropertySet') { $Name = [string][char]5 + 'SummaryInformation' }
    if ($NameKind -eq 'InvalidUtf16') { $Name = [string][char]0xD800 }
    [IO.File]::WriteAllBytes($Payload, [byte[]]@(1))
    { Copy-MsiWithCreatedStream $Source -DestinationPath $Output -Name $Name -PayloadPath $Payload } | Should -Throw
    $Output | Should -Not -Exist
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Hash
  }

  It 'honors relative literal paths, WhatIf and existing destinations' {
    [IO.File]::WriteAllBytes($Payload, [byte[]]@(1))
    Push-Location -LiteralPath $Case
    try {
      @(Copy-MsiWithCreatedStream './source[1].msi' -DestinationPath './output[1].msi' -Name Added -PayloadPath './payload[1].bin' -WhatIf) | Should -HaveCount 0
      $Output | Should -Not -Exist
      $null = Copy-MsiWithCreatedStream './source[1].msi' -DestinationPath './output[1].msi' -Name Added -PayloadPath './payload[1].bin' -WarningAction SilentlyContinue
      { Copy-MsiWithDeletedStream './output[1].msi' -DestinationPath './output[1].msi' -Name Added } | Should -Throw '*already exists*'
      @(Copy-MsiWithDeletedStream './output[1].msi' -DestinationPath './not-written.msi' -Name Added -WhatIf) | Should -HaveCount 0
      (Join-Path $Case 'not-written.msi') | Should -Not -Exist
    } finally { Pop-Location }
  }
}
