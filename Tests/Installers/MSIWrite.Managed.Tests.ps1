BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiTableDataFixture.ps1')
  $MsiModule = Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI/Libraries/Installers/MSIPartial.psm1'
  Import-Module $MsiModule -ErrorAction Stop

  function Get-TestMsiWriteMember ([switch]$FullMiniFat, [switch]$NoMiniStream) {
    $End = [uint32]4294967294
    $Signature = ([string][char]5) + 'DigitalSignature'
    $Entries = @(
      @{ Name = 'Root Entry'; Start = 5; Size = 1024 }
      @{ Name = 'TargetMini'; Start = 0; Data = [byte[]]::new(65); NonTable = $true }
      @{ Name = 'TargetRegular'; Start = 7; Size = 4096; NonTable = $true }
      @{ Name = 'KeepRegular'; Start = 15; Size = 4096; NonTable = $true }
      @{ Name = 'Nested'; Start = $End; Size = 0; LiteralName = $true }
      @{ Name = 'TargetMini'; Start = 2; Data = [byte[]]@(4, 5, 6); NonTable = $true }
      @{ Name = $Signature; Start = 3; Data = [byte[]]@(7, 8, 9); LiteralName = $true }
    )
    if ($NoMiniStream) {
      $Entries = @($Entries[0], $Entries[2], $Entries[3])
      $Entries[0].Start = $End
      $Entries[0].Size = 0
    }
    if ($FullMiniFat) {
      $Entries += @{ Name = 'FillMiniOne'; Start = 4; Size = 4095; NonTable = $true },
      @{ Name = 'FillMiniTwo'; Start = 68; Size = 3840; NonTable = $true }
    }
    $Member = New-TestMsiTableDataCompoundMember -Entries $Entries
    if ($NoMiniStream) {
      Set-TestMsiTableDataUInt $Member.Bytes 60 $End 4
      Set-TestMsiTableDataUInt $Member.Bytes 64 0 4
      foreach ($Id in 4..6) { Set-TestMsiTableDataUInt $Member.Bytes (512 + 4 * $Id) ([uint32]::MaxValue) 4 }
      return $Member
    }
    # Move the second TargetMini under the nested storage.
    $Member.Bytes[1024 + 4 * 128 + 66] = 1
    Set-TestMsiTableDataUInt $Member.Bytes (1024 + 4 * 128 + 72) 6 4
    Set-TestMsiTableDataUInt $Member.Bytes (1024 + 4 * 128 + 76) 5 4
    Set-TestMsiTableDataUInt $Member.Bytes (1024 + 5 * 128 + 72) ([uint32]::MaxValue) 4
    if ($FullMiniFat) {
      # Mini sectors 0..127 are occupied. The root chain continues after the regular streams.
      $Bytes = [byte[]]::new(38 * 512)
      $Member.Bytes.CopyTo($Bytes, 0)
      $Member.Bytes = $Bytes
      Set-TestMsiTableDataUInt $Bytes (1024 + 120) 8192 4
      foreach ($Id in (@(6) + (23..35))) {
        Set-TestMsiTableDataUInt $Bytes (512 + 4 * $Id) ($Id -eq 6 ? 23 : $Id + 1) 4
      }
      Set-TestMsiTableDataUInt $Bytes (512 + 4 * 36) $End 4
      foreach ($Id in 4..127) {
        Set-TestMsiTableDataUInt $Bytes (2560 + 4 * $Id) ($Id -in 67, 127 ? $End : $Id + 1) 4
      }
    }
    $Member
  }

  function Assert-TestMsiWriteHash ([string]$Path, [byte[]]$Expected) {
    (Get-FileHash -LiteralPath $Path).Hash | Should -BeExactly ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Expected)))
  }

  function Get-TestMsiWriteStreamHash ([string]$Path, [string]$Name, [string]$Export) {
    $Stream = [IO.File]::OpenRead($Path)
    try {
      $null = Export-MsiStream -Stream $Stream -Name $Name -DestinationPath $Export
      (Get-FileHash -LiteralPath $Export).Hash
    } finally {
      $Stream.Dispose()
      if ([IO.File]::Exists($Export)) { [IO.File]::Delete($Export) }
    }
  }
}

Describe 'Separate-output managed MSI writes' {
  BeforeEach {
    $CasePath = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $CasePath -ItemType Directory
    $Path = Join-Path $CasePath 'source.msi'
    $Replacement = Join-Path $CasePath 'new.bin'
    $Destination = Join-Path $CasePath 'output.msi'
    $Export = Join-Path $CasePath 'export.bin'
  }

  It 'changes only the <Name> payload and preserves nested and signature bytes' -ForEach @(
    @{ Name = 'TargetMini'; Offset = 3072; Size = 65 }
    @{ Name = 'TargetRegular'; Offset = 4096; Size = 4096 }
  ) {
    $Member = Get-TestMsiWriteMember
    [IO.File]::WriteAllBytes($Path, $Member.Bytes)
    $Payload = [byte[]]::new($Size)
    [Array]::Fill[byte]($Payload, 0xB7)
    [IO.File]::WriteAllBytes($Replacement, $Payload)
    $Result = Copy-MsiWithStreamReplacement -Path $Path -Name $Name -ReplacementPath $Replacement -DestinationPath $Destination -WarningAction SilentlyContinue -WarningVariable Notice
    $Result.DestinationPath | Should -BeExactly $Destination
    $Result.Target | Should -BeExactly $Name
    $Result.BytesWritten | Should -Be $Size
    $Result.SignatureNotice | Should -Match 'signature may be invalidated'
    "$Notice" | Should -Match 'Treat the output MSI as unsigned'
    Assert-TestMsiWriteHash $Path $Member.Bytes
    $Payload.CopyTo($Member.Bytes, $Offset)
    Assert-TestMsiWriteHash $Destination $Member.Bytes
    $Stream = [IO.File]::OpenRead($Destination)
    try {
      Export-MsiStream -Stream $Stream -Name $Name -DestinationPath $Export | Should -BeExactly $Export
      Assert-TestMsiWriteHash $Export $Payload
    } finally { $Stream.Dispose() }
  }

  It 'resizes <Name> to <Size> bytes without changing unrelated entries or stream bytes' -ForEach @(
    @{ Name = 'TargetMini'; Size = 70; Entry = 1 }
    @{ Name = 'TargetMini'; Size = 64; Entry = 1 }
    @{ Name = 'TargetMini'; Size = 257; Entry = 1 }
    @{ Name = 'TargetMini'; Size = 4095; Entry = 1 }
    @{ Name = 'TargetMini'; Size = 4096; Entry = 1 }
    @{ Name = 'TargetRegular'; Size = 4095; Entry = 2 }
    @{ Name = 'TargetRegular'; Size = 4609; Entry = 2 }
    @{ Name = 'TargetRegular'; Size = 9; Entry = 2; NoMiniStream = $true }
    @{ Name = 'TargetMini'; Size = 129; Entry = 1; FullMiniFat = $true }
  ) {
    $Member = Get-TestMsiWriteMember -FullMiniFat:$FullMiniFat -NoMiniStream:$NoMiniStream
    if ($NoMiniStream) { $Entry = 1 }
    [IO.File]::WriteAllBytes($Path, $Member.Bytes)
    $Payload = [byte[]]::new($Size)
    [Random]::new(34).NextBytes($Payload)
    [IO.File]::WriteAllBytes($Replacement, $Payload)
    $Result = Copy-MsiWithStreamReplacement $Path -Name $Name -ReplacementPath $Replacement -DestinationPath $Destination -WarningAction SilentlyContinue
    $Result.BytesWritten | Should -Be $Size
    Assert-TestMsiWriteHash $Path $Member.Bytes
    $ExpectedHash = (Get-FileHash -LiteralPath $Replacement).Hash
    (Get-TestMsiWriteStreamHash -Path $Destination -Name $Name -Export $Export) | Should -BeExactly $ExpectedHash
    $Keep = @('KeepRegular')
    if (!$NoMiniStream) {
      $Keep += ([string][char]5) + 'DigitalSignature'
      $Keep += ($Name -ceq 'TargetMini' ? 'TargetRegular' : 'TargetMini')
    }
    if ($FullMiniFat) { $Keep += 'FillMiniOne', 'FillMiniTwo' }
    foreach ($KeepName in $Keep) {
      (Get-TestMsiWriteStreamHash -Path $Destination -Name $KeepName -Export $Export) |
        Should -BeExactly (Get-TestMsiWriteStreamHash -Path $Path -Name $KeepName -Export $Export) -Because $KeepName
    }

    $Written = [IO.File]::ReadAllBytes($Destination)
    if (!$NoMiniStream) {
      # Nested TargetMini is not accessible through the public root exporter.
      [Convert]::ToHexString($Written, 3072 + 2 * 64, 3) | Should -BeExactly '040506'
    }
    if ($FullMiniFat -or $NoMiniStream) {
      [BitConverter]::ToUInt32($Written, 64) | Should -Be ($FullMiniFat ? 2 : 1)
    }
    if ($Name -ceq 'TargetMini' -and $Size -in 64, 4096) {
      [BitConverter]::ToUInt32($Written, 2560 + 4) | Should -Be ([uint32]::MaxValue)
    }
    if ($Name -ceq 'TargetRegular' -and !$NoMiniStream -and $Size -lt 4096) {
      # The grown root reuses part of the old regular chain, leaving its last sector free.
      [BitConverter]::ToUInt32($Written, 512 + 14 * 4) | Should -Be ([uint32]::MaxValue)
    }
    [BitConverter]::ToUInt64($Written, 1024 + $Entry * 128 + 120) | Should -Be $Size
    $BeforeDirectory = [byte[]]$Member.Bytes[1024..2559]
    $AfterDirectory = [byte[]]$Written[1024..2559]
    foreach ($Directory in $BeforeDirectory, $AfterDirectory) {
      [Array]::Clear($Directory, 116, 12)
      [Array]::Clear($Directory, $Entry * 128 + 116, 12)
    }
    [Convert]::ToHexString($AfterDirectory) | Should -BeExactly ([Convert]::ToHexString($BeforeDirectory))
  }

  It 'refuses <Problem> without leaving outputs' -ForEach @(
    @{ Problem = 'an empty payload'; Name = 'TargetMini'; Length = 0; Message = '*between 1 byte and 128 MiB*' }
    @{ Problem = 'an MST source'; Name = 'TargetMini'; Length = 129; Shared = 'Transform'; Message = '*not a base Windows Installer database*' }
    @{ Problem = 'different name case'; Name = 'targetmini'; Length = 65; Message = '*was not found*' }
    @{ Problem = 'an occupied FAT entry past end of file'; Name = 'TargetRegular'; Length = 4097; Shared = 'FatTail'; Message = '*FAT entry beyond the CFB file is not free*' }
    @{ Problem = 'a FAT marker past end of file'; Name = 'TargetRegular'; Length = 4097; Shared = 'FatTail'; Tail = 4294967293; Message = '*FAT entry beyond the CFB file is not free*' }
    @{ Problem = 'a DIFAT marker past end of file'; Name = 'TargetRegular'; Length = 4097; Shared = 'FatTail'; Tail = 4294967292; Message = '*FAT entry beyond the CFB file is not free*' }
    @{ Problem = 'an occupied miniFAT entry past the root mini stream'; Name = 'TargetMini'; Length = 4095; Shared = 'MiniTail'; Message = '*miniFAT entry beyond the CFB root mini stream is not free*' }
    @{ Problem = 'shared mini sector with nested stream'; Name = 'TargetMini'; Length = 129; Shared = 'Mini'; Message = '*cyclic or shared*' }
    @{ Problem = 'shared regular allocation'; Name = 'TargetRegular'; Length = 4097; Shared = 'Regular'; Message = '*cyclic or shared*' }
    @{ Problem = 'repeated root name'; Name = 'TargetMini'; Length = 65; Shared = 'RootName'; Message = '*invalid or repeated name*' }
  ) {
    $Member = Get-TestMsiWriteMember
    if ($Shared -eq 'Transform') {
      ([guid]'000c1082-0000-0000-c000-000000000046').ToByteArray().CopyTo($Member.Bytes, $Member.RootClsidOffset)
    }
    if ($Shared -eq 'FatTail') { Set-TestMsiTableDataUInt $Member.Bytes (512 + 23 * 4) ($Tail ? $Tail : 4294967294) 4 }
    if ($Shared -eq 'MiniTail') { Set-TestMsiTableDataUInt $Member.Bytes (2560 + 16 * 4) 4294967294 4 }
    if ($Shared -eq 'Mini') { Set-TestMsiTableDataUInt $Member.Bytes (1024 + 5 * 128 + 116) 0 4 }
    if ($Shared -eq 'Regular') { Set-TestMsiTableDataUInt $Member.Bytes (1024 + 3 * 128 + 116) 7 4 }
    if ($Shared -eq 'RootName') {
      Set-TestMsiTableDataUInt $Member.Bytes (1024 + 4 * 128 + 72) 5 4
      Set-TestMsiTableDataUInt $Member.Bytes (1024 + 4 * 128 + 76) ([uint32]::MaxValue) 4
      Set-TestMsiTableDataUInt $Member.Bytes (1024 + 5 * 128 + 72) 6 4
    }
    [IO.File]::WriteAllBytes($Path, $Member.Bytes)
    [IO.File]::WriteAllBytes($Replacement, [byte[]]::new($Length))
    { Copy-MsiWithStreamReplacement $Path -Name $Name -ReplacementPath $Replacement -DestinationPath $Destination } | Should -Throw -ExpectedMessage $Message
    $Destination | Should -Not -Exist
    @(Get-ChildItem -LiteralPath $CasePath -Force -Filter '.dumplings-msi-*.tmp').Count | Should -Be 0
    Assert-TestMsiWriteHash $Path $Member.Bytes
  }

  It 'preserves nested directory records and payloads during root tree edits' {
    $Member = Get-TestMsiWriteMember
    [IO.File]::WriteAllBytes($Path, $Member.Bytes)
    $Bytes = [byte[]]::new(2000)
    [Random]::new(293).NextBytes($Bytes)
    [IO.File]::WriteAllBytes($Replacement, $Bytes)
    $null = Copy-MsiWithCreatedStream $Path -DestinationPath $Destination -Name AddedRoot -PayloadPath $Replacement -WarningAction SilentlyContinue
    $Deleted = Join-Path $CasePath 'deleted.msi'
    $null = Copy-MsiWithDeletedStream $Destination -DestinationPath $Deleted -Name TargetRegular -WarningAction SilentlyContinue
    foreach ($File in $Destination, $Deleted) {
      $After = [IO.File]::ReadAllBytes($File)
      [Convert]::ToHexString($After, 1024 + 5 * 128, 128) | Should -BeExactly ([Convert]::ToHexString($Member.Bytes, 1024 + 5 * 128, 128))
      [BitConverter]::ToUInt32($After, 1024 + 4 * 128 + 76) | Should -Be 5
      [Convert]::ToHexString($After, 3072 + 2 * 64, 3) | Should -BeExactly ([Convert]::ToHexString($Member.Bytes, 3072 + 2 * 64, 3))
      [Convert]::ToHexString($After, 3072 + 3 * 64, 3) | Should -BeExactly ([Convert]::ToHexString($Member.Bytes, 3072 + 3 * 64, 3))
      (Get-TestMsiWriteStreamHash $File AddedRoot $Export) | Should -BeExactly (Get-FileHash -LiteralPath $Replacement).Hash
    }
    Assert-TestMsiWriteHash $Path $Member.Bytes
  }

  It 'does not overwrite existing paths, including its source, and supports WhatIf' {
    $Member = Get-TestMsiWriteMember
    [IO.File]::WriteAllBytes($Path, $Member.Bytes)
    [IO.File]::WriteAllBytes($Replacement, [byte[]]::new(65))
    $Parameters = @{ Path = $Path; Name = 'TargetMini'; ReplacementPath = $Replacement }
    Copy-MsiWithStreamReplacement @Parameters -DestinationPath $Destination -WhatIf
    $Destination | Should -Not -Exist
    { Copy-MsiWithStreamReplacement @Parameters -DestinationPath $Path } | Should -Throw -ExpectedMessage '*already exists*'
    [IO.File]::WriteAllBytes($Destination, [byte[]]@(23))
    { Copy-MsiWithStreamReplacement @Parameters -DestinationPath $Destination } | Should -Throw -ExpectedMessage '*already exists*'
    Assert-TestMsiWriteHash $Path $Member.Bytes
    Assert-TestMsiWriteHash $Destination ([byte[]]@(23))
  }

  It 'changes only the <Column> vector cell with <Width>-byte string references' -ForEach @(
    @{ Width = 2; Column = 'Count'; Value = -200; Encoded = 32568; VectorWidth = 12; CellWidth = 2 }
    @{ Width = 3; Column = 'Score'; Value = $null; Encoded = 0; VectorWidth = 7; CellWidth = 4 }
  ) {
    $Member = New-TestMsiTableDataMember -Width $Width
    [IO.File]::WriteAllBytes($Path, $Member.Bytes)
    $Key = @{ Code = 'alpha'; Seq = [long]-7 }
    $Result = Copy-MsiWithIntegerCellEdit $Path -DestinationPath $Destination -Table Sample -Key $Key -Column $Column -Value $Value -WarningAction SilentlyContinue
    $Result.BytesWritten | Should -Be $CellWidth
    Assert-TestMsiWriteHash $Path $Member.Bytes
    Set-TestMsiTableDataUInt $Member.Bytes ($Member.SampleOffset + 3 * $VectorWidth) $Encoded $CellWidth
    Assert-TestMsiWriteHash $Destination $Member.Bytes
    $Stream = [IO.File]::OpenRead($Destination)
    try {
      $Data = Get-MsiTableData $Stream -Table Sample
      $Data.Status | Should -BeExactly 'Complete' -Because $Data.Diagnostic
      $Row = $Data.Tables[0]
      if ($null -eq $Value) { $Row.GetValue(0, $Column) | Should -BeNullOrEmpty }
      else { $Row.GetValue(0, $Column) | Should -BeExactly $Value }
      $Row.GetValue(0, 'Blob').StreamName | Should -BeExactly 'Sample.alpha.-7'
    } finally { $Stream.Dispose() }
  }

  It 'rejects <Problem> without creating a copy' -ForEach @(
    @{ Problem = 'incomplete key'; Key = @{ Code = 'alpha' }; Column = 'Count'; Value = 1; Message = '*must include*' }
    @{ Problem = 'unmatched key'; Key = @{ Code = 'ALPHA'; Seq = -7 }; Column = 'Count'; Value = 1; Message = '*No row matches*' }
    @{ Problem = 'key edit'; Key = @{ Code = 'alpha'; Seq = -7 }; Column = 'Seq'; Value = 1; Message = '*Only non-key*' }
    @{ Problem = 'string edit'; Key = @{ Code = 'alpha'; Seq = -7 }; Column = 'Label'; Value = 1; Message = '*Only non-key*' }
    @{ Problem = 'Int16 NULL sentinel'; Key = @{ Code = 'alpha'; Seq = -7 }; Column = 'Count'; Value = -32768; Message = '*-32767 through 32767*' }
    @{ Problem = 'Int32 NULL sentinel'; Key = @{ Code = 'alpha'; Seq = -7 }; Column = 'Score'; Value = [int]::MinValue; Message = '*reserves its minimum*' }
  ) {
    $Member = New-TestMsiTableDataMember
    [IO.File]::WriteAllBytes($Path, $Member.Bytes)
    { Copy-MsiWithIntegerCellEdit $Path -DestinationPath $Destination -Table Sample -Key $Key -Column $Column -Value $Value } | Should -Throw -ExpectedMessage $Message
    $Destination | Should -Not -Exist
    Assert-TestMsiWriteHash $Path $Member.Bytes
  }

  It 'round-trips a <Change> root stream in the pinned v4 ScreenToGif MSI' -ForEach @(
    @{ Change = 'same-size' }
    @{ Change = 'regular-to-mini' }
    @{ Change = 'fat-growth' }
  ) {
    $Path = Resolve-DumplingsTestFixturePath (Resolve-DumplingsTestFixtureCatalogPath 'ScreenToGif-2.43.2-x64.msi')
    if (!(Test-Path -LiteralPath $Path -PathType Leaf)) { Set-ItResult -Skipped -Because "Missing offline fixture: $Path"; return }
    $Hash = '37AA0A58DAEAFBB068ED5039D93892399A25568610B63B7D1E6C3F007D10B8CC'
    (Get-DumplingsTestFixtureHash -Path $Path) | Should -BeExactly $Hash
    $Stream = [IO.File]::OpenRead($Path)
    try {
      $Stream.Position = 26
      $Stream.ReadByte() | Should -Be 4
      $null = Export-MsiStream -Stream $Stream -Name 'ScreenToGif.cab' -DestinationPath $Replacement
    } finally { $Stream.Dispose() }
    $Payload = [IO.File]::ReadAllBytes($Replacement)
    if ($Change -eq 'regular-to-mini') { $Payload = [byte[]]$Payload[0..4094] }
    if ($Change -eq 'fat-growth') { $Payload = [byte[]]::new(9MB + 17) }
    $Payload[-1] = $Payload[-1] -bxor 1
    [IO.File]::WriteAllBytes($Replacement, $Payload)
    $null = Copy-MsiWithStreamReplacement $Path -DestinationPath $Destination -Name 'ScreenToGif.cab' -ReplacementPath $Replacement -WarningAction SilentlyContinue
    $Stream = [IO.File]::OpenRead($Destination)
    try {
      (Get-MsiTableData $Stream -Table Property).Status | Should -BeExactly 'Complete'
      $null = Export-MsiStream -Stream $Stream -Name 'ScreenToGif.cab' -DestinationPath $Export
    } finally { $Stream.Dispose() }
    Assert-TestMsiWriteHash $Export $Payload
    (Get-FileHash -LiteralPath $Path).Hash | Should -BeExactly $Hash
  }

  It 'encodes a non-null Int32 in a real File table without changing other rows' {
    $Path = Resolve-DumplingsTestFixturePath (Resolve-DumplingsTestFixtureCatalogPath 'ScreenToGif-2.43.2-x64.msi')
    if (!(Test-Path -LiteralPath $Path -PathType Leaf)) { Set-ItResult -Skipped -Because "Missing offline fixture: $Path"; return }
    (Get-DumplingsTestFixtureHash -Path $Path) | Should -BeExactly '37AA0A58DAEAFBB068ED5039D93892399A25568610B63B7D1E6C3F007D10B8CC'
    $Source = [IO.File]::OpenRead($Path)
    try {
      $Before = Get-MsiTableData -Stream $Source -Table File
    } finally { $Source.Dispose() }
    $Before.Status | Should -BeExactly 'Complete' -Because $Before.Diagnostic
    $Before = $Before.Tables[0]
    $File = $Before.GetValue(0, 'File')
    $Size = $Before.GetValue(0, 'FileSize') + 1
    $null = Copy-MsiWithIntegerCellEdit $Path -DestinationPath $Destination -Table File -Key @{ File = $File } -Column FileSize -Value $Size -WarningAction SilentlyContinue
    $Output = [IO.File]::OpenRead($Destination)
    try {
      $After = Get-MsiTableData -Stream $Output -Table File
    } finally { $Output.Dispose() }
    $After.Status | Should -BeExactly 'Complete' -Because $After.Diagnostic
    $After = $After.Tables[0]
    $After.GetValue(0, 'FileSize') | Should -BeExactly $Size
    $Before.Rows[0][[array]::IndexOf($Before.Columns.Name, 'FileSize')] = $Size
    (ConvertTo-Json -InputObject $After.Rows -Compress) | Should -BeExactly (ConvertTo-Json -InputObject $Before.Rows -Compress)
  }
}

Describe 'Resized MSI streams match a native Windows Installer database oracle' -Skip:(-not $IsWindows) {
  BeforeAll {
    . (Join-Path $PSScriptRoot '../Support/MsiCompoundStorageFixture.ps1')
    Initialize-TestCompoundStorage
    if (!('Microsoft.Deployment.WindowsInstaller.Database' -as [type])) {
      $Assembly = Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI/Assets/Assemblies/Microsoft.Deployment.WindowsInstaller.dll'
      $null = [Reflection.Assembly]::LoadFrom($Assembly)
    }

    function Add-TestNativeMsiStream ($Database, [string]$Name, [string]$Path) {
      $Record = [Microsoft.Deployment.WindowsInstaller.Record]::new(2)
      try {
        $Record.SetString(1, $Name)
        $Record.SetStream(2, $Path)
        $Database.Execute('INSERT INTO `_Streams` (`Name`, `Data`) VALUES (?, ?)', $Record)
      } finally { $Record.Dispose() }
    }

    function Get-TestNativeMsiWriteStreamHash ($Database, [string]$Name) {
      $View = $Database.OpenView('SELECT `Data` FROM `_Streams` WHERE `Name` = ?')
      try {
        $Parameter = [Microsoft.Deployment.WindowsInstaller.Record]::new(1)
        try {
          $Parameter.SetString(1, $Name)
          $View.Execute($Parameter)
          $Record = $View.Fetch()
          if (!$Record) { throw "Missing native stream '$Name'." }
          try {
            $Payload = $Record.GetStream(1)
            try {
              [pscustomobject]@{ Length = $Payload.Length; Hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Payload)) }
            } finally { $Payload.Dispose() }
          } finally { $Record.Dispose() }
        } finally { $Parameter.Dispose() }
      } finally { $View.Dispose() }
    }
  }

  It 'matches native stream hashes and non-target rows for <InitialSize> to <FinalSize> bytes' -ForEach @(
    @{ InitialSize = 65; FinalSize = 385 }
    @{ InitialSize = 65; FinalSize = 4096 }
    @{ InitialSize = 4096; FinalSize = 4095 }
    @{ InitialSize = 4096; FinalSize = 12289 }
    @{ InitialSize = 12289; FinalSize = 4097 }
    @{ InitialSize = 65; FinalSize = 65536; SectorSize = 512 }
    @{ InitialSize = 65; FinalSize = 8388625; SectorSize = 512 }
    @{ InitialSize = 65; FinalSize = 16777235; SectorSize = 512 }
    @{ InitialSize = 8388608; FinalSize = 16777235; SectorSize = 512 }
    @{ InitialSize = 65; FinalSize = 8388625; SectorSize = 4096 }
  ) {
    $CasePath = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $CasePath -ItemType Directory
    $Source = Join-Path $CasePath 'source.msi'
    $Output = Join-Path $CasePath 'output.msi'
    $Original = Join-Path $CasePath 'initial.bin'
    $Keep = Join-Path $CasePath 'keep.bin'
    $Replacement = Join-Path $CasePath 'replacement.bin'
    $Random = [Random]::new(123)
    foreach ($Item in @(@{ Path = $Original; Size = $InitialSize }, @{ Path = $Keep; Size = 5167 }, @{ Path = $Replacement; Size = $FinalSize })) {
      $Payload = [byte[]]::new($Item.Size)
      $Random.NextBytes($Payload)
      [IO.File]::WriteAllBytes($Item.Path, $Payload)
    }
    $Author = [Microsoft.Deployment.WindowsInstaller.Database]::new($Source, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::CreateDirect)
    try {
      $Author.Execute('CREATE TABLE `Property` (`Property` CHAR(72) NOT NULL, `Value` CHAR(0) PRIMARY KEY `Property`)', [object[]]@())
      $Author.Execute("INSERT INTO Property (Property, Value) VALUES ('ProductName', 'Managed MSI resize fixture')", [object[]]@())
      Add-TestNativeMsiStream -Database $Author -Name 'Target' -Path $Original
      Add-TestNativeMsiStream -Database $Author -Name 'Keep' -Path $Keep
      $Author.Commit()
    } finally { $Author.Dispose() }
    if ($SectorSize) {
      $OriginalContainer = Join-Path $CasePath 'authored.msi'
      [IO.File]::Move($Source, $OriginalContainer)
      [Dumplings.Tests.CompoundStorage]::Copy($OriginalContainer, $Source, $SectorSize)
    }
    $SourceHash = (Get-FileHash -LiteralPath $Source).Hash
    $null = Copy-MsiWithStreamReplacement $Source -Name 'Target' -ReplacementPath $Replacement -DestinationPath $Output -WarningAction SilentlyContinue
    if ($FinalSize -ge 65536) {
      $Headers = foreach ($File in $Source, $Output) {
        $Header = [byte[]]::new(512)
        $Stream = [IO.File]::OpenRead($File)
        try { $Stream.ReadExactly($Header) } finally { $Stream.Dispose() }
        , $Header
      }
      [BitConverter]::ToUInt32($Headers[1], 44) | Should -BeGreaterThan ([BitConverter]::ToUInt32($Headers[0], 44))
      if ($SectorSize -eq 512 -and $FinalSize -gt 7MB) { [BitConverter]::ToUInt32($Headers[1], 72) | Should -BeGreaterThan 0 }
      if ($SectorSize -eq 512 -and $FinalSize -gt 15MB) { [BitConverter]::ToUInt32($Headers[1], 72) | Should -BeGreaterThan 1 }
    }
    foreach ($File in @(@{ Path = $Source; Target = $Original }, @{ Path = $Output; Target = $Replacement })) {
      $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($File.Path, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
      try {
        foreach ($Item in @(@{ Name = 'Target'; Path = $File.Target }, @{ Name = 'Keep'; Path = $Keep })) {
          $Actual = Get-TestNativeMsiWriteStreamHash $Database $Item.Name
          $Actual.Length | Should -Be (Get-Item -LiteralPath $Item.Path).Length
          $Actual.Hash | Should -BeExactly (Get-FileHash -LiteralPath $Item.Path).Hash
        }
        $Rows = $Database.ExecuteStringQuery('SELECT `Value` FROM `Property`', [object[]]@())
        @($Rows) | Should -BeExactly @('Managed MSI resize fixture')
      } finally { $Database.Dispose() }
    }
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $SourceHash
  }

  It 'appends sectors addressed through the existing DIFAT in a pinned v3 database' {
    $Source = Resolve-DumplingsTestFixturePath (Resolve-DumplingsTestFixtureCatalogPath 'Cisco.NetworkRecordingPlayer.x86.msi')
    if (!(Test-Path -LiteralPath $Source -PathType Leaf)) { Set-ItResult -Skipped -Because "Missing offline fixture: $Source"; return }
    $Pin = 'BBA842EA1B003EA134F5F113C9C74DBF729AA0CC0EC3617E9673380DA92B5175'
    (Get-DumplingsTestFixtureHash -Path $Source) | Should -BeExactly $Pin
    $Output = Join-Path $TestDrive 'difat-output.msi'
    $Replacement = Join-Path $TestDrive 'difat-replacement.bin'
    $Payload = [byte[]]::new(7606)
    [Random]::new(78).NextBytes($Payload)
    [IO.File]::WriteAllBytes($Replacement, $Payload)
    $Target = 'Binary.NewBinary10'
    $KeepName = 'Binary.NewBinary11'
    $null = Copy-MsiWithStreamReplacement $Source -Name $Target -ReplacementPath $Replacement -DestinationPath $Output -WarningAction SilentlyContinue
    $InputLength = (Get-Item -LiteralPath $Source).Length
    (Get-Item -LiteralPath $Output).Length | Should -BeGreaterThan $InputLength
    $InputLength / 512 - 1 | Should -BeGreaterThan (109 * 128)
    $SourceHeader, $OutputHeader = foreach ($FilePath in $Source, $Output) {
      $Header = [byte[]]::new(512)
      $FileStream = [IO.File]::OpenRead($FilePath)
      try { $FileStream.ReadExactly($Header) } finally { $FileStream.Dispose() }
      , $Header
    }
    [BitConverter]::ToUInt16($SourceHeader, 26) | Should -Be 3
    [BitConverter]::ToUInt32($SourceHeader, 72) | Should -BeGreaterThan 0
    [Convert]::ToHexString($OutputHeader) | Should -BeExactly ([Convert]::ToHexString($SourceHeader))
    $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Source, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
    try {
      (Get-TestNativeMsiWriteStreamHash $Database $Target).Length | Should -Be 4534
      $KeepHash = (Get-TestNativeMsiWriteStreamHash $Database $KeepName).Hash
    } finally { $Database.Dispose() }
    $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Output, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
    try {
      $Actual = Get-TestNativeMsiWriteStreamHash $Database $Target
      $Actual.Length | Should -Be $Payload.Length
      $Actual.Hash | Should -BeExactly (Get-FileHash -LiteralPath $Replacement).Hash
      (Get-TestNativeMsiWriteStreamHash $Database $KeepName).Hash | Should -BeExactly $KeepHash
    } finally { $Database.Dispose() }
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Pin
  }
}

Describe 'Structural MST and MSP catalog' {
  It 'accepts a synthetic MST root without routing it as a base database' {
    $Member = New-TestMsiTableDataMember
    $Transform = [guid]'000c1082-0000-0000-c000-000000000046'
    $Transform.ToByteArray().CopyTo($Member.Bytes, 1024 + 80)
    $Stream = [IO.MemoryStream]::new($Member.Bytes, $false)
    try {
      $Stream.Position = 7
      $Catalog = Get-MsiPatchCatalog $Stream
      $Catalog.Status | Should -BeExactly 'Complete' -Because $Catalog.Diagnostic
      $Catalog.Kind | Should -BeExactly 'MST'
      $Catalog.RootClsid | Should -Be $Transform
      $Catalog.Entries.Where({ $_.Name -ceq 'Sample' })[0].Kind | Should -BeExactly 'TableStream'
      $Catalog.TransformsApplied | Should -BeFalse
      $Catalog.PatchApplied | Should -BeFalse
      $Stream.Position | Should -Be 7
      (Get-MsiTableData $Stream -Table Sample).Reason | Should -BeExactly 'NotMsi'
    } finally { $Stream.Dispose() }
  }

  It 'rejects a base MSI and returns no partial catalog on a read-budget failure' {
    $Member = New-TestMsiTableDataMember
    $Stream = [IO.MemoryStream]::new($Member.Bytes, $false)
    try {
      (Get-MsiPatchCatalog $Stream).Reason | Should -BeExactly 'NotMstOrMsp'
      $Limited = Get-MsiPatchCatalog $Stream -MaximumReadBytes 512
      $Limited.Reason | Should -BeExactly 'LimitExceeded'
      $Limited.Entries | Should -BeNullOrEmpty
    } finally { $Stream.Dispose() }
  }

  It 'lists transform substorages and a cabinet stream from the pinned Macrobond patch' {
    $Path = Resolve-DumplingsTestFixturePath (Resolve-DumplingsTestFixtureCatalogPath 'Patch-1.33.107.0-release.x64.msp')
    if (!(Test-Path -LiteralPath $Path -PathType Leaf)) { Set-ItResult -Skipped -Because "Missing offline fixture: $Path"; return }
    (Get-DumplingsTestFixtureHash -Path $Path) | Should -BeExactly '09D196DE9C663EB72080D4A8AD266065CEF84729C2F9937A059B680CF5345DEE'
    $Stream = [IO.File]::OpenRead($Path)
    try {
      $Stream.Position = 126
      $Catalog = Get-MsiPatchCatalog -Stream $Stream
      $Catalog.Status | Should -BeExactly 'Complete' -Because $Catalog.Diagnostic
      $Catalog.Kind | Should -BeExactly 'MSP'
      $Catalog.EvidenceOnly | Should -BeTrue
      $Catalog.PatchApplied | Should -BeFalse
      $Catalog.BytesRead | Should -BeLessThan 1MB
      $Stream.Position | Should -Be 126
      $Cab = $Catalog.Entries.Where({ $_.ParentId -eq 0 -and $_.Name -ceq 'RTM.cab' })[0]
      $Cab.Kind | Should -BeExactly 'Stream'
      $Cab.Length | Should -Be 24951786
      $Transforms = $Catalog.Entries.Where({ $_.ParentId -eq 0 -and $_.Kind -ceq 'TransformStorage' })
      @($Transforms.Name | Sort-Object) | Should -BeExactly @('#RTM.1', 'RTM.1')
      $Transform = $Transforms.Where({ $_.Name -ceq 'RTM.1' })[0]
      $Property = $Catalog.Entries.Where({ $_.ParentId -eq $Transform.Id -and $_.Name -ceq 'Property' })[0]
      $Property.Kind | Should -BeExactly 'TableStream'
      $Property.Length | Should -Be 24
    } finally { $Stream.Dispose() }
  }
}
