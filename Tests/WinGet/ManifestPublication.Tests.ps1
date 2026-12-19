# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin Task.Package
  Import-Module (Join-Path $PSScriptRoot '../../Plugins/WinGet.Publication/WinGet.Publication.psm1') -Force
  Import-Module (Join-Path $PSScriptRoot '../../Plugins/WinGet.Repository.Local/Libraries/WinGet/WinGetLocalManifestRepository.psm1') -Global -ErrorAction Stop
  Import-Module (Join-Path $PSScriptRoot '../../Plugins/WinGet.Repository.GitHub/WinGet.Repository.GitHub.psm1') -Global -ErrorAction Stop
  Import-Module (Join-Path $PSScriptRoot '../../Plugins/WinGet.Repository.ReadChain/WinGet.Repository.ReadChain.psm1') -Global -ErrorAction Stop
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
    $Target.Identity.Owner = 'other-owner'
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
    $Task | Add-Member NoteProperty Path $TestDrive -Force
    $Task | Add-Member NoteProperty ScriptPath (Join-Path $TestDrive 'Script.ps1') -Force
    $Task | Add-Member NoteProperty TaskData $null -Force
    $Script:ReceiptData = [ordered]@{}
    Mock Get-DumplingsTaskData -ModuleName WinGet.Publication { $Script:ReceiptData }
    Mock Save-DumplingsTaskData -ModuleName WinGet.Publication {}
    $Receipt = Invoke-WinGetManifestPublication -Publication $Publication -Task $Task -Dry
    $Receipt.OutputPath = "$TestDrive/host-private/output"
    $Receipt.Baseline = @{ Identity = @{ Kind = 'Local'; RepositoryId = "$TestDrive/host-private"; Path = "$TestDrive/host-private"; ManifestPath = 'fonts' }; FileHashes = @{ 'Example.Package.yaml' = 'A' * 64 } }

    # Unfinished receipt retains sanitized Baseline fingerprint without private host paths
    $Unfinished = Copy-Object $Receipt
    $Unfinished.Status = 'Prepared'
    Save-WinGetPublicationReceipt -Task $Task -Receipt $Unfinished
    $SavedUnfinished = @($Script:ReceiptData.Publications.Values)[0]
    $SavedUnfinished.Contains('Content') | Should -BeFalse
    $SavedUnfinished.Contains('OutputPath') | Should -BeFalse
    $SavedUnfinished.Baseline.Identity.RepositoryId | Should -Match '^sha256:[0-9a-f]{64}$'
    ($SavedUnfinished | ConvertTo-Json -Depth 12) | Should -Not -Match 'host-private'

    # Settled receipt slims Baseline/Deletions/RemovalReason and keeps canonical Writer/Destination without private host paths
    $Script:ReceiptData = [ordered]@{}
    $Receipt.Status = 'Submitted'
    Save-WinGetPublicationReceipt -Task $Task -Receipt $Receipt
    $Saved = @($Script:ReceiptData.Publications.Values)[0]
    $Saved.Contains('Content') | Should -BeFalse
    $Saved.Contains('OutputPath') | Should -BeFalse
    $Saved.Contains('Baseline') | Should -BeFalse
    $Saved.Contains('Deletions') | Should -BeFalse
    $Saved.Contains('RemovalReason') | Should -BeFalse
    $Saved.Writer.Contains('Owner') | Should -BeFalse
    $Saved.Writer.Contains('ManifestPath') | Should -BeTrue
    ($Saved | ConvertTo-Json -Depth 12) | Should -Not -Match 'host-private'
    # In-memory returned receipt remains intact and unmutated
    $Receipt.Contains('Baseline') | Should -BeTrue
  }

  It 'performs zero POST or PATCH mutations during -Dry even through a real ReadChain with SyncUpstream: true and valid token' {
    $MissingLocal = Join-Path $TestDrive 'missing-winget-pkgs'
    $Cred = [pscustomobject]@{}
    $Cred | Add-Member ScriptMethod GetToken { ConvertTo-SecureString 'synthetic-dry-token' -AsPlainText -Force }
    $Attempts = [Collections.Concurrent.ConcurrentDictionary[string, object]]::new([StringComparer]::Ordinal)

    $Local = & (Get-Module WinGetLocalManifestRepository) { param($p) [WinGetLocalRepositoryReader]::new(@{ Path = $p; ManifestPath = 'manifests' }, $p) } $MissingLocal
    $GhClient = & (Get-Module WinGet.Repository.GitHub) { param($c, $a) [WinGetGitHubRepositoryClient]::new(@{ Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests'; SyncUpstream = $true }, $c, $a) } $Cred $Attempts
    $GhReader = & (Get-Module WinGet.Repository.GitHub) { param($cl) [WinGetGitHubRepositoryReader]::new($cl) } $GhClient
    $Chain = & (Get-Module WinGet.Repository.ReadChain) {
      param($a, $b)
      [WinGetRepositoryReadChain]::new(@($a, $b), @{ ListingMode = 'FirstFound'; FallbackOn = @('MissingLocalRoot', 'PackageNotFound', 'VersionNotFound') })
    } $Local $GhReader

    try {
      $Script:DryMutations = [Collections.Generic.List[string]]::new()
      Mock -ModuleName Network.GitHub Initialize-GitHubApiRequest { throw 'Real GitHub transport is disabled in manifest publication tests.' }
      $DryReply = {
        param($Uri, $Method)
        if ($Method -cin 'Post', 'Patch', 'Put', 'Delete') {
          $Script:DryMutations.Add("$Method $Uri")
          throw "Mutation forbidden during dry run: $Method $Uri"
        }
        if ($Uri -eq 'https://api.github.com/repos/SpecterShell/winget-pkgs') {
          return [pscustomobject]@{ id = 101; full_name = 'SpecterShell/winget-pkgs'; fork = $true; parent = [pscustomobject]@{ id = 202; full_name = 'microsoft/winget-pkgs'; owner = [pscustomobject]@{ login = 'microsoft' } } }
        }
        if ($Uri -like 'https://api.github.com/repos/SpecterShell/winget-pkgs/commits/*') {
          return [pscustomobject]@{ sha = ('1' * 40); commit = [pscustomobject]@{ tree = [pscustomobject]@{ sha = ('2' * 40) } } }
        }
        if ($Uri -eq "https://api.github.com/repos/SpecterShell/winget-pkgs/git/trees/$('2' * 40)") {
          return [pscustomobject]@{ truncated = $false; tree = @([pscustomobject]@{ path = 'manifests'; type = 'tree'; sha = ('3' * 40); mode = '040000' }) }
        }
        if ($Uri -like 'https://api.github.com/repos/SpecterShell/winget-pkgs/git/trees/*') {
          return [pscustomobject]@{ truncated = $false; tree = @() }
        }
        throw "Unexpected call: $Method $Uri"
      }
      Mock Invoke-GitHubApi $DryReply
      Mock -ModuleName WinGet.Repository.GitHub Invoke-GitHubApi $DryReply
      Mock -ModuleName WinGet.Publication Invoke-GitHubApi $DryReply

      $Publication.Reader = $Chain
      $LoggedLines = [Collections.Generic.List[string]]::new()
      {
        Invoke-WinGetManifestPublication -Publication $Publication -Task $Task -Dry -Logger {
          param($Msg, $Level)
          $LoggedLines.Add("[$Level] $Msg")
          'noisy-stdout-must-not-leak'
        }
      } | Should -Throw '*Local(missing-winget-pkgs)=MissingLocalRoot -> GitHub(SpecterShell/winget-pkgs@master)=PackageNotFound*'
      $Script:DryMutations.Count | Should -Be 0
      ($LoggedLines -join "`n") | Should -Match 'WinGet baseline resolution'
    } finally {
      $Chain.Dispose()
      $GhClient.Dispose()
      $Local.Dispose()
    }
  }
}
