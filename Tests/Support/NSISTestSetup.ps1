BeforeAll {
  . (Join-Path $PSScriptRoot 'InstallerParserTestPaths.ps1')
  foreach ($ModuleName in 'Runtime', 'Binary', 'FileSystem', 'Archive', 'PE', 'InstallerDiagnostics', 'InstallerEvidence') {
    Import-Module (Get-DumplingsParserToolkitModulePath $ModuleName) -Force -ErrorAction Stop
  }
  Import-Module (Join-Path $Script:DumplingsInstallerPlugins 'Installer.NSIS/Libraries/Installers/NSIS.psm1') -Force -ErrorAction Stop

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

  function Resolve-NSISBuilderFixturePath {
    param(
      [Parameter(Mandatory)][string]$Version,
      [Parameter(Mandatory)][string]$Scenario,
      [string]$Name
    )

    $Root = Resolve-DumplingsTestFixturePath -RelativePath "Builders\NSIS\$Version\$Scenario"
    if ($Name) { return Join-Path $Root $Name }
    return $Root
  }
}
