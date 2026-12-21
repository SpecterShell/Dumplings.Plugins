#Requires -Version 7.6
# SPDX-License-Identifier: Apache-2.0

Describe 'WinGet repository services' {
  BeforeAll {
    $Store = (Resolve-Path (Join-Path $PSScriptRoot '../../..')).ProviderPath
    $Core = & (Join-Path $Store 'Utilities/Resolve-CoreCheckout.ps1')
    Import-Module powershell-yaml -RequiredVersion 0.4.12 -Global
    Import-Module (Join-Path $Core 'Libraries/PluginStore.psm1') -Global
    Import-Module (Join-Path $Core 'Libraries/Synchronization.psm1') -Global
    $Preset = Join-Path $TestDrive 'Preset.yaml'
    $StorePath = [IO.Path]::GetRelativePath($TestDrive, $Store)
    @"
- id: builtin
  name: core:plugin-store
  config:
    path: '$($StorePath.Replace("'", "''"))'
- id: credential
  name: Credentials.Token
  config:
    Backend: Environment
    EnvironmentVariable: DUMPLINGS_TEST_BACKEND_TOKEN
- id: remote
  name: WinGet.Repository.GitHub
  config:
    Owner: catalog-owner
    Repository: catalog
    Ref: main
    ManifestPath: fonts
  bind:
    credential.token: credential
- id: local
  name: WinGet.Repository.Local
  config:
    Path: local
    ManifestPath: ''
- id: missing
  name: WinGet.Repository.Local
  config:
    Path: missing
    ManifestPath: fonts
- id: chain
  name: WinGet.Repository.ReadChain
  bind:
    sources: [missing, local, remote]
"@ | Set-Content -LiteralPath $Preset
    $Script:BackendPlan = Get-DumplingsPluginLoadPlan -Path $Preset
    # Import modules so that Pester can replace the transport before activation.
    foreach ($Plugin in $Script:BackendPlan.Entries) {
      foreach ($Module in $Plugin.Modules) { Import-Module $Module -Global -ErrorAction Stop }
      if ($Plugin.Initialize) { $null = . $Plugin.Initialize }
    }
    function New-BackendManifest([string]$Version, [string]$PackageName = 'Offline') {
      @"
PackageIdentifier: ABC.ABC
PackageVersion: '$Version'
PackageLocale: en-US
PackageName: $PackageName
Publisher: Example
License: Freeware
ShortDescription: Offline fixture
InstallerType: exe
Installers:
- Architecture: x64
  InstallerUrl: https://example.com/install.exe
  InstallerSha256: $('0' * 64)
ManifestType: singleton
ManifestVersion: 1.12.0
"@
    }
    function New-BackendTreeEntry([string]$Path, [string]$Type, [string]$Sha) {
      @{ path = $Path; type = $Type; sha = $Sha; mode = $Type -eq 'tree' ? '040000' : '100644' }
    }
    function New-BackendHttpException([int]$Status, [string]$Text) {
      [Net.Http.HttpRequestException]::new($Text, $null, [Net.HttpStatusCode]$Status)
    }
  }

  BeforeEach {
    $env:DUMPLINGS_TEST_BACKEND_TOKEN = 'offline-bound-token'
    $Script:SharedBackendStorage = Get-Variable DumplingsStorage -Scope Global -ErrorAction Ignore
    $Global:DumplingsStorage = [hashtable]::Synchronized(@{})
    $Script:Server = @{
      RemoteDocuments = New-BackendManifest '2.0'; LocalDocuments = New-BackendManifest '2.0' 'Local draft'
      Truncated = $false; MissingPackage = $false; LongerOnly = $false; MissingManifestRoot = $false
      BadRef = $false; BadPackageTree = $false; PatchStatus = 0; PatchError = ''; PatchGitHubError = $null; PatchException = $null; Posts = 0
      MergeUpstreamResponse = $null; MergeUpstreamException = $null
      BranchExists = $false; UnexpectedChange = $false; CompareFiles = $null; RefMoved = $false
      RefPostStatus = 0; RefPostError = ''; RefReadError = $false
      WriterMetadata = @{
        id = 7; full_name = 'catalog-owner/catalog'; fork = $true; default_branch = 'master'
        parent = @{ id = 19; full_name = 'upstream-owner/catalog' }
        source = @{ id = 20; full_name = 'network-root/catalog' }
      }
      PullState = 'open'; PullVisible = $false; PullMismatch = $false; PullHeadSameRepo = $false
      PostStatus = 422; PostError = 'A pull request already exists'; VisibleAfterPost = $true
    }
    $Script:Token = 'offline-bound-token'
    $LocalVersion = Join-Path $TestDrive 'local/a/ABC/ABC/2.0'
    $null = New-Item -ItemType Directory -Path $LocalVersion -Force
    $Script:LocalManifest = Join-Path $LocalVersion 'ABC.ABC.yaml'
    Set-Content -LiteralPath $Script:LocalManifest -Value $Script:Server.LocalDocuments -NoNewline
    # No test should reach the real proxy, even if class invocation changes
    # which session state PowerShell resolves a mock from.
    Mock -ModuleName Network.GitHub Initialize-GitHubApiRequest { throw 'Real GitHub transport is disabled in repository tests.' }
    Mock -ModuleName WinGetGitHubRepo Start-Sleep {}
    $Reply = {
      if ($Token -isnot [securestring] -or $Token.Length -ne $Script:Token.Length) { throw 'Unexpected credential.' }
      $S = $Script:Server
      $Root = 'a' * 40; $Letter = 'b' * 40; $Publisher = 'c' * 40; $Package = 'd' * 40
      $Version = 'e' * 40; $Blob = 'f' * 40; $Head = '1' * 40; $FontRoot = '2' * 40
      $NewHead = '3' * 40; $NewRoot = '4' * 40; $NewFonts = '5' * 40
      $Prefix = 'https://api.github.com/repos/catalog-owner/catalog'
      if ($Uri -ceq $Prefix) { return $S.WriterMetadata }
      if ($Uri -ceq "$Prefix/commits/main" -and $S.RefMoved) { return @{ sha = $NewHead; commit = @{ tree = @{ sha = $NewRoot } } } }
      if ($Uri -cin "$Prefix/commits/main", "$Prefix/commits/$Head") {
        if ($S.BadRef) { throw (New-BackendHttpException 404 'Not Found') }
        return @{ sha = $Head; commit = @{ tree = @{ sha = $Root } } }
      }
      if ($Uri -like "$Prefix/git/ref/heads/*") {
        if ($S.RefReadError) { throw (New-BackendHttpException 422 'Object does not exist') }
        return @{ ref = "refs/heads/$(([uri]$Uri).AbsolutePath.Split('/')[-1])"; object = @{ sha = $Head; type = 'commit' } }
      }
      if ($Method -eq 'Post' -and $Uri -ceq "$Prefix/merge-upstream") {
        if ($null -ne $S.MergeUpstreamException) { throw $S.MergeUpstreamException }
        if ($null -ne $S.MergeUpstreamResponse) { return $S.MergeUpstreamResponse }
        return @{ base_branch = 'upstream-owner:main'; merge_type = 'fast-forward' }
      }
      if ($Method -eq 'Patch' -and $Uri -like "$Prefix/git/refs/heads/*") {
        if ($null -ne $S.PatchException) { throw $S.PatchException }
        if ($S.PatchStatus -or $null -ne $S.PatchGitHubError) {
          $Ex = if ($S.PatchStatus) { New-BackendHttpException $S.PatchStatus $S.PatchError } else { [InvalidOperationException]::new([string]$S.PatchError) }
          if ($null -ne $S.PatchGitHubError) { $Ex.Data['GitHubError'] = $S.PatchGitHubError }
          throw $Ex
        }
        return @{ object = @{ sha = $Body.sha } }
      }
      if ($Uri -ceq "$Prefix/git/refs" -and $Method -eq 'Post') {
        if ($S.BranchExists) { throw (New-BackendHttpException 422 'Reference already exists') }
        if ($S.RefPostStatus -eq -1) { throw [TimeoutException]::new('POST did not complete') }
        if ($S.RefPostStatus) {
          $ErrorResponse = New-BackendHttpException $S.RefPostStatus 'HTTP response failure'
          throw [InvalidOperationException]::new("GitHub API request POST $Uri failed: HTTP $($S.RefPostStatus) | $($S.RefPostError) | documentation: https://docs.github.com/rest/git/refs", $ErrorResponse)
        }
        return @{ ref = $Body.ref }
      }
      if ($Uri -like "$Prefix/compare/*") {
        $Files = if ($null -ne $S.CompareFiles) { @($S.CompareFiles) } else {
          $File = $S.UnexpectedChange ? 'unapproved.yaml' : 'fonts/a/ABC/ABC/2.0/ABC.ABC.yaml'
          @(@{ filename = $File; status = 'added' })
        }
        return @{ status = 'ahead'; ahead_by = 1; behind_by = 0; files = @($Files) }
      }
      if ($Uri -ceq 'https://api.github.com/graphql') { return @{ data = @{ createCommitOnBranch = @{ commit = @{ oid = ('3' * 40) } } } } }
      if ($Uri -ceq "$Prefix/git/blobs/$Blob") {
        return @{ encoding = 'base64'; content = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($S.RemoteDocuments)) }
      }
      if ($Uri -like "$Prefix/pulls?state=all*") {
        if ($S.PullVisible) { return @{ number = 42 } }
        return
      }
      if ($Uri -ceq "$Prefix/pulls/42") {
        $Writer = $S.PullHeadSameRepo ? 'catalog-owner/catalog' : 'fork-owner/catalog'
        return @{
          number = 42; html_url = 'https://github.com/catalog-owner/catalog/pull/42'; state = $S.PullState
          merged = ($S.PullState -ceq 'closed')
          head   = @{ repo = @{ full_name = $Writer }; ref = 'topic'; sha = ($S.PullMismatch ? ('9' * 40) : $Head) }
          base   = @{ repo = @{ id = 7; full_name = 'catalog-owner/catalog' }; ref = 'main' }
        }
      }
      if ($Uri -ceq "$Prefix/pulls" -and $Method -eq 'Post') {
        $S.Posts++
        $S.PullVisible = $S.VisibleAfterPost
        throw (New-BackendHttpException $S.PostStatus $S.PostError)
      }
      if ($Uri -ceq "$Prefix/git/trees/$Package`?recursive=1") {
        $Entries = $S.LongerOnly ? @((New-BackendTreeEntry 'ABC/3.0/ABC.ABC.ABC.yaml' blob $Blob)) :
        @((New-BackendTreeEntry '2.0/ABC.ABC.yaml' blob $Blob), (New-BackendTreeEntry 'ABC/3.0/ABC.ABC.ABC.yaml' blob $Blob))
        return @{ truncated = $S.Truncated; tree = $Entries }
      }
      $Entries = @(switch -CaseSensitive ($Uri) {
          "$Prefix/git/trees/$Root" { if (!$S.MissingManifestRoot) { New-BackendTreeEntry 'fonts' tree $FontRoot } }
          "$Prefix/git/trees/$NewRoot" { New-BackendTreeEntry 'fonts' tree $NewFonts }
          "$Prefix/git/trees/$NewFonts" {}
          "$Prefix/git/trees/$FontRoot" { New-BackendTreeEntry 'a' tree $Letter }
          "$Prefix/git/trees/$Letter" { New-BackendTreeEntry 'ABC' tree $Publisher }
          "$Prefix/git/trees/$Publisher" { if (!$S.MissingPackage) { New-BackendTreeEntry 'ABC' tree $Package } }
          "$Prefix/git/trees/$Package" {
            if ($S.BadPackageTree) { throw (New-BackendHttpException 403 'Forbidden') }
            if (!$S.LongerOnly) { New-BackendTreeEntry '2.0' tree $Version }
          }
          "$Prefix/git/trees/$Version" { New-BackendTreeEntry 'ABC.ABC.yaml' blob $Blob }
          default { throw "Unexpected offline request: $Method $Uri" }
        })
      @{ truncated = $false; tree = $Entries }
    }
    Mock Invoke-GitHubApi $Reply
    Mock -ModuleName WinGetGitHubRepo Invoke-GitHubApi $Reply
    $Script:BackendRun = . (Join-Path $Core 'Libraries/Import-DumplingsPluginLoadPlan.ps1') -Plan $Script:BackendPlan -PassThru
    $Script:Reader = $Script:BackendRun.Runtime.Registry.Resolve('winget.repository.read', 'remote')
    $Script:Writer = $Script:BackendRun.Runtime.Registry.Resolve('winget.repository.write', 'remote')
    $Script:Pulls = $Script:BackendRun.Runtime.Registry.Resolve('winget.repository.pull-request', 'remote')
    $Script:Chain = $Script:BackendRun.Runtime.Registry.Resolve('winget.repository.read', 'chain')
    $Script:PullPlan = @{
      Title = 'Test'; Body = 'Offline'; HeadOwner = 'fork-owner'; HeadRepository = 'catalog'
      HeadBranch = 'topic'; HeadSha = ('1' * 40); BaseRef = 'main'
    }
    $Script:Upstream = @{ Kind = 'GitHub'; Owner = 'upstream-owner'; Repository = 'catalog'; RepositoryId = 19; Ref = 'main'; ManifestPath = 'fonts' }
  }

  AfterEach {
    if ($Script:BackendRun.Runtime) { $Script:BackendRun.Runtime.Dispose() }
    $Script:BackendRun = $null
    Remove-Item Env:/DUMPLINGS_TEST_BACKEND_TOKEN -ErrorAction Ignore
    if ($Script:SharedBackendStorage) { $Global:DumplingsStorage = $Script:SharedBackendStorage.Value }
    else { Remove-Variable DumplingsStorage -Scope Global -ErrorAction Ignore }
    Should -Invoke -ModuleName Network.GitHub Initialize-GitHubApiRequest -Times 0 -Exactly
  }

  It 'activates the named providers without API requests and injects narrow facades' {
    $Script:Reader.PSObject.Methods.Name | Should -Not -Contain 'Commit'
    $Script:Writer.PSObject.Methods.Name | Should -Not -Contain 'OpenPullRequest'
    $Script:Pulls.PSObject.Methods.Name | Should -Not -Contain 'Commit'
    Should -Invoke Invoke-GitHubApi -Times 0 -Exactly
    $Script:Writer.GetIdentity().RepositoryId | Should -Be 7
    $Script:Reader.GetIdentity().ManifestPath | Should -Be 'fonts'
    Should -Invoke Invoke-GitHubApi -Times 1 -Exactly
  }

  It 'defines every new repository service class without runspace affinity' {
    $LocalReader = $Script:BackendRun.Runtime.Registry.Resolve('winget.repository.read', 'local')
    $ClientType = & (Get-Module WinGet.Repository.GitHub) { [WinGetGitHubRepositoryClient] }
    $Types = @($ClientType, $Script:Reader.GetType(), $Script:Writer.GetType(), $Script:Pulls.GetType(), $LocalReader.GetType(), $Script:Chain.GetType())
    foreach ($Type in $Types) {
      $Type.GetCustomAttributesData().AttributeType.Name | Should -Contain 'NoRunspaceAffinityAttribute' -Because $Type.Name
    }
  }

  It 'uses a coordinator-created local reader from two bounded thread workers' {
    $CoordinatorReader = $Script:BackendRun.Runtime.Registry.Resolve('winget.repository.read', 'local')
    $Plan = $Script:BackendPlan
    $WorkerPlan = @{
      Entries   = $Plan.Entries.Where({ $_.Id -notin 'WinGet.Repository.GitHub', 'WinGet.Repository.ReadChain', 'Credentials.Token' })
      Instances = [ordered]@{ local = $Plan.Instances['local'] }
    }
    $Coordinator = [runspace]::DefaultRunspace.InstanceId
    $ExpectedHash = (Get-FileHash -LiteralPath $Script:LocalManifest).Hash
    $Jobs = @(foreach ($Worker in 1..2) {
        Start-ThreadJob -ScriptBlock {
          $ErrorActionPreference = 'Stop'
          $Run = . (Join-Path $using:Core 'Libraries/Import-DumplingsPluginLoadPlan.ps1') -Plan $using:WorkerPlan -PassThru
          try {
            & (Get-Module Network.GitHub) {
              function script:Initialize-GitHubApiRequest { throw 'Real GitHub transport is disabled in repository tests.' }
            }
            $SharedReader = $using:CoordinatorReader
            $WorkerReader = $Run.Runtime.Registry.Resolve('winget.repository.read', 'local')
            foreach ($Reader in $SharedReader, $WorkerReader) {
              $Listing = $Reader.GetVersions('ABC.ABC')
              $Result = $Reader.ReadManifests('ABC.ABC', '2.0', $Listing.Snapshot)
              @{
                Runspace = [runspace]::DefaultRunspace.InstanceId
                Status   = $Result.Status
                Hash     = $Result.Provenance.FileHashes['ABC.ABC.yaml']
              }
            }
          } finally { $Run.Runtime.Dispose() }
        }
      })
    try {
      $null = $Jobs | Wait-Job -Timeout 30
      $Jobs.State | Should -Be @('Completed', 'Completed')
      $Results = @($Jobs | Receive-Job -ErrorAction Stop)
      $Results.Count | Should -Be 4
      @($Results.Runspace | Sort-Object -Unique).Count | Should -Be 2
      $Results.Runspace | Should -Not -Contain $Coordinator
      foreach ($Result in $Results) {
        $Result.Status | Should -Be 'Found'
        $Result.Hash | Should -Be $ExpectedHash
      }
    } finally { $Jobs | Remove-Job -Force }
  }

  It 'uses exact package paths and immutable provenance' {
    $Versions = $Script:Reader.GetVersions('ABC.ABC')
    $Versions.Status | Should -Be 'Found'
    $Versions.Versions | Should -Be @('2.0')
    $Read = $Script:Reader.ReadManifests('ABC.ABC', '2.0')
    $Read.Documents.Version | Should -Be $Script:Server.RemoteDocuments
    $Read.Provenance.Revision | Should -Be ('1' * 40)
    $Script:Reader.ReadManifests('ABC.ABC', '4.0').Status | Should -Be 'VersionNotFound'
  }

  It 'reads the listed GitHub revision after the configured branch moves' {
    $Listing = $Script:Reader.GetVersions('ABC.ABC')
    $Script:Server.RefMoved = $true
    $Read = $Script:Reader.ReadManifests('ABC.ABC', '2.0', $Listing.Snapshot)
    $Read.Status | Should -Be 'Found'
    $Read.Provenance.Revision | Should -Be $Listing.Provenance.Revision
    $Read.Documents.Version | Should -Be $Script:Server.RemoteDocuments
    Should -Invoke Invoke-GitHubApi -Times 1 -Exactly -ParameterFilter { $Uri.AbsolutePath -like '*/commits/main' }
    $Script:Reader.ReadManifests('ABC.ABC', '2.0').Status | Should -Be 'PackageNotFound'
  }

  It 'rejects missing snapshots, another package, or snapshots from another reader' {
    $Listing = $Script:Reader.GetVersions('ABC.ABC')
    $ChainListing = $Script:Chain.GetVersions('ABC.ABC')
    { $Script:Reader.ReadManifests('ABC.ABC', '2.0', $null) } | Should -Throw '*version listing snapshot*'
    { $Script:Reader.ReadManifests('ABC.Other', '2.0', $Listing.Snapshot) } | Should -Throw '*same package*'
    { $Script:Reader.ReadManifests('ABC.ABC', '2.0', $ChainListing.Snapshot) } | Should -Throw '*this repository reader*'
    { $Script:Chain.ReadManifests('ABC.ABC', '2.0', $Listing.Snapshot) } | Should -Throw '*this repository read chain*'
  }

  It 'reports absence when only a longer identifier or no package is present' {
    $Script:Server.LongerOnly = $true
    $Script:Reader.GetVersions('ABC.ABC').Status | Should -Be 'PackageNotFound'
    $Script:Server.MissingPackage = $true
    $Script:Reader.ReadManifests('ABC.ABC', '2.0').Status | Should -Be 'PackageNotFound'
  }

  It 'walks nonrecursive version trees after a truncated listing' {
    $Script:Server.Truncated = $true
    $Script:Reader.GetVersions('ABC.ABC').Versions | Should -Be @('2.0')
  }

  It 'does not convert missing refs, missing manifest roots, or denied tree reads into absence' {
    $Script:Server.BadRef = $true
    { $Script:Reader.GetVersions('ABC.ABC') } | Should -Throw '*Not Found*'
    $Script:Server.BadRef = $false
    $Script:Server.MissingManifestRoot = $true
    { $Script:Reader.GetVersions('ABC.ABC') } | Should -Throw '*manifest root*'
    $Script:Server.MissingManifestRoot = $false
    $Script:Server.BadPackageTree = $true
    { $Script:Reader.ReadManifests('ABC.ABC', '2.0') } | Should -Throw '*Forbidden*'
  }

  It 'keeps the exact local draft intact and unions versions across all sources' {
    $Older = Join-Path $TestDrive 'local/a/ABC/ABC/1.0'
    $null = New-Item -ItemType Directory -Path $Older -Force
    New-BackendManifest '1.0' | Set-Content -LiteralPath (Join-Path $Older 'ABC.ABC.yaml') -NoNewline
    $Read = $Script:Chain.ReadManifests('ABC.ABC', '2.0')
    $Read.Documents.Version | Should -Be $Script:Server.LocalDocuments
    $Read.Provenance.Identity.Kind | Should -Be 'Local'
    $Read.Provenance.FileHashes['ABC.ABC.yaml'] | Should -Be (Get-FileHash -LiteralPath $Script:LocalManifest).Hash
    Should -Invoke Invoke-GitHubApi -Times 0 -Exactly
    $Script:Chain.GetVersions('ABC.ABC').Versions | Should -Be @('1.0', '2.0')
  }

  It 'uses the chain listing source and revision when a local draft appears after listing' {
    $Path = Join-Path $TestDrive 'local/a/ABC/ABC'
    $Parked = Join-Path $TestDrive 'parked-for-listing'
    Move-Item -LiteralPath $Path -Destination $Parked
    try { $Listing = $Script:Chain.GetVersions('ABC.ABC') }
    finally { Move-Item -LiteralPath $Parked -Destination $Path }
    $Script:Server.RefMoved = $true
    $Read = $Script:Chain.ReadManifests('ABC.ABC', '2.0', $Listing.Snapshot)
    $Read.Provenance.Identity.Kind | Should -Be 'GitHub'
    $Read.Provenance.Revision | Should -Be ('1' * 40)
    $Script:Chain.ReadManifests('ABC.ABC', '2.0').Provenance.Identity.Kind | Should -Be 'Local'
    $Script:Chain.ReadManifests('ABC.ABC', '9.0', $Listing.Snapshot).Status | Should -Be 'VersionNotFound'
  }

  It 'stops at the first found source in FirstFound ListingMode without querying GitHub and preserves snapshot provenance' {
    $IsolatedLocal = Join-Path $TestDrive 'local-firstfound'
    $VerDir = (New-Item -ItemType Directory -Path (Join-Path $IsolatedLocal 'a/ABC/ABC/2.0') -Force).FullName
    New-BackendManifest '2.0' | Set-Content -LiteralPath (Join-Path $VerDir 'ABC.ABC.yaml') -NoNewline
    $LocalDef = New-WinGetLocalRepositoryDefinition
    $LocalDef.Id = 'local-ff'
    $LocalDef.Config = @{ Path = $IsolatedLocal; ManifestPath = '' }
    $GitHubDef = New-WinGetGitHubRepositoryDefinition
    $GitHubDef.Id = 'remote-ff'
    $GitHubDef.Config = @{ Owner = 'microsoft'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'fonts' }
    $GitHubDef.Bind = @{ 'credential.token' = 'tok-ff' }
    $CredDef = New-DumplingsTokenCredentialDefinition -Id 'tok-ff'
    $CredDef.Config = @{ Backend = 'Environment'; EnvironmentVariable = 'DUMPLINGS_MISSING_FF_TOKEN_TEST'; AllowMissing = $true }
    $ChainDef = New-WinGetRepositoryReadChainDefinition
    $ChainDef.Id = 'chain-ff'
    $ChainDef.Config = @{ ListingMode = 'FirstFound'; FallbackOn = @('MissingLocalRoot', 'PackageNotFound', 'VersionNotFound') }
    $ChainDef.Bind = @{ sources = @('local-ff', 'remote-ff') }

    $PrevEnv = [Environment]::GetEnvironmentVariable('DUMPLINGS_MISSING_FF_TOKEN_TEST', 'Process')
    [Environment]::SetEnvironmentVariable('DUMPLINGS_MISSING_FF_TOKEN_TEST', $null, 'Process')
    $Rt = Start-DumplingsPluginRuntime -Plugin @($CredDef, $LocalDef, $GitHubDef, $ChainDef) -Confirm:$false
    try {
      $FirstFound = $Rt.Registry.Resolve('winget.repository.read', 'chain-ff')
      # Local hit succeeds even with NO token because remote GitHub is never queried!
      $ListLocal = $FirstFound.GetVersions('ABC.ABC')
      $ListLocal.Status | Should -BeExactly 'Found'
      $ListLocal.Versions | Should -Be @('2.0')
      Should -Invoke Invoke-GitHubApi -Times 0 -Exactly
      $ReadLocal = $FirstFound.ReadManifests('ABC.ABC', '2.0', $ListLocal.Snapshot)
      $ReadLocal.Provenance.Identity.Kind | Should -BeExactly 'Local'
      Should -Invoke Invoke-GitHubApi -Times 0 -Exactly

      # Missing local package attempts remote fallback, which fails closed due to null token!
      { $FirstFound.GetVersions('Missing.Pkg') } | Should -Throw '*does not supply a token*'
    } finally {
      $Rt.Dispose()
      [Environment]::SetEnvironmentVariable('DUMPLINGS_MISSING_FF_TOKEN_TEST', $PrevEnv, 'Process')
    }
  }

  It 'enforces Credentials.Token AllowMissing strictly on Environment only and still rejects whitespace or control characters' {
    $VarName = 'DUMPLINGS_ALLOWMISSING_UNIT_TEST'
    $Prev = [Environment]::GetEnvironmentVariable($VarName, 'Process')
    try {
      # Absent -> null token
      [Environment]::SetEnvironmentVariable($VarName, $null, 'Process')
      $Def1 = New-DumplingsTokenCredentialDefinition -Id 'tok-absent'
      $Def1.Config = @{ Backend = 'Environment'; EnvironmentVariable = $VarName; AllowMissing = $true }
      $Rt1 = Start-DumplingsPluginRuntime -Plugin @($Def1) -Confirm:$false
      try { $Rt1.Registry.Resolve('credential.token', 'tok-absent').GetToken() | Should -BeNullOrEmpty } finally { $Rt1.Dispose() }

      # Empty string -> null token
      [Environment]::SetEnvironmentVariable($VarName, '', 'Process')
      $Rt2 = Start-DumplingsPluginRuntime -Plugin @($Def1) -Confirm:$false
      try { $Rt2.Registry.Resolve('credential.token', 'tok-absent').GetToken() | Should -BeNullOrEmpty } finally { $Rt2.Dispose() }

      # Whitespace -> STILL fails closed
      [Environment]::SetEnvironmentVariable($VarName, '   ', 'Process')
      { Start-DumplingsPluginRuntime -Plugin @($Def1) -Confirm:$false } | Should -Throw '*nonempty token string*'

      # Control character -> STILL fails closed
      [Environment]::SetEnvironmentVariable($VarName, "tok`nline", 'Process')
      { Start-DumplingsPluginRuntime -Plugin @($Def1) -Confirm:$false } | Should -Throw '*nonempty token string*'

      # Anonymous rejects AllowMissing
      $DefAnon = New-DumplingsTokenCredentialDefinition -Id 'tok-anon-bad'
      $DefAnon.Config = @{ Backend = 'Anonymous'; AllowMissing = $true }
      { Start-DumplingsPluginRuntime -Plugin @($DefAnon) -Confirm:$false } | Should -Throw '*does not accept other fields*'
    } finally {
      [Environment]::SetEnvironmentVariable($VarName, $Prev, 'Process')
    }
  }

  It 'does not fail over when the locally listed version disappears before the pinned read' {
    $Listing = $Script:Chain.GetVersions('ABC.ABC')
    $Path = Join-Path $TestDrive 'local/a/ABC/ABC'
    $Parked = Join-Path $TestDrive 'parked-after-listing'
    Move-Item -LiteralPath $Path -Destination $Parked
    try {
      { $Script:Chain.ReadManifests('ABC.ABC', '2.0', $Listing.Snapshot) } | Should -Throw '*disappeared after listing*'
    } finally { Move-Item -LiteralPath $Parked -Destination $Path }
    Should -Invoke Invoke-GitHubApi -Times 0 -Exactly -ParameterFilter { $Uri.AbsolutePath -like '*/git/blobs/*' }
  }

  It 'uses remote fallback if no local package exists, but throws for an incomplete draft' {
    $PackagePath = Join-Path $TestDrive 'local/a/ABC/ABC'
    $Parked = Join-Path $TestDrive 'parked-draft'
    Move-Item -LiteralPath $PackagePath -Destination $Parked
    $Result = $Script:Chain.ReadManifests('ABC.ABC', '2.0')
    $Result.Provenance.Identity.Kind | Should -Be 'GitHub'
    Move-Item -LiteralPath $Parked -Destination $PackagePath
    "PackageIdentifier: ABC.ABC`nPackageVersion: 2.0`nManifestType: version`nManifestVersion: 1.12.0" |
      Set-Content -LiteralPath $Script:LocalManifest
    { $Script:Chain.ReadManifests('ABC.ABC', '2.0') } | Should -Throw '*must contain exactly one*'
  }

  It 'rejects configured or planned paths outside the manifest root' {
    $Config = @{ Path = $TestDrive; ManifestPath = '../escape' }
    $Definition = New-WinGetLocalRepositoryDefinition
    $Definition.Config = $Config
    { Start-DumplingsPluginRuntime -Plugin $Definition -Confirm:$false } | Should -Throw '*traversal*'
    $Changes = @{ Message = 'Test'; Additions = @{ 'elsewhere/a.yaml' = 'a' } }
    { $Script:Writer.Commit('main', ('1' * 40), $Changes) } | Should -Throw '*inside the configured manifest root*'
  }

  It 'uses an expected head and skips already applied paths without committing' {
    $Path = 'fonts/a/ABC/ABC/2.0/ABC.ABC.yaml'
    $Changes = @{ Message = 'Test'; Additions = @{ $Path = $Script:Server.RemoteDocuments }; Deletions = @('fonts/a/ABC/ABC/2.0/missing.yaml') }
    $Script:Writer.Commit('main', ('1' * 40), $Changes) | Should -Be ('1' * 40)
    { $Script:Writer.Commit('main', ('2' * 40), $Changes) } | Should -Throw '*expected commit*'
    Should -Invoke Invoke-GitHubApi -Times 0 -Exactly -ParameterFilter { $Method -eq 'Post' }
    $Changes.Additions[$Path] = 'Updated'
    $Script:Writer.Commit('main', ('1' * 40), $Changes) | Should -Be ('3' * 40)
    Should -Invoke Invoke-GitHubApi -Times 1 -Exactly -ParameterFilter {
      $Uri -eq 'https://api.github.com/graphql' -and $MaximumRetryCount -eq 0 -and
      $Body.variables.input.expectedHeadOid -eq ('1' * 40) -and !$Body.variables.input.fileChanges.deletions
    }
  }

  It 'creates a branch from the supplied SHA without changing the default branch' {
    $Script:Writer.CreateBranch('topic', ('1' * 40))
    Should -Invoke Invoke-GitHubApi -Times 1 -Exactly -ParameterFilter {
      $Method -eq 'Post' -and $Body.ref -eq 'refs/heads/topic' -and $Body.sha -eq ('1' * 40) -and $MaximumRetryCount -eq 0
    }
  }

  It 'reuses an existing branch only at the requested start SHA' {
    $Script:Server.BranchExists = $true
    { $Script:Writer.CreateBranch('topic', ('1' * 40)) } | Should -Not -Throw
    { $Script:Writer.CreateBranch('topic', ('8' * 40)) } | Should -Throw '*different commit*'
  }

  Context 'Fork topic branch transport selection' {
    BeforeEach {
      Mock Invoke-WinGetGitHubBranchTransport { $BaseCommit }
      Mock Invoke-WinGetGitHubGitProcess -ModuleName WinGet.GitHubBranchTransport { throw 'Native Git is disabled in repository service tests.' }
    }

    AfterEach {
      Should -Invoke Invoke-WinGetGitHubGitProcess -ModuleName WinGet.GitHubBranchTransport -Exactly 0
    }

    It 'uses the native create-ref operation without probing fork metadata or launching Git on success' {
      $Script:Writer.PSObject.Methods.Name | Should -Contain 'CreateBranchFromTarget'
      $Script:Reader.PSObject.Methods.Name | Should -Not -Contain 'CreateBranchFromTarget'
      $Script:Writer.CreateBranchFromTarget('topic', ('1' * 40), $Script:Upstream, 'main') | Should -BeNullOrEmpty
      Should -Invoke Invoke-GitHubApi -Exactly 1 -ParameterFilter { $Method -eq 'Post' -and $Body.ref -eq 'refs/heads/topic' }
      Should -Invoke Invoke-GitHubApi -Exactly 0 -ParameterFilter { $Method -eq 'Get' }
      Should -Invoke Invoke-WinGetGitHubBranchTransport -Exactly 0
    }

    It 'uses the bound credential and confirmed target on a create-ref 422: <Message>' -TestCases @(
      @{ Message = 'Object does not exist'; Relation = 'parent' }
      @{ Message = 'not a valid sha1'; Relation = 'source' }
      @{ Message = 'The provided sha is not a valid sha1.'; Relation = 'parent' }
    ) {
      param ($Message, $Relation)
      $Script:Server.RefPostStatus = 422
      $Script:Server.RefPostError = $Message
      $Related = $Script:Server.WriterMetadata[$Relation]
      $Target = @{ Owner = $Related.full_name.Split('/')[0]; Repository = 'catalog'; RepositoryId = $Related.id }
      $Script:Writer.CreateBranchFromTarget('topic', ('1' * 40), $Target, 'main') | Should -BeNullOrEmpty
      Should -Invoke Invoke-GitHubApi -Exactly 1 -ParameterFilter { $Method -eq 'Post' -and $MaximumRetryCount -eq 0 }
      Should -Invoke Invoke-GitHubApi -Exactly 1 -ParameterFilter { $Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/catalog-owner/catalog' }
      Should -Invoke Invoke-WinGetGitHubBranchTransport -Exactly 1 -ParameterFilter {
        $WriterIdentity.RepositoryId -eq 7 -and $WriterIdentity.Owner -ceq 'catalog-owner' -and
        $TargetIdentity.RepositoryId -eq $Target.RepositoryId -and $TargetIdentity.Owner -ceq $Target.Owner -and
        $BaseRef -ceq 'main' -and $Branch -ceq 'topic' -and $BaseCommit -ceq ('1' * 40) -and
        $Credential.PSObject.Methods['GetToken']
      }
    }

    It 'does not fall back for an unrelated HTTP error (<Status>: <Message>)' -TestCases @(
      @{ Status = 401; Message = 'Object does not exist' }
      @{ Status = 403; Message = 'Object does not exist' }
      @{ Status = 404; Message = 'Object does not exist' }
      @{ Status = 409; Message = 'Object does not exist' }
      @{ Status = 422; Message = 'Validation Failed | errors: field=ref, message=not a valid sha1' }
      @{ Status = 422; Message = 'Reference not found' }
      @{ Status = 429; Message = 'Object does not exist' }
    ) {
      param ($Status, $Message)
      $Script:Server.RefPostStatus = $Status
      $Script:Server.RefPostError = $Message
      { $Script:Writer.CreateBranchFromTarget('topic', ('1' * 40), $Script:Upstream, 'main') } | Should -Throw "*HTTP $Status*"
      Should -Invoke Invoke-GitHubApi -Exactly 0 -ParameterFilter { $Method -eq 'Get' }
      Should -Invoke Invoke-WinGetGitHubBranchTransport -Exactly 0
    }

    It 'does not fall back when a reconciliation GET reports a missing object after <Failure>' -TestCases @(
      @{ Failure = 'a timeout'; Status = -1; Message = '' }
      @{ Failure = 'a server error'; Status = 503; Message = 'Object does not exist' }
      @{ Failure = 'an existing branch'; Status = 422; Message = 'Reference already exists' }
    ) {
      param ($Failure, $Status, $Message)
      $Script:Server.RefPostStatus = $Status
      $Script:Server.RefPostError = $Message
      $Script:Server.RefReadError = $true
      { $Script:Writer.CreateBranchFromTarget('topic', ('1' * 40), $Script:Upstream, 'main') } | Should -Throw '*Object does not exist*' -Because "the reconciliation failure after $Failure must remain visible"
      Should -Invoke Invoke-WinGetGitHubBranchTransport -Exactly 0
    }

    It 'fails closed for an unverified fork: <Reason>' -TestCases @(
      @{ Reason = 'writer is not a fork'; Changes = @{ fork = $false } }
      @{ Reason = 'target has a different repository ID'; Changes = @{ parent = @{ id = 99; full_name = 'upstream-owner/catalog' } } }
      @{ Reason = 'target has a different repository name'; Changes = @{ parent = @{ id = 19; full_name = 'elsewhere/catalog' } } }
      @{ Reason = 'writer default branch is the topic'; Changes = @{ default_branch = 'topic' } }
      @{ Reason = 'writer default branch is unknown'; Changes = @{ default_branch = $null } }
    ) {
      param ($Reason, $Changes)
      $Script:Server.RefPostStatus = 422
      $Script:Server.RefPostError = 'Object does not exist'
      foreach ($Entry in $Changes.GetEnumerator()) { $Script:Server.WriterMetadata[$Entry.Key] = $Entry.Value }
      { $Script:Writer.CreateBranchFromTarget('topic', ('1' * 40), $Script:Upstream, 'main') } | Should -Throw -Because $Reason
      Should -Invoke Invoke-WinGetGitHubBranchTransport -Exactly 0
    }

    It 'keeps ordinary CreateBranch API-only even for an inaccessible SHA' {
      $Script:Server.RefPostStatus = 422
      $Script:Server.RefPostError = 'Object does not exist'
      { $Script:Writer.CreateBranch('topic', ('1' * 40)) } | Should -Throw '*Object does not exist*'
      Should -Invoke Invoke-WinGetGitHubBranchTransport -Exactly 0
    }
  }

  It 'recovers an applied plan only if the branch has no unrelated changes' {
    $Path = 'fonts/a/ABC/ABC/2.0/ABC.ABC.yaml'
    $Changes = @{ BaseSha = ('8' * 40); Additions = @{ $Path = $Script:Server.RemoteDocuments } }
    $Script:Writer.GetPlanCommit('topic', $Changes) | Should -Be ('1' * 40)
    $Script:Server.UnexpectedChange = $true
    { $Script:Writer.GetPlanCommit('topic', $Changes) } | Should -Throw '*outside the plan*'
    $Changes.Additions[$Path] = 'Different content'
    { $Script:Writer.GetPlanCommit('topic', $Changes) } | Should -Throw '*does not contain the planned*'
    Should -Invoke Invoke-GitHubApi -Times 0 -Exactly -ParameterFilter { $Method -eq 'Post' }
  }

  It 'recovers an applied version-replacement plan when GitHub reports renamed files and rejects unplanned renames' {
    $NewPath = 'fonts/a/ABC/ABC/2.0/ABC.ABC.yaml'
    $OldPath = 'fonts/a/ABC/ABC/1.0/ABC.ABC.yaml'
    $Changes = @{
      BaseSha   = ('8' * 40)
      Additions = @{ $NewPath = $Script:Server.RemoteDocuments }
      Deletions = @($OldPath)
    }
    $Script:Server.CompareFiles = @(@{ filename = $NewPath; previous_filename = $OldPath; status = 'renamed' })
    $Script:Writer.GetPlanCommit('topic', $Changes) | Should -Be ('1' * 40)

    $Script:Server.CompareFiles = @(@{ filename = $NewPath; previous_filename = 'fonts/a/ABC/ABC/0.9/ABC.ABC.yaml'; status = 'renamed' })
    { $Script:Writer.GetPlanCommit('topic', $Changes) } | Should -Throw '*outside the plan*'

    $Script:Server.CompareFiles = @(@{ filename = 'fonts/a/ABC/ABC/3.0/ABC.ABC.yaml'; previous_filename = $OldPath; status = 'renamed' })
    { $Script:Writer.GetPlanCommit('topic', $Changes) } | Should -Throw '*outside the plan*'

    $Script:Server.CompareFiles = @(@{ filename = $NewPath; status = 'renamed' })
    { $Script:Writer.GetPlanCommit('topic', $Changes) } | Should -Throw '*outside the plan*'

    $Script:Server.CompareFiles = @(@{ filename = $NewPath; previous_filename = $NewPath; status = 'renamed' })
    { $Script:Writer.GetPlanCommit('topic', $Changes) } | Should -Throw '*outside the plan*'
  }

  It 'skips only a ref-specific synchronization failure and shares the attempt across clients' {
    $Script:Server.PatchStatus = 404
    $Script:Server.PatchError = 'Reference not found'
    $Script:Writer.FastForward('main', $Script:Upstream, ('1' * 40)) | Should -Be 'Skipped'
    $Other = . (Join-Path $Core 'Libraries/Import-DumplingsPluginLoadPlan.ps1') -Plan $Script:BackendPlan -PassThru
    try {
      $Other.Runtime.Registry.Resolve('winget.repository.write', 'remote').FastForward('main', $Script:Upstream, ('3' * 40)) | Should -Be 'Skipped'
    } finally { $Other.Runtime.Dispose() }
    Should -Invoke Invoke-GitHubApi -Times 1 -Exactly -ParameterFilter {
      $Method -eq 'Patch' -and $Body.force -eq $false -and $MaximumRetryCount -eq 0
    }
  }

  It 'skips a generic 404 fork synchronization refusal once across clients without poisoning publication' {
    $Script:Server.PatchStatus = 404
    $Script:Server.PatchError = 'Not Found'
    $Script:Writer.FastForward('main', $Script:Upstream, ('1' * 40)) | Should -Be 'Skipped'
    $Script:Writer.FastForward('main', $Script:Upstream, ('3' * 40)) | Should -Be 'Skipped'
    Should -Invoke Invoke-GitHubApi -Times 1 -Exactly -ParameterFilter { $Method -eq 'Patch' }
  }

  It 'skips a non-rate-limit 403 or recognized sync-specific 422 refusal once without throwing' {
    $Script:Server.PatchStatus = 403
    $Script:Server.PatchError = 'Resource not accessible by integration'
    $Script:Writer.FastForward('main', $Script:Upstream, ('1' * 40)) | Should -Be 'Skipped'
    $Script:Writer.FastForward('main', $Script:Upstream, ('3' * 40)) | Should -Be 'Skipped'
    Should -Invoke Invoke-GitHubApi -Times 1 -Exactly -ParameterFilter { $Method -eq 'Patch' }
  }

  It 'skips a recognized non-fast-forward 422 refusal once without throwing' {
    $Script:Server.PatchStatus = 422
    $Script:Server.PatchError = 'Update is not a fast forward'
    $Script:Writer.FastForward('main', $Script:Upstream, ('1' * 40)) | Should -Be 'Skipped'
    $Script:Writer.FastForward('main', $Script:Upstream, ('3' * 40)) | Should -Be 'Skipped'
    Should -Invoke Invoke-GitHubApi -Times 1 -Exactly -ParameterFilter { $Method -eq 'Patch' }
  }

  It 'propagates 401, 429, rate-limited 403, real cancellation (including requested-token TaskCanceledException), and ambiguous 422 (including branch named workflow) without permanently poisoning later attempts' {
    $CanceledCts = [Threading.CancellationTokenSource]::new()
    $CanceledCts.Cancel()
    $RequestedCancelEx = [Threading.Tasks.TaskCanceledException]::new('Caller canceled request', $null, $CanceledCts.Token)
    $GenericDictMeta = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    $GenericDictMeta['StatusCode'] = 403
    $GenericDictMeta['IsRateLimited'] = $true
    $GenericDictMeta['IsSecondaryRateLimit'] = $true
    $HttpMod = Get-Module Http | Select-Object -First 1
    if ($null -eq $HttpMod) {
      $HttpMod = Import-Module (Join-Path $PSScriptRoot '../../../Network.Http/Libraries/Networking/Http.psm1') -PassThru -ErrorAction Stop
    }
    & $HttpMod { Import-NetworkHttpAssembly }
    $CooldownEx = [Dumplings.Networking.NetworkRateLimitException]::new(
      'Network rate-limit cooldown (300s remaining on bucket ''github:api'') exceeds configured wait limit.',
      $null, $null, 300, $null, $null, 'github:api', $false, $true, 'CooldownExceededWaitCap'
    )
    $Cases = @(
      @{ Label = 'http-401'; Branch = 'main'; Status = 401; Message = 'Bad credentials'; Meta = $null; Ex = $null; ExpectedType = [Net.Http.HttpRequestException]; ExpectedExact = 'Bad credentials' }
      @{ Label = 'http-429'; Branch = 'main'; Status = 429; Message = 'Too Many Requests'; Meta = @{ StatusCode = 429; IsRateLimited = $true }; Ex = $null; ExpectedType = [Net.Http.HttpRequestException]; ExpectedExact = 'Too Many Requests' }
      @{ Label = 'rate-limited-403-generic-dict-meta'; Branch = 'main'; Status = 403; Message = 'Forbidden'; Meta = $GenericDictMeta; Ex = $null; ExpectedType = [Net.Http.HttpRequestException]; ExpectedExact = 'Forbidden' }
      @{ Label = 'native-network-cooldown'; Branch = 'main'; Status = 0; Message = 'Network rate-limit cooldown'; Meta = $null; Ex = $CooldownEx; ExpectedType = [Dumplings.Networking.NetworkRateLimitException]; ExpectedExact = 'Network rate-limit cooldown (300s remaining on bucket ''github:api'') exceeds configured wait limit.' }
      @{ Label = 'ambiguous-422'; Branch = 'main'; Status = 422; Message = 'Validation Failed'; Meta = @{ StatusCode = 422; Message = 'Validation Failed' }; Ex = $null; ExpectedType = [Net.Http.HttpRequestException]; ExpectedExact = 'Validation Failed' }
      @{ Label = 'ambiguous-422-workflow-branch'; Branch = 'workflow'; Status = 422; Message = 'GitHub API request PATCH https://api.github.com/repos/catalog-owner/catalog/git/refs/heads/workflow failed: HTTP 422 Unprocessable Entity | Validation Failed'; Meta = $null; Ex = $null; ExpectedType = [Net.Http.HttpRequestException]; ExpectedExact = 'GitHub API request PATCH https://api.github.com/repos/catalog-owner/catalog/git/refs/heads/workflow failed: HTTP 422 Unprocessable Entity | Validation Failed' }
      @{ Label = 'real-cancellation'; Branch = 'main'; Status = 0; Message = 'Operation canceled'; Meta = $null; Ex = [OperationCanceledException]::new('Operation canceled'); ExpectedType = [OperationCanceledException]; ExpectedExact = 'Operation canceled' }
      @{ Label = 'requested-token-task-canceled'; Branch = 'main'; Status = 0; Message = 'Caller canceled request'; Meta = $null; Ex = $RequestedCancelEx; ExpectedType = [Threading.Tasks.TaskCanceledException]; ExpectedExact = 'Caller canceled request' }
    )
    try {
      foreach ($Case in $Cases) {
        $Script:Server.PatchStatus = $Case.Status
        $Script:Server.PatchError = $Case.Message
        $Script:Server.PatchGitHubError = $Case.Meta
        $Script:Server.PatchException = $Case.Ex
        $Caught = $null
        try {
          $null = $Script:Writer.FastForward($Case.Branch, $Script:Upstream, ('1' * 40))
        } catch { $Caught = $_ }
        $Caught | Should -Not -BeNullOrEmpty -Because $Case.Label
        $Caught.Exception.Message | Should -BeExactly $Case.ExpectedExact -Because $Case.Label
        if ($null -ne $Case.ExpectedType) {
          $Caught.Exception | Should -BeOfType $Case.ExpectedType -Because $Case.Label
        }
      }
      # A subsequent healthy attempt must succeed (previous transient/auth/rate-limit/cancel errors must not poison the cache)
      $Script:Server.PatchStatus = 0
      $Script:Server.PatchError = $null
      $Script:Server.PatchGitHubError = $null
      $Script:Server.PatchException = $null
      $Script:Writer.FastForward('main', $Script:Upstream, ('1' * 40)) | Should -Be 'Updated'
    } finally {
      $CanceledCts.Dispose()
    }
  }

  It 'cools down transient 503, structured GitHubError 503, and real HttpClient.Timeout shape (canceled-token TaskCanceledException wrapping TimeoutException) without blocking pinned branch creation' {
    # 1. Raw HTTP 503 cools down and avoids second call
    $Script:Server.PatchStatus = 503
    $Script:Server.PatchError = 'Service Unavailable'
    $Script:Writer.FastForward('main', $Script:Upstream, ('1' * 40)) | Should -Be 'Skipped'
    $Script:Writer.FastForward('main', $Script:Upstream, ('3' * 40)) | Should -Be 'Skipped'
    Should -Invoke Invoke-GitHubApi -Times 1 -Exactly -ParameterFilter { $Method -eq 'Patch' }

    # 2. Structured GitHubError StatusCode=503 (without Response) cools down cleanly on a different branch
    $Script:Server.PatchStatus = 0
    $Script:Server.PatchError = 'GitHub upstream unavailable'
    $Script:Server.PatchGitHubError = @{ StatusCode = 503; Message = 'Service Unavailable' }
    $Script:Writer.FastForward('release-a', $Script:Upstream, ('1' * 40)) | Should -Be 'Skipped'

    # 3. Real .NET HttpClient.Timeout shape: outer TaskCanceledException with IsCancellationRequested=True wrapping TimeoutException!
    $TimeoutCts = [Threading.CancellationTokenSource]::new()
    $TimeoutCts.Cancel()
    try {
      $InnerTimeout = [TimeoutException]::new('The HTTP request timed out.', [Threading.Tasks.TaskCanceledException]::new('Inner cancel', $null, $TimeoutCts.Token))
      $RealHttpTimeout = [Threading.Tasks.TaskCanceledException]::new('The request was canceled due to the configured HttpClient.Timeout of 100 seconds elapsing.', $InnerTimeout, $TimeoutCts.Token)
      $Script:Server.PatchGitHubError = $null
      $Script:Server.PatchException = $RealHttpTimeout
      $Script:Writer.FastForward('release-b', $Script:Upstream, ('1' * 40)) | Should -Be 'Skipped'
    } finally {
      $TimeoutCts.Dispose()
    }
  }

  It 'uses writer-first merge-upstream only when parent default_branch matches UpstreamBranch and verifies returned base_branch before caching Synced' {
    $SyncPlan = $Script:BackendPlan
    $SyncPlan.Instances['remote'].Config['SyncUpstream'] = $true
    $SyncRun = . (Join-Path $Core 'Libraries/Import-DumplingsPluginLoadPlan.ps1') -Plan $SyncPlan -PassThru
    try {
      $SyncWriter = $SyncRun.Runtime.Registry.Resolve('winget.repository.write', 'remote')

      # 1. Parent default_branch differs from UpstreamBranch ('release/1#1') -> skips merge-upstream and uses pinned non-forced PATCH!
      $Script:Server.WriterMetadata.parent = @{ id = 19; full_name = 'upstream-owner/catalog'; default_branch = 'main' }
      $UpstreamAlt = @{ Kind = 'GitHub'; Owner = 'upstream-owner'; Repository = 'catalog'; RepositoryId = 19; Ref = 'release/1#1'; ManifestPath = 'fonts' }
      $SyncWriter.FastForward('main', $UpstreamAlt, ('1' * 40), 'release/1#1') | Should -Be 'Updated'
      Should -Invoke Invoke-GitHubApi -Times 0 -Exactly -ParameterFilter { $Method -eq 'Post' -and $Uri -like '*/merge-upstream' }
      Should -Invoke Invoke-GitHubApi -Times 1 -Exactly -ParameterFilter { $Method -eq 'Patch' -and $Body.force -eq $false }

      # 2. Parent default_branch matches UpstreamBranch ('main'), merge-upstream returns wrong base_branch -> does NOT cache Synced, falls back to PATCH!
      $Script:Server.MergeUpstreamResponse = @{ base_branch = 'upstream-owner:wrong-branch' }
      $SyncWriter.FastForward('main', $Script:Upstream, ('1' * 40), 'main') | Should -Be 'Updated'
      Should -Invoke Invoke-GitHubApi -Times 1 -Exactly -ParameterFilter { $Method -eq 'Post' -and $Uri -like '*/merge-upstream' }
      Should -Invoke Invoke-GitHubApi -Times 2 -Exactly -ParameterFilter { $Method -eq 'Patch' -and $Body.force -eq $false }
    } finally {
      $SyncPlan.Instances['remote'].Config.Remove('SyncUpstream')
      $SyncRun.Runtime.Dispose()
    }
  }

  It 'makes one non-forced synchronization request across two concurrent worker runspaces' {
    $Calls = [Collections.Concurrent.ConcurrentQueue[bool]]::new()
    $Plan = $Script:BackendPlan
    $Storage = $Global:DumplingsStorage
    $Upstream = $Script:Upstream
    $Jobs = @(foreach ($Worker in 1..2) {
        Start-ThreadJob -ScriptBlock {
          $ErrorActionPreference = 'Stop'
          $Global:DumplingsStorage = $using:Storage
          $Global:DumplingsRepositoryTestRequests = $using:Calls
          Import-Module (Join-Path $using:Core 'Libraries/Synchronization.psm1') -Global
          $Run = . (Join-Path $using:Core 'Libraries/Import-DumplingsPluginLoadPlan.ps1') -Plan $using:Plan -PassThru
          try {
            & (Get-Module Network.GitHub) {
              function script:Initialize-GitHubApiRequest { throw 'Real GitHub transport is disabled in repository tests.' }
            }
            function global:Invoke-GitHubApi {
              [CmdletBinding()]
              [OutputType([hashtable])]
              param ($Uri, $Method, $Token, $Body, $MaximumRetryCount)
              if ($Uri -ceq 'https://api.github.com/repos/catalog-owner/catalog') { return @{ id = 7; full_name = 'catalog-owner/catalog' } }
              if ($Method -ceq 'Patch' -and $Uri -ceq 'https://api.github.com/repos/catalog-owner/catalog/git/refs/heads/main') {
                $Global:DumplingsRepositoryTestRequests.Enqueue(($Token -is [securestring] -and $MaximumRetryCount -eq 0 -and $Body.force -eq $false))
                Start-Sleep -Milliseconds 200
                return @{ object = @{ sha = $Body.sha } }
              }
              throw "Unexpected offline request: $Method $Uri"
            }
            $Run.Runtime.Registry.Resolve('winget.repository.write', 'remote').FastForward('main', $using:Upstream, ('1' * 40))
          } finally { $Run.Runtime.Dispose() }
        }
      })
    try {
      $null = $Jobs | Wait-Job -Timeout 30
      $Jobs.State | Should -Be @('Completed', 'Completed')
      @($Jobs | Receive-Job -ErrorAction Stop) | Should -Be @('Updated', 'Updated')
      $Calls.ToArray() | Should -Be @($true)
    } finally { $Jobs | Remove-Job -Force }
  }

  It 'recovers a duplicate PR response for the planned fork, base and exact SHA' {
    $Pull = $Script:Pulls.OpenPullRequest($Script:PullPlan)
    $Pull.number | Should -Be 42
    $Script:Server.Posts | Should -Be 1
    Should -Invoke -ModuleName WinGetGitHubRepo Invoke-GitHubApi -Times 1 -Exactly -ParameterFilter {
      $Method -eq 'Post' -and $Body.head -eq 'fork-owner:topic' -and $Body.base -eq 'main' -and $MaximumRetryCount -eq 0
    }
  }

  It 'uses an unqualified head for a same-repository pull request' {
    $Script:PullPlan.HeadOwner = 'catalog-owner'
    $Script:Server.PullHeadSameRepo = $true
    $Script:Pulls.OpenPullRequest($Script:PullPlan).number | Should -Be 42
    Should -Invoke -ModuleName WinGetGitHubRepo Invoke-GitHubApi -Times 1 -Exactly -ParameterFilter {
      $Method -eq 'Post' -and $Body.head -ceq 'topic' -and !$Body.ContainsKey('head_repo')
    }
  }

  It 'reuses a matching merged PR and rejects a mismatched PR head' {
    $Script:Server.PullVisible = $true
    $Script:Server.PullState = 'closed'
    $Script:Pulls.OpenPullRequest($Script:PullPlan).merged | Should -BeTrue
    $Script:Server.PullMismatch = $true
    { $Script:Pulls.OpenPullRequest($Script:PullPlan) } | Should -Throw '*does not match*'
    $Script:Server.Posts | Should -Be 0
  }

  It 'preserves unrelated HTTP 422 failures and leaves ambiguous unreconciled attempts unresolved' {
    $Script:Server.PostError = 'Validation Failed'
    { $Script:Pulls.OpenPullRequest($Script:PullPlan) } | Should -Throw '*Validation Failed*'
    $Script:Server.PullVisible = $Script:Server.VisibleAfterPost = $false
    $Script:Server.PostStatus = 503
    $Script:Server.PostError = 'Service Unavailable'
    { $Script:Pulls.OpenPullRequest($Script:PullPlan) } | Should -Throw '*Retain the branch*'
    $Script:Server.Posts | Should -Be 2
  }
}

Describe 'Phase 5 repository SyncUpstream, Local staleness, and ReadChain trace' -Tag Unit, Offline {
  It 'validates SyncUpstream config, keeps 1-arg reads side-effect-free, syncs once when write-authorized, and coordinates FastForward' {
    $Cred = [pscustomobject]@{}
    $Cred | Add-Member ScriptMethod GetToken { ConvertTo-SecureString 'synthetic-token' -AsPlainText -Force }
    $Attempts = [Collections.Concurrent.ConcurrentDictionary[string, object]]::new([StringComparer]::Ordinal)

    # Reject non-boolean SyncUpstream and SHA (lowercase or uppercase)/refs Ref
    { & (Get-Module WinGet.Repository.GitHub) { param($c, $a) [WinGetGitHubRepositoryClient]::new(@{ Owner = 'fork'; Repository = 'pkgs'; Ref = 'master'; ManifestPath = 'manifests'; SyncUpstream = 'true' }, $c, $a) } $Cred $Attempts } | Should -Throw '*Boolean*'
    { & (Get-Module WinGet.Repository.GitHub) { param($c, $a) [WinGetGitHubRepositoryClient]::new(@{ Owner = 'fork'; Repository = 'pkgs'; Ref = ('a' * 40); ManifestPath = 'manifests'; SyncUpstream = $true }, $c, $a) } $Cred $Attempts } | Should -Throw '*unqualified branch Ref*'
    { & (Get-Module WinGet.Repository.GitHub) { param($c, $a) [WinGetGitHubRepositoryClient]::new(@{ Owner = 'fork'; Repository = 'pkgs'; Ref = ('A' * 40); ManifestPath = 'manifests'; SyncUpstream = $true }, $c, $a) } $Cred $Attempts } | Should -Throw '*unqualified branch Ref*'
    { & (Get-Module WinGet.Repository.GitHub) { param($c, $a) [WinGetGitHubRepositoryClient]::new(@{ Owner = 'fork'; Repository = 'pkgs'; Ref = 'refs/heads/master'; ManifestPath = 'manifests'; SyncUpstream = $true }, $c, $a) } $Cred $Attempts } | Should -Throw '*unqualified branch Ref*'

    $Client = & (Get-Module WinGet.Repository.GitHub) { param($c, $a) [WinGetGitHubRepositoryClient]::new(@{ Owner = 'fork'; Repository = 'pkgs'; Ref = 'master'; ManifestPath = 'manifests'; SyncUpstream = $true }, $c, $a) } $Cred $Attempts
    $Reader = & (Get-Module WinGet.Repository.GitHub) { param($cl) [WinGetGitHubRepositoryReader]::new($cl) } $Client
    $Writer = & (Get-Module WinGet.Repository.GitHub) { param($cl) [WinGetGitHubRepositoryWriter]::new($cl) } $Client
    try {
      # Zero-network GetDescriptor
      $Desc = $Reader.GetDescriptor()
      $Desc.Kind | Should -BeExactly 'GitHub'
      $Desc.Owner | Should -BeExactly 'fork'
      $Desc.Repository | Should -BeExactly 'pkgs'
      $Desc.Ref | Should -BeExactly 'master'

      $Script:MergeCalls = [Collections.Generic.List[string]]::new()
      $Script:PatchCalls = [Collections.Generic.List[string]]::new()
      Mock -ModuleName Network.GitHub Initialize-GitHubApiRequest { throw 'Real GitHub transport is disabled in repository tests.' }
      Mock Invoke-GitHubApi {
        param($Uri, $Method, $Token, $Body, $MaximumRetryCount)
        if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs') {
          return [pscustomobject]@{ id = 101; full_name = 'fork/pkgs'; fork = $true; parent = [pscustomobject]@{ id = 202; full_name = 'microsoft/winget-pkgs'; owner = [pscustomobject]@{ login = 'microsoft' }; default_branch = 'master' } }
        }
        if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/git/ref/heads/master') {
          return [pscustomobject]@{ ref = 'refs/heads/master'; object = [pscustomobject]@{ type = 'commit'; sha = ('2' * 40) } }
        }
        if ($Method -eq 'Post' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/merge-upstream') {
          $Script:MergeCalls.Add($Body.branch)
          return [pscustomobject]@{ base_branch = 'microsoft:master'; merge_type = 'fast-forward' }
        }
        if ($Method -eq 'Patch' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/git/refs/heads/master') {
          $Script:PatchCalls.Add($Body.sha)
          return [pscustomobject]@{ object = [pscustomobject]@{ sha = $Body.sha } }
        }
        if ($Method -eq 'Get' -and $Uri -like 'https://api.github.com/repos/fork/pkgs/commits/*') {
          return [pscustomobject]@{ sha = ('2' * 40); commit = [pscustomobject]@{ tree = [pscustomobject]@{ sha = ('3' * 40) } } }
        }
        if ($Method -eq 'Get' -and $Uri -eq "https://api.github.com/repos/fork/pkgs/git/trees/$('3' * 40)") {
          return [pscustomobject]@{ truncated = $false; tree = @([pscustomobject]@{ path = 'manifests'; type = 'tree'; sha = ('5' * 40); mode = '040000' }) }
        }
        if ($Method -eq 'Get' -and $Uri -like 'https://api.github.com/repos/fork/pkgs/git/trees/*') {
          return [pscustomobject]@{ truncated = $false; tree = @() }
        }
        throw "Unexpected API call: $Method $Uri"
      }

      # 1-arg read and non-boolean AllowUpstreamSync NEVER trigger merge-upstream
      $null = $Reader.GetVersions('Acme.App')
      $null = $Reader.GetVersions('Acme.App', @{ AllowUpstreamSync = 'true' })
      $null = $Reader.GetVersions('Acme.App', @{ AllowUpstreamSync = 1 })
      $Script:MergeCalls.Count | Should -Be 0

      # Write-authorized boolean $true triggers merge-upstream ONCE
      $null = $Reader.GetVersions('Acme.App', @{ AllowUpstreamSync = $true })
      $null = $Reader.GetVersions('Acme.App', @{ AllowUpstreamSync = $true })
      $Script:MergeCalls.Count | Should -Be 1

      # FastForward skips redundant PATCH when parent repo AND publication BaseRef match
      $Upstream = @{ Kind = 'GitHub'; RepositoryId = 202; Owner = 'microsoft'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' }
      $Writer.FastForward('master', $Upstream, ('4' * 40), 'master') | Should -BeExactly 'Synced'
      $Script:PatchCalls.Count | Should -Be 0

      # FastForward STILL issues PATCH when publication BaseRef differs from synced parent branch,
      # and uses ordinal keys so case-distinct upstream branches ('Release' vs 'release') are tracked separately.
      $Writer.FastForward('master', $Upstream, ('4' * 40), 'Release') | Should -BeExactly 'Updated'
      $Writer.FastForward('master', $Upstream, ('4' * 40), 'release') | Should -BeExactly 'Updated'
      $Script:PatchCalls.Count | Should -Be 2
    } finally {
      $Client.Dispose()
    }
  }

  It 'handles merge-upstream 409/positive-422 as skip-once warnings and fails closed on 403/404/ambiguous-422' {
    $Cred = [pscustomobject]@{}
    $Cred | Add-Member ScriptMethod GetToken { ConvertTo-SecureString 'synthetic-token' -AsPlainText -Force }

    foreach ($Case in @(
        @{ Name = '409 conflict'; Status = 409; Msg = 'Merge conflict'; ShouldSkip = $true; RateLimit = $false }
        @{ Name = '422 sync refusal'; Status = 422; Msg = 'Branch cannot be synced cleanly'; ShouldSkip = $true; RateLimit = $false }
        @{ Name = '403 permission'; Status = 403; Msg = 'Resource not accessible by integration'; ShouldSkip = $false; RateLimit = $false }
        @{ Name = '403 rate limit'; Status = 403; Msg = 'secondary rate limit'; ShouldSkip = $false; RateLimit = $true }
        @{ Name = '404 ambiguous'; Status = 404; Msg = 'Not Found'; ShouldSkip = $false; RateLimit = $false }
        @{ Name = '422 ambiguous'; Status = 422; Msg = 'Validation Failed'; ShouldSkip = $false; RateLimit = $false }
      )) {
      $Attempts = [Collections.Concurrent.ConcurrentDictionary[string, object]]::new([StringComparer]::Ordinal)
      $Client = & (Get-Module WinGet.Repository.GitHub) { param($c, $a) [WinGetGitHubRepositoryClient]::new(@{ Owner = 'fork'; Repository = 'pkgs'; Ref = 'master'; ManifestPath = 'manifests'; SyncUpstream = $true }, $c, $a) } $Cred $Attempts
      $Reader = & (Get-Module WinGet.Repository.GitHub) { param($cl) [WinGetGitHubRepositoryReader]::new($cl) } $Client
      $Script:PostCount = 0
      $Script:CaseInfo = $Case
      try {
        Mock -ModuleName Network.GitHub Initialize-GitHubApiRequest { throw 'Real GitHub transport is disabled in repository tests.' }
        Mock Invoke-GitHubApi {
          param($Uri, $Method)
          if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs') {
            return [pscustomobject]@{ id = 101; full_name = 'fork/pkgs'; fork = $true; parent = [pscustomobject]@{ id = 202; full_name = 'microsoft/winget-pkgs'; owner = [pscustomobject]@{ login = 'microsoft' } } }
          }
          if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/git/ref/heads/master') {
            return [pscustomobject]@{ ref = 'refs/heads/master'; object = [pscustomobject]@{ type = 'commit'; sha = ('2' * 40) } }
          }
          if ($Method -eq 'Post' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/merge-upstream') {
            $Script:PostCount++
            $Ex = [InvalidOperationException]::new($Script:CaseInfo.Msg)
            # Use a hashtable matching Network.GitHub.psm1's actual Exception.Data['GitHubError'] shape
            $Ex.Data['GitHubError'] = @{
              StatusCode           = $Script:CaseInfo.Status
              Message              = $Script:CaseInfo.Msg
              IsRateLimited        = $Script:CaseInfo.RateLimit
              IsSecondaryRateLimit = $Script:CaseInfo.RateLimit
              IsPrimaryRateLimit   = $false
              IsPermissionDenied   = ($Script:CaseInfo.Status -eq 403 -and -not $Script:CaseInfo.RateLimit)
            }
            throw $Ex
          }
          if ($Method -eq 'Get' -and $Uri -like 'https://api.github.com/repos/fork/pkgs/commits/*') {
            return [pscustomobject]@{ sha = ('2' * 40); commit = [pscustomobject]@{ tree = [pscustomobject]@{ sha = ('3' * 40) } } }
          }
          if ($Method -eq 'Get' -and $Uri -eq "https://api.github.com/repos/fork/pkgs/git/trees/$('3' * 40)") {
            return [pscustomobject]@{ truncated = $false; tree = @([pscustomobject]@{ path = 'manifests'; type = 'tree'; sha = ('5' * 40); mode = '040000' }) }
          }
          if ($Method -eq 'Get' -and $Uri -like 'https://api.github.com/repos/fork/pkgs/git/trees/*') {
            return [pscustomobject]@{ truncated = $false; tree = @() }
          }
          throw "Unexpected: $Method $Uri"
        }

        if ($Case.ShouldSkip) {
          $Stream = @(& { $Reader.GetVersions('Acme.App', @{ AllowUpstreamSync = $true }) } 3>&1)
          $Warn = @($Stream | Where-Object { $_ -is [Management.Automation.WarningRecord] } | ForEach-Object Message)
          $Res = @($Stream | Where-Object { $_ -isnot [Management.Automation.WarningRecord] })[0]
          $Res.Status | Should -BeExactly 'PackageNotFound'
          ($Warn -join "`n") | Should -Match 'could not merge upstream'
          $null = $Reader.GetVersions('Acme.App', @{ AllowUpstreamSync = $true })
          $Script:PostCount | Should -Be 1
        } else {
          { $Reader.GetVersions('Acme.App', @{ AllowUpstreamSync = $true }) } | Should -Throw "*$($Case.Msg)*"
          { $Reader.GetVersions('Acme.App', @{ AllowUpstreamSync = $true }) } | Should -Throw "*$($Case.Msg)*"
          $Script:PostCount | Should -Be 1
        }
      } finally {
        $Client.Dispose()
      }
    }
  }

  It 'does not repeat POST /merge-upstream on a subsequent read after writer-first merge-upstream times out and falls back to ref sync' {
    $Cred = [pscustomobject]@{}
    $Cred | Add-Member ScriptMethod GetToken { ConvertTo-SecureString 'synthetic-token' -AsPlainText -Force }
    $Attempts = [Collections.Concurrent.ConcurrentDictionary[string, object]]::new([StringComparer]::Ordinal)
    $Client = & (Get-Module WinGet.Repository.GitHub) { param($c, $a) [WinGetGitHubRepositoryClient]::new(@{ Owner = 'fork'; Repository = 'pkgs'; Ref = 'master'; ManifestPath = 'manifests'; SyncUpstream = $true }, $c, $a) } $Cred $Attempts
    $Writer = & (Get-Module WinGet.Repository.GitHub) { param($cl) [WinGetGitHubRepositoryWriter]::new($cl) } $Client
    $Reader = & (Get-Module WinGet.Repository.GitHub) { param($cl) [WinGetGitHubRepositoryReader]::new($cl) } $Client
    $Script:MergePosts = 0
    $Script:RefPatches = 0
    try {
      Mock -ModuleName Network.GitHub Initialize-GitHubApiRequest { throw 'Real GitHub transport is disabled in repository tests.' }
      Mock Invoke-GitHubApi {
        param($Uri, $Method)
        if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs') {
          return [pscustomobject]@{ id = 101; full_name = 'fork/pkgs'; fork = $true; parent = [pscustomobject]@{ id = 202; full_name = 'microsoft/winget-pkgs'; default_branch = 'master'; owner = [pscustomobject]@{ login = 'microsoft' } } }
        }
        if ($Method -eq 'Post' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/merge-upstream') {
          $Script:MergePosts++
          $InnerTimeout = [TimeoutException]::new('HTTP request timed out')
          throw [Threading.Tasks.TaskCanceledException]::new('The request was canceled due to the configured HttpClient.Timeout.', $InnerTimeout)
        }
        if ($Method -eq 'Patch' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/git/refs/heads/master') {
          $Script:RefPatches++
          return [pscustomobject]@{ ref = 'refs/heads/master'; object = [pscustomobject]@{ sha = ('4' * 40) } }
        }
        if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/git/ref/heads/master') {
          return [pscustomobject]@{ ref = 'refs/heads/master'; object = [pscustomobject]@{ type = 'commit'; sha = ('4' * 40) } }
        }
        if ($Method -eq 'Get' -and $Uri -like 'https://api.github.com/repos/fork/pkgs/commits/*') {
          return [pscustomobject]@{ sha = ('4' * 40); commit = [pscustomobject]@{ tree = [pscustomobject]@{ sha = ('3' * 40) } } }
        }
        if ($Method -eq 'Get' -and $Uri -eq "https://api.github.com/repos/fork/pkgs/git/trees/$('3' * 40)") {
          return [pscustomobject]@{ truncated = $false; tree = @([pscustomobject]@{ path = 'manifests'; type = 'tree'; sha = ('5' * 40); mode = '040000' }) }
        }
        if ($Method -eq 'Get' -and $Uri -like 'https://api.github.com/repos/fork/pkgs/git/trees/*') {
          return [pscustomobject]@{ truncated = $false; tree = @() }
        }
        throw "Unexpected: $Method $Uri"
      }

      $Upstream = @{ Kind = 'GitHub'; RepositoryId = 202; Owner = 'microsoft'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' }
      $Writer.FastForward('master', $Upstream, ('4' * 40), 'master') | Should -BeExactly 'Updated'
      $Res = $Reader.GetVersions('Acme.App', @{ AllowUpstreamSync = $true })
      $Res.Status | Should -BeExactly 'PackageNotFound'
      $Script:MergePosts | Should -Be 1 -Because 'reader-first sync must not repeat POST /merge-upstream after writer-first already attempted it'
      $Script:RefPatches | Should -Be 1
    } finally {
      $Client.Dispose()
    }
  }

  It 'warns once for stale local git repos, validates StaleWarningDays, fixes StrictMode v3 child dirs, and produces privacy-safe ReadChain traces' {
    Import-Module (Join-Path $PSScriptRoot '../../WinGet.Repository.Local/Libraries/WinGet/WinGetLocalManifestRepository.psm1') -ErrorAction Stop
    Import-Module (Join-Path $PSScriptRoot '../../WinGet.Repository.ReadChain/WinGet.Repository.ReadChain.psm1') -ErrorAction Stop

    $BaseDir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $RepoDir = Join-Path $BaseDir 'winget-pkgs'
    $ManifestDir = Join-Path $RepoDir 'manifests/a/Acme/App/ChildNamespace'
    $null = New-Item -Path $ManifestDir -ItemType Directory -Force

    # Invalid StaleWarningDays values
    foreach ($Bad in @($null, 0, -5, '7', $true, 1.5, 40000)) {
      { & (Get-Module WinGetLocalManifestRepository) { param($r, $b) [WinGetLocalRepositoryReader]::new(@{ Path = $r; ManifestPath = 'manifests'; StaleWarningDays = $b }, $r) } $RepoDir $Bad } | Should -Throw '*StaleWarningDays*'
    }

    # Initialize a stale git repo (commit dated 30 days ago)
    $null = & git init -q $RepoDir 2>&1
    $null = & git -C $RepoDir config user.name 'Test' 2>&1
    $null = & git -C $RepoDir config user.email 'test@example.invalid' 2>&1
    [IO.File]::WriteAllText((Join-Path $RepoDir 'README.md'), 'seed')
    $OldDate = [DateTimeOffset]::UtcNow.AddDays(-30).ToString('o')
    $env:GIT_AUTHOR_DATE = $OldDate
    $env:GIT_COMMITTER_DATE = $OldDate
    try {
      $null = & git -C $RepoDir add README.md 2>&1
      $null = & git -C $RepoDir -c commit.gpgsign=false commit -q -m 'seed' 2>&1
    } finally {
      Remove-Item Env:GIT_AUTHOR_DATE, Env:GIT_COMMITTER_DATE -ErrorAction Ignore
    }

    $LocalReader = & (Get-Module WinGetLocalManifestRepository) { param($r) [WinGetLocalRepositoryReader]::new(@{ Path = $r; ManifestPath = 'manifests'; StaleWarningDays = 7 }, $r) } $RepoDir
    try {
      Set-StrictMode -Version 3.0
      try {
        $Stream1 = @(& { $LocalReader.GetVersions('Acme.App') } 3>&1)
        $Warn1 = @($Stream1 | Where-Object { $_ -is [Management.Automation.WarningRecord] } | ForEach-Object Message)
        $LocalRes = @($Stream1 | Where-Object { $_ -isnot [Management.Automation.WarningRecord] })[0]
        $LocalRes.Status | Should -BeExactly 'PackageNotFound'
        $Warn1.Count | Should -Be 1
        $Warn1[0] | Should -Match 'HEAD is .* day\(s\) old'

        # Second call MUST NOT warn again (H2)
        $Stream2 = @(& { $LocalReader.GetVersions('Acme.App') } 3>&1)
        $Warn2 = @($Stream2 | Where-Object { $_ -is [Management.Automation.WarningRecord] } | ForEach-Object Message)
        $Warn2.Count | Should -Be 0
      } finally {
        Set-StrictMode -Off
      }

      # ReadChain trace with zero GetIdentity calls on unqueried/mock readers and privacy-safe Local leaf name
      $RemoteStub = [pscustomobject]@{}
      $RemoteStub | Add-Member ScriptMethod GetDescriptor { @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master' } }
      $RemoteStub | Add-Member ScriptMethod GetIdentity { throw 'ReadChain must never call GetIdentity just to build Trace!' }
      $RemoteStub | Add-Member ScriptMethod GetVersions {
        param($Id)
        @{
          Status     = 'Found'
          Versions   = [string[]]@('2.0.0')
          Provenance = @{ Identity = @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master' }; Revision = 'abcdef1234567890abcdef1234567890abcdef12' }
          Snapshot   = @{ Tag = 'snap-1' }
        }
      }
      $RemoteStub | Add-Member ScriptMethod ReadManifests {
        param($Id, $Ver, $Snap)
        @{ Status = 'Found'; Documents = @{ Version = 'v'; Locale = @{} }; Provenance = @{ Identity = @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master' }; Revision = 'abcdef1234567890abcdef1234567890abcdef12' } }
      }

      $Chain = & (Get-Module WinGet.Repository.ReadChain) {
        param($a, $b)
        [WinGetRepositoryReadChain]::new(@($a, $b), @{ ListingMode = 'FirstFound'; FallbackOn = @('MissingLocalRoot', 'PackageNotFound', 'VersionNotFound') })
      } $LocalReader $RemoteStub

      $Listing = $Chain.GetVersions('Acme.App')
      $Listing.Status | Should -BeExactly 'Found'
      $Listing.Trace.Count | Should -Be 2
      $Listing.Trace[0].Kind | Should -BeExactly 'Local'
      $Listing.Trace[0].Source | Should -BeExactly 'winget-pkgs' # leaf only, no full host path
      $Listing.Trace[0].Status | Should -BeExactly 'PackageNotFound'
      $Listing.Trace[1].Kind | Should -BeExactly 'GitHub'
      $Listing.Trace[1].Source | Should -BeExactly 'SpecterShell/winget-pkgs@abcdef1'
      $Listing.Trace[1].Status | Should -BeExactly 'Found'

      $Formatted = Format-WinGetRepositoryReadTrace -Trace $Listing
      $Formatted | Should -BeExactly 'Local(winget-pkgs)=PackageNotFound -> GitHub(SpecterShell/winget-pkgs@abcdef1)=Found'

      $Pinned = $Chain.ReadManifests('Acme.App', '2.0.0', $Listing.Snapshot)
      $Pinned.Status | Should -BeExactly 'Found'
      (Format-WinGetRepositoryReadTrace -Trace $Pinned) | Should -BeExactly 'Local(winget-pkgs)=PackageNotFound -> GitHub(SpecterShell/winget-pkgs@abcdef1)=Found'

      # Pinned trace preserves captured listing descriptor on BOTH successful reads (even when
      # live GetDescriptor throws and result Provenance is absent) and missing-version reads.
      $RemoteStub | Add-Member ScriptMethod GetDescriptor { throw 'Pinned read must never call live GetDescriptor!' } -Force
      $RemoteStub | Add-Member ScriptMethod ReadManifests {
        param($Id, $Ver, $Snap)
        @{ Status = 'Found'; Documents = @{ Version = 'v'; Locale = @{} }; Provenance = $null }
      } -Force
      $PinnedNoProv = $Chain.ReadManifests('Acme.App', '2.0.0', $Listing.Snapshot)
      $PinnedNoProv.Status | Should -BeExactly 'Found'
      (Format-WinGetRepositoryReadTrace -Trace $PinnedNoProv) | Should -BeExactly 'Local(winget-pkgs)=PackageNotFound -> GitHub(SpecterShell/winget-pkgs@abcdef1)=Found'

      $PinnedMiss = $Chain.ReadManifests('Acme.App', '9.9.9', $Listing.Snapshot)
      $PinnedMiss.Status | Should -BeExactly 'VersionNotFound'
      (Format-WinGetRepositoryReadTrace -Trace $PinnedMiss) | Should -BeExactly 'Local(winget-pkgs)=PackageNotFound -> GitHub(SpecterShell/winget-pkgs@abcdef1)=VersionNotFound'
    } finally {
      $LocalReader.Dispose()
    }
  }

  It 'serializes concurrent write-authorized SyncUpstream reads under the monitor without sentinel failures' {
    $MergeCalls = [Collections.Concurrent.ConcurrentQueue[string]]::new()
    $Storage = [hashtable]::Synchronized(@{})
    $StoreRoot = (Resolve-Path (Join-Path $PSScriptRoot '../../..')).ProviderPath
    $CoreRoot = & (Join-Path $StoreRoot 'Utilities/Resolve-CoreCheckout.ps1')
    $Jobs = @(foreach ($Worker in 1..2) {
        Start-ThreadJob -ScriptBlock {
          $ErrorActionPreference = 'Stop'
          $Global:DumplingsStorage = $using:Storage
          $Global:DumplingsSyncTestCalls = $using:MergeCalls
          Import-Module (Join-Path $using:CoreRoot 'Libraries/Synchronization.psm1') -Global
          $null = . (Join-Path $using:StoreRoot 'Plugins/Data.Versioning/Initialize.ps1')
          Import-Module (Join-Path $using:StoreRoot 'Plugins/WinGet.Repository/Libraries/WinGet/WinGetGitHubRepo.psm1') -Global
          Import-Module (Join-Path $using:StoreRoot 'Plugins/WinGet.Repository.GitHub/WinGet.Repository.GitHub.psm1') -Global
          function global:Invoke-GitHubApi {
            [CmdletBinding()]
            param($Uri, $Method, $Token, $Body, $MaximumRetryCount)
            if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs') {
              return [pscustomobject]@{ id = 101; full_name = 'fork/pkgs'; fork = $true; parent = [pscustomobject]@{ id = 202; full_name = 'microsoft/winget-pkgs'; owner = [pscustomobject]@{ login = 'microsoft' } } }
            }
            if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/git/ref/heads/master') {
              return [pscustomobject]@{ ref = 'refs/heads/master'; object = [pscustomobject]@{ type = 'commit'; sha = ('2' * 40) } }
            }
            if ($Method -eq 'Post' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/merge-upstream') {
              $Global:DumplingsSyncTestCalls.Enqueue($Body.branch)
              Start-Sleep -Milliseconds 250
              return [pscustomobject]@{ base_branch = 'microsoft:master'; merge_type = 'fast-forward' }
            }
            if ($Method -eq 'Get' -and $Uri -like 'https://api.github.com/repos/fork/pkgs/commits/*') {
              return [pscustomobject]@{ sha = ('2' * 40); commit = [pscustomobject]@{ tree = [pscustomobject]@{ sha = ('3' * 40) } } }
            }
            if ($Method -eq 'Get' -and $Uri -eq "https://api.github.com/repos/fork/pkgs/git/trees/$('3' * 40)") {
              return [pscustomobject]@{ truncated = $false; tree = @([pscustomobject]@{ path = 'manifests'; type = 'tree'; sha = ('5' * 40); mode = '040000' }) }
            }
            if ($Method -eq 'Get' -and $Uri -like 'https://api.github.com/repos/fork/pkgs/git/trees/*') {
              return [pscustomobject]@{ truncated = $false; tree = @() }
            }
            throw "Unexpected API call: $Method $Uri"
          }
          $Cred = [pscustomobject]@{}
          $Cred | Add-Member ScriptMethod GetToken { ConvertTo-SecureString 'tok' -AsPlainText -Force }
          $Key = '__DumplingsWinGetForkSync'
          $Attempts = Use-Monitor -InputObject $Global:DumplingsStorage.SyncRoot -ScriptBlock {
            if (-not $Global:DumplingsStorage.ContainsKey($Key)) {
              $Global:DumplingsStorage[$Key] = [Collections.Concurrent.ConcurrentDictionary[string, object]]::new([StringComparer]::Ordinal)
            }
            $Global:DumplingsStorage[$Key]
          }
          $Client = & (Get-Module WinGet.Repository.GitHub) { param($c, $a) [WinGetGitHubRepositoryClient]::new(@{ Owner = 'fork'; Repository = 'pkgs'; Ref = 'master'; ManifestPath = 'manifests'; SyncUpstream = $true }, $c, $a) } $Cred $Attempts
          $Reader = & (Get-Module WinGet.Repository.GitHub) { param($cl) [WinGetGitHubRepositoryReader]::new($cl) } $Client
          try {
            ($Reader.GetVersions('Acme.App', @{ AllowUpstreamSync = $true })).Status
          } finally {
            $Client.Dispose()
          }
        }
      })
    try {
      $null = $Jobs | Wait-Job -Timeout 30
      $Jobs.State | Should -Be @('Completed', 'Completed')
      @($Jobs | Receive-Job -ErrorAction Stop) | Should -Be @('PackageNotFound', 'PackageNotFound')
      $MergeCalls.ToArray() | Should -Be @('master')
    } finally {
      $Jobs | Remove-Job -Force
    }
  }

  It 'distinguishes merge-upstream merge_type values (fast-forward -> Synced, merge -> Merged, none -> Unchanged, unknown -> SyncFork fallback)' {
    Mock -ModuleName Network.GitHub Initialize-GitHubApiRequest { throw 'Real GitHub transport is disabled in repository tests.' }
    foreach ($Case in @(
        @{ MergeType = 'fast-forward'; Expected = 'Synced'; ExpectedPatches = 0 }
        @{ MergeType = 'merge'; Expected = 'Merged'; ExpectedPatches = 0 }
        @{ MergeType = 'none'; Expected = 'Unchanged'; ExpectedPatches = 0 }
        @{ MergeType = 'unexpected'; Expected = 'Updated'; ExpectedPatches = 1 }
      )) {
      $Script:MergeTypeVal = $Case.MergeType
      $Script:MergeCallsCount = 0
      $Script:PatchCallsCount = 0
      Mock Invoke-GitHubApi {
        param($Uri, $Method, $Token, $Body, $MaximumRetryCount)
        if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs') {
          return [pscustomobject]@{ id = 101; full_name = 'fork/pkgs'; fork = $true; parent = [pscustomobject]@{ id = 202; full_name = 'microsoft/winget-pkgs'; default_branch = 'master'; owner = [pscustomobject]@{ login = 'microsoft' } } }
        }
        if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/git/ref/heads/master') {
          return [pscustomobject]@{ ref = 'refs/heads/master'; object = [pscustomobject]@{ type = 'commit'; sha = ('2' * 40) } }
        }
        if ($Method -eq 'Post' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/merge-upstream') {
          $Script:MergeCallsCount++
          return [pscustomobject]@{ base_branch = 'microsoft:master'; merge_type = $Script:MergeTypeVal }
        }
        if ($Method -eq 'Patch' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/git/refs/heads/master') {
          $Script:PatchCallsCount++
          return [pscustomobject]@{ object = [pscustomobject]@{ sha = $Body.sha } }
        }
        throw "Unexpected API call: $Method $Uri"
      }
      $Cred = [pscustomobject]@{}
      $Cred | Add-Member ScriptMethod GetToken { ConvertTo-SecureString 'tok' -AsPlainText -Force }
      $Attempts = [Collections.Concurrent.ConcurrentDictionary[string, object]]::new([StringComparer]::Ordinal)
      $Client = InModuleScope WinGet.Repository.GitHub -Parameters @{ C = $Cred; A = $Attempts } {
        param($C, $A)
        [WinGetGitHubRepositoryClient]::new(@{ Owner = 'fork'; Repository = 'pkgs'; Ref = 'master'; ManifestPath = 'manifests'; SyncUpstream = $true }, $C, $A)
      }
      try {
        $Upstream = @{ Kind = 'GitHub'; RepositoryId = 202; Owner = 'microsoft'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' }
        $Client.FastForward('master', $Upstream, ('4' * 40), 'master') | Should -BeExactly $Case.Expected
        $Client.FastForward('master', $Upstream, ('4' * 40), 'master') | Should -BeExactly $Case.Expected
        $Script:MergeCallsCount | Should -Be 1
        $Script:PatchCallsCount | Should -Be $Case.ExpectedPatches
      } finally {
        $Client.Dispose()
      }
    }
  }
}

Describe 'ForceSyncUpstream diverged fork reset' -Tag Unit, Offline {
  BeforeEach {
    Mock -ModuleName Network.GitHub Initialize-GitHubApiRequest { throw 'Real GitHub transport is disabled in repository tests.' }
  }

  It 'validates ForceSyncUpstream config and keeps 1-arg reads side-effect-free' {
    $Cred = [pscustomobject]@{}
    $Cred | Add-Member ScriptMethod GetToken { ConvertTo-SecureString 'synthetic-token' -AsPlainText -Force }
    $Attempts = [Collections.Concurrent.ConcurrentDictionary[string, object]]::new([StringComparer]::Ordinal)

    { InModuleScope WinGet.Repository.GitHub -Parameters @{ C = $Cred; A = $Attempts } {
        param($C, $A)
        [WinGetGitHubRepositoryClient]::new(@{ Owner = 'fork'; Repository = 'pkgs'; Ref = 'master'; ManifestPath = 'manifests'; SyncUpstream = $true; ForceSyncUpstream = 'true' }, $C, $A)
      } } | Should -Throw '*Boolean*'
    { InModuleScope WinGet.Repository.GitHub -Parameters @{ C = $Cred; A = $Attempts } {
        param($C, $A)
        [WinGetGitHubRepositoryClient]::new(@{ Owner = 'fork'; Repository = 'pkgs'; Ref = 'master'; ManifestPath = 'manifests'; ForceSyncUpstream = $true }, $C, $A)
      } } | Should -Throw '*requires SyncUpstream*'
    { InModuleScope WinGet.Repository.GitHub -Parameters @{ C = $Cred; A = $Attempts } {
        param($C, $A)
        [WinGetGitHubRepositoryClient]::new(@{ Owner = 'fork'; Repository = 'pkgs'; Ref = 'master'; ManifestPath = 'manifests'; SyncUpstream = $false; ForceSyncUpstream = $true }, $C, $A)
      } } | Should -Throw '*requires SyncUpstream*'

    $Client = InModuleScope WinGet.Repository.GitHub -Parameters @{ C = $Cred; A = $Attempts } {
      param($C, $A)
      [WinGetGitHubRepositoryClient]::new(@{ Owner = 'fork'; Repository = 'pkgs'; Ref = 'master'; ManifestPath = 'manifests'; SyncUpstream = $true; ForceSyncUpstream = $true }, $C, $A)
    }
    $Reader = InModuleScope WinGet.Repository.GitHub -Parameters @{ Cl = $Client } { param($Cl) [WinGetGitHubRepositoryReader]::new($Cl) }
    try {
      $Script:DryMutations = 0
      Mock Invoke-GitHubApi {
        param($Uri, $Method)
        if ($Method -in 'Post', 'Patch') { $Script:DryMutations++; throw "Unexpected mutation: $Method $Uri" }
        if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs') {
          return [pscustomobject]@{ id = 101; full_name = 'fork/pkgs'; fork = $true; parent = [pscustomobject]@{ id = 202; full_name = 'microsoft/winget-pkgs'; default_branch = 'master'; owner = [pscustomobject]@{ login = 'microsoft' } } }
        }
        if ($Method -eq 'Get' -and $Uri -like 'https://api.github.com/repos/fork/pkgs/commits/*') {
          return [pscustomobject]@{ sha = ('2' * 40); commit = [pscustomobject]@{ tree = [pscustomobject]@{ sha = ('3' * 40) } } }
        }
        if ($Method -eq 'Get' -and $Uri -eq "https://api.github.com/repos/fork/pkgs/git/trees/$('3' * 40)") {
          return [pscustomobject]@{ truncated = $false; tree = @([pscustomobject]@{ path = 'manifests'; type = 'tree'; sha = ('5' * 40); mode = '040000' }) }
        }
        if ($Method -eq 'Get' -and $Uri -like 'https://api.github.com/repos/fork/pkgs/git/trees/*') {
          return [pscustomobject]@{ truncated = $false; tree = @() }
        }
        throw "Unexpected API call: $Method $Uri"
      }
      ($Reader.GetVersions('Acme.App')).Status | Should -BeExactly 'PackageNotFound'
      $Script:DryMutations | Should -Be 0
    } finally {
      $Client.Dispose()
    }
  }

  It 'force-resets tracked branch to live upstream head and verifies on 409, 422 refusal, merge, and mismatched none across read-first and writer-first' {
    $UpstreamSha = '9' * 40
    $StaleBaseSha = '4' * 40
    $ForkShaInitial = '2' * 40
    $Upstream = @{ Kind = 'GitHub'; RepositoryId = 202; Owner = 'microsoft'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' }

    foreach ($Case in @(
        @{ Label = 'writer-409'; Order = 'writer'; Mode = '409'; ForkSha = $ForkShaInitial; ExpectStatus = 'Reset'; ExpectForcePatches = 1 }
        @{ Label = 'writer-422-sync'; Order = 'writer'; Mode = '422'; ForkSha = $ForkShaInitial; ExpectStatus = 'Reset'; ExpectForcePatches = 1 }
        @{ Label = 'writer-merge'; Order = 'writer'; Mode = 'merge'; ForkSha = $ForkShaInitial; ExpectStatus = 'Reset'; ExpectForcePatches = 1 }
        @{ Label = 'writer-none-diff'; Order = 'writer'; Mode = 'none'; ForkSha = $ForkShaInitial; ExpectStatus = 'Reset'; ExpectForcePatches = 1 }
        @{ Label = 'writer-none-equal'; Order = 'writer'; Mode = 'none'; ForkSha = $UpstreamSha; ExpectStatus = 'Unchanged'; ExpectForcePatches = 0 }
        @{ Label = 'read-409'; Order = 'read'; Mode = '409'; ForkSha = $ForkShaInitial; ExpectStatus = 'Reset'; ExpectForcePatches = 1 }
        @{ Label = 'read-merge'; Order = 'read'; Mode = 'merge'; ForkSha = $ForkShaInitial; ExpectStatus = 'Reset'; ExpectForcePatches = 1 }
        @{ Label = 'read-none-diff'; Order = 'read'; Mode = 'none'; ForkSha = $ForkShaInitial; ExpectStatus = 'Reset'; ExpectForcePatches = 1 }
        @{ Label = 'read-none-equal'; Order = 'read'; Mode = 'none'; ForkSha = $UpstreamSha; ExpectStatus = 'Unchanged'; ExpectForcePatches = 0 }
      )) {
      $Script:FsState = @{
        Mode           = $Case.Mode
        CurrentForkSha = $Case.ForkSha
        UpstreamSha    = $UpstreamSha
        MergePosts     = 0
        ForcePatches   = [Collections.Generic.List[object]]::new()
        NonForcePatches = 0
      }
      Mock Invoke-GitHubApi {
        param($Uri, $Method, $Token, $Body, $MaximumRetryCount)
        if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs') {
          return [pscustomobject]@{ id = 101; full_name = 'fork/pkgs'; fork = $true; parent = [pscustomobject]@{ id = 202; full_name = 'microsoft/winget-pkgs'; default_branch = 'master'; owner = [pscustomobject]@{ login = 'microsoft' } } }
        }
        if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/git/ref/heads/master') {
          return [pscustomobject]@{ ref = 'refs/heads/master'; object = [pscustomobject]@{ type = 'commit'; sha = $Script:FsState.CurrentForkSha } }
        }
        if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/microsoft/winget-pkgs/git/ref/heads/master') {
          return [pscustomobject]@{ ref = 'refs/heads/master'; object = [pscustomobject]@{ type = 'commit'; sha = $Script:FsState.UpstreamSha } }
        }
        if ($Method -eq 'Post' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/merge-upstream') {
          $Script:FsState.MergePosts++
          if ($Script:FsState.Mode -eq '409') {
            $Ex = [InvalidOperationException]::new('Merge conflict')
            $Ex.Data['GitHubError'] = @{ StatusCode = 409; Message = 'Merge conflict' }
            throw $Ex
          }
          if ($Script:FsState.Mode -eq '422') {
            $Ex = [InvalidOperationException]::new('Branch cannot be synced cleanly')
            $Ex.Data['GitHubError'] = @{ StatusCode = 422; Message = 'Branch cannot be synced cleanly' }
            throw $Ex
          }
          return [pscustomobject]@{ base_branch = 'microsoft:master'; merge_type = $Script:FsState.Mode }
        }
        if ($Method -eq 'Patch' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/git/refs/heads/master') {
          if ($Body.force -eq $true) {
            $Script:FsState.ForcePatches.Add(@{ Sha = $Body.sha; Retries = $MaximumRetryCount })
            $Script:FsState.CurrentForkSha = $Body.sha
          } else {
            $Script:FsState.NonForcePatches++
          }
          return [pscustomobject]@{ object = [pscustomobject]@{ sha = $Body.sha } }
        }
        if ($Method -eq 'Get' -and $Uri -like 'https://api.github.com/repos/fork/pkgs/commits/*') {
          $UriText = [string]$Uri
          $ReqSha = $UriText.Substring($UriText.LastIndexOf('/') + 1)
          return [pscustomobject]@{ sha = $ReqSha; commit = [pscustomobject]@{ tree = [pscustomobject]@{ sha = ('3' * 40) } } }
        }
        if ($Method -eq 'Get' -and $Uri -eq "https://api.github.com/repos/fork/pkgs/git/trees/$('3' * 40)") {
          return [pscustomobject]@{ truncated = $false; tree = @([pscustomobject]@{ path = 'manifests'; type = 'tree'; sha = ('5' * 40); mode = '040000' }) }
        }
        if ($Method -eq 'Get' -and $Uri -like 'https://api.github.com/repos/fork/pkgs/git/trees/*') {
          return [pscustomobject]@{ truncated = $false; tree = @() }
        }
        throw "Unexpected API call: $Method $Uri"
      }

      $Cred = [pscustomobject]@{}
      $Cred | Add-Member ScriptMethod GetToken { ConvertTo-SecureString 'tok' -AsPlainText -Force }
      $Attempts = [Collections.Concurrent.ConcurrentDictionary[string, object]]::new([StringComparer]::Ordinal)
      $Client = InModuleScope WinGet.Repository.GitHub -Parameters @{ C = $Cred; A = $Attempts } {
        param($C, $A)
        [WinGetGitHubRepositoryClient]::new(@{ Owner = 'fork'; Repository = 'pkgs'; Ref = 'master'; ManifestPath = 'manifests'; SyncUpstream = $true; ForceSyncUpstream = $true }, $C, $A)
      }
      $Reader = InModuleScope WinGet.Repository.GitHub -Parameters @{ Cl = $Client } { param($Cl) [WinGetGitHubRepositoryReader]::new($Cl) }
      $Writer = InModuleScope WinGet.Repository.GitHub -Parameters @{ Cl = $Client } { param($Cl) [WinGetGitHubRepositoryWriter]::new($Cl) }
      try {
        if ($Case.Order -eq 'read') {
          $Res = $Reader.GetVersions('Acme.App', @{ AllowUpstreamSync = $true }) 3>$null
          $Res.Status | Should -BeExactly 'PackageNotFound' -Because $Case.Label
          $Writer.FastForward('master', $Upstream, $StaleBaseSha, 'master') | Should -BeExactly $Case.ExpectStatus -Because $Case.Label
        } else {
          ($Writer.FastForward('master', $Upstream, $StaleBaseSha, 'master') 3>$null) | Should -BeExactly $Case.ExpectStatus -Because $Case.Label
          $Writer.FastForward('master', $Upstream, $StaleBaseSha, 'master') | Should -BeExactly $Case.ExpectStatus -Because $Case.Label
        }
        $Script:FsState.MergePosts | Should -Be 1 -Because $Case.Label
        $Script:FsState.NonForcePatches | Should -Be 0 -Because $Case.Label
        $Script:FsState.ForcePatches.Count | Should -Be $Case.ExpectForcePatches -Because $Case.Label
        if ($Case.ExpectForcePatches -gt 0) {
          $Script:FsState.ForcePatches[0].Sha | Should -BeExactly $UpstreamSha -Because "$($Case.Label) must reset to live upstream head, never stale BaseCommit"
          $Script:FsState.ForcePatches[0].Retries | Should -Be 0 -Because $Case.Label
        }
      } finally {
        $Client.Dispose()
      }
    }
  }

  It 'escalates SyncFork non-fast-forward 422 to live upstream head (never stale BaseCommit) after transient merge-upstream failure' {
    $Script:SfState = @{
      UpstreamSha    = ('8' * 40)
      StaleBaseSha   = ('1' * 40)
      CurrentForkSha = ('2' * 40)
      Patches        = [Collections.Generic.List[object]]::new()
    }
    Mock Invoke-GitHubApi {
      param($Uri, $Method, $Token, $Body, $MaximumRetryCount)
      if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs') {
        return [pscustomobject]@{ id = 101; full_name = 'fork/pkgs'; fork = $true; parent = [pscustomobject]@{ id = 202; full_name = 'microsoft/winget-pkgs'; default_branch = 'master'; owner = [pscustomobject]@{ login = 'microsoft' } } }
      }
      if ($Method -eq 'Post' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/merge-upstream') {
        $Ex = [InvalidOperationException]::new('Service Unavailable')
        $Ex.Data['GitHubError'] = @{ StatusCode = 503; Message = 'Service Unavailable' }
        throw $Ex
      }
      if ($Method -eq 'Patch' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/git/refs/heads/master') {
        $Script:SfState.Patches.Add(@{ Sha = $Body.sha; Force = $Body.force })
        if ($Body.force -eq $false) {
          $Ex = [InvalidOperationException]::new('Update is not a fast forward')
          $Ex.Data['GitHubError'] = @{ StatusCode = 422; Message = 'Update is not a fast forward' }
          throw $Ex
        }
        $Script:SfState.CurrentForkSha = $Body.sha
        return [pscustomobject]@{ object = [pscustomobject]@{ sha = $Body.sha } }
      }
      if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/microsoft/winget-pkgs/git/ref/heads/master') {
        return [pscustomobject]@{ ref = 'refs/heads/master'; object = [pscustomobject]@{ type = 'commit'; sha = $Script:SfState.UpstreamSha } }
      }
      if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/git/ref/heads/master') {
        return [pscustomobject]@{ ref = 'refs/heads/master'; object = [pscustomobject]@{ type = 'commit'; sha = $Script:SfState.CurrentForkSha } }
      }
      if ($Method -eq 'Get' -and $Uri -like 'https://api.github.com/repos/fork/pkgs/commits/*') {
        $UriText = [string]$Uri
        $ReqSha = $UriText.Substring($UriText.LastIndexOf('/') + 1)
        return [pscustomobject]@{ sha = $ReqSha; commit = [pscustomobject]@{ tree = [pscustomobject]@{ sha = ('3' * 40) } } }
      }
      throw "Unexpected API call: $Method $Uri"
    }

    $Cred = [pscustomobject]@{}
    $Cred | Add-Member ScriptMethod GetToken { ConvertTo-SecureString 'tok' -AsPlainText -Force }
    $Attempts = [Collections.Concurrent.ConcurrentDictionary[string, object]]::new([StringComparer]::Ordinal)
    $Client = InModuleScope WinGet.Repository.GitHub -Parameters @{ C = $Cred; A = $Attempts } {
      param($C, $A)
      [WinGetGitHubRepositoryClient]::new(@{ Owner = 'fork'; Repository = 'pkgs'; Ref = 'master'; ManifestPath = 'manifests'; SyncUpstream = $true; ForceSyncUpstream = $true }, $C, $A)
    }
    try {
      $Upstream = @{ Kind = 'GitHub'; RepositoryId = 202; Owner = 'microsoft'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' }
      ($Client.FastForward('master', $Upstream, $Script:SfState.StaleBaseSha, 'master') 3>$null) | Should -BeExactly 'Reset'
      $Script:SfState.Patches.Count | Should -Be 2
      $Script:SfState.Patches[0].Force | Should -BeFalse
      $Script:SfState.Patches[0].Sha | Should -BeExactly $Script:SfState.StaleBaseSha
      $Script:SfState.Patches[1].Force | Should -BeTrue
      $Script:SfState.Patches[1].Sha | Should -BeExactly $Script:SfState.UpstreamSha
    } finally {
      $Client.Dispose()
    }
  }

  It 'enforces tracked-branch scope, preliminary GetHead isolation, and wrong base_branch rejection with zero forced mutations' {
    $Cred = [pscustomobject]@{}
    $Cred | Add-Member ScriptMethod GetToken { ConvertTo-SecureString 'tok' -AsPlainText -Force }
    $Upstream = @{ Kind = 'GitHub'; RepositoryId = 202; Owner = 'microsoft'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' }

    # 1. Topic branch or mismatched upstream branch -> zero POST and zero PATCH (including non-forced)
    $Script:GuardMutations = 0
    Mock Invoke-GitHubApi {
      param($Uri, $Method)
      if ($Method -in 'Post', 'Patch') { $Script:GuardMutations++; throw "Unexpected mutation: $Method $Uri" }
      if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs') {
        return [pscustomobject]@{ id = 101; full_name = 'fork/pkgs'; fork = $true; parent = [pscustomobject]@{ id = 202; full_name = 'microsoft/winget-pkgs'; default_branch = 'master'; owner = [pscustomobject]@{ login = 'microsoft' } } }
      }
      throw "Unexpected API call: $Method $Uri"
    }
    $Attempts = [Collections.Concurrent.ConcurrentDictionary[string, object]]::new([StringComparer]::Ordinal)
    $Client = InModuleScope WinGet.Repository.GitHub -Parameters @{ C = $Cred; A = $Attempts } {
      param($C, $A)
      [WinGetGitHubRepositoryClient]::new(@{ Owner = 'fork'; Repository = 'pkgs'; Ref = 'master'; ManifestPath = 'manifests'; SyncUpstream = $true; ForceSyncUpstream = $true }, $C, $A)
    }
    try {
      $Client.FastForward('feature/topic', $Upstream, ('1' * 40), 'master') | Should -BeExactly 'Skipped'
      $Client.FastForward('master', $Upstream, ('1' * 40), 'release/1') | Should -BeExactly 'Skipped'
      $Script:GuardMutations | Should -Be 0
    } finally {
      $Client.Dispose()
    }

    # 2. Preliminary fork GetHead returns 409 -> fail-closed, zero forced PATCH
    $Script:PrelimMutations = 0
    Mock Invoke-GitHubApi {
      param($Uri, $Method)
      if ($Method -in 'Post', 'Patch') { $Script:PrelimMutations++; throw "Unexpected mutation: $Method $Uri" }
      if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs') {
        return [pscustomobject]@{ id = 101; full_name = 'fork/pkgs'; fork = $true; parent = [pscustomobject]@{ id = 202; full_name = 'microsoft/winget-pkgs'; default_branch = 'master'; owner = [pscustomobject]@{ login = 'microsoft' } } }
      }
      if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/git/ref/heads/master') {
        $Ex = [InvalidOperationException]::new('Repository is empty')
        $Ex.Data['GitHubError'] = @{ StatusCode = 409; Message = 'Git Repository is empty.' }
        throw $Ex
      }
      throw "Unexpected API call: $Method $Uri"
    }
    $Attempts2 = [Collections.Concurrent.ConcurrentDictionary[string, object]]::new([StringComparer]::Ordinal)
    $Client2 = InModuleScope WinGet.Repository.GitHub -Parameters @{ C = $Cred; A = $Attempts2 } {
      param($C, $A)
      [WinGetGitHubRepositoryClient]::new(@{ Owner = 'fork'; Repository = 'pkgs'; Ref = 'master'; ManifestPath = 'manifests'; SyncUpstream = $true; ForceSyncUpstream = $true }, $C, $A)
    }
    $Reader2 = InModuleScope WinGet.Repository.GitHub -Parameters @{ Cl = $Client2 } { param($Cl) [WinGetGitHubRepositoryReader]::new($Cl) }
    try {
      { $Reader2.GetVersions('Acme.App', @{ AllowUpstreamSync = $true }) } | Should -Throw '*Repository is empty*'
      $Script:PrelimMutations | Should -Be 0
    } finally {
      $Client2.Dispose()
    }

    # 3. Wrong base_branch on writer-first merge/none -> terminal Skipped with zero PATCH on this and subsequent writers
    foreach ($Mt in @('merge', 'none')) {
      $Script:WrongBbPatches = 0
      $Script:WrongBbMt = $Mt
      Mock Invoke-GitHubApi {
        param($Uri, $Method)
        if ($Method -eq 'Patch') { $Script:WrongBbPatches++; throw "Unexpected PATCH: $Uri" }
        if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs') {
          return [pscustomobject]@{ id = 101; full_name = 'fork/pkgs'; fork = $true; parent = [pscustomobject]@{ id = 202; full_name = 'microsoft/winget-pkgs'; default_branch = 'master'; owner = [pscustomobject]@{ login = 'microsoft' } } }
        }
        if ($Method -eq 'Post' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/merge-upstream') {
          return [pscustomobject]@{ base_branch = 'microsoft:wrong-branch'; merge_type = $Script:WrongBbMt }
        }
        throw "Unexpected API call: $Method $Uri"
      }
      $Attempts3 = [Collections.Concurrent.ConcurrentDictionary[string, object]]::new([StringComparer]::Ordinal)
      $Client3 = InModuleScope WinGet.Repository.GitHub -Parameters @{ C = $Cred; A = $Attempts3 } {
        param($C, $A)
        [WinGetGitHubRepositoryClient]::new(@{ Owner = 'fork'; Repository = 'pkgs'; Ref = 'master'; ManifestPath = 'manifests'; SyncUpstream = $true; ForceSyncUpstream = $true }, $C, $A)
      }
      try {
        ($Client3.FastForward('master', $Upstream, ('1' * 40), 'master') 3>$null) | Should -BeExactly 'Skipped'
        $Client3.FastForward('master', $Upstream, ('1' * 40), 'master') | Should -BeExactly 'Skipped'
        $Script:WrongBbPatches | Should -Be 0
      } finally {
        $Client3.Dispose()
      }
    }
  }

  It 'handles refusal cache suppression, verification mismatch without poisoning, ambiguous PATCH reconciliation, cooldown recovery, and fail-closed auth/rate-limit' {
    $Script:TestUpstreamSha = '9' * 40
    $Script:TestForkSha = '2' * 40
    $Upstream = @{ Kind = 'GitHub'; RepositoryId = 202; Owner = 'microsoft'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' }
    $Cred = [pscustomobject]@{}
    $Cred | Add-Member ScriptMethod GetToken { ConvertTo-SecureString 'tok' -AsPlainText -Force }

    # 1. Read-first reset refusal (422 Object does not exist) -> writer does zero additional PATCH
    $Script:RefusalPatches = 0
    Mock Invoke-GitHubApi {
      param($Uri, $Method)
      if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs') {
        return [pscustomobject]@{ id = 101; full_name = 'fork/pkgs'; fork = $true; parent = [pscustomobject]@{ id = 202; full_name = 'microsoft/winget-pkgs'; default_branch = 'master'; owner = [pscustomobject]@{ login = 'microsoft' } } }
      }
      if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/git/ref/heads/master') {
        return [pscustomobject]@{ ref = 'refs/heads/master'; object = [pscustomobject]@{ type = 'commit'; sha = $Script:TestForkSha } }
      }
      if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/microsoft/winget-pkgs/git/ref/heads/master') {
        return [pscustomobject]@{ ref = 'refs/heads/master'; object = [pscustomobject]@{ type = 'commit'; sha = $Script:TestUpstreamSha } }
      }
      if ($Method -eq 'Post' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/merge-upstream') {
        $Ex = [InvalidOperationException]::new('Merge conflict')
        $Ex.Data['GitHubError'] = @{ StatusCode = 409; Message = 'Merge conflict' }
        throw $Ex
      }
      if ($Method -eq 'Patch' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/git/refs/heads/master') {
        $Script:RefusalPatches++
        $Ex = [InvalidOperationException]::new('Object does not exist')
        $Ex.Data['GitHubError'] = @{ StatusCode = 422; Message = 'Object does not exist' }
        throw $Ex
      }
      if ($Method -eq 'Get' -and $Uri -like 'https://api.github.com/repos/fork/pkgs/commits/*') {
        return [pscustomobject]@{ sha = $Script:TestForkSha; commit = [pscustomobject]@{ tree = [pscustomobject]@{ sha = ('3' * 40) } } }
      }
      if ($Method -eq 'Get' -and $Uri -eq "https://api.github.com/repos/fork/pkgs/git/trees/$('3' * 40)") {
        return [pscustomobject]@{ truncated = $false; tree = @([pscustomobject]@{ path = 'manifests'; type = 'tree'; sha = ('5' * 40); mode = '040000' }) }
      }
      if ($Method -eq 'Get' -and $Uri -like 'https://api.github.com/repos/fork/pkgs/git/trees/*') {
        return [pscustomobject]@{ truncated = $false; tree = @() }
      }
      throw "Unexpected API call: $Method $Uri"
    }
    $Attempts1 = [Collections.Concurrent.ConcurrentDictionary[string, object]]::new([StringComparer]::Ordinal)
    $Client1 = InModuleScope WinGet.Repository.GitHub -Parameters @{ C = $Cred; A = $Attempts1 } {
      param($C, $A)
      [WinGetGitHubRepositoryClient]::new(@{ Owner = 'fork'; Repository = 'pkgs'; Ref = 'master'; ManifestPath = 'manifests'; SyncUpstream = $true; ForceSyncUpstream = $true }, $C, $A)
    }
    $Reader1 = InModuleScope WinGet.Repository.GitHub -Parameters @{ Cl = $Client1 } { param($Cl) [WinGetGitHubRepositoryReader]::new($Cl) }
    $Writer1 = InModuleScope WinGet.Repository.GitHub -Parameters @{ Cl = $Client1 } { param($Cl) [WinGetGitHubRepositoryWriter]::new($Cl) }
    try {
      ($Reader1.GetVersions('Acme.App', @{ AllowUpstreamSync = $true }) 3>$null).Status | Should -BeExactly 'PackageNotFound'
      ($Reader1.GetVersions('Acme.App', @{ AllowUpstreamSync = $true })).Status | Should -BeExactly 'PackageNotFound'
      $Writer1.FastForward('master', $Upstream, ('1' * 40), 'master') | Should -BeExactly 'Skipped'
      $Script:RefusalPatches | Should -Be 1
    } finally {
      $Client1.Dispose()
    }

    # 2. Verification mismatch on read-first -> second authorized read does NOT throw cached MergeError, writer skips with zero extra PATCH
    $Script:MismatchPatches = 0
    Mock Invoke-GitHubApi {
      param($Uri, $Method)
      if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs') {
        return [pscustomobject]@{ id = 101; full_name = 'fork/pkgs'; fork = $true; parent = [pscustomobject]@{ id = 202; full_name = 'microsoft/winget-pkgs'; default_branch = 'master'; owner = [pscustomobject]@{ login = 'microsoft' } } }
      }
      if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/git/ref/heads/master') {
        return [pscustomobject]@{ ref = 'refs/heads/master'; object = [pscustomobject]@{ type = 'commit'; sha = $Script:TestForkSha } }
      }
      if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/microsoft/winget-pkgs/git/ref/heads/master') {
        return [pscustomobject]@{ ref = 'refs/heads/master'; object = [pscustomobject]@{ type = 'commit'; sha = $Script:TestUpstreamSha } }
      }
      if ($Method -eq 'Post' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/merge-upstream') {
        $Ex = [InvalidOperationException]::new('Merge conflict')
        $Ex.Data['GitHubError'] = @{ StatusCode = 409; Message = 'Merge conflict' }
        throw $Ex
      }
      if ($Method -eq 'Patch' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/git/refs/heads/master') {
        $Script:MismatchPatches++
        return [pscustomobject]@{ object = [pscustomobject]@{ sha = $Script:TestUpstreamSha } }
      }
      if ($Method -eq 'Get' -and $Uri -like 'https://api.github.com/repos/fork/pkgs/commits/*') {
        return [pscustomobject]@{ sha = $Script:TestForkSha; commit = [pscustomobject]@{ tree = [pscustomobject]@{ sha = ('3' * 40) } } }
      }
      if ($Method -eq 'Get' -and $Uri -eq "https://api.github.com/repos/fork/pkgs/git/trees/$('3' * 40)") {
        return [pscustomobject]@{ truncated = $false; tree = @([pscustomobject]@{ path = 'manifests'; type = 'tree'; sha = ('5' * 40); mode = '040000' }) }
      }
      if ($Method -eq 'Get' -and $Uri -like 'https://api.github.com/repos/fork/pkgs/git/trees/*') {
        return [pscustomobject]@{ truncated = $false; tree = @() }
      }
      throw "Unexpected API call: $Method $Uri"
    }
    $Attempts2 = [Collections.Concurrent.ConcurrentDictionary[string, object]]::new([StringComparer]::Ordinal)
    $Client2 = InModuleScope WinGet.Repository.GitHub -Parameters @{ C = $Cred; A = $Attempts2 } {
      param($C, $A)
      [WinGetGitHubRepositoryClient]::new(@{ Owner = 'fork'; Repository = 'pkgs'; Ref = 'master'; ManifestPath = 'manifests'; SyncUpstream = $true; ForceSyncUpstream = $true }, $C, $A)
    }
    $Reader2 = InModuleScope WinGet.Repository.GitHub -Parameters @{ Cl = $Client2 } { param($Cl) [WinGetGitHubRepositoryReader]::new($Cl) }
    $Writer2 = InModuleScope WinGet.Repository.GitHub -Parameters @{ Cl = $Client2 } { param($Cl) [WinGetGitHubRepositoryWriter]::new($Cl) }
    try {
      ($Reader2.GetVersions('Acme.App', @{ AllowUpstreamSync = $true }) 3>$null).Status | Should -BeExactly 'PackageNotFound'
      ($Reader2.GetVersions('Acme.App', @{ AllowUpstreamSync = $true })).Status | Should -BeExactly 'PackageNotFound'
      $Writer2.FastForward('master', $Upstream, ('1' * 40), 'master') | Should -BeExactly 'Skipped'
      $Script:MismatchPatches | Should -Be 1
    } finally {
      $Client2.Dispose()
    }

    # 3. Ambiguous forced PATCH timeout AFTER GitHub applied it -> read-back reconciles to Reset
    $Script:AmbState = @{ Applied = $false; Patches = 0 }
    Mock Invoke-GitHubApi {
      param($Uri, $Method, $Token, $Body)
      if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs') {
        return [pscustomobject]@{ id = 101; full_name = 'fork/pkgs'; fork = $true; parent = [pscustomobject]@{ id = 202; full_name = 'microsoft/winget-pkgs'; default_branch = 'master'; owner = [pscustomobject]@{ login = 'microsoft' } } }
      }
      if ($Method -eq 'Post' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/merge-upstream') {
        $Ex = [InvalidOperationException]::new('Merge conflict')
        $Ex.Data['GitHubError'] = @{ StatusCode = 409; Message = 'Merge conflict' }
        throw $Ex
      }
      if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/microsoft/winget-pkgs/git/ref/heads/master') {
        return [pscustomobject]@{ ref = 'refs/heads/master'; object = [pscustomobject]@{ type = 'commit'; sha = $Script:TestUpstreamSha } }
      }
      if ($Method -eq 'Patch' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/git/refs/heads/master') {
        $Script:AmbState.Patches++
        $Script:AmbState.Applied = $true
        throw [Threading.Tasks.TaskCanceledException]::new('Timeout', [TimeoutException]::new('Timed out'))
      }
      if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/git/ref/heads/master') {
        $Sha = if ($Script:AmbState.Applied) { $Script:TestUpstreamSha } else { $Script:TestForkSha }
        return [pscustomobject]@{ ref = 'refs/heads/master'; object = [pscustomobject]@{ type = 'commit'; sha = $Sha } }
      }
      if ($Method -eq 'Get' -and $Uri -like 'https://api.github.com/repos/fork/pkgs/commits/*') {
        $UriText = [string]$Uri
        $ReqSha = $UriText.Substring($UriText.LastIndexOf('/') + 1)
        return [pscustomobject]@{ sha = $ReqSha; commit = [pscustomobject]@{ tree = [pscustomobject]@{ sha = ('3' * 40) } } }
      }
      throw "Unexpected API call: $Method $Uri"
    }
    $Attempts3 = [Collections.Concurrent.ConcurrentDictionary[string, object]]::new([StringComparer]::Ordinal)
    $Client3 = InModuleScope WinGet.Repository.GitHub -Parameters @{ C = $Cred; A = $Attempts3 } {
      param($C, $A)
      [WinGetGitHubRepositoryClient]::new(@{ Owner = 'fork'; Repository = 'pkgs'; Ref = 'master'; ManifestPath = 'manifests'; SyncUpstream = $true; ForceSyncUpstream = $true }, $C, $A)
    }
    try {
      ($Client3.FastForward('master', $Upstream, ('1' * 40), 'master') 3>$null) | Should -BeExactly 'Reset'
      $Script:AmbState.Patches | Should -Be 1
    } finally {
      $Client3.Dispose()
    }

    # 4. Transient reset failure -> immediate writer blocked by cooldown -> cooldown expires -> healthy writer recovers
    $Script:CdState = @{ FailPatch = $true; ForkSha = $Script:TestForkSha; Patches = 0 }
    Mock Invoke-GitHubApi {
      param($Uri, $Method, $Token, $Body)
      if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs') {
        return [pscustomobject]@{ id = 101; full_name = 'fork/pkgs'; fork = $true; parent = [pscustomobject]@{ id = 202; full_name = 'microsoft/winget-pkgs'; default_branch = 'master'; owner = [pscustomobject]@{ login = 'microsoft' } } }
      }
      if ($Method -eq 'Post' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/merge-upstream') {
        $Ex = [InvalidOperationException]::new('Merge conflict')
        $Ex.Data['GitHubError'] = @{ StatusCode = 409; Message = 'Merge conflict' }
        throw $Ex
      }
      if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/microsoft/winget-pkgs/git/ref/heads/master') {
        return [pscustomobject]@{ ref = 'refs/heads/master'; object = [pscustomobject]@{ type = 'commit'; sha = $Script:TestUpstreamSha } }
      }
      if ($Method -eq 'Patch' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/git/refs/heads/master') {
        $Script:CdState.Patches++
        if ($Script:CdState.FailPatch) {
          $Ex = [InvalidOperationException]::new('Service Unavailable')
          $Ex.Data['GitHubError'] = @{ StatusCode = 503; Message = 'Service Unavailable' }
          throw $Ex
        }
        if ($Body.force -eq $false) {
          $Ex = [InvalidOperationException]::new('Update is not a fast forward')
          $Ex.Data['GitHubError'] = @{ StatusCode = 422; Message = 'Update is not a fast forward' }
          throw $Ex
        }
        $Script:CdState.ForkSha = $Body.sha
        return [pscustomobject]@{ object = [pscustomobject]@{ sha = $Body.sha } }
      }
      if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/git/ref/heads/master') {
        return [pscustomobject]@{ ref = 'refs/heads/master'; object = [pscustomobject]@{ type = 'commit'; sha = $Script:CdState.ForkSha } }
      }
      if ($Method -eq 'Get' -and $Uri -like 'https://api.github.com/repos/fork/pkgs/commits/*') {
        $UriText = [string]$Uri
        $ReqSha = $UriText.Substring($UriText.LastIndexOf('/') + 1)
        return [pscustomobject]@{ sha = $ReqSha; commit = [pscustomobject]@{ tree = [pscustomobject]@{ sha = ('3' * 40) } } }
      }
      throw "Unexpected API call: $Method $Uri"
    }
    $Attempts4 = [Collections.Concurrent.ConcurrentDictionary[string, object]]::new([StringComparer]::Ordinal)
    $Client4 = InModuleScope WinGet.Repository.GitHub -Parameters @{ C = $Cred; A = $Attempts4 } {
      param($C, $A)
      [WinGetGitHubRepositoryClient]::new(@{ Owner = 'fork'; Repository = 'pkgs'; Ref = 'master'; ManifestPath = 'manifests'; SyncUpstream = $true; ForceSyncUpstream = $true }, $C, $A)
    }
    try {
      ($Client4.FastForward('master', $Upstream, ('1' * 40), 'master') 3>$null) | Should -BeExactly 'Skipped'
      $Client4.FastForward('master', $Upstream, ('1' * 40), 'master') | Should -BeExactly 'Skipped'
      $Script:CdState.Patches | Should -Be 1
      # Expire cooldown and verify recovery
      $Entry4 = $Attempts4['fork-sync:101:master']
      $Entry4.FastForwards['202:master']['CooldownUntilUtc'] = [DateTimeOffset]::UtcNow.AddSeconds(-1)
      $Script:CdState.FailPatch = $false
      ($Client4.FastForward('master', $Upstream, ('1' * 40), 'master') 3>$null) | Should -BeExactly 'Reset'
      $Script:CdState.Patches | Should -Be 3
    } finally {
      $Client4.Dispose()
    }

    # 5. HTTP 401 during force-reset fails closed without permanently poisoning later healthy attempts
    $Script:AuthState = @{ Fail401 = $true; ForkSha = $Script:TestForkSha }
    Mock Invoke-GitHubApi {
      param($Uri, $Method, $Token, $Body)
      if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs') {
        return [pscustomobject]@{ id = 101; full_name = 'fork/pkgs'; fork = $true; parent = [pscustomobject]@{ id = 202; full_name = 'microsoft/winget-pkgs'; default_branch = 'master'; owner = [pscustomobject]@{ login = 'microsoft' } } }
      }
      if ($Method -eq 'Post' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/merge-upstream') {
        $Ex = [InvalidOperationException]::new('Merge conflict')
        $Ex.Data['GitHubError'] = @{ StatusCode = 409; Message = 'Merge conflict' }
        throw $Ex
      }
      if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/microsoft/winget-pkgs/git/ref/heads/master') {
        return [pscustomobject]@{ ref = 'refs/heads/master'; object = [pscustomobject]@{ type = 'commit'; sha = $Script:TestUpstreamSha } }
      }
      if ($Method -eq 'Patch' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/git/refs/heads/master') {
        if ($Script:AuthState.Fail401) {
          $Ex = [InvalidOperationException]::new('Bad credentials')
          $Ex.Data['GitHubError'] = @{ StatusCode = 401; Message = 'Bad credentials' }
          throw $Ex
        }
        if ($Body.force -eq $false) {
          $Ex = [InvalidOperationException]::new('Update is not a fast forward')
          $Ex.Data['GitHubError'] = @{ StatusCode = 422; Message = 'Update is not a fast forward' }
          throw $Ex
        }
        $Script:AuthState.ForkSha = $Body.sha
        return [pscustomobject]@{ object = [pscustomobject]@{ sha = $Body.sha } }
      }
      if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/git/ref/heads/master') {
        return [pscustomobject]@{ ref = 'refs/heads/master'; object = [pscustomobject]@{ type = 'commit'; sha = $Script:AuthState.ForkSha } }
      }
      if ($Method -eq 'Get' -and $Uri -like 'https://api.github.com/repos/fork/pkgs/commits/*') {
        $UriText = [string]$Uri
        $ReqSha = $UriText.Substring($UriText.LastIndexOf('/') + 1)
        return [pscustomobject]@{ sha = $ReqSha; commit = [pscustomobject]@{ tree = [pscustomobject]@{ sha = ('3' * 40) } } }
      }
      throw "Unexpected API call: $Method $Uri"
    }
    $Attempts5 = [Collections.Concurrent.ConcurrentDictionary[string, object]]::new([StringComparer]::Ordinal)
    $Client5 = InModuleScope WinGet.Repository.GitHub -Parameters @{ C = $Cred; A = $Attempts5 } {
      param($C, $A)
      [WinGetGitHubRepositoryClient]::new(@{ Owner = 'fork'; Repository = 'pkgs'; Ref = 'master'; ManifestPath = 'manifests'; SyncUpstream = $true; ForceSyncUpstream = $true }, $C, $A)
    }
    try {
      { $Client5.FastForward('master', $Upstream, ('1' * 40), 'master') } | Should -Throw '*Bad credentials*'
      $Script:AuthState.Fail401 = $false
      ($Client5.FastForward('master', $Upstream, ('1' * 40), 'master') 3>$null) | Should -BeExactly 'Reset'
    } finally {
      $Client5.Dispose()
    }
  }

  It 'upgrades cached Merged and unverified Unchanged entries from a non-forced client without repeating POST /merge-upstream' {
    $Script:MixUpstreamSha = '9' * 40
    $Script:MixForkSha = '2' * 40
    $Upstream = @{ Kind = 'GitHub'; RepositoryId = 202; Owner = 'microsoft'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' }
    $Cred = [pscustomobject]@{}
    $Cred | Add-Member ScriptMethod GetToken { ConvertTo-SecureString 'tok' -AsPlainText -Force }

    foreach ($CachedType in @('merge', 'none')) {
      $Script:MixState = @{ MergeType = $CachedType; MergePosts = 0; ForcePatches = 0; ForkSha = $Script:MixForkSha }
      Mock Invoke-GitHubApi {
        param($Uri, $Method, $Token, $Body)
        if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs') {
          return [pscustomobject]@{ id = 101; full_name = 'fork/pkgs'; fork = $true; parent = [pscustomobject]@{ id = 202; full_name = 'microsoft/winget-pkgs'; default_branch = 'master'; owner = [pscustomobject]@{ login = 'microsoft' } } }
        }
        if ($Method -eq 'Post' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/merge-upstream') {
          $Script:MixState.MergePosts++
          return [pscustomobject]@{ base_branch = 'microsoft:master'; merge_type = $Script:MixState.MergeType }
        }
        if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/microsoft/winget-pkgs/git/ref/heads/master') {
          return [pscustomobject]@{ ref = 'refs/heads/master'; object = [pscustomobject]@{ type = 'commit'; sha = $Script:MixUpstreamSha } }
        }
        if ($Method -eq 'Patch' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/git/refs/heads/master') {
          $Script:MixState.ForcePatches++
          $Script:MixState.ForkSha = $Body.sha
          return [pscustomobject]@{ object = [pscustomobject]@{ sha = $Body.sha } }
        }
        if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/git/ref/heads/master') {
          return [pscustomobject]@{ ref = 'refs/heads/master'; object = [pscustomobject]@{ type = 'commit'; sha = $Script:MixState.ForkSha } }
        }
        if ($Method -eq 'Get' -and $Uri -like 'https://api.github.com/repos/fork/pkgs/commits/*') {
          $UriText = [string]$Uri
          $ReqSha = $UriText.Substring($UriText.LastIndexOf('/') + 1)
          return [pscustomobject]@{ sha = $ReqSha; commit = [pscustomobject]@{ tree = [pscustomobject]@{ sha = ('3' * 40) } } }
        }
        throw "Unexpected API call: $Method $Uri"
      }
      $SharedAttempts = [Collections.Concurrent.ConcurrentDictionary[string, object]]::new([StringComparer]::Ordinal)
      $NonForced = InModuleScope WinGet.Repository.GitHub -Parameters @{ C = $Cred; A = $SharedAttempts } {
        param($C, $A)
        [WinGetGitHubRepositoryClient]::new(@{ Owner = 'fork'; Repository = 'pkgs'; Ref = 'master'; ManifestPath = 'manifests'; SyncUpstream = $true }, $C, $A)
      }
      $Forced = InModuleScope WinGet.Repository.GitHub -Parameters @{ C = $Cred; A = $SharedAttempts } {
        param($C, $A)
        [WinGetGitHubRepositoryClient]::new(@{ Owner = 'fork'; Repository = 'pkgs'; Ref = 'master'; ManifestPath = 'manifests'; SyncUpstream = $true; ForceSyncUpstream = $true }, $C, $A)
      }
      try {
        $ExpectedFirst = if ($CachedType -eq 'merge') { 'Merged' } else { 'Unchanged' }
        $NonForced.FastForward('master', $Upstream, ('1' * 40), 'master') | Should -BeExactly $ExpectedFirst
        ($Forced.FastForward('master', $Upstream, ('1' * 40), 'master') 3>$null) | Should -BeExactly 'Reset'
        $Script:MixState.MergePosts | Should -Be 1 -Because "Mixed-policy upgrade for $CachedType must not repeat POST /merge-upstream"
        $Script:MixState.ForcePatches | Should -Be 1
      } finally {
        $NonForced.Dispose()
        $Forced.Dispose()
      }
    }

    # Mixed-policy failure suppression: refusal and transient cooldown on cached Merged/Unchanged must block repeat forced PATCH on subsequent forced writer and reader
    foreach ($FailCase in @(
        @{ Label = 'refusal-merge'; MergeType = 'merge'; PatchMode = '403' }
        @{ Label = 'mismatch-none'; MergeType = 'none'; PatchMode = 'mismatch' }
        @{ Label = 'transient-merge'; MergeType = 'merge'; PatchMode = '503' }
      )) {
      $Script:MixFail = @{ MergeType = $FailCase.MergeType; PatchMode = $FailCase.PatchMode; MergePosts = 0; Patches = 0 }
      Mock Invoke-GitHubApi {
        param($Uri, $Method, $Token, $Body)
        if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs') {
          return [pscustomobject]@{ id = 101; full_name = 'fork/pkgs'; fork = $true; parent = [pscustomobject]@{ id = 202; full_name = 'microsoft/winget-pkgs'; default_branch = 'master'; owner = [pscustomobject]@{ login = 'microsoft' } } }
        }
        if ($Method -eq 'Post' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/merge-upstream') {
          $Script:MixFail.MergePosts++
          return [pscustomobject]@{ base_branch = 'microsoft:master'; merge_type = $Script:MixFail.MergeType }
        }
        if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/microsoft/winget-pkgs/git/ref/heads/master') {
          return [pscustomobject]@{ ref = 'refs/heads/master'; object = [pscustomobject]@{ type = 'commit'; sha = $Script:MixUpstreamSha } }
        }
        if ($Method -eq 'Patch' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/git/refs/heads/master') {
          $Script:MixFail.Patches++
          if ($Script:MixFail.PatchMode -eq '403') {
            $Ex = [InvalidOperationException]::new('Protected branch')
            $Ex.Data['GitHubError'] = @{ StatusCode = 403; Message = 'Protected branch' }
            throw $Ex
          }
          if ($Script:MixFail.PatchMode -eq '503') {
            $Ex = [InvalidOperationException]::new('Service Unavailable')
            $Ex.Data['GitHubError'] = @{ StatusCode = 503; Message = 'Service Unavailable' }
            throw $Ex
          }
          return [pscustomobject]@{ object = [pscustomobject]@{ sha = $Body.sha } }
        }
        if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/git/ref/heads/master') {
          return [pscustomobject]@{ ref = 'refs/heads/master'; object = [pscustomobject]@{ type = 'commit'; sha = $Script:MixForkSha } }
        }
        if ($Method -eq 'Get' -and $Uri -like 'https://api.github.com/repos/fork/pkgs/commits/*') {
          $UriText = [string]$Uri
          $ReqSha = $UriText.Substring($UriText.LastIndexOf('/') + 1)
          return [pscustomobject]@{ sha = $ReqSha; commit = [pscustomobject]@{ tree = [pscustomobject]@{ sha = ('3' * 40) } } }
        }
        if ($Method -eq 'Get' -and $Uri -eq "https://api.github.com/repos/fork/pkgs/git/trees/$('3' * 40)") {
          return [pscustomobject]@{ truncated = $false; tree = @([pscustomobject]@{ path = 'manifests'; type = 'tree'; sha = ('5' * 40); mode = '040000' }) }
        }
        if ($Method -eq 'Get' -and $Uri -like 'https://api.github.com/repos/fork/pkgs/git/trees/*') {
          return [pscustomobject]@{ truncated = $false; tree = @() }
        }
        throw "Unexpected API call: $Method $Uri"
      }
      $SharedFailAttempts = [Collections.Concurrent.ConcurrentDictionary[string, object]]::new([StringComparer]::Ordinal)
      $NonForced2 = InModuleScope WinGet.Repository.GitHub -Parameters @{ C = $Cred; A = $SharedFailAttempts } {
        param($C, $A)
        [WinGetGitHubRepositoryClient]::new(@{ Owner = 'fork'; Repository = 'pkgs'; Ref = 'master'; ManifestPath = 'manifests'; SyncUpstream = $true }, $C, $A)
      }
      $Forced2 = InModuleScope WinGet.Repository.GitHub -Parameters @{ C = $Cred; A = $SharedFailAttempts } {
        param($C, $A)
        [WinGetGitHubRepositoryClient]::new(@{ Owner = 'fork'; Repository = 'pkgs'; Ref = 'master'; ManifestPath = 'manifests'; SyncUpstream = $true; ForceSyncUpstream = $true }, $C, $A)
      }
      $ForcedReader2 = InModuleScope WinGet.Repository.GitHub -Parameters @{ Cl = $Forced2 } { param($Cl) [WinGetGitHubRepositoryReader]::new($Cl) }
      try {
        $null = $NonForced2.FastForward('master', $Upstream, ('1' * 40), 'master')
        ($Forced2.FastForward('master', $Upstream, ('1' * 40), 'master') 3>$null) | Should -BeExactly 'Skipped' -Because $FailCase.Label
        $Forced2.FastForward('master', $Upstream, ('1' * 40), 'master') | Should -BeExactly 'Skipped' -Because $FailCase.Label
        ($ForcedReader2.GetVersions('Acme.App', @{ AllowUpstreamSync = $true })).Status | Should -BeExactly 'PackageNotFound' -Because $FailCase.Label
        $Script:MixFail.MergePosts | Should -Be 1 -Because $FailCase.Label
        $Script:MixFail.Patches | Should -Be 1 -Because "$($FailCase.Label) must suppress repeat forced PATCH across writer and reader"
      } finally {
        $NonForced2.Dispose()
        $Forced2.Dispose()
      }
    }

    # Cached unexpected base_branch from a non-forced reader must block forced writer from falling through to PATCH
    $Script:MixWrongBbPatches = 0
    Mock Invoke-GitHubApi {
      param($Uri, $Method)
      if ($Method -eq 'Patch') { $Script:MixWrongBbPatches++; throw "Unexpected PATCH: $Uri" }
      if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs') {
        return [pscustomobject]@{ id = 101; full_name = 'fork/pkgs'; fork = $true; parent = [pscustomobject]@{ id = 202; full_name = 'microsoft/winget-pkgs'; default_branch = 'master'; owner = [pscustomobject]@{ login = 'microsoft' } } }
      }
      if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/git/ref/heads/master') {
        return [pscustomobject]@{ ref = 'refs/heads/master'; object = [pscustomobject]@{ type = 'commit'; sha = $Script:MixForkSha } }
      }
      if ($Method -eq 'Post' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/merge-upstream') {
        return [pscustomobject]@{ base_branch = 'microsoft:wrong-branch'; merge_type = 'merge' }
      }
      if ($Method -eq 'Get' -and $Uri -like 'https://api.github.com/repos/fork/pkgs/commits/*') {
        return [pscustomobject]@{ sha = $Script:MixForkSha; commit = [pscustomobject]@{ tree = [pscustomobject]@{ sha = ('3' * 40) } } }
      }
      if ($Method -eq 'Get' -and $Uri -eq "https://api.github.com/repos/fork/pkgs/git/trees/$('3' * 40)") {
        return [pscustomobject]@{ truncated = $false; tree = @([pscustomobject]@{ path = 'manifests'; type = 'tree'; sha = ('5' * 40); mode = '040000' }) }
      }
      if ($Method -eq 'Get' -and $Uri -like 'https://api.github.com/repos/fork/pkgs/git/trees/*') {
        return [pscustomobject]@{ truncated = $false; tree = @() }
      }
      throw "Unexpected API call: $Method $Uri"
    }
    $SharedWrongAttempts = [Collections.Concurrent.ConcurrentDictionary[string, object]]::new([StringComparer]::Ordinal)
    $NonForcedReaderClient = InModuleScope WinGet.Repository.GitHub -Parameters @{ C = $Cred; A = $SharedWrongAttempts } {
      param($C, $A)
      [WinGetGitHubRepositoryClient]::new(@{ Owner = 'fork'; Repository = 'pkgs'; Ref = 'master'; ManifestPath = 'manifests'; SyncUpstream = $true }, $C, $A)
    }
    $NonForcedReader = InModuleScope WinGet.Repository.GitHub -Parameters @{ Cl = $NonForcedReaderClient } { param($Cl) [WinGetGitHubRepositoryReader]::new($Cl) }
    $ForcedWriterClient = InModuleScope WinGet.Repository.GitHub -Parameters @{ C = $Cred; A = $SharedWrongAttempts } {
      param($C, $A)
      [WinGetGitHubRepositoryClient]::new(@{ Owner = 'fork'; Repository = 'pkgs'; Ref = 'master'; ManifestPath = 'manifests'; SyncUpstream = $true; ForceSyncUpstream = $true }, $C, $A)
    }
    try {
      ($NonForcedReader.GetVersions('Acme.App', @{ AllowUpstreamSync = $true })).Status | Should -BeExactly 'PackageNotFound'
      $ForcedWriterClient.FastForward('master', $Upstream, ('1' * 40), 'master') | Should -BeExactly 'Skipped'
      $Script:MixWrongBbPatches | Should -Be 0
    } finally {
      $NonForcedReaderClient.Dispose()
      $ForcedWriterClient.Dispose()
    }
  }

  It 'serializes concurrent manifests and fonts force-enabled clients under the shared monitor to one merge and one forced reset' {
    $Events = [Collections.Concurrent.ConcurrentQueue[string]]::new()
    $Storage = [hashtable]::Synchronized(@{})
    $StoreRoot = (Resolve-Path (Join-Path $PSScriptRoot '../../..')).ProviderPath
    $CoreRoot = & (Join-Path $StoreRoot 'Utilities/Resolve-CoreCheckout.ps1')
    $Jobs = @(foreach ($ManifestRoot in @('manifests', 'fonts')) {
        Start-ThreadJob -ScriptBlock {
          $ErrorActionPreference = 'Stop'
          $Global:DumplingsStorage = $using:Storage
          $Global:DumplingsForceSyncEvents = $using:Events
          Import-Module (Join-Path $using:CoreRoot 'Libraries/Synchronization.psm1') -Global
          $null = . (Join-Path $using:StoreRoot 'Plugins/Data.Versioning/Initialize.ps1')
          Import-Module (Join-Path $using:StoreRoot 'Plugins/WinGet.Repository/Libraries/WinGet/WinGetGitHubRepo.psm1') -Global
          Import-Module (Join-Path $using:StoreRoot 'Plugins/WinGet.Repository.GitHub/WinGet.Repository.GitHub.psm1') -Global
          function global:Invoke-GitHubApi {
            [CmdletBinding()]
            param($Uri, $Method, $Token, $Body, $MaximumRetryCount)
            if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs') {
              return [pscustomobject]@{ id = 101; full_name = 'fork/pkgs'; fork = $true; parent = [pscustomobject]@{ id = 202; full_name = 'microsoft/winget-pkgs'; default_branch = 'master'; owner = [pscustomobject]@{ login = 'microsoft' } } }
            }
            if ($Method -eq 'Post' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/merge-upstream') {
              $Global:DumplingsForceSyncEvents.Enqueue('merge')
              Start-Sleep -Milliseconds 150
              $Ex = [InvalidOperationException]::new('Merge conflict')
              $Ex.Data['GitHubError'] = @{ StatusCode = 409; Message = 'Merge conflict' }
              throw $Ex
            }
            if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/microsoft/winget-pkgs/git/ref/heads/master') {
              return [pscustomobject]@{ ref = 'refs/heads/master'; object = [pscustomobject]@{ type = 'commit'; sha = ('9' * 40) } }
            }
            if ($Method -eq 'Patch' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/git/refs/heads/master') {
              $Global:DumplingsForceSyncEvents.Enqueue("patch:$($Body.force):$($Body.sha)")
              Start-Sleep -Milliseconds 150
              return [pscustomobject]@{ object = [pscustomobject]@{ sha = $Body.sha } }
            }
            if ($Method -eq 'Get' -and $Uri -eq 'https://api.github.com/repos/fork/pkgs/git/ref/heads/master') {
              return [pscustomobject]@{ ref = 'refs/heads/master'; object = [pscustomobject]@{ type = 'commit'; sha = ('9' * 40) } }
            }
            if ($Method -eq 'Get' -and $Uri -like 'https://api.github.com/repos/fork/pkgs/commits/*') {
              return [pscustomobject]@{ sha = ('9' * 40); commit = [pscustomobject]@{ tree = [pscustomobject]@{ sha = ('3' * 40) } } }
            }
            throw "Unexpected API call: $Method $Uri"
          }
          $Cred = [pscustomobject]@{}
          $Cred | Add-Member ScriptMethod GetToken { ConvertTo-SecureString 'tok' -AsPlainText -Force }
          $Key = '__DumplingsWinGetForkSync'
          $Attempts = Use-Monitor -InputObject $Global:DumplingsStorage.SyncRoot -ScriptBlock {
            if (-not $Global:DumplingsStorage.ContainsKey($Key)) {
              $Global:DumplingsStorage[$Key] = [Collections.Concurrent.ConcurrentDictionary[string, object]]::new([StringComparer]::Ordinal)
            }
            $Global:DumplingsStorage[$Key]
          }
          $Client = & (Get-Module WinGet.Repository.GitHub) {
            param($c, $a, $m)
            [WinGetGitHubRepositoryClient]::new(@{ Owner = 'fork'; Repository = 'pkgs'; Ref = 'master'; ManifestPath = $m; SyncUpstream = $true; ForceSyncUpstream = $true }, $c, $a)
          } $Cred $Attempts $using:ManifestRoot
          try {
            $Upstream = @{ Kind = 'GitHub'; RepositoryId = 202; Owner = 'microsoft'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = $using:ManifestRoot }
            $Client.FastForward('master', $Upstream, ('1' * 40), 'master') 3>$null
          } finally {
            $Client.Dispose()
          }
        }
      })
    try {
      $null = $Jobs | Wait-Job -Timeout 30
      $Jobs.State | Should -Be @('Completed', 'Completed')
      @($Jobs | Receive-Job -ErrorAction Stop) | Should -Be @('Reset', 'Reset')
      $Events.ToArray() | Should -Be @('merge', "patch:True:$('9' * 40)")
    } finally {
      $Jobs | Remove-Job -Force
    }
  }
}
