# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

Describe 'Task publication service selection' -Tag Unit, Offline {
  BeforeAll {
    . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin Task.Package
    Import-Module (Join-Path $PSScriptRoot '../../Plugins/WinGet.Publication/WinGet.Publication.psm1') -ErrorAction Stop
    Import-Module (Join-Path $PSScriptRoot '../../Plugins/WinGet.Publication/WinGet.Publication.psm1') -Force
    function global:Write-Log { param($Object, $Level) }
  }
  BeforeEach {
    $Global:DumplingsPreference = @{ EnableSubmit = $true; Dry = $true }
    $Task = [pscustomobject]@{
      Name = 'Example.Service'; Path = $TestDrive; Config = @{ WinGetIdentifier = 'Example.Service' }
      CurrentState = @{ Version = '1.0'; Installer = @(); Locale = @() }; LastState = @{}; InstallerFiles = @{}
      InstallerFileEvidence = @{}; Logs = [Collections.Generic.List[string]]::new(); MessageEnabled = $false
      Services = @{ publish = @() }; PublicationResults = [Collections.Generic.List[object]]::new()
    }
    Mock Save-WinGetPublicationReceipt -ModuleName WinGet.Publication {}
    Mock Invoke-WinGetManifestPublication -ModuleName WinGet.Publication { @{ Status = 'Planned'; TargetId = $Publication.Id } }
  }

  It 'disables submission for an explicit empty publication binding' {
    Submit-DumplingsTaskManifest -Context $Task
    Should -Invoke Invoke-WinGetManifestPublication -ModuleName WinGet.Publication -Exactly 0
  }

  It 'publishes each target and records its detached result without legacy claims' {
    $Task.Services.publish = @([pscustomobject]@{ Id = 'official'; ManifestPath = 'manifests' }, [pscustomobject]@{ Id = 'internal'; ManifestPath = 'manifests' })
    Submit-DumplingsTaskManifest -Context $Task
    $Task.PublicationResults.Count | Should -Be 2
    Should -Invoke Invoke-WinGetManifestPublication -ModuleName WinGet.Publication -Exactly 2 -ParameterFilter { $Dry }
    Should -Invoke Save-WinGetPublicationReceipt -ModuleName WinGet.Publication -Exactly 2
  }

  It 'preserves explicit candidate state and borrowed services without mutating the ambient state' {
    $Task.Services.publish = @([pscustomobject]@{ Id = 'official'; ManifestPath = 'manifests' })
    $Candidate = @{ Version = '2.0'; Installer = @(); Locale = @() }
    Submit-DumplingsTaskManifest -Context $Task -CurrentState $Candidate
    Should -Invoke Invoke-WinGetManifestPublication -ModuleName WinGet.Publication -Exactly 1 -ParameterFilter {
      $Task.CurrentState.Version -ceq '2.0' -and $Task.Services.publish[0].Id -ceq 'official'
    }
    $Task.CurrentState.Version | Should -BeExactly '1.0'
  }

  It 'attempts remaining targets and retains successful receipts after one target fails' {
    $Task.Services.publish = @([pscustomobject]@{ Id = 'broken'; ManifestPath = 'manifests' }, [pscustomobject]@{ Id = 'working'; ManifestPath = 'manifests' })
    Mock Invoke-WinGetManifestPublication -ModuleName WinGet.Publication {
      if ($Publication.Id -ceq 'broken') { throw 'fixture failure' }
      @{ Status = 'Planned'; TargetId = $Publication.Id }
    }
    { Submit-DumplingsTaskManifest -Context $Task } | Should -Throw '*successful target receipts were retained*'
    $Task.PublicationResults.Count | Should -Be 2
    @($Task.PublicationResults | Where-Object { $_.Status -ceq 'Planned' }).Count | Should -Be 1
    @($Task.PublicationResults | Where-Object { $_.Status -ceq 'Failed' }).Count | Should -Be 1
    Should -Invoke Save-WinGetPublicationReceipt -ModuleName WinGet.Publication -Exactly 1
  }

  It 'formats human-readable publication log messages (omitting target label for single target and prefixing [<id>] for multi-target) under StrictMode v3' {
    $Cases = @(
      @{ Result = @{ Status = 'Submitted'; PullRequestTitle = 'New version: Example.App version 2.0.0'; PullRequestUrl = 'https://github.com/microsoft/winget-pkgs/pull/101' }; Expected = 'Pull request submitted: "New version: Example.App version 2.0.0" - https://github.com/microsoft/winget-pkgs/pull/101' }
      @{ Result = @{ Status = 'Submitted'; PullRequestTitle = "  New version:`r`nExample.App   version 2.0.0  " }; Expected = 'Pull request submitted: "New version: Example.App version 2.0.0"' }
      @{ Result = @{ Status = 'Submitted'; PullRequestUrl = 'https://github.com/microsoft/winget-pkgs/pull/101' }; Expected = 'Pull request submitted - https://github.com/microsoft/winget-pkgs/pull/101' }
      @{ Result = @{ Status = 'UpdatedPullRequest'; PullRequestTitle = 'New package: algoprog.Hydor version 0.159.3'; PullRequestUrl = 'https://github.com/microsoft/winget-pkgs/pull/102' }; Expected = 'Pull request updated: "New package: algoprog.Hydor version 0.159.3" - https://github.com/microsoft/winget-pkgs/pull/102' }
      @{ Result = @{ Status = 'ExistingPullRequest'; PullRequestTitle = 'New version: Example.App version 2.0.0'; PullRequestUrl = 'https://github.com/microsoft/winget-pkgs/pull/103' }; Expected = 'Matching pull request already open: "New version: Example.App version 2.0.0" - https://github.com/microsoft/winget-pkgs/pull/103' }
      @{ Result = @{ Status = 'AlreadyPublished'; PullRequestTitle = 'New version: Example.App version 2.0.0'; PullRequestUrl = 'https://github.com/microsoft/winget-pkgs/pull/104' }; Expected = 'Already published: "New version: Example.App version 2.0.0" - https://github.com/microsoft/winget-pkgs/pull/104' }
      @{ Result = @{ Status = 'AlreadyPublished'; PullRequestTitle = '   '; PullRequestUrl = '   ' }; Expected = 'Already published' }
      @{ Result = @{ Status = 'Committed'; Branch = 'master' }; Expected = "Changes committed to 'master'" }
      @{ Result = @{ Status = 'Committed'; Branch = '   ' }; Expected = 'Changes committed' }
      @{ Result = @{ Status = 'Unchanged' }; Expected = 'No changes to publish' }
      @{ Result = @{ Status = 'BlockedByPullRequest'; BlockingPullRequests = @(77) }; Expected = 'Blocked by open pull request #77' }
      @{ Result = @{ Status = 'BlockedByPullRequest'; BlockingPullRequests = @('#77', ' ', $null, 88) }; Expected = 'Blocked by open pull requests #77, #88' }
      @{ Result = @{ Status = 'BlockedByPullRequest'; BlockingPullRequests = @() }; Expected = 'Blocked by an open pull request' }
      @{ Result = @{ Status = 'ClaimedByAnotherTask' }; Expected = 'Skipped (claimed by another task)' }
      @{ Result = @{ Status = 'Planned'; PullRequestTitle = 'Ignored title'; PullRequestUrl = 'https://github.com/microsoft/winget-pkgs/pull/999' }; Expected = 'Planned (dry run)' }
      @{ Result = @{ Status = 'Prepared' }; Expected = 'Prepared (pending publication)' }
      @{ Result = @{ Status = 'AwaitingPullRequest' }; Expected = 'Branch committed; waiting to open pull request' }
      @{ Result = @{ Status = 'AwaitingTitle' }; Expected = 'Waiting to update pull request title' }
      @{ Result = [pscustomobject]@{ Status = 'CustomVendorState'; PullRequestUrl = 'https://example.test/pr/9' }; Expected = 'CustomVendorState - https://example.test/pr/9' }
      @{ Result = [pscustomobject]@{ Status = '   ' }; Expected = 'Unknown publication status' }
      @{ Result = $null; Expected = 'Unknown publication status' }
    )

    InModuleScope TaskEffects -Parameters @{ Cases = $Cases } {
      param($Cases)
      Set-StrictMode -Version 3.0
      try {
        foreach ($Case in $Cases) {
          $Single = Format-DumplingsPublicationLogMessage -PublicationId 'winget-publication' -Result $Case.Result
          $Single | Should -BeExactly $Case.Expected
          $Multi = Format-DumplingsPublicationLogMessage -PublicationId 'winget-publication' -Result $Case.Result -IncludeTargetLabel
          $Multi | Should -BeExactly "[winget-publication] $($Case.Expected)"
        }
      } finally {
        Set-StrictMode -Off
      }
    }

    # 1. Single dictionary-backed target -> NO [target] prefix (guards against PowerShell if-expression dictionary .Count unrolling!)
    $Global:DumplingsPreference = @{ EnableSubmit = $true; Dry = $false }
    $Task.Services.publish = @(@{ Id = 'winget-publication'; ManifestPath = 'manifests' })
    Mock Invoke-WinGetManifestPublication -ModuleName WinGet.Publication {
      [ordered]@{
        Status           = 'UpdatedPullRequest'
        TargetId         = $Publication.Id
        PullRequestTitle = 'New package: algoprog.Hydor version 0.159.3'
        PullRequestUrl   = 'https://github.com/microsoft/winget-pkgs/pull/504153'
      }
    }
    Submit-DumplingsTaskManifest -Context $Task
    $Task.Logs.Count | Should -Be 1
    $Task.Logs[0] | Should -BeExactly 'Pull request updated: "New package: algoprog.Hydor version 0.159.3" - https://github.com/microsoft/winget-pkgs/pull/504153'
    $Task.PublicationResults.Count | Should -Be 1
    $Task.PublicationResults[0].Status | Should -BeExactly 'UpdatedPullRequest'
    $Task.PublicationResults[0].PullRequestTitle | Should -BeExactly 'New package: algoprog.Hydor version 0.159.3'

    # 2. Multiple bound targets filtered down to 1 selected target via WinGetRootPath/ManifestPath -> NO [target] prefix!
    $Task.Logs.Clear()
    $Task.PublicationResults.Clear()
    $Task.Config['WinGetRootPath'] = 'manifests'
    $Task.Services.publish = @([pscustomobject]@{ Id = 'official'; ManifestPath = 'manifests' }, [pscustomobject]@{ Id = 'fonts'; ManifestPath = 'fonts' })
    Mock Invoke-WinGetManifestPublication -ModuleName WinGet.Publication { @{ Status = 'Planned'; TargetId = $Publication.Id } }
    Submit-DumplingsTaskManifest -Context $Task
    $Task.Logs.Count | Should -Be 1
    $Task.Logs[0] | Should -BeExactly 'Planned (dry run)'

    # 3. Multiple selected targets -> automatic [<id>] prefix on both info logs and failure warnings!
    $Task.Logs.Clear()
    $Task.PublicationResults.Clear()
    $null = $Task.Config.Remove('WinGetRootPath')
    $Task.Services.publish = @([pscustomobject]@{ Id = 'broken'; ManifestPath = 'manifests' }, [pscustomobject]@{ Id = 'official'; ManifestPath = 'manifests' })
    Mock Invoke-WinGetManifestPublication -ModuleName WinGet.Publication {
      if ($Publication.Id -ceq 'broken') { throw 'HTTP 403' }
      @{ Status = 'Submitted'; TargetId = $Publication.Id; PullRequestTitle = 'New version: Example.Service version 1.0'; PullRequestUrl = 'https://github.com/microsoft/winget-pkgs/pull/900' }
    }
    { Submit-DumplingsTaskManifest -Context $Task } | Should -Throw '*successful target receipts were retained*'
    $Task.Logs.Count | Should -Be 2
    $Task.Logs[0] | Should -BeExactly "`u{26A0}`u{FE0F} [broken] Publication failed: HTTP 403"
    $Task.Logs[1] | Should -BeExactly '[official] Pull request submitted: "New version: Example.Service version 1.0" - https://github.com/microsoft/winget-pkgs/pull/900'

    # 4. Single target failure -> clean 'Publication failed:' without [<id>] prefix!
    $Task.Logs.Clear()
    $Task.PublicationResults.Clear()
    $Task.Services.publish = @([pscustomobject]@{ Id = 'winget-publication'; ManifestPath = 'manifests' })
    Mock Invoke-WinGetManifestPublication -ModuleName WinGet.Publication { throw 'HTTP 502' }
    { Submit-DumplingsTaskManifest -Context $Task } | Should -Throw '*successful target receipts were retained*'
    $Task.Logs.Count | Should -Be 1
    $Task.Logs[0] | Should -BeExactly "`u{26A0}`u{FE0F} Publication failed: HTTP 502"
  }
}
