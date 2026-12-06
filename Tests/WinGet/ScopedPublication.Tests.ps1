# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

Describe 'Task preset to local-first publication dry replay' -Tag Unit, Offline {
  BeforeAll {
    . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
    $Core = Join-Path $DumplingsRepositoryRoot 'Core'
    foreach ($Module in 'PluginStore', 'PluginRuntime', 'TaskProviders') { Import-Module (Join-Path $Core "Libraries/$Module.psm1") -Global }
    Import-Module powershell-yaml -Global
    function global:Write-Log { param($Object, $Level) }
  }

  It 'loads the shared row schema and produces the same manifests as direct projection' {
    $Root = New-Item (Join-Path $TestDrive 'replay') -ItemType Directory
    $Store = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
    $Fixture = New-Item (Join-Path $Root 'Fixture.Writer') -ItemType Directory
    Set-Content (Join-Path $Fixture 'README.md') 'Offline publication writer fixture.'
    Set-Content (Join-Path $Fixture 'LICENSE') 'SPDX-License-Identifier: Apache-2.0'
    Set-Content (Join-Path $Fixture 'Plugin.psd1') "@{ Id = 'Fixture.Writer'; Version = '1.0.0'; Description = 'Offline writer'; License = 'Apache-2.0'; PowerShellVersion = '7.4'; Dependencies = @(); Modules = @(); Runtime = 'Runtime.ps1' }"
    Set-Content (Join-Path $Fixture 'Runtime.ps1') @'
@{
  Provides = @('winget.repository.write')
  Apply = {
    param($Context, $Config)
    $Writer = [pscustomobject]@{}
    $Writer | Add-Member ScriptMethod GetIdentity { @{ Kind = 'Local'; RepositoryId = 'offline-destination'; ManifestPath = 'fonts' } }
    $Writer | Add-Member ScriptMethod GetHead { param($Ref) @{ Sha = ('a' * 40) } }
    $Writer | Add-Member ScriptMethod ReadManifestsAt { param($Id, $Version, $Sha) @{ Status = 'VersionNotFound' } }
    $Context.Provide('winget.repository.write', $Writer)
  }
}
'@
    $Preset = Join-Path $Root 'Preset.yaml'
    Set-Content $Preset @"
- id: builtin
  name: core:plugin-store
  config:
    path: '$([IO.Path]::GetRelativePath($Root, $Store).Replace("'", "''"))'
- id: fixture
  name: core:plugin-store
  config:
    path: .
- id: local
  name: WinGet.Repository.Local
  config:
    Path: repository
    ManifestPath: fonts
- id: writer
  name: Fixture.Writer
- id: publication
  name: WinGet.Publication
  config:
    Mode: Commit
    Branch: main
    ManifestVersion: 1.28.0
  bind:
    read: local
    write: writer
- id: Task.Package
  name: Task.Package
  config:
    SkipInstallerAnalysis: true
  bind:
    publish: [publication]
"@
    $TaskDirectory = New-Item (Join-Path $Root 'Example.Scoped') -ItemType Directory
    Set-Content (Join-Path $TaskDirectory 'Config.yaml') @'
- id: Task.Package
  config:
    WinGetIdentifier: Example.Scoped
'@
    Set-Content (Join-Path $TaskDirectory 'Script.ps1') 'param($Context) Submit-DumplingsTaskManifest -Context $Context'
    $Plan = Get-DumplingsPluginLoadPlan -Path $Preset
    $Configuration = Read-DumplingsTaskConfiguration -Path (Join-Path $TaskDirectory 'Config.yaml') -Plan $Plan
    Initialize-DumplingsTaskProviders
    $Loaded = $null
    $Scope = $null
    $Local = $null
    try {
      $Loaded = . (Join-Path $Core 'Libraries/Import-DumplingsPluginLoadPlan.ps1') -Plan $Plan -PassThru
      $Global:DumplingsPreference = @{ EnableSubmit = $true; Dry = $true }
      $Global:DumplingsOutput = Join-Path $Root 'output'
      $Model = New-WinGetManifestModel -PackageIdentifier 'Example.Scoped' -PackageVersion '1.0' -ManifestVersion '1.28.0' -InstallerDefaults @{} -Installers @(@{
          Architecture = 'x64'; InstallerType = 'nullsoft'; InstallerUrl = 'https://example.invalid/1.0.exe'; InstallerSha256 = 'A' * 64
        }) -DefaultLocalization @{ PackageLocale = 'en-US'; PackageName = 'Example'; Publisher = 'Example'; License = 'Freeware'; ShortDescription = 'Offline fixture' }
      $Bundle = ConvertTo-WinGetManifestYaml $Model
      $null = Add-WinGetLocalManifests -PackageIdentifier 'Example.Scoped' -PackageVersion '1.0' -RootPath (Join-Path $Root 'repository/fonts') -Manifest $Bundle
      $Scope = [Dumplings.Core.ResourceScope]::new('scoped-replay')
      $Local = Start-DumplingsTaskPluginScope -TaskPreset $Configuration.TaskPreset -PluginLoad $Loaded -Scope $Scope
      $Task = New-DumplingsProviderTask -Name PackageTask -Properties @{
        Name = 'Example.Scoped'; Path = $TaskDirectory.FullName; Config = $Configuration.Config
        Services = $Local.GetServices($Configuration.TaskPreset.EntryId)
      } -Scope $Scope
      $Task.CurrentState.Version = '2.0'
      $Task.CurrentState.ReleaseTime = '2026-12-01'
      $Task.CurrentState.Installer = @(@{ Architecture = 'x64'; InstallerUrl = 'https://example.invalid/2.0.exe'; InstallerSha256 = 'B' * 64 })
      $Expected = New-WinGetPublicationManifest -Task $Task -Manifest $Model -ManifestVersion '1.28.0' -SkipInstallerAnalysis | ConvertTo-WinGetManifestYaml
      Invoke-DumplingsProviderTask -Task $Task -Preference $Global:DumplingsPreference
      $Task.InvocationSucceeded | Should -BeTrue
      $Task.PublicationResults.Count | Should -Be 1
      $Task.PublicationResults[0].Status | Should -BeExactly Planned
      Test-ObjectValueEqual $Task.PublicationResults[0].Content $Expected | Should -BeTrue
      $Written = Join-Path $Global:DumplingsOutput 'WinGet/Example.Scoped/publication'
      Test-Path (Join-Path $Written 'Example.Scoped.yaml') | Should -BeTrue
      Test-WinGetManifest -Path $Written
      Test-Path (Join-Path $TaskDirectory 'State.yaml') | Should -BeFalse

      # Replay the older entry point against the same baseline and compare the
      # complete serialized bundles, not just a few projected fields.
      $Global:DumplingsPreference.LocalRepoPath = Join-Path $Root 'repository'
      $Global:DumplingsPreference.WinGetRootPath = 'fonts'
      $Global:DumplingsPreference.WinGetOriginRepoOwner = 'offline-writer'
      $Global:DumplingsPreference.IgnorePRCheck = $true
      $Task.Config['WinGetManifestVersion'] = '1.28.0'
      Mock Get-WinGetGitHubApiTokenUser -ModuleName WinGetSubmission { @{ login = 'offline-token-account' } }
      Send-WinGetManifest -Task $Task -SkipInstallerAnalysis -Logger { param($Message, $Level) }
      $Legacy = Read-WinGetLocalManifests -PackageIdentifier 'Example.Scoped' -Path (Join-Path $Global:DumplingsOutput 'WinGet/Example.Scoped/2.0')
      Test-ObjectValueEqual $Task.PublicationResults[0].Content $Legacy | Should -BeTrue
    } finally {
      if ($Local) { $Local.Dispose() }
      if ($Scope) { $Scope.Dispose() }
      if ($Loaded -and $Loaded.Runtime) { $Loaded.Runtime.Dispose() }
      Clear-DumplingsTaskProviders
    }
  }
}
