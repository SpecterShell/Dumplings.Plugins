# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin Task.Package
  Import-Module (Join-Path $PSScriptRoot '../../Plugins/WinGet.Publication/WinGet.Publication.psm1') -Force
  function New-PolicyRepository {
    $Service = [pscustomobject]@{ Calls = [Collections.Generic.List[object]]::new(); Pulls = @(); FailCompare = $false; FailRemoval = $false; Unchanged = $false; FailPr = $false; Plans = @{} }
    $Service | Add-Member ScriptMethod GetIdentity { @{ Kind = 'GitHub'; RepositoryId = 10; Owner = 'writer'; Repository = 'packages'; ManifestPath = 'manifests' } }
    $Service | Add-Member ScriptMethod GetVersions { param($Id) @{ Status = 'Found'; Versions = @('1.0') } }
    $Service | Add-Member ScriptMethod ReadManifests { param($Id, $Version) @{ Status = 'Found'; Documents = @{ Version = 'old'; Locale = @{} }; Provenance = @{} } }
    $Service | Add-Member ScriptMethod ReadManifestsAt { param($Id, $Version, $Sha) @{ Status = 'Found'; Documents = @{ Version = 'old'; Locale = @{} } } }
    $Service | Add-Member ScriptMethod GetHead {
      param($Ref)
      foreach ($P in @($this.Pulls)) {
        if ($null -ne $P -and $P.head -and $P.head.ref -ceq $Ref -and $P.head.sha) { return @{ Sha = $P.head.sha } }
      }
      @{ Sha = ('a' * 40) }
    }
    $Service | Add-Member ScriptMethod GetAuthenticatedUser { @{ login = 'token-user' } }
    $Service | Add-Member ScriptMethod FindPackagePullRequests { param($Id, $Version, $Limit) $this.Pulls }
    $Service | Add-Member ScriptMethod GetPullRequest { param($Number) $this.Pulls.Where({ $_.number -eq $Number })[0] }
    $Service | Add-Member ScriptMethod GetPullRequestFiles { param($Number) if ($this.FailCompare) { throw 'files API unavailable' }; $this.GetPullRequest($Number).Files }
    $Service | Add-Member ScriptMethod ReadPullRequestManifests { param($Number, $Id, $Version) if ($this.FailCompare) { throw 'content API unavailable' }; @{ Status = 'Found'; Documents = @{ Version = 'new'; Installer = 'installer'; Locale = @{ 'en-US' = 'locale' } }; Provenance = @{ HeadSha = ('b' * 40) } } }
    $Service | Add-Member ScriptMethod ReadVersionFiles { param($Id, $Version, $Sha) if ($this.FailRemoval) { throw 'removal API unavailable' }; @("manifests/e/Example/Package/$Version/Example.Package.yaml", "manifests/e/Example/Package/$Version/Example.Package.installer.yaml", "manifests/e/Example/Package/$Version/Example.Package.locale.en-US.yaml") }
    $Service | Add-Member ScriptMethod CreateBranch { param($Branch, $Sha) $this.Calls.Add(@{ Kind = 'branch'; Branch = $Branch }) }
    $Service | Add-Member ScriptMethod Commit {
      param($Branch, $Sha, $Changes)
      $this.Calls.Add(@{ Kind = 'commit'; Branch = $Branch; Expected = $Sha; Changes = $Changes })
      $this.Plans[$Branch] = Copy-Object $Changes
      if ($this.Unchanged) { return $Sha }
      $NewSha = 'c' * 40
      foreach ($P in @($this.Pulls)) {
        if ($null -ne $P -and $P.head -and $P.head.ref -ceq $Branch) { $P.head.sha = $NewSha }
      }
      return $NewSha
    }
    $Service | Add-Member ScriptMethod GetPlanCommit { param($Branch, $Changes) $this.Calls.Add(@{ Kind = 'recover' }); if (!(Test-ObjectValueEqual $this.Plans[$Branch] $Changes)) { throw 'different full delta' }; 'c' * 40 }
    $Service | Add-Member ScriptMethod OpenPullRequest { param($Plan) $this.Calls.Add(@{ Kind = 'pr' }); if ($this.FailPr) { throw 'lost PR response' }; @{ number = 99; html_url = 'https://github.com/upstream/packages/pull/99'; merged = $false } }
    $Service | Add-Member ScriptMethod ClosePullRequest { param($Number) $this.Calls.Add(@{ Kind = 'close'; Number = $Number }) }
    $Service | Add-Member ScriptMethod SetPullRequestTitle {
      param($Number, $Title)
      $this.Calls.Add(@{ Kind = 'title'; Number = $Number })
      foreach ($P in @($this.Pulls)) {
        if ($null -ne $P -and $P.number -eq $Number) { $P['title'] = $Title }
      }
    }
    return $Service
  }
  function New-PolicyPullRequest {
    param([int]$Number = 42, [string]$Author = 'token-user')
    @{ number = $Number; state = 'open'; draft = $false; merged = $false; user = @{ login = $Author }; html_url = "https://github.com/upstream/packages/pull/$Number"; head = @{ ref = 'topic'; sha = ('b' * 40); repo = @{ id = 10 } }; base = @{ ref = 'main'; sha = ('a' * 40); repo = @{ id = 10 } }; Files = @('Example.Package.yaml', 'Example.Package.installer.yaml', 'Example.Package.locale.en-US.yaml') | ForEach-Object { @{ filename = "manifests/e/Example/Package/2.0/$_"; status = 'added' } } }
  }
}

Describe 'Publication policy transaction ordering' -Tag Unit, Offline {
  BeforeEach {
    $Repository = New-PolicyRepository
    $Publication = [pscustomobject]@{ Id = 'official'; Writer = $Repository; PullRequest = $Repository; Reader = $Repository; Config = @{ Mode = 'PullRequest'; BaseRef = 'main' } }
    $Task = [pscustomobject]@{ Name = 'Example.Package'; Config = @{ WinGetIdentifier = 'Example.Package' }; CurrentState = @{ Version = '2.0'; Installer = @(); Locale = @() }; InstallerFiles = @{}; SnapshotId = '7' }
    $Global:DumplingsStorage = @{}
    Mock ConvertFrom-WinGetManifestYaml -ModuleName WinGet.Publication { @{ PackageIdentifier = 'Example.Package'; PackageVersion = '1.0'; Installers = @(@{ InstallerUrl = 'https://example.test/old.exe' }) } }
    Mock ConvertFrom-WinGetManifestYaml -ModuleName WinGetPublicationPolicy { @{ PackageIdentifier = 'Example.Package'; PackageVersion = '1.0'; Installers = @(@{ InstallerUrl = 'https://example.test/old.exe' }) } }
    Mock New-WinGetPublicationManifest -ModuleName WinGet.Publication { @{ PackageIdentifier = 'Example.Package'; PackageVersion = '2.0'; Installers = @(@{ InstallerUrl = 'https://example.test/new.exe' }) } }
    Mock Get-WinGetManifestValidationResult -ModuleName WinGet.Publication { @{ IsValid = $true } }
    Mock ConvertTo-WinGetManifestYaml -ModuleName WinGet.Publication { @{ Version = 'new'; Installer = 'installer'; Locale = @{ 'en-US' = 'locale' } } }
  }

  It 'reuses an identical self PR without writes and preserves its validation' {
    $Repository.Pulls = @(New-PolicyPullRequest)
    $Result = Invoke-WinGetManifestPublication $Publication $Task
    $Result.Status | Should -BeExactly ExistingPullRequest
    $Result.PullRequestNumber | Should -Be 42
    $Repository.Calls.Count | Should -Be 0
  }

  It 'blocks another author by default but allows an explicit empty blocking list' {
    $Repository.Pulls = @(New-PolicyPullRequest -Author 'someone')
    (Invoke-WinGetManifestPublication $Publication $Task).Status | Should -BeExactly BlockedByPullRequest
    $Repository.Calls.Count | Should -Be 0
    $Publication.Config.BlockingAuthors = @()
    (Invoke-WinGetManifestPublication $Publication $Task).Status | Should -BeExactly Submitted
    @($Repository.Calls | Where-Object Kind -EQ close).Count | Should -Be 0
  }

  It 'continues after comparison failure without closing the unverified PR' {
    $Repository.Pulls = @(New-PolicyPullRequest)
    $Repository.FailCompare = $true
    (Invoke-WinGetManifestPublication $Publication $Task).Status | Should -BeExactly Submitted
    @($Repository.Calls | Where-Object Kind -EQ close).Count | Should -Be 0
  }

  It 'closes a changed self PR once and only after a new PR exists' {
    $Pull = New-PolicyPullRequest
    $Pull.Files += @{ filename = 'manifests/e/Example/Package/2.0/Example.Package.locale.fr-FR.yaml'; status = 'added' }
    $Repository.Pulls = @($Pull)
    $Result = Invoke-WinGetManifestPublication $Publication $Task
    $Result.Status | Should -BeExactly Submitted
    $Repository.Calls[-2].Kind | Should -BeExactly pr
    $Repository.Calls[-1].Kind | Should -BeExactly close
    @($Repository.Calls | Where-Object Kind -EQ close).Count | Should -Be 1
  }

  It 'never closes mixed-package PRs or other versions without a removal policy' {
    $Pull = New-PolicyPullRequest
    $Pull.Files += @{ filename = 'README.md'; status = 'modified' }
    $Repository.Pulls = @($Pull)
    $null = Invoke-WinGetManifestPublication $Publication $Task
    @($Repository.Calls | Where-Object Kind -EQ close).Count | Should -Be 0
  }

  It 'adds explicit complete version removal to the same commit transaction' {
    $Publication.Config.RemoveLastVersion = $true
    $Result = Invoke-WinGetManifestPublication $Publication $Task
    $Commit = @($Repository.Calls | Where-Object Kind -EQ commit)[0]
    $Commit.Changes.Deletions.Count | Should -Be 3
    $Commit.Changes.Additions.Count | Should -Be 3
    $Result.SnapshotId | Should -BeExactly '7'
    $Result.SourceVersion | Should -BeExactly '2.0'
  }

  It 'aborts explicit removal failures before branch creation' {
    $Publication.Config.RemoveLastVersion = $true
    $Repository.FailRemoval = $true
    { Invoke-WinGetManifestPublication $Publication $Task } | Should -Throw '*removal API unavailable*'
    $Repository.Calls.Count | Should -Be 0
  }

  It 'omits failed inferred removals while still publishing' {
    Mock New-WinGetPublicationManifest -ModuleName WinGet.Publication { @{ PackageIdentifier = 'Example.Package'; PackageVersion = '2.0'; Installers = @(@{ InstallerUrl = 'https://example.test/old.exe' }) } }
    $Repository.FailRemoval = $true
    (Invoke-WinGetManifestPublication $Publication $Task).Status | Should -BeExactly Submitted
    @($Repository.Calls | Where-Object Kind -EQ commit)[0].Changes.Deletions.Count | Should -Be 0
  }

  It 'plans explicit removals in dry mode without writes' {
    $Publication.Config.RemoveLastVersion = $true
    (Invoke-WinGetManifestPublication $Publication $Task -Dry).Deletions.Count | Should -Be 3
    $Repository.Calls.Count | Should -Be 0
  }

  It 'does not open a PR or close prior work for a no-change commit' {
    $Repository.Unchanged = $true
    (Invoke-WinGetManifestPublication $Publication $Task).Status | Should -BeExactly Unchanged
    @($Repository.Calls | Where-Object { $_.Kind -in 'pr', 'close' }).Count | Should -Be 0
  }

  It 'uses a trusted pending baseline only after typed package absence' {
    $Repository | Add-Member ScriptMethod GetVersions { param($Id) @{ Status = 'PackageNotFound'; Versions = @() } } -Force
    $Publication.Config.PendingPackage = @{ Enabled = $true; Action = 'NewPullRequest'; TrustedAuthors = @('trusted') }
    $Script:PendingReference = [pscustomobject]@{ Manifest = @{ PackageIdentifier = 'Example.Package'; PackageVersion = '1.5' }; PullRequest = @{ number = 42 }; HeadSha = ('b' * 40); RemovedPaths = @() }
    Mock Find-WinGetPublicationReference -ModuleName WinGet.Publication { $Script:PendingReference }
    $Result = Invoke-WinGetManifestPublication $Publication $Task -Dry
    $Result.Baseline.PullRequestNumber | Should -Be 42
    Should -Invoke New-WinGetPublicationManifest -ModuleName WinGet.Publication -Times 1 -ParameterFilter { $Manifest.PackageVersion -ceq '1.5' }
    $Repository.Calls.Count | Should -Be 0
  }

  It 'does not treat a transport failure as missing-package fallback' {
    $Repository | Add-Member ScriptMethod GetVersions { param($Id) throw 'network failure' } -Force
    $Publication.Config.PendingPackage = @{ Enabled = $true; TrustedAuthors = @('trusted') }
    Mock Find-WinGetPublicationReference -ModuleName WinGet.Publication { throw 'must not query pending fallback' }
    { Invoke-WinGetManifestPublication $Publication $Task } | Should -Throw '*network failure*'
    Should -Invoke Find-WinGetPublicationReference -ModuleName WinGet.Publication -Times 0
  }

  It 'updates a selected trusted PR with its captured expected head' {
    $Pull = New-PolicyPullRequest -Author 'trusted'
    $Repository.Pulls = @($Pull)
    $Publication.Config.ExistingPackage = @{ Action = 'UpdatePullRequest'; TrustedAuthors = @('trusted') }
    $Script:PendingReference = [pscustomobject]@{ Manifest = @{ PackageIdentifier = 'Example.Package'; PackageVersion = '1.5' }; PullRequest = $Pull; HeadSha = ('b' * 40); RemovedPaths = @(); Paths = @('manifests/e/Example/Package/1.5/Example.Package.yaml') }
    Mock Find-WinGetPublicationReference -ModuleName WinGet.Publication { $Script:PendingReference }
    $Result = Invoke-WinGetManifestPublication $Publication $Task
    $Result.Status | Should -BeExactly UpdatedPullRequest
    $Commit = @($Repository.Calls | Where-Object Kind -EQ commit)[0]
    $Commit.Branch | Should -BeExactly topic
    $Commit.Expected | Should -BeExactly ('b' * 40)
    $Commit.Changes.Deletions | Should -Contain 'manifests/e/Example/Package/1.5/Example.Package.yaml'
    @($Repository.Calls | Where-Object Kind -EQ branch).Count | Should -Be 0
  }

  It 'refuses an in-place update when the PR belongs to a different fork' {
    $Pull = New-PolicyPullRequest -Author 'trusted'
    $Pull.head.repo.id = 11
    $Repository.Pulls = @($Pull)
    $Publication.Config.ExistingPackage = @{ Action = 'UpdatePullRequest'; TrustedAuthors = @('trusted') }
    $Script:PendingReference = [pscustomobject]@{ Manifest = @{ PackageIdentifier = 'Example.Package'; PackageVersion = '1.5' }; PullRequest = $Pull; HeadSha = ('b' * 40); RemovedPaths = @(); Paths = @() }
    Mock Find-WinGetPublicationReference -ModuleName WinGet.Publication { $Script:PendingReference }
    { Invoke-WinGetManifestPublication $Publication $Task } | Should -Throw '*configured writer*'
    $Repository.Calls.Count | Should -Be 0
  }

  It 'keeps a published baseline intact when projection mutates its input' {
    Mock New-WinGetPublicationManifest -ModuleName WinGet.Publication {
      $Manifest.PackageVersion = '2.0'
      $Manifest.Installers[0].InstallerUrl = 'https://example.test/new.exe'
      $Manifest
    }
    $Publication.Config.RemoveLastVersion = $true
    $Result = Invoke-WinGetManifestPublication $Publication $Task -Dry
    $Result.Deletions | Should -Contain 'manifests/e/Example/Package/1.0/Example.Package.yaml'
  }

  It 'retains historical receipts while superseding confirmed content within one snapshot' {
    $Task.Config.StateFormat = 2
    $Task | Add-Member NoteProperty Path $TestDrive -Force
    $Task | Add-Member NoteProperty ScriptPath (Join-Path $TestDrive 'Script.ps1') -Force
    $Task | Add-Member NoteProperty TaskData $null -Force
    $Global:DumplingsPreference = @{ EnableWrite = $true }
    $Script:SavedData = [ordered]@{}
    Mock Get-DumplingsTaskData -ModuleName WinGet.Publication { $Script:SavedData }
    Mock Save-DumplingsTaskData -ModuleName WinGet.Publication {}
    $Receipt = Invoke-WinGetManifestPublication $Publication $Task -Dry
    $Receipt.Status = 'Submitted'
    Save-WinGetPublicationReceipt $Task $Receipt
    $Receipt.SnapshotId = '8'
    Save-WinGetPublicationReceipt $Task $Receipt
    $Script:SavedData.Publications.Count | Should -Be 2
    $Receipt.ContentHash = 'f' * 64
    Save-WinGetPublicationReceipt $Task $Receipt
    $Script:SavedData.Publications.Count | Should -Be 2
    @($Script:SavedData.Publications.Values | Where-Object SnapshotId -EQ 7).Count | Should -Be 1
    @($Script:SavedData.Publications.Values | Where-Object ContentHash -CEQ ('f' * 64)).Count | Should -Be 1
  }

  It 'does not recover deletions from a superseded removal policy' {
    $Task.Config.StateFormat = 2
    $Task | Add-Member NoteProperty Path $TestDrive -Force
    $Task | Add-Member NoteProperty ScriptPath (Join-Path $TestDrive 'Script.ps1') -Force
    $Task | Add-Member NoteProperty TaskData $null -Force
    $Global:DumplingsPreference = @{ EnableWrite = $true }
    $Script:SavedData = [ordered]@{}
    Mock Get-DumplingsTaskData -ModuleName WinGet.Publication { $Script:SavedData }
    Mock Save-DumplingsTaskData -ModuleName WinGet.Publication {}
    $Publication.Config.RemoveLastVersion = $true
    $Repository.FailPr = $true
    { Invoke-WinGetManifestPublication $Publication $Task } | Should -Throw '*lost PR response*'
    $Publication.Config.RemoveLastVersion = $false
    $Repository.FailPr = $false
    (Invoke-WinGetManifestPublication $Publication $Task).Status | Should -BeExactly Submitted
    $Commits = @($Repository.Calls | Where-Object Kind -EQ commit)
    $Commits.Count | Should -Be 2
    $Commits[0].Branch | Should -Not -BeExactly $Commits[1].Branch
    $Commits[0].Changes.Deletions.Count | Should -Be 3
    $Commits[1].Changes.Deletions.Count | Should -Be 0
    @($Repository.Calls | Where-Object Kind -EQ recover).Count | Should -Be 0
  }

  It 'verifies the full delta before recovering a previously committed PR attempt' {
    $Task.Config.StateFormat = 2
    $Task | Add-Member NoteProperty Path $TestDrive -Force
    $Task | Add-Member NoteProperty ScriptPath (Join-Path $TestDrive 'Script.ps1') -Force
    $Task | Add-Member NoteProperty TaskData $null -Force
    $Global:DumplingsPreference = @{ EnableWrite = $true }
    $Script:SavedData = [ordered]@{}
    Mock Get-DumplingsTaskData -ModuleName WinGet.Publication { $Script:SavedData }
    Mock Save-DumplingsTaskData -ModuleName WinGet.Publication {}
    $Repository.FailPr = $true
    { Invoke-WinGetManifestPublication $Publication $Task } | Should -Throw '*lost PR response*'
    $Repository.FailPr = $false
    (Invoke-WinGetManifestPublication $Publication $Task).Status | Should -BeExactly Submitted
    @($Repository.Calls | Where-Object Kind -EQ commit).Count | Should -Be 1
    @($Repository.Calls | Where-Object Kind -EQ recover).Count | Should -Be 1
  }

  It 'keeps a newer self PR open when replacing an older release' {
    $Pull = New-PolicyPullRequest
    foreach ($File in $Pull.Files) { $File.filename = $File.filename.Replace('/2.0/', '/3.0/') }
    $Repository.Pulls = @($Pull)
    $Publication.Config.RemoveLastVersion = $true
    $null = Invoke-WinGetManifestPublication $Publication $Task
    @($Repository.Calls | Where-Object Kind -EQ close).Count | Should -Be 0
  }

  It 'rejects conflicting published removals rather than deleting two versions' {
    Mock ConvertFrom-WinGetManifestYaml -ModuleName WinGet.Publication { @{ PackageIdentifier = 'Example.Package'; PackageVersion = '2.0'; Installers = @(@{ InstallerUrl = 'https://example.test/old.exe' }) } }
    Mock ConvertFrom-WinGetManifestYaml -ModuleName WinGetPublicationPolicy { @{ PackageIdentifier = 'Example.Package'; PackageVersion = '2.0'; Installers = @(@{ InstallerUrl = 'https://example.test/old.exe' }) } }
    Mock New-WinGetPublicationManifest -ModuleName WinGet.Publication { @{ PackageIdentifier = 'Example.Package'; PackageVersion = '3.0'; Installers = @() } }
    $Script:PendingReference = [pscustomobject]@{ Manifest = @{ PackageIdentifier = 'Example.Package'; PackageVersion = '2.5' }; PackageVersion = '2.5'; PullRequest = @{ number = 42 }; HeadSha = ('b' * 40); RemovedPaths = @('manifests/e/Example/Package/1.0/Example.Package.yaml', 'manifests/e/Example/Package/1.0/Example.Package.installer.yaml', 'manifests/e/Example/Package/1.0/Example.Package.locale.en-US.yaml'); RemovedPackageVersion = '1.0' }
    Mock Find-WinGetPublicationReference -ModuleName WinGet.Publication { $Script:PendingReference }
    $Task.CurrentState.Version = '3.0'
    $Publication.Config.ExistingPackage = @{ Action = 'UpdatePullRequest'; TrustedAuthors = @('trusted') }
    $Publication.Config.RemoveLastVersion = $true
    { Invoke-WinGetManifestPublication $Publication $Task -Dry } | Should -Throw '*different versions*'
    $Repository.Calls.Count | Should -Be 0
  }

  It 'records an in-place commit before reporting a failed title update' {
    $Pull = New-PolicyPullRequest -Author 'trusted'
    $Repository.Pulls = @($Pull)
    $Repository | Add-Member ScriptMethod SetPullRequestTitle { param($Number, $Title) throw 'title permission denied' } -Force
    $Publication.Config.ExistingPackage = @{ Action = 'UpdatePullRequest'; TrustedAuthors = @('trusted') }
    $Script:PendingReference = [pscustomobject]@{ Manifest = @{ PackageIdentifier = 'Example.Package'; PackageVersion = '1.5' }; PackageVersion = '1.5'; PullRequest = $Pull; HeadSha = ('b' * 40); RemovedPaths = @(); Paths = @('manifests/e/Example/Package/1.5/Example.Package.yaml') }
    Mock Find-WinGetPublicationReference -ModuleName WinGet.Publication { $Script:PendingReference }
    $Task.Config.StateFormat = 2
    $Task | Add-Member NoteProperty Path $TestDrive -Force
    $Task | Add-Member NoteProperty ScriptPath (Join-Path $TestDrive 'Script.ps1') -Force
    $Task | Add-Member NoteProperty TaskData $null -Force
    $Global:DumplingsPreference = @{ EnableWrite = $true }
    $Script:SavedData = [ordered]@{}
    Mock Get-DumplingsTaskData -ModuleName WinGet.Publication { $Script:SavedData }
    Mock Save-DumplingsTaskData -ModuleName WinGet.Publication {}
    { Invoke-WinGetManifestPublication $Publication $Task } | Should -Throw '*reached PR #42*title*'
    $Saved = @($Script:SavedData.Publications.Values)[0]
    $Saved.Status | Should -BeExactly AwaitingTitle
    $Saved.Commit | Should -BeExactly ('c' * 40)
    $Saved.PullRequestNumber | Should -Be 42
    @($Repository.Calls | Where-Object Kind -EQ commit).Count | Should -Be 1
  }

  It 'does not create or replace a PR when the latest target already contains the full plan' {
    $Repository | Add-Member ScriptMethod IsPlanApplied { param($Ref, $Changes) $this.Calls.Add(@{ Kind = 'compare-target' }); $true }
    (Invoke-WinGetManifestPublication $Publication $Task).Status | Should -BeExactly Unchanged
    $Repository.Calls[-1].Kind | Should -BeExactly compare-target
    @($Repository.Calls | Where-Object { $_.Kind -in 'pr', 'close' }).Count | Should -Be 0
  }

  It 'continues PR submission after an unavailable final target comparison' {
    $Repository | Add-Member ScriptMethod IsPlanApplied { param($Ref, $Changes) throw 'temporary target comparison failure' }
    (Invoke-WinGetManifestPublication $Publication $Task).Status | Should -BeExactly Submitted
    @($Repository.Calls | Where-Object Kind -EQ pr).Count | Should -Be 1
  }
}
