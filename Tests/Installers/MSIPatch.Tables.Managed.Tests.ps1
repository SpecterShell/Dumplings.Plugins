#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
  Import-Module (Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI/Libraries/Installers/MSIPartial.psm1')
  if (!('Microsoft.Deployment.WindowsInstaller.Database' -as [type])) {
    $null = [Reflection.Assembly]::LoadFrom((Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI/Assets/Assemblies/Microsoft.Deployment.WindowsInstaller.dll'))
  }

  function Set-TestPatchRoot ([string]$Path, [guid]$Class) {
    $Stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite)
    try {
      $Header = [byte[]]::new(512)
      $Stream.ReadExactly($Header)
      $SectorSize = 1 -shl [BitConverter]::ToUInt16($Header, 30)
      $Stream.Position = ([long][BitConverter]::ToUInt32($Header, 48) + 1) * $SectorSize + 80
      $Stream.Write($Class.ToByteArray())
    } finally { $Stream.Dispose() }
  }

  function Assert-TestNativePatchRows ([string]$Path, $Read) {
    $PatchMode = [Enum]::ToObject([Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode], 32)
    $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Path, $PatchMode)
    try {
      foreach ($Table in $Read.Tables) {
        $View = $Database.OpenView(('SELECT * FROM `{0}`' -f $Table.Name))
        try {
          $View.Execute()
          $Rows = @(while ($Record = $View.Fetch()) {
              try {
                , @(for ($i = 1; $i -le $Record.FieldCount; $i++) {
                    if ($Record.IsNull($i)) { $null }
                    elseif ($Table.Columns[$i - 1].StorageType -in 'Int16', 'Int32') { $Record.GetInteger($i) }
                    else { $Record.GetString($i) }
                  })
              } finally { $Record.Dispose() }
            })
          (ConvertTo-Json -InputObject $Table.Rows -Compress) | Should -BeExactly (ConvertTo-Json -InputObject $Rows -Compress)
        } finally { $View.Dispose() }
      }
    } finally { $Database.Dispose() }
  }
}

Describe 'Managed MSP root table evidence' -Tag WindowsOnly, Unit -Skip:(-not $IsWindows) {
  BeforeAll {
    $Patch = Join-Path $TestDrive 'authored.msp'
    $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Patch, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::CreateDirect)
    try {
      $Database.Execute('CREATE TABLE `MsiPatchMetadata` (`Company` CHAR(72), `Property` CHAR(72) NOT NULL, `Value` CHAR(0) PRIMARY KEY `Company`, `Property`)')
      $Database.Execute('INSERT INTO `MsiPatchMetadata` (`Property`, `Value`) VALUES (''DisplayName'', ''Controlled patch'')')
      $Database.Execute('INSERT INTO `MsiPatchMetadata` (`Company`, `Property`, `Value`) VALUES (''Vendor'', ''Detail'', ''Authored detail'')')
      $Database.Execute('CREATE TABLE `MsiPatchSequence` (`PatchFamily` CHAR(72) NOT NULL, `ProductCode` CHAR(38), `Sequence` CHAR(72) NOT NULL, `Attributes` SHORT PRIMARY KEY `PatchFamily`, `ProductCode`)')
      $Database.Execute('INSERT INTO `MsiPatchSequence` (`PatchFamily`, `Sequence`, `Attributes`) VALUES (''FamilyA'', ''1.2.3.4'', 1)')
      $Database.Execute('INSERT INTO `MsiPatchSequence` (`PatchFamily`, `ProductCode`, `Sequence`) VALUES (''FamilyB'', ''{9AC77279-50AA-4707-829B-81BDCE847294}'', ''2.0.0.0'')')
      $Database.Execute('CREATE TABLE `Empty` (`Id` SHORT NOT NULL PRIMARY KEY `Id`)')
      $Database.Commit()
    } finally { $Database.Dispose() }
    Set-TestPatchRoot $Patch ([guid]'000c1086-0000-0000-c000-000000000046')
    $Hash = (Get-FileHash -LiteralPath $Patch).Hash
  }

  It 'matches native patch-file queries including nullable key fields' {
    $Stream = [IO.File]::OpenRead($Patch)
    try {
      $Stream.Position = 23
      $Read = Get-MsiPatchTableData $Stream -Table MsiPatchMetadata, MsiPatchSequence, Empty
      $Read.Status | Should -BeExactly Complete -Because $Read.Diagnostic
      $Read.EvidenceScope | Should -BeExactly PatchTables
      $Read.PatchApplied | Should -BeFalse
      $Read.TransformsApplied | Should -BeFalse
      $Stream.Position | Should -Be 23
      $Read.Tables[2].Rows.Count | Should -Be 0
      $Read.Tables[1].GetValue(0, 'ProductCode') | Should -BeNullOrEmpty
      $Read.Tables[1].GetValue(0, 'Attributes') | Should -Be 1
      $Read.Tables[1].GetValue(1, 'Attributes') | Should -BeNullOrEmpty
      Assert-TestNativePatchRows $Patch $Read
    } finally { $Stream.Dispose() }
    (Get-FileHash -LiteralPath $Patch).Hash | Should -BeExactly $Hash
  }

  It 'reads a bounded member without consuming its prefix or suffix' {
    $Bytes = [IO.File]::ReadAllBytes($Patch)
    $Wrapped = [byte[]]::new($Bytes.Length + 513)
    [Buffer]::BlockCopy($Bytes, 0, $Wrapped, 257, $Bytes.Length)
    $Stream = [IO.MemoryStream]::new($Wrapped, $false)
    try {
      $Stream.Position = 19
      $Read = Get-MsiPatchTableData $Stream -Table MsiPatchSequence -Offset 257 -Length $Bytes.Length
      $Read.Status | Should -BeExactly Complete -Because $Read.Diagnostic
      $Read.Tables[0].Rows.Count | Should -Be 2
      $Stream.Position | Should -Be 19
    } finally { $Stream.Dispose() }
  }

  It 'returns no rows when any requested table is missing or the budget fails' -ForEach @(
    @{ Names = @('MsiPatchMetadata', 'Missing'); Budget = 1MB; Reason = 'MissingTable' }
    @{ Names = @('MsiPatchMetadata'); Budget = 511; Reason = 'LimitExceeded' }
  ) {
    $Stream = [IO.File]::OpenRead($Patch)
    try {
      $Stream.Position = 7
      $Read = Get-MsiPatchTableData $Stream -Table $Names -MaximumReadBytes $Budget
      $Read.Status | Should -BeExactly Incomplete
      $Read.Reason | Should -BeExactly $Reason
      $Read.Tables | Should -BeNullOrEmpty
      $Read.PatchApplied | Should -BeFalse
      $Stream.Position | Should -Be 7
    } finally { $Stream.Dispose() }
  }

  It 'rejects a <Class> root rather than returning it as patch tables' -ForEach @(
    @{ Class = 'base'; Clsid = '000c1084-0000-0000-c000-000000000046' }
    @{ Class = 'transform'; Clsid = '000c1082-0000-0000-c000-000000000046' }
  ) {
    $Other = Join-Path $TestDrive "$Class.msi"
    [IO.File]::Copy($Patch, $Other)
    Set-TestPatchRoot $Other ([guid]$Clsid)
    $Stream = [IO.File]::OpenRead($Other)
    try {
      $Read = Get-MsiPatchTableData $Stream -Table MsiPatchMetadata
      $Read.Status | Should -BeExactly Incomplete
      $Read.Reason | Should -BeExactly NotMsp
      $Read.Tables | Should -BeNullOrEmpty
    } finally { $Stream.Dispose() }
  }

  It 'keeps the base table API closed to patch databases' {
    $Stream = [IO.File]::OpenRead($Patch)
    try {
      $Read = Get-MsiTableData $Stream -Table MsiPatchMetadata
      $Read.Status | Should -BeExactly Incomplete
      $Read.Reason | Should -BeExactly NotMsi
    } finally { $Stream.Dispose() }
  }

  It 'matches the pinned Macrobond patch without reading its payloads' -Tag RealFixture {
    $Path = Resolve-DumplingsTestFixturePath (Resolve-DumplingsTestFixtureCatalogPath 'Patch-1.33.107.0-release.x64.msp')
    if (!(Test-Path -LiteralPath $Path -PathType Leaf)) { Set-ItResult -Skipped -Because 'Missing pinned Macrobond MSP fixture'; return }
    (Get-DumplingsTestFixtureHash -Path $Path) | Should -BeExactly '09D196DE9C663EB72080D4A8AD266065CEF84729C2F9937A059B680CF5345DEE'
    $Stream = [IO.File]::OpenRead($Path)
    try {
      $Read = Get-MsiPatchTableData $Stream -Table MsiPatchMetadata, MsiPatchSequence -MaximumReadBytes 1MB
      $Read.Status | Should -BeExactly Complete -Because $Read.Diagnostic
      $Read.Tables[0].Rows.Count | Should -Be 7
      $Read.Tables[1].Rows.Count | Should -Be 1
      $Read.BytesRead | Should -BeLessThan 1MB
      $Read.PatchApplied | Should -BeFalse
      Assert-TestNativePatchRows $Path $Read
    } finally { $Stream.Dispose() }
  }
}
