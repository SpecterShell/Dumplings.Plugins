# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin Task.Package
  Import-Module (Join-Path $PSScriptRoot '../../Plugins/WinGet.Publication/WinGet.Publication.psm1') -Force
  function New-TestRepository {
    param([string]$Id, [string]$Owner)
    $Service = [pscustomobject]@{
      Identity = @{ Kind = 'GitHub'; RepositoryId = $Id; Owner = $Owner; Repository = 'packages'; ManifestPath = 'fonts' }
      Calls = [Collections.Generic.List[string]]::new(); Unchanged = $false; Fail = $false
    }
    $Service | Add-Member ScriptMethod GetIdentity { $this.Identity }
    $Service | Add-Member ScriptMethod GetVersions { param($Id) @{ Status = 'Found'; Versions = @('1.0'); Provenance = @{} } }
    $Service | Add-Member ScriptMethod ReadManifests { param($Id, $Version) @{ Status = 'Found'; Documents = @{ Version = 'baseline'; Locale = @{} }; Provenance = @{ Source = 'local-drafts'; Revision = 'fixture' } } }
    $Service | Add-Member ScriptMethod GetHead { param($Ref) $this.Calls.Add("head:$Ref"); @{ Sha = ('a' * 40); TreeSha = ('b' * 40) } }
    $Service | Add-Member ScriptMethod FastForward { param($Ref, $Upstream, $Sha) $this.Calls.Add("sync:$Ref"); 'Skipped' }
    $Service | Add-Member ScriptMethod CreateBranch { param($Ref, $Sha) $this.Calls.Add("branch:$Ref") }
    $Service | Add-Member ScriptMethod Commit {
      param($Ref, $Sha, $Changes)
      $this.Calls.Add("commit:$Ref")
      if ($this.Fail) { throw 'write failed' }
      if ($this.Unchanged) { return $Sha }
      return ('c' * 40)
    }
    $Service | Add-Member ScriptMethod OpenPullRequest {
      param($Plan)
      $this.Calls.Add("pr:$($Plan.HeadOwner):$($Plan.HeadBranch)")
      @{ number = 42; html_url = 'https://github.com/upstream/packages/pull/42'; merged = $false }
    }
    return $Service
  }
}

Describe 'Repository-bound manifest publication' -Tag Unit, Offline {
  BeforeEach {
    $Global:DumplingsStorage = @{ __DumplingsWinGetSubmissionClaims = [Collections.Concurrent.ConcurrentDictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase) }
    $Reader = New-TestRepository read reader
    $Writer = New-TestRepository fork fork-owner
    $Target = New-TestRepository upstream upstream
    $Publication = [pscustomobject]@{
      Id = 'official'; Reader = $Reader; Writer = $Writer; PullRequest = $Target
      Config = @{ Mode = 'PullRequest'; BaseRef = 'master'; ForkBaseRef = 'master' }
    }
    $Task = [pscustomobject]@{
      Name = 'Example.Package'; Config = @{ WinGetIdentifier = 'Example.Package' }
      CurrentState = @{ Version = '2.0'; Installer = @(); Locale = @() }; InstallerFiles = @{}
    }
    Mock ConvertFrom-WinGetManifestYaml -ModuleName WinGet.Publication { @{ PackageIdentifier = 'Example.Package'; PackageVersion = '1.0' } }
    Mock New-WinGetPublicationManifest -ModuleName WinGet.Publication { @{ PackageIdentifier = 'Example.Package'; PackageVersion = '2.0' } }
    Mock Get-WinGetManifestValidationResult -ModuleName WinGet.Publication { @{ IsValid = $true } }
    Mock ConvertTo-WinGetManifestYaml -ModuleName WinGet.Publication { @{ Version = 'version'; Installer = 'installer'; Locale = @{ 'en-US' = 'locale' } } }
  }

  It 'returns a dry plan with reader provenance and no remote writes' {
    $Result = Invoke-WinGetManifestPublication -Publication $Publication -Task $Task -Dry
    $Result.Status | Should -BeExactly Planned
    $Result.Baseline.Source | Should -BeExactly local-drafts
    $Result.Destination.RepositoryId | Should -BeExactly upstream
    $Result.ContentHash | Should -Match '^[0-9a-f]{64}$'
    $Writer.Calls.Count | Should -Be 0
    $Target.Calls.Count | Should -Be 0
    $Global:DumplingsStorage.__DumplingsWinGetSubmissionClaims.Count | Should -Be 0
  }

  It 'commits directly without creating a branch or PR' {
    $Publication.Config = @{ Mode = 'Commit'; Branch = 'master' }
    $Result = Invoke-WinGetManifestPublication -Publication $Publication -Task $Task
    $Result.Status | Should -BeExactly Committed
    $Writer.Calls.ToArray() | Should -Be @('head:master', 'commit:master')
    $Target.Calls.Count | Should -Be 0
  }

  It 'opens a same-repository PR without fork synchronization' {
    $Publication.Writer = $Target
    $Result = Invoke-WinGetManifestPublication -Publication $Publication -Task $Task
    $Result.Status | Should -BeExactly Submitted
    @($Target.Calls | Where-Object { $_ -like 'sync:*' }).Count | Should -Be 0
    @($Target.Calls | Where-Object { $_ -like 'branch:*' }).Count | Should -Be 1
    $Target.Calls[-1] | Should -BeLike 'pr:upstream:*'
  }

  It 'writes to the fork and opens the PR in the target with the fork owner' {
    $Result = Invoke-WinGetManifestPublication -Publication $Publication -Task $Task
    $Result.Status | Should -BeExactly Submitted
    $Result.PullRequestNumber | Should -Be 42
    $Writer.Calls[0] | Should -BeExactly 'sync:master'
    $Target.Calls[-1] | Should -BeLike 'pr:fork-owner:*'
    @($Writer.Calls | Where-Object { $_ -like 'pr:*' }).Count | Should -Be 0
  }

  It 'does not create a PR for unchanged content' {
    $Writer.Unchanged = $true
    (Invoke-WinGetManifestPublication -Publication $Publication -Task $Task).Status | Should -BeExactly Unchanged
    @($Target.Calls | Where-Object { $_ -like 'pr:*' }).Count | Should -Be 0
  }

  It 'rejects different manifest roots before any remote writes' {
    $Writer.Identity.ManifestPath = 'manifests'
    { Invoke-WinGetManifestPublication -Publication $Publication -Task $Task } | Should -Throw '*same manifest root*'
    $Writer.Calls.Count | Should -Be 0
  }

  It 'claims the target namespace rather than just the package or fork' {
    $null = Invoke-WinGetManifestPublication -Publication $Publication -Task $Task
    $Task.Name = 'Another.Task'
    (Invoke-WinGetManifestPublication -Publication $Publication -Task $Task).Status | Should -BeExactly ClaimedByAnotherTask
    $Target.Identity.RepositoryId = 'other-target'
    (Invoke-WinGetManifestPublication -Publication $Publication -Task $Task).Status | Should -BeExactly Submitted
  }

  It 'validates the generated model before attempting publication' {
    Mock Get-WinGetManifestValidationResult -ModuleName WinGet.Publication { @{ IsValid = $false; Errors = @(@{ Message = 'invalid package' }) } }
    { Invoke-WinGetManifestPublication -Publication $Publication -Task $Task } | Should -Throw '*invalid package*'
    $Writer.Calls.Count | Should -Be 0
  }

  It 'uses the version listing snapshot for its exact baseline read' {
    $Reader | Add-Member ScriptMethod GetVersions { param($Id) @{ Status = 'Found'; Versions = @('1.0'); Snapshot = @{ Revision = 'pinned' } } } -Force
    $Reader | Add-Member ScriptMethod ReadManifests {
      param($Id, $Version, $Snapshot)
      if ($Snapshot.Revision -cne 'pinned') { throw 'baseline was not pinned' }
      @{ Status = 'Found'; Documents = @{ Version = 'baseline'; Locale = @{} }; Provenance = @{ Revision = $Snapshot.Revision } }
    } -Force
    (Invoke-WinGetManifestPublication -Publication $Publication -Task $Task -Dry).Baseline.Revision | Should -BeExactly pinned
  }

  It 'persists scoped evidence without raw manifest content or local host paths' {
    $Global:DumplingsPreference = @{ EnableWrite = $true }
    $Task.Config.StateFormat = 2
    $Task | Add-Member NoteProperty TaskData $null
    $Script:ReceiptData = [ordered]@{}
    Mock Get-DumplingsTaskData -ModuleName WinGet.Publication { $Script:ReceiptData }
    Mock Save-DumplingsTaskData -ModuleName WinGet.Publication {}
    $Receipt = Invoke-WinGetManifestPublication -Publication $Publication -Task $Task -Dry
    $Receipt.Status = 'Submitted'
    $Receipt.OutputPath = "$TestDrive/host-private/output"
    $Receipt.Baseline = @{ Identity = @{ Kind = 'Local'; RepositoryId = "$TestDrive/host-private"; Path = "$TestDrive/host-private"; ManifestPath = 'fonts' }; FileHashes = @{ 'Example.Package.yaml' = 'A' * 64 } }
    Save-WinGetPublicationReceipt -Task $Task -Receipt $Receipt
    $Saved = @($Script:ReceiptData.Publications.Values)[0]
    $Saved.Contains('Content') | Should -BeFalse
    $Saved.Contains('OutputPath') | Should -BeFalse
    $Saved.Baseline.Identity.RepositoryId | Should -Match '^sha256:[0-9a-f]{64}$'
    ($Saved | ConvertTo-Json -Depth 12) | Should -Not -Match 'host-private'
  }
}
