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
        $UpdatedPr = New-AuthorTokenPullRequest -Author 'SpecterShell' -Title $Title -Number $Num -HeadSha ('c' * 40)
        return $UpdatedPr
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

  It 'settles already-satisfied AwaitingTitle plans without remote writes or author credentials, and closes empty-commit and closed-unmerged holes' {
    $Global:DumplingsPreference = @{ EnableWrite = $true; EnableSubmit = $true; Dry = $false }
    $Global:DumplingsSecret = [ordered]@{}

    # 1. Exact title match (Vibex shape) AND legacy unprefixed title with New package prefix (Lightable shape) AND regex-sensitive version
    foreach ($Case in @(
      @{ Label = 'exact-title'; Pkg = 'Vibex.Vibex'; Ver = '0.1.17'; SavedTitle = 'New package: Vibex.Vibex version 0.1.17'; LiveTitle = 'New package: Vibex.Vibex version 0.1.17'; Merged = $false; ExpectedStatus = 'UpdatedPullRequest' }
      @{ Label = 'legacy-prefix'; Pkg = 'HiDaydream.Lightable'; Ver = '0.8.5'; SavedTitle = 'HiDaydream.Lightable version 0.8.5'; LiveTitle = 'New package: HiDaydream.Lightable version 0.8.5'; Merged = $false; ExpectedStatus = 'UpdatedPullRequest' }
      @{ Label = 'regex-chars-merged'; Pkg = 'Acme.Tool'; Ver = '1.0+rc(1)'; SavedTitle = 'Acme.Tool version 1.0+rc(1)'; LiveTitle = 'Update: Acme.Tool version 1.0+rc(1)'; Merged = $true; ExpectedStatus = 'AlreadyPublished' }
    )) {
      $H = New-AuthorTokenHarness -Author 'SpecterShell'
      $H.Publication.Config.PendingPackage.Enabled = $false
      $H.Publication.Config.ExistingPackage.Action = 'NewPullRequest'
      $H.Repo.Pull.head.sha = ('c' * 40)
      $H.Repo.Pull.title = $Case.LiveTitle
      $H.Repo.Pull.state = if ($Case.Merged) { 'closed' } else { 'open' }
      $H.Repo.Pull.merged = $Case.Merged
      $H.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
      $Binding = Get-WinGetPublicationBinding -Publication $H.Publication
      $Script:SavedData = [ordered]@{
        PendingPublicationPlans = [ordered]@{
          'aaaa111122223333' = [ordered]@{
            PlanKey           = 'aaaa111122223333'
            SnapshotId        = 3
            PackageIdentifier = $Case.Pkg
            PackageVersion    = $Case.Ver
            SourceVersion     = $Case.Ver
            TargetBinding     = $Binding
            Actions           = @(
              [ordered]@{
                ActionIndex       = 0
                Kind              = 'InPlaceUpdate'
                Shape             = 'Add'
                TargetVersion     = $Case.Ver
                PullRequestNumber = 42
                PullRequestUrl    = 'https://github.com/upstream/winget-pkgs/pull/42'
                Branch            = 'example-1.5'
                OriginalHeadSha   = ('b' * 40)
                BaseSha           = ('b' * 40)
                ExpectedTitle     = $Case.SavedTitle
                Message           = $Case.SavedTitle
                Deletions         = @()
                PlanHash          = ('1' * 64)
                ContentHash       = ('2' * 64)
                Status            = 'AwaitingTitle'
                Commit            = ('c' * 40)
              }
            )
          }
        }
      }
      Mock -ModuleName WinGet.Publication Get-DumplingsTaskData { $Script:SavedData }
      Mock -ModuleName WinGet.Publication Save-DumplingsTaskData { }
      $H.Task | Add-Member NoteProperty Services @{ publish = @($H.Publication) } -Force
      $H.Task | Add-Member NoteProperty PublicationResults ([Collections.Generic.List[object]]::new()) -Force
      Resume-DumplingsTaskPublicationPlan -Context $H.Task
      @($H.Repo.Calls | Where-Object { $_.Kind -in 'user-token', 'commit', 'title-token', 'title-default' }).Count | Should -Be 0 -Because $Case.Label
      $Script:SavedData.Contains('PendingPublicationPlans') | Should -BeFalse -Because $Case.Label
      $H.Task.PublicationResults.Count | Should -Be 1 -Because $Case.Label
      $H.Task.PublicationResults[0].Status | Should -BeExactly $Case.ExpectedStatus -Because $Case.Label
    }

    # 2. Closed unmerged PR and empty Commit on AwaitingTitle must fail closed and stay pending
    foreach ($BadCase in @(
      @{ Label = 'closed-unmerged'; State = 'closed'; Merged = $false; Commit = ('c' * 40) }
      @{ Label = 'empty-commit'; State = 'open'; Merged = $false; Commit = '' }
    )) {
      $H = New-AuthorTokenHarness -Author 'SpecterShell'
      $H.Repo.Pull.head.sha = ('c' * 40)
      $H.Repo.Pull.title = 'New package: Vibex.Vibex version 0.1.17'
      $H.Repo.Pull.state = $BadCase.State
      $H.Repo.Pull.merged = $BadCase.Merged
      $H.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
      $Binding = Get-WinGetPublicationBinding -Publication $H.Publication
      $Script:SavedData = [ordered]@{
        PendingPublicationPlans = [ordered]@{
          'bbbb111122223333' = [ordered]@{
            PlanKey = 'bbbb111122223333'; SnapshotId = 3; PackageIdentifier = 'Vibex.Vibex'; PackageVersion = '0.1.17'; SourceVersion = '0.1.17'; TargetBinding = $Binding
            Actions = @([ordered]@{
                ActionIndex = 0; Kind = 'InPlaceUpdate'; Shape = 'Add'; TargetVersion = '0.1.17'; PullRequestNumber = 42
                PullRequestUrl = 'https://github.com/upstream/winget-pkgs/pull/42'; Branch = 'example-1.5'; OriginalHeadSha = ('b' * 40)
                BaseSha = ('b' * 40); ExpectedTitle = 'New package: Vibex.Vibex version 0.1.17'; Message = 'New package: Vibex.Vibex version 0.1.17'
                Deletions = @(); PlanHash = ('1' * 64); ContentHash = ('2' * 64); Status = 'AwaitingTitle'; Commit = $BadCase.Commit
              })
          }
        }
      }
      Mock -ModuleName WinGet.Publication Get-DumplingsTaskData { $Script:SavedData }
      Mock -ModuleName WinGet.Publication Save-DumplingsTaskData { }
      $H.Task | Add-Member NoteProperty Services @{ publish = @($H.Publication) } -Force
      Resume-DumplingsTaskPublicationPlan -Context $H.Task
      @($H.Repo.Calls | Where-Object { $_.Kind -in 'user-token', 'commit', 'title-token', 'title-default' }).Count | Should -Be 0 -Because $BadCase.Label
      $Script:SavedData.PendingPublicationPlans.Contains('bbbb111122223333') | Should -BeTrue -Because $BadCase.Label
    }
  }

  It 'retires superseded AwaitingTitle plans only when a strictly newer confirmed UpdatedPullRequest matches live PR head' {
    $Global:DumplingsPreference = @{ EnableWrite = $true; EnableSubmit = $true; Dry = $false }
    $Global:DumplingsSecret = [ordered]@{}

    $H = New-AuthorTokenHarness -Author 'SpecterShell'
    $H.Publication.Config.PendingPackage.Enabled = $false
    $H.Repo.Pull.head.sha = ('e' * 40)
    $H.Repo.Pull.title = 'New package: OpenAEC.OpenFrameStudio version 2026.51.11'
    $H.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
    $Binding = Get-WinGetPublicationBinding -Publication $H.Publication
    $Script:SavedData = [ordered]@{
      Publications = [ordered]@{
        'rec-newer' = [ordered]@{
          TargetId = 'winget-publication'; Mode = 'PullRequest'; PackageIdentifier = 'OpenAEC.OpenFrameStudio'; PackageVersion = '2026.51.11'
          Writer = $Binding.Writer; Destination = $Binding.Destination; BaseRef = 'master'; Branch = 'example-1.5'
          Commit = ('e' * 40); PullRequestNumber = 42; Status = 'UpdatedPullRequest'; SnapshotId = 6
        }
      }
      PendingPublicationPlans = [ordered]@{
        'cccc111122223333' = [ordered]@{
          PlanKey = 'cccc111122223333'; SnapshotId = 3; PackageIdentifier = 'OpenAEC.OpenFrameStudio'; PackageVersion = '2026.51.8'; SourceVersion = '2026.51.8'; TargetBinding = $Binding
          Actions = @([ordered]@{
              ActionIndex = 0; Kind = 'InPlaceUpdate'; Shape = 'Add'; TargetVersion = '2026.51.8'; PullRequestNumber = 42
              PullRequestUrl = 'https://github.com/upstream/winget-pkgs/pull/42'; Branch = 'example-1.5'; OriginalHeadSha = ('a' * 40)
              BaseSha = ('a' * 40); ExpectedTitle = 'New package: OpenAEC.OpenFrameStudio version 2026.51.8'; Message = 'New package: OpenAEC.OpenFrameStudio version 2026.51.8'
              Deletions = @(); PlanHash = ('1' * 64); ContentHash = ('2' * 64); Status = 'AwaitingTitle'; Commit = ('b' * 40)
            })
        }
      }
    }
    Mock -ModuleName WinGet.Publication Get-DumplingsTaskData { $Script:SavedData }
    Mock -ModuleName WinGet.Publication Save-DumplingsTaskData { }
    $H.Task | Add-Member NoteProperty Services @{ publish = @($H.Publication) } -Force
    Resume-DumplingsTaskPublicationPlan -Context $H.Task
    @($H.Repo.Calls | Where-Object { $_.Kind -in 'commit', 'title-token', 'title-default' }).Count | Should -Be 0
    $Script:SavedData.Contains('PendingPublicationPlans') | Should -BeFalse
    # Must NOT fabricate an UpdatedPullRequest receipt for the obsolete plan
    @($Script:SavedData.Publications.Values | Where-Object { $_.PackageVersion -ceq '2026.51.8' }).Count | Should -Be 0

    # If live PR head does NOT equal the newer receipt's commit, must retain (never assume ancestry from mere inequality)
    $H2 = New-AuthorTokenHarness -Author 'SpecterShell'
    $H2.Publication.Config.PendingPackage.Enabled = $false
    $H2.Repo.Pull.head.sha = ('f' * 40)
    $H2.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
    $Binding2 = Get-WinGetPublicationBinding -Publication $H2.Publication
    $Script:SavedData = [ordered]@{
      Publications = [ordered]@{
        'rec-newer' = [ordered]@{
          TargetId = 'winget-publication'; Mode = 'PullRequest'; PackageIdentifier = 'OpenAEC.OpenFrameStudio'; PackageVersion = '2026.51.11'
          Writer = $Binding2.Writer; Destination = $Binding2.Destination; BaseRef = 'master'; Branch = 'example-1.5'
          Commit = ('e' * 40); PullRequestNumber = 42; Status = 'UpdatedPullRequest'; SnapshotId = 6
        }
      }
      PendingPublicationPlans = [ordered]@{
        'dddd111122223333' = [ordered]@{
          PlanKey = 'dddd111122223333'; SnapshotId = 3; PackageIdentifier = 'OpenAEC.OpenFrameStudio'; PackageVersion = '2026.51.8'; SourceVersion = '2026.51.8'; TargetBinding = $Binding2
          Actions = @([ordered]@{
              ActionIndex = 0; Kind = 'InPlaceUpdate'; Shape = 'Add'; TargetVersion = '2026.51.8'; PullRequestNumber = 42
              PullRequestUrl = 'https://github.com/upstream/winget-pkgs/pull/42'; Branch = 'example-1.5'; OriginalHeadSha = ('a' * 40)
              BaseSha = ('a' * 40); ExpectedTitle = 'New package: OpenAEC.OpenFrameStudio version 2026.51.8'; Message = 'New package: OpenAEC.OpenFrameStudio version 2026.51.8'
              Deletions = @(); PlanHash = ('1' * 64); ContentHash = ('2' * 64); Status = 'AwaitingTitle'; Commit = ('b' * 40)
            })
        }
      }
    }
    $H2.Task | Add-Member NoteProperty Services @{ publish = @($H2.Publication) } -Force
    Resume-DumplingsTaskPublicationPlan -Context $H2.Task
    $Script:SavedData.PendingPublicationPlans.Contains('dddd111122223333') | Should -BeTrue
  }

  It 'selects the newest competing Prepared plan first (Hydor shape), defers older plans, and prunes them atomically once settled' {
    $Global:DumplingsPreference = @{ EnableWrite = $true; EnableSubmit = $true; Dry = $false }
    $Global:DumplingsSecret = [ordered]@{}
    $H = New-AuthorTokenHarness -Author 'spectopo'
    $H.Repo.Pull.head.sha = ('b' * 40)
    $H.Repo.Pull.title = 'New package: algoprog.Hydor version 0.157.0'
    $H.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
    $Binding = Get-WinGetPublicationBinding -Publication $H.Publication
    $MakePlan = {
      param([string]$Key, [int]$Snap, [string]$Ver, [bool]$IncludeRefPolicy)
      $Act = [ordered]@{
        ActionIndex = 0; Kind = 'InPlaceUpdate'; Shape = 'Add'; TargetVersion = $Ver; PullRequestNumber = 42
        PullRequestUrl = 'https://github.com/upstream/winget-pkgs/pull/42'; Branch = 'example-1.5'; OriginalHeadSha = ('b' * 40)
        BaseSha = ('b' * 40); ExpectedTitle = "New package: algoprog.Hydor version $Ver"; Message = "New package: algoprog.Hydor version $Ver"
        Deletions = @(); AdditionsBase64 = [ordered]@{ "manifests/a/algoprog/Hydor/$Ver/algoprog.Hydor.yaml" = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("PackageIdentifier: algoprog.Hydor`nPackageVersion: $Ver`n")) }
        PlanHash = ($Snap.ToString() * 64).Substring(0, 64); ContentHash = ('2' * 64); Status = 'Prepared'; Commit = $null
      }
      if ($IncludeRefPolicy) { $Act['ReferencePolicy'] = 'PendingPackage' }
      return [ordered]@{
        PlanKey = $Key; SnapshotId = $Snap; PackageIdentifier = 'algoprog.Hydor'; PackageVersion = $Ver; SourceVersion = $Ver
        TargetBinding = $Binding; Actions = @($Act)
      }
    }
    $Script:SavedData = [ordered]@{
      PendingPublicationPlans = [ordered]@{
        '1111aaaa1111aaaa' = (& $MakePlan '1111aaaa1111aaaa' 3 '0.158.0' $false)
        '2222bbbb2222bbbb' = (& $MakePlan '2222bbbb2222bbbb' 4 '0.158.1' $true)
        '3333cccc3333cccc' = (& $MakePlan '3333cccc3333cccc' 5 '0.159.0' $true)
        '4444dddd4444dddd' = (& $MakePlan '4444dddd4444dddd' 6 '0.159.1' $true)
      }
    }
    Mock -ModuleName WinGet.Publication Get-DumplingsTaskData { $Script:SavedData }
    Mock -ModuleName WinGet.Publication Save-DumplingsTaskData { }
    $H.Task | Add-Member NoteProperty Services @{ publish = @($H.Publication) } -Force
    $H.Task | Add-Member NoteProperty PublicationResults ([Collections.Generic.List[object]]::new()) -Force

    Resume-DumplingsTaskPublicationPlan -Context $H.Task
    @($H.Repo.Calls | Where-Object { $_.Kind -eq 'commit' }).Count | Should -Be 1
    $H.Repo.Pull.title | Should -BeExactly 'New package: algoprog.Hydor version 0.159.1'
    $Script:SavedData.Contains('PendingPublicationPlans') | Should -BeFalse
    $H.Task.PublicationResults.Count | Should -Be 1
    $H.Task.PublicationResults[0].PackageVersion | Should -BeExactly '0.159.1'
    $H.Task.PublicationResults[0].Status | Should -BeExactly 'UpdatedPullRequest'
  }

  It 'authorizes a legacy plan lacking ReferencePolicy only when destination absence AND PendingPackage PR delta contract are both confirmed' {
    $Global:DumplingsPreference = @{ EnableWrite = $true; EnableSubmit = $true; Dry = $false }
    $Global:DumplingsSecret = [ordered]@{}

    $AddB64 = [ordered]@{
      'manifests/a/algoprog/Hydor/0.158.0/algoprog.Hydor.yaml' = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("PackageIdentifier: algoprog.Hydor`nPackageVersion: 0.158.0`n"))
    }
    $ValidPrFiles = @(
      @{ filename = 'manifests/a/algoprog/Hydor/0.157.0/algoprog.Hydor.yaml'; status = 'added' }
      @{ filename = 'manifests/a/algoprog/Hydor/0.157.0/algoprog.Hydor.installer.yaml'; status = 'added' }
      @{ filename = 'manifests/a/algoprog/Hydor/0.157.0/algoprog.Hydor.locale.en-US.yaml'; status = 'added' }
    )

    # 1. Confirmed absent at destination + valid addition-only single-package PR -> authorized!
    $HOk = New-AuthorTokenHarness -Author 'spectopo'
    $HOk.Repo.Pull.head.sha = ('b' * 40)
    $HOk.Repo.Pull.changed_files = 3
    $HOk.Repo.Pull.title = 'New package: algoprog.Hydor version 0.157.0'
    $HOk.Publication.PullRequest | Add-Member ScriptMethod GetHead { param($Ref) @{ Sha = ('a' * 40); TreeSha = ('a' * 40) } } -Force
    $HOk.Publication.PullRequest | Add-Member ScriptMethod GetVersionsAt { param($Id, $Sha) @{ Status = 'PackageNotFound'; Versions = @() } } -Force
    $HOk.Publication.PullRequest | Add-Member ScriptMethod GetPullRequestFiles { param($Num) $ValidPrFiles }.GetNewClosure() -Force
    $HOk.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
    $BindingOk = Get-WinGetPublicationBinding -Publication $HOk.Publication
    $Script:SavedData = [ordered]@{
      PendingPublicationPlans = [ordered]@{
        'eeee111122223333' = [ordered]@{
          PlanKey = 'eeee111122223333'; SnapshotId = 3; PackageIdentifier = 'algoprog.Hydor'; PackageVersion = '0.158.0'; SourceVersion = '0.158.0'; TargetBinding = $BindingOk
          Actions = @([ordered]@{
              ActionIndex = 0; Kind = 'InPlaceUpdate'; Shape = 'Add'; TargetVersion = '0.158.0'; PullRequestNumber = 42
              PullRequestUrl = 'https://github.com/upstream/winget-pkgs/pull/42'; Branch = 'example-1.5'; OriginalHeadSha = ('b' * 40)
              BaseSha = ('b' * 40); ExpectedTitle = 'New package: algoprog.Hydor version 0.158.0'; Message = 'New package: algoprog.Hydor version 0.158.0'
              Deletions = @(); AdditionsBase64 = $AddB64; PlanHash = ('1' * 64); ContentHash = ('2' * 64); Status = 'Prepared'; Commit = $null
            })
        }
      }
    }
    Mock -ModuleName WinGet.Publication Get-DumplingsTaskData { $Script:SavedData }
    Mock -ModuleName WinGet.Publication Save-DumplingsTaskData { }
    $HOk.Task | Add-Member NoteProperty Services @{ publish = @($HOk.Publication) } -Force
    Resume-DumplingsTaskPublicationPlan -Context $HOk.Task
    @($HOk.Repo.Calls | Where-Object { $_.Kind -eq 'commit' }).Count | Should -Be 1
    $Script:SavedData.Contains('PendingPublicationPlans') | Should -BeFalse

    # 2. Fail closed if package ALREADY exists at destination (Found), OR if PR has unrelated files/deletions,
    # OR if branch is default/base branch, OR if changed_files mismatches, OR if required manifest roles are missing,
    # OR if head.repo.default_branch is missing!
    $ThreeLocalesOnly = @(
      @{ filename = 'manifests/a/algoprog/Hydor/0.157.0/algoprog.Hydor.locale.en-US.yaml'; status = 'added' }
      @{ filename = 'manifests/a/algoprog/Hydor/0.157.0/algoprog.Hydor.locale.de-DE.yaml'; status = 'added' }
      @{ filename = 'manifests/a/algoprog/Hydor/0.157.0/algoprog.Hydor.locale.fr-FR.yaml'; status = 'added' }
    )
    foreach ($DenyCase in @(
      @{ Label = 'package-exists'; Status = 'Found'; Versions = @('0.157.0'); Files = $ValidPrFiles; ChangedFiles = 3; Branch = 'example-1.5'; DefaultBranch = 'master' }
      @{ Label = 'unrelated-pr-file'; Status = 'PackageNotFound'; Versions = @(); Files = ($ValidPrFiles + @(@{ filename = 'manifests/o/Other/Pkg/1.0/Other.Pkg.yaml'; status = 'added' })); ChangedFiles = 4; Branch = 'example-1.5'; DefaultBranch = 'master' }
      @{ Label = 'protected-base-branch'; Status = 'PackageNotFound'; Versions = @(); Files = $ValidPrFiles; ChangedFiles = 3; Branch = 'master'; DefaultBranch = 'master' }
      @{ Label = 'changed-files-mismatch'; Status = 'PackageNotFound'; Versions = @(); Files = $ValidPrFiles; ChangedFiles = 4; Branch = 'example-1.5'; DefaultBranch = 'master' }
      @{ Label = 'missing-version-and-installer-roles'; Status = 'PackageNotFound'; Versions = @(); Files = $ThreeLocalesOnly; ChangedFiles = 3; Branch = 'example-1.5'; DefaultBranch = 'master' }
      @{ Label = 'missing-head-default-branch'; Status = 'PackageNotFound'; Versions = @(); Files = $ValidPrFiles; ChangedFiles = 3; Branch = 'example-1.5'; DefaultBranch = '' }
    )) {
      $HDeny = New-AuthorTokenHarness -Author 'spectopo'
      $HDeny.Repo.Pull.head.sha = ('b' * 40)
      $HDeny.Repo.Pull.head.ref = $DenyCase.Branch
      $HDeny.Repo.Pull.head.repo.default_branch = $DenyCase.DefaultBranch
      $HDeny.Repo.Pull.changed_files = $DenyCase.ChangedFiles
      $HDeny.Repo.Pull.title = 'New package: algoprog.Hydor version 0.157.0'
      $CaseStatus = $DenyCase.Status; $CaseVers = $DenyCase.Versions; $CaseFiles = $DenyCase.Files
      $HDeny.Publication.PullRequest | Add-Member ScriptMethod GetHead { param($Ref) @{ Sha = ('a' * 40); TreeSha = ('a' * 40) } } -Force
      $HDeny.Publication.PullRequest | Add-Member ScriptMethod GetVersionsAt { param($Id, $Sha) @{ Status = $CaseStatus; Versions = $CaseVers } }.GetNewClosure() -Force
      $HDeny.Publication.PullRequest | Add-Member ScriptMethod GetPullRequestFiles { param($Num) $CaseFiles }.GetNewClosure() -Force
      $HDeny.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
      $BindingDeny = Get-WinGetPublicationBinding -Publication $HDeny.Publication
      $Script:SavedData = [ordered]@{
        PendingPublicationPlans = [ordered]@{
          'ffff111122223333' = [ordered]@{
            PlanKey = 'ffff111122223333'; SnapshotId = 3; PackageIdentifier = 'algoprog.Hydor'; PackageVersion = '0.158.0'; SourceVersion = '0.158.0'; TargetBinding = $BindingDeny
            Actions = @([ordered]@{
                ActionIndex = 0; Kind = 'InPlaceUpdate'; Shape = 'Add'; TargetVersion = '0.158.0'; PullRequestNumber = 42
                PullRequestUrl = 'https://github.com/upstream/winget-pkgs/pull/42'; Branch = $DenyCase.Branch; OriginalHeadSha = ('b' * 40)
                BaseSha = ('b' * 40); ExpectedTitle = 'New package: algoprog.Hydor version 0.158.0'; Message = 'New package: algoprog.Hydor version 0.158.0'
                Deletions = @(); AdditionsBase64 = $AddB64; PlanHash = ('1' * 64); ContentHash = ('2' * 64); Status = 'Prepared'; Commit = $null
              })
          }
        }
      }
      $HDeny.Task | Add-Member NoteProperty Services @{ publish = @($HDeny.Publication) } -Force
      Resume-DumplingsTaskPublicationPlan -Context $HDeny.Task
      @($HDeny.Repo.Calls | Where-Object { $_.Kind -in 'commit', 'title-token', 'title-default' }).Count | Should -Be 0 -Because $DenyCase.Label
      $Script:SavedData.PendingPublicationPlans.Contains('ffff111122223333') | Should -BeTrue -Because $DenyCase.Label
    }
  }

  It 'enforces live-head evidence for supersession, rejects unknown statuses and malformed merged flags, sanitizes hostile logs, and runs cleanly under module StrictMode v3' {
    $Global:DumplingsPreference = @{ EnableWrite = $true; EnableSubmit = $true; Dry = $false }
    $Global:DumplingsSecret = [ordered]@{}

    $H = New-AuthorTokenHarness -Author 'spectopo'
    $H.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
    $Binding = Get-WinGetPublicationBinding -Publication $H.Publication

    # 1. Save-WinGetPublicationReceipt / Save-WinGetPublicationStateAtomically WITHOUT matching VerifiedLiveHeadSha must NEVER prune older pending plans
    $ValidAddB64 = [ordered]@{ 'manifests/a/Acme/Tool/1.0.0/Acme.Tool.yaml' = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("PackageIdentifier: Acme.Tool`nPackageVersion: 1.0.0`n")) }
    $Script:SavedData = [ordered]@{
      PendingPublicationPlans = [ordered]@{
        'older-plan-1111' = [ordered]@{
          PlanKey = 'older-plan-1111'; SnapshotId = 1; PackageIdentifier = 'Acme.Tool'; PackageVersion = '1.0.0'; TargetBinding = $Binding
          Actions = @([ordered]@{ ActionIndex = 0; Kind = 'InPlaceUpdate'; PullRequestNumber = 42; Branch = 'example-1.5'; AdditionsBase64 = $ValidAddB64; Status = 'Prepared' })
        }
        'zwsp-branch-2222' = [ordered]@{
          PlanKey = 'zwsp-branch-2222'; SnapshotId = 1; PackageIdentifier = 'Acme.Tool'; PackageVersion = '1.0.0'; TargetBinding = $Binding
          Actions = @([ordered]@{ ActionIndex = 0; Kind = 'InPlaceUpdate'; PullRequestNumber = 42; Branch = ("example-1.5" + "`u{200B}"); AdditionsBase64 = $ValidAddB64; Status = 'Prepared' })
        }
      }
    }
    Mock -ModuleName WinGet.Publication Get-DumplingsTaskData { $Script:SavedData }
    Mock -ModuleName WinGet.Publication Save-DumplingsTaskData { }
    $ReceiptNew = [ordered]@{
      TargetId = 'winget-publication'; Mode = 'PullRequest'; PackageIdentifier = 'Acme.Tool'; PackageVersion = '1.0.1'
      Writer = $Binding.Writer; Destination = $Binding.Destination; BaseRef = 'master'; Branch = 'example-1.5'
      Commit = ('e' * 40); PullRequestNumber = 42; Status = 'UpdatedPullRequest'; SnapshotId = 2
      ContentHash = ('2' * 64); PlanHash = ('1' * 64)
    }
    # Without VerifiedLiveHeadSha (reconstructed receipt / Save-WinGetPublicationReceipt path) -> retains both!
    Save-WinGetPublicationReceipt -Task $H.Task -Receipt $ReceiptNew
    $Script:SavedData.PendingPublicationPlans.Contains('older-plan-1111') | Should -BeTrue
    $Script:SavedData.PendingPublicationPlans.Contains('zwsp-branch-2222') | Should -BeTrue
    # With array-valued Receipt.Status = @('UpdatedPullRequest') even with matching live head -> must NOT prune!
    $ArrayStatusReceipt = Copy-Object $ReceiptNew
    $ArrayStatusReceipt['Status'] = @('UpdatedPullRequest')
    InModuleScope WinGet.Publication -Parameters @{ Task = $H.Task; Receipt = $ArrayStatusReceipt } {
      param($Task, $Receipt)
      Save-WinGetPublicationStateAtomically -Task $Task -Receipt $Receipt -VerifiedLiveHeadSha ('e' * 40)
    }
    $Script:SavedData.PendingPublicationPlans.Contains('older-plan-1111') | Should -BeTrue
    # With mismatched VerifiedLiveHeadSha -> retains both!
    InModuleScope WinGet.Publication -Parameters @{ Task = $H.Task; Receipt = $ReceiptNew } {
      param($Task, $Receipt)
      Save-WinGetPublicationStateAtomically -Task $Task -Receipt $Receipt -VerifiedLiveHeadSha ('b' * 40)
    }
    $Script:SavedData.PendingPublicationPlans.Contains('older-plan-1111') | Should -BeTrue
    # With exact VerifiedLiveHeadSha -> prunes exact ordinal match ONLY, retains U+200B branch!
    InModuleScope WinGet.Publication -Parameters @{ Task = $H.Task; Receipt = $ReceiptNew } {
      param($Task, $Receipt)
      Save-WinGetPublicationStateAtomically -Task $Task -Receipt $Receipt -VerifiedLiveHeadSha ('e' * 40)
    }
    $Script:SavedData.PendingPublicationPlans.Contains('older-plan-1111') | Should -BeFalse
    $Script:SavedData.PendingPublicationPlans.Contains('zwsp-branch-2222') | Should -BeTrue

    # 2. Unknown action status, generic settled-shortcut bypasses (UpdatedPullRequest, UpdatedPullRequest+U+200B, Submitted with empty commit),
    # malformed merged evidence (merged = $false, merged_at = $false), and Authorization Bearer/Basic secret redaction must fail closed under module StrictMode v3
    $HBad = New-AuthorTokenHarness -Author 'SpecterShell'
    $HBad.Repo.Pull.head.sha = ('c' * 40)
    $HBad.Repo.Pull.title = 'New package: Acme.Tool version 1.0'
    $HBad.Repo.Pull.state = 'closed'
    $HBad.Repo.Pull.merged = $false
    $HBad.Repo.Pull | Add-Member NoteProperty merged_at $false -Force
    $HBad.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
    $BindingBad = Get-WinGetPublicationBinding -Publication $HBad.Publication
    $HostileVer = "1.0`nghp_1234567890abcdef123456 Authorization: Bearer MYSECRET123456789 Authorization: Basic YWJjMTIzNDU2"
    $Script:SavedData = [ordered]@{
      PendingPublicationPlans = [ordered]@{
        'unk-status-1111' = [ordered]@{
          PlanKey = 'unk-status-1111'; SnapshotId = 3; PackageIdentifier = 'Acme.Tool'; PackageVersion = $HostileVer; SourceVersion = '1.0'; TargetBinding = $BindingBad
          Actions = @([ordered]@{
              ActionIndex = 0; Kind = 'InPlaceUpdate'; Shape = 'Add'; TargetVersion = $HostileVer; PullRequestNumber = 42
              Branch = 'example-1.5'; OriginalHeadSha = ('b' * 40); BaseSha = ('b' * 40); ExpectedTitle = 'New package: Acme.Tool version 1.0'
              Deletions = @(); PlanHash = ('1' * 64); ContentHash = ('2' * 64); Status = 'UnexpectedStatus'; Commit = ''
            })
        }
        'bypass-upd-1111' = [ordered]@{
          PlanKey = 'bypass-upd-1111'; SnapshotId = 3; PackageIdentifier = 'Acme.Tool'; PackageVersion = '1.0'; SourceVersion = '1.0'; TargetBinding = $BindingBad
          Actions = @([ordered]@{
              ActionIndex = 0; Kind = 'InPlaceUpdate'; Shape = 'Add'; TargetVersion = '1.0'; PullRequestNumber = 42
              Branch = 'example-1.5'; OriginalHeadSha = ('b' * 40); BaseSha = ('b' * 40); ExpectedTitle = 'New package: Acme.Tool version 1.0'
              Deletions = @(); PlanHash = ('1' * 64); ContentHash = ('2' * 64); Status = 'UpdatedPullRequest'; Commit = ''
            })
        }
        'bypass-zwsp-1111' = [ordered]@{
          PlanKey = 'bypass-zwsp-1111'; SnapshotId = 3; PackageIdentifier = 'Acme.Tool'; PackageVersion = '1.0'; SourceVersion = '1.0'; TargetBinding = $BindingBad
          Actions = @([ordered]@{
              ActionIndex = 0; Kind = 'InPlaceUpdate'; Shape = 'Add'; TargetVersion = '1.0'; PullRequestNumber = 42
              Branch = 'example-1.5'; OriginalHeadSha = ('b' * 40); BaseSha = ('b' * 40); ExpectedTitle = 'New package: Acme.Tool version 1.0'
              Deletions = @(); PlanHash = ('1' * 64); ContentHash = ('2' * 64); Status = ("UpdatedPullRequest" + "`u{200B}"); Commit = ''
            })
        }
        'bypass-sub-1111' = [ordered]@{
          PlanKey = 'bypass-sub-1111'; SnapshotId = 3; PackageIdentifier = 'Acme.Tool'; PackageVersion = '1.0'; SourceVersion = '1.0'; TargetBinding = $BindingBad
          Actions = @([ordered]@{
              ActionIndex = 0; Kind = 'InPlaceUpdate'; Shape = 'Add'; TargetVersion = '1.0'; PullRequestNumber = 42
              Branch = 'example-1.5'; OriginalHeadSha = ('b' * 40); BaseSha = ('b' * 40); ExpectedTitle = 'New package: Acme.Tool version 1.0'
              Deletions = @(); PlanHash = ('1' * 64); ContentHash = ('2' * 64); Status = 'Submitted'; Commit = ''
            })
        }
        'bypass-kind-zwsp-1111' = [ordered]@{
          PlanKey = 'bypass-kind-zwsp-1111'; SnapshotId = 3; PackageIdentifier = 'Acme.Tool'; PackageVersion = '1.0'; SourceVersion = '1.0'; TargetBinding = $BindingBad
          Actions = @([ordered]@{
              ActionIndex = 0; Kind = ("InPlaceUpdate" + "`u{200B}"); Shape = 'Add'; TargetVersion = '1.0'; PullRequestNumber = 42
              Branch = 'example-1.5'; OriginalHeadSha = ('b' * 40); BaseSha = ('b' * 40); ExpectedTitle = 'New package: Acme.Tool version 1.0'
              Deletions = @(); PlanHash = ('1' * 64); ContentHash = ('2' * 64); Status = 'UpdatedPullRequest'; Commit = ''
            })
        }
        'bypass-branch-zwsp-1111' = [ordered]@{
          PlanKey = 'bypass-branch-zwsp-1111'; SnapshotId = 3; PackageIdentifier = 'Acme.Tool'; PackageVersion = '1.0'; SourceVersion = '1.0'; TargetBinding = $BindingBad
          Actions = @([ordered]@{
              ActionIndex = 0; Kind = 'BranchAction'; Shape = 'Add'; TargetVersion = '1.0'
              Branch = 'dumplings/acme-1.0'; BaseSha = ('b' * 40); Message = 'New package: Acme.Tool version 1.0'
              Deletions = @(); PlanHash = ('1' * 64); ContentHash = ('2' * 64); Status = ("Submitted" + "`u{200B}"); Commit = ''
            })
        }
        'bypass-branch-array-1111' = [ordered]@{
          PlanKey = 'bypass-branch-array-1111'; SnapshotId = 3; PackageIdentifier = 'Acme.Tool'; PackageVersion = '1.0'; SourceVersion = '1.0'; TargetBinding = $BindingBad
          Actions = @([ordered]@{
              ActionIndex = 0; Kind = 'BranchAction'; Shape = 'Add'; TargetVersion = '1.0'
              Branch = 'dumplings/acme-1.0'; BaseSha = ('b' * 40); Message = 'New package: Acme.Tool version 1.0'
              Deletions = @(); PlanHash = ('1' * 64); ContentHash = ('2' * 64); Status = @('Submitted'); Commit = ('c' * 40)
            })
        }
        'bypass-branch-updpr-1111' = [ordered]@{
          PlanKey = 'bypass-branch-updpr-1111'; SnapshotId = 3; PackageIdentifier = 'Acme.Tool'; PackageVersion = '1.0'; SourceVersion = '1.0'; TargetBinding = $BindingBad
          Actions = @([ordered]@{
              ActionIndex = 0; Kind = 'BranchAction'; Shape = 'Add'; TargetVersion = '1.0'
              Branch = 'dumplings/acme-1.0'; BaseSha = ('b' * 40); Message = 'New package: Acme.Tool version 1.0'
              Deletions = @(); PlanHash = ('1' * 64); ContentHash = ('2' * 64); Status = 'UpdatedPullRequest'; Commit = ('c' * 40); PullRequestNumber = 42
            })
        }
        'bypass-multi-mixed-1111' = [ordered]@{
          PlanKey = 'bypass-multi-mixed-1111'; SnapshotId = 3; PackageIdentifier = 'Acme.Tool'; PackageVersion = '1.5'; SourceVersion = '1.5'; TargetBinding = $BindingBad
          Actions = @(
            [ordered]@{
              ActionIndex = 0; Kind = 'BranchAction'; Shape = 'Add'; TargetVersion = '1.5'
              Branch = 'dumplings/acme-1.5'; BaseSha = ('b' * 40); Message = 'New version: Acme.Tool version 1.5'
              Deletions = @(); PlanHash = ('1' * 64); ContentHash = ('2' * 64); Status = 'Submitted'; Commit = ('c' * 40); PullRequestNumber = 50
            }
            [ordered]@{
              ActionIndex = 1; Kind = 'UnknownKind'; Shape = 'Remove'; RemoveVersion = '1.2'
              Branch = 'dumplings/remove-1.2'; BaseSha = ('b' * 40); Message = 'Remove'
              Deletions = @(); PlanHash = ('3' * 64); ContentHash = ''; Status = 'Submitted'; Commit = ''
            }
          )
        }
        'bypass-multi-remove-1111' = [ordered]@{
          PlanKey = 'bypass-multi-remove-1111'; SnapshotId = 3; PackageIdentifier = 'Acme.Tool'; PackageVersion = '1.5'; SourceVersion = '1.5'; TargetBinding = $BindingBad
          Actions = @(
            [ordered]@{
              ActionIndex = 0; Kind = 'BranchAction'; Shape = 'Remove'; RemoveVersion = '1.2'
              Branch = 'dumplings/remove-1.2'; BaseSha = ('b' * 40); Message = 'Remove'
              Deletions = @(); PlanHash = ('1' * 64); ContentHash = ''; Status = 'Prepared'; Commit = $null
            }
            [ordered]@{
              ActionIndex = 1; Kind = 'UnknownKind'; Shape = 'Add'; TargetVersion = '1.5'
              Branch = 'dumplings/acme-1.5'; BaseSha = ('b' * 40); Message = 'Add'
              Deletions = @(); PlanHash = ('3' * 64); ContentHash = ('4' * 64); Status = 'Submitted'; Commit = ''
            }
          )
        }
        'malformed-merged-2222' = [ordered]@{
          PlanKey = 'malformed-merged-2222'; SnapshotId = 3; PackageIdentifier = 'Acme.Tool'; PackageVersion = '1.0'; SourceVersion = '1.0'; TargetBinding = $BindingBad
          Actions = @([ordered]@{
              ActionIndex = 0; Kind = 'InPlaceUpdate'; Shape = 'Add'; TargetVersion = '1.0'; PullRequestNumber = 42
              Branch = 'example-1.5'; OriginalHeadSha = ('b' * 40); BaseSha = ('b' * 40); ExpectedTitle = 'New package: Acme.Tool version 1.0'
              Deletions = @(); PlanHash = ('1' * 64); ContentHash = ('2' * 64); Status = 'AwaitingTitle'; Commit = ('c' * 40)
            })
        }
      }
    }
    $CapturedLogs = [Collections.Generic.List[string]]::new()
    Mock -ModuleName WinGet.Publication New-DumplingsTaskLogger {
      param($Context)
      $ListRef = $CapturedLogs
      return { param($Msg, $Level) $ListRef.Add([string]$Msg) }.GetNewClosure()
    }
    $HBad.Task | Add-Member NoteProperty Services @{ publish = @($HBad.Publication) } -Force
    $HBad.Task | Add-Member NoteProperty PublicationResults ([Collections.Generic.List[object]]::new()) -Force
    $Script:InvalidClaimCalls = 0
    $Script:InvalidSaveCalls = 0
    Mock -ModuleName WinGet.Publication Request-WinGetPublicationClaim {
      param($Publication, $Task, $Target, $Identifier, $BaseRef)
      $Script:InvalidClaimCalls++
      return @{ Acquired = $true; Owner = $Task.Name }
    }
    Mock -ModuleName WinGet.Publication Save-DumplingsTaskData { $Script:InvalidSaveCalls++ }
    InModuleScope WinGet.Publication -Parameters @{ Task = $HBad.Task } {
      param($Task)
      Set-StrictMode -Version 3.0
      try { Resume-DumplingsTaskPublicationPlan -Context $Task } finally { Set-StrictMode -Off }
    }
    $HBad.Task.PublicationResults.Count | Should -Be 0
    $Script:SavedData.Contains('Publications') | Should -BeFalse
    # malformed-merged-2222 is a structurally valid AwaitingTitle plan (so it acquires claim once);
    # all 10 structurally malformed plans must acquire ZERO claims and perform ZERO saves!
    $Script:InvalidClaimCalls | Should -Be 1 -Because 'only structurally valid malformed-merged-2222 should acquire a claim; all 10 invalid plans must fail pre-validation before claim acquisition'
    $Script:InvalidSaveCalls | Should -Be 0 -Because 'invalid plans and failed reconciliation must perform zero state saves'
    foreach ($K in 'unk-status-1111', 'bypass-upd-1111', 'bypass-zwsp-1111', 'bypass-sub-1111', 'bypass-kind-zwsp-1111', 'bypass-branch-zwsp-1111', 'bypass-branch-array-1111', 'bypass-branch-updpr-1111', 'bypass-multi-mixed-1111', 'bypass-multi-remove-1111', 'malformed-merged-2222') {
      $Script:SavedData.PendingPublicationPlans.Contains($K) | Should -BeTrue -Because $K
    }
    @($HBad.Repo.Calls | Where-Object { $_.Kind -in 'commit', 'title-default', 'title-token' }).Count | Should -Be 0
    ($CapturedLogs -join "`n") | Should -Not -Match 'ghp_1234567890abcdef123456|MYSECRET123456789|YWJjMTIzNDU2'
    @($CapturedLogs | Where-Object { $_ -match "`n|`r" }).Count | Should -Be 0

    # 2b. Malformed older 2-action InPlaceUpdate plan must NEVER be pruned by a newer valid settlement;
    # malformed newer competing plan (Status=@('Prepared')) must NEVER defer a valid older competing plan;
    # and no-mutation AwaitingTitle reconciliation must reject mismatched PR number (#99 returned for #42)!
    $HMalfGuard = New-AuthorTokenHarness -Author 'spectopo'
    $HMalfGuard.Repo.Pull.head.sha = ('b' * 40)
    $HMalfGuard.Repo.Pull.title = 'New package: Acme.Guard version 1.0'
    $HMalfGuard.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
    $BindingGuard = Get-WinGetPublicationBinding -Publication $HMalfGuard.Publication
    $AddGuard = [ordered]@{ 'manifests/a/Acme/Guard/1.2/Acme.Guard.yaml' = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("PackageIdentifier: Acme.Guard`n")) }
    $Script:SavedData = [ordered]@{
      PendingPublicationPlans = [ordered]@{
        'malf-old-2act' = [ordered]@{
          PlanKey = 'malf-old-2act'; SnapshotId = 1; PackageIdentifier = 'Acme.Guard'; PackageVersion = '1.1'; SourceVersion = '1.1'; TargetBinding = $BindingGuard
          Actions = @(
            [ordered]@{ ActionIndex = 0; Kind = 'InPlaceUpdate'; PullRequestNumber = 42; Branch = 'example-1.5'; Status = 'Prepared' }
            [ordered]@{ ActionIndex = 1; Kind = 'InPlaceUpdate'; PullRequestNumber = 42; Branch = 'example-1.5'; Status = 'Prepared' }
          )
        }
        'valid-mid' = [ordered]@{
          PlanKey = 'valid-mid'; SnapshotId = 3; PackageIdentifier = 'Acme.Guard'; PackageVersion = '1.2'; SourceVersion = '1.2'; TargetBinding = $BindingGuard
          Actions = @([ordered]@{ ActionIndex = 0; Kind = 'InPlaceUpdate'; Shape = 'Add'; TargetVersion = '1.2'; PullRequestNumber = 42; Branch = 'example-1.5'; OriginalHeadSha = ('b' * 40); BaseSha = ('b' * 40); ExpectedTitle = 'New package: Acme.Guard version 1.2'; Deletions = @(); AdditionsBase64 = $AddGuard; PlanHash = ('1' * 64); ContentHash = ('2' * 64); Status = 'Prepared'; Commit = $null; ReferencePolicy = 'PendingPackage' })
        }
        'malf-new-arr' = [ordered]@{
          PlanKey = 'malf-new-arr'; SnapshotId = 9; PackageIdentifier = 'Acme.Guard'; PackageVersion = '1.9'; SourceVersion = '1.9'; TargetBinding = $BindingGuard
          Actions = @([ordered]@{ ActionIndex = 0; Kind = 'InPlaceUpdate'; Shape = 'Add'; TargetVersion = '1.9'; PullRequestNumber = 42; Branch = 'example-1.5'; OriginalHeadSha = ('b' * 40); BaseSha = ('b' * 40); ExpectedTitle = 'New package: Acme.Guard version 1.9'; Deletions = @(); AdditionsBase64 = $AddGuard; PlanHash = ('3' * 64); ContentHash = ('4' * 64); Status = @('Prepared'); Commit = $null; ReferencePolicy = 'PendingPackage' })
        }
        'malf-new-badb64' = [ordered]@{
          PlanKey = 'malf-new-badb64'; SnapshotId = 10; PackageIdentifier = 'Acme.Guard'; PackageVersion = '1.10'; SourceVersion = '1.10'; TargetBinding = $BindingGuard
          Actions = @([ordered]@{ ActionIndex = 0; Kind = 'InPlaceUpdate'; Shape = 'Add'; TargetVersion = '1.10'; PullRequestNumber = 42; Branch = 'example-1.5'; OriginalHeadSha = ('b' * 40); BaseSha = ('b' * 40); ExpectedTitle = 'New package: Acme.Guard version 1.10'; Deletions = @(); AdditionsBase64 = [ordered]@{ 'manifests/a/Acme/Guard/1.10/Acme.Guard.yaml' = '!!!not-valid-base64!!!' }; PlanHash = ('5' * 64); ContentHash = ('6' * 64); Status = 'Prepared'; Commit = $null; ReferencePolicy = 'PendingPackage' })
        }
        'malf-missing-adds' = [ordered]@{
          PlanKey = 'malf-missing-adds'; SnapshotId = 11; PackageIdentifier = 'Acme.Guard'; PackageVersion = '1.11'; SourceVersion = '1.11'; TargetBinding = $BindingGuard
          Actions = @([ordered]@{ ActionIndex = 0; Kind = 'InPlaceUpdate'; Shape = 'Add'; TargetVersion = '1.11'; PullRequestNumber = 42; Branch = 'example-1.5'; OriginalHeadSha = ('b' * 40); BaseSha = ('b' * 40); ExpectedTitle = 'New package: Acme.Guard version 1.11'; Deletions = @('manifests/a/Acme/Guard/1.0/Acme.Guard.yaml'); PlanHash = ('7' * 64); ContentHash = ('8' * 64); Status = 'Prepared'; Commit = $null; ReferencePolicy = 'PendingPackage' })
        }
      }
    }
    Mock -ModuleName WinGet.Publication Request-WinGetPublicationClaim { param($Publication, $Task, $Target, $Identifier, $BaseRef) @{ Acquired = $true; Owner = $Task.Name } }
    Mock -ModuleName WinGet.Publication Save-DumplingsTaskData { }
    $HMalfGuard.Task | Add-Member NoteProperty Services @{ publish = @($HMalfGuard.Publication) } -Force
    $HMalfGuard.Task | Add-Member NoteProperty PublicationResults ([Collections.Generic.List[object]]::new()) -Force
    Resume-DumplingsTaskPublicationPlan -Context $HMalfGuard.Task
    $HMalfGuard.Task.PublicationResults.Count | Should -Be 1 -Because 'malformed newer plans (@("Prepared"), bad Base64, missing additions) must not defer valid-mid'
    $HMalfGuard.Task.PublicationResults[0].Status | Should -BeExactly 'UpdatedPullRequest'
    $Script:SavedData.PendingPublicationPlans.Contains('valid-mid') | Should -BeFalse
    $Script:SavedData.PendingPublicationPlans.Contains('malf-old-2act') | Should -BeTrue -Because 'malformed 2-action InPlaceUpdate plan must not be pruned by sibling settlement'
    $Script:SavedData.PendingPublicationPlans.Contains('malf-new-arr') | Should -BeTrue
    $Script:SavedData.PendingPublicationPlans.Contains('malf-new-badb64') | Should -BeTrue
    $Script:SavedData.PendingPublicationPlans.Contains('malf-missing-adds') | Should -BeTrue

    # No-mutation AwaitingTitle reconciliation must reject mismatched PR number (#99) AND lossy float number (42.4)
    foreach ($BadPrNum in 99, 42.4) {
      $HPrNum = New-AuthorTokenHarness -Author 'SpecterShell'
      $HPrNum.Repo.Pull.number = $BadPrNum
      $HPrNum.Repo.Pull.head.sha = ('c' * 40)
      $HPrNum.Repo.Pull.title = 'New package: Acme.Num version 1.0'
      $HPrNum.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
      $BindingNum = Get-WinGetPublicationBinding -Publication $HPrNum.Publication
      $Script:SavedData = [ordered]@{
        PendingPublicationPlans = [ordered]@{
          'num-mismatch-1111' = [ordered]@{
            PlanKey = 'num-mismatch-1111'; SnapshotId = 3; PackageIdentifier = 'Acme.Num'; PackageVersion = '1.0'; SourceVersion = '1.0'; TargetBinding = $BindingNum
            Actions = @([ordered]@{ ActionIndex = 0; Kind = 'InPlaceUpdate'; Shape = 'Add'; TargetVersion = '1.0'; PullRequestNumber = 42; Branch = 'example-1.5'; OriginalHeadSha = ('b' * 40); BaseSha = ('b' * 40); ExpectedTitle = 'New package: Acme.Num version 1.0'; Deletions = @(); PlanHash = ('1' * 64); ContentHash = ('2' * 64); Status = 'AwaitingTitle'; Commit = ('c' * 40) })
          }
        }
      }
      $HPrNum.Task | Add-Member NoteProperty Services @{ publish = @($HPrNum.Publication) } -Force
      $HPrNum.Task | Add-Member NoteProperty PublicationResults ([Collections.Generic.List[object]]::new()) -Force
      Resume-DumplingsTaskPublicationPlan -Context $HPrNum.Task
      $HPrNum.Task.PublicationResults.Count | Should -Be 0 -Because "PR number $BadPrNum must not match expected 42"
      $Script:SavedData.PendingPublicationPlans.Contains('num-mismatch-1111') | Should -BeTrue -Because "PR number $BadPrNum must remain pending"
    }

    # Fresh Path 1 in-place publication must reject returned PR with mismatched number (#99) or mismatched head branch
    $HFreshBad = New-AuthorTokenHarness -Author 'spectopo'
    $HFreshBad.Repo.Pull = New-AuthorTokenPullRequest -Author 'spectopo' -Number 99 -HeadBranch 'other-branch' -HeadSha ('b' * 40)
    $Script:ActiveRef = $HFreshBad.Reference
    Mock Find-WinGetPublicationReference -ModuleName WinGet.Publication { $Script:ActiveRef }
    { Invoke-WinGetManifestPublication -Publication $HFreshBad.Publication -Task $HFreshBad.Task } | Should -Throw '*no longer matches*'
    @($HFreshBad.Repo.Calls | Where-Object { $_.Kind -in 'commit', 'title-default', 'title-token' }).Count | Should -Be 0

    # 3. Post-title verification must reject changed head, wrong PR number, closed-unmerged PR, and unsatisfied old title — retaining current AND older sibling plans!
    foreach ($PostCase in @(
        @{ Label = 'changed-head'; Ret = { param($N, $T) New-AuthorTokenPullRequest -Author 'spectopo' -Title $T -HeadSha ('f' * 40) }; ExpectLog = 'head or coordinates changed' }
        @{ Label = 'wrong-pr-number'; Ret = { param($N, $T) New-AuthorTokenPullRequest -Author 'spectopo' -Title $T -Number 99 -HeadSha ('b' * 40) }; ExpectLog = 'does not match expected PR #42' }
        @{ Label = 'closed-unmerged'; Ret = { param($N, $T) $P = New-AuthorTokenPullRequest -Author 'spectopo' -Title $T -HeadSha ('b' * 40); $P.state = 'closed'; $P.merged = $false; return $P }; ExpectLog = 'closed without merge evidence' }
        @{ Label = 'unsatisfied-old-title'; Ret = { param($N, $T) return $null }; ExpectLog = 'title does not satisfy' }
      )) {
      $CapturedLogs.Clear()
      $HStale = New-AuthorTokenHarness -Author 'spectopo' -OnSetTitleDefault $PostCase.Ret
      $HStale.Repo.Pull.head.sha = ('b' * 40)
      $HStale.Repo.Pull.title = 'New package: Acme.Stale version 1.0'
      $HStale.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
      $BindingStale = Get-WinGetPublicationBinding -Publication $HStale.Publication
      $Script:SavedData = [ordered]@{
        PendingPublicationPlans = [ordered]@{
          'stale-older-1111' = [ordered]@{
            PlanKey = 'stale-older-1111'; SnapshotId = 2; PackageIdentifier = 'Acme.Stale'; PackageVersion = '1.0.5'; SourceVersion = '1.0.5'; TargetBinding = $BindingStale
            Actions = @([ordered]@{ ActionIndex = 0; Kind = 'InPlaceUpdate'; Shape = 'Add'; TargetVersion = '1.0.5'; PullRequestNumber = 42; Branch = 'example-1.5'; OriginalHeadSha = ('a' * 40); BaseSha = ('a' * 40); ExpectedTitle = 'New package: Acme.Stale version 1.0.5'; Deletions = @(); PlanHash = ('1' * 64); ContentHash = ('2' * 64); Status = 'AwaitingTitle'; Commit = ('a' * 40) })
          }
          'stale-curr-2222' = [ordered]@{
            PlanKey = 'stale-curr-2222'; SnapshotId = 4; PackageIdentifier = 'Acme.Stale'; PackageVersion = '1.1'; SourceVersion = '1.1'; TargetBinding = $BindingStale
            Actions = @([ordered]@{ ActionIndex = 0; Kind = 'InPlaceUpdate'; Shape = 'Add'; TargetVersion = '1.1'; PullRequestNumber = 42; Branch = 'example-1.5'; OriginalHeadSha = ('a' * 40); BaseSha = ('a' * 40); ExpectedTitle = 'New package: Acme.Stale version 1.1'; Deletions = @(); PlanHash = ('3' * 64); ContentHash = ('4' * 64); Status = 'AwaitingTitle'; Commit = ('b' * 40); ReferencePolicy = 'PendingPackage' })
          }
        }
      }
      $HStale.Task | Add-Member NoteProperty Services @{ publish = @($HStale.Publication) } -Force
      $HStale.Task | Add-Member NoteProperty PublicationResults ([Collections.Generic.List[object]]::new()) -Force
      Resume-DumplingsTaskPublicationPlan -Context $HStale.Task
      @($HStale.Repo.Calls | Where-Object Kind -EQ 'title-default').Count | Should -Be 1 -Because $PostCase.Label
      $HStale.Task.PublicationResults.Count | Should -Be 0 -Because $PostCase.Label
      $Script:SavedData.PendingPublicationPlans.Contains('stale-curr-2222') | Should -BeTrue -Because $PostCase.Label
      $Script:SavedData.PendingPublicationPlans.Contains('stale-older-1111') | Should -BeTrue -Because $PostCase.Label
      ($CapturedLogs -join "`n") | Should -Match $PostCase.ExpectLog -Because $PostCase.Label
    }

    # 4. StrictMode v3 self-PR overlap check with added files omitting previous_filename must succeed cleanly
    $HStrict = New-AuthorTokenHarness -Author 'spectopo'
    $HStrict.Repo.Pull.head.sha = ('b' * 40)
    $HStrict.Repo.Pull.title = 'New package: Acme.Strict version 1.0'
    $OtherSelfPr = [pscustomobject]@{
      number = 99; state = 'open'; draft = $false; merged = $false; user = @{ login = 'spectopo' }
      head = @{ ref = 'other-branch'; sha = ('d' * 40); repo = @{ id = 200; default_branch = 'master' } }
      base = @{ ref = 'master'; sha = ('a' * 40); repo = @{ id = 100 } }
      Files = @([pscustomobject]@{ filename = 'manifests/a/Acme/Strict/0.9/Acme.Strict.yaml'; status = 'added' })
    }
    $HStrict.Repo | Add-Member NoteProperty OtherPr $OtherSelfPr -Force
    $HStrict.Publication.PullRequest | Add-Member ScriptMethod FindPackagePullRequests { param($Id, $Ver, $Limit, $Strict) @($this.Pull, $this.OtherPr) } -Force
    $HStrict.Publication.PullRequest | Add-Member ScriptMethod GetPullRequest { param($Num) if ($Num -eq 99) { return $this.OtherPr }; return $this.Pull } -Force
    $HStrict.Publication.PullRequest | Add-Member ScriptMethod GetPullRequestFiles { param($Num) if ($Num -eq 99) { return $this.OtherPr.Files }; return $this.Pull.Files } -Force
    $HStrict.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
    $BindingStrict = Get-WinGetPublicationBinding -Publication $HStrict.Publication
    $AddStrict = [ordered]@{ 'manifests/a/Acme/Strict/1.1/Acme.Strict.yaml' = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("PackageIdentifier: Acme.Strict`n")) }
    $Script:SavedData = [ordered]@{
      PendingPublicationPlans = [ordered]@{
        'strict-self-1111' = [ordered]@{
          PlanKey = 'strict-self-1111'; SnapshotId = 3; PackageIdentifier = 'Acme.Strict'; PackageVersion = '1.1'; SourceVersion = '1.1'; TargetBinding = $BindingStrict
          Actions = @([ordered]@{ ActionIndex = 0; Kind = 'InPlaceUpdate'; Shape = 'Add'; TargetVersion = '1.1'; PullRequestNumber = 42; Branch = 'example-1.5'; OriginalHeadSha = ('b' * 40); BaseSha = ('b' * 40); ExpectedTitle = 'New package: Acme.Strict version 1.1'; Deletions = @(); AdditionsBase64 = $AddStrict; PlanHash = ('1' * 64); ContentHash = ('2' * 64); Status = 'Prepared'; Commit = $null; ReferencePolicy = 'PendingPackage' })
        }
      }
    }
    $HStrict.Task | Add-Member NoteProperty Services @{ publish = @($HStrict.Publication) } -Force
    InModuleScope WinGet.Publication -Parameters @{ Task = $HStrict.Task } {
      param($Task)
      Set-StrictMode -Version 3.0
      try { Resume-DumplingsTaskPublicationPlan -Context $Task } finally { Set-StrictMode -Off }
    }
    $Script:SavedData.Contains('PendingPublicationPlans') | Should -BeFalse

    # 5. Legacy fallback TOCTOU: PR head changes between initial GetPullRequest and re-read after GetPullRequestFiles -> rejected!
    $HToctou = New-AuthorTokenHarness -Author 'spectopo'
    $HToctou.Repo.Pull.head.sha = ('b' * 40)
    $HToctou.Repo.Pull.changed_files = 3
    $HToctou.Repo.Pull.title = 'New package: algoprog.Hydor version 0.157.0'
    $Script:ToctouGets = 0
    $ToctouFiles = @(
      @{ filename = 'manifests/a/algoprog/Hydor/0.157.0/algoprog.Hydor.yaml'; status = 'added' }
      @{ filename = 'manifests/a/algoprog/Hydor/0.157.0/algoprog.Hydor.installer.yaml'; status = 'added' }
      @{ filename = 'manifests/a/algoprog/Hydor/0.157.0/algoprog.Hydor.locale.en-US.yaml'; status = 'added' }
    )
    $HToctou.Publication.PullRequest | Add-Member ScriptMethod GetPullRequest {
      param($Num)
      $Script:ToctouGets++
      if ($Script:ToctouGets -ge 2) {
        $Moved = New-AuthorTokenPullRequest -Author 'spectopo' -Title 'New package: algoprog.Hydor version 0.157.0' -HeadSha ('9' * 40)
        $Moved.changed_files = 3
        return $Moved
      }
      return $this.Pull
    } -Force
    $HToctou.Publication.PullRequest | Add-Member ScriptMethod GetPullRequestFiles { param($Num) $ToctouFiles }.GetNewClosure() -Force
    $HToctou.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
    $BindingToctou = Get-WinGetPublicationBinding -Publication $HToctou.Publication
    $AddToctou = [ordered]@{ 'manifests/a/algoprog/Hydor/0.158.0/algoprog.Hydor.yaml' = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("PackageIdentifier: algoprog.Hydor`nPackageVersion: 0.158.0`n")) }
    $Script:SavedData = [ordered]@{
      PendingPublicationPlans = [ordered]@{
        'toctou-1111' = [ordered]@{
          PlanKey = 'toctou-1111'; SnapshotId = 3; PackageIdentifier = 'algoprog.Hydor'; PackageVersion = '0.158.0'; SourceVersion = '0.158.0'; TargetBinding = $BindingToctou
          Actions = @([ordered]@{ ActionIndex = 0; Kind = 'InPlaceUpdate'; Shape = 'Add'; TargetVersion = '0.158.0'; PullRequestNumber = 42; Branch = 'example-1.5'; OriginalHeadSha = ('b' * 40); BaseSha = ('b' * 40); ExpectedTitle = 'New package: algoprog.Hydor version 0.158.0'; Deletions = @(); AdditionsBase64 = $AddToctou; PlanHash = ('1' * 64); ContentHash = ('2' * 64); Status = 'Prepared'; Commit = $null })
        }
      }
    }
    $HToctou.Task | Add-Member NoteProperty Services @{ publish = @($HToctou.Publication) } -Force
    Resume-DumplingsTaskPublicationPlan -Context $HToctou.Task
    $Script:ToctouGets | Should -Be 2 -Because 'legacy fallback must re-fetch PR coordinates after reading PR files'
    @($HToctou.Repo.Calls | Where-Object Kind -EQ 'commit').Count | Should -Be 0
    $Script:SavedData.PendingPublicationPlans.Contains('toctou-1111') | Should -BeTrue

    # 6. Competing Prepared plans with tied max snapshots (two at SnapshotId=5) + strictly older (SnapshotId=3):
    # strictly older plan stays deferred when max fails, while tied max plans are NOT deferred as older and neither is pruned!
    $HComp = New-AuthorTokenHarness -Author 'spectopo'
    $HComp.Repo.Pull.head.sha = ('b' * 40)
    $HComp.Repo.Pull.title = 'New package: Acme.Comp version 1.0'
    $HComp.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
    $BindingComp = Get-WinGetPublicationBinding -Publication $HComp.Publication
    $AddComp = [ordered]@{ 'manifests/a/Acme/Comp/1.1/Acme.Comp.yaml' = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("PackageIdentifier: Acme.Comp`n")) }
    $Script:SavedData = [ordered]@{
      PendingPublicationPlans = [ordered]@{
        'comp-old-1111' = [ordered]@{
          PlanKey = 'comp-old-1111'; SnapshotId = 3; PackageIdentifier = 'Acme.Comp'; PackageVersion = '1.1'; SourceVersion = '1.1'; TargetBinding = $BindingComp
          Actions = @([ordered]@{ ActionIndex = 0; Kind = 'InPlaceUpdate'; Shape = 'Add'; TargetVersion = '1.1'; PullRequestNumber = 42; Branch = 'example-1.5'; OriginalHeadSha = ('b' * 40); BaseSha = ('b' * 40); ExpectedTitle = 'New package: Acme.Comp version 1.1'; Deletions = @(); AdditionsBase64 = $AddComp; PlanHash = ('1' * 64); ContentHash = ('2' * 64); Status = 'Prepared'; Commit = $null; ReferencePolicy = 'PendingPackage' })
        }
        'comp-tie-a-2222' = [ordered]@{
          PlanKey = 'comp-tie-a-2222'; SnapshotId = 5; PackageIdentifier = 'Acme.Comp'; PackageVersion = '1.2a'; SourceVersion = '1.2a'; TargetBinding = $BindingComp
          Actions = @([ordered]@{ ActionIndex = 0; Kind = 'InPlaceUpdate'; Shape = 'Add'; TargetVersion = '1.2a'; PullRequestNumber = 42; Branch = 'example-1.5'; OriginalHeadSha = ('b' * 40); BaseSha = ('b' * 40); ExpectedTitle = 'New package: Acme.Comp version 1.2a'; Deletions = @(); AdditionsBase64 = $AddComp; PlanHash = ('3' * 64); ContentHash = ('4' * 64); Status = 'Prepared'; Commit = $null; ReferencePolicy = 'PendingPackage' })
        }
        'comp-tie-b-3333' = [ordered]@{
          PlanKey = 'comp-tie-b-3333'; SnapshotId = 5; PackageIdentifier = 'Acme.Comp'; PackageVersion = '1.2b'; SourceVersion = '1.2b'; TargetBinding = $BindingComp
          Actions = @([ordered]@{ ActionIndex = 0; Kind = 'InPlaceUpdate'; Shape = 'Add'; TargetVersion = '1.2b'; PullRequestNumber = 42; Branch = 'example-1.5'; OriginalHeadSha = ('b' * 40); BaseSha = ('b' * 40); ExpectedTitle = 'New package: Acme.Comp version 1.2b'; Deletions = @(); AdditionsBase64 = $AddComp; PlanHash = ('5' * 64); ContentHash = ('6' * 64); Status = 'Prepared'; Commit = $null; ReferencePolicy = 'PendingPackage' })
        }
      }
    }
    $Script:AttemptedTitles = [Collections.Generic.List[string]]::new()
    $HComp.Publication.Writer | Add-Member ScriptMethod Commit { param($Branch, $Base, $Changes) $Script:AttemptedTitles.Add([string]$Changes.Message); throw 'Simulated transient commit failure' } -Force
    $HComp.Task | Add-Member NoteProperty Services @{ publish = @($HComp.Publication) } -Force
    InModuleScope WinGet.Publication -Parameters @{ Task = $HComp.Task } {
      param($Task)
      Set-StrictMode -Version 3.0
      try { Resume-DumplingsTaskPublicationPlan -Context $Task } finally { Set-StrictMode -Off }
    }
    $Script:AttemptedTitles | Should -Not -Contain 'New package: Acme.Comp version 1.1'
    $Script:AttemptedTitles | Should -Contain 'New package: Acme.Comp version 1.2a'
    $Script:AttemptedTitles | Should -Contain 'New package: Acme.Comp version 1.2b'
    $Script:AttemptedTitles.Count | Should -Be 2 -Because 'both tied max snapshots (SnapshotId=5) are tried while strictly older SnapshotId=3 stays deferred'
    $Script:SavedData.PendingPublicationPlans.Contains('comp-old-1111') | Should -BeTrue
    $Script:SavedData.PendingPublicationPlans.Contains('comp-tie-a-2222') | Should -BeTrue
    $Script:SavedData.PendingPublicationPlans.Contains('comp-tie-b-3333') | Should -BeTrue
  }

  It 'sanitizes credentials end-to-end across the recovery warning pipeline including nested Authorization Token assignments' {
    $Global:DumplingsPreference = @{ EnableWrite = $true; EnableSubmit = $true; Dry = $false }
    $Global:DumplingsSecret = [ordered]@{}
    $HWarn = New-AuthorTokenHarness -Author 'spectopo'
    $HWarn.Repo.Pull.head.sha = ('b' * 40)
    $HWarn.Repo.Pull.title = 'New package: Acme.Warn version 1.0'
    $HWarn.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
    $BindingWarn = Get-WinGetPublicationBinding -Publication $HWarn.Publication
    $AddWarn = [ordered]@{ 'manifests/a/Acme/Warn/1.1/Acme.Warn.yaml' = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("PackageIdentifier: Acme.Warn`nPackageVersion: 1.1`n")) }
    $WarnCases = @(
      [ordered]@{
        Err     = 'API1: token = opaque123456 Token : "opaque654321" Authorization: Bearer SchemeKeyTok99 Basic dTpw Bearer "QuotedBearer88"'
        MustNot = 'opaque123456|opaque654321|SchemeKeyTok99|dTpw|QuotedBearer88'
        Must    = @('token = \[REDACTED\]', 'Token : \[REDACTED\]', 'Authorization: Bearer \[REDACTED\]', 'Basic \[REDACTED\]', 'Bearer \[REDACTED\]')
      }
    )
    $WarnLogs = [Collections.Generic.List[string]]::new()
    Mock -ModuleName WinGet.Publication Get-DumplingsTaskData { $Script:SavedData }
    Mock -ModuleName WinGet.Publication Save-DumplingsTaskData { }
    Mock -ModuleName WinGet.Publication New-DumplingsTaskLogger {
      param($Context)
      $ListRef = $WarnLogs
      return { param($Msg, $Level) $ListRef.Add([string]$Msg) }.GetNewClosure()
    }
    $HWarn.Task | Add-Member NoteProperty Services @{ publish = @($HWarn.Publication) } -Force
    foreach ($Case in $WarnCases) {
      $WarnLogs.Clear()
      $CaseErr = $Case.Err
      $HWarn.Publication.PullRequest | Add-Member ScriptMethod GetPullRequest { param($Num) throw $CaseErr }.GetNewClosure() -Force
      $Script:SavedData = [ordered]@{
        PendingPublicationPlans = [ordered]@{
          'warn-pipe-1111' = [ordered]@{
            PlanKey = 'warn-pipe-1111'; SnapshotId = 2; PackageIdentifier = 'Acme.Warn'; PackageVersion = '1.1'; SourceVersion = '1.1'; TargetBinding = $BindingWarn
            Actions = @([ordered]@{ ActionIndex = 0; Kind = 'InPlaceUpdate'; Shape = 'Add'; TargetVersion = '1.1'; PullRequestNumber = 42; Branch = 'example-1.5'; OriginalHeadSha = ('b' * 40); BaseSha = ('b' * 40); ExpectedTitle = 'New package: Acme.Warn version 1.1'; Deletions = @(); AdditionsBase64 = $AddWarn; PlanHash = ('1' * 64); ContentHash = ('2' * 64); Status = 'Prepared'; Commit = $null; ReferencePolicy = 'PendingPackage' })
          }
        }
      }
      Resume-DumplingsTaskPublicationPlan -Context $HWarn.Task
      $WarnLogs.Count | Should -BeGreaterThan 0
      $WarnJoined = ($WarnLogs -join "`n")
      $WarnJoined | Should -Not -Match $Case.MustNot
      $WarnJoined | Should -Not -Match '<redacted>\]' -Because 'recovery pipeline must not double-redact [REDACTED] into <redacted>]'
      foreach ($Pat in $Case.Must) {
        $WarnJoined | Should -Match $Pat
      }
    }
  }

  It 'rejects malformed Prepared and AwaitingPullRequest BranchActions and empty additions before claim or commit and sanitizes rejected Shape' {
    $Global:DumplingsPreference = @{ EnableWrite = $true; EnableSubmit = $true; Dry = $false }
    $Global:DumplingsSecret = [ordered]@{}
    $HBranch = New-AuthorTokenHarness -Author 'spectopo'
    $HBranch.Publication.Config.Mode = 'Commit'
    $HBranch.Publication.Config['Branch'] = 'master'
    $HBranch.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
    $BindingBranch = Get-WinGetPublicationBinding -Publication $HBranch.Publication
    $BKeyCheck = InModuleScope WinGet.Publication -Parameters @{ B = $BindingBranch } { param($B) Get-WinGetPublicationCanonicalBindingKey -Binding $B }
    $BKeyCheck | Should -Not -BeNullOrEmpty -Because 'Commit mode binding must have a valid canonical binding key so validation is actually exercised'

    $Script:BranchClaims = 0
    $Script:BranchCommits = 0
    $BranchLogs = [Collections.Generic.List[string]]::new()
    $HBranch.Publication.Writer | Add-Member ScriptMethod Commit { param($Branch, $Base, $Changes) $Script:BranchCommits++; throw 'must never commit malformed branch action' } -Force
    Mock -ModuleName WinGet.Publication Get-DumplingsTaskData { $Script:SavedData }
    Mock -ModuleName WinGet.Publication Save-DumplingsTaskData { }
    Mock -ModuleName WinGet.Publication Request-WinGetPublicationClaim {
      param($Publication, $Task, $Target, $Identifier, $BaseRef)
      $Script:BranchClaims++
      return @{ Acquired = $true; Owner = $Task.Name }
    }
    Mock -ModuleName WinGet.Publication New-DumplingsTaskLogger {
      param($Context)
      $ListRef = $BranchLogs
      return { param($Msg, $Level) $ListRef.Add([string]$Msg) }.GetNewClosure()
    }

    $WhitespaceB64 = [ordered]@{ 'manifests/a/Acme/DelOnly/2.0/Acme.DelOnly.yaml' = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("   `n  ")) }
    $EmptyLegacyAdd = [ordered]@{ 'manifests/a/Acme/DelOnly/2.0/Acme.DelOnly.yaml' = '' }
    $Script:SavedData = [ordered]@{
      PendingPublicationPlans = [ordered]@{
        'malf-prep-missing-add' = [ordered]@{
          PlanKey = 'malf-prep-missing-add'; SnapshotId = 4; PackageIdentifier = 'Acme.DelOnly'; PackageVersion = '2.0'; SourceVersion = '2.0'; TargetBinding = $BindingBranch
          Actions = @([ordered]@{ ActionIndex = 0; Kind = 'BranchAction'; Shape = 'AddAndRemove'; TargetVersion = '2.0'; RemoveVersion = '1.0'; Branch = 'master'; BaseSha = ('b' * 40); Deletions = @('manifests/a/Acme/DelOnly/1.0/Acme.DelOnly.yaml'); PlanHash = ('1' * 64); ContentHash = ('2' * 64); Status = 'Prepared'; Commit = $null })
        }
        'malf-awaitpr-commit-dest' = [ordered]@{
          PlanKey = 'malf-awaitpr-commit-dest'; SnapshotId = 4; PackageIdentifier = 'Acme.DelOnly'; PackageVersion = '2.0'; SourceVersion = '2.0'; TargetBinding = $BindingBranch
          Actions = @([ordered]@{ ActionIndex = 0; Kind = 'BranchAction'; Shape = 'AddAndRemove'; TargetVersion = '2.0'; RemoveVersion = '1.0'; Branch = 'master'; BaseSha = ('b' * 40); Deletions = @('manifests/a/Acme/DelOnly/1.0/Acme.DelOnly.yaml'); PlanHash = ('1' * 64); ContentHash = ('2' * 64); Status = 'AwaitingPullRequest'; Commit = $null })
        }
        'malf-b64-whitespace' = [ordered]@{
          PlanKey = 'malf-b64-whitespace'; SnapshotId = 4; PackageIdentifier = 'Acme.DelOnly'; PackageVersion = '2.0'; SourceVersion = '2.0'; TargetBinding = $BindingBranch
          Actions = @([ordered]@{ ActionIndex = 0; Kind = 'BranchAction'; Shape = 'Add'; TargetVersion = '2.0'; Branch = 'master'; BaseSha = ('b' * 40); Deletions = @(); AdditionsBase64 = $WhitespaceB64; PlanHash = ('1' * 64); ContentHash = ('2' * 64); Status = 'Prepared'; Commit = $null })
        }
        'malf-legacy-empty' = [ordered]@{
          PlanKey = 'malf-legacy-empty'; SnapshotId = 4; PackageIdentifier = 'Acme.DelOnly'; PackageVersion = '2.0'; SourceVersion = '2.0'; TargetBinding = $BindingBranch
          Actions = @([ordered]@{ ActionIndex = 0; Kind = 'BranchAction'; Shape = 'Add'; TargetVersion = '2.0'; Branch = 'master'; BaseSha = ('b' * 40); Deletions = @(); Additions = $EmptyLegacyAdd; PlanHash = ('1' * 64); ContentHash = ('2' * 64); Status = 'Prepared'; Commit = $null })
        }
        'malf-hostile-shape' = [ordered]@{
          PlanKey = 'malf-hostile-shape'; SnapshotId = 4; PackageIdentifier = 'Acme.DelOnly'; PackageVersion = '2.0'; SourceVersion = '2.0'; TargetBinding = $BindingBranch
          Actions = @([ordered]@{ ActionIndex = 0; Kind = 'BranchAction'; Shape = 'AddAndRemove token = SecretShapeLeak99'; TargetVersion = '2.0'; Branch = 'master'; BaseSha = ('b' * 40); Deletions = @(); PlanHash = ('1' * 64); ContentHash = ('2' * 64); Status = 'Prepared'; Commit = $null })
        }
        'malf-remove-with-additions' = [ordered]@{
          PlanKey = 'malf-remove-with-additions'; SnapshotId = 4; PackageIdentifier = 'Acme.DelOnly'; PackageVersion = '2.0'; SourceVersion = '2.0'; TargetBinding = $BindingBranch
          Actions = @([ordered]@{ ActionIndex = 0; Kind = 'BranchAction'; Shape = 'Remove'; RemoveVersion = '1.0'; Branch = 'master'; BaseSha = ('b' * 40); Deletions = @('manifests/a/Acme/DelOnly/1.0/Acme.DelOnly.yaml'); AdditionsBase64 = $WhitespaceB64; PlanHash = ('1' * 64); ContentHash = ('2' * 64); Status = 'Prepared'; Commit = $null })
        }
      }
    }
    $HBranch.Task | Add-Member NoteProperty Services @{ publish = @($HBranch.Publication) } -Force
    Resume-DumplingsTaskPublicationPlan -Context $HBranch.Task
    $Script:BranchClaims | Should -Be 0 -Because 'all 6 malformed BranchAction plans must fail pre-validation before claim acquisition'
    $Script:BranchCommits | Should -Be 0
    foreach ($K in 'malf-prep-missing-add', 'malf-awaitpr-commit-dest', 'malf-b64-whitespace', 'malf-legacy-empty', 'malf-hostile-shape', 'malf-remove-with-additions') {
      $Script:SavedData.PendingPublicationPlans.Contains($K) | Should -BeTrue -Because $K
    }
    ($BranchLogs -join "`n") | Should -Not -Match 'SecretShapeLeak99'
    ($BranchLogs -join "`n") | Should -Match 'unsupported BranchAction shape'

    # Also verify runtime commit guard rejects AddAndRemove with valid recorded SHA + whitespace payload when writer lacks GetPlanCommit!
    $Script:SavedData = [ordered]@{
      PendingPublicationPlans = [ordered]@{
        'malf-recorded-sha-ws' = [ordered]@{
          PlanKey = 'malf-recorded-sha-ws'; SnapshotId = 5; PackageIdentifier = 'Acme.DelOnly'; PackageVersion = '2.0'; SourceVersion = '2.0'; TargetBinding = $BindingBranch
          Actions = @([ordered]@{ ActionIndex = 0; Kind = 'BranchAction'; Shape = 'AddAndRemove'; TargetVersion = '2.0'; RemoveVersion = '1.0'; Branch = 'master'; BaseSha = ('b' * 40); Commit = ('c' * 40); Deletions = @('manifests/a/Acme/DelOnly/1.0/Acme.DelOnly.yaml'); AdditionsBase64 = $WhitespaceB64; PlanHash = ('1' * 64); ContentHash = ('2' * 64); Status = 'Prepared' })
        }
      }
    }
    $HBranch.Publication.Writer.PSObject.Members.Remove('GetPlanCommit')
    Resume-DumplingsTaskPublicationPlan -Context $HBranch.Task
    $Script:BranchCommits | Should -Be 0 -Because 'runtime commit guard must reject whitespace additions even when action carries a recorded SHA and writer lacks GetPlanCommit'
    $Script:SavedData.PendingPublicationPlans.Contains('malf-recorded-sha-ws') | Should -BeTrue
  }

  It 'enforces strict positive integral PullRequestNumber across persisted actions, receipts, and saved ReferencePullRequest' {
    $Global:DumplingsPreference = @{ EnableWrite = $true; EnableSubmit = $true; Dry = $false }
    $Global:DumplingsSecret = [ordered]@{}
    $AddValid = [ordered]@{ 'manifests/a/Acme/BadPr/1.1/Acme.BadPr.yaml' = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("PackageIdentifier: Acme.BadPr`nPackageVersion: 1.1`n")) }
    Mock -ModuleName WinGet.Publication Get-DumplingsTaskData { $Script:SavedData }
    Mock -ModuleName WinGet.Publication Save-DumplingsTaskData { }

    # 1. Persisted InPlaceUpdate with 42.4, $true, @(42) must fail pre-validation with 0 API calls
    foreach ($BadPersistedPr in @(42.4, $true, @(42))) {
      $HPr = New-AuthorTokenHarness -Author 'spectopo'
      $HPr.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
      $BindingPr = Get-WinGetPublicationBinding -Publication $HPr.Publication
      $Script:BadPrFetches = 0
      $HPr.Publication.PullRequest | Add-Member ScriptMethod GetPullRequest { param($Num) $Script:BadPrFetches++; return $HPr.Repo.Pull } -Force
      $Script:SavedData = [ordered]@{
        PendingPublicationPlans = [ordered]@{
          'bad-pr-plan' = [ordered]@{
            PlanKey = 'bad-pr-plan'; SnapshotId = 2; PackageIdentifier = 'Acme.BadPr'; PackageVersion = '1.1'; SourceVersion = '1.1'; TargetBinding = $BindingPr
            Actions = @([ordered]@{ ActionIndex = 0; Kind = 'InPlaceUpdate'; Shape = 'Add'; TargetVersion = '1.1'; PullRequestNumber = $BadPersistedPr; Branch = 'example-1.5'; OriginalHeadSha = ('b' * 40); BaseSha = ('b' * 40); ExpectedTitle = 'New package: Acme.BadPr version 1.1'; Deletions = @(); AdditionsBase64 = $AddValid; PlanHash = ('1' * 64); ContentHash = ('2' * 64); Status = 'Prepared'; Commit = $null })
          }
        }
      }
      $HPr.Task | Add-Member NoteProperty Services @{ publish = @($HPr.Publication) } -Force
      Resume-DumplingsTaskPublicationPlan -Context $HPr.Task
      $Script:BadPrFetches | Should -Be 0
      $Script:SavedData.PendingPublicationPlans.Contains('bad-pr-plan') | Should -BeTrue
    }

    # 2. Receipt with PullRequestNumber = @(42) must neither prune sibling plans nor trigger supersession
    $HRecArr = New-AuthorTokenHarness -Author 'spectopo'
    $HRecArr.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
    $BindingRecArr = Get-WinGetPublicationBinding -Publication $HRecArr.Publication
    $Script:SavedData = [ordered]@{
      PendingPublicationPlans = [ordered]@{
        'valid-older-pr42' = [ordered]@{
          PlanKey = 'valid-older-pr42'; SnapshotId = 1; PackageIdentifier = 'Acme.ArrPr'; PackageVersion = '1.0'; TargetBinding = $BindingRecArr
          Actions = @([ordered]@{ ActionIndex = 0; Kind = 'InPlaceUpdate'; PullRequestNumber = 42; Branch = 'example-1.5'; AdditionsBase64 = $AddValid; Status = 'Prepared' })
        }
      }
      Publications = [ordered]@{
        'arr-rec' = [ordered]@{
          TargetId = 'winget-publication'; Mode = 'PullRequest'; PackageIdentifier = 'Acme.ArrPr'; PackageVersion = '1.1'
          Writer = $BindingRecArr.Writer; Destination = $BindingRecArr.Destination; BaseRef = 'master'; Branch = 'example-1.5'
          Commit = ('e' * 40); PullRequestNumber = @(42); Status = 'UpdatedPullRequest'; SnapshotId = 2
        }
      }
    }
    InModuleScope WinGet.Publication -Parameters @{ Task = $HRecArr.Task; Rec = $Script:SavedData.Publications['arr-rec']; Binding = $BindingRecArr; Data = $Script:SavedData } {
      param($Task, $Rec, $Binding, $Data)
      $BKey = Get-WinGetPublicationCanonicalBindingKey -Binding $Binding
      $BKey | Should -Not -BeNullOrEmpty
      Save-WinGetPublicationStateAtomically -Task $Task -Receipt $Rec -VerifiedLiveHeadSha ('e' * 40)
      $FoundSup = Find-SupersededWinGetInPlaceReceipt -Data $Data -BindingKey $BKey -Identifier 'Acme.ArrPr' -PrNumber 42 -Branch 'example-1.5' -PlanSnapshotId 1 -LiveHeadSha ('e' * 40)
      $FoundSup | Should -BeNullOrEmpty
    }
    $Script:SavedData.PendingPublicationPlans.Contains('valid-older-pr42') | Should -BeTrue

    # 3. Saved ReferencePullRequest with lossy float Number = 42.4 must NOT exempt blocking PR #42
    $HRef = New-AuthorTokenHarness -Author 'spectopo'
    $HRef.Repo.Pull.number = 42
    $HRef.Repo.Pull.state = 'open'
    $HRef.Repo.Pull.head.sha = ('c' * 40)
    $HRef.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
    $BindingRef = Get-WinGetPublicationBinding -Publication $HRef.Publication
    $AddRef = [ordered]@{ 'manifests/a/Acme/RefPr/2.0/Acme.RefPr.yaml' = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("PackageIdentifier: Acme.RefPr`nPackageVersion: 2.0`n")) }
    $Script:RefPrGets = 0
    $Script:RefCommits = 0
    $RefLogs = [Collections.Generic.List[string]]::new()
    $HRef.Publication.PullRequest | Add-Member ScriptMethod GetPullRequest { param($Num) $Script:RefPrGets++; return $HRef.Repo.Pull } -Force
    Mock -ModuleName WinGet.Publication Get-WinGetPublicationOpenPullRequests {
      return [pscustomobject]@{
        BlockingPullRequests = @([pscustomobject]@{ number = 42; state = 'open'; Files = @([pscustomobject]@{ filename = 'manifests/a/Acme/RefPr/2.0/Acme.RefPr.yaml' }) })
        SelfPullRequests     = @()
      }
    }
    Mock -ModuleName WinGet.Publication New-DumplingsTaskLogger {
      param($Context)
      $ListRef = $RefLogs
      return { param($Msg, $Level) $ListRef.Add([string]$Msg) }.GetNewClosure()
    }
    $HRef.Publication.Writer | Add-Member ScriptMethod Commit { param($Branch, $Base, $Changes) $Script:RefCommits++; throw 'must not bypass blocking PR #42 via float 42.4 reference' } -Force
    $Script:SavedData = [ordered]@{
      PendingPublicationPlans = [ordered]@{
        'float-ref-plan' = [ordered]@{
          PlanKey = 'float-ref-plan'; SnapshotId = 3; PackageIdentifier = 'Acme.RefPr'; PackageVersion = '2.0'; SourceVersion = '2.0'; TargetBinding = $BindingRef
          ReferencePullRequest = [ordered]@{ Number = 42.4; HeadSha = ('c' * 40) }
          Actions = @([ordered]@{ ActionIndex = 0; Kind = 'BranchAction'; Shape = 'Add'; TargetVersion = '2.0'; Branch = 'dumplings/acme-ref-2.0'; BaseSha = ('b' * 40); Message = 'New version: Acme.RefPr version 2.0'; Title = 'New version: Acme.RefPr version 2.0'; Deletions = @(); AdditionsBase64 = $AddRef; PlanHash = ('1' * 64); ContentHash = ('2' * 64); Status = 'Prepared'; Commit = $null })
        }
      }
    }
    $HRef.Task | Add-Member NoteProperty Services @{ publish = @($HRef.Publication) } -Force
    Resume-DumplingsTaskPublicationPlan -Context $HRef.Task
    $Script:RefPrGets | Should -Be 0 -Because 'lossy float ReferencePullRequest.Number=42.4 must be rejected before calling GetPullRequest(42)'
    $Script:RefCommits | Should -Be 0
    ($RefLogs -join "`n") | Should -Match 'Saved reference pull request metadata.*is incomplete'
    $Script:SavedData.PendingPublicationPlans.Contains('float-ref-plan') | Should -BeTrue

    # 4. Conflict detection must fail closed on float PR number 42.4 in both in-place updates and branch recovery deduplication!
    $HFloatBlk = New-AuthorTokenHarness -Author 'spectopo'
    $HFloatBlk.Repo.Pull.number = 42
    $HFloatBlk.Repo.Pull.head.sha = ('b' * 40)
    $HFloatBlk.Repo.Pull.title = 'New package: Acme.FloatBlk version 1.0'
    $HFloatBlk.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
    $BindingFloatBlk = Get-WinGetPublicationBinding -Publication $HFloatBlk.Publication
    $Script:FloatBlkCommits = 0
    $HFloatBlk.Publication.Writer | Add-Member ScriptMethod Commit { param($Branch, $Base, $Changes) $Script:FloatBlkCommits++; throw 'must not commit while float PR 42.4 blocks' } -Force
    Mock -ModuleName WinGet.Publication Get-WinGetPublicationOpenPullRequests {
      return [pscustomobject]@{
        BlockingPullRequests = @([pscustomobject]@{ number = 42.4; state = 'open'; Files = @() })
        SelfPullRequests     = @()
      }
    }
    $Script:SavedData = [ordered]@{
      PendingPublicationPlans = [ordered]@{
        'float-blk-inplace' = [ordered]@{
          PlanKey = 'float-blk-inplace'; SnapshotId = 3; PackageIdentifier = 'Acme.FloatBlk'; PackageVersion = '1.1'; SourceVersion = '1.1'; TargetBinding = $BindingFloatBlk
          Actions = @([ordered]@{ ActionIndex = 0; Kind = 'InPlaceUpdate'; Shape = 'Add'; TargetVersion = '1.1'; PullRequestNumber = 42; Branch = 'example-1.5'; OriginalHeadSha = ('b' * 40); BaseSha = ('b' * 40); ExpectedTitle = 'New package: Acme.FloatBlk version 1.1'; Deletions = @(); AdditionsBase64 = $AddValid; PlanHash = ('1' * 64); ContentHash = ('2' * 64); Status = 'Prepared'; Commit = $null; ReferencePolicy = 'PendingPackage' })
        }
      }
    }
    $HFloatBlk.Task | Add-Member NoteProperty Services @{ publish = @($HFloatBlk.Publication) } -Force
    Resume-DumplingsTaskPublicationPlan -Context $HFloatBlk.Task
    $Script:FloatBlkCommits | Should -Be 0 -Because 'in-place update for PR #42 must NOT exclude blocking PR with float number 42.4'
    $Script:SavedData.PendingPublicationPlans.Contains('float-blk-inplace') | Should -BeTrue

    $HFloatSelf = New-AuthorTokenHarness -Author 'spectopo'
    $HFloatSelf.Repo.Pull.number = 42
    $HFloatSelf.Repo.Pull.state = 'open'
    $HFloatSelf.Repo.Pull.head.sha = ('c' * 40)
    $HFloatSelf.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
    $BindingFloatSelf = Get-WinGetPublicationBinding -Publication $HFloatSelf.Publication
    $Script:FloatSelfCommits = 0
    $Script:FloatSelfOpens = 0
    $FloatSelfLogs = [Collections.Generic.List[string]]::new()
    $HFloatSelf.Publication.Writer | Add-Member ScriptMethod CreateBranch { param($Branch, $Base) } -Force
    $HFloatSelf.Publication.Writer | Add-Member ScriptMethod CreateBranchFromTarget { param($Branch, $Base, $T, $R) } -Force
    $HFloatSelf.Publication.Writer | Add-Member ScriptMethod Commit { param($Branch, $Base, $Changes) $Script:FloatSelfCommits++; return ('d' * 40) } -Force
    $HFloatSelf.Publication.PullRequest | Add-Member ScriptMethod OpenPullRequest { param($Req) $Script:FloatSelfOpens++; return [pscustomobject]@{ number = 88; html_url = 'https://github.com/upstream/winget-pkgs/pull/88'; state = 'open' } } -Force
    Mock -ModuleName WinGet.Publication New-DumplingsTaskLogger {
      param($Context)
      $ListRef = $FloatSelfLogs
      return { param($Msg, $Level) $ListRef.Add([string]$Msg) }.GetNewClosure()
    }
    Mock -ModuleName WinGet.Publication Get-WinGetPublicationOpenPullRequests {
      return [pscustomobject]@{
        BlockingPullRequests = @([pscustomobject]@{ number = 42; state = 'open'; Files = @() })
        SelfPullRequests     = @([pscustomobject]@{ number = 42.4; state = 'open'; Files = @([pscustomobject]@{ filename = 'manifests/a/Acme/RefPr/2.0/Acme.RefPr.yaml' }) })
      }
    }
    $Script:SavedData = [ordered]@{
      PendingPublicationPlans = [ordered]@{
        'float-self-dedup' = [ordered]@{
          PlanKey = 'float-self-dedup'; SnapshotId = 3; PackageIdentifier = 'Acme.RefPr'; PackageVersion = '2.0'; SourceVersion = '2.0'; TargetBinding = $BindingFloatSelf
          ReferencePullRequest = [ordered]@{ Number = 42; HeadSha = ('c' * 40) }
          Actions = @([ordered]@{ ActionIndex = 0; Kind = 'BranchAction'; Shape = 'Add'; TargetVersion = '2.0'; Branch = 'dumplings/acme-ref-2.0'; BaseSha = ('b' * 40); Message = 'New version: Acme.RefPr version 2.0'; Title = 'New version: Acme.RefPr version 2.0'; Deletions = @(); AdditionsBase64 = $AddRef; PlanHash = ('1' * 64); ContentHash = ('2' * 64); Status = 'Prepared'; Commit = $null })
        }
      }
    }
    $HFloatSelf.Task | Add-Member NoteProperty Services @{ publish = @($HFloatSelf.Publication) } -Force
    Resume-DumplingsTaskPublicationPlan -Context $HFloatSelf.Task
    $Script:FloatSelfCommits | Should -Be 0 -Because 'branch recovery must fail closed when self PR has non-integral number 42.4 instead of dropping it during deduplication'
    $Script:FloatSelfOpens | Should -Be 0
    ($FloatSelfLogs -join "`n") | Should -Match 'encountered a self pull request with invalid number'
    $Script:SavedData.PendingPublicationPlans.Contains('float-self-dedup') | Should -BeTrue
  }

  It 'rejects invalid PullRequestNumber on reconciled ExistingOwnPr, newly opened PRs, and settled BranchActions' {
    $Global:DumplingsPreference = @{ EnableWrite = $true; EnableSubmit = $true; Dry = $false }
    $Global:DumplingsSecret = [ordered]@{}
    $AddRef = [ordered]@{ 'manifests/a/Acme/OwnNum/2.0/Acme.OwnNum.yaml' = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("PackageIdentifier: Acme.OwnNum`nPackageVersion: 2.0`n")) }
    Mock -ModuleName WinGet.Publication Get-DumplingsTaskData { $Script:SavedData }
    Mock -ModuleName WinGet.Publication Save-DumplingsTaskData { }

    # 1. Reconciled ExistingOwnPr with writer repo id = 200 and invalid API PR numbers (42.4, 0, $null) must fail closed on number validation
    foreach ($BadApiNum in @(42.4, 0, $null)) {
      $HOwn = New-AuthorTokenHarness -Author 'spectopo'
      $HOwn.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
      $BindingOwn = Get-WinGetPublicationBinding -Publication $HOwn.Publication
      $WriterRepoId = [long]$HOwn.Publication.Writer.GetIdentity().RepositoryId
      $WriterRepoId | Should -Be 200
      $BadNumVal = $BadApiNum
      $OwnLogs = [Collections.Generic.List[string]]::new()
      $HOwn.Publication.PullRequest | Add-Member ScriptMethod FindPullRequests {
        param($Owner, $Branch, $Base)
        return @([pscustomobject]@{ number = $BadNumVal; html_url = 'https://github.com/upstream/winget-pkgs/pull/42'; state = 'open'; head = [pscustomobject]@{ sha = ('c' * 40); repo = [pscustomobject]@{ id = $WriterRepoId } } })
      }.GetNewClosure() -Force
      Mock -ModuleName WinGet.Publication New-DumplingsTaskLogger {
        param($Context)
        $ListRef = $OwnLogs
        return { param($Msg, $Level) $ListRef.Add([string]$Msg) }.GetNewClosure()
      }
      $Script:SavedData = [ordered]@{
        PendingPublicationPlans = [ordered]@{
          'bad-own-pr-num' = [ordered]@{
            PlanKey = 'bad-own-pr-num'; SnapshotId = 3; PackageIdentifier = 'Acme.OwnNum'; PackageVersion = '2.0'; SourceVersion = '2.0'; TargetBinding = $BindingOwn
            Actions = @([ordered]@{ ActionIndex = 0; Kind = 'BranchAction'; Shape = 'Add'; TargetVersion = '2.0'; Branch = 'dumplings/acme-own-2.0'; BaseSha = ('b' * 40); Commit = ('c' * 40); Message = 'New version: Acme.OwnNum version 2.0'; Title = 'New version: Acme.OwnNum version 2.0'; Deletions = @(); AdditionsBase64 = $AddRef; PlanHash = ('1' * 64); ContentHash = ('2' * 64); Status = 'AwaitingPullRequest' })
          }
        }
      }
      $HOwn.Task | Add-Member NoteProperty Services @{ publish = @($HOwn.Publication) } -Force
      Resume-DumplingsTaskPublicationPlan -Context $HOwn.Task
      ($OwnLogs -join "`n") | Should -Match 'Reconciled pull request for branch .* returned an invalid pull request number'
      $Script:SavedData.PendingPublicationPlans.Contains('bad-own-pr-num') | Should -BeTrue
      $Script:SavedData.Contains('Publications') | Should -BeFalse
    }

    # 2. Newly opened PR with invalid number (0) must throw before receipt persistence
    $HOpenBad = New-AuthorTokenHarness -Author 'spectopo'
    $HOpenBad.Publication.PullRequest | Add-Member ScriptMethod OpenPullRequest { param($Req) return [pscustomobject]@{ number = 0; html_url = 'https://github.com/upstream/winget-pkgs/pull/0'; state = 'open' } } -Force
    $BadReceipt = [ordered]@{ PackageIdentifier = 'Acme.OpenBad'; PackageVersion = '2.0'; Writer = $HOpenBad.Publication.Writer.GetIdentity(); Branch = 'b1'; Commit = ('c' * 40); BaseRef = 'master' }
    { InModuleScope WinGet.Publication -Parameters @{ Pub = $HOpenBad.Publication; Rec = $BadReceipt } { param($Pub, $Rec) Complete-WinGetPublicationPullRequest -Publication $Pub -Receipt $Rec } } | Should -Throw '*invalid pull request number*'

    # 3. Persisted settled BranchAction (Submitted) with invalid PR numbers (42.4, 0, $null) must NOT persist receipt or remove pending plan
    foreach ($BadSettledPr in @(42.4, 0, $null)) {
      $HSet = New-AuthorTokenHarness -Author 'spectopo'
      $HSet.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
      $BindingSet = Get-WinGetPublicationBinding -Publication $HSet.Publication
      $SetLogs = [Collections.Generic.List[string]]::new()
      Mock -ModuleName WinGet.Publication New-DumplingsTaskLogger {
        param($Context)
        $ListRef = $SetLogs
        return { param($Msg, $Level) $ListRef.Add([string]$Msg) }.GetNewClosure()
      }
      $Script:SavedData = [ordered]@{
        PendingPublicationPlans = [ordered]@{
          'bad-settled-pr' = [ordered]@{
            PlanKey = 'bad-settled-pr'; SnapshotId = 3; PackageIdentifier = 'Acme.SetBad'; PackageVersion = '2.0'; SourceVersion = '2.0'; TargetBinding = $BindingSet
            Actions = @([ordered]@{ ActionIndex = 0; Kind = 'BranchAction'; Shape = 'Add'; TargetVersion = '2.0'; Branch = 'dumplings/acme-set-2.0'; BaseSha = ('b' * 40); Commit = ('c' * 40); PullRequestNumber = $BadSettledPr; PullRequestUrl = 'https://github.com/upstream/winget-pkgs/pull/42'; PlanHash = ('1' * 64); ContentHash = ('2' * 64); Status = 'Submitted' })
          }
        }
      }
      $HSet.Task | Add-Member NoteProperty Services @{ publish = @($HSet.Publication) } -Force
      Resume-DumplingsTaskPublicationPlan -Context $HSet.Task
      ($SetLogs -join "`n") | Should -Match 'settled BranchAction \(Submitted\) has invalid PullRequestNumber'
      $Script:SavedData.PendingPublicationPlans.Contains('bad-settled-pr') | Should -BeTrue
      $Script:SavedData.Contains('Publications') | Should -BeFalse
    }
  }

  It 'rebases unpublished Prepared fork BranchAction onto ForkBaseRef head on HTTP 404 and enforces rebase safety guards' {
    $Global:DumplingsPreference = @{ EnableWrite = $true; EnableSubmit = $true; Dry = $false }
    $Global:DumplingsSecret = [ordered]@{}
    $OldBaseSha = '1' * 40
    $ForkHeadSha = '2' * 40
    $NewCommitSha = '3' * 40
    $AddManifests = [ordered]@{
      'manifests/a/Acme/Rebase/2.0/Acme.Rebase.yaml' = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("PackageIdentifier: Acme.Rebase`nPackageVersion: 2.0`n"))
    }
    $DelPaths = @('manifests/a/Acme/Rebase/1.9/Acme.Rebase.yaml', 'manifests/a/Acme/Rebase/1.9/Acme.Rebase.installer.yaml')

    # Helper to construct a fork resume harness for BranchAction 404 rebase scenarios
    $NewRebaseScenario = {
      param(
        [string]$Shape = 'Add',
        [string[]]$Deletions = @(),
        [string]$RemoveVersion = '',
        [string]$ForkHeadToReturn = $ForkHeadSha,
        [string]$FastForwardResult = 'Synced',
        [bool]$IncludeReadVersionFiles = $true,
        [string]$BranchCreateError = 'GitHub API request POST https://api.github.com/repos/SpecterShell/winget-pkgs/git/refs failed: HTTP 404 Not Found | Not Found | documentation: https://docs.github.com/rest/git/refs#create-a-reference',
        [scriptblock]$OnWriterGetHead = $null,
        [scriptblock]$OnWriterReadVersionFiles = { param($Id, $Ver, $Rev) @() },
        [scriptblock]$OnWriterReadManifestsAt = $null,
        [scriptblock]$OnUpstreamReadVersionFiles = { param($Id, $Ver, $Rev) @() }
      )
      $H = New-AuthorTokenHarness -Author 'spectopo'
      $H.Publication.Config.ForkBaseRef = 'master'
      $H.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
      $Binding = Get-WinGetPublicationBinding -Publication $H.Publication
      $State = [ordered]@{
        CreateBranchCalls = [Collections.Generic.List[object]]::new()
        CommitCalls       = [Collections.Generic.List[object]]::new()
        Events            = [Collections.Generic.List[string]]::new()
        Logs              = [Collections.Generic.List[string]]::new()
        BranchErr         = $BranchCreateError
        ForkHead          = $ForkHeadToReturn
        FastForwardRes    = $FastForwardResult
        NewCommit         = $NewCommitSha
        OnGetHead         = $OnWriterGetHead
        OnWriterRead      = $OnWriterReadVersionFiles
        OnWriterManifests = $OnWriterReadManifestsAt
        OnUpRead          = $OnUpstreamReadVersionFiles
      }
      $H.Publication.Writer | Add-Member ScriptMethod FastForward { param($Ref, $Target, $Sha, $BaseRef) return $State.FastForwardRes }.GetNewClosure() -Force
      $H.Publication.Writer | Add-Member ScriptMethod CreateBranchFromTarget {
        param($Branch, $Sha, $Target, $BaseRef)
        throw [InvalidOperationException]::new($State.BranchErr)
      }.GetNewClosure() -Force
      $H.Publication.Writer | Add-Member ScriptMethod CreateBranch {
        param($Branch, $Sha)
        $State.Events.Add("create-branch:$Sha")
        $State.CreateBranchCalls.Add([ordered]@{ Branch = $Branch; Sha = $Sha })
      }.GetNewClosure() -Force
      $H.Publication.Writer | Add-Member ScriptMethod GetPlanCommit {
        param($Branch, $Changes)
        throw [InvalidOperationException]::new('HTTP 404 Not Found')
      } -Force
      $H.Publication.Writer | Add-Member ScriptMethod GetHead {
        param($Ref)
        if ($null -ne $State.OnGetHead) { return (& $State.OnGetHead $Ref) }
        if ($Ref -ceq 'master') { return @{ Sha = $State.ForkHead; TreeSha = ('e' * 40) } }
        throw [InvalidOperationException]::new("GitHub API request GET https://api.github.com/repos/SpecterShell/winget-pkgs/git/ref/heads/$Ref failed: HTTP 404 Not Found | Not Found")
      }.GetNewClosure() -Force
      if ($IncludeReadVersionFiles) {
        $H.Publication.Writer | Add-Member ScriptMethod ReadVersionFiles {
          param($Id, $Ver, $Rev)
          return (& $State.OnWriterRead $Id $Ver $Rev)
        }.GetNewClosure() -Force
      } else {
        $null = $H.Publication.Writer.PSObject.Members.Remove('ReadVersionFiles')
      }
      if ($null -ne $OnWriterReadManifestsAt) {
        $H.Publication.Writer | Add-Member ScriptMethod ReadManifestsAt {
          param($Id, $Ver, $Rev)
          return (& $State.OnWriterManifests $Id $Ver $Rev)
        }.GetNewClosure() -Force
      }
      $H.Publication.Writer | Add-Member ScriptMethod Commit {
        param($Branch, $ExpectedSha, $Changes)
        $State.Events.Add("commit:$ExpectedSha")
        $State.CommitCalls.Add([ordered]@{ Branch = $Branch; ExpectedSha = $ExpectedSha; BaseSha = $Changes['BaseSha'] })
        return $State.NewCommit
      }.GetNewClosure() -Force
      $H.Publication.PullRequest | Add-Member ScriptMethod FindPullRequests { param($Owner, $Branch, $Base) @() } -Force
      $H.Publication.PullRequest | Add-Member ScriptMethod FindPackagePullRequests { param($Id, $Ver, $Limit, $Strict) @() } -Force
      $H.Publication.PullRequest | Add-Member ScriptMethod IsPlanApplied { param($BaseRef, $Changes) $false } -Force
      $H.Publication.PullRequest | Add-Member ScriptMethod GetHead { param($Ref) @{ Sha = ('9' * 40); TreeSha = ('8' * 40) } } -Force
      $H.Publication.PullRequest | Add-Member ScriptMethod ReadVersionFiles {
        param($Id, $Ver, $Rev)
        return (& $State.OnUpRead $Id $Ver $Rev)
      }.GetNewClosure() -Force
      $H.Publication.PullRequest | Add-Member ScriptMethod OpenPullRequest {
        param($Req)
        return [pscustomobject]@{ number = 777; html_url = 'https://github.com/microsoft/winget-pkgs/pull/777'; state = 'open'; merged = $false }
      } -Force
      $PlanKey = 'rebase-plan-1111'
      $SavedData = [ordered]@{
        PendingPublicationPlans = [ordered]@{
          $PlanKey = [ordered]@{
            PlanKey = $PlanKey; SnapshotId = 3; ReferenceIdentifier = 'Acme.Rebase'; PackageIdentifier = 'Acme.Rebase'; PackageVersion = '2.0'; SourceVersion = '2.0'; TargetBinding = $Binding
            Actions = @([ordered]@{
                ActionIndex = 0; Kind = 'BranchAction'; Shape = $Shape; TargetVersion = '2.0'; RemoveVersion = $RemoveVersion
                Branch = 'dumplings/Acme.Rebase-2.0-1111111111111111'; BaseSha = $OldBaseSha; Message = 'New version: Acme.Rebase version 2.0'
                AdditionsBase64 = $AddManifests; Deletions = $Deletions; ContentHash = ('a' * 64); PlanHash = ('b' * 64)
                Status = 'Prepared'; Commit = $null; BodyBase64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('Automated PR body'))
              })
          }
        }
      }
      $H.Task | Add-Member NoteProperty Services @{ publish = @($H.Publication) } -Force
      $H.Task | Add-Member NoteProperty PublicationResults ([Collections.Generic.List[object]]::new()) -Force
      return [ordered]@{ Harness = $H; State = $State; Data = $SavedData; PlanKey = $PlanKey }
    }

    # 1. Prepared Add plan hits HTTP 404 on stale BaseSha -> persists refreshed BaseSha STRICTLY BEFORE CreateBranch and settles cleanly
    $S1 = & $NewRebaseScenario
    $Script:SavedData = $S1.Data
    $Script:ActiveState = $S1.State
    Mock -ModuleName WinGet.Publication Get-DumplingsTaskData { $Script:SavedData }
    Mock -ModuleName WinGet.Publication Save-DumplingsTaskData {
      if ($Script:SavedData.Contains('PendingPublicationPlans') -and $Script:SavedData.PendingPublicationPlans.Contains('rebase-plan-1111')) {
        $Script:ActiveState.Events.Add("save:$($Script:SavedData.PendingPublicationPlans['rebase-plan-1111'].Actions[0]['BaseSha'])")
      }
    }
    Mock -ModuleName WinGet.Publication New-DumplingsTaskLogger {
      param($Context)
      $ListRef = $Script:ActiveState.Logs
      return { param($Msg, $Level) $ListRef.Add([string]$Msg) }.GetNewClosure()
    }
    Resume-DumplingsTaskPublicationPlan -Context $S1.Harness.Task
    $S1.State.CreateBranchCalls.Count | Should -Be 1
    $S1.State.CreateBranchCalls[0].Sha | Should -BeExactly $ForkHeadSha
    $SaveIdx = $S1.State.Events.IndexOf("save:$ForkHeadSha")
    $CreateIdx = $S1.State.Events.IndexOf("create-branch:$ForkHeadSha")
    $SaveIdx | Should -BeGreaterOrEqual 0 -Because 'refreshed BaseSha must be persisted'
    $CreateIdx | Should -BeGreaterThan $SaveIdx -Because 'refreshed BaseSha must be persisted BEFORE remote CreateBranch is called'
    $S1.State.CommitCalls.Count | Should -Be 1
    $S1.State.CommitCalls[0].ExpectedSha | Should -BeExactly $ForkHeadSha
    $S1.Harness.Task.PublicationResults.Count | Should -Be 1
    $S1.Harness.Task.PublicationResults[0].Status | Should -BeExactly 'Submitted'
    $S1.Harness.Task.PublicationResults[0].BaseCommit | Should -BeExactly $ForkHeadSha
    $Script:SavedData.Contains('PendingPublicationPlans') | Should -BeFalse

    # 2a. Prepared AddAndRemove with matching deletions on fork and upstream -> rebases cleanly
    $S2a = & $NewRebaseScenario -Shape 'AddAndRemove' -Deletions $DelPaths -RemoveVersion '1.9' -OnWriterReadVersionFiles {
      param($Id, $Ver, $Rev)
      if ($Ver -ceq '1.9') { return @('manifests/a/Acme/Rebase/1.9/Acme.Rebase.yaml', 'manifests/a/Acme/Rebase/1.9/Acme.Rebase.installer.yaml') }
      return @()
    } -OnUpstreamReadVersionFiles {
      param($Id, $Ver, $Rev)
      if ($Ver -ceq '1.9') { return @('manifests/a/Acme/Rebase/1.9/Acme.Rebase.yaml', 'manifests/a/Acme/Rebase/1.9/Acme.Rebase.installer.yaml') }
      return @()
    }
    $Script:SavedData = $S2a.Data
    $Script:ActiveState = $S2a.State
    Resume-DumplingsTaskPublicationPlan -Context $S2a.Harness.Task
    $S2a.State.CreateBranchCalls.Count | Should -Be 1
    $S2a.Harness.Task.PublicationResults.Count | Should -Be 1

    # 2a2. Prepared AddAndRemove where fork matches saved deletions, but upstream gained an extra locale -> refuses to rebase
    $S2a2 = & $NewRebaseScenario -Shape 'AddAndRemove' -Deletions $DelPaths -RemoveVersion '1.9' -OnWriterReadVersionFiles {
      param($Id, $Ver, $Rev)
      if ($Ver -ceq '1.9') { return @('manifests/a/Acme/Rebase/1.9/Acme.Rebase.yaml', 'manifests/a/Acme/Rebase/1.9/Acme.Rebase.installer.yaml') }
      return @()
    } -OnUpstreamReadVersionFiles {
      param($Id, $Ver, $Rev)
      if ($Ver -ceq '1.9') { return @('manifests/a/Acme/Rebase/1.9/Acme.Rebase.yaml', 'manifests/a/Acme/Rebase/1.9/Acme.Rebase.installer.yaml', 'manifests/a/Acme/Rebase/1.9/Acme.Rebase.locale.fr-FR.yaml') }
      return @()
    }
    $Script:SavedData = $S2a2.Data
    $Script:ActiveState = $S2a2.State
    Resume-DumplingsTaskPublicationPlan -Context $S2a2.Harness.Task
    $S2a2.State.CreateBranchCalls.Count | Should -Be 0
    ($S2a2.State.Logs -join "`n") | Should -Match 'upstream removal target .* no longer matches saved deletions'

    # 2b. Prepared AddAndRemove where removal target gained an extra file on fork base -> refuses to rebase
    $S2b = & $NewRebaseScenario -Shape 'AddAndRemove' -Deletions $DelPaths -RemoveVersion '1.9' -OnWriterReadVersionFiles {
      param($Id, $Ver, $Rev)
      if ($Ver -ceq '1.9') { return @('manifests/a/Acme/Rebase/1.9/Acme.Rebase.yaml', 'manifests/a/Acme/Rebase/1.9/Acme.Rebase.installer.yaml', 'manifests/a/Acme/Rebase/1.9/Acme.Rebase.locale.fr-FR.yaml') }
      return @()
    }
    $Script:SavedData = $S2b.Data
    $Script:ActiveState = $S2b.State
    Resume-DumplingsTaskPublicationPlan -Context $S2b.Harness.Task
    $S2b.State.CreateBranchCalls.Count | Should -Be 0
    $S2b.State.CommitCalls.Count | Should -Be 0
    $Script:SavedData.PendingPublicationPlans.Contains($S2b.PlanKey) | Should -BeTrue
    ($S2b.State.Logs -join "`n") | Should -Match 'no longer matches saved deletions'

    # 2c. Prepared AddAndRemove where removal target is absent on older fork base but still exists upstream -> refuses to rebase
    $S2c = & $NewRebaseScenario -Shape 'AddAndRemove' -Deletions $DelPaths -RemoveVersion '1.9' -OnWriterReadVersionFiles {
      param($Id, $Ver, $Rev)
      return @()
    } -OnUpstreamReadVersionFiles {
      param($Id, $Ver, $Rev)
      if ($Ver -ceq '1.9') { return @('manifests/a/Acme/Rebase/1.9/Acme.Rebase.yaml', 'manifests/a/Acme/Rebase/1.9/Acme.Rebase.installer.yaml') }
      return @()
    }
    $Script:SavedData = $S2c.Data
    $Script:ActiveState = $S2c.State
    Resume-DumplingsTaskPublicationPlan -Context $S2c.Harness.Task
    $S2c.State.CreateBranchCalls.Count | Should -Be 0
    ($S2c.State.Logs -join "`n") | Should -Match 'still exists upstream'

    # 2d. Prepared AddAndRemove where removal target is absent on both fork and upstream -> rebases cleanly
    $S2d = & $NewRebaseScenario -Shape 'AddAndRemove' -Deletions $DelPaths -RemoveVersion '1.9' -OnWriterReadVersionFiles {
      param($Id, $Ver, $Rev)
      return @()
    } -OnUpstreamReadVersionFiles {
      param($Id, $Ver, $Rev)
      return @()
    }
    $Script:SavedData = $S2d.Data
    $Script:ActiveState = $S2d.State
    Resume-DumplingsTaskPublicationPlan -Context $S2d.Harness.Task
    $S2d.State.CreateBranchCalls.Count | Should -Be 1
    $S2d.Harness.Task.PublicationResults.Count | Should -Be 1

    # 3a. Target version already exists on fork base (even with identical filename) -> refuses to rebase Add
    $S3a = & $NewRebaseScenario -OnWriterReadVersionFiles {
      param($Id, $Ver, $Rev)
      if ($Ver -ceq '2.0') { return @('manifests/a/Acme/Rebase/2.0/Acme.Rebase.yaml') }
      return @()
    }
    $Script:SavedData = $S3a.Data
    $Script:ActiveState = $S3a.State
    Resume-DumplingsTaskPublicationPlan -Context $S3a.Harness.Task
    $S3a.State.CreateBranchCalls.Count | Should -Be 0
    ($S3a.State.Logs -join "`n") | Should -Match 'already exists on the fork base'

    # 3b. Update where manifests are byte-identical between OldBaseSha and ForkHeadSha -> rebases cleanly
    $S3uOk = & $NewRebaseScenario -Shape 'Update' -OnWriterReadManifestsAt {
      param($Id, $Ver, $Rev)
      return @{ Status = 'Found'; Documents = @{ Version = "PackageVersion: 2.0`n"; Installer = "InstallerUrl: https://example.com/a.exe`n"; Locale = @{ 'en-US' = "PackageName: Acme`n" } } }
    }
    $Script:SavedData = $S3uOk.Data
    $Script:ActiveState = $S3uOk.State
    Resume-DumplingsTaskPublicationPlan -Context $S3uOk.Harness.Task
    $S3uOk.State.CreateBranchCalls.Count | Should -Be 1
    $S3uOk.Harness.Task.PublicationResults.Count | Should -Be 1

    # 3c. Update where manifests changed between OldBaseSha and ForkHeadSha -> refuses to rebase
    $S3uDiff = & $NewRebaseScenario -Shape 'Update' -OnWriterReadManifestsAt {
      param($Id, $Ver, $Rev)
      $Url = if ($Rev -ceq $OldBaseSha) { 'https://example.com/old.exe' } else { 'https://example.com/corrected.exe' }
      return @{ Status = 'Found'; Documents = @{ Version = "PackageVersion: 2.0`n"; Installer = "InstallerUrl: $Url`n"; Locale = [ordered]@{ 'en-US' = "PackageName: Acme`n" } } }
    }
    $Script:SavedData = $S3uDiff.Data
    $Script:ActiveState = $S3uDiff.State
    Resume-DumplingsTaskPublicationPlan -Context $S3uDiff.Harness.Task
    $S3uDiff.State.CreateBranchCalls.Count | Should -Be 0
    ($S3uDiff.State.Logs -join "`n") | Should -Match 'published manifests changed since'

    # 3c2. Update where locale key casing changed (en-US vs en-us) in ordered dictionary -> refuses to rebase
    $S3uCase = & $NewRebaseScenario -Shape 'Update' -OnWriterReadManifestsAt {
      param($Id, $Ver, $Rev)
      $LocKey = if ($Rev -ceq $OldBaseSha) { 'en-US' } else { 'en-us' }
      $LocMap = [ordered]@{}
      $LocMap[$LocKey] = "PackageName: Acme`n"
      return @{ Status = 'Found'; Documents = @{ Version = "PackageVersion: 2.0`n"; Installer = "InstallerUrl: https://example.com/a.exe`n"; Locale = $LocMap } }
    }
    $Script:SavedData = $S3uCase.Data
    $Script:ActiveState = $S3uCase.State
    Resume-DumplingsTaskPublicationPlan -Context $S3uCase.Harness.Task
    $S3uCase.State.CreateBranchCalls.Count | Should -Be 0
    ($S3uCase.State.Logs -join "`n") | Should -Match 'published manifests changed since'

    # 3c3. Explicit non-404 HTTP status (403) containing 'ref not found' text must not be misclassified as 404
    $Ex403 = [Net.Http.HttpRequestException]::new('ref not found', $null, [Net.HttpStatusCode]::Forbidden)
    (InModuleScope WinGet.Publication -Parameters @{ E = $Ex403 } { param($E) Test-WinGetHttpNotFoundError -ErrorRecord $E }) | Should -BeFalse

    # 3d. FastForward returned Skipped or Merged (unsynchronized / divergent fork) -> refuses to rebase
    foreach ($NonFfStatus in @('Skipped', 'Merged')) {
      $S3Skip = & $NewRebaseScenario -FastForwardResult $NonFfStatus
      $Script:SavedData = $S3Skip.Data
      $Script:ActiveState = $S3Skip.State
      Resume-DumplingsTaskPublicationPlan -Context $S3Skip.Harness.Task
      $S3Skip.State.CreateBranchCalls.Count | Should -Be 0 -Because "FastForward status '$NonFfStatus' must not authorize fork-base rebase"
    }

    # 3d2. FastForward returned Unchanged (merge_type='none'): refuses when fork head != upstream head, allows when equal
    $S3UnchDiff = & $NewRebaseScenario -FastForwardResult 'Unchanged' -ForkHeadToReturn $ForkHeadSha
    $Script:SavedData = $S3UnchDiff.Data
    $Script:ActiveState = $S3UnchDiff.State
    Resume-DumplingsTaskPublicationPlan -Context $S3UnchDiff.Harness.Task
    $S3UnchDiff.State.CreateBranchCalls.Count | Should -Be 0 -Because 'Unchanged merge-upstream with fork head != upstream head is inconclusive'

    $S3UnchEq = & $NewRebaseScenario -FastForwardResult 'Unchanged' -ForkHeadToReturn ('9' * 40)
    $Script:SavedData = $S3UnchEq.Data
    $Script:ActiveState = $S3UnchEq.State
    Resume-DumplingsTaskPublicationPlan -Context $S3UnchEq.Harness.Task
    $S3UnchEq.State.CreateBranchCalls.Count | Should -Be 1
    $S3UnchEq.State.CreateBranchCalls[0].Sha | Should -BeExactly ('9' * 40)

    # 3d3. FastForward returned Reset: refuses when fork head != upstream head (unrelated commit landed after Reset), allows when equal
    $S3ResetDiff = & $NewRebaseScenario -FastForwardResult 'Reset' -ForkHeadToReturn $ForkHeadSha
    $Script:SavedData = $S3ResetDiff.Data
    $Script:ActiveState = $S3ResetDiff.State
    Resume-DumplingsTaskPublicationPlan -Context $S3ResetDiff.Harness.Task
    $S3ResetDiff.State.CreateBranchCalls.Count | Should -Be 0 -Because 'Cached Reset with live fork head != upstream head must not authorize rebase'

    $S3ResetEq = & $NewRebaseScenario -FastForwardResult 'Reset' -ForkHeadToReturn ('9' * 40)
    $Script:SavedData = $S3ResetEq.Data
    $Script:ActiveState = $S3ResetEq.State
    Resume-DumplingsTaskPublicationPlan -Context $S3ResetEq.Harness.Task
    $S3ResetEq.State.CreateBranchCalls.Count | Should -Be 1
    $S3ResetEq.State.CreateBranchCalls[0].Sha | Should -BeExactly ('9' * 40)

    # 3e. Writer lacks ReadVersionFiles capability -> fails closed and refuses to rebase
    $S3NoCap = & $NewRebaseScenario -IncludeReadVersionFiles $false
    $Script:SavedData = $S3NoCap.Data
    $Script:ActiveState = $S3NoCap.State
    Resume-DumplingsTaskPublicationPlan -Context $S3NoCap.Harness.Task
    $S3NoCap.State.CreateBranchCalls.Count | Should -Be 0
    ($S3NoCap.State.Logs -join "`n") | Should -Match 'does not support ReadVersionFiles verification'

    # 3f. ForkHeadSha equals BaseSha (genuine fork 404, not stale base) -> does NOT retry CreateBranch
    $S3b = & $NewRebaseScenario -ForkHeadToReturn $OldBaseSha
    $Script:SavedData = $S3b.Data
    $Script:ActiveState = $S3b.State
    Resume-DumplingsTaskPublicationPlan -Context $S3b.Harness.Task
    $S3b.State.CreateBranchCalls.Count | Should -Be 0
    ($S3b.State.Logs -join "`n") | Should -Match 'HTTP 404 Not Found'

    # 3g. Existing topic branch at unexpected commit (branch NOT absent) -> does NOT rebase
    $S3c = & $NewRebaseScenario -OnWriterGetHead {
      param($Ref)
      if ($Ref -ceq 'master') { return @{ Sha = $ForkHeadSha; TreeSha = ('e' * 40) } }
      return @{ Sha = ('7' * 40); TreeSha = ('6' * 40) }
    }
    $Script:SavedData = $S3c.Data
    $Script:ActiveState = $S3c.State
    Resume-DumplingsTaskPublicationPlan -Context $S3c.Harness.Task
    $S3c.State.CreateBranchCalls.Count | Should -Be 0

    # 3h. Non-404 error (HTTP 500) -> does NOT rebase
    $S3d = & $NewRebaseScenario -BranchCreateError 'GitHub API request POST https://api.github.com/repos/SpecterShell/winget-pkgs/git/refs failed: HTTP 500 Internal Server Error'
    $Script:SavedData = $S3d.Data
    $Script:ActiveState = $S3d.State
    Resume-DumplingsTaskPublicationPlan -Context $S3d.Harness.Task
    $S3d.State.CreateBranchCalls.Count | Should -Be 0
  }

  It 'polls live PR head when GitHub returns stale pre-commit SHA after InPlaceUpdate commit and fails fast on divergence' {
    $PrevSha = 'a' * 40
    $NewSha = 'b' * 40
    $ThirdSha = 'f' * 40
    $PrevPull = New-AuthorTokenPullRequest -Author 'spectopo' -Number 42 -Title 'New package: Acme.Lag version 1.1' -HeadSha $PrevSha
    $NewPull = New-AuthorTokenPullRequest -Author 'spectopo' -Number 42 -Title 'New package: Acme.Lag version 1.1' -HeadSha $NewSha
    $ThirdPull = New-AuthorTokenPullRequest -Author 'spectopo' -Number 42 -Title 'New package: Acme.Lag version 1.1' -HeadSha $ThirdSha

    # 1. Stale PreviousHeadSha on PATCH response + first poll, converges to ExpectedHeadSha on second poll -> succeeds
    $Poll1 = [ordered]@{ Count = 0 }
    $H1 = New-AuthorTokenHarness -Author 'spectopo'
    $H1.Publication.PullRequest | Add-Member ScriptMethod GetPullRequest {
      param($Num)
      $Poll1.Count++
      if ($Poll1.Count -lt 2) { return $PrevPull }
      return $NewPull
    }.GetNewClosure() -Force
    $Res1 = InModuleScope WinGet.Publication -Parameters @{ Pub = $H1.Publication; Upd = $PrevPull; Prev = $PrevSha; Exp = $NewSha } {
      param($Pub, $Upd, $Prev, $Exp)
      Assert-WinGetInPlacePostUpdateLiveHead `
        -Publication $Pub -UpdatedPull $Upd -PrNumber 42 `
        -ExpectedHeadSha $Exp -ExpectedBranch 'example-1.5' `
        -ExpectedHeadRepoId 200 -ExpectedBaseRepoId 100 -ExpectedBaseRef 'master' `
        -ExpectedTitle 'New package: Acme.Lag version 1.1' -Identifier 'Acme.Lag' -Version '1.1' `
        -PreviousHeadSha $Prev -RetryDelaysMs @(0, 0, 0)
    }
    $Poll1.Count | Should -Be 2
    $Res1.LiveHeadSha | Should -BeExactly $NewSha
    $Res1.IsMerged | Should -BeFalse

    # 2. Stale PreviousHeadSha never converges across all retries -> fails closed with head or coordinates changed
    $Poll2 = [ordered]@{ Count = 0 }
    $H2 = New-AuthorTokenHarness -Author 'spectopo'
    $H2.Publication.PullRequest | Add-Member ScriptMethod GetPullRequest {
      param($Num)
      $Poll2.Count++
      return $PrevPull
    }.GetNewClosure() -Force
    {
      InModuleScope WinGet.Publication -Parameters @{ Pub = $H2.Publication; Upd = $PrevPull; Prev = $PrevSha; Exp = $NewSha } {
        param($Pub, $Upd, $Prev, $Exp)
        Assert-WinGetInPlacePostUpdateLiveHead `
          -Publication $Pub -UpdatedPull $Upd -PrNumber 42 `
          -ExpectedHeadSha $Exp -ExpectedBranch 'example-1.5' `
          -ExpectedHeadRepoId 200 -ExpectedBaseRepoId 100 -ExpectedBaseRef 'master' `
          -ExpectedTitle 'New package: Acme.Lag version 1.1' -Identifier 'Acme.Lag' -Version '1.1' `
          -PreviousHeadSha $Prev -RetryDelaysMs @(0, 0, 0)
      }
    } | Should -Throw '*head or coordinates changed before settlement*'
    $Poll2.Count | Should -Be 3

    # 3. Head moves to an unexpected third SHA on first poll -> breaks immediately without wasting remaining retries
    $Poll3 = [ordered]@{ Count = 0 }
    $H3 = New-AuthorTokenHarness -Author 'spectopo'
    $H3.Publication.PullRequest | Add-Member ScriptMethod GetPullRequest {
      param($Num)
      $Poll3.Count++
      return $ThirdPull
    }.GetNewClosure() -Force
    {
      InModuleScope WinGet.Publication -Parameters @{ Pub = $H3.Publication; Upd = $PrevPull; Prev = $PrevSha; Exp = $NewSha } {
        param($Pub, $Upd, $Prev, $Exp)
        Assert-WinGetInPlacePostUpdateLiveHead `
          -Publication $Pub -UpdatedPull $Upd -PrNumber 42 `
          -ExpectedHeadSha $Exp -ExpectedBranch 'example-1.5' `
          -ExpectedHeadRepoId 200 -ExpectedBaseRepoId 100 -ExpectedBaseRef 'master' `
          -ExpectedTitle 'New package: Acme.Lag version 1.1' -Identifier 'Acme.Lag' -Version '1.1' `
          -PreviousHeadSha $Prev -RetryDelaysMs @(0, 0, 0)
      }
    } | Should -Throw '*head or coordinates changed before settlement*'
    $Poll3.Count | Should -Be 1

    # 4. Initial response already shows unexpected third SHA -> zero retries, immediate fail-closed throw
    $Poll4 = [ordered]@{ Count = 0 }
    $H4 = New-AuthorTokenHarness -Author 'spectopo'
    $H4.Publication.PullRequest | Add-Member ScriptMethod GetPullRequest {
      param($Num)
      $Poll4.Count++
      return $NewPull
    }.GetNewClosure() -Force
    {
      InModuleScope WinGet.Publication -Parameters @{ Pub = $H4.Publication; Upd = $ThirdPull; Prev = $PrevSha; Exp = $NewSha } {
        param($Pub, $Upd, $Prev, $Exp)
        Assert-WinGetInPlacePostUpdateLiveHead `
          -Publication $Pub -UpdatedPull $Upd -PrNumber 42 `
          -ExpectedHeadSha $Exp -ExpectedBranch 'example-1.5' `
          -ExpectedHeadRepoId 200 -ExpectedBaseRepoId 100 -ExpectedBaseRef 'master' `
          -ExpectedTitle 'New package: Acme.Lag version 1.1' -Identifier 'Acme.Lag' -Version '1.1' `
          -PreviousHeadSha $Prev -RetryDelaysMs @(0, 0, 0)
      }
    } | Should -Throw '*head or coordinates changed before settlement*'
    $Poll4.Count | Should -Be 0

    # 5. End-to-end Path 1 (fresh Invoke-WinGetManifestPublication) and Path 2 (Resume-DumplingsTaskPublicationPlan) pass PreviousHeadSha and settle after stale PATCH response
    $Global:DumplingsPreference = @{ EnableWrite = $true; EnableSubmit = $true; Dry = $false }
    $Global:DumplingsSecret = [ordered]@{}
    $SavedRetryDelays = InModuleScope WinGet.Publication { $Script:InPlaceLiveHeadRetryDelaysMs }
    InModuleScope WinGet.Publication { $Script:InPlaceLiveHeadRetryDelaysMs = @(0, 0, 0) }
    try {
      # 5a. Fresh Path 1: SetPullRequestTitle returns stale pre-commit SHA ('b'*40), GetPullRequest converges to committed SHA ('c'*40) on poll 2
      $FreshStaleTitle = 'New package: Example.Package version 2.0'
      $FreshStalePull = New-AuthorTokenPullRequest -Author 'spectopo' -Number 42 -Title $FreshStaleTitle -HeadSha ('b' * 40)
      $FreshSyncedPull = New-AuthorTokenPullRequest -Author 'spectopo' -Number 42 -Title $FreshStaleTitle -HeadSha ('c' * 40)
      $FreshPoll = [ordered]@{ PostPatchPolls = 0; Patched = $false }
      $HFresh = New-AuthorTokenHarness -Author 'spectopo' -OnSetTitleDefault {
        param($N, $T)
        $FreshPoll.Patched = $true
        return $FreshStalePull
      }.GetNewClosure()
      $HFresh.Repo.Pull.head.sha = ('b' * 40)
      $HFresh.Reference.HeadSha = ('b' * 40)
      $HFresh.Publication.PullRequest | Add-Member ScriptMethod GetPullRequest {
        param($Num)
        if (-not $FreshPoll.Patched) { return $this.Pull }
        $FreshPoll.PostPatchPolls++
        if ($FreshPoll.PostPatchPolls -lt 2) { return $FreshStalePull }
        return $FreshSyncedPull
      }.GetNewClosure() -Force
      $Script:SavedData = [ordered]@{}
      Mock -ModuleName WinGet.Publication Get-DumplingsTaskData { $Script:SavedData }
      Mock -ModuleName WinGet.Publication Save-DumplingsTaskData { }
      $Script:ActiveRef = $HFresh.Reference
      Mock -ModuleName WinGet.Publication Find-WinGetPublicationReference { $Script:ActiveRef }
      $FreshRec = Invoke-WinGetManifestPublication -Publication $HFresh.Publication -Task $HFresh.Task
      $FreshRec.Status | Should -BeExactly 'UpdatedPullRequest'
      $FreshRec.Commit | Should -BeExactly ('c' * 40)
      $FreshPoll.PostPatchPolls | Should -Be 2

      # 5b. Resume Path 2: Prepared InPlaceUpdate commits during resume, PATCH returns stale OriginalHeadSha ('b'*40), GetPullRequest converges to committed SHA ('c'*40) on poll 2
      $ResStaleTitle = 'New package: Acme.ResLag version 1.1'
      $ResStalePull = New-AuthorTokenPullRequest -Author 'spectopo' -Number 42 -Title $ResStaleTitle -HeadSha ('b' * 40)
      $ResSyncedPull = New-AuthorTokenPullRequest -Author 'spectopo' -Number 42 -Title $ResStaleTitle -HeadSha ('c' * 40)
      $ResPoll = [ordered]@{ PostPatchPolls = 0; Patched = $false }
      $HRes = New-AuthorTokenHarness -Author 'spectopo' -OnSetTitleDefault {
        param($N, $T)
        $ResPoll.Patched = $true
        return $ResStalePull
      }.GetNewClosure()
      $HRes.Repo.Pull.head.sha = ('b' * 40)
      $HRes.Repo.Pull.title = 'New package: Acme.ResLag version 1.0'
      $HRes.Publication.PullRequest | Add-Member ScriptMethod GetPullRequest {
        param($Num)
        if (-not $ResPoll.Patched) { return $this.Pull }
        $ResPoll.PostPatchPolls++
        if ($ResPoll.PostPatchPolls -lt 2) { return $ResStalePull }
        return $ResSyncedPull
      }.GetNewClosure() -Force
      $HRes.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
      $BindingRes = Get-WinGetPublicationBinding -Publication $HRes.Publication
      $AddRes = [ordered]@{ 'manifests/a/Acme/ResLag/1.1/Acme.ResLag.yaml' = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("PackageIdentifier: Acme.ResLag`n")) }
      $Script:SavedData = [ordered]@{
        PendingPublicationPlans = [ordered]@{
          'res-lag-1111' = [ordered]@{
            PlanKey = 'res-lag-1111'; SnapshotId = 3; PackageIdentifier = 'Acme.ResLag'; PackageVersion = '1.1'; SourceVersion = '1.1'; TargetBinding = $BindingRes
            Actions = @([ordered]@{ ActionIndex = 0; Kind = 'InPlaceUpdate'; Shape = 'Add'; TargetVersion = '1.1'; PullRequestNumber = 42; Branch = 'example-1.5'; OriginalHeadSha = ('b' * 40); BaseSha = ('b' * 40); ExpectedTitle = $ResStaleTitle; Deletions = @(); AdditionsBase64 = $AddRes; PlanHash = ('1' * 64); ContentHash = ('2' * 64); Status = 'Prepared'; Commit = $null; ReferencePolicy = 'PendingPackage' })
          }
        }
      }
      $HRes.Task | Add-Member NoteProperty Services @{ publish = @($HRes.Publication) } -Force
      $HRes.Task | Add-Member NoteProperty PublicationResults ([Collections.Generic.List[object]]::new()) -Force
      Resume-DumplingsTaskPublicationPlan -Context $HRes.Task
      $HRes.Task.PublicationResults.Count | Should -Be 1
      $HRes.Task.PublicationResults[0].Status | Should -BeExactly 'UpdatedPullRequest'
      $HRes.Task.PublicationResults[0].Commit | Should -BeExactly ('c' * 40)
      $ResPoll.PostPatchPolls | Should -Be 2
      $Script:SavedData.Contains('PendingPublicationPlans') | Should -BeFalse
    } finally {
      InModuleScope WinGet.Publication -Parameters @{ Saved = $SavedRetryDelays } {
        param($Saved)
        $Script:InPlaceLiveHeadRetryDelaysMs = $Saved
      }
    }
  }

  It 'surfaces binding GetIdentity failures accurately during Resume-DumplingsTaskPublicationPlan instead of misreporting missing bound service' {
    $Script:SavedData = $null
    $Script:ResLogs = $null
    Mock -ModuleName WinGet.Publication Get-DumplingsTaskData { $Script:SavedData }
    Mock -ModuleName WinGet.Publication Save-DumplingsTaskData { param($Context, $Data) $Script:SavedData = $Data }
    Mock -ModuleName WinGet.Publication New-DumplingsTaskLogger {
      return { param($Msg, $Lvl) $Script:ResLogs.Add("[$Lvl] $Msg") }
    }

    $HttpMod = Get-Module Http | Select-Object -First 1
    if ($null -eq $HttpMod) {
      $HttpMod = Import-Module (Join-Path $PSScriptRoot '../../Plugins/Network.Http/Libraries/Networking/Http.psm1') -PassThru -ErrorAction Stop
    }
    & $HttpMod { Import-NetworkHttpAssembly }

    $NewPlanData = {
      param([string]$PlanKey, [string]$ManifestRoot = 'manifests', [string]$Owner = 'SpecterShell', [string]$TargetId = 'winget-publication')
      [ordered]@{
        PendingPublicationPlans = [ordered]@{
          $PlanKey = [ordered]@{
            PlanKey = $PlanKey; SnapshotId = 3; PackageIdentifier = 'Amazon.Kiro'; PackageVersion = '1.7.61'; SourceVersion = '1.7.61'
            TargetBinding = [ordered]@{
              TargetId = $TargetId; Mode = 'PullRequest'; BaseRef = 'master'
              Writer      = [ordered]@{ Kind = 'GitHub'; RepositoryId = 101; Owner = $Owner; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = $ManifestRoot }
              Destination = [ordered]@{ Kind = 'GitHub'; RepositoryId = 202; Owner = 'microsoft'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = $ManifestRoot }
            }
            Actions = @([ordered]@{ ActionIndex = 0; Kind = 'BranchAction'; Shape = 'Add'; Status = 'Prepared'; Branch = 'kiro-1.7.61'; BaseSha = ('1' * 40); Message = 'New version'; Deletions = @(); AdditionsBase64 = [ordered]@{ 'manifests/a/Amazon/Kiro/1.7.61/Amazon.Kiro.yaml' = 'dGVzdA==' }; PlanHash = ('1' * 64); ContentHash = ('2' * 64) })
          }
        }
      }
    }

    # 1. Rate-limit cooldown on GetIdentity() logs real failure (NOT 'has no matching bound publication service') and retains plan!
    $RateEx = [Dumplings.Networking.NetworkRateLimitException]::new('Network rate-limit cooldown (219s remaining on bucket github:cred:x:resource:core) exceeds configured wait limit.', $null, $null, 219, $null, 'core', 'github:cred:x:resource:core', $false, $true, 'CooldownExceededWaitCap')
    $FailWriter = [pscustomobject]@{}
    $FailWriter | Add-Member ScriptMethod GetDescriptor { @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } }
    $FailWriter | Add-Member ScriptMethod GetIdentity { throw $RateEx }.GetNewClosure()
    $FailPr = [pscustomobject]@{}
    $FailPr | Add-Member ScriptMethod GetDescriptor { @{ Kind = 'GitHub'; Owner = 'microsoft'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } }
    $FailPr | Add-Member ScriptMethod GetIdentity { @{ Kind = 'GitHub'; RepositoryId = 202; Owner = 'microsoft'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } }
    $FailPub = [pscustomobject]@{
      Id = 'winget-publication'; ManifestPath = 'manifests'
      Descriptor = @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' }
      Config = @{ Mode = 'PullRequest'; BaseRef = 'master'; ForkBaseRef = 'master' }
      Writer = $FailWriter; PullRequest = $FailPr
    }
    $Task1 = [pscustomobject]@{ Name = 'Amazon.Kiro'; Config = @{}; Path = 'Tasks/Amazon.Kiro'; TaskData = @{}; Services = @{ publish = @($FailPub) }; PublicationResults = [Collections.Generic.List[object]]::new() }
    $Script:SavedData = & $NewPlanData -PlanKey 'cdd32bd9339c1111'
    $Script:ResLogs = [Collections.Generic.List[string]]::new()
    Resume-DumplingsTaskPublicationPlan -Context $Task1
    ($Script:ResLogs -join "`n") | Should -Match 'Failed to resolve potentially matching bound publication service.*winget-publication.*Network rate-limit cooldown'
    ($Script:ResLogs -join "`n") | Should -Not -Match 'has no matching bound publication service'
    $Script:SavedData['PendingPublicationPlans'].Contains('cdd32bd9339c1111') | Should -BeTrue

    # 2. Matching TargetId with CONTRADICTORY canonical ManifestPath ('fonts' vs 'manifests') must NOT falsely attribute failure!
    $FontsFailPub = [pscustomobject]@{
      Id = 'winget-publication'; ManifestPath = 'fonts'
      Descriptor = @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'fonts' }
      Config = @{ Mode = 'PullRequest'; BaseRef = 'master'; ForkBaseRef = 'master' }
      Writer = $FailWriter; PullRequest = $FailPr
    }
    $Task2 = [pscustomobject]@{ Name = 'Amazon.Kiro'; Config = @{}; Path = 'Tasks/Amazon.Kiro'; TaskData = @{}; Services = @{ publish = @($FontsFailPub) }; PublicationResults = [Collections.Generic.List[object]]::new() }
    $Script:SavedData = & $NewPlanData -PlanKey 'plan-mismatch-root' -ManifestRoot 'manifests' -TargetId 'winget-publication'
    $Script:ResLogs = [Collections.Generic.List[string]]::new()
    Resume-DumplingsTaskPublicationPlan -Context $Task2
    ($Script:ResLogs -join "`n") | Should -Match 'has no matching bound publication service'

    # 3. Renamed repository (different Owner in descriptor vs saved plan) with compatible canonical fields still reports potential match, and disposed GetDescriptor() does NOT abort!
    $DisposedWriter = [pscustomobject]@{}
    $DisposedWriter | Add-Member ScriptMethod GetDescriptor { throw [ObjectDisposedException]::new('GitHub WinGet repository') }
    $DisposedWriter | Add-Member ScriptMethod GetIdentity { throw $RateEx }.GetNewClosure()
    $RenamedPub = [pscustomobject]@{
      Id = 'winget-publication'; ManifestPath = 'manifests'; Descriptor = $null
      Config = @{ Mode = 'PullRequest'; BaseRef = 'master'; ForkBaseRef = 'master' }
      Writer = $DisposedWriter; PullRequest = $FailPr
    }
    $Task3 = [pscustomobject]@{ Name = 'Amazon.Kiro'; Config = @{}; Path = 'Tasks/Amazon.Kiro'; TaskData = @{}; Services = @{ publish = @($RenamedPub) }; PublicationResults = [Collections.Generic.List[object]]::new() }
    $Script:SavedData = & $NewPlanData -PlanKey 'plan-renamed-repo' -Owner 'OldOwnerName'
    $Script:ResLogs = [Collections.Generic.List[string]]::new()
    Resume-DumplingsTaskPublicationPlan -Context $Task3
    ($Script:ResLogs -join "`n") | Should -Match 'Failed to resolve potentially matching bound publication service'
    $Script:SavedData['PendingPublicationPlans'].Contains('plan-renamed-repo') | Should -BeTrue

    # 4. Wrapped genuine OperationCanceledException propagates immediately; wrapped HttpClient.Timeout is retained & logged!
    $CancelCts = [Threading.CancellationTokenSource]::new()
    $CancelCts.Cancel()
    try {
      $WrappedCancelWriter = [pscustomobject]@{}
      $WrappedCancelWriter | Add-Member ScriptMethod GetIdentity { throw [Threading.Tasks.TaskCanceledException]::new('Caller canceled', $null, $CancelCts.Token) }.GetNewClosure()
      $CancelPub = [pscustomobject]@{
        Id = 'winget-publication'; ManifestPath = 'manifests'
        Config = @{ Mode = 'PullRequest'; BaseRef = 'master' }; Writer = $WrappedCancelWriter; PullRequest = $FailPr
      }
      $TaskCancel = [pscustomobject]@{ Name = 'Amazon.Kiro'; Config = @{}; Path = 'Tasks/Amazon.Kiro'; TaskData = @{}; Services = @{ publish = @($CancelPub) } }
      $Script:SavedData = & $NewPlanData -PlanKey 'plan-cancel'
      { Resume-DumplingsTaskPublicationPlan -Context $TaskCancel } | Should -Throw '*Caller canceled*'

      $Tcs = [Threading.Tasks.TaskCompletionSource[object]]::new()
      $Tcs.SetCanceled()
      $TokenlessCancelWriter = [pscustomobject]@{}
      $TokenlessCancelWriter | Add-Member ScriptMethod GetIdentity { throw [Threading.Tasks.TaskCanceledException]::new($Tcs.Task) }.GetNewClosure()
      $TokenlessCancelPub = [pscustomobject]@{
        Id = 'winget-publication'; ManifestPath = 'manifests'
        Config = @{ Mode = 'PullRequest'; BaseRef = 'master' }; Writer = $TokenlessCancelWriter; PullRequest = $FailPr
      }
      $TaskTokenless = [pscustomobject]@{ Name = 'Amazon.Kiro'; Config = @{}; Path = 'Tasks/Amazon.Kiro'; TaskData = @{}; Services = @{ publish = @($TokenlessCancelPub) } }
      $Script:SavedData = & $NewPlanData -PlanKey 'plan-tokenless-cancel'
      { Resume-DumplingsTaskPublicationPlan -Context $TaskTokenless } | Should -Throw '*canceled*'

      $TimeoutEx = [Threading.Tasks.TaskCanceledException]::new('HttpClient.Timeout elapsed', [TimeoutException]::new('Timed out'), $CancelCts.Token)
      $TimeoutWriter = [pscustomobject]@{}
      $TimeoutWriter | Add-Member ScriptMethod GetIdentity { throw $TimeoutEx }.GetNewClosure()
      $TimeoutPub = [pscustomobject]@{
        Id = 'winget-publication'; ManifestPath = 'manifests'
        Config = @{ Mode = 'PullRequest'; BaseRef = 'master' }; Writer = $TimeoutWriter; PullRequest = $FailPr
      }
      $TaskTimeout = [pscustomobject]@{ Name = 'Amazon.Kiro'; Config = @{}; Path = 'Tasks/Amazon.Kiro'; TaskData = @{}; Services = @{ publish = @($TimeoutPub) } }
      $Script:SavedData = & $NewPlanData -PlanKey 'plan-timeout'
      $Script:ResLogs = [Collections.Generic.List[string]]::new()
      Resume-DumplingsTaskPublicationPlan -Context $TaskTimeout
      ($Script:ResLogs -join "`n") | Should -Match 'Failed to resolve potentially matching bound publication service.*HttpClient\.Timeout'
      $Script:SavedData['PendingPublicationPlans'].Contains('plan-timeout') | Should -BeTrue
    } finally {
      $CancelCts.Dispose()
    }
  }

  It 'uses live writer branch as authoritative for open owned PRs (frozen Hydor PR self-heals, diverged writer fails closed, merged PR never trusts writer branch)' {
    $StalePrSha = '1' * 40
    $Writer0158Sha = '5' * 40
    $New01593Sha = '9' * 40
    $MergeBaseSha = '2' * 40

    # 1. Frozen Hydor PR (#504153 stuck at 0.157.0 / 1*40 while fork branch hydor-Newpackage is at 0.158.0 / 5*40):
    # Find-WinGetPublicationReference reads 0.158.0 directly from writer branch via CompareBranchFiles + ReadManifestsAt!
    $HydorDocs0158 = @{
      Version   = "PackageIdentifier: algoprog.Hydor`nPackageVersion: 0.158.0`nDefaultLocale: en-US`nManifestType: version`nManifestVersion: 1.28.0`n"
      Installer = "PackageIdentifier: algoprog.Hydor`nPackageVersion: 0.158.0`nInstallerType: nullsoft`nInstallers:`n- Architecture: x64`n  InstallerUrl: https://example.test/hydor-0.158.0.exe`n  InstallerSha256: " + ('A' * 64) + "`nManifestType: installer`nManifestVersion: 1.28.0`n"
      Locale    = @{ 'en-US' = "PackageIdentifier: algoprog.Hydor`nPackageVersion: 0.158.0`nPackageLocale: en-US`nPublisher: Hydor Devs`nPackageName: Hydor`nLicense: AGPL-3.0-only`nShortDescription: Hydor app`nManifestType: defaultLocale`nManifestVersion: 1.28.0`n" }
    }
    $HydorPr = [pscustomobject]@{
      number = 504153; html_url = 'https://github.com/microsoft/winget-pkgs/pull/504153'; state = 'open'; draft = $false; merged = $false
      title = 'New package: algoprog.Hydor version 0.157.0'; user = [pscustomobject]@{ login = 'spectopo' }
      head = [pscustomobject]@{ ref = 'hydor-Newpackage'; sha = $StalePrSha; repo = [pscustomobject]@{ id = 200; default_branch = 'master' } }
      base = [pscustomobject]@{ ref = 'master'; sha = $MergeBaseSha; repo = [pscustomobject]@{ id = 100 } }
      changed_files = 3; updated_at = '2026-12-17T11:20:00Z'
    }
    $HydorWriter = [pscustomobject]@{ BranchSha = $Writer0158Sha; Commits = [Collections.Generic.List[object]]::new() }
    $HydorWriter | Add-Member ScriptMethod GetIdentity { @{ Kind = 'GitHub'; RepositoryId = 200; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } }
    $HydorWriter | Add-Member ScriptMethod GetHead { param($Ref) @{ Sha = $this.BranchSha; TreeSha = ('3' * 40) } }
    $HydorWriter | Add-Member ScriptMethod ReadManifestsAt {
      param($PkgId, $Ver, $Rev)
      if ($Ver -ceq '0.158.0' -and $Rev -ceq $Writer0158Sha) {
        return @{ Status = 'Found'; Documents = $HydorDocs0158; Provenance = @{ Revision = $Rev; Identity = @{ RepositoryId = 200; ManifestPath = 'manifests' } } }
      }
      return @{ Status = 'VersionNotFound' }
    }.GetNewClosure()
    $HydorWriter | Add-Member ScriptMethod Commit {
      param($Ref, $ExpectedSha, $Changes)
      $this.Commits.Add([pscustomobject]@{ Branch = $Ref; Expected = $ExpectedSha; Deletions = @($Changes.Deletions) })
      if ($ExpectedSha -cne $this.BranchSha) { throw "Branch '$Ref' no longer points to expected commit." }
      $this.BranchSha = $New01593Sha
      return $New01593Sha
    }.GetNewClosure()

    $HydorPulls = [pscustomobject]@{}
    $HydorPulls | Add-Member ScriptMethod GetIdentity { @{ Kind = 'GitHub'; RepositoryId = 100; Owner = 'microsoft'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } }
    $HydorPulls | Add-Member ScriptMethod FindPackagePullRequests { param($PkgId, $Ver, $Lim) @($HydorPr) }.GetNewClosure()
    $HydorPulls | Add-Member ScriptMethod GetPullRequest { param($Num) $HydorPr }.GetNewClosure()
    $HydorPulls | Add-Member ScriptMethod GetPullRequestFiles { param($Num) throw 'Stale GetPullRequestFiles must not be called for owned writer branch' }
    $HydorPulls | Add-Member ScriptMethod CompareBranchFiles {
      param($Base, $Owner, $Branch)
      @{
        Status = 'diverged'; AheadBy = 11; BehindBy = 5887; HeadSha = $Writer0158Sha; BaseCommitSha = $MergeBaseSha
        Files = @(
          [pscustomobject]@{ filename = 'manifests/a/algoprog/Hydor/0.158.0/algoprog.Hydor.yaml'; status = 'added' }
          [pscustomobject]@{ filename = 'manifests/a/algoprog/Hydor/0.158.0/algoprog.Hydor.installer.yaml'; status = 'added' }
          [pscustomobject]@{ filename = 'manifests/a/algoprog/Hydor/0.158.0/algoprog.Hydor.locale.en-US.yaml'; status = 'added' }
        )
      }
    }.GetNewClosure()
    $HydorPulls | Add-Member ScriptMethod SetPullRequestTitle {
      param($Num, $Title, $ExpectedAuthor)
      $HydorPr.title = $Title
      return $HydorPr
    }.GetNewClosure()

    $HydorPub = [pscustomobject]@{
      Id = 'winget-publication'; Writer = $HydorWriter; PullRequest = $HydorPulls; Reader = $HydorPulls
      Config = @{ Mode = 'PullRequest'; BaseRef = 'master'; ForkBaseRef = 'master'; PendingPackage = @{ Enabled = $true; Action = 'UpdatePullRequest'; TrustedAuthors = @('spectopo') } }
    }
    $RefRes = Find-WinGetPublicationReference -Publication $HydorPub -PackageIdentifier 'algoprog.Hydor'
    $RefRes | Should -Not -BeNullOrEmpty
    $RefRes.SourceKind | Should -BeExactly 'WriterBranch'
    $RefRes.PackageVersion | Should -BeExactly '0.158.0'
    $RefRes.HeadSha | Should -BeExactly $Writer0158Sha
    $RefRes.Paths | Should -Contain 'manifests/a/algoprog/Hydor/0.158.0/algoprog.Hydor.yaml'

    # 2. Assert-WinGetInPlacePostUpdateLiveHead decision table:
    # (a) Open PR with stale PR SHA (1*40) + matching writer head (9*40) -> settles UpdatedPullRequest with warning!
    $HydorWriter.BranchSha = $New01593Sha
    $HydorPr.title = 'New package: algoprog.Hydor version 0.159.3'
    $LiveRes = InModuleScope WinGet.Publication -Parameters @{ P = $HydorPub; Pr = $HydorPr; Exp = $New01593Sha; Prev = $Writer0158Sha } {
      param($P, $Pr, $Exp, $Prev)
      Assert-WinGetInPlacePostUpdateLiveHead -Publication $P -UpdatedPull $Pr -PrNumber 504153 -ExpectedHeadSha $Exp -ExpectedBranch 'hydor-Newpackage' `
        -ExpectedHeadRepoId 200 -ExpectedBaseRepoId 100 -ExpectedBaseRef 'master' -ExpectedTitle 'New package: algoprog.Hydor version 0.159.3' `
        -Identifier 'algoprog.Hydor' -Version '0.159.3' -PreviousHeadSha $Prev -RetryDelaysMs @() -WarningAction SilentlyContinue
    }
    $LiveRes.LiveHeadSha | Should -BeExactly $New01593Sha
    $LiveRes.IsMerged | Should -BeFalse

    # (b) Open PR where PR SHA matches expected (9*40) BUT writer branch diverged to another SHA (d*40) -> FAILS CLOSED!
    $HydorPr.head.sha = $New01593Sha
    $HydorWriter.BranchSha = 'd' * 40
    { InModuleScope WinGet.Publication -Parameters @{ P = $HydorPub; Pr = $HydorPr; Exp = $New01593Sha } {
        param($P, $Pr, $Exp)
        Assert-WinGetInPlacePostUpdateLiveHead -Publication $P -UpdatedPull $Pr -PrNumber 504153 -ExpectedHeadSha $Exp -ExpectedBranch 'hydor-Newpackage' `
          -ExpectedHeadRepoId 200 -ExpectedBaseRepoId 100 -ExpectedBaseRef 'master' -ExpectedTitle 'New package: algoprog.Hydor version 0.159.3' `
          -Identifier 'algoprog.Hydor' -Version '0.159.3' -RetryDelaysMs @()
      } } | Should -Throw '*head or coordinates changed before settlement*'

    # (c) Merged PR reporting older SHA (1*40) while writer branch has expected SHA (9*40) -> FAILS CLOSED (never false AlreadyPublished)!
    $HydorPr.state = 'closed'
    $HydorPr.merged = $true
    $HydorPr.head.sha = $StalePrSha
    $HydorWriter.BranchSha = $New01593Sha
    { InModuleScope WinGet.Publication -Parameters @{ P = $HydorPub; Pr = $HydorPr; Exp = $New01593Sha } {
        param($P, $Pr, $Exp)
        Assert-WinGetInPlacePostUpdateLiveHead -Publication $P -UpdatedPull $Pr -PrNumber 504153 -ExpectedHeadSha $Exp -ExpectedBranch 'hydor-Newpackage' `
          -ExpectedHeadRepoId 200 -ExpectedBaseRepoId 100 -ExpectedBaseRef 'master' -ExpectedTitle 'New package: algoprog.Hydor version 0.159.3' `
          -Identifier 'algoprog.Hydor' -Version '0.159.3' -RetryDelaysMs @()
      } } | Should -Throw '*head or coordinates changed before settlement*'

    # 3. Supersession removes obsolete in-place plans AND their unfinished Prepared/AwaitingTitle receipts atomically, and rolls back on save failure!
    $H = New-AuthorTokenHarness -Author 'spectopo' -EnablePendingPackage
    $H.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
    $Binding = Get-WinGetPublicationBinding -Publication $H.Publication
    $AddB64 = [ordered]@{ 'manifests/a/algoprog/Hydor/0.158.0/algoprog.Hydor.yaml' = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("PackageIdentifier: algoprog.Hydor`n")) }
    $Script:SavedData = [ordered]@{
      Publications = [ordered]@{
        'rec-old-prepared' = [ordered]@{
          TargetId = $Binding.TargetId; Mode = 'PullRequest'; PackageIdentifier = 'algoprog.Hydor'; PackageVersion = '0.158.0'
          Writer = $Binding.Writer; Destination = $Binding.Destination; BaseRef = 'master'; Status = 'Prepared'
          SnapshotId = 3; PlanHash = ('a' * 64); Branch = 'hydor-Newpackage'; PullRequestNumber = 504153
        }
        'rec-old-settled' = [ordered]@{
          TargetId = $Binding.TargetId; Mode = 'PullRequest'; PackageIdentifier = 'algoprog.Hydor'; PackageVersion = '0.157.0'
          Writer = $Binding.Writer; Destination = $Binding.Destination; BaseRef = 'master'; Status = 'UpdatedPullRequest'
          SnapshotId = 2; PlanHash = ('2' * 64); ContentHash = ('3' * 64); Branch = 'hydor-Newpackage'; Commit = $StalePrSha; PullRequestNumber = 504153
        }
      }
      PendingPublicationPlans = [ordered]@{
        'hydor-plan-01580' = [ordered]@{
          PlanKey = 'hydor-plan-01580'; SnapshotId = 3; PackageIdentifier = 'algoprog.Hydor'; PackageVersion = '0.158.0'; SourceVersion = '0.158.0'; TargetBinding = $Binding
          Actions = @([ordered]@{
              ActionIndex = 0; Kind = 'InPlaceUpdate'; ReferencePolicy = 'PendingPackage'; Shape = 'Add'; TargetVersion = '0.158.0'
              PullRequestNumber = 504153; PullRequestUrl = 'https://github.com/microsoft/winget-pkgs/pull/504153'; Branch = 'hydor-Newpackage'
              OriginalHeadSha = $StalePrSha; BaseSha = $StalePrSha; ExpectedTitle = 'New package: algoprog.Hydor version 0.158.0'
              Message = 'New package: algoprog.Hydor version 0.158.0'; Deletions = @(); AdditionsBase64 = $AddB64
              PlanHash = ('a' * 64); ContentHash = ('b' * 64); Status = 'Prepared'; Commit = ''
            })
        }
      }
    }
    $NewReceipt = [ordered]@{
      TargetId = $Binding.TargetId; Mode = 'PullRequest'; PackageIdentifier = 'algoprog.Hydor'; PackageVersion = '0.159.3'; SourceVersion = '0.159.3'
      Writer = $Binding.Writer; Destination = $Binding.Destination; BaseRef = 'master'; Status = 'UpdatedPullRequest'
      SnapshotId = 8; PlanHash = ('9' * 64); ContentHash = ('8' * 64); Branch = 'hydor-Newpackage'; Commit = $New01593Sha; PullRequestNumber = 504153
      Baseline = @{ Revision = $Writer0158Sha; PullRequestNumber = 504153 }; Deletions = @('old.yaml'); RemovalReason = 'Replace'
    }
    Mock -ModuleName WinGet.Publication Get-DumplingsTaskData { $Script:SavedData }
    Mock -ModuleName WinGet.Publication Save-DumplingsTaskData { }
    InModuleScope WinGet.Publication -Parameters @{ Task = $H.Task; Rec = $NewReceipt; Sha = $New01593Sha } {
      param($Task, $Rec, $Sha)
      Save-WinGetPublicationStateAtomically -Task $Task -Receipt $Rec -VerifiedLiveHeadSha $Sha
    }
    # Superseded plan AND its unfinished Prepared receipt removed; same-PR older settled receipt (Snapshot 2) collapsed!
    $Script:SavedData.Contains('PendingPublicationPlans') | Should -BeFalse
    $Script:SavedData.Publications.Contains('rec-old-prepared') | Should -BeFalse
    $Script:SavedData.Publications.Contains('rec-old-settled') | Should -BeFalse
    $Script:SavedData.Publications.Count | Should -Be 1
    $Kept = @($Script:SavedData.Publications.Values)[0]
    $Kept.SnapshotId | Should -Be 8
    $Kept.Contains('Baseline') | Should -BeFalse
    $Kept.Contains('Deletions') | Should -BeFalse
    $Kept.Contains('RemovalReason') | Should -BeFalse
    $Kept.Writer.Contains('Owner') | Should -BeFalse
    $Kept.Writer['ManifestPath'] | Should -BeExactly 'manifests'

    # 4. Per-route retention cap (3) preserves Ice-referenced & pending-referenced snapshots and compacts retained legacy receipts
    $Script:SavedData = [ordered]@{
      LastScannedSnapshotId = 10
      PendingMetadata = @(
        [ordered]@{ SnapshotId = 2; PublicationSnapshotId = 2; DeliveryStatus = 'Pending'; PendingFields = @('ReleaseNotes'); Values = [ordered]@{} }
      )
      Publications = [ordered]@{}
    }
    foreach ($S in @(1, 2, 3, 4, 5, 6)) {
      $LegacyRec = [ordered]@{
        TargetId = $Binding.TargetId; Mode = 'PullRequest'; PackageIdentifier = 'Acme.Retain'; PackageVersion = "1.$S"; SourceVersion = "1.$S"
        Writer = @{ Kind = 'GitHub'; RepositoryId = 200; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' }
        Destination = @{ Kind = 'GitHub'; RepositoryId = 100; Owner = 'microsoft'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' }
        BaseRef = 'master'; Status = 'Submitted'; SnapshotId = $S; PlanHash = ("$S" * 64); ContentHash = ("$S" * 64)
        Branch = "dumplings/acme-1.$S"; Commit = ("$S" * 40); PullRequestNumber = (1000 + $S)
        Baseline = @{ Revision = ('0' * 40) }; Deletions = @('old.yaml'); RemovalReason = 'Reuse'
      }
      $Script:SavedData.Publications["legacy-$S"] = $LegacyRec
    }
    $LatestRec = [ordered]@{
      TargetId = $Binding.TargetId; Mode = 'PullRequest'; PackageIdentifier = 'Acme.Retain'; PackageVersion = '1.7'; SourceVersion = '1.7'
      Writer = $Binding.Writer; Destination = $Binding.Destination; BaseRef = 'master'; Status = 'Submitted'
      SnapshotId = 7; PlanHash = ('7' * 64); ContentHash = ('7' * 64); Branch = 'dumplings/acme-1.7'; Commit = ('7' * 40); PullRequestNumber = 1007
    }
    InModuleScope WinGet.Publication -Parameters @{ Task = $H.Task; Rec = $LatestRec } {
      param($Task, $Rec)
      Save-WinGetPublicationStateAtomically -Task $Task -Receipt $Rec
    }
    $KeptSnaps = @($Script:SavedData.Publications.Values | ForEach-Object { [long]$_.SnapshotId } | Sort-Object)
    # Keeps newest 3 (5, 6, 7) PLUS Ice-protected Snapshot 2; drops 1, 3, 4; compacts retained legacy receipts!
    $KeptSnaps | Should -Be @(2, 5, 6, 7)
    foreach ($RecVal in @($Script:SavedData.Publications.Values)) {
      $RecVal.Contains('Baseline') | Should -BeFalse
      $RecVal.Writer.Contains('Owner') | Should -BeFalse
      $RecVal.Writer.Contains('ManifestPath') | Should -BeTrue
    }
  }

  It 'retires exact closed-unmerged BranchAction plans atomically with unfinished receipts while staying fail-closed on ambiguity' {
    $AddB64 = [ordered]@{ 'manifests/s/Snowflake/CortexCode/2.2.1/Snowflake.CortexCode.yaml' = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("PackageIdentifier: Snowflake.CortexCode`n")) }
    $CommitSha = ('8' * 40)
    $BaseSha = ('7' * 40)
    $PlanHash = ('e' * 64)

    $NewScenario = {
      param([object[]]$ListPrs, [hashtable]$PrByNum, [switch]$MultiAction, [switch]$FailSave)
      $H = New-AuthorTokenHarness -Author 'spectopo'
      $H.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
      $WriterId = [long]$H.Publication.Writer.GetIdentity().RepositoryId
      $TargetId = [long]$H.Publication.PullRequest.GetIdentity().RepositoryId
      $Binding = Get-WinGetPublicationBinding -Publication $H.Publication
      $CommitCopy = $CommitSha
      $ListCopy = $ListPrs
      $MapCopy = $PrByNum
      $H.Publication.Writer | Add-Member ScriptMethod GetPlanCommit { param($Ref, $Changes) $CommitCopy }.GetNewClosure() -Force
      $H.Publication.PullRequest | Add-Member ScriptMethod FindPullRequests { param($O, $B, $Base) $ListCopy }.GetNewClosure() -Force
      $H.Publication.PullRequest | Add-Member ScriptMethod GetPullRequest {
        param($Num)
        if ($MapCopy.ContainsKey([int]$Num)) { return $MapCopy[[int]$Num] }
        throw "PR #$Num not found"
      }.GetNewClosure() -Force
      $RemoveCalled = [ref]0
      $H.Publication.PullRequest | Add-Member ScriptMethod ReadVersionFiles {
        param($Pkg, $Ver, $Rev)
        $RemoveCalled.Value++
        @("manifests/s/Snowflake/CortexCode/$Ver/Snowflake.CortexCode.yaml")
      }.GetNewClosure() -Force
      $Actions = [Collections.Generic.List[object]]::new()
      $Actions.Add([ordered]@{
          ActionIndex = 0; Kind = 'BranchAction'; Shape = 'AddAndRemove'; TargetVersion = '2.2.1'; RemoveVersion = '2.1.5'
          Branch = 'dumplings/Snowflake.CortexCode-2.2.1-e5ce7eebba1c3366'; BaseSha = $BaseSha
          Message = 'New version: Snowflake.CortexCode version 2.2.1'; AdditionsBase64 = $AddB64
          Deletions = @('manifests/s/Snowflake/CortexCode/2.1.5/Snowflake.CortexCode.yaml', 'manifests/s/Snowflake/CortexCode/2.1.5/Snowflake.CortexCode.installer.yaml', 'manifests/s/Snowflake/CortexCode/2.1.5/Snowflake.CortexCode.locale.en-US.yaml')
          ContentHash = ('2' * 64); PlanHash = $PlanHash; Status = 'Prepared'; Commit = ''
        })
      if ($MultiAction) {
        $Actions.Add([ordered]@{
            ActionIndex = 1; Kind = 'BranchAction'; Shape = 'Remove'; TargetVersion = $null; RemoveVersion = '2.1.5'
            Branch = 'dumplings/remove-Snowflake.CortexCode-2.1.5-1111222233334444'; BaseSha = $BaseSha
            Message = 'Remove version: Snowflake.CortexCode version 2.1.5'; Additions = [ordered]@{}
            Deletions = @('manifests/s/Snowflake/CortexCode/2.1.5/Snowflake.CortexCode.yaml', 'manifests/s/Snowflake/CortexCode/2.1.5/Snowflake.CortexCode.installer.yaml', 'manifests/s/Snowflake/CortexCode/2.1.5/Snowflake.CortexCode.locale.en-US.yaml')
            ContentHash = ''; PlanHash = ('f' * 64); Status = 'Prepared'; Commit = ''
          })
      }
      $Script:SavedData = [ordered]@{
        Publications = [ordered]@{
          'rec-221-prepared' = [ordered]@{
            TargetId = $Binding.TargetId; Mode = 'PullRequest'; PackageIdentifier = 'Snowflake.CortexCode'; PackageVersion = '2.2.1'
            Writer = $Binding.Writer; Destination = $Binding.Destination; BaseRef = 'master'; Status = 'Prepared'
            SnapshotId = 3; PlanHash = $PlanHash; Branch = 'dumplings/Snowflake.CortexCode-2.2.1-e5ce7eebba1c3366'
          }
          'rec-222-submitted' = [ordered]@{
            TargetId = $Binding.TargetId; Mode = 'PullRequest'; PackageIdentifier = 'Snowflake.CortexCode'; PackageVersion = '2.2.2'
            Writer = $Binding.Writer; Destination = $Binding.Destination; BaseRef = 'master'; Status = 'Submitted'
            SnapshotId = 4; PlanHash = ('3' * 64); Branch = 'dumplings/Snowflake.CortexCode-2.2.2-36119a99e09b1112'; PullRequestNumber = 511171
          }
        }
        PendingPublicationPlans = [ordered]@{
          'cortex-221' = [ordered]@{
            PlanKey = 'cortex-221'; SnapshotId = 3; ReferenceIdentifier = 'Snowflake.CortexCode'; PackageIdentifier = 'Snowflake.CortexCode'
            PackageVersion = '2.2.1'; SourceVersion = '2.2.1'; TargetBinding = $Binding; Actions = @($Actions.ToArray())
          }
        }
      }
      $Script:SaveCount = 0
      $Script:ResLogs = [Collections.Generic.List[string]]::new()
      Mock -ModuleName WinGet.Publication Get-DumplingsTaskData { $Script:SavedData }
      if ($FailSave) {
        Mock -ModuleName WinGet.Publication Save-DumplingsTaskData { throw 'Simulated disk full during save' }
      } else {
        Mock -ModuleName WinGet.Publication Save-DumplingsTaskData { $Script:SaveCount++ }
      }
      Mock -ModuleName WinGet.Publication New-DumplingsTaskLogger {
        param($Context)
        $ListRef = $Script:ResLogs
        return { param($Msg, $Level) $ListRef.Add("[$Level] $Msg") }.GetNewClosure()
      }
      $H.Task | Add-Member NoteProperty Services @{ publish = @($H.Publication) } -Force
      return [pscustomobject]@{ Harness = $H; WriterId = $WriterId; TargetId = $TargetId; RemoveCalled = $RemoveCalled }
    }

    # 1. Exact closed unmerged PR (#510764) on multi-action plan retires plan + unfinished 2.2.1 receipt in ONE save, keeps 2.2.2 Submitted receipt, and never runs trailing Remove
    $ClosedListPr = [pscustomobject]@{
      number = 510764; html_url = 'https://github.com/microsoft/winget-pkgs/pull/510764'; state = 'closed'; merged_at = $null
      head = [pscustomobject]@{ ref = 'dumplings/Snowflake.CortexCode-2.2.1-e5ce7eebba1c3366'; sha = $CommitSha; repo = [pscustomobject]@{ id = 200 } }
      base = [pscustomobject]@{ ref = 'master'; repo = [pscustomobject]@{ id = 100 } }
    }
    $ClosedAuthPr = [pscustomobject]@{
      number = 510764; html_url = 'https://github.com/microsoft/winget-pkgs/pull/510764'; state = 'closed'; merged = $false; merged_at = $null
      head = [pscustomobject]@{ ref = 'dumplings/Snowflake.CortexCode-2.2.1-e5ce7eebba1c3366'; sha = $CommitSha; repo = [pscustomobject]@{ id = 200 } }
      base = [pscustomobject]@{ ref = 'master'; repo = [pscustomobject]@{ id = 100 } }
    }
    $S1 = & $NewScenario -ListPrs @($ClosedListPr) -PrByNum @{ 510764 = $ClosedAuthPr } -MultiAction
    Resume-DumplingsTaskPublicationPlan -Context $S1.Harness.Task
    $Script:SaveCount | Should -Be 1
    $Script:SavedData.Contains('PendingPublicationPlans') | Should -BeFalse
    $Script:SavedData.Publications.Contains('rec-221-prepared') | Should -BeFalse
    $Script:SavedData.Publications.Contains('rec-222-submitted') | Should -BeTrue
    $S1.RemoveCalled.Value | Should -Be 0
    ($Script:ResLogs -join "`n") | Should -Match '\[Info\] Retiring pending publication plan .* pull request #510764 .* closed without merge'

    # 2. Malformed merge metadata (merged_at = $false) must fail closed and retain plan + receipt
    $BadAuthPr = [pscustomobject]@{
      number = 510764; html_url = 'https://github.com/microsoft/winget-pkgs/pull/510764'; state = 'closed'; merged = $false; merged_at = $false
      head = [pscustomobject]@{ ref = 'dumplings/Snowflake.CortexCode-2.2.1-e5ce7eebba1c3366'; sha = $CommitSha; repo = [pscustomobject]@{ id = 200 } }
      base = [pscustomobject]@{ ref = 'master'; repo = [pscustomobject]@{ id = 100 } }
    }
    $S2 = & $NewScenario -ListPrs @($ClosedListPr) -PrByNum @{ 510764 = $BadAuthPr }
    Resume-DumplingsTaskPublicationPlan -Context $S2.Harness.Task
    $Script:SavedData.PendingPublicationPlans.Contains('cortex-221') | Should -BeTrue
    $Script:SavedData.Publications.Contains('rec-221-prepared') | Should -BeTrue
    ($Script:ResLogs -join "`n") | Should -Match 'lacks authoritative unmerged closure evidence'

    # 3. Exact closed PR + another OPEN PR on the same branch (e.g., fixup head) must fail closed and retain plan
    $AdvancedOpenPr = [pscustomobject]@{
      number = 510999; html_url = 'https://github.com/microsoft/winget-pkgs/pull/510999'; state = 'open'; merged_at = $null
      head = [pscustomobject]@{ ref = 'dumplings/Snowflake.CortexCode-2.2.1-e5ce7eebba1c3366'; sha = ('9' * 40); repo = [pscustomobject]@{ id = 200 } }
      base = [pscustomobject]@{ ref = 'master'; repo = [pscustomobject]@{ id = 100 } }
    }
    $S3 = & $NewScenario -ListPrs @($ClosedListPr, $AdvancedOpenPr) -PrByNum @{ 510764 = $ClosedAuthPr }
    Resume-DumplingsTaskPublicationPlan -Context $S3.Harness.Task
    $Script:SavedData.PendingPublicationPlans.Contains('cortex-221') | Should -BeTrue
    ($Script:ResLogs -join "`n") | Should -Match 'has open pull request #510999 .* differs from the planned commit'

    # 4. Persistence failure during retirement rolls back in-memory Data cleanly
    $S4 = & $NewScenario -ListPrs @($ClosedListPr) -PrByNum @{ 510764 = $ClosedAuthPr } -FailSave
    Resume-DumplingsTaskPublicationPlan -Context $S4.Harness.Task
    $Script:SavedData.PendingPublicationPlans.Contains('cortex-221') | Should -BeTrue
    $Script:SavedData.Publications.Contains('rec-221-prepared') | Should -BeTrue
    ($Script:ResLogs -join "`n") | Should -Match 'Simulated disk full during save'

    # 5. Missing authoritative coordinates (head.ref, base.ref, or base.repo.id) or missing GetPullRequest must fail closed
    foreach ($IncompleteAuth in @(
      [pscustomobject]@{ number = 510764; state = 'closed'; merged = $false; merged_at = $null; head = [pscustomobject]@{ ref = ''; sha = $CommitSha; repo = [pscustomobject]@{ id = 200 } }; base = [pscustomobject]@{ ref = 'master'; repo = [pscustomobject]@{ id = 100 } } }
      [pscustomobject]@{ number = 510764; state = 'closed'; merged = $false; merged_at = $null; head = [pscustomobject]@{ ref = 'dumplings/Snowflake.CortexCode-2.2.1-e5ce7eebba1c3366'; sha = $CommitSha; repo = [pscustomobject]@{ id = 200 } }; base = [pscustomobject]@{ ref = ''; repo = [pscustomobject]@{ id = 100 } } }
      [pscustomobject]@{ number = 510764; state = 'closed'; merged = $false; merged_at = $null; head = [pscustomobject]@{ ref = 'dumplings/Snowflake.CortexCode-2.2.1-e5ce7eebba1c3366'; sha = $CommitSha; repo = [pscustomobject]@{ id = 200 } }; base = [pscustomobject]@{ ref = 'master'; repo = [pscustomobject]@{ id = 0 } } }
    )) {
      $SInc = & $NewScenario -ListPrs @($ClosedListPr) -PrByNum @{ 510764 = $IncompleteAuth }
      Resume-DumplingsTaskPublicationPlan -Context $SInc.Harness.Task
      $Script:SavedData.PendingPublicationPlans.Contains('cortex-221') | Should -BeTrue
      ($Script:ResLogs -join "`n") | Should -Match 'lacks authoritative unmerged closure evidence'
    }

    $SNoGet = & $NewScenario -ListPrs @($ClosedListPr) -PrByNum @{ 510764 = $ClosedAuthPr }
    $SNoGet.Harness.Publication.PullRequest.PSObject.Members.Remove('GetPullRequest')
    Resume-DumplingsTaskPublicationPlan -Context $SNoGet.Harness.Task
    $Script:SavedData.PendingPublicationPlans.Contains('cortex-221') | Should -BeTrue
    ($Script:ResLogs -join "`n") | Should -Match 'GetPullRequest is unavailable'
  }

  It 'reconciles advanced-head merged BranchAction PRs only when destination intent is verified and updates Action Commit SHA' {
    $AddB64 = [ordered]@{ 'manifests/a/Argente/Utilities/3.1.1.8/Argente.Utilities.yaml' = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("PackageIdentifier: Argente.Utilities`n")) }
    $PlannedCommit = ('8' * 40)
    $MergedFixupSha = ('4' * 40)
    $BaseSha = ('f' * 40)
    $ArgenteBranch = 'dumplings/Argente.Utilities-3.1.1.8-5461c2cef82c088c'
    $ArgenteDels = @(
      'manifests/a/Argente/Utilities/3.0.8.9/Argente.Utilities.yaml'
      'manifests/a/Argente/Utilities/3.0.8.9/Argente.Utilities.installer.yaml'
      'manifests/a/Argente/Utilities/3.0.8.9/Argente.Utilities.locale.en-US.yaml'
    )
    $MergedPrObj = [pscustomobject]@{
      number = 510765; html_url = 'https://github.com/microsoft/winget-pkgs/pull/510765'; state = 'closed'; merged = $true; merged_at = '2026-12-19T04:52:25Z'
      head = [pscustomobject]@{ ref = $ArgenteBranch; sha = $MergedFixupSha; repo = [pscustomobject]@{ id = 200 } }
      base = [pscustomobject]@{ ref = 'master'; repo = [pscustomobject]@{ id = 100 } }
    }
    $ExactClosedPrObj = [pscustomobject]@{
      number = 510700; html_url = 'https://github.com/microsoft/winget-pkgs/pull/510700'; state = 'closed'; merged = $false; merged_at = $null
      head = [pscustomobject]@{ ref = $ArgenteBranch; sha = $PlannedCommit; repo = [pscustomobject]@{ id = 200 } }
      base = [pscustomobject]@{ ref = 'master'; repo = [pscustomobject]@{ id = 100 } }
    }

    $RunMergeCase = {
      param([string]$Shape, [object[]]$PrList, [scriptblock]$ReadFilesImpl, [string[]]$Deletions = $ArgenteDels, [string]$RemoveVer = '3.0.8.9', [bool]$IsPlanAppliedVal = $false, [switch]$OmitReadFiles)
      $H = New-AuthorTokenHarness -Author 'spectopo'
      $H.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
      $Binding = Get-WinGetPublicationBinding -Publication $H.Publication
      $PrListCopy = $PrList
      $H.Publication.Writer | Add-Member ScriptMethod GetPlanCommit { param($Ref, $Changes) throw 'Branch changed after fixup commit' } -Force
      $H.Publication.PullRequest | Add-Member ScriptMethod FindPullRequests { param($O, $B, $Base) $PrListCopy }.GetNewClosure() -Force
      $H.Publication.PullRequest | Add-Member ScriptMethod GetHead { param($Ref) @{ Sha = ('a' * 40); TreeSha = ('b' * 40) } } -Force
      if (-not $OmitReadFiles) {
        $H.Publication.PullRequest | Add-Member ScriptMethod ReadVersionFiles $ReadFilesImpl -Force
      }
      $AppliedCopy = $IsPlanAppliedVal
      $H.Publication.PullRequest | Add-Member ScriptMethod IsPlanApplied { param($Ref, $Ch) $AppliedCopy }.GetNewClosure() -Force
      $Script:SavedData = [ordered]@{
        PendingPublicationPlans = [ordered]@{
          'argente-3118' = [ordered]@{
            PlanKey = 'argente-3118'; SnapshotId = 2; ReferenceIdentifier = 'Argente.Utilities'; PackageIdentifier = 'Argente.Utilities'
            PackageVersion = '3.1.1.8'; SourceVersion = '3.1.1.8'; TargetBinding = $Binding
            Actions = @([ordered]@{
                ActionIndex = 0; Kind = 'BranchAction'; Shape = $Shape; TargetVersion = '3.1.1.8'; RemoveVersion = $RemoveVer
                Branch = $ArgenteBranch; BaseSha = $BaseSha; Message = 'New version: Argente.Utilities version 3.1.1.8'
                AdditionsBase64 = $AddB64; Deletions = $Deletions; ContentHash = ('1' * 64); PlanHash = ('5' * 64)
                Status = 'AwaitingPullRequest'; Commit = $PlannedCommit
              })
          }
        }
      }
      $Script:ResLogs = [Collections.Generic.List[string]]::new()
      Mock -ModuleName WinGet.Publication Get-DumplingsTaskData { $Script:SavedData }
      Mock -ModuleName WinGet.Publication Save-DumplingsTaskData { }
      Mock -ModuleName WinGet.Publication New-DumplingsTaskLogger {
        param($Context)
        $ListRef = $Script:ResLogs
        return { param($Msg, $Level) $ListRef.Add("[$Level] $Msg") }.GetNewClosure()
      }
      $H.Task | Add-Member NoteProperty Services @{ publish = @($H.Publication) } -Force
      $H.Task | Add-Member NoteProperty PublicationResults ([Collections.Generic.List[object]]::new()) -Force
      Resume-DumplingsTaskPublicationPlan -Context $H.Task
      return $H
    }

    # 1. Exact closed PR + verified advanced-head merged PR (#510765) prefers verified merge -> AlreadyPublished with fixup Commit SHA
    $H1 = & $RunMergeCase -Shape 'AddAndRemove' -PrList @($ExactClosedPrObj, $MergedPrObj) -ReadFilesImpl {
      param($Pkg, $Ver, $Rev)
      if ($Pkg -ceq 'Argente.Utilities' -and $Ver -ceq '3.1.1.8') {
        return @(
          'manifests/a/Argente/Utilities/3.1.1.8/Argente.Utilities.yaml'
          'manifests/a/Argente/Utilities/3.1.1.8/Argente.Utilities.installer.yaml'
          'manifests/a/Argente/Utilities/3.1.1.8/Argente.Utilities.locale.en-US.yaml'
        )
      }
      return , [string[]]@()
    }
    $Script:SavedData.Contains('PendingPublicationPlans') | Should -BeFalse
    $H1.Task.PublicationResults.Count | Should -Be 1
    $H1.Task.PublicationResults[0].Status | Should -BeExactly 'AlreadyPublished'
    $H1.Task.PublicationResults[0].PullRequestNumber | Should -Be 510765
    $H1.Task.PublicationResults[0].Commit | Should -BeExactly $MergedFixupSha

    # 2. AddAndRemove where old version (or renamed reference package version) is STILL present on destination must fail closed
    $RenameDels = @(
      'manifests/o/OldVendor/Utilities/3.0.8.9/OldVendor.Utilities.yaml'
      'manifests/o/OldVendor/Utilities/3.0.8.9/OldVendor.Utilities.installer.yaml'
      'manifests/o/OldVendor/Utilities/3.0.8.9/OldVendor.Utilities.locale.en-US.yaml'
    )
    $null = & $RunMergeCase -Shape 'AddAndRemove' -PrList @($MergedPrObj) -Deletions $RenameDels -ReadFilesImpl {
      param($Pkg, $Ver, $Rev)
      if ($Pkg -ceq 'Argente.Utilities' -and $Ver -ceq '3.1.1.8') {
        return @(
          'manifests/a/Argente/Utilities/3.1.1.8/Argente.Utilities.yaml'
          'manifests/a/Argente/Utilities/3.1.1.8/Argente.Utilities.installer.yaml'
          'manifests/a/Argente/Utilities/3.1.1.8/Argente.Utilities.locale.en-US.yaml'
        )
      }
      if ($Pkg -ceq 'OldVendor.Utilities' -and $Ver -ceq '3.0.8.9') {
        return @('manifests/o/OldVendor/Utilities/3.0.8.9/OldVendor.Utilities.yaml')
      }
      return @()
    }
    $Script:SavedData.PendingPublicationPlans.Contains('argente-3118') | Should -BeTrue
    ($Script:ResLogs -join "`n") | Should -Match 'could not be verified against current destination state'

    # 3. Missing, null, or throwing ReadVersionFiles fails closed and retains plan
    $null = & $RunMergeCase -Shape 'AddAndRemove' -PrList @($MergedPrObj) -ReadFilesImpl { param($Pkg, $Ver, $Rev) throw 'Simulated transient API error' }
    $Script:SavedData.PendingPublicationPlans.Contains('argente-3118') | Should -BeTrue
    ($Script:ResLogs -join "`n") | Should -Match 'Simulated transient API error'

    $null = & $RunMergeCase -Shape 'AddAndRemove' -PrList @($MergedPrObj) -ReadFilesImpl {
      param($Pkg, $Ver, $Rev)
      if ($Pkg -ceq 'Argente.Utilities' -and $Ver -ceq '3.1.1.8') {
        return @(
          'manifests/a/Argente/Utilities/3.1.1.8/Argente.Utilities.yaml'
          'manifests/a/Argente/Utilities/3.1.1.8/Argente.Utilities.installer.yaml'
          'manifests/a/Argente/Utilities/3.1.1.8/Argente.Utilities.locale.en-US.yaml'
        )
      }
      return $null
    }
    $Script:SavedData.PendingPublicationPlans.Contains('argente-3118') | Should -BeTrue

    $null = & $RunMergeCase -Shape 'AddAndRemove' -PrList @($MergedPrObj) -OmitReadFiles -ReadFilesImpl { , [string[]]@() }
    $Script:SavedData.PendingPublicationPlans.Contains('argente-3118') | Should -BeTrue

    # 4. Update shape rejects merged PR when IsPlanApplied is false, settles when IsPlanApplied is true
    $null = & $RunMergeCase -Shape 'Update' -PrList @($MergedPrObj) -Deletions @() -RemoveVer '' -IsPlanAppliedVal $false -ReadFilesImpl { @() }
    $Script:SavedData.PendingPublicationPlans.Contains('argente-3118') | Should -BeTrue
    $H4 = & $RunMergeCase -Shape 'Update' -PrList @($MergedPrObj) -Deletions @() -RemoveVer '' -IsPlanAppliedVal $true -ReadFilesImpl { @() }
    $Script:SavedData.Contains('PendingPublicationPlans') | Should -BeFalse
    $H4.Task.PublicationResults[0].Status | Should -BeExactly 'AlreadyPublished'

    # 5. Merged PR missing base.repo.id fails closed on strict coordinate check
    $MergedNoBaseRepo = [pscustomobject]@{
      number = 510765; html_url = 'https://github.com/microsoft/winget-pkgs/pull/510765'; state = 'closed'; merged = $true; merged_at = '2026-12-19T04:52:25Z'
      head = [pscustomobject]@{ ref = $ArgenteBranch; sha = $MergedFixupSha; repo = [pscustomobject]@{ id = 200 } }
      base = [pscustomobject]@{ ref = 'master'; repo = $null }
    }
    $null = & $RunMergeCase -Shape 'Add' -PrList @($MergedNoBaseRepo) -Deletions @() -RemoveVer '' -ReadFilesImpl {
      param($Pkg, $Ver, $Rev)
      @(
        'manifests/a/Argente/Utilities/3.1.1.8/Argente.Utilities.yaml'
        'manifests/a/Argente/Utilities/3.1.1.8/Argente.Utilities.installer.yaml'
        'manifests/a/Argente/Utilities/3.1.1.8/Argente.Utilities.locale.en-US.yaml'
      )
    }
    $Script:SavedData.PendingPublicationPlans.Contains('argente-3118') | Should -BeTrue
    ($Script:ResLogs -join "`n") | Should -Match 'incomplete or mismatched coordinates'
  }

  It 'settles exact-commit merged AwaitingTitle InPlaceUpdate as AlreadyPublished even if title was not patched before merge and rolls back cleanly on save failure' {
    $H = New-AuthorTokenHarness -Author 'SpecterShell'
    $H.Repo.Pull.head.sha = ('c' * 40)
    $H.Repo.Pull.title = 'New package: Vibex.Vibex version 0.1.16'
    $H.Repo.Pull.state = 'closed'
    $H.Repo.Pull.merged = $true
    $H.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
    $Binding = Get-WinGetPublicationBinding -Publication $H.Publication
    $Script:SavedData = [ordered]@{
      PendingPublicationPlans = [ordered]@{
        'merged-old-title' = [ordered]@{
          PlanKey = 'merged-old-title'; SnapshotId = 3; PackageIdentifier = 'Vibex.Vibex'; PackageVersion = '0.1.17'; SourceVersion = '0.1.17'; TargetBinding = $Binding
          Actions = @([ordered]@{
              ActionIndex = 0; Kind = 'InPlaceUpdate'; Shape = 'Add'; TargetVersion = '0.1.17'; PullRequestNumber = 42
              PullRequestUrl = 'https://github.com/upstream/winget-pkgs/pull/42'; Branch = 'example-1.5'; OriginalHeadSha = ('b' * 40)
              BaseSha = ('b' * 40); ExpectedTitle = 'New package: Vibex.Vibex version 0.1.17'; Message = 'New package: Vibex.Vibex version 0.1.17'
              Deletions = @(); PlanHash = ('1' * 64); ContentHash = ('2' * 64); Status = 'AwaitingTitle'; Commit = ('c' * 40)
            })
        }
      }
    }
    $Script:FailOnce = $true
    Mock -ModuleName WinGet.Publication Get-DumplingsTaskData { $Script:SavedData }
    Mock -ModuleName WinGet.Publication Save-DumplingsTaskData {
      if ($Script:FailOnce) { $Script:FailOnce = $false; throw 'Simulated transient save failure' }
    }
    $H.Task | Add-Member NoteProperty Services @{ publish = @($H.Publication) } -Force
    $H.Task | Add-Member NoteProperty PublicationResults ([Collections.Generic.List[object]]::new()) -Force

    # First attempt fails on Save-DumplingsTaskData -> in-memory plan must remain valid AwaitingTitle (never mutated to AlreadyPublished!)
    Resume-DumplingsTaskPublicationPlan -Context $H.Task
    $Script:SavedData.PendingPublicationPlans.Contains('merged-old-title') | Should -BeTrue
    $Script:SavedData.PendingPublicationPlans['merged-old-title'].Actions[0].Status | Should -BeExactly 'AwaitingTitle'
    $H.Task.PublicationResults.Count | Should -Be 0

    # Immediate retry succeeds cleanly -> AlreadyPublished and pending plan removed
    Resume-DumplingsTaskPublicationPlan -Context $H.Task
    @($H.Repo.Calls | Where-Object { $_.Kind -in 'commit', 'title-token', 'title-default' }).Count | Should -Be 0
    $Script:SavedData.Contains('PendingPublicationPlans') | Should -BeFalse
    $H.Task.PublicationResults.Count | Should -Be 1
    $H.Task.PublicationResults[0].Status | Should -BeExactly 'AlreadyPublished'
  }

  It 'recovers lost commit via GetPlanCommit despite frozen PR view, handles WriterBranch equality title-only shortcut, and rolls back supersession unfinished-receipt removal on save failure' {
    $StalePrSha = '1' * 40
    $BranchSha = '5' * 40
    $CommittedSha = '9' * 40
    $MergeBaseSha = '2' * 40

    # 1. Lost commit response during Prepared InPlaceUpdate resume recovers via Writer.GetPlanCommit even when PR view stays frozen at StalePrSha!
    $HLost = New-AuthorTokenHarness -Author 'spectopo'
    $HLost.Repo.Pull.head.sha = $StalePrSha
    $HLost.Repo.Pull.title = 'New package: algoprog.Hydor version 0.157.0'
    $HLost.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
    $BindingLost = Get-WinGetPublicationBinding -Publication $HLost.Publication
    $LostBranchState = [pscustomobject]@{ Sha = $BranchSha; CommitCalls = 0; GetPlanCommitCalls = 0 }
    $HLost.Publication.Writer | Add-Member ScriptMethod GetHead { param($Ref) @{ Sha = $LostBranchState.Sha; TreeSha = ('3' * 40) } }.GetNewClosure() -Force
    $HLost.Publication.Writer | Add-Member ScriptMethod Commit {
      param($Ref, $ExpectedSha, $Changes)
      $LostBranchState.CommitCalls++
      $LostBranchState.Sha = $CommittedSha
      throw 'Simulated lost HTTP response after commit succeeded'
    }.GetNewClosure() -Force
    $HLost.Publication.Writer | Add-Member ScriptMethod GetPlanCommit {
      param($Ref, $Changes)
      $LostBranchState.GetPlanCommitCalls++
      if ($LostBranchState.Sha -ceq $CommittedSha) { return $CommittedSha }
      throw 'Not applied'
    }.GetNewClosure() -Force
    # Keep PR view head.sha frozen at StalePrSha even after title patch!
    $HLost.Publication.PullRequest | Add-Member ScriptMethod SetPullRequestTitle {
      param($Num, $Title)
      $this.Calls.Add(@{ Kind = 'title-default'; Number = $Num; Title = $Title })
      $this.Pull.title = $Title
      return $this.Pull
    } -Force
    $LostAdd = [ordered]@{ 'manifests/a/algoprog/Hydor/0.159.3/algoprog.Hydor.yaml' = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("PackageIdentifier: algoprog.Hydor`nPackageVersion: 0.159.3`n")) }
    $Script:SavedData = [ordered]@{
      PendingPublicationPlans = [ordered]@{
        'lost-commit-frozen' = [ordered]@{
          PlanKey = 'lost-commit-frozen'; SnapshotId = 8; PackageIdentifier = 'algoprog.Hydor'; PackageVersion = '0.159.3'; SourceVersion = '0.159.3'; TargetBinding = $BindingLost
          Actions = @([ordered]@{
              ActionIndex = 0; Kind = 'InPlaceUpdate'; Shape = 'Add'; TargetVersion = '0.159.3'; PullRequestNumber = 42
              PullRequestUrl = 'https://github.com/upstream/winget-pkgs/pull/42'; Branch = 'example-1.5'; OriginalHeadSha = $BranchSha
              BaseSha = $BranchSha; ExpectedTitle = 'New package: algoprog.Hydor version 0.159.3'; Message = 'New package: algoprog.Hydor version 0.159.3'
              Deletions = @(); AdditionsBase64 = $LostAdd; PlanHash = ('1' * 64); ContentHash = ('2' * 64); Status = 'Prepared'; Commit = $null
              ReferencePolicy = 'PendingPackage'
            })
        }
      }
    }
    Mock -ModuleName WinGet.Publication Get-DumplingsTaskData { $Script:SavedData }
    Mock -ModuleName WinGet.Publication Save-DumplingsTaskData { }
    $HLost.Task | Add-Member NoteProperty Services @{ publish = @($HLost.Publication) } -Force
    $HLost.Task | Add-Member NoteProperty PublicationResults ([Collections.Generic.List[object]]::new()) -Force
    # First attempt: Commit pushes CommittedSha to writer branch then throws lost HTTP response -> plan retained as Prepared
    Resume-DumplingsTaskPublicationPlan -Context $HLost.Task
    $LostBranchState.CommitCalls | Should -Be 1
    $Script:SavedData.PendingPublicationPlans.Contains('lost-commit-frozen') | Should -BeTrue
    # Second attempt (PR view still frozen at StalePrSha): recovers CommittedSha via Writer.GetPlanCommit without re-committing!
    Resume-DumplingsTaskPublicationPlan -Context $HLost.Task
    $LostBranchState.CommitCalls | Should -Be 1
    $LostBranchState.GetPlanCommitCalls | Should -Be 1
    $Script:SavedData.Contains('PendingPublicationPlans') | Should -BeFalse
    $HLost.Task.PublicationResults.Count | Should -Be 1
    $HLost.Task.PublicationResults[0].Status | Should -BeExactly 'UpdatedPullRequest'
    $HLost.Task.PublicationResults[0].Commit | Should -BeExactly $CommittedSha
    @($HLost.Repo.Calls | Where-Object Kind -EQ 'title-default').Count | Should -Be 1

    # 2. WriterBranch equality shortcut + title-only reconciliation with stale PR view: 0 commits, 1 title patch, Commit == BranchSha
    $HEq = New-AuthorTokenHarness -Author 'spectopo'
    $HEq.Repo.Pull.head.sha = $StalePrSha
    $HEq.Repo.Pull.title = 'New package: Example.Package version 1.0'
    $HEq.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
    $HEq.Publication.Config.PendingPackage = @{ Enabled = $true; Action = 'UpdatePullRequest'; TrustedAuthors = @('spectopo'); SearchLimit = 30 }
    $HEq.Publication.Writer | Add-Member ScriptMethod GetHead { param($Ref) @{ Sha = $BranchSha; TreeSha = ('3' * 40) } }.GetNewClosure() -Force
    $HEq.Publication.PullRequest | Add-Member ScriptMethod SetPullRequestTitle {
      param($Num, $Title)
      $this.Calls.Add(@{ Kind = 'title-default'; Number = $Num; Title = $Title })
      $this.Pull.title = $Title
      return $this.Pull
    } -Force
    $Script:SavedData = [ordered]@{}
    $HEq.Task.CurrentState = [ordered]@{
      Version   = '1.5'
      Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/app-1.5.exe'; InstallerSha256 = ('B' * 64) })
    }
    $EqInitDocs = @{
      Version   = "PackageIdentifier: Example.Package`nPackageVersion: 1.5`nDefaultLocale: en-US`nManifestType: version`nManifestVersion: 1.12.0`n"
      Installer = "PackageIdentifier: Example.Package`nPackageVersion: 1.5`nInstallerType: nullsoft`nInstallers:`n- Architecture: x64`n  InstallerUrl: https://example.test/app-1.5.exe`n  InstallerSha256: " + ('B' * 64) + "`nManifestType: installer`nManifestVersion: 1.12.0`n"
      Locale    = @{ 'en-US' = "PackageIdentifier: Example.Package`nPackageVersion: 1.5`nPackageLocale: en-US`nPublisher: Example`nPackageName: Package`nLicense: MIT`nShortDescription: Example`nManifestType: defaultLocale`nManifestVersion: 1.12.0`n" }
    }
    $EqRef = [pscustomobject]@{
      SourceKind = 'WriterBranch'; PackageVersion = '1.5'; PullRequest = $HEq.Repo.Pull
      HeadSha = $BranchSha; BaseCommitSha = $MergeBaseSha; RemovedPaths = [string[]]@()
      Content = $EqInitDocs
      Manifest = (ConvertFrom-WinGetManifestYaml -Content $EqInitDocs)
    }
    $Script:EqActiveRef = $EqRef
    Mock Find-WinGetPublicationReference -ModuleName WinGet.Publication { $Script:EqActiveRef }
    $EqDry = Invoke-WinGetManifestPublication -Publication $HEq.Publication -Task $HEq.Task -SkipInstallerAnalysis -Dry
    $EqRef.Content = @{ Version = $EqDry.Content.Version; Installer = $EqDry.Content.Installer; Locale = $EqDry.Content.Locale }
    $EqRes = Invoke-WinGetManifestPublication -Publication $HEq.Publication -Task $HEq.Task -SkipInstallerAnalysis
    $EqRes.Status | Should -BeExactly 'UpdatedPullRequest'
    $EqRes.Commit | Should -BeExactly $BranchSha
    @($HEq.Repo.Calls | Where-Object Kind -EQ 'commit').Count | Should -Be 0
    @($HEq.Repo.Calls | Where-Object Kind -EQ 'title-default').Count | Should -Be 1
    $HEq.Repo.Pull.title | Should -BeExactly 'New package: Example.Package version 1.5'

    # 3. Save-failure rollback during supersession unfinished-receipt removal keeps both older pending plan AND its Prepared receipt intact!
    $SupData = [ordered]@{
      Publications = [ordered]@{
        'old-prep-rec' = [ordered]@{
          SnapshotId = 5L; Mode = 'PullRequest'; BaseRef = 'master'; Status = 'Prepared'
          PackageIdentifier = 'algoprog.Hydor'; PackageVersion = '0.159.1'; SourceVersion = '0.159.1'
          PullRequestNumber = 42; Branch = 'example-1.5'; PlanHash = ('5' * 64); ContentHash = ('6' * 64)
          Writer = $BindingLost.Writer; Destination = $BindingLost.Destination
        }
      }
      PendingPublicationPlans = [ordered]@{
        'old-prep-plan' = [ordered]@{
          PlanKey = 'old-prep-plan'; SnapshotId = 5L; PackageIdentifier = 'algoprog.Hydor'; PackageVersion = '0.159.1'; SourceVersion = '0.159.1'
          TargetBinding = $BindingLost
          Actions = @([ordered]@{
              ActionIndex = 0; Kind = 'InPlaceUpdate'; Shape = 'Add'; TargetVersion = '0.159.1'; PullRequestNumber = 42
              Branch = 'example-1.5'; OriginalHeadSha = $BranchSha; BaseSha = $BranchSha
              ExpectedTitle = 'New package: algoprog.Hydor version 0.159.1'; Deletions = @(); AdditionsBase64 = $LostAdd
              Status = 'Prepared'; Commit = $null; PlanHash = ('5' * 64); ContentHash = ('6' * 64)
            })
        }
      }
    }
    $Script:SavedData = $SupData
    Mock -ModuleName WinGet.Publication Get-DumplingsTaskData { $Script:SavedData }
    Mock -ModuleName WinGet.Publication Save-DumplingsTaskData { throw 'Simulated write error during supersession' }
    $SupTask = [pscustomobject]@{ Name = 'algoprog.Hydor'; Path = 'Tasks/algoprog.Hydor'; Config = @{}; SnapshotId = 8L; TaskData = $SupData }
    $NewSettled = [ordered]@{
      SnapshotId = 8L; Mode = 'PullRequest'; BaseRef = 'master'; Status = 'UpdatedPullRequest'
      PackageIdentifier = 'algoprog.Hydor'; PackageVersion = '0.159.3'; SourceVersion = '0.159.3'
      PullRequestNumber = 42; Branch = 'example-1.5'; Commit = $CommittedSha; PlanHash = ('9' * 64); ContentHash = ('8' * 64)
      Writer = $BindingLost.Writer; Destination = $BindingLost.Destination
    }
    $Script:FailSupSave = $true
    Mock -ModuleName WinGet.Publication Save-DumplingsTaskData {
      if ($Script:FailSupSave) { $Script:FailSupSave = $false; throw 'Simulated write error during supersession' }
    }
    {
      InModuleScope WinGet.Publication -Parameters @{ Task = $SupTask; Receipt = $NewSettled; Commit = $CommittedSha } {
        param($Task, $Receipt, $Commit)
        Save-WinGetPublicationStateAtomically -Task $Task -Receipt $Receipt -VerifiedLiveHeadSha $Commit
      }
    } | Should -Throw '*Simulated write error during supersession*'
    $SupData.PendingPublicationPlans.Contains('old-prep-plan') | Should -BeTrue
    $SupData.Publications.Contains('old-prep-rec') | Should -BeTrue
    @($SupData.Publications.Values | Where-Object { $_.SnapshotId -eq 8L }).Count | Should -Be 0
    # Once save succeeds, both the superseded pending plan AND its unfinished Prepared receipt are removed atomically!
    InModuleScope WinGet.Publication -Parameters @{ Task = $SupTask; Receipt = $NewSettled; Commit = $CommittedSha } {
      param($Task, $Receipt, $Commit)
      Save-WinGetPublicationStateAtomically -Task $Task -Receipt $Receipt -VerifiedLiveHeadSha $Commit
    }
    $SupData.Contains('PendingPublicationPlans') | Should -BeFalse
    $SupData.Publications.Contains('old-prep-rec') | Should -BeFalse
    @($SupData.Publications.Values | Where-Object { $_.SnapshotId -eq 8L }).Count | Should -Be 1
  }

  It 'protects superseding UpdatedPullRequest outside cap-3 window, does not over-protect delivered empty-PendingFields Ice rows, blocks stale equality/auto-close on frozen owned PR, and supports empty ManifestPath on merged recovery' {
    $H = New-AuthorTokenHarness -Author 'spectopo'
    $H.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
    $Binding = Get-WinGetPublicationBinding -Publication $H.Publication
    $LiveHead = 'd' * 40

    # 1. P1 #1 + P2 #4: Pending InPlaceUpdate at SnapshotId=1 + superseding UpdatedPullRequest at SnapshotId=2
    #    + 4 newer settled receipts (SnapshotId=3..6) + delivered Ice row at SnapshotId=3 with empty PendingFields=@() & Values=@{}:
    #    SnapshotId=2 MUST stay retained (protected by supersession), while SnapshotId=3 MUST be pruned (outside cap 3 and delivered Ice row is settled)!
    $PruneData = [ordered]@{
      LastScannedSnapshotId = 6L
      PendingPublicationPlans = [ordered]@{
        'old-plan-s1' = [ordered]@{
          PlanKey = 'old-plan-s1'; SnapshotId = 1L; PackageIdentifier = 'Example.Package'; PackageVersion = '1.0'; SourceVersion = '1.0'
          TargetBinding = $Binding
          Actions = @([ordered]@{
              ActionIndex = 0; Kind = 'InPlaceUpdate'; Shape = 'Add'; TargetVersion = '1.0'; PullRequestNumber = 42
              Branch = 'example-1.5'; OriginalHeadSha = ('a' * 40); BaseSha = ('a' * 40)
              ExpectedTitle = 'New package: Example.Package version 1.0'; Deletions = @(); AdditionsBase64 = [ordered]@{ 'manifests/e/Example/Package/1.0/Example.Package.yaml' = 'dGVzdA==' }
              Status = 'Prepared'; Commit = $null; PlanHash = ('1' * 64); ContentHash = ('1' * 64)
            })
        }
      }
      PendingMetadata = @(
        [ordered]@{
          SnapshotId = 3L; PublicationSnapshotId = 3L; DeliveryStatus = 'Delivered'
          PendingFields = @(); Values = [ordered]@{}
          PublicationDelivery = [ordered]@{ 'winget-publication' = [ordered]@{ ReceiptSnapshotId = 3L } }
        }
      )
      Publications = [ordered]@{
        'rec-s2-super' = [ordered]@{
          SnapshotId = 2L; Mode = 'PullRequest'; BaseRef = 'master'; Status = 'UpdatedPullRequest'
          PackageIdentifier = 'Example.Package'; PackageVersion = '1.1'; SourceVersion = '1.1'
          PullRequestNumber = 42; Branch = 'example-1.5'; Commit = $LiveHead; PlanHash = ('2' * 64); ContentHash = ('2' * 64)
          Writer = $Binding.Writer; Destination = $Binding.Destination
        }
        'rec-s3-old' = [ordered]@{
          SnapshotId = 3L; Mode = 'PullRequest'; BaseRef = 'master'; Status = 'Submitted'
          PackageIdentifier = 'Example.Package'; PackageVersion = '1.2'; SourceVersion = '1.2'
          PullRequestNumber = 103; Branch = 'br-103'; Commit = ('3' * 40); PlanHash = ('3' * 64); ContentHash = ('3' * 64)
          Writer = $Binding.Writer; Destination = $Binding.Destination
        }
        'rec-s4' = [ordered]@{
          SnapshotId = 4L; Mode = 'PullRequest'; BaseRef = 'master'; Status = 'Submitted'
          PackageIdentifier = 'Example.Package'; PackageVersion = '1.3'; SourceVersion = '1.3'
          PullRequestNumber = 104; Branch = 'br-104'; Commit = ('4' * 40); PlanHash = ('4' * 64); ContentHash = ('4' * 64)
          Writer = $Binding.Writer; Destination = $Binding.Destination
        }
        'rec-s5' = [ordered]@{
          SnapshotId = 5L; Mode = 'PullRequest'; BaseRef = 'master'; Status = 'Submitted'
          PackageIdentifier = 'Example.Package'; PackageVersion = '1.4'; SourceVersion = '1.4'
          PullRequestNumber = 105; Branch = 'br-105'; Commit = ('5' * 40); PlanHash = ('5' * 64); ContentHash = ('5' * 64)
          Writer = $Binding.Writer; Destination = $Binding.Destination
        }
        'rec-s6' = [ordered]@{
          SnapshotId = 6L; Mode = 'PullRequest'; BaseRef = 'master'; Status = 'Submitted'
          PackageIdentifier = 'Example.Package'; PackageVersion = '1.5'; SourceVersion = '1.5'
          PullRequestNumber = 106; Branch = 'br-106'; Commit = ('6' * 40); PlanHash = ('6' * 64); ContentHash = ('6' * 64)
          Writer = $Binding.Writer; Destination = $Binding.Destination
        }
      }
    }
    $PruneOwner = [pscustomobject]@{ Name = 'Example.Package'; SnapshotId = 6L }
    $PruneRes = InModuleScope WinGet.Publication -Parameters @{ Data = $PruneData; Owner = $PruneOwner; Binding = $Binding; LiveHead = $LiveHead } {
      param($Data, $Owner, $Binding, $LiveHead)
      $null = Invoke-WinGetPublicationReceiptPruning -Data $Data -Owner $Owner -CurrentReceipt $Data['Publications']['rec-s6']
      $BKey = Get-WinGetPublicationCanonicalBindingKey -Binding $Binding
      $Found = Find-SupersededWinGetInPlaceReceipt -Data $Data -BindingKey $BKey -Identifier 'Example.Package' -PrNumber 42 -Branch 'example-1.5' -PlanSnapshotId 1L -LiveHeadSha $LiveHead
      return @{ HasS2 = $Data['Publications'].Contains('rec-s2-super'); HasS3 = $Data['Publications'].Contains('rec-s3-old'); FoundSnap = if ($Found) { [long]$Found['SnapshotId'] } else { 0L } }
    }
    $PruneRes.HasS2 | Should -BeTrue -Because 'superseding UpdatedPullRequest receipt for remaining pending InPlaceUpdate plan must be protected outside cap-3 window'
    $PruneRes.FoundSnap | Should -Be 2L
    $PruneRes.HasS3 | Should -BeFalse -Because 'delivered Ice row with empty PendingFields and Values must not protect SnapshotId=3 outside cap-3 window'

    # 2. P1 #2: Existing published package + frozen PR view at commit A (matching candidate) + writer branch at commit B + CompareBranchFiles fails:
    #    MUST NOT settle as ExistingPullRequest against stale commit A AND MUST NOT close PR #42!
    $StaleShaA = 'a' * 40
    $LiveShaB = 'b' * 40
    $HFrozen = New-AuthorTokenHarness -Author 'spectopo'
    $HFrozen.Repo.Pull.head.sha = $StaleShaA
    $HFrozen.Repo.Pull.title = 'New version: Example.Package version 2.0'
    $HFrozen.Repo.Pull.Files = @(@{ filename = 'manifests/e/Example/Package/2.0/Example.Package.yaml'; status = 'added' })
    $HFrozen.Publication.Config.ExistingPackage = @{ Action = 'UpdatePullRequest'; TrustedAuthors = @('spectopo'); SearchLimit = 30 }
    $HFrozen.Publication.Config['CloseOldPullRequests'] = $true
    $PubDocs10 = @{
      Version   = "PackageIdentifier: Example.Package`nPackageVersion: 1.0`nDefaultLocale: en-US`nManifestType: version`nManifestVersion: 1.12.0`n"
      Installer = "PackageIdentifier: Example.Package`nPackageVersion: 1.0`nInstallerType: nullsoft`nInstallers:`n- Architecture: x64`n  InstallerUrl: https://example.test/app-1.0.exe`n  InstallerSha256: " + ('A' * 64) + "`nManifestType: installer`nManifestVersion: 1.12.0`n"
      Locale    = @{ 'en-US' = "PackageIdentifier: Example.Package`nPackageVersion: 1.0`nPackageLocale: en-US`nPublisher: Example`nPackageName: Package`nLicense: MIT`nShortDescription: Example`nManifestType: defaultLocale`nManifestVersion: 1.12.0`n" }
    }
    $HFrozen.Publication.Reader | Add-Member ScriptMethod GetVersions { param($Id) @{ Status = 'Found'; Versions = @('1.0'); Provenance = @{ Revision = ('1' * 40) } } } -Force
    $HFrozen.Publication.Reader | Add-Member ScriptMethod ReadManifests { param($Id, $Ver, $Snap) @{ Status = 'Found'; Documents = $PubDocs10; Provenance = @{ Revision = ('1' * 40) } } }.GetNewClosure() -Force
    $HFrozen.Publication.Writer | Add-Member ScriptMethod GetHead { param($Ref) @{ Sha = $LiveShaB; TreeSha = ('3' * 40) } }.GetNewClosure() -Force
    $HFrozen.Publication.PullRequest | Add-Member ScriptMethod CompareBranchFiles { param($Base, $Owner, $Branch) throw 'Simulated compare transient failure' } -Force
    $Script:FrozenClosedPrs = [Collections.Generic.List[int]]::new()
    $HFrozen.Publication.PullRequest | Add-Member ScriptMethod ClosePullRequest { param($Num) $Script:FrozenClosedPrs.Add([int]$Num); @{ number = $Num; state = 'closed' } } -Force
    $HFrozen.Publication.PullRequest | Add-Member ScriptMethod ReadPullRequestManifests {
      param($Num, $PkgId, $Ver)
      @{
        Status     = 'Found'
        Documents  = @{ Version = "PackageIdentifier: Example.Package`nPackageVersion: '2.0'`n"; Installer = ''; Locale = @{} }
        Provenance = @{ Revision = $StaleShaA; HeadSha = $StaleShaA; HeadRepositoryId = 200; HeadRef = 'example-1.5'; BaseRepositoryId = 100; BaseRef = 'master'; BaseSha = ('a' * 40); ManifestPath = 'manifests' }
      }
    }.GetNewClosure() -Force
    $HFrozen.Task.CurrentState = [ordered]@{
      Version   = '2.0'
      Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/app-2.0.exe'; InstallerSha256 = ('C' * 64) })
    }
    $FrozenDry = Invoke-WinGetManifestPublication -Publication $HFrozen.Publication -Task $HFrozen.Task -SkipInstallerAnalysis -Dry
    $FrozenDry.Status | Should -BeExactly 'Planned' -Because 'diverged writer branch must prevent stale ExistingPullRequest equality settlement'
    $Script:FrozenClosedPrs.Count | Should -Be 0 -Because 'diverged writer branch must not mark frozen owned PR eligible for automatic closure'

    # 3. P1 #3: Advanced-head merged BranchAction recovery succeeds with empty ManifestPath = '' (root-level manifest repository)!
    $EmptyRootAdd = [ordered]@{ 'a/Argente/Utilities/3.1.1.8/Argente.Utilities.yaml' = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("PackageIdentifier: Argente.Utilities`n")) }
    $HEmpty = New-AuthorTokenHarness -Author 'spectopo'
    $HEmpty.Publication.Writer | Add-Member ScriptMethod GetIdentity { @{ Kind = 'GitHub'; RepositoryId = 200; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = '' } } -Force
    $HEmpty.Publication.PullRequest | Add-Member ScriptMethod GetIdentity { @{ Kind = 'GitHub'; RepositoryId = 100; Owner = 'upstream'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = '' } } -Force
    $HEmpty.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = '' } -Force
    $EmptyBinding = Get-WinGetPublicationBinding -Publication $HEmpty.Publication
    $MergedEmptyPr = [pscustomobject]@{
      number = 510766; html_url = 'https://github.com/microsoft/winget-pkgs/pull/510766'; state = 'closed'; merged = $true; merged_at = '2026-12-19T05:00:00Z'
      head = [pscustomobject]@{ ref = 'dumplings/empty-root'; sha = ('4' * 40); repo = [pscustomobject]@{ id = 200 } }
      base = [pscustomobject]@{ ref = 'master'; repo = [pscustomobject]@{ id = 100 } }
    }
    $HEmpty.Publication.Writer | Add-Member ScriptMethod GetPlanCommit { param($Ref, $Changes) throw 'Branch changed after fixup commit' } -Force
    $HEmpty.Publication.PullRequest | Add-Member ScriptMethod FindPullRequests { param($O, $B, $Base) @($MergedEmptyPr) }.GetNewClosure() -Force
    $HEmpty.Publication.PullRequest | Add-Member ScriptMethod GetHead { param($Ref) @{ Sha = ('a' * 40); TreeSha = ('b' * 40) } } -Force
    $HEmpty.Publication.PullRequest | Add-Member ScriptMethod ReadVersionFiles {
      param($Pkg, $Ver, $Rev)
      @(
        'a/Argente/Utilities/3.1.1.8/Argente.Utilities.yaml'
        'a/Argente/Utilities/3.1.1.8/Argente.Utilities.installer.yaml'
        'a/Argente/Utilities/3.1.1.8/Argente.Utilities.locale.en-US.yaml'
      )
    } -Force
    $Script:SavedData = [ordered]@{
      PendingPublicationPlans = [ordered]@{
        'empty-root-plan' = [ordered]@{
          PlanKey = 'empty-root-plan'; SnapshotId = 2; ReferenceIdentifier = 'Argente.Utilities'; PackageIdentifier = 'Argente.Utilities'
          PackageVersion = '3.1.1.8'; SourceVersion = '3.1.1.8'; TargetBinding = $EmptyBinding
          Actions = @([ordered]@{
              ActionIndex = 0; Kind = 'BranchAction'; Shape = 'Add'; TargetVersion = '3.1.1.8'; RemoveVersion = ''
              Branch = 'dumplings/empty-root'; BaseSha = ('f' * 40); Message = 'New version: Argente.Utilities version 3.1.1.8'
              AdditionsBase64 = $EmptyRootAdd; Deletions = @(); ContentHash = ('1' * 64); PlanHash = ('5' * 64)
              Status = 'AwaitingPullRequest'; Commit = ('8' * 40)
            })
        }
      }
    }
    Mock -ModuleName WinGet.Publication Get-DumplingsTaskData { $Script:SavedData }
    Mock -ModuleName WinGet.Publication Save-DumplingsTaskData { }
    $HEmpty.Task | Add-Member NoteProperty Services @{ publish = @($HEmpty.Publication) } -Force
    $HEmpty.Task | Add-Member NoteProperty PublicationResults ([Collections.Generic.List[object]]::new()) -Force
    Resume-DumplingsTaskPublicationPlan -Context $HEmpty.Task
    $Script:SavedData.Contains('PendingPublicationPlans') | Should -BeFalse
    $HEmpty.Task.PublicationResults.Count | Should -Be 1
    $HEmpty.Task.PublicationResults[0].Status | Should -BeExactly 'AlreadyPublished'
    $HEmpty.Task.PublicationResults[0].Commit | Should -BeExactly ('4' * 40)

    # 4. R2 P1: Pending BranchAction resume fails closed when an owned open self PR view lags behind its live writer branch (cannot verify non-conflict)!
    $HResFrozen = New-AuthorTokenHarness -Author 'spectopo'
    $HResFrozen.Repo.Pull.head.sha = $StaleShaA
    $HResFrozen.Repo.Pull.Files = @(@{ filename = 'manifests/e/Example/Package/1.5/Example.Package.yaml'; status = 'added' })
    $HResFrozen.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
    $ResFrozenBinding = Get-WinGetPublicationBinding -Publication $HResFrozen.Publication
    $HResFrozen.Publication.Writer | Add-Member ScriptMethod GetHead { param($Ref) @{ Sha = $LiveShaB; TreeSha = ('3' * 40) } }.GetNewClosure() -Force
    $HResFrozen.Publication.Writer | Add-Member ScriptMethod GetPlanCommit { param($Ref, $Ch) throw 'not yet committed' } -Force
    $HResFrozen.Publication.PullRequest | Add-Member ScriptMethod FindPullRequests { param($O, $B, $Base) @() } -Force
    $Script:ResFrozenOpens = 0
    $HResFrozen.Publication.PullRequest | Add-Member ScriptMethod OpenPullRequest { param($Plan) $Script:ResFrozenOpens++; @{ number = 999; state = 'open'; merged = $false } } -Force
    $Script:SavedData = [ordered]@{
      PendingPublicationPlans = [ordered]@{
        'branch-frozen-self' = [ordered]@{
          PlanKey = 'branch-frozen-self'; SnapshotId = 3; ReferenceIdentifier = 'Example.Package'; PackageIdentifier = 'Example.Package'
          PackageVersion = '2.0'; SourceVersion = '2.0'; TargetBinding = $ResFrozenBinding
          Actions = @([ordered]@{
              ActionIndex = 0; Kind = 'BranchAction'; Shape = 'Add'; TargetVersion = '2.0'; RemoveVersion = ''
              Branch = 'dumplings/example-2.0'; BaseSha = ('f' * 40); Message = 'New version: Example.Package version 2.0'
              AdditionsBase64 = [ordered]@{ 'manifests/e/Example/Package/2.0/Example.Package.yaml' = 'dGVzdA==' }
              Deletions = @(); ContentHash = ('1' * 64); PlanHash = ('2' * 64); Status = 'Prepared'; Commit = $null
            })
        }
      }
    }
    $Script:ResFrozenLogs = [Collections.Generic.List[string]]::new()
    Mock -ModuleName WinGet.Publication Get-DumplingsTaskData { $Script:SavedData }
    Mock -ModuleName WinGet.Publication Save-DumplingsTaskData { }
    Mock -ModuleName WinGet.Publication New-DumplingsTaskLogger {
      param($Context)
      $ListRef = $Script:ResFrozenLogs
      return { param($Msg, $Level) $ListRef.Add([string]$Msg) }.GetNewClosure()
    }
    $HResFrozen.Task | Add-Member NoteProperty Services @{ publish = @($HResFrozen.Publication) } -Force
    $HResFrozen.Task | Add-Member NoteProperty PublicationResults ([Collections.Generic.List[object]]::new()) -Force
    Resume-DumplingsTaskPublicationPlan -Context $HResFrozen.Task
    $Script:ResFrozenOpens | Should -Be 0 -Because 'pending BranchAction recovery must not open a PR when an owned self PR view lags behind its live writer branch'
    $Script:SavedData.PendingPublicationPlans.Contains('branch-frozen-self') | Should -BeTrue
    ($Script:ResFrozenLogs -join "`n") | Should -Match 'lags behind live writer branch.*cannot verify conflicts'
  }

  It 'populates in-memory PullRequestTitle with live-title precedence across PR paths while stripping PullRequestTitle from persisted Data.yaml receipts' {
    $H = New-AuthorTokenHarness -Author 'spectopo'
    $H.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
    $Binding = Get-WinGetPublicationBinding -Publication $H.Publication

    # 1. Complete-WinGetPublicationPullRequest: GitHub title wins over requested title; blank GitHub title falls back to requested title.
    $OpenGhTitle = [pscustomobject]@{ number = 701; html_url = 'https://github.com/upstream/winget-pkgs/pull/701'; title = 'New version: Example.App version 2.0.0 (live)'; state = 'open'; merged = $false }
    $OpenBlankTitle = [pscustomobject]@{ number = 702; html_url = 'https://github.com/upstream/winget-pkgs/pull/702'; title = '   '; state = 'open'; merged = $false }
    $Script:OpenResp = $OpenGhTitle
    $H.Publication.PullRequest | Add-Member ScriptMethod OpenPullRequest { param($Plan) $Script:OpenResp } -Force
    $BaseRec1 = [ordered]@{
      TargetId = 'winget-publication'; Mode = 'PullRequest'; BaseRef = 'master'; SnapshotId = 1L
      PackageIdentifier = 'Example.App'; PackageVersion = '2.0.0'; SourceVersion = '2.0.0'
      Branch = 'br-2.0.0'; Commit = ('a' * 40); ContentHash = ('1' * 64); PlanHash = ('2' * 64)
      Writer = $Binding.Writer; Destination = $Binding.Destination; Status = 'AwaitingPullRequest'
    }
    $Sub1 = InModuleScope WinGet.Publication -Parameters @{ Pub = $H.Publication; Rec = (Copy-Object $BaseRec1) } {
      param($Pub, $Rec)
      Complete-WinGetPublicationPullRequest -Publication $Pub -Receipt $Rec -Title 'Requested Title' -Body 'Body'
    }
    $Sub1.Status | Should -BeExactly 'Submitted'
    $Sub1.PullRequestTitle | Should -BeExactly 'New version: Example.App version 2.0.0 (live)'

    $Script:OpenResp = $OpenBlankTitle
    $Sub2 = InModuleScope WinGet.Publication -Parameters @{ Pub = $H.Publication; Rec = (Copy-Object $BaseRec1) } {
      param($Pub, $Rec)
      Complete-WinGetPublicationPullRequest -Publication $Pub -Receipt $Rec -Title 'New version: Example.App version 2.0.0' -Body 'Body'
    }
    $Sub2.Status | Should -BeExactly 'Submitted'
    $Sub2.PullRequestTitle | Should -BeExactly 'New version: Example.App version 2.0.0'

    # 2. Persistence exclusion: both settled and unfinished receipts strip PullRequestTitle in Data.yaml while preserving it in memory!
    $PersistData = [ordered]@{}
    $SettledInMem = Copy-Object $Sub1
    $UnfinishedInMem = Copy-Object $BaseRec1
    $UnfinishedInMem['SnapshotId'] = 2L
    $UnfinishedInMem['PullRequestTitle'] = 'Transient Unfinished Title'
    InModuleScope WinGet.Publication -Parameters @{ Data = $PersistData; Settled = $SettledInMem; Unfinished = $UnfinishedInMem } {
      param($Data, $Settled, $Unfinished)
      Set-WinGetPublicationReceiptInData -Data $Data -Receipt $Settled
      Set-WinGetPublicationReceiptInData -Data $Data -Receipt $Unfinished
    }
    $SettledInMem.PullRequestTitle | Should -BeExactly 'New version: Example.App version 2.0.0 (live)'
    $UnfinishedInMem.PullRequestTitle | Should -BeExactly 'Transient Unfinished Title'
    $PersistData['Publications'].Count | Should -Be 2
    foreach ($SavedRec in @($PersistData['Publications'].Values)) {
      $SavedRec.Contains('PullRequestTitle') | Should -BeFalse -Because 'PullRequestTitle must never be persisted into Data.yaml'
    }

    # 3. In-place verification: verified live prefixed title wins over legacy unprefixed expected title!
    $LivePrefixedPr = New-AuthorTokenPullRequest -Author 'spectopo' -Title 'New package: Example.Package version 2.0' -Version '2.0' -Number 42 -HeadSha ('c' * 40)
    $HInPlace = New-AuthorTokenHarness -Author 'spectopo'
    $HInPlace.Publication.Writer | Add-Member ScriptMethod GetHead { param($Ref) @{ Sha = ('c' * 40); TreeSha = ('3' * 40) } } -Force
    $HInPlace.Publication.PullRequest | Add-Member ScriptMethod GetPullRequest { param($Num) $LivePrefixedPr }.GetNewClosure() -Force
    $LiveVer = InModuleScope WinGet.Publication -Parameters @{ Pub = $HInPlace.Publication; Pull = $LivePrefixedPr } {
      param($Pub, $Pull)
      Assert-WinGetInPlacePostUpdateLiveHead `
        -Publication $Pub -UpdatedPull $Pull -PrNumber 42 `
        -ExpectedHeadSha ('c' * 40) -ExpectedBranch 'example-1.5' `
        -ExpectedHeadRepoId 200 -ExpectedBaseRepoId 100 -ExpectedBaseRef 'master' `
        -ExpectedTitle 'Example.Package version 2.0' -Identifier 'Example.Package' -Version '2.0'
    }
    $LiveVer.LiveTitle | Should -BeExactly 'New package: Example.Package version 2.0'

    # 4. ExistingPullRequest without usable title omits PullRequestTitle!
    $HEqNoTitle = New-AuthorTokenHarness -Author 'spectopo'
    $HEqNoTitle.Repo.Pull.head.sha = ('5' * 40)
    $HEqNoTitle.Repo.Pull.title = '   '
    $HEqNoTitle.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
    $HEqNoTitle.Publication.Config.PendingPackage = @{ Enabled = $true; Action = 'NewPullRequest'; TrustedAuthors = @('spectopo'); SearchLimit = 30 }
    $HEqNoTitle.Publication.Writer | Add-Member ScriptMethod GetHead { param($Ref) @{ Sha = ('5' * 40); TreeSha = ('3' * 40) } } -Force
    $HEqNoTitle.Task.CurrentState = [ordered]@{
      Version   = '1.5'
      Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/app-1.5.exe'; InstallerSha256 = ('B' * 64) })
    }
    $NoTitleDocs = @{
      Version   = "PackageIdentifier: Example.Package`nPackageVersion: 1.5`nDefaultLocale: en-US`nManifestType: version`nManifestVersion: 1.12.0`n"
      Installer = "PackageIdentifier: Example.Package`nPackageVersion: 1.5`nInstallerType: nullsoft`nInstallers:`n- Architecture: x64`n  InstallerUrl: https://example.test/app-1.5.exe`n  InstallerSha256: " + ('B' * 64) + "`nManifestType: installer`nManifestVersion: 1.12.0`n"
      Locale    = @{ 'en-US' = "PackageIdentifier: Example.Package`nPackageVersion: 1.5`nPackageLocale: en-US`nPublisher: Example`nPackageName: Package`nLicense: MIT`nShortDescription: Example`nManifestType: defaultLocale`nManifestVersion: 1.12.0`n" }
    }
    $Script:NoTitleRef = [pscustomobject]@{
      SourceKind = 'WriterBranch'; PackageVersion = '1.5'; PullRequest = $HEqNoTitle.Repo.Pull
      HeadSha = ('5' * 40); BaseCommitSha = ('2' * 40); RemovedPaths = [string[]]@()
      Content = @{ Version = "PackageIdentifier: Example.Package`nPackageVersion: '2.0'`n"; Installer = ''; Locale = @{} }
      Manifest = (ConvertFrom-WinGetManifestYaml -Content $NoTitleDocs)
    }
    Mock Find-WinGetPublicationReference -ModuleName WinGet.Publication { $Script:NoTitleRef }
    $EqNoTitleRes = Invoke-WinGetManifestPublication -Publication $HEqNoTitle.Publication -Task $HEqNoTitle.Task -SkipInstallerAnalysis
    $EqNoTitleRes.Status | Should -BeExactly 'ExistingPullRequest'
    $EqNoTitleRes.Contains('PullRequestTitle') | Should -BeFalse

    # 5. Resumed merged BranchAction carries merged PR live title on AlreadyPublished receipt and strips it from Data.yaml!
    $HMerged = New-AuthorTokenHarness -Author 'spectopo'
    $HMerged.Publication | Add-Member NoteProperty Descriptor @{ Kind = 'GitHub'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } -Force
    $MergedBinding = Get-WinGetPublicationBinding -Publication $HMerged.Publication
    $MergedPrWithTitle = [pscustomobject]@{
      number = 510900; html_url = 'https://github.com/microsoft/winget-pkgs/pull/510900'
      title = 'New version: Argente.Utilities version 3.1.1.8 (merged title)'; state = 'closed'; merged = $true; merged_at = '2026-12-19T06:00:00Z'
      head = [pscustomobject]@{ ref = 'dumplings/merged-title'; sha = ('4' * 40); repo = [pscustomobject]@{ id = 200 } }
      base = [pscustomobject]@{ ref = 'master'; repo = [pscustomobject]@{ id = 100 } }
    }
    $HMerged.Publication.Writer | Add-Member ScriptMethod GetPlanCommit { param($Ref, $Ch) throw 'branch advanced' } -Force
    $HMerged.Publication.PullRequest | Add-Member ScriptMethod FindPullRequests { param($O, $B, $Base) @($MergedPrWithTitle) }.GetNewClosure() -Force
    $HMerged.Publication.PullRequest | Add-Member ScriptMethod GetHead { param($Ref) @{ Sha = ('a' * 40); TreeSha = ('b' * 40) } } -Force
    $HMerged.Publication.PullRequest | Add-Member ScriptMethod ReadVersionFiles {
      param($Pkg, $Ver, $Rev)
      @(
        'manifests/a/Argente/Utilities/3.1.1.8/Argente.Utilities.yaml'
        'manifests/a/Argente/Utilities/3.1.1.8/Argente.Utilities.installer.yaml'
        'manifests/a/Argente/Utilities/3.1.1.8/Argente.Utilities.locale.en-US.yaml'
      )
    } -Force
    $Script:SavedData = [ordered]@{
      PendingPublicationPlans = [ordered]@{
        'merged-title-plan' = [ordered]@{
          PlanKey = 'merged-title-plan'; SnapshotId = 2; ReferenceIdentifier = 'Argente.Utilities'; PackageIdentifier = 'Argente.Utilities'
          PackageVersion = '3.1.1.8'; SourceVersion = '3.1.1.8'; TargetBinding = $MergedBinding
          Actions = @([ordered]@{
              ActionIndex = 0; Kind = 'BranchAction'; Shape = 'Add'; TargetVersion = '3.1.1.8'; RemoveVersion = ''
              Branch = 'dumplings/merged-title'; BaseSha = ('f' * 40); Message = 'Old Planned Message'
              AdditionsBase64 = [ordered]@{ 'manifests/a/Argente/Utilities/3.1.1.8/Argente.Utilities.yaml' = 'dGVzdA==' }
              Deletions = @(); ContentHash = ('1' * 64); PlanHash = ('5' * 64); Status = 'AwaitingPullRequest'; Commit = ('8' * 40)
            })
        }
      }
    }
    Mock -ModuleName WinGet.Publication Get-DumplingsTaskData { $Script:SavedData }
    Mock -ModuleName WinGet.Publication Save-DumplingsTaskData { }
    $HMerged.Task | Add-Member NoteProperty Services @{ publish = @($HMerged.Publication) } -Force
    $HMerged.Task | Add-Member NoteProperty PublicationResults ([Collections.Generic.List[object]]::new()) -Force
    Resume-DumplingsTaskPublicationPlan -Context $HMerged.Task
    $HMerged.Task.PublicationResults.Count | Should -Be 1
    $HMerged.Task.PublicationResults[0].Status | Should -BeExactly 'AlreadyPublished'
    $HMerged.Task.PublicationResults[0].PullRequestTitle | Should -BeExactly 'New version: Argente.Utilities version 3.1.1.8 (merged title)'
    foreach ($SavedRec in @($Script:SavedData['Publications'].Values)) {
      $SavedRec.Contains('PullRequestTitle') | Should -BeFalse
    }
  }
}
