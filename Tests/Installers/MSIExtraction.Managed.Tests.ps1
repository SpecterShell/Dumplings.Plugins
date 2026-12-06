#Requires -Version 7.4
# SPDX-License-Identifier: MIT

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiTableDataFixture.ps1')
  . (Join-Path $PSScriptRoot '../Support/CabinetFixture.ps1')
  $Plugins = Join-Path $Script:DumplingsPluginRoot 'Plugins'
  Import-Module (Join-Path $Plugins 'Installer.Toolkit/Libraries/Infrastructure/Runtime.psm1') -Global -ErrorAction Stop
  Import-Module (Join-Path $Plugins 'Installer.Toolkit/Libraries/Infrastructure/Binary.psm1') -Global -ErrorAction Stop
  Import-Module (Join-Path $Plugins 'Installer.Toolkit/Libraries/Infrastructure/FileSystem.psm1') -Global -ErrorAction Stop
  Import-Module (Join-Path $Plugins 'Installer.Toolkit/Libraries/Infrastructure/Cabinet.psm1') -Global -ErrorAction Stop
  Import-Module (Join-Path $Plugins 'Installer.MSI/Libraries/Installers/MSIExtraction.psm1') -ErrorAction Stop

  function New-MsiExtractionFixture {
    param(
      [string]$Root,
      [string]$TargetDir = 'LONGDI~1|Long Directory:SRC~1|Source Directory',
      [string]$DirectoryParent = 'TARGETDIR',
      [string]$FileName = 'FIRST~1.DAT|First payload.dat',
      [string]$CabinetName = 'd.cab',
      [string]$ExternalMember = 'f2',
      [int]$WordCount = 1,
      [int]$FirstLast = 2,
      [int]$SecondLast = 4,
      [int]$FirstSize = 1,
      [int]$FirstAttributes = 0x4000,
      [int]$Compression = 1,
      [int]$CabinetFlags = 0,
      [string]$MediaSource,
      [guid]$Clsid = '000c1084-0000-0000-c000-000000000046'
    )
    $null = [IO.Directory]::CreateDirectory($Root)
    # The shared summary reader requires a code page (VT_I2) alongside PID_WORDCOUNT (VT_I4).
    $Summary = [byte[]]::new(88)
    Set-TestMsiTableDataUInt $Summary 0 0xfffe 2
    Set-TestMsiTableDataUInt $Summary 24 1 4
    ([guid]'f29f85e0-4ff9-1068-ab91-08002b27b3d9').ToByteArray().CopyTo($Summary, 28)
    Set-TestMsiTableDataUInt $Summary 44 48 4
    Set-TestMsiTableDataUInt $Summary 48 40 4
    Set-TestMsiTableDataUInt $Summary 52 2 4
    Set-TestMsiTableDataUInt $Summary 56 1 4
    Set-TestMsiTableDataUInt $Summary 60 24 4
    Set-TestMsiTableDataUInt $Summary 64 15 4
    Set-TestMsiTableDataUInt $Summary 68 32 4
    Set-TestMsiTableDataUInt $Summary 72 2 4
    Set-TestMsiTableDataUInt $Summary 76 1252 2
    Set-TestMsiTableDataUInt $Summary 80 3 4
    Set-TestMsiTableDataUInt $Summary 84 $WordCount 4
    $Embedded = New-TestCabinet -Folders @(@{ Compression = 0; Blocks = @(@{ Data = [byte[]]@(65); ExpandedLength = 1 }) }) -Files @(
      @{ Name = 'F1'; Length = 1; Offset = 0; Folder = 0 }
    )
    # A single final fixed-Huffman block containing 'B'. Unsupported compression cases reuse its directory.
    $Block = New-TestCabinetFixedBlock -LongCopies 0 -Literals ([byte[]]@(66))
    $External = New-TestCabinet -Folders @(@{ Compression = $Compression; Blocks = @(@{ Data = $Block; ExpandedLength = 1 }) }) -Files @(
      @{ Name = $ExternalMember; Length = 1; Offset = 0; Folder = 0 }
    )
    Set-TestMsiTableDataUInt $External.Bytes 30 $CabinetFlags 2
    [IO.File]::WriteAllBytes((Join-Path $Root 'd.cab'), $External.Bytes)

    $Columns = [ordered]@{
      Directory = [ordered]@{ Directory = 0x2D48; Directory_Parent = 0x1D48; DefaultDir = 0x0DFF }
      Component = [ordered]@{ Component = 0x2D48; Directory_ = 0x0D48 }
      File      = [ordered]@{ File = 0x2D48; Component_ = 0x0D48; FileName = 0x0DFF; FileSize = 0x0104; Attributes = 0x1102; Sequence = 0x0102 }
      Media     = [ordered]@{ DiskId = 0x2102; LastSequence = 0x0102; Cabinet = 0x1DFF; Source = 0x1D48 }
    }
    $LooseAttributes = if ($WordCount -band 2) { 0x2000 }
    $Rows = @{
      Directory = @(@('TARGETDIR', $null, 'SourceDir'), @('D', $DirectoryParent, $TargetDir), @('X', 'D', '.'))
      Component = , @('C', 'X')
      File      = @(
        @('F1', 'C', $FileName, $FirstSize, $FirstAttributes, 2),
        @('F2', 'C', 'Second.dat', 1, 0x4000, 3),
        @('F3', 'C', 'LOOSE~1.DAT|Loose payload.dat', 1, $LooseAttributes, 4)
      )
      Media     = @(@(2, $SecondLast, $CabinetName, $MediaSource), @(1, $FirstLast, '#e.cab', $null))
    }
    $Schema = [Collections.Generic.List[object]]::new()
    $Strings = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($Table in $Columns.Keys) {
      $null = $Strings.Add($Table)
      $Ordinal = 0
      foreach ($Column in $Columns[$Table].GetEnumerator()) {
        $null = $Strings.Add($Column.Key)
        $Schema.Add(@($Table, ++$Ordinal, $Column.Key, $Column.Value))
      }
      foreach ($Row in $Rows[$Table]) {
        foreach ($Cell in $Row) { if ($Cell -is [string] -and $Cell) { $null = $Strings.Add($Cell) } }
      }
    }
    $Catalog = New-TestMsiTableDataCatalog -Names @($Columns.Keys) -ColumnRows $Schema.ToArray() -Strings @($Strings | Sort-Object -CaseSensitive)
    $Streams = [ordered]@{
      '_StringPool' = $Catalog.Pool; '_StringData' = $Catalog.StringData
      '_Tables' = $Catalog.Tables; '_Columns' = $Catalog.Columns
    }
    foreach ($Table in $Columns.Keys) {
      $Memory = [IO.MemoryStream]::new()
      $Writer = [IO.BinaryWriter]::new($Memory)
      try {
        $Col = 0
        foreach ($Type in $Columns[$Table].Values) {
          foreach ($Row in $Rows[$Table]) {
            $Cell = $Row[$Col]
            if (($Type -band 0xFF) -eq 4) { $Writer.Write([uint32](0x80000000L + $Cell)) }
            elseif (!$Cell) { $Writer.Write([uint16]0) }
            elseif ($Type -band 0x0800) { $Writer.Write([uint16]$Catalog.Ids[$Cell]) }
            else { $Writer.Write([uint16](0x8000 + $Cell)) }
          }
          $Col++
        }
        $Streams.Add($Table, $Memory.ToArray())
      } finally { $Writer.Dispose() }
    }
    $Streams.Add(([char]5 + 'SummaryInformation'), $Summary)
    $Slot = 0
    $Entries = @(
      @{ Name = 'Root Entry'; Start = 5; Size = 1536 }
      foreach ($Entry in $Streams.GetEnumerator()) {
        @{ Name = $Entry.Key; Start = $Slot; Data = $Entry.Value; LiteralName = ($Entry.Key[0] -eq [char]5) }
        $Slot += [int][Math]::Ceiling($Entry.Value.Length / 64)
      }
      @{ Name = 'e.cab'; Start = 15; Size = 4096; NonTable = $true }
    )
    if ($Slot -gt 24) { throw 'Synthetic MSI exceeds the three-sector mini-stream.' }
    $Member = New-TestMsiTableDataCompoundMember -Entries $Entries
    # Extend the fixture builder's mini-stream by one FAT sector and use its second regular stream for the CAB.
    Set-TestMsiTableDataUInt $Member.Bytes (512 + 6 * 4) 7 4
    Set-TestMsiTableDataUInt $Member.Bytes (512 + 7 * 4) 4294967294 4
    foreach ($Entry in $Entries) {
      if ($Entry.ContainsKey('Data')) { $Entry.Data.CopyTo($Member.Bytes, 3072 + 64 * $Entry.Start) }
    }
    $Embedded.Bytes.CopyTo($Member.Bytes, 8192)
    $Clsid.ToByteArray().CopyTo($Member.Bytes, $Member.RootClsidOffset)
    $Path = Join-Path $Root 'sample.msi'
    [IO.File]::WriteAllBytes($Path, $Member.Bytes)
    $LooseRoot = if ($WordCount -band 2) { $Root }
    else { Join-Path $Root (($WordCount -band 1) ? 'SRC~1' : 'Source Directory') }
    $null = [IO.Directory]::CreateDirectory($LooseRoot)
    $LooseName = ($WordCount -band 1) ? 'LOOSE~1.DAT' : 'Loose payload.dat'
    [IO.File]::WriteAllText((Join-Path $LooseRoot $LooseName), 'C')
    return $Path
  }
}

Describe 'Portable MSI extraction' {
  BeforeEach {
    $SourceRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString())
    $Output = Join-Path $SourceRoot 'out[1]'
  }

  It 'maps stored and MSZIP cabinets and short loose source names to long target paths across sorted media' {
    $Path = New-MsiExtractionFixture -Root $SourceRoot
    $Files = @(Expand-MsiManagedInstaller $Path $Output -CollisionAction Error)
    $Files.Count | Should -Be 3
    ($Files | ForEach-Object { [IO.Path]::GetRelativePath($Output, $_).Replace('\', '/') }) -join ',' |
      Should -BeExactly 'Long Directory/First payload.dat,Long Directory/Second.dat,Long Directory/Loose payload.dat'
    ($Files | ForEach-Object { [IO.File]::ReadAllText($_) }) -join '' | Should -BeExactly 'ABC'
  }

  It 'takes loose files from the MSI directory when the source image is compressed' {
    $Path = New-MsiExtractionFixture -Root $SourceRoot -WordCount 2 -FirstAttributes 0
    $Files = @(Expand-MsiManagedInstaller $Path $Output -Name 'Long Directory/Loose*' -CollisionAction Error)
    $Files.Count | Should -Be 1
    [IO.File]::ReadAllText($Files[0]) | Should -BeExactly 'C'
    [IO.File]::ReadAllText((Expand-MsiManagedInstaller $Path $Output -Name 'First*' -CollisionAction Error)) |
      Should -BeExactly 'A'
  }

  It 'does not need unselected external media for a name match or empty selection' {
    $Path = New-MsiExtractionFixture -Root $SourceRoot
    [IO.File]::Delete((Join-Path $SourceRoot 'd.cab'))
    @(Expand-MsiManagedInstaller $Path $Output -Name 'not-present' -CollisionAction Error).Count | Should -Be 0
    $Output | Should -Not -Exist
    [IO.File]::ReadAllText((Expand-MsiManagedInstaller $Path $Output -Name 'First*' -CollisionAction Error)) | Should -BeExactly 'A'
    { Expand-MsiManagedInstaller $Path $Output -Name 'Second*' -CollisionAction Error } | Should -Throw '*d.cab*'
  }

  It 'uses the shared error, skip, rename and overwrite collision actions' {
    $Path = New-MsiExtractionFixture -Root $SourceRoot
    $ArgsForExtract = @{ Path = $Path; Destination = $Output; Name = 'First*' }
    $Original = Expand-MsiManagedInstaller @ArgsForExtract -CollisionAction Error
    [IO.File]::WriteAllText($Original, 'original')
    { Expand-MsiManagedInstaller @ArgsForExtract -CollisionAction Error } | Should -Throw '*already exists*'
    @(Expand-MsiManagedInstaller @ArgsForExtract -CollisionAction Skip).Count | Should -Be 0
    $Renamed = Expand-MsiManagedInstaller @ArgsForExtract -CollisionAction Rename
    [IO.Path]::GetFileName($Renamed) | Should -BeExactly 'First payload (1).dat'
    [IO.File]::ReadAllText($Original) | Should -BeExactly 'original'
    Expand-MsiManagedInstaller @ArgsForExtract -CollisionAction Overwrite | Should -BeExactly $Original
    [IO.File]::ReadAllText($Original) | Should -BeExactly 'A'
  }

  It 'reserves in-package collisions before publishing' {
    $Path = New-MsiExtractionFixture -Root $SourceRoot -FileName 'Second.dat'
    { Expand-MsiManagedInstaller $Path $Output -CollisionAction Error } | Should -Throw '*already exists*'
    $Output | Should -Not -Exist
    $Files = @(Expand-MsiManagedInstaller $Path $Output -CollisionAction Rename)
    [IO.Path]::GetFileName($Files[1]) | Should -BeExactly 'Second (1).dat'
    [IO.File]::ReadAllText($Files[0]) | Should -BeExactly 'A'
    [IO.File]::ReadAllText($Files[1]) | Should -BeExactly 'B'
    $Other = Join-Path $SourceRoot 'overwrite'
    $Written = @(Expand-MsiManagedInstaller $Path $Other -CollisionAction Overwrite)
    $Written[1] | Should -BeExactly $Written[0]
    [IO.File]::ReadAllText($Written[0]) | Should -BeExactly 'B'
  }

  It 'protects the input database from an authored overwrite' {
    $Path = New-MsiExtractionFixture -Root $SourceRoot -TargetDir '.' -FileName 'sample.msi'
    $OriginalHash = (Get-FileHash -LiteralPath $Path).Hash
    { Expand-MsiManagedInstaller $Path $SourceRoot -Name 'sample.msi' -CollisionAction Overwrite } | Should -Throw '*overwrite source media*'
    (Get-FileHash -LiteralPath $Path).Hash | Should -BeExactly $OriginalHash
  }

  It 'keeps destination data unchanged when a later cabinet is unsupported' {
    $Path = New-MsiExtractionFixture -Root $SourceRoot -Compression 3
    $Parent = Join-Path $Output 'Long Directory'
    $null = [IO.Directory]::CreateDirectory($Parent)
    $Existing = Join-Path $Parent 'First payload.dat'
    [IO.File]::WriteAllText($Existing, 'original')
    { Expand-MsiManagedInstaller $Path $Output -CollisionAction Overwrite } | Should -Throw '*stored and MSZIP*' -ExceptionType ([NotSupportedException])
    [IO.File]::ReadAllText($Existing) | Should -BeExactly 'original'
    @(Get-ChildItem -LiteralPath $Parent).Count | Should -Be 1
  }

  It 'rejects <Case> before publishing' -ForEach @(
    @{ Case = 'filename traversal'; Options = @{ FileName = 'short|../escape' }; Message = '*Unsafe MSI path*' }
    @{ Case = 'a Windows device name'; Options = @{ FileName = 'NUL.bin' }; Message = '*Unsafe MSI path*' }
    @{ Case = 'a directory cycle'; Options = @{ DirectoryParent = 'X' }; Message = '*Cyclic*' }
    @{ Case = 'a missing directory parent'; Options = @{ DirectoryParent = 'Missing' }; Message = '*Missing MSI Directory*' }
    @{ Case = 'external cabinet traversal'; Options = @{ CabinetName = '../d.cab' }; Message = '*Unsafe MSI path*' }
    @{ Case = 'a missing cabinet member'; Options = @{ ExternalMember = 'Second.dat' }; Message = '*member*F2*not found*' }
    @{ Case = 'a cabinet size mismatch'; Options = @{ FirstSize = 2 }; Message = '*File.FileSize*' }
    @{ Case = 'conflicting compression flags'; Options = @{ FirstAttributes = 0x6000 }; Message = '*compression attributes*' }
    @{ Case = 'decreasing disk ranges'; Options = @{ FirstLast = 5 }; Message = '*LastSequence decreases*' }
    @{ Case = 'uncovered file sequences'; Options = @{ SecondLast = 3 }; Message = '*sequence*' }
    @{ Case = 'a linked cabinet'; Options = @{ CabinetFlags = 2 }; Message = '*linked cabinet*' }
    @{ Case = 'redirected patch media'; Options = @{ MediaSource = 'PATCHDIR' }; Message = '*Media.Source*unsupported*' }
    @{ Case = 'an administrative image'; Options = @{ WordCount = 4 }; Message = '*administrative images*' }
    @{ Case = 'a transform storage'; Options = @{ Clsid = '000c1082-0000-0000-c000-000000000046' }; Message = '*not an MST or MSP*' }
    @{ Case = 'a patch storage'; Options = @{ Clsid = '000c1086-0000-0000-c000-000000000046' }; Message = '*not an MST or MSP*' }
  ) {
    $Path = New-MsiExtractionFixture -Root $SourceRoot @Options
    { Expand-MsiManagedInstaller $Path $Output -CollisionAction Error } | Should -Throw $Message
    $Output | Should -Not -Exist
  }

  It 'rejects aggregate output and decoded byte limit violations' {
    $Path = New-MsiExtractionFixture -Root $SourceRoot
    { Expand-MsiManagedInstaller $Path $Output -CollisionAction Error -MaximumExpandedBytes 2 } | Should -Throw '*output limit*'
    $Output | Should -Not -Exist
    $External = New-TestCabinet -Folders @(@{ Compression = 0; Blocks = @(@{ Data = [byte[]]@(88, 66); ExpandedLength = 2 }) }) -Files @(
      @{ Name = 'f2'; Length = 1; Offset = 1; Folder = 0 }
    )
    [IO.File]::WriteAllBytes((Join-Path $SourceRoot 'd.cab'), $External.Bytes)
    { Expand-MsiManagedInstaller $Path $Output -CollisionAction Error -MaximumDecodedBytes 1 } | Should -Throw '*decoded-byte limit*'
    $Output | Should -Not -Exist
  }

  It 'rejects a loose file of the wrong size without publishing other selected files' {
    $Path = New-MsiExtractionFixture -Root $SourceRoot
    [IO.File]::WriteAllText((Join-Path $SourceRoot 'SRC~1/LOOSE~1.DAT'), 'too long')
    { Expand-MsiManagedInstaller $Path $Output -CollisionAction Error } | Should -Throw '*File.FileSize*'
    $Output | Should -Not -Exist
  }

  It 'does not follow a pre-existing destination directory link' {
    $Path = New-MsiExtractionFixture -Root $SourceRoot
    $Outside = [IO.Directory]::CreateDirectory((Join-Path $SourceRoot 'outside')).FullName
    $null = [IO.Directory]::CreateDirectory($Output)
    $Link = Join-Path $Output 'Long Directory'
    if ($IsWindows) { $null = New-Item -ItemType Junction -Path $Link -Target $Outside }
    else { $null = [IO.Directory]::CreateSymbolicLink($Link, $Outside) }
    try {
      { Expand-MsiManagedInstaller $Path $Output -CollisionAction Overwrite } | Should -Throw '*reparse points*'
      @(Get-ChildItem -LiteralPath $Outside).Count | Should -Be 0
    } finally { [IO.Directory]::Delete($Link) }
  }
}

Describe 'Portable MSI real extraction' -Tag RealFixture {
  It 'matches independent native extraction for the pinned ScreenToGif fixture' {
    $Path = Resolve-DumplingsTestFixturePath (Resolve-DumplingsTestFixtureCatalogPath 'ScreenToGif-2.43.2-x64.msi')
    if (!(Test-Path -LiteralPath $Path)) { Set-ItResult -Skipped -Because 'Offline ScreenToGif fixture unavailable.'; return }
    (Get-FileHash -LiteralPath $Path).Hash | Should -BeExactly '37AA0A58DAEAFBB068ED5039D93892399A25568610B63B7D1E6C3F007D10B8CC'
    # Pinned from a static lessmsi extraction, excluding its synthetic SourceDir prefix.
    $Expected = @{
      'gifski.dll'                             = '2985EAAD7C90D326287257615749DC70A6B7E27D9769EACF6E0EC518276F9F11'
      'ScreenToGif.150x150.png'                = '58AE5C8BE494DBC95F0ADC18EDEF6A7DEFB6EEC8510E8F3553D965A3A5E92A1C'
      'ScreenToGif.70x70.png'                  = 'B7CC0B2419103095DBD8F057E0C408373E414C7D0034051DB2F574EB4D5FDA47'
      'ScreenToGif.exe'                        = '70998FA106E48AE83912353F1C40E839939FDB77B4DAFCCEEEDB321FCAEBDDB7'
      'ScreenToGif.visualelementsmanifest.xml' = 'D12FDC0B17ADEFC13B9D8DF8408503D56D563C56807C9154166CF59359A2FCCD'
    }
    $Output = Join-Path $TestDrive 'ScreenToGif'
    $Files = @(Expand-MsiManagedInstaller $Path $Output -CollisionAction Error)
    $Files.Count | Should -Be $Expected.Count
    foreach ($File in $Files) {
      $Item = Get-Item -LiteralPath $File
      $Item.Directory.FullName | Should -BeExactly (Join-Path $Output 'ProgramFiles64Folder/ScreenToGif')
      (Get-FileHash -LiteralPath $File).Hash | Should -BeExactly $Expected[$Item.Name]
    }
  }
}
