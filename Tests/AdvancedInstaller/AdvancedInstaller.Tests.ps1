. (Join-Path $PSScriptRoot '..\Support\TestBootstrap.ps1')

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/InstallerParserTestPaths.ps1')
  $null = . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin @('Installer.MSI', 'Installer.AdvancedInstaller')

  $Script:FixtureDirectory = $TestDrive
  $Script:BuilderFixtureDirectory = Resolve-DumplingsTestFixturePath -RelativePath 'Builders\AdvancedInstaller'

  function Get-InstallerFixture {
    param(
      [Parameter(Mandatory)]
      [string]$Name,

      [Parameter(Mandatory)]
      [string]$Url
    )

    Get-DumplingsTestFixture -RelativePath (Resolve-DumplingsTestFixtureCatalogPath -Name $Name) -Uri $Url
  }

  function New-AdvancedInstallerFooterFixture {
    param(
      [Parameter(Mandatory)]
      [string]$Name,

      [Parameter(Mandatory)]
      [int]$FooterLength,

      [ValidateSet('Ansi', 'Unicode')]
      [string]$CharacterMode = 'Unicode',

      [ValidateSet('V0', 'V1')]
      [string]$CatalogVersion = 'V1',

      [uint32]$StructureVersion = 100,

      [uint32]$TransformFlag = 0,

      [string]$ExternalName,

      [uint32]$ExternalRole = 3,

      [byte[]]$ExternalContent = [Text.Encoding]::UTF8.GetBytes("[GeneralOptions]`r`nAllPlatforms=false`r`n")
    )

    $FixturePath = Join-Path $Script:FixtureDirectory $Name
    $PayloadBytes = [byte[]]@(0x44, 0x55, 0x4d, 0x50)
    $EntryName = 'payload.bin'
    $EntryNameBytes = if ($CharacterMode -eq 'Unicode') {
      [System.Text.Encoding]::Unicode.GetBytes($EntryName)
    } else {
      [System.Text.Encoding]::ASCII.GetBytes($EntryName)
    }
    $EntryBytes = New-Object 'byte[]' ($CatalogVersion -eq 'V0' ? 20 : 24)
    if ($CatalogVersion -eq 'V0') {
      [System.BitConverter]::GetBytes([uint32]$PayloadBytes.Length).CopyTo($EntryBytes, 8)
      [System.BitConverter]::GetBytes([uint32]0).CopyTo($EntryBytes, 12)
      [System.BitConverter]::GetBytes([uint32]$EntryName.Length).CopyTo($EntryBytes, 16)
    } else {
      [System.BitConverter]::GetBytes($TransformFlag).CopyTo($EntryBytes, 8)
      [System.BitConverter]::GetBytes([uint32]$PayloadBytes.Length).CopyTo($EntryBytes, 12)
      [System.BitConverter]::GetBytes([uint32]0).CopyTo($EntryBytes, 16)
      [System.BitConverter]::GetBytes([uint32]$EntryName.Length).CopyTo($EntryBytes, 20)
    }

    $InfoOffset = $PayloadBytes.Length
    $CatalogEndOffset = $InfoOffset + $EntryBytes.Length + $EntryNameBytes.Length
    $ExternalRecordBytes = [byte[]]@()
    if (-not [string]::IsNullOrWhiteSpace($ExternalName)) {
      $ExternalNameBytes = if ($CharacterMode -eq 'Unicode') {
        [Text.Encoding]::Unicode.GetBytes($ExternalName)
      } else {
        [Text.Encoding]::ASCII.GetBytes($ExternalName)
      }
      $ExternalRecordBytes = New-Object 'byte[]' (8 + $ExternalNameBytes.Length)
      [BitConverter]::GetBytes($ExternalRole).CopyTo($ExternalRecordBytes, 0)
      [BitConverter]::GetBytes([uint32]$ExternalName.Length).CopyTo($ExternalRecordBytes, 4)
      $ExternalNameBytes.CopyTo($ExternalRecordBytes, 8)
      [IO.File]::WriteAllBytes((Join-Path $Script:FixtureDirectory $ExternalName), $ExternalContent)
    }
    $PhysicalFooterOffset = $CatalogEndOffset + $ExternalRecordBytes.Length
    $FooterBytes = New-Object 'byte[]' $FooterLength
    [System.BitConverter]::GetBytes([uint32]([string]::IsNullOrWhiteSpace($ExternalName) ? 0 : 1)).CopyTo($FooterBytes, 0)
    [System.BitConverter]::GetBytes([uint32]$CatalogEndOffset).CopyTo($FooterBytes, 4)
    [System.BitConverter]::GetBytes([uint32]1).CopyTo($FooterBytes, 8)
    [System.BitConverter]::GetBytes($StructureVersion).CopyTo($FooterBytes, 12)
    [System.BitConverter]::GetBytes([uint32]$PhysicalFooterOffset).CopyTo($FooterBytes, 16)
    [System.BitConverter]::GetBytes([uint32]$InfoOffset).CopyTo($FooterBytes, 20)
    [System.BitConverter]::GetBytes([uint32]0).CopyTo($FooterBytes, 24)
    [System.Text.Encoding]::ASCII.GetBytes('00112233445546778899AABBCCDDEEFF').CopyTo($FooterBytes, 28)
    [System.Text.Encoding]::ASCII.GetBytes('ADVINSTSFX').CopyTo($FooterBytes, 64)

    $Stream = [System.IO.File]::Open($FixturePath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::Read)
    try {
      $Stream.Write($PayloadBytes, 0, $PayloadBytes.Length)
      $Stream.Write($EntryBytes, 0, $EntryBytes.Length)
      $Stream.Write($EntryNameBytes, 0, $EntryNameBytes.Length)
      if ($ExternalRecordBytes.Length) { $Stream.Write($ExternalRecordBytes, 0, $ExternalRecordBytes.Length) }
      $Stream.Write($FooterBytes, 0, $FooterBytes.Length)
    } finally {
      $Stream.Close()
    }

    return $FixturePath
  }
}

Describe 'Advanced Installer parser' {
  It 'Should prepare the 24.2.1 recipe without the compiler or an executable' {
    $Recipe = Join-Path $Script:DumplingsTestRoot 'AdvancedInstaller/Fixtures/24.2.1/New-AdvancedInstallerFixture.ps1'
    $Destination = Join-Path $TestDrive '24.2.1 recipe'
    $Commands = & $Recipe -DestinationPath $Destination
    Get-Content -LiteralPath $Commands.FullName | Should -Contain 'SetOutputType ExeInside'
    Get-Content -LiteralPath $Commands.FullName | Should -Contain 'SetPackageName DumplingsAI2421.exe'
    Get-Content -LiteralPath (Join-Path $Destination 'fixture.txt') | Should -BeExactly 'Dumplings Advanced Installer fixture.'
    @(Get-ChildItem -LiteralPath $Destination -File).Count | Should -Be 2
    { & $Recipe -DestinationPath $Destination } | Should -Throw '*must not already exist*'
  }

  It 'Should parse and statically extract the verified Advanced Installer <Version> EXE' -Tag RealFixture -ForEach @(
    @{
      Version = '24.0'; EngineVersion = '24.0.0.0'
      BuilderMsiHash = 'D778F3952AB1B6BC3024F2227D3BE4AE2230C4416524921523BF8138C0ED842E'
      EngineHash     = '16BD56FCDDA4243CF5C98FA09C92169D0CB62B72DAE697D81F4BFAF79FE1B8D4'
      ExeHash        = '8041EB7241CC09C27F4277B8B8BB190BAC6F38F4B2F2B30FB8A83163E8EBDFBD'
      MsiHash        = 'CF71A214FAB4005DC9ED1005E5449BC0916C1CB3FF4515E1747DC29F96EB3F31'
    }
    @{
      Version = '24.1'; EngineVersion = '24.1.0.0'
      BuilderMsiHash = '139A97AE4B7C72566C3746BB5763A36F0C198670B80601B3B939412940C06CF5'
      EngineHash     = 'EE141CC450EAAFC6EB85655A3BEC2217D4BBDE43FDC4D94935FB89D437EDB3FB'
      ExeHash        = '82B0D89DA644E80FC7E8757CBC7285DBC201E3E3C4F437D2AC26598C4B22DBBD'
      MsiHash        = '8EBD5EDD7B25ACF6F6033C3EC64F38C822455F27055F78670C80BAD287276661'
    }
    @{
      Version = '24.2'; EngineVersion = '24.2.0.0'
      BuilderMsiHash = 'E478BB9B3DB85A1AB58580A79EDE4516247F0506D6E25C3D927C2158460B35B6'
      EngineHash     = 'B978BEF0A3C57ADB1620795EB5C26D7301130C969918201877B06CF71E09F813'
      ExeHash        = '794987F6C0908B9295FCEDEE279EE48B91C95441907925D7EEBE07C65DD4A38E'
      MsiHash        = '0A9D4578F576B72140CD58B6B7F6B466C50771F43A0A7955F3A391D55689880C'
    }
    @{
      Version = '24.2.1'; EngineVersion = '24.2.1.0'
      BuilderMsiHash = '339962A606722B9458961023288FC899363A5ACD2BC1699E8C49E8E619D757B1'
      EngineHash     = 'FD02A25F4EE57AE612F2B90AD8A19AEE4E86A0228F8CA55AB7290084590D598A'
      ExeHash        = '259971A54545D4178DFCC5FC9CA04264D8B3143F6303FCA98EF360FBB89A3D71'
      MsiHash        = 'D6B1FD941A41F11C51A4B7E1890B14E8CEA813A07A00D695F5421930199A1B37'
    }
  ) {
    $Stem = 'DumplingsAI' + $Version.Replace('.', '')
    $Directory = Join-Path $Script:BuilderFixtureDirectory "$Version/ControlledMedia"
    $Fixture = Join-Path $Directory "$Stem.exe"
    if (-not (Test-Path -LiteralPath $Fixture -PathType Leaf)) {
      Set-ItResult -Skipped -Because "The verified guest-built Advanced Installer $Version EXE is not in the local fixture cache."
      return
    }
    $Evidence = Get-Content -LiteralPath (Join-Path $Directory 'build-evidence.json') -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    $Evidence.BuilderMsiSha256 | Should -BeExactly $BuilderMsiHash
    $Evidence.EngineVersion | Should -BeExactly $EngineVersion
    $Evidence.EngineSha256 | Should -BeExactly $EngineHash
    $Evidence.BootstrapperSha256 | Should -BeExactly $ExeHash
    (Get-Item -LiteralPath $Fixture).Length | Should -Be $Evidence.BootstrapperSize
    (Get-FileHash -LiteralPath $Fixture).Hash | Should -BeExactly $Evidence.BootstrapperSha256
    $Evidence.InputSha256 | Should -BeExactly '3E9F519F2C8E398A60E8E9EC70F959F9335D44D0E91CCC1A5D2CE497991CD7C0'
    (Get-DumplingsTestFixtureHash -Path (Join-Path $Directory 'fixture.txt')) | Should -BeExactly $Evidence.InputSha256
    $Project = Join-Path $Directory "$Stem.aip"
    (Get-FileHash -LiteralPath $Project).Hash | Should -BeExactly $Evidence.ProjectSha256
    $Aip = [xml](Get-Content -LiteralPath $Project -Raw -ErrorAction Stop)
    $Aip.DocumentElement.GetAttribute('CreateVersion') | Should -BeExactly $Version

    $Probe = Get-AdvancedInstallerFormatInfo -Path $Fixture -AsProbe
    $Probe.Applicability | Should -BeExactly 'match'
    $Probe.Context.IsSupported | Should -BeTrue
    $Probe.Context.FooterRoute | Should -BeExactly 'footer-v1'
    $Probe.Context.FormatProfileId | Should -BeExactly 'classic-unicode-v1'
    $Probe.Context.StructureVersion | Should -Be 100
    $Info = $Probe.Context.Installer
    $Info.BuilderVersion | Should -BeNullOrEmpty
    $Selection = $Info.MsiPayloadSelection
    $Selection.SourceKind | Should -BeExactly 'EmbeddedMsi'
    $Selection.ArchitectureSelectionMode | Should -BeExactly 'FixedPath'
    [IO.Path]::GetFileName($Selection.BaseMsiPath) | Should -BeExactly "$Stem.msi"

    $Destination = Join-Path $TestDrive "$Version extracted"
    $null = Expand-AdvancedInstaller -Installer $Info -Name $Selection.SourceEntryName -DestinationPath $Destination -CollisionAction Error
    $Extracted = @(Get-ChildItem -LiteralPath $Destination -Filter '*.msi' -File -Recurse)
    $Extracted | Should -HaveCount 1
    [IO.Path]::GetRelativePath($Destination, $Extracted[0].FullName) | Should -BeExactly $Selection.BaseMsiPath
    (Get-FileHash -LiteralPath $Extracted[0].FullName).Hash | Should -BeExactly $MsiHash
    $Msi = Get-MsiInstallerInfo -Path $Extracted[0].FullName
    $Msi.DisplayName | Should -BeExactly 'Dumplings Advanced Installer Fixture'
    $Msi.DisplayVersion | Should -BeExactly '1.0.0'
    $Msi.SummaryCreatingApplication | Should -BeExactly 'Dumplings Advanced Installer Fixture (Evaluation Installer)'
    $Msi.InstallerBuilderVersion | Should -BeNullOrEmpty
  }

  It 'Should read direct MSI metadata from the TI-Nspire Computer Link installer' {
    try {
      $Fixture = Get-InstallerFixture -Name 'TINspireComputerLink-3.9.0.455.exe' -Url 'https://education.ti.com/download/en/ed-tech/82035809F7E6474099944056CCB01C20/AC3AAE51297B4902B6B6CA005B8391F0/TINspireComputerLink-3.9.0.455.exe'
    } catch {
      Set-ItResult -Skipped -Because 'Texas Instruments removed the historical official installer URL.'
      return
    }
    $Info = Get-AdvancedInstallerInfo -Path $Fixture
    $MsiInfo = Get-AdvancedInstallerMsiInfo -Installer $Info -Name 'ComputerLink.msi'

    $Info.InstallerType | Should -Be 'exe'
    $Info.FormatProfileId | Should -Be 'classic-unicode-v1'
    $Info.BuilderVersionRange | Should -Be '8.6-23.9'
    $Info.ArchitectureSelectionEvidence.BaseMsiPath | Should -Be 'ComputerLink.msi'
    $Info.Files.Name | Should -Contain 'ComputerLink.msi'
    $MsiInfo.InstallerBuilderVersion | Should -Be '10.3'
    $MsiInfo.InstallerBuilderVersionSource | Should -Be 'SummaryInformation.CreatingApp'
    $MsiInfo.DisplayVersion | Should -Be '3.9.0.455'
    $MsiInfo.ProductCode | Should -Be '{6C5AC088-3136-4043-8985-8B0772A9580E}'
  }

  It 'Should read direct MSI metadata from the Dragonframe License Manager installer' {
    $Fixture = Get-InstallerFixture -Name 'DragonframeLicenseManager_3.0.3-Setup.exe' -Url 'https://www.dragonframe.com/download/DragonframeLicenseManager_3.0.3-Setup.exe'
    $Info = Get-AdvancedInstallerInfo -Path $Fixture
    $MsiInfo = Get-AdvancedInstallerMsiInfo -Installer $Info -Name 'DFLM.msi'

    $Info.InstallerType | Should -Be 'exe'
    $Info.Files.Name | Should -Contain 'DFLM.msi'
    $MsiInfo.DisplayVersion | Should -Be '3.0.3'
    $MsiInfo.UpgradeCode | Should -Be '{8B866AEB-E879-4DA6-9CC8-AE81326B30E1}'
  }

  It 'Should read nested 7z MSI metadata from the TeraCopy installer' {
    $Fixture = Get-InstallerFixture -Name 'teracopy3.9.exe' -Url 'https://codesector.com/files/teracopy3.9.exe'
    $Info = Get-AdvancedInstallerInfo -Path $Fixture
    $X86Info = Get-AdvancedInstallerMsiInfo -Installer $Info -Architecture x86
    $X64Info = Get-AdvancedInstallerMsiInfo -Installer $Info -Architecture x64

    $Info.InstallerType | Should -Be 'exe'
    $Info.Files.Name | Should -Contain '5DE3EEA\TeraCopy.7z'
    $Info.Files.Where({ $_.Name -eq '5DE3EEA\TeraCopy.7z' })[0].SelectorType | Should -Be 3
    $Info.Files.Where({ $_.Name -eq '5DE3EEA\TeraCopy.7z' })[0].SelectorGroup | Should -Be 7
    $Info.ConfigurationEntry | Should -Be 'teracopy3.9.0.ini'
    $Info.GeneralOptions.AllPlatforms | Should -Be 'true'
    $Info.MsiPayloadSelection.SourceKind | Should -Be 'EmbeddedArchive'
    $Info.MsiPayloadSelection.ArchitectureSelectionMode | Should -Be 'Wow64Suffix'
    $Info.MsiPayloadSelection.BaseMsiPath | Should -Be '5DE3EEA\TeraCopy.msi'
    $Info.MsiPayloadSelection.X64MsiPath | Should -Be '5DE3EEA\TeraCopy.x64.msi'
    $X86Info.Name | Should -Be 'TeraCopy.msi'
    $X86Info.SelectedMsiPath | Should -Be '5DE3EEA\TeraCopy.msi'
    $X86Info.SelectionMethod | Should -Be 'PayloadTable'
    $X86Info.PackageArchitecture | Should -Be 'x86'
    $X86Info.DisplayVersion | Should -Be '3.9.0'
    $X86Info.ProductCode | Should -Be '{F8B0BB18-B1E6-4821-8C5B-883AA5DE3EEA}'
    $X64Info.Name | Should -Be 'TeraCopy.x64.msi'
    $X64Info.SelectedMsiPath | Should -Be '5DE3EEA\TeraCopy.x64.msi'
    $X64Info.SelectionMethod | Should -Be 'PayloadTable'
    $X64Info.PackageArchitecture | Should -Be 'x64'
    $X64Info.DisplayVersion | Should -Be '3.9.0'
    $X64Info.ProductCode | Should -Be '{F8B0BB18-B1E6-4821-8C5B-883AA5DE3EEA}'
  }

  It 'Should select the mixed x64 and fixed ARM64 FxSound payloads' {
    $MixedFixture = Get-InstallerFixture -Name 'fxsound_setup-1.2.10.0.exe' -Url 'https://raw.githubusercontent.com/fxsound2/fxsound-app/refs/tags/v1.2.10.0/release/fxsound_setup.exe'
    $Arm64Fixture = Get-InstallerFixture -Name 'fxsound_setup.arm64-1.2.10.0.exe' -Url 'https://raw.githubusercontent.com/fxsound2/fxsound-app/refs/tags/v1.2.10.0/release/arm64/fxsound_setup.arm64.exe'
    $MixedInfo = Get-AdvancedInstallerInfo -Path $MixedFixture
    $Arm64Info = Get-AdvancedInstallerInfo -Path $Arm64Fixture
    $X64MsiInfo = Get-AdvancedInstallerMsiInfo -Installer $MixedInfo -Architecture x64
    $Arm64MsiInfo = Get-AdvancedInstallerMsiInfo -Installer $Arm64Info -Architecture arm64

    $MixedInfo.MsiPayloadSelection.ArchitectureSelectionMode | Should -Be 'Wow64Suffix'
    $MixedInfo.MsiPayloadSelection.BaseMsiPath | Should -Be 'fxsound.msi'
    $MixedInfo.MsiPayloadSelection.X64MsiPath | Should -Be 'fxsound.x64.msi'
    $MixedInfo.MsiPayloadSelection.Arm64MsiPath | Should -Be 'fxsound.x64.msi'
    $X64MsiInfo.SelectedMsiPath | Should -Be 'fxsound.x64.msi'
    $X64MsiInfo.PackageArchitecture | Should -Be 'x64'
    $X64MsiInfo.ProductCode | Should -Be '{3EE30B3D-8CA9-435C-BFB5-70DE367321B3}'

    $Arm64Info.MsiPayloadSelection.ArchitectureSelectionMode | Should -Be 'FixedPath'
    $Arm64Info.MsiPayloadSelection.BaseMsiPath | Should -Be 'fxsound.arm64.msi'
    $Arm64Info.MsiPayloadSelection.Arm64MsiPath | Should -Be 'fxsound.arm64.msi'
    $Arm64MsiInfo.SelectedMsiPath | Should -Be 'fxsound.arm64.msi'
    $Arm64MsiInfo.ArchitectureSelectionMode | Should -Be 'FixedPath'
    $Arm64MsiInfo.PackageArchitecture | Should -Be 'arm64'
    $Arm64MsiInfo.Template | Should -Be 'Arm64;1033'
    $Arm64MsiInfo.ProductCode | Should -Be '{AFD6D03F-AE41-4BB2-9E4D-26E8A9E970B0}'
    $Arm64MsiInfo.UpgradeCode | Should -Be '{1CA2081B-0D5A-41DF-86E8-2788204CE340}'

    { Get-AdvancedInstallerMsiInfo -Installer $MixedInfo -Architecture arm64 } | Should -Throw "*MSI package architecture is 'x64'*"
  }

  It 'Should require architecture when mixed-platform metadata selects distinct MSI paths' {
    $Fixture = Get-InstallerFixture -Name 'teracopy3.9.exe' -Url 'https://codesector.com/files/teracopy3.9.exe'
    $Info = Get-AdvancedInstallerInfo -Path $Fixture

    { Get-AdvancedInstallerMsiInfo -Installer $Info } | Should -Throw '*selects different MSI paths by host architecture*'
  }

  It 'Should give MainAppURL precedence over embedded payload-table entries' {
    InModuleScope AdvancedInstaller {
      $Selection = Get-AdvancedInstallerMsiPayloadSelection -File @(
        [pscustomobject]@{
          Index         = 0
          Name          = 'Embedded.msi'
          SelectorType  = 1
          SelectorGroup = 0
        }
      ) -GeneralOptions ([pscustomobject]@{
          MainAppURL   = 'https://downloads.example.test/Product.msi?token=value'
          AllPlatforms = 'true'
        })

      $Selection.SelectionMethod | Should -Be 'MainAppUrl'
      $Selection.SourceKind | Should -Be 'Download'
      $Selection.ArchitectureSelectionMode | Should -Be 'Wow64Suffix'
      $Selection.X86MainAppUrl | Should -Be 'https://downloads.example.test/Product.msi?token=value'
      $Selection.X64MainAppUrl | Should -Be 'https://downloads.example.test/Product.x64.msi?token=value'
      $Selection.Arm64MainAppUrl | Should -Be 'https://downloads.example.test/Product.x64.msi?token=value'
      $Selection.BaseMsiPath | Should -BeNullOrEmpty
    }
  }

  It 'Should expand nested 7z payloads in place' {
    $Fixture = Get-InstallerFixture -Name 'teracopy3.9.exe' -Url 'https://codesector.com/files/teracopy3.9.exe'
    $ExpandedPath = Join-Path $Script:FixtureDirectory 'teracopy-expanded'
    Remove-Item -Path $ExpandedPath -Recurse -Force -ErrorAction SilentlyContinue

    try {
      Expand-AdvancedInstaller -Path $Fixture -DestinationPath $ExpandedPath -CollisionAction Rename | Out-Null
      Test-Path -Path (Join-Path $ExpandedPath '5DE3EEA\TeraCopy.msi') | Should -BeTrue
      Test-Path -Path (Join-Path $ExpandedPath '5DE3EEA\TeraCopy.x64.msi') | Should -BeTrue
    } finally {
      Remove-Item -Path $ExpandedPath -Recurse -Force -ErrorAction SilentlyContinue
    }
  }

  It 'Should skip FILES.7z before inspecting nested archives' {
    $Fixture = Join-Path $Script:FixtureDirectory 'synthetic-files-archive.bin'
    [System.IO.File]::WriteAllBytes($Fixture, [byte[]]@(0x46, 0x49, 0x4c, 0x45))

    $ExpandedPath = Join-Path $Script:FixtureDirectory 'synthetic-files-archive-expanded'
    Remove-Item -Path $ExpandedPath -Recurse -Force -ErrorAction SilentlyContinue

    $Installer = [pscustomobject]@{
      Path  = $Fixture
      Files = @(
        [pscustomobject]@{
          Name      = 'ABCDEF0\FILES.7z'
          Size      = 4
          Offset    = 0
          XorLength = 0
        }
      )
    }

    try {
      Expand-AdvancedInstaller -Installer $Installer -DestinationPath $ExpandedPath -CollisionAction Rename | Out-Null
      Test-Path -Path (Join-Path $ExpandedPath 'ABCDEF0\FILES.7z') | Should -BeTrue
    } finally {
      Remove-Item -Path $ExpandedPath -Recurse -Force -ErrorAction SilentlyContinue
    }
  }

  It 'Should classify nested archive candidates structurally by catalog selectors rather than magic filenames' {
    $Module = Get-DumplingsInProcessTestModule AdvancedInstaller
    $Results = & $Module {
      @{
        ClassicAppFiles         = Test-AdvancedInstallerNestedArchiveCandidate -Entry ([pscustomobject]@{ Name = 'diehard-external-63-FILES.7z'; SelectorType = 3; SelectorGroup = 6 }) -Path 'C:\tmp\diehard-external-63-FILES.7z'
        ModernAppFiles          = Test-AdvancedInstallerNestedArchiveCandidate -Entry ([pscustomobject]@{ Name = 'custom-data.7z'; SelectorType = 8; SelectorGroup = 6 }) -Path 'C:\tmp\custom-data.7z'
        CompressedMainNamedFile = Test-AdvancedInstallerNestedArchiveCandidate -Entry ([pscustomobject]@{ Name = 'FILES.7z'; SelectorType = 3; SelectorGroup = 7 }) -Path 'C:\tmp\FILES.7z'
        CompressedMainMsiName   = Test-AdvancedInstallerNestedArchiveCandidate -Entry ([pscustomobject]@{ Name = 'app.msi'; SelectorType = 3; SelectorGroup = 7 }) -Path 'C:\tmp\app.msi'
      }
    }

    $Results.ClassicAppFiles | Should -BeFalse
    $Results.ModernAppFiles | Should -BeFalse
    $Results.CompressedMainNamedFile | Should -BeTrue
    $Results.CompressedMainMsiName | Should -BeTrue
  }

  It 'Should locate Advanced Installer footers ending at the ADVINSTSFX marker' {
    $Fixture = New-AdvancedInstallerFooterFixture -Name 'synthetic-footer-at-eof.bin' -FooterLength 74
    $Info = Get-AdvancedInstallerInfo -Path $Fixture

    $Info.InstallerType | Should -Be 'exe'
    $Info.FooterOffset | Should -Be ((Get-Item -Path $Fixture).Length - 74)
    $Info.FileCount | Should -Be 1
    $Info.Files.Name | Should -Contain 'payload.bin'
    $Info.BootstrapperIdRoute | Should -Be 'ascii-guid-v4-n'
    $Info.BootstrapperId | Should -Be '{00112233-4455-4677-8899-AABBCCDDEEFF}'
  }

  It 'Should locate a valid footer behind a decoy when the marker is <Location>' -ForEach @(
    @{ Location = 'within the terminal window'; TailLength = 128 }
    @{ Location = 'split across two windows'; TailLength = (1MB - 5) }
    @{ Location = 'before the terminal window'; TailLength = (1MB + 4096) }
  ) {
    $Fixture = New-AdvancedInstallerFooterFixture -Name "synthetic-footer-tail-$TailLength.bin" -FooterLength 74
    $Stream = [IO.File]::OpenWrite($Fixture)
    try {
      $FooterOffset = $Stream.Length - 74
      $Stream.Position = $Stream.Length + $TailLength - 10
      $Stream.Write([Text.Encoding]::ASCII.GetBytes('ADVINSTSFX'))
    } finally { $Stream.Dispose() }

    $Info = Get-AdvancedInstallerInfo -Path $Fixture
    $Info.FooterOffset | Should -Be $FooterOffset
    $Info.Files.Name | Should -Be 'payload.bin'
  }

  It 'Should share the footer candidate cap across tail and prefix with <Decoys> decoys' -ForEach @(
    @{ Decoys = 4095; Expected = 'match' }
    @{ Decoys = 4096; Expected = 'mismatch' }
  ) {
    $Fixture = New-AdvancedInstallerFooterFixture -Name "synthetic-footer-cap-$Decoys.bin" -FooterLength 74
    $Stream = [IO.File]::OpenWrite($Fixture)
    try {
      $OriginalLength = $Stream.Length
      $Stream.SetLength($OriginalLength + 1MB + 128KB)
      $Stream.Position = $OriginalLength + 64
      $Stream.Write([Text.Encoding]::ASCII.GetBytes('ADVINSTSFX' * ($Decoys - 2048)))
      $Stream.Position = $OriginalLength + 1MB
      $Stream.Write([Text.Encoding]::ASCII.GetBytes('ADVINSTSFX' * 2048))
    } finally { $Stream.Dispose() }

    $Probe = Get-AdvancedInstallerFormatInfo -Path $Fixture -AsProbe
    $Probe.Applicability | Should -BeExactly $Expected
  }

  It 'Should route a completely consumed ANSI catalog through the historical profile' {
    $Fixture = New-AdvancedInstallerFooterFixture -Name 'synthetic-ansi-footer.bin' -FooterLength 74 -CharacterMode Ansi -CatalogVersion V0
    $Info = Get-AdvancedInstallerInfo -Path $Fixture

    $Info.IsSupported | Should -BeTrue
    $Info.FormatProfileId | Should -Be 'classic-ansi-v0'
    $Info.CatalogRoute | Should -Be 'catalog-v0-ansi'
    $Info.CharacterMode | Should -Be 'Ansi'
    $Info.ValidationStatus | Should -Be 'PartiallyValidated'
    $Info.ValidatedBuilderVersions | Should -Be '6.3'
  }

  It 'Should parse and expand controlled Advanced Installer 6.3 external-resource media' {
    $Fixture = Join-Path $Script:BuilderFixtureDirectory '6.3\diehard-external-63.exe'
    if (-not (Test-Path -LiteralPath $Fixture -PathType Leaf)) {
      Set-ItResult -Skipped -Because 'The VM-built Advanced Installer 6.3 external-media fixture is not present in the persistent cache.'
      return
    }
    (Get-FileHash -LiteralPath $Fixture -Algorithm SHA256).Hash | Should -Be '2BF1FC4A485EC315954456656824DC76BC2873BD90304E60CAA8F2ED54191C5E'

    $Info = Get-AdvancedInstallerInfo -Path $Fixture
    $MsiInfo = Get-AdvancedInstallerMsiInfo -Installer $Info

    $Info.FormatProfileId | Should -Be 'classic-ansi-v0'
    $Info.ExternalResourceCount | Should -Be 3
    $Info.ExternalResources.Name | Should -Contain 'diehard-external-63.7z'
    $Info.MediaType | Should -Be 'ExternalResources'
    $Info.MsiPayloadSelection.SourceKind | Should -Be 'ExternalArchive'
    $MsiInfo.InstallerBuilderVersion | Should -Be '6.3'
    $MsiInfo.SelectedMsiPath | Should -Be 'diehard-external-63.msi'
  }

  It 'Should parse ANSI and Unicode external-resource tables without real media' -ForEach @(
    @{ CharacterMode = 'Ansi'; CatalogRoute = 'catalog-v0-ansi'; ExternalRoute = 'external-v1-ansi' }
    @{ CharacterMode = 'Unicode'; CatalogRoute = 'catalog-v0-unicode'; ExternalRoute = 'external-v1-unicode' }
  ) {
    $ExternalName = "synthetic-external-$CharacterMode.ini"
    $Fixture = New-AdvancedInstallerFooterFixture -Name "synthetic-external-$CharacterMode.bin" -FooterLength 74 -CharacterMode $CharacterMode -CatalogVersion V0 -ExternalName $ExternalName
    $Info = Get-AdvancedInstallerInfo -Path $Fixture

    $Info.CatalogRoute | Should -Be $CatalogRoute
    $Info.ExternalResourceRoute | Should -Be $ExternalRoute
    $Info.ExternalResourceCount | Should -Be 1
    $Info.ExternalResources[0].Name | Should -Be $ExternalName
    $Info.ExternalResources[0].MissingExternal | Should -BeFalse
    $Info.ConfigurationEntry | Should -Be $ExternalName
  }

  It 'Should probe and extract pinned historical Advanced Installer <Version> media' -Tag RealFixture -ForEach @(
    @{
      Version = '6.3'; RelativePath = 'Builders/AdvancedInstaller/6.3/diehard-ansi-63.exe'
      ExpectedProfile = 'classic-ansi-v0'; Catalog = 'catalog-v0-ansi'; MediaType = 'CompressedSingleExe'; Source = 'EmbeddedArchive'; ProductVersion = '1.1'
      MsiPath = '152EE16\diehard-exe-63.msi'; MsiHash = '691E69BBFFAFA6A4FE54B05A45EF62CA543C0BA52F5291A9FB78ED42472C0A73'
      ExeHash = 'B1E949F307CFFDE7B7FBECDDE89C371A1F731659C523386E25788466A7A652B5'
    }
    @{
      Version = '6.4'; RelativePath = 'Builders/AdvancedInstaller/6.4/diehard-unicode-64.exe'
      ExpectedProfile = 'classic-unicode-v0'; Catalog = 'catalog-v0-unicode'; MediaType = 'CompressedSingleExe'; Source = 'EmbeddedArchive'; ProductVersion = '1.1'
      MsiPath = '152EE16\diehard-exe-buildcomponent.msi'; MsiHash = '6E4524F322BB33E4A2035DA005194C16C7A5B4F4784B4DCEC7CA74B66DF5E454'
      ExeHash = 'F3ABF80F47289B10FDA630CE1783054A575F245FB9BB39A657C36DC9247EA27D'
    }
    @{
      Version = '8.6'; RelativePath = 'Builders/AdvancedInstaller/8.6/diehard-86.exe'
      ExpectedProfile = 'classic-unicode-v1'; Catalog = 'catalog-v1-unicode'; MediaType = 'CompressedSingleExe'; Source = 'EmbeddedArchive'; ProductVersion = '1.1'
      MsiPath = '52EE162\diehard-exe-86.msi'; MsiHash = '76147281CAB99950F25A3E0394FAEE4F8F951BB66E0EBA67814AF80218F2DA27'
      ExeHash = 'C71485F2A130EBEEF428B0666CD674A897D92156734BA2C4A102F21C800E5596'
    }
    @{
      Version = '10.3'; RelativePath = 'Installers/AdvancedInstaller/TexasInstruments.TI-Nspire.ComputerLink/3.9.0.455/TINspireComputerLink-3.9.0.455.exe'
      ExpectedProfile = 'classic-unicode-v1'; Catalog = 'catalog-v1-unicode'; MediaType = 'SingleExe'; Source = 'EmbeddedMsi'; ProductVersion = '3.9.0.455'
      MsiPath = 'ComputerLink.msi'; MsiHash = '3390368A712F0BBF3CA202112311B98321E5C67E820ED23A70913F6876F97D3D'
      ExeHash = 'BA2FC9D459A9E0E1C74B2908A86208C629BE67BA5CB42203830BE79D1E96E66E'
    }
    @{
      Version = '16.4.1'; RelativePath = 'Installers/AdvancedInstaller/DZEDSystems.DragonframeLicenseManager/3.0.3/DragonframeLicenseManager_3.0.3-Setup.exe'
      ExpectedProfile = 'classic-unicode-v1'; Catalog = 'catalog-v1-unicode'; MediaType = 'SingleExe'; Source = 'EmbeddedMsi'; ProductVersion = '3.0.3'
      MsiPath = 'DFLM.msi'; MsiHash = '3672C8B19B2937707E15446FD91E1DE7B1EBE46B3597ED5A5D091949E37202CA'
      ExeHash = '0D8C9B677F3DCF1549BF6190E6C248D8F018E120751811F907CB81C8404AFB3E'
    }
  ) {
    $Fixture = Resolve-DumplingsTestFixturePath -RelativePath $RelativePath
    if (-not (Test-Path -LiteralPath $Fixture -PathType Leaf)) {
      Set-ItResult -Skipped -Because "Historical EXE is not in the fixture cache: $RelativePath"
      return
    }
    (Get-DumplingsTestFixtureHash -Path $Fixture) | Should -BeExactly $ExeHash

    $Probe = Get-AdvancedInstallerFormatInfo -Path $Fixture -AsProbe
    $Probe.Applicability | Should -BeExactly 'match'
    $Probe.Context.IsSupported | Should -BeTrue
    $Info = $Probe.Context.Installer
    $Info.FooterRoute | Should -BeExactly 'footer-v1'
    $Info.FormatProfileId | Should -BeExactly $ExpectedProfile
    $Info.CatalogRoute | Should -BeExactly $Catalog
    $Info.MediaType | Should -BeExactly $MediaType
    $Info.BuilderVersion | Should -BeNullOrEmpty
    $Info.MsiPayloadSelection.SourceKind | Should -BeExactly $Source
    $Info.MsiPayloadSelection.BaseMsiPath | Should -BeExactly $MsiPath

    $Destination = Join-Path $TestDrive "historical-$Version"
    $null = Expand-AdvancedInstaller -Installer $Info -Name $Info.MsiPayloadSelection.SourceEntryName -DestinationPath $Destination -CollisionAction Error
    $Extracted = @(Get-ChildItem -LiteralPath $Destination -Filter '*.msi' -File -Recurse)
    $Extracted | Should -HaveCount 1
    [IO.Path]::GetRelativePath($Destination, $Extracted[0].FullName) | Should -BeExactly $MsiPath
    (Get-DumplingsTestFixtureHash -Path $Extracted[0].FullName) | Should -BeExactly $MsiHash
    $Msi = Get-MsiInstallerInfo -Path $Extracted[0].FullName
    $Msi.InstallerBuilderVersion | Should -BeExactly $Version
    $Msi.InstallerBuilderVersionSource | Should -BeExactly 'SummaryInformation.CreatingApp'
    $Msi.DisplayVersion | Should -BeExactly $ProductVersion
  }

  It 'Should reject the pinned official 6.4 builder MSI as EXE media' -Tag RealFixture {
    $Fixture = Join-Path $Script:BuilderFixtureDirectory '6.4/OfficialInstaller/AdvancedInstaller-6.4.msi'
    if (-not (Test-Path -LiteralPath $Fixture -PathType Leaf)) {
      Set-ItResult -Skipped -Because 'The official Advanced Installer 6.4 builder MSI is not in the fixture cache.'
      return
    }
    (Get-DumplingsTestFixtureHash -Path $Fixture) | Should -BeExactly '72A5D349F6E97AF59EECE121BA12E5F69E333FEBE06381D072022B241F0E7028'
    (Get-MsiInstallerInfo -Path $Fixture).DisplayVersion | Should -BeExactly '6.4'
    (Get-AdvancedInstallerFormatInfo -Path $Fixture -AsProbe).Applicability | Should -BeExactly 'mismatch'
  }

  It 'Should identify a controlled web installer without treating external archives as the selected MSI' {
    $Fixture = Join-Path $Script:BuilderFixtureDirectory '8.6\Web\diehard-86.exe'
    if (-not (Test-Path -LiteralPath $Fixture -PathType Leaf)) {
      Set-ItResult -Skipped -Because 'The VM-built Advanced Installer 8.6 web fixture is not present in the persistent cache.'
      return
    }

    $Info = Get-AdvancedInstallerInfo -Path $Fixture

    $Info.MediaType | Should -Be 'WebInstaller'
    $Info.MsiPayloadSelection.SourceKind | Should -Be 'Download'
    $Info.MsiPayloadSelection.MainAppUrl | Should -Be 'https://example.invalid/diehard-exe-86.msi'
    $Info.ExternalResources.ExternalRole | Should -Contain 6
    $Info.ExternalResources.ExternalRole | Should -Contain 7
  }

  It 'Should project compressed prerequisite payload evidence from the outer catalog' {
    $Fixture = Join-Path $Script:BuilderFixtureDirectory '8.6\prereq-lzma-86.exe'
    if (-not (Test-Path -LiteralPath $Fixture -PathType Leaf)) {
      Set-ItResult -Skipped -Because 'The VM-built Advanced Installer 8.6 prerequisite fixture is not present in the persistent cache.'
      return
    }

    $Info = Get-AdvancedInstallerInfo -Path $Fixture

    $Info.HasPrerequisitePayloads | Should -BeTrue
    $Info.PrerequisitePayloads | Should -HaveCount 1
    $Info.PrerequisitePayloads[0].Name | Should -Be 'prerequisite.exe'
    $Info.PrerequisitePayloads[0].SelectorType | Should -Be 100
    $Info.PrerequisitePayloads[0].SelectorGroup | Should -Be 9
    $Info.PrerequisitePayloads[0].Compression | Should -Be 'Lzma'
  }

  It 'Should project controlled 23.9 MSI/MSIX operating-system selection evidence' -Tag RealFixture {
    $Fixture = Join-Path $Script:BuilderFixtureDirectory '23.9\mixed-controlled-Msi.exe'
    if (-not (Test-Path -LiteralPath $Fixture -PathType Leaf)) {
      Set-ItResult -Skipped -Because 'The VM-built Advanced Installer 23.9 mixed MSI/MSIX fixture is not present in the persistent cache.'
      return
    }
    (Get-FileHash -LiteralPath $Fixture -Algorithm SHA256).Hash | Should -Be '69DA24AA345F12F99FEBC14ABE4335FD9CA51B9A6BD5EB4C6D2D54B34C910C99'

    $Info = Get-AdvancedInstallerInfo -Path $Fixture

    $Info.MediaType | Should -Be 'MsiMsixPlatformSelection'
    $Info.MediaInfo.HasPlatformPayloadSelection | Should -BeTrue
    $Info.PlatformPayloadSelection.SelectionMethod | Should -Be 'OperatingSystemVersion'
    $Info.PlatformPayloadSelection.MinimumWindowsVersion | Should -Be '10.0.17763.0'
    $Info.PlatformPayloadSelection.PackageFullName | Should -Be 'Caphyon.SparsePackage_1.0.0.0_x64__pm3gqw982fx6e'
    $Info.PlatformPayloadSelection.PackageFamilyName | Should -Be 'Caphyon.SparsePackage_pm3gqw982fx6e'
    $Info.PlatformPayloadSelection.PackageArchitecture | Should -Be 'x64'
    $Info.PlatformPayloadSelection.LegacyMsiSelection.SourceEntryName | Should -Be 'mixed-controlled-Msi.msi'
    $Info.PlatformPayloadSelection.ModernPayloads | Should -HaveCount 1
    $Info.PlatformPayloadSelection.ModernPayloads[0].Name | Should -Be 'Sparse Package-x64.msix'
    $Info.PlatformPayloadSelection.ModernPayloads[0].SelectorType | Should -Be 1
    $Info.PlatformPayloadSelection.ModernPayloads[0].SelectorGroup | Should -Be 18
    $Info.Diagnostics.Message | Should -Contain 'Advanced Installer selects an MSIX/AppX package on supported Windows versions and an MSI on older systems; analyze both nested packages before updating installed-state metadata.'

    $Destination = Join-Path $TestDrive 'advanced-installer-mixed-platform'
    Expand-AdvancedInstaller -Installer $Info -DestinationPath $Destination -CollisionAction Error | Out-Null
    $MsiPath = Join-Path $Destination 'mixed-controlled-Msi.msi'
    (Get-DumplingsTestFixtureHash -Path $MsiPath) | Should -BeExactly '0BE1E5AA2319527D84CA0A5C5BF1157BC2B688C6AF118E7D7572AF972693609A'
    (Get-DumplingsTestFixtureHash -Path (Join-Path $Destination 'Sparse Package-x64.msix')) | Should -BeExactly 'BEADFF13A3DFCFCED26D7CE023F3F3AF946605D4EACA267F96C7FBFC9FB6FF8E'
    $Msi = Get-MsiInstallerInfo -Path $MsiPath
    $Msi.SummaryCreatingApplication | Should -BeExactly 'Sparse Package (Evaluation Installer)'
    $Msi.InstallerBuilderVersion | Should -BeNullOrEmpty
  }

  It 'Should reject an invalid physical-footer pointer in an otherwise valid footer' {
    $Fixture = New-AdvancedInstallerFooterFixture -Name 'synthetic-invalid-catalog-end.bin' -FooterLength 74
    $Bytes = [IO.File]::ReadAllBytes($Fixture)
    $FooterOffset = $Bytes.Length - 74
    [BitConverter]::GetBytes([uint32]($FooterOffset - 1)).CopyTo($Bytes, $FooterOffset + 16)
    [IO.File]::WriteAllBytes($Fixture, $Bytes)

    $Info = Get-AdvancedInstallerFormatInfo -Path $Fixture

    $Info.IsAdvancedInstaller | Should -BeFalse
    $Info.Diagnostics | Should -Not -BeNullOrEmpty
  }

  It 'Should reject a bare ADVINSTSFX marker without a valid footer and catalog' {
    $Fixture = Join-Path $Script:FixtureDirectory 'synthetic-bare-marker.bin'
    [IO.File]::WriteAllBytes($Fixture, [Text.Encoding]::ASCII.GetBytes('prefix-ADVINSTSFX-suffix'))

    $FormatInfo = Get-AdvancedInstallerFormatInfo -Path $Fixture

    $FormatInfo.IsAdvancedInstaller | Should -BeFalse
    $FormatInfo.IsSupported | Should -BeFalse
    $FormatInfo.Diagnostics | Should -Not -BeNullOrEmpty
    $Probe = Get-AdvancedInstallerFormatInfo -Path $Fixture -AsProbe
    $Probe.Applicability | Should -BeExactly 'mismatch'
    $Probe.Unsupported | Should -BeFalse
  }

  It 'Should keep an unreadable catalog indeterminate after validating the footer' {
    $Fixture = New-AdvancedInstallerFooterFixture -Name 'invalid-record-count.bin' -FooterLength 74
    $Bytes = [IO.File]::ReadAllBytes($Fixture)
    [BitConverter]::GetBytes([uint32]32).CopyTo($Bytes, $Bytes.Length - 74 + 8)
    [IO.File]::WriteAllBytes($Fixture, $Bytes)

    $Probe = Get-AdvancedInstallerFormatInfo -Path $Fixture -AsProbe
    $Probe.Applicability | Should -BeExactly 'indeterminate'
    $Probe.Unsupported | Should -BeFalse
    $Probe.Context.Diagnostics.Message | Should -Match 'No Advanced Installer catalog route validated'
  }

  It 'Should resolve every catalog profile to registered routes' {
    InModuleScope AdvancedInstaller {
      $PreviousMaximum = $null
      foreach ($FormatProfile in $Script:AdvancedInstallerCatalog.Profiles) {
        $Script:AdvancedInstallerFooterHandlers.ContainsKey($FormatProfile.FooterRoute) | Should -BeTrue
        $Script:AdvancedInstallerCatalogHandlers.ContainsKey($FormatProfile.CatalogRoute) | Should -BeTrue
        $Script:AdvancedInstallerExternalResourceHandlers.ContainsKey($FormatProfile.ExternalResourceRoute) | Should -BeTrue
        $Script:AdvancedInstallerConfigurationHandlers.ContainsKey($FormatProfile.ConfigurationRoute) | Should -BeTrue
        $Script:AdvancedInstallerCatalog.PayloadRoutes.ContainsKey($FormatProfile.PayloadRoute) | Should -BeTrue
        $Script:AdvancedInstallerCatalog.TransformRoutes.ContainsKey($FormatProfile.TransformRoute) | Should -BeTrue
        $FormatProfile.BootstrapperIdRoute | Should -Be 'ascii-guid-v4-n'

        $Minimum = [version]$FormatProfile.MinimumBuilderVersion
        $Maximum = [version]$FormatProfile.MaximumBuilderVersion
        $Maximum | Should -BeGreaterOrEqual $Minimum
        if ($null -ne $PreviousMaximum) { $Minimum | Should -BeGreaterThan $PreviousMaximum }
        $PreviousMaximum = $Maximum
      }
      $Script:AdvancedInstallerCatalog.PayloadRoutes['selector-v1'].MsixPackageSelector | Should -Be @(1, 18)
    }
  }

  It 'Should use the compatibility route for explicit future builder versions' {
    InModuleScope AdvancedInstaller {
      $FormatProfile = Resolve-AdvancedInstallerFormatProfile -StructureVersion 100 -CharacterMode Unicode -CatalogRoute 'catalog-v1-unicode' -BuilderVersion '24.0'

      $FormatProfile.Id | Should -Be 'classic-compatible-v1'
      $FormatProfile.IsFallback | Should -BeTrue
    }
  }

  It 'Should reject fallback media whose payload transform is unknown' {
    $Fixture = New-AdvancedInstallerFooterFixture -Name 'synthetic-future-opaque.bin' -FooterLength 74 -StructureVersion 101 -TransformFlag 99
    $Info = Get-AdvancedInstallerFormatInfo -Path $Fixture

    $Info.IsAdvancedInstaller | Should -BeTrue
    $Info.IsFallback | Should -BeTrue
    $Info.IsSupported | Should -BeFalse
    $Info.Diagnostics.Message | Should -Contain 'One or more Advanced Installer payloads use an unsupported transform; format metadata is available but full extraction is not.'
    $Probe = Get-AdvancedInstallerFormatInfo -Path $Fixture -AsProbe
    $Probe.Applicability | Should -BeExactly 'match'
    $Probe.Unsupported | Should -BeTrue
    $Probe.Context.IsAdvancedInstaller | Should -BeTrue
    $Probe.Context.FormatProfileId | Should -BeExactly $Info.FormatProfileId
    $Probe.Context.Installer | Should -BeNullOrEmpty
  }

  It 'Should report AES-256 evidence and release the controlled encrypted payload' {
    $Fixture = Join-Path $Script:BuilderFixtureDirectory '8.6\diehard-aes-86.exe'
    if (-not (Test-Path -LiteralPath $Fixture -PathType Leaf)) {
      Set-ItResult -Skipped -Because 'The VM-built Advanced Installer 8.6 AES fixture is not present in the persistent cache.'
      return
    }
    (Get-FileHash -LiteralPath $Fixture -Algorithm SHA256).Hash | Should -Be '45FCDFB418893C783AE398CDC63D3ED452E1857B5BF722DBF5A9C254949F9762'

    $Info = Get-AdvancedInstallerInfo -Path $Fixture
    { Get-AdvancedInstallerMsiInfo -Installer $Info } | Should -Throw '*AES-256 encrypted*'
  }

  It 'Should locate signed Advanced Installer footers beyond the old 10 KB tail window' {
    $Fixture = Get-InstallerFixture -Name 'Setup.DVLS.Console.2026.1.15.0.exe' -Url 'https://cdn.devolutions.net/download/Setup.DVLS.Console.2026.1.15.0.exe'
    $Info = Get-AdvancedInstallerInfo -Path $Fixture
    $MsiInfo = Get-AdvancedInstallerMsiInfo -Installer $Info

    $Info.InstallerType | Should -Be 'exe'
    $Info.Files.Name | Should -Contain '72E5885\Setup.DVLS.Console.2026.1.15.0.7z'
    $MsiInfo.DisplayVersion | Should -Be '2026.1.15.0'
    $MsiInfo.ProductCode | Should -Be '{2EC8D12C-9845-473A-A6D9-DF75172E5885}'
    $MsiInfo.UpgradeCode | Should -Be '{F036F415-628F-4FE1-A550-13AE231667EF}'
  }

  It 'Should parse the 2 GB BenchMate installer within the performance watchdog' -Tag 'RealFixture', 'Benchmark' {
    $Name = 'bm-14.2.0.exe'
    $Url = 'https://dl.benchmate.org/bm-14.2.0.exe'
    $Sha256 = '123DD975FBE1BEDCE784BF30C755392CE69C92E07D555E9051422DD8EDFC6506'
    $Fixture = Resolve-DumplingsTestFixturePath -RelativePath (Resolve-DumplingsTestFixtureCatalogPath -Name $Name)
    if (-not (Test-DumplingsTestFixtureCacheEntry -Path $Fixture -Sha256 $Sha256)) {
      if ($env:DUMPLINGS_DOWNLOAD_LARGE_TEST_FIXTURES -eq '1') {
        $Fixture = Get-DumplingsTestFixture -RelativePath (Resolve-DumplingsTestFixtureCatalogPath -Name $Name) -Uri $Url -Sha256 $Sha256
      } else {
        Set-ItResult -Skipped -Because 'Set DUMPLINGS_DOWNLOAD_LARGE_TEST_FIXTURES=1 to cache the 2.1 GB BenchMate performance fixture.'
        return
      }
    }

    $Stopwatch = [Diagnostics.Stopwatch]::StartNew()
    $Info = Get-AdvancedInstallerInfo -Path $Fixture
    $MsiInfo = Get-AdvancedInstallerMsiInfo -Installer $Info
    $Stopwatch.Stop()

    (Get-Item -LiteralPath $Fixture).Length | Should -Be 2167225168
    $Info.ConfigurationEntry | Should -Be 'bm-14.2.0.0.ini'
    $Info.MsiPayloadSelection.SourceKind | Should -Be 'EmbeddedArchive'
    $Info.MsiPayloadSelection.ArchitectureSelectionMode | Should -Be 'FixedPath'
    $MsiInfo.SelectedMsiPath | Should -Be 'C3C022B\bm.msi'
    $MsiInfo.DisplayVersion | Should -Be '14.2.0.0'
    $MsiInfo.ProductCode | Should -Be '{28D8C509-9AB2-4FFB-A832-85CE7C3C022B}'
    $MsiInfo.UpgradeCode | Should -Be '{B63C1D13-2833-4F4A-8605-93F87F8599F6}'
    $Stopwatch.Elapsed.TotalSeconds | Should -BeLessThan 60
  }
}

Describe 'AdvancedInstaller extraction budget and cleanup boundaries' -Tag 'Unit' {
  It 'closes SourceStream when opening DestinationStream fails and preserves truncated XOR header errors' {
    InModuleScope AdvancedInstaller {
      $SourceFile = Join-Path $TestDrive 'ai-cleanup-source.bin'
      [IO.File]::WriteAllBytes($SourceFile, [byte[]](1, 2, 3, 4))

      $ExistingDirTarget = Join-Path $TestDrive 'existing-dir-blocks-file-open'
      $null = New-Item -Path $ExistingDirTarget -ItemType Directory -Force
      $Entry = [pscustomobject]@{ Offset = 0L; Size = 4L; XorLength = 0; IsExternal = $false }
      { Write-AdvancedInstallerEntry -Path $SourceFile -Entry $Entry -DestinationPath $ExistingDirTarget } | Should -Throw

      # If SourceStream leaked on destination-open failure, deleting the source file on Windows would fail with a sharing violation.
      Remove-Item -LiteralPath $SourceFile -Force
      Test-Path -LiteralPath $SourceFile | Should -BeFalse

      $ShortSource = Join-Path $TestDrive 'ai-short-header.bin'
      $OutPath = Join-Path $TestDrive 'ai-short-out.bin'
      [IO.File]::WriteAllBytes($ShortSource, [byte[]](1, 2))
      $ShortEntry = [pscustomobject]@{ Offset = 0L; Size = 16L; XorLength = 8; IsExternal = $false }
      { Write-AdvancedInstallerEntry -Path $ShortSource -Entry $ShortEntry -DestinationPath $OutPath } | Should -Throw '*Unexpected end of stream while decoding an Advanced Installer payload header*'
    }
  }

  It 'enforces MaximumExpandedBytes and cleans up temporary .7z files on write failure in Expand-AdvancedInstaller' {
    $SourceFile = Join-Path $TestDrive 'ai-budget-source.bin'
    [IO.File]::WriteAllBytes($SourceFile, [byte[]]::new(64))
    $OutDir = Join-Path $TestDrive 'ai-budget-out'
    $FakeInstaller = [pscustomobject]@{
      Path  = $SourceFile
      Files = @(
        [pscustomobject]@{ Name = 'payload.msi'; Offset = 0L; Size = 1024L; XorLength = 0; SelectorType = 3; SelectorGroup = 7; EncodingFlag = 0; CanExtract = $true }
      )
    }
    { Expand-AdvancedInstaller -Installer $FakeInstaller -DestinationPath $OutDir -CollisionAction Overwrite -MaximumExpandedBytes 512 } | Should -Throw '*maximum expanded byte limit*'

    InModuleScope AdvancedInstaller {
      $FailOutDir = Join-Path $TestDrive 'ai-temp-cleanup-out'
      $FailSource = Join-Path $TestDrive 'ai-temp-cleanup-source.bin'
      [IO.File]::WriteAllBytes($FailSource, [byte[]]::new(16))
      Mock Write-AdvancedInstallerEntry {
        param($Path, $Entry, $DestinationPath)
        [IO.File]::WriteAllBytes($DestinationPath, [byte[]](1, 2, 3))
        throw 'simulated write failure'
      }
      $InstallerObj = [pscustomobject]@{
        Path  = $FailSource
        Files = @(
          [pscustomobject]@{ Name = 'app.msi'; Offset = 0L; Size = 32L; XorLength = 0; SelectorType = 3; SelectorGroup = 7; EncodingFlag = 0; CanExtract = $true }
        )
      }
      { Expand-AdvancedInstaller -Installer $InstallerObj -DestinationPath $FailOutDir -CollisionAction Overwrite } | Should -Throw '*simulated write failure*'
      @(Get-ChildItem -LiteralPath $FailOutDir -Filter '*.7z' -File -ErrorAction SilentlyContinue) | Should -HaveCount 0
    }
  }

  It 'skips oversized application-file archives and non-MSI blobs under -MsiOnly while retaining MSI and (3,7) entries' {
    $SourceFile = Join-Path $TestDrive 'ai-msionly-source.bin'
    $MsiPayload = [Text.Encoding]::ASCII.GetBytes('FAKE-MSI-BYTES-OK')
    [IO.File]::WriteAllBytes($SourceFile, $MsiPayload)
    $OutDir = Join-Path $TestDrive 'ai-msionly-out'
    $FakeInstaller = [pscustomobject]@{
      Path  = $SourceFile
      Files = @(
        [pscustomobject]@{ Name = 'ABCDEF0\FILES.7z'; Offset = 0L; Size = 3000000000L; XorLength = 0; SelectorType = 8; SelectorGroup = 6; EncodingFlag = 0; CanExtract = $true }
        [pscustomobject]@{ Name = 'ABCDEF0\disk1.cab'; Offset = 0L; Size = 3000000000L; XorLength = 0; SelectorType = 1; SelectorGroup = 0; EncodingFlag = 0; CanExtract = $true }
        [pscustomobject]@{ Name = 'ABCDEF0\app.msi'; Offset = 0L; Size = [long]$MsiPayload.Length; XorLength = 0; SelectorType = 1; SelectorGroup = 0; EncodingFlag = 0; CanExtract = $true }
      )
    }

    Expand-AdvancedInstaller -Installer $FakeInstaller -DestinationPath $OutDir -CollisionAction Overwrite -MaximumExpandedBytes 1024 -MsiOnly | Out-Null
    Test-Path -LiteralPath (Join-Path $OutDir 'ABCDEF0\app.msi') -PathType Leaf | Should -BeTrue
    Test-Path -LiteralPath (Join-Path $OutDir 'ABCDEF0\FILES.7z') | Should -BeFalse
    Test-Path -LiteralPath (Join-Path $OutDir 'ABCDEF0\disk1.cab') | Should -BeFalse

    # Verify nested archive extraction under -MsiOnly requests ONLY '*.msi' members (not large non-MSI members)
    InModuleScope AdvancedInstaller {
      $NestedSource = Join-Path $TestDrive 'ai-msionly-nested.bin'
      [IO.File]::WriteAllBytes($NestedSource, [byte[]](0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C, 0, 0))
      $NestedOut = Join-Path $TestDrive 'ai-msionly-nested-out'
      $CapturedName = $null
      Mock Get-AdvancedInstallerArchiveInfo {
        [pscustomobject]@{ IsEncrypted = $false; HasMsi = $true; EntryCount = 2; EncryptedEntryCount = 0 }
      }
      Mock Expand-AdvancedInstallerArchive {
        param($Path, $DestinationPath, $Name, $CollisionAction, $MaximumExpandedBytes, [ref]$WrittenBytes)
        $script:CapturedName = $Name
        if ($null -ne $WrittenBytes) { $WrittenBytes.Value = 32L }
        return $DestinationPath
      }
      $NestedInstaller = [pscustomobject]@{
        Path  = $NestedSource
        Files = @(
          [pscustomobject]@{ Name = 'PKG\app.msi'; Offset = 0L; Size = 8L; XorLength = 0; SelectorType = 3; SelectorGroup = 7; EncodingFlag = 0; CanExtract = $true }
        )
      }
      Expand-AdvancedInstaller -Installer $NestedInstaller -DestinationPath $NestedOut -CollisionAction Overwrite -MaximumExpandedBytes 1024 -MsiOnly | Out-Null
      $script:CapturedName | Should -BeExactly '*.msi'
    }
  }

  It 'streams oversized XOR-encoded archives directly and enforces peak disk budget for temp archives under -MsiOnly' {
    InModuleScope AdvancedInstaller {
      $XorSource = Join-Path $TestDrive 'ai-msionly-xor-stream.bin'
      $RawHeader = [byte[]](0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C, 0x00, 0x04, 0xAA, 0xBB, 0xCC, 0xDD, 0x11, 0x22, 0x33, 0x44)
      $Encoded = [byte[]]::new(256)
      for ($i = 0; $i -lt $RawHeader.Length; $i++) { $Encoded[$i] = $RawHeader[$i] -bxor 0xFF }
      [IO.File]::WriteAllBytes($XorSource, $Encoded)
      $StreamOut = Join-Path $TestDrive 'ai-msionly-xor-out'

      $script:DecodedFirstBytes = $null
      $script:ExpandedBudget = $null
      Mock Get-AdvancedInstallerArchiveInfo {
        param([IO.Stream]$Stream)
        $Buf = [byte[]]::new(6)
        $null = $Stream.Read($Buf, 0, 6)
        $script:DecodedFirstBytes = [BitConverter]::ToString($Buf)
        [pscustomobject]@{ IsEncrypted = $false; HasMsi = $true; EntryCount = 1; EncryptedEntryCount = 0 }
      }
      Mock Expand-AdvancedInstallerArchive {
        param([IO.Stream]$Stream, $DestinationPath, $Name, $CollisionAction, $MaximumExpandedBytes, [ref]$WrittenBytes)
        $script:ExpandedBudget = $MaximumExpandedBytes
        if ($null -ne $WrittenBytes) { $WrittenBytes.Value = 64L }
        return $DestinationPath
      }

      $XorInstaller = [pscustomobject]@{
        Path  = $XorSource
        Files = @(
          [pscustomobject]@{ Name = 'PKG\payload.7z'; Offset = 0L; Size = 256L; XorLength = 256; SelectorType = 3; SelectorGroup = 7; EncodingFlag = 2; CanExtract = $true }
        )
      }
      # Archive size (256) >= MaximumExpandedBytes (128), so -MsiOnly must take the zero-copy PrefixXorStream path.
      Expand-AdvancedInstaller -Installer $XorInstaller -DestinationPath $StreamOut -CollisionAction Overwrite -MaximumExpandedBytes 128 -MsiOnly | Out-Null
      $script:DecodedFirstBytes | Should -BeExactly '37-7A-BC-AF-27-1C'
      $script:ExpandedBudget | Should -Be 128

      # Temp-copy path (Entry.Size < MaximumExpandedBytes): remaining budget must reserve Entry.Size while temp .7z exists on disk.
      $TempSource = Join-Path $TestDrive 'ai-msionly-temp-budget.bin'
      [IO.File]::WriteAllBytes($TempSource, [byte[]]::new(60))
      $TempOut = Join-Path $TestDrive 'ai-msionly-temp-out'
      $script:TempNestedBudget = $null
      Mock Get-AdvancedInstallerArchiveInfo {
        [pscustomobject]@{ IsEncrypted = $false; HasMsi = $true; EntryCount = 1; EncryptedEntryCount = 0 }
      }
      Mock Expand-AdvancedInstallerArchive {
        param($Path, $DestinationPath, $Name, $CollisionAction, $MaximumExpandedBytes, [ref]$WrittenBytes)
        $script:TempNestedBudget = $MaximumExpandedBytes
        if ($null -ne $WrittenBytes) { $WrittenBytes.Value = 20L }
        return $DestinationPath
      }
      $TempInstaller = [pscustomobject]@{
        Path  = $TempSource
        Files = @(
          [pscustomobject]@{ Name = 'PKG\nested.7z'; Offset = 0L; Size = 60L; XorLength = 0; SelectorType = 3; SelectorGroup = 7; EncodingFlag = 0; CanExtract = $true }
        )
      }
      Expand-AdvancedInstaller -Installer $TempInstaller -DestinationPath $TempOut -CollisionAction Overwrite -MaximumExpandedBytes 100 -MsiOnly | Out-Null
      $script:TempNestedBudget | Should -Be 40
    }
  }
}
