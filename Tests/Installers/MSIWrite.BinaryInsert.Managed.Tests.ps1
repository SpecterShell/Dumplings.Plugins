#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

Describe 'Managed MSI binary row insertion' -Tag Unit, WindowsOnly, NativeOracle -Skip:(-not $IsWindows) {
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

    function Add-NativeBinaryRow ($File, $Row, $PayloadFile) {
      Edit-TestTransformDatabase $File {
        param($Db)
        $Record = [Microsoft.Deployment.WindowsInstaller.Record]::new(5)
        $InputStream = [IO.File]::OpenRead($PayloadFile)
        try {
          if ($null -ne $Row.Group) { $Record.SetString(1, $Row.Group) }
          $Record.SetString(2, $Row.Code)
          $Record.SetInteger(3, $Row.Id)
          if ($null -ne $Row.Note) { $Record.SetString(4, $Row.Note) }
          $Record.SetStream(5, $InputStream)
          $Db.Execute('INSERT INTO `Blobs` (`Group`, `Code`, `Id`, `Note`, `Data`) VALUES (?, ?, ?, ?, ?)', $Record)
        } finally { $Record.Dispose(); $InputStream.Dispose() }
      }
    }

    function Read-NativeBinaryRowEvidence ($File) {
      $Db = [Microsoft.Deployment.WindowsInstaller.Database]::new($File, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
      try {
        $View = $Db.OpenView('SELECT `Group`, `Code`, `Id`, `Note`, `Data` FROM `Blobs` ORDER BY `Group`, `Code`, `Id`')
        try {
          $View.Execute()
          $Rows = while ($Record = $View.Fetch()) {
            try {
              $Hash = if (!$Record.IsNull(5)) {
                $Data = $Record.GetStream(5)
                try { [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Data)) }
                finally { $Data.Dispose() }
              }
              [ordered]@{
                Group = if (!$Record.IsNull(1)) { $Record.GetString(1) }
                Code  = $Record.GetString(2)
                Id    = $Record.GetInteger(3)
                Note  = if (!$Record.IsNull(4)) { $Record.GetString(4) }
                Hash  = $Hash
              }
            } finally { $Record.Dispose() }
          }
          ConvertTo-Json -InputObject @($Rows) -Depth 4 -Compress
        } finally { $View.Dispose() }
      } finally { $Db.Dispose() }
    }

    function Read-ManagedBinaryRowTable ($File) {
      $InputStream = [IO.File]::OpenRead($File)
      try {
        $Result = Get-MsiTableData -Stream $InputStream -Table Blobs
        $Result.Status | Should -BeExactly 'Complete' -Because $Result.Diagnostic
        $Result.Tables[0]
      } finally { $InputStream.Dispose() }
    }

    function Read-BinaryInsertPreservedStreamHash ($File) {
      foreach ($Name in '_Tables', '_Columns', 'Sample', 'Payload', 'Binary.existing', ([char]5 + 'SummaryInformation')) {
        $RawName = if ($Name[0] -eq [char]5) { $Name } else { ConvertTo-TestMsiTableDataStreamName $Name ($Name -cin '_Tables', '_Columns', 'Sample') }
        $Bytes = [Dumplings.Tests.CompoundStorage]::ReadRootBytes($File, $RawName)
        [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Bytes))
      }
    }

    function Assert-BinaryInsertFailure ($Arguments, $Expected) {
      $SourceHash = (Get-FileHash -LiteralPath $Source).Hash
      { Copy-MsiWithInsertedBinaryRow @Arguments } | Should -Throw $Expected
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
      $Db.Execute('CREATE TABLE `Blobs` (`Group` CHAR(24), `Code` CHAR(24) NOT NULL, `Id` LONG NOT NULL, `Note` CHAR(24), `Data` OBJECT PRIMARY KEY `Group`, `Code`, `Id`)')
    }
    $Arguments = @{
      Path = $Source; DestinationPath = $Destination; Table = 'Blobs'; Row = [ordered]@{ Group = 'new'; Code = 'release'; Id = -7; Note = 'shared' }
      Column = 'Data'; PayloadPath = $Payload; WarningAction = 'SilentlyContinue'
    }
  }

  It 'matches native DTF inserting <Size> bytes with <Case>' -ForEach @(
    @{ Size = 0; Case = 'an empty table'; Existing = $false; NullKey = $false },
    @{ Size = 4095; Case = 'a present row'; Existing = $true; NullKey = $false },
    @{ Size = 4096; Case = 'a missing table stream'; Existing = $false; NullKey = $false },
    @{ Size = 65537; Case = 'a nullable key and a present row'; Existing = $true; NullKey = $true }
  ) {
    if ($Existing) {
      Add-NativeBinaryRow -File $Source -Row @{ Group = 'seed'; Code = 'release'; Id = 15; Note = 'keep' } -PayloadFile $Payload
    } else {
      (Read-ManagedBinaryRowTable $Source).Rows.Count | Should -Be 0
      if ($Size -eq 4096) {
        # Native creation can leave an empty stream. Exercise the catalog-only form too.
        $TableName = ConvertTo-TestMsiTableDataStreamName 'Blobs' $true
        try { [Dumplings.Tests.CompoundStorage]::ReadRootBytes($Source, $TableName) | Out-Null; $Present = $true }
        catch [System.Runtime.InteropServices.COMException] { $Present = $false }
        if ($Present) { [Dumplings.Tests.CompoundStorage]::RemoveRoot($Source, $TableName) }
      }
    }
    if ($NullKey) { $Arguments.Row.Group = $null; $Arguments.Row.Remove('Note') }
    $Bytes = [byte[]]::new($Size)
    [Random]::new(42).NextBytes($Bytes)
    [IO.File]::WriteAllBytes($Payload, $Bytes)
    $SourceHash = (Get-FileHash -LiteralPath $Source).Hash
    $PayloadHash = (Get-FileHash -LiteralPath $Payload).Hash
    [IO.File]::Copy($Source, $Native)
    Add-NativeBinaryRow -File $Native -Row $Arguments.Row -PayloadFile $Payload

    $Arguments.Path = './base[1].msi'
    $Arguments.DestinationPath = './written[1].msi'
    $Arguments.PayloadPath = './data[1].bin'
    Push-Location -LiteralPath $CaseDirectory
    try { $Result = @(Copy-MsiWithInsertedBinaryRow @Arguments -WarningVariable Notices) }
    finally { Pop-Location }
    $Result.Count | Should -Be 1
    $Result[0].DestinationPath | Should -BeExactly $Destination
    $Notices.Count | Should -Be 1
    $Notices[0].Message | Should -Match 'unsigned'
    $Arguments.Row.Contains('Data') | Should -BeFalse
    $Evidence = Read-NativeBinaryRowEvidence $Destination
    $Evidence | Should -BeExactly (Read-NativeBinaryRowEvidence $Native)
    $AllRows = ConvertFrom-Json -InputObject $Evidence -NoEnumerate
    ($AllRows | Where-Object Id -EQ -7).Hash | Should -BeExactly $PayloadHash
    $Managed = Read-ManagedBinaryRowTable $Destination
    $Managed.Rows.Count | Should -Be (1 + [int]$Existing)
    $Inserted = $Managed.Rows.Where({ $_[2] -eq -7 }, 'First')[0]
    $Inserted[4].StreamName | Should -BeExactly "Blobs.$($Arguments.Row.Group).release.-7"
    (Read-TestTransformTables $Destination) | Should -BeExactly (Read-TestTransformTables $Source)
    (Read-BinaryInsertPreservedStreamHash $Destination) -join ',' | Should -BeExactly ((Read-BinaryInsertPreservedStreamHash $Source) -join ',')
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $SourceHash
    (Get-FileHash -LiteralPath $Payload).Hash | Should -BeExactly $PayloadHash
  }

  It 'rejects a duplicate key without changing its existing payload' {
    Add-NativeBinaryRow -File $Source -Row $Arguments.Row -PayloadFile $Payload
    Assert-BinaryInsertFailure $Arguments '*already has the supplied MSI primary key*'
  }

  It 'rejects typed keys that alias another row through their dotted stream name' {
    Add-NativeBinaryRow -File $Source -Row @{ Group = 'a.b'; Code = 'c'; Id = -7 } -PayloadFile $Payload
    $Arguments.Row = @{ Group = 'a'; Code = 'b.c'; Id = -7 }
    Assert-BinaryInsertFailure $Arguments '*Ambiguous shared binary payload*'
  }

  It 'rejects an unclaimed <NameType> root stream name' -ForEach @(
    @{ NameType = 'encoded'; Expected = '*unclaimed root stream*' },
    @{ NameType = 'literal'; Expected = '*logical root stream name already exists*' }
  ) {
    $Logical = 'Blobs.new.release.-7'
    $RawName = if ($NameType -eq 'encoded') { ConvertTo-TestMsiTableDataStreamName $Logical $false } else { $Logical }
    [Dumplings.Tests.CompoundStorage]::AddRootByte($Source, $RawName, 91)
    Assert-BinaryInsertFailure $Arguments $Expected
    [Dumplings.Tests.CompoundStorage]::ReadRootByte($Source, $RawName) | Should -Be 91
  }

  It 'rejects a compatible name from a different binary table' {
    Edit-TestTransformDatabase $Source {
      param($Db)
      $Db.Execute('CREATE TABLE `Blobs.new` (`Code` CHAR(24) NOT NULL, `Id` LONG NOT NULL, `Data` OBJECT PRIMARY KEY `Code`, `Id`)')
    }
    Assert-BinaryInsertFailure $Arguments '*Ambiguous cross-table binary stream names*'
  }

  It 'rejects <Case> before publication' -ForEach @(
    @{ Case = 'an inline binary value'; Change = @{ Data = $null }; Expected = '*Omit the binary column*' },
    @{ Case = 'a numeric string key'; Change = @{ Id = '-7' }; Expected = '*integral value*' },
    @{ Case = 'an omitted nullable key'; Change = @{}; Expected = '*explicit primary-key value*' },
    @{ Case = 'an unknown binary column'; Change = @{}; Expected = '*only declared columns*' },
    @{ Case = 'a scalar column as payload target'; Change = @{}; Expected = '*nonempty text*' }
  ) {
    foreach ($Key in $Change.Keys) { $Arguments.Row[$Key] = $Change[$Key] }
    if ($Case -eq 'an omitted nullable key') { $Arguments.Row.Remove('Group') }
    if ($Case -eq 'an unknown binary column') { $Arguments.Column = 'data' }
    if ($Case -eq 'a scalar column as payload target') { $Arguments.Column = 'Note'; $Arguments.Row.Remove('Note') }
    Assert-BinaryInsertFailure $Arguments $Expected
  }

  It 'still allows scalar insertion with a nullable binary column' {
    $null = Copy-MsiWithInsertedRow -Path $Source -DestinationPath $Destination -Table Blobs -Row $Arguments.Row -WarningAction SilentlyContinue
    $Evidence = ConvertFrom-Json -InputObject (Read-NativeBinaryRowEvidence $Destination) -NoEnumerate
    $Evidence.Count | Should -Be 1
    $Evidence[0].Hash | Should -BeNullOrEmpty
  }

  It 'rejects an oversized payload before writing' {
    $File = [IO.File]::OpenWrite($Payload)
    try { $File.SetLength(128MB + 1) } finally { $File.Dispose() }
    Assert-BinaryInsertFailure $Arguments '*at most 128 MiB*'
  }

  It 'honors WhatIf without opening the payload' {
    [IO.File]::Delete($Payload)
    @(Copy-MsiWithInsertedBinaryRow @Arguments -WhatIf) | Should -HaveCount 0
    $Destination | Should -Not -Exist
  }

  It 'does not overwrite the destination' {
    [IO.File]::WriteAllText($Destination, 'preserve')
    { Copy-MsiWithInsertedBinaryRow @Arguments } | Should -Throw '*destination already exists*'
    [IO.File]::ReadAllText($Destination) | Should -BeExactly 'preserve'
    @(Get-ChildItem -LiteralPath $CaseDirectory -Filter '.dumplings-msi-*.tmp' -Force) | Should -HaveCount 0
  }

  It 'removes its temporary output on a late publication failure' {
    $Arguments.DestinationPath = Join-Path $CaseDirectory (('x' * 300) + '.msi')
    $Hash = (Get-FileHash -LiteralPath $Source).Hash
    $Failure = $null
    try { $null = Copy-MsiWithInsertedBinaryRow @Arguments } catch { $Failure = $_ }
    $Failure | Should -Not -BeNullOrEmpty
    $Failure.Exception.InnerException.StackTrace | Should -Match '(FileSystem.MoveFile|File.Move)'
    @(Get-ChildItem -LiteralPath $CaseDirectory -Filter '*.msi' -Force) | Should -HaveCount 1
    @(Get-ChildItem -LiteralPath $CaseDirectory -Filter '.dumplings-msi-*.tmp' -Force) | Should -HaveCount 0
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Hash
  }
}
