#Requires -Version 7.4
# SPDX-License-Identifier: MIT

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
  $MsiRoot = Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI'
  Import-Module (Join-Path $MsiRoot 'Libraries/Installers/MSIPartial.psm1') -ErrorAction Stop

  if (!('Dumplings.Tests.MsiCatalogReadGuard' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.IO;

namespace Dumplings.Tests
{
    public sealed class MsiCatalogReadGuard : MemoryStream
    {
        private readonly long start, limit;
        public long BytesRead { get; private set; }

        public MsiCatalogReadGuard(byte[] bytes, long start, long limit) : base(bytes, false)
        {
            this.start = start;
            this.limit = limit;
        }

        public override int Read(Span<byte> destination)
        {
            if (Position < start || destination.Length > limit - Position)
                throw new InvalidOperationException("The catalog read outside the member metadata sectors.");
            int read = base.Read(destination.Slice(0, Math.Min(destination.Length, 31)));
            BytesRead += read;
            return read;
        }
    }
}
'@
  }

  function Set-CatalogU32([byte[]]$Bytes, [int]$Offset, [uint32]$Value) {
    [BitConverter]::GetBytes($Value).CopyTo($Bytes, $Offset)
  }

  function Set-CatalogU16([byte[]]$Bytes, [int]$Offset, [uint16]$Value) {
    [BitConverter]::GetBytes($Value).CopyTo($Bytes, $Offset)
  }

  function New-TestMsiCatalog([ValidateSet(2, 3)][int]$Width = 2) {
    $Bytes = [byte[]]::new(7168)
    [Convert]::FromHexString('D0CF11E0A1B11AE1').CopyTo($Bytes, 0)
    [Convert]::FromHexString('3E000300FEFF09000600').CopyTo($Bytes, 24)
    foreach ($entry in @{ 44 = 1; 48 = 1; 56 = 4096; 60 = 3; 64 = 1; 68 = 4294967294 }.GetEnumerator()) {
      Set-CatalogU32 $Bytes $entry.Key $entry.Value
    }
    [Array]::Fill($Bytes, [byte]255, 80, 432)
    Set-CatalogU32 $Bytes 76 0 # FAT sector zero in the header DIFAT.
    [Array]::Fill($Bytes, [byte]255, 512, 512)
    $fat = @(4294967293, 2, 4294967294, 4294967294, 4294967294, 6, 7, 8, 9, 10, 11, 12, 4294967294)
    for ($i = 0; $i -lt $fat.Count; $i++) { Set-CatalogU32 $Bytes (512 + $i * 4) $fat[$i] }
    [Array]::Fill($Bytes, [byte]255, 2048, 512)
    for ($i = 0; $i -lt 4; $i++) { Set-CatalogU32 $Bytes (2048 + $i * 4) 4294967294 }

    $Values = @('CustomAlpha', 'Id', ('Caf' + [char]233), 'CustomBeta', 'Data', 'Sequence')
    $DataLength = 0
    Set-CatalogU32 $Bytes 2560 (1252 + ($Width -eq 3 ? 2147483648L : 0L))
    for ($i = 0; $i -lt $Values.Count; $i++) {
      $Value = [Text.Encoding]::Latin1.GetBytes($Values[$i])
      Set-CatalogU16 $Bytes (2564 + $i * 4) $Value.Length
      Set-CatalogU16 $Bytes (2566 + $i * 4) 1
      $Value.CopyTo($Bytes, 2624 + $DataLength)
      $DataLength += $Value.Length
    }
    $Bytes[2688] = 4
    $Bytes[2688 + $Width] = 1

    # Interleave the two tables physically and put Alpha's second column first.
    $Columns = @(
      @{ Table = 1; Ordinal = 2; Name = 3; Type = 0x1F28 }
      @{ Table = 4; Ordinal = 1; Name = 5; Type = 0x1900 }
      @{ Table = 1; Ordinal = 1; Name = 2; Type = 0x2502 }
      @{ Table = 4; Ordinal = 2; Name = 6; Type = 0x0104 }
    )
    $Rows = $Columns.Count
    for ($i = 0; $i -lt $Rows; $i++) {
      $Column = $Columns[$i]
      $Bytes[2752 + $i * $Width] = $Column.Table
      Set-CatalogU16 $Bytes (2752 + $Rows * $Width + $i * 2) (0x8000 + $Column.Ordinal)
      $Bytes[2752 + $Rows * ($Width + 2) + $i * $Width] = $Column.Name
      Set-CatalogU16 $Bytes (2752 + $Rows * (2 * $Width + 2) + $i * 2) (0x8000 + $Column.Type)
    }

    $Entries = @(
      @{ Name = 'Root Entry'; Kind = 5; Start = 4; Size = 512 }
      @{ Name = '_StringPool'; Kind = 2; Start = 0; Size = 4 * (1 + $Values.Count) }
      @{ Name = '_StringData'; Kind = 2; Start = 1; Size = $DataLength }
      @{ Name = '_Tables'; Kind = 2; Start = 2; Size = 2 * $Width }
      @{ Name = '_Columns'; Kind = 2; Start = 3; Size = $Rows * (2 * $Width + 4) }
      @{ Name = 'Property'; Kind = 2; Start = 5; Size = 4096 }
    )
    $alphabet = '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz._'
    for ($i = 0; $i -lt $Entries.Count; $i++) {
      $entry = $Entries[$i]
      $name = $entry.Name
      if ($i -ne 0) {
        $encoded = [Text.StringBuilder]::new().Append([char]0x4840)
        for ($j = 0; $j -lt $name.Length; $j += 2) {
          $one = $alphabet.IndexOf($name[$j])
          $code = $j + 1 -eq $name.Length ? (0x4800 + $one) : (0x3800 + $one + 64 * $alphabet.IndexOf($name[$j + 1]))
          $null = $encoded.Append([char]$code)
        }
        $name = $encoded.ToString()
      }
      $at = 1024 + $i * 128
      [Text.Encoding]::Unicode.GetBytes($name).CopyTo($Bytes, $at)
      Set-CatalogU16 $Bytes ($at + 64) (2 * ($name.Length + 1))
      $Bytes[$at + 66] = $entry.Kind
      Set-CatalogU32 $Bytes ($at + 68) 4294967295
      Set-CatalogU32 $Bytes ($at + 72) ($i -in 0, 5 ? 4294967295 : ($i + 1))
      Set-CatalogU32 $Bytes ($at + 76) ($i -eq 0 ? 1 : 4294967295)
      Set-CatalogU32 $Bytes ($at + 116) $entry.Start
      Set-CatalogU32 $Bytes ($at + 120) $entry.Size
    }
    ([guid]'000c1084-0000-0000-c000-000000000046').ToByteArray().CopyTo($Bytes, 1104)
    return , $Bytes
  }

  function Get-NativeMsiCatalog ([string]$Path) {
    if (!('Microsoft.Deployment.WindowsInstaller.Database' -as [type])) {
      $null = [Reflection.Assembly]::LoadFrom((Join-Path $MsiRoot 'Assets/Assemblies/Microsoft.Deployment.WindowsInstaller.dll'))
    }
    $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Path, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
    try {
      $Names = @($Database.ExecuteQuery('SELECT `Name` FROM `_Tables`'))
      $View = $Database.OpenView('SELECT `Table`, `Number`, `Name`, `Type` FROM `_Columns`')
      try {
        $View.Execute()
        $Columns = @(while ($record = $View.Fetch()) {
            try { '{0}|{1}|{2}|{3}' -f $record.GetString(1), $record.GetInteger(2), $record.GetString(3), $record.GetInteger(4) }
            finally { $record.Dispose() }
          })
      } finally { $View.Dispose() }
      [pscustomobject]@{ Tables = $Names; Columns = $Columns }
    } finally { $Database.Dispose() }
  }
}

Describe 'Opt-in managed MSI table catalog' {
  It 'reads persistent names and raw types with <Width>-byte references without reading the unrelated table' -ForEach @(
    @{ Width = 2 }, @{ Width = 3 }
  ) {
    $Member = New-TestMsiCatalog -Width $Width
    $Wrapped = [byte[]]::new($Member.Length + 53)
    $Member.CopyTo($Wrapped, 29)
    $Stream = [Dumplings.Tests.MsiCatalogReadGuard]::new($Wrapped, 29, 29 + 3072)
    try {
      $Stream.Position = 7
      $Result = Get-MsiTableCatalog -Stream $Stream -Offset 29 -Length $Member.Length
      $Result.Status | Should -BeExactly 'Complete' -Because $Result.Diagnostic
      $Result.Tables.Name | Should -BeExactly @('CustomBeta', 'CustomAlpha')
      $Result.Tables[0].Columns.StorageType | Should -BeExactly @('Binary', 'Int32')
      $Result.Tables[1].Columns.StorageType | Should -BeExactly @('Int16', 'String')
      $Result.Tables[1].Columns.Ordinal | Should -Be @(1, 2)
      $Result.Tables[1].Columns.RawType | Should -Be @(0x2502, 0x1F28)
      $Result.Tables[1].Columns[1].Name | Should -BeExactly ('Caf' + [char]233)
      $Result.Tables[1].Columns[1].DeclaredWidth | Should -Be 40
      $Result.BytesRead | Should -Be $Stream.BytesRead
      $Stream.Position | Should -Be 7
      $Stream.CanRead | Should -BeTrue
    } finally { $Stream.Dispose() }
  }

  It 'rejects <Problem> without returning a partial schema' -ForEach @(
    @{ Problem = 'an undeclared table'; Offset = 2752; Value = 2; Diagnostic = 'absent from _Tables' }
    @{ Problem = 'a dangling string reference'; Offset = 2752; Value = 99; Diagnostic = 'missing string' }
    @{ Problem = 'a duplicate ordinal'; Offset = 2766; Value = 0x8001; Diagnostic = 'duplicate column name or ordinal' }
    @{ Problem = 'an invalid ordinal'; Offset = 2760; Value = 0x8000; Diagnostic = 'invalid ordinal' }
    @{ Problem = 'a null raw type'; Offset = 2776; Value = 0; Diagnostic = 'null type' }
    @{ Problem = 'a partial column row'; Offset = 1656; Value = 31; Diagnostic = 'invalid row width' }
    @{ Problem = 'a missing _Columns stream'; Offset = 1536; Value = 0x0058; Reason = 'MissingCatalogTable'; Diagnostic = 'catalog string streams are missing' }
  ) {
    $Bytes = New-TestMsiCatalog
    Set-CatalogU16 $Bytes $Offset $Value
    $Stream = [IO.MemoryStream]::new($Bytes, $false)
    try {
      $Stream.Position = 73
      $Result = Get-MsiTableCatalog -Stream $Stream
      $Result.Status | Should -BeExactly 'Incomplete'
      $Result.Reason | Should -BeExactly ($Reason ?? 'Malformed')
      $Result.Diagnostic | Should -Match $Diagnostic
      $Result.Tables | Should -BeNullOrEmpty
      $Stream.Position | Should -Be 73
    } finally { $Stream.Dispose() }
  }

  It 'enforces a caller read budget and truncation even when the suffix exists' {
    $Bytes = New-TestMsiCatalog
    $Stream = [IO.MemoryStream]::new($Bytes, $false)
    try {
      $result = Get-MsiTableCatalog -Stream $Stream -MaximumReadBytes 512
      $result.Reason | Should -BeExactly 'LimitExceeded'
      $result.BytesRead | Should -Be 512
      $result = Get-MsiTableCatalog -Stream $Stream -Length 2560
      $result.Reason | Should -BeExactly 'Truncated'
      $result.Tables | Should -BeNullOrEmpty
    } finally { $Stream.Dispose() }
  }

  It 'matches native DTF table names and every raw column row for <FileName>' -Skip:(-not $IsWindows) -ForEach @(
    @{ FileName = 'ScreenToGif-2.43.2-x64.msi'; Hash = '37AA0A58DAEAFBB068ED5039D93892399A25568610B63B7D1E6C3F007D10B8CC' }
    @{ FileName = 'Cisco.NetworkRecordingPlayer.x86.msi'; Hash = 'BBA842EA1B003EA134F5F113C9C74DBF729AA0CC0EC3617E9673380DA92B5175' }
  ) {
    $Path = Resolve-DumplingsTestFixturePath (Resolve-DumplingsTestFixtureCatalogPath $FileName)
    if (!(Test-Path -LiteralPath $Path -PathType Leaf)) { Set-ItResult -Skipped -Because "Missing offline fixture: $Path"; return }
    (Get-DumplingsTestFixtureHash -Path $Path) | Should -BeExactly $Hash
    $Native = Get-NativeMsiCatalog -Path $Path
    $Stream = [IO.File]::OpenRead($Path)
    try {
      $Managed = Get-MsiTableCatalog -Stream $Stream
      $Managed.Status | Should -BeExactly 'Complete' -Because $Managed.Diagnostic
      $Managed.BytesRead | Should -BeLessThan $Stream.Length
      Compare-Object -ReferenceObject $Native.Tables -DifferenceObject $Managed.Tables.Name -CaseSensitive | Should -BeNullOrEmpty
      $Columns = @(foreach ($table in $Managed.Tables) {
          foreach ($column in $table.Columns) { '{0}|{1}|{2}|{3}' -f $table.Name, $column.Ordinal, $column.Name, $column.RawType }
        })
      Compare-Object -ReferenceObject $Native.Columns -DifferenceObject $Columns -CaseSensitive | Should -BeNullOrEmpty
      @($Managed.Tables.Columns.StorageType | Sort-Object -Unique) | Should -BeExactly @('Binary', 'Int16', 'Int32', 'String')
    } finally { $Stream.Dispose() }
  }
}
