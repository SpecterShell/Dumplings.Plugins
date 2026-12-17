#Requires -Version 7.6
# SPDX-License-Identifier: Apache-2.0

Describe 'Plugin store PowerShell tab completion' {
  BeforeAll {
    $Script:PluginsRoot = (Resolve-Path (Join-Path $PSScriptRoot '../../Plugins')).Path
    $Script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '../../../..')).Path

    function Script:Get-Completions {
      param([Parameter(Mandatory)][string]$CommandLine)
      $Result = TabExpansion2 -inputScript $CommandLine -cursorColumn $CommandLine.Length
      @($Result.CompletionMatches)
    }

    Import-Module (Join-Path $Script:PluginsRoot 'Installer.Toolkit/Libraries/Infrastructure/Runtime.psm1') -Force -ErrorAction Stop
    Import-Module (Join-Path $Script:PluginsRoot 'Installer.Toolkit/Libraries/Infrastructure/InstallerFamilyRegistry.psm1') -Force -ErrorAction Stop
    Import-Module (Join-Path $Script:PluginsRoot 'Installer.Toolkit/Libraries/Infrastructure/PE.psm1') -Force -ErrorAction Stop
    Import-Module (Join-Path $Script:PluginsRoot 'Installer.Toolkit/Libraries/Infrastructure/Cabinet.psm1') -Force -ErrorAction Stop
    Import-Module (Join-Path $Script:PluginsRoot 'Installer.Toolkit/Libraries/Infrastructure/Archive.psm1') -Force -ErrorAction Stop
    Import-Module (Join-Path $Script:PluginsRoot 'Installer.MSI/Libraries/Installers/MSIPartial.psm1') -Force -ErrorAction Stop
    Import-Module (Join-Path $Script:PluginsRoot 'WinGet.Analysis/Libraries/WinGet/WinGetAnalysis.psm1') -Force -ErrorAction Stop
    Import-Module (Join-Path $Script:PluginsRoot 'WinGet.Manifest/Libraries/WinGet/WinGetManifestSchema.psm1') -Force -ErrorAction Stop
    Import-Module (Join-Path $Script:PluginsRoot 'WinGet.Manifest/Libraries/WinGet/WinGetManifestValidation.psm1') -Force -ErrorAction Stop
    Import-Module (Join-Path $Script:PluginsRoot 'WinGet.Authoring/Libraries/WinGet/WinGetManifestAuthoring.psm1') -Force -ErrorAction Stop
    Import-Module (Join-Path $Script:PluginsRoot 'WinGet.Update/Libraries/WinGet/WinGetManifestUpdate.psm1') -Force -ErrorAction Stop
    . (Join-Path $Script:PluginsRoot 'Data.Versioning/Initialize.ps1')
    Import-Module (Join-Path $Script:PluginsRoot 'WinGet.Repository/Libraries/WinGet/WinGetGitHubRepo.psm1') -Force -ErrorAction Stop
    Import-Module (Join-Path $Script:PluginsRoot 'WinGet.Repository.Local/Libraries/WinGet/WinGetLocalManifestRepository.psm1') -Force -ErrorAction Stop
    Import-Module (Join-Path $Script:PluginsRoot 'WinGet.Publication/WinGet.Publication.psm1') -Force -ErrorAction Stop
    Import-Module (Join-Path $Script:PluginsRoot 'Task.Commands/Libraries/Tasks/TaskEffects.psm1') -Force -ErrorAction Stop
  }

  Context 'Installer.Toolkit' {
    It 'completes cold installer families from Plugin.psd1 manifests when pipeline is inactive' {
      $Previous = Get-InstallerPipeline
      try {
        Set-ActiveInstallerPipeline -Pipeline $null
        $Matches = Get-Completions 'Invoke-InstallerFamilyOperation -Family '
        $Matches.Count | Should -BeGreaterThan 10
        $Matches.CompletionText | Should -Contain 'MSI'
        $Matches.CompletionText | Should -Contain 'Inno'
        $Matches.CompletionText | Should -Not -Contain 'Toolkit'
      } finally {
        Set-ActiveInstallerPipeline -Pipeline $Previous
      }
    }

    It 'completes live installer.pipeline families, aliases, quoting, and family-scoped operations' {
      $Previous = Get-InstallerPipeline
      try {
        $Pipeline = New-InstallerPipeline
        $null = $Pipeline.Register([pscustomobject]@{
            Id         = 'Inno Setup'
            PluginId   = 'Installer.Inno'
            Aliases    = @('inno', 'InnoSetup')
            Tier       = 'Known'
            Operations = @('Detect', 'Inspect', 'Expand', 'Script')
          })
        Set-ActiveInstallerPipeline -Pipeline $Pipeline

        $FamilyMatches = Get-Completions 'Invoke-InstallerFamilyOperation -Family in'
        $FamilyMatches.CompletionText | Should -Contain "'Inno Setup'"
        $FamilyMatches.CompletionText | Should -Contain 'inno'
        $InnoMatch = $FamilyMatches | Where-Object CompletionText -ceq "'Inno Setup'" | Select-Object -First 1
        $InnoMatch.ToolTip | Should -Match 'Installer\.Inno'

        $OpMatches = Get-Completions "Invoke-InstallerFamilyOperation -Family 'Inno Setup' -Operation "
        $OpMatches.CompletionText | Should -Contain 'Script'
        $OpMatches.CompletionText | Should -Contain 'Expand'
        $OpMatches.CompletionText | Should -Not -Contain 'FormatInfo'
        ($OpMatches | Where-Object CompletionText -ceq 'Inspect').ToolTip | Should -Not -BeNullOrEmpty
      } finally {
        Set-ActiveInstallerPipeline -Pipeline $Previous
      }
    }

    It 'completes PE -Field and Archive/Cabinet -CollisionAction with tooltips' {
      $PeFields = Get-Completions 'Get-PEPartialInfo -Field '
      $PeFields.CompletionText | Should -Contain 'Layout'
      $PeFields.CompletionText | Should -Contain 'VersionStrings'
      ($PeFields | Where-Object CompletionText -ceq 'ExecutionLevel').ToolTip | Should -Match 'UAC'

      $CabActions = Get-Completions 'Export-CabinetEntry -CollisionAction '
      $CabActions.CompletionText | Should -Contain 'Overwrite'
      $CabActions.CompletionText | Should -Contain 'Rename'
      ($CabActions | Where-Object CompletionText -ceq 'Skip').ToolTip | Should -Match 'skip'

      $ArchActions = Get-Completions 'Export-InstallerArchiveSelection -CollisionAction '
      $ArchActions.CompletionText | Should -Contain 'Error'
      ($ArchActions | Where-Object CompletionText -ceq 'Rename').ToolTip | Should -Match 'suffix'
    }

    It 'completes Enable-InstallerParserPreset -Path with YAML files in current directory' {
      Push-Location $Script:RepoRoot
      try {
        $PresetMatches = Get-Completions 'Enable-InstallerParserPreset -Path Pre'
        $PresetMatches.CompletionText | Should -Contain 'Preset.yaml'
      } finally {
        Pop-Location
      }
    }
  }

  Context 'WinGet and Task.Commands' {
    It 'completes WinGet manifest types, schema versions, installer types, and GitHub package path locales' {
      $Types = Get-Completions 'Get-WinGetManifestSchema -ManifestType '
      $Types.CompletionText | Should -Contain 'installer'
      $Types.CompletionText | Should -Contain 'defaultLocale'
      ($Types | Where-Object CompletionText -ceq 'installer').ToolTip | Should -Match 'installer'

      $Vers = Get-Completions 'Get-WinGetManifestSchema -ManifestType installer -ManifestVersion 1.1'
      $Vers.CompletionText | Should -Contain '1.10.0'
      $Vers.CompletionText | Should -Contain '1.12.0'

      $InstTypes = Get-Completions 'Get-WinGetInstallerDefaultSwitches -InstallerType '
      $InstTypes.CompletionText | Should -Contain 'msi'
      $InstTypes.CompletionText | Should -Contain 'nullsoft'
      $InstTypes.CompletionText | Should -Contain 'portable'
      $InstTypes.CompletionText | Should -Contain 'pwa'

      $GhTypes = Get-Completions 'Get-WinGetGitHubPackagePath -PackageIdentifier Contoso.App -ManifestType '
      $GhTypes.CompletionText | Should -Contain 'installer'
      $GhTypes.CompletionText | Should -Contain 'locale'

      $GhLoc = Get-Completions 'Get-WinGetGitHubPackagePath -PackageIdentifier Contoso.App -Locale en'
      $GhLoc.CompletionText | Should -Contain 'en-US'
    }

    It 'completes authoring architectures, scopes, locales, and update policies' {
      $Arch = Get-Completions 'Get-WinGetInstallerManifestSuggestion -Architecture '
      $Arch.CompletionText | Should -Contain 'x64'
      $Arch.CompletionText | Should -Contain 'arm64'
      ($Arch | Where-Object CompletionText -ceq 'x64').ToolTip | Should -Match '64-bit'

      $Scope = Get-Completions 'Get-WinGetInstallerManifestSuggestion -Scope '
      $Scope.CompletionText | Should -Contain 'user'
      $Scope.CompletionText | Should -Contain 'machine'

      $Locale = Get-Completions 'Set-WinGetManifestLocale -PackageLocale zh'
      $Locale.CompletionText | Should -Contain 'zh-CN'
      $Locale.CompletionText | Should -Contain 'zh-TW'

      $Acq = Get-Completions 'Update-WinGetManifest -InstallerAcquisitionPolicy '
      $Acq.CompletionText | Should -Contain 'Full'
      $Acq.CompletionText | Should -Contain 'CachedOnly'
      $Acq.CompletionText | Should -Not -Contain 'Legacy'
      ($Acq | Where-Object CompletionText -ceq 'Full').ToolTip | Should -Match 'complete'

      $Mode = Get-Completions 'Update-WinGetManifest -InstallerAnalysisMode '
      $Mode.CompletionText | Should -Contain 'Partial'

      $UpdVer = Get-Completions 'Update-WinGetManifest -ManifestVersion 1.2'
      $UpdVer.CompletionText | Should -Contain '1.28.0'
    }

    It 'completes local Preset.yaml repository/publication instance IDs and Task.Commands log levels' {
      Push-Location $Script:RepoRoot
      try {
        $RepoIds = Get-Completions 'New-WinGetLocalRepositoryDefinition -Id WinGet'
        $RepoIds.CompletionText | Should -Contain 'WinGet.Repository.Local'
        $RepoIds.CompletionText | Should -Contain 'WinGet.Repository'

        $PubIds = Get-Completions 'Invoke-WinGetManifestPublication -Publication WinGet'
        $PubIds.CompletionText | Should -Contain 'WinGet.Repository'
      } finally {
        Pop-Location
      }

      $Levels = Get-Completions 'Write-DumplingsTaskLog -Level '
      $Levels.CompletionText | Should -Contain 'Warning'
      $Levels.CompletionText | Should -Contain 'Error'
      ($Levels | Where-Object CompletionText -ceq 'Error').ToolTip | Should -Match 'does not throw'
    }
  }

  Context 'Installer.MSI' {
    It 'completes standard MSI tables, patch tables, filter operators, and code pages cold' {
      $Tables = Get-Completions 'Get-MsiTableData -Table Pro'
      $Tables.CompletionText | Should -Contain 'Property'
      $Tables.CompletionText | Should -Contain 'ProgId'
      ($Tables | Where-Object CompletionText -ceq 'Property').ToolTip | Should -Match 'ProductVersion'

      $QueryTables = Get-Completions 'New-MsiTableQuery -Table Upg'
      $QueryTables.CompletionText | Should -Contain 'Upgrade'

      $PatchTables = Get-Completions 'Get-MsiPatchTableData -Table MsiPatch'
      $PatchTables.CompletionText | Should -Contain 'MsiPatchMetadata'
      $PatchTables.CompletionText | Should -Contain 'MsiPatchSequence'

      $Ops = Get-Completions 'Add-MsiRowFilter -Column Property -Operator '
      $Ops.CompletionText | Should -Contain 'Eq'
      $Ops.CompletionText | Should -Contain 'IsNotNull'
      ($Ops | Where-Object CompletionText -ceq 'IsNull').ToolTip | Should -Match 'null'

      $CodePages = Get-Completions 'Copy-MsiWithCodePage -CodePage '
      $CodePages.CompletionText | Should -Contain '0'
      $CodePages.CompletionText | Should -Contain '1252'
      $CodePages.CompletionText | Should -Contain '65001'
      $CodePages.CompletionText | Should -Contain '936'
      ($CodePages | Where-Object CompletionText -ceq '65001').ToolTip | Should -Match 'UTF-8'

      $NewDbCp = Get-Completions 'New-MsiDatabase -CodePage 9'
      $NewDbCp.CompletionText | Should -Contain '932'
      $NewDbCp.CompletionText | Should -Contain '936'
      $NewDbCp.CompletionText | Should -Contain '950'
      $NewDbCp.CompletionText | Should -Contain '949'
    }
  }
}
