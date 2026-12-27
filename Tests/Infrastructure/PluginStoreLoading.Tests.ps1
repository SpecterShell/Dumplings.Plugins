. (Join-Path $PSScriptRoot '..\Support\TestBootstrap.ps1')

# SPDX-License-Identifier: Apache-2.0

Describe 'Explicit plugin store loading' -Tag Unit {
  BeforeAll {
    $Script:DumplingsTestRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
    $Script:DumplingsModuleRoot = [IO.Path]::GetFullPath((Join-Path $Script:DumplingsTestRoot '..'))
    $Script:DumplingsModulesRoot = [IO.Path]::GetFullPath((Join-Path $Script:DumplingsModuleRoot '..'))
    $Script:DumplingsRepositoryRoot = [IO.Path]::GetFullPath((Join-Path $Script:DumplingsModulesRoot '..'))
    . (Join-Path $Script:DumplingsTestRoot 'Support\TestFixture.ps1')
    $Selection = Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1'
    $SelectedPlugins = @(
      'WinGet.Authoring', 'WinGet.Inventory', 'WinGet.Update', 'Messaging.Matrix'
      'Data.ProtocolBuffers', 'Content.Html', 'Content.Format', 'Network.GitHub'
      'Installer.NSIS', 'Installer.Inno', 'Installer.MSIX', 'Installer.Burn'
      'Installer.DotNetInstaller', 'Installer.IExpress', 'Installer.SevenZipSfx'
      'Installer.WinRarSfx', 'Installer.PE'
    )
    . $Selection -Plugin $SelectedPlugins
  }

  AfterAll {
    if (Get-Command -Name Reset-DumplingsTestPluginSelection -ErrorAction Ignore) {
      Reset-DumplingsTestPluginSelection
    }
  }

  It 'provides a catalog marker without a root module or automatic entry point' {
    $Catalog = Import-PowerShellDataFile -LiteralPath (Join-Path $Script:DumplingsModuleRoot 'PluginStore.psd1')
    $Catalog.Id | Should -BeExactly 'Dumplings.Plugins'
    $Catalog.ContractVersion | Should -Be 1
    $Catalog.ContainsKey('RootModule') | Should -BeFalse
    Test-Path -LiteralPath (Join-Path $Script:DumplingsModuleRoot 'Index.ps1') | Should -BeFalse
    Get-Module PackageModule | Should -BeNullOrEmpty
  }

  It 'loads established commands through their focused implementation modules' {
    (Get-Command Get-WinGetInstallerAnalysis).ModuleName | Should -Be 'WinGetAnalysis'
    (Get-Command ConvertFrom-Ini).ModuleName | Should -Be 'Object'
    (Get-Command ConvertFrom-ProtoBuf).ModuleName | Should -Be 'ProtocolBuffers'
    (Get-Command Get-NSISInfo).ModuleName | Should -Be 'NSIS'
    (Get-Command Read-SignatureSha256FromMSIX).ModuleName | Should -Be 'MSIX'
    $DumplingsDefaultUserAgent | Should -Not -BeNullOrEmpty
  }

  It 'resolves help for plugin commands visible after selection' {
    $PluginsPrefix = (Join-Path $Script:DumplingsModuleRoot 'Plugins') + [IO.Path]::DirectorySeparatorChar
    $CommandNames = Get-Command -ListImported -CommandType Function | Where-Object {
      $_.Module.Path -and $_.Module.Path.StartsWith($PluginsPrefix, [StringComparison]::OrdinalIgnoreCase) -and $_.Module.Path.EndsWith('.psm1', [StringComparison]::OrdinalIgnoreCase)
    } | Select-Object -ExpandProperty Name -Unique
    $CommandNames | Should -Contain 'Get-WinGetInstallerAnalysis'
    $Failures = foreach ($Name in $CommandNames) {
      try {
        $Help = Get-Help -Name $Name -ErrorAction Stop
        if ($null -eq $Help) { "${Name}: no help object was returned" }
      } catch {
        "${Name}: $($_.Exception.Message)"
      }
    }

    @($Failures) | Should -BeNullOrEmpty
  }

  It 'preserves nested help forwarding through the GitHub API proxy' {
    $Help = Get-Help -Name Invoke-GitHubApi -Full -ErrorAction Stop

    $Help.Name | Should -Be 'Invoke-RestMethod'
    @($Help.Parameters.Parameter.Name) | Should -Contain 'Uri'
  }

  It 'supports repeated imports without duplicate managed-type failures' {
    { . $Selection -Plugin $SelectedPlugins } | Should -Not -Throw
    { . $Selection -Plugin $SelectedPlugins } | Should -Not -Throw
  }

  It 'reuses implementation instances when the same plugins are selected again' {
    $Before = Get-Module Data.Conversion
    . $Selection -Plugin $SelectedPlugins
    [object]::ReferenceEquals($Before, (Get-Module Data.Conversion)) | Should -BeTrue
    (Get-Command 'Data.Conversion\Copy-Object').ModuleName | Should -Be 'Data.Conversion'
    { Get-Help Copy-Object -Full -ErrorAction Stop } | Should -Not -Throw
  }

  It 'supports wildcard command discovery and function-name completion' {
    { Get-Command -Name 'Get-WinGetMan*' -ErrorAction Stop } | Should -Not -Throw
    $Completion = [System.Management.Automation.CommandCompletion]::CompleteInput('Get-WinGetMan', 13, $null)

    @($Completion.CompletionMatches.CompletionText | Where-Object { $_ -eq 'Get-WinGetManifestValidationResult' -or $_ -like '*\Get-WinGetManifestValidationResult' }) | Should -Not -BeNullOrEmpty
  }

  It 'preserves dynamic and static argument completers from implementation modules' {
    $EncodingCompletion = [System.Management.Automation.CommandCompletion]::CompleteInput('ConvertFrom-Base64 -Encoding u', 30, $null)
    $LineEndingInput = 'Convert-LineEndings -LineEnding '
    $LineEndingCompletion = [System.Management.Automation.CommandCompletion]::CompleteInput($LineEndingInput, $LineEndingInput.Length, $null)

    $EncodingCompletion.CompletionMatches.CompletionText | Should -Contain 'utf-8'
    $LineEndingCompletion.CompletionMatches.CompletionText | Should -Contain "`n"
    $LineEndingCompletion.CompletionMatches.CompletionText | Should -Contain "`r`n"
  }

  It 'exposes each function through only its implementation module' {
    @(Get-Command Get-InnoInfo -All) | Should -HaveCount 1
    (Get-Command Get-InnoInfo).ModuleName | Should -Be 'Inno'
    (Get-Command 'Inno\Get-InnoInfo').ModuleName | Should -Be 'Inno'
    (Get-Module Matrix).ExportedCommands.Keys | Should -Not -Contain 'Test-RetryDelayBudget'
    (Get-Command Test-RetryDelayBudget).ModuleName | Should -Be 'Web'
  }

  It 'keeps the authoring default private across repeated selection and explicit schema reload' {
    $SchemaModule = (Get-Module WinGetManifestSchema).Path
    foreach ($Reload in $false, $true) {
      if ($Reload) { Import-Module -Name $SchemaModule -Force -Global -ErrorAction Stop }
      . $Selection -Plugin WinGet.Manifest
      $Schema = Get-WinGetManifestSchema -ManifestType version
      $Schema['$id'] | Should -BeExactly 'https://aka.ms/winget-manifest.version.1.28.0.schema.json'
      (Get-Module WinGetManifestSchema).ExportedVariables.Count | Should -Be 0
      Get-Variable -Scope Global -Name ManifestVersion, ManifestSchemaUrl, ManifestSchemaDirectUrl -ErrorAction SilentlyContinue |
        Should -BeNullOrEmpty
    }
  }

  It 'retains internal state for the globally loaded installer cache' {
    $UpdateModule = Get-Module WinGetManifestUpdate
    $InternalCache = & $UpdateModule { $Script:WinGetSharedInstallerFiles }

    $InternalCache | Should -BeOfType ([System.Collections.IDictionary])
    [object]::ReferenceEquals($InternalCache, $WinGetInstallerFiles) | Should -BeTrue
  }

  It 'loads executable wrapper families as separate modules' {
    Get-Module Bootstrapper | Should -Not -BeNullOrEmpty
    Get-Module DotNetInstaller | Should -Not -BeNullOrEmpty
    Get-Module IExpress | Should -Not -BeNullOrEmpty
    Get-Module SevenZipSfx | Should -Not -BeNullOrEmpty
    Get-Module WinRarSfx | Should -Not -BeNullOrEmpty
    Get-Module WrapperInstallers | Should -BeNullOrEmpty
  }

  It 'loads focused data and provider-neutral infrastructure modules' {
    foreach ($Name in @('Text', 'Format', 'HTML', 'Data.Conversion', 'Object')) { Get-Module $Name | Should -Not -BeNullOrEmpty }
    foreach ($Name in @('ARP', 'InstallerAnalyzer')) { (Get-Module $Name).Path | Should -Match '[\\/]Libraries[\\/]Infrastructure[\\/]' }
    (Get-Module PEArchitecture).Path | Should -Be (Join-Path $Script:DumplingsModuleRoot 'Plugins/Installer.Toolkit/Libraries/Infrastructure/PEArchitecture.psm1')
    (Get-Module PEDependency).Path | Should -Be (Join-Path $Script:DumplingsModuleRoot 'Plugins/Installer.PE/Libraries/Infrastructure/PEDependency.psm1')

    (Get-Module Text).ExportedFunctions.Keys | Should -Not -Contain 'Format-Text'
    (Get-Module Text).ExportedFunctions.Keys | Should -Not -Contain 'Get-TextContent'
    (Get-Module Text).ExportedFunctions.Keys | Should -Contain 'ConvertTo-UnescapedUri'
    (Get-Module Text).ExportedFunctions.Keys | Should -Contain 'ConvertTo-Https'
    (Get-Module Format).ExportedFunctions.Keys | Should -Contain 'Format-Text'
    (Get-Module HTML).ExportedFunctions.Keys | Should -Contain 'Get-TextContent'
    (Get-Module Object).ExportedFunctions.Keys | Should -Contain 'ConvertFrom-Ini'
    (Get-Module Web).ExportedFunctions.Keys | Should -Not -Contain 'ConvertTo-UnescapedUri'
    (Get-Module Web).ExportedFunctions.Keys | Should -Not -Contain 'ConvertTo-Https'
  }

  It 'preserves the relocated text conversion behavior' {
    'https%3A%2F%2Fexample.test%2Fa%20b' | ConvertTo-UnescapedUri | Should -Be 'https://example.test/a b'
    'http://example.test/path' | ConvertTo-Https | Should -Be 'https://example.test/path'
    'HTTP://example.test/path' | ConvertTo-Https | Should -Be 'HTTP://example.test/path'
  }
}

Describe 'Provider-neutral installer analysis projection' -Tag Unit {
  BeforeAll {
    $Script:DumplingsTestRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
    $Script:DumplingsModuleRoot = [IO.Path]::GetFullPath((Join-Path $Script:DumplingsTestRoot '..'))
    $Script:DumplingsModulesRoot = [IO.Path]::GetFullPath((Join-Path $Script:DumplingsModuleRoot '..'))
    $Script:DumplingsRepositoryRoot = [IO.Path]::GetFullPath((Join-Path $Script:DumplingsModulesRoot '..'))
    . (Join-Path $Script:DumplingsTestRoot 'Support\TestFixture.ps1')
    . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin WinGet.Analysis
  }

  AfterAll {
    if (Get-Command -Name Reset-DumplingsTestPluginSelection -ErrorAction Ignore) {
      Reset-DumplingsTestPluginSelection
    }
  }

  It 'keeps generic evidence free of WinGet family defaults' {
    $Path = Join-Path $TestDrive 'paquet-marker.exe'
    [IO.File]::WriteAllText($Path, 'MZ Paquet Builder Setup G.D.G. Software installpackbuilder.com')

    $Generic = Get-InstallerAnalysis -Path $Path
    $WinGet = Get-WinGetInstallerAnalysis -Path $Path
    $GenericRoute = $Generic.RoutingHints | Where-Object Family -EQ 'Paquet Builder' | Select-Object -First 1
    $WinGetRoute = $WinGet.RoutingHints | Where-Object Family -EQ 'Paquet Builder' | Select-Object -First 1

    $GenericRoute.Family | Should -Be 'Paquet Builder'
    $Generic.PSObject.Properties.Name | Should -Not -Contain 'SuggestedManifestFields'
    $Generic.PSObject.Properties.Name | Should -Not -Contain 'SuggestedManifestVariants'
    $GenericRoute.PSObject.Properties.Name | Should -Not -Contain 'SuggestedManifestFields'
    $WinGet.SuggestedManifestFields.InstallerType | Should -Be 'exe'
    $WinGetRoute.SuggestedManifestFields.PSObject.Properties.Name | Should -Not -Contain 'InstallerSwitches'
  }
}
