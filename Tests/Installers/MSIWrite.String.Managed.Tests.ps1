BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiTableDataFixture.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiWideStringFixture.ps1')
  Import-Module (Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI/Libraries/Installers/MSIPartial.psm1') -ErrorAction Stop

  function New-TestWritableStringDatabase ([int]$Width, [int]$RefCount = 2, [uint32]$CodePage = 1252) {
    $Names = @('Sample', 'Other')
    $Columns = @(
      @('Sample', 1, 'Id', 0x2502), @('Sample', 2, 'Label', 0x1D00), @('Sample', 3, 'Required', 0x0D04)
      @('Other', 1, 'Id', 0x2502), @('Other', 2, 'Caption', 0x1D00)
    )
    $Strings = $Names + @('Id', 'Label', 'Required', 'Caption', 'shared', 'solo', 'stay', 'x')
    $Catalog = New-TestMsiTableDataCatalog -Names $Names -ColumnRows $Columns -Strings $Strings -Width $Width
    $Ids = $Catalog.Ids
    Set-TestMsiTableDataUInt $Catalog.Pool 0 ($Width -eq 3 ? (2147483648L + $CodePage) : $CodePage) 4
    Set-TestMsiTableDataUInt $Catalog.Pool (4 * $Ids['shared'] + 2) $RefCount 2
    Set-TestMsiTableDataUInt $Catalog.Pool (4 * $Ids['stay'] + 2) 3 2
    # Keep a hole at ID 10 to check that a new string does not renumber or reuse an old slot.
    [Array]::Clear($Catalog.Pool, 4 * $Ids['x'], 4)
    $Catalog.StringData = [byte[]]$Catalog.StringData[0..($Catalog.StringData.Length - 2)]
    $Sample = [byte[]]::new(3 * (2 + 2 * $Width))
    foreach ($Row in 0..2) {
      Set-TestMsiTableDataUInt $Sample (2 * $Row) (0x8001 + $Row) 2
      Set-TestMsiTableDataUInt $Sample (6 + $Width * $Row) @($Ids['shared'], $Ids['solo'], 0)[$Row] $Width
      Set-TestMsiTableDataUInt $Sample (6 + $Width * ($Row + 3)) $Ids['stay'] $Width
    }
    $Other = [byte[]]::new(2 + $Width)
    Set-TestMsiTableDataUInt $Other 0 0x8001 2
    Set-TestMsiTableDataUInt $Other 2 $Ids['shared'] $Width
    New-TestMsiTableDataCompoundMember -Entries @(
      @{ Name = 'Root Entry'; Start = 5; Size = 1024 }
      @{ Name = '_StringPool'; Start = 0; Data = $Catalog.Pool }
      @{ Name = '_StringData'; Start = 1; Data = $Catalog.StringData }
      @{ Name = '_Tables'; Start = 3; Data = $Catalog.Tables }
      @{ Name = '_Columns'; Start = 4; Data = $Catalog.Columns }
      @{ Name = 'Sample'; Start = 5; Data = $Sample }
      @{ Name = 'Other'; Start = 6; Data = $Other }
    )
  }

  function Read-TestWritableStringDatabase ([string]$Path) {
    $Stream = [IO.File]::OpenRead($Path)
    try { Get-MsiTableData -Stream $Stream -Table Sample, Other }
    finally { $Stream.Dispose() }
  }
}

Describe 'Copy-MsiWithStringCellEdit' {
  BeforeEach {
    $CasePath = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $CasePath -ItemType Directory
    $Path = Join-Path $CasePath 'source[1].msi'
    $Output = Join-Path $CasePath 'result[1].msi'
    [IO.File]::WriteAllBytes($Path, (New-TestWritableStringDatabase -Width 2).Bytes)
    $Edit = @{ Path = $Path; DestinationPath = $Output; Table = 'Sample'; Key = @{ Id = 2 }; Column = 'Label' }
  }

  It 'supports WhatIf without opening the source or writing output' {
    $Edit.Path = Join-Path $CasePath 'missing[1].msi'
    @(Copy-MsiWithStringCellEdit @Edit -Value 'replacement' -WhatIf).Count | Should -Be 0
    Test-Path -LiteralPath $Output | Should -BeFalse
    @(Get-ChildItem -LiteralPath $CasePath -Force -Filter '.dumplings-msi-*.tmp').Count | Should -Be 0
  }

  It 'resolves caller-relative literal names and reports the signature warning without changing the source' {
    $Before = (Get-FileHash -LiteralPath $Path).Hash
    $Edit.Path = './source[1].msi'
    $Edit.DestinationPath = './result[1].msi'
    Push-Location -LiteralPath $CasePath
    try {
      $Result = Copy-MsiWithStringCellEdit @Edit -Value 'replacement' -WarningAction SilentlyContinue -WarningVariable Notice
    } finally { Pop-Location }
    $Result.DestinationPath | Should -BeExactly $Output
    "$Notice" | Should -BeExactly $Result.SignatureNotice
    $Result.SignatureNotice | Should -Match 'Treat the output MSI as unsigned'
    $Read = Read-TestWritableStringDatabase $Output
    $Read.Status | Should -BeExactly 'Complete' -Because $Read.Diagnostic
    $Read.Tables[0].GetValue(1, 'Label') | Should -BeExactly 'replacement'
    (Get-FileHash -LiteralPath $Path).Hash | Should -BeExactly $Before
  }

  It 'passes explicit null through to a nullable cell' {
    $null = Copy-MsiWithStringCellEdit @Edit -Value $null -WarningAction SilentlyContinue
    $Read = Read-TestWritableStringDatabase $Output
    $Read.Status | Should -BeExactly 'Complete' -Because $Read.Diagnostic
    [object]::ReferenceEquals($Read.Tables[0].GetValue(1, 'Label'), $null) | Should -BeTrue
  }

  It 'rejects a number without coercion or a partial output' {
    $Before = (Get-FileHash -LiteralPath $Path).Hash
    { Copy-MsiWithStringCellEdit @Edit -Value 123 } | Should -Throw -ExpectedMessage '*Use nonempty text*'
    Test-Path -LiteralPath $Output | Should -BeFalse
    @(Get-ChildItem -LiteralPath $CasePath -Force -Filter '.dumplings-msi-*.tmp').Count | Should -Be 0
    (Get-FileHash -LiteralPath $Path).Hash | Should -BeExactly $Before
  }
}

Describe 'Portable MSI string-cell writes' {
  BeforeAll {
    & (Get-Module MSIPartial) { Initialize-MsiManagedReader }
  }

  BeforeEach {
    $Source = Join-Path $TestDrive 'input.msi'
    $Destination = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).msi"
  }

  It 'edits <Case> with <Width>-byte IDs and preserves other table cells' -ForEach @(
    @{ Case = 'shared to a new string'; Id = 1; Width = 2; Value = 'new'; Refs = @(1, 1, 1) }
    @{ Case = 'last use to an existing string'; Id = 2; Width = 3; Value = 'shared'; Refs = @(3, 0, 0) }
    @{ Case = 'last use to null'; Id = 2; Width = 2; Value = $null; Refs = @(2, 0, 0) }
    @{ Case = 'null to an existing string'; Id = 3; Width = 2; Value = 'shared'; Refs = @(3, 1, 0) }
    @{ Case = 'null to a long string that crosses into the FAT'; Id = 3; Width = 3; Length = 4097; Refs = @(2, 1, 1) }
    @{ Case = 'null to a string requiring a new FAT sector'; Id = 3; Width = 3; Length = 65535; Refs = @(2, 1, 1) }
  ) {
    if ($Length) { $Value = 'q' * $Length }
    $Fixture = New-TestWritableStringDatabase -Width $Width
    [IO.File]::WriteAllBytes($Source, $Fixture.Bytes)
    $Hash = (Get-FileHash -LiteralPath $Source).Hash
    $Result = [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::SetStringCell($Source, $Destination, 'Sample', @{ Id = $Id }, 'Label', $Value)
    $Result.SignatureNotice | Should -Match 'Treat the output MSI as unsigned'
    $Read = Read-TestWritableStringDatabase $Destination
    $Read.Status | Should -BeExactly 'Complete' -Because $Read.Diagnostic
    $Expected = [object[]]@('shared', 'solo', $null)
    $Expected[$Id - 1] = $Value
    foreach ($Row in 0..2) {
      $Actual = $Read.Tables[0].GetValue($Row, 'Label')
      [object]::Equals($Actual, $Expected[$Row]) | Should -BeTrue
      $Read.Tables[0].GetValue($Row, 'Required') | Should -BeExactly 'stay'
    }
    $Read.Tables[1].GetValue(0, 'Caption') | Should -BeExactly 'shared'
    # Raw pool bytes in the retained first mini-sector. IDs 7 and 8 are 'shared' and 'solo'.
    $Bytes = [IO.File]::ReadAllBytes($Destination)
    $Pool = 3072
    [BitConverter]::ToUInt16($Bytes, $Pool + 7 * 4 + 2) | Should -Be $Refs[0]
    [BitConverter]::ToUInt32($Bytes, $Pool + 8 * 4) | Should -Be ($Refs[1] ? 0x00010004 : 0)
    [BitConverter]::ToUInt32($Bytes, $Pool + 10 * 4) | Should -Be 0
    [BitConverter]::ToUInt32($Bytes, $Fixture.SizeOffsets['_StringPool']) | Should -Be (44 + 4 * $Refs[2])
    if ($Refs[2]) {
      [BitConverter]::ToUInt16($Bytes, $Pool + 11 * 4 + 2) | Should -Be 1
    }
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Hash
  }

  It 'leaves the copy byte-identical for a same-value edit' {
    [IO.File]::WriteAllBytes($Source, (New-TestWritableStringDatabase -Width 2).Bytes)
    $Result = [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::SetStringCell($Source, $Destination, 'Sample', @{ Id = 1 }, 'Label', 'shared')
    $Result.BytesWritten | Should -Be 0
    (Get-FileHash -LiteralPath $Destination).Hash | Should -BeExactly (Get-FileHash -LiteralPath $Source).Hash
  }

  It 'rejects <Case> and leaves the source and destination untouched' -ForEach @(
    @{ Case = 'a key column'; Column = 'Id'; Value = 'new'; Id = 1; Why = '*Only non-key String*' }
    @{ Case = 'a null in a required column'; Column = 'Required'; Id = 1; Value = $null; Why = '*nullable*' }
    @{ Case = 'a value longer than CHAR(4)'; Column = 'Required'; Id = 1; Value = 'extra'; Why = '*column length*' }
    @{ Case = 'embedded NUL'; Column = 'Label'; Id = 1; WithNul = $true; Why = '*without NUL*' }
    @{ Case = 'the empty string'; Column = 'Label'; Id = 1; Value = ''; Why = '*nonempty text*' }
    @{ Case = 'numeric coercion'; Column = 'Label'; Id = 1; Value = 123; Why = '*nonempty text*' }
    @{ Case = 'unencodable CP1252 characters'; Column = 'Label'; Id = 1; Value = [string][char]0x65E5; Why = '*cannot be encoded*' }
    @{ Case = 'non-ASCII for neutral code page'; Column = 'Label'; Id = 1; Value = [string][char]233; CodePage = 0; Why = '*cannot be encoded*' }
    @{ Case = 'understated reference count'; Column = 'Label'; Id = 1; Value = 'new'; RefCount = 1; Why = '*understates its use*' }
    @{ Case = 'an encoded string longer than 2 MiB'; Column = 'Label'; Id = 3; Length = 1048577; CodePage = 932; Why = '*encoded value exceeds*' }
  ) {
    if ($WithNul) { $Value = "bad`0value" }
    if ($Length) { $Value = ($CodePage -eq 932 ? [string][char]0x65E5 : 'r') * $Length }
    $Fixture = New-TestWritableStringDatabase -Width 2 -RefCount ($RefCount ?? 2) -CodePage ($CodePage ?? 1252)
    [IO.File]::WriteAllBytes($Source, $Fixture.Bytes)
    $Hash = (Get-FileHash -LiteralPath $Source).Hash
    { [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::SetStringCell($Source, $Destination, 'Sample', @{ Id = $Id }, $Column, $Value) } |
      Should -Throw -ExpectedMessage $Why
    $Destination | Should -Not -Exist
    @(Get-ChildItem -LiteralPath $TestDrive -Force -Filter '.dumplings-msi-*.tmp').Count | Should -Be 0
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Hash
  }

  It 'recomputes exact references via full census for <Case>' -ForEach @(
    @{ Case = 'a zero incoming count'; Id = 2; Value = 'shared'; RefCount = 0; ExpectedSharedRefs = 3; ExpectedSoloRefs = 0 }
    @{ Case = 'a saturated outgoing count'; Id = 1; Value = 'new'; RefCount = 65535; ExpectedSharedRefs = 1; ExpectedSoloRefs = 1 }
    @{ Case = 'a saturated incoming count'; Id = 2; Value = 'shared'; RefCount = 65535; ExpectedSharedRefs = 3; ExpectedSoloRefs = 0 }
  ) {
    $Fixture = New-TestWritableStringDatabase -Width 2 -RefCount $RefCount
    [IO.File]::WriteAllBytes($Source, $Fixture.Bytes)
    $Hash = (Get-FileHash -LiteralPath $Source).Hash
    $null = [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::SetStringCell($Source, $Destination, 'Sample', @{ Id = $Id }, 'Label', $Value)
    $Read = Read-TestWritableStringDatabase $Destination
    $Read.Status | Should -BeExactly 'Complete' -Because $Read.Diagnostic
    $Read.Tables[0].GetValue($Id - 1, 'Label') | Should -BeExactly $Value
    $Read.Tables[1].GetValue(0, 'Caption') | Should -BeExactly 'shared'
    $Bytes = [IO.File]::ReadAllBytes($Destination)
    $Pool = 3072
    [BitConverter]::ToUInt16($Bytes, $Pool + 7 * 4 + 2) | Should -Be $ExpectedSharedRefs
    [BitConverter]::ToUInt16($Bytes, $Pool + 8 * 4 + 2) | Should -Be $ExpectedSoloRefs
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Hash
  }
}

Describe 'MSI string writes match the Windows Installer SQL oracle' -Skip:(-not $IsWindows) {
  BeforeAll {
    & (Get-Module MSIPartial) { Initialize-MsiManagedReader }
    if (!('Microsoft.Deployment.WindowsInstaller.Database' -as [type])) {
      $Assembly = Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI/Assets/Assemblies/Microsoft.Deployment.WindowsInstaller.dll'
      $null = [Reflection.Assembly]::LoadFrom($Assembly)
    }

    function Get-TestNativeStringWriteRows ([string]$Path) {
      $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Path, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
      try {
        foreach ($Sql in 'SELECT `Id`, `Label`, `Required` FROM `Sample` ORDER BY `Id`', 'SELECT `Id`, `Caption` FROM `Other`') {
          $View = $Database.OpenView($Sql)
          try {
            $View.Execute()
            while ($Record = $View.Fetch()) {
              try {
                , @(for ($Field = 1; $Field -le $Record.FieldCount; $Field++) {
                    if ($Field -eq 1) { $Record.GetInteger($Field) }
                    elseif ($Record.IsNull($Field)) { $null }
                    else { $Record.GetString($Field) }
                  })
              } finally { $Record.Dispose() }
            }
          } finally { $View.Dispose() }
        }
      } finally { $Database.Dispose() }
    }
  }

  It 'matches a native update for <Case>' -ForEach @(
    @{ Case = 'new CP1252 text after a shared string'; Id = 1; CodePage = 1252; Value = ('Caf' + [char]233) }
    @{ Case = 'existing text after a unique string'; Id = 2; CodePage = 1252; Value = 'shared' }
    @{ Case = 'null after a unique string'; Id = 2; CodePage = 1252; Value = $null }
    @{ Case = 'new CP932 text in a null cell'; Id = 3; CodePage = 932; Value = ([string][char]0x65E5 + [char]0x672C) }
  ) {
    $Prefix = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $Source = "$Prefix-source.msi"
    $Output = "$Prefix-output.msi"
    $Oracle = "$Prefix-oracle.msi"
    $CodePageFile = "$Prefix-codepage.idt"
    [IO.File]::WriteAllText($CodePageFile, "`r`n`r`n$CodePage`t_ForceCodepage`r`n", [Text.Encoding]::ASCII)
    $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Source, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::CreateDirect)
    try {
      $Database.Import($CodePageFile)
      $Database.Execute('CREATE TABLE `Sample` (`Id` SHORT NOT NULL, `Label` CHAR(0), `Required` CHAR(4) NOT NULL PRIMARY KEY `Id`)')
      $Database.Execute('CREATE TABLE `Other` (`Id` SHORT NOT NULL, `Caption` CHAR(0) PRIMARY KEY `Id`)')
      $Database.Execute('INSERT INTO `Sample` (`Id`, `Label`, `Required`) VALUES (1, ''shared'', ''stay'')')
      $Database.Execute('INSERT INTO `Sample` (`Id`, `Label`, `Required`) VALUES (2, ''solo'', ''stay'')')
      $Database.Execute('INSERT INTO `Sample` (`Id`, `Required`) VALUES (3, ''stay'')')
      $Database.Execute('INSERT INTO `Other` (`Id`, `Caption`) VALUES (1, ''shared'')')
      $Database.Commit()
    } finally { $Database.Dispose() }
    [IO.File]::Copy($Source, $Oracle)
    $Hash = (Get-FileHash -LiteralPath $Source).Hash
    $null = [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::SetStringCell($Source, $Output, 'Sample', @{ Id = $Id }, 'Label', $Value)
    $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Oracle, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::Direct)
    try {
      $Parameter = [Microsoft.Deployment.WindowsInstaller.Record]::new(2)
      try {
        if ($null -ne $Value) { $Parameter.SetString(1, $Value) }
        $Parameter.SetInteger(2, $Id)
        $Database.Execute('UPDATE `Sample` SET `Label` = ? WHERE `Id` = ?', $Parameter)
      } finally { $Parameter.Dispose() }
      $Database.Commit()
    } finally { $Database.Dispose() }
    $Expected = @(Get-TestNativeStringWriteRows $Oracle)
    $Expected[($Id - 1)][1] | Should -BeExactly $Value
    (ConvertTo-Json -InputObject @(Get-TestNativeStringWriteRows $Output) -Compress) |
      Should -BeExactly (ConvertTo-Json -InputObject $Expected -Compress)
    $Actual = Read-TestWritableStringDatabase $Output
    $Actual.Status | Should -BeExactly 'Complete' -Because $Actual.Diagnostic
    [object]::Equals($Actual.Tables[0].GetValue($Id - 1, 'Label'), $Value) | Should -BeTrue
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Hash
  }

  It 'writes a genuinely high 24-bit ID into a native-created database without widening other vectors' {
    $Source = Join-Path $TestDrive 'wide-source.msi'
    $Output = Join-Path $TestDrive 'wide-output.msi'
    $null = New-TestMsiWideStringDatabase -Path $Source
    $Hash = (Get-FileHash -LiteralPath $Source).Hash
    $Before = Get-TestMsiWideStringReferences $Source
    $null = [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::SetStringCell(
      $Source, $Output, 'ZStringProbe', @{ Id = 1 }, 'Label', 'Writer high ID')
    $After = Get-TestMsiWideStringReferences $Output
    $After.ProbeLabels[0].Id | Should -Be ($Before.PoolSlots + 1)
    $After.ProbeLabels[0].Id | Should -BeGreaterThan 65535
    $After.ProbeLabels[1].Id | Should -Be 0
    $After.ProbeLabels[2].Id | Should -Be $Before.ProbeLabels[2].Id
    (ConvertTo-Json -InputObject $After.Properties -Compress) | Should -BeExactly (ConvertTo-Json -InputObject $Before.Properties -Compress)

    $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Output, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
    try {
      $Database.ExecuteStringQuery('SELECT `Label` FROM `ZStringProbe` WHERE `Id` = 1', [object[]]@()) |
        Should -BeExactly 'Writer high ID'
    } finally { $Database.Dispose() }
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Hash
  }

  It 'edits ProductName in the pinned v4 package without changing source or installer identity' {
    $Source = Resolve-DumplingsTestFixturePath (Resolve-DumplingsTestFixtureCatalogPath 'ScreenToGif-2.43.2-x64.msi')
    if (!(Test-Path -LiteralPath $Source -PathType Leaf)) { Set-ItResult -Skipped -Because "Missing offline fixture: $Source"; return }
    $Hash = '37AA0A58DAEAFBB068ED5039D93892399A25568610B63B7D1E6C3F007D10B8CC'
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Hash
    $Output = Join-Path $TestDrive 'v4-updated.msi'
    $null = [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::SetStringCell(
      $Source, $Output, 'Property', @{ Property = 'ProductName' }, 'Value', 'ScreenToGif static test')
    $Before = [Microsoft.Deployment.WindowsInstaller.Database]::new($Source, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
    try {
      $After = [Microsoft.Deployment.WindowsInstaller.Database]::new($Output, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
      try {
        $NameQuery = 'SELECT `Value` FROM `Property` WHERE `Property` = ''ProductName'''
        $After.ExecuteStringQuery($NameQuery, [object[]]@()) | Should -BeExactly 'ScreenToGif static test'
        $IdentityQuery = 'SELECT `Value` FROM `Property` WHERE `Property` = ''ProductCode'' OR `Property` = ''ProductVersion'' ORDER BY `Property`'
        @($After.ExecuteStringQuery($IdentityQuery, [object[]]@())) |
          Should -BeExactly @($Before.ExecuteStringQuery($IdentityQuery, [object[]]@()))
      } finally { $After.Dispose() }
    } finally { $Before.Dispose() }
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Hash
  }
}
