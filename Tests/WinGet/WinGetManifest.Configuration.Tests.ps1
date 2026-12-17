#Requires -Version 7.6
# SPDX-License-Identifier: MIT
. (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
  $Root = $Script:DumplingsPluginRoot
  . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin WinGet.Authoring, WinGet.Update
  $SavedPreference = Get-Variable DumplingsPreference -Scope Global -ErrorAction SilentlyContinue
  $HadPreference = $null -ne $SavedPreference
  $PreviousPreference = $HadPreference ? $SavedPreference.Value : $null
  $ConfiguredDefault = (Import-PowerShellDataFile "$Root/Plugins/WinGet.Manifest/Assets/Data/Configuration.psd1").ManifestVersion

  function New-ConfiguredTestManifest {
    param([string]$ManifestVersion)
    $Arguments = @{}
    if ($ManifestVersion) { $Arguments.ManifestVersion = $ManifestVersion }
    New-WinGetManifest @Arguments -PackageIdentifier 'Test.Configuration' -PackageVersion '1.0' -DefaultLocalization ([ordered]@{
        PackageLocale = 'en-US'; Publisher = 'Fixture'; PackageName = 'Configuration fixture'; License = 'MIT'; ShortDescription = 'Static authoring configuration test.'
      }) -Installer @([ordered]@{
        Architecture = 'x64'; InstallerType = 'portable'; InstallerUrl = 'https://example.test/old.exe'; InstallerSha256 = 'A' * 64; Commands = @('fixture')
      })
  }
}

AfterAll {
  if ($HadPreference) { Set-Variable DumplingsPreference -Scope Global -Value $PreviousPreference }
  else { Remove-Variable DumplingsPreference -Scope Global -ErrorAction SilentlyContinue }
}

Describe 'Configured manifest authoring revision' -Tag Unit {
  BeforeEach { $Global:DumplingsPreference = [ordered]@{} }

  It 'uses the owner configuration without deriving policy from a schema document' {
    $Model = New-ConfiguredTestManifest
    $Model.ManifestVersion | Should -BeExactly $ConfiguredDefault
    InModuleScope WinGetManifestUpdate -Parameters @{ Expected = $ConfiguredDefault } {
      param($Expected)
      $Context = New-WinGetManifestUpdateContext
      try { $Context.ManifestVersion | Should -BeExactly $Expected }
      finally { Close-WinGetManifestUpdateContext $Context }
    }
  }

  It 'observes configuration changes after modules are already imported' {
    foreach ($Version in '1.12.0', '1.28.0') {
      $Global:DumplingsPreference.WinGetManifestVersion = $Version
      (New-ConfiguredTestManifest).ManifestVersion | Should -BeExactly $Version
      InModuleScope WinGetManifestUpdate -Parameters @{ Expected = $Version } {
        param($Expected)
        $Context = New-WinGetManifestUpdateContext
        try {
          $Context.ManifestVersion | Should -BeExactly $Expected
          $Context.InstallerSchema.definitions.Installer.properties.Contains('DesiredStateConfiguration') | Should -Be ($Expected -eq '1.28.0')
        } finally { Close-WinGetManifestUpdateContext $Context }
      }
    }
  }

  It 'keeps an explicit authoring revision isolated from repository preferences' {
    $Global:DumplingsPreference.WinGetManifestVersion = '1.12.0'
    (New-ConfiguredTestManifest -ManifestVersion '1.28.0').ManifestVersion | Should -BeExactly '1.28.0'
    $Global:DumplingsPreference.WinGetManifestVersion | Should -BeExactly '1.12.0'
  }

  It 'updates every document and header with the same selected revision (<Version>)' -ForEach @(@{ Version = '1.12.0' }, @{ Version = '1.28.0' }) {
    $Model = New-ConfiguredTestManifest -ManifestVersion '1.12.0'
    $Global:DumplingsPreference.WinGetManifestVersion = $Version
    $Updated = Update-WinGetManifest -Manifest $Model -PackageVersion '2.0' -InstallerEntries @(@{
        InstallerUrl = 'https://example.test/new.exe'; InstallerSha256 = 'B' * 64; ReleaseDate = '2026-12-05'
      }) -InstallerAcquisitionPolicy CachedOnly -SkipInstallerAnalysis -Logger {}
    $Updated.ManifestVersion | Should -BeExactly $Version
    $Documents = ConvertTo-WinGetManifestDocumentSet -Manifest $Updated
    foreach ($Document in $Documents.Version, $Documents.Installer, $Documents.DefaultLocale) { $Document.ManifestVersion | Should -BeExactly $Version }
    $Yaml = ConvertTo-WinGetManifestYaml -Manifest $Updated
    foreach ($Content in (@($Yaml.Version, $Yaml.Installer) + @($Yaml.Locale.Values))) {
      $Content | Should -Match ([regex]::Escape(".$Version.schema.json"))
      $Content | Should -Match ('(?m)^ManifestVersion: ' + [regex]::Escape($Version) + '\r?$')
    }
    $Model.ManifestVersion | Should -BeExactly '1.12.0'
  }

  It 'does not drift when preferences change during an update' {
    $Model = New-ConfiguredTestManifest
    $Global:DumplingsPreference.WinGetManifestVersion = '1.12.0'
    $Updated = Update-WinGetManifest -Manifest $Model -PackageVersion '2.0' -InstallerEntries @(@{
        InstallerUrl = 'https://example.test/new.exe'; InstallerSha256 = 'B' * 64; ReleaseDate = '2026-12-05'
      }) -InstallerAcquisitionPolicy CachedOnly -SkipInstallerAnalysis -Logger { $Global:DumplingsPreference.WinGetManifestVersion = '1.28.0' }
    $Updated.ManifestVersion | Should -BeExactly '1.12.0'
    $Global:DumplingsPreference.WinGetManifestVersion | Should -BeExactly '1.28.0'
  }

  It 'preserves an explicitly declared revision when formatting or validating old documents' {
    $Global:DumplingsPreference.WinGetManifestVersion = '1.28.0'
    $Model = New-ConfiguredTestManifest -ManifestVersion '1.12.0'
    (Get-WinGetManifestValidationResult -Manifest $Model).ManifestVersion | Should -BeExactly '1.12.0'
    $Document = (ConvertTo-WinGetManifestDocumentSet -Manifest $Model).Installer
    (Format-WinGetManifest -Manifest $Document).ManifestVersion | Should -BeExactly '1.12.0'
  }

  It 'analyzes an added installer against the existing model revision' {
    $Global:DumplingsPreference.WinGetManifestVersion = '1.28.0'
    $Model = New-ConfiguredTestManifest -ManifestVersion '1.12.0'
    $SuggestedEntry = Copy-Object -Value $Model.Installers[0]
    $SuggestedEntry.Architecture = 'x86'
    $SuggestedEntry.InstallerUrl = 'https://example.test/added.exe'
    Mock Get-WinGetInstallerManifestSuggestion -ModuleName WinGetManifestAuthoring {
      [pscustomobject]@{ HasBlockingDiagnostics = $false; Diagnostics = @(); Installers = @($SuggestedEntry) }
    }
    $Updated = Add-WinGetManifestInstaller -Manifest $Model -InstallerUrl 'https://example.test/added.exe'
    $Updated.ManifestVersion | Should -BeExactly '1.12.0'
    Should -Invoke Get-WinGetInstallerManifestSuggestion -ModuleName WinGetManifestAuthoring -Times 1 -Exactly -ParameterFilter { $ManifestVersion -ceq '1.12.0' }
  }
}
