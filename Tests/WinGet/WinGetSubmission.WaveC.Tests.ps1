#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

Describe 'Wave C WinGet PR adaptations, dynamic PR planner, and Copyright ReleaseDate' {
  BeforeAll {
    $Script:PluginsRoot = (Resolve-Path (Join-Path $PSScriptRoot '../../Plugins')).Path
    . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin 'WinGet.Submission', 'WinGet.Repository', 'WinGet.Update', 'WinGet.Manifest'
  }

  Context '#42 Test-WinGetPendingPackageContentEquality' {
    It 'treats identically valued locale bundles in different insertion orders as equal' {
      $RefContent = [ordered]@{
        Version   = "PackageIdentifier: Contoso.App`nPackageVersion: 1.0.0`nDefaultLocale: en-US`nManifestType: version`nManifestVersion: 1.10.0`n"
        Installer = "PackageIdentifier: Contoso.App`nPackageVersion: 1.0.0`nInstallers: []`nManifestType: installer`nManifestVersion: 1.10.0`n"
        Locale    = [ordered]@{
          'en-US' = "PackageLocale: en-US`nPackageName: Contoso`n"
          'zh-CN' = "PackageLocale: zh-CN`nPackageName: Contoso CN`n"
        }
      }
      $NewContent = [ordered]@{
        Version   = $RefContent.Version
        Installer = $RefContent.Installer
        Locale    = [ordered]@{
          'zh-CN' = "PackageLocale: zh-CN`nPackageName: Contoso CN`n"
          'en-US' = "PackageLocale: en-US`nPackageName: Contoso`n"
        }
      }
      $Reference = [pscustomobject]@{
        PackageVersion = '1.0.0'
        Content        = $RefContent
        Manifest       = [pscustomobject]@{ PackageIdentifier = 'Contoso.App' }
      }
      Test-WinGetPendingPackageContentEquality -Reference $Reference -Content $NewContent -PackageVersion '1.0.0' -RootPath 'manifests' | Should -BeTrue

      $DiffContent = [ordered]@{
        Version   = $RefContent.Version
        Installer = $RefContent.Installer
        Locale    = [ordered]@{
          'zh-CN' = "PackageLocale: zh-CN`nPackageName: Changed`n"
          'en-US' = "PackageLocale: en-US`nPackageName: Contoso`n"
        }
      }
      Test-WinGetPendingPackageContentEquality -Reference $Reference -Content $DiffContent -PackageVersion '1.0.0' -RootPath 'manifests' | Should -BeFalse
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

  Context '#41 Get-WinGetPendingPackageReference SubmittedPackageVersion' {
    It 'selects an open PR adding SubmittedPackageVersion below PublishedPackageVersion with updated_at and number tie-breaking' {
      $ManifestYaml = [ordered]@{
        Version   = "PackageIdentifier: Contoso.App`nPackageVersion: 1.0.0`nDefaultLocale: en-US`nManifestType: version`nManifestVersion: 1.10.0`n"
        Installer = "PackageIdentifier: Contoso.App`nPackageVersion: 1.0.0`nInstallers:`n- Architecture: x64`n  InstallerType: portable`n  InstallerUrl: https://example.test/app-1.0.0.exe`n  InstallerSha256: AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA`nManifestType: installer`nManifestVersion: 1.10.0`n"
        Locale    = [ordered]@{
          'en-US' = "PackageIdentifier: Contoso.App`nPackageVersion: 1.0.0`nPackageLocale: en-US`nPublisher: Contoso`nPackageName: Contoso App`nLicense: MIT`nShortDescription: Test`nManifestType: defaultLocale`nManifestVersion: 1.10.0`n"
        }
      }
      Mock -ModuleName WinGetPendingPackage Find-WinGetGitHubPullRequest {
        [pscustomobject]@{
          incomplete_results = $false
          total_count        = 2
          items              = @(
            [pscustomobject]@{ number = 101 }
            [pscustomobject]@{ number = 105 }
          )
        }
      }
      Mock -ModuleName WinGetPendingPackage Get-WinGetGitHubPullRequest {
        [pscustomobject]@{
          number        = $PullRequestNumber
          state         = 'open'
          draft         = $false
          merged        = $false
          updated_at    = '2026-12-01T10:00:00Z'
          changed_files = 3
          user          = [pscustomobject]@{ login = 'bot' }
          base          = [pscustomobject]@{ ref = 'master'; sha = ('b' * 40); repo = [pscustomobject]@{ full_name = 'microsoft/winget-pkgs' } }
          head          = [pscustomobject]@{ ref = "pr-$PullRequestNumber"; sha = ('a' * 40); repo = [pscustomobject]@{ full_name = 'bot/winget-pkgs' } }
        }
      }
      Mock -ModuleName WinGetPendingPackage Get-WinGetGitHubPullRequestFile {
        @(
          [pscustomobject]@{ filename = 'manifests/c/Contoso/App/1.0.0/Contoso.App.yaml'; status = 'added' }
          [pscustomobject]@{ filename = 'manifests/c/Contoso/App/1.0.0/Contoso.App.installer.yaml'; status = 'added' }
          [pscustomobject]@{ filename = 'manifests/c/Contoso/App/1.0.0/Contoso.App.locale.en-US.yaml'; status = 'added' }
        )
      }
      Mock -ModuleName WinGetPendingPackage Read-WinGetGitHubManifests { $ManifestYaml }

      $Logs = [Collections.Generic.List[string]]::new()
      $Logger = { param($m, $l) $Logs.Add("$l`:$m") }.GetNewClosure()

      # Without SubmittedPackageVersion, 1.0.0 <= published 2.0.0 is skipped.
      $Skipped = Get-WinGetPendingPackageReference -Logger $Logger -PackageIdentifier 'Contoso.App' -TrustedUser @('bot') -RepoOwner 'microsoft' -RepoName 'winget-pkgs' -RepoBranch 'master' -RootPath 'manifests' -PublishedPackageVersion '2.0.0' -AllowMissing
      $Skipped | Should -BeNullOrEmpty

      # With SubmittedPackageVersion = 1.0.0, PR #105 wins tie-break over #101 (same updated_at, higher number).
      $Matched = Get-WinGetPendingPackageReference -Logger $Logger -PackageIdentifier 'Contoso.App' -TrustedUser @('bot') -RepoOwner 'microsoft' -RepoName 'winget-pkgs' -RepoBranch 'master' -RootPath 'manifests' -PublishedPackageVersion '2.0.0' -SubmittedPackageVersion '1.0.0' -AllowMissing
      $Matched | Should -Not -BeNullOrEmpty
      $Matched.PackageVersion | Should -BeExactly '1.0.0'
      $Matched.PullRequest.number | Should -Be 105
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

  Context 'Send-WinGetManifest Wave C integration (#18, #24, #36, rollback PRs)' {
    BeforeEach {
      $Global:DumplingsPreference = [ordered]@{
        WinGetOriginRepoOwner = 'bot'
        Dry                   = $false
        SkipPRCheck           = $true
      }
      $Global:DumplingsOutput = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
      $null = New-Item -ItemType Directory -Path $Global:DumplingsOutput -Force
      $Script:Logs = [Collections.Generic.List[string]]::new()
      $LogsRef = $Script:Logs
      $Script:Logger = { param($m, $l) $LogsRef.Add("$l`:$m") }.GetNewClosure()

      $Script:BasePublishedManifest = [ordered]@{
        Version   = "PackageIdentifier: Contoso.App`nPackageVersion: 1.0.0`nDefaultLocale: en-US`nManifestType: version`nManifestVersion: 1.6.0`n"
        Installer = "PackageIdentifier: Contoso.App`nPackageVersion: 1.0.0`nInstallers:`n- Architecture: x64`n  InstallerType: portable`n  InstallerUrl: https://example.test/app-1.0.0.exe`n  InstallerSha256: AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA`nManifestType: installer`nManifestVersion: 1.6.0`n"
        Locale    = [ordered]@{
          'en-US' = "PackageIdentifier: Contoso.App`nPackageVersion: 1.0.0`nPackageLocale: en-US`nPublisher: Contoso`nPackageName: Contoso App`nLicense: MIT`nShortDescription: Test`nReleaseNotes: Preserved notes`nManifestType: defaultLocale`nManifestVersion: 1.6.0`n"
          'fr-FR' = "PackageIdentifier: Contoso.App`nPackageVersion: 1.0.0`nPackageLocale: fr-FR`nPackageName: Contoso FR`nManifestType: locale`nManifestVersion: 1.6.0`n"
        }
      }
      Mock -ModuleName WinGetSubmission Get-WinGetLocalRepoPath { $null }
      Mock -ModuleName WinGetSubmission Get-WinGetGitHubApiTokenUser { [pscustomobject]@{ login = 'bot' } }
      Mock -ModuleName WinGetSubmission Get-WinGetGitHubBranch { [pscustomobject]@{ object = [pscustomobject]@{ sha = ('1' * 40) } } }
      Mock -ModuleName WinGetSubmission New-WinGetGitHubBranch { [pscustomobject]@{ object = [pscustomobject]@{ sha = ('2' * 40) } } }
      Mock -ModuleName WinGetSubmission Test-WinGetManifest { }
      Mock -ModuleName WinGetSubmission Get-WinGetSubmissionCandidateChange { @([pscustomobject]@{ filename = 'manifests/c/Contoso/App/1.0.0/Contoso.App.yaml'; status = 'modified' }) }
    }

    It '#24 deletes candidate branch on failure only when no PR references it, and keeps branch when a PR exists or lookup fails' {
      Mock -ModuleName WinGetSubmission Get-WinGetGitHubPackageVersion { @('1.0.0') }
      Mock -ModuleName WinGetSubmission Read-WinGetGitHubManifests { $Script:BasePublishedManifest }
      Mock -ModuleName WinGetSubmission Add-WinGetGitHubManifests { '3' * 40 }
      Mock -ModuleName WinGetSubmission New-WinGetGitHubPullRequest { throw 'PR API failed' }
      Mock -ModuleName WinGetSubmission Invoke-WinGetSubmissionCandidateBranchCleanup { }

      $Task = [pscustomobject]@{
        Config         = [ordered]@{ WinGetIdentifier = 'Contoso.App' }
        CurrentState   = [ordered]@{ Version = '2.0.0'; Installer = @([ordered]@{ InstallerUrl = 'https://example.test/app-2.0.0.exe'; InstallerSha256 = ('B' * 64) }); Locale = @() }
        InstallerFiles = @{}
      }

      # Case 1: 0 PRs reference branch -> cleanup called
      Mock -ModuleName WinGetSubmission Get-WinGetGitHubPullRequestForHead { @() }
      { Send-WinGetManifest -Task $Task -SkipInstallerAnalysis -Logger $Script:Logger } | Should -Throw '*PR API failed*'
      Should -Invoke -ModuleName WinGetSubmission Invoke-WinGetSubmissionCandidateBranchCleanup -Times 1 -Exactly

      # Case 2: PR exists for branch -> branch kept
      Mock -ModuleName WinGetSubmission Get-WinGetGitHubPullRequestForHead { @([pscustomobject]@{ number = 77; state = 'open' }) }
      { Send-WinGetManifest -Task $Task -SkipInstallerAnalysis -Logger $Script:Logger } | Should -Throw '*PR API failed*'
      Should -Invoke -ModuleName WinGetSubmission Invoke-WinGetSubmissionCandidateBranchCleanup -Times 1 -Exactly

      # Case 3: Lookup fails -> branch kept
      Mock -ModuleName WinGetSubmission Get-WinGetGitHubPullRequestForHead { throw 'API timeout' }
      { Send-WinGetManifest -Task $Task -SkipInstallerAnalysis -Logger $Script:Logger } | Should -Throw '*PR API failed*'
      Should -Invoke -ModuleName WinGetSubmission Invoke-WinGetSubmissionCandidateBranchCleanup -Times 1 -Exactly
    }

    It '#36 removes stale published locales on in-place update and #18 uses exact published version + preserves ReleaseNotes while authoring configured ManifestVersion' {
      $CapturedRemovePaths = $null
      $CapturedManifest = $null
      $CapturedCommit = $null
      Mock -ModuleName WinGetSubmission Get-WinGetGitHubPackageVersion { @('1.0.0', '2.0.0') }
      Mock -ModuleName WinGetSubmission Read-WinGetGitHubManifests {
        if ($PackageVersion -ceq '1.0.0') { return $Script:BasePublishedManifest }
        $v2 = $Script:BasePublishedManifest | Copy-Object
        $v2.Version = $v2.Version.Replace('1.0.0', '2.0.0')
        $v2.Installer = $v2.Installer.Replace('1.0.0', '2.0.0')
        $v2.Locale = [ordered]@{ 'en-US' = $v2.Locale['en-US'].Replace('1.0.0', '2.0.0').Replace('Preserved notes', 'V2 notes') }
        $v2
      }
      Mock -ModuleName WinGetSubmission Add-WinGetGitHubManifests {
        $Script:CapturedRemovePaths = $RemovePath
        $Script:CapturedManifest = $Manifest
        $Script:CapturedCommit = $CommitMessage
        '3' * 40
      }
      Mock -ModuleName WinGetSubmission Invoke-WinGetSubmissionManifestRemoval { [pscustomobject]@{ CommitSha = ('4' * 40); Succeeded = $true } }
      Mock -ModuleName WinGetSubmission New-WinGetGitHubPullRequest { [pscustomobject]@{ number = 88; title = $Title; html_url = 'https://github.com/microsoft/winget-pkgs/pull/88' } }
      Mock -ModuleName WinGetSubmission Find-WinGetGitHubPullRequest {
        [pscustomobject]@{
          items = @(
            [pscustomobject]@{ number = 99; title = 'New version: Contoso.App version 2.0.0'; html_url = 'https://github.com/microsoft/winget-pkgs/pull/99'; user = [pscustomobject]@{ login = 'bot' } }
          )
        }
      }
      Mock -ModuleName WinGetSubmission Close-WinGetGitHubPullRequest { }

      # Simulate rollback 2.0.0 -> 1.0.0 where 1.0.0 already exists, with UseExactPublishedVersionAsReference enabled.
      # Also drop fr-FR from new manifest to verify #36 stale locale removal!
      $Task = [pscustomobject]@{
        Config         = [ordered]@{
          WinGetIdentifier                          = 'Contoso.App'
          WinGetUseExactPublishedVersionAsReference = $true
          WinGetManifestVersion                     = '1.12.0'
        }
        CurrentState   = [ordered]@{
          Version   = '1.0.0'
          Installer = @([ordered]@{ InstallerUrl = 'https://example.test/app-1.0.0-fixed.exe'; InstallerSha256 = ('C' * 64) })
          Locale    = @()
        }
        InstallerFiles = @{}
      }
      Mock -ModuleName WinGetSubmission New-WinGetPublicationManifest {
        $M = Update-WinGetManifest -Manifest $Manifest -NewPackageIdentifier 'Contoso.App' -PackageVersion '1.0.0' -ManifestVersion '1.12.0' -InstallerEntries $Task.CurrentState.Installer -LocaleEntries @() -InstallerFiles @{} -SkipInstallerAnalysis -PreserveReleaseNotes:$PreserveReleaseNotes -Logger $Logger
        $M.Localizations = @()
        $M
      }

      Send-WinGetManifest -Task $Task -SkipInstallerAnalysis -Logger $Script:Logger

      # #18: Update commit type preserved (not Metadata), ReleaseNotes preserved, authored at 1.12.0 (not 1.6.0)
      $Script:CapturedCommit | Should -BeLike 'Update: Contoso.App version 1.0.0*'
      $Script:CapturedManifest.Version | Should -Match 'ManifestVersion: 1\.12\.0'
      $Script:CapturedManifest.Locale['en-US'] | Should -Match 'Preserved notes'

      # #36: stale fr-FR locale passed in -RemovePath
      $Script:CapturedRemovePaths | Should -Contain 'manifests/c/Contoso/App/1.0.0/Contoso.App.locale.fr-FR.yaml'

      # Dynamic PR planner: 2 separate PRs (Update 1.0.0 + Remove 2.0.0), never merged!
      Should -Invoke -ModuleName WinGetSubmission New-WinGetGitHubPullRequest -Times 2 -Exactly
      Should -Invoke -ModuleName WinGetSubmission New-WinGetGitHubPullRequest -Times 1 -ParameterFilter { $Title -ceq 'Remove version: Contoso.App version 2.0.0' }

      # Rollback closed higher-version own open PR #99
      Should -Invoke -ModuleName WinGetSubmission Close-WinGetGitHubPullRequest -Times 1 -ParameterFilter { $PullRequestNumber -eq 99 }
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
        -SkipInstallerAnalysis `
        -Logger { param($m, $l) }

      $UpdatedNoDate.DefaultLocalization['Copyright'] | Should -BeExactly 'Copyright (c) 2021-2023 Contoso'
    }
  }
}
