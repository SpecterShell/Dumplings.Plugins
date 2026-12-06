# SPDX-License-Identifier: MIT

function New-TestMsiStringPoolMember ([uint32]$CodePage, [byte[][]]$Values, [int[]]$References, [int]$SampleId = 0, [int]$OtherId = 0) {
  $Columns = @(
    @('Sample', 1, 'Id', 0x2502), @('Sample', 2, 'Label', 0x1D00)
    @('Other', 1, 'Id', 0x2502), @('Other', 2, 'Label', 0x1D00)
  )
  $Names = @('Sample', 'Other')
  $Catalog = New-TestMsiTableDataCatalog -Names $Names -ColumnRows $Columns -Strings ($Names + @('Id', 'Label'))
  Set-TestMsiTableDataUInt $Catalog.Pool 0 $CodePage 4
  $Records = [byte[]]::new($Values.Length * 4)
  $Data = [IO.MemoryStream]::new()
  try {
    $Data.Write($Catalog.StringData)
    for ($i = 0; $i -lt $Values.Length; $i++) {
      Set-TestMsiTableDataUInt $Records (4 * $i) $Values[$i].Length 2
      Set-TestMsiTableDataUInt $Records (4 * $i + 2) $References[$i] 2
      $Data.Write($Values[$i])
    }
    $Sample = [byte[]]::new(4)
    $Other = [byte[]]::new(4)
    Set-TestMsiTableDataUInt $Sample 0 0x8001 2
    Set-TestMsiTableDataUInt $Sample 2 $SampleId 2
    Set-TestMsiTableDataUInt $Other 0 0x8001 2
    Set-TestMsiTableDataUInt $Other 2 $OtherId 2
    New-TestMsiTableDataCompoundMember -Entries @(
      @{ Name = 'Root Entry'; Start = 5; Size = 1024 }
      @{ Name = '_StringPool'; Start = 0; Data = [byte[]]($Catalog.Pool + $Records) }
      @{ Name = '_StringData'; Start = 2; Data = $Data.ToArray() }
      @{ Name = '_Tables'; Start = 4; Data = $Catalog.Tables }
      @{ Name = '_Columns'; Start = 5; Data = $Catalog.Columns }
      @{ Name = 'Sample'; Start = 7; Data = $Sample }
      @{ Name = 'Other'; Start = 8; Data = $Other }
    )
  } finally { $Data.Dispose() }
}

function Invoke-TestMsiStringPoolPlan ([IO.Stream]$Stream, [string[]]$Added, [int[]]$Removed = @()) {
  $CatalogType = [Dumplings.WindowsInstaller.Partial.MsiTableCatalogReader]
  $Assembly = $CatalogType.Assembly
  $MemberType = $Assembly.GetType('Dumplings.WindowsInstaller.Partial.MsiCompoundMember', $true)
  $PoolType = $Assembly.GetType('Dumplings.WindowsInstaller.Partial.MsiStringPool', $true)
  $Instance = [Reflection.BindingFlags]'Instance,NonPublic'
  $Static = [Reflection.BindingFlags]'Static,NonPublic'
  $Names = [string[]]@('_Tables', '_Columns', '_StringPool', '_StringData' | ForEach-Object { ConvertTo-TestMsiTableDataStreamName $_ $true })
  $Member = $MemberType.GetConstructors($Instance)[0].Invoke([object[]]@($Stream, 0L, $Stream.Length, 32MB))
  $null = $MemberType.GetMethod('Open', $Instance).Invoke($Member, [object[]]@($true))
  $Streams = $MemberType.GetMethod('FindStreams', $Instance).Invoke($Member, [object[]](, $Names))
  $Pool = $PoolType.GetConstructors($Instance)[0].Invoke([object[]]@($Streams[$Names[2]], $Streams[$Names[3]]))
  $Catalog = $CatalogType.GetMethod('Decode', $Static).Invoke($null, [object[]]@($Streams[$Names[0]], $Streams[$Names[1]], $Pool))
  $CatalogType.GetMethod('EncodeStringReferences', $Static).Invoke($null, [object[]]@($Member, $Catalog, $Streams, $Pool, $Added, $Removed))
}
