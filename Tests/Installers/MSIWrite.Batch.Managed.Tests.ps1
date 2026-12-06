# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiRowWriteFixture.ps1')
  Import-Module (Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI/Libraries/Installers/MSIPartial.psm1')
  if (!('Microsoft.Deployment.WindowsInstaller.Database' -as [type])) {
    $null = [Reflection.Assembly]::LoadFrom((Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI/Assets/Assemblies/Microsoft.Deployment.WindowsInstaller.dll'))
  }
}

Describe 'Atomic MSI table transactions' -Tag Unit, WindowsOnly -Skip:(-not $IsWindows) {
  BeforeEach {
    $CasePath = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $null = New-Item $CasePath -ItemType Directory
    $Source = Join-Path $CasePath 'source[1].msi'
    $Output = Join-Path $CasePath 'output[1].msi'
    New-RowWriteDatabase $Source
    $Hash = (Get-FileHash -LiteralPath $Source).Hash
  }

  It 'applies ordered mixed changes across two tables and matches native SQL' {
    $Oracle = Join-Path $CasePath 'oracle.msi'
    [IO.File]::Copy($Source, $Oracle)
    $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Oracle, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::Direct)
    try {
      $Database.Execute('UPDATE `Sample` SET `Label` = ''new'', `Small` = NULL WHERE `Group` = ''group'' AND `Id` = 1')
      $Database.Execute('DELETE FROM `Sample` WHERE `Group` = ''group'' AND `Id` = 3')
      $Database.Execute('INSERT INTO `Sample` (`Group`, `Id`, `Label`, `Required`) VALUES (''first'', 2, ''new'', ''stay'')')
      $Database.Execute('UPDATE `Other` SET `Caption` = ''new'' WHERE `Id` = 1')
      $Database.Commit()
    } finally { $Database.Dispose() }
    $Changes = @(
      @{ Table = 'Sample'; Operation = 'Update'; Key = @{ Group = 'group'; Id = 1 }; Values = @{ Label = 'new'; Small = $null } }
      @{ Table = 'Sample'; Operation = 'Delete'; Key = @{ Group = 'group'; Id = 3 } }
      @{ Table = 'Sample'; Operation = 'Insert'; Values = @{ Group = 'first'; Id = 2; Label = 'new'; Required = 'stay' } }
      @{ Table = 'Other'; Operation = 'Update'; Key = @{ Id = 1 }; Values = @{ Caption = 'new' } }
    )
    $Result = Copy-MsiWithTableChanges $Source -DestinationPath $Output -Change $Changes -WarningAction SilentlyContinue
    $Result.DestinationPath | Should -BeExactly $Output
    (ConvertTo-Json -InputObject @(Read-NativeRows $Output) -Compress) | Should -BeExactly (ConvertTo-Json -InputObject @(Read-NativeRows $Oracle) -Compress)
    $Managed = Read-ManagedRows $Output
    $Managed.Status | Should -BeExactly Complete -Because $Managed.Diagnostic
    $Managed.Tables[1].GetValue(0, 'Caption') | Should -BeExactly new
    $Managed.Tables[0].GetValue(0, 'Required') | Should -BeExactly stay
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Hash
  }

  It 'does not retain transient strings from insert update delete sequences' {
    $Changes = @(
      @{ Table = 'Sample'; Operation = 'Insert'; Values = @{ Group = 'transient'; Id = 2; Required = 'stay' } }
      @{ Table = 'Sample'; Operation = 'Update'; Key = @{ Group = 'transient'; Id = 2 }; Values = @{ Label = 'discarded' } }
      @{ Table = 'Sample'; Operation = 'Delete'; Key = @{ Group = 'transient'; Id = 2 } }
      @{ Table = 'Sample'; Operation = 'Update'; Key = @{ Group = 'group'; Id = 1 }; Values = @{ Label = 'discarded' } }
      @{ Table = 'Sample'; Operation = 'Update'; Key = @{ Group = 'group'; Id = 1 }; Values = @{ Label = 'shared' } }
    )
    $null = Copy-MsiWithTableChanges $Source -DestinationPath $Output -Change $Changes -WarningAction SilentlyContinue
    (Get-FileHash -LiteralPath $Output).Hash | Should -BeExactly $Hash
    (Read-ManagedRows $Output).Status | Should -BeExactly Complete
  }

  It 'can delete and recreate the same key without renumbering shared strings' {
    $Changes = @(
      @{ Table = 'Sample'; Operation = 'Delete'; Key = @{ Group = 'group'; Id = 1 } }
      @{ Table = 'Sample'; Operation = 'Insert'; Values = @{ Group = 'group'; Id = 1; Small = -7; Label = 'shared'; Required = 'stay' } }
    )
    $null = Copy-MsiWithTableChanges $Source -DestinationPath $Output -Change $Changes -WarningAction SilentlyContinue
    (Get-FileHash -LiteralPath $Output).Hash | Should -BeExactly $Hash
  }

  It 'does not create a stream for a transient row in a declared empty table' {
    $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Source, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::Direct)
    try {
      $Database.Execute('CREATE TABLE `Empty` (`Id` SHORT NOT NULL, `Label` CHAR(64) PRIMARY KEY `Id`)')
      $Database.Commit()
    } finally { $Database.Dispose() }
    $SourceHash = (Get-FileHash -LiteralPath $Source).Hash
    $Changes = @(
      @{Table = 'Empty'; Operation = 'Insert'; Values = @{Id = 1; Label = 'transient' } }
      @{Table = 'Empty'; Operation = 'Delete'; Key = @{Id = 1 } }
    )
    $null = Copy-MsiWithTableChanges $Source -DestinationPath $Output -Change $Changes -WarningAction SilentlyContinue
    (Get-FileHash -LiteralPath $Output).Hash | Should -BeExactly $SourceHash
  }

  It 'retains omitted update values but clears explicitly null cells' {
    $null = Copy-MsiWithTableChanges $Source -DestinationPath $Output -Change @(
      @{ Table = 'Sample'; Operation = 'Update'; Key = @{ Group = 'group'; Id = 1 }; Values = @{ Label = $null } }
    ) -WarningAction SilentlyContinue
    $Row = (Read-ManagedRows $Output).Tables[0]
    $Row.GetValue(0, 'Small') | Should -Be -7
    $Row.GetValue(0, 'Label') | Should -BeNullOrEmpty
    $Row.GetValue(0, 'Required') | Should -BeExactly stay
  }

  It 'rejects <Case> without publishing earlier valid changes' -ForEach @(
    @{ Case = 'duplicate insert'; Last = @{ Table = 'Sample'; Operation = 'Insert'; Values = @{ Group = 'group'; Id = 1; Required = 'stay' } } }
    @{ Case = 'missing row'; Last = @{ Table = 'Sample'; Operation = 'Delete'; Key = @{ Group = 'group'; Id = 9 } } }
    @{ Case = 'key update'; Last = @{ Table = 'Sample'; Operation = 'Update'; Key = @{ Group = 'group'; Id = 1 }; Values = @{ Id = 4 } } }
    @{ Case = 'numeric string'; Last = @{ Table = 'Sample'; Operation = 'Update'; Key = @{ Group = 'group'; Id = 1 }; Values = @{ Small = '4' } } }
    @{ Case = 'required null'; Last = @{ Table = 'Sample'; Operation = 'Update'; Key = @{ Group = 'group'; Id = 1 }; Values = @{ Required = $null } } }
    @{ Case = 'unknown column'; Last = @{ Table = 'Sample'; Operation = 'Update'; Key = @{ Group = 'group'; Id = 1 }; Values = @{ Unknown = 4 } } }
    @{ Case = 'incomplete key'; Last = @{ Table = 'Sample'; Operation = 'Delete'; Key = @{ Group = 'group' } } }
    @{ Case = 'wrong operation case'; Last = @{ Table = 'Sample'; Operation = 'insert'; Values = @{ Group = 'new'; Id = 2; Required = 'stay' } } }
    @{ Case = 'unknown table'; Last = @{ Table = 'Missing'; Operation = 'Delete'; Key = @{ Id = 1 } } }
    @{ Case = 'empty update'; Last = @{ Table = 'Sample'; Operation = 'Update'; Key = @{ Group = 'group'; Id = 1 }; Values = @{} } }
    @{ Case = 'wrong envelope case'; Last = @{ table = 'Sample'; Operation = 'Delete'; Key = @{ Group = 'group'; Id = 1 } } }
    @{ Case = 'numeric table'; Last = @{ Table = 123; Operation = 'Delete'; Key = @{ Id = 1 } } }
    @{ Case = 'nondictionary values'; Last = @{ Table = 'Sample'; Operation = 'Update'; Key = @{ Group = 'group'; Id = 1 }; Values = 'text' } }
    @{ Case = 'insert key'; Last = @{ Table = 'Sample'; Operation = 'Insert'; Key = @{ Group = 'group'; Id = 2 }; Values = @{ Group = 'group'; Id = 2; Required = 'stay' } } }
    @{ Case = 'delete values'; Last = @{ Table = 'Sample'; Operation = 'Delete'; Key = @{ Group = 'group'; Id = 1 }; Values = @{} } }
  ) {
    $Changes = @(@{ Table = 'Other'; Operation = 'Update'; Key = @{ Id = 1 }; Values = @{ Caption = 'earlier' } }, $Last)
    { Copy-MsiWithTableChanges $Source -DestinationPath $Output -Change $Changes -WarningAction SilentlyContinue } | Should -Throw
    $Output | Should -Not -Exist
    @(Get-ChildItem $CasePath -Filter '.dumplings-msi-*.tmp' -Force) | Should -HaveCount 0
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Hash
  }

  It 'preserves nullable primary keys and matches native SQL updates' {
    $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Source, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::Direct)
    try {
      $Database.Execute('CREATE TABLE `Nullable` (`Group` CHAR(12), `Id` LONG NOT NULL, `Small` SHORT, `Label` CHAR(0), `Required` CHAR(4) NOT NULL PRIMARY KEY `Group`, `Id`)')
      $Database.Execute('INSERT INTO `Nullable` (`Id`, `Small`, `Label`, `Required`) VALUES (1, 5, ''old'', ''stay'')')
      $Database.Execute('INSERT INTO `Nullable` (`Id`, `Required`) VALUES (2, ''stay'')')
      $Database.Commit()
    } finally { $Database.Dispose() }
    $SourceHash = (Get-FileHash -LiteralPath $Source).Hash
    $Oracle = Join-Path $CasePath 'nullable-oracle.msi'
    [IO.File]::Copy($Source, $Oracle)
    $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Oracle, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::Direct)
    try {
      $Database.Execute('UPDATE `Nullable` SET `Label` = ''new'' WHERE `Group` IS NULL AND `Id` = 1')
      $Database.Execute('DELETE FROM `Nullable` WHERE `Group` IS NULL AND `Id` = 2')
      $Database.Execute('INSERT INTO `Nullable` (`Id`, `Small`, `Label`, `Required`) VALUES (3, 7, ''added'', ''stay'')')
      $Database.Commit()
    } finally { $Database.Dispose() }
    $Changes = @(
      @{ Table = 'Nullable'; Operation = 'Update'; Key = @{ Group = $null; Id = 1 }; Values = @{ Label = 'new' } }
      @{ Table = 'Nullable'; Operation = 'Delete'; Key = @{ Group = $null; Id = 2 } }
      @{ Table = 'Nullable'; Operation = 'Insert'; Values = @{ Group = $null; Id = 3; Small = 7; Label = 'added'; Required = 'stay' } }
    )
    $null = Copy-MsiWithTableChanges $Source -DestinationPath $Output -Change $Changes -WarningAction SilentlyContinue
    $Sql = 'SELECT `Group`, `Id`, `Small`, `Label`, `Required` FROM `Nullable` ORDER BY `Group`, `Id`'
    (ConvertTo-Json -InputObject @(Read-NativeRows $Output $Sql) -Compress) | Should -BeExactly (ConvertTo-Json -InputObject @(Read-NativeRows $Oracle $Sql) -Compress)
    $MissingKey = Join-Path $CasePath 'missing-key.msi'
    { Copy-MsiWithDeletedRow $Source -DestinationPath $MissingKey -Table Nullable -Key @{ Id = 1 } } | Should -Throw '*explicit primary-key value*'
    $MissingKey | Should -Not -Exist
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $SourceHash
  }

  It 'resolves caller-relative literal paths' {
    Push-Location -LiteralPath $CasePath
    try {
      $Result = Copy-MsiWithTableChanges './source[1].msi' -DestinationPath './output[1].msi' -Change @(
        @{ Table = 'Sample'; Operation = 'Update'; Key = @{ Group = 'group'; Id = 1 }; Values = @{ Small = 42 } }
      ) -WarningAction SilentlyContinue
      $Result.DestinationPath | Should -BeExactly $Output
      (Read-ManagedRows $Output).Tables[0].GetValue(0, 'Small') | Should -Be 42
    } finally { Pop-Location }
  }

  It 'rejects oversized change and table counts before publishing' {
    $Entry = @{ Table = 'Sample'; Operation = 'Delete'; Key = @{ Group = 'group'; Id = 1 } }
    { Copy-MsiWithTableChanges $Source -DestinationPath $Output -Change (@($Entry) * 65537) } | Should -Throw
    $Tables = @(for ($i = 0; $i -lt 513; $i++) { @{ Table = "Table$i"; Operation = 'Delete'; Key = @{ Id = 1 } } })
    { Copy-MsiWithTableChanges $Source -DestinationPath $Output -Change $Tables } | Should -Throw '*changed-table limit*'
    $Output | Should -Not -Exist
    @(Get-ChildItem $CasePath -Filter '.dumplings-msi-*.tmp' -Force) | Should -HaveCount 0
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Hash
  }

  It 'honors WhatIf and refuses an existing destination' {
    $Changes = @(@{ Table = 'Sample'; Operation = 'Delete'; Key = @{ Group = 'group'; Id = 1 } })
    @(Copy-MsiWithTableChanges $Source -DestinationPath $Output -Change $Changes -WhatIf) | Should -HaveCount 0
    $Output | Should -Not -Exist
    [IO.File]::WriteAllText($Output, 'keep')
    { Copy-MsiWithTableChanges $Source -DestinationPath $Output -Change $Changes } | Should -Throw '*already exists*'
    [IO.File]::ReadAllText($Output) | Should -BeExactly keep
  }
}
