#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiTableDataFixture.ps1')
  $Owner = Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.MSI'
  $Module = Import-Module (Join-Path $Owner 'Libraries/Installers/MSIPartial.psm1') -PassThru -ErrorAction Stop
  & $Module { Initialize-MsiManagedReader }

  $SummaryName = [string][char]5 + 'SummaryInformation'
  $SummaryFormat = [guid]'f29f85e0-4ff9-1068-ab91-08002b27b3d9'
  function New-TestSummaryBytes {
    $Bytes = [byte[]]::new(108)
    Set-TestMsiTableDataUInt $Bytes 0 0xFFFE 2
    Set-TestMsiTableDataUInt $Bytes 24 1 4
    $SummaryFormat.ToByteArray().CopyTo($Bytes, 28)
    Set-TestMsiTableDataUInt $Bytes 44 48 4
    Set-TestMsiTableDataUInt $Bytes 48 60 4
    Set-TestMsiTableDataUInt $Bytes 52 3 4
    Set-TestMsiTableDataUInt $Bytes 56 1 4
    Set-TestMsiTableDataUInt $Bytes 60 32 4
    Set-TestMsiTableDataUInt $Bytes 64 2 4
    Set-TestMsiTableDataUInt $Bytes 68 40 4
    Set-TestMsiTableDataUInt $Bytes 72 0x4321 4
    Set-TestMsiTableDataUInt $Bytes 76 52 4
    # CodePage 1252, Title "old", and an opaque unknown VT_UI4 property.
    [Convert]::FromHexString('02000000E40400001E000000040000006F6C640013000000EFBEADDE').CopyTo($Bytes, 80)
    , $Bytes
  }

  function New-TestSummaryCompound ($Path, [AllowNull()][byte[]]$Summary, [guid]$RootClass = [guid]'000c1084-0000-0000-c000-000000000046') {
    $Entries = @(
      @{ Name = 'Root Entry'; Start = 5; Size = 1024 }
      if ($null -ne $Summary) { @{ Name = $SummaryName; Start = 0; Data = $Summary; LiteralName = $true } }
      @{ Name = 'Keep'; Start = 15; Data = [byte[]]@(1, 42, 203); NonTable = $true }
    )
    $Fixture = New-TestMsiTableDataCompoundMember -Entries $Entries
    $RootClass.ToByteArray().CopyTo($Fixture.Bytes, $Fixture.RootClsidOffset)
    [IO.File]::WriteAllBytes($Path, $Fixture.Bytes)
  }

  function Read-TestSummaryBytes ($Path) {
    $Stream = [IO.File]::OpenRead($Path)
    try {
      $Export = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
      $null = Export-MsiStream -Stream $Stream -Name $SummaryName -DestinationPath $Export
      , [IO.File]::ReadAllBytes($Export)
    } finally { $Stream.Dispose() }
  }

  function Get-TestSummaryRecords ([byte[]]$Bytes) {
    $Start = [BitConverter]::ToInt32($Bytes, 44)
    $SectionSize = [BitConverter]::ToInt32($Bytes, $Start)
    $Count = [BitConverter]::ToInt32($Bytes, $Start + 4)
    $Index = @(for ($i = 0; $i -lt $Count; $i++) {
        $At = $Start + 8 + 8 * $i
        @{ Id = [BitConverter]::ToUInt32($Bytes, $At); Offset = [BitConverter]::ToUInt32($Bytes, $At + 4) }
      })
    $Result = @{}
    for ($i = 0; $i -lt $Count; $i++) {
      $At = $Start + $Index[$i].Offset
      $End = $Start + ($i + 1 -eq $Count ? $SectionSize : $Index[$i + 1].Offset)
      $Result[[int]$Index[$i].Id] = [Convert]::ToHexString([byte[]]$Bytes[$At..($End - 1)])
    }
    $Result
  }

  function Invoke-TestSummaryFailure ($Why, [AllowNull()][Collections.IDictionary]$Edits) {
    $Hash = (Get-FileHash -LiteralPath $Source).Hash
    { [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::SetSummaryProperties($Source, $Output, $Edits) } | Should -Throw $Why
    $Output | Should -Not -Exist
    @(Get-ChildItem -LiteralPath $CasePath -Filter '.dumplings-msi-*.tmp' -Force) | Should -HaveCount 0
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Hash
  }
}

Describe 'Managed SummaryInformation stream editing' -Tag Unit {
  BeforeEach {
    $CasePath = (New-Item -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))) -ItemType Directory).FullName
    $Source = Join-Path $CasePath 'source.msi'
    $Output = Join-Path $CasePath 'output.msi'
    New-TestSummaryCompound $Source (New-TestSummaryBytes)
  }

  It 'preserves the original code page, unknown values, and omitted fields byte-for-byte' {
    $Hash = (Get-FileHash -LiteralPath $Source).Hash
    $Original = Read-TestSummaryBytes $Source
    $Before = Get-TestSummaryRecords $Original
    $Result = [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::SetSummaryProperties($Source, $Output, @{ Author = 'added owner'; WordCount = 2 })
    $Result.Target | Should -BeExactly 'SummaryInformation'
    $Result.SignatureNotice | Should -Match 'unsigned'
    $Current = Read-TestSummaryBytes $Output
    $After = Get-TestSummaryRecords $Current
    [Convert]::ToHexString([byte[]]$Current[0..47]) | Should -BeExactly ([Convert]::ToHexString([byte[]]$Original[0..47]))
    foreach ($Id in 1, 2, 0x4321) { $After[$Id] | Should -BeExactly $Before[$Id] }
    $After[4] | Should -Match '^1E000000'
    $After[15] | Should -BeExactly '0300000002000000'
    $Stream = [IO.File]::OpenRead($Output)
    try {
      $Payload = Join-Path $CasePath 'payload.bin'
      $null = Export-MsiStream -Stream $Stream -Name Keep -DestinationPath $Payload
      [Convert]::ToHexString([IO.File]::ReadAllBytes($Payload)) | Should -BeExactly '012ACB'
    } finally { $Stream.Dispose() }
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Hash
  }

  It 'publishes a byte-identical copy when only a missing value is deleted' {
    $Result = [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::SetSummaryProperties($Source, $Output, @{ Comments = $null })
    $Result.BytesWritten | Should -Be 0
    (Get-FileHash -LiteralPath $Output).Hash | Should -BeExactly (Get-FileHash -LiteralPath $Source).Hash
  }

  It 'rejects <Case> before any output is published' -ForEach @(
    @{ Case = 'missing CodePage'; Offset = 56; Value = 99; Width = 4; Why = '*code page*' }
    @{ Case = 'invalid byte order'; Offset = 0; Value = 0; Width = 2; Why = '*property-set header*' }
    @{ Case = 'duplicate property ID'; Offset = 64; Value = 1; Width = 4; Why = '*duplicate property ID*' }
    @{ Case = 'duplicate offset'; Offset = 68; Value = 32; Width = 4; Why = '*overlapping*' }
    @{ Case = 'unaligned offset'; Offset = 68; Value = 41; Width = 4; Why = '*invalid value offset*' }
    @{ Case = 'an offset outside the section'; Offset = 48; Value = 52; Width = 4; Why = '*invalid value offset*' }
    @{ Case = 'wrong type for known field'; Offset = 88; Value = 31; Width = 4; Why = '*variant type*' }
    @{ Case = 'LPSTR beyond its span'; Offset = 92; Value = 16; Width = 4; Why = '*LPSTR length or terminator*' }
    @{ Case = 'unterminated LPSTR'; Offset = 99; Value = 65; Width = 1; Why = '*LPSTR length or terminator*' }
  ) {
    $Bytes = New-TestSummaryBytes
    Set-TestMsiTableDataUInt $Bytes $Offset $Value $Width
    New-TestSummaryCompound $Source $Bytes
    Invoke-TestSummaryFailure $Why @{ Author = 'proved' }
  }

  It 'requires an explicit CodePage to create a missing SummaryInformation stream' {
    New-TestSummaryCompound $Source $null
    Invoke-TestSummaryFailure '*no SummaryInformation stream*' @{ Title = 'missing' }
  }

  It 'allows an explicitly matching code page without changing opaque properties' {
    $Before = Get-TestSummaryRecords (Read-TestSummaryBytes $Source)
    $null = Copy-MsiWithSummaryProperties $Source -DestinationPath $Output -Property @{ Title = 'matched' } -CodePage 1252 -WarningAction SilentlyContinue
    $After = Get-TestSummaryRecords (Read-TestSummaryBytes $Output)
    foreach ($Id in 1, 0x4321) { $After[$Id] | Should -BeExactly $Before[$Id] }
  }

  It 'rejects a conflicting CodePage without reinterpreting opaque properties' {
    $Hash = (Get-FileHash -LiteralPath $Source).Hash
    { Copy-MsiWithSummaryProperties $Source -DestinationPath $Output -Property @{ Title = 'must not publish' } -CodePage 932 } | Should -Throw '*code page is 1252, not 932*'
    $Output | Should -Not -Exist
    @(Get-ChildItem -LiteralPath $CasePath -Filter '.dumplings-msi-*.tmp' -Force) | Should -HaveCount 0
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Hash
  }

  It 'does not treat a malformed existing property set as missing' {
    $Bytes = New-TestSummaryBytes
    Set-TestMsiTableDataUInt $Bytes 56 99 4
    New-TestSummaryCompound $Source $Bytes
    { Copy-MsiWithSummaryProperties $Source -DestinationPath $Output -Property @{ Title = 'must not replace' } -CodePage 1252 } | Should -Throw '*missing or invalid VT_I2 code page*'
    $Output | Should -Not -Exist
  }

  It 'does not publish a newly created summary with <Case>' -ForEach @(
    @{ Case = 'an explicit null code page'; Page = $null; Edits = @{ Title = 'new' }; Why = '*CodePage*null*' }
    @{ Case = 'an invalid code page'; Page = 65535; Edits = @{ Title = $null }; Why = '*unavailable code page*' }
    @{ Case = 'unencodable text'; Page = 1252; Edits = [ordered]@{ Subject = 'earlier valid'; Comments = [string][char]0x65E5 }; Why = '*cannot be encoded losslessly*' }
    @{ Case = 'oversized output'; Page = 1252; Edits = @{ Title = 't' * 32768; Comments = 'c' * 32768 }; Why = '*SummaryInformation exceeds 64 KiB*' }
  ) {
    New-TestSummaryCompound $Source $null
    $Hash = (Get-FileHash -LiteralPath $Source).Hash
    { Copy-MsiWithSummaryProperties $Source -DestinationPath $Output -Property $Edits -CodePage $Page -ErrorAction SilentlyContinue } | Should -Throw $Why
    $Output | Should -Not -Exist
    @(Get-ChildItem -LiteralPath $CasePath -Filter '.dumplings-msi-*.tmp' -Force) | Should -HaveCount 0
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Hash
  }

  It 'supports an explicitly neutral property set and omits absent null values' {
    New-TestSummaryCompound $Source $null
    $null = Copy-MsiWithSummaryProperties $Source -DestinationPath $Output -Property @{ Title = $null } -CodePage 0 -WarningAction SilentlyContinue
    $Records = Get-TestSummaryRecords (Read-TestSummaryBytes $Output)
    $Records.Count | Should -Be 1
    $Records[1] | Should -BeExactly '0200000000000000'
  }

  It 'creates from literal relative paths and honors WhatIf without staging a stream' -Tag Facade {
    $LiteralSource = Join-Path $CasePath 'create[1].msi'
    $LiteralOutput = Join-Path $CasePath 'result[1].msi'
    New-TestSummaryCompound $LiteralSource $null
    $Hash = (Get-FileHash -LiteralPath $LiteralSource).Hash
    Push-Location -LiteralPath $CasePath
    try {
      $Arguments = @{ Path = './create[1].msi'; DestinationPath = './result[1].msi'; Property = @{ Title = '' }; CodePage = 1252 }
      @(Copy-MsiWithSummaryProperties @Arguments -WhatIf) | Should -HaveCount 0
      (Test-Path -LiteralPath $LiteralOutput) | Should -BeFalse
      @(Get-ChildItem -LiteralPath $CasePath -Filter '.dumplings-msi-*.tmp' -Force) | Should -HaveCount 0
      $Result = Copy-MsiWithSummaryProperties @Arguments -WarningAction SilentlyContinue -WarningVariable Notice
      "$Notice" | Should -Match 'Treat the output MSI as unsigned'
      $Result.DestinationPath | Should -BeExactly $LiteralOutput
      $Records = Get-TestSummaryRecords (Read-TestSummaryBytes $LiteralOutput)
      $Records[2] | Should -BeExactly '1E0000000100000000000000'
      (Get-FileHash -LiteralPath $LiteralSource).Hash | Should -BeExactly $Hash
      $OutputHash = (Get-FileHash -LiteralPath $LiteralOutput).Hash
      { Copy-MsiWithSummaryProperties @Arguments } | Should -Throw '*already exists*'
      (Get-FileHash -LiteralPath $LiteralOutput).Hash | Should -BeExactly $OutputHash
    } finally { Pop-Location }
  }

  It 'rejects the root class of <Kind> even if that file has SummaryInformation' -ForEach @(
    @{ Kind = 'a standalone transform'; Class = '000c1082-0000-0000-c000-000000000046' }
    @{ Kind = 'a patch'; Class = '000c1086-0000-0000-c000-000000000046' }
  ) {
    New-TestSummaryCompound $Source (New-TestSummaryBytes) -RootClass $Class
    Invoke-TestSummaryFailure '*not a base Windows Installer database*' @{ Title = 'unsupported' }
  }

  It 'keeps a neutral code page and restricts new text to ASCII' {
    $Bytes = New-TestSummaryBytes
    Set-TestMsiTableDataUInt $Bytes 84 0 2
    New-TestSummaryCompound $Source $Bytes
    Invoke-TestSummaryFailure '*cannot be encoded losslessly in code page 0*' @{ Title = ('Caf' + [char]0xE9) }
    $null = [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::SetSummaryProperties($Source, $Output, @{ Title = 'neutral' })
    $Fields = Get-TestSummaryRecords (Read-TestSummaryBytes $Output)
    $Fields[1] | Should -BeExactly '0200000000000000'
    $Fields[2] | Should -BeExactly '1E000000080000006E65757472616C00'
  }

  It 'rejects <Case> atomically' -ForEach @(
    @{ Case = 'unencodable text'; Name = 'Comments'; Value = [string][char]0x65E5; Why = '*cannot be encoded losslessly in code page 1252*' }
    @{ Case = 'an embedded null'; Name = 'Author'; Value = "bad`0name"; Why = '*without embedded nulls*' }
    @{ Case = 'a non-string title'; Name = 'Title'; Value = 5; Why = '*requires text*' }
    @{ Case = 'a numeric string'; Name = 'WordCount'; Value = '2'; Why = '*integral value*' }
    @{ Case = 'an overflowing integer'; Name = 'WordCount'; Value = 2147483648L; Why = '*representable as Int32*' }
    @{ Case = 'an ambiguous time'; Name = 'CreateTime'; Value = [datetime]::new(2025, 1, 1); Why = '*UTC DateTime or DateTimeOffset*' }
    @{ Case = 'an invalid FILETIME'; Name = 'CreateTime'; Value = [datetime]::SpecifyKind([datetime]::MinValue, [DateTimeKind]::Utc); Why = '*FileTime*' }
    @{ Case = 'a code-page edit'; Name = 'CodePage'; Value = 932; Why = '*Unsupported*CodePage*' }
    @{ Case = 'an unsupported thumbnail'; Name = 'Thumbnail'; Value = $null; Why = '*Unsupported*Thumbnail*' }
    @{ Case = 'transform-only flags'; Name = 'CharacterCount'; Value = 16; Why = '*Unsupported*CharacterCount*' }
    @{ Case = 'an unsupported Security value'; Name = 'Security'; Value = 5; Why = '*Security must be 0, 2, or 4*' }
    @{ Case = 'an oversized edit'; Name = 'Title'; Value = 't' * 65536; Why = '*exceeds 64 KiB*' }
  ) {
    $Edits = [ordered]@{ Subject = 'valid earlier edit' }
    $Edits[$Name] = $Value
    Invoke-TestSummaryFailure $Why $Edits
  }

  It 'enforces the total size limit across individually legal property edits' {
    Invoke-TestSummaryFailure '*SummaryInformation exceeds 64 KiB*' @{ Title = 't' * 32768; Comments = 'c' * 32768 }
  }

  It 'does not overwrite an existing destination' {
    [IO.File]::WriteAllText($Output, 'keep')
    { [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::SetSummaryProperties($Source, $Output, @{ Title = 'replace' }) } | Should -Throw '*already exists*'
    [IO.File]::ReadAllText($Output) | Should -BeExactly 'keep'
  }

  It 'resolves relative literal paths and forwards an explicit NULL through the facade' -Tag Facade {
    $LiteralSource = Join-Path $CasePath 'source[1].msi'
    $LiteralOutput = Join-Path $CasePath 'output[1].msi'
    [IO.File]::Copy($Source, $LiteralSource)
    $Hash = (Get-FileHash -LiteralPath $LiteralSource).Hash
    Push-Location -LiteralPath $CasePath
    try {
      $Result = Copy-MsiWithSummaryProperties -Path './source[1].msi' -DestinationPath './output[1].msi' -Property @{ Title = $null; PageCount = 200 } -WarningVariable Notice -WarningAction SilentlyContinue
      $Result.DestinationPath | Should -BeExactly $LiteralOutput
      "$Notice" | Should -Match 'Treat the output MSI as unsigned'
      $Records = Get-TestSummaryRecords (Read-TestSummaryBytes $LiteralOutput)
      $Records.ContainsKey(2) | Should -BeFalse
      $Records[14] | Should -BeExactly '03000000C8000000'
      (Get-FileHash -LiteralPath $LiteralSource).Hash | Should -BeExactly $Hash
    } finally { Pop-Location }
  }

  It 'honors WhatIf without validating a property edit or publishing a copy' -Tag Facade {
    $Hash = (Get-FileHash -LiteralPath $Source).Hash
    $Results = @(Copy-MsiWithSummaryProperties -Path $Source -DestinationPath $Output -Property @{ CodePage = 932 } -WhatIf -WarningVariable Notice -WarningAction SilentlyContinue)
    $Results | Should -HaveCount 0
    $Notice | Should -BeNullOrEmpty
    $Output | Should -Not -Exist
    @(Get-ChildItem -LiteralPath $CasePath -Filter '.dumplings-msi-*.tmp' -Force) | Should -HaveCount 0
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Hash
  }

  It 'throws a terminating facade error for a failed edit even with SilentlyContinue' -Tag Facade {
    $Hash = (Get-FileHash -LiteralPath $Source).Hash
    $Edits = [ordered]@{ Subject = 'valid first edit'; Comments = [string][char]0x65E5 }
    { Copy-MsiWithSummaryProperties -Path $Source -DestinationPath $Output -Property $Edits -ErrorAction SilentlyContinue } | Should -Throw '*cannot be encoded losslessly in code page 1252*'
    $Output | Should -Not -Exist
    @(Get-ChildItem -LiteralPath $CasePath -Filter '.dumplings-msi-*.tmp' -Force) | Should -HaveCount 0
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Hash
  }

  It 'does not overwrite a destination through the facade' -Tag Facade {
    [IO.File]::WriteAllText($Output, 'keep')
    { Copy-MsiWithSummaryProperties -Path $Source -DestinationPath $Output -Property @{ Title = 'replace' } -ErrorAction Stop } | Should -Throw '*already exists*'
    [IO.File]::ReadAllText($Output) | Should -BeExactly 'keep'
    @(Get-ChildItem -LiteralPath $CasePath -Filter '.dumplings-msi-*.tmp' -Force) | Should -HaveCount 0
  }

  It 'rejects a non-filesystem output path through the facade' -Tag Facade {
    { Copy-MsiWithSummaryProperties -Path $Source -DestinationPath 'Env:DUMPLINGS_TEST_SUMMARY_OUTPUT' -Property @{ Title = 'replace' } -ErrorAction Stop } | Should -Throw '*not in the FileSystem provider*'
  }
}

Describe 'SummaryInformation native database parity' -Tag NativeOracle -Skip:(-not $IsWindows) {
  BeforeAll {
    if (!('Microsoft.Deployment.WindowsInstaller.Database' -as [type])) {
      Add-Type -Path (Join-Path $Owner 'Assets/Assemblies/Microsoft.Deployment.WindowsInstaller.dll') -ErrorAction Stop
    }
    if (!('Dumplings.Tests.NativeSummaryDelete' -as [type])) {
      Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace Dumplings.Tests
{
    public static class NativeSummaryDelete
    {
        [DllImport("msi.dll", ExactSpelling = true, CharSet = CharSet.Unicode)]
        public static extern uint MsiSummaryInfoSetPropertyW(uint summary, uint id, uint type, int number, IntPtr time, string text);
    }
}
'@
    }

    function New-NativeTestSummaryDatabase ($Path, [int]$CodePage, [switch]$WithoutSummary) {
      $Db = [Microsoft.Deployment.WindowsInstaller.Database]::new($Path, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::Create)
      try {
        $Db.Execute('CREATE TABLE `Property` (`Property` CHAR(72) NOT NULL, `Value` CHAR(0) PRIMARY KEY `Property`)')
        $Db.Execute('INSERT INTO `Property` (`Property`, `Value`) VALUES (''ProductName'', ''Untouched table'')')
        $Db.Commit()
      } finally { $Db.Dispose() }
      if ($WithoutSummary) { return }
      $Summary = [Microsoft.Deployment.WindowsInstaller.SummaryInfo]::new($Path, $true)
      try {
        $Summary.CodePage = $CodePage
        $Summary.Title = 'original'
        $Summary.Author = 'unchanged author'
        $Summary.Comments = 'remove this'
        $Summary.LastPrintTime = [datetime]::new(2020, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)
        $Summary.PageCount = 200
        $Summary.WordCount = 2
        $Summary.Security = 2
        $Summary.Persist()
      } finally { $Summary.Dispose() }
    }
  }

  BeforeEach {
    $CasePath = (New-Item -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))) -ItemType Directory).FullName
    $Source = Join-Path $CasePath 'source.msi'
    $Output = Join-Path $CasePath 'output.msi'
  }

  It 'matches native creation for each typed property in code page <Page>' -ForEach @(
    @{ Page = 1252; Localized = ('Caf' + [char]0xE9); CommentLength = 16 }
    @{ Page = 932; Localized = ([string][char]0x65E5 + [char]0x672C); CommentLength = 5000 }
  ) {
    New-NativeTestSummaryDatabase $Source -WithoutSummary
    $Stream = [IO.File]::OpenRead($Source)
    try {
      @(Export-MsiStream -Stream $Stream -Name $SummaryName -DestinationPath (Join-Path $CasePath 'nonexistent.bin') -AllowMissing) | Should -HaveCount 0
    } finally { $Stream.Dispose() }
    $SourceHash = (Get-FileHash -LiteralPath $Source).Hash
    $Time = [datetime]::new(2025, 3, 4, 5, 6, 7, [DateTimeKind]::Utc).AddTicks(1234567)
    $OffsetTime = [datetimeoffset]::new($Time).ToOffset([timespan]::FromHours(9))
    $Comments = 'c' * $CommentLength
    $Edits = @{ Title = $Localized; PageCount = 500; CreateTime = $OffsetTime; LastSaveTime = $Time; Keywords = ''; Comments = $Comments; Subject = $null }
    $Native = Join-Path $CasePath 'native-created.msi'
    [IO.File]::Copy($Source, $Native)
    $Summary = [Microsoft.Deployment.WindowsInstaller.SummaryInfo]::new($Native, $true)
    try {
      $Summary.CodePage = $Page
      $Summary.Title = $Localized
      $Summary.PageCount = 500
      $Summary.CreateTime = $Time
      $Summary.LastSaveTime = $Time
      $Summary.Keywords = ''
      $Summary.Comments = $Comments
      $Summary.Persist()
    } finally { $Summary.Dispose() }
    $null = Copy-MsiWithSummaryProperties $Source -DestinationPath $Output -Property $Edits -CodePage $Page -WarningAction SilentlyContinue
    $Fields = Get-TestSummaryRecords (Read-TestSummaryBytes $Output)
    $Expected = Get-TestSummaryRecords (Read-TestSummaryBytes $Native)
    ($Fields.Keys | Sort-Object) -join ',' | Should -BeExactly '1,2,5,6,12,13,14'
    foreach ($Id in $Fields.Keys) { $Fields[$Id] | Should -BeExactly $Expected[$Id] }

    $Actual = [Microsoft.Deployment.WindowsInstaller.SummaryInfo]::new($Output, $false)
    try {
      $Actual.CodePage | Should -Be $Page
      $Actual.Title | Should -BeExactly $Localized
      $Actual.Comments | Should -BeExactly $Comments
      $Actual.PageCount | Should -Be 500
      $Actual.CreateTime.ToFileTimeUtc() | Should -Be $Time.ToFileTimeUtc()
      $Actual.LastSaveTime.ToFileTimeUtc() | Should -Be $Time.ToFileTimeUtc()
    } finally { $Actual.Dispose() }
    $Db = [Microsoft.Deployment.WindowsInstaller.Database]::new($Output, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
    try { $Db.ExecutePropertyQuery('ProductName') | Should -BeExactly 'Untouched table' }
    finally { $Db.Dispose() }
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $SourceHash
  }

  It 'matches DTF text, integers, and FILETIME ticks in code page <Page>' -ForEach @(
    @{ Page = 1252; Localized = ('Caf' + [char]0xE9) }
    @{ Page = 932; Localized = ([string][char]0x65E5 + [char]0x672C) }
  ) {
    New-NativeTestSummaryDatabase $Source $Page
    $Hash = (Get-FileHash -LiteralPath $Source).Hash
    $Time = [datetime]::new(2025, 3, 4, 5, 6, 7, [DateTimeKind]::Utc).AddTicks(1234567)
    $OffsetTime = [datetimeoffset]::new($Time).ToOffset([timespan]::FromHours(9))
    $Edits = [ordered]@{
      Title = $Localized; Subject = 'subject'; Keywords = ''; Comments = 'c' * 5000; Template = 'x64;1033'
      LastSavedBy = 'editor'; RevisionNumber = '{93094EC4-B072-4377-9B22-B6201067DDC4}'; CreatingApp = 'writer'
      LastPrintTime = $Time; CreateTime = $Time; LastSaveTime = $OffsetTime
      PageCount = 500; WordCount = [short]8; Security = 0
    }
    $Native = Join-Path $CasePath 'native.msi'
    [IO.File]::Copy($Source, $Native)
    $Summary = [Microsoft.Deployment.WindowsInstaller.SummaryInfo]::new($Native, $true)
    try {
      foreach ($Name in $Edits.Keys) {
        $Value = $Edits[$Name]
        if ($Value -is [datetimeoffset]) { $Value = $Value.UtcDateTime }
        if ($Value -is [short]) { $Value = [int]$Value }
        $Summary.GetType().GetProperty($Name).SetValue($Summary, $Value)
      }
      $Summary.Persist()
    } finally { $Summary.Dispose() }

    $Result = [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::SetSummaryProperties($Source, $Output, $Edits)
    $Result.BytesWritten | Should -BeGreaterThan 4096
    $Actual = [Microsoft.Deployment.WindowsInstaller.SummaryInfo]::new($Output, $false)
    $Expected = [Microsoft.Deployment.WindowsInstaller.SummaryInfo]::new($Native, $false)
    try {
      $Actual.CodePage | Should -Be $Page
      foreach ($Name in @($Edits.Keys) + 'Author') {
        $Want = $Expected.GetType().GetProperty($Name).GetValue($Expected)
        $Got = $Actual.GetType().GetProperty($Name).GetValue($Actual)
        if ($Want -is [datetime]) { $Got.ToFileTimeUtc() | Should -Be $Want.ToFileTimeUtc() }
        else { $Got | Should -BeExactly $Want }
      }
    } finally { $Expected.Dispose(); $Actual.Dispose() }
    $ExpectedFields = Get-TestSummaryRecords (Read-TestSummaryBytes $Native)
    $Fields = Get-TestSummaryRecords (Read-TestSummaryBytes $Output)
    $ExpectedFields[5] | Should -BeExactly '1E0000000100000000000000'
    $Fields[5] | Should -BeExactly $ExpectedFields[5]
    $Db = [Microsoft.Deployment.WindowsInstaller.Database]::new($Output, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
    try { $Db.ExecutePropertyQuery('ProductName') | Should -BeExactly 'Untouched table' }
    finally { $Db.Dispose() }
    (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $Hash
  }

  It 'deletes properties like the native VT_EMPTY setter' {
    New-NativeTestSummaryDatabase $Source 1252
    $Native = Join-Path $CasePath 'native-deleted.msi'
    [IO.File]::Copy($Source, $Native)
    $Summary = [Microsoft.Deployment.WindowsInstaller.SummaryInfo]::new($Native, $true)
    try {
      foreach ($Id in 6, 11, 15) {
        [Dumplings.Tests.NativeSummaryDelete]::MsiSummaryInfoSetPropertyW([uint32]$Summary.Handle.ToInt64(), $Id, 0, 0, [IntPtr]::Zero, $null) | Should -Be 0
      }
      $Summary.Persist()
    } finally { $Summary.Dispose() }

    $null = [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::SetSummaryProperties($Source, $Output, @{ Comments = $null; LastPrintTime = $null; WordCount = $null })
    $Actual = Get-TestSummaryRecords (Read-TestSummaryBytes $Output)
    $Expected = Get-TestSummaryRecords (Read-TestSummaryBytes $Native)
    ($Actual.Keys | Sort-Object) -join ',' | Should -BeExactly (($Expected.Keys | Sort-Object) -join ',')
    foreach ($Id in $Expected.Keys) { $Actual[$Id] | Should -BeExactly $Expected[$Id] }
    foreach ($Id in 6, 11, 15) { $Actual.ContainsKey($Id) | Should -BeFalse }
  }

  It 'refuses a base summary with enforced read-only security' {
    New-NativeTestSummaryDatabase $Source 1252
    $Summary = [Microsoft.Deployment.WindowsInstaller.SummaryInfo]::new($Source, $true)
    try { $Summary.Security = 4; $Summary.Persist() }
    finally { $Summary.Dispose() }
    Invoke-TestSummaryFailure '*enforces read-only editing*' @{ Security = 0; Title = 'modified' }
  }

  It 'does not read or edit a SummaryInformation stream over the limit' {
    New-NativeTestSummaryDatabase $Source 1252
    $Summary = [Microsoft.Deployment.WindowsInstaller.SummaryInfo]::new($Source, $true)
    try { $Summary.Comments = 'c' * 65536; $Summary.Persist() }
    finally { $Summary.Dispose() }
    (Read-TestSummaryBytes $Source).Length | Should -BeGreaterThan 65536
    Invoke-TestSummaryFailure '*metadata stream exceeds the size limit*' @{ Title = 'within output limit' }
  }
}
