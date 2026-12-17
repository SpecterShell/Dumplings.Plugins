#Requires -Version 7.6
# SPDX-License-Identifier: Apache-2.0

Describe 'Wave C WinGet PR adaptations, dynamic PR planner, and Copyright ReleaseDate' {
  BeforeAll {
    if (-not (Get-Command -Name 'New-WinGetSubmissionPlan' -ErrorAction Ignore)) {
      $Script:PluginsRoot = (Resolve-Path (Join-Path $PSScriptRoot '../../Plugins')).Path
      . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin 'WinGet.Repository', 'WinGet.Update', 'WinGet.Manifest'
      Import-Module (Join-Path $Script:PluginsRoot 'WinGet.Publication/Libraries/WinGetPublicationPolicy.psm1') -Force
    }
  }

  Context '#24 Get-WinGetGitHubPullRequestForHead' {
    It 'returns empty, single, and multiple PR arrays safely' {
      Mock -ModuleName WinGetGitHubRepo Invoke-GitHubApi { @() }
      $Empty = @(Get-WinGetGitHubPullRequestForHead -HeadOwner 'bot' -HeadBranch 'br-1' -RepoOwner 'microsoft' -RepoName 'winget-pkgs')
      $Empty.Count | Should -Be 0

      Mock -ModuleName WinGetGitHubRepo Invoke-GitHubApi { [pscustomobject]@{ number = 42; state = 'open' } }
      $Single = @(Get-WinGetGitHubPullRequestForHead -HeadOwner 'bot' -HeadBranch 'br-1' -RepoOwner 'microsoft' -RepoName 'winget-pkgs')
      $Single.Count | Should -Be 1
      $Single[0].number | Should -Be 42

      Mock -ModuleName WinGetGitHubRepo Invoke-GitHubApi { @([pscustomobject]@{ number = 42; state = 'closed' }, [pscustomobject]@{ number = 43; state = 'open' }) }
      $Multi = @(Get-WinGetGitHubPullRequestForHead -HeadOwner 'bot' -HeadBranch 'br-1' -RepoOwner 'microsoft' -RepoName 'winget-pkgs')
      $Multi.Count | Should -Be 2
    }
  }

  Context 'Dynamic winget-pkgs PR Planner (New-WinGetSubmissionPlan)' {
    It 'plans shape #1 (Add) when target version does not exist and no removals are requested' {
      $Plan = New-WinGetSubmissionPlan -PackageIdentifier 'Contoso.App' -TargetVersion '2.0.0' -PublishedVersions @('1.0.0')
      $Plan.TargetVersionExists | Should -BeFalse
      $Plan.IsRollback | Should -BeFalse
      $Plan.Actions.Count | Should -Be 1
      $Plan.Actions[0].Shape | Should -BeExactly 'Add'
      $Plan.Actions[0].TargetVersion | Should -BeExactly '2.0.0'
    }

    It 'plans shape #4 (AddAndRemove) when target version does not exist and 1 removal is requested' {
      $Plan = New-WinGetSubmissionPlan -PackageIdentifier 'Contoso.App' -TargetVersion '2.0.0' -PublishedVersions @('1.0.0') -RemoveVersions @('1.0.0')
      $Plan.Actions.Count | Should -Be 1
      $Plan.Actions[0].Shape | Should -BeExactly 'AddAndRemove'
      $Plan.Actions[0].TargetVersion | Should -BeExactly '2.0.0'
      $Plan.Actions[0].RemoveVersion | Should -BeExactly '1.0.0'
    }

    It 'plans shape #3 (Update) when target version exists and no removals are needed' {
      $Plan = New-WinGetSubmissionPlan -PackageIdentifier 'Contoso.App' -TargetVersion '1.0.0' -PublishedVersions @('1.0.0')
      $Plan.TargetVersionExists | Should -BeTrue
      $Plan.Actions.Count | Should -Be 1
      $Plan.Actions[0].Shape | Should -BeExactly 'Update'
      $Plan.Actions[0].TargetVersion | Should -BeExactly '1.0.0'
    }

    It 'never merges Update + Remove on rollback v0.2 -> v0.1 where v0.1 already exists' {
      $Plan = New-WinGetSubmissionPlan -PackageIdentifier 'Contoso.App' -TargetVersion '0.1.0' -PublishedVersions @('0.1.0', '0.2.0')
      $Plan.TargetVersionExists | Should -BeTrue
      $Plan.IsRollback | Should -BeTrue
      $Plan.HigherPublishedVersions | Should -Be @('0.2.0')
      $Plan.Actions.Count | Should -Be 2
      $Plan.Actions[0].Shape | Should -BeExactly 'Update'
      $Plan.Actions[0].TargetVersion | Should -BeExactly '0.1.0'
      $Plan.Actions[0].RemoveVersion | Should -BeNullOrEmpty
      $Plan.Actions[1].Shape | Should -BeExactly 'Remove'
      $Plan.Actions[1].RemoveVersion | Should -BeExactly '0.2.0'
    }

    It 'never merges Update + Remove when v0.2 already exists and v0.1 removal is requested' {
      $Plan = New-WinGetSubmissionPlan -PackageIdentifier 'Contoso.App' -TargetVersion '0.2.0' -PublishedVersions @('0.1.0', '0.2.0') -RemoveVersions @('0.1.0')
      $Plan.TargetVersionExists | Should -BeTrue
      $Plan.Actions.Count | Should -Be 2
      $Plan.Actions[0].Shape | Should -BeExactly 'Update'
      $Plan.Actions[0].TargetVersion | Should -BeExactly '0.2.0'
      $Plan.Actions[1].Shape | Should -BeExactly 'Remove'
      $Plan.Actions[1].RemoveVersion | Should -BeExactly '0.1.0'
    }

    It 'splits multi-version rollback into AddAndRemove + standalone Remove PRs and enforces MaxRollbackRemovalPullRequests' {
      $Plan = New-WinGetSubmissionPlan -PackageIdentifier 'Contoso.App' -TargetVersion '1.5.0' -PublishedVersions @('1.0.0', '2.0.0', '3.0.0') -MaxRollbackRemovalPullRequests 2
      $Plan.TargetVersionExists | Should -BeFalse
      $Plan.IsRollback | Should -BeTrue
      $Plan.Actions.Count | Should -Be 2
      $Plan.Actions[0].Shape | Should -BeExactly 'AddAndRemove'
      $Plan.Actions[0].TargetVersion | Should -BeExactly '1.5.0'
      $Plan.Actions[0].RemoveVersion | Should -BeExactly '3.0.0'
      $Plan.Actions[1].Shape | Should -BeExactly 'Remove'
      $Plan.Actions[1].RemoveVersion | Should -BeExactly '2.0.0'

      # Cap exceeded when 3 standalone Remove PRs are required and cap is 2
      { New-WinGetSubmissionPlan -PackageIdentifier 'Contoso.App' -TargetVersion '1.0.0' -PublishedVersions @('1.0.0', '2.0.0', '3.0.0', '4.0.0') -MaxRollbackRemovalPullRequests 2 } |
        Should -Throw '*MaxRollbackRemovalPullRequests*'
    }
  }

  Context '#40 Copyright year follows max valid ReleaseDate year and stays intact without ReleaseDate' {
    It 'uses the maximum valid ReleaseDate year across installers and ignores later unparseable ReleaseDate' {
      $Manifest = New-WinGetManifestModel `
        -PackageIdentifier 'Contoso.App' `
        -PackageVersion '1.0.0' `
        -ManifestVersion '1.10.0' `
        -InstallerDefaults ([ordered]@{}) `
        -Installers @(
        [ordered]@{ Architecture = 'x64'; InstallerType = 'portable'; InstallerUrl = 'https://example.test/x64.exe'; InstallerSha256 = ('A' * 64) }
        [ordered]@{ Architecture = 'arm64'; InstallerType = 'portable'; InstallerUrl = 'https://example.test/arm64.exe'; InstallerSha256 = ('B' * 64) }
      ) `
        -DefaultLocalization ([ordered]@{
          PackageLocale    = 'en-US'
          Publisher        = 'Contoso'
          PackageName      = 'Contoso App'
          License          = 'MIT'
          Copyright        = 'Copyright (c) 2021-2023 Contoso'
          ShortDescription = 'Test'
        }) `
        -Localizations @() `
        -SourceFormat Memory

      $Updated = Update-WinGetManifest `
        -Manifest $Manifest `
        -PackageVersion '2.0.0' `
        -ManifestVersion '1.10.0' `
        -InstallerEntries @(
        [ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/x64-2.exe'; InstallerSha256 = ('C' * 64); ReleaseDate = '2025-05-01' }
        [ordered]@{ Architecture = 'arm64'; InstallerUrl = 'https://example.test/arm64-2.exe'; InstallerSha256 = ('D' * 64); ReleaseDate = '2024-02-01' }
      ) `
        -InstallerAcquisitionPolicy CachedOnly `
        -SkipInstallerAnalysis `
        -Logger { param($m, $l) }

      $Updated.DefaultLocalization['Copyright'] | Should -BeExactly 'Copyright (c) 2021-2025 Contoso'

      # No ReleaseDate -> Copyright remains untouched (does NOT jump to current clock year)
      $UpdatedNoDate = Update-WinGetManifest `
        -Manifest $Manifest `
        -PackageVersion '2.0.1' `
        -ManifestVersion '1.10.0' `
        -InstallerEntries @(
        [ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/x64-201.exe'; InstallerSha256 = ('E' * 64) }
        [ordered]@{ Architecture = 'arm64'; InstallerUrl = 'https://example.test/arm64-201.exe'; InstallerSha256 = ('F' * 64) }
      ) `
        -InstallerAcquisitionPolicy CachedOnly `
        -SkipInstallerAnalysis `
        -Logger { param($m, $l) }

      $UpdatedNoDate.DefaultLocalization['Copyright'] | Should -BeExactly 'Copyright (c) 2021-2023 Contoso'
    }
  }
}
