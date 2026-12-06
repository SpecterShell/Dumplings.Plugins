#Requires -Version 7.4
# SPDX-License-Identifier: MIT

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
  . (Join-Path $PSScriptRoot '../Support/CabinetFixture.ps1')
  $Infrastructure = Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.Toolkit/Libraries/Infrastructure'
  foreach ($Name in 'Runtime', 'FileSystem', 'Binary', 'Cabinet') {
    Import-Module (Join-Path $Infrastructure "$Name.psm1") -ErrorAction Stop
  }

  function New-TestCabinetStoredPair {
    New-TestCabinet -Folders @(
      @{ Compression = 0; Blocks = @(@{ Data = [byte[]]@(1, 2, 3, 4, 5); ExpandedLength = 5 }) }
      @{ Compression = 0; Blocks = @(@{ Data = [byte[]]@(9, 8, 7); ExpandedLength = 3 }) }
    ) -Files @(
      @{ Name = 'first.bin'; Length = 5; Offset = 0; Folder = 0 }
      @{ Name = 'second.bin'; Length = 3; Offset = 0; Folder = 1 }
    )
  }

  function Set-TestCabinetUInt ([byte[]]$Bytes, [int]$Offset, [uint32]$Value, [int]$Width) {
    [Array]::Copy([BitConverter]::GetBytes($Value), 0, $Bytes, $Offset, $Width)
  }

  function Get-TestCabinetHash ([byte[]]$Bytes) {
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Bytes))
  }
}

Describe 'Portable single-cabinet catalog and extraction' {
  BeforeEach {
    Mock Import-CabinetDependency -ModuleName Cabinet { throw 'Portable cases must not load the native CAB decoder.' }
    $Root = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName
    $Path = Join-Path $Root 'fixture.cab'
    $Output = Join-Path $Root 'output'
  }

  It 'enumerates and extracts stored entries with reserve areas, UTF-8 paths and an empty file' {
    $UnicodeName = 'dir/Caf' + [char]0xE9 + '.txt'
    $Data = [Text.Encoding]::ASCII.GetBytes('firstsecond!')
    $Fixture = New-TestCabinet -HeaderReserve @(6, 7, 8) -FolderReserve @(9, 10) -DataReserve @(4, 5, 6) -Folders @(
      @{ Compression = 0; Blocks = @(@{ Data = $Data; ExpandedLength = $Data.Length }) }
    ) -Files @(
      @{ Name = '\root.bin'; Length = 5; Offset = 0; Folder = 0 }
      @{ Name = $UnicodeName; Length = 7; Offset = 5; Folder = 0; Utf8 = $true }
      @{ Name = 'empty.bin'; Length = 0; Offset = 12; Folder = 0 }
    )
    [IO.File]::WriteAllBytes($Path, $Fixture.Bytes)
    $Catalog = @(Get-CabinetEntry -Path $Path -MaximumEntries 3)
    $Catalog.SourceName | Should -BeExactly @('\root.bin', $UnicodeName, 'empty.bin')
    $Catalog.FullName | Should -BeExactly @('root.bin', $UnicodeName.Replace('/', '\'), 'empty.bin')
    ($Catalog | ForEach-Object Length) | Should -Be @(5, 7, 0)

    $Files = @(Export-CabinetEntry -Path $Path -DestinationPath $Output -CollisionAction Error -MaximumExpandedBytes 12)
    $Files.Count | Should -Be 3
    [IO.File]::ReadAllText((Join-Path $Output 'root.bin')) | Should -BeExactly 'first'
    [IO.File]::ReadAllText((Join-Path $Output $UnicodeName)) | Should -BeExactly 'second!'
    (Get-Item -LiteralPath (Join-Path $Output 'empty.bin')).Length | Should -Be 0
  }

  It 'uses the preceding 32 KiB history at maximum distance and copies a file spanning three blocks' {
    $Fixture = New-TestCabinetWithMsZipHistory
    [IO.File]::WriteAllBytes($Path, $Fixture.Cabinet.Bytes)
    $Expected = [byte[]]$Fixture.Payload[$Fixture.PrefixLength..($Fixture.Payload.Length - 1)]
    $Files = @(Export-CabinetEntry -Path $Path -DestinationPath $Output -Name 'spanning.bin' -CollisionAction Error `
        -MaximumExpandedBytes $Expected.Length -MaximumDecodedBytes $Fixture.Payload.Length)
    $Files.Count | Should -Be 1
    (Get-Item -LiteralPath $Files[0]).Length | Should -Be $Expected.Length
    (Get-FileHash -LiteralPath $Files[0]).Hash | Should -BeExactly (Get-TestCabinetHash $Expected)
    Test-Path -LiteralPath (Join-Path $Output 'prefix.bin') | Should -BeFalse
  }

  It 'checks a supplied checksum independently of data bounds and content' {
    $Fixture = New-TestCabinetStoredPair
    [IO.File]::WriteAllBytes($Path, $Fixture.Bytes)
    $Clean = Export-CabinetEntry -Path $Path -DestinationPath $Output -Name 'first.bin' -CollisionAction Error
    (Get-FileHash -LiteralPath $Clean).Hash | Should -BeExactly (Get-TestCabinetHash ([byte[]]@(1, 2, 3, 4, 5)))

    $At = $Fixture.BlockOffsets[0][0]
    $Checksum = [BitConverter]::ToUInt32($Fixture.Bytes, $At)
    $Checksum | Should -Not -Be 0
    Set-TestCabinetUInt $Fixture.Bytes $At ($Checksum -bxor 0x80000000u) 4
    [IO.File]::WriteAllBytes($Path, $Fixture.Bytes)
    (Get-CabinetEntry -Path $Path).SourceName | Should -BeExactly @('first.bin', 'second.bin')
    $Rejected = Join-Path $Root 'bad-checksum'
    { Export-CabinetEntry -Path $Path -DestinationPath $Rejected -Name 'first.bin' -CollisionAction Error } |
      Should -Throw '*checksum does not match*'
    Test-Path -LiteralPath (Join-Path $Rejected 'first.bin') | Should -BeFalse
    Should -Invoke Import-CabinetDependency -ModuleName Cabinet -Times 0 -Exactly
  }

  It 'does not decode an unrelated folder, and leaves no new or replaced output when both are selected' {
    $Fixture = New-TestCabinetStoredPair
    $At = $Fixture.BlockOffsets[1][0] + 8
    $Fixture.Bytes[$At] = $Fixture.Bytes[$At] -bxor 0x40
    [IO.File]::WriteAllBytes($Path, $Fixture.Bytes)
    (Get-CabinetEntry -Path $Path).SourceName | Should -BeExactly @('first.bin', 'second.bin')
    $First = Join-Path $Root 'first-output.bin'
    $Second = Join-Path $Root 'second-output.bin'
    $Selection = @(
      @{ SourceName = 'first.bin'; DestinationPath = $First; Length = 5 }
      @{ SourceName = 'second.bin'; DestinationPath = $Second; Length = 3 }
    )
    Export-CabinetSelection -Path $Path -Selection @($Selection[0]) | Should -BeExactly $First
    (Get-FileHash -LiteralPath $First).Hash | Should -BeExactly (Get-TestCabinetHash ([byte[]]@(1, 2, 3, 4, 5)))
    [IO.File]::WriteAllText($First, 'preexisting')
    $Cache = (New-Item -ItemType Directory -Path (Join-Path $Root 'staging-cache')).FullName
    $Previous = Get-Variable -Name DumplingsCache -Scope Global -ErrorAction Ignore
    $PreviousValue = $Previous.Value
    try {
      $Global:DumplingsCache = $Cache
      { Export-CabinetSelection -Path $Path -Selection $Selection } | Should -Throw '*checksum*'
    } finally {
      if ($null -ne $Previous) { $Global:DumplingsCache = $PreviousValue }
      else { Remove-Variable -Name DumplingsCache -Scope Global -ErrorAction Ignore }
    }
    [IO.File]::ReadAllText($First) | Should -BeExactly 'preexisting'
    Test-Path -LiteralPath $Second | Should -BeFalse
    @(Get-ChildItem -LiteralPath $Cache -Force).Count | Should -Be 0
  }

  It 'rejects a truncated raw deflate stream even if it has emitted the declared bytes' {
    $Block = New-TestCabinetFixedBlock -Literals ([Text.Encoding]::ASCII.GetBytes('ABC')) -MissingEnd
    $Fixture = New-TestCabinet -Folders @(@{
        Compression = 1; Blocks = @(@{ Data = $Block; ExpandedLength = 3 })
      }) -Files @(@{ Name = 'abc.bin'; Length = 3; Offset = 0; Folder = 0 })
    [IO.File]::WriteAllBytes($Path, $Fixture.Bytes)
    (Get-CabinetEntry -Path $Path).Length | Should -Be 3
    { Export-CabinetEntry -Path $Path -DestinationPath $Output -CollisionAction Error } | Should -Throw '*MSZIP data is truncated*'
    Test-Path -LiteralPath (Join-Path $Output 'abc.bin') | Should -BeFalse
  }

  It 'rejects malformed <Scenario> before returning catalog entries' -ForEach @(
    @{ Scenario = 'file count'; Mutation = 'Count' }
    @{ Scenario = 'folder index'; Mutation = 'Folder' }
    @{ Scenario = 'uncompressed file range'; Mutation = 'Offset' }
    @{ Scenario = 'cabinet truncation'; Mutation = 'Truncated' }
  ) {
    $Fixture = New-TestCabinetStoredPair
    switch ($Mutation) {
      Count { Set-TestCabinetUInt $Fixture.Bytes 28 4096 2 }
      Folder { Set-TestCabinetUInt $Fixture.Bytes ($Fixture.FileOffsets[0] + 8) 2 2 }
      Offset { Set-TestCabinetUInt $Fixture.Bytes ($Fixture.FileOffsets[0] + 4) 32767 4 }
      Truncated { $Fixture.Bytes = [byte[]]$Fixture.Bytes[0..($Fixture.Bytes.Length - 2)] }
    }
    [IO.File]::WriteAllBytes($Path, $Fixture.Bytes)
    $Entries = [Collections.Generic.List[object]]::new()
    { Get-CabinetEntry -Path $Path | ForEach-Object { $Entries.Add($_) } } | Should -Throw
    $Entries.Count | Should -Be 0
  }

  It 'rejects <Scenario> during decode and leaves no output' -ForEach @(
    @{ Scenario = 'malformed CFDATA bounds'; Mutation = 'DataLength' }
    @{ Scenario = 'a file offset beyond actual decoded data'; Mutation = 'FileOffset' }
  ) {
    $Fixture = New-TestCabinetStoredPair
    if ($Mutation -ceq 'DataLength') {
      Set-TestCabinetUInt $Fixture.Bytes ($Fixture.BlockOffsets[1][0] + 4) 11 2
    } else {
      Set-TestCabinetUInt $Fixture.Bytes ($Fixture.FileOffsets[1] + 4) 1 4
    }
    [IO.File]::WriteAllBytes($Path, $Fixture.Bytes)
    { Export-CabinetEntry -Path $Path -DestinationPath $Output -Name 'second.bin' -CollisionAction Error } | Should -Throw
    Test-Path -LiteralPath (Join-Path $Output 'second.bin') | Should -BeFalse
  }

  It 'keeps the logical selection count independent of the catalog count' {
    $Fixture = New-TestCabinetStoredPair
    [IO.File]::WriteAllBytes($Path, $Fixture.Bytes)
    $Saved = Join-Path $Output 'only.bin'
    $Selection = @(@{ SourceName = 'second.bin'; DestinationPath = $Saved; Length = 3 })

    { Export-CabinetSelection -Path $Path -Selection $Selection -MaximumEntries 1 -MaximumCatalogEntries 1 } |
      Should -Throw '*catalog exceeds*'
    Test-Path -LiteralPath $Saved | Should -BeFalse
    Export-CabinetSelection -Path $Path -Selection $Selection -MaximumEntries 1 | Should -BeExactly $Saved
    (Get-FileHash -LiteralPath $Saved).Hash | Should -BeExactly (Get-TestCabinetHash ([byte[]]@(9, 8, 7)))
  }

  It 'enforces catalog, selection and expanded output limits and charges repeated source aliases separately' {
    $Fixture = New-TestCabinetStoredPair
    [IO.File]::WriteAllBytes($Path, $Fixture.Bytes)
    { Get-CabinetEntry -Path $Path -MaximumEntries 1 } | Should -Throw
    { Export-CabinetEntry -Path $Path -DestinationPath $Output -Name 'first.bin' -MaximumEntries 1 -CollisionAction Error } | Should -Throw
    $Selection = @(
      @{ SourceName = 'second.bin'; DestinationPath = (Join-Path $Output 'one.bin'); Length = 3 }
      @{ SourceName = 'second.bin'; DestinationPath = (Join-Path $Output 'two.bin'); Length = 3 }
    )
    { Export-CabinetSelection -Path $Path -Selection $Selection -MaximumEntries 1 } | Should -Throw
    { Export-CabinetSelection -Path $Path -Selection $Selection -MaximumExpandedBytes 5 } | Should -Throw
    { Export-CabinetEntry -Path $Path -DestinationPath $Output -CollisionAction Error -MaximumExpandedBytes 7 } | Should -Throw
    foreach ($Item in $Selection) { Test-Path -LiteralPath $Item.DestinationPath | Should -BeFalse }
    $Files = @(Export-CabinetSelection -Path $Path -Selection $Selection -MaximumExpandedBytes 6)
    $Files | Should -BeExactly $Selection.DestinationPath
    foreach ($File in $Files) {
      (Get-FileHash -LiteralPath $File).Hash | Should -BeExactly (Get-TestCabinetHash ([byte[]]@(9, 8, 7)))
    }
  }

  It 'charges skipped folder data to the decoded limit without charging it to selected output' {
    $PrefixLength = 32KB
    $SelectedLength = 3
    $Fixture = New-TestCabinet -Folders @(@{
        Compression = 0; Blocks = @(
          @{ Data = [byte[]]::new($PrefixLength); ExpandedLength = $PrefixLength }
          @{ Data = [byte[]]@(7, 8, 9); ExpandedLength = $SelectedLength }
        )
      }) -Files @(
      @{ Name = 'prefix.bin'; Length = $PrefixLength; Offset = 0; Folder = 0 }
      @{ Name = 'selected.bin'; Length = $SelectedLength; Offset = $PrefixLength; Folder = 0 }
    )
    [IO.File]::WriteAllBytes($Path, $Fixture.Bytes)
    $DecodedLength = $PrefixLength + $SelectedLength
    $Saved = Join-Path $Output 'selected.bin'
    $Selection = @(@{ SourceName = 'selected.bin'; DestinationPath = $Saved; Length = $SelectedLength })
    { Export-CabinetSelection -Path $Path -Selection $Selection -MaximumExpandedBytes $SelectedLength -MaximumDecodedBytes ($DecodedLength - 1) } |
      Should -Throw '*decoded-byte limit*'
    { Export-CabinetSelection -Path $Path -Selection $Selection -MaximumExpandedBytes ($SelectedLength - 1) -MaximumDecodedBytes $DecodedLength } |
      Should -Throw '*output limit*'
    Test-Path -LiteralPath $Saved | Should -BeFalse
    Export-CabinetSelection -Path $Path -Selection $Selection -MaximumExpandedBytes $SelectedLength -MaximumDecodedBytes $DecodedLength |
      Should -BeExactly $Saved
    (Get-FileHash -LiteralPath $Saved).Hash | Should -BeExactly (Get-TestCabinetHash ([byte[]]@(7, 8, 9)))
  }
}

Describe 'Managed cabinet caller-owned streams' {
  BeforeAll {
    if (!('Dumplings.InstallerInfrastructure.ManagedCabinet' -as [type])) {
      $Source = Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.Toolkit/Source/Managed/InstallerInfrastructure/ManagedCabinet.cs'
      Add-Type -LiteralPath $Source -ErrorAction Stop
    }
  }

  It 'restores a nonzero position and leaves the input open after both successful operations' {
    $Fixture = New-TestCabinetStoredPair
    $Stream = [IO.MemoryStream]::new($Fixture.Bytes, $false)
    $Out = Join-Path $TestDrive 'owned-input.bin'
    $Map = [Collections.Generic.Dictionary[string, string]]::new()
    $Map.Add('second.bin', $Out)
    try {
      $Stream.Position = 37
      $Catalog = [Dumplings.InstallerInfrastructure.ManagedCabinet]::ReadCatalog($Stream, 2)
      $Catalog.Name | Should -BeExactly @('first.bin', 'second.bin')
      $Stream.Position | Should -Be 37
      $Stream.CanRead | Should -BeTrue
      $Stream.ReadByte() | Should -Be $Fixture.Bytes[37]

      $Stream.Position = 53
      [Dumplings.InstallerInfrastructure.ManagedCabinet]::Extract($Stream, $Map, 2, 3, 3)
      (Get-FileHash -LiteralPath $Out).Hash | Should -BeExactly (Get-TestCabinetHash ([byte[]]@(9, 8, 7)))
      $Stream.Position | Should -Be 53
      $Stream.CanRead | Should -BeTrue
      $Stream.ReadByte() | Should -Be $Fixture.Bytes[53]
    } finally { $Stream.Dispose() }
  }

  It 'restores position and leaves the caller stream readable after a <Failure>' -ForEach @(
    @{ Failure = 'catalog error'; CatalogFailure = $true; Reason = '*file range exceeds its folder capacity*' }
    @{ Failure = 'checksum error during decode'; CatalogFailure = $false; Reason = '*checksum does not match*' }
  ) {
    $Fixture = New-TestCabinetStoredPair
    if ($CatalogFailure) { Set-TestCabinetUInt $Fixture.Bytes ($Fixture.FileOffsets[0] + 4) 32768 4 }
    else {
      $At = $Fixture.BlockOffsets[1][0]
      Set-TestCabinetUInt $Fixture.Bytes $At (([BitConverter]::ToUInt32($Fixture.Bytes, $At)) -bxor 0x80000000u) 4
    }
    $First = Join-Path $TestDrive 'failed-owned-first.bin'
    $Second = Join-Path $TestDrive 'failed-owned-second.bin'
    $Map = [Collections.Generic.Dictionary[string, string]]::new()
    $Map.Add('first.bin', $First)
    $Map.Add('second.bin', $Second)
    $Stream = [IO.MemoryStream]::new($Fixture.Bytes, $false)
    try {
      $Stream.Position = 41
      if ($CatalogFailure) {
        { [Dumplings.InstallerInfrastructure.ManagedCabinet]::ReadCatalog($Stream, 2) } | Should -Throw $Reason
      } else {
        { [Dumplings.InstallerInfrastructure.ManagedCabinet]::Extract($Stream, $Map, 2, 8, 8) } | Should -Throw $Reason
      }
      $Stream.Position | Should -Be 41
      $Stream.CanRead | Should -BeTrue
      $Stream.ReadByte() | Should -Be $Fixture.Bytes[41]
      Test-Path -LiteralPath $First | Should -BeFalse
      Test-Path -LiteralPath $Second | Should -BeFalse
    } finally { $Stream.Dispose() }
  }
}

Describe 'Managed cabinet extraction under a Linux descriptor limit' -Skip:(-not $IsLinux) {
  It 'extracts 1200 tiny sequential entries in one block with a 1024 descriptor limit' {
    $Count = 1200
    $Data = [byte[]]::new($Count)
    $Files = @(for ($Index = 0; $Index -lt $Count; $Index++) {
        $Data[$Index] = [byte]($Index % 251)
        @{ Name = "tiny-$Index.bin"; Length = 1; Offset = $Index; Folder = 0 }
      })
    $Fixture = New-TestCabinet -Folders @(@{
        Compression = 0; Blocks = @(@{ Data = $Data; ExpandedLength = $Count })
      }) -Files $Files
    $Path = Join-Path $TestDrive 'tiny-files.cab'
    $Output = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'tiny-files')).FullName
    [IO.File]::WriteAllBytes($Path, $Fixture.Bytes)

    $Source = Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.Toolkit/Source/Managed/InstallerInfrastructure/ManagedCabinet.cs'
    $Child = Join-Path $TestDrive 'extract-tiny-cabinet.ps1'
    @'
param($Source, $Path, $Output, [int]$Count)
$ErrorActionPreference = 'Stop'
if (!(Select-String -LiteralPath '/proc/self/limits' -Pattern '^Max open files\s+1024\s+1024\s+')) {
  throw 'The cabinet test process must use a 1024-file descriptor limit.'
}
Add-Type -LiteralPath $Source
$Selection = [Collections.Generic.Dictionary[string, string]]::new()
for ($Index = 0; $Index -lt $Count; $Index++) {
  $Name = "tiny-$Index.bin"
  $Selection.Add($Name, (Join-Path $Output $Name))
}
$Stream = [IO.File]::OpenRead($Path)
try {
  [Dumplings.InstallerInfrastructure.ManagedCabinet]::Extract($Stream, $Selection, $Count, $Count, $Count)
} finally { $Stream.Dispose() }
'@ | Set-Content -LiteralPath $Child

    $PSNativeCommandUseErrorActionPreference = $false
    $Pwsh = Join-Path $PSHOME 'pwsh'
    $Log = & /bin/sh -c 'ulimit -n 1024 || exit 88; exec "$@"' cabinet-test $Pwsh -NoProfile -NonInteractive -File $Child $Source $Path $Output $Count 2>&1
    $LASTEXITCODE | Should -Be 0 -Because ($Log -join [Environment]::NewLine)
    @(Get-ChildItem -LiteralPath $Output -File) | Should -HaveCount $Count
    foreach ($Index in 0, 500, 1023, 1199) {
      [IO.File]::ReadAllBytes((Join-Path $Output "tiny-$Index.bin")) | Should -Be @($Data[$Index])
    }
  }
}

Describe 'Platform boundaries for unsupported cabinet compression' {
  It 'uses the Windows fallback only for selected <Method> data' -ForEach @(
    @{ Method = 'Quantum'; Compression = 0x1252 }
  ) {
    # The synthetic method word is enough to test routing. Its stored payload is not decoded by FDI.
    Mock Import-CabinetDependency -ModuleName Cabinet { throw 'Native CAB fallback invoked' }
    $Root = (New-Item -ItemType Directory -Path (Join-Path $TestDrive $Method)).FullName
    $Path = Join-Path $Root 'fixture.cab'
    $Fixture = New-TestCabinetStoredPair
    Set-TestCabinetUInt $Fixture.Bytes ($Fixture.FolderOffsets[1] + 6) $Compression 2
    [IO.File]::WriteAllBytes($Path, $Fixture.Bytes)
    (Get-CabinetEntry -Path $Path).SourceName | Should -BeExactly @('first.bin', 'second.bin')
    $Output = Join-Path $Root 'output'
    $Selected = Export-CabinetEntry -Path $Path -DestinationPath $Output -Name 'first.bin' -CollisionAction Error
    (Get-FileHash -LiteralPath $Selected).Hash | Should -BeExactly (Get-TestCabinetHash ([byte[]]@(1, 2, 3, 4, 5)))
    Should -Invoke Import-CabinetDependency -ModuleName Cabinet -Times 0 -Exactly
    $ErrorPattern = $IsWindows ? '*Native CAB fallback invoked*' : '*supports stored, MSZIP, and LZX folders only*'
    { Export-CabinetEntry -Path $Path -DestinationPath $Output -Name 'second.bin' -CollisionAction Error } | Should -Throw $ErrorPattern
    Should -Invoke Import-CabinetDependency -ModuleName Cabinet -Times ($IsWindows ? 1 : 0) -Exactly
    Test-Path -LiteralPath (Join-Path $Output 'second.bin') | Should -BeFalse
  }
}

Describe 'Windows cabinet decoder conformance' -Tag 'Windows' -Skip:(-not $IsWindows) {
  It 'decodes unmarked names with the same active Windows code page as FDI' {
    if (!('Dumplings.Tests.Cabinet.WindowsCodePage' -as [type])) {
      Add-Type -TypeDefinition @'
using System.Runtime.InteropServices;
namespace Dumplings.Tests.Cabinet {
  public static class WindowsCodePage {
    [DllImport("kernel32.dll", ExactSpelling = true)]
    public static extern uint GetACP();
  }
}
'@
    }
    $CodePage = [int][Dumplings.Tests.Cabinet.WindowsCodePage]::GetACP()
    $Encoding = $CodePage -eq 65001 ? [Text.Encoding]::UTF8 : [Text.CodePagesEncodingProvider]::Instance.GetEncoding($CodePage)
    $Expected = $null
    foreach ($Character in 0x00E9, 0x0416, 0x03A9, 0x0104, 0x011E, 0x05D0, 0x0627, 0x0E01, 0x6F22, 0xAC00, 0x1EA1) {
      $Candidate = 'Caf' + [char]$Character + '.txt'
      $Bytes = $Encoding.GetBytes($Candidate)
      if ($Encoding.GetString($Bytes) -ceq $Candidate) { $Expected = $Candidate; break }
    }
    if (!$Expected) {
      Set-ItResult -Skipped -Because "No test character round-trips in Windows ACP $CodePage."
      return
    }
    $Fixture = New-TestCabinet -Folders @(@{
        Compression = 0; Blocks = @(@{ Data = [byte[]]@(1); ExpandedLength = 1 })
      }) -Files @(@{ NameBytes = $Bytes; Length = 1; Offset = 0; Folder = 0 })
    $Path = Join-Path $TestDrive 'unmarked-acp.cab'
    [IO.File]::WriteAllBytes($Path, $Fixture.Bytes)
    Import-CabinetDependency
    $Native = [Microsoft.Deployment.Compression.Cab.CabInfo]::new($Path)
    $OriginalCulture = [Globalization.CultureInfo]::CurrentCulture
    try {
      $OtherCulture = $CodePage -eq 1252 ? 'ja-JP' : 'en-US'
      [Globalization.CultureInfo]::CurrentCulture = [Globalization.CultureInfo]::GetCultureInfo($OtherCulture)
      $NativeName = $Native.GetFiles()[0].Name
      $NativeName | Should -BeExactly $Expected
      (Get-CabinetEntry -Path $Path).SourceName | Should -BeExactly $NativeName
    } finally { [Globalization.CultureInfo]::CurrentCulture = $OriginalCulture }
  }

  It 'matches FDI for a >64 KiB cabinet stream with repeat data across CFDATA boundaries' {
    $Fixture = New-TestCabinetWithMsZipHistory
    $Path = Join-Path $TestDrive 'native-oracle.cab'
    [IO.File]::WriteAllBytes($Path, $Fixture.Cabinet.Bytes)
    $Managed = @(Export-CabinetEntry -Path $Path -DestinationPath (Join-Path $TestDrive 'managed-oracle') -Name 'spanning.bin' -CollisionAction Error)
    Import-CabinetDependency
    $Folder = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'fdi-oracle')).FullName
    $Native = [Microsoft.Deployment.Compression.Cab.CabInfo]::new($Path)
    $Map = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
    $Map.Add('spanning.bin', 'out.bin')
    $Native.UnpackFileSet($Map, $Folder)
    $Managed.Count | Should -Be 1
    $NativePath = Join-Path $Folder 'out.bin'
    (Get-Item -LiteralPath $NativePath).Length | Should -Be ($Fixture.Payload.Length - $Fixture.PrefixLength)
    (Get-FileHash -LiteralPath $Managed[0]).Hash | Should -BeExactly (Get-FileHash -LiteralPath $NativePath).Hash
  }

  It 'exports a real LZX cabinet portably in managed C# without invoking the Windows DTF fallback' {
    Import-CabinetDependency
    $InputRoot = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'lzx-input')).FullName
    $Payload = [Text.Encoding]::ASCII.GetBytes(('Windows LZX portable decoder fixture. ' * 3100))
    [IO.File]::WriteAllBytes((Join-Path $InputRoot 'lzx.bin'), $Payload)
    $Path = Join-Path $TestDrive 'lzx-oracle.cab'
    $Native = [Microsoft.Deployment.Compression.Cab.CabInfo]::new($Path)
    $Native.Pack($InputRoot, $false, [Microsoft.Deployment.Compression.CompressionLevel]::Max, $null)
    $Bytes = [IO.File]::ReadAllBytes($Path)
    $FolderOffset = 36
    if ([BitConverter]::ToUInt16($Bytes, 30) -band 4) { $FolderOffset += 4 + [BitConverter]::ToUInt16($Bytes, 36) }
    ([BitConverter]::ToUInt16($Bytes, $FolderOffset + 6) -band 0x0F) | Should -Be 3 -Because 'the fixture must exercise LZX compression'
    Mock Import-CabinetDependency -ModuleName Cabinet { throw 'Portable LZX must not invoke native DTF fallback.' }
    $Files = @(Export-CabinetEntry -Path $Path -DestinationPath (Join-Path $TestDrive 'lzx-output') -CollisionAction Error)
    $Files.Count | Should -Be 1
    (Get-FileHash -LiteralPath $Files[0]).Hash | Should -BeExactly (Get-TestCabinetHash $Payload)
    Should -Invoke Import-CabinetDependency -ModuleName Cabinet -Times 0 -Exactly
  }
}
