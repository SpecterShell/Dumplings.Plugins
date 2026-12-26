# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

BeforeAll {
  $Script:RepoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../../../..'))
  $Script:PluginsRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../..'))
  . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin Task.Package, Host.StatusReport
  Import-Module (Join-Path $Script:RepoRoot 'Core/Libraries/Execution.psm1') -Global -Force -ErrorAction Stop
  Import-Module (Join-Path $Script:PluginsRoot 'Plugins/WinGet.Publication/WinGet.Publication.psm1') -Global -Force -ErrorAction Stop
  Import-Module (Join-Path $Script:PluginsRoot 'Plugins/WinGet.Publication/Libraries/WinGetPublicationIce.psm1') -Global -Force -ErrorAction Stop
  Import-Module (Join-Path $Script:PluginsRoot 'Plugins/WinGet.Repository.Local/Libraries/WinGet/WinGetLocalManifestRepository.psm1') -Global -ErrorAction Stop
  Import-Module (Join-Path $Script:PluginsRoot 'Plugins/WinGet.Repository.GitHub/WinGet.Repository.GitHub.psm1') -Global -ErrorAction Stop
  Import-Module (Join-Path $Script:PluginsRoot 'Plugins/WinGet.Repository.ReadChain/WinGet.Repository.ReadChain.psm1') -Global -ErrorAction Stop

  function Script:New-FakePubService {
    param (
      [string]$Id = 'pub-manifests',
      [string]$ManifestPath = 'manifests',
      [string]$Owner = 'microsoft',
      [string]$Repo = 'winget-pkgs',
      [string]$ForkOwner = 'SpecterShell',
      [hashtable]$ExtraConfig = @{},
      [hashtable]$VersionsMap = @{ '1.0.0' = @{ Version = '1.0.0'; ReleaseNotes = 'Old v1 notes'; Url = 'https://example.test/app-1.0.0.exe' } }
    )
    $State = [ordered]@{
      BaseSha          = ('1' * 40)
      NextPrNumber     = 100
      NextCommitSeq    = 1
      Branches         = @{}
      BranchCommits    = @{}
      PullRequests     = @{}
      Calls            = [Collections.Generic.List[string]]::new()
      VersionsMap      = Copy-Object $VersionsMap
      FailOnCommitCall = 0
      CommitAcceptedThenThrow = $false
      FailOnTitleCall  = 0
      FailOnOpenPrCall = 0
      CommitCalls      = 0
      TitleCalls       = 0
      OpenPrCalls      = 0
      BlockingPrs      = @()
      OpenPrs          = @()
      ForbidNetwork    = $false
    }

    $BuildDocs = {
      param([string]$PkgId, [string]$Ver, [hashtable]$Info)
      $Prefix = Get-WinGetGitHubPackagePath -PackageIdentifier $PkgId -PackageVersion $Ver -RootPath $ManifestPath
      $NotesLine = if (-not [string]::IsNullOrWhiteSpace([string]$Info.ReleaseNotes)) { "ReleaseNotes: $($Info.ReleaseNotes)`n" } else { '' }
      $Publisher = if (-not [string]::IsNullOrWhiteSpace([string]$Info['Publisher'])) { [string]$Info['Publisher'] } else { 'Example' }
      $ShortDesc = if (-not [string]::IsNullOrWhiteSpace([string]$Info['ShortDescription'])) { [string]$Info['ShortDescription'] } else { 'Example' }
      $LocaleMap = [ordered]@{
        'en-US' = "PackageIdentifier: $PkgId`nPackageVersion: $Ver`nPackageLocale: en-US`nPublisher: $Publisher`nPackageName: Example`nLicense: MIT`nShortDescription: $ShortDesc`n${NotesLine}ManifestType: defaultLocale`nManifestVersion: 1.10.0`n"
      }
      if ($Info.Contains('ExtraLocales') -and $Info['ExtraLocales'] -is [Collections.IDictionary]) {
        foreach ($LocEntry in $Info['ExtraLocales'].GetEnumerator()) {
          $LocTag = [string]$LocEntry.Key
          $LocNotes = if (-not [string]::IsNullOrWhiteSpace([string]$LocEntry.Value)) { [string]$LocEntry.Value } else { "Release notes $LocTag" }
          $LocaleMap[$LocTag] = "PackageIdentifier: $PkgId`nPackageVersion: $Ver`nPackageLocale: $LocTag`nReleaseNotes: $LocNotes`nManifestType: locale`nManifestVersion: 1.10.0`n"
        }
      }
      @{
        Version   = "PackageIdentifier: $PkgId`nPackageVersion: $Ver`nDefaultLocale: en-US`nManifestType: version`nManifestVersion: 1.10.0`n"
        Installer = "PackageIdentifier: $PkgId`nPackageVersion: $Ver`nInstallers:`n- Architecture: x64`n  InstallerType: inno`n  InstallerUrl: $($Info.Url)`n  InstallerSha256: $('A' * 64)`nManifestType: installer`nManifestVersion: 1.10.0`n"
        Locale    = $LocaleMap
        Prefix    = $Prefix
      }
    }.GetNewClosure()

    $Writer = [pscustomobject]@{ State = $State }
    $Writer | Add-Member ScriptMethod GetDescriptor { @{ Kind = 'GitHub'; Owner = $ForkOwner; Repository = $Repo; Ref = 'master'; ManifestPath = $ManifestPath } }.GetNewClosure()
    $Writer | Add-Member ScriptMethod GetIdentity {
      if ($State.ForbidNetwork) { throw 'Network call forbidden!' }
      @{ Kind = 'GitHub'; RepositoryId = 2001; Owner = $ForkOwner; Repository = $Repo; Ref = 'master'; ManifestPath = $ManifestPath }
    }.GetNewClosure()
    $Writer | Add-Member ScriptMethod GetHead {
      param($Ref)
      $State.Calls.Add("writer.head:$Ref")
      $RefSha = if ($State.Branches.Contains($Ref)) {
        $State.Branches[$Ref]
      } else {
        $MatchPr = @(@($State.PullRequests.Values) + @($State.OpenPrs) | Where-Object { $null -ne $_ -and $null -ne $_.head -and $_.head.ref -ceq $Ref } | Select-Object -First 1)
        if ($MatchPr) { [string]$MatchPr.head.sha } else { $State.BaseSha }
      }
      @{ Sha = $RefSha; TreeSha = ('2' * 40) }
    }.GetNewClosure()
    $Writer | Add-Member ScriptMethod FastForward { param($Ref, $Up, $Sha, $UpBranch) $State.Calls.Add("writer.sync:$Ref"); 'Skipped' }.GetNewClosure()
    $Writer | Add-Member ScriptMethod CreateBranch {
      param($Ref, $Sha)
      $State.Calls.Add("writer.branch:$Ref")
      if ($State.Branches.Contains($Ref)) { throw "Reference already exists: $Ref" }
      $State.Branches[$Ref] = $Sha
    }.GetNewClosure()
    $Writer | Add-Member ScriptMethod CreateBranchFromTarget {
      param($Ref, $Sha, $Up, $UpBranch)
      $State.Calls.Add("writer.branch:$Ref")
      if ($State.Branches.Contains($Ref)) { throw "Reference already exists: $Ref" }
      $State.Branches[$Ref] = $Sha
    }.GetNewClosure()
    $Writer | Add-Member ScriptMethod Commit {
      param($Ref, $Sha, $Changes)
      $State.CommitCalls++
      $State.Calls.Add("writer.commit:$Ref")
      if ($State.FailOnCommitCall -gt 0 -and $State.CommitCalls -eq $State.FailOnCommitCall -and -not $State.CommitAcceptedThenThrow) {
        throw 'Simulated pre-commit network failure'
      }
      $NewSha = ($State.NextCommitSeq.ToString('x40'))
      $State.NextCommitSeq++
      $State.Branches[$Ref] = $NewSha
      $State.BranchCommits[$Ref] = @{ Sha = $NewSha; BaseSha = $Sha; Additions = Copy-Object $Changes.Additions; Deletions = @($Changes.Deletions) }
      foreach ($PrObj in $State.PullRequests.Values) {
        if ($PrObj.head.ref -ceq $Ref) { $PrObj.head.sha = $NewSha }
      }
      if ($State.FailOnCommitCall -gt 0 -and $State.CommitCalls -eq $State.FailOnCommitCall -and $State.CommitAcceptedThenThrow) {
        throw 'Simulated lost commit HTTP response after remote commit succeeded'
      }
      return $NewSha
    }.GetNewClosure()
    $Writer | Add-Member ScriptMethod GetPlanCommit {
      param($Ref, $Changes)
      $State.GetPlanCommitCalls = [int]($State['GetPlanCommitCalls'] ?? 0) + 1
      $State.Calls.Add("writer.getplancommit:$Ref")
      if ($State['FailOnGetPlanCommitCall'] -gt 0 -and $State.GetPlanCommitCalls -eq $State['FailOnGetPlanCommitCall']) {
        throw 'Simulated transient GetPlanCommit failure'
      }
      $Saved = $State.BranchCommits[$Ref]
      if (-not $Saved) { throw "No commit on branch '$Ref'" }
      if (-not (Test-ObjectValueEqual $Saved.Additions $Changes.Additions)) { throw "Branch '$Ref' additions do not match expected plan." }
      $ExpectedDels = [Collections.Generic.HashSet[string]]::new([string[]]@($Changes.Deletions), [StringComparer]::Ordinal)
      $ActualDels = [Collections.Generic.HashSet[string]]::new([string[]]@($Saved.Deletions), [StringComparer]::Ordinal)
      if (-not $ExpectedDels.SetEquals($ActualDels)) { throw "Branch '$Ref' deletions do not match expected plan." }
      return $Saved.Sha
    }.GetNewClosure()
    $Writer | Add-Member ScriptMethod GetVersionsAt {
      param($PkgId, $Rev)
      @{ Status = 'Found'; Versions = [string[]]@($State.VersionsMap.Keys); Provenance = @{ Revision = $Rev } }
    }.GetNewClosure()
    $Writer | Add-Member ScriptMethod ReadManifestsAt {
      param($PkgId, $Ver, $Rev)
      if ($State.VersionsMap.Contains($Ver)) {
        $Docs = & $BuildDocs $PkgId $Ver $State.VersionsMap[$Ver]
        return @{ Status = 'Found'; Documents = @{ Version = $Docs.Version; Installer = $Docs.Installer; Locale = $Docs.Locale } }
      }
      return @{ Status = 'VersionNotFound' }
    }.GetNewClosure()
    $Writer | Add-Member ScriptMethod ReadVersionFiles {
      param($PkgId, $Ver, $Rev)
      if (-not $State.VersionsMap.Contains($Ver)) { return @() }
      $Pfx = Get-WinGetGitHubPackagePath -PackageIdentifier $PkgId -PackageVersion $Ver -RootPath $ManifestPath
      return @("$Pfx/$PkgId.yaml", "$Pfx/$PkgId.installer.yaml", "$Pfx/$PkgId.locale.en-US.yaml")
    }.GetNewClosure()

    $Target = [pscustomobject]@{ State = $State }
    $Target | Add-Member ScriptMethod GetDescriptor { @{ Kind = 'GitHub'; Owner = $Owner; Repository = $Repo; Ref = 'master'; ManifestPath = $ManifestPath } }.GetNewClosure()
    $Target | Add-Member ScriptMethod GetIdentity {
      if ($State.ForbidNetwork) { throw 'Network call forbidden!' }
      @{ Kind = 'GitHub'; RepositoryId = 1001; Owner = $Owner; Repository = $Repo; Ref = 'master'; ManifestPath = $ManifestPath }
    }.GetNewClosure()
    $Target | Add-Member ScriptMethod GetHead { param($Ref) $State.Calls.Add("target.head:$Ref"); @{ Sha = $State.BaseSha; TreeSha = ('2' * 40) } }.GetNewClosure()
    $Target | Add-Member ScriptMethod GetAuthenticatedUser { @{ login = $ForkOwner } }.GetNewClosure()
    $Target | Add-Member ScriptMethod FindPackagePullRequests {
      param($PkgId, $Ver, $Lim)
      $All = @($State.BlockingPrs) + @($State.OpenPrs)
      if (-not [string]::IsNullOrWhiteSpace([string]$Ver)) {
        return @($All | Where-Object { $_.title -like "*$Ver*" })
      }
      return $All
    }.GetNewClosure()
    $Target | Add-Member ScriptMethod GetPullRequest {
      param($Num)
      if ($State.PullRequests.Contains($Num)) { return $State.PullRequests[$Num] }
      foreach ($P in (@($State.BlockingPrs) + @($State.OpenPrs))) { if ($P.number -eq $Num) { return $P } }
      throw "PR #$Num not found"
    }.GetNewClosure()
    $Target | Add-Member ScriptMethod GetPullRequestFiles {
      param($Num)
      $P = $Target.GetPullRequest($Num)
      if ($P.Files) { return @($P.Files) }
      return @()
    }.GetNewClosure()
    $Target | Add-Member ScriptMethod ReadPullRequestManifests {
      param($Num, $PkgId, $Ver)
      $P = $Target.GetPullRequest($Num)
      $Docs = & $BuildDocs $PkgId $Ver @{ Version = $Ver; ReleaseNotes = 'Pending PR notes'; Url = "https://example.test/app-$Ver.exe" }
      @{
        Status     = 'Found'
        Documents  = @{ Version = $Docs.Version; Installer = $Docs.Installer; Locale = $Docs.Locale }
        Provenance = @{
          Revision         = $P.head.sha; HeadSha = $P.head.sha; HeadRepositoryId = $P.head.repo.id; HeadRef = $P.head.ref
          BaseRepositoryId = 1001; BaseRef = 'master'; BaseSha = $P.base.sha; ManifestPath = $ManifestPath
        }
      }
    }.GetNewClosure()
    $Target | Add-Member ScriptMethod FindPullRequests {
      param($HeadOwner, $HeadBranch, $BaseRef)
      @($State.PullRequests.Values | Where-Object { $_.head.ref -ceq $HeadBranch -and $_.base.ref -ceq $BaseRef })
    }.GetNewClosure()
    $Target | Add-Member ScriptMethod GetVersionsAt {
      param($PkgId, $Rev)
      $State.Calls.Add("target.versions:$PkgId@$Rev")
      $DestMap = if ($State.Contains('DestVersionsByPackage') -and $null -ne $State['DestVersionsByPackage'] -and $State['DestVersionsByPackage'].Contains($PkgId)) {
        $State['DestVersionsByPackage'][$PkgId]
      } elseif ($State.Contains('DestVersionsMap') -and $null -ne $State['DestVersionsMap']) {
        $State['DestVersionsMap']
      } else { $null }
      $Vers = if ($null -ne $DestMap) {
        [string[]]@($DestMap.Keys)
      } elseif ($State.Contains('DestVersions') -and $null -ne $State['DestVersions']) {
        [string[]]@($State['DestVersions'])
      } else {
        [string[]]@($State.VersionsMap.Keys)
      }
      if ($Vers.Count -eq 0) { return @{ Status = 'PackageNotFound'; Versions = [string[]]@(); Provenance = $null } }
      @{ Status = 'Found'; Versions = $Vers; Provenance = @{ Identity = $Target.GetIdentity(); PackageIdentifier = $PkgId; Revision = $Rev } }
    }.GetNewClosure()
    $Target | Add-Member ScriptMethod ReadManifestsAt {
      param($PkgId, $Ver, $Rev)
      $DestMap = if ($State.Contains('DestVersionsByPackage') -and $null -ne $State['DestVersionsByPackage'] -and $State['DestVersionsByPackage'].Contains($PkgId)) {
        $State['DestVersionsByPackage'][$PkgId]
      } elseif ($State.Contains('DestVersionsMap') -and $null -ne $State['DestVersionsMap']) {
        $State['DestVersionsMap']
      } else {
        $State.VersionsMap
      }
      if ($DestMap.Contains($Ver)) {
        $Docs = & $BuildDocs $PkgId $Ver $DestMap[$Ver]
        return @{
          Status     = 'Found'
          Documents  = @{ Version = $Docs.Version; Installer = $Docs.Installer; Locale = $Docs.Locale }
          Provenance = @{ Identity = $Target.GetIdentity(); PackageIdentifier = $PkgId; Revision = $Rev }
        }
      }
      $MissStatus = if ($DestMap.Count -gt 0) { 'VersionNotFound' } else { 'PackageNotFound' }
      return @{ Status = $MissStatus; Documents = $null; Provenance = $null }
    }.GetNewClosure()
    $Target | Add-Member ScriptMethod ReadVersionFiles {
      param($PkgId, $Ver, $Rev)
      $DestMap = if ($State.Contains('DestVersionsByPackage') -and $null -ne $State['DestVersionsByPackage'] -and $State['DestVersionsByPackage'].Contains($PkgId)) {
        $State['DestVersionsByPackage'][$PkgId]
      } elseif ($State.Contains('DestVersionsMap') -and $null -ne $State['DestVersionsMap']) {
        $State['DestVersionsMap']
      } else { $null }
      $Pfx = Get-WinGetGitHubPackagePath -PackageIdentifier $PkgId -PackageVersion $Ver -RootPath $ManifestPath
      if ($null -ne $DestMap) {
        if (-not $DestMap.Contains($Ver)) { return @() }
        $Paths = [Collections.Generic.List[string]]::new()
        $Paths.Add("$Pfx/$PkgId.yaml")
        $Paths.Add("$Pfx/$PkgId.installer.yaml")
        $Paths.Add("$Pfx/$PkgId.locale.en-US.yaml")
        $Info = $DestMap[$Ver]
        if ($Info.Contains('ExtraLocales') -and $Info['ExtraLocales'] -is [Collections.IDictionary]) {
          foreach ($LocTag in $Info['ExtraLocales'].Keys) { $Paths.Add("$Pfx/$PkgId.locale.$LocTag.yaml") }
        }
        return $Paths.ToArray()
      }
      $DestSet = if ($State.Contains('DestVersions') -and $null -ne $State['DestVersions']) { [string[]]@($State['DestVersions']) } else { [string[]]@($State.VersionsMap.Keys) }
      if ($DestSet -cnotcontains $Ver) { return @() }
      return @("$Pfx/$PkgId.yaml", "$Pfx/$PkgId.installer.yaml", "$Pfx/$PkgId.locale.en-US.yaml")
    }.GetNewClosure()
    $Target | Add-Member ScriptMethod OpenPullRequest {
      param($Plan)
      $State.OpenPrCalls++
      $State.Calls.Add("target.openpr:$($Plan.Title)")
      if ($State.FailOnOpenPrCall -gt 0 -and $State.OpenPrCalls -eq $State.FailOnOpenPrCall) {
        throw 'Simulated OpenPullRequest failure'
      }
      $Num = $State.NextPrNumber++
      $Pr = [pscustomobject]@{
        number = $Num; html_url = "https://github.com/$Owner/$Repo/pull/$Num"; state = 'open'; merged = $false; draft = $false
        title = $Plan.Title; body = $Plan.Body; user = @{ login = $ForkOwner }
        head = @{ ref = $Plan.HeadBranch; sha = $Plan.HeadSha; repo = @{ id = 2001; default_branch = 'master' } }
        base = @{ ref = $Plan.BaseRef; sha = $State.BaseSha; repo = @{ id = 1001 } }
        changed_files = 3; updated_at = '2026-12-16T00:00:00Z'
      }
      $State.PullRequests[$Num] = $Pr
      return $Pr
    }.GetNewClosure()
    $Target | Add-Member ScriptMethod SetPullRequestTitle {
      param($Num, $Title)
      $State.TitleCalls++
      $State.Calls.Add("target.title:#$Num=$Title")
      if ($State.FailOnTitleCall -gt 0 -and $State.TitleCalls -eq $State.FailOnTitleCall) {
        throw 'Simulated SetPullRequestTitle failure'
      }
      if ($State.PullRequests.Contains($Num)) { $State.PullRequests[$Num].title = $Title }
      return @{ number = $Num; title = $Title }
    }.GetNewClosure()
    $Target | Add-Member ScriptMethod ClosePullRequest { param($Num) $State.Calls.Add("target.close:#$Num"); @{ number = $Num; state = 'closed' } }.GetNewClosure()
    $Target | Add-Member ScriptMethod IsPlanApplied { param($Ref, $Changes) $false }.GetNewClosure()

    $Reader = [pscustomobject]@{ State = $State }
    $Reader | Add-Member ScriptMethod GetDescriptor { @{ Kind = 'GitHub'; Owner = $ForkOwner; Repository = $Repo; Ref = 'master'; ManifestPath = $ManifestPath } }.GetNewClosure()
    $Reader | Add-Member ScriptMethod GetVersions {
      param($PkgId, $Opts)
      @{ Status = 'Found'; Versions = [string[]]@($State.VersionsMap.Keys); Provenance = @{ Source = 'fake' } }
    }.GetNewClosure()
    $Reader | Add-Member ScriptMethod ReadManifests {
      param($PkgId, $Ver, $Snap)
      if ($State.VersionsMap.Contains($Ver)) {
        $Docs = & $BuildDocs $PkgId $Ver $State.VersionsMap[$Ver]
        return @{ Status = 'Found'; Documents = @{ Version = $Docs.Version; Installer = $Docs.Installer; Locale = $Docs.Locale }; Provenance = @{ Revision = $State.BaseSha } }
      }
      return @{ Status = 'VersionNotFound' }
    }.GetNewClosure()

    $Cfg = @{
      Mode            = 'PullRequest'
      BaseRef         = 'master'
      ForkBaseRef     = 'master'
      BlockingAuthors = @('OtherBot')
      ExistingPackage = @{ Action = 'NewPullRequest'; TrustedAuthors = @($ForkOwner); SearchLimit = 30 }
      PendingPackage  = @{ Enabled = $true; Action = 'UpdatePullRequest'; TrustedAuthors = @($ForkOwner); SearchLimit = 30 }
    }
    foreach ($K in $ExtraConfig.Keys) { $Cfg[$K] = $ExtraConfig[$K] }

    return [pscustomobject]@{
      Id           = $Id
      Config       = $Cfg
      ManifestPath = $ManifestPath
      Reader       = $Reader
      Writer       = $Writer
      PullRequest  = $Target
      State        = $State
    }
  }
}

Describe 'Stage 7.1 — Bidirectional plugin coexistence & activated preset gates' -Tag Unit, Offline {
  It 'runs WinGet.Publication cleanly in a fresh process WITHOUT WinGet.Submission loaded' {
    $Tmp = Join-Path $TestDrive 'sub1-pub-only.ps1'
    Set-Content -LiteralPath $Tmp -Value @"
`$ErrorActionPreference = 'Stop'
Set-Location '$($Script:RepoRoot)'
`$SandboxDir = Join-Path '$($Script:RepoRoot)' 'Sandbox'
`$null = New-Item -Path `$SandboxDir -ItemType Directory -Force
`$Preset = Join-Path `$SandboxDir ("stage71-pub-only-" + [guid]::NewGuid().ToString('N') + '.yaml')
Set-Content -LiteralPath `$Preset @'
- id: builtin
  name: core:plugin-store
  config:
    path: ../Modules/Dumplings.Plugins
- id: tok
  name: Credentials.Token
  config:
    Backend: Environment
    EnvironmentVariable: GH_DUMPLINGS_TOKEN
    AllowMissing: true
- id: repo
  name: WinGet.Repository.GitHub
  config:
    Owner: microsoft
    Repository: winget-pkgs
    Ref: master
    ManifestPath: manifests
  bind:
    credential.token: tok
- id: pub
  name: WinGet.Publication
  config:
    Mode: PullRequest
    BaseRef: master
    ForkBaseRef: master
  bind:
    read: repo
    write: repo
    pullRequest: repo
'@
Import-Module './Core/Libraries/PluginStore.psm1' -Force
Import-Module './Core/Libraries/PluginRuntime.psm1' -Force
`$Plan = Get-DumplingsPluginLoadPlan -Path `$Preset
`$Scope = [Dumplings.Core.ResourceScope]::new('pub-only')
try {
  `$null = . './Core/Libraries/Import-DumplingsPluginLoadPlan.ps1' -Plan `$Plan -Scope `$Scope -PassThru
  if (Get-Module -Name 'WinGetSubmission','WinGetPendingPackage') { throw 'WinGet.Submission must NOT be loaded!' }
  `$d = ConvertTo-WinGetPublicationReleaseDate '2026-12-16T08:00:00Z'
  if (`$d -cne '2026-12-16') { throw "Unexpected release date: `$d" }
  `$expanded = @(ConvertTo-WinGetPendingPackageFileChange -File @([pscustomobject]@{ filename = 'manifests/e/Ex/App/2.0/Ex.App.yaml'; previous_filename = 'manifests/e/Ex/App/1.0/Ex.App.yaml'; status = 'renamed' }))
  if (`$expanded.Count -ne 2 -or `$expanded[0].status -cne 'added' -or `$expanded[1].status -cne 'removed') { throw 'Rename expansion failed' }
  # Exercise actual Invoke-WinGetManifestPublication end-to-end without WinGet.Submission loaded!
  `$DocsV1 = @{
    Version   = "PackageIdentifier: Ex.App`nPackageVersion: 1.0.0`nDefaultLocale: en-US`nManifestType: version`nManifestVersion: 1.10.0`n"
    Installer = "PackageIdentifier: Ex.App`nPackageVersion: 1.0.0`nInstallers:`n- Architecture: x64`n  InstallerType: inno`n  InstallerUrl: https://example.test/1.exe`n  InstallerSha256: `$('A' * 64)`nManifestType: installer`nManifestVersion: 1.10.0`n"
    Locale    = @{ 'en-US' = "PackageIdentifier: Ex.App`nPackageVersion: 1.0.0`nPackageLocale: en-US`nPublisher: Ex`nPackageName: App`nLicense: MIT`nShortDescription: App`nManifestType: defaultLocale`nManifestVersion: 1.10.0`n" }
  }
  `$FakeReader = [pscustomobject]@{}
  `$FakeReader | Add-Member ScriptMethod GetVersions { param(`$id) @{ Status = 'Found'; Versions = @('1.0.0'); Provenance = @{} } }
  `$FakeReader | Add-Member ScriptMethod ReadManifests { param(`$id, `$v) @{ Status = 'Found'; Documents = `$DocsV1; Provenance = @{ Revision = ('1' * 40) } } }.GetNewClosure()
  `$FakeWriter = [pscustomobject]@{}
  `$FakeWriter | Add-Member ScriptMethod GetDescriptor { @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } }
  `$FakeWriter | Add-Member ScriptMethod GetIdentity { @{ Kind = 'GitHub'; RepositoryId = 2001; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } }
  `$FakeWriter | Add-Member ScriptMethod GetHead { param(`$r) @{ Sha = ('1' * 40); TreeSha = ('2' * 40) } }
  `$FakeWriter | Add-Member ScriptMethod Commit { param(`$r, `$s, `$c) ('3' * 40) }
  `$FakePub = [pscustomobject]@{
    Id = 'pub-commit'; ManifestPath = 'manifests'; Reader = `$FakeReader; Writer = `$FakeWriter; PullRequest = `$null
    Config = @{ Mode = 'Commit'; Branch = 'master' }
  }
  `$Global:DumplingsSessionStorage = [ordered]@{ ClaimNamespaces = [Collections.Concurrent.ConcurrentDictionary[string, Collections.Concurrent.ConcurrentDictionary[string, string]]]::new([StringComparer]::Ordinal) }
  `$FakeTask = [pscustomobject]@{
    Name = 'Ex.App'; Config = @{ WinGetIdentifier = 'Ex.App'; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
    CurrentState = [ordered]@{ Version = '2.0.0'; ReleaseTime = '2026-12-16'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/2.exe'; InstallerSha256 = ('B' * 64) }); Locale = @() }
    InstallerFiles = @{}
  }
  `$PubRes = Invoke-WinGetManifestPublication -Publication `$FakePub -Task `$FakeTask -SkipInstallerAnalysis
  if (`$PubRes.Status -cne 'Committed') { throw "Expected Committed from Invoke-WinGetManifestPublication, got `$(`$PubRes.Status)" }
  'PUB_ONLY_OK'
} finally {
  `$Scope.Dispose()
  if (Test-Path -LiteralPath `$Preset) { Remove-Item -LiteralPath `$Preset -Force -ErrorAction Ignore }
}
"@
    $Out = & pwsh -NoProfile -File $Tmp 2>&1
    $LASTEXITCODE | Should -Be 0 -Because ($Out -join "`n")
    ($Out -join "`n") | Should -Match 'PUB_ONLY_OK'
  }

  It 'preserves Mode and BaseRef for dictionary-backed commit publications targeting distinct branches' {
    $Writer = [pscustomobject]@{}
    $Writer | Add-Member ScriptMethod GetDescriptor { @{ Kind = 'GitHub'; Owner = 'Contoso'; Repository = 'winget-pkgs'; ManifestPath = 'manifests' } }
    $PubStable = @{ Id = 'pub-stable'; Writer = $Writer; Config = @{ Mode = 'Commit'; Branch = 'stable' } }
    $PubTesting = @{ Id = 'pub-testing'; Writer = $Writer; Config = @{ Mode = 'Commit'; Branch = 'testing' } }

    $DescStable = Get-WinGetPublicationDescriptor -Publication $PubStable
    $DescTesting = Get-WinGetPublicationDescriptor -Publication $PubTesting
    $DescStable.Mode | Should -BeExactly 'Commit'
    $DescStable.BaseRef | Should -BeExactly 'stable'
    $DescTesting.Mode | Should -BeExactly 'Commit'
    $DescTesting.BaseRef | Should -BeExactly 'testing'

    $Selected = @(Select-WinGetTaskPublications -Publications @($PubStable, $PubTesting) -Config @{ WinGetIdentifier = 'Contoso.App' })
    $Selected.Count | Should -Be 2
  }

  It 'supports generic Dictionary[string, object] publications, Config, and Descriptors without Contains overload errors' {
    $Desc1 = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    $Desc1['Kind'] = 'GitHub'
    $Desc1['Owner'] = 'Contoso'
    $Desc1['Repository'] = 'winget-pkgs'
    $Desc1['ManifestPath'] = 'manifests'

    $Cfg1 = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    $Cfg1['Mode'] = 'Commit'
    $Cfg1['Branch'] = 'stable'

    $Pub1 = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    $Pub1['Id'] = 'generic-stable'
    $Pub1['Config'] = $Cfg1
    $Pub1['Descriptor'] = $Desc1

    $TaskCfg = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    $TaskCfg['WinGetIdentifier'] = 'Contoso.App'
    $TaskCfg['WinGetRootPath'] = 'manifests'

    $Resolved = Get-WinGetPublicationDescriptor -Publication $Pub1
    $Resolved.Id | Should -BeExactly 'generic-stable'
    $Resolved.Mode | Should -BeExactly 'Commit'
    $Resolved.BaseRef | Should -BeExactly 'stable'
    $Resolved.ManifestPath | Should -BeExactly 'manifests'

    $Selected = @(Select-WinGetTaskPublications -Publications @($Pub1) -Config $TaskCfg)
    $Selected.Count | Should -Be 1
  }

  It 'saves receipts and resumes pending publication plans for disk-backed dictionary tasks while excluding detached views and dynamic children' {
    $DictDir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $DictDir -ItemType Directory -Force
    $DictScript = Join-Path $DictDir 'Script.ps1'
    Set-Content -LiteralPath $DictScript -Value ''

    $OpenedPrs = [Collections.Generic.List[string]]::new()
    $WriterId = @{ Kind = 'GitHub'; RepositoryId = 5001; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' }
    $DestId = @{ Kind = 'GitHub'; RepositoryId = 5002; Owner = 'microsoft'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' }
    $FakeWriter = [pscustomobject]@{}
    $FakeWriter | Add-Member ScriptMethod GetDescriptor { $WriterId.Clone() }.GetNewClosure()
    $FakeWriter | Add-Member ScriptMethod GetIdentity { $WriterId.Clone() }.GetNewClosure()
    $FakeWriter | Add-Member ScriptMethod GetHead { param($r) @{ Sha = '1' * 40; TreeSha = '2' * 40 } }
    $FakeWriter | Add-Member ScriptMethod EnsureBranch { param($b, $s) $b }
    $FakeWriter | Add-Member ScriptMethod FastForward { param($b, $s) }
    $FakeWriter | Add-Member ScriptMethod Commit { param($r, $s, $c) '3' * 40 }
    $FakePr = [pscustomobject]@{}
    $FakePr | Add-Member ScriptMethod GetDescriptor { $DestId.Clone() }.GetNewClosure()
    $FakePr | Add-Member ScriptMethod GetIdentity { $DestId.Clone() }.GetNewClosure()
    $FakePr | Add-Member ScriptMethod GetHead { param($r) @{ Sha = '1' * 40; TreeSha = '2' * 40 } }
    $FakePr | Add-Member ScriptMethod GetAuthenticatedUser { @{ login = 'spectobot' } }
    $FakePr | Add-Member ScriptMethod FindPackagePullRequests { param($id, $v, $lim, $strict) @() }
    $FakePr | Add-Member ScriptMethod FindPullRequests { param($o, $b, $base) @() }
    $FakePr | Add-Member ScriptMethod OpenPullRequest {
      param($Req)
      $OpenedPrs.Add([string]$Req.Title)
      @{ number = 777; html_url = 'https://github.com/microsoft/winget-pkgs/pull/777'; state = 'open'; head = @{ sha = '3' * 40 }; base = @{ ref = 'master'; sha = '1' * 40 } }
    }.GetNewClosure()
    $FakePub = [pscustomobject]@{
      Id           = 'dict-resume-pub'
      ManifestPath = 'manifests'
      Reader       = $null
      Writer       = $FakeWriter
      PullRequest  = $FakePr
      Config       = [ordered]@{ Mode = 'PullRequest'; BaseRef = 'master'; ForkBaseRef = 'master' }
    }

    $DictServices = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    $DictServices['publish'] = @($FakePub)
    $DictCfg = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    $DictCfg['WinGetIdentifier'] = 'Contoso.DictResume'

    $DictTask = [ordered]@{
      Name       = 'Contoso.DictResume'
      Path       = $DictDir
      ScriptPath = $DictScript
      Config     = $DictCfg
      Services   = $DictServices
      TaskData   = $null
      Logs       = [Collections.Generic.List[string]]::new()
    }

    $SavedPref = $Global:DumplingsPreference
    $SavedSession = $Global:DumplingsSessionStorage
    try {
      $Global:DumplingsPreference = @{ EnableWrite = $true; EnableSubmit = $true; Dry = $false }
      $Global:DumplingsSessionStorage = @{ ClaimNamespaces = [Collections.Concurrent.ConcurrentDictionary[string, Collections.Concurrent.ConcurrentDictionary[string, string]]]::new([StringComparer]::Ordinal) }
      # Detached view (StateOwner = $null) and dynamic child (IsDynamic = $true) must NOT persist receipts.
      $DetachedDict = Copy-Object $DictTask
      $DetachedDict['StateOwner'] = $null
      Save-WinGetPublicationReceipt -Task $DetachedDict -Receipt ([ordered]@{ TargetId = 'dict-resume-pub'; Status = 'Submitted'; PackageIdentifier = 'Contoso.DictResume'; PackageVersion = '1.0' })
      [IO.File]::Exists((Join-Path $DictDir 'Data.yaml')) | Should -BeFalse

      $DynamicDict = Copy-Object $DictTask
      $DynamicDict['IsDynamic'] = $true
      Save-WinGetPublicationReceipt -Task $DynamicDict -Receipt ([ordered]@{ TargetId = 'dict-resume-pub'; Status = 'Submitted'; PackageIdentifier = 'Contoso.DictResume'; PackageVersion = '1.0' })
      [IO.File]::Exists((Join-Path $DictDir 'Data.yaml')) | Should -BeFalse

      # Disk-backed dictionary task saves receipt and pending publication plan to Data.yaml and resumes it.
      $Binding = Get-WinGetPublicationBinding -Publication $FakePub
      $Data = Get-DumplingsTaskData -Context $DictTask
      $Data['PendingPublicationPlans'] = [ordered]@{
        'plan-1' = [ordered]@{
          TargetBinding     = $Binding
          PackageIdentifier = 'Contoso.DictResume'
          PackageVersion    = '2.0.0'
          SourceVersion     = '2.0.0'
          SnapshotId        = 1L
          BaseRef           = 'master'
          Actions           = @([ordered]@{
              ActionId  = 'act-1'
              Kind      = 'BranchAction'
              Shape     = 'Update'
              Status    = 'Prepared'
              Branch    = 'contoso-dictresume-2.0.0'
              BaseSha   = ('1' * 40)
              Commit    = ('3' * 40)
              Message   = 'New version: Contoso.DictResume version 2.0.0'
              Title     = 'New version: Contoso.DictResume version 2.0.0'
              Body      = 'Resume test'
              Additions = [ordered]@{ 'manifests/c/Contoso/DictResume/2.0.0/Contoso.DictResume.yaml' = "PackageIdentifier: Contoso.DictResume`nPackageVersion: 2.0.0`n" }
              Deletions = @()
            })
        }
      }
      Save-DumplingsTaskData -Context $DictTask
      Save-WinGetPublicationReceipt -Task $DictTask -Receipt ([ordered]@{ TargetId = 'dict-resume-pub'; Status = 'Committed'; PackageIdentifier = 'Contoso.DictResume'; PackageVersion = '2.0.0' })
      [IO.File]::Exists((Join-Path $DictDir 'Data.yaml')) | Should -BeTrue

      # Reload into a fresh dictionary context and resume the pending plan.
      $ReloadedDict = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
      $ReloadedDict['Name'] = 'Contoso.DictResume'
      $ReloadedDict['Path'] = $DictDir
      $ReloadedDict['ScriptPath'] = $DictScript
      $ReloadedDict['Config'] = $DictCfg
      $ReloadedDict['Services'] = $DictServices
      $ReloadedDict['TaskData'] = $null
      $ReloadedDict['Logs'] = [Collections.Generic.List[string]]::new()
      $ReloadedDict['PublicationResults'] = [Collections.Generic.List[object]]::new()

      Resume-DumplingsTaskPublicationPlan -Context $ReloadedDict
      $OpenedPrs.Count | Should -Be 1
      $OpenedPrs[0] | Should -BeExactly 'New version: Contoso.DictResume version 2.0.0'
      $ReloadedDict['PublicationResults'].Count | Should -Be 1
      $ReloadedDict['PublicationResults'][0].Status | Should -BeExactly 'Submitted'
      $AfterData = Get-Content -LiteralPath (Join-Path $DictDir 'Data.yaml') -Raw | ConvertFrom-Yaml -Ordered
      $AfterData.Contains('PendingPublicationPlans') | Should -BeFalse

      # Path-only task (no ScriptPath) with warm preloaded generic Dictionary[string, object] TaskData
      # must save receipts, save pending plans, and resume/remove plans without IDictionary.Contains errors;
      # inline ScriptText tasks must still be excluded even when Path is set.
      $PathOnlyDir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
      $null = New-Item -Path $PathOnlyDir -ItemType Directory -Force
      $InlineDict = [ordered]@{
        Name       = 'Contoso.InlineOnly'
        Path       = $PathOnlyDir
        ScriptText = 'param($Context)'
        Config     = $DictCfg
        Services   = $DictServices
        TaskData   = $null
        Logs       = [Collections.Generic.List[string]]::new()
      }
      Save-WinGetPublicationReceipt -Task $InlineDict -Receipt ([ordered]@{ TargetId = 'dict-resume-pub'; Status = 'Submitted'; PackageIdentifier = 'Contoso.DictResume'; PackageVersion = '1.0' })
      [IO.File]::Exists((Join-Path $PathOnlyDir 'Data.yaml')) | Should -BeFalse

      $PathOnlyCfg = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
      $PathOnlyCfg['WinGetIdentifier'] = 'Contoso.PathOnlyWarm'
      $WarmTaskData = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
      $PathOnlyTask = [ordered]@{
        Name               = 'Contoso.PathOnlyWarm'
        Path               = $PathOnlyDir
        Config             = $PathOnlyCfg
        Services           = $DictServices
        TaskData           = $WarmTaskData
        Logs               = [Collections.Generic.List[string]]::new()
        PublicationResults = [Collections.Generic.List[object]]::new()
      }
      $WarmReceipt = [ordered]@{
        TargetId          = 'dict-resume-pub'
        Mode              = 'PullRequest'
        Writer            = $WriterId
        Destination       = $DestId
        BaseRef           = 'master'
        PackageIdentifier = 'Contoso.PathOnlyWarm'
        PackageVersion    = '2.1.0'
        ContentHash       = 'abc'
        Status            = 'Committed'
      }
      Save-WinGetPublicationReceipt -Task $PathOnlyTask -Receipt $WarmReceipt
      [IO.File]::Exists((Join-Path $PathOnlyDir 'Data.yaml')) | Should -BeTrue
      ([Collections.IDictionary]$WarmTaskData).Contains('Publications') | Should -BeTrue

      $WarmPlan = [ordered]@{
        TargetBinding     = $Binding
        PackageIdentifier = 'Contoso.PathOnlyWarm'
        PackageVersion    = '2.1.0'
        SourceVersion     = '2.1.0'
        SnapshotId        = 2L
        BaseRef           = 'master'
        Actions           = @([ordered]@{
            ActionId  = 'act-warm-1'
            Kind      = 'BranchAction'
            Shape     = 'Update'
            Status    = 'Prepared'
            Branch    = 'contoso-pathonlywarm-2.1.0'
            BaseSha   = ('1' * 40)
            Commit    = ('3' * 40)
            Message   = 'New version: Contoso.PathOnlyWarm version 2.1.0'
            Title     = 'New version: Contoso.PathOnlyWarm version 2.1.0'
            Body      = 'Warm generic TaskData resume test'
            Additions = [ordered]@{ 'manifests/c/Contoso/PathOnlyWarm/2.1.0/Contoso.PathOnlyWarm.yaml' = "PackageIdentifier: Contoso.PathOnlyWarm`nPackageVersion: 2.1.0`n" }
            Deletions = @()
          })
      }
      InModuleScope WinGet.Publication -Parameters @{ T = $PathOnlyTask; P = $WarmPlan } {
        Save-WinGetPendingPublicationPlan -Task $T -PlanKey 'plan-warm-1' -Plan $P
      }
      ([Collections.IDictionary]$WarmTaskData).Contains('PendingPublicationPlans') | Should -BeTrue
      # Swap PendingPublicationPlans to a generic Dictionary[string, object] too before resuming!
      $GenericPlans = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
      $GenericPlans['plan-warm-1'] = $WarmTaskData['PendingPublicationPlans']['plan-warm-1']
      $WarmTaskData['PendingPublicationPlans'] = $GenericPlans

      $ResumeWarmOut = @(Resume-DumplingsTaskPublicationPlan -Context $PathOnlyTask)
      $ResumeWarmOut.Count | Should -Be 0
      $OpenedPrs.Count | Should -Be 2
      $OpenedPrs[1] | Should -BeExactly 'New version: Contoso.PathOnlyWarm version 2.1.0'
      $PathOnlyTask['PublicationResults'].Count | Should -Be 1
      $PathOnlyTask['PublicationResults'][0].Status | Should -BeExactly 'Submitted'
      ([Collections.IDictionary]$WarmTaskData).Contains('PendingPublicationPlans') | Should -BeFalse
    } finally {
      $Global:DumplingsPreference = $SavedPref
      $Global:DumplingsSessionStorage = $SavedSession
    }
  }

  It 'activates Preset.yaml directly offline (without WinGet.Submission) and selects manifests vs fonts with zero network calls' {
    $Tmp = Join-Path $TestDrive 'sub3-activated-preset.ps1'
    Set-Content -LiteralPath $Tmp -Value @"
`$ErrorActionPreference = 'Stop'
Set-Location '$($Script:RepoRoot)'
Import-Module './Core/Libraries/PluginStore.psm1' -Force
Import-Module './Core/Libraries/PluginRuntime.psm1' -Force
`$Plan = Get-DumplingsPluginLoadPlan -Path './Preset.yaml'
`$Scope = [Dumplings.Core.ResourceScope]::new('test-stage71')
try {
  `$Load = . './Core/Libraries/Import-DumplingsPluginLoadPlan.ps1' -Plan `$Plan -Scope `$Scope -PassThru
  `$Pubs = @(
    `$Load.Runtime.Resolve('winget.manifest.publication', 'winget-publication')
    `$Load.Runtime.Resolve('winget.manifest.publication', 'winget-fonts-publication')
  )
  if (`$Pubs.Count -ne 2) { throw "Expected 2 publications (manifests + fonts), got `$(`$Pubs.Count)" }
  `$Man = @(Select-WinGetTaskPublications -Publications `$Pubs -Config @{ WinGetIdentifier = 'Contoso.App' })
  if (`$Man.Count -ne 1 -or `$Man[0].Id -cne 'winget-publication') { throw "Bad manifests route: `$(`$Man.Id -join ',')" }
  `$Fonts = @(Select-WinGetTaskPublications -Publications `$Pubs -Config @{ WinGetIdentifier = 'Contoso.Font'; WinGetRootPath = 'fonts' })
  if (`$Fonts.Count -ne 1 -or `$Fonts[0].Id -cne 'winget-fonts-publication') { throw "Bad fonts route: `$(`$Fonts.Id -join ',')" }
  `$Empty = @(Select-WinGetTaskPublications -Publications @() -Config @{ WinGetIdentifier = 'Contoso.App' })
  if (`$Empty.Count -ne 0) { throw 'Empty binding must stay disabled' }
  `$ThrewUnknown = `$false
  try { `$null = Select-WinGetTaskPublications -Publications `$Pubs -Config @{ WinGetIdentifier = 'Contoso.Bad'; WinGetRootPath = 'unknown' } } catch { `$ThrewUnknown = `$true }
  if (-not `$ThrewUnknown) { throw 'Unknown root must fail closed' }
  'ACTIVATED_PRESET_OK'
} finally {
  `$Scope.Dispose()
}
"@
    $Out = & pwsh -NoProfile -File $Tmp 2>&1
    $LASTEXITCODE | Should -Be 0 -Because ($Out -join "`n")
    ($Out -join "`n") | Should -Match 'ACTIVATED_PRESET_OK'
  }
}

Describe 'Stage 7.1 — Route isolation, HistoricalUpdate, IgnorePRCheck, and StatusReport' -Tag Unit, Offline {
  BeforeEach {
    $Global:DumplingsPreference = @{ EnableWrite = $true; EnableSubmit = $true; EnableMessage = $false; Dry = $false; Force = $false; IgnorePRCheck = $false }
    $Global:DumplingsSessionStorage = [ordered]@{
      ClaimNamespaces = [Collections.Concurrent.ConcurrentDictionary[string, Collections.Concurrent.ConcurrentDictionary[string, string]]]::new([StringComparer]::Ordinal)
    }
    $Global:DumplingsOutput = Join-Path $TestDrive ("out-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $Global:DumplingsOutput -ItemType Directory -Force
  }

  It 'routes manifests vs fonts cleanly across submission, Ice registration, recoverable intent, and StatusReport without network calls during selection' {
    $PubMan = New-FakePubService -Id 'winget-publication' -ManifestPath 'manifests'
    $PubFonts = New-FakePubService -Id 'winget-fonts-publication' -ManifestPath 'fonts'
    $PubMan.State.ForbidNetwork = $true
    $PubFonts.State.ForbidNetwork = $true

    $SelectedMan = @(Select-WinGetTaskPublications -Publications @($PubMan, $PubFonts) -Config @{ WinGetIdentifier = 'Contoso.App' })
    $SelectedMan.Count | Should -Be 1
    $SelectedMan[0].Id | Should -BeExactly 'winget-publication'

    $SelectedFonts = @(Select-WinGetTaskPublications -Publications @($PubMan, $PubFonts) -Config @{ WinGetIdentifier = 'Contoso.Font'; WinGetRootPath = 'fonts' })
    $SelectedFonts.Count | Should -Be 1
    $SelectedFonts[0].Id | Should -BeExactly 'winget-fonts-publication'

    # Now allow network for real submission + Ice + StatusReport
    $PubMan.State.ForbidNetwork = $false
    $PubFonts.State.ForbidNetwork = $false
    $Dir = Join-Path $TestDrive ("route-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $Dir -ItemType Directory -Force
    Set-Content -LiteralPath (Join-Path $Dir 'Script.ps1') 'param($Context)'
    Set-Content -LiteralPath (Join-Path $Dir 'Ice.ps1') 'param($Target, $Lookup, $Fields, $Response) @{}'

    $Task = New-DumplingsPackageTaskContext -Properties @{
      Name     = 'Contoso.App'
      Path     = $Dir
      Services = @{ publish = @($PubMan, $PubFonts) }
      Config   = [ordered]@{
        Type = 'PackageTask'; WinGetIdentifier = 'Contoso.App'; StateFormat = 2
        WinGetInstallerAcquisitionPolicy = 'CachedOnly'
        Ice = @{ Fields = @('ReleaseNotes'); RetryRuns = 2 }
      }
    }
    try {
      $Task.LastState = [ordered]@{ Version = '1.0.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/app-1.0.0.exe'; InstallerSha256 = ('A' * 64) }); Locale = @() }
      $Task.CurrentState = [ordered]@{ Version = '2.0.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/app-2.0.0.exe'; InstallerSha256 = ('B' * 64) }); Locale = @() }
      $Upd = Get-DumplingsTaskUpdate -Context $Task -RecordCheck
      Register-DumplingsTaskIce -Context $Task -Target @{ PackageIdentifier = 'Contoso.App'; PackageVersion = '2.0.0'; SourceVersion = '2.0.0'; PackageLocale = 'en-US' } -Lookup @{ Key = 'v2' } -Update $Upd
      @($Task.IceSnapshot.Target.PublicationBindings).Count | Should -Be 1
      $Task.IceSnapshot.Target.PublicationBindings[0].Destination.ManifestPath | Should -BeExactly 'manifests'

      Complete-DumplingsTaskUpdate -Context $Task -Update $Upd -RecoverableSubmission
      $PubFonts.State.Calls.Count | Should -Be 0
      $Task.PublicationResults.Count | Should -Be 1
      $Task.PublicationResults[0].TargetId | Should -BeExactly 'winget-publication'
      $Task.PublicationResults[0].Status | Should -BeExactly 'Submitted'
      @($Task.CurrentState.FullSubmissionIntent.PublicationBindings).Count | Should -Be 1

      # StatusReport must NOT mark winget-fonts-publication as Missing!
      $Storage = @{}
      Register-DumplingsTaskStatus -Storage $Storage -TaskName 'Contoso.App' -Task $Task
      $Rec = $Storage['__DumplingsTaskStatusRecords']['Contoso.App']
      $Rec.Submitted | Should -BeTrue
      $Rec.SubmissionStatus | Should -BeExactly 'Submitted'
    } finally {
      $Task.ArtifactOwner.Dispose()
    }
  }

  It 'enforces HistoricalUpdate = $true on WinGet.Publication: updates exact v1 baseline, preserves v1 ReleaseNotes, deletes zero v2 files, and rejects missing version' {
    $Pub = New-FakePubService -VersionsMap @{
      '1.0.0' = @{ Version = '1.0.0'; ReleaseNotes = 'Old v1 notes'; Url = 'https://example.test/live/app-1.0.0.exe' }
      '2.0.0' = @{ Version = '2.0.0'; ReleaseNotes = 'New v2 notes'; Url = 'https://example.test/live/app-2.0.0.exe' }
    }
    $Task = [pscustomobject]@{
      Name         = 'Contoso.App#archive-1.0.0'
      IsDynamic    = $true
      ParentTask   = 'Contoso.App'
      ScriptPath   = $null
      Config       = [ordered]@{ WinGetIdentifier = 'Contoso.App'; WinGetInstallerAcquisitionPolicy = 'CachedOnly'; HistoricalUpdate = $true }
      CurrentState = [ordered]@{
        Version   = '1.0.0'
        Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/archive/app-1.0.0.exe'; InstallerSha256 = ('C' * 64) })
        Locale    = @()
      }
      InstallerFiles = @{}
    }
    $Res = Invoke-WinGetManifestPublication -Publication $Pub -Task $Task -SkipInstallerAnalysis
    $Res.Status | Should -BeExactly 'Submitted'
    $Res.ActionShape | Should -BeExactly 'Update'
    @($Res.Deletions).Count | Should -Be 0
    $Res.Contains('RemovalReceipts') | Should -BeFalse
    $Res.Content.Locale['en-US'] | Should -Match 'Old v1 notes'
    $Res.Content.Locale['en-US'] | Should -Not -Match 'New v2 notes'
    $Res.Content.Installer | Should -Match 'https://example\.test/archive/app-1\.0\.0\.exe'
    $Pub.State.OpenPrCalls | Should -Be 1

    # Missing historical version fails closed before any write!
    $Task.CurrentState.Version = '0.9.0'
    { Invoke-WinGetManifestPublication -Publication $Pub -Task $Task -SkipInstallerAnalysis } | Should -Throw '*HistoricalUpdate requires exact published version*'
  }

  It 'enforces IgnorePRCheck OR-semantics (global Force beats task false), candidate-version blocking, and forbids bypass under -IsRecovery' {
    $Pub = New-FakePubService
    $Pub.State.BlockingPrs = @(
      [pscustomobject]@{
        number = 77; state = 'open'; base = @{ ref = 'master'; sha = $Pub.State.BaseSha }; head = @{ ref = 'b1'; sha = ('9' * 40) }
        user = @{ login = 'OtherBot' }
        Files = @([pscustomobject]@{ filename = 'manifests/c/Contoso/App/2.0.0/Contoso.App.yaml'; status = 'added' })
      }
    )
    $Task = [pscustomobject]@{
      Name           = 'Contoso.App'
      Config         = [ordered]@{ WinGetIdentifier = 'Contoso.App'; WinGetInstallerAcquisitionPolicy = 'CachedOnly'; IgnorePRCheck = $false }
      CurrentState   = [ordered]@{ Version = '2.0.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/app-2.0.0.exe'; InstallerSha256 = ('B' * 64) }); Locale = @() }
      InstallerFiles = @{}
    }

    # Blocked when Force=false & IgnorePRCheck=false
    $Blocked = Invoke-WinGetManifestPublication -Publication $Pub -Task $Task -SkipInstallerAnalysis
    $Blocked.Status | Should -BeExactly 'BlockedByPullRequest'

    # Global Force=true overrides explicit task IgnorePRCheck=false (OR-semantics!)
    $Global:DumplingsPreference.Force = $true
    $Bypassed = Invoke-WinGetManifestPublication -Publication $Pub -Task $Task -SkipInstallerAnalysis -Dry
    $Bypassed.Status | Should -BeExactly 'Planned'

    # Recovery NEVER bypasses blocking PRs even when Force=true and task IgnorePRCheck=true!
    $Task.Config.IgnorePRCheck = $true
    { Invoke-WinGetManifestPublication -Publication $Pub -Task $Task -SkipInstallerAnalysis -IsRecovery } | Should -Throw '*blocked by open pull request*'

    # Unrelated blocking PR for version 1.5.0 does NOT block candidate 2.0.0!
    $Global:DumplingsPreference.Force = $false
    $Task.Config.IgnorePRCheck = $false
    $Pub.State.BlockingPrs = @(
      [pscustomobject]@{
        number = 88; state = 'open'; base = @{ ref = 'master'; sha = $Pub.State.BaseSha }; head = @{ ref = 'b2'; sha = ('8' * 40) }
        user = @{ login = 'OtherBot' }
        Files = @([pscustomobject]@{ filename = 'manifests/c/Contoso/App/1.5.0/Contoso.App.yaml'; status = 'added' })
      }
    )
    $Unblocked = Invoke-WinGetManifestPublication -Publication $Pub -Task $Task -SkipInstallerAnalysis -Dry
    $Unblocked.Status | Should -BeExactly 'Planned'
  }

  It 'surfaces Altova rename and Bluebeam secondary partial failure accurately in StatusReport and protects legacy primary receipt slot' {
    $Pub = New-FakePubService
    $Dir = Join-Path $TestDrive ("multi-id-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $Dir -ItemType Directory -Force
    Set-Content -LiteralPath (Join-Path $Dir 'Script.ps1') 'param($Context)'

    $Task = New-DumplingsPackageTaskContext -Properties @{
      Name     = 'Bluebeam.Revu.21'
      Path     = $Dir
      Services = @{ publish = @($Pub) }
      Config   = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Bluebeam.Revu.21'; StateFormat = 2; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
    }
    try {
      $Task.SnapshotId = 1L
      $Task.CurrentState = [ordered]@{ Version = '21.1.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/revu-21.1.exe'; InstallerSha256 = ('B' * 64) }); Locale = @() }
      # Primary submission succeeds
      Submit-DumplingsTaskManifest -Context $Task
      # Secondary submission for OCR package is blocked by a competing PR
      $Pub.State.BlockingPrs = @(
        [pscustomobject]@{
          number = 91; state = 'open'; base = @{ ref = 'master'; sha = $Pub.State.BaseSha }; head = @{ ref = 'b3'; sha = ('7' * 40) }
          user = @{ login = 'OtherBot' }
          Files = @([pscustomobject]@{ filename = 'manifests/b/Bluebeam/Revu/21/OCR/21.1.0/Bluebeam.Revu.21.OCR.yaml'; status = 'added' })
        }
      )
      Submit-DumplingsTaskManifest -Context $Task -SubmissionOptions @{ WinGetIdentifier = 'Bluebeam.Revu.21.OCR' }

      $Task.PublicationResults.Count | Should -Be 2
      $Storage = @{}
      Register-DumplingsTaskStatus -Storage $Storage -TaskName 'Bluebeam.Revu.21' -Task $Task
      $Rec = $Storage['__DumplingsTaskStatusRecords']['Bluebeam.Revu.21']
      $Rec.Submitted | Should -BeFalse
      $Rec.SubmissionStatus | Should -BeExactly 'Partial:1/2'

      # Altova rename: WinGetIdentifier=Altova.MapForce.2026 -> WinGetNewPackageIdentifier=Altova.MapForce.2027
      $Pub.State.BlockingPrs = @()
      $TaskAlt = New-DumplingsPackageTaskContext -Properties @{
        Name     = 'Altova.MapForce'
        Path     = $Dir
        Services = @{ publish = @($Pub) }
        Config   = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Altova.MapForce.2026'; StateFormat = 2; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
      }
      try {
        $TaskAlt.CurrentState = [ordered]@{ Version = '2027.1'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/mf-2027.exe'; InstallerSha256 = ('D' * 64) }); Locale = @() }
        Submit-DumplingsTaskManifest -Context $TaskAlt -SubmissionOptions @{ WinGetNewPackageIdentifier = 'Altova.MapForce.2027' }
        $Storage2 = @{}
        Register-DumplingsTaskStatus -Storage $Storage2 -TaskName 'Altova.MapForce' -Task $TaskAlt
        $Storage2['__DumplingsTaskStatusRecords']['Altova.MapForce'].Submitted | Should -BeTrue
        $Storage2['__DumplingsTaskStatusRecords']['Altova.MapForce'].SubmissionStatus | Should -BeExactly 'Submitted'
      } finally { $TaskAlt.ArtifactOwner.Dispose() }
    } finally {
      $Task.ArtifactOwner.Dispose()
    }
  }
}

Describe 'Stage 7.1 — Pre-write Prepared recovery, guarded task:before hook, and reverse cutover' -Tag Unit, Offline {
  BeforeEach {
    $Global:DumplingsPreference = @{ EnableWrite = $true; EnableSubmit = $true; EnableMessage = $false; Dry = $false; Force = $false; IgnorePRCheck = $false }
    $Global:DumplingsSessionStorage = [ordered]@{
      ClaimNamespaces = [Collections.Concurrent.ConcurrentDictionary[string, Collections.Concurrent.ConcurrentDictionary[string, string]]]::new([StringComparer]::Ordinal)
    }
    $Global:DumplingsOutput = Join-Path $TestDrive ("out-rec-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $Global:DumplingsOutput -ItemType Directory -Force
  }

  It 'recovers a single-action in-place PR update whose commit succeeded remotely and then threw, updating title ONCE on unchanged next poll' {
    $Pub = New-FakePubService -VersionsMap @{
      '1.0.0' = @{ Version = '1.0.0'; ReleaseNotes = 'Base'; Url = 'https://example.test/app-1.0.0.exe' }
    }
    $OrigSha = ('4' * 40)
    $PfxOld = Get-WinGetGitHubPackagePath -PackageIdentifier 'Tencent.TencentDocs' -PackageVersion '2.0.0' -RootPath 'manifests'
    $ExistingPr = [pscustomobject]@{
      number = 55; html_url = 'https://github.com/microsoft/winget-pkgs/pull/55'; state = 'open'; merged = $false; draft = $false
      title = 'Tencent.TencentDocs version 2.0.0'; user = @{ login = 'SpecterShell' }
      head = @{ ref = 'dumplings/tencent-2.0.0'; sha = $OrigSha; repo = @{ id = 2001; default_branch = 'master' } }
      base = @{ ref = 'master'; sha = $Pub.State.BaseSha; repo = @{ id = 1001 } }
      changed_files = 3; updated_at = '2026-12-16T00:00:00Z'
      Files = @(
        [pscustomobject]@{ filename = "$PfxOld/Tencent.TencentDocs.yaml"; status = 'added' }
        [pscustomobject]@{ filename = "$PfxOld/Tencent.TencentDocs.installer.yaml"; status = 'added' }
        [pscustomobject]@{ filename = "$PfxOld/Tencent.TencentDocs.locale.en-US.yaml"; status = 'added' }
      )
    }
    $Pub.State.PullRequests[55] = $ExistingPr
    $Pub.State.OpenPrs = @($ExistingPr)
    $Pub.State.Branches['dumplings/tencent-2.0.0'] = $OrigSha
    # Accept commit remotely, then throw to simulate a lost HTTP response!
    $Pub.State.FailOnCommitCall = 1
    $Pub.State.CommitAcceptedThenThrow = $true

    $Dir = Join-Path $TestDrive ("inplace-rec-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $Dir -ItemType Directory -Force
    Set-Content -LiteralPath (Join-Path $Dir 'Script.ps1') 'param($Context)'

    $Task = New-DumplingsPackageTaskContext -Properties @{
      Name     = 'Tencent.TencentDocs'
      Path     = $Dir
      Services = @{ publish = @($Pub) }
      Config   = [ordered]@{
        Type = 'PackageTask'; WinGetIdentifier = 'Tencent.TencentDocs'; StateFormat = 2
        WinGetExistingPackageAction = 'UpdatePullRequest'; WinGetInstallerAcquisitionPolicy = 'CachedOnly'
      }
    }
    try {
      $Task.SnapshotId = 1L
      $Task.CurrentState = [ordered]@{ Version = '2.1.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/td-2.1.exe'; InstallerSha256 = ('E' * 64) }); Locale = @() }
      { Invoke-WinGetManifestPublication -Publication $Pub -Task $Task -SkipInstallerAnalysis } | Should -Throw '*Simulated lost commit HTTP response*'
      $Pub.State.CommitCalls | Should -Be 1
      $Pub.State.TitleCalls | Should -Be 0

      # PendingPublicationPlans holds the pre-write Prepared record with full Additions!
      $Data = Get-DumplingsTaskData -Context $Task
      $Data.PendingPublicationPlans.Count | Should -Be 1

      # Run 2 (unchanged poll): fresh task context invokes Resume-DumplingsTaskPublicationPlan
      $Pub.State.FailOnCommitCall = 0
      $Global:DumplingsSessionStorage.ClaimNamespaces.Clear()
      $Task2 = New-DumplingsPackageTaskContext -Properties @{
        Name     = 'Tencent.TencentDocs'
        Path     = $Dir
        Services = @{ publish = @($Pub) }
        Config   = Copy-Object $Task.Config
      }
      try {
        Resume-DumplingsTaskPublicationPlan -Context $Task2
        # ZERO second commit, ZERO new PR, title updated ONCE!
        $Pub.State.CommitCalls | Should -Be 1
        $Pub.State.OpenPrCalls | Should -Be 0
        $Pub.State.TitleCalls | Should -Be 1
        $ExistingPr.title | Should -BeExactly 'New version: Tencent.TencentDocs version 2.1.0'
        $Data2 = Get-DumplingsTaskData -Context $Task2
        $Data2.Contains('PendingPublicationPlans') | Should -BeFalse
      } finally { $Task2.ArtifactOwner.Dispose() }
    } finally { $Task.ArtifactOwner.Dispose() }
  }

  It 'recovers an interrupted multi-PR rollback plan on unchanged next poll without duplicating primary PR' {
    $Pub = New-FakePubService -VersionsMap @{
      '1.0.0' = @{ Version = '1.0.0'; ReleaseNotes = 'v1'; Url = 'https://example.test/app-1.0.exe' }
      '2.0.0' = @{ Version = '2.0.0'; ReleaseNotes = 'v2'; Url = 'https://example.test/app-2.0.exe' }
    }
    # Fail on OpenPullRequest #2 (the standalone removal PR after primary Update PR succeeds!)
    $Pub.State.FailOnOpenPrCall = 2

    $Dir = Join-Path $TestDrive ("rollback-rec-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $Dir -ItemType Directory -Force
    Set-Content -LiteralPath (Join-Path $Dir 'Script.ps1') 'param($Context)'

    $Task = New-DumplingsPackageTaskContext -Properties @{
      Name     = 'Contoso.Rollback'
      Path     = $Dir
      Services = @{ publish = @($Pub) }
      Config   = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.Rollback'; StateFormat = 2; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
    }
    try {
      $Task.SnapshotId = 1L
      $Task.CurrentState = [ordered]@{ Version = '1.0.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/app-1.0-fix.exe'; InstallerSha256 = ('F' * 64) }); Locale = @() }
      { Invoke-WinGetManifestPublication -Publication $Pub -Task $Task -SkipInstallerAnalysis } | Should -Throw '*Simulated OpenPullRequest failure*'
      $Pub.State.OpenPrCalls | Should -Be 2 # 1 succeeded (Update 1.0.0) + 1 failed (Remove 2.0.0)

      # Run 2 (unchanged poll): resumes ONLY the unfinished Remove 2.0.0 PR, does NOT repeat Update 1.0.0!
      $Pub.State.FailOnOpenPrCall = 0
      $Global:DumplingsSessionStorage.ClaimNamespaces.Clear()
      $Task2 = New-DumplingsPackageTaskContext -Properties @{
        Name     = 'Contoso.Rollback'
        Path     = $Dir
        Services = @{ publish = @($Pub) }
        Config   = Copy-Object $Task.Config
      }
      try {
        Resume-DumplingsTaskPublicationPlan -Context $Task2
        $Pub.State.OpenPrCalls | Should -Be 3 # Exactly 1 retry for Remove 2.0.0, NEVER repeating primary!
        $OpenTitles = @($Pub.State.PullRequests.Values | ForEach-Object { $_.title })
        @($OpenTitles | Where-Object { $_ -ceq 'Update: Contoso.Rollback version 1.0.0' }).Count | Should -Be 1
        @($OpenTitles | Where-Object { $_ -ceq 'Remove version: Contoso.Rollback version 2.0.0' }).Count | Should -Be 1
        (Get-DumplingsTaskData -Context $Task2).Contains('PendingPublicationPlans') | Should -BeFalse
      } finally { $Task2.ArtifactOwner.Dispose() }
    } finally { $Task.ArtifactOwner.Dispose() }
  }

  It 'guards the task:before hook cleanly against SF1 tasks and skipped SF2 tasks with pending work' {
    $Sf1Dir = Join-Path $TestDrive ("sf1-guard-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $Sf1Dir -ItemType Directory -Force
    Set-Content -LiteralPath (Join-Path $Sf1Dir 'Script.ps1') 'param($Context)'
    $Sf1Task = New-DumplingsPackageTaskContext -Properties @{
      Name = 'Legacy.Sf1'; Path = $Sf1Dir; Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Legacy.Sf1'; Skip = $false }
    }
    try {
      { Resume-DumplingsTaskPublicationPlan -Context $Sf1Task } | Should -Not -Throw
      (Test-Path -LiteralPath (Join-Path $Sf1Dir 'Data.yaml')) | Should -BeFalse
    } finally { $Sf1Task.ArtifactOwner.Dispose() }

    # Also validate Task.Package Runtime.ps1 task:before respects Skip on SF2 with pending plan!
    $Pub = New-FakePubService
    $Sf2Dir = Join-Path $TestDrive ("sf2-skip-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $Sf2Dir -ItemType Directory -Force
    Set-Content -LiteralPath (Join-Path $Sf2Dir 'Script.ps1') 'param($Context)'
    $Sf2Task = New-DumplingsPackageTaskContext -Properties @{
      Name = 'Skipped.Sf2'; Path = $Sf2Dir; Services = @{ publish = @($Pub) }
      Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Skipped.Sf2'; StateFormat = 2; Skip = $true }
    }
    try {
      $D = Get-DumplingsTaskData -Context $Sf2Task
      $D['PendingPublicationPlans'] = [ordered]@{ 'p1' = [ordered]@{ PackageIdentifier = 'Skipped.Sf2'; TargetBinding = (Get-WinGetPublicationBinding $Pub); Actions = @([ordered]@{ ActionIndex = 0; Kind = 'BranchAction'; Shape = 'Remove'; Status = 'Prepared'; RemoveVersion = '2.0.0' }) } }
      Save-DumplingsTaskData -Context $Sf2Task

      $RuntimeDef = . (Join-Path $Script:PluginsRoot 'Plugins/Task.Package/Runtime.ps1')
      $BeforeHandler = $null
      $MockRuntimeCtx = [pscustomobject]@{}
      $MockRuntimeCtx | Add-Member ScriptMethod On { param($Name, $Cb) if ($Name -eq 'task:before') { $Script:CapturedBefore = $Cb } }
      & $RuntimeDef.Apply $MockRuntimeCtx @{}
      & $Script:CapturedBefore ([pscustomobject]@{ Task = $Sf2Task; Preference = $Global:DumplingsPreference; InvocationId = 'run-skip-1' })
      $Pub.State.Calls.Count | Should -Be 0
    } finally { $Sf2Task.ArtifactOwner.Dispose() }
  }

  It 'enforces unified destination claim contention and recovers publication intent and Ice delivery cleanly' {
    $Pub = New-FakePubService
    $Dir = Join-Path $TestDrive ("reverse-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $Dir -ItemType Directory -Force
    Set-Content -LiteralPath (Join-Path $Dir 'Script.ps1') 'param($Context)'

    $Task = New-DumplingsPackageTaskContext -Properties @{
      Name     = 'Contoso.Reverse'
      Path     = $Dir
      Services = @{ publish = @($Pub) }
      Config   = [ordered]@{
        Type = 'PackageTask'; WinGetIdentifier = 'Contoso.Reverse'; StateFormat = 2
        WinGetInstallerAcquisitionPolicy = 'CachedOnly'
        Ice = @{ Fields = @('ReleaseNotes'); RetryRuns = 2 }
      }
    }
    try {
      $Binding = Get-WinGetPublicationBinding -Publication $Pub
      $Url = 'https://example.test/rev-2.0.exe'
      $Task.SnapshotId = 1L
      $Task.LastState = [ordered]@{
        Version = '2.0.0'
        Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Url; InstallerSha256 = ('B' * 64) })
        Locale = @()
        FullSubmissionIntent = [ordered]@{
          PublicationBindings = @($Binding)
          ReferenceIdentifier = 'Contoso.Reverse'
          PackageIdentifier   = 'Contoso.Reverse'
          PackageVersion      = '2.0.0'
          SourceVersion       = '2.0.0'
        }
      }

      # 1. Competing task claims the unified destination key -> Publication recovery MUST respect that claim!
      $CompDir = Join-Path $TestDrive ("comp-pub-" + [guid]::NewGuid().ToString('N'))
      $null = New-Item -Path $CompDir -ItemType Directory -Force
      Set-Content -LiteralPath (Join-Path $CompDir 'Script.ps1') 'param($Context)'
      $CompTask = New-DumplingsPackageTaskContext -Properties @{
        Name     = 'Competing.PubTask'
        Path     = $CompDir
        Services = @{ publish = @($Pub) }
        Config   = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.Reverse'; StateFormat = 2; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
      }
      try {
        $CompTask.CurrentState = [ordered]@{ Version = '2.0.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = $Url; InstallerSha256 = ('B' * 64) }); Locale = @() }
        Submit-DumplingsTaskManifest -Context $CompTask
      } finally { $CompTask.ArtifactOwner.Dispose() }

      $Pub.State.OpenPrCalls = 0
      (Resume-DumplingsTaskSubmission -Context $Task -SourceVersion '2.0.0' -InstallerUrl $Url) | Should -BeTrue
      $Task.PublicationResults[-1].Status | Should -BeExactly 'ClaimedByAnotherTask'
      $Pub.State.OpenPrCalls | Should -Be 0

      # 2. With claim free, Publication intent recovers cleanly via publish!
      $Global:DumplingsSessionStorage.ClaimNamespaces.Clear()
      $Pub.State.PullRequests.Clear()
      $Pub.State.Branches.Clear()
      $Pub.State.NextPrNumber = 100
      (Resume-DumplingsTaskSubmission -Context $Task -SourceVersion '2.0.0' -InstallerUrl $Url) | Should -BeTrue
      $Pub.State.OpenPrCalls | Should -Be 1
      $Task.PublicationResults[-1].Status | Should -BeExactly 'Submitted'

      # 3. Saved Publication Ice row resolves via publish and delivers!
      $IceBinding = Get-WinGetPublicationIceBinding -Publication $Pub
      $Item = [ordered]@{
        SnapshotId = 1L
        Target = [ordered]@{
          PackageIdentifier = 'Contoso.Reverse'; PackageVersion = '2.0.0'; SourceVersion = '2.0.0'; PackageLocale = 'en-US'
          PublicationBindings = @($IceBinding)
        }
        Values = [ordered]@{ ReleaseNotes = 'Recovered after resume' }
      }
      $Pfx2 = Get-WinGetGitHubPackagePath -PackageIdentifier 'Contoso.Reverse' -PackageVersion '2.0.0' -RootPath 'manifests'
      $Pub.State.PullRequests[100] | Add-Member NoteProperty Files @([pscustomobject]@{ filename = "$Pfx2/Contoso.Reverse.locale.en-US.yaml"; status = 'added' }) -Force
      $Pub.State.VersionsMap['2.0.0'] = @{ Version = '2.0.0'; ReleaseNotes = ''; Url = $Url }
      $IceOutcome = Submit-DumplingsPublicationIceMetadata -Context $Task -Item $Item -Values $Item.Values
      $IceOutcome | Should -BeExactly 'Delivered'
    } finally { $Task.ArtifactOwner.Dispose() }
  }

  It 'enforces Complete-DumplingsTaskUpdate -SkipSubmit and -ForceSubmit mutual exclusion and pre-verification evaluation' {
    $Dir = Join-Path $TestDrive ("complete-flags-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $Dir -ItemType Directory -Force
    Set-Content -LiteralPath (Join-Path $Dir 'Script.ps1') 'param($Context)'
    $Pub = New-FakePubService
    $Task = New-DumplingsPackageTaskContext -Properties @{
      Name = 'Contoso.Flags'; Path = $Dir; Services = @{ publish = @($Pub) }
      Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.Flags'; StateFormat = 2; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
    }
    try {
      $Task.LastState = [ordered]@{ Version = '1.0.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/1.exe'; InstallerSha256 = ('A' * 64) }); Locale = @() }
      $Task.CurrentState = [ordered]@{ Version = '2.0.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/2.exe'; InstallerSha256 = ('B' * 64) }); Locale = @() }
      $Upd = Get-DumplingsTaskUpdate -Context $Task -RecordCheck
      { Complete-DumplingsTaskUpdate -Context $Task -Update $Upd -SkipSubmit -ForceSubmit } | Should -Throw '*either -SkipSubmit or -ForceSubmit*'

      # -SkipSubmit suppresses both submission AND FullSubmissionIntent while writing Log_1.yaml!
      Complete-DumplingsTaskUpdate -Context $Task -Update $Upd -SkipSubmit -RecoverableSubmission
      $Pub.State.OpenPrCalls | Should -Be 0
      $Task.CurrentState.Contains('FullSubmissionIntent') | Should -BeFalse
      (Test-Path -LiteralPath (Join-Path $Dir 'Log_1.yaml')) | Should -BeTrue
    } finally { $Task.ArtifactOwner.Dispose() }
  }

  It 'recovers single-action branch-to-PR Prepared plans across crash-before-commit, lost-commit-response, and failed-PR-open without duplicate branches or PRs' {
    $Dir = Join-Path $TestDrive ("single-prepared-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $Dir -ItemType Directory -Force
    Set-Content -LiteralPath (Join-Path $Dir 'Script.ps1') 'param($Context)'

    # Case A: Fail immediately BEFORE commit 1 lands -> Prepared plan is saved on disk;
    # Resume-DumplingsTaskPublicationPlan finishes branch+commit+PR and removes the pending plan!
    $PubA = New-FakePubService
    $PubA.State.FailOnCommitCall = 1
    $PubA.State.CommitAcceptedThenThrow = $false
    $TaskA = New-DumplingsPackageTaskContext -Properties @{
      Name = 'Contoso.SingleA'; Path = $Dir; Services = @{ publish = @($PubA) }
      Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.SingleA'; StateFormat = 2; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
    }
    try {
      $TaskA.SnapshotId = 1L
      $TaskA.LastState = [ordered]@{ Version = '1.0.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/a1.exe'; InstallerSha256 = ('A' * 64) }); Locale = @() }
      $TaskA.CurrentState = [ordered]@{ Version = '2.0.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/a2.exe'; InstallerSha256 = ('B' * 64) }); Locale = @() }
      $OutA = Join-Path $TestDrive 'out-single-a'
      { Invoke-WinGetManifestPublication -Publication $PubA -Task $TaskA -OutputPath $OutA -SkipInstallerAnalysis } | Should -Throw '*Simulated pre-commit network failure*'
      @($TaskA.TaskData['PendingPublicationPlans'].Keys).Count | Should -Be 1
      $PlanKeyA = @($TaskA.TaskData['PendingPublicationPlans'].Keys)[0]
      $SavedBranchA = $TaskA.TaskData['PendingPublicationPlans'][$PlanKeyA].Actions[0].Branch
      $SavedBranchA | Should -Not -BeNullOrEmpty

      # Now allow commit to succeed and resume via task:before recovery
      $PubA.State.FailOnCommitCall = 0
      Resume-DumplingsTaskPublicationPlan -Context $TaskA
      $PubA.State.OpenPrCalls | Should -Be 1
      @($PubA.State.Branches.Keys | Where-Object { $_ -ceq $SavedBranchA }).Count | Should -Be 1
      $TaskA.TaskData.Contains('PendingPublicationPlans') | Should -BeFalse
    } finally { $TaskA.ArtifactOwner.Dispose() }

    # Case B: Commit landed on fork branch, response was lost, AND immediate GetPlanCommit also failed transiently ->
    # Resume verifies commit via GetPlanCommit without re-committing and opens PR once!
    $DirB = Join-Path $TestDrive ("single-prepared-b-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $DirB -ItemType Directory -Force
    Set-Content -LiteralPath (Join-Path $DirB 'Script.ps1') 'param($Context)'
    $PubB = New-FakePubService
    $PubB.State.FailOnCommitCall = 1
    $PubB.State.CommitAcceptedThenThrow = $true
    $PubB.State.FailOnGetPlanCommitCall = 1
    $TaskB = New-DumplingsPackageTaskContext -Properties @{
      Name = 'Contoso.SingleB'; Path = $DirB; Services = @{ publish = @($PubB) }
      Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.SingleB'; StateFormat = 2; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
    }
    try {
      $TaskB.SnapshotId = 1L
      $TaskB.LastState = [ordered]@{ Version = '1.0.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/b1.exe'; InstallerSha256 = ('A' * 64) }); Locale = @() }
      $TaskB.CurrentState = [ordered]@{ Version = '2.0.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/b2.exe'; InstallerSha256 = ('B' * 64) }); Locale = @() }
      $OutB = Join-Path $TestDrive 'out-single-b'
      { Invoke-WinGetManifestPublication -Publication $PubB -Task $TaskB -OutputPath $OutB -SkipInstallerAnalysis } | Should -Throw '*Simulated lost commit HTTP response*'
      $PubB.State.CommitCalls | Should -Be 1
      @($TaskB.TaskData['PendingPublicationPlans'].Keys).Count | Should -Be 1

      $PubB.State.FailOnCommitCall = 0
      $PubB.State.FailOnGetPlanCommitCall = 0
      Resume-DumplingsTaskPublicationPlan -Context $TaskB
      $PubB.State.CommitCalls | Should -Be 1
      $PubB.State.OpenPrCalls | Should -Be 1
      $TaskB.TaskData.Contains('PendingPublicationPlans') | Should -BeFalse
    } finally { $TaskB.ArtifactOwner.Dispose() }

    # Case C: OpenPullRequest failed after commit -> Resume reuses branch+commit and opens PR once!
    $DirC = Join-Path $TestDrive ("single-prepared-c-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $DirC -ItemType Directory -Force
    Set-Content -LiteralPath (Join-Path $DirC 'Script.ps1') 'param($Context)'
    $PubC = New-FakePubService
    $PubC.State.FailOnOpenPrCall = 1
    $TaskC = New-DumplingsPackageTaskContext -Properties @{
      Name = 'Contoso.SingleC'; Path = $DirC; Services = @{ publish = @($PubC) }
      Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.SingleC'; StateFormat = 2; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
    }
    try {
      $TaskC.SnapshotId = 1L
      $TaskC.LastState = [ordered]@{ Version = '1.0.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/c1.exe'; InstallerSha256 = ('A' * 64) }); Locale = @() }
      $TaskC.CurrentState = [ordered]@{ Version = '2.0.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/c2.exe'; InstallerSha256 = ('B' * 64) }); Locale = @() }
      $OutC = Join-Path $TestDrive 'out-single-c'
      { Invoke-WinGetManifestPublication -Publication $PubC -Task $TaskC -OutputPath $OutC -SkipInstallerAnalysis } | Should -Throw '*Simulated OpenPullRequest failure*'
      $PubC.State.CommitCalls | Should -Be 1
      @($TaskC.TaskData['PendingPublicationPlans'].Keys).Count | Should -Be 1

      $PubC.State.FailOnOpenPrCall = 0
      Resume-DumplingsTaskPublicationPlan -Context $TaskC
      $PubC.State.CommitCalls | Should -Be 1
      $PubC.State.OpenPrCalls | Should -Be 2
      $TaskC.TaskData.Contains('PendingPublicationPlans') | Should -BeFalse
    } finally { $TaskC.ArtifactOwner.Dispose() }
  }

  It 'fixes all Codex Stage 7.1 P1/P2 findings (RecoverableSubmission+Options, rollback read error, recovery PR check, destination recovery, Commit chaining, ordinal refs, Bluebeam secondary version/throw, historical locale delete, schemaVersion 1.9)' {
    # 1. P1-1: Complete-DumplingsTaskUpdate -RecoverableSubmission -SubmissionOptions
    $Dir1 = Join-Path $TestDrive ("rec-opts-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $Dir1 -ItemType Directory -Force
    Set-Content -LiteralPath (Join-Path $Dir1 'Script.ps1') 'param($Context)'
    $Pub1 = New-FakePubService
    $Task1 = New-DumplingsPackageTaskContext -Properties @{
      Name = 'Contoso.RecOpts'; Path = $Dir1; Services = @{ publish = @($Pub1) }
      Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.RecOpts'; StateFormat = 2; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
    }
    try {
      $Task1.LastState = [ordered]@{ Version = '1.0.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/1.exe'; InstallerSha256 = ('A' * 64) }); Locale = @() }
      $Task1.CurrentState = [ordered]@{ Version = '2.0.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/2.exe'; InstallerSha256 = ('B' * 64) }); Locale = @() }
      $Upd1 = Get-DumplingsTaskUpdate -Context $Task1 -RecordCheck
      Complete-DumplingsTaskUpdate -Context $Task1 -Update $Upd1 -RecoverableSubmission -SubmissionOptions @{ WinGetNewPackageIdentifier = 'Contoso.RecOptsNew' }
      $Task1.CurrentState.FullSubmissionIntent.PackageIdentifier | Should -BeExactly 'Contoso.RecOptsNew'
      $Task1.CurrentState.FullSubmissionIntent.SubmissionOptions.WinGetNewPackageIdentifier | Should -BeExactly 'Contoso.RecOptsNew'
    } finally { $Task1.ArtifactOwner.Dispose() }
    # Reload fresh context on unchanged poll and verify Resume-DumplingsTaskSubmission replays Contoso.RecOptsNew cleanly!
    $Pub1Reload = New-FakePubService
    $Task1Reload = New-DumplingsPackageTaskContext -Properties @{
      Name = 'Contoso.RecOpts'; Path = $Dir1; Services = @{ publish = @($Pub1Reload) }
      Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.RecOpts'; StateFormat = 2; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
    }
    try {
      # Remove prior receipt to simulate failed initial submission before unchanged poll recovery
      $D1 = Get-DumplingsTaskData -Context $Task1Reload
      $D1.Remove('Publications')
      Save-DumplingsTaskData -Context $Task1Reload
      $Global:DumplingsSessionStorage.ClaimNamespaces.Clear()
      (Resume-DumplingsTaskSubmission -Context $Task1Reload -SourceVersion '2.0.0' -InstallerUrl 'https://example.test/2.exe') | Should -BeTrue
      $Task1Reload.PublicationResults[-1].PackageIdentifier | Should -BeExactly 'Contoso.RecOptsNew'
      $Task1Reload.PublicationResults[-1].Status | Should -BeExactly 'Submitted'
    } finally { $Task1Reload.ArtifactOwner.Dispose() }

    # 2. P1-2 & P1-4: Rollback recovery propagates transient ReadVersionFiles errors AND blocks on newly opened blocking PR even when Force=$true!
    $Dir2 = Join-Path $TestDrive ("rb-rec-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $Dir2 -ItemType Directory -Force
    Set-Content -LiteralPath (Join-Path $Dir2 'Script.ps1') 'param($Context)'
    $Pub2 = New-FakePubService -Versions ([ordered]@{
        '1.0.0' = @{ Version = '1.0.0'; ReleaseNotes = 'v1'; Url = 'https://example.test/1.exe' }
        '2.0.0' = @{ Version = '2.0.0'; ReleaseNotes = 'v2'; Url = 'https://example.test/2.exe' }
      })
    $Pub2.State.FailOnOpenPrCall = 2
    $Task2 = New-DumplingsPackageTaskContext -Properties @{
      Name = 'Contoso.RbRec'; Path = $Dir2; Services = @{ publish = @($Pub2) }
      Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.RbRec'; StateFormat = 2; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
    }
    try {
      $Task2.SnapshotId = 1L
      $Task2.CurrentState = [ordered]@{ Version = '1.0.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/1-fix.exe'; InstallerSha256 = ('C' * 64) }); Locale = @() }
      $Out2 = Join-Path $TestDrive 'out-rb-rec'
      { Invoke-WinGetManifestPublication -Publication $Pub2 -Task $Task2 -OutputPath $Out2 -SkipInstallerAnalysis } | Should -Throw '*Simulated OpenPullRequest failure*'
      $Task2.TaskData.Contains('PendingPublicationPlans') | Should -BeTrue

      # Simulate transient ReadVersionFiles timeout on recovery: pending plan MUST remain (not falsely settled as Unchanged)!
      $Pub2.State.FailOnOpenPrCall = 0
      $PKey2 = @($Task2.TaskData['PendingPublicationPlans'].Keys)[0]
      $Task2.TaskData['PendingPublicationPlans'][$PKey2].Actions[1].Status = 'Prepared'
      $Task2.TaskData['PendingPublicationPlans'][$PKey2].Actions[1].Commit = $null
      $Pub2.State.BranchCommits.Clear()
      $OrigReadFiles = $Pub2.PullRequest.ReadVersionFiles
      $Pub2.PullRequest | Add-Member ScriptMethod ReadVersionFiles { param($id, $v, $rev) throw 'Simulated transient GitHub 502 timeout' } -Force
      Resume-DumplingsTaskPublicationPlan -Context $Task2
      $Task2.TaskData.Contains('PendingPublicationPlans') | Should -BeTrue
      $Task2.TaskData['PendingPublicationPlans'][$PKey2].Actions[1].Status | Should -BeExactly 'Prepared'

      # Restore ReadVersionFiles, then inject a new blocking PR for 2.0.0 with Force=$true -> replay MUST STILL refuse to mutate!
      $Pub2.PullRequest | Add-Member ScriptMethod ReadVersionFiles {
        param($PkgId, $Ver, $Rev)
        $Pfx = Get-WinGetGitHubPackagePath -PackageIdentifier $PkgId -PackageVersion $Ver -RootPath 'manifests'
        return @("$Pfx/$PkgId.yaml", "$Pfx/$PkgId.installer.yaml", "$Pfx/$PkgId.locale.en-US.yaml")
      } -Force
      $Global:DumplingsPreference.Force = $true
      $Pfx20 = Get-WinGetGitHubPackagePath -PackageIdentifier 'Contoso.RbRec' -PackageVersion '2.0.0' -RootPath 'manifests'
      $Pub2.State.BlockingPrs = @([pscustomobject]@{
          number = 888; state = 'open'; title = 'Contoso.RbRec version 2.0.0'; user = @{ login = 'OtherBot' }
          head = @{ ref = 'ext'; sha = ('9' * 40); repo = @{ id = 9999 } }; base = @{ ref = 'master'; sha = ('1' * 40); repo = @{ id = 1001 } }
          Files = @([pscustomobject]@{ filename = "$Pfx20/Contoso.RbRec.yaml"; status = 'removed' })
        })
      $PrCallsBefore = $Pub2.State.OpenPrCalls
      Resume-DumplingsTaskPublicationPlan -Context $Task2
      $Pub2.State.OpenPrCalls | Should -Be $PrCallsBefore
      $Task2.TaskData.Contains('PendingPublicationPlans') | Should -BeTrue
      $Global:DumplingsPreference.Force = $false
    } finally { $Task2.ArtifactOwner.Dispose() }

    # 3. P1-5: Full-intent recovery checks destination head via GetVersionsAt (even when local reader is stale at 1.0.0 and upstream has 3.0.0!)
    $Dir3 = Join-Path $TestDrive ("dest-rec-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $Dir3 -ItemType Directory -Force
    Set-Content -LiteralPath (Join-Path $Dir3 'Script.ps1') 'param($Context)'
    $Pub3 = New-FakePubService -Versions ([ordered]@{
        '1.0.0' = @{ Version = '1.0.0'; ReleaseNotes = 'v1'; Url = 'https://example.test/1.exe' }
        '2.0.0' = @{ Version = '2.0.0'; ReleaseNotes = 'v2'; Url = 'https://example.test/2.exe' }
      })
    $Task3 = New-DumplingsPackageTaskContext -Properties @{
      Name = 'Contoso.DestRec'; Path = $Dir3; Services = @{ publish = @($Pub3) }
      Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.DestRec'; StateFormat = 2; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
    }
    try {
      $Task3.SnapshotId = 1L
      $Task3.CurrentState = [ordered]@{ Version = '2.0.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/2.exe'; InstallerSha256 = ('B' * 64) }); Locale = @() }
      $Rec3 = Invoke-WinGetManifestPublication -Publication $Pub3 -Task $Task3 -SkipInstallerAnalysis -IsRecovery
      $Rec3.Status | Should -BeExactly 'Unchanged'

      # Stale local reader only has 1.0.0, while upstream destination already has 3.0.0 -> MUST refuse obsolete 2.0.0 recovery!
      $Pub3.State.VersionsMap.Remove('2.0.0')
      $Pub3.State['DestVersions'] = @('1.0.0', '3.0.0')
      { Invoke-WinGetManifestPublication -Publication $Pub3 -Task $Task3 -SkipInstallerAnalysis -IsRecovery } | Should -Throw "*newer version '3.0.0' is already published*"
    } finally { $Task3.ArtifactOwner.Dispose() }

    # 3b. P1-2 & P1-3: Merged PR reconciliation when branch was deleted + IsPlanApplied save failure MUST NOT open PR!
    $Dir3b = Join-Path $TestDrive ("merged-del-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $Dir3b -ItemType Directory -Force
    Set-Content -LiteralPath (Join-Path $Dir3b 'Script.ps1') 'param($Context)'
    $Pub3b = New-FakePubService
    $Task3b = New-DumplingsPackageTaskContext -Properties @{
      Name = 'Contoso.MergedDel'; Path = $Dir3b; Services = @{ publish = @($Pub3b) }
      Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.MergedDel'; StateFormat = 2; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
    }
    try {
      $Task3b.SnapshotId = 1L
      $MergedSha = ('7' * 40)
      $MergedBranch = 'dumplings/Contoso.MergedDel-2.0.0-deadbeef'
      $Pub3b.State.PullRequests[555] = [pscustomobject]@{
        number = 555; html_url = 'https://github.com/microsoft/winget-pkgs/pull/555'; state = 'closed'; merged = $true; draft = $false
        title = 'Contoso.MergedDel version 2.0.0'; user = @{ login = 'SpecterShell' }
        head = @{ ref = $MergedBranch; sha = $MergedSha; repo = @{ id = 2001 } }
        base = @{ ref = 'master'; sha = $Pub3b.State.BaseSha; repo = @{ id = 1001 } }
      }
      # Branch is deleted from writer (GetPlanCommit throws), only recorded Commit SHA remains in PendingPublicationPlans!
      $D3b = Get-DumplingsTaskData -Context $Task3b
      $D3b['PendingPublicationPlans'] = [ordered]@{
        'pk-merged' = [ordered]@{
          PlanKey = 'pk-merged'; SnapshotId = 1L; PackageIdentifier = 'Contoso.MergedDel'; PackageVersion = '2.0.0'; SourceVersion = '2.0.0'
          TargetBinding = (Get-WinGetPublicationBinding -Publication $Pub3b)
          Actions = @([ordered]@{
              ActionIndex = 0; Kind = 'BranchAction'; Shape = 'Add'; TargetVersion = '2.0.0'
              Branch = $MergedBranch; BaseSha = $Pub3b.State.BaseSha; Message = 'Contoso.MergedDel version 2.0.0'
              Deletions = @(); ContentHash = 'h1'; PlanHash = 'ph1'; Status = 'AwaitingPullRequest'; Commit = $MergedSha
            })
        }
      }
      Save-DumplingsTaskData -Context $Task3b
      Resume-DumplingsTaskPublicationPlan -Context $Task3b
      $Pub3b.State.OpenPrCalls | Should -Be 0
      $Task3b.TaskData.Contains('PendingPublicationPlans') | Should -BeFalse
      @($Task3b.TaskData['Publications'].Values | Where-Object { $_.PullRequestNumber -eq 555 -and $_.Status -ceq 'AlreadyPublished' }).Count | Should -Be 1
    } finally { $Task3b.ArtifactOwner.Dispose() }

    # 3c. P1-3: IsPlanApplied=true + Save-DumplingsTaskData failure MUST propagate and NOT call OpenPullRequest!
    $Dir3c = Join-Path $TestDrive ("save-fail-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $Dir3c -ItemType Directory -Force
    Set-Content -LiteralPath (Join-Path $Dir3c 'Script.ps1') 'param($Context)'
    $Pub3c = New-FakePubService
    $Pub3c.PullRequest | Add-Member ScriptMethod IsPlanApplied { param($Ref, $Changes) $true } -Force
    $Task3c = New-DumplingsPackageTaskContext -Properties @{
      Name = 'Contoso.SaveFail'; Path = $Dir3c; Services = @{ publish = @($Pub3c) }
      Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.SaveFail'; StateFormat = 2; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
    }
    try {
      $Task3c.SnapshotId = 1L
      $Task3c.CurrentState = [ordered]@{ Version = '2.0.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/2.exe'; InstallerSha256 = ('B' * 64) }); Locale = @() }
      $Script:SaveFailCount = 0
      $Script:ThrowOnSaveFail = $true
      Mock -ModuleName WinGet.Publication Save-DumplingsTaskData {
        param($Context)
        if ($Script:ThrowOnSaveFail) {
          $Script:SaveFailCount++
          if ($Script:SaveFailCount -ge 2) { throw 'Simulated disk full during Unchanged receipt save' }
        }
        & (Get-Command -Module TaskStateStore -Name Save-DumplingsTaskData) -Context $Context
      }
      try {
        { Invoke-WinGetManifestPublication -Publication $Pub3c -Task $Task3c -SkipInstallerAnalysis } | Should -Throw '*Simulated disk full*'
        $Pub3c.State.OpenPrCalls | Should -Be 0
      } finally { $Script:ThrowOnSaveFail = $false }
    } finally { $Task3c.ArtifactOwner.Dispose() }

    # 4. P1-7: Commit-mode multi-action rollback chains BaseSha across actions and recovers lost commit response
    $Dir4 = Join-Path $TestDrive ("commit-chain-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $Dir4 -ItemType Directory -Force
    Set-Content -LiteralPath (Join-Path $Dir4 'Script.ps1') 'param($Context)'
    $Pub4 = New-FakePubService -Versions ([ordered]@{
        '1.0.0' = @{ Version = '1.0.0'; ReleaseNotes = 'v1'; Url = 'https://example.test/1.exe' }
        '2.0.0' = @{ Version = '2.0.0'; ReleaseNotes = 'v2'; Url = 'https://example.test/2.exe' }
      }) -ExtraConfig @{ Mode = 'Commit'; Branch = 'master' }
    $Pub4.PullRequest = $null
    $Pub4.State.Branches['master'] = $Pub4.State.BaseSha
    $Pub4.State.FailOnCommitCall = 1
    $Pub4.State.CommitAcceptedThenThrow = $true
    $Task4 = New-DumplingsPackageTaskContext -Properties @{
      Name = 'Contoso.CommitChain'; Path = $Dir4; Services = @{ publish = @($Pub4) }
      Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.CommitChain'; StateFormat = 2; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
    }
    try {
      $Task4.SnapshotId = 1L
      $Task4.CurrentState = [ordered]@{ Version = '1.0.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/1-fix.exe'; InstallerSha256 = ('C' * 64) }); Locale = @() }
      $Res4 = Invoke-WinGetManifestPublication -Publication $Pub4 -Task $Task4 -SkipInstallerAnalysis
      $Res4.Status | Should -BeExactly 'Committed'
      $Res4.RemovalReceipts.Count | Should -Be 1
      $Res4.RemovalReceipts[0].Status | Should -BeExactly 'Committed'
      $Res4.RemovalReceipts[0].BaseCommit | Should -BeExactly $Res4.Commit
      $Task4.TaskData.Contains('PendingPublicationPlans') | Should -BeFalse
    } finally { $Task4.ArtifactOwner.Dispose() }

    # 5. P1-8: Ordinal ref lookup in recovery does NOT match 'Release' with 'release'
    $Dir5 = Join-Path $TestDrive ("ord-ref-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $Dir5 -ItemType Directory -Force
    Set-Content -LiteralPath (Join-Path $Dir5 'Script.ps1') 'param($Context)'
    $PubLower = New-FakePubService -Id 'pub-lower' -ExtraConfig @{ BaseRef = 'release' }
    $PubUpper = New-FakePubService -Id 'pub-upper' -ExtraConfig @{ BaseRef = 'Release' }
    $Task5 = New-DumplingsPackageTaskContext -Properties @{
      Name = 'Contoso.OrdRef'; Path = $Dir5; Services = @{ publish = @($PubLower) }
      Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.OrdRef'; StateFormat = 2; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
    }
    try {
      $Task5.SnapshotId = 1L
      $Task5.LastState = [ordered]@{
        Version = '2.0.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/2.exe'; InstallerSha256 = ('B' * 64) }); Locale = @()
        FullSubmissionIntent = [ordered]@{
          PublicationBindings = @((Get-WinGetPublicationBinding -Publication $PubUpper))
          ReferenceIdentifier = 'Contoso.OrdRef'; PackageIdentifier = 'Contoso.OrdRef'; PackageVersion = '2.0.0'; SourceVersion = '2.0.0'
        }
      }
      { Resume-DumplingsTaskSubmission -Context $Task5 -SourceVersion '2.0.0' -InstallerUrl 'https://example.test/2.exe' } | Should -Throw '*requires a bound publication matching*'
    } finally { $Task5.ArtifactOwner.Dispose() }

    # 6. P2-3: Bluebeam independent secondary version failure (Revu 21.1 Submitted + OCR 21.0.50 Blocked/Failed -> Submitted=$false)
    $Dir6 = Join-Path $TestDrive ("bluebeam-ver-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $Dir6 -ItemType Directory -Force
    Set-Content -LiteralPath (Join-Path $Dir6 'Script.ps1') 'param($Context)'
    $Pub6 = New-FakePubService
    $Task6 = New-DumplingsPackageTaskContext -Properties @{
      Name = 'Bluebeam.Revu.21'; Path = $Dir6; Services = @{ publish = @($Pub6) }
      Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Bluebeam.Revu.21'; StateFormat = 2; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
    }
    try {
      $Task6.SnapshotId = 1L
      $Task6.CurrentState = [ordered]@{ Version = '21.1.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/revu.exe'; InstallerSha256 = ('B' * 64) }); Locale = @() }
      Submit-DumplingsTaskManifest -Context $Task6
      # Secondary submission has a DIFFERENT version (21.0.50) and throws -> synthetic Failed outcome recorded -> StatusReport MUST report Submitted=$false!
      $OcrState = [ordered]@{ Version = '21.0.50'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/ocr.msi'; InstallerSha256 = ('D' * 64) }); Locale = @() }
      $Pub6.State.FailOnOpenPrCall = 2
      { Submit-DumplingsTaskManifest -Context $Task6 -CurrentState $OcrState -SubmissionOptions @{ WinGetIdentifier = 'Bluebeam.Revu.21.OCR' } } | Should -Throw '*One or more manifest publications failed*'
      $St6 = @{}
      Register-DumplingsTaskStatus -Storage $St6 -TaskName 'Bluebeam.Revu.21' -Task $Task6
      $St6['__DumplingsTaskStatusRecords']['Bluebeam.Revu.21'].Submitted | Should -BeFalse
      $St6['__DumplingsTaskStatusRecords']['Bluebeam.Revu.21'].SubmissionStatus | Should -BeExactly 'Partial:1/2'
    } finally { $Task6.ArtifactOwner.Dispose() }

    # 7. P2-6 & P2-7: HistoricalUpdate rejects stale locale deletion + StatusHistory rejects schemaVersion 1.9
    $Dir7 = Join-Path $TestDrive ("hist-del-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $Dir7 -ItemType Directory -Force
    Set-Content -LiteralPath (Join-Path $Dir7 'Script.ps1') 'param($Context)'
    $Pub7 = New-FakePubService -Versions ([ordered]@{
        '1.0.0' = @{ Version = '1.0.0'; ReleaseNotes = 'v1'; Url = 'https://example.test/1.exe' }
      })
    $Pub7.PullRequest | Add-Member ScriptMethod ReadVersionFiles {
      param($PkgId, $Ver, $Rev)
      $Pfx = Get-WinGetGitHubPackagePath -PackageIdentifier $PkgId -PackageVersion $Ver -RootPath 'manifests'
      return @("$Pfx/$PkgId.yaml", "$Pfx/$PkgId.installer.yaml", "$Pfx/$PkgId.locale.en-US.yaml", "$Pfx/$PkgId.locale.fr-FR.yaml")
    } -Force
    $Pub7.Reader | Add-Member ScriptMethod ReadManifests {
      param($PkgId, $Ver, $Snap)
      @{
        Status = 'Found'
        Documents = @{
          Version   = "PackageIdentifier: $PkgId`nPackageVersion: $Ver`nDefaultLocale: en-US`nManifestType: version`nManifestVersion: 1.10.0`n"
          Installer = "PackageIdentifier: $PkgId`nPackageVersion: $Ver`nInstallers:`n- Architecture: x64`n  InstallerType: inno`n  InstallerUrl: https://example.test/1.exe`n  InstallerSha256: $('A' * 64)`nManifestType: installer`nManifestVersion: 1.10.0`n"
          Locale    = @{
            'en-US' = "PackageIdentifier: $PkgId`nPackageVersion: $Ver`nPackageLocale: en-US`nPublisher: Example`nPackageName: Example`nLicense: MIT`nShortDescription: Example`nManifestType: defaultLocale`nManifestVersion: 1.10.0`n"
            'fr-FR' = "PackageIdentifier: $PkgId`nPackageVersion: $Ver`nPackageLocale: fr-FR`nPublisher: Example`nPackageName: Example`nShortDescription: Example`nManifestType: locale`nManifestVersion: 1.10.0`n"
          }
        }
        Provenance = @{ Revision = ('1' * 40) }
      }
    } -Force
    $Task7 = New-DumplingsPackageTaskContext -Properties @{
      Name = 'Contoso.HistDel'; Path = $Dir7; Services = @{ publish = @($Pub7) }
      Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.HistDel'; StateFormat = 2; HistoricalUpdate = $true; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
    }
    try {
      $Task7.CurrentState = [ordered]@{ Version = '1.0.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/1-new.exe'; InstallerSha256 = ('B' * 64) }); Locale = @() }
      # Mock New-WinGetPublicationManifest to drop fr-FR locale so stale-locale deletion would be triggered
      Mock -ModuleName WinGet.Publication New-WinGetPublicationManifest {
        $Manifest.Localizations = @()
        return $Manifest
      }
      { Invoke-WinGetManifestPublication -Publication $Pub7 -Task $Task7 -SkipInstallerAnalysis } | Should -Throw '*HistoricalUpdate cannot delete existing locale*'
    } finally { $Task7.ArtifactOwner.Dispose() }

    $BadHistFile = Join-Path $TestDrive 'bad-schema-19.json'
    '{"schemaVersion":1.9,"sanitized":true,"generatedAt":"2026-12-16T00:00:00Z","runKey":"2026-12-16T00-00-00Z_run-1-a1","tasks":[]}' | Set-Content -LiteralPath $BadHistFile
    $Raw19 = Get-Content -LiteralPath $BadHistFile -Raw | ConvertFrom-Json -AsHashtable
    $HistMod = Get-Module -Name 'StatusHistory'
    { & $HistMod { param($r) Get-StatusNormalizedSnapshot -Raw $r } $Raw19 } | Should -Throw '*integral schemaVersion >= 2*'
  }

  It 'closes all Round-3 Codex findings (AwaitingTitle reload 3-way gate, rename upstream check, historical recovery diff, 2.0.404.0 divergence & orphan locale, stale local veto, truncated PR search)' {
    # A. Persisted AwaitingTitle reload: (1) blocking PR -> 0 title writes; (2) clean -> 1 title write; (3) already-correct title -> 0 title writes
    $DirA = Join-Path $TestDrive ("await-title-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $DirA -ItemType Directory -Force
    Set-Content -LiteralPath (Join-Path $DirA 'Script.ps1') 'param($Context)'
    $PubA = New-FakePubService -ExtraConfig @{
      ExistingPackage = @{ Action = 'UpdatePullRequest'; TrustedAuthors = @('SpecterShell'); SearchLimit = 30 }
    }
    $HeadShaA = ('8' * 40)
    $PubA.State.Branches['feat-title'] = $HeadShaA
    $PubA.State.PullRequests[70] = [pscustomobject]@{
      number = 70; html_url = 'https://github.com/microsoft/winget-pkgs/pull/70'; state = 'open'; merged = $false; draft = $false
      title = 'Contoso.Title version 1.0.0'; user = @{ login = 'SpecterShell' }
      head = @{ ref = 'feat-title'; sha = $HeadShaA; repo = @{ id = 2001; default_branch = 'master' } }
      base = @{ ref = 'master'; sha = $PubA.State.BaseSha; repo = @{ id = 1001 } }
    }
    $TaskA = New-DumplingsPackageTaskContext -Properties @{
      Name = 'Contoso.Title'; Path = $DirA; Services = @{ publish = @($PubA) }
      Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.Title'; StateFormat = 2; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
    }
    try {
      $DA = Get-DumplingsTaskData -Context $TaskA
      $DA['PendingPublicationPlans'] = [ordered]@{
        'pk-title' = [ordered]@{
          PlanKey = 'pk-title'; SnapshotId = 1L; PackageIdentifier = 'Contoso.Title'; PackageVersion = '2.0.0'; SourceVersion = '2.0.0'
          TargetBinding = (Get-WinGetPublicationBinding -Publication $PubA)
          Actions = @([ordered]@{
              ActionIndex = 0; Kind = 'InPlaceUpdate'; Shape = 'Add'; TargetVersion = '2.0.0'
              PullRequestNumber = 70; PullRequestUrl = 'https://github.com/microsoft/winget-pkgs/pull/70'
              Branch = 'feat-title'; OriginalHeadSha = ('1' * 40); ExpectedTitle = 'Contoso.Title version 2.0.0'
              ContentHash = 'ch'; PlanHash = 'ph'; Status = 'AwaitingTitle'; Commit = $HeadShaA
            })
        }
      }
      Save-DumplingsTaskData -Context $TaskA
    } finally { $TaskA.ArtifactOwner.Dispose() }
    # (1) Fresh context reload with newly blocking PR (whose title OMITS version 2.0.0!) -> 0 title writes!
    $PfxT = Get-WinGetGitHubPackagePath -PackageIdentifier 'Contoso.Title' -PackageVersion '2.0.0' -RootPath 'manifests'
    $PubA.State.BlockingPrs = @([pscustomobject]@{
        number = 999; state = 'open'; title = 'Update Contoso.Title metadata'; user = @{ login = 'OtherBot' }
        head = @{ ref = 'ext'; sha = ('9' * 40); repo = @{ id = 9999 } }; base = @{ ref = 'master'; sha = ('1' * 40); repo = @{ id = 1001 } }
        Files = @([pscustomobject]@{ filename = "$PfxT/Contoso.Title.yaml"; status = 'added' })
      })
    $TaskA1 = New-DumplingsPackageTaskContext -Properties @{
      Name = 'Contoso.Title'; Path = $DirA; Services = @{ publish = @($PubA) }
      Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.Title'; StateFormat = 2; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
    }
    try {
      Resume-DumplingsTaskPublicationPlan -Context $TaskA1
      $PubA.State.TitleCalls | Should -Be 0
      $TaskA1.TaskData.Contains('PendingPublicationPlans') | Should -BeTrue
    } finally { $TaskA1.ArtifactOwner.Dispose() }

    # (2) Fresh context reload with blocker cleared -> exactly 1 title write and settled on disk!
    $PubA.State.BlockingPrs = @()
    $TaskA2 = New-DumplingsPackageTaskContext -Properties @{
      Name = 'Contoso.Title'; Path = $DirA; Services = @{ publish = @($PubA) }
      Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.Title'; StateFormat = 2; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
    }
    try {
      Resume-DumplingsTaskPublicationPlan -Context $TaskA2
      $PubA.State.TitleCalls | Should -Be 1
      $TaskA2.TaskData.Contains('PendingPublicationPlans') | Should -BeFalse
      @($TaskA2.TaskData['Publications'].Values | Where-Object { $_.Status -ceq 'UpdatedPullRequest' -and $_.PullRequestNumber -eq 70 }).Count | Should -Be 1
    } finally { $TaskA2.ArtifactOwner.Dispose() }

    # (3) Fresh context reload with already-correct title -> 0 additional title writes!
    $TaskA3Setup = New-DumplingsPackageTaskContext -Properties @{
      Name = 'Contoso.Title'; Path = $DirA; Services = @{ publish = @($PubA) }
      Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.Title'; StateFormat = 2; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
    }
    try {
      $DA2 = Get-DumplingsTaskData -Context $TaskA3Setup
      $DA2['PendingPublicationPlans'] = [ordered]@{
        'pk-title-ok' = [ordered]@{
          PlanKey = 'pk-title-ok'; SnapshotId = 2L; PackageIdentifier = 'Contoso.Title'; PackageVersion = '2.0.0'; SourceVersion = '2.0.0'
          TargetBinding = (Get-WinGetPublicationBinding -Publication $PubA)
          Actions = @([ordered]@{
              ActionIndex = 0; Kind = 'InPlaceUpdate'; Shape = 'Add'; TargetVersion = '2.0.0'
              PullRequestNumber = 70; PullRequestUrl = 'https://github.com/microsoft/winget-pkgs/pull/70'
              Branch = 'feat-title'; OriginalHeadSha = ('1' * 40); ExpectedTitle = 'Contoso.Title version 2.0.0'
              ContentHash = 'ch'; PlanHash = 'ph'; Status = 'AwaitingTitle'; Commit = $HeadShaA
            })
        }
      }
      Save-DumplingsTaskData -Context $TaskA3Setup
    } finally { $TaskA3Setup.ArtifactOwner.Dispose() }
    $TaskA3 = New-DumplingsPackageTaskContext -Properties @{
      Name = 'Contoso.Title'; Path = $DirA; Services = @{ publish = @($PubA) }
      Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.Title'; StateFormat = 2; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
    }
    try {
      Resume-DumplingsTaskPublicationPlan -Context $TaskA3
      $PubA.State.TitleCalls | Should -Be 1
      $TaskA3.TaskData.Contains('PendingPublicationPlans') | Should -BeFalse
    } finally { $TaskA3.ArtifactOwner.Dispose() }

    # B. Rename recovery checks New.Package upstream + stale local reader (has 3.0.0 while upstream rolled back to 1.0.0) does NOT veto valid 2.0.0 recovery!
    $DirB = Join-Path $TestDrive ("rename-up-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $DirB -ItemType Directory -Force
    Set-Content -LiteralPath (Join-Path $DirB 'Script.ps1') 'param($Context)'
    $PubB = New-FakePubService -Versions ([ordered]@{
        '1.0.0' = @{ Version = '1.0.0'; ReleaseNotes = 'v1'; Url = 'https://example.test/1.exe' }
        '3.0.0' = @{ Version = '3.0.0'; ReleaseNotes = 'v3'; Url = 'https://example.test/3.exe' }
      })
    $PubB.State['DestVersions'] = @('3.0.0')
    $TaskB = New-DumplingsPackageTaskContext -Properties @{
      Name = 'Old.Pkg'; Path = $DirB; Services = @{ publish = @($PubB) }
      Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Old.Pkg'; WinGetNewPackageIdentifier = 'New.Pkg'; StateFormat = 2; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
    }
    try {
      $TaskB.SnapshotId = 1L
      $TaskB.CurrentState = [ordered]@{ Version = '2.0.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/2.exe'; InstallerSha256 = ('B' * 64) }); Locale = @() }
      { Invoke-WinGetManifestPublication -Publication $PubB -Task $TaskB -SkipInstallerAnalysis -IsRecovery } | Should -Throw "*newer version '3.0.0' is already published*"

      # Now upstream rolled back to 1.0.0 while local reader still lists 3.0.0 -> recovery of 2.0.0 MUST succeed without trying to delete absent 3.0.0!
      $PubB.State['DestVersions'] = @('1.0.0')
      $TaskB.Config.Remove('WinGetNewPackageIdentifier')
      $ResB = Invoke-WinGetManifestPublication -Publication $PubB -Task $TaskB -SkipInstallerAnalysis -IsRecovery
      $ResB.Status | Should -BeExactly 'Submitted'
      $ResB.Contains('RemovalReceipts') | Should -BeFalse
    } finally { $TaskB.ArtifactOwner.Dispose() }

    # C. HistoricalUpdate recovery: (1) does NOT presence-shortcut; (2) rejects version removed upstream; (3) preserves StateOwner!
    $DirC = Join-Path $TestDrive ("hist-rec-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $DirC -ItemType Directory -Force
    Set-Content -LiteralPath (Join-Path $DirC 'Script.ps1') 'param($Context)'
    $PubC = New-FakePubService -Versions ([ordered]@{
        '1.0.0' = @{ Version = '1.0.0'; ReleaseNotes = 'v1'; Url = 'https://example.test/1-old.exe' }
      })
    $TaskC = New-DumplingsPackageTaskContext -Properties @{
      Name = 'Contoso.HistRec'; Path = $DirC; Services = @{ publish = @($PubC) }
      Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.HistRec'; StateFormat = 2; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
    }
    try {
      $TaskC.SnapshotId = 1L
      $TaskC.CurrentState = [ordered]@{ Version = '1.0.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/1-new.exe'; InstallerSha256 = ('C' * 64) }); Locale = @() }
      Submit-DumplingsTaskManifest -Context $TaskC -SubmissionOptions @{ HistoricalUpdate = $true } -IsRecovery
      $TaskC.PublicationResults[-1].Status | Should -BeExactly 'Submitted'
      @($TaskC.TaskData['Publications'].Values | Where-Object { $_.Status -ceq 'Submitted' }).Count | Should -Be 1

      # When 2.0.0 was removed upstream (only 1.0.0 at destination) EVEN WHEN stale local reader still has 2.0.0 -> MUST reject!
      $PubC.State.VersionsMap['2.0.0'] = @{ Version = '2.0.0'; ReleaseNotes = 'stale-local-v2'; Url = 'https://example.test/2-stale.exe' }
      $PubC.PullRequest | Add-Member ScriptMethod ReadManifestsAt { param($id, $v, $r) if ($v -ceq '2.0.0') { @{ Status = 'VersionNotFound' } } else { @{ Status = 'Found' } } } -Force
      $TaskC.CurrentState.Version = '2.0.0'
      { Submit-DumplingsTaskManifest -Context $TaskC -SubmissionOptions @{ HistoricalUpdate = $true } -IsRecovery } | Should -Throw '*One or more manifest publications failed*'
    } finally { $TaskC.ArtifactOwner.Dispose() }

    # D. Version 2.0.404.0 divergent branch is NOT misclassified as absent + orphan locale mismatch on existing removal branch is rejected!
    $DirD = Join-Path $TestDrive ("v404-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $DirD -ItemType Directory -Force
    Set-Content -LiteralPath (Join-Path $DirD 'Script.ps1') 'param($Context)'
    $PubD = New-FakePubService -Versions ([ordered]@{
        '2.0.404.0' = @{ Version = '2.0.404.0'; ReleaseNotes = 'v404'; Url = 'https://example.test/404.exe' }
      })
    $RemBranch404 = 'dumplings/remove-Contoso.V404-2.0.404.0-abcdef0123456789'
    $PubD.State.Branches[$RemBranch404] = ('d' * 40) # Divergent commit SHA!
    $TaskD = New-DumplingsPackageTaskContext -Properties @{
      Name = 'Contoso.V404'; Path = $DirD; Services = @{ publish = @($PubD) }
      Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.V404'; StateFormat = 2; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
    }
    try {
      $Pfx404 = Get-WinGetGitHubPackagePath -PackageIdentifier 'Contoso.V404' -PackageVersion '2.0.404.0' -RootPath 'manifests'
      $OrigFiles404 = @("$Pfx404/Contoso.V404.yaml", "$Pfx404/Contoso.V404.installer.yaml", "$Pfx404/Contoso.V404.locale.en-US.yaml")
      $DD = Get-DumplingsTaskData -Context $TaskD
      $DD['PendingPublicationPlans'] = [ordered]@{
        'pk-404' = [ordered]@{
          PlanKey = 'pk-404'; SnapshotId = 1L; PackageIdentifier = 'Contoso.V404'; PackageVersion = '1.0.0'; SourceVersion = '1.0.0'
          TargetBinding = (Get-WinGetPublicationBinding -Publication $PubD)
          Actions = @([ordered]@{
              ActionIndex = 0; Kind = 'BranchAction'; Shape = 'Remove'; RemoveVersion = '2.0.404.0'
              Branch = $RemBranch404; BaseSha = $PubD.State.BaseSha; Message = 'Remove version: Contoso.V404 version 2.0.404.0'
              Deletions = $OrigFiles404; ContentHash = ''; PlanHash = 'ph404'; Status = 'Prepared'; Commit = $null
            })
        }
      }
      Save-DumplingsTaskData -Context $TaskD
      Resume-DumplingsTaskPublicationPlan -Context $TaskD
      # Must NOT treat '404' in branch name as absent and must NOT open PR!
      $PubD.State.OpenPrCalls | Should -Be 0
      $TaskD.TaskData.Contains('PendingPublicationPlans') | Should -BeTrue

      # Now branch IS at expected BaseSha, but upstream added fr-FR locale -> MUST reject partial deletion to avoid orphan locale!
      $PubD.State.Branches[$RemBranch404] = $PubD.State.BaseSha
      $PubD.PullRequest | Add-Member ScriptMethod ReadVersionFiles {
        param($PkgId, $Ver, $Rev)
        $P = Get-WinGetGitHubPackagePath -PackageIdentifier $PkgId -PackageVersion $Ver -RootPath 'manifests'
        return @("$P/$PkgId.yaml", "$P/$PkgId.installer.yaml", "$P/$PkgId.locale.en-US.yaml", "$P/$PkgId.locale.fr-FR.yaml")
      } -Force
      Resume-DumplingsTaskPublicationPlan -Context $TaskD
      $PubD.State.OpenPrCalls | Should -Be 0
      $TaskD.TaskData.Contains('PendingPublicationPlans') | Should -BeTrue

      # Committed removal branch in AwaitingPullRequest (with verifiable commit on writer!) when upstream added fr-FR -> MUST STILL reject opening PR!
      $CommitSha404 = ('e' * 40)
      $PubD.State.Branches[$RemBranch404] = $CommitSha404
      $PubD.State.BranchCommits[$RemBranch404] = @{ Sha = $CommitSha404; BaseSha = $PubD.State.BaseSha; Additions = [ordered]@{}; Deletions = $OrigFiles404 }
      $DD2 = Get-DumplingsTaskData -Context $TaskD
      $DD2['PendingPublicationPlans']['pk-404'].Actions[0].Status = 'AwaitingPullRequest'
      $DD2['PendingPublicationPlans']['pk-404'].Actions[0].Commit = $CommitSha404
      Save-DumplingsTaskData -Context $TaskD
      Resume-DumplingsTaskPublicationPlan -Context $TaskD
      $PubD.State.OpenPrCalls | Should -Be 0
      $TaskD.TaskData.Contains('PendingPublicationPlans') | Should -BeTrue
    } finally { $TaskD.ArtifactOwner.Dispose() }

    # E. Round-5 P1s: (1) RemoveLastVersion recovery selects destination's 2.0 (not stale local 1.0); (2) Self-PR recovery conflict check scoped to candidate version & independent of CloseOldPullRequests
    $DirE = Join-Path $TestDrive ("r5-p1-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $DirE -ItemType Directory -Force
    Set-Content -LiteralPath (Join-Path $DirE 'Script.ps1') 'param($Context)'
    $PubE = New-FakePubService -Versions ([ordered]@{
        '1.0.0' = @{ Version = '1.0.0'; ReleaseNotes = 'v1'; Url = 'https://example.test/1.exe' }
      }) -ExtraConfig @{ CloseOldPullRequests = $false }
    $PubE.State['DestVersions'] = @('1.0.0', '2.0.0')
    $PubE.PullRequest | Add-Member ScriptMethod ReadManifestsAt {
      param($PkgId, $Ver, $Rev)
      @{
        Status = 'Found'
        Documents = @{
          Version   = "PackageIdentifier: $PkgId`nPackageVersion: $Ver`nDefaultLocale: en-US`nManifestType: version`nManifestVersion: 1.10.0`n"
          Installer = "PackageIdentifier: $PkgId`nPackageVersion: $Ver`nInstallers:`n- Architecture: x64`n  InstallerType: inno`n  InstallerUrl: https://example.test/$Ver.exe`n  InstallerSha256: $('A' * 64)`nManifestType: installer`nManifestVersion: 1.10.0`n"
          Locale    = @{ 'en-US' = "PackageIdentifier: $PkgId`nPackageVersion: $Ver`nPackageLocale: en-US`nPublisher: Example`nPackageName: Example`nLicense: MIT`nShortDescription: Example`nManifestType: defaultLocale`nManifestVersion: 1.10.0`n" }
        }
      }
    } -Force
    $Pfx2E = Get-WinGetGitHubPackagePath -PackageIdentifier 'Contoso.R5' -PackageVersion '2.0.0' -RootPath 'manifests'
    $Pfx3E = Get-WinGetGitHubPackagePath -PackageIdentifier 'Contoso.R5' -PackageVersion '3.0.0' -RootPath 'manifests'
    # Unrelated self PR touching only 1.0.0 must NOT block 3.0.0 recovery!
    $Pfx1E = Get-WinGetGitHubPackagePath -PackageIdentifier 'Contoso.R5' -PackageVersion '1.0.0' -RootPath 'manifests'
    $PubE.State.OpenPrs = @([pscustomobject]@{
        number = 801; state = 'open'; title = 'Contoso.R5 version 1.0.0'; user = @{ login = 'SpecterShell' }
        head = @{ ref = 'old-1'; sha = ('5' * 40); repo = @{ id = 2001 } }; base = @{ ref = 'master'; sha = ('1' * 40); repo = @{ id = 1001 } }
        Files = @([pscustomobject]@{ filename = "$Pfx1E/Contoso.R5.yaml"; status = 'modified' })
      })
    $TaskE = New-DumplingsPackageTaskContext -Properties @{
      Name = 'Contoso.R5'; Path = $DirE; Services = @{ publish = @($PubE) }
      Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.R5'; StateFormat = 2; RemoveLastVersion = $true; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
    }
    try {
      $TaskE.SnapshotId = 1L
      $TaskE.CurrentState = [ordered]@{ Version = '3.0.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/3.exe'; InstallerSha256 = ('C' * 64) }); Locale = @() }
      $ResE = Invoke-WinGetManifestPublication -Publication $PubE -Task $TaskE -SkipInstallerAnalysis -IsRecovery -Dry
      ($ResE.Deletions -join ',') | Should -Match ([regex]::Escape($Pfx2E))
      ($ResE.Deletions -join ',') | Should -Not -Match ([regex]::Escape($Pfx1E))

      # Conflicting self PR touching 3.0.0 MUST block recovery EVEN WITH CloseOldPullRequests = $false!
      $PubE.State.OpenPrs = @([pscustomobject]@{
          number = 802; state = 'open'; title = 'Contoso.R5 version 3.0.0'; user = @{ login = 'SpecterShell' }
          head = @{ ref = 'conflict-3'; sha = ('6' * 40); repo = @{ id = 2001 } }; base = @{ ref = 'master'; sha = ('1' * 40); repo = @{ id = 1001 } }
          Files = @([pscustomobject]@{ filename = "$Pfx3E/Contoso.R5.yaml"; status = 'added' })
        })
      { Invoke-WinGetManifestPublication -Publication $PubE -Task $TaskE -SkipInstallerAnalysis -IsRecovery -Dry } | Should -Throw '*Conflicting open self pull request #802*'
    } finally { $TaskE.ArtifactOwner.Dispose() }
  }

  It 'formats PR titles with New version, Add version, Update, New package, Remove version, RealVersion suffix, and NewCommitType override while preserving Ice deferred-metadata PRs' {
    $SavedPref = $Global:DumplingsPreference
    $SavedSession = $Global:DumplingsSessionStorage
    try {
      $Global:DumplingsPreference = @{ EnableWrite = $true; EnableSubmit = $true; Dry = $false }
      $Global:DumplingsSessionStorage = @{ ClaimNamespaces = [Collections.Concurrent.ConcurrentDictionary[string, Collections.Concurrent.ConcurrentDictionary[string, string]]]::new([StringComparer]::Ordinal) }

      # 1. Normal upgrade (1.0.0 -> 2.0.0) => 'New version: Contoso.TitleFmt version 2.0.0'
      $Dir1 = Join-Path $TestDrive ("title-newver-" + [guid]::NewGuid().ToString('N'))
      $null = New-Item -Path $Dir1 -ItemType Directory -Force
      Set-Content -LiteralPath (Join-Path $Dir1 'Script.ps1') 'param($Context)'
      $Pub1 = New-FakePubService -Id 'pub-t1' -VersionsMap @{
        '1.0.0' = @{ Version = '1.0.0'; Url = 'https://example.test/1.exe' }
      }
      $Pfx1 = Get-WinGetGitHubPackagePath -PackageIdentifier 'Contoso.TitleFmt' -PackageVersion '1.0.0' -RootPath 'manifests'
      # An open deferred-metadata Ice PR (#555 new format, #557 pre-patch format) must NOT be closed during a normal update with RemoveLastVersion,
      # whereas a normal superseded self PR (#556) for 1.0.0 IS closed.
      $IcePr = [pscustomobject]@{
        number = 555; state = 'open'; title = 'Update: Contoso.TitleFmt version 1.0.0 (deferred metadata)'
        body = "<!-- dumplings:ice-metadata -->`n`nFill missing release metadata for this exact version."
        user = @{ login = 'SpecterShell' }
        head = @{ ref = 'dumplings-ice/abc'; sha = ('5' * 40); repo = @{ id = 2001 } }
        base = @{ ref = 'master'; sha = ('1' * 40); repo = @{ id = 1001 } }
        Files = @([pscustomobject]@{ filename = "$Pfx1/Contoso.TitleFmt.locale.en-US.yaml"; status = 'modified' })
      }
      $LegacyIcePr = [pscustomobject]@{
        number = 557; state = 'open'; title = 'Fill release metadata for Contoso.TitleFmt version 1.0.0'
        body = 'Fill missing release metadata for this exact version.'
        user = @{ login = 'SpecterShell' }
        head = @{ ref = 'dumplings-ice/legacy'; sha = ('7' * 40); repo = @{ id = 2001 } }
        base = @{ ref = 'master'; sha = ('1' * 40); repo = @{ id = 1001 } }
        Files = @([pscustomobject]@{ filename = "$Pfx1/Contoso.TitleFmt.locale.en-US.yaml"; status = 'modified' })
      }
      $OldSelfPr = [pscustomobject]@{
        number = 556; state = 'open'; title = 'New version: Contoso.TitleFmt version 1.0.0'
        body = 'Created by Dumplings.'
        user = @{ login = 'SpecterShell' }
        head = @{ ref = 'Contoso.TitleFmt-1.0.0'; sha = ('6' * 40); repo = @{ id = 2001 } }
        base = @{ ref = 'master'; sha = ('1' * 40); repo = @{ id = 1001 } }
        Files = @(
          [pscustomobject]@{ filename = "$Pfx1/Contoso.TitleFmt.yaml"; status = 'added' }
          [pscustomobject]@{ filename = "$Pfx1/Contoso.TitleFmt.installer.yaml"; status = 'added' }
          [pscustomobject]@{ filename = "$Pfx1/Contoso.TitleFmt.locale.en-US.yaml"; status = 'added' }
        )
      }
      $Pub1.State.OpenPrs = @($IcePr, $LegacyIcePr, $OldSelfPr)
      $Task1 = New-DumplingsPackageTaskContext -Properties @{
        Name = 'Contoso.TitleFmt'; Path = $Dir1; Services = @{ publish = @($Pub1) }
        Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.TitleFmt'; RemoveLastVersion = $true; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
      }
      try {
        $Task1.SnapshotId = 1L
        $Task1.CurrentState = [ordered]@{ Version = '2.0.0'; ReleaseTime = [datetimeoffset]'2026-12-17T00:00:00Z'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/2.exe'; InstallerSha256 = ('B' * 64) }); Locale = @() }
        $Res1 = Invoke-WinGetManifestPublication -Publication $Pub1 -Task $Task1 -SkipInstallerAnalysis
        $Res1.Status | Should -BeExactly 'Submitted'
        $Pub1.State.Calls | Should -Contain 'target.openpr:New version: Contoso.TitleFmt version 2.0.0'
        $Pub1.State.PullRequests[$Res1.PullRequestNumber].body | Should -Match 'Dumplings'
        $Pub1.State.Calls | Should -Not -Contain 'target.close:#555'
        $Pub1.State.Calls | Should -Not -Contain 'target.close:#557'
        $Pub1.State.Calls | Should -Contain 'target.close:#556'

        # 2. RealVersion suffix (Version='2026-12-17', RealVersion='2.1.0') => 'New version: Contoso.TitleFmt version 2.1.0 (2026-12-17)'
        $Global:DumplingsSessionStorage.ClaimNamespaces.Clear()
        $Task1.CurrentState = [ordered]@{ Version = '2026-12-17'; RealVersion = '2.1.0'; ReleaseTime = [datetimeoffset]'2026-12-17T00:00:00Z'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/2.1.exe'; InstallerSha256 = ('C' * 64) }); Locale = @() }
        $Res2 = Invoke-WinGetManifestPublication -Publication $Pub1 -Task $Task1 -SkipInstallerAnalysis
        $Res2.Status | Should -BeExactly 'Submitted'
        $Pub1.State.Calls | Should -Contain 'target.openpr:New version: Contoso.TitleFmt version 2.1.0 (2026-12-17)'
      } finally { $Task1.ArtifactOwner.Dispose() }

      # 3. Rollback AddAndRemove (unpublished 1.5.0 < highest published 2.0.0, removing 2.0.0) => 'Rollback: Contoso.AddVer version 1.5.0'
      $Dir3 = Join-Path $TestDrive ("title-addver-" + [guid]::NewGuid().ToString('N'))
      $null = New-Item -Path $Dir3 -ItemType Directory -Force
      Set-Content -LiteralPath (Join-Path $Dir3 'Script.ps1') 'param($Context)'
      $Pub3 = New-FakePubService -Id 'pub-t3' -VersionsMap @{
        '1.0.0' = @{ Version = '1.0.0'; Url = 'https://example.test/1.exe' }
        '2.0.0' = @{ Version = '2.0.0'; Url = 'https://example.test/2.exe' }
      }
      $Task3 = New-DumplingsPackageTaskContext -Properties @{
        Name = 'Contoso.AddVer'; Path = $Dir3; Services = @{ publish = @($Pub3) }
        Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.AddVer'; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
      }
      try {
        $Task3.SnapshotId = 1L
        $Task3.CurrentState = [ordered]@{ Version = '1.5.0'; ReleaseTime = [datetimeoffset]'2026-12-17T00:00:00Z'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/1.5.exe'; InstallerSha256 = ('D' * 64) }); Locale = @() }
        $Res3 = Invoke-WinGetManifestPublication -Publication $Pub3 -Task $Task3 -SkipInstallerAnalysis
        $Res3.Status | Should -BeExactly 'Submitted'
        $Pub3.State.Calls | Should -Contain 'target.openpr:Rollback: Contoso.AddVer version 1.5.0'
      } finally { $Task3.ArtifactOwner.Dispose() }

      # 4. Update existing published version (2.0.0 == published 2.0.0) => 'Update: Contoso.UpdVer version 2.0.0'
      $Dir4 = Join-Path $TestDrive ("title-updver-" + [guid]::NewGuid().ToString('N'))
      $null = New-Item -Path $Dir4 -ItemType Directory -Force
      Set-Content -LiteralPath (Join-Path $Dir4 'Script.ps1') 'param($Context)'
      $Pub4 = New-FakePubService -Id 'pub-t4' -VersionsMap @{
        '2.0.0' = @{ Version = '2.0.0'; Url = 'https://example.test/2.exe' }
      }
      $Task4 = New-DumplingsPackageTaskContext -Properties @{
        Name = 'Contoso.UpdVer'; Path = $Dir4; Services = @{ publish = @($Pub4) }
        Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.UpdVer'; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
      }
      try {
        $Task4.SnapshotId = 1L
        $Task4.CurrentState = [ordered]@{ Version = '2.0.0'; ReleaseTime = [datetimeoffset]'2026-12-17T00:00:00Z'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/2-repack.exe'; InstallerSha256 = ('E' * 64) }); Locale = @() }
        $Res4 = Invoke-WinGetManifestPublication -Publication $Pub4 -Task $Task4 -SkipInstallerAnalysis
        $Res4.Status | Should -BeExactly 'Submitted'
        $Pub4.State.Calls | Should -Contain 'target.openpr:Update: Contoso.UpdVer version 2.0.0'
      } finally { $Task4.ArtifactOwner.Dispose() }

      # 5. Identifier change (Old.Pkg -> New.Pkg) => 'New package: New.Pkg version 2.0.0'
      $Dir5 = Join-Path $TestDrive ("title-newpkg-" + [guid]::NewGuid().ToString('N'))
      $null = New-Item -Path $Dir5 -ItemType Directory -Force
      Set-Content -LiteralPath (Join-Path $Dir5 'Script.ps1') 'param($Context)'
      $Pub5 = New-FakePubService -Id 'pub-t5' -VersionsMap @{
        '1.0.0' = @{ Version = '1.0.0'; Url = 'https://example.test/1.exe' }
      }
      $Task5 = New-DumplingsPackageTaskContext -Properties @{
        Name = 'New.PkgTitle'; Path = $Dir5; Services = @{ publish = @($Pub5) }
        Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Old.PkgTitle'; WinGetNewPackageIdentifier = 'New.PkgTitle'; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
      }
      try {
        $Task5.SnapshotId = 1L
        $Task5.CurrentState = [ordered]@{ Version = '2.0.0'; ReleaseTime = [datetimeoffset]'2026-12-17T00:00:00Z'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/2.exe'; InstallerSha256 = ('F' * 64) }); Locale = @() }
        $Res5 = Invoke-WinGetManifestPublication -Publication $Pub5 -Task $Task5 -SkipInstallerAnalysis
        $Res5.Status | Should -BeExactly 'Submitted'
        $Pub5.State.Calls | Should -Contain 'target.openpr:New package: New.PkgTitle version 2.0.0'
      } finally { $Task5.ArtifactOwner.Dispose() }

      # 6. Preference NewCommitType override => '<Override>: Contoso.Override version 2.0.0'
      $Global:DumplingsPreference = @{ EnableWrite = $true; EnableSubmit = $true; Dry = $false; NewCommitType = 'Custom action' }
      $Dir6 = Join-Path $TestDrive ("title-override-" + [guid]::NewGuid().ToString('N'))
      $null = New-Item -Path $Dir6 -ItemType Directory -Force
      Set-Content -LiteralPath (Join-Path $Dir6 'Script.ps1') 'param($Context)'
      $Pub6 = New-FakePubService -Id 'pub-t6' -VersionsMap @{
        '1.0.0' = @{ Version = '1.0.0'; Url = 'https://example.test/1.exe' }
      }
      $Task6 = New-DumplingsPackageTaskContext -Properties @{
        Name = 'Contoso.Override'; Path = $Dir6; Services = @{ publish = @($Pub6) }
        Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.Override'; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
      }
      try {
        $Task6.SnapshotId = 1L
        $Task6.CurrentState = [ordered]@{ Version = '2.0.0'; ReleaseTime = [datetimeoffset]'2026-12-17T00:00:00Z'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/2.exe'; InstallerSha256 = ('1' * 64) }); Locale = @() }
        $Res6 = Invoke-WinGetManifestPublication -Publication $Pub6 -Task $Task6 -SkipInstallerAnalysis
        $Res6.Status | Should -BeExactly 'Submitted'
        $Pub6.State.Calls | Should -Contain 'target.openpr:Custom action: Contoso.Override version 2.0.0'
      } finally { $Task6.ArtifactOwner.Dispose() }

      # 7. PendingPackage.Action = NewPullRequest with self-authored reference for the same version keeps referenced PR open!
      $Global:DumplingsPreference = @{ EnableWrite = $true; EnableSubmit = $true; Dry = $false }
      $Dir7 = Join-Path $TestDrive ("title-refkeep-" + [guid]::NewGuid().ToString('N'))
      $null = New-Item -Path $Dir7 -ItemType Directory -Force
      Set-Content -LiteralPath (Join-Path $Dir7 'Script.ps1') 'param($Context)'
      $Pub7 = New-FakePubService -Id 'pub-t7' -VersionsMap @{} -ExtraConfig @{
        PendingPackage = @{ Enabled = $true; Action = 'NewPullRequest'; TrustedAuthors = @('SpecterShell') }
      }
      $Pub7.Reader | Add-Member ScriptMethod GetVersions { param($PkgId, $Opts) @{ Status = 'PackageNotFound'; Versions = [string[]]@(); Provenance = @{ Source = 'fake' } } } -Force
      $Pfx7 = Get-WinGetGitHubPackagePath -PackageIdentifier 'Contoso.PendRef' -PackageVersion '1.0.0' -RootPath 'manifests'
      $RefPr7 = [pscustomobject]@{
        number = 701; html_url = 'https://github.com/microsoft/winget-pkgs/pull/701'; state = 'open'; merged = $false; draft = $false
        title = 'New package: Contoso.PendRef version 1.0.0'; user = @{ login = 'SpecterShell' }
        head = @{ ref = 'pend-ref-701'; sha = ('a' * 40); repo = @{ id = 2001; default_branch = 'master' } }
        base = @{ ref = 'master'; sha = ('1' * 40); repo = @{ id = 1001 } }
        changed_files = 3; updated_at = '2026-12-16T00:00:00Z'
        Files = @(
          [pscustomobject]@{ filename = "$Pfx7/Contoso.PendRef.yaml"; status = 'added' }
          [pscustomobject]@{ filename = "$Pfx7/Contoso.PendRef.installer.yaml"; status = 'added' }
          [pscustomobject]@{ filename = "$Pfx7/Contoso.PendRef.locale.en-US.yaml"; status = 'added' }
        )
      }
      $Pub7.State.OpenPrs = @($RefPr7)
      $Pub7.State.PullRequests[701] = $RefPr7
      $Task7 = New-DumplingsPackageTaskContext -Properties @{
        Name = 'Contoso.PendRef'; Path = $Dir7; Services = @{ publish = @($Pub7) }
        Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.PendRef'; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
      }
      try {
        $Task7.SnapshotId = 1L
        $Task7.CurrentState = [ordered]@{ Version = '1.0.0'; ReleaseTime = [datetimeoffset]'2026-12-17T00:00:00Z'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/1-changed.exe'; InstallerSha256 = ('2' * 64) }); Locale = @() }
        $Res7 = Invoke-WinGetManifestPublication -Publication $Pub7 -Task $Task7 -SkipInstallerAnalysis
        $Res7.Status | Should -BeExactly 'Submitted'
        $Pub7.State.Calls | Should -Contain 'target.openpr:New package: Contoso.PendRef version 1.0.0'
        $Pub7.State.PullRequests[$Res7.PullRequestNumber].body | Should -Match 'The referenced PR remains open'
        $Pub7.State.Calls | Should -Not -Contain 'target.close:#701'
      } finally { $Task7.ArtifactOwner.Dispose() }

      # 8. In-place UpdatePullRequest with identical manifests but stale title reconciles title with ZERO commits!
      $Dir8 = Join-Path $TestDrive ("title-inplace-only-" + [guid]::NewGuid().ToString('N'))
      $null = New-Item -Path $Dir8 -ItemType Directory -Force
      Set-Content -LiteralPath (Join-Path $Dir8 'Script.ps1') 'param($Context)'
      $Pub8 = New-FakePubService -Id 'pub-t8' -VersionsMap @{
        '1.0.0' = @{ Version = '1.0.0'; Url = 'https://example.test/1.exe' }
      } -ExtraConfig @{
        ExistingPackage = @{ Action = 'UpdatePullRequest'; TrustedAuthors = @('SpecterShell') }
      }
      $Pfx8 = Get-WinGetGitHubPackagePath -PackageIdentifier 'Contoso.TitleOnly' -PackageVersion '2.0.0' -RootPath 'manifests'
      $RefPr8 = [pscustomobject]@{
        number = 801; html_url = 'https://github.com/microsoft/winget-pkgs/pull/801'; state = 'open'; merged = $false; draft = $false
        title = 'Contoso.TitleOnly version 2.0.0'; user = @{ login = 'SpecterShell' }
        head = @{ ref = 'title-only-801'; sha = ('b' * 40); repo = @{ id = 2001; default_branch = 'master' } }
        base = @{ ref = 'master'; sha = ('1' * 40); repo = @{ id = 1001 } }
        changed_files = 3; updated_at = '2026-12-16T00:00:00Z'
        Files = @(
          [pscustomobject]@{ filename = "$Pfx8/Contoso.TitleOnly.yaml"; status = 'added' }
          [pscustomobject]@{ filename = "$Pfx8/Contoso.TitleOnly.installer.yaml"; status = 'added' }
          [pscustomobject]@{ filename = "$Pfx8/Contoso.TitleOnly.locale.en-US.yaml"; status = 'added' }
        )
      }
      $Pub8.State.Branches['title-only-801'] = ('b' * 40)
      $Pub8.State.OpenPrs = @($RefPr8)
      $Pub8.State.PullRequests[801] = $RefPr8
      $Task8 = New-DumplingsPackageTaskContext -Properties @{
        Name = 'Contoso.TitleOnly'; Path = $Dir8; Services = @{ publish = @($Pub8) }
        Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.TitleOnly'; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
      }
      try {
        $Task8.SnapshotId = 1L
        $Task8.CurrentState = [ordered]@{ Version = '2.0.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/app-2.0.0.exe'; InstallerSha256 = ('A' * 64) }); Locale = @([ordered]@{ Locale = 'en-US'; Key = 'ReleaseNotes'; Value = 'Pending PR notes' }) }
        # First compute exact projected YAML via -Dry so the fake PR serves byte-identical manifests!
        $DryPlan8 = Invoke-WinGetManifestPublication -Publication $Pub8 -Task $Task8 -SkipInstallerAnalysis -Dry
        $ExactDocs8 = $DryPlan8.Content
        $Pub8.PullRequest | Add-Member ScriptMethod ReadPullRequestManifests {
          param($Num, $PkgId, $Ver)
          $P = $this.GetPullRequest($Num)
          @{
            Status     = 'Found'
            Documents  = @{ Version = $ExactDocs8.Version; Installer = $ExactDocs8.Installer; Locale = $ExactDocs8.Locale }
            Provenance = @{
              Revision         = $P.head.sha; HeadSha = $P.head.sha; HeadRepositoryId = $P.head.repo.id; HeadRef = $P.head.ref
              BaseRepositoryId = 1001; BaseRef = 'master'; BaseSha = $P.base.sha; ManifestPath = 'manifests'
            }
          }
        }.GetNewClosure() -Force
        $Res8 = Invoke-WinGetManifestPublication -Publication $Pub8 -Task $Task8 -SkipInstallerAnalysis
        $Res8.Status | Should -BeExactly 'UpdatedPullRequest'
        $Pub8.State.CommitCalls | Should -Be 0
        $Pub8.State.TitleCalls | Should -Be 1
        $RefPr8.title | Should -BeExactly 'New version: Contoso.TitleOnly version 2.0.0'
      } finally { $Task8.ArtifactOwner.Dispose() }

      # 9. Recovery with PackageNotFound at destination + stale reader template => 'New package:' (NOT 'New version:')!
      $Dir9 = Join-Path $TestDrive ("title-recfirst-" + [guid]::NewGuid().ToString('N'))
      $null = New-Item -Path $Dir9 -ItemType Directory -Force
      Set-Content -LiteralPath (Join-Path $Dir9 'Script.ps1') 'param($Context)'
      $Pub9 = New-FakePubService -Id 'pub-t9' -VersionsMap @{
        '1.0.0' = @{ Version = '1.0.0'; Url = 'https://example.test/1.exe' }
      }
      $Pub9.State.DestVersions = @()
      $Task9 = New-DumplingsPackageTaskContext -Properties @{
        Name = 'Contoso.RecFirst'; Path = $Dir9; Services = @{ publish = @($Pub9) }
        Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.RecFirst'; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
      }
      try {
        $Task9.SnapshotId = 1L
        $Task9.CurrentState = [ordered]@{ Version = '2.0.0'; ReleaseTime = [datetimeoffset]'2026-12-17T00:00:00Z'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/2.exe'; InstallerSha256 = ('3' * 64) }); Locale = @() }
        $Res9 = Invoke-WinGetManifestPublication -Publication $Pub9 -Task $Task9 -SkipInstallerAnalysis -IsRecovery
        $Res9.Status | Should -BeExactly 'Submitted'
        $Pub9.State.Calls | Should -Contain 'target.openpr:New package: Contoso.RecFirst version 2.0.0'
      } finally { $Task9.ArtifactOwner.Dispose() }

      # 10. PendingPackage.Action = NewPullRequest resumes cleanly when OpenPullRequest fails after commit, keeping reference PR open!
      $Dir10 = Join-Path $TestDrive ("title-pendresume-" + [guid]::NewGuid().ToString('N'))
      $null = New-Item -Path $Dir10 -ItemType Directory -Force
      Set-Content -LiteralPath (Join-Path $Dir10 'Script.ps1') 'param($Context)'
      $Pub10 = New-FakePubService -Id 'pub-t10' -VersionsMap @{} -ExtraConfig @{
        PendingPackage = @{ Enabled = $true; Action = 'NewPullRequest'; TrustedAuthors = @('SpecterShell') }
      }
      $Pub10.Reader | Add-Member ScriptMethod GetVersions { param($PkgId, $Opts) @{ Status = 'PackageNotFound'; Versions = [string[]]@(); Provenance = @{ Source = 'fake' } } } -Force
      $Pfx10 = Get-WinGetGitHubPackagePath -PackageIdentifier 'Contoso.PendResume' -PackageVersion '1.0.0' -RootPath 'manifests'
      $RefPr10 = [pscustomobject]@{
        number = 702; html_url = 'https://github.com/microsoft/winget-pkgs/pull/702'; state = 'open'; merged = $false; draft = $false
        title = 'New package: Contoso.PendResume version 1.0.0'; user = @{ login = 'SpecterShell' }
        head = @{ ref = 'pend-ref-702'; sha = ('c' * 40); repo = @{ id = 2001; default_branch = 'master' } }
        base = @{ ref = 'master'; sha = ('1' * 40); repo = @{ id = 1001 } }
        changed_files = 3; updated_at = '2026-12-16T00:00:00Z'
        Files = @(
          [pscustomobject]@{ filename = "$Pfx10/Contoso.PendResume.yaml"; status = 'added' }
          [pscustomobject]@{ filename = "$Pfx10/Contoso.PendResume.installer.yaml"; status = 'added' }
          [pscustomobject]@{ filename = "$Pfx10/Contoso.PendResume.locale.en-US.yaml"; status = 'added' }
        )
      }
      $Pub10.State.OpenPrs = @($RefPr10)
      $Pub10.State.PullRequests[702] = $RefPr10
      $Pub10.State.FailOnOpenPrCall = 1
      $Task10 = New-DumplingsPackageTaskContext -Properties @{
        Name = 'Contoso.PendResume'; Path = $Dir10; Services = @{ publish = @($Pub10) }
        Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.PendResume'; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
      }
      try {
        $Task10.SnapshotId = 1L
        $Task10.CurrentState = [ordered]@{ Version = '1.0.0'; ReleaseTime = [datetimeoffset]'2026-12-17T00:00:00Z'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/1-changed.exe'; InstallerSha256 = ('4' * 64) }); Locale = @() }
        { Invoke-WinGetManifestPublication -Publication $Pub10 -Task $Task10 -SkipInstallerAnalysis } | Should -Throw '*Simulated OpenPullRequest failure*'
        $Pub10.State.CommitCalls | Should -Be 1

        $Pub10.State.FailOnOpenPrCall = 0
        # First verify that if the referenced PR was closed or retargeted before resume, recovery fails closed and retains the plan!
        $RefPr10.state = 'closed'
        $Global:DumplingsSessionStorage.ClaimNamespaces.Clear()
        $Task10Closed = New-DumplingsPackageTaskContext -Properties @{
          Name = 'Contoso.PendResume'; Path = $Dir10; Services = @{ publish = @($Pub10) }
          Config = Copy-Object $Task10.Config
        }
        try {
          Resume-DumplingsTaskPublicationPlan -Context $Task10Closed
          $Pub10.State.OpenPrCalls | Should -Be 1
          (Get-DumplingsTaskData -Context $Task10Closed).Contains('PendingPublicationPlans') | Should -BeTrue
        } finally { $Task10Closed.ArtifactOwner.Dispose() }

        # Restore exact open reference state and verify resume succeeds cleanly with 1 commit total!
        $RefPr10.state = 'open'
        $Global:DumplingsSessionStorage.ClaimNamespaces.Clear()
        $Task10b = New-DumplingsPackageTaskContext -Properties @{
          Name = 'Contoso.PendResume'; Path = $Dir10; Services = @{ publish = @($Pub10) }
          Config = Copy-Object $Task10.Config
        }
        try {
          Resume-DumplingsTaskPublicationPlan -Context $Task10b
          $Pub10.State.CommitCalls | Should -Be 1
          $Pub10.State.OpenPrCalls | Should -Be 2
          $Pub10.State.Calls | Should -Contain 'target.openpr:New package: Contoso.PendResume version 1.0.0'
          $OpenedNum10 = ($Pub10.State.PullRequests.Keys | Where-Object { $_ -ne 702 } | Select-Object -First 1)
          $Pub10.State.PullRequests[$OpenedNum10].body | Should -Match 'The referenced PR remains open'
          $Pub10.State.Calls | Should -Not -Contain 'target.close:#702'
          $Data10b = Get-DumplingsTaskData -Context $Task10b
          $Data10b.Contains('PendingPublicationPlans') | Should -BeFalse
        } finally { $Task10b.ArtifactOwner.Dispose() }
      } finally { $Task10.ArtifactOwner.Dispose() }
    } finally {
      $Global:DumplingsPreference = $SavedPref
      $Global:DumplingsSessionStorage = $SavedSession
    }
  }

  It 'reconciles stale reader versions against destination head for explicit and inferred removal without accidental rollback' {
    $SavedPref = $Global:DumplingsPreference
    $SavedSession = $Global:DumplingsSessionStorage
    try {
      $Global:DumplingsPreference = @{ EnableWrite = $true; EnableSubmit = $true; Dry = $false }
      $Global:DumplingsSessionStorage = @{ ClaimNamespaces = [Collections.Concurrent.ConcurrentDictionary[string, Collections.Concurrent.ConcurrentDictionary[string, string]]]::new([StringComparer]::Ordinal) }

      # 1. Explicit RemoveLastVersion: stale reader has only 0.1.6976, upstream replaced it with 0.1.6988 -> removes 0.1.6988 cleanly
      $Dir1 = Join-Path $TestDrive ("stale-rem-1-" + [guid]::NewGuid().ToString('N'))
      $null = New-Item -Path $Dir1 -ItemType Directory -Force
      Set-Content -LiteralPath (Join-Path $Dir1 'Script.ps1') 'param($Context)'
      $Pub1 = New-FakePubService -Id 'pub-stale-1' -VersionsMap ([ordered]@{
          '0.1.6976' = @{ Version = '0.1.6976'; Url = 'https://example.test/magpie-6976.exe' }
        })
      $Pub1.State['DestVersionsMap'] = [ordered]@{
        '0.1.6988' = @{ Version = '0.1.6988'; Url = 'https://example.test/magpie-6988.exe' }
      }
      $Task1 = New-DumplingsPackageTaskContext -Properties @{
        Name = 'yetone.Magpie.CLI'; Path = $Dir1; Services = @{ publish = @($Pub1) }
        Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'yetone.Magpie.CLI'; RemoveLastVersion = $true; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
      }
      try {
        $Task1.SnapshotId = 62L
        $Task1.CurrentState = [ordered]@{ Version = '0.1.6994'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/magpie-6994.exe'; InstallerSha256 = ('B' * 64) }); Locale = @() }
        $Res1 = Invoke-WinGetManifestPublication -Publication $Pub1 -Task $Task1 -SkipInstallerAnalysis -Dry
        $Res1.ActionShape | Should -BeExactly 'AddAndRemove'
        $Pfx6988 = Get-WinGetGitHubPackagePath -PackageIdentifier 'yetone.Magpie.CLI' -PackageVersion '0.1.6988' -RootPath 'manifests'
        $Res1.Deletions.Count | Should -Be 3
        ($Res1.Deletions -join ',') | Should -Match ([regex]::Escape($Pfx6988))
      } finally { $Task1.ArtifactOwner.Dispose() }

      # 2. Explicit RemoveLastVersion: stale reader has 1.0.0, upstream has 1.0.0 and 2.0.0 -> removes true latest 2.0.0 (not 1.0.0)
      $Dir2 = Join-Path $TestDrive ("stale-rem-2-" + [guid]::NewGuid().ToString('N'))
      $null = New-Item -Path $Dir2 -ItemType Directory -Force
      Set-Content -LiteralPath (Join-Path $Dir2 'Script.ps1') 'param($Context)'
      $Pub2 = New-FakePubService -Id 'pub-stale-2' -VersionsMap ([ordered]@{
          '1.0.0' = @{ Version = '1.0.0'; Url = 'https://example.test/app-1.exe' }
        })
      $Pub2.State['DestVersionsMap'] = [ordered]@{
        '1.0.0' = @{ Version = '1.0.0'; Url = 'https://example.test/app-1.exe' }
        '2.0.0' = @{ Version = '2.0.0'; Url = 'https://example.test/app-2.exe' }
      }
      $Task2 = New-DumplingsPackageTaskContext -Properties @{
        Name = 'Contoso.StaleLatest'; Path = $Dir2; Services = @{ publish = @($Pub2) }
        Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.StaleLatest'; RemoveLastVersion = $true; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
      }
      try {
        $Task2.SnapshotId = 2L
        $Task2.CurrentState = [ordered]@{ Version = '3.0.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/app-3.exe'; InstallerSha256 = ('C' * 64) }); Locale = @() }
        $Res2 = Invoke-WinGetManifestPublication -Publication $Pub2 -Task $Task2 -SkipInstallerAnalysis -Dry
        $Res2.ActionShape | Should -BeExactly 'AddAndRemove'
        $Pfx20 = Get-WinGetGitHubPackagePath -PackageIdentifier 'Contoso.StaleLatest' -PackageVersion '2.0.0' -RootPath 'manifests'
        $Pfx10 = Get-WinGetGitHubPackagePath -PackageIdentifier 'Contoso.StaleLatest' -PackageVersion '1.0.0' -RootPath 'manifests'
        ($Res2.Deletions -join ',') | Should -Match ([regex]::Escape($Pfx20))
        ($Res2.Deletions -join ',') | Should -Not -Match ([regex]::Escape($Pfx10))
      } finally { $Task2.ArtifactOwner.Dispose() }

      # 3. Explicit RemoveLastVersion: destination returns PackageNotFound -> fails closed immediately
      $Dir3 = Join-Path $TestDrive ("stale-rem-3-" + [guid]::NewGuid().ToString('N'))
      $null = New-Item -Path $Dir3 -ItemType Directory -Force
      Set-Content -LiteralPath (Join-Path $Dir3 'Script.ps1') 'param($Context)'
      $Pub3 = New-FakePubService -Id 'pub-stale-3' -VersionsMap ([ordered]@{
          '1.0.0' = @{ Version = '1.0.0'; Url = 'https://example.test/app-1.exe' }
        })
      $Pub3.State['DestVersionsMap'] = [ordered]@{}
      $Task3 = New-DumplingsPackageTaskContext -Properties @{
        Name = 'Contoso.StaleGone'; Path = $Dir3; Services = @{ publish = @($Pub3) }
        Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.StaleGone'; RemoveLastVersion = $true; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
      }
      try {
        $Task3.SnapshotId = 3L
        $Task3.CurrentState = [ordered]@{ Version = '1.0.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/app-1b.exe'; InstallerSha256 = ('D' * 64) }); Locale = @() }
        { Invoke-WinGetManifestPublication -Publication $Pub3 -Task $Task3 -SkipInstallerAnalysis -Dry } | Should -Throw '*published version selected for removal is unavailable*'
      } finally { $Task3.ArtifactOwner.Dispose() }

      # 4. Explicit RemoveLastVersion: reader has 1.0.0, destination already has target 2.0.0 with destination-only metadata -> refreshes baseline from destination, preserves destination metadata, plans Update with no version removal
      $Dir4 = Join-Path $TestDrive ("stale-rem-4-" + [guid]::NewGuid().ToString('N'))
      $null = New-Item -Path $Dir4 -ItemType Directory -Force
      Set-Content -LiteralPath (Join-Path $Dir4 'Script.ps1') 'param($Context)'
      $Pub4 = New-FakePubService -Id 'pub-stale-4' -VersionsMap ([ordered]@{
          '1.0.0' = @{ Version = '1.0.0'; Url = 'https://example.test/app-1.exe'; Publisher = 'Stale Fork Publisher' }
        })
      $Pub4.State['DestVersionsMap'] = [ordered]@{
        '1.0.0' = @{ Version = '1.0.0'; Url = 'https://example.test/app-1.exe'; Publisher = 'Stale Fork Publisher' }
        '2.0.0' = @{ Version = '2.0.0'; Url = 'https://example.test/app-2.exe'; Publisher = 'Upstream Authoritative Publisher'; ExtraLocales = [ordered]@{ 'fr-FR' = 'Description FR' } }
      }
      $Task4 = New-DumplingsPackageTaskContext -Properties @{
        Name = 'Contoso.StaleExactNew'; Path = $Dir4; Services = @{ publish = @($Pub4) }
        Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.StaleExactNew'; RemoveLastVersion = $true; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
      }
      try {
        $Task4.SnapshotId = 4L
        $Task4.CurrentState = [ordered]@{ Version = '2.0.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/app-2b.exe'; InstallerSha256 = ('E' * 64) }); Locale = @() }
        $Res4 = Invoke-WinGetManifestPublication -Publication $Pub4 -Task $Task4 -SkipInstallerAnalysis -Dry
        $Res4.ActionShape | Should -BeExactly 'Update'
        $Res4.Content.Locale['en-US'] | Should -Match 'Upstream Authoritative Publisher'
        $Res4.Content.Locale.Contains('fr-FR') | Should -BeTrue
        $Res4.Baseline.Revision | Should -BeExactly $Pub4.State.BaseSha
        $Res4.Deletions.Count | Should -Be 0
      } finally { $Task4.ArtifactOwner.Dispose() }

      # 5. Same-version different-content: both reader and destination list 2.0.0, but destination updated metadata -> still refreshes from destination BaseSha and updates provenance
      $Dir5 = Join-Path $TestDrive ("stale-rem-5-" + [guid]::NewGuid().ToString('N'))
      $null = New-Item -Path $Dir5 -ItemType Directory -Force
      Set-Content -LiteralPath (Join-Path $Dir5 'Script.ps1') 'param($Context)'
      $Pub5 = New-FakePubService -Id 'pub-stale-5' -VersionsMap ([ordered]@{
          '2.0.0' = @{ Version = '2.0.0'; Url = 'https://example.test/app-2.exe'; Publisher = 'Old Fork Metadata' }
        })
      $Pub5.State['DestVersionsMap'] = [ordered]@{
        '2.0.0' = @{ Version = '2.0.0'; Url = 'https://example.test/app-2.exe'; Publisher = 'Updated Upstream Metadata'; ExtraLocales = [ordered]@{ 'fr-FR' = 'Notes FR' } }
      }
      $Task5 = New-DumplingsPackageTaskContext -Properties @{
        Name = 'Contoso.StaleSameVer'; Path = $Dir5; Services = @{ publish = @($Pub5) }
        Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.StaleSameVer'; RemoveLastVersion = $true; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
      }
      try {
        $Task5.SnapshotId = 5L
        $Task5.CurrentState = [ordered]@{ Version = '2.0.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/app-2c.exe'; InstallerSha256 = ('F' * 64) }); Locale = @() }
        $Res5 = Invoke-WinGetManifestPublication -Publication $Pub5 -Task $Task5 -SkipInstallerAnalysis -Dry
        $Res5.ActionShape | Should -BeExactly 'Update'
        $Res5.Content.Locale['en-US'] | Should -Match 'Updated Upstream Metadata'
        $Res5.Baseline.Revision | Should -BeExactly $Pub5.State.BaseSha
        $Res5.Baseline.Identity.RepositoryId | Should -Be 1001
        $Res5.Deletions.Count | Should -Be 0
      } finally { $Task5.ArtifactOwner.Dispose() }

      # 6. Forward update refused when destination already has newer 3.0.0 (both explicit RemoveLastVersion and inferred removal fallback!)
      foreach ($ExplicitMode in @($true, $false)) {
        $Dir6 = Join-Path $TestDrive ("stale-rem-6-" + [guid]::NewGuid().ToString('N'))
        $null = New-Item -Path $Dir6 -ItemType Directory -Force
        Set-Content -LiteralPath (Join-Path $Dir6 'Script.ps1') 'param($Context)'
        $Pub6 = New-FakePubService -Id "pub-stale-6-$ExplicitMode" -VersionsMap ([ordered]@{
            '1.0.0' = @{ Version = '1.0.0'; Url = 'https://example.test/app-1.exe' }
          })
        $Pub6.State['DestVersionsMap'] = [ordered]@{
          '3.0.0' = @{ Version = '3.0.0'; Url = 'https://example.test/app-3.exe' }
        }
        $Cfg6 = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.StaleNewer'; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
        if ($ExplicitMode) { $Cfg6['RemoveLastVersion'] = $true }
        $Task6 = New-DumplingsPackageTaskContext -Properties @{
          Name = 'Contoso.StaleNewer'; Path = $Dir6; Services = @{ publish = @($Pub6) }
          Config = $Cfg6
        }
        try {
          $Task6.SnapshotId = 6L
          $Task6.CurrentState = [ordered]@{ Version = '2.0.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/app-2.exe'; InstallerSha256 = ('1' * 64) }); Locale = @() }
          { Invoke-WinGetManifestPublication -Publication $Pub6 -Task $Task6 -SkipInstallerAnalysis -Dry } | Should -Throw "*newer version '3.0.0' is already published*"
        } finally { $Task6.ArtifactOwner.Dispose() }
      }

      # 7. Inferred removal: (a) reader has 1.0.0, upstream replaced with 2.0.0 reusing same URL, candidate 3.0.0 reuses same URL -> falls back to GetVersionsAt and removes 2.0.0
      $Dir7 = Join-Path $TestDrive ("stale-rem-7-" + [guid]::NewGuid().ToString('N'))
      $null = New-Item -Path $Dir7 -ItemType Directory -Force
      Set-Content -LiteralPath (Join-Path $Dir7 'Script.ps1') 'param($Context)'
      $Pub7 = New-FakePubService -Id 'pub-stale-7' -VersionsMap ([ordered]@{
          '1.0.0' = @{ Version = '1.0.0'; Url = 'https://example.test/stable.exe' }
        })
      $Pub7.State['DestVersionsMap'] = [ordered]@{
        '2.0.0' = @{ Version = '2.0.0'; Url = 'https://example.test/stable.exe' }
      }
      $Task7 = New-DumplingsPackageTaskContext -Properties @{
        Name = 'Contoso.StaleInferred'; Path = $Dir7; Services = @{ publish = @($Pub7) }
        Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.StaleInferred'; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
      }
      try {
        $Task7.SnapshotId = 7L
        $Task7.CurrentState = [ordered]@{ Version = '3.0.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/stable.exe'; InstallerSha256 = ('2' * 64) }); Locale = @() }
        $Res7 = Invoke-WinGetManifestPublication -Publication $Pub7 -Task $Task7 -SkipInstallerAnalysis -Dry
        $Res7.ActionShape | Should -BeExactly 'AddAndRemove'
        $Pfx7 = Get-WinGetGitHubPackagePath -PackageIdentifier 'Contoso.StaleInferred' -PackageVersion '2.0.0' -RootPath 'manifests'
        ($Res7.Deletions -join ',') | Should -Match ([regex]::Escape($Pfx7))
      } finally { $Task7.ArtifactOwner.Dispose() }

      # 7b. Inferred removal when stale reader 1.0.0 STILL exists alongside newer 2.0.0 on destination -> confirms latest at BaseSha and removes 2.0.0 (not 1.0.0)
      $Dir7b = Join-Path $TestDrive ("stale-rem-7b-" + [guid]::NewGuid().ToString('N'))
      $null = New-Item -Path $Dir7b -ItemType Directory -Force
      Set-Content -LiteralPath (Join-Path $Dir7b 'Script.ps1') 'param($Context)'
      $Pub7b = New-FakePubService -Id 'pub-stale-7b' -VersionsMap ([ordered]@{
          '1.0.0' = @{ Version = '1.0.0'; Url = 'https://example.test/stable.exe' }
        })
      $Pub7b.State['DestVersionsMap'] = [ordered]@{
        '1.0.0' = @{ Version = '1.0.0'; Url = 'https://example.test/stable.exe' }
        '2.0.0' = @{ Version = '2.0.0'; Url = 'https://example.test/stable.exe' }
      }
      $Task7b = New-DumplingsPackageTaskContext -Properties @{
        Name = 'Contoso.StaleInferredBoth'; Path = $Dir7b; Services = @{ publish = @($Pub7b) }
        Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.StaleInferredBoth'; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
      }
      try {
        $Task7b.SnapshotId = 7L
        $Task7b.CurrentState = [ordered]@{ Version = '3.0.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/stable.exe'; InstallerSha256 = ('2' * 64) }); Locale = @() }
        $Res7b = Invoke-WinGetManifestPublication -Publication $Pub7b -Task $Task7b -SkipInstallerAnalysis -Dry
        $Res7b.ActionShape | Should -BeExactly 'AddAndRemove'
        $Pfx7b2 = Get-WinGetGitHubPackagePath -PackageIdentifier 'Contoso.StaleInferredBoth' -PackageVersion '2.0.0' -RootPath 'manifests'
        $Pfx7b1 = Get-WinGetGitHubPackagePath -PackageIdentifier 'Contoso.StaleInferredBoth' -PackageVersion '1.0.0' -RootPath 'manifests'
        ($Res7b.Deletions -join ',') | Should -Match ([regex]::Escape($Pfx7b2))
        ($Res7b.Deletions -join ',') | Should -Not -Match ([regex]::Escape($Pfx7b1))
      } finally { $Task7b.ArtifactOwner.Dispose() }

      # 8. Identifier rename + RemoveLastVersion (including same-version rename Old.Pkg/2.0.0 -> New.Pkg/2.0.0!): queries destination versions of ReferenceId (Old.Pkg), not Identifier (New.Pkg), even in recovery mode!
      $Dir8 = Join-Path $TestDrive ("stale-rem-8-" + [guid]::NewGuid().ToString('N'))
      $null = New-Item -Path $Dir8 -ItemType Directory -Force
      Set-Content -LiteralPath (Join-Path $Dir8 'Script.ps1') 'param($Context)'
      $Pub8 = New-FakePubService -Id 'pub-stale-8' -VersionsMap ([ordered]@{
          '1.0.0' = @{ Version = '1.0.0'; Url = 'https://example.test/old-1.exe' }
        })
      $Pub8.State['DestVersionsByPackage'] = [ordered]@{
        'Contoso.OldPkg' = [ordered]@{
          '2.0.0' = @{ Version = '2.0.0'; Url = 'https://example.test/old-2.exe' }
        }
        'Contoso.NewPkg' = [ordered]@{}
      }
      $Task8 = New-DumplingsPackageTaskContext -Properties @{
        Name = 'Contoso.OldPkg'; Path = $Dir8; Services = @{ publish = @($Pub8) }
        Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.OldPkg'; WinGetNewPackageIdentifier = 'Contoso.NewPkg'; RemoveLastVersion = $true; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
      }
      try {
        $Task8.SnapshotId = 8L
        $Task8.CurrentState = [ordered]@{ Version = '2.0.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/new-2.exe'; InstallerSha256 = ('3' * 64) }); Locale = @() }
        $Res8 = Invoke-WinGetManifestPublication -Publication $Pub8 -Task $Task8 -SkipInstallerAnalysis -IsRecovery -Dry
        $Res8.PackageIdentifier | Should -BeExactly 'Contoso.NewPkg'
        $Res8.ActionShape | Should -BeExactly 'AddAndRemove'
        $PfxOld2 = Get-WinGetGitHubPackagePath -PackageIdentifier 'Contoso.OldPkg' -PackageVersion '2.0.0' -RootPath 'manifests'
        ($Res8.Deletions -join ',') | Should -Match ([regex]::Escape($PfxOld2))
      } finally { $Task8.ArtifactOwner.Dispose() }
    } finally {
      $Global:DumplingsPreference = $SavedPref
      $Global:DumplingsSessionStorage = $SavedSession
    }
  }

  It 'deletes stale destination locales when destination refresh supplies exact target Update baseline' {
    $SavedPref = $Global:DumplingsPreference
    $SavedSession = $Global:DumplingsSessionStorage
    try {
      $Global:DumplingsPreference = @{ EnableWrite = $true; EnableSubmit = $true; Dry = $false }
      $Global:DumplingsSessionStorage = @{ ClaimNamespaces = [Collections.Concurrent.ConcurrentDictionary[string, Collections.Concurrent.ConcurrentDictionary[string, string]]]::new([StringComparer]::Ordinal) }

      Mock -ModuleName WinGet.Publication New-WinGetPublicationManifest {
        $Manifest.PackageVersion = [string]$Task.CurrentState.Version
        $Manifest.Localizations = @()
        return $Manifest
      }

      foreach ($ReaderVers in @(
          ([ordered]@{ '1.0.0' = @{ Version = '1.0.0'; Url = 'https://example.test/app-1.exe'; Publisher = 'Old Fork' } }),
          ([ordered]@{ '2.0.0' = @{ Version = '2.0.0'; Url = 'https://example.test/app-2.exe'; Publisher = 'Old Fork' } })
        )) {
        $DirLoc = Join-Path $TestDrive ("stale-loc-" + [guid]::NewGuid().ToString('N'))
        $null = New-Item -Path $DirLoc -ItemType Directory -Force
        Set-Content -LiteralPath (Join-Path $DirLoc 'Script.ps1') 'param($Context)'
        $PubLoc = New-FakePubService -Id 'pub-stale-loc' -VersionsMap $ReaderVers
        $PubLoc.State['DestVersionsMap'] = [ordered]@{
          '2.0.0' = @{ Version = '2.0.0'; Url = 'https://example.test/app-2.exe'; Publisher = 'Upstream Authoritative'; ExtraLocales = [ordered]@{ 'fr-FR' = 'Stale FR' } }
        }
        $TaskLoc = New-DumplingsPackageTaskContext -Properties @{
          Name = 'Contoso.StaleLocale'; Path = $DirLoc; Services = @{ publish = @($PubLoc) }
          Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.StaleLocale'; RemoveLastVersion = $true; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
        }
        try {
          $TaskLoc.SnapshotId = 9L
          $TaskLoc.CurrentState = [ordered]@{ Version = '2.0.0'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/app-2.exe'; InstallerSha256 = ('A' * 64) }); Locale = @() }
          $ResLoc = Invoke-WinGetManifestPublication -Publication $PubLoc -Task $TaskLoc -SkipInstallerAnalysis -Dry
          $ResLoc.ActionShape | Should -BeExactly 'Update'
          $ResLoc.Content.Locale['en-US'] | Should -Match 'Upstream Authoritative'
          $ResLoc.Content.Locale.Contains('fr-FR') | Should -BeFalse
          $PfxLoc = Get-WinGetGitHubPackagePath -PackageIdentifier 'Contoso.StaleLocale' -PackageVersion '2.0.0' -RootPath 'manifests'
          $ResLoc.Deletions | Should -Be @("$PfxLoc/Contoso.StaleLocale.locale.fr-FR.yaml")
        } finally { $TaskLoc.ArtifactOwner.Dispose() }
      }
    } finally {
      $Global:DumplingsPreference = $SavedPref
      $Global:DumplingsSessionStorage = $SavedSession
    }
  }
}
