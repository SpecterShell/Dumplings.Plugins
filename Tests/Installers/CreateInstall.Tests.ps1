. (Join-Path $PSScriptRoot '..\Support\TestBootstrap.ps1')

BeforeAll {
  $Script:DumplingsTestRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
  $Script:DumplingsModuleRoot = [IO.Path]::GetFullPath((Join-Path $Script:DumplingsTestRoot '..'))
  $Script:DumplingsModulesRoot = [IO.Path]::GetFullPath((Join-Path $Script:DumplingsModuleRoot '..'))
  $Script:DumplingsRepositoryRoot = [IO.Path]::GetFullPath((Join-Path $Script:DumplingsModulesRoot '..'))
  . (Join-Path $Script:DumplingsTestRoot 'Support\TestFixture.ps1')
  . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin @('WinGet.Analysis', 'Installer.CreateInstall')

  $Script:FixtureDirectory = $TestDrive

  function New-TestCreateInstallFixture {
    param(
      [Parameter(Mandatory)][string]$Path,
      [ValidateRange(0, 1048576)][int]$PrefixLength = 512
    )

    $Content = [Text.Encoding]::UTF8.GetBytes('static CreateInstall payload')
    $MetadataStream = [IO.MemoryStream]::new()
    $MetadataWriter = [IO.BinaryWriter]::new($MetadataStream, [Text.Encoding]::UTF8, $true)
    try {
      $MetadataWriter.Write([uint16]0)
      $MetadataWriter.Write([long]0)
      $MetadataWriter.Write([uint64]$Content.Length)
      $MetadataWriter.Write([uint64](9 + $Content.Length))
      # GEA stores the running CRC seeded with 0xFFFFFFFF, without CRC32's final XOR.
      $MetadataWriter.Write([uint32]((Get-BinaryCrc32 -Bytes $Content) -bxor [uint32]::MaxValue))
      $MetadataWriter.Write([Text.Encoding]::UTF8.GetBytes('payload.txt'))
      $MetadataWriter.Write([byte]0)
    } finally { $MetadataWriter.Dispose() }
    $Metadata = $MetadataStream.ToArray()
    $HeaderSize = 74 + $Metadata.Length
    $SummarySize = 9 + $Content.Length
    $ArchiveFileSize = $PrefixLength + $HeaderSize + $SummarySize

    $Output = [IO.MemoryStream]::new()
    $Writer = [IO.BinaryWriter]::new($Output, [Text.Encoding]::UTF8, $true)
    try {
      $Writer.Write([byte[]]::new($PrefixLength))
      $Writer.Write([Text.Encoding]::ASCII.GetBytes("GEA`0"))
      $Writer.Write([uint16]0)
      $Writer.Write([uint32]0x12345678)
      $Writer.Write([byte]2)
      $Writer.Write([byte]0)
      $Writer.Write([long]0)
      $Writer.Write([uint32]0)
      $Writer.Write([uint16]1)
      $Writer.Write([uint32]$HeaderSize)
      $Writer.Write([long]$SummarySize)
      $Writer.Write([uint32]$Metadata.Length)
      $Writer.Write([long]$ArchiveFileSize)
      $Writer.Write([long]$ArchiveFileSize)
      $Writer.Write([long]$ArchiveFileSize)
      $Writer.Write([uint32]0)
      $Writer.Write([byte]8)
      $Writer.Write([byte]1)
      $Writer.Write([byte]1)
      $Writer.Write([byte]0)
      $Writer.Write($Metadata)
      $Writer.Write([byte]0x80)
      $Writer.Write([uint64]$Content.Length)
      $Writer.Write($Content)
    } finally { $Writer.Dispose() }
    [IO.File]::WriteAllBytes($Path, $Output.ToArray())
  }

  function New-TestCreateInstallMultiVolumeFixture {
    param(
      [Parameter(Mandatory)][string]$Path,
      [Parameter(Mandatory)][string]$CompanionPath
    )

    $Content = [Text.Encoding]::UTF8.GetBytes('split CreateInstall payload')
    $Block = [IO.MemoryStream]::new()
    $BlockWriter = [IO.BinaryWriter]::new($Block, [Text.Encoding]::UTF8, $true)
    try {
      $BlockWriter.Write([byte]0x80)
      $BlockWriter.Write([uint64]$Content.Length)
      $BlockWriter.Write($Content)
    } finally { $BlockWriter.Dispose() }
    $BlockBytes = $Block.ToArray()
    $Block.Dispose()

    $MetadataStream = [IO.MemoryStream]::new()
    $MetadataWriter = [IO.BinaryWriter]::new($MetadataStream, [Text.Encoding]::UTF8, $true)
    try {
      $MetadataWriter.Write([uint16]0)
      $MetadataWriter.Write([long]0)
      $MetadataWriter.Write([uint64]$Content.Length)
      $MetadataWriter.Write([uint64]$BlockBytes.Length)
      $MetadataWriter.Write([uint32]((Get-BinaryCrc32 -Bytes $Content) -bxor [uint32]::MaxValue))
      $MetadataWriter.Write([Text.Encoding]::UTF8.GetBytes('split.txt'))
      $MetadataWriter.Write([byte]0)
    } finally { $MetadataWriter.Dispose() }
    $Metadata = $MetadataStream.ToArray()
    $MetadataStream.Dispose()

    $Pattern = 'disk%02i.gea'
    $HeaderSize = 73 + [Text.Encoding]::UTF8.GetByteCount($Pattern) + 1 + $Metadata.Length
    $MainDataLength = 5
    $ArchiveFileSize = $HeaderSize + $MainDataLength
    $LastVolumeSize = 10 + $BlockBytes.Length - $MainDataLength
    $UniqueId = [uint32]0x13572468

    $Output = [IO.MemoryStream]::new()
    $Writer = [IO.BinaryWriter]::new($Output, [Text.Encoding]::UTF8, $true)
    try {
      $Writer.Write([Text.Encoding]::ASCII.GetBytes("GEA`0"))
      $Writer.Write([uint16]0)
      $Writer.Write($UniqueId)
      $Writer.Write([byte]2)
      $Writer.Write([byte]0)
      $Writer.Write([long]0)
      $Writer.Write([uint32]0)
      $Writer.Write([uint16]2)
      $Writer.Write([uint32]$HeaderSize)
      $Writer.Write([long]$BlockBytes.Length)
      $Writer.Write([uint32]$Metadata.Length)
      $Writer.Write([long]$ArchiveFileSize)
      $Writer.Write([long]$LastVolumeSize)
      $Writer.Write([long]$LastVolumeSize)
      $Writer.Write([uint32]0)
      $Writer.Write([byte]8)
      $Writer.Write([byte]1)
      $Writer.Write([byte]1)
      $Writer.Write([Text.Encoding]::UTF8.GetBytes($Pattern))
      $Writer.Write([byte]0)
      $Writer.Write($Metadata)
      $Writer.Write($BlockBytes, 0, $MainDataLength)
    } finally { $Writer.Dispose() }
    [IO.File]::WriteAllBytes($Path, $Output.ToArray())
    $Output.Dispose()

    $Companion = [IO.MemoryStream]::new()
    $CompanionWriter = [IO.BinaryWriter]::new($Companion, [Text.Encoding]::UTF8, $true)
    try {
      $CompanionWriter.Write([Text.Encoding]::ASCII.GetBytes("GEA`0"))
      $CompanionWriter.Write([uint16]1)
      $CompanionWriter.Write($UniqueId)
      $CompanionWriter.Write($BlockBytes, $MainDataLength, $BlockBytes.Length - $MainDataLength)
    } finally { $CompanionWriter.Dispose() }
    [IO.File]::WriteAllBytes($CompanionPath, $Companion.ToArray())
    $Companion.Dispose()
  }
}

Describe 'CreateInstall static parser' {
  It 'Should parse and expand a bounded GEA v2 stored file' {
    $FixturePath = Join-Path $Script:FixtureDirectory 'synthetic-createinstall.exe'
    $DestinationPath = Join-Path $Script:FixtureDirectory 'createinstall-expanded'
    New-TestCreateInstallFixture -Path $FixturePath
    Remove-Item -LiteralPath $DestinationPath -Recurse -Force -ErrorAction SilentlyContinue

    InModuleScope CreateInstall -Parameters @{ FixturePath = $FixturePath; DestinationPath = $DestinationPath } {
      param($FixturePath, $DestinationPath)
      Mock Get-PEOverlayOffset { 512 }
      Mock Get-PERequestedExecutionLevel { 'requireAdministrator' }
      $Info = Get-CreateInstallInfo -Path $FixturePath
      $Files = @(Expand-CreateInstallInstaller -Path $FixturePath -DestinationPath $DestinationPath -CollisionAction Rename)

      $Info.GEA.MajorVersion | Should -Be 2
      $Info.GEA.EntryCount | Should -Be 1
      $Info.GEA.CompressionMethods | Should -Be @('Store')
      $Info.Scope | Should -Be 'machine'
      $Info.ProductCode | Should -BeNullOrEmpty
      $Info.UninstallRegistrations | Should -BeNullOrEmpty
      $Info.CanExpand | Should -BeTrue
      $Files.Name | Should -Be @('payload.txt')
      Get-Content -LiteralPath $Files[0].FullName -Raw | Should -Be 'static CreateInstall payload'
    }
  }

  It 'Should decode a source-backed LZGE order-six regression vector' {
    InModuleScope CreateInstall {
      Import-CreateInstallLzgeDecoder
      # Compressed dlgsets.res block from the external real-installer fixture.
      $Compressed = [Convert]::FromBase64String('SbGuB7oAAABax+/4Rks3R5B1UJUlTtymSUq5CSdFqE7FOjuEfVOqp4HoAdnk1Qzu66kVbwObkpO+52PRlK48jwueFvTzw7nh4btvQ8O6vJ/dHs06vBt13o1vDvvQCzWiROqTeN0Ij3bS6qwwSAQDJYwjAMQvzFaPjeW6fvatqXmx+he4pKKr5aRt0cbRGrvU7MYyzQMogmcs4PQqsFyi1IVV/L1Wxnf/L2i4Ql/L32asbki9hI49IzZkk8TmmbobK6Jtl4WJDX03EypK69jr54v9ArD7XjZ3TfHQpnmaZjG9W9Oo52VMXW+L0eoni7q/3fz1KttSBRXm5LdFfeTkKSql8ESTfmbvi0U1jDMiof4F9dwsqVzn2Rpex+P4Zb/x/ZCYpvcXhA==')
      $Decoded = [Dumplings.Gentee.LzgeDecoder]::Decode($Compressed, 588)

      $Decoded.Length | Should -Be 588
      [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Decoded)) |
        Should -Be 'F28B2E9BAF05FFC72B3059C354EA35A10AA65AE3A574B7110885545699B265CD'
    }
  }

  It 'Should reject a truncated LZGE stream and remove its partial output' {
    $FixturePath = Join-Path $Script:FixtureDirectory 'truncated-lzge.gea'
    $DestinationPath = Join-Path $Script:FixtureDirectory 'truncated-lzge-expanded'
    New-TestCreateInstallFixture -Path $FixturePath -PrefixLength 0

    InModuleScope CreateInstall -Parameters @{ FixturePath = $FixturePath; DestinationPath = $DestinationPath } {
      param($FixturePath, $DestinationPath)
      $Layout = Get-CreateInstallArchiveLayout -Path $FixturePath
      $Segment = $Layout.DataSegments[0]
      $Block = @(Get-CreateInstallBlockInfo -Layout $Layout -Entry $Layout.Entries[0])[0]
      $Bytes = [IO.File]::ReadAllBytes($FixturePath)
      # Keep the GEA framing valid but make the stored bytes an invalid LZGE bitstream.
      $Bytes[$Segment.PhysicalOffset + $Block.HeaderOffset] = 0x90
      [Array]::Clear($Bytes, [int]($Segment.PhysicalOffset + $Block.DataOffset), [int]$Block.CompressedSize)
      [IO.File]::WriteAllBytes($FixturePath, $Bytes)

      { Expand-CreateInstallInstaller -Path $FixturePath -DestinationPath $DestinationPath -CollisionAction Error } | Should -Throw '*LZGE*'
      Test-Path -LiteralPath (Join-Path $DestinationPath 'payload.txt') | Should -BeFalse
    }
  }

  It 'Should reject a selected file above the output limit without writing it' {
    $FixturePath = Join-Path $Script:FixtureDirectory 'createinstall-output-limit.gea'
    $DestinationPath = Join-Path $Script:FixtureDirectory 'output-limit-expanded'
    New-TestCreateInstallFixture -Path $FixturePath -PrefixLength 0

    { Expand-CreateInstallInstaller -Path $FixturePath -DestinationPath $DestinationPath -Name 'payload.txt' -MaximumExpandedBytes 1 -CollisionAction Error } |
      Should -Throw '*exceeds the configured output limit*'
    Test-Path -LiteralPath (Join-Path $DestinationPath 'payload.txt') | Should -BeFalse
  }

  It 'Should parse a standalone GEA image such as the SETUP_TEMP resource' {
    $FixturePath = Join-Path $Script:FixtureDirectory 'synthetic-createinstall-standalone.gea'
    New-TestCreateInstallFixture -Path $FixturePath -PrefixLength 0

    InModuleScope CreateInstall -Parameters @{ FixturePath = $FixturePath } {
      param($FixturePath)
      $Layout = Get-CreateInstallArchiveLayout -Path $FixturePath

      $Layout.ArchiveOffset | Should -Be 0
      $Layout.Entries.FullName | Should -Be @('payload.txt')
    }
  }

  It 'Should preserve metadata and safely stream a split GEA volume set' {
    $FixturePath = Join-Path $Script:FixtureDirectory 'split-main.gea'
    $CompanionPath = Join-Path $Script:FixtureDirectory 'disk02.gea'
    $DestinationPath = Join-Path $Script:FixtureDirectory 'split-expanded'
    New-TestCreateInstallMultiVolumeFixture -Path $FixturePath -CompanionPath $CompanionPath

    InModuleScope CreateInstall -Parameters @{ FixturePath = $FixturePath; CompanionPath = $CompanionPath; DestinationPath = $DestinationPath } {
      param($FixturePath, $CompanionPath, $DestinationPath)
      Mock Get-PERequestedExecutionLevel { $null }

      $Layout = Get-CreateInstallArchiveLayout -Path $FixturePath
      $Layout.VolumeCount | Should -Be 2
      $Layout.AllVolumesAvailable | Should -BeTrue
      $Layout.DataSegments | Should -HaveCount 2
      $Layout.VolumeFiles[1].VolumeNumber | Should -Be 1
      $Files = @(Expand-CreateInstallInstaller -Path $FixturePath -DestinationPath $DestinationPath -CollisionAction Error)
      Get-Content -LiteralPath $Files[0].FullName -Raw | Should -Be 'split CreateInstall payload'

      Remove-Item -LiteralPath $CompanionPath -Force
      $Info = Get-CreateInstallInfo -Path $FixturePath
      $Info.GEA.AllVolumesAvailable | Should -BeFalse
      $Info.GEA.MissingVolumes | Should -HaveCount 1
      $Info.CanExpand | Should -BeFalse
      $Info.Diagnostics.Id | Should -Contain 'CreateInstall.Archive.VolumeMissing'
      { Expand-CreateInstallInstaller -Path $FixturePath -DestinationPath $DestinationPath -CollisionAction Error } | Should -Throw '*companion volume*unavailable*'
    }
  }

  It 'Should reject companion volumes from another GEA archive' {
    $FixturePath = Join-Path $Script:FixtureDirectory 'split-integrity-main.gea'
    $CompanionPath = Join-Path $Script:FixtureDirectory 'disk02.gea'
    New-TestCreateInstallMultiVolumeFixture -Path $FixturePath -CompanionPath $CompanionPath
    $Bytes = [IO.File]::ReadAllBytes($CompanionPath)
    $Bytes[6] = $Bytes[6] -bxor 0xFF
    [IO.File]::WriteAllBytes($CompanionPath, $Bytes)

    InModuleScope CreateInstall -Parameters @{ FixturePath = $FixturePath } {
      param($FixturePath)
      { Get-CreateInstallArchiveLayout -Path $FixturePath } | Should -Throw '*does not belong to this archive*'
    }
  }

  It 'Should classify official CreateInstall <Version> media through structural archive and ARP profiles' -ForEach @(
    @{ Version = '5.9.0'; FixtureName = 'CreateInstall.Builder.5.9.0.exe'; Sha256 = '0FA71D24ED44035B15055A5356CD76BD76D43A16EC136A65F82B00928E91AB15'; ArchiveProfile = 'GEA1'; AddRemoveProfile = 'Legacy3'; ProductCode = 'CreateInstall'; EntryCount = 431; WritesNoModify = $false }
    @{ Version = '5.19.1'; FixtureName = 'CreateInstall.Builder.5.19.1.exe'; Sha256 = 'DA515094D2A287CB402FA5B2B551BF668498A24BBC20C543D3E415799E15B06E'; ArchiveProfile = 'GEA1'; AddRemoveProfile = 'Legacy3'; ProductCode = 'CreateInstall'; EntryCount = 596; WritesNoModify = $false }
    @{ Version = '6.0.0'; FixtureName = 'CreateInstall.Builder.6.0.0.exe'; Sha256 = '496E27D83EB5AB8FB4228D5D422DAB5FFA0461A81B76580DB71CD57941DDC95D'; ArchiveProfile = 'GEA1'; AddRemoveProfile = 'Legacy3'; ProductCode = 'CreateInstall'; EntryCount = 605; WritesNoModify = $false }
    @{ Version = '6.3.3'; FixtureName = 'CreateInstall.Builder.6.3.3.exe'; Sha256 = '3A32FB655FD7A47215B4ADF0350DA1653F6B108260C2212B1164EED5F131EFA6'; ArchiveProfile = 'GEA1'; AddRemoveProfile = 'Legacy3'; ProductCode = 'CreateInstall'; EntryCount = 623; WritesNoModify = $false }
    @{ Version = '6.4.0'; FixtureName = 'CreateInstall.Builder.6.4.0.exe'; Sha256 = '4B61EA517EE0B5AA1453363E09D3B1036D3A2E261B2A95356D557EAC1C31132E'; ArchiveProfile = 'GEA1'; AddRemoveProfile = 'Scoped4'; ProductCode = 'CreateInstall'; EntryCount = 635; WritesNoModify = $false }
    @{ Version = '7.0.6'; FixtureName = 'CreateInstall.Builder.7.0.6.exe'; Sha256 = '1243CC0DED031C68E75583F2A7E6FC7AD5CDCA042C621B922E232BC82DC92488'; ArchiveProfile = 'GEA1'; AddRemoveProfile = 'Scoped4'; ProductCode = 'CreateInstall'; EntryCount = 631; WritesNoModify = $false }
    @{ Version = '7.0.19'; FixtureName = 'CreateInstall.Builder.7.0.19.exe'; Sha256 = '1538F0CC02B5DC9D824471313C7A8919A87CE8F24E19C4C27F5C957B3F871A62'; ArchiveProfile = 'GEA1'; AddRemoveProfile = 'Scoped4'; ProductCode = 'CreateInstall'; EntryCount = 630; WritesNoModify = $false }
    @{ Version = '7.0.26'; FixtureName = 'CreateInstall.Builder.7.0.26.exe'; Sha256 = '17948F38CFA87BB333DED387CFC89D1BE618C430183985B9DD6EF58B62D5DBE1'; ArchiveProfile = 'GEA1'; AddRemoveProfile = 'Policy4'; ProductCode = 'CreateInstall'; EntryCount = 630; WritesNoModify = $true }
    @{ Version = '7.1.3'; FixtureName = 'CreateInstall.Builder.7.1.3.exe'; Sha256 = '2A37DE3516E6698B6DAEEB3EB90E691CABD17EC73287F225DC82BA456E78111A'; ArchiveProfile = 'GEA1'; AddRemoveProfile = 'Policy4'; ProductCode = 'CreateInstall'; EntryCount = 633; WritesNoModify = $true }
    @{ Version = '7.1.7'; FixtureName = 'CreateInstall.Builder.7.1.7.exe'; Sha256 = '9529AF370EC0F3328ABB66D0417CAF49E262D054CEE7B685FEE888C7FAC81C44'; ArchiveProfile = 'GEA1'; AddRemoveProfile = 'Extended5'; ProductCode = 'CreateInstall'; EntryCount = 635; WritesNoModify = $true }
    @{ Version = '7.4.0'; FixtureName = 'CreateInstall.Builder.7.4.0.exe'; Sha256 = 'E060C09D45F7ACBF929B4BEE7EB892AEBAF7047AFA5AE3D0449EEEABD5AC6766'; ArchiveProfile = 'GEA1'; AddRemoveProfile = 'Extended5'; ProductCode = 'CreateInstall'; EntryCount = 652; WritesNoModify = $true }
    @{ Version = '8.0.1'; FixtureName = 'CreateInstall.Builder.8.0.1.exe'; Sha256 = '1D0105E0066958D478C22CFAB7FA362E6023F487C5B9950E6E4FE4A8744F81A8'; ArchiveProfile = 'GEA2'; AddRemoveProfile = 'Extended5'; ProductCode = 'CreateInstall'; EntryCount = 665; WritesNoModify = $true }
  ) {
    $FixturePath = Resolve-DumplingsTestFixturePath -RelativePath (Resolve-DumplingsTestFixtureCatalogPath -Name $FixtureName)
    if (-not (Test-DumplingsTestFixtureCacheEntry -Path $FixturePath -Sha256 $Sha256)) {
      Set-ItResult -Skipped -Because "Cache the official CreateInstall $Version builder fixture."
      return
    }

    $Info = Get-CreateInstallInfo -Path $FixturePath

    $Info.DisplayVersion | Should -Be $Version
    $Info.GEA.ArchiveProfile | Should -Be $ArchiveProfile
    $Info.GEA.EntryCount | Should -Be $EntryCount
    $Info.GenteeProgram.VersionMajor | Should -Be 4
    $Info.GenteeProgram.VersionMinor | Should -Be 0
    $Info.GenteeProgram.AddRemoveProfile | Should -Be $AddRemoveProfile
    $Info.InstallGroupRoute | Should -Be ($Version -eq '5.9.0' ? 'Direct5' : 'Extended6')
    $Info.InstalledFiles | Should -HaveCount $EntryCount
    $Info.ProductCode | Should -Be $ProductCode
    $Info.Scope | Should -Be 'machine'
    $Info.UninstallRegistrations | Should -HaveCount 1
    $Info.UninstallRegistrations[0] | Should -Not -BeNullOrEmpty
    $Info.DefaultInstallLocation | Should -Be '%ProgramFiles(x86)%\CreateInstall'
    $Info.UninstallString | Should -Be '"%ProgramFiles(x86)%\CreateInstall\uninstall.exe"'
    $Info.AppsAndFeaturesEntries[0].PSObject.Properties.Name | Should -Not -Contain 'UninstallString'
    @($Info.RegistryWrites | Where-Object Name -EQ 'NoModify').Count | Should -Be ([int]$WritesNoModify)
    if ($Version -ne '5.9.0') {
      $Info.SupportsSilentInstallation | Should -BeTrue
      $Info.InstallModes | Should -Be @('interactive', 'silent', 'silentWithProgress')
      $Info.InstallerSwitches.Silent | Should -Be '-silent'
      $Info.InstallerSwitches.SilentWithProgress | Should -Be '-silent'
    } else {
      $Info.SupportsSilentInstallation | Should -BeFalse
      $Info.InstallModes | Should -Be @('interactive')
      @($Info.InstallerSwitches.Keys).Count | Should -Be 0
    }
    $Info.Diagnostics.Kind | Should -Not -Contain 'Invalid'
  }

  It 'Should let later custom registry values override generated ARP values' {
    InModuleScope CreateInstall {
      $Writes = @(
        [pscustomobject]@{ Root = 'HKLM'; RegistryView = '32-bit'; Key = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\Generated'; Name = 'DisplayName'; Value = 'Generated name'; Type = 'REG_SZ'; IsConditional = $false }
        [pscustomobject]@{ Root = 'HKLM'; RegistryView = '32-bit'; Key = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\Generated'; Name = 'Publisher'; Value = 'Generated publisher'; Type = 'REG_SZ'; IsConditional = $false }
        [pscustomobject]@{ Root = 'HKLM'; RegistryView = '32-bit'; Key = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\Generated'; Name = 'DisplayName'; Value = 'Custom name'; Type = 'REG_SZ'; IsConditional = $false }
        [pscustomobject]@{ Root = 'HKLM'; RegistryView = '32-bit'; Key = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\Hidden'; Name = 'DisplayName'; Value = 'Hidden name'; Type = 'REG_SZ'; IsConditional = $false }
        [pscustomobject]@{ Root = 'HKLM'; RegistryView = '32-bit'; Key = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\Hidden'; Name = 'SystemComponent'; Value = 1; Type = 'REG_DWORD'; IsConditional = $false }
      )

      $Evidence = Get-CreateInstallArpEvidence -RegistryWrite $Writes

      $Evidence.VisibleEntries | Should -HaveCount 1
      $Evidence.VisibleEntries[0].DisplayName | Should -Be 'Custom name'
      $Evidence.ProductCodes | Should -Be @('Generated')
      $Evidence.Scopes | Should -Be @('machine')
      $Evidence.AppsAndFeaturesEntries | Should -HaveCount 1
      $Evidence.Entries | Should -HaveCount 2
      $Evidence.Diagnostics.Id | Should -Be @('CreateInstall.ARP.Hidden')
    }
  }

  It 'Should promote conditional registry evidence only to fields addressed by its key' {
    InModuleScope CreateInstall {
      Get-CreateInstallRegistryAffectedField -Root HKLM -Key 'Software\Vendor\Product' | Should -BeNullOrEmpty
      Get-CreateInstallRegistryAffectedField -Root HKLM -Key 'Software\Microsoft\Windows\CurrentVersion\Uninstall\Product' | Should -Be @('ProductCode', 'AppsAndFeaturesEntries')
      Get-CreateInstallRegistryAffectedField -Root HKCU -Key 'Software\Classes\.example' | Should -Be @('Protocols', 'FileExtensions')
      Get-CreateInstallRegistryAffectedField -Root HKCU -Key 'Software\#dynamic#' -UnresolvedMacros dynamic | Should -Be @('ProductCode', 'AppsAndFeaturesEntries', 'Protocols', 'FileExtensions')
    }
  }

  It 'Should recover source-backed system operations from stripped Gentee routines' {
    InModuleScope CreateInstall {
      $ListStream = [IO.MemoryStream]::new()
      $ListWriter = [IO.BinaryWriter]::new($ListStream, [Text.Encoding]::UTF8, $true)
      function Add-TestList {
        param([string[][]]$Rows)
        $Offset = [uint32]$ListStream.Position
        $ListWriter.Write([uint32]$Rows.Count)
        foreach ($Row in $Rows) {
          foreach ($Value in $Row) {
            $ListWriter.Write([Text.Encoding]::UTF8.GetBytes($Value))
            $ListWriter.Write([byte]0)
          }
        }
        return $Offset
      }
      $EnvironmentOffset = Add-TestList -Rows (, [string[]]@('DUMPLINGS_CREATEINSTALL', '#setuppath#', '2', '', 'environment evidence'))
      $FontOffset = Add-TestList -Rows (, [string[]]@('#fontpath#', 'evidence.ttf', 'Evidence Font', '1', '', 'font evidence'))
      $ComOffset = Add-TestList -Rows (, [string[]]@('#setuppath#', 'evidence.dll', '1', '', 'comresult', 'COM evidence'))
      $DotNetOffset = Add-TestList -Rows (, [string[]]@('#setuppath#', 'evidence.net.dll', '4', '/tlb', '', '.NET evidence'))
      $ListWriter.Dispose()
      $ListBytes = $ListStream.ToArray()
      $ListStream.Dispose()

      function New-TestCommand {
        param([uint32]$Command, [object]$Operand, [int]$Index)
        [pscustomobject]@{ Command = $Command; Operand = $Operand; Index = $Index; Offset = 0x1000 + $Index }
      }
      function New-TestFunction {
        param([uint32]$Id, [uint32]$ParameterCount, [string]$LiteralText, [object[]]$Commands, [int]$Size = 256, [string[]]$StringLiterals = @(), [object[]]$ExternalCalls = @())
        [pscustomobject]@{ Record = [pscustomobject]@{ Id = $Id; Name = ''; Size = $Size; Offset = $Id; PayloadOffset = 0; EndOffset = 0 }; ParameterCount = $ParameterCount; LiteralText = $LiteralText; Commands = @($Commands); StringLiterals = $StringLiterals; ExternalCalls = $ExternalCalls }
      }

      $CallerCommands = [Collections.Generic.List[object]]::new()
      $AddCommand = { param([uint32]$Command, [object]$Operand) $CallerCommands.Add((New-TestCommand -Command $Command -Operand $Operand -Index $CallerCommands.Count)) }
      & $AddCommand 25 $EnvironmentOffset; & $AddCommand 100 $null
      & $AddCommand 34 'PATH'; & $AddCommand 34 '#setuppath#\bin'; & $AddCommand 25 ([uint32]3); & $AddCommand 34 ''; & $AddCommand 101 $null
      & $AddCommand 34 'PATH'; & $AddCommand 34 '#setuppath#\old'; & $AddCommand 25 ([uint32]1); & $AddCommand 34 ''; & $AddCommand 102 $null
      & $AddCommand 34 'PATH'; & $AddCommand 34 '#setuppath#\unknown'; & $AddCommand 25 ([uint32]2); & $AddCommand 34 ''; & $AddCommand 103 $null
      foreach ($Value in @('x64', '00000101', 'or', 'checkret', 'Visual C++ is required', '')) { & $AddCommand 34 $Value }; & $AddCommand 120 $null
      foreach ($Value in @('#setuppath#', 'service.exe', 'DumplingsService', 'Dumplings Service', 'Parser evidence service')) { & $AddCommand 34 $Value }
      & $AddCommand 25 ([uint32]3); & $AddCommand 25 ([uint32]1); & $AddCommand 34 ''; & $AddCommand 111 $null
      & $AddCommand 25 $FontOffset; & $AddCommand 130 $null
      & $AddCommand 25 $ComOffset; & $AddCommand 131 $null
      & $AddCommand 25 $DotNetOffset; & $AddCommand 132 $null

      $Functions = [Collections.Generic.Dictionary[uint32, object]]::new()
      $Functions[100] = New-TestFunction 100 1 'Environment'
      $Functions[101] = New-TestFunction 101 4 'Environment g_append' @() 256 @('g_append', 'g_append', ';', 'Environment')
      $Functions[102] = New-TestFunction 102 4 'Environment g_append' @() 256 @('g_append', 'Environment', '', 'g_append', 'g_append', ';', 'Environment')
      $Functions[103] = New-TestFunction 103 4 'Environment g_append' @() 256 @('Environment', 'g_append')
      $Functions[110] = New-TestFunction 110 6 'System\CurrentControlSet\Services\'
      $Functions[111] = New-TestFunction 111 7 '' @((New-TestCommand 110 $null 0))
      $Functions[120] = New-TestFunction 120 6 'SOFTWARE\Classes\Installer\Products\ RuntimeMinimum'
      $Functions[130] = New-TestFunction 130 1 'Software\Microsoft\Windows NT\CurrentVersion\Fonts'
      $Functions[131] = New-TestFunction 131 1 '#syspath#\regsvr32.exe /s isdllok'
      $Functions[132] = New-TestFunction 132 1 'RegAsm.exe /s /codebase'
      $Functions[200] = New-TestFunction 200 0 '' $CallerCommands.ToArray() 4096
      $Program = [pscustomobject]@{ FunctionIndex = $Functions }
      $Project = [pscustomobject]@{ Variables = [ordered]@{ setuppath = '#progfiles#\Evidence' }; BufferData = $ListBytes }

      $Environment = Get-CreateInstallEnvironmentEvidence -Program $Program -ProjectVariableEvidence $Project -Is32Bit $true
      $Prerequisite = Get-CreateInstallPrerequisiteEvidence -Program $Program -ProjectVariableEvidence $Project -Is32Bit $true
      $Service = Get-CreateInstallServiceEvidence -Program $Program -ProjectVariableEvidence $Project -Is32Bit $true
      $Registration = Get-CreateInstallRegistrationEvidence -Program $Program -ProjectVariableEvidence $Project -Is32Bit $true

      $Environment.EnvironmentChanges | Should -HaveCount 4
      ($Environment.EnvironmentChanges | Where-Object Operation -EQ Set).Value | Should -Be '%ProgramFiles(x86)%\Evidence'
      ($Environment.EnvironmentChanges | Where-Object Operation -EQ Append).Scope | Should -Be 'both'
      ($Environment.EnvironmentChanges | Where-Object Operation -EQ Remove).Value | Should -Be '%ProgramFiles(x86)%\Evidence\old'
      ($Environment.EnvironmentChanges | Where-Object Operation -EQ AppendOrRemove).Scope | Should -Be 'user'
      $Environment.Diagnostics.Id | Should -Contain 'CreateInstall.Environment.AppendDeleteAmbiguous'
      $Prerequisite.PrerequisiteChecks | Should -HaveCount 1
      $Prerequisite.PrerequisiteChecks[0].Versions | Should -Be @('2015', '2019')
      $Prerequisite.PrerequisiteChecks[0].Architecture | Should -Be 'x64'
      $Prerequisite.PrerequisiteChecks[0].PackageDependencyCandidates | Should -Be @('Microsoft.VCRedist.2015+.x64')
      $Service.Services | Should -HaveCount 1
      $Service.Services[0].BinaryPath | Should -Be '%ProgramFiles(x86)%\Evidence\service.exe'
      $Service.Services[0].StartType | Should -Be 'Manual'
      $Service.Services[0].StartAfterInstall | Should -BeFalse
      $Registration.Registrations | Should -HaveCount 3
      $Registration.Registrations.Kind | Should -Be @('Font', 'Com', 'DotNetAssembly')
      ($Registration.Registrations | Where-Object Kind -EQ DotNetAssembly).Framework | Should -Be '.NET Framework 4.x x64'
    }
  }

  It 'Should recover source-backed file, download, task, service, archive, and INI operations' {
    InModuleScope CreateInstall {
      $ListStream = [IO.MemoryStream]::new()
      $ListWriter = [IO.BinaryWriter]::new($ListStream, [Text.Encoding]::UTF8, $true)
      function Add-OperationList {
        param([string[][]]$Rows)
        $Offset = [uint32]$ListStream.Position
        $ListWriter.Write([uint32]$Rows.Count)
        foreach ($Row in $Rows) { foreach ($Value in $Row) { $ListWriter.Write([Text.Encoding]::UTF8.GetBytes($Value)); $ListWriter.Write([byte]0) } }
        return $Offset
      }
      $CopyOffset = Add-OperationList -Rows (, [string[]]@('#exepath#', 'source.dat', '#setuppath#', 'copied.dat', '1', '', 'copy'))
      $DownloadOffset = Add-OperationList -Rows (, [string[]]@('payload.bin', '#setuppath#', 'cache', '', '1', '', 'downloadResult', 'download'))
      $IniSetOffset = Add-OperationList -Rows (, [string[]]@('Theme', 'Dark', '', '0', 'setting'))
      $IniDeleteOffset = Add-OperationList -Rows (, [string[]]@('Legacy', '', 'delete'))
      $ListWriter.Dispose()
      $ListBytes = $ListStream.ToArray()
      $ListStream.Dispose()

      function New-OperationCommand {
        param([uint32]$Command, [object]$Operand, [int]$Index)
        [pscustomobject]@{ Command = $Command; Operand = $Operand; Index = $Index; Offset = 0x4000 + $Index }
      }
      function New-OperationFunction {
        param([uint32]$Id, [uint32]$ParameterCount, [string[]]$StringLiterals = @(), [string[]]$ExternalNames = @(), [object[]]$Commands = @())
        $ExternalCalls = @($ExternalNames | ForEach-Object { [pscustomobject]@{ Name = $_; Library = 'fixture.dll' } })
        [pscustomobject]@{ Record = [pscustomobject]@{ Id = $Id; Name = ''; Size = 256; Offset = $Id; PayloadOffset = 0; EndOffset = 0 }; ParameterCount = $ParameterCount; LiteralText = $StringLiterals -join ' '; StringLiterals = $StringLiterals; ExternalCalls = $ExternalCalls; Commands = @($Commands) }
      }
      $CallerCommands = [Collections.Generic.List[object]]::new()
      $AddCommand = { param([uint32]$Command, [object]$Operand) $CallerCommands.Add((New-OperationCommand -Command $Command -Operand $Operand -Index $CallerCommands.Count)) }

      foreach ($Value in @('#username#', 'Evidence Task', '#setuppath#', 'task.exe', '--run', '#setuppath#', 'work', 'Task comment')) { & $AddCommand 34 $Value }
      & $AddCommand 25 ([uint32]1)
      foreach ($Value in @('+2', '1', '', '')) { & $AddCommand 34 $Value }
      & $AddCommand 300 $null
      & $AddCommand 34 'Old Task'; & $AddCommand 34 ''; & $AddCommand 301 $null
      foreach ($Value in @('#exepath#', 'source.dat', '#setuppath#', 'direct.dat')) { & $AddCommand 34 $Value }
      & $AddCommand 25 ([uint32]1); & $AddCommand 25 ([uint32]3); & $AddCommand 34 ''; & $AddCommand 302 $null
      & $AddCommand 25 $CopyOffset; & $AddCommand 303 $null
      & $AddCommand 34 'https://downloads.example.test/base'; & $AddCommand 25 $DownloadOffset; & $AddCommand 25 ([uint32]1); & $AddCommand 304 $null
      foreach ($Value in @('#setuppath#', 'payload.7z', '#setuppath#', 'seven', '', '*.exe', '*.pdb')) { & $AddCommand 34 $Value }
      & $AddCommand 25 ([uint32]2); & $AddCommand 305 $null
      foreach ($Value in @('#setuppath#', 'payload.cab', '#setuppath#', 'cabinet', '', '*.*')) { & $AddCommand 34 $Value }
      & $AddCommand 25 ([uint32]2); & $AddCommand 306 $null
      foreach ($Value in @('#setuppath#', 'payload.zip', '#setuppath#', 'zip', '')) { & $AddCommand 34 $Value }
      & $AddCommand 25 ([uint32]516); & $AddCommand 307 $null
      foreach ($Value in @('#setuppath#', 'settings.ini', 'General')) { & $AddCommand 34 $Value }
      & $AddCommand 25 $IniSetOffset; & $AddCommand 25 ([uint32]1); & $AddCommand 25 ([uint32]1); & $AddCommand 308 $null
      foreach ($Value in @('#setuppath#', 'settings.ini', 'General')) { & $AddCommand 34 $Value }
      & $AddCommand 25 $IniDeleteOffset; & $AddCommand 25 ([uint32]1); & $AddCommand 25 ([uint32]1); & $AddCommand 309 $null
      & $AddCommand 34 ''; & $AddCommand 34 'EvidenceService'; & $AddCommand 310 $null
      & $AddCommand 34 ''; & $AddCommand 34 'EvidenceService'; & $AddCommand 311 $null
      & $AddCommand 34 ''; & $AddCommand 34 'EvidenceService'; & $AddCommand 312 $null

      $Functions = [Collections.Generic.Dictionary[uint32, object]]::new()
      $Functions[300] = New-OperationFunction -Id 300 -ParameterCount 11 -ExternalNames newtask
      $Functions[301] = New-OperationFunction -Id 301 -ParameterCount 2 -ExternalNames deltask
      $Functions[302] = New-OperationFunction -Id 302 -ParameterCount 5 -StringLiterals @('errdir', 'errfile', 'ginst_dir', 'ginst_file')
      $Functions[303] = New-OperationFunction -Id 303 -ParameterCount 1 -StringLiterals reboot
      $Functions[304] = New-OperationFunction -Id 304 -ParameterCount 3 -StringLiterals @('#download#', 'dwn_progsize', 'Pdownloads')
      $Functions[305] = New-OperationFunction -Id 305 -ParameterCount 6 -StringLiterals @('result7z', 'Decompressing error while reading archive')
      $Functions[306] = New-OperationFunction -Id 306 -ParameterCount 5 -StringLiterals @('input is not a cabinet archive!', 'ginst_dir', 'ginst_file')
      $Functions[307] = New-OperationFunction -Id 307 -ParameterCount 4 -StringLiterals @('decompzip.vbs', 'Shell.Application')
      $Functions[308] = New-OperationFunction -Id 308 -ParameterCount 5 -ExternalNames @('GetPrivateProfileStringW', 'WritePrivateProfileStringW')
      $Functions[309] = New-OperationFunction -Id 309 -ParameterCount 5 -ExternalNames WritePrivateProfileStringW
      $Functions[310] = New-OperationFunction -Id 310 -ParameterCount 1 -ExternalNames StartServiceW
      $Functions[311] = New-OperationFunction -Id 311 -ParameterCount 1 -ExternalNames ControlService
      $Functions[312] = New-OperationFunction -Id 312 -ParameterCount 1 -ExternalNames DeleteService
      $Functions[400] = New-OperationFunction -Id 400 -ParameterCount 0 -Commands ($CallerCommands.ToArray())
      $Program = [pscustomobject]@{ FunctionIndex = $Functions }
      $Project = [pscustomobject]@{ Variables = [ordered]@{ setuppath = '#progfiles#\Evidence'; exepath = 'C:\Setup'; username = 'FixtureUser' }; BufferData = $ListBytes }

      $Tasks = Get-CreateInstallScheduledTaskEvidence -Program $Program -ProjectVariableEvidence $Project -Is32Bit $true
      $Files = Get-CreateInstallFileOperationEvidence -Program $Program -ProjectVariableEvidence $Project -Is32Bit $true
      $Downloads = Get-CreateInstallDownloadEvidence -Program $Program -ProjectVariableEvidence $Project -Is32Bit $true
      $Archives = Get-CreateInstallArchiveOperationEvidence -Program $Program -ProjectVariableEvidence $Project -Is32Bit $true
      $Configuration = Get-CreateInstallConfigurationEvidence -Program $Program -ProjectVariableEvidence $Project -Is32Bit $true
      $Services = Get-CreateInstallServiceEvidence -Program $Program -ProjectVariableEvidence $Project -Is32Bit $true

      $Tasks.ScheduledTasks.Operation | Should -Be @('Create', 'Delete')
      $Tasks.ScheduledTasks[0].Executable | Should -Be '%ProgramFiles(x86)%\Evidence\task.exe'
      $Files.FileOperations.Route | Should -Be @('Direct', 'List')
      $Files.FileOperations[1].Destination | Should -Be '%ProgramFiles(x86)%\Evidence\copied.dat'
      $Downloads.Downloads[0].Url | Should -Be 'https://downloads.example.test/base/payload.bin'
      $Downloads.Downloads[0].Destination | Should -Be '%ProgramFiles(x86)%\Evidence\cache\payload.bin'
      $Archives.ArchiveOperations.Format | Should -Be @('7z', 'Cabinet', 'ZIP')
      $Configuration.ConfigurationChanges.Operation | Should -Be @('Set', 'Delete')
      $Configuration.ConfigurationChanges[0].FilePath | Should -Be '%ProgramFiles(x86)%\Evidence\settings.ini'
      $Services.Services.Operation | Should -Be @('Start', 'Stop', 'Delete')
    }
  }

  It 'Should expand a GEA1 LZGE payload from the oldest cached builder' {
    $FixturePath = Resolve-DumplingsTestFixturePath -RelativePath (Resolve-DumplingsTestFixtureCatalogPath -Name 'CreateInstall.Builder.5.9.0.exe')
    if (-not (Test-DumplingsTestFixtureCacheEntry -Path $FixturePath -Sha256 '0FA71D24ED44035B15055A5356CD76BD76D43A16EC136A65F82B00928E91AB15')) {
      Set-ItResult -Skipped -Because 'Cache the official CreateInstall 5.9.0 builder fixture.'
      return
    }
    $DestinationPath = Join-Path $TestDrive 'createinstall-gea1-expanded'

    $Files = @(Expand-CreateInstallInstaller -Path $FixturePath -DestinationPath $DestinationPath -Name 'close.gt' -CollisionAction Error)

    $Files | Should -HaveCount 1
    $Files[0].Length | Should -Be 1215
    (Get-FileHash -LiteralPath $Files[0].FullName -Algorithm SHA256).Hash | Should -Be 'F2C22B0F121E3F2973EBB67FC0D4F9B68E8681CD8A4B855334EA44E12A68C98F'
  }

  It 'Should reject pre-CreateInstall Gentee Installer media rather than weaken GEA detection' -ForEach @(
    @{ Name = 'CreateInstall.Predecessor.ci2000.exe'; Sha256 = '64D04E194898BE7604E374D2AB545AE73DFF336132AE2F2A8D9A4002F648C461' }
    @{ Name = 'CreateInstall.Predecessor.setupgen.exe'; Sha256 = 'F6E425BAFB7057592E631F0D4267CBC5112520A32B2AAE2957DF0BE0405055AE' }
    @{ Name = 'CreateInstall.Predecessor.sgpro.exe'; Sha256 = '2A4C129B04490E66CB40C9C0F57DFA8FE83E4BD5DEA211D911066FC3A90A6E19' }
  ) {
    $FixturePath = Resolve-DumplingsTestFixturePath -RelativePath (Resolve-DumplingsTestFixtureCatalogPath -Name $Name)
    if (-not (Test-DumplingsTestFixtureCacheEntry -Path $FixturePath -Sha256 $Sha256)) { Set-ItResult -Skipped -Because "Cache the predecessor fixture $Name."; return }

    Test-CreateInstall -Path $FixturePath | Should -BeFalse
  }

  It 'Should derive Balabolka ARP identity from its compiled addremoveext call' {
    $FixturePath = Resolve-DumplingsTestFixturePath -RelativePath (Resolve-DumplingsTestFixtureCatalogPath -Name 'CrossPlusA.Balabolka.setup.exe')
    if (-not (Test-Path -LiteralPath $FixturePath)) { Set-ItResult -Skipped -Because 'The official Balabolka CreateInstall fixture is not cached.'; return }

    $Info = Get-CreateInstallInfo -Path $FixturePath

    $Info.ProductCode | Should -Be 'Balabolka'
    $Info.ProductCodeEvidence | Should -Match '^Deterministic CreateInstall uninstall registry writes:'
    $Info.GEA.ArchiveProfile | Should -Be 'GEA2'
    $Info.GenteeProgram.AddRemoveProfile | Should -Be 'Extended5'
    $Info.Scope | Should -Be 'machine'
    $Info.WritesAppsAndFeaturesEntry | Should -BeTrue
    $Info.UninstallRegistrations.UninstallKeyName | Should -Be @('Balabolka')
    $Info.DefaultInstallLocation | Should -Be '%ProgramFiles(x86)%\Balabolka'
    $Info.UninstallString | Should -Be '"%ProgramFiles(x86)%\Balabolka\uninstall.exe"'
    $Info.FileExtensions | Should -Be @('bxt', 'bxz')
    $Info.PayloadArchitectures | Should -Be @('x86')
    $Info.PayloadAnalysisFiles | Should -Contain '%ProgramFiles(x86)%\Balabolka\balabolka.exe'
    $Info.PayloadDependencyInfo.RecommendedPackageDependencyIds | Should -Contain 'Microsoft.VCRedist.2015+.x86'
    $Info.GEA.UnsupportedCompressionMethods | Should -Not -Contain 'PPMd'
    $Info.ConfigurationChanges | Should -HaveCount 6
    @($Info.ConfigurationChanges.FilePath | Sort-Object -Unique) | Should -Be @('%APPDATA%\Balabolka\balabolka.cfg')
    $Info.ConfigurationChanges.Key | Should -Contain 'MinimizeToTray'
    $Info.CanExpand | Should -BeTrue
    $Info.Diagnostics.Id | Should -Contain 'CreateInstall.InstallGroup.ConditionDynamic'
    $Info.Diagnostics.Id | Should -Contain 'CreateInstall.Shortcut.Conditional'
    $Info.Diagnostics.Id | Should -Contain 'CreateInstall.Run.Conditional'
    $Info.Diagnostics.Id | Should -Contain 'CreateInstall.Registry.Conditional'
    $RegistryDiagnostic = $Info.Diagnostics | Where-Object Id -EQ 'CreateInstall.Registry.Conditional'
    $RegistryDiagnostic.AffectedFields | Should -BeNullOrEmpty
    $Info.PrerequisiteChecks | Should -HaveCount 1
    $Info.PrerequisiteChecks[0].Versions | Should -Be @('2019')
    $Info.PrerequisiteChecks[0].PackageDependencyCandidates | Should -Be @('Microsoft.VCRedist.2015+.x86')
    $Info.Diagnostics.Kind | Should -Not -Contain 'Invalid'
    $Expression = @($Info.GenteeExpressions | Where-Object { $_.Operation -eq 'InstallGroup' -and $_.Expression -ceq '@if73_used' })
    $Expression | Should -HaveCount 1
    $Expression[0].ExpressionKind | Should -Be 'FunctionCondition'
    $Expression[0].RequiresReview | Should -BeTrue
    $Expression[0].FunctionFound | Should -BeTrue
    $Expression[0].ReferencedFunction.Name | Should -Be 'if73_used'
    $Expression[0].ReferencedFunction.CommandsTruncated | Should -BeFalse
    $Expression[0].ReferencedFunction.LiteralStrings | Should -Contain 'oswindows'
    $RuntimeVariable = @($Expression[0].Variables | Where-Object Name -EQ 'oswindows')
    $RuntimeVariable | Should -HaveCount 1
    $RuntimeVariable[0].Source | Should -Be 'RuntimeOrUnknown'
    $RuntimeVariable[0].IsDefined | Should -BeFalse
  }

  It 'Should expand source-backed PPMd and solid-continuation payloads from Balabolka' {
    $FixturePath = Resolve-DumplingsTestFixturePath -RelativePath (Resolve-DumplingsTestFixtureCatalogPath -Name 'CrossPlusA.Balabolka.setup.exe')
    if (-not (Test-Path -LiteralPath $FixturePath)) { Set-ItResult -Skipped -Because 'The official Balabolka CreateInstall fixture is not cached.'; return }
    $DestinationPath = Join-Path $Script:FixtureDirectory 'createinstall-ppmd-expanded'
    Remove-Item -LiteralPath $DestinationPath -Recurse -Force -ErrorAction SilentlyContinue

    $Wave = @(Expand-CreateInstallInstaller -Path $FixturePath -DestinationPath $DestinationPath -Name 'clipboard.wav' -CollisionAction Rename)
    $Wave.Length | Should -Be 1
    $Wave[0].Length | Should -Be 10328
    (Get-FileHash -LiteralPath $Wave[0].FullName -Algorithm SHA256).Hash |
      Should -Be 'B2391C7751F6EC3296650D6D15C280DA53B6266E2BF5DEEF15DD729C7DA745ED'

    # This executable spans one model-initializing block and six order-1 continuation blocks,
    # exercising allocator exhaustion and the source-matched glue pass.
    $Executable = @(Expand-CreateInstallInstaller -Path $FixturePath -DestinationPath $DestinationPath -Name 'balabolka.exe' -CollisionAction Rename)
    $Executable.Length | Should -Be 1
    $Executable[0].Length | Should -Be 12807680
    (Get-FileHash -LiteralPath $Executable[0].FullName -Algorithm SHA256).Hash |
      Should -Be '0F1312B1A343A0999A854D32E86CC07A5AC3E46F1883021404D9E44D1D9BB58B'
  }

  It 'Should expand Balabolka 2 MiB LZGE blocks using Gentee 21-bit maxBit capping' {
    $FixturePath = Resolve-DumplingsTestFixturePath -RelativePath (Resolve-DumplingsTestFixtureCatalogPath -Name 'CrossPlusA.Balabolka.setup.exe')
    if (-not (Test-Path -LiteralPath $FixturePath)) { Set-ItResult -Skipped -Because 'The official Balabolka CreateInstall fixture is not cached.'; return }
    $DestinationPath = Join-Path $Script:FixtureDirectory 'createinstall-lzge-2mib-expanded'
    Remove-Item -LiteralPath $DestinationPath -Recurse -Force -ErrorAction SilentlyContinue

    # Entry 173 (VC_redist.x86.exe) begins with an exact 2,097,152-byte (2^21) LZGE block.
    # Gentee 3.6.1 delzge.c caps maxoff to (1 << min(21, lzge_bits(size))) - 1 so maxbit stays 21.
    $Redist = @(Expand-CreateInstallInstaller -Path $FixturePath -DestinationPath $DestinationPath -Name 'VC_redist.x86.exe' -CollisionAction Overwrite)
    $Redist.Length | Should -Be 1
    $Redist[0].Length | Should -Be 6941536
    (Get-FileHash -LiteralPath $Redist[0].FullName -Algorithm SHA256).Hash |
      Should -Be 'F0BAB33A302B3CDB2E11113760D016F54FD3D2632C65BA7834FAC4F0ABD7F1A3'
  }

  It 'Should reject physical and declared GEA PPMd truncation without reading adjacent bytes' {
    $FixturePath = Resolve-DumplingsTestFixturePath -RelativePath (Resolve-DumplingsTestFixtureCatalogPath -Name 'CrossPlusA.Balabolka.setup.exe')
    if (-not (Test-Path -LiteralPath $FixturePath)) { Set-ItResult -Skipped -Because 'The official Balabolka CreateInstall fixture is not cached.'; return }

    InModuleScope CreateInstall -Parameters @{ FixturePath = $FixturePath } {
      param($FixturePath)
      $Layout = Get-CreateInstallArchiveLayout -Path $FixturePath
      $Entry = $Layout.Entries | Where-Object FullName -EQ 'clipboard.wav' | Select-Object -First 1
      $Block = @(Get-CreateInstallBlockInfo -Layout $Layout -Entry $Entry)[0]
      $InputBytes = Read-CreateInstallArchiveLogicalRange -Layout $Layout -Offset $Block.DataOffset -Count ([int]$Block.CompressedSize)
      $Truncated = [byte[]]::new($InputBytes.Length - 1)
      [Array]::Copy($InputBytes, $Truncated, $Truncated.Length)
      Import-CreateInstallPpmdDecoder
      $Decoder = [SharpCompress.Compressors.PPMd.Gentee.GenteePpmdDecoder]::new(
        [int]([uint32]$Layout.MemoryMegabytes * 1MB)
      )
      try {
        $InputStream = [IO.MemoryStream]::new($Truncated, $false)
        try {
          { $Decoder.DecodeBlock($InputStream, $Truncated.Length, [int]$Block.OutputSize, $Block.CompressionOrder) } |
            Should -Throw '*PPMd*'
        } finally { $InputStream.Dispose() }
      } finally { $Decoder.Dispose() }

      # Keep the omitted byte physically available but outside the declared range. This models the
      # CreateInstall extractor's read-ahead cache and proves the provider does not cross the GEA
      # record boundary to make a malformed compressed size appear valid.
      $Decoder = [SharpCompress.Compressors.PPMd.Gentee.GenteePpmdDecoder]::new(
        [int]([uint32]$Layout.MemoryMegabytes * 1MB)
      )
      try {
        $InputStream = [IO.MemoryStream]::new($InputBytes, $false)
        try {
          { $Decoder.DecodeBlock($InputStream, $InputBytes.Length - 1, [int]$Block.OutputSize, $Block.CompressionOrder) } |
            Should -Throw '*PPMd*'
          $InputStream.Position | Should -BeLessOrEqual ($InputBytes.Length - 1)
        } finally { $InputStream.Dispose() }
      } finally { $Decoder.Dispose() }
    }
  }

  It 'Should derive the builder ARP identity without package-specific rules' {
    $FixturePath = Resolve-DumplingsTestFixturePath -RelativePath (Resolve-DumplingsTestFixtureCatalogPath -Name 'Novostrim.CreateInstall.8.11.2.exe')
    if (-not (Test-Path -LiteralPath $FixturePath)) { Set-ItResult -Skipped -Because 'The official CreateInstall builder fixture is not cached.'; return }

    $Info = Get-CreateInstallInfo -Path $FixturePath

    $Info.ProductCode | Should -Be 'CreateInstall'
    $Info.GEA.ArchiveProfile | Should -Be 'GEA2'
    $Info.GenteeProgram.AddRemoveProfile | Should -Be 'Extended5'
    $Info.WritesAppsAndFeaturesEntry | Should -BeTrue
    $Info.UninstallRegistrations.Count | Should -Be 1
    $Info.FileExtensions | Should -Be @('ci', 'ciq')
    $Info.InstallerSwitches.Silent | Should -Be '-silent'
    @($Info.Shortcuts | Where-Object Route -EQ 'List') | Should -HaveCount 4
    $Info.Shortcuts.ShortcutPath | Should -Contain '%APPDATA%\Microsoft\Windows\Start Menu\Programs\CreateInstall\Quick CreateInstall.lnk'
    $Info.Diagnostics.Kind | Should -Not -Contain 'Invalid'
  }

  It 'Should preserve the selected builder payload bytes across LZGE continuations' {
    $FixturePath = Resolve-DumplingsTestFixturePath -RelativePath (Resolve-DumplingsTestFixtureCatalogPath -Name 'Novostrim.CreateInstall.8.11.2.exe')
    if (-not (Test-DumplingsTestFixtureCacheEntry -Path $FixturePath -Sha256 '9B146E67460DE146BDA02FC31B2A558F22FAF2764A4CA80B82476AA49C72148E')) {
      Set-ItResult -Skipped -Because 'The pinned official CreateInstall builder fixture is not cached.'
      return
    }
    $DestinationPath = Join-Path $Script:FixtureDirectory 'createinstall-builder-payloads'
    $Files = @(Expand-CreateInstallInstaller -Path $FixturePath -DestinationPath $DestinationPath -Name 'ci.exe', 'ciquick.exe', 'gea.dll', 'gentee.dll' -CollisionAction Error)
    $Files.Name | Should -Be @('ci.exe', 'ciquick.exe', 'gea.dll', 'gentee.dll')
    (Get-FileHash -LiteralPath $Files.FullName).Hash | Should -Be @(
      '2243DE5A8CC00D8B4CAE9531EA4BBF14EDA561FCBF8F02AE55C98744D0D06046'
      '0C99E5C39B99C8CABF332F6BD621811F42A045584657658996F30B9C78DBCE52'
      '080FBCD3749F26C74FF281A70AA5BB5319CEC2D08862D4B14FB3D4C6FEA78699'
      'B6EB88A3D09CB168EA968A175447A7D8DA4CB4A1044CCA0AB698578649C067BE'
    )
  }

  It 'Should decode source-generated MSI child execution without relying on function names' {
    $FixturePath = Resolve-DumplingsTestFixturePath -RelativePath (Resolve-DumplingsTestFixtureCatalogPath -Name 'CreateInstall.Generated.RunMsi.exe')
    if (-not (Test-DumplingsTestFixtureCacheEntry -Path $FixturePath -Sha256 'B69078BDE20EC7166AF55650B459D95F8E0449BF2D03B5968D16CC94B48CE39D')) { Set-ItResult -Skipped -Because 'Cache the source-generated CreateInstall Run MSI fixture.'; return }

    $Info = Get-CreateInstallInfo -Path $FixturePath
    $MsiRuns = @($Info.ExecutedPayloads | Where-Object Kind -EQ 'Msi')
    $ExecutableRuns = @($Info.ExecutedPayloads | Where-Object Kind -EQ 'Executable')

    $Info.ExecutedPayloads.Kind | Should -Be @('Executable', 'Msi', 'Msi')
    $Info.ExecutedPayloads.CallOffset | Should -Be @(96355, 96445, 96981)
    $ExecutableRuns | Should -HaveCount 1
    $ExecutableRuns[0].Executable | Should -Be 'notepad.exe'
    $MsiRuns | Should -HaveCount 2
    $MsiRuns.MsiFlags | Should -Be @(10, 10)
    $MsiRuns.MsiAction | Should -Be @('Install', 'Install')
    $MsiRuns.NestedInstallerPath | Should -Be @('%ProgramFiles(x86)%\Wait for event\probe.msi', '%ProgramFiles(x86)%\Wait for event\probe.msi')
    $MsiRuns.Arguments | Should -Be @('/l* "%TEMP%\probe.log" /i "%ProgramFiles(x86)%\Wait for event\probe.msi" /quiet /norestart', '/l* "%TEMP%\probe.log" /i "%ProgramFiles(x86)%\Wait for event\probe.msi" /quiet /norestart')
    $Info.Diagnostics.Kind | Should -Not -Contain 'Invalid'
  }

  It 'Should distinguish source-generated environment append and delete routines' {
    $FixturePath = Resolve-DumplingsTestFixturePath -RelativePath (Resolve-DumplingsTestFixtureCatalogPath -Name 'CreateInstall.Generated.Environment.exe')
    if (-not (Test-DumplingsTestFixtureCacheEntry -Path $FixturePath -Sha256 '9B058C3E93219A4A6366D37190CFD135762C5F1EF0EF10E002EEE8712FDB05B3')) { Set-ItResult -Skipped -Because 'Cache the source-generated CreateInstall environment-operation fixture.'; return }

    $Info = Get-CreateInstallInfo -Path $FixturePath

    $Info.EnvironmentChanges | Should -HaveCount 2
    $Info.EnvironmentChanges.Operation | Should -Be @('Append', 'Remove')
    $Info.EnvironmentChanges.Value | Should -Be @('%ProgramFiles(x86)%\Dumplings CreateInstall Machine\append', '%ProgramFiles(x86)%\Dumplings CreateInstall Machine\delete')
    $Info.EnvironmentChanges.Scope | Should -Be @('both', 'both')
    $Info.Diagnostics.Id | Should -Not -Contain 'CreateInstall.Environment.AppendDeleteAmbiguous'
  }

  It 'Should accept a source-generated no-payload project without fabricating an archive' {
    $FixturePath = Resolve-DumplingsTestFixturePath -RelativePath (Resolve-DumplingsTestFixtureCatalogPath -Name 'CreateInstall.Generated.NoPayload.exe')
    if (-not (Test-DumplingsTestFixtureCacheEntry -Path $FixturePath -Sha256 '7E961D905C07BFF8E4AFFE4DBC2AD20D51BC11D44E91E27A07C06988FE0BF14E')) { Set-ItResult -Skipped -Because 'Cache the source-generated CreateInstall no-payload fixture.'; return }

    Test-CreateInstall -Path $FixturePath | Should -BeTrue
    $Info = Get-CreateInstallInfo -Path $FixturePath

    $Info.GEA | Should -BeNullOrEmpty
    $Info.ExtractedFiles | Should -BeNullOrEmpty
    $Info.CanExpand | Should -BeFalse
    $Info.Diagnostics.Id | Should -Contain 'CreateInstall.Archive.Absent'
    $Info.Diagnostics.Kind | Should -Not -Contain 'Invalid'

    $Analysis = Get-WinGetInstallerAnalysis -Path $FixturePath
    $Analysis.DetectedFamilies.Family | Should -Contain 'CreateInstall'
    $Analysis.SuggestedManifestFields.InstallerType | Should -Be 'exe'
    $Analysis.SuggestedManifestFields.PSObject.Properties.Name | Should -Not -Contain 'InstallerSwitches'
    $Analysis.SuggestedManifestFields.PSObject.Properties.Name | Should -Not -Contain 'Scope'
  }

  It 'Should skip both bare and payload-bearing Gentee descriptors without reading the next field' {
    InModuleScope CreateInstall {
      $Cases = @(
        @{ Bytes = [byte[]]@(187, 0, 42); End = 2 }
        @{ Bytes = [byte[]]@(1, 0xD8, 42); End = 2 } # Only flags without serialized fields.
        @{ Bytes = [byte[]]@(254, 0x34, 0x12, 0, 42); End = 4 }
        @{ Bytes = [byte[]]@(1, 0x27, 78, 0, 7, 1, 2, 9, 0, 0, 0, 42); End = 11 }
      )
      foreach ($Case in $Cases) {
        $Cursor = [pscustomobject]@{ Value = 0 }
        @(Move-CreateInstallGenteeVariable -Bytes $Case.Bytes -Cursor $Cursor -Limit $Case.End).Count | Should -Be 0
        $Cursor.Value | Should -Be $Case.End
        (Read-CreateInstallGenteeBwd -Bytes $Case.Bytes -Cursor $Cursor -Limit $Case.Bytes.Length) | Should -Be 42
      }
    }
  }

  It 'Should enforce the Gentee descriptor record boundary (<Case>)' -ForEach @(
    @{ Case = 'missing flags'; Bytes = [byte[]]@(1, 0); Limit = 1; Message = '*variable flags are truncated*' }
    @{ Case = 'wide type'; Bytes = [byte[]]@(254, 0, 0, 0); Limit = 2; Message = '*BWD uint16 is truncated*' }
    @{ Case = 'unterminated name'; Bytes = [byte[]]@(1, 1, 78, 0); Limit = 3; Message = '*unterminated string*' }
    @{ Case = 'invalid end'; Bytes = [byte[]]@(1, 0); Limit = 3; Message = '*BWD value is outside its record*' }
  ) {
    InModuleScope CreateInstall -Parameters @{ Bytes = $Bytes; Limit = $Limit; Message = $Message } {
      param($Bytes, $Limit, $Message)
      $Cursor = [pscustomobject]@{ Value = 0 }
      { Move-CreateInstallGenteeVariable -Bytes $Bytes -Cursor $Cursor -Limit $Limit } | Should -Throw $Message
    }
  }

  It 'Should preserve Gentee opcode and operand types across BWD widths' {
    InModuleScope CreateInstall {
      # Return descriptor, parameter count, local set count, then commands.
      $Bytes = [byte[]](0, 0, 0, 0, 25, 255, 28, 254, 0x34, 0x12, 188, 188, 254, 0, 4, 255, 255, 255, 255, 255, 187, 255)
      $Program = [pscustomobject]@{ Bytes = $Bytes; CommandCache = [Collections.Generic.Dictionary[uint32, object]]::new() }
      $Record = [pscustomobject]@{ Type = 3; Id = [uint32]1024; PayloadOffset = 0; EndOffset = 21 }

      $Commands = @(Get-CreateInstallGenteeCommand -Program $Program -Record $Record)
      $Commands.Index | Should -Be @(0, 1, 2, 3, 4, 5)
      $Commands.Offset | Should -Be @(4, 6, 10, 12, 15, 20)
      $Commands.Command | Should -Be @(25, 28, 188, 1024, [uint32]::MaxValue, 187)
      foreach ($Command in $Commands) { $Command.Command | Should -BeOfType ([uint32]) }
      $Commands[0].Operand | Should -Be 255
      $Commands[0].Operand | Should -BeOfType ([uint32])
      $Commands[1].Operand | Should -Be 0x1234
      $Commands[1].Operand | Should -BeOfType ([uint32])
      foreach ($Index in 2..5) { ($null -eq $Commands[$Index].Operand) | Should -BeTrue }
      [object]::ReferenceEquals($Program.CommandCache[$Record.Id][0], @(Get-CreateInstallGenteeCommand -Program $Program -Record $Record)[0]) | Should -BeTrue

      $Program.CommandCache.Clear()
      $Record.EndOffset = $Bytes.Length + 1
      { Get-CreateInstallGenteeCommand -Program $Program -Record $Record } | Should -Throw '*BWD value is outside its record*'
    }
  }

  It 'reuses the complete command array for <ExpectedCount> commands without changing ordinary enumeration' -ForEach @(
    @{ ExpectedCount = 0 }
    @{ ExpectedCount = 1 }
    @{ ExpectedCount = 3 }
  ) {
    InModuleScope CreateInstall -Parameters @{ ExpectedCount = $ExpectedCount } {
      param([int]$ExpectedCount)
      $Bytes = [byte[]]::new(4 + $ExpectedCount)
      for ($Index = 4; $Index -lt $Bytes.Length; $Index++) { $Bytes[$Index] = 187 }
      $Program = [pscustomobject]@{ Bytes = $Bytes; CommandCache = [Collections.Generic.Dictionary[uint32, object]]::new() }
      $Record = [pscustomobject]@{ Type = 3; Id = [uint32]1024; PayloadOffset = 0; EndOffset = $Bytes.Length }
      $Commands = Get-CreateInstallGenteeCommand -Program $Program -Record $Record -NoEnumerate
      $Commands.GetType().IsArray | Should -BeTrue -Because 'NoEnumerate preserves even an empty or single-command array'
      $Commands.GetType().GetElementType().FullName | Should -BeExactly 'Dumplings.Gentee.BytecodeCommand'
      $Commands.Count | Should -Be $ExpectedCount
      [object]::ReferenceEquals($Commands, $Program.CommandCache[$Record.Id]) | Should -BeTrue
      [object]::ReferenceEquals($Commands, (Get-CreateInstallGenteeCommand $Program $Record -NoEnumerate)) | Should -BeTrue
      @(Get-CreateInstallGenteeCommand $Program $Record).Count | Should -Be $ExpectedCount
      $Record.Type = 6
      (Get-CreateInstallGenteeCommand $Program $Record -NoEnumerate).Count | Should -Be 0
    }
  }

  It 'Should retain literal widths and skip counted Gentee payloads within the record' {
    InModuleScope CreateInstall {
      $Bytes = [byte[]](
        0, 0, 0, 0,
        26, 0x34, 0x12,
        27, 0x78, 0x56, 0x34, 0x12,
        30, 8, 7, 6, 5, 4, 3, 2, 1,
        31, 1, 0, 0, 0, 0,
        93, 1, 0, 0, 0, 0,
        34, 2, 0xC3, 0xA9,
        18
      )
      $Program = [pscustomobject]@{ Bytes = $Bytes }
      $Record = [pscustomobject]@{ Type = 3; PayloadOffset = 0; EndOffset = $Bytes.Length }
      $Commands = @(Get-CreateInstallGenteeCommand $Program $Record)
      $Commands.Offset | Should -Be @(4, 7, 12, 21, 27, 33, 37)
      $Commands.Command | Should -Be @(26, 27, 30, 31, 93, 34, 18)
      $Commands[0].Operand | Should -Be 0x1234
      $Commands[1].Operand | Should -Be 0x12345678
      $Commands[2].Operand | Should -Be 0x0102030405060708
      $Commands[2].Operand | Should -BeOfType ([uint64])
      foreach ($Index in 0, 1, 3, 4) { $Commands[$Index].Operand | Should -BeOfType ([uint32]) }
      $Commands[3].Operand | Should -Be 1
      $Commands[4].Operand | Should -Be 1
      $Commands[5].Operand | Should -BeExactly ([string][char]0x00E9)
      ($null -eq $Commands[6].Operand) | Should -BeTrue

      $Record.EndOffset = $Bytes.Length - 2
      $Failure = try { Get-CreateInstallGenteeCommand $Program $Record } catch { $_.Exception.Message }
      $Failure | Should -BeExactly 'A Gentee data literal exceeds its bytecode record'
    }
  }

  It 'frames named, array and initialized signature variables without decoding their values' {
    InModuleScope CreateInstall {
      $Header = [byte[]]@(
        0, 0, 2,                         # Return descriptor and two parameters.
        13, 39, 112, 0, 15, 2, 2, 3, 104, 105, 0, # Named typed array with a string initializer.
        3, 32, 255,                      # A one-byte initializer is skipped as serialized data.
        1, 1, 12, 32, 3, 9, 8, 7         # One local group, with an initialized buffer.
      )
      $Bytes = [byte[]]($Header + 187)
      $Program = [pscustomobject]@{ Bytes = $Bytes; CommandCache = [Collections.Generic.Dictionary[uint32, object]]::new() }
      $Record = [pscustomobject]@{ Type = 3; Id = [uint32]1024; PayloadOffset = 0; EndOffset = $Bytes.Length }
      Get-CreateInstallGenteeParameterCount $Program $Record | Should -Be 2
      $Commands = Get-CreateInstallGenteeCommand $Program $Record -NoEnumerate
      $Commands.Count | Should -Be 1
      $Commands[0].Offset | Should -Be $Header.Length
      $Commands[0].Command | Should -Be 187
    }
  }

  It 'rejects a bounded signature with <Case>' -ForEach @(
    @{ Case = 'missing flags'; Data = [byte[]]@(1); Message = '*variable flags are truncated*' }
    @{ Case = 'unterminated name'; Data = [byte[]]@(0, 1, 65); Message = '*unterminated string*' }
    @{ Case = 'truncated element type'; Data = [byte[]]@(0, 2, 254); Message = '*BWD uint16 is truncated*' }
    @{ Case = 'missing dimensions'; Data = [byte[]]@(0, 4); Message = '*variable dimensions are truncated*' }
    @{ Case = 'truncated dimensions'; Data = [byte[]]@(0, 4, 2, 1); Message = '*BWD value is outside its record*' }
    @{ Case = 'truncated initializer'; Data = [byte[]]@(12, 32, 4, 1, 2); Message = '*variable data exceeds its record*' }
    @{ Case = 'missing parameter'; Data = [byte[]]@(0, 0, 1); Message = '*BWD value is outside its record*' }
    @{ Case = 'excessive locals'; Data = [byte[]]@(0, 0, 0, 1, 255, 65, 66, 15, 0); Message = '*excessive local variables*' }
  ) {
    InModuleScope CreateInstall -Parameters @{ Data = $Data; Message = $Message } {
      param($Data, $Message)
      $Program = [pscustomobject]@{ Bytes = $Data; CommandCache = [Collections.Generic.Dictionary[uint32, object]]::new() }
      $Record = [pscustomobject]@{ Type = 3; Id = [uint32]1024; PayloadOffset = 0; EndOffset = $Data.Length }
      { Get-CreateInstallGenteeCommand $Program $Record } | Should -Throw $Message
    }
  }

  It 'Should retain truncated BWD diagnostic text and consume only its lead' {
    InModuleScope CreateInstall {
      $Bytes = [byte[]](0, 254, 0x34, 0x12)
      $Cursor = [pscustomobject]@{ Value = 1 }
      $Failure = try { Read-CreateInstallGenteeBwd -Bytes $Bytes -Cursor $Cursor -Limit 2 } catch { $_.Exception.Message }
      $Failure | Should -BeExactly 'The Gentee BWD uint16 is truncated'
      $Cursor.Value | Should -Be 2
    }
  }

  It 'Should scan typed Gentee commands in order with inclusive starts and overlapping target sets' {
    InModuleScope CreateInstall {
      # Two adjacent target calls preceded by one at index zero. Literal operands that look
      # like target IDs must not match as opcodes.
      $Bytes = [byte[]](0, 0, 0, 0, 100, 25, 101, 101, 100, 34, 1, 65, 101)
      $Program = [pscustomobject]@{ Bytes = $Bytes; CommandCache = [Collections.Generic.Dictionary[uint32, object]]::new() }
      $Record = [pscustomobject]@{ Type = 3; Id = 1024; PayloadOffset = 0; EndOffset = $Bytes.Length }
      $Commands = Get-CreateInstallGenteeCommand $Program $Record -NoEnumerate
      $First = [Collections.Generic.HashSet[uint32]]::new([uint32[]]@(100, 101))
      $Second = [Collections.Generic.HashSet[uint32]]::new([uint32[]]@(101))
      $Empty = [Collections.Generic.HashSet[uint32]]::new()

      @([Dumplings.Gentee.BytecodeCommand]::FindOpcodes($Commands, 0, [uint32]100)) | Should -Be @(0, 3)
      @([Dumplings.Gentee.BytecodeCommand]::FindOpcodes($Commands, 1, $First, $Second)) | Should -Be @(2, 3, 5)
      @([Dumplings.Gentee.BytecodeCommand]::FindOpcodes($Commands, 5, $Empty, $Second)) | Should -Be @(5)
      @([Dumplings.Gentee.BytecodeCommand]::FindOpcodes($Commands, 0, $Empty)).Count | Should -Be 0
      @([Dumplings.Gentee.BytecodeCommand]::FindOpcodes($Commands, $Commands.Length, $First)).Count | Should -Be 0
    }
  }

  It 'Should collect only unsigned integer literals and preserve their first occurrence' {
    InModuleScope CreateInstall {
      $Bytes = [byte[]](0, 0, 0, 0, 26, 2, 1, 25, 3, 27, 4, 3, 2, 1, 26, 3, 0, 30, 99, 0, 0, 0, 0, 0, 0, 0, 34, 1, 55)
      $Program = [pscustomobject]@{ Bytes = $Bytes; CommandCache = [Collections.Generic.Dictionary[uint32, object]]::new() }
      $Record = [pscustomobject]@{ Type = 3; Id = 1024; PayloadOffset = 0; EndOffset = $Bytes.Length }
      $Commands = Get-CreateInstallGenteeCommand $Program $Record -NoEnumerate
      $Values = [Collections.Generic.HashSet[uint32]]::new()

      [Dumplings.Gentee.BytecodeCommand]::AddIntegerLiterals($Commands, $Values)
      @($Values) | Should -Be @(258, 3, 0x01020304)
    }
  }

  It 'Should keep Gentee list row order, field boundaries, and empty values' {
    InModuleScope CreateInstall {
      $Bytes = [byte[]]([byte[]]@(255, 2, 0, 0, 0) + [Text.Encoding]::UTF8.GetBytes("first`0`0second`0caf$([char]0xE9)`0"))
      $Rows = @(ConvertFrom-CreateInstallGenteeList -Bytes $Bytes -Offset 1 -FieldCount 2)
      $Rows.Index | Should -Be @(0, 1)
      $Rows[0].Fields | Should -BeExactly @('first', '')
      $Rows[1].Fields | Should -BeExactly @('second', "caf$([char]0xE9)")
      @(ConvertFrom-CreateInstallGenteeList -Bytes ([byte[]]::new(4)) -Offset 0 -FieldCount 2).Count | Should -Be 0
    }
  }

  It 'Should retain the Gentee list <Case> diagnostic without yielding partial rows' -ForEach @(
    @{ Case = 'offset'; Bytes = @(0, 0, 0); Message = 'The Gentee list offset is outside g_list' }
    @{ Case = 'row limit'; Bytes = @(255, 255, 255, 255); Message = 'The Gentee list exceeds the configured row-count limit' }
    @{ Case = 'truncated field'; Bytes = @(2, 0, 0, 0, 97, 0, 98, 0); Message = 'The Gentee list is truncated' }
    @{ Case = 'unterminated field'; Bytes = @(2, 0, 0, 0, 97, 0, 98, 0, 99); Message = 'The Gentee list contains an unterminated UTF-8 field' }
  ) {
    InModuleScope CreateInstall -Parameters @{ Bytes = $Bytes; Message = $Message } {
      param($Bytes, $Message)

      $Rows = [Collections.Generic.List[object]]::new()
      $Failure = try {
        ConvertFrom-CreateInstallGenteeList -Bytes $Bytes -Offset 0 -FieldCount 2 | ForEach-Object { $Rows.Add($_) }
      } catch { $_.Exception.Message }
      $Failure | Should -BeExactly $Message
      $Rows.Count | Should -Be 0
    }
  }

  It 'Should apply operation routine profiles without changing match order or case rules' {
    InModuleScope CreateInstall {
      $Functions = [Collections.Generic.Dictionary[uint32, object]]::new()
      $Program = [pscustomobject]@{ FunctionIndex = $Functions }
      $Environment = @('g_append', 'g_append', ';', 'Environment')
      $Download = @('prefix #DOWNLOAD# suffix', 'DWN_PROGSIZE', 'Pdownloads')
      foreach ($Case in @(
          @{ Id = 90; Parameters = 3; Literals = $Download }
          @{ Id = 80; Parameters = 3; Literals = @('#download#', 'dwn_progsize') }
          @{ Id = 70; Parameters = 2; Literals = $Download }
          @{ Id = 60; Parameters = 3; Literals = $Download }
          @{ Id = 50; Parameters = 4; Literals = @('G_append', 'g_append', ';', 'Environment') }
          @{ Id = 40; Parameters = 4; Literals = @('g_append', ';', 'g_append', 'Environment') }
          @{ Id = 30; Parameters = 4; Literals = $Environment }
          @{ Id = 20; Parameters = 5; External = @('WRITEPRIVATEPROFILESTRINGW') }
          @{ Id = 10; Parameters = 5; External = @('WritePrivateProfileStringW', 'GETPRIVATEPROFILESTRINGW') }
          @{ Id = 1; Parameters = 5 }
        )) {
        $Entry = [ordered]@{ Record = [pscustomobject]@{ Id = [uint32]$Case.Id }; ParameterCount = [uint32]$Case.Parameters }
        if ($Case.ContainsKey('Literals')) { $Entry.StringLiterals = [string[]]$Case.Literals }
        if ($Case.ContainsKey('External')) { $Entry.ExternalCalls = @($Case.External | ForEach-Object { [pscustomobject]@{ Name = $_ } }) }
        $Functions[[uint32]$Case.Id] = [pscustomobject]$Entry
      }
      @(Find-CreateInstallOperationRoutine -Program $Program -ProfileId DownloadList8).Record.Id | Should -Be @(90, 60)
      @(Find-CreateInstallOperationRoutine -Program $Program -ProfileId EnvironmentAppend4).Record.Id | Should -Be 30
      @(Find-CreateInstallOperationRoutine -Program $Program -ProfileId IniDelete6).Record.Id | Should -Be 20
      @(Find-CreateInstallOperationRoutine -Program $Program -ProfileId IniSet6).Record.Id | Should -Be 10
      @(Find-CreateInstallOperationRoutine -Program $Program -ProfileId ServiceStart1) | Should -BeNullOrEmpty
    }
  }

  It 'Should keep Gentee command cache and function index contracts' {
    InModuleScope CreateInstall {
      $Bytes = [byte[]]@(0, 0, 0, 0, 18, 25, 37, 91, 1, 2, 34, 2, 111, 107)
      $Id = [uint32]1024
      $Program = [pscustomobject]@{
        Bytes                 = $Bytes
        Records               = @([pscustomobject]@{ Type = 3; Id = $Id; PayloadOffset = 0; EndOffset = $Bytes.Length })
        CommandCache          = [Collections.Generic.Dictionary[uint32, object]]::new()
        FunctionIndex         = $null
        ExternalFunctionIndex = [Collections.Generic.Dictionary[uint32, object]]::new()
      }

      $Index = Get-CreateInstallFunctionIndex -Program $Program
      ($Index -is [Collections.Generic.Dictionary[uint32, object]]) | Should -BeTrue
      [object]::ReferenceEquals($Index, $Program.FunctionIndex) | Should -BeTrue
      $Commands = $Index[$Id].Commands
      $Commands.GetType().IsArray | Should -BeTrue
      $Commands.GetType().GetElementType().FullName | Should -BeExactly 'Dumplings.Gentee.BytecodeCommand'
      [object]::ReferenceEquals($Commands, $Program.CommandCache[$Id]) | Should -BeTrue
      [object]::ReferenceEquals($Commands[2], $Program.CommandCache[$Id][2]) | Should -BeTrue
      $Commands.Index | Should -Be @(0, 1, 2, 3)
      $Commands.Offset | Should -Be @(4, 5, 7, 10)
      ($null -eq $Commands[0].Operand) | Should -BeTrue
      ($Commands[1].Operand -is [uint32]) | Should -BeTrue
      ($Commands[2].Operand -is [object[]]) | Should -BeTrue
      $Commands[2].Operand | Should -Be @(1, 2)
      $Commands[3].Operand | Should -BeExactly 'ok'
      $Index[$Id].StringLiterals | Should -BeExactly 'ok'
    }
  }

  It 'Should reject Gentee opcode lead <Lead> when its remaining bytes lie outside the record' -ForEach @(
    @{ Lead = 25; Message = '*byte literal is truncated*' }
    @{ Lead = 188; Message = '*two-byte BWD value is truncated*' }
    @{ Lead = 254; Message = '*BWD uint16 is truncated*' }
    @{ Lead = 255; Message = '*BWD uint32 is truncated*' }
  ) {
    InModuleScope CreateInstall -Parameters @{ Lead = $Lead; Message = $Message } {
      param($Lead, $Message)

      $Bytes = [byte[]](0, 0, 0, 0, 0, $Lead, 0, 0, 0, 0)
      $Program = [pscustomobject]@{ Bytes = $Bytes; CommandCache = [Collections.Generic.Dictionary[uint32, object]]::new() }
      $Record = [pscustomobject]@{ Type = 3; Id = [uint32]1024; PayloadOffset = 0; EndOffset = 6 }

      { Get-CreateInstallGenteeCommand -Program $Program -Record $Record } | Should -Throw $Message
      $Program.CommandCache.Count | Should -Be 0
    }
  }

  It 'Should decode Gentee shifted operands without changing their scalar and array types' {
    InModuleScope CreateInstall {
      $Bytes = [byte[]](
        0, 0, 0, 0,                      # Return descriptor and zero parameters and local sets.
        18,                              # No operand.
        22, 0,                           # Shift 3, single-byte BWD.
        19, 187,                         # Shift 5, last single-byte lead.
        32, 188, 255,                    # Shift 8, first two-byte lead.
        91, 254, 0, 1, 187,              # Shift 7, wide first operand and short second operand.
        91, 5, 255, 255, 255, 255, 255    # Shift 7, short first operand and wide second at the boundary.
      )
      $Program = [pscustomobject]@{ Bytes = $Bytes }
      $Record = [pscustomobject]@{ Type = 3; PayloadOffset = 0; EndOffset = $Bytes.Length }

      $Commands = @(Get-CreateInstallGenteeCommand -Program $Program -Record $Record)
      $Commands.Command | Should -Be @(18, 22, 19, 32, 91, 91)
      $Commands.Offset | Should -Be @(4, 5, 7, 9, 12, 17)
      ($null -eq $Commands[0].Operand) | Should -BeTrue
      for ($Index = 1; $Index -le 3; $Index++) {
        $Commands[$Index].Operand | Should -BeOfType ([uint32])
      }
      $Commands[1].Operand | Should -Be 0
      $Commands[2].Operand | Should -Be 187
      $Commands[3].Operand | Should -Be 255
      foreach ($Index in 4, 5) {
        , $Commands[$Index].Operand | Should -BeOfType ([object[]])
        foreach ($Value in $Commands[$Index].Operand) { $Value | Should -BeOfType ([uint32]) }
      }
      $Commands[4].Operand | Should -Be @(256, 187)
      $Commands[5].Operand | Should -Be @(5, [uint32]::MaxValue)
    }
  }

  It 'Should use the shared one-operand decoder for Gentee opcode <Opcode>' -ForEach @(
    @{ Opcode = 28 }, @{ Opcode = 29 }, @{ Opcode = 85 }
  ) {
    InModuleScope CreateInstall -Parameters @{ Opcode = $Opcode } {
      param($Opcode)

      $Bytes = [byte[]]@(0, 0, 0, 0, $Opcode, 187, $Opcode, 188, 1, $Opcode, 254, 0x34, 0x12, $Opcode, 255, 0x78, 0x56, 0x34, 0x12)
      $Program = [pscustomobject]@{ Bytes = $Bytes }
      $Record = [pscustomobject]@{ Type = 3; PayloadOffset = 0; EndOffset = $Bytes.Length }
      $Commands = @(Get-CreateInstallGenteeCommand -Program $Program -Record $Record)
      $Commands.Offset | Should -Be @(4, 6, 9, 13)
      $Commands.Operand | Should -Be @(187, 1, 0x1234, 0x12345678)
      foreach ($Command in $Commands) { $Command.Operand | Should -BeOfType ([uint32]) }

      # The backing array contains the operand, but the declared record stops before it.
      $Record.EndOffset = 14
      { Get-CreateInstallGenteeCommand -Program $Program -Record $Record } | Should -Throw '*BWD value is outside its record*'
    }
  }

  It 'Should reject Gentee shifted operands truncated at the record end (<Case>)' -ForEach @(
    @{ Case = 'missing first'; Body = @(19); Message = '*BWD value is outside its record*' }
    @{ Case = 'short first'; Body = @(19, 188); Message = '*two-byte BWD value is truncated*' }
    @{ Case = 'missing second'; Body = @(91, 187); Message = '*BWD value is outside its record*' }
    @{ Case = 'short second'; Body = @(91, 187, 255); Message = '*BWD uint32 is truncated*' }
  ) {
    InModuleScope CreateInstall -Parameters @{ Body = $Body; Message = $Message } {
      param($Body, $Message)

      $Bytes = [byte[]](@(0, 0, 0, 0) + $Body + @(0, 0, 0, 0))
      $Program = [pscustomobject]@{ Bytes = $Bytes; CommandCache = [Collections.Generic.Dictionary[uint32, object]]::new() }
      $Record = [pscustomobject]@{ Type = 3; Id = [uint32]1024; PayloadOffset = 0; EndOffset = 4 + $Body.Count }

      { Get-CreateInstallGenteeCommand -Program $Program -Record $Record } | Should -Throw $Message
      $Program.CommandCache.Count | Should -Be 0
    }
  }

  Context 'MAINVAR candidate table validation' {
    BeforeAll {
      function ConvertTo-TestMainVarTable {
        param([string]$ProductName = '')

        $Fields = @('progname', $ProductName, 'ver', '', 'compname', '', 'setuppath', '', 'uninstexe', '', 'silentpar', '', '')
        return , [byte[]]([BitConverter]::GetBytes([uint32]6) + [Text.Encoding]::UTF8.GetBytes($Fields -join "`0"))
      }

      function ConvertTo-TestMainVarProgram {
        param([byte[]]$Buffer, [uint32[]]$Offsets)

        if ($Buffer.Length -gt 187) { throw 'The test buffer must use a one-byte BWD size.' }
        $Encoded = [byte[]]((12, 32, $Buffer.Length) + $Buffer)
        $Bytecode = [byte[]](@(0, 0, 0, 0) + @(foreach ($Offset in $Offsets) { 27; [BitConverter]::GetBytes($Offset) }))
        $Commands = & (Get-Module CreateInstall) {
          param([byte[]]$Bytecode)
          $Program = [pscustomobject]@{ Bytes = $Bytecode; CommandCache = [Collections.Generic.Dictionary[uint32, object]]::new() }
          $Record = [pscustomobject]@{ Type = 3; Id = 1025; PayloadOffset = 0; EndOffset = $Bytecode.Length }
          Get-CreateInstallGenteeCommand $Program $Record -NoEnumerate
        } $Bytecode
        [pscustomobject]@{
          Bytes         = $Encoded
          Records       = @([pscustomobject]@{ Type = 6; Id = 1024; PayloadOffset = 0; EndOffset = $Encoded.Length })
          FunctionIndex = @{ 1025 = [pscustomobject]@{
              Commands = $Commands
            }
          }
        }
      }

      $Valid = ConvertTo-TestMainVarTable
      $Tail = [byte[]]([BitConverter]::GetBytes([uint32]6) + [Text.Encoding]::UTF8.GetBytes('unterminated'))
      $MalformedOffset = 8 + $Valid.Length
      $Buffer = [byte[]]([BitConverter]::GetBytes([uint32]500000) + [BitConverter]::GetBytes([uint32]5) + $Valid + $Tail)
      $InvalidOffsets = @(0, 4, $MalformedOffset, ($Buffer.Length - 3))
    }

    It 'Should recover MAINVAR with empty values beside impossible and unterminated candidates' {
      $Program = ConvertTo-TestMainVarProgram -Buffer $Buffer -Offsets ($InvalidOffsets + 8)
      InModuleScope CreateInstall -Parameters @{ Program = $Program } {
        param($Program)

        $Evidence = Get-CreateInstallProjectVariableEvidence -Program $Program
        $Evidence.Offset | Should -Be 8
        $Evidence.Count | Should -Be 6
        $Evidence.Variables.Count | Should -Be 6
        $Evidence.Variables['progname'] | Should -BeExactly ''
      }
    }

    It 'Should preserve missing MAINVAR and direct list parsing errors' {
      $Program = ConvertTo-TestMainVarProgram -Buffer $Buffer -Offsets $InvalidOffsets
      InModuleScope CreateInstall -Parameters @{ Program = $Program; Buffer = $Buffer; MalformedOffset = $MalformedOffset } {
        param($Program, $Buffer, $MalformedOffset)

        { Get-CreateInstallProjectVariableEvidence -Program $Program } | Should -Throw '*does not expose one referenced MAINVAR list*'
        { ConvertFrom-CreateInstallGenteeList -Bytes $Buffer -Offset $MalformedOffset -FieldCount 2 } | Should -Throw '*unterminated UTF-8 field*'
      }
    }

    It 'Should reject conflicting MAINVAR tables that both pass the bounds check' {
      $First = ConvertTo-TestMainVarTable -ProductName 'first'
      $Second = ConvertTo-TestMainVarTable -ProductName 'second'
      $Program = ConvertTo-TestMainVarProgram -Buffer ($First + $Second) -Offsets @(0, $First.Length)
      InModuleScope CreateInstall -Parameters @{ Program = $Program } {
        param($Program)

        { Get-CreateInstallProjectVariableEvidence -Program $Program } | Should -Throw '*conflicting MAINVAR lists*'
      }
    }
  }

  It 'Should validate the GE header CRC the way the reference ge_load does' {
    InModuleScope CreateInstall {
      function New-TestGenteeProgram {
        param([Nullable[uint32]]$StoredCrc)
        # One resource record (type 9, GHCOM_PACK set) with four zero payload bytes; the record
        # size covers its own five-byte prefix, the size byte, and the payload.
        $Record = [byte[]](9, 0x02, 0, 0, 0, 10) + [byte[]]::new(4)
        $ProgramSize = 22 + $Record.Length
        $Bytes = [byte[]]::new($ProgramSize)
        [Array]::Copy([BitConverter]::GetBytes([uint32]0x00004547), 0, $Bytes, 0, 4)
        [Array]::Copy([BitConverter]::GetBytes([uint32]22), 0, $Bytes, 12, 4)
        [Array]::Copy([BitConverter]::GetBytes([uint32]$ProgramSize), 0, $Bytes, 16, 4)
        $Bytes[20] = 4
        [Array]::Copy($Record, 0, $Bytes, 22, $Record.Length)
        # Gentee's crc() seeds 0xFFFFFFFF and applies no final XOR, so invert the standard CRC32.
        $Actual = if ($null -ne $StoredCrc) { $StoredCrc } else { (Get-BinaryCrc32 -Bytes $Bytes -Offset 12) -bxor [uint32]::MaxValue }
        [Array]::Copy([BitConverter]::GetBytes([uint32]$Actual), 0, $Bytes, 8, 4)
        return $Bytes
      }

      $ValidProgram = New-TestGenteeProgram
      { Get-CreateInstallGenteeRecord -Bytes $ValidProgram } | Should -Not -Throw
      $Records = Get-CreateInstallGenteeRecord -Bytes $ValidProgram
      $Records.Count | Should -Be 1
      $Records[0].Type | Should -Be 9

      $CorruptProgram = New-TestGenteeProgram -StoredCrc ([uint32]0x12345678)
      { Get-CreateInstallGenteeRecord -Bytes $CorruptProgram } | Should -Throw '*header CRC*'
    }
  }

  It 'Should exclude the configured uninstexe path when selecting the fallback application payload' {
    InModuleScope CreateInstall {
      $Layout = [pscustomobject]@{ Path = 'synthetic.exe' }
      $Installed = @(
        [pscustomobject]@{ ArchiveIndex = 0; ArchivePath = 'app.exe'; InstalledPath = '%ProgramFiles%\Example\app.exe'; Size = 64L; IsConditional = $false }
        [pscustomobject]@{ ArchiveIndex = 1; ArchivePath = 'remove.exe'; InstalledPath = '%ProgramFiles%\Example\remove.exe'; Size = 64L; IsConditional = $false }
      )
      Mock Export-CreateInstallArchiveSelection {
        param($Layout, $DestinationPath, $Name)
        $SelectedName = @($Name)[0]
        $OutPath = Join-Path $DestinationPath $SelectedName
        [IO.File]::WriteAllBytes($OutPath, [byte[]]@(0, 0))
        return @(Get-Item -LiteralPath $OutPath -Force)
      }
      Mock Get-PEArchitectureInfo { [pscustomobject]@{ RecommendedWinGetArchitectures = @('x64'); Diagnostics = @() } }
      Mock Get-PEDependencyInfo { [pscustomobject]@{ Diagnostics = @() } }

      $WithoutUninstaller = Get-CreateInstallPayloadAnalysis -Layout $Layout -InstalledFile $Installed -ApplicationPath @() -DefaultInstallLocation '%ProgramFiles%\Example'
      $WithoutUninstaller.InspectedFiles | Should -BeNullOrEmpty

      $WithUninstaller = Get-CreateInstallPayloadAnalysis -Layout $Layout -InstalledFile $Installed -ApplicationPath @() -DefaultInstallLocation '%ProgramFiles%\Example' -UninstallerPath '"%ProgramFiles%\Example\REMOVE.EXE"'
      $WithUninstaller.InspectedFiles | Should -Be @('%ProgramFiles%\Example\app.exe')
      $WithUninstaller.Architectures | Should -Be @('x64')
    }
  }
}

Describe 'CreateInstall SkipPayloadAnalysis switch' -Tag 'Unit' {
  It 'skips Get-CreateInstallPayloadAnalysis when -SkipPayloadAnalysis is supplied' {
    InModuleScope CreateInstall {
      Import-CreateInstallLzgeDecoder
      $DummyPath = Join-Path $TestDrive 'ci-skip-payload.exe'
      [IO.File]::WriteAllBytes($DummyPath, [byte[]](0x4D, 0x5A, 0, 0))
      Mock Get-PERequestedExecutionLevel { 'requireAdministrator' }
      Mock Get-PEArchitectureInfo { [pscustomobject]@{ RecommendedWinGetArchitectures = @('x86'); Diagnostics = @() } }
      Mock Get-CreateInstallGenteeProgram {
        [pscustomobject]@{
          Layout      = [pscustomobject]@{ HeaderOffset = 0L; RuntimeSize = 0; ProgramSize = 0 }
          Bytes       = [byte[]]@()
          Records     = @()
          Diagnostics = @()
        }
      }
      Mock Get-CreateInstallArchiveLayout {
        [pscustomobject]@{
          Path                = $DummyPath
          AllVolumesAvailable = $true
          PasswordCount       = 0
          MajorVersion        = 2
          BlockSize           = 65536L
          SummarySize         = 0L
          DataSegments        = $null
          Entries             = @()
          Diagnostics         = @()
        }
      }
      Mock Get-CreateInstallProjectVariableEvidence {
        [pscustomobject]@{
          Variables   = [ordered]@{ progname = 'DemoApp'; ver = '1.2.3'; compname = 'DemoCo'; setuppath = '%ProgramFiles%\DemoApp' }
          Diagnostics = @()
        }
      }
      Mock Get-CreateInstallInstallFileEvidence {
        [pscustomobject]@{
          Calls          = @()
          InstalledFiles = @([pscustomobject]@{ ArchiveIndex = 0; ArchivePath = 'app.exe'; InstalledPath = '%ProgramFiles%\DemoApp\app.exe'; Size = 64L; IsConditional = $false })
          Diagnostics    = @()
        }
      }
      Mock Get-CreateInstallUninstallEvidence { [pscustomobject]@{ Calls = @(); Diagnostics = @() } }
      Mock Get-CreateInstallExtensionEvidence { [pscustomobject]@{ Calls = @(); RegistryWrites = @(); Diagnostics = @() } }
      Mock Get-CreateInstallRegistryEvidence { [pscustomobject]@{ Calls = @(); RegistryWrites = @(); ConditionalRegistryWrites = @(); Diagnostics = @() } }
      Mock Get-CreateInstallShortcutEvidence { [pscustomobject]@{ Calls = @(); Diagnostics = @() } }
      Mock Get-CreateInstallRunEvidence { [pscustomobject]@{ Calls = @(); Diagnostics = @() } }
      Mock Get-CreateInstallEnvironmentEvidence { [pscustomobject]@{ EnvironmentChanges = @(); Diagnostics = @() } }
      Mock Get-CreateInstallPrerequisiteEvidence { [pscustomobject]@{ PrerequisiteChecks = @(); Diagnostics = @() } }
      Mock Get-CreateInstallServiceEvidence { [pscustomobject]@{ Services = @(); Diagnostics = @() } }
      Mock Get-CreateInstallRegistrationEvidence { [pscustomobject]@{ Registrations = @(); Diagnostics = @() } }
      Mock Get-CreateInstallScheduledTaskEvidence { [pscustomobject]@{ ScheduledTasks = @(); Diagnostics = @() } }
      Mock Get-CreateInstallFileOperationEvidence { [pscustomobject]@{ FileOperations = @(); Diagnostics = @() } }
      Mock Get-CreateInstallDownloadEvidence { [pscustomobject]@{ Downloads = @(); Diagnostics = @() } }
      Mock Get-CreateInstallArchiveOperationEvidence { [pscustomobject]@{ ArchiveOperations = @(); Diagnostics = @() } }
      Mock Get-CreateInstallConfigurationEvidence { [pscustomobject]@{ ConfigurationChanges = @(); Diagnostics = @() } }
      Mock Get-CreateInstallPayloadAnalysis {
        [pscustomobject]@{
          PayloadFiles      = @()
          Architectures     = @('x64')
          Dependencies      = @()
          NestedInstallers  = @()
          Diagnostics       = @()
        }
      }

      $Skipped = Get-CreateInstallInfo -Path $DummyPath -SkipPayloadAnalysis
      $Skipped.DisplayName | Should -BeExactly 'DemoApp'
      $Skipped.DisplayVersion | Should -BeExactly '1.2.3'
      $Skipped.PayloadArchitectures | Should -BeNullOrEmpty
      Should -Invoke Get-CreateInstallPayloadAnalysis -Times 0 -Exactly

      $Default = Get-CreateInstallInfo -Path $DummyPath
      $Default.DisplayName | Should -BeExactly 'DemoApp'
      Should -Invoke Get-CreateInstallPayloadAnalysis -Times 1 -Exactly
    }
  }
}
