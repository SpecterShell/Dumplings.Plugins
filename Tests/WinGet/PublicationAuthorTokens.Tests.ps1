#Requires -Version 7.6
# SPDX-License-Identifier: Apache-2.0

Describe 'WinGet.Publication PR author title credentials (GitHubPullRequestAuthorTokens)' -Tag 'Unit' {
  BeforeAll {
    $PluginsRoot = (Resolve-Path (Join-Path $PSScriptRoot '../..')).ProviderPath
    . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin @('Task.Package')
    Import-Module (Join-Path $PluginsRoot 'Plugins/Credentials.Token/Credentials.Token.psm1') -Global -Force
    Import-Module (Join-Path $PluginsRoot 'Plugins/WinGet.Repository.GitHub/Libraries/WinGet.GitHubBranchTransport.psm1') -Global -Force
    Import-Module (Join-Path $PluginsRoot 'Plugins/WinGet.Repository.GitHub/WinGet.Repository.GitHub.psm1') -Global -Force
    Import-Module (Join-Path $PluginsRoot 'Plugins/WinGet.Publication/WinGet.Publication.psm1') -Force

    function Script:ConvertFrom-TestSecureString {
      param ([Parameter(Mandatory)][securestring]$Secure)
      [System.Net.NetworkCredential]::new('', $Secure).Password
    }

    function Script:New-AuthorTokenPullRequest {
      param (
        [string]$Author = 'SpecterShell',
        [string]$Title = 'New package: Example.Package version 1.5',
        [string]$Version = '1.5',
        [int]$Number = 42,
        [string]$HeadSha = ('b' * 40),
        [string]$HeadBranch = 'example-1.5'
      )
      [pscustomobject]@{
        number        = $Number
        state         = 'open'
        draft         = $false
        merged        = $false
        title         = $Title
        body          = 'Initial body'
        html_url      = "https://github.com/upstream/winget-pkgs/pull/$Number"
        updated_at    = '2026-12-17T00:00:00Z'
        changed_files = 1
        user          = @{ login = $Author }
        base          = @{ ref = 'master'; sha = ('a' * 40); repo = @{ id = 100 } }
        head          = @{ ref = $HeadBranch; sha = $HeadSha; repo = @{ id = 200; full_name = 'SpecterShell/winget-pkgs'; default_branch = 'master' } }
        Files         = @(@{ filename = "manifests/e/Example/Package/$Version/Example.Package.yaml"; status = 'added' })
      }
    }

    function Script:New-AuthorTokenHarness {
      param (
        [string]$Author = 'SpecterShell',
        [string]$InitialTitle = 'New package: Example.Package version 1.5',
        [string]$CandidateVersion = '2.0',
        [bool]$SupportExplicitTokens = $true,
        [hashtable]$UserByToken = @{ 'spectershell-secret-tok-123' = @{ login = 'SpecterShell'; id = 9001 } },
        [scriptblock]$OnGetUserWithToken = $null,
        [scriptblock]$OnSetTitleWithToken = $null,
        [scriptblock]$OnSetTitleDefault = $null
      )

      $Pull = New-AuthorTokenPullRequest -Author $Author -Title $InitialTitle
      $Calls = [Collections.Generic.List[object]]::new()
      $Repo = [pscustomobject]@{
        Pull           = $Pull
        Calls          = $Calls
        UserByToken    = $UserByToken
        CommittedSha   = ('c' * 40)
        OnGetUser      = $OnGetUserWithToken
        OnSetTitleAuth = $OnSetTitleWithToken
        OnSetTitleDef  = $OnSetTitleDefault
      }
      $Repo | Add-Member ScriptMethod GetDescriptor { @{ Kind = 'GitHub'; Owner = 'upstream'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } }
      $Repo | Add-Member ScriptMethod GetIdentity { @{ Kind = 'GitHub'; RepositoryId = 100; Owner = 'upstream'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } }
      $Repo | Add-Member ScriptMethod GetHead { param($Ref) @{ Sha = ('a' * 40); TreeSha = ('a' * 40) } }
      $Repo | Add-Member ScriptMethod GetVersions { param($Id) @{ Status = 'PackageNotFound'; Versions = @(); Provenance = @{ Revision = ('a' * 40) } } }
      $Repo | Add-Member ScriptMethod ReadManifests { param($Id, $Ver, $Snap) @{ Status = 'PackageNotFound' } }
      $Repo | Add-Member ScriptMethod ReadManifestsAt { param($Id, $Ver, $Rev) @{ Status = 'PackageNotFound' } }
      $Repo | Add-Member ScriptMethod GetVersionsAt { param($Id, $Rev) @{ Status = 'PackageNotFound'; Versions = @() } }
      $Repo | Add-Member ScriptMethod ReadVersionFiles { param($Id, $Ver, $Rev) @() }
      $Repo | Add-Member ScriptMethod FindPackagePullRequests { param($Id, $Ver, $Limit, $Strict) @($this.Pull) }
      $Repo | Add-Member ScriptMethod GetPullRequest { param($Num) $this.Pull }
      $Repo | Add-Member ScriptMethod GetPullRequestFiles { param($Num) $this.Pull.Files }
      $Repo | Add-Member ScriptMethod IsPlanApplied { param($Ref, $Changes) $false }
      $Repo | Add-Member ScriptMethod Commit {
        param($Ref, $Sha, $Changes)
        $this.Calls.Add(@{ Kind = 'commit'; Ref = $Ref; ExpectedSha = $Sha })
        $this.Pull.head.sha = $this.CommittedSha
        return $this.CommittedSha
      }
      $Repo | Add-Member ScriptMethod GetPlanCommit { param($Ref, $Changes) $this.CommittedSha }

      if ($SupportExplicitTokens) {
        $Repo | Add-Member ScriptMethod GetAuthenticatedUser {
          param([securestring]$Token = $null)
          if ($null -eq $Token) {
            $this.Calls.Add(@{ Kind = 'user-default' })
            return @{ login = 'spectopo'; id = 1001 }
          }
          $Plain = [System.Net.NetworkCredential]::new('', $Token).Password
          $this.Calls.Add(@{ Kind = 'user-token'; Token = $Plain })
          if ($null -ne $this.OnGetUser) {
            return (& $this.OnGetUser $Plain)
          }
          if ($this.UserByToken.ContainsKey($Plain)) {
            return $this.UserByToken[$Plain]
          }
          throw "GitHub API request GET https://api.github.com/user failed: HTTP 401 Unauthorized (token $Plain)"
        }
        $Repo | Add-Member ScriptMethod SetPullRequestTitle {
          param($Number, $Title, [securestring]$Token = $null)
          if ($null -ne $Token) {
            $Plain = [System.Net.NetworkCredential]::new('', $Token).Password
            $this.Calls.Add(@{ Kind = 'title-token'; Number = $Number; Title = $Title; Token = $Plain })
            if ($null -ne $this.OnSetTitleAuth) {
              return (& $this.OnSetTitleAuth $Number $Title $Plain)
            }
          } else {
            $this.Calls.Add(@{ Kind = 'title-default'; Number = $Number; Title = $Title })
            if ($null -ne $this.OnSetTitleDef) {
              return (& $this.OnSetTitleDef $Number $Title)
            }
          }
          $this.Pull.title = $Title
          return $this.Pull
        }
      } else {
        $Repo | Add-Member ScriptMethod GetAuthenticatedUser {
          $this.Calls.Add(@{ Kind = 'user-default' })
          return @{ login = 'spectopo'; id = 1001 }
        }
        $Repo | Add-Member ScriptMethod SetPullRequestTitle {
          param($Number, $Title)
          $this.Calls.Add(@{ Kind = 'title-default'; Number = $Number; Title = $Title })
          $this.Pull.title = $Title
          return $this.Pull
        }
      }

      $Writer = [pscustomobject]@{ Repo = $Repo }
      $Writer | Add-Member ScriptMethod GetDescriptor { @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } }
      $Writer | Add-Member ScriptMethod GetIdentity { @{ Kind = 'GitHub'; RepositoryId = 200; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } }
      $Writer | Add-Member ScriptMethod Commit { param($Ref, $Sha, $Changes) $this.Repo.Commit($Ref, $Sha, $Changes) }
      $Writer | Add-Member ScriptMethod GetPlanCommit { param($Ref, $Changes) $this.Repo.GetPlanCommit($Ref, $Changes) }
      $Writer | Add-Member ScriptMethod ReadManifestsAt { param($Id, $Ver, $Rev) @{ Status = 'PackageNotFound' } }
      $Writer | Add-Member ScriptMethod GetVersionsAt { param($Id, $Rev) @{ Status = 'PackageNotFound'; Versions = @() } }
      $Writer | Add-Member ScriptMethod ReadVersionFiles { param($Id, $Ver, $Rev) @() }

      $Publication = [pscustomobject]@{
        Id          = 'winget-publication'
        Config      = @{
          Mode            = 'PullRequest'
          BaseRef         = 'master'
          ForkBaseRef     = 'master'
          BlockingAuthors = @('SpecterShell')
          PendingPackage  = @{ Enabled = $true; Action = 'UpdatePullRequest'; TrustedAuthors = @('SpecterShell', 'spectopo'); SearchLimit = 30 }
          ExistingPackage = @{ Action = 'NewPullRequest'; TrustedAuthors = @('SpecterShell', 'spectopo'); SearchLimit = 30 }
        }
        Reader      = $Repo
        Writer      = $Writer
        PullRequest = $Repo
      }

      $Task = [pscustomobject]@{
        Name               = 'Example.Package'
        Config             = @{ WinGetIdentifier = 'Example.Package'; StateFormat = 2 }
        CurrentState       = @{ Version = $CandidateVersion; Installer = @() }
        Path               = $TestDrive
        ScriptPath         = (Join-Path $TestDrive 'Script.ps1')
        TaskData           = $null
        PublicationResults = [Collections.Generic.List[object]]::new()
      }

      $PendingReference = [pscustomobject]@{
        Manifest       = @{ PackageIdentifier = 'Example.Package'; PackageVersion = '1.5' }
        PackageVersion = '1.5'
        PullRequest    = $Pull
        HeadSha        = ('b' * 40)
        RemovedPaths   = @()
        Paths          = @('manifests/e/Example/Package/1.5/Example.Package.yaml')
      }

      return @{
        Repo        = $Repo
        Writer      = $Writer
        Publication = $Publication
        Task        = $Task
        Reference   = $PendingReference
      }
    }
  }

  BeforeEach {
    $Script:HadSecret = Test-Path -LiteralPath 'Variable:Global:DumplingsSecret'
    $Script:PriorSecret = if ($Script:HadSecret) { $Global:DumplingsSecret } else { $null }
    $Script:HadPref = Test-Path -LiteralPath 'Variable:Global:DumplingsPreference'
    $Script:PriorPref = if ($Script:HadPref) { $Global:DumplingsPreference } else { $null }
    $Global:DumplingsPreference = @{ EnableWrite = $true; EnableSubmit = $true }
    $Global:DumplingsSecret = [ordered]@{}

    $Script:SavedData = [ordered]@{}
    Mock Get-DumplingsTaskData -ModuleName WinGet.Publication { $Script:SavedData }
    Mock Save-DumplingsTaskData -ModuleName WinGet.Publication {}
    Mock New-WinGetPublicationManifest -ModuleName WinGet.Publication { @{ PackageIdentifier = 'Example.Package'; PackageVersion = '2.0'; Installers = @() } }
    Mock Get-WinGetManifestValidationResult -ModuleName WinGet.Publication { @{ IsValid = $true } }
    Mock ConvertTo-WinGetManifestYaml -ModuleName WinGet.Publication { @{ Version = "PackageIdentifier: Example.Package`nPackageVersion: '2.0'`n"; Installer = ''; Locale = [ordered]@{} } }
  }

  AfterEach {
    if ($Script:HadSecret) { $Global:DumplingsSecret = $Script:PriorSecret }
    else { Remove-Variable -Name DumplingsSecret -Scope Global -ErrorAction Ignore }
    if ($Script:HadPref) { $Global:DumplingsPreference = $Script:PriorPref }
    else { Remove-Variable -Name DumplingsPreference -Scope Global -ErrorAction Ignore }
  }

  It 'verifies the author token case-insensitively before committing and uses it only for SetPullRequestTitle' {
    $H = New-AuthorTokenHarness -Author 'SpecterShell'
    $Script:ActiveRef = $H.Reference
    Mock Find-WinGetPublicationReference -ModuleName WinGet.Publication { $Script:ActiveRef }
    $Global:DumplingsSecret = [ordered]@{
      GitHubPullRequestAuthorTokens = [ordered]@{
        spectershell = 'spectershell-secret-tok-123'
      }
    }

    $Receipt = Invoke-WinGetManifestPublication -Publication $H.Publication -Task $H.Task
    $Receipt.Status | Should -BeExactly 'UpdatedPullRequest'

    $Sequence = @($H.Repo.Calls | Where-Object { $_.Kind -in 'user-token', 'commit', 'title-token', 'title-default' } | ForEach-Object Kind)
    $Sequence | Should -BeExactly @('user-token', 'commit', 'title-token')

    $TitleCall = @($H.Repo.Calls | Where-Object Kind -EQ 'title-token')[0]
    $TitleCall.Number | Should -Be 42
    $TitleCall.Title | Should -BeExactly 'New package: Example.Package version 2.0'
    $TitleCall.Token | Should -BeExactly 'spectershell-secret-tok-123'
  }

  It 'retains default bot token when author is absent from GitHubPullRequestAuthorTokens' {
    $H = New-AuthorTokenHarness -Author 'spectopo'
    $Script:ActiveRef = $H.Reference
    Mock Find-WinGetPublicationReference -ModuleName WinGet.Publication { $Script:ActiveRef }
    $Global:DumplingsSecret = [ordered]@{
      GitHubPullRequestAuthorTokens = [ordered]@{
        SpecterShell = 'spectershell-secret-tok-123'
      }
    }

    $Receipt = Invoke-WinGetManifestPublication -Publication $H.Publication -Task $H.Task
    $Receipt.Status | Should -BeExactly 'UpdatedPullRequest'
    @($H.Repo.Calls | Where-Object Kind -EQ 'user-token').Count | Should -Be 0
    @($H.Repo.Calls | Where-Object Kind -EQ 'title-default').Count | Should -Be 1
    @($H.Repo.Calls | Where-Object Kind -EQ 'title-token').Count | Should -Be 0
  }

  It 'does not require an author credential when the PR title is already current' {
    $H = New-AuthorTokenHarness -Author 'SpecterShell' -InitialTitle 'New package: Example.Package version 2.0'
    $Script:ActiveRef = $H.Reference
    Mock Find-WinGetPublicationReference -ModuleName WinGet.Publication { $Script:ActiveRef }
    $Global:DumplingsSecret = [ordered]@{
      GitHubPullRequestAuthorTokens = [ordered]@{
        SpecterShell = 'invalid token with spaces'
      }
    }

    $Receipt = Invoke-WinGetManifestPublication -Publication $H.Publication -Task $H.Task
    $Receipt.Status | Should -BeExactly 'UpdatedPullRequest'
    @($H.Repo.Calls | Where-Object Kind -EQ 'commit').Count | Should -Be 1
    @($H.Repo.Calls | Where-Object Kind -EQ 'user-token').Count | Should -Be 0
    @($H.Repo.Calls | Where-Object { $_.Kind -in 'title-default', 'title-token' }).Count | Should -Be 0
  }

  It 'stops before committing when GitHubPullRequestAuthorTokens is malformed, ambiguous, empty, or invalid' {
    $AmbiguousMap = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    $AmbiguousMap['SpecterShell'] = 'spectershell-secret-tok-123'
    $AmbiguousMap['spectershell'] = 'spectershell-secret-tok-456'

    $Cases = @(
      @{ Name = 'explicitly null map'; Value = $null; Pattern = '*must be a mapping*' }
      @{ Name = 'non-dictionary map'; Value = 'not-a-map'; Pattern = '*must be a mapping*' }
      @{ Name = 'whitespace key'; Value = [ordered]@{ ' SpecterShell ' = 'tok' }; Pattern = '*malformed author key*' }
      @{ Name = 'at-prefixed malformed key'; Value = [ordered]@{ '@SpecterShell' = 'tok' }; Pattern = '*malformed author key*' }
      @{ Name = 'ambiguous case-insensitive keys'; Value = $AmbiguousMap; Pattern = '*ambiguous entries*' }
      @{ Name = 'empty token'; Value = [ordered]@{ SpecterShell = '' }; Pattern = '*nonempty token string*' }
      @{ Name = 'whitespace token'; Value = [ordered]@{ SpecterShell = "tok`nline" }; Pattern = '*nonempty token string*' }
      @{ Name = 'non-string token'; Value = [ordered]@{ SpecterShell = 12345 }; Pattern = '*nonempty token string*' }
    )

    foreach ($Case in $Cases) {
      $H = New-AuthorTokenHarness -Author 'SpecterShell'
      $Script:ActiveRef = $H.Reference
      Mock Find-WinGetPublicationReference -ModuleName WinGet.Publication { $Script:ActiveRef }
      $Global:DumplingsSecret = [ordered]@{ GitHubPullRequestAuthorTokens = $Case.Value }

      { Invoke-WinGetManifestPublication -Publication $H.Publication -Task $H.Task } | Should -Throw $Case.Pattern -Because $Case.Name
      @($H.Repo.Calls | Where-Object Kind -EQ 'commit').Count | Should -Be 0 -Because "must not commit for $($Case.Name)"
      @($H.Repo.Calls | Where-Object { $_.Kind -in 'title-default', 'title-token' }).Count | Should -Be 0 -Because "must not fall back to bot for $($Case.Name)"
    }

    # Non-dictionary AND explicitly null $Global:DumplingsSecret must fail closed.
    foreach ($BadRoot in @('not-a-dictionary', $null)) {
      $HBadRoot = New-AuthorTokenHarness -Author 'SpecterShell'
      $Script:ActiveRef = $HBadRoot.Reference
      Mock Find-WinGetPublicationReference -ModuleName WinGet.Publication { $Script:ActiveRef }
      $Global:DumplingsSecret = $BadRoot
      { Invoke-WinGetManifestPublication -Publication $HBadRoot.Publication -Task $HBadRoot.Task } | Should -Throw '*must be a dictionary*'
      @($HBadRoot.Repo.Calls | Where-Object Kind -EQ 'commit').Count | Should -Be 0
    }
  }

  It 'detects case-colliding, exact-duplicate, flow-JSON duplicate, invalid-type, and null YAML maps through Host.Secrets without disclosing secrets' {
    $HostSecretsScript = Join-Path $PluginsRoot 'Plugins/Host.Secrets/Runtime.ps1'
    $LeakSecret = 'ghp_YamlParserLeakTest987654321'
    $SecretCases = @(
      @{ Name = 'case-colliding YAML keys'; Yaml = "GitHubPullRequestAuthorTokens:`n  SpecterShell: first-tok`n  spectershell: second-tok`n"; Pattern = '*ambiguous entries*' }
      @{ Name = 'exact duplicate YAML keys'; Yaml = "GitHubPullRequestAuthorTokens:`n  SpecterShell: first-tok`n  SpecterShell: second-tok`n"; Pattern = '*could not be parsed cleanly*' }
      @{ Name = 'flow-style JSON duplicate keys'; Yaml = '{"GitHubPullRequestAuthorTokens":{"SpecterShell":"first","SpecterShell":"second"}}'; Pattern = '*could not be parsed cleanly*' }
      @{ Name = 'JSON with quoted hash before duplicate keys'; Yaml = '{"note":"#1","GitHubPullRequestAuthorTokens":{"SpecterShell":"first","SpecterShell":"second"}}'; Pattern = '*could not be parsed cleanly*' }
      @{ Name = 'invalid YAML scalar type carrying secret'; Yaml = "GitHubPullRequestAuthorTokens:`n  SpecterShell: !!int $LeakSecret`n"; Pattern = '*could not be parsed cleanly*' }
      @{ Name = 'explicitly null YAML map'; Yaml = "GitHubPullRequestAuthorTokens:`n"; Pattern = '*must be a mapping*' }
    )
    foreach ($Case in $SecretCases) {
      $CaseDir = Join-Path $TestDrive ('sec-' + [guid]::NewGuid().ToString('N'))
      $null = New-Item -Path $CaseDir -ItemType Directory -Force
      Set-Content -LiteralPath (Join-Path $CaseDir 'Secret.yaml') -Value $Case.Yaml -NoNewline
      $Def = . $HostSecretsScript
      $FakeHost = [ordered]@{ RootPath = $CaseDir; Secret = $null }
      $UndoActions = [Collections.Generic.List[scriptblock]]::new()
      $FakeCtx = [pscustomobject]@{ Services = @{ 'core.host' = $FakeHost } }
      $FakeCtx | Add-Member ScriptMethod Effect { param($UndoFactory) $UndoActions.Add((& $UndoFactory)) }.GetNewClosure()
      $FakeCtx | Add-Member ScriptMethod Provide { param($Cap, $Svc) }.GetNewClosure()
      $PrevEnvSec = $env:DUMPLINGS_SECRET
      try {
        Remove-Item Env:\DUMPLINGS_SECRET -ErrorAction Ignore
        & $Def.Apply $FakeCtx @{}
        ($global:Error | Where-Object { [string]$_ -like "*$LeakSecret*" }).Count | Should -Be 0 -Because "parser errors must not retain secrets for $($Case.Name)"
        $H = New-AuthorTokenHarness -Author 'SpecterShell'
        $Script:ActiveRef = $H.Reference
        Mock Find-WinGetPublicationReference -ModuleName WinGet.Publication { $Script:ActiveRef }
        { Invoke-WinGetManifestPublication -Publication $H.Publication -Task $H.Task } | Should -Throw $Case.Pattern -Because $Case.Name
        @($H.Repo.Calls | Where-Object Kind -EQ 'commit').Count | Should -Be 0 -Because "must not commit for $($Case.Name)"
      } finally {
        foreach ($Undo in $UndoActions) { & $Undo }
        if ($null -eq $PrevEnvSec) { Remove-Item Env:\DUMPLINGS_SECRET -ErrorAction Ignore }
        else { $env:DUMPLINGS_SECRET = $PrevEnvSec }
      }
    }
  }

  It 'stops before committing when the author token authenticates as a different account or fails verification without leaking the token' {
    $SecretToken = 'ghp_SensitiveAuthorTokenValue987654321'
    $H1 = New-AuthorTokenHarness -Author 'SpecterShell' -UserByToken @{ $SecretToken = @{ login = 'spectopo'; id = 1001 } }
    $Script:ActiveRef = $H1.Reference
    Mock Find-WinGetPublicationReference -ModuleName WinGet.Publication { $Script:ActiveRef }
    $Global:DumplingsSecret = [ordered]@{ GitHubPullRequestAuthorTokens = [ordered]@{ SpecterShell = $SecretToken } }

    { Invoke-WinGetManifestPublication -Publication $H1.Publication -Task $H1.Task } | Should -Throw "*authenticated as 'spectopo' instead of 'SpecterShell'*"
    @($H1.Repo.Calls | Where-Object Kind -EQ 'commit').Count | Should -Be 0

    $H2 = New-AuthorTokenHarness -Author 'SpecterShell' -UserByToken @{}
    $Script:ActiveRef = $H2.Reference
    $SentinelErr = [Management.Automation.ErrorRecord]::new([InvalidOperationException]::new('preexisting-caller-sentinel'), 'Preexisting', 'NotSpecified', $null)
    $global:Error.Insert(0, $SentinelErr)
    $Caught = $null
    try {
      $null = Invoke-WinGetManifestPublication -Publication $H2.Publication -Task $H2.Task
    } catch {
      $Caught = [string]$_
    }
    $Caught | Should -Not -BeNullOrEmpty
    $Caught | Should -Match 'could not be verified'
    $Caught | Should -Not -Match ([regex]::Escape($SecretToken))
    @($H2.Repo.Calls | Where-Object Kind -EQ 'commit').Count | Should -Be 0
    # Caller's prior error record survives, while no credential-bearing inner error survives in $global:Error.
    ($global:Error | Where-Object { [string]$_ -like "*$SecretToken*" }).Count | Should -Be 0
    ($global:Error | Where-Object { [object]::ReferenceEquals($_, $SentinelErr) }).Count | Should -Be 1

    # Even if a malformed provider echoes the token inside login, mismatch error must not leak it.
    $EchoToken = 'echoed-secret-token-value-777'
    $H3 = New-AuthorTokenHarness -Author 'SpecterShell' -UserByToken @{ $EchoToken = @{ login = $EchoToken; id = 42 } }
    $Script:ActiveRef = $H3.Reference
    $Global:DumplingsSecret = [ordered]@{ GitHubPullRequestAuthorTokens = [ordered]@{ SpecterShell = $EchoToken } }
    $CaughtEcho = $null
    try {
      $null = Invoke-WinGetManifestPublication -Publication $H3.Publication -Task $H3.Task
    } catch {
      $CaughtEcho = [string]$_
    }
    $CaughtEcho | Should -Match 'authenticated as'
    $CaughtEcho | Should -Not -Match ([regex]::Escape($EchoToken))
    @($H3.Repo.Calls | Where-Object Kind -EQ 'commit').Count | Should -Be 0
  }

  It 'fails closed without falling back to bot when the PR provider does not support explicit SecureString author tokens' {
    $H = New-AuthorTokenHarness -Author 'SpecterShell' -SupportExplicitTokens:$false
    $Script:ActiveRef = $H.Reference
    Mock Find-WinGetPublicationReference -ModuleName WinGet.Publication { $Script:ActiveRef }
    $Global:DumplingsSecret = [ordered]@{ GitHubPullRequestAuthorTokens = [ordered]@{ SpecterShell = 'spectershell-secret-tok-123' } }

    { Invoke-WinGetManifestPublication -Publication $H.Publication -Task $H.Task } | Should -Throw '*does not support explicit pull request author credentials*'
    @($H.Repo.Calls | Where-Object Kind -EQ 'commit').Count | Should -Be 0
    @($H.Repo.Calls | Where-Object Kind -EQ 'title-default').Count | Should -Be 0

    # Incompatible 3rd parameter (bool instead of SecureString) AND 4-param PSScriptMethod must be rejected before commit.
    $HBool = New-AuthorTokenHarness -Author 'SpecterShell' -SupportExplicitTokens:$true
    $HBool.Repo | Add-Member ScriptMethod SetPullRequestTitle { param($Number, $Title, [bool]$Notify = $false) $this.Calls.Add(@{ Kind = 'title-bool'; Notify = $Notify }) } -Force
    $Script:ActiveRef = $HBool.Reference
    { Invoke-WinGetManifestPublication -Publication $HBool.Publication -Task $HBool.Task } | Should -Throw '*does not support explicit pull request author credentials*'
    @($HBool.Repo.Calls | Where-Object Kind -EQ 'commit').Count | Should -Be 0
    @($HBool.Repo.Calls | Where-Object Kind -EQ 'title-bool').Count | Should -Be 0

    $HFour = New-AuthorTokenHarness -Author 'SpecterShell' -SupportExplicitTokens:$true
    $HFour.Repo | Add-Member ScriptMethod SetPullRequestTitle { param($Number, $Title, [securestring]$Token, [bool]$Extra) $this.Calls.Add(@{ Kind = 'title-four' }) } -Force
    $Script:ActiveRef = $HFour.Reference
    { Invoke-WinGetManifestPublication -Publication $HFour.Publication -Task $HFour.Task } | Should -Throw '*does not support explicit pull request author credentials*'
    @($HFour.Repo.Calls | Where-Object Kind -EQ 'commit').Count | Should -Be 0
    @($HFour.Repo.Calls | Where-Object Kind -EQ 'title-four').Count | Should -Be 0

    # Malformed array identity fields returned by provider must be rejected before commit.
    $HArray = New-AuthorTokenHarness -Author 'SpecterShell' -UserByToken @{ 'spectershell-secret-tok-123' = @{ login = @('SpecterShell'); id = @(444) } }
    $Script:ActiveRef = $HArray.Reference
    { Invoke-WinGetManifestPublication -Publication $HArray.Publication -Task $HArray.Task } | Should -Throw '*valid authenticated GitHub user*'
    @($HArray.Repo.Calls | Where-Object Kind -EQ 'commit').Count | Should -Be 0

    # Final live PR recheck must reject draft PRs and untrusted authors before committing.
    $HDraft = New-AuthorTokenHarness -Author 'SpecterShell'
    $HDraft.Repo.Pull.draft = $true
    $Script:ActiveRef = $HDraft.Reference
    { Invoke-WinGetManifestPublication -Publication $HDraft.Publication -Task $HDraft.Task } | Should -Throw '*affirmatively non-draft and unmerged*'
    @($HDraft.Repo.Calls | Where-Object Kind -EQ 'commit').Count | Should -Be 0
  }

  It 'retains AwaitingTitle partial-success error and redacts credentials (including Basic auth and internal retry errors) from thrown error and global Error history' {
    $SecretToken = 'ghp_SuperSecretTitlePatchTokenXYZ'
    $BasicEncoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("SpecterShell:$SecretToken"))
    $H = New-AuthorTokenHarness -Author 'SpecterShell' `
      -UserByToken @{ $SecretToken = @{ login = 'SpecterShell'; id = 9001 } } `
      -OnSetTitleWithToken {
        param($Num, $Title, $Tok)
        throw "HTTP 403 Forbidden Authorization: Basic $BasicEncoded Bearer $Tok raw=$Tok"
      }
    $Script:ActiveRef = $H.Reference
    Mock Find-WinGetPublicationReference -ModuleName WinGet.Publication { $Script:ActiveRef }
    $Global:DumplingsSecret = [ordered]@{ GitHubPullRequestAuthorTokens = [ordered]@{ SpecterShell = $SecretToken } }

    $SentinelErr = [Management.Automation.ErrorRecord]::new([InvalidOperationException]::new('preexisting-title-sentinel'), 'PreexistingTitle', 'NotSpecified', $null)
    $global:Error.Insert(0, $SentinelErr)
    $Caught = $null
    try {
      $null = Invoke-WinGetManifestPublication -Publication $H.Publication -Task $H.Task
    } catch {
      $Caught = [string]$_
    }
    $Caught | Should -Match 'reached PR #42.*title could not be updated'
    $Caught | Should -Match '\[REDACTED\]'
    $Caught | Should -Not -Match ([regex]::Escape($SecretToken))
    $Caught | Should -Not -Match ([regex]::Escape($BasicEncoded))
    ($global:Error | Where-Object { [string]$_ -like "*$SecretToken*" -or [string]$_ -like "*$BasicEncoded*" }).Count | Should -Be 0
    ($global:Error | Where-Object { [object]::ReferenceEquals($_, $SentinelErr) }).Count | Should -Be 1
    $Saved = @($Script:SavedData.Publications.Values)[0]
    $Saved.Status | Should -BeExactly 'AwaitingTitle'

    # Internally caught retry errors during successful verification/title edit must also be scrubbed from $global:Error.
    $RetrySecret = 'ghp_InternalRetrySecretValue555'
    $HRetry = New-AuthorTokenHarness -Author 'SpecterShell' `
      -OnGetUserWithToken {
        param($Tok)
        try { throw "transient error carrying $Tok" } catch { $null = $_ }
        return @{ login = 'SpecterShell'; id = 9001 }
      } `
      -OnSetTitleWithToken {
        param($Num, $Title, $Tok)
        try { throw "transient patch error carrying $Tok" } catch { $null = $_ }
        return @{ number = $Num; title = $Title }
      }
    $Script:ActiveRef = $HRetry.Reference
    $Global:DumplingsSecret = [ordered]@{ GitHubPullRequestAuthorTokens = [ordered]@{ SpecterShell = $RetrySecret } }
    $ReceiptRetry = Invoke-WinGetManifestPublication -Publication $HRetry.Publication -Task $HRetry.Task
    $ReceiptRetry.Status | Should -BeExactly 'UpdatedPullRequest'
    ($global:Error | Where-Object { [string]$_ -like "*$RetrySecret*" }).Count | Should -Be 0
    ($global:Error | Where-Object { [object]::ReferenceEquals($_, $SentinelErr) }).Count | Should -Be 1

    # Default bot-token title path must also scrub newly pushed credential errors from $global:Error on both failure and internal retry.
    $BotBasic = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('spectopo:bot-secret-xyz'))
    $HBotErr = New-AuthorTokenHarness -Author 'spectopo' -OnSetTitleDefault {
      param($Num, $Title)
      throw "HTTP 500 Authorization: Basic $BotBasic"
    }
    $Script:ActiveRef = $HBotErr.Reference
    $Global:DumplingsSecret = [ordered]@{}
    $CaughtBot = $null
    try { $null = Invoke-WinGetManifestPublication -Publication $HBotErr.Publication -Task $HBotErr.Task } catch { $CaughtBot = [string]$_ }
    $CaughtBot | Should -Not -Match ([regex]::Escape($BotBasic))
    ($global:Error | Where-Object { [string]$_ -like "*$BotBasic*" }).Count | Should -Be 0
    ($global:Error | Where-Object { [object]::ReferenceEquals($_, $SentinelErr) }).Count | Should -Be 1
  }

  It 'uses the verified author token during Resume-DumplingsTaskPublicationPlan for both Prepared and AwaitingTitle plans' {
    $SecretToken = 'spectershell-secret-tok-123'
    $Global:DumplingsSecret = [ordered]@{ GitHubPullRequestAuthorTokens = [ordered]@{ SpecterShell = $SecretToken } }

    # 1. Prepared recovery: verifies once before commit, commits, then updates title with author token.
    $HPrep = New-AuthorTokenHarness -Author 'SpecterShell'
    $HPrep.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
    $Binding = Get-WinGetPublicationBinding -Publication $HPrep.Publication
    $AddB64 = [ordered]@{
      'manifests/e/Example/Package/2.0/Example.Package.yaml' = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("PackageIdentifier: Example.Package`nPackageVersion: '2.0'`n"))
    }
    $Script:SavedData = [ordered]@{
      PendingPublicationPlans = [ordered]@{
        'plan-prepared' = [ordered]@{
          PlanKey           = 'plan-prepared'
          SnapshotId        = 'snap-1'
          PackageIdentifier = 'Example.Package'
          PackageVersion    = '2.0'
          SourceVersion     = '2.0'
          TargetBinding     = $Binding
          Actions           = @(
            [ordered]@{
              ActionIndex       = 0
              Kind              = 'InPlaceUpdate'
              ReferencePolicy   = 'PendingPackage'
              Shape             = 'Add'
              TargetVersion     = '2.0'
              PullRequestNumber = 42
              PullRequestUrl    = 'https://github.com/upstream/winget-pkgs/pull/42'
              Branch            = 'example-1.5'
              OriginalHeadSha   = ('b' * 40)
              BaseSha           = ('b' * 40)
              ExpectedTitle     = 'New package: Example.Package version 2.0'
              Message           = 'New package: Example.Package version 2.0'
              Deletions         = @('manifests/e/Example/Package/1.5/Example.Package.yaml')
              AdditionsBase64   = $AddB64
              PlanHash          = ('1' * 64)
              ContentHash       = ('2' * 64)
              Status            = 'Prepared'
              Commit            = $null
            }
          )
        }
      }
    }
    $HPrep.Task | Add-Member NoteProperty Services @{ publish = @($HPrep.Publication) } -Force
    Resume-DumplingsTaskPublicationPlan -Context $HPrep.Task

    @($HPrep.Repo.Calls | Where-Object Kind -EQ 'user-token').Count | Should -Be 1
    @($HPrep.Repo.Calls | Where-Object Kind -EQ 'commit').Count | Should -Be 1
    @($HPrep.Repo.Calls | Where-Object Kind -EQ 'title-token').Count | Should -Be 1
    $HPrep.Repo.Pull.title | Should -BeExactly 'New package: Example.Package version 2.0'

    # 2. AwaitingTitle recovery: verifies author token and updates title without committing again.
    $HTitle = New-AuthorTokenHarness -Author 'SpecterShell'
    $HTitle.Repo.Pull.head.sha = ('c' * 40)
    $HTitle.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
    $Binding2 = Get-WinGetPublicationBinding -Publication $HTitle.Publication
    $Script:SavedData = [ordered]@{
      PendingPublicationPlans = [ordered]@{
        'plan-title' = [ordered]@{
          PlanKey           = 'plan-title'
          SnapshotId        = 'snap-2'
          PackageIdentifier = 'Example.Package'
          PackageVersion    = '2.0'
          SourceVersion     = '2.0'
          TargetBinding     = $Binding2
          Actions           = @(
            [ordered]@{
              ActionIndex       = 0
              Kind              = 'InPlaceUpdate'
              ReferencePolicy   = 'PendingPackage'
              Shape             = 'Add'
              TargetVersion     = '2.0'
              PullRequestNumber = 42
              PullRequestUrl    = 'https://github.com/upstream/winget-pkgs/pull/42'
              Branch            = 'example-1.5'
              OriginalHeadSha   = ('b' * 40)
              BaseSha           = ('b' * 40)
              ExpectedTitle     = 'New package: Example.Package version 2.0'
              Message           = 'New package: Example.Package version 2.0'
              Deletions         = @('manifests/e/Example/Package/1.5/Example.Package.yaml')
              PlanHash          = ('3' * 64)
              ContentHash       = ('4' * 64)
              Status            = 'AwaitingTitle'
              Commit            = ('c' * 40)
            }
          )
        }
      }
    }
    $HTitle.Task | Add-Member NoteProperty Services @{ publish = @($HTitle.Publication) } -Force
    Resume-DumplingsTaskPublicationPlan -Context $HTitle.Task

    @($HTitle.Repo.Calls | Where-Object Kind -EQ 'commit').Count | Should -Be 0
    @($HTitle.Repo.Calls | Where-Object Kind -EQ 'user-token').Count | Should -Be 1
    @($HTitle.Repo.Calls | Where-Object Kind -EQ 'title-token').Count | Should -Be 1
    $HTitle.Repo.Pull.title | Should -BeExactly 'New package: Example.Package version 2.0'

    # 3. Revoked trust blocks recovery BEFORE author-token verification, commit, or title update.
    $HRevoked = New-AuthorTokenHarness -Author 'SpecterShell'
    $HRevoked.Publication.Config.PendingPackage.TrustedAuthors = @('OtherMaintainer')
    $HRevoked.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
    $Binding3 = Get-WinGetPublicationBinding -Publication $HRevoked.Publication
    $Script:SavedData = [ordered]@{
      PendingPublicationPlans = [ordered]@{
        'plan-revoked' = [ordered]@{
          PlanKey           = 'plan-revoked'
          SnapshotId        = 'snap-3'
          PackageIdentifier = 'Example.Package'
          PackageVersion    = '2.0'
          SourceVersion     = '2.0'
          TargetBinding     = $Binding3
          Actions           = @(
            [ordered]@{
              ActionIndex       = 0
              Kind              = 'InPlaceUpdate'
              ReferencePolicy   = 'PendingPackage'
              Shape             = 'NewPackage'
              TargetVersion     = '2.0'
              PullRequestNumber = 42
              PullRequestUrl    = 'https://github.com/upstream/winget-pkgs/pull/42'
              Branch            = 'example-1.5'
              OriginalHeadSha   = ('b' * 40)
              BaseSha           = ('b' * 40)
              ExpectedTitle     = 'New package: Example.Package version 2.0'
              Message           = 'New package: Example.Package version 2.0'
              Deletions         = @('manifests/e/Example/Package/1.5/Example.Package.yaml')
              AdditionsBase64   = $AddB64
              PlanHash          = ('4' * 64)
              ContentHash       = ('5' * 64)
              Status            = 'Prepared'
              Commit            = $null
            }
          )
        }
      }
    }
    $HRevoked.Task | Add-Member NoteProperty Services @{ publish = @($HRevoked.Publication) } -Force
    Resume-DumplingsTaskPublicationPlan -Context $HRevoked.Task
    @($HRevoked.Repo.Calls | Where-Object { $_.Kind -in 'user-token', 'commit', 'title-token', 'title-default' }).Count | Should -Be 0
    $Script:SavedData.PendingPublicationPlans.Contains('plan-revoked') | Should -BeTrue

    # 4. Lost-commit recovery with invalid author token retains partial-success diagnostic (commit SHA + PR number).
    $HLost = New-AuthorTokenHarness -Author 'SpecterShell'
    $HLost.Repo.Pull.head.sha = ('c' * 40)
    $HLost.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
    $Binding4 = Get-WinGetPublicationBinding -Publication $HLost.Publication
    $Script:SavedData = [ordered]@{
      PendingPublicationPlans = [ordered]@{
        'plan-lost' = [ordered]@{
          PlanKey           = 'plan-lost'
          SnapshotId        = 'snap-4'
          PackageIdentifier = 'Example.Package'
          PackageVersion    = '2.0'
          SourceVersion     = '2.0'
          TargetBinding     = $Binding4
          Actions           = @(
            [ordered]@{
              ActionIndex       = 0
              Kind              = 'InPlaceUpdate'
              ReferencePolicy   = 'PendingPackage'
              Shape             = 'NewPackage'
              TargetVersion     = '2.0'
              PullRequestNumber = 42
              PullRequestUrl    = 'https://github.com/upstream/winget-pkgs/pull/42'
              Branch            = 'example-1.5'
              OriginalHeadSha   = ('b' * 40)
              BaseSha           = ('b' * 40)
              ExpectedTitle     = 'New package: Example.Package version 2.0'
              Message           = 'New package: Example.Package version 2.0'
              Deletions         = @('manifests/e/Example/Package/1.5/Example.Package.yaml')
              AdditionsBase64   = $AddB64
              PlanHash          = ('6' * 64)
              ContentHash       = ('7' * 64)
              Status            = 'Prepared'
              Commit            = $null
            }
          )
        }
      }
    }
    $Global:DumplingsSecret = [ordered]@{ GitHubPullRequestAuthorTokens = [ordered]@{ SpecterShell = '' } }
    $Script:LostLogs = [Collections.Generic.List[string]]::new()
    Mock -ModuleName WinGet.Publication New-DumplingsTaskLogger { { param($Msg, $Lvl) $Script:LostLogs.Add([string]$Msg) } }
    $HLost.Task | Add-Member NoteProperty Services @{ publish = @($HLost.Publication) } -Force
    Resume-DumplingsTaskPublicationPlan -Context $HLost.Task
    ($Script:LostLogs -join "`n") | Should -Match "Manifest commit '$('c' * 40)' reached PR #42, but its title could not be updated"
    $Script:SavedData.PendingPublicationPlans['plan-lost'].Actions[0].Status | Should -BeExactly 'AwaitingTitle'

    # 5. Legacy plan missing ReferencePolicy must NOT cross over from disabled PendingPackage to enabled ExistingPackage.
    $Global:DumplingsSecret = [ordered]@{ GitHubPullRequestAuthorTokens = [ordered]@{ SpecterShell = $SecretToken } }
    $HCross = New-AuthorTokenHarness -Author 'SpecterShell'
    $HCross.Publication.Config.PendingPackage.Enabled = $false
    $HCross.Publication.Config.ExistingPackage.Action = 'UpdatePullRequest'
    $HCross.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
    $Binding5 = Get-WinGetPublicationBinding -Publication $HCross.Publication
    $Script:SavedData = [ordered]@{
      PendingPublicationPlans = [ordered]@{
        'plan-legacy-cross' = [ordered]@{
          PlanKey           = 'plan-legacy-cross'
          SnapshotId        = 'snap-5'
          PackageIdentifier = 'Example.Package'
          PackageVersion    = '2.0'
          SourceVersion     = '2.0'
          TargetBinding     = $Binding5
          Actions           = @(
            [ordered]@{
              ActionIndex       = 0
              Kind              = 'InPlaceUpdate'
              Shape             = 'Add'
              TargetVersion     = '2.0'
              PullRequestNumber = 42
              PullRequestUrl    = 'https://github.com/upstream/winget-pkgs/pull/42'
              Branch            = 'example-1.5'
              OriginalHeadSha   = ('b' * 40)
              BaseSha           = ('b' * 40)
              ExpectedTitle     = 'New package: Example.Package version 2.0'
              Message           = 'New package: Example.Package version 2.0'
              Deletions         = @('manifests/e/Example/Package/1.5/Example.Package.yaml')
              PlanHash          = ('8' * 64)
              ContentHash       = ('9' * 64)
              Status            = 'AwaitingTitle'
              Commit            = ('c' * 40)
            }
          )
        }
      }
    }
    $HCross.Repo.Pull.head.sha = ('c' * 40)
    $HCross.Task | Add-Member NoteProperty Services @{ publish = @($HCross.Publication) } -Force
    Resume-DumplingsTaskPublicationPlan -Context $HCross.Task
    @($HCross.Repo.Calls | Where-Object { $_.Kind -in 'user-token', 'commit', 'title-token', 'title-default' }).Count | Should -Be 0
    $Script:SavedData.PendingPublicationPlans.Contains('plan-legacy-cross') | Should -BeTrue

    # 6. Explicit ExistingPackage.Enabled = $false AND malformed ReferencePolicy values must deny recovery.
    foreach ($PolCase in @(
      @{ Policy = 'ExistingPackage'; ExistingEnabled = $false }
      @{ Policy = $null; ExistingEnabled = $true }
      @{ Policy = '   '; ExistingEnabled = $true }
      @{ Policy = "Pending$([char]0x00AD)Package"; ExistingEnabled = $true }
      @{ Policy = @('PendingPackage'); ExistingEnabled = $true }
    )) {
      $HPol = New-AuthorTokenHarness -Author 'SpecterShell'
      $HPol.Publication.Config.ExistingPackage = @{ Enabled = $PolCase.ExistingEnabled; Action = 'UpdatePullRequest'; TrustedAuthors = @('SpecterShell'); SearchLimit = 30 }
      $HPol.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
      $BPol = Get-WinGetPublicationBinding -Publication $HPol.Publication
      $Script:SavedData = [ordered]@{
        PendingPublicationPlans = [ordered]@{
          'plan-pol' = [ordered]@{
            PlanKey = 'plan-pol'; SnapshotId = 'snap-6'; PackageIdentifier = 'Example.Package'; PackageVersion = '2.0'; SourceVersion = '2.0'; TargetBinding = $BPol
            Actions = @([ordered]@{
                ActionIndex = 0; Kind = 'InPlaceUpdate'; ReferencePolicy = $PolCase.Policy; Shape = 'Add'; TargetVersion = '2.0'
                PullRequestNumber = 42; PullRequestUrl = 'https://github.com/upstream/winget-pkgs/pull/42'; Branch = 'example-1.5'
                OriginalHeadSha = ('b' * 40); BaseSha = ('b' * 40); ExpectedTitle = 'New package: Example.Package version 2.0'; Message = 'New package: Example.Package version 2.0'
                Deletions = @(); PlanHash = ('a' * 64); ContentHash = ('b' * 64); Status = 'AwaitingTitle'; Commit = ('c' * 40)
              })
          }
        }
      }
      $HPol.Repo.Pull.head.sha = ('c' * 40)
      $HPol.Task | Add-Member NoteProperty Services @{ publish = @($HPol.Publication) } -Force
      Resume-DumplingsTaskPublicationPlan -Context $HPol.Task
      @($HPol.Repo.Calls | Where-Object { $_.Kind -in 'user-token', 'commit', 'title-token', 'title-default' }).Count | Should -Be 0
      $Script:SavedData.PendingPublicationPlans.Contains('plan-pol') | Should -BeTrue
    }
  }

  It 'wires WinGet.Publication to real WinGetGitHubRepositoryPullRequests without switching ambient GH_DUMPLINGS_TOKEN' {
    $PrevEnv = $env:GH_DUMPLINGS_TOKEN
    $BotSecure = $null
    $BotCred = $null
    $Owned = [Collections.Generic.List[IDisposable]]::new()
    try {
      $env:GH_DUMPLINGS_TOKEN = 'ambient-should-never-change'
      $BotSecure = ConvertTo-SecureString 'bot-bound-token-value' -AsPlainText -Force
      $BotCred = New-DumplingsTokenCredential -Token $BotSecure
      $BotSecure = $null
      $Provided = @{}
      $Def = New-WinGetGitHubRepositoryDefinition
      $FakeCtx = [pscustomobject]@{
        Services = @{ 'credential.token' = $BotCred }
        Scope    = [pscustomobject]@{}
      }
      $FakeCtx.Scope | Add-Member ScriptMethod Own { param($Item) $Owned.Add($Item) }.GetNewClosure()
      $FakeCtx | Add-Member ScriptMethod Provide { param($Cap, $Svc) $Provided[$Cap] = $Svc }.GetNewClosure()
      & $Def.Apply $FakeCtx @{ Owner = 'microsoft'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' }
      $PullsSvc = $Provided['winget.repository.pull-request']
      $Script:RealCalls = [Collections.Generic.List[object]]::new()
      $Script:RealPull = [pscustomobject]@{
        number        = 42
        state         = 'open'
        draft         = $false
        merged        = $false
        title         = 'New package: Example.Package version 1.5'
        body          = 'Body'
        html_url      = 'https://github.com/microsoft/winget-pkgs/pull/42'
        updated_at    = '2026-12-17T00:00:00Z'
        changed_files = 1
        user          = @{ login = 'SpecterShell' }
        base          = @{ ref = 'master'; sha = ('a' * 40); repo = @{ id = 100 } }
        head          = @{ ref = 'example-1.5'; sha = ('b' * 40); repo = @{ id = 200; full_name = 'SpecterShell/winget-pkgs'; default_branch = 'master' } }
      }
      Mock -ModuleName Network.GitHub Initialize-GitHubApiRequest { throw 'Real GitHub transport is disabled in unit tests.' }
      $MockGitHubImpl = {
        $Tok = [System.Net.NetworkCredential]::new('', $Token).Password
        $Addr = [string]$Uri
        $Script:RealCalls.Add(@{ Method = $Method; Uri = $Addr; Token = $Tok })
        if ($Addr -ceq 'https://api.github.com/repos/microsoft/winget-pkgs') {
          return @{ id = 100; full_name = 'microsoft/winget-pkgs'; fork = $false }
        }
        if ($Addr -ceq 'https://api.github.com/repos/microsoft/winget-pkgs/git/ref/heads/master') {
          return @{ ref = 'refs/heads/master'; object = @{ type = 'commit'; sha = ('a' * 40) } }
        }
        if ($Addr -ceq "https://api.github.com/repos/microsoft/winget-pkgs/commits/$('a' * 40)") {
          return @{ sha = ('a' * 40); commit = @{ tree = @{ sha = ('a' * 40) } } }
        }
        if ($Addr -ceq 'https://api.github.com/user') {
          if ($Tok -ceq 'spectershell-real-wire-tok') { return @{ login = 'SpecterShell'; id = 9001 } }
          return @{ login = 'spectopo'; id = 1001 }
        }
        if ($Addr -like 'https://api.github.com/search/issues?*') {
          return @{ incomplete_results = $false; total_count = 0; items = @() }
        }
        if ($Addr -ceq 'https://api.github.com/repos/microsoft/winget-pkgs/pulls/42' -and $Method -eq 'Get') {
          return $Script:RealPull
        }
        if ($Addr -ceq 'https://api.github.com/repos/microsoft/winget-pkgs/pulls/42' -and $Method -eq 'Patch') {
          if ($Tok -cne 'spectershell-real-wire-tok') { throw 'HTTP 403 Forbidden: wrong token for PR title patch' }
          $Script:RealPull.title = $Body.title
          return $Script:RealPull
        }
        throw "Unexpected GitHub API call: $Method $Addr"
      }
      Mock Invoke-GitHubApi $MockGitHubImpl
      Mock -ModuleName WinGet.Publication Invoke-GitHubApi $MockGitHubImpl
      Mock -ModuleName WinGetPublicationPolicy Invoke-GitHubApi $MockGitHubImpl
      Mock -ModuleName WinGet.Repository.GitHub Invoke-GitHubApi $MockGitHubImpl

      $Writer = [pscustomobject]@{}
      $Writer | Add-Member ScriptMethod GetDescriptor { @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } }
      $Writer | Add-Member ScriptMethod GetIdentity { @{ Kind = 'GitHub'; RepositoryId = 200; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } }
      $Writer | Add-Member ScriptMethod Commit {
        param($Ref, $Sha, $Changes)
        $Script:RealPull.head.sha = ('c' * 40)
        return ('c' * 40)
      }

      $Reader = [pscustomobject]@{}
      $Reader | Add-Member ScriptMethod GetVersions { param($Id) @{ Status = 'PackageNotFound'; Versions = @(); Provenance = @{ Revision = ('a' * 40) } } }

      $Pub = [pscustomobject]@{
        Id          = 'winget-publication'
        Config      = @{
          Mode            = 'PullRequest'
          BaseRef         = 'master'
          ForkBaseRef     = 'master'
          BlockingAuthors = @('SpecterShell')
          PendingPackage  = @{ Enabled = $true; Action = 'UpdatePullRequest'; TrustedAuthors = @('SpecterShell', 'spectopo'); SearchLimit = 30 }
          ExistingPackage = @{ Action = 'NewPullRequest'; TrustedAuthors = @('SpecterShell', 'spectopo'); SearchLimit = 30 }
        }
        Reader      = $Reader
        Writer      = $Writer
        PullRequest = $PullsSvc
      }
      $Task = [pscustomobject]@{
        Name         = 'Example.Package'
        Config       = @{ WinGetIdentifier = 'Example.Package'; StateFormat = 2 }
        CurrentState = @{ Version = '2.0'; Installer = @() }
        Path         = $TestDrive
        ScriptPath   = (Join-Path $TestDrive 'Script.ps1')
        TaskData     = $null
      }
      $Script:WireRef = [pscustomobject]@{
        Manifest       = @{ PackageIdentifier = 'Example.Package'; PackageVersion = '1.5' }
        PackageVersion = '1.5'
        PullRequest    = $Script:RealPull
        HeadSha        = ('b' * 40)
        RemovedPaths   = @()
        Paths          = @('manifests/e/Example/Package/1.5/Example.Package.yaml')
      }
      Mock Find-WinGetPublicationReference -ModuleName WinGet.Publication { $Script:WireRef }
      $Global:DumplingsSecret = [ordered]@{
        GitHubPullRequestAuthorTokens = [ordered]@{ SpecterShell = 'spectershell-real-wire-tok' }
      }

      $Receipt = Invoke-WinGetManifestPublication -Publication $Pub -Task $Task
      $Receipt.Status | Should -BeExactly 'UpdatedPullRequest'
      $Script:RealPull.title | Should -BeExactly 'New package: Example.Package version 2.0'
      $env:GH_DUMPLINGS_TOKEN | Should -BeExactly 'ambient-should-never-change'

      @($Script:RealCalls | Where-Object { $_.Method -eq 'Get' -and $_.Uri -ceq 'https://api.github.com/repos/microsoft/winget-pkgs/pulls/42' -and $_.Token -ceq 'bot-bound-token-value' }).Count | Should -BeGreaterOrEqual 2
      @($Script:RealCalls | Where-Object { $_.Method -eq 'Get' -and $_.Uri -ceq 'https://api.github.com/user' -and $_.Token -ceq 'spectershell-real-wire-tok' }).Count | Should -Be 1
      @($Script:RealCalls | Where-Object { $_.Method -eq 'Patch' -and $_.Uri -ceq 'https://api.github.com/repos/microsoft/winget-pkgs/pulls/42' -and $_.Token -ceq 'spectershell-real-wire-tok' }).Count | Should -Be 1
    } finally {
      foreach ($Item in $Owned) { $Item.Dispose() }
      if ($null -ne $BotCred) { $BotCred.Dispose() }
      if ($null -ne $BotSecure) { $BotSecure.Dispose() }
      if ($null -eq $PrevEnv) { Remove-Item Env:\GH_DUMPLINGS_TOKEN -ErrorAction Ignore }
      else { $env:GH_DUMPLINGS_TOKEN = $PrevEnv }
    }
  }
}
