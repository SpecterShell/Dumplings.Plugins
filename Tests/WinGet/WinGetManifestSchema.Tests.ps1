#Requires -Version 7.4
# SPDX-License-Identifier: MIT

Describe 'WinGet authoring version configuration' {
  BeforeAll {
    . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
    $Owner = Join-Path $Script:DumplingsPluginRoot 'Plugins/WinGet.Manifest'
    $SchemaPath = Join-Path $Owner 'Libraries/WinGet/WinGetManifestSchema.psm1'
    $ConfigurationPath = Join-Path $Owner 'Assets/Data/Configuration.psd1'
    Import-Module -Name $SchemaPath -Force -ErrorAction Stop
  }

  BeforeEach {
    $PreviousPreference = Get-Variable -Name DumplingsPreference -Scope Global -ErrorAction Ignore
    $HadPreference = $null -ne $PreviousPreference
    $PreviousValue = $PreviousPreference.Value
    Remove-Variable -Name DumplingsPreference -Scope Global -ErrorAction Ignore
  }

  AfterEach {
    if ($HadPreference) { $Global:DumplingsPreference = $PreviousValue }
    else { Remove-Variable -Name DumplingsPreference -Scope Global -ErrorAction Ignore }
  }

  It 'uses the packaged owner default when no override is configured' {
    $Default = (Import-PowerShellDataFile -LiteralPath $ConfigurationPath).ManifestVersion
    $Default | Should -BeExactly '1.28.0'
    Get-WinGetAuthoringManifestVersion | Should -BeExactly $Default
    (Get-WinGetManifestSchema -ManifestType version -Raw)['$id'] | Should -BeExactly "https://aka.ms/winget-manifest.version.$Default.schema.json"
    (Get-Module WinGetManifestSchema).ExportedVariables.Count | Should -Be 0
  }

  It 'uses the current optional preference when a version is omitted' {
    $Global:DumplingsPreference = [ordered]@{ WinGetManifestVersion = '1.12.0' }
    Get-WinGetAuthoringManifestVersion | Should -BeExactly '1.12.0'
    Get-WinGetManifestSchemaPath -ManifestType version | Should -Match 'manifest\.version\.1\.12\.0\.json$'
    (Get-WinGetManifestSchema -ManifestType version -Raw)['$id'] | Should -BeExactly 'https://aka.ms/winget-manifest.version.1.12.0.schema.json'
    Get-WinGetManifestSchemaUrl -ManifestType version | Should -BeExactly 'https://aka.ms/winget-manifest.version.1.12.0.schema.json'
    $Global:DumplingsPreference.WinGetManifestVersion = '1.28.0'
    (Get-WinGetManifestSchema -ManifestType version -Raw)['$id'] | Should -BeExactly 'https://aka.ms/winget-manifest.version.1.28.0.schema.json'
  }

  It 'lets explicit settings and parsed versions bypass even an invalid ambient preference' {
    $Global:DumplingsPreference = @{ WinGetManifestVersion = '1.99.0' }
    Get-WinGetAuthoringManifestVersion -Version '1.12.0' | Should -BeExactly '1.12.0'
    (Get-WinGetManifestSchema -ManifestType version -ManifestVersion '1.13.2' -Raw)['$id'] |
      Should -BeExactly 'https://aka.ms/winget-manifest.version.1.12.0.schema.json'
    Get-WinGetManifestSchemaPath -ManifestType version -ManifestVersion '1.13.2' | Should -Match 'manifest\.version\.1\.12\.0\.json$'
    Get-WinGetManifestSchemaUrl -ManifestType version -ManifestVersion '1.13.2' | Should -BeExactly 'https://aka.ms/winget-manifest.version.1.13.2.schema.json'
    { Get-WinGetAuthoringManifestVersion } | Should -Throw '*must be one of*'
  }

  It 'rejects <Kind> rather than coercing, using a schema floor, or using another setting' -ForEach @(
    @{ Kind = 'a version between supported floors'; Value = '1.13.2' }
    @{ Kind = 'a version object rather than configuration text'; Value = [version]'1.12.0' }
    @{ Kind = 'an empty version'; Value = '' }
    @{ Kind = 'a null version'; Value = $null }
  ) {
    $Global:DumplingsPreference = @{ WinGetManifestVersion = '1.12.0' }
    { Get-WinGetAuthoringManifestVersion -ManifestVersion $Value } | Should -Throw '*must be one of*'
    $Global:DumplingsPreference.WinGetManifestVersion = $Value
    { Get-WinGetManifestSchemaPath -ManifestType version } | Should -Throw '*must be one of*'
  }

  It 'reads the configuration beside a relocated owner on every resolution' {
    $Relocated = Join-Path $TestDrive 'relocated owner'
    $Library = (New-Item -ItemType Directory -Path "$Relocated/Libraries/WinGet").FullName
    $Data = (New-Item -ItemType Directory -Path "$Relocated/Assets/Data").FullName
    $Configuration = Join-Path $Data 'Configuration.psd1'
    Copy-Item -LiteralPath $SchemaPath -Destination (Join-Path $Library 'RelocatedSchema.psm1')
    Copy-Item -LiteralPath $ConfigurationPath -Destination $Configuration
    $Module = Import-Module (Join-Path $Library 'RelocatedSchema.psm1') -Scope Local -PassThru -ErrorAction Stop
    try {
      $Resolve = $Module.ExportedCommands['Get-WinGetAuthoringManifestVersion']
      (& $Resolve) | Should -BeExactly '1.28.0'
      "@{ ManifestVersion = '1.12.0' }" | Set-Content -LiteralPath $Configuration
      (& $Resolve) | Should -BeExactly '1.12.0'
    } finally { Remove-Module -ModuleInfo $Module }
  }
}
