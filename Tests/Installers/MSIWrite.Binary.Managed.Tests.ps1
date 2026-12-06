#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

Describe 'Managed MSI binary cell writing' -Tag Unit, WindowsOnly, NativeOracle -Skip:(-not $IsWindows) {
  BeforeAll {
    . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
    . (Join-Path $PSScriptRoot '../Support/MsiTableDataFixture.ps1')
    . (Join-Path $PSScriptRoot '../Support/MsiCompoundStorageFixture.ps1')
    . (Join-Path $PSScriptRoot '../Support/MsiTransformFixture.ps1')
    Initialize-TestCompoundStorage
    $Owner = Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI'
    Import-Module (Join-Path $Owner 'Libraries/Installers/MSIPartial.psm1') -ErrorAction Stop
    if (!('Microsoft.Deployment.WindowsInstaller.Database' -as [type])) {
      Add-Type -Path (Join-Path $Owner 'Assets/Assemblies/Microsoft.Deployment.WindowsInstaller.dll') -ErrorAction Stop
    }

    function Set-NativeBinaryCell ($File, $PayloadFile, $Sql = 'UPDATE `Blobs` SET `Data` = ? WHERE `Name` = ''target''') {
      Edit-TestTransformDatabase $File {
        param($Db)
        $PayloadStream = [IO.File]::OpenRead($PayloadFile)
        $Record = [Microsoft.Deployment.WindowsInstaller.Record]::new(1)
        try {
          $Record.SetStream(1, $PayloadStream)
          $Db.Execute($Sql, $Record)
        } finally { $Record.Dispose(); $PayloadStream.Dispose() }
      }
    }

    function Read-NativeBinaryCell ($File, $Sql = 'SELECT `Data`, `Note` FROM `Blobs` WHERE `Name` = ''target''') {
      $Db = [Microsoft.Deployment.WindowsInstaller.Database]::new($File, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
      try {
        $View = $Db.OpenView($Sql)
        try {
          $View.Execute()
          $Record = $View.Fetch()
          try {
            $Hash = if (!$Record.IsNull(1)) {
              $Data = $Record.GetStream(1)
              try { [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Data)) }
              finally { $Data.Dispose() }
            }
            [ordered]@{ Note = $Record.GetString(2); Hash = $Hash; Null = $Record.IsNull(1) } | ConvertTo-Json -Compress
          } finally { $Record.Dispose() }
        } finally { $View.Dispose() }
      } finally { $Db.Dispose() }
    }

    function Read-ManagedBinaryCell ($File) {
      $InputStream = [IO.File]::OpenRead($File)
      try {
        $Data = Get-MsiTableData -Stream $InputStream -Table Blobs
        $Data.Status | Should -BeExactly 'Complete' -Because $Data.Diagnostic
        $Data.Tables[0].Rows.Count | Should -Be 1
        $Data.Tables[0].Rows[0][0] | Should -BeExactly 'target'
        $Data.Tables[0].Rows[0][2] | Should -BeExactly 'unchanged'
        $Data.Tables[0].Rows[0][1]
      } finally { $InputStream.Dispose() }
    }

    function Read-PreservedBinaryWriteStreams ($File) {
      foreach ($Name in '_StringPool', '_StringData', '_Tables', '_Columns', 'Sample', 'Payload', 'Binary.existing', ([char]5 + 'SummaryInformation')) {
        $IsTable = $Name -cin '_StringPool', '_StringData', '_Tables', '_Columns', 'Sample'
        $RawName = if ($Name[0] -eq [char]5) { $Name } else { ConvertTo-TestMsiTableDataStreamName $Name $IsTable }
        $Bytes = [Dumplings.Tests.CompoundStorage]::ReadRootBytes($File, $RawName)
        [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Bytes))
      }
    }

    function Assert-BinaryWriteFailure ($Arguments, $Expected) {
      $SourceHash = (Get-FileHash -LiteralPath $Source).Hash
      { Copy-MsiWithBinaryCellEdit @Arguments } | Should -Throw $Expected
      $Destination | Should -Not -Exist
      @(Get-ChildItem -LiteralPath $CaseDirectory -Filter '.dumplings-msi-*.tmp' -Force) | Should -HaveCount 0
      (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $SourceHash
    }
  }

  BeforeEach {
    $CaseDirectory = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $CaseDirectory -ItemType Directory
    $Source = Join-Path $CaseDirectory 'base[1].msi'
    $Destination = Join-Path $CaseDirectory 'written[1].msi'
    $Native = Join-Path $CaseDirectory 'native.msi'
    $Payload = Join-Path $CaseDirectory 'data[1].bin'
    [IO.File]::WriteAllBytes($Payload, [byte[]]@(1, 2, 0, 3))
    New-TestTransformDatabase $Source
    Edit-TestTransformDatabase $Source {
      param($Db)
      $Db.Execute('CREATE TABLE `Blobs` (`Name` CHAR(24) NOT NULL, `Data` OBJECT, `Note` CHAR(24) PRIMARY KEY `Name`)')
      $Db.Execute('INSERT INTO `Blobs` (`Name`, `Note`) VALUES (''target'', ''unchanged'')')
    }
    $Arguments = @{ Path = $Source; DestinationPath = $Destination; Table = 'Blobs'; Key = @{ Name = 'target' }; Column = 'Data'; PayloadPath = $Payload; WarningAction = 'SilentlyContinue' }
  }

  It 'writes <Size> bytes over <OldSize> bytes and matches native DTF' -ForEach @(
    @{ Size = 0; OldSize = 4095 },
    @{ Size = 4095; OldSize = 4096 },
    @{ Size = 4096; OldSize = 4095 },
    @{ Size = 65537; OldSize = 4095 }
  ) {
    $OldBytes = [byte[]]::new($OldSize)
    [Random]::new(42).NextBytes($OldBytes)
    [IO.File]::WriteAllBytes($Payload, $OldBytes)
    Set-NativeBinaryCell $Source $Payload
    $NewBytes = [byte[]]::new($Size)
    [Random]::new(43).NextBytes($NewBytes)
    [IO.File]::WriteAllBytes($Payload, $NewBytes)
    $PayloadHash = (Get-FileHash -LiteralPath $Payload).Hash
    $SourceHash = (Get-FileHash -LiteralPath $Source).Hash
    [IO.File]::Copy($Source, $Native)
    Set-NativeBinaryCell $Native $Payload

    # These are PowerShell-relative paths, not paths relative to the CLR working directory.
    Push-Location -LiteralPath $CaseDirectory
    try {
      $Results = @(Copy-MsiWithBinaryCellEdit './base[1].msi' -DestinationPath './written[1].msi' -Table Blobs -Key @{ Name = 'target' } -Column Data -PayloadPath './data[1].bin' -WarningVariable Notices -WarningAction SilentlyContinue)
    } finally { Pop-Location }
    $Results.Count | Should -Be 1
    $Results[0].DestinationPath | Should -BeExactly $Destination
    $Results[0].BytesWritten | Should -BeGreaterOrEqual $Size
    $Notices.Count | Should -Be 1
    $Notices[0].Message | Should -Match 'unsigned'
    (Read-ManagedBinaryCell $Destination).StreamName | Should -BeExactly 'Blobs.target'
    (Read-NativeBinaryCell $Destination) | Should -BeExactly (Read-NativeBinaryCell $Native)
    (Read-NativeBinaryCell $Destination | ConvertFrom-Json).Hash | Should -BeExactly $PayloadHash
    (Read-PreservedBinaryWriteStreams $Destination) -join ',' | Should -BeExactly ((Read-PreservedBinaryWriteStreams $Source) -join ',')
    (Get-FileHash -LiteralPath $Payload).Hash | Should -BeExactly $PayloadHash
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $SourceHash
  }

  It 'creates an owned stream when the target marker was null' {
    [IO.File]::Copy($Source, $Native)
    Set-NativeBinaryCell $Native $Payload
    $null = Copy-MsiWithBinaryCellEdit @Arguments
    (Read-NativeBinaryCell $Destination) | Should -BeExactly (Read-NativeBinaryCell $Native)
    (Read-ManagedBinaryCell $Destination).StreamName | Should -BeExactly 'Blobs.target'
  }

  It 'clears a nullable marker and removes only its owned stream' {
    [IO.File]::Copy($Source, $Native)
    Set-NativeBinaryCell $Source $Payload
    $Arguments.Remove('PayloadPath')
    $null = Copy-MsiWithBinaryCellEdit @Arguments -Clear
    (Read-NativeBinaryCell $Destination) | Should -BeExactly (Read-NativeBinaryCell $Native)
    (Read-ManagedBinaryCell $Destination) | Should -BeNullOrEmpty
    $InputStream = [IO.File]::OpenRead($Destination)
    try {
      $Absent = Join-Path $CaseDirectory 'absent.bin'
      Export-MsiStream -Stream $InputStream -Name Blobs.target -DestinationPath $Absent -AllowMissing | Should -BeNullOrEmpty
      $Absent | Should -Not -Exist
    } finally { $InputStream.Dispose() }
    (Read-PreservedBinaryWriteStreams $Destination) -join ',' | Should -BeExactly ((Read-PreservedBinaryWriteStreams $Source) -join ',')
  }

  It 'does not treat a false clear switch as consent' {
    $Arguments.Remove('PayloadPath')
    $Arguments.Clear = $false
    Assert-BinaryWriteFailure $Arguments '*specify -Clear*'
  }

  It 'rejects clearing a nonnullable binary column' {
    $Arguments.Remove('PayloadPath')
    $Arguments.Table = 'Binary'
    $Arguments.Key = @{ Name = 'existing' }
    $Arguments.Clear = $true
    Assert-BinaryWriteFailure $Arguments '*requires a non-null value*'
  }

  It 'rejects <Case> before publication' -ForEach @(
    @{ Case = 'a mismatched key'; TargetKey = @{ Name = 'TARGET' }; TargetColumn = 'Data'; Expected = '*No row matches*' },
    @{ Case = 'a scalar column'; TargetKey = @{ Name = 'target' }; TargetColumn = 'Note'; Expected = '*not a binary column*' },
    @{ Case = 'an unknown column'; TargetKey = @{ Name = 'target' }; TargetColumn = 'data'; Expected = '*only declared columns*' },
    @{ Case = 'a key column'; TargetKey = @{ Name = 'target' }; TargetColumn = 'Name'; Expected = '*cannot change primary key columns*' }
  ) {
    $Arguments.Key = $TargetKey
    $Arguments.Column = $TargetColumn
    Assert-BinaryWriteFailure $Arguments $Expected
  }

  It 'rejects an omitted nullable key component or null in a nonnullable component' {
    Edit-TestTransformDatabase $Source {
      param($Db)
      $Db.Execute('CREATE TABLE `NullableBlob` (`Group` CHAR(24), `Id` LONG NOT NULL, `Data` OBJECT PRIMARY KEY `Group`, `Id`)')
      $Db.Execute('INSERT INTO `NullableBlob` (`Id`) VALUES (1)')
    }
    $Arguments.Table = 'NullableBlob'
    $Arguments.Key = @{ Id = 1 }
    Assert-BinaryWriteFailure $Arguments '*explicit primary-key value*'
    $Arguments.Key = @{ Group = $null; Id = $null }
    Assert-BinaryWriteFailure $Arguments '*requires a non-null value*'
  }

  It 'matches native DTF with an explicit NULL key component: <Operation>' -ForEach @(
    @{ Operation = 'replace' }, @{ Operation = 'clear' }
  ) {
    Edit-TestTransformDatabase $Source {
      param($Db)
      $Db.Execute('CREATE TABLE `NullableBlob` (`Group` CHAR(24), `Id` LONG NOT NULL, `Data` OBJECT, `Note` CHAR(24) PRIMARY KEY `Group`, `Id`)')
      $Db.Execute('INSERT INTO `NullableBlob` (`Id`, `Note`) VALUES (1, ''target'')')
      $Db.Execute('INSERT INTO `NullableBlob` (`Group`, `Id`, `Note`) VALUES (''other'', 1, ''sibling'')')
    }
    $Update = 'UPDATE `NullableBlob` SET `Data` = ? WHERE `Group` IS NULL AND `Id` = 1'
    $Select = 'SELECT `Data`, `Note` FROM `NullableBlob` WHERE `Group` IS NULL AND `Id` = 1'
    Set-NativeBinaryCell -File $Source -PayloadFile $Payload -Sql $Update
    Set-NativeBinaryCell -File $Source -PayloadFile $Payload -Sql 'UPDATE `NullableBlob` SET `Data` = ? WHERE `Group` = ''other'' AND `Id` = 1'
    $SourceHash = (Get-FileHash -LiteralPath $Source).Hash
    [IO.File]::Copy($Source, $Native)
    $Arguments.Table = 'NullableBlob'
    $Arguments.Key = @{ Group = $null; Id = 1 }
    if ($Operation -eq 'replace') {
      [IO.File]::WriteAllBytes($Payload, [byte[]]@(2, 0, 47))
      Set-NativeBinaryCell -File $Native -PayloadFile $Payload -Sql $Update
    } else {
      Edit-TestTransformDatabase $Native {
        param($Db)
        $Db.Execute('DELETE FROM `NullableBlob` WHERE `Group` IS NULL AND `Id` = 1')
        $Db.Execute('INSERT INTO `NullableBlob` (`Id`, `Note`) VALUES (1, ''target'')')
      }
      $Arguments.Remove('PayloadPath')
      $Arguments.Clear = $true
    }
    $null = Copy-MsiWithBinaryCellEdit @Arguments
    $Actual = Read-NativeBinaryCell $Destination $Select
    $Actual | Should -BeExactly (Read-NativeBinaryCell $Native $Select)
    $Sibling = 'SELECT `Data`, `Note` FROM `NullableBlob` WHERE `Group` = ''other'' AND `Id` = 1'
    (Read-NativeBinaryCell $Destination $Sibling) | Should -BeExactly (Read-NativeBinaryCell $Source $Sibling)
    $InputStream = [IO.File]::OpenRead($Destination)
    try {
      $Exported = Join-Path $CaseDirectory 'nullable-payload.bin'
      $null = Export-MsiStream -Stream $InputStream -Name 'NullableBlob..1' -DestinationPath $Exported -AllowMissing
      if ($Operation -eq 'replace') {
        (Get-FileHash -LiteralPath $Exported).Hash | Should -BeExactly (Get-FileHash -LiteralPath $Payload).Hash
      } else {
        $Exported | Should -Not -Exist
      }
    } finally { $InputStream.Dispose() }
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $SourceHash
  }

  It 'rejects replacing or clearing a stream shared by two dotted composite keys' {
    Edit-TestTransformDatabase $Source {
      param($Db)
      $Db.Execute('CREATE TABLE `SharedBlob` (`A` CHAR(24) NOT NULL, `B` CHAR(24) NOT NULL, `Data` OBJECT PRIMARY KEY `A`, `B`)')
      foreach ($Key in @(@('a.b', 'c'), @('a', 'b.c'))) {
        $Record = [Microsoft.Deployment.WindowsInstaller.Record]::new(3)
        $Data = [IO.File]::OpenRead($Payload)
        try {
          $Record.SetString(1, $Key[0]); $Record.SetString(2, $Key[1]); $Record.SetStream(3, $Data)
          $Db.Execute('INSERT INTO `SharedBlob` (`A`, `B`, `Data`) VALUES (?, ?, ?)', $Record)
        } finally { $Data.Dispose(); $Record.Dispose() }
      }
    }
    $InputStream = [IO.File]::OpenRead($Source)
    try {
      $TableResult = Get-MsiTableData -Stream $InputStream -Table SharedBlob
      $TableResult.Status | Should -BeExactly 'Complete'
      $TableResult.Tables[0].Rows.Count | Should -Be 2
      $TableResult.Tables[0].Rows[0][2].StreamName | Should -BeExactly $TableResult.Tables[0].Rows[1][2].StreamName
    } finally { $InputStream.Dispose() }
    $Arguments.Table = 'SharedBlob'
    $Arguments.Key = @{ A = 'a.b'; B = 'c' }
    Assert-BinaryWriteFailure $Arguments '*Ambiguous shared binary payload*'
    $Arguments.Remove('PayloadPath')
    $Arguments.Clear = $true
    Assert-BinaryWriteFailure $Arguments '*Ambiguous shared binary payload*'
  }

  It 'rejects a root stream collision with a null marker' {
    $RawName = ConvertTo-TestMsiTableDataStreamName 'Blobs.target' $false
    [Dumplings.Tests.CompoundStorage]::AddRootByte($Source, $RawName, 81)
    (Read-ManagedBinaryCell $Source) | Should -BeNullOrEmpty
    Assert-BinaryWriteFailure $Arguments '*unclaimed root stream*'
    [Dumplings.Tests.CompoundStorage]::ReadRootByte($Source, $RawName) | Should -Be 81
  }

  It 'rejects a dotted stream name that another binary table could own' {
    Edit-TestTransformDatabase $Source {
      param($Db)
      $Db.Execute('CREATE TABLE `Blobs.part` (`Name` CHAR(24) NOT NULL, `Data` OBJECT PRIMARY KEY `Name`)')
      $Db.Execute('INSERT INTO `Blobs` (`Name`, `Note`) VALUES (''part.name'', ''other'')')
    }
    $Arguments.Key = @{ Name = 'part.name' }
    Assert-BinaryWriteFailure $Arguments '*Ambiguous cross-table binary stream names*'
  }

  It 'rejects an oversized payload before copying' {
    $Oversized = [IO.File]::OpenWrite($Payload)
    try { $Oversized.SetLength(128MB + 1) } finally { $Oversized.Dispose() }
    Assert-BinaryWriteFailure $Arguments '*at most 128 MiB*'
  }

  It 'does not open a missing payload on WhatIf' {
    [IO.File]::Delete($Payload)
    @(Copy-MsiWithBinaryCellEdit @Arguments -WhatIf) | Should -HaveCount 0
    $Destination | Should -Not -Exist
  }

  It 'does not overwrite an existing destination' {
    [IO.File]::WriteAllText($Destination, 'keep')
    { Copy-MsiWithBinaryCellEdit @Arguments } | Should -Throw '*destination already exists*'
    [IO.File]::ReadAllText($Destination) | Should -BeExactly 'keep'
    @(Get-ChildItem -LiteralPath $CaseDirectory -Filter '.dumplings-msi-*.tmp' -Force) | Should -HaveCount 0
  }

  It 'cleans up after a late failure at the atomic move' {
    $Arguments.DestinationPath = Join-Path $CaseDirectory (('x' * 300) + '.msi')
    $SourceHash = (Get-FileHash -LiteralPath $Source).Hash
    $PayloadHash = (Get-FileHash -LiteralPath $Payload).Hash
    $Failure = $null
    try { $null = Copy-MsiWithBinaryCellEdit @Arguments } catch { $Failure = $_ }
    $Failure | Should -Not -BeNullOrEmpty
    $Failure.Exception.InnerException.StackTrace | Should -Match '(FileSystem.MoveFile|File.Move)'
    @(Get-ChildItem -LiteralPath $CaseDirectory -Filter '*.msi' -Force) | Should -HaveCount 1
    @(Get-ChildItem -LiteralPath $CaseDirectory -Filter '.dumplings-msi-*.tmp' -Force) | Should -HaveCount 0
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $SourceHash
    (Get-FileHash -LiteralPath $Payload).Hash | Should -BeExactly $PayloadHash
  }
}
