#Requires -Version 7.6
# SPDX-License-Identifier: Apache-2.0

Describe 'GitHub repository publication policy backend' -Tag 'Unit' {
  BeforeAll {
    $Store = (Resolve-Path (Join-Path $PSScriptRoot '../../..')).ProviderPath
    $Core = & (Join-Path $Store 'Utilities/Resolve-CoreCheckout.ps1')
    Import-Module powershell-yaml -RequiredVersion 0.4.12 -Global
    Import-Module (Join-Path $Core 'Libraries/PluginStore.psm1') -Global
    $Preset = Join-Path $TestDrive 'Preset.yaml'
    $StorePath = [IO.Path]::GetRelativePath($TestDrive, $Store).Replace("'", "''")
    @"
- id: builtin
  name: core:plugin-store
  config:
    path: '$StorePath'
- id: credential
  name: Credentials.Token
  config:
    Backend: Environment
    EnvironmentVariable: DUMPLINGS_TEST_POLICY_TOKEN
- id: remote
  name: WinGet.Repository.GitHub
  config:
    Owner: catalog-owner
    Repository: catalog
    Ref: main
    ManifestPath: fonts
  bind:
    credential.token: credential
"@ | Set-Content -LiteralPath $Preset
    $PolicyPlan = Get-DumplingsPluginLoadPlan -Path $Preset
    foreach ($Plugin in $PolicyPlan.Entries) {
      foreach ($Module in $Plugin.Modules) { Import-Module $Module -Global -ErrorAction Stop }
      if ($Plugin.Initialize) { $null = . $Plugin.Initialize }
    }
    $Script:BaseRevision = '1' * 40
    $Script:HeadRevision = '2' * 40
    $Script:AdvancedRevision = '3' * 40
    $Script:BaseEndpoint = 'https://api.github.com/repos/catalog-owner/catalog'
    $Script:ForkEndpoint = 'https://api.github.com/repos/other-owner/catalog'
    $Script:ManifestDirectory = 'fonts/a/ABC/ABC/2.0'
    $Common = "PackageIdentifier: ABC.ABC`nPackageVersion: '2.0'`nManifestVersion: 1.12.0`n"
    $Script:Fixture = [ordered]@{
      'ABC.ABC.yaml'              = $Common + "DefaultLocale: en-US`nManifestType: version"
      'ABC.ABC.installer.yaml'    = $Common + @"
InstallerType: exe
Installers:
- Architecture: x64
  InstallerUrl: https://example.com/install.exe
  InstallerSha256: $('0' * 64)
ManifestType: installer
"@
      'ABC.ABC.locale.en-US.yaml' = $Common + @"
PackageLocale: en-US
PackageName: Example
Publisher: Example
License: Freeware
ShortDescription: Offline fixture
ManifestType: defaultLocale
"@
      'ABC.ABC.locale.zh-CN.yaml' = $Common + "PackageLocale: zh-CN`nShortDescription: Example`nManifestType: locale"
    }
  }

  BeforeEach {
    $PreviousToken = $env:DUMPLINGS_TEST_POLICY_TOKEN
    $env:DUMPLINGS_TEST_POLICY_TOKEN = 'bound-policy-test-token'
    $Script:PolicyServer = @{
      PRBaseId = 7; ForkId = 23; BaseRef = 'main'; PullReads = 0
      Count = 101; ReturnedCount = 101; Duplicate = $false; MoveHead = $false
      CallerTitle = 'Original'; State = 'open'; IncompleteSearch = $false
      SearchTotal = 3; SearchItems = 3; WrongRevision = $false; IncompleteDocuments = $false
      BranchRevision = $Script:BaseRevision
      AllowAuthorToken = $false
      RecordedCalls = [Collections.Generic.List[object]]::new()
    }
    Mock -ModuleName Network.GitHub Initialize-GitHubApiRequest { throw 'Real GitHub transport is disabled in policy backend tests.' }
    Mock Invoke-GitHubApi {
      if ($Token -isnot [securestring]) {
        throw 'The explicit policy credential was not supplied.'
      }
      $Plain = [System.Net.NetworkCredential]::new('', $Token).Password
      $AllowedToken = ($Plain -ceq 'bound-policy-test-token') -or ($Script:PolicyServer.AllowAuthorToken -and $Plain -ceq 'author-override-test-token')
      if (-not $AllowedToken) {
        throw 'The explicit policy credential was not supplied.'
      }
      $S = $Script:PolicyServer
      $S.RecordedCalls.Add(@{ Method = [string]$Method; Path = $Uri.AbsolutePath; Uri = $Uri.AbsoluteUri; Token = $Plain; Body = $Body })
      $Base = $Script:BaseEndpoint
      $Fork = $Script:ForkEndpoint
      $Address = [string]$Uri
      if ($Address -ceq 'https://api.github.com/user') {
        if ($Plain -ceq 'author-override-test-token') { return @{ login = 'author-user'; id = 222 } }
        return @{ login = 'credential-user'; id = 111 }
      }
      if ($Address -like 'https://api.github.com/search/issues?*') {
        $Items = @(foreach ($I in 1..$S.SearchItems) {
            @{ number = $I; state = 'open'; pull_request = @{ url = 'unused' } }
          })
        return @{ incomplete_results = $S.IncompleteSearch; total_count = $S.SearchTotal; items = $Items }
      }
      if ($Address -ceq $Base) { return @{ id = 7; full_name = 'catalog-owner/catalog' } }
      if ($Address -ceq $Fork) { return @{ id = $S.ForkId; full_name = 'other-owner/catalog' } }
      if ($Address -ceq "$Base/git/ref/heads/main") {
        return @{ ref = 'refs/heads/main'; object = @{ type = 'commit'; sha = $S.BranchRevision } }
      }
      if ($Address -ceq "$Base/commits/$($Script:AdvancedRevision)") {
        return @{ sha = $Script:AdvancedRevision; commit = @{ tree = @{ sha = ('9' * 40) } } }
      }
      if ($Address -ceq "$Base/git/trees/$('9' * 40)") { return @{ truncated = $false; tree = @() } }
      if ($Address -ceq "$Base/pulls/42") {
        if ($Method -eq 'Patch') {
          if ($Body.ContainsKey('state')) { $S.State = $Body.state }
          if ($Body.ContainsKey('title')) { $S.CallerTitle = $Body.title }
        } else { $S.PullReads++ }
        return @{
          number = 42; state = $S.State; title = $S.CallerTitle; changed_files = $S.Count
          base = @{ repo = @{ id = $S.PRBaseId }; ref = $S.BaseRef; sha = $Script:BaseRevision }
          head = @{
            repo = @{ id = 23; full_name = 'other-owner/catalog'; url = 'https://example.com/not-a-repository' }
            ref  = 'topic'
            sha  = $S.MoveHead -and $S.PullReads -gt 1 ? ('9' * 40) : $Script:HeadRevision
          }
        }
      }
      if ($Address -match '^https://api\.github\.com/repos/catalog-owner/catalog/pulls/42/files\?per_page=100&page=(\d+)$') {
        $Offset = 100 * ([int]$Matches[1] - 1)
        $Count = [Math]::Min(100, $S.ReturnedCount - $Offset)
        if ($Count -le 0) { return , @() }
        $Items = @(for ($I = $Offset; $I -lt $Offset + $Count; $I++) {
            $Number = ($S.Duplicate -and $I -eq 100) ? 0 : $I
            @{ filename = "fonts/entry-$Number.yaml"; status = 'added' }
          })
        return , $Items
      }
      if ($Address -ceq "$Base/commits/$($Script:BaseRevision)" -or $Address -ceq "$Fork/commits/$($Script:HeadRevision)") {
        $Revision = $Address.Split('/')[-1]
        if ($S.WrongRevision) { $Revision = '8' * 40 }
        return @{ sha = $Revision; commit = @{ tree = @{ sha = ('a' * 40) } } }
      }
      if ($Address -match '/git/trees/([a-f]{40})$') {
        $Names = @('fonts', 'a', 'ABC', 'ABC', '2.0')
        $Levels = 'abcdef'
        $Depth = $Levels.IndexOf($Matches[1][0])
        if ($Depth -lt 5) {
          $Entries = @(@{ path = $Names[$Depth]; type = 'tree'; mode = '040000'; sha = ([string]$Levels[$Depth + 1] * 40) })
        } else {
          $Index = 0
          $Entries = @(foreach ($Name in $Script:Fixture.get_Keys()) {
              if (!$S.IncompleteDocuments -or $Name -cne 'ABC.ABC.installer.yaml') {
                @{ path = $Name; type = 'blob'; mode = '100644'; sha = ([string]$Index * 40) }
              }
              $Index++
            }
            @{ path = 'ABC.ABC.ABC.yaml'; type = 'blob'; mode = '100644'; sha = ('9' * 40) })
        }
        return @{ truncated = $false; tree = $Entries }
      }
      if ($Address -match '/git/blobs/([0-3])\1{39}$') {
        $Name = @($Script:Fixture.get_Keys())[[int]$Matches[1]]
        return @{ encoding = 'base64'; content = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Script:Fixture[$Name])) }
      }
      throw "Unexpected policy API request: $Method $Uri"
    }
    $PolicyRuntime = . (Join-Path $Core 'Libraries/Import-DumplingsPluginLoadPlan.ps1') -Plan $PolicyPlan -PassThru
    $Writer = $PolicyRuntime.Runtime.Registry.Resolve('winget.repository.write', 'remote')
    $Pulls = $PolicyRuntime.Runtime.Registry.Resolve('winget.repository.pull-request', 'remote')
  }

  AfterEach {
    if ($PolicyRuntime.Runtime) { $PolicyRuntime.Runtime.Dispose() }
    $env:DUMPLINGS_TEST_POLICY_TOKEN = $PreviousToken
    Should -Invoke -ModuleName Network.GitHub Initialize-GitHubApiRequest -Times 0 -Exactly
  }

  It 'reports the bound account, independently of the repository owner' {
    $User = $Pulls.GetAuthenticatedUser()
    $User.login | Should -BeExactly 'credential-user'
    $User.id | Should -Be 111
  }

  It 'returns bounded open search hints with optional version terms' {
    $Pulls.FindPackagePullRequests('ABC.ABC', $null, 3).number | Should -Be @(1, 2, 3)
    $Script:PolicyServer.SearchItems = 2
    $Pulls.FindPackagePullRequests('ABC.ABC', '2.0', 2).number | Should -Be @(1, 2)
    Should -Invoke Invoke-GitHubApi -Times 1 -Exactly -ParameterFilter {
      $Decoded = [Uri]::UnescapeDataString([string]$Uri)
      $Decoded.Contains('repo:catalog-owner/catalog is:pr is:open in:title "ABC.ABC"') -and $Decoded.Contains('"2.0"&per_page=2')
    }
  }

  It 'rejects incomplete or unexpectedly short search results' {
    $Script:PolicyServer.IncompleteSearch = $true
    { $Pulls.FindPackagePullRequests('ABC.ABC', $null, 3) } | Should -Throw '*incomplete*'
    $Script:PolicyServer.IncompleteSearch = $false
    $Script:PolicyServer.SearchItems = 2
    { $Pulls.FindPackagePullRequests('ABC.ABC', $null, 3) } | Should -Throw '*incomplete*'
    { $Pulls.FindPackagePullRequests('ABC.ABC', $null, 101) } | Should -Throw '*between 1 and 100*'
  }

  It 'rejects a PR not belonging to the bound repository before reading files or patching' {
    $Script:PolicyServer.PRBaseId = 8
    { $Pulls.GetPullRequest(42) } | Should -Throw '*configured repository*'
    { $Pulls.GetPullRequestFiles(42) } | Should -Throw '*configured repository*'
    { $Pulls.ClosePullRequest(42) } | Should -Throw '*configured repository*'
    { $Pulls.SetPullRequestTitle(42, 'New') } | Should -Throw '*configured repository*'
    Should -Invoke Invoke-GitHubApi -Times 0 -Exactly -ParameterFilter { $Method -eq 'Patch' -or $Uri.AbsolutePath -like '*/files' }
  }

  It 'reads all pages and allows exactly 3000 verified files' -TestCases @(
    @{ Count = 0; Pages = 1 }
    @{ Count = 1; Pages = 1 }
    @{ Count = 101; Pages = 2 }
    @{ Count = 3000; Pages = 30 }
  ) {
    param($Count, $Pages)
    $Script:PolicyServer.Count = $Script:PolicyServer.ReturnedCount = $Count
    $Pulls.GetPullRequestFiles(42).Count | Should -Be $Count
    Should -Invoke Invoke-GitHubApi -Times $Pages -Exactly -ParameterFilter { $Uri.AbsolutePath -like '*/files' }
  }

  It 'does not return partial, over-limit, duplicate or moving file lists' -TestCases @(
    @{ Settings = @{ ReturnedCount = 100 }; ExpectedError = '*incomplete*' }
    @{ Settings = @{ Count = 3001 }; ExpectedError = '*3,000-file limit*' }
    @{ Settings = @{ Duplicate = $true }; ExpectedError = '*repeated file*' }
    @{ Settings = @{ MoveHead = $true }; ExpectedError = '*changed while reading*' }
  ) {
    param($Settings, $ExpectedError)
    foreach ($Pair in $Settings.GetEnumerator()) { $Script:PolicyServer[$Pair.Key] = $Pair.Value }
    { $Pulls.GetPullRequestFiles(42) } | Should -Throw $ExpectedError
  }

  It 'reads the fork at the captured commit and records base and head provenance' {
    $Result = $Pulls.ReadPullRequestManifests(42, 'ABC.ABC', '2.0')
    $Result.Status | Should -Be 'Found'
    $Result.Documents.Version | Should -BeExactly $Script:Fixture['ABC.ABC.yaml']
    $Result.Provenance.Revision | Should -BeExactly $Script:HeadRevision
    $Result.Provenance.Identity.RepositoryId | Should -Be 23
    $Result.Provenance.BaseRepositoryId | Should -Be 7
    $Result.Provenance.BaseRef | Should -BeExactly 'main'
    $Result.Provenance.BaseSha | Should -BeExactly $Script:BaseRevision
    $Result.Provenance.HeadRef | Should -BeExactly 'topic'
    $Result.Provenance.HeadSha | Should -BeExactly $Script:HeadRevision
    $Result.Provenance.ManifestPath | Should -BeExactly 'fonts'
    Should -Invoke Invoke-GitHubApi -Times 0 -Exactly -ParameterFilter { $Uri.AbsolutePath -like '*/commits/topic' -or $Uri.Host -ne 'api.github.com' }
    $Pulls.GetAuthenticatedUser().id | Should -Be 111
  }

  It 'rejects a replaced fork or a mismatched commit' {
    $Script:PolicyServer.ForkId = 24
    { $Pulls.ReadPullRequestManifests(42, 'ABC.ABC', '2.0') } | Should -Throw '*captured identity*'
    $Script:PolicyServer.ForkId = 23
    $Script:PolicyServer.WrongRevision = $true
    { $Pulls.ReadPullRequestManifests(42, 'ABC.ABC', '2.0') } | Should -Throw '*requested manifest revision*'
  }

  It 'returns only exact paths of a complete pinned set, including all locales' {
    $Expected = @($Script:Fixture.get_Keys() | ForEach-Object { "$Script:ManifestDirectory/$_" })
    foreach ($Service in @($Writer, $Pulls)) {
      $Service.ReadManifestsAt('ABC.ABC', '2.0', $Script:BaseRevision).Provenance.Revision | Should -BeExactly $Script:BaseRevision
      $Service.ReadVersionFiles('ABC.ABC', '2.0', $Script:BaseRevision) | Should -BeExactly $Expected
      { $Service.ReadVersionFiles('ABC.ABC', '2.0', 'main') } | Should -Throw '*full Git object SHA*'
    }
    $Script:PolicyServer.IncompleteDocuments = $true
    { $Writer.ReadVersionFiles('ABC.ABC', '2.0', $Script:BaseRevision) } | Should -Throw '*must contain exactly one*'
  }

  It 'checks exact additions and absent deletions without writes on either facade' {
    $Name = 'ABC.ABC.yaml'
    $Path = "$Script:ManifestDirectory/$Name"
    $MissingPath = "$Script:ManifestDirectory/missing.yaml"
    foreach ($Service in @($Writer, $Pulls)) {
      $Changes = @{ Additions = @{ $Path = $Script:Fixture[$Name] }; Deletions = @($MissingPath) }
      $Service.IsPlanApplied('main', $Changes) | Should -BeTrue
      $Changes.Additions[$Path] += "`n"
      $Service.IsPlanApplied('main', $Changes) | Should -BeFalse
      $Changes.Additions = @{ $MissingPath = $Script:Fixture[$Name] }
      $Changes.Deletions = @()
      $Service.IsPlanApplied('main', $Changes) | Should -BeFalse
      $Changes.Additions = @{}
      $Changes.Deletions = @($Path)
      $Service.IsPlanApplied('main', $Changes) | Should -BeFalse
    }
    Should -Invoke Invoke-GitHubApi -Times 0 -Exactly -ParameterFilter { $Method -ne 'Get' }
  }

  It 'resolves the current branch again instead of comparing against an old plan revision' {
    $Name = 'ABC.ABC.yaml'
    $Changes = @{ Additions = @{ "$Script:ManifestDirectory/$Name" = $Script:Fixture[$Name] }; BaseSha = $Script:BaseRevision }
    $Pulls.IsPlanApplied('main', $Changes) | Should -BeTrue
    $Script:PolicyServer.BranchRevision = $Script:AdvancedRevision
    $Pulls.IsPlanApplied('main', $Changes) | Should -BeFalse
    Should -Invoke Invoke-GitHubApi -Times 2 -Exactly -ParameterFilter { $Uri.AbsolutePath -like '*/git/ref/heads/main' }
  }

  It 'reports a failed branch comparison instead of treating it as a pending change' {
    $Script:PolicyServer.WrongRevision = $true
    { $Pulls.IsPlanApplied('main', @{ Additions = @{} }) } | Should -Throw '*requested branch commit*'
    Should -Invoke Invoke-GitHubApi -Times 0 -Exactly -ParameterFilter { $Method -ne 'Get' }
  }

  It 'only patches the explicitly requested title or state, with no repeated edits' {
    $Pulls.SetPullRequestTitle(42, 'New title').title | Should -BeExactly 'New title'
    $Pulls.SetPullRequestTitle(42, 'New title').title | Should -BeExactly 'New title'
    $Pulls.ClosePullRequest(42).state | Should -BeExactly 'closed'
    $Pulls.ClosePullRequest(42).state | Should -BeExactly 'closed'
    Should -Invoke Invoke-GitHubApi -Times 1 -Exactly -ParameterFilter {
      $Method -eq 'Patch' -and $Uri.AbsolutePath -eq '/repos/catalog-owner/catalog/pulls/42' -and
      $Body.Count -eq 1 -and $Body.title -ceq 'New title'
    }
    Should -Invoke Invoke-GitHubApi -Times 1 -Exactly -ParameterFilter {
      $Method -eq 'Patch' -and $Uri.AbsolutePath -eq '/repos/catalog-owner/catalog/pulls/42' -and
      $Body.Count -eq 1 -and $Body.state -ceq 'closed'
    }
    Should -Invoke Invoke-GitHubApi -Times 2 -Exactly -ParameterFilter { $Method -eq 'Patch' }
  }

  It 'supports explicit SecureString credentials for GetAuthenticatedUser and SetPullRequestTitle without switching bound reads' {
    $Script:PolicyServer.AllowAuthorToken = $true
    $AuthorToken = ConvertTo-SecureString 'author-override-test-token' -AsPlainText -Force
    try {
      $User = $Pulls.GetAuthenticatedUser($AuthorToken)
      $User.login | Should -BeExactly 'author-user'
      $User.id | Should -Be 222

      $Updated = $Pulls.SetPullRequestTitle(42, 'Author renamed title', $AuthorToken)
      $Updated.title | Should -BeExactly 'Author renamed title'
      # Repeated edit is a no-op using only the normal bound read.
      $Pulls.SetPullRequestTitle(42, 'Author renamed title', $AuthorToken).title | Should -BeExactly 'Author renamed title'

      @($Script:PolicyServer.RecordedCalls | Where-Object {
          $_.Method -eq 'Get' -and $_.Uri -ceq 'https://api.github.com/user' -and $_.Token -ceq 'author-override-test-token'
        }).Count | Should -Be 1
      @($Script:PolicyServer.RecordedCalls | Where-Object {
          $_.Method -eq 'Patch' -and $_.Path -eq '/repos/catalog-owner/catalog/pulls/42' -and
          $_.Body.title -ceq 'Author renamed title' -and $_.Token -ceq 'author-override-test-token'
        }).Count | Should -Be 1
      @($Script:PolicyServer.RecordedCalls | Where-Object {
          $_.Method -eq 'Get' -and $_.Path -eq '/repos/catalog-owner/catalog/pulls/42' -and $_.Token -ceq 'bound-policy-test-token'
        }).Count | Should -Be 2
    } finally {
      $AuthorToken.Dispose()
    }

    $EmptyToken = [securestring]::new()
    try {
      { $Pulls.GetAuthenticatedUser($EmptyToken) } | Should -Throw '*nonempty SecureString*'
      { $Pulls.SetPullRequestTitle(42, 'Other title', $EmptyToken) } | Should -Throw '*nonempty SecureString*'
    } finally {
      $EmptyToken.Dispose()
    }
  }

  It 'parses generic Dictionary authenticated-user responses under StrictMode and rejects array identity fields' {
    $Script:PolicyServer.AllowAuthorToken = $true
    $AuthorToken = ConvertTo-SecureString 'author-override-test-token' -AsPlainText -Force
    try {
      Mock Invoke-GitHubApi {
        $Dict = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
        $Dict['login'] = 'generic-dict-user'
        $Dict['id'] = 333L
        return $Dict
      }
      $User = & {
        Set-StrictMode -Version 3
        $Pulls.GetAuthenticatedUser($AuthorToken)
      }
      $User.login | Should -BeExactly 'generic-dict-user'
      $User.id | Should -Be 333

      Mock Invoke-GitHubApi { @{ login = @('array-user'); id = 444 } }
      { $Pulls.GetAuthenticatedUser($AuthorToken) } | Should -Throw '*authenticated account*'

      Mock Invoke-GitHubApi { @{ login = 'scalar-user'; id = @(444) } }
      { $Pulls.GetAuthenticatedUser($AuthorToken) } | Should -Throw '*authenticated account*'

      Mock Invoke-GitHubApi { @{ login = "bad`nuser"; id = 444 } }
      { $Pulls.GetAuthenticatedUser($AuthorToken) } | Should -Throw '*authenticated account*'
    } finally {
      $AuthorToken.Dispose()
    }
  }

  It 'rejects draft, merged, closed, missing-flag, or author-mismatched PRs before PATCH on guarded SetPullRequestTitle overloads' {
    $Script:PolicyServer.AllowAuthorToken = $true
    $AuthorToken = ConvertTo-SecureString 'author-override-test-token' -AsPlainText -Force
    try {
      # Missing draft/merged flags must be rejected on guarded overloads.
      { $Pulls.SetPullRequestTitle(42, 'Guarded Title', 'author-user') } | Should -Throw '*affirmatively non-draft and unmerged*'
      { $Pulls.SetPullRequestTitle(42, 'Guarded Title', $AuthorToken, 'author-user') } | Should -Throw '*affirmatively non-draft and unmerged*'

      # Author mismatch, draft, merged, closed must all be rejected before PATCH.
      $BadPrCases = @(
        @{ Name = 'draft'; Pull = @{ number = 42; state = 'open'; draft = $true; merged = $false; title = 'Old'; user = @{ login = 'author-user' }; base = @{ repo = @{ id = 7 } } }; Pattern = '*non-draft and unmerged*' }
        @{ Name = 'merged'; Pull = @{ number = 42; state = 'open'; draft = $false; merged = $true; title = 'Old'; user = @{ login = 'author-user' }; base = @{ repo = @{ id = 7 } } }; Pattern = '*non-draft and unmerged*' }
        @{ Name = 'closed'; Pull = @{ number = 42; state = 'closed'; draft = $false; merged = $false; title = 'Old'; user = @{ login = 'author-user' }; base = @{ repo = @{ id = 7 } } }; Pattern = '*not open*' }
        @{ Name = 'boolean state'; Pull = @{ number = 42; state = $true; draft = $false; merged = $false; title = 'Old'; user = @{ login = 'author-user' }; base = @{ repo = @{ id = 7 } } }; Pattern = '*not open*' }
        @{ Name = 'singleton array state'; Pull = @{ number = 42; state = @('open'); draft = $false; merged = $false; title = 'Old'; user = @{ login = 'author-user' }; base = @{ repo = @{ id = 7 } } }; Pattern = '*not open*' }
        @{ Name = 'singleton array user'; Pull = @{ number = 42; state = 'open'; draft = $false; merged = $false; title = 'Old'; user = @(@{ login = 'author-user' }); base = @{ repo = @{ id = 7 } } }; Pattern = '*malformed author identity*'; AlsoUnguarded = $true }
        @{ Name = 'PSCustomObject singleton array user'; Pull = [pscustomobject]@{ number = 42; state = 'open'; draft = $false; merged = $false; title = 'Old'; user = @([pscustomobject]@{ login = 'author-user' }); base = [pscustomobject]@{ repo = [pscustomobject]@{ id = 7 } } }; Pattern = '*malformed author identity*'; AlsoUnguarded = $true }
        @{ Name = 'wrong author'; Pull = @{ number = 42; state = 'open'; draft = $false; merged = $false; title = 'Old'; user = @{ login = 'untrusted' }; base = @{ repo = @{ id = 7 } } }; Pattern = '*no longer matches expected author*' }
      )
      foreach ($Case in $BadPrCases) {
        $Script:BadCasePull = $Case.Pull
        $Script:BadPatchCount = 0
        Mock Invoke-GitHubApi {
          if ($Method -eq 'Patch') { $Script:BadPatchCount++; throw 'PATCH must not be called' }
          if ([string]$Uri -ceq $Script:BaseEndpoint) { return @{ id = 7; full_name = 'catalog-owner/catalog' } }
          return $Script:BadCasePull
        }
        { $Pulls.SetPullRequestTitle(42, 'Guarded Title', 'author-user') } | Should -Throw $Case.Pattern -Because "bot guarded $($Case.Name)"
        { $Pulls.SetPullRequestTitle(42, 'Guarded Title', $AuthorToken, 'author-user') } | Should -Throw $Case.Pattern -Because "author guarded $($Case.Name)"
        if ($Case.AlsoUnguarded) {
          { $Pulls.SetPullRequestTitle(42, 'Unguarded Title') } | Should -Throw $Case.Pattern -Because "bot unguarded $($Case.Name)"
          { $Pulls.SetPullRequestTitle(42, 'Unguarded Title', $AuthorToken) } | Should -Throw $Case.Pattern -Because "author unguarded $($Case.Name)"
        }
        $Script:BadPatchCount | Should -Be 0
      }
    } finally {
      $AuthorToken.Dispose()
    }
  }

  It 'validates CompareBranchFiles for diverged/ahead branches and rejects identical, behind, empty, or truncated comparisons' {
    $HeadSha = '5' * 40
    $BaseSha = '2' * 40
    $Script:CompareResp = $null
    Mock Invoke-GitHubApi { $Script:CompareResp }

    # Diverged with positive ahead_by succeeds (normal for long-running fork PRs)
    $Script:CompareResp = @{
      status            = 'diverged'
      ahead_by          = 11
      behind_by         = 5000
      merge_base_commit = @{ sha = $BaseSha }
      commits           = @(@{ sha = ('1' * 40) }, @{ sha = $HeadSha })
      files             = @(@{ filename = 'manifests/a/App/Pkg/0.158.0/App.Pkg.yaml'; status = 'added' })
    }
    $Res = $Pulls.CompareBranchFiles('master', 'SpecterShell', 'hydor-Newpackage')
    $Res.Status | Should -BeExactly 'diverged'
    $Res.AheadBy | Should -Be 11
    $Res.HeadSha | Should -BeExactly $HeadSha
    $Res.BaseCommitSha | Should -BeExactly $BaseSha
    $Res.Files.Count | Should -Be 1

    # Identical / behind / zero ahead_by / empty files / 300+ files must throw
    foreach ($Bad in @(
        @{ status = 'identical'; ahead_by = 0; merge_base_commit = @{ sha = $BaseSha }; commits = @(@{ sha = $HeadSha }); files = @(@{ filename = 'a.yaml'; status = 'added' }) }
        @{ status = 'behind'; ahead_by = 0; merge_base_commit = @{ sha = $BaseSha }; commits = @(@{ sha = $HeadSha }); files = @(@{ filename = 'a.yaml'; status = 'added' }) }
        @{ status = 'ahead'; ahead_by = 1; merge_base_commit = @{ sha = $BaseSha }; commits = @(); files = @(@{ filename = 'a.yaml'; status = 'added' }) }
        @{ status = 'ahead'; ahead_by = 1; merge_base_commit = @{ sha = $BaseSha }; commits = @(@{ sha = $HeadSha }); files = @() }
        @{ status = 'ahead'; ahead_by = 1; merge_base_commit = @{ sha = $BaseSha }; commits = @(@{ sha = $HeadSha }); files = @(1..300 | ForEach-Object { @{ filename = "f$_.yaml"; status = 'added' } }) }
      )) {
      $Script:CompareResp = $Bad
      { $Pulls.CompareBranchFiles('master', 'SpecterShell', 'hydor-Newpackage') } | Should -Throw
    }
  }

  It 'updates PR bodies idempotently via SetPullRequestBody and single-GET UpdatePullRequestBody while enforcing guards and credentials' {
    $Script:BodyServer = @{
      Pull      = @{
        number = 42; state = 'open'; draft = $false; merged = $false; title = 'Old title'
        body   = "Automated by Dumplings.`r`n ###### Microsoft Reviewers: [Open in CodeFlow](https://microsoft.github.io/open-pr/?codeflow=https://github.com/microsoft/winget-pkgs/pull/42)"
        user   = @{ login = 'author-user' }
        base   = @{ repo = @{ id = 7 } }
      }
      GetCount  = 0
      PatchCalls = [Collections.Generic.List[object]]::new()
    }
    Mock Invoke-GitHubApi {
      param($Uri, $Method, $Body, $Token)
      if ([string]$Uri -ceq $Script:BaseEndpoint) { return @{ id = 7; full_name = 'catalog-owner/catalog' } }
      $TokPlain = if ($null -ne $Token) { [Net.NetworkCredential]::new('', $Token).Password } else { '' }
      if ($Method -eq 'Get') {
        $Script:BodyServer.GetCount++
        return $Script:BodyServer.Pull
      }
      if ($Method -eq 'Patch') {
        $Script:BodyServer.PatchCalls.Add([pscustomobject]@{ Body = $Body; Token = $TokPlain })
        $Script:BodyServer.Pull.body = [string]$Body.body
        return $Script:BodyServer.Pull
      }
      throw "Unexpected API call: $Method $Uri"
    }

    # Single-GET UpdatePullRequestBody preserves the CodeFlow footer present in that fresh GET.
    $Updated = $Pulls.UpdatePullRequestBody(42, {
        param($LiveBody)
        $LiveBody.Replace("Automated by Dumplings.", "Automated by Dumplings.`n`nAdded note")
      })
    $Script:BodyServer.GetCount | Should -Be 1
    $Script:BodyServer.PatchCalls.Count | Should -Be 1
    $Updated.body | Should -Match 'Added note'
    $Updated.body.EndsWith("`n ###### Microsoft Reviewers: [Open in CodeFlow](https://microsoft.github.io/open-pr/?codeflow=https://github.com/microsoft/winget-pkgs/pull/42)", [StringComparison]::Ordinal) | Should -BeTrue

    # Idempotent SetPullRequestBody skips PATCH when normalized body already matches (even with CRLF input).
    $SameWithCrlf = $Updated.body.Replace("`n", "`r`n")
    $null = $Pulls.SetPullRequestBody(42, $SameWithCrlf)
    $Script:BodyServer.PatchCalls.Count | Should -Be 1

    # Explicit SecureString token + author guard succeeds and uses explicit token on PATCH only.
    $AuthorToken = ConvertTo-SecureString 'body-author-token' -AsPlainText -Force
    try {
      $ResAuth = $Pulls.UpdatePullRequestBody(42, { param($b) "$b`nAuthored" }, $AuthorToken, 'author-user')
      $ResAuth.body | Should -BeLike '*Authored'
      $Script:BodyServer.PatchCalls[-1].Token | Should -BeExactly 'body-author-token'
      { $Pulls.UpdatePullRequestBody(42, { param($b) "$b`nX" }, $AuthorToken, 'wrong-user') } | Should -Throw '*no longer matches expected author*'
    } finally { $AuthorToken.Dispose() }

    # Rejects >65536 runes, null transform output, and empty explicit token before PATCH.
    $PatchCountBefore = $Script:BodyServer.PatchCalls.Count
    { $Pulls.SetPullRequestBody(42, ('x' * 65537)) } | Should -Throw '*exceeds maximum allowed length (65536)*'
    { $Pulls.UpdatePullRequestBody(42, { param($b) }) } | Should -Throw '*must return a string*'
    $EmptyTok = [securestring]::new()
    try {
      { $Pulls.SetPullRequestBody(42, 'body', $EmptyTok) } | Should -Throw '*nonempty SecureString*'
      { $Pulls.UpdatePullRequestBody(42, { param($b) $b }, $EmptyTok) } | Should -Throw '*nonempty SecureString*'
    } finally { $EmptyTok.Dispose() }

    # Closed or draft PR is rejected before PATCH.
    $Script:BodyServer.Pull.state = 'closed'
    { $Pulls.SetPullRequestBody(42, 'changed') } | Should -Throw '*not open*body*'
    $Script:BodyServer.Pull.state = 'open'
    $Script:BodyServer.Pull.draft = $true
    { $Pulls.UpdatePullRequestBody(42, { param($b) 'changed' }, 'author-user') } | Should -Throw '*non-draft and unmerged*body*'
    $Script:BodyServer.PatchCalls.Count | Should -Be $PatchCountBefore
  }
}
