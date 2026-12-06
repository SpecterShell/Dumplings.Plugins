BeforeAll {
  . (Join-Path $PSScriptRoot 'InstallerParserTestPaths.ps1')
  foreach ($ModuleName in 'Runtime', 'Binary', 'FileSystem', 'Archive', 'PE', 'InstallerDiagnostics', 'InstallerEvidence') {
    Import-Module (Get-DumplingsParserToolkitModulePath $ModuleName) -Force -ErrorAction Stop
  }
  Import-Module (Join-Path $Script:DumplingsInstallerPlugins 'Installer.Inno/Libraries/Installers/Inno.psm1') -Force -ErrorAction Stop
  $InnoModule = Get-DumplingsInProcessTestModule Inno
  & $InnoModule {
    function script:Get-TestInnoCatalogLayout {
      param([int]$VersionNumber, [bool]$UnicodeVariant)
      & (Get-Module -Name InnoFormat -All | Select-Object -First 1) {
        param($VersionNumber, $UnicodeVariant)
        $InternalVersion = $VersionNumber -eq 7000 ? 700003 : $VersionNumber
        $Mode = $UnicodeVariant ? 'Unicode' : 'Ansi'
        $Format = $Script:InnoFormatCatalog.Formats | Where-Object {
          $_.InternalStructureVersion -eq $InternalVersion -and $_.CharacterMode -eq $Mode -and $_.EditionId -eq 'official'
        } | Select-Object -First 1
        if (-not $Format) { throw "No test catalog format exists for $VersionNumber/$Mode" }
        Resolve-InnoCatalogFormat -Format $Format
      } $VersionNumber $UnicodeVariant
    }
  }

  $Script:FixtureDirectory = $TestDrive
  function Get-InstallerFixture {
    param(
      [Parameter(Mandatory)]
      [string]$Name,

      [Parameter(Mandatory)]
      [string]$Url,

      [string]$Sha256,

      [switch]$UseSourceForgeMetaRefresh
    )

    $Arguments = @{
      RelativePath              = Resolve-DumplingsTestFixtureCatalogPath -Name $Name
      Uri                       = $Url
      UseSourceForgeMetaRefresh = $UseSourceForgeMetaRefresh
    }
    if ($Sha256) { $Arguments.Sha256 = $Sha256 }
    Get-DumplingsTestFixture @Arguments
  }

  function Resolve-InnoBuilderFixturePath {
    param(
      [Parameter(Mandatory)][string]$Name,
      [ValidateSet('OfficialInstaller', 'CatalogFixture', 'DecompilerInstaller')][string]$Scenario = 'OfficialInstaller'
    )

    $Version = if ($Name -eq 'isdsetup.1.5.exe') { '5.5.7' } elseif ($Name -match '(?<Version>\d+\.\d+(?:\.\d+)?(?:-beta)?)') { $Matches.Version } else { throw "Cannot derive the Inno builder version from '$Name'." }
    Resolve-DumplingsTestFixturePath -RelativePath "Builders\Inno\$Version\$Scenario\$Name"
  }
}
