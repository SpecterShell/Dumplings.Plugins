#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

Describe 'Installer preset runtime inputs and ownership' -Tag Offline {
  BeforeAll {
    . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
    Import-Module (Resolve-DumplingsTestModulePath 'Plugins/Installer.Toolkit/Libraries/Infrastructure/InstallerFamilyRegistry.psm1') -ErrorAction Stop
    $CoreLibraries = if ($env:DUMPLINGS_TEST_CORE_LIBRARIES) { $env:DUMPLINGS_TEST_CORE_LIBRARIES } else { Join-Path $Script:DumplingsRepositoryRoot 'Core/Libraries' }
    $CoreAvailable = (Test-Path -LiteralPath "$CoreLibraries/PluginPreset.psm1" -PathType Leaf) -and
    (Test-Path -LiteralPath "$CoreLibraries/PluginRuntime.psm1" -PathType Leaf)
    if ($CoreAvailable) { Import-Module "$CoreLibraries/PluginPreset.psm1", "$CoreLibraries/PluginRuntime.psm1" -ErrorAction Stop }

    function New-InstallerPresetTestCatalog ($FamilyManifest) {
      Get-InstallerParserPluginCatalog -Path $FamilyManifest
      @{
        Id = 'fixture-runtime'; Provides = @('fixture.marker')
        Apply = { param($context, $settings) $context.Provide('fixture.marker', $settings.Marker) }
      }
    }

    function Set-InstallerPresetTestOwner ($Owner, $RuntimeEntry) {
      Set-Content -LiteralPath (Join-Path $Owner 'README.md') 'Offline installer preset fixture'
      Set-Content -LiteralPath (Join-Path $Owner 'LICENSE') 'Apache-2.0'
      Set-Content -LiteralPath (Join-Path $Owner 'Plugin.psd1') @"
@{
  Id = '$(Split-Path $Owner -Leaf)'
  Version = '1.0.0'
  Description = 'Offline installer preset fixture'
  License = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Dependencies = @()
  Modules = @()
  $RuntimeEntry
}
"@
    }
  }

  BeforeEach {
    $Root = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName
    $ToolkitStore = Join-Path $Root 'toolkit-store'
    $FamilyStore = Join-Path $Root 'second-store'
    $Unselected = Join-Path $ToolkitStore 'Installer.Inno'
    $Selected = Join-Path $FamilyStore 'Installer.NSIS'
    $null = New-Item -ItemType Directory -Force -Path $Unselected, $Selected
    Set-Content -LiteralPath (Join-Path $Unselected 'Installer.Inno.psd1') -Value '@{ PrivateData = @{ Invalid = $true } }'
    $Manifest = Join-Path $Selected 'PresetNSISFixture.psd1'
    Set-Content -LiteralPath $Manifest -Value @'
@{
  RootModule = 'PresetNSISFixture.psm1'
  ModuleVersion = '1.0.0'
  FunctionsToExport = @('New-PresetNSISFixture')
  PrivateData = @{ DumplingsInstallerPlugin = @{ ContractVersion = 1; Id = 'nsis'; Factory = 'New-PresetNSISFixture'; Requires = @() } }
}
'@
    Set-Content -LiteralPath (Join-Path $Selected 'PresetNSISFixture.psm1') -Value @'
function New-PresetNSISFixture {
  param($Configuration, $Services)
  @{ Id = 'nsis'; Aliases = @(); Probe = {}; Operations = @{} }
}
Export-ModuleMember -Function New-PresetNSISFixture
'@
  }

  AfterEach {
    Disable-InstallerParserPreset
    foreach ($Module in (Get-Module -Name PresetNSISFixture -All |
          Where-Object { $_.Path.StartsWith($Root + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase) })) {
      Remove-Module -ModuleInfo $Module -ErrorAction Stop
    }
  }

  It 'builds definitions from only the supplied second-store manifest paths without loading parser code' {
    $Definitions = @(Get-InstallerParserPluginCatalog -Path $Manifest)
    $Definitions | Should -HaveCount 1
    $Definitions[0].Id | Should -BeExactly 'nsis'
    $Definitions[0].Provides | Should -BeExactly 'installer.family'
    Get-Module -Name PresetNSISFixture -All | Should -BeNullOrEmpty
    @(Get-InstallerParserPluginCatalog -Path @()) | Should -HaveCount 0
  }

  It 'requires an explicit catalog for both preset forms and accepts no checkout root' {
    $Enable = Get-Command Enable-InstallerParserPreset -Module InstallerFamilyRegistry
    foreach ($ParameterSet in $Enable.ParameterSets) {
      ($ParameterSet.Parameters | Where-Object Name -CEQ 'Catalog').IsMandatory | Should -BeTrue
    }
    $Enable.Parameters.ContainsKey('PluginRoot') | Should -BeFalse
    (Get-Command Get-InstallerParserPluginCatalog -Module InstallerFamilyRegistry).Parameters.ContainsKey('PluginRoot') | Should -BeFalse
  }

  It 'uses one owned runtime for a second-store family and a generic document-selected plugin' {
    if (!$CoreAvailable) { Set-ItResult -Skipped -Because 'Core runtime libraries are not installed with this standalone test checkout.'; return }
    $Catalog = @(New-InstallerPresetTestCatalog $Manifest)
    $Document = @(
      @{ id = 'selected'; name = 'nsis' }
      @{ id = 'generic'; name = 'fixture-runtime'; config = @{ Marker = 'inline' } }
    )
    $Runtime = Enable-InstallerParserPreset -Document $Document -Catalog $Catalog -PassThru
    $Runtime.Registry.Resolve('fixture.marker', 'generic') | Should -BeExactly 'inline'
    $Family = $Runtime.Registry.Resolve('installer.family', 'selected')
    [object]::ReferenceEquals((Get-EnabledInstallerFamilyRegistry).ByName['nsis'], $Family) | Should -BeTrue
    $Family.Id | Should -BeExactly 'nsis'
    Disable-InstallerParserPreset
    (Get-EnabledInstallerFamilyRegistry).Plugins | Should -BeNullOrEmpty
    { $Runtime.Registry.Resolve('fixture.marker', 'generic') } | Should -Throw
  }

  It 'loads the selected second-store runtime through the Core planner and contributes via installer.pipeline' {
    if (!$CoreAvailable -or !(Test-Path -LiteralPath "$CoreLibraries/PluginStore.psm1" -PathType Leaf)) {
      Set-ItResult -Skipped -Because 'The Core plugin-store planner is not installed with this test checkout.'
      return
    }
    Import-Module powershell-yaml, "$CoreLibraries/PluginStore.psm1" -ErrorAction Stop
    $ToolkitOwner = (New-Item -ItemType Directory -Path (Join-Path $ToolkitStore 'Installer.Toolkit')).FullName
    Set-InstallerPresetTestOwner $ToolkitOwner "Runtime = 'Runtime.ps1'"
    Copy-Item -LiteralPath (Resolve-DumplingsTestModulePath 'Plugins/Installer.Toolkit/Runtime.ps1') -Destination $ToolkitOwner
    Set-InstallerPresetTestOwner $Unselected "Runtime = 'Runtime.ps1'"
    Set-InstallerPresetTestOwner $Selected "Runtime = 'Runtime.ps1'"
    Set-Content -LiteralPath (Join-Path $Unselected 'Runtime.ps1') -Value "throw 'Unselected runtime ran.'"
    Set-Content -LiteralPath (Join-Path $Selected 'Runtime.ps1') -Value @'
New-InstallerPipelinePluginDefinition -ManifestPath (Join-Path $PSScriptRoot 'PresetNSISFixture.psd1')
'@
    $Preset = Join-Path $Root 'Preset.yaml'
    Set-Content -LiteralPath $Preset -Value @'
- { id: toolkit, name: 'core:plugin-store', config: { path: toolkit-store } }
- { id: family, name: 'core:plugin-store', config: { path: second-store } }
- { name: Installer.Toolkit }
- { id: selected, name: Installer.NSIS }
'@
    $Plan = PluginStore\Get-DumplingsPluginLoadPlan -Path $Preset
    $Loaded = . "$CoreLibraries/Import-DumplingsPluginLoadPlan.ps1" -Plan $Plan -PassThru
    try {
      $Loaded.Runtime.Registry.Resolve('installer.family', 'selected').Id | Should -BeExactly 'nsis'
      (Get-EnabledInstallerFamilyRegistry).Plugins.Id | Should -BeExactly 'nsis'
    } finally {
      if ($Loaded.Runtime) { $Loaded.Runtime.Dispose() }
    }
    (Get-EnabledInstallerFamilyRegistry).Plugins | Should -BeNullOrEmpty
  }

  It 'keeps a generic-only runtime available with an empty family registry' {
    if (!$CoreAvailable) { Set-ItResult -Skipped -Because 'Core runtime libraries are not installed with this standalone test checkout.'; return }
    $Catalog = @(New-InstallerPresetTestCatalog $Manifest)
    $Document = @(@{ id = 'generic'; name = 'fixture-runtime'; config = @{ Marker = 'generic-only' } })
    $Runtime = Enable-InstallerParserPreset -Document $Document -Catalog $Catalog -PassThru
    (Get-EnabledInstallerFamilyRegistry).Plugins | Should -BeNullOrEmpty
    $Runtime.Registry.Resolve('fixture.marker', 'generic') | Should -BeExactly 'generic-only'
    Enable-InstallerParserPreset -Document @() -Catalog @() -PassThru | Should -BeNullOrEmpty
    { $Runtime.Registry.Resolve('fixture.marker', 'generic') } | Should -Throw
  }

  It 'preserves a live runtime when replacement family validation fails' {
    if (!$CoreAvailable) { Set-ItResult -Skipped -Because 'Core runtime libraries are not installed with this standalone test checkout.'; return }
    $Catalog = @(New-InstallerPresetTestCatalog $Manifest)
    $Current = Enable-InstallerParserPreset -Document @(@{ id = 'selected'; name = 'nsis' }) -Catalog $Catalog -PassThru
    $Bad = @{
      Id = 'bad'; Provides = @('installer.family')
      Apply = { param($context) $context.Provide('installer.family', @{ Id = 'bad'; Probe = 'not executable'; Operations = @{} }) }
    }
    { Enable-InstallerParserPreset -Document @(@{ id = 'bad'; name = 'bad' }) -Catalog @($Bad) } |
      Should -Throw '*Probe scriptblock*'
    (Get-EnabledInstallerFamilyRegistry).Plugins.Id | Should -BeExactly 'nsis'
    $Current.Registry.Resolve('installer.family', 'selected').Id | Should -BeExactly 'nsis'
  }

  It 'keeps the standalone file call silent by default and accepts its existing PatchPath overlay' {
    if (!$CoreAvailable) { Set-ItResult -Skipped -Because 'Core runtime libraries are not installed with this standalone test checkout.'; return }
    Import-Module powershell-yaml -ErrorAction Stop
    $Catalog = @(New-InstallerPresetTestCatalog $Manifest)
    $Path = Join-Path $Root 'preset.yaml'
    $Patch = Join-Path $Root 'disable.yaml'
    Set-Content -LiteralPath $Path -Value "- { id: selected, name: nsis }"
    Set-Content -LiteralPath $Patch -Value "- { id: selected, disabled: true }"
    Enable-InstallerParserPreset -Path $Path -Catalog $Catalog | Should -BeNullOrEmpty
    (Get-EnabledInstallerFamilyRegistry).Plugins.Id | Should -BeExactly 'nsis'
    Enable-InstallerParserPreset -Path $Path -Catalog $Catalog -PatchPath $Patch | Should -BeNullOrEmpty
    (Get-EnabledInstallerFamilyRegistry).Plugins | Should -BeNullOrEmpty
    { Enable-InstallerParserPreset -Document @() -Catalog $Catalog -PatchPath $Patch } | Should -Throw
  }
}
