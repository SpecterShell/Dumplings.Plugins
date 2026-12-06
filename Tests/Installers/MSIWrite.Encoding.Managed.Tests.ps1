#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0
BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiTransformFixture.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiNativeEvidence.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiCompoundStorageFixture.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiTableDataFixture.ps1')
  $Owner = Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI'
  Import-Module (Join-Path $Owner 'Libraries/Installers/MSIPartial.psm1') -ErrorAction Stop
  $null = New-MsiTableQuery -Table Property
  if (!('Microsoft.Deployment.WindowsInstaller.Database' -as [type])) {
    $null = [Reflection.Assembly]::LoadFrom((Join-Path $Owner 'Assets/Assemblies/Microsoft.Deployment.WindowsInstaller.dll'))
  }
  Initialize-TestCompoundStorage

  function Read-CodePageSummary ($Path) {
    $Info = [Microsoft.Deployment.WindowsInstaller.SummaryInfo]::new($Path, $false)
    try {
      $Values = [ordered]@{CodePage = [BitConverter]::ToUInt16([BitConverter]::GetBytes([short]$Info.CodePage), 0) }
      foreach ($Name in 'Title', 'Subject', 'Author', 'Keywords', 'Comments', 'Template', 'LastSavedBy', 'RevisionNumber', 'PageCount', 'WordCount', 'CreatingApp', 'Security') { $Values[$Name] = $Info.$Name }
      $Values | ConvertTo-Json -Compress
    } finally { $Info.Dispose() }
  }
}

Describe 'MSI extended strings and reference width migration' -Tag Unit, NativeOracle, WindowsOnly -Skip:(-not $IsWindows) {
  BeforeEach {
    $Folder = (New-Item -Path $TestDrive -Name ([guid]::NewGuid().ToString('N')) -ItemType Directory).FullName
    $Source = Join-Path $Folder source.msi
    $Destination = Join-Path $Folder result.msi
    $Native = Join-Path $Folder native.msi
    $PoolName = ConvertTo-TestMsiTableDataStreamName '_StringPool' $true
  }

  It 'atomically widens untouched tables, catalogs and changed tables for <Operation>' -ForEach @(
    @{Operation = 'Cell' }, @{Operation = 'Batch' }, @{Operation = 'Schema' }, @{Operation = 'Transform' }
  ) {
    New-TestTransformDatabase $Source
    $Pool = [Dumplings.Tests.CompoundStorage]::ReadRootBytes($Source, $PoolName)
    [Array]::Resize([ref]$Pool, 65536 * 4)
    [Dumplings.Tests.CompoundStorage]::ReplaceRootBytes($Source, $PoolName, $Pool)
    [IO.File]::Copy($Source, $Native)
    $Before = (Get-FileHash -LiteralPath $Source).Hash
    $Value = 'widened reference'
    $Rows = @(@{Table = 'Property'; Operation = 'Update'; Key = @{Property = 'ProductName' }; Values = @{Value = $Value } })
    switch ($Operation) {
      Cell { $null = Copy-MsiWithStringCellEdit $Source -DestinationPath $Destination -Table Property -Key @{Property = 'ProductName' } -Column Value -Value $Value -WarningAction SilentlyContinue }
      Batch { $null = Copy-MsiWithTableChanges $Source -DestinationPath $Destination -Change $Rows -WarningAction SilentlyContinue }
      Schema { $null = Copy-MsiWithSchemaChanges $Source -DestinationPath $Destination -SchemaChange @{Table = 'Zulu'; Operation = 'Append'; Columns = @(@{Name = 'New'; StorageType = 'String' }) } -Change $Rows -WarningAction SilentlyContinue }
      Transform {
        $Changed = Join-Path $Folder changed.msi
        $Mst = Join-Path $Folder edit.mst
        [IO.File]::Copy($Source, $Changed)
        Edit-TestTransformDatabase $Changed { param($Db) $Db.Execute('UPDATE `Property` SET `Value` = ''widened reference'' WHERE `Property` = ''ProductName''') }
        New-TestStandaloneTransform $Source $Changed $Mst
        $null = Copy-MsiWithTransform $Source -DestinationPath $Destination -TransformPath $Mst -WarningAction SilentlyContinue
      }
    }
    Edit-TestTransformDatabase $Native {
      param($Db)
      $Db.Execute('UPDATE `Property` SET `Value` = ''widened reference'' WHERE `Property` = ''ProductName''')
      if ($Operation -eq 'Schema') { $Db.Execute('ALTER TABLE `Zulu` ADD `New` CHAR(0)') }
    }
    (Read-TestMsiDatabaseEvidence $Destination) | Should -BeExactly (Read-TestMsiDatabaseEvidence $Native)
    $After = [Dumplings.Tests.CompoundStorage]::ReadRootBytes($Destination, $PoolName)
    ([BitConverter]::ToUInt32($After, 0) -band 0x80000000u) | Should -Not -Be 0
    $Stream = [IO.File]::OpenRead($Destination)
    try {
      $Tables = Get-MsiTableData $Stream -Table Property, Zulu, Sample, Binary
      $Tables.Status | Should -BeExactly Complete -Because $Tables.Diagnostic
      $Tables.Tables[1].GetValue(0, 'Caption') | Should -BeExactly old
    } finally { $Stream.Dispose() }
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Before
  }

  It 'matches native extended text insertion and replacement in code page <CodePage>' -ForEach @(
    @{CodePage = 1252; Length = 66000 }, @{CodePage = 932; Length = 33000 }
  ) {
    New-TestTransformDatabase $Source -CodePage $CodePage
    [IO.File]::Copy($Source, $Native)
    $Value = $(if ($CodePage -eq 932) { [string][char]0x65e5 } else { 'e' }) * $Length
    $null = Copy-MsiWithStringCellEdit $Source -DestinationPath $Destination -Table Property -Key @{Property = 'ProductName' } -Column Value -Value $Value -WarningAction SilentlyContinue
    Edit-TestTransformDatabase $Native {
      param($Db)
      $Record = [Microsoft.Deployment.WindowsInstaller.Record]::new(1)
      try { $Record.SetString(1, $Value); $Db.Execute('UPDATE `Property` SET `Value` = ? WHERE `Property` = ''ProductName''', $Record) }
      finally { $Record.Dispose() }
    }
    (Read-TestMsiDatabaseEvidence $Destination) | Should -BeExactly (Read-TestMsiDatabaseEvidence $Native)
    $Second = Join-Path $Folder second.msi
    $null = Copy-MsiWithStringCellEdit $Destination -DestinationPath $Second -Table Property -Key @{Property = 'ProductName' } -Column Value -Value 'short replacement' -WarningAction SilentlyContinue
    Edit-TestTransformDatabase $Native { param($Db) $Db.Execute('UPDATE `Property` SET `Value` = ''short replacement'' WHERE `Property` = ''ProductName''') }
    (Read-TestMsiDatabaseEvidence $Second) | Should -BeExactly (Read-TestMsiDatabaseEvidence $Native)
  }

  It 'matches native code-page conversion from <From> to <To>, summary <Summary>' -ForEach @(
    foreach ($Summary in $false, $true) {
      @{From = 1252; To = 65001; Summary = $Summary; Text = ('caf' + [char]0xe9) }
      @{From = 932; To = 65001; Summary = $Summary; Text = ([string][char]0x65e5 + [char]0x672c) }
      @{From = 65001; To = 932; Summary = $Summary; Text = ([string][char]0x65e5 + [char]0x672c) }
      @{From = 65001; To = 1252; Summary = $Summary; Text = ('caf' + [char]0xe9) }
      @{From = 1252; To = 0; Summary = $Summary; Text = 'ASCII only' }
    }
  ) {
    New-TestTransformDatabase $Source -CodePage $From
    Edit-TestTransformDatabase $Source {
      param($Db)
      $Record = [Microsoft.Deployment.WindowsInstaller.Record]::new(1)
      try { $Record.SetString(1, $Text); $Db.Execute('UPDATE `Property` SET `Value` = ? WHERE `Property` = ''ProductName''', $Record) }
      finally { $Record.Dispose() }
    }
    $Info = [Microsoft.Deployment.WindowsInstaller.SummaryInfo]::new($Source, $true)
    try { $Info.Author = $Text; $Info.Persist() } finally { $Info.Dispose() }
    [IO.File]::Copy($Source, $Native)
    $Before = (Get-FileHash -LiteralPath $Source).Hash
    Edit-TestTransformDatabase $Native { param($Db) $Db.CodePage = $To }
    if ($Summary) {
      $Info = [Microsoft.Deployment.WindowsInstaller.SummaryInfo]::new($Native, $true)
      try {
        $TextValues = [ordered]@{}
        foreach ($Name in 'Title', 'Subject', 'Author', 'Keywords', 'Comments', 'Template', 'LastSavedBy', 'RevisionNumber', 'CreatingApp') { $TextValues[$Name] = $Info.$Name }
        Set-TestSummaryCodePage $Info $To
        foreach ($Name in $TextValues.Keys) { if ($TextValues[$Name]) { $Info.$Name = $TextValues[$Name] } }
        $Info.Persist()
      } finally { $Info.Dispose() }
    }
    $null = Copy-MsiWithCodePage $Source -DestinationPath $Destination -CodePage $To -IncludeSummaryInformation:$Summary -WarningAction SilentlyContinue
    (Read-TestMsiDatabaseEvidence $Destination -OmitSummaryHash:$Summary) | Should -BeExactly (Read-TestMsiDatabaseEvidence $Native -OmitSummaryHash:$Summary)
    (Read-CodePageSummary $Destination) | Should -BeExactly (Read-CodePageSummary $Native)
    $Db = [Microsoft.Deployment.WindowsInstaller.Database]::new($Destination, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
    try { $Db.CodePage | Should -Be $To; $Db.ExecuteStringQuery('SELECT `Value` FROM `Property` WHERE `Property` = ''ProductName''') | Should -BeExactly $Text }
    finally { $Db.Dispose() }
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Before
  }

  It 'preserves the source and publishes nothing on a <Reason> conversion failure' -ForEach @(
    @{Reason = 'lossy text'; Target = 1252; Missing = $false; Security = $false }
    @{Reason = 'neutral text'; Target = 0; Missing = $false; Security = $false }
    @{Reason = 'missing summary'; Target = 65001; Missing = $true; Security = $false }
    @{Reason = 'read-only summary'; Target = 65001; Missing = $false; Security = $true }
  ) {
    New-TestTransformDatabase $Source -CodePage 932
    $Text = [string][char]0x65e5
    Edit-TestTransformDatabase $Source { param($Db) $Db.Execute(('UPDATE `Property` SET `Value` = ''{0}'' WHERE `Property` = ''ProductName''' -f $Text)) }
    if ($Missing) { [Dumplings.Tests.CompoundStorage]::RemoveRoot($Source, ([string][char]5 + 'SummaryInformation')) }
    if ($Security) {
      $Info = [Microsoft.Deployment.WindowsInstaller.SummaryInfo]::new($Source, $true)
      try { $Info.Security = 4; $Info.Persist() } finally { $Info.Dispose() }
    }
    $Before = (Get-FileHash -LiteralPath $Source).Hash
    { Copy-MsiWithCodePage $Source -DestinationPath $Destination -CodePage $Target -IncludeSummaryInformation } | Should -Throw
    $Destination | Should -Not -Exist
    @(Get-ChildItem -LiteralPath $Folder -Filter '.dumplings-msi-*.tmp' -Force) | Should -HaveCount 0
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Before
  }

  It 'keeps same-page conversion byte-identical and honors WhatIf' {
    New-TestTransformDatabase $Source
    @(Copy-MsiWithCodePage $Source -DestinationPath $Destination -CodePage 932 -WhatIf) | Should -HaveCount 0
    $Destination | Should -Not -Exist
    $null = Copy-MsiWithCodePage $Source -DestinationPath $Destination -CodePage 1252 -WarningAction SilentlyContinue
    (Get-FileHash -LiteralPath $Destination).Hash | Should -BeExactly (Get-FileHash -LiteralPath $Source).Hash
  }
}
