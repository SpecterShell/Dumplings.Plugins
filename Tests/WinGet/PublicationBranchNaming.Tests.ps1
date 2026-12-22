#Requires -Version 7.6
# SPDX-License-Identifier: Apache-2.0

Describe 'WinGet.Publication Git branch name normalization and recovery' -Tag 'Unit' {
  BeforeAll {
    $Script:PluginsRoot = (Resolve-Path (Join-Path $PSScriptRoot '../..')).ProviderPath
    . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin @('Task.Package')
    Import-Module (Join-Path $Script:PluginsRoot 'Plugins/Credentials.Token/Credentials.Token.psm1') -Global -Force
    Import-Module (Join-Path $Script:PluginsRoot 'Plugins/WinGet.Repository.GitHub/Libraries/WinGet.GitHubBranchTransport.psm1') -Global -Force
    $Script:GitHubRepoModule = Import-Module (Join-Path $Script:PluginsRoot 'Plugins/WinGet.Repository.GitHub/WinGet.Repository.GitHub.psm1') -Global -Force -PassThru
    $Script:PublicationModule = Import-Module (Join-Path $Script:PluginsRoot 'Plugins/WinGet.Publication/WinGet.Publication.psm1') -Force -PassThru

    $Script:DummyTokenProvider = [pscustomobject]@{}
    $Script:DummyTokenProvider | Add-Member ScriptMethod GetToken {
      $Secure = [securestring]::new()
      foreach ($Ch in 'dummy-token'.ToCharArray()) { $Secure.AppendChar($Ch) }
      $Secure.MakeReadOnly()
      return $Secure
    }
    $Script:GitHubClientForAssertRef = & $Script:GitHubRepoModule {
      param($Provider)
      $Attempts = [Collections.Concurrent.ConcurrentDictionary[string, object]]::new([StringComparer]::Ordinal)
      [WinGetGitHubRepositoryClient]::new(@{
          Owner        = 'SpecterShell'
          Repository   = 'winget-pkgs'
          Ref          = 'master'
          ManifestPath = 'manifests'
        }, $Provider, $Attempts)
    } $Script:DummyTokenProvider
    $Script:AssertRefMethod = $Script:GitHubClientForAssertRef.GetType().GetMethod(
      'AssertRef',
      [Reflection.BindingFlags]'Instance,Public'
    )

    function Script:Assert-TestGitHubRef {
      param ([Parameter(Mandatory)][string]$Reference)
      try {
        $null = $Script:AssertRefMethod.Invoke($Script:GitHubClientForAssertRef, @([string]$Reference))
      } catch [Reflection.TargetInvocationException] {
        throw $_.Exception.InnerException
      }
    }

    function Script:New-BranchTestManifestAdditionMap {
      param (
        [string]$Identifier = 'Zoom.Zoom.EXE',
        [string]$Version = '7.3.0 (55563)'
      )
      $BasePath = "manifests/$($Identifier.Substring(0, 1).ToLowerInvariant())/$($Identifier.Replace('.', '/'))/$Version"
      $VerText = "PackageIdentifier: $Identifier`nPackageVersion: $Version`nDefaultLocale: en-US`nManifestType: version`nManifestVersion: 1.28.0`n"
      $InstText = "PackageIdentifier: $Identifier`nPackageVersion: $Version`nInstallerType: exe`nInstallers:`n- Architecture: x64`n  InstallerUrl: https://zoom.us/client/7.3.0.55563/ZoomInstallerFull.exe`n  InstallerSha256: $('A' * 64)`nManifestType: installer`nManifestVersion: 1.28.0`n"
      $LocText = "PackageIdentifier: $Identifier`nPackageVersion: $Version`nPackageLocale: en-US`nPublisher: Zoom`nPackageName: Zoom Workplace`nLicense: Proprietary`nShortDescription: Zoom`nManifestType: defaultLocale`nManifestVersion: 1.28.0`n"
      return [ordered]@{
        "$BasePath/$Identifier.yaml"              = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($VerText))
        "$BasePath/$Identifier.installer.yaml"    = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($InstText))
        "$BasePath/$Identifier.locale.en-US.yaml" = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($LocText))
      }
    }

    function Script:New-BranchTestManifestDocumentSet {
      param (
        [string]$Identifier = 'Zoom.Zoom.EXE',
        [string]$Version = '7.2.5 (51704)',
        [string]$InstallerUrl = 'https://zoom.us/old.exe',
        [string]$Sha256 = ('B' * 64)
      )
      return [ordered]@{
        Version   = "PackageIdentifier: $Identifier`nPackageVersion: $Version`nDefaultLocale: en-US`nManifestType: version`nManifestVersion: 1.28.0`n"
        Installer = "PackageIdentifier: $Identifier`nPackageVersion: $Version`nInstallerType: exe`nInstallers:`n- Architecture: x64`n  InstallerUrl: $InstallerUrl`n  InstallerSha256: $Sha256`nManifestType: installer`nManifestVersion: 1.28.0`n"
        Locale    = [ordered]@{
          'en-US' = "PackageIdentifier: $Identifier`nPackageVersion: $Version`nPackageLocale: en-US`nPublisher: TestPublisher`nPackageName: TestApp`nLicense: Proprietary`nShortDescription: Test package`nManifestType: defaultLocale`nManifestVersion: 1.28.0`n"
        }
      }
    }

    function Script:New-BranchResumeHarness {
      param (
        [string]$Mode = 'PullRequest',
        [long]$WriterRepoId = 395891736,
        [long]$TargetRepoId = 197275551,
        [string]$BaseSha = ('1' * 40),
        [string]$NewCommitSha = ('2' * 40),
        [scriptblock]$OnGetPlanCommit = $null,
        [scriptblock]$OnFindPullRequests = $null,
        [scriptblock]$OnCreateBranch = $null,
        [scriptblock]$OnCreateBranchFromTarget = $null,
        [scriptblock]$OnCommit = $null,
        [scriptblock]$OnOpenPullRequest = $null,
        [scriptblock]$OnReadVersionFiles = $null,
        [scriptblock]$OnReadManifestsAt = $null,
        [scriptblock]$OnGetHead = $null
      )

      $State = @{
        BaseSha                  = $BaseSha
        NewCommitSha             = $NewCommitSha
        ActionCalls              = [Collections.Generic.List[object]]::new()
        Logs                     = [Collections.Generic.List[string]]::new()
        OnGetPlanCommit          = $OnGetPlanCommit
        OnFindPullRequests       = $OnFindPullRequests
        OnCreateBranch           = $OnCreateBranch
        OnCreateBranchFromTarget = $OnCreateBranchFromTarget
        OnCommit                 = $OnCommit
        OnOpenPullRequest        = $OnOpenPullRequest
        OnReadVersionFiles       = $OnReadVersionFiles
        OnReadManifestsAt        = $OnReadManifestsAt
        OnGetHead                = $OnGetHead
      }

      $WriterIdentity = [ordered]@{
        Kind         = 'GitHub'
        RepositoryId = $WriterRepoId
        Owner        = 'SpecterShell'
        Repository   = 'winget-pkgs'
        Ref          = 'master'
        ManifestPath = 'manifests'
      }
      $TargetIdentity = [ordered]@{
        Kind         = 'GitHub'
        RepositoryId = $TargetRepoId
        Owner        = 'microsoft'
        Repository   = 'winget-pkgs'
        Ref          = 'master'
        ManifestPath = 'manifests'
      }

      $AssertRefClient = $Script:GitHubClientForAssertRef
      $AssertRefInvoke = $Script:AssertRefMethod
      $AssertRefCheck = {
        param([string]$RefValue)
        try { $null = $AssertRefInvoke.Invoke($AssertRefClient, @($RefValue)) }
        catch [Reflection.TargetInvocationException] { throw $_.Exception.InnerException }
      }.GetNewClosure()

      $Writer = [pscustomobject]@{}
      $Writer | Add-Member ScriptMethod GetIdentity { $WriterIdentity }.GetNewClosure()
      $Writer | Add-Member ScriptMethod GetDescriptor { $WriterIdentity }.GetNewClosure()
      $Writer | Add-Member ScriptMethod FastForward { param($ForkRef, $Target, $Sha, $BaseRef = 'master') 'Synced' }
      $Writer | Add-Member ScriptMethod GetHead {
        param($Ref)
        & $AssertRefCheck $Ref
        if ($null -ne $State.OnGetHead) { return (& $State.OnGetHead $Ref) }
        if ($Ref -ceq 'master') { return @{ Sha = $State.BaseSha; TreeSha = ('e' * 40) } }
        throw [InvalidOperationException]::new("GitHub API request GET https://api.github.com/repos/SpecterShell/winget-pkgs/git/ref/heads/$Ref failed: HTTP 404 Not Found | Not Found")
      }.GetNewClosure()
      $Writer | Add-Member ScriptMethod GetPlanCommit {
        param($Branch, $Changes)
        $State.ActionCalls.Add([ordered]@{ Kind = 'GetPlanCommit'; Branch = $Branch })
        & $AssertRefCheck $Branch
        if ($null -ne $State.OnGetPlanCommit) { return (& $State.OnGetPlanCommit $Branch $Changes) }
        throw [InvalidOperationException]::new("HTTP 404 Not Found: $Branch")
      }.GetNewClosure()
      $Writer | Add-Member ScriptMethod CreateBranch {
        param($Branch, $Sha)
        $State.ActionCalls.Add([ordered]@{ Kind = 'CreateBranch'; Branch = $Branch; Sha = $Sha })
        & $AssertRefCheck $Branch
        if ($null -ne $State.OnCreateBranch) { & $State.OnCreateBranch $Branch $Sha }
      }.GetNewClosure()
      if ($WriterRepoId -ne $TargetRepoId) {
        $Writer | Add-Member ScriptMethod CreateBranchFromTarget {
          param($Branch, $Sha, $Target, $BaseRef)
          $State.ActionCalls.Add([ordered]@{ Kind = 'CreateBranchFromTarget'; Branch = $Branch; Sha = $Sha; BaseRef = $BaseRef })
          & $AssertRefCheck $Branch
          if ($null -ne $State.OnCreateBranchFromTarget) { & $State.OnCreateBranchFromTarget $Branch $Sha $Target $BaseRef }
        }.GetNewClosure()
      }
      $Writer | Add-Member ScriptMethod Commit {
        param($Branch, $ExpectedSha, $Changes)
        $State.ActionCalls.Add([ordered]@{ Kind = 'Commit'; Branch = $Branch; ExpectedSha = $ExpectedSha })
        & $AssertRefCheck $Branch
        if ($null -ne $State.OnCommit) { return (& $State.OnCommit $Branch $ExpectedSha $Changes) }
        return $State.NewCommitSha
      }.GetNewClosure()

      $PullRequest = [pscustomobject]@{}
      $PullRequest | Add-Member ScriptMethod GetIdentity { $TargetIdentity }.GetNewClosure()
      $PullRequest | Add-Member ScriptMethod GetDescriptor { $TargetIdentity }.GetNewClosure()
      $PullRequest | Add-Member ScriptMethod GetHead {
        param($Ref)
        & $AssertRefCheck $Ref
        @{ Sha = $State.BaseSha; TreeSha = ('e' * 40) }
      }.GetNewClosure()
      $PullRequest | Add-Member ScriptMethod GetAuthenticatedUser { @{ login = 'spectobot'; id = 1001 } }
      $PullRequest | Add-Member ScriptMethod FindPullRequests {
        param($HeadOwner, $HeadBranch, $BaseRef)
        $State.ActionCalls.Add([ordered]@{ Kind = 'FindPullRequests'; Branch = $HeadBranch; BaseRef = $BaseRef })
        & $AssertRefCheck $HeadBranch
        if ($null -ne $State.OnFindPullRequests) { return (& $State.OnFindPullRequests $HeadOwner $HeadBranch $BaseRef) }
        @()
      }.GetNewClosure()
      $PullRequest | Add-Member ScriptMethod FindPackagePullRequests { param($Id, $Ver, $Limit, $Strict) @() }
      $PullRequest | Add-Member ScriptMethod IsPlanApplied { param($BaseRef, $Changes) $false }
      $PullRequest | Add-Member ScriptMethod ReadVersionFiles {
        param($Id, $Ver, $Rev)
        if ($null -ne $State.OnReadVersionFiles) { return (& $State.OnReadVersionFiles $Id $Ver $Rev) }
        @()
      }.GetNewClosure()
      $PullRequest | Add-Member ScriptMethod ReadManifestsAt {
        param($Id, $Ver, $Rev)
        if ($null -ne $State.OnReadManifestsAt) { return (& $State.OnReadManifestsAt $Id $Ver $Rev) }
        @{ Status = 'NotFound' }
      }.GetNewClosure()
      $PullRequest | Add-Member ScriptMethod OpenPullRequest {
        param($Req)
        $State.ActionCalls.Add([ordered]@{ Kind = 'OpenPullRequest'; Branch = $Req['HeadBranch']; Title = $Req['Title'] })
        & $AssertRefCheck $Req['HeadBranch']
        if ($null -ne $State.OnOpenPullRequest) { return (& $State.OnOpenPullRequest $Req) }
        [pscustomobject]@{
          number   = 513001
          html_url = 'https://github.com/microsoft/winget-pkgs/pull/513001'
          state    = 'open'
          merged   = $false
          title    = $Req['Title']
          head     = [pscustomobject]@{ ref = $Req['HeadBranch']; sha = $Req['HeadSha']; repo = [pscustomobject]@{ id = $WriterRepoId } }
          base     = [pscustomobject]@{ ref = $Req['BaseRef']; repo = [pscustomobject]@{ id = $TargetRepoId } }
        }
      }.GetNewClosure()

      $Config = [ordered]@{
        Mode        = $Mode
        BaseRef     = 'master'
        ForkBaseRef = 'master'
      }
      if ($Mode -ceq 'Commit') { $Config['Branch'] = 'master' }

      $Publication = [pscustomobject]@{
        Id          = 'winget-publication'
        Config      = $Config
        Writer      = $Writer
        PullRequest = if ($Mode -ceq 'Commit') { $null } else { $PullRequest }
        Reader      = $null
      }

      $Task = [pscustomobject]@{
        Name               = 'Zoom.Zoom.EXE'
        Path               = $TestDrive
        Config             = [ordered]@{ WinGetIdentifier = 'Zoom.Zoom.EXE' }
        CurrentState       = [ordered]@{ Version = '7.3.0.55563' }
        TaskData           = [ordered]@{}
        SnapshotId         = 2
        Services           = @{ publish = @($Publication) }
        PublicationResults = [Collections.Generic.List[object]]::new()
      }

      $Binding = [ordered]@{
        TargetId    = 'winget-publication'
        Mode        = $Mode
        Writer      = $WriterIdentity
        Destination = if ($Mode -ceq 'Commit') { $WriterIdentity } else { $TargetIdentity }
        BaseRef     = 'master'
      }

      return [ordered]@{
        State       = $State
        Publication = $Publication
        Task        = $Task
        Binding     = $Binding
        Writer      = $WriterIdentity
        Target      = $TargetIdentity
      }
    }
  }

  BeforeEach {
    $Global:DumplingsPreference = [ordered]@{
      EnableWrite   = $true
      EnableSubmit  = $true
      EnableMessage = $false
      Dry           = $false
    }
  }

  AfterEach {
    Remove-Variable -Name DumplingsPreference -Scope Global -ErrorAction SilentlyContinue
  }

  Context 'Branch name validation and deterministic normalization' {
    It 'preserves ordinary and double-hyphen legacy branch names verbatim' {
      $Hash = 'e5ce7eebba1c3366' + ('0' * 48)
      $Primary = & $Script:PublicationModule { param($I, $V, $H) New-WinGetPublicationBranchName -Identifier $I -Version $V -PlanHash $H } 'Snowflake.CortexCode' '2.2.1' $Hash
      $Removal = & $Script:PublicationModule { param($I, $V, $H) New-WinGetPublicationBranchName -Identifier $I -Version $V -PlanHash $H -Remove } 'Contoso.V404' '2.0.404.0' $Hash
      $DoubleHyphen = & $Script:PublicationModule { param($I, $V, $H) New-WinGetPublicationBranchName -Identifier $I -Version $V -PlanHash $H } 'Contoso.A--B' '1.0--rc1' $Hash

      $Primary | Should -BeExactly 'dumplings/Snowflake.CortexCode-2.2.1-e5ce7eebba1c3366'
      $Removal | Should -BeExactly 'dumplings/remove-Contoso.V404-2.0.404.0-e5ce7eebba1c3366'
      $DoubleHyphen | Should -BeExactly 'dumplings/Contoso.A--B-1.0--rc1-e5ce7eebba1c3366'
    }

    It 'normalizes Zoom versions, Unicode case-folding chars, Git ref specials, fallbacks, and overlong segments to valid ASCII refs' {
      $Hash = 'e706d4d1053afb8f' + ('a' * 48)
      $Cases = @(
        @{ Id = 'Zoom.Zoom.EXE'; Ver = '7.3.0 (55563)'; Remove = $false; Expected = 'dumplings/Zoom.Zoom.EXE-7.3.0-55563-e706d4d1053afb8f' }
        @{ Id = 'Zoom.Zoom.EXE'; Ver = '7.2.5 (51704)'; Remove = $true; Expected = 'dumplings/remove-Zoom.Zoom.EXE-7.2.5-51704-e706d4d1053afb8f' }
        @{ Id = "Kelvin.$([char]0x212A).App"; Ver = "1.0.$([char]0x212A)"; Remove = $false; Expected = 'dumplings/Kelvin.-.App-1.0-e706d4d1053afb8f' }
        @{ Id = 'Acme.Pkg'; Ver = '1.0..2~^:?*[\@{a}/b.lock'; Remove = $false; Expected = $null }
        @{ Id = '...   ...'; Ver = '(()))...'; Remove = $false; Expected = 'dumplings/package-version-e706d4d1053afb8f' }
        @{ Id = ('A' * 200); Ver = ('9' * 120); Remove = $true; Expected = $null }
      )

      foreach ($Case in $Cases) {
        $Branch = & $Script:PublicationModule {
          param($I, $V, $H, $R)
          New-WinGetPublicationBranchName -Identifier $I -Version $V -PlanHash $H -Remove:$R
        } $Case.Id $Case.Ver $Hash $Case.Remove

        if ($Case.Expected) { $Branch | Should -BeExactly $Case.Expected }
        $Branch | Should -MatchExactly '\Adumplings/(?:remove-)?[A-Za-z0-9._-]+-[0-9a-f]{16}\z'
        $Branch.Length | Should -BeLessOrEqual 230
        { Assert-TestGitHubRef -Reference $Branch } | Should -Not -Throw

        & git check-ref-format "refs/heads/$Branch"
        $LASTEXITCODE | Should -Be 0 -Because "git check-ref-format must accept '$Branch'"
      }
    }

    It 'rejects invalid or non-hex PlanHash prefixes' {
      { & $Script:PublicationModule { New-WinGetPublicationBranchName -Identifier 'Zoom.Zoom.EXE' -Version '7.3.0' -PlanHash 'short' } } | Should -Throw '*hexadecimal*'
      { & $Script:PublicationModule { New-WinGetPublicationBranchName -Identifier 'Zoom.Zoom.EXE' -Version '7.3.0' -PlanHash ('E' * 64) } } | Should -Throw '*hexadecimal*'
      { & $Script:PublicationModule { New-WinGetPublicationBranchName -Identifier 'Zoom.Zoom.EXE' -Version '7.3.0' -PlanHash ('g' * 64) } } | Should -Throw '*hexadecimal*'
    }
  }

  Context 'Publish-WinGetPackage branch generation and Prior recovery' {
    It 'creates normalized primary and standalone removal branches for Zoom-style versions' {
      $H = New-BranchResumeHarness
      $HigherPublishedVer1 = '7.4.0 (56000)'
      $HigherPublishedVer2 = '7.4.1 (56100)'
      $NewVer = '7.3.0 (55563)'
      $OldFilesByVer = @{
        $HigherPublishedVer1 = @(
          "manifests/z/Zoom/Zoom/EXE/$HigherPublishedVer1/Zoom.Zoom.EXE.yaml",
          "manifests/z/Zoom/Zoom/EXE/$HigherPublishedVer1/Zoom.Zoom.EXE.installer.yaml",
          "manifests/z/Zoom/Zoom/EXE/$HigherPublishedVer1/Zoom.Zoom.EXE.locale.en-US.yaml"
        )
        $HigherPublishedVer2 = @(
          "manifests/z/Zoom/Zoom/EXE/$HigherPublishedVer2/Zoom.Zoom.EXE.yaml",
          "manifests/z/Zoom/Zoom/EXE/$HigherPublishedVer2/Zoom.Zoom.EXE.installer.yaml",
          "manifests/z/Zoom/Zoom/EXE/$HigherPublishedVer2/Zoom.Zoom.EXE.locale.en-US.yaml"
        )
      }
      $BaselineDocumentsByVer = @{
        $HigherPublishedVer1 = New-BranchTestManifestDocumentSet -Identifier 'Zoom.Zoom.EXE' -Version $HigherPublishedVer1 -InstallerUrl 'https://zoom.us/old1.exe' -Sha256 ('B' * 64)
        $HigherPublishedVer2 = New-BranchTestManifestDocumentSet -Identifier 'Zoom.Zoom.EXE' -Version $HigherPublishedVer2 -InstallerUrl 'https://zoom.us/old2.exe' -Sha256 ('C' * 64)
      }
      $Reader = [pscustomobject]@{}
      $Reader | Add-Member ScriptMethod GetIdentity { $H.Target }.GetNewClosure()
      $Reader | Add-Member ScriptMethod GetDescriptor { $H.Target }.GetNewClosure()
      $Reader | Add-Member ScriptMethod GetVersions { param($Id) @{ Status = 'Found'; Versions = @($HigherPublishedVer1, $HigherPublishedVer2); Provenance = @{ Revision = $H.State.BaseSha; Identity = $H.Target } } }.GetNewClosure()
      $Reader | Add-Member ScriptMethod ReadManifests {
        param($Id, $Ver, $Snap)
        if ($BaselineDocumentsByVer.ContainsKey($Ver)) {
          return @{ Status = 'Found'; Documents = (Copy-Object $BaselineDocumentsByVer[$Ver]); Provenance = @{ Revision = $H.State.BaseSha; Identity = $H.Target; PackageIdentifier = $Id; PackageVersion = $Ver } }
        }
        @{ Status = 'NotFound' }
      }.GetNewClosure()
      $Reader | Add-Member ScriptMethod ReadVersionFiles {
        param($Id, $Ver, $Rev)
        if ($OldFilesByVer.ContainsKey($Ver)) { return $OldFilesByVer[$Ver] }
        @()
      }.GetNewClosure()
      $H.Publication.Reader = $Reader
      $H.Publication.Config['RemoveLastVersion'] = $true
      $H.Publication.Config['MaxRollbackRemovalPullRequests'] = 2
      $H.State.OnReadVersionFiles = {
        param($Id, $Ver, $Rev)
        if ($OldFilesByVer.ContainsKey($Ver)) { return $OldFilesByVer[$Ver] }
        @()
      }.GetNewClosure()
      $H.State.OnReadManifestsAt = {
        param($Id, $Ver, $Rev)
        if ($BaselineDocumentsByVer.ContainsKey($Ver)) { return @{ Status = 'Found'; Documents = (Copy-Object $BaselineDocumentsByVer[$Ver]) } }
        @{ Status = 'NotFound' }
      }.GetNewClosure()

      $H.Task | Add-Member NoteProperty Config ([ordered]@{ WinGetIdentifier = 'Zoom.Zoom.EXE'; WinGetInstallerAcquisitionPolicy = 'CachedOnly'; RemoveLastVersion = $true }) -Force
      $H.Task | Add-Member NoteProperty CurrentState ([ordered]@{
          Version     = '7.3.0.55563'
          RealVersion = $NewVer
          Installer   = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://zoom.us/new.exe'; InstallerSha256 = ('A' * 64) })
          Locale      = @()
        }) -Force
      $H.Task | Add-Member NoteProperty LastState ([ordered]@{ Version = '7.4.1.56100'; RealVersion = $HigherPublishedVer2 }) -Force
      $H.Task | Add-Member NoteProperty InstallerFiles @{} -Force
      $H.Task | Add-Member NoteProperty SnapshotId 2 -Force

      $Script:PubTestData = [ordered]@{}
      Mock -ModuleName WinGet.Publication Get-DumplingsTaskData { $Script:PubTestData }
      Mock -ModuleName WinGet.Publication Save-DumplingsTaskData {}

      $Receipt = Invoke-WinGetManifestPublication -Publication $H.Publication -Task $H.Task -SkipInstallerAnalysis

      $Receipt.Status | Should -BeExactly 'Submitted'
      $Receipt.Branch | Should -MatchExactly '\Adumplings/Zoom\.Zoom\.EXE-7\.3\.0-55563-[0-9a-f]{16}\z'
      $Receipt.RemovalReceipts.Count | Should -Be 1
      $Receipt.RemovalReceipts[0].Branch | Should -MatchExactly '\Adumplings/remove-Zoom\.Zoom\.EXE-7\.4\.[01]-56[01]00-[0-9a-f]{16}\z'
      { Assert-TestGitHubRef -Reference $Receipt.Branch } | Should -Not -Throw
      { Assert-TestGitHubRef -Reference $Receipt.RemovalReceipts[0].Branch } | Should -Not -Throw
      @($H.State.ActionCalls.Where({ $_.Kind -eq 'OpenPullRequest' })).Count | Should -Be 2
      foreach ($Call in $H.State.ActionCalls.Where({ $_.Branch })) {
        { Assert-TestGitHubRef -Reference $Call.Branch } | Should -Not -Throw
      }
    }

    It 'preserves valid legacy plus-sign Prior branch and fails closed on empty-branch Prior with recorded Commit or malformed PR number' {
      $H = New-BranchResumeHarness
      $BaselineDocuments = New-BranchTestManifestDocumentSet -Identifier 'Notepad++.Notepad++' -Version '8.7.4' -InstallerUrl 'https://example.test/old.exe' -Sha256 ('B' * 64)
      $Reader = [pscustomobject]@{}
      $Reader | Add-Member ScriptMethod GetIdentity { $H.Target }.GetNewClosure()
      $Reader | Add-Member ScriptMethod GetDescriptor { $H.Target }.GetNewClosure()
      $Reader | Add-Member ScriptMethod GetVersions { param($Id) @{ Status = 'Found'; Versions = @('8.7.4'); Provenance = @{ Revision = $H.State.BaseSha; Identity = $H.Target } } }.GetNewClosure()
      $Reader | Add-Member ScriptMethod ReadManifests { param($Id, $Ver, $Snap) @{ Status = 'Found'; Documents = (Copy-Object $BaselineDocuments); Provenance = @{ Revision = $H.State.BaseSha; Identity = $H.Target; PackageIdentifier = $Id; PackageVersion = $Ver } } }.GetNewClosure()
      $Reader | Add-Member ScriptMethod ReadVersionFiles { param($Id, $Ver, $Rev) @() }
      $H.Publication.Reader = $Reader

      $H.Task | Add-Member NoteProperty Name 'Notepad++.Notepad++' -Force
      $H.Task | Add-Member NoteProperty Config ([ordered]@{ WinGetIdentifier = 'Notepad++.Notepad++'; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }) -Force
      $H.Task | Add-Member NoteProperty CurrentState ([ordered]@{
          Version   = '8.7.5'
          Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/new.exe'; InstallerSha256 = ('A' * 64) })
          Locale    = @()
        }) -Force
      $H.Task | Add-Member NoteProperty LastState ([ordered]@{ Version = '8.7.4' }) -Force
      $H.Task | Add-Member NoteProperty InstallerFiles @{} -Force
      $H.Task | Add-Member NoteProperty SnapshotId 3 -Force

      # First dry run to obtain the exact ContentHash and PlanHash for seeding Prior receipts.
      $DryReceipt = Invoke-WinGetManifestPublication -Publication $H.Publication -Task $H.Task -Dry -SkipInstallerAnalysis
      $LegacyBranch = "dumplings/Notepad++.Notepad++-8.7.5-$($DryReceipt.PlanHash.Substring(0, 16))"

      # 1. Valid legacy '+' Prior branch is preserved verbatim.
      $PriorKey = & $Script:PublicationModule {
        param($Rec)
        Get-WinGetPublicationReceiptKey $Rec
      } ([ordered]@{
          Mode              = 'PullRequest'
          Writer            = $H.Writer
          Destination       = $H.Target
          BaseRef           = 'master'
          PackageIdentifier = 'Notepad++.Notepad++'
          PackageVersion    = '8.7.5'
          ContentHash       = $DryReceipt.ContentHash
          PlanHash          = $DryReceipt.PlanHash
          SnapshotId        = 3
        })
      $Script:PriorData = [ordered]@{
        Publications = [ordered]@{
          $PriorKey = [ordered]@{
            TargetId = 'winget-publication'; Mode = 'PullRequest'; PackageIdentifier = 'Notepad++.Notepad++'; PackageVersion = '8.7.5'
            Writer = $H.Writer; Destination = $H.Target; BaseRef = 'master'; ContentHash = $DryReceipt.ContentHash; PlanHash = $DryReceipt.PlanHash
            SnapshotId = 3; Status = 'Prepared'; Branch = $LegacyBranch; BaseCommit = $H.State.BaseSha
          }
        }
      }
      Mock -ModuleName WinGet.Publication Get-DumplingsTaskData { $Script:PriorData }
      Mock -ModuleName WinGet.Publication Save-DumplingsTaskData {}

      $Res1 = Invoke-WinGetManifestPublication -Publication $H.Publication -Task $H.Task -SkipInstallerAnalysis
      $Res1.Branch | Should -BeExactly $LegacyBranch

      # 1b. Unpublished Prepared Prior with invalid branch regenerates normalized branch cleanly.
      $Script:PriorData.Publications[$PriorKey] = [ordered]@{
        TargetId = 'winget-publication'; Mode = 'PullRequest'; PackageIdentifier = 'Notepad++.Notepad++'; PackageVersion = '8.7.5'
        Writer = $H.Writer; Destination = $H.Target; BaseRef = 'master'; ContentHash = $DryReceipt.ContentHash; PlanHash = $DryReceipt.PlanHash
        SnapshotId = 3; Status = 'Prepared'; Branch = 'dumplings/Notepad++.Notepad++-8.7.5 (bad)'; BaseCommit = $H.State.BaseSha
      }
      $Res1b = Invoke-WinGetManifestPublication -Publication $H.Publication -Task $H.Task -SkipInstallerAnalysis
      $Res1b.Status | Should -BeExactly 'Submitted'
      $Res1b.Branch | Should -MatchExactly "\Adumplings/Notepad-\.Notepad-8\.7\.5-$($DryReceipt.PlanHash.Substring(0, 16))\z"

      # 2. Empty Branch on Prior with recorded Commit fails closed.
      $Script:PriorData.Publications[$PriorKey] = [ordered]@{
        TargetId = 'winget-publication'; Mode = 'PullRequest'; PackageIdentifier = 'Notepad++.Notepad++'; PackageVersion = '8.7.5'
        Writer = $H.Writer; Destination = $H.Target; BaseRef = 'master'; ContentHash = $DryReceipt.ContentHash; PlanHash = $DryReceipt.PlanHash
        SnapshotId = 3; Status = 'Prepared'; Branch = ''; BaseCommit = $H.State.BaseSha; Commit = ('c' * 40)
      }
      { Invoke-WinGetManifestPublication -Publication $H.Publication -Task $H.Task -SkipInstallerAnalysis } | Should -Throw '*missing or invalid Git branch name*'

      # 3. Invalid Branch on Prior with malformed nonempty PullRequestNumber fails closed.
      $Script:PriorData.Publications[$PriorKey] = [ordered]@{
        TargetId = 'winget-publication'; Mode = 'PullRequest'; PackageIdentifier = 'Notepad++.Notepad++'; PackageVersion = '8.7.5'
        Writer = $H.Writer; Destination = $H.Target; BaseRef = 'master'; ContentHash = $DryReceipt.ContentHash; PlanHash = $DryReceipt.PlanHash
        SnapshotId = 3; Status = 'Prepared'; Branch = 'dumplings/bad branch'; BaseCommit = $H.State.BaseSha; PullRequestNumber = 'not-a-number'
      }
      { Invoke-WinGetManifestPublication -Publication $H.Publication -Task $H.Task -SkipInstallerAnalysis } | Should -Throw '*missing or invalid Git branch name*'
    }
  }

  Context 'Resume-DumplingsTaskPublicationPlan self-healing and fail-closed safety' {
    It 'durably repairs a persisted Zoom Prepared plan across an interrupted FindPullRequests and settles without duplicates' {
      $PlanHash = 'e706d4d1053afb8f8d83b98afb4dec91b58faf87cb15b0e55600780c7621eb47'
      $ContentHash = '94ea549b3e78bf63fd5dd81c96d5ea701f52ca19fcdd0be0404a8f6cc672b12b'
      $InvalidBranch = 'dumplings/Zoom.Zoom.EXE-7.3.0 (55563)-e706d4d1053afb8f'
      $ExpectedBranch = 'dumplings/Zoom.Zoom.EXE-7.3.0-55563-e706d4d1053afb8f'
      $PlanKey = '0715a8c67b37fd993e24d15778e8d8faee86ed0869b5c40c6889ff5376ff3511'
      $LiveCommitSha = '4' * 40

      $PassRef = @{ Number = 1 }
      $H = New-BranchResumeHarness -OnGetPlanCommit {
        param($Branch, $Changes)
        if ($PassRef.Number -eq 1) { throw [InvalidOperationException]::new("HTTP 404 Not Found: $Branch") }
        return $LiveCommitSha
      }.GetNewClosure() -OnFindPullRequests {
        param($Owner, $Branch, $BaseRef)
        if ($PassRef.Number -eq 1) { throw [InvalidOperationException]::new('Simulated transient FindPullRequests outage') }
        @(
          [pscustomobject]@{
            number   = 513999
            html_url = 'https://github.com/microsoft/winget-pkgs/pull/513999'
            state    = 'open'
            merged   = $false
            title    = 'New version: Zoom.Zoom.EXE version 7.3.0 (55563) (7.3.0.55563)'
            head     = [pscustomobject]@{ ref = $Branch; sha = $LiveCommitSha; repo = [pscustomobject]@{ id = 395891736 } }
            base     = [pscustomobject]@{ ref = 'master'; repo = [pscustomobject]@{ id = 197275551 } }
          }
        )
      }.GetNewClosure()

      # Seed exact production Zoom.Zoom.EXE/Data.yaml representation (plus Local baseline fingerprint
      # to verify repair preserves Baseline.Identity.RepositoryId without double-hashing).
      $LocalBaselineId = 'sha256:' + ('a' * 64)
      $SeedReceipt = [ordered]@{
        TargetId          = 'winget-publication'
        Mode              = 'PullRequest'
        PackageIdentifier = 'Zoom.Zoom.EXE'
        PackageVersion    = '7.3.0 (55563)'
        Writer            = $H.Writer
        Destination       = $H.Target
        BaseRef           = 'master'
        ContentHash       = $ContentHash
        Baseline          = [ordered]@{
          Identity          = [ordered]@{
            Kind         = 'Local'
            RepositoryId = $LocalBaselineId
            ManifestPath = 'manifests'
          }
          PackageIdentifier = 'Zoom.Zoom.EXE'
          PackageVersion    = '7.2.5 (51704)'
          Revision          = 'f' * 40
        }
        Status            = 'Prepared'
        SourceVersion     = '7.3.0.55563'
        SnapshotId        = 2
        Deletions         = @()
        PlanHash          = $PlanHash
        ActionShape       = 'Add'
        Branch            = $InvalidBranch
        BaseCommit        = $H.State.BaseSha
      }
      $OrigReceiptSnapshot = Copy-Object $SeedReceipt
      $OrigReceiptKey = & $Script:PublicationModule { param($Rec) Get-WinGetPublicationReceiptKey $Rec } $SeedReceipt

      $Script:ResumeData = [ordered]@{
        Publications            = [ordered]@{ $OrigReceiptKey = $SeedReceipt }
        PendingPublicationPlans = [ordered]@{
          $PlanKey = [ordered]@{
            PlanKey             = $PlanKey
            SnapshotId          = 2
            ReferenceIdentifier = 'Zoom.Zoom.EXE'
            PackageIdentifier   = 'Zoom.Zoom.EXE'
            PackageVersion      = '7.3.0 (55563)'
            SourceVersion       = '7.3.0.55563'
            TargetBinding       = $H.Binding
            Actions             = @([ordered]@{
                ActionIndex       = 0
                Kind              = 'BranchAction'
                Shape             = 'Add'
                TargetVersion     = '7.3.0 (55563)'
                RemoveVersion     = $null
                Branch            = $InvalidBranch
                BaseSha           = $H.State.BaseSha
                Message           = 'New version: Zoom.Zoom.EXE version 7.3.0 (55563) (7.3.0.55563)'
                AdditionsBase64   = New-BranchTestManifestAdditionMap
                Deletions         = @()
                ContentHash       = $ContentHash
                PlanHash          = $PlanHash
                Status            = 'Prepared'
                Commit            = $null
                PullRequestNumber = $null
                PullRequestUrl    = $null
                BodyBase64        = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('Automated PR body'))
              })
          }
        }
      }

      $Script:SaveSnapshots = [Collections.Generic.List[object]]::new()
      Mock -ModuleName WinGet.Publication Get-DumplingsTaskData { $Script:ResumeData }
      Mock -ModuleName WinGet.Publication Save-DumplingsTaskData {
        $Script:SaveSnapshots.Add((Copy-Object $Script:ResumeData))
      }
      Mock -ModuleName WinGet.Publication New-DumplingsTaskLogger {
        param($Context)
        $LogsRef = $H.State.Logs
        return { param($Msg, $Level) $LogsRef.Add("[$Level] $Msg") }.GetNewClosure()
      }

      # Pass 1: repair persists durably before FindPullRequests fails transiently.
      Resume-DumplingsTaskPublicationPlan -Context $H.Task

      $Script:SaveSnapshots.Count | Should -BeGreaterOrEqual 1
      $PersistedAfterPass1 = $Script:SaveSnapshots[$Script:SaveSnapshots.Count - 1]
      $PersistedAfterPass1.PendingPublicationPlans[$PlanKey].Actions[0].Branch | Should -BeExactly $ExpectedBranch
      $PersistedAfterPass1.Publications.Contains($OrigReceiptKey) | Should -BeTrue
      $RepairedReceipt = $PersistedAfterPass1.Publications[$OrigReceiptKey]
      $RepairedReceipt.Branch | Should -BeExactly $ExpectedBranch
      $RepairedReceipt.Status | Should -BeExactly 'Prepared'
      $RepairedReceipt.Baseline.Identity.RepositoryId | Should -BeExactly $LocalBaselineId
      $ExpectedReceiptJson = Copy-Object $OrigReceiptSnapshot
      $ExpectedReceiptJson['Branch'] = $ExpectedBranch
      ($RepairedReceipt | ConvertTo-Json -Depth 10 -Compress) | Should -BeExactly ($ExpectedReceiptJson | ConvertTo-Json -Depth 10 -Compress)
      @($H.State.ActionCalls.Where({ $_.Branch -eq $InvalidBranch })).Count | Should -Be 0
      @($H.State.ActionCalls.Where({ $_.Kind -eq 'FindPullRequests' -and $_.Branch -eq $ExpectedBranch })).Count | Should -Be 1

      # Pass 2: start from a fresh copy of the persisted pass-1 snapshot (proving durability, not in-memory mutation).
      $Script:ResumeData = Copy-Object $PersistedAfterPass1
      $PassRef.Number = 2
      $H.State.ActionCalls.Clear()
      Resume-DumplingsTaskPublicationPlan -Context $H.Task

      $Script:ResumeData.Contains('PendingPublicationPlans') | Should -BeFalse -Because ($H.State.Logs -join ' | ')
      $H.Task.PublicationResults.Count | Should -Be 1
      $H.Task.PublicationResults[0].Status | Should -BeExactly 'Submitted'
      $H.Task.PublicationResults[0].Branch | Should -BeExactly $ExpectedBranch
      $H.Task.PublicationResults[0].PullRequestNumber | Should -Be 513999
      @($H.State.ActionCalls.Where({ $_.Kind -in 'CreateBranch', 'CreateBranchFromTarget', 'Commit', 'OpenPullRequest' })).Count | Should -Be 0
    }

    It 'repairs only an invalid Prepared standalone removal with no receipt in a partial multi-action plan using CreateBranchFromTarget' {
      $PrimaryPlanHash = '1' * 64
      $RemPlanHash = 'a1b2c3d4e5f60718' + ('9' * 48)
      $RemVersion = '7.2.5 (51704)'
      $InvalidRemBranch = "dumplings/remove-Zoom.Zoom.EXE-$RemVersion-a1b2c3d4e5f60718"
      $ExpectedRemBranch = 'dumplings/remove-Zoom.Zoom.EXE-7.2.5-51704-a1b2c3d4e5f60718'
      $RemFiles = @(
        "manifests/z/Zoom/Zoom/EXE/$RemVersion/Zoom.Zoom.EXE.yaml",
        "manifests/z/Zoom/Zoom/EXE/$RemVersion/Zoom.Zoom.EXE.installer.yaml",
        "manifests/z/Zoom/Zoom/EXE/$RemVersion/Zoom.Zoom.EXE.locale.en-US.yaml"
      )
      $PlanKey = 'partial-multi-action-plan'

      $H = New-BranchResumeHarness -OnReadVersionFiles {
        param($Id, $Ver, $Rev)
        if ($Ver -ceq $RemVersion) { return $RemFiles }
        @()
      }.GetNewClosure()

      $Script:ResumeData = [ordered]@{
        Publications            = [ordered]@{}
        PendingPublicationPlans = [ordered]@{
          $PlanKey = [ordered]@{
            PlanKey             = $PlanKey
            SnapshotId          = 2
            ReferenceIdentifier = 'Zoom.Zoom.EXE'
            PackageIdentifier   = 'Zoom.Zoom.EXE'
            PackageVersion      = '7.3.0 (55563)'
            SourceVersion       = '7.3.0.55563'
            TargetBinding       = $H.Binding
            Actions             = @(
              [ordered]@{
                ActionIndex       = 0
                Kind              = 'BranchAction'
                Shape             = 'Add'
                TargetVersion     = '7.3.0 (55563)'
                Branch            = 'dumplings/Zoom.Zoom.EXE-7.3.0-55563-1111111111111111'
                BaseSha           = $H.State.BaseSha
                Commit            = ('3' * 40)
                Message           = 'New version: Zoom.Zoom.EXE version 7.3.0 (55563)'
                Deletions         = @()
                ContentHash       = ('2' * 64)
                PlanHash          = $PrimaryPlanHash
                Status            = 'Submitted'
                PullRequestNumber = 513000
                PullRequestUrl    = 'https://github.com/microsoft/winget-pkgs/pull/513000'
              },
              [ordered]@{
                ActionIndex       = 1
                Kind              = 'BranchAction'
                Shape             = 'Remove'
                TargetVersion     = $null
                RemoveVersion     = $RemVersion
                Branch            = $InvalidRemBranch
                BaseSha           = $H.State.BaseSha
                Message           = "Remove version: Zoom.Zoom.EXE version $RemVersion"
                Additions         = [ordered]@{}
                Deletions         = $RemFiles
                ContentHash       = ''
                PlanHash          = $RemPlanHash
                Status            = 'Prepared'
                Commit            = $null
                PullRequestNumber = $null
                BodyBase64        = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('Removal PR body'))
              }
            )
          }
        }
      }

      Mock -ModuleName WinGet.Publication Get-DumplingsTaskData { $Script:ResumeData }
      Mock -ModuleName WinGet.Publication Save-DumplingsTaskData {}
      Mock -ModuleName WinGet.Publication New-DumplingsTaskLogger {
        param($Context)
        $LogsRef = $H.State.Logs
        return { param($Msg, $Level) $LogsRef.Add("[$Level] $Msg") }.GetNewClosure()
      }

      Resume-DumplingsTaskPublicationPlan -Context $H.Task

      $Script:ResumeData.Contains('PendingPublicationPlans') | Should -BeFalse -Because ($H.State.Logs -join ' | ')
      $CreateTargetCalls = @($H.State.ActionCalls.Where({ $_.Kind -eq 'CreateBranchFromTarget' }))
      $CreateTargetCalls.Count | Should -Be 1
      $CreateTargetCalls[0].Branch | Should -BeExactly $ExpectedRemBranch
      $OpenCalls = @($H.State.ActionCalls.Where({ $_.Kind -eq 'OpenPullRequest' }))
      $OpenCalls.Count | Should -Be 1
      $OpenCalls[0].Branch | Should -BeExactly $ExpectedRemBranch
      @($H.State.ActionCalls.Where({ $_.Branch -eq $InvalidRemBranch })).Count | Should -Be 0
    }

    It 'fails closed and makes zero action calls when exact receipt disagrees with invalid Prepared action' {
      $PlanHash = 'e706d4d1053afb8f8d83b98afb4dec91b58faf87cb15b0e55600780c7621eb47'
      $ContentHash = '94ea549b3e78bf63fd5dd81c96d5ea701f52ca19fcdd0be0404a8f6cc672b12b'
      $InvalidBranch = 'dumplings/Zoom.Zoom.EXE-7.3.0 (55563)-e706d4d1053afb8f'
      $PlanKey = 'disagreement-plan'
      $H = New-BranchResumeHarness

      $ConflictingReceipt = [ordered]@{
        TargetId          = 'winget-publication'
        Mode              = 'PullRequest'
        PackageIdentifier = 'Zoom.Zoom.EXE'
        PackageVersion    = '7.3.0 (55563)'
        Writer            = $H.Writer
        Destination       = $H.Target
        BaseRef           = 'master'
        ContentHash       = $ContentHash
        Status            = 'AwaitingPullRequest'
        SourceVersion     = '7.3.0.55563'
        SnapshotId        = 2
        Deletions         = @()
        PlanHash          = $PlanHash
        ActionShape       = 'Add'
        Branch            = 'dumplings/Zoom.Zoom.EXE-7.3.0-55563-e706d4d1053afb8f'
        BaseCommit        = $H.State.BaseSha
        Commit            = ('8' * 40)
      }
      $RecKey = & $Script:PublicationModule { param($Rec) Get-WinGetPublicationReceiptKey $Rec } $ConflictingReceipt

      $Script:ResumeData = [ordered]@{
        Publications            = [ordered]@{ $RecKey = $ConflictingReceipt }
        PendingPublicationPlans = [ordered]@{
          $PlanKey = [ordered]@{
            PlanKey = $PlanKey; SnapshotId = 2; ReferenceIdentifier = 'Zoom.Zoom.EXE'; PackageIdentifier = 'Zoom.Zoom.EXE'
            PackageVersion = '7.3.0 (55563)'; SourceVersion = '7.3.0.55563'; TargetBinding = $H.Binding
            Actions = @([ordered]@{
                ActionIndex = 0; Kind = 'BranchAction'; Shape = 'Add'; TargetVersion = '7.3.0 (55563)'
                Branch = $InvalidBranch; BaseSha = $H.State.BaseSha; Message = 'New version: Zoom.Zoom.EXE'
                AdditionsBase64 = New-BranchTestManifestAdditionMap; Deletions = @()
                ContentHash = $ContentHash; PlanHash = $PlanHash; Status = 'Prepared'; Commit = $null; PullRequestNumber = $null
              })
          }
        }
      }

      $Script:SaveCalled = $false
      Mock -ModuleName WinGet.Publication Get-DumplingsTaskData { $Script:ResumeData }
      Mock -ModuleName WinGet.Publication Save-DumplingsTaskData { $Script:SaveCalled = $true }
      Mock -ModuleName WinGet.Publication New-DumplingsTaskLogger {
        param($Context)
        $LogsRef = $H.State.Logs
        return { param($Msg, $Level) $LogsRef.Add("[$Level] $Msg") }.GetNewClosure()
      }

      Resume-DumplingsTaskPublicationPlan -Context $H.Task

      $Script:SaveCalled | Should -BeFalse
      $H.State.ActionCalls.Count | Should -Be 0
      $Script:ResumeData.PendingPublicationPlans[$PlanKey].Actions[0].Branch | Should -BeExactly $InvalidBranch
      $Script:ResumeData.Publications[$RecKey].Commit | Should -BeExactly ('8' * 40)
      ($H.State.Logs -join "`n") | Should -BeLike '*disagrees with its recorded publication receipt*'
    }

    It 'rolls back both plan and receipt when atomic save fails during branch repair' {
      $PlanHash = 'e706d4d1053afb8f8d83b98afb4dec91b58faf87cb15b0e55600780c7621eb47'
      $ContentHash = '94ea549b3e78bf63fd5dd81c96d5ea701f52ca19fcdd0be0404a8f6cc672b12b'
      $InvalidBranch = 'dumplings/Zoom.Zoom.EXE-7.3.0 (55563)-e706d4d1053afb8f'
      $PlanKey = 'save-failure-plan'
      $H = New-BranchResumeHarness

      $SeedReceipt = [ordered]@{
        TargetId = 'winget-publication'; Mode = 'PullRequest'; PackageIdentifier = 'Zoom.Zoom.EXE'; PackageVersion = '7.3.0 (55563)'
        Writer = $H.Writer; Destination = $H.Target; BaseRef = 'master'; ContentHash = $ContentHash; Status = 'Prepared'
        SourceVersion = '7.3.0.55563'; SnapshotId = 2; Deletions = @(); PlanHash = $PlanHash; ActionShape = 'Add'
        Branch = $InvalidBranch; BaseCommit = $H.State.BaseSha
      }
      $RecKey = & $Script:PublicationModule { param($Rec) Get-WinGetPublicationReceiptKey $Rec } $SeedReceipt

      $Script:ResumeData = [ordered]@{
        Publications            = [ordered]@{ $RecKey = $SeedReceipt }
        PendingPublicationPlans = [ordered]@{
          $PlanKey = [ordered]@{
            PlanKey = $PlanKey; SnapshotId = 2; ReferenceIdentifier = 'Zoom.Zoom.EXE'; PackageIdentifier = 'Zoom.Zoom.EXE'
            PackageVersion = '7.3.0 (55563)'; SourceVersion = '7.3.0.55563'; TargetBinding = $H.Binding
            Actions = @([ordered]@{
                ActionIndex = 0; Kind = 'BranchAction'; Shape = 'Add'; TargetVersion = '7.3.0 (55563)'
                Branch = $InvalidBranch; BaseSha = $H.State.BaseSha; Message = 'New version: Zoom.Zoom.EXE'
                AdditionsBase64 = New-BranchTestManifestAdditionMap; Deletions = @()
                ContentHash = $ContentHash; PlanHash = $PlanHash; Status = 'Prepared'; Commit = $null; PullRequestNumber = $null
              })
          }
        }
      }

      Mock -ModuleName WinGet.Publication Get-DumplingsTaskData { $Script:ResumeData }
      Mock -ModuleName WinGet.Publication Save-DumplingsTaskData { throw [IO.IOException]::new('simulated disk full') }
      Mock -ModuleName WinGet.Publication New-DumplingsTaskLogger {
        param($Context)
        $LogsRef = $H.State.Logs
        return { param($Msg, $Level) $LogsRef.Add("[$Level] $Msg") }.GetNewClosure()
      }

      Resume-DumplingsTaskPublicationPlan -Context $H.Task

      $H.State.ActionCalls.Count | Should -Be 0
      $Script:ResumeData.PendingPublicationPlans[$PlanKey].Actions[0].Branch | Should -BeExactly $InvalidBranch
      $Script:ResumeData.Publications[$RecKey].Branch | Should -BeExactly $InvalidBranch
      ($H.State.Logs -join "`n") | Should -BeLike '*simulated disk full*'
    }

    It 'fails closed on AwaitingPullRequest with invalid branch, Prepared with recorded Commit, and Commit-mode branch mismatch' {
      $PlanHash = 'e706d4d1053afb8f8d83b98afb4dec91b58faf87cb15b0e55600780c7621eb47'
      $ContentHash = '94ea549b3e78bf63fd5dd81c96d5ea701f52ca19fcdd0be0404a8f6cc672b12b'
      $InvalidBranch = 'dumplings/Zoom.Zoom.EXE-7.3.0 (55563)-e706d4d1053afb8f'

      foreach ($Case in @(
          @{ Name = 'AwaitingPullRequest invalid branch'; Mode = 'PullRequest'; Status = 'AwaitingPullRequest'; Branch = $InvalidBranch; Commit = ('7' * 40); ExpectedLog = '*cannot be safely normalized*' }
          @{ Name = 'Prepared with recorded Commit'; Mode = 'PullRequest'; Status = 'Prepared'; Branch = $InvalidBranch; Commit = ('7' * 40); ExpectedLog = '*cannot be safely normalized*' }
          @{ Name = 'Commit mode mismatched valid branch'; Mode = 'Commit'; Status = 'Prepared'; Branch = 'other-valid-branch'; Commit = $null; ExpectedLog = "*unexpected branch 'other-valid-branch'*" }
        )) {
        $H = New-BranchResumeHarness -Mode $Case.Mode
        $PlanKey = "fail-closed-$($Case.Name)"
        $Script:ResumeData = [ordered]@{
          PendingPublicationPlans = [ordered]@{
            $PlanKey = [ordered]@{
              PlanKey = $PlanKey; SnapshotId = 2; ReferenceIdentifier = 'Zoom.Zoom.EXE'; PackageIdentifier = 'Zoom.Zoom.EXE'
              PackageVersion = '7.3.0 (55563)'; SourceVersion = '7.3.0.55563'; TargetBinding = $H.Binding
              Actions = @([ordered]@{
                  ActionIndex = 0; Kind = 'BranchAction'; Shape = 'Add'; TargetVersion = '7.3.0 (55563)'
                  Branch = $Case.Branch; BaseSha = $H.State.BaseSha; Message = 'New version: Zoom.Zoom.EXE'
                  AdditionsBase64 = New-BranchTestManifestAdditionMap; Deletions = @()
                  ContentHash = $ContentHash; PlanHash = $PlanHash; Status = $Case.Status; Commit = $Case.Commit; PullRequestNumber = $null
                })
            }
          }
        }

        Mock -ModuleName WinGet.Publication Get-DumplingsTaskData { $Script:ResumeData }
        Mock -ModuleName WinGet.Publication Save-DumplingsTaskData {}
        Mock -ModuleName WinGet.Publication New-DumplingsTaskLogger {
          param($Context)
          $LogsRef = $H.State.Logs
          return { param($Msg, $Level) $LogsRef.Add("[$Level] $Msg") }.GetNewClosure()
        }

        Resume-DumplingsTaskPublicationPlan -Context $H.Task

        $H.State.ActionCalls.Count | Should -Be 0 -Because $Case.Name
        $Script:ResumeData.PendingPublicationPlans[$PlanKey].Actions[0].Branch | Should -BeExactly $Case.Branch
        ($H.State.Logs -join "`n") | Should -BeLike $Case.ExpectedLog
      }
    }
  }
}
