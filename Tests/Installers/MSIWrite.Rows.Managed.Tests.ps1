# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiWideStringFixture.ps1')
  Import-Module (Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI/Libraries/Installers/MSIPartial.psm1')
  if (!('Microsoft.Deployment.WindowsInstaller.Database' -as [type])) {
    $null = [Reflection.Assembly]::LoadFrom((Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI/Assets/Assemblies/Microsoft.Deployment.WindowsInstaller.dll'))
  }

  . (Join-Path $PSScriptRoot '../Support/MsiRowWriteFixture.ps1')
}

Describe 'Portable MSI scalar row writes' -Tag WindowsOnly -Skip:(-not $IsWindows) {
  BeforeEach {
    $CasePath = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $CasePath -ItemType Directory
    $Source = Join-Path $CasePath 'source[1].msi'
    $Output = Join-Path $CasePath 'output[1].msi'
    New-RowWriteDatabase $Source
    $Hash = (Get-FileHash -LiteralPath $Source).Hash
  }

  It 'inserts a composite-key row and matches an independent native insertion' {
    $Oracle = Join-Path $CasePath 'oracle.msi'
    [IO.File]::Copy($Source, $Oracle)
    $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Oracle, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::Direct)
    try {
      $Database.Execute('INSERT INTO `Sample` (`Group`, `Id`, `Small`, `Label`, `Required`) VALUES (''group'', 2, -32767, ''new'', ''stay'')')
      $Database.Commit()
    } finally { $Database.Dispose() }
    $Result = Copy-MsiWithInsertedRow $Source -DestinationPath $Output -Table Sample -Row @{ Group = 'group'; Id = 2; Small = -32767; Label = 'new'; Required = 'stay' } -WarningVariable Notice -WarningAction SilentlyContinue
    $Result.DestinationPath | Should -BeExactly $Output
    "$Notice" | Should -Match 'Treat the output MSI as unsigned'
    (ConvertTo-Json -InputObject @(Read-NativeRows $Output) -Compress) | Should -BeExactly (ConvertTo-Json -InputObject @(Read-NativeRows $Oracle) -Compress)
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Hash
    $Read = Read-ManagedRows $Output
    $Read.Status | Should -BeExactly 'Complete' -Because $Read.Diagnostic
    $Read.Tables[0].Rows.Count | Should -Be 3
    $Read.Tables[1].GetValue(0, 'Caption') | Should -BeExactly 'shared'
  }

  It 'uses string IDs for native key lookup even when a new string sorts first lexically' {
    $null = Copy-MsiWithInsertedRow $Source -DestinationPath $Output -Table Sample -Row @{ Group = 'aaa'; Id = -42; Label = 'aaa'; Required = 'stay' } -WarningAction SilentlyContinue
    $Values = @(Read-NativeRows $Output 'SELECT `Group`, `Id`, `Small`, `Label`, `Required` FROM `Sample` WHERE `Group` = ''aaa'' AND `Id` = -42')
    $Values.Count | Should -Be 1
    $Values[0][3] | Should -BeExactly 'aaa'
    $Values[0][2] | Should -BeNullOrEmpty
    $Removed = Join-Path $CasePath 'removed.msi'
    $null = Copy-MsiWithDeletedRow $Output -DestinationPath $Removed -Table Sample -Key @{ Group = 'aaa'; Id = -42 } -WarningAction SilentlyContinue
    (ConvertTo-Json -InputObject @(Read-NativeRows $Removed) -Compress) | Should -BeExactly (ConvertTo-Json -InputObject @(Read-NativeRows $Source) -Compress)
  }

  It 'deletes a row with shared and last-use strings without damaging another table' {
    $null = Copy-MsiWithDeletedRow $Source -DestinationPath $Output -Table Sample -Key @{ Group = 'group'; Id = 3 } -WarningAction SilentlyContinue
    $Read = Read-ManagedRows $Output
    $Read.Status | Should -BeExactly 'Complete' -Because $Read.Diagnostic
    $Read.Tables[0].Rows.Count | Should -Be 1
    $Read.Tables[0].GetValue(0, 'Label') | Should -BeExactly 'shared'
    $Read.Tables[1].GetValue(0, 'Caption') | Should -BeExactly 'shared'
    @(Read-NativeRows $Output).Count | Should -Be 1
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Hash
  }

  It 'retains an empty table stream and can insert into that empty table again' {
    $First = Join-Path $CasePath 'first.msi'
    $null = Copy-MsiWithDeletedRow $Source -DestinationPath $First -Table Sample -Key @{ Group = 'group'; Id = 3 } -WarningAction SilentlyContinue
    $null = Copy-MsiWithDeletedRow $First -DestinationPath $Output -Table Sample -Key @{ Group = 'group'; Id = 1 } -WarningAction SilentlyContinue
    (Read-ManagedRows $Output).Tables[0].Rows.Count | Should -Be 0
    @(Read-NativeRows $Output).Count | Should -Be 0
    $Restored = Join-Path $CasePath 'restored.msi'
    $null = Copy-MsiWithInsertedRow $Output -DestinationPath $Restored -Table Sample -Row @{ Group = 'again'; Id = 0; Required = 'stay' } -WarningAction SilentlyContinue
    @(Read-NativeRows $Restored).Count | Should -Be 1
  }

  It 'inserts CP932 text and reuses one ID for repeated values in the same row' {
    [IO.File]::Delete($Source)
    New-RowWriteDatabase $Source -CodePage 932
    $Value = [string][char]0x65E5 + [char]0x672C
    $null = Copy-MsiWithInsertedRow $Source -DestinationPath $Output -Table Sample -Row @{ Group = $Value; Id = 4; Label = $Value; Required = 'stay' } -WarningAction SilentlyContinue
    $Read = Read-ManagedRows $Output
    $Read.Status | Should -BeExactly 'Complete' -Because $Read.Diagnostic
    $Read.Tables[0].GetValue(2, 'Label') | Should -BeExactly $Value
    @(Read-NativeRows $Output).Count | Should -Be 3
  }

  It 'resolves caller-relative literal paths and honors WhatIf without output' {
    Push-Location $CasePath
    try {
      @(Copy-MsiWithInsertedRow './source[1].msi' -DestinationPath './output[1].msi' -Table Sample -Row @{ Group = 'group'; Id = 2; Required = 'stay' } -WhatIf) | Should -HaveCount 0
      $Output | Should -Not -Exist
      $null = Copy-MsiWithInsertedRow './source[1].msi' -DestinationPath './output[1].msi' -Table Sample -Row @{ Group = 'group'; Id = 2; Required = 'stay' } -WarningAction SilentlyContinue
      $Result = Join-Path $CasePath 'deleted.msi'
      @(Copy-MsiWithDeletedRow './source[1].msi' -DestinationPath './deleted.msi' -Table Sample -Key @{ Group = 'group'; Id = 1 } -WhatIf) | Should -HaveCount 0
      $Result | Should -Not -Exist
    } finally { Pop-Location }
  }

  It 'rejects <Case> before publishing output' -ForEach @(
    @{ Case = 'duplicate key'; Row = @{ Group = 'group'; Id = 1; Required = 'stay' }; Why = '*already has*' }
    @{ Case = 'missing required field'; Row = @{ Group = 'group'; Id = 2 }; Why = '*requires a non-null*' }
    @{ Case = 'missing key'; Row = @{ Id = 2; Required = 'stay' }; Why = '*requires a non-null*' }
    @{ Case = 'wrong key case'; Row = @{ group = 'group'; Id = 2; Required = 'stay' }; Why = '*requires a non-null*' }
    @{ Case = 'unknown field'; Row = @{ Group = 'group'; Id = 2; Required = 'stay'; Wrong = 1 }; Why = '*only declared columns*' }
    @{ Case = 'numeric string'; Row = @{ Group = 'group'; Id = '2'; Required = 'stay' }; Why = '*integral value*' }
    @{ Case = 'numeric text value'; Row = @{ Group = 'group'; Id = 2; Label = 123; Required = 'stay' }; Why = '*nonempty text*' }
    @{ Case = 'short underflow'; Row = @{ Group = 'group'; Id = 2; Small = -32768; Required = 'stay' }; Why = '*representable range*' }
    @{ Case = 'reserved long'; Row = @{ Group = 'group'; Id = [int]::MinValue; Required = 'stay' }; Why = '*representable range*' }
    @{ Case = 'column width'; Row = @{ Group = 'group'; Id = 2; Required = 'too long' }; Why = '*length limit*' }
    @{ Case = 'empty string'; Row = @{ Group = 'group'; Id = 2; Label = ''; Required = 'stay' }; Why = '*nonempty text*' }
    @{ Case = 'unencodable text'; Row = @{ Group = 'group'; Id = 2; Label = [string][char]0x65E5; Required = 'stay' }; Why = '*cannot be encoded*' }
  ) {
    { Copy-MsiWithInsertedRow $Source -DestinationPath $Output -Table Sample -Row $Row -WarningAction SilentlyContinue } | Should -Throw $Why
    $Output | Should -Not -Exist
    @(Get-ChildItem $CasePath -Filter '.dumplings-msi-*.tmp' -Force) | Should -HaveCount 0
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Hash
  }

  It 'refuses missing keys, extra fields and unmatched deletes without overwriting a destination' {
    { Copy-MsiWithDeletedRow $Source -DestinationPath $Output -Table Sample -Key @{ Group = 'group' } } | Should -Throw '*requires a non-null*'
    { Copy-MsiWithDeletedRow $Source -DestinationPath $Output -Table Sample -Key @{ Group = 'group'; Id = 9 } } | Should -Throw '*No row matches*'
    { Copy-MsiWithDeletedRow $Source -DestinationPath $Output -Table Sample -Key @{ Group = 'group'; Id = 1; Label = 'shared' } } | Should -Throw '*exactly the primary key*'
    [IO.File]::WriteAllText($Output, 'keep')
    { Copy-MsiWithDeletedRow $Source -DestinationPath $Output -Table Sample -Key @{ Group = 'group'; Id = 1 } } | Should -Throw '*already exists*'
    [IO.File]::ReadAllText($Output) | Should -BeExactly 'keep'
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Hash
  }

  It 'writes high 24-bit IDs without rewriting existing ID widths' {
    $Wide = Join-Path $CasePath 'wide.msi'
    $null = New-TestMsiWideStringDatabase -Path $Wide
    $Value = 'row writer high ID'
    $null = Copy-MsiWithInsertedRow $Wide -DestinationPath $Output -Table ZStringProbe -Row @{ Id = 4; Label = $Value } -WarningAction SilentlyContinue
    $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Output, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
    try { $Database.ExecuteStringQuery('SELECT `Label` FROM `ZStringProbe` WHERE `Id` = 4', [object[]]@()) | Should -BeExactly $Value }
    finally { $Database.Dispose() }
  }

  It 'moves long string data into regular sectors without losing native lookup' {
    $Value = 'z' * 5000
    $null = Copy-MsiWithInsertedRow $Source -DestinationPath $Output -Table Sample -Row @{ Group = 'large'; Id = 2; Label = $Value; Required = 'stay' } -WarningAction SilentlyContinue
    $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Output, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
    try { $Database.ExecuteStringQuery('SELECT `Label` FROM `Sample` WHERE `Group` = ''large'' AND `Id` = 2', [object[]]@()) | Should -BeExactly $Value }
    finally { $Database.Dispose() }
  }

  It 'does not rewrite the string pool for a numeric-only row' {
    $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Source, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::Direct)
    try {
      $Database.Execute('CREATE TABLE `Numbers` (`Id` SHORT NOT NULL, `Amount` LONG PRIMARY KEY `Id`)')
      $Database.Execute('INSERT INTO `Numbers` (`Id`, `Amount`) VALUES (-1, 5)')
      $Database.Execute('INSERT INTO `Numbers` (`Id`, `Amount`) VALUES (1, 7)')
      $Database.Commit()
    } finally { $Database.Dispose() }
    $Result = Copy-MsiWithInsertedRow $Source -DestinationPath $Output -Table Numbers -Row @{ Id = 0; Amount = -200 } -WarningAction SilentlyContinue
    $Result.BytesWritten | Should -Be 18
    $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Output, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
    try { $Database.ExecuteIntegerQuery('SELECT `Amount` FROM `Numbers` WHERE `Id` = 0', [object[]]@()) | Should -Be -200 }
    finally { $Database.Dispose() }
  }

  It 'creates declared empty streams and edits null binary rows without payloads' {
    $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Source, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::Direct)
    try {
      $Database.Execute('CREATE TABLE `EmptyTable` (`Id` SHORT NOT NULL PRIMARY KEY `Id`)')
      $Database.Execute('CREATE TABLE `BinaryTable` (`Id` SHORT NOT NULL, `Data` OBJECT PRIMARY KEY `Id`)')
      $Database.Execute('INSERT INTO `BinaryTable` (`Id`) VALUES (1)')
      $Database.Commit()
    } finally { $Database.Dispose() }
    $Created = Join-Path $CasePath 'created-table.msi'
    $null = Copy-MsiWithInsertedRow $Source -DestinationPath $Created -Table EmptyTable -Row @{ Id = 2 } -WarningAction SilentlyContinue
    $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Created, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
    try { @($Database.ExecuteIntegerQuery('SELECT `Id` FROM `EmptyTable`')) | Should -Be @(2) }
    finally { $Database.Dispose() }
    $null = Copy-MsiWithInsertedRow $Source -DestinationPath $Output -Table BinaryTable -Row @{ Id = 2 } -WarningAction SilentlyContinue
    $Deleted = Join-Path $CasePath 'deleted-null-binary.msi'
    $null = Copy-MsiWithDeletedRow $Output -DestinationPath $Deleted -Table BinaryTable -Key @{ Id = 1 } -WarningAction SilentlyContinue
    $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Deleted, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
    try { @($Database.ExecuteIntegerQuery('SELECT `Id` FROM `BinaryTable`')) | Should -Be @(2) }
    finally { $Database.Dispose() }
  }
}
