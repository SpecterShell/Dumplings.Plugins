#Requires -Version 7.4
# SPDX-License-Identifier: MIT

function New-TestMsiWideStringDatabase {
  param (
    [Parameter(Mandatory)][string]$Path,
    [ValidateRange(1, 22000)][int]$SeedRows = 22000
  )

  if ([IO.File]::Exists($Path)) { throw 'The MSI fixture destination already exists.' }
  $Idt = [IO.Path]::ChangeExtension($Path, 'idt')
  $Clock = [Diagnostics.Stopwatch]::StartNew()
  $Writer = [IO.StreamWriter]::new([IO.File]::Open($Idt, [IO.FileMode]::CreateNew), [Text.Encoding]::ASCII)
  try {
    $Writer.NewLine = "`r`n"
    $Writer.WriteLine("Id`tA`tB`tC")
    $Writer.WriteLine("i4`ts8`ts8`ts8")
    $Writer.WriteLine("AStringSeed`tId")
    for ($i = 1; $i -le $SeedRows; $i++) {
      $Writer.WriteLine("{0}`tA{0}`tB{0}`tC{0}", $i)
    }
  } finally { $Writer.Dispose() }
  $IdtMilliseconds = $Clock.Elapsed.TotalMilliseconds

  try {
    $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Path, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::Create)
    try {
      $Clock.Restart()
      $Database.Import($Idt)
      $ImportMilliseconds = $Clock.Elapsed.TotalMilliseconds
      $Database.Execute('CREATE TABLE `Property` (`Property` CHAR(72) NOT NULL, `Value` CHAR(0) LOCALIZABLE PRIMARY KEY `Property`)')
      $Properties = [ordered]@{
        ProductCode     = '{BA2AA104-4EB9-4A29-808C-C2DFA3697D41}'
        UpgradeCode     = '{C8F9F0D8-BA9F-4F78-AC2F-E34E0B0C894D}'
        ProductName     = 'Wide MSI string reference'
        ProductVersion  = '1.2.3'
        Manufacturer    = 'Dumplings conformance'
        ProductLanguage = '1033'
        ALLUSERS        = '1'
      }
      foreach ($Pair in $Properties.GetEnumerator()) {
        $Database.Execute(('INSERT INTO `Property` (`Property`, `Value`) VALUES (''{0}'', ''{1}'')' -f $Pair.Key, $Pair.Value))
      }

      $Database.Execute('CREATE TABLE `ZStringProbe` (`Id` SHORT NOT NULL, `Label` CHAR(24), `Whole` LONG PRIMARY KEY `Id`)')
      $Database.Execute('INSERT INTO `ZStringProbe` (`Id`, `Label`, `Whole`) VALUES (1, ''Wide unique probe'', -123456789)')
      $Database.Execute('INSERT INTO `ZStringProbe` (`Id`, `Whole`) VALUES (2, 0)')
      $Database.Execute('INSERT INTO `ZStringProbe` (`Id`, `Label`) VALUES (3, ''A1'')')
      $Clock.Restart()
      $Database.Commit()
      $CommitMilliseconds = $Clock.Elapsed.TotalMilliseconds
    } finally { $Database.Dispose() }

    $Summary = [Microsoft.Deployment.WindowsInstaller.SummaryInfo]::new($Path, $true)
    try {
      $Summary.CodePage = 1252
      $Summary.Template = 'x64;1033'
      $Summary.RevisionNumber = '{9696AC56-BD1C-40A7-B1E3-0B167333E534}'
      $Summary.CreatingApp = 'Dumplings wide string fixture'
      $Summary.PageCount = 200
      $Summary.WordCount = 2
      $Summary.Persist()
    } finally { $Summary.Dispose() }
  } finally { [IO.File]::Delete($Idt) }

  [pscustomobject]@{
    Properties = $Properties; SeedRows = $SeedRows; FileBytes = [IO.FileInfo]::new($Path).Length
    IdtMilliseconds = $IdtMilliseconds; ImportMilliseconds = $ImportMilliseconds; CommitMilliseconds = $CommitMilliseconds
  }
}

function Get-TestMsiWideStringReferences ([string]$Path) {
  # Inspect the native writer's raw bytes. The private CFB reader only locates
  # streams; their reference width, slots, and vectors are decoded below.
  & (Get-Module MSIPartial) { Initialize-MsiManagedReader }
  $Flags = [Reflection.BindingFlags]'Instance, NonPublic'
  $MemberType = [Dumplings.WindowsInstaller.Partial.MsiPartialReader].Assembly.GetType('Dumplings.WindowsInstaller.Partial.MsiCompoundMember', $true)
  $Names = [string[]]@('_StringPool', '_StringData', 'Property', 'ZStringProbe' | ForEach-Object { ConvertTo-TestMsiTableDataStreamName $_ $true })
  $Stream = [IO.File]::OpenRead($Path)
  try {
    $Member = $MemberType.GetConstructors($Flags)[0].Invoke([object[]]@($Stream, 0L, $Stream.Length, 2MB))
    $null = $MemberType.GetMethod('Open', $Flags).Invoke($Member, [object[]]@($true))
    $Streams = $MemberType.GetMethod('FindStreams', $Flags).Invoke($Member, [object[]](, $Names))
    $Pool, $Data, $Properties, $Probe = foreach ($Name in $Names) {
      $Entry = $Streams[$Name]
      , ([byte[]]$Entry.GetType().GetMethod('ReadAll', $Flags).Invoke($Entry, [object[]]@(1MB)))
    }
  } finally { $Stream.Dispose() }
  if (!([BitConverter]::ToUInt32($Pool, 0) -band 0x80000000u)) { throw 'Windows Installer did not write a three-byte string pool.' }
  if ($Pool.Length % 4 -or $Properties.Length % 6 -or $Probe.Length -ne 27) { throw 'Unexpected native fixture layout.' }

  function Get-Reference ([byte[]]$Bytes, [int]$Offset) {
    [BitConverter]::ToUInt16($Bytes, $Offset) -bor ([int]$Bytes[$Offset + 2] -shl 16)
  }
  $Count = [int]($Properties.Length / 6)
  $References = [Collections.Generic.HashSet[int]]::new()
  $PropertyIds = @(for ($i = 0; $i -lt $Count; $i++) {
      $Key = Get-Reference $Properties ($i * 3)
      $Value = Get-Reference $Properties (($Count + $i) * 3)
      $null = $References.Add($Key)
      $null = $References.Add($Value)
      [pscustomobject]@{ KeyId = $Key; ValueId = $Value }
    })
  $ProbeIds = @(for ($i = 0; $i -lt 3; $i++) {
      $Id = Get-Reference $Probe (6 + $i * 3)
      if ($Id) { $null = $References.Add($Id) }
      $Id
    })
  $PoolValues = [Collections.Generic.Dictionary[int, string]]::new()
  $DataOffset = 0
  for ($Index = 1; $Index -lt $Pool.Length / 4; $Index++) {
    $Bytes = [BitConverter]::ToUInt16($Pool, 4 * $Index)
    if (!$Bytes -and [BitConverter]::ToUInt16($Pool, 4 * $Index + 2)) { throw 'Unexpected extended string in the fixture.' }
    if ($References.Contains($Index)) { $PoolValues[$Index] = [Text.Encoding]::ASCII.GetString($Data, $DataOffset, $Bytes) }
    $DataOffset += $Bytes
  }
  if ($PoolValues.Count -ne $References.Count -or $DataOffset -ne $Data.Length) { throw 'Incomplete raw native string evidence.' }
  [pscustomobject]@{
    ReferenceBytes = 3; PoolSlots = [int]($Pool.Length / 4) - 1; PoolBytes = $Pool.Length
    Properties  = @(foreach ($Pair in $PropertyIds) {
        [pscustomobject]@{ Key = $PoolValues[$Pair.KeyId]; KeyId = $Pair.KeyId; Value = $PoolValues[$Pair.ValueId]; ValueId = $Pair.ValueId }
      })
    ProbeLabels = @(foreach ($Id in $ProbeIds) {
        [pscustomobject]@{ Id = $Id; Value = if ($Id) { $PoolValues[$Id] } }
      })
  }
}
