# SPDX-License-Identifier: Apache-2.0

. (Join-Path $PSScriptRoot '..\Support\TestBootstrap.ps1')

Describe 'New-WinGetGitHubPullRequest' -Tag Unit {
  BeforeAll {
    . (Join-Path $PSScriptRoot '..\Support\TestBootstrap.ps1')
    Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\Network.GitHub\Network.GitHub.psm1') -Force -ErrorAction Stop
    Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\WinGet.Repository\Libraries\WinGet\WinGetGitHubRepo.psm1') -Force -ErrorAction Stop
  }

  BeforeEach {
    $Script:Plan = @{
      RepoOwner       = 'upstream'
      RepoName        = 'packages'
      Head            = 'writer:updates/new'
      Base            = 'stable/main'
      Title           = 'Update package'
      Body            = 'Automated update'
      ExpectedHeadSha = 'a' * 40
    }
    $Script:PR = [pscustomobject]@{
      number   = 42
      html_url = 'https://github.com/upstream/packages/pull/42'
      state    = 'open'
      merged   = $false
      head     = [pscustomobject]@{ ref = 'updates/new'; sha = $Script:Plan.ExpectedHeadSha; repo = [pscustomobject]@{ full_name = 'writer/packages' } }
      base     = [pscustomobject]@{ ref = 'stable/main'; repo = [pscustomobject]@{ full_name = 'upstream/packages' } }
      user     = [pscustomobject]@{ login = 'automation' }
    }
    $Script:ListCalls = 0
    Mock Invoke-GitHubApi -ModuleName WinGetGitHubRepo { throw "Unexpected GitHub request: $Method $Uri" }
    Mock Invoke-GitHubApi -ModuleName WinGetGitHubRepo { $Script:ListCalls += 1 } -ParameterFilter {
      $Uri.AbsolutePath -ceq '/repos/upstream/packages/pulls' -and
      $Uri.Query -ceq '?state=all&head=writer%3Aupdates%2Fnew&base=stable%2Fmain'
    }
    Mock Invoke-GitHubApi -ModuleName WinGetGitHubRepo { $Script:PR } -ParameterFilter {
      $Uri.AbsolutePath -ceq '/repos/upstream/packages/pulls/42'
    }
    Mock Start-Sleep -ModuleName WinGetGitHubRepo {}
  }

  It 'preflights the exact fork and base, accepts a new PR, and keeps the configured POST retry value' {
    Mock Invoke-GitHubApi -ModuleName WinGetGitHubRepo {
      if ($Script:ListCalls -ne 1) { throw 'Expected the lookup to run before POST' }
      $Script:PR
    } -ParameterFilter { $Method -eq 'Post' }

    InModuleScope WinGetGitHubRepo -Parameters @{ Arguments = $Script:Plan } {
      $SavedDefaults = $PSDefaultParameterValues
      try {
        $PSDefaultParameterValues = @{ 'Invoke-GitHubApi:MaximumRetryCount' = 4 }
        (New-WinGetGitHubPullRequest @Arguments).number | Should -Be 42
      } finally {
        $PSDefaultParameterValues = $SavedDefaults
      }
    }
    Should -Invoke Invoke-GitHubApi -ModuleName WinGetGitHubRepo -Exactly -Times 1 -ParameterFilter {
      $Method -eq 'Post' -and $MaximumRetryCount -eq 4 -and $Body.head -ceq 'writer:updates/new'
    }
    Should -Invoke Invoke-GitHubApi -ModuleName WinGetGitHubRepo -Exactly -Times 1 -ParameterFilter { $Uri.Query }
    Should -Invoke Invoke-GitHubApi -ModuleName WinGetGitHubRepo -Exactly -Times 0 -ParameterFilter { $Uri.AbsolutePath -eq '/user' }
  }

  It 'uses the explicitly bound token without disposing the borrowed credential' {
    $Token = ConvertTo-SecureString 'offline-token' -AsPlainText -Force
    try {
      Mock Invoke-GitHubApi -ModuleName WinGetGitHubRepo { $Script:PR } -ParameterFilter { $Method -eq 'Post' }
      (New-WinGetGitHubPullRequest @Script:Plan -Token $Token).number | Should -Be 42
      Should -Invoke Invoke-GitHubApi -ModuleName WinGetGitHubRepo -Exactly -Times 2 -ParameterFilter { $null -ne $Token -and $Token.Length -eq 13 }
      $Token.Length | Should -Be 13
    } finally { $Token.Dispose() }
  }

  It 'rejects an explicitly empty token before any API call' {
    { New-WinGetGitHubPullRequest @Script:Plan -Token $null } | Should -Throw '*must not be empty*'
    Should -Invoke Invoke-GitHubApi -ModuleName WinGetGitHubRepo -Exactly -Times 0
  }

  It 'pins the fork branch for existing callers that do not pass a SHA' {
    $Script:Plan.Remove('ExpectedHeadSha')
    Mock Invoke-GitHubApi -ModuleName WinGetGitHubRepo {
      [pscustomobject]@{ object = [pscustomobject]@{ sha = 'a' * 40 } }
    } -ParameterFilter { $Uri.AbsolutePath -ceq '/repos/writer/packages/git/ref/heads/updates/new' }
    Mock Invoke-GitHubApi -ModuleName WinGetGitHubRepo { $Script:PR } -ParameterFilter { $Method -eq 'Post' }

    (New-WinGetGitHubPullRequest @Script:Plan).number | Should -Be 42
    Should -Invoke Invoke-GitHubApi -ModuleName WinGetGitHubRepo -Exactly -Times 1 -ParameterFilter {
      $Uri.AbsolutePath -ceq '/repos/writer/packages/git/ref/heads/updates/new'
    }
  }

  It 'reuses an open PR without POST when its head matches' {
    Mock Invoke-GitHubApi -ModuleName WinGetGitHubRepo { , @([pscustomobject]@{ number = 42 }) } -ParameterFilter { $Uri.Query }

    (New-WinGetGitHubPullRequest @Script:Plan).number | Should -Be 42
    Should -Invoke Invoke-GitHubApi -ModuleName WinGetGitHubRepo -Exactly -Times 0 -ParameterFilter { $Method -eq 'Post' }
  }

  It 'requests an unqualified head for a same-repository PR' {
    $Script:Plan.Head = 'updates/new'
    $Script:PR.head.repo.full_name = 'upstream/packages'
    Mock Invoke-GitHubApi -ModuleName WinGetGitHubRepo {} -ParameterFilter { $Uri.Query -ceq '?state=all&head=upstream%3Aupdates%2Fnew&base=stable%2Fmain' }
    Mock Invoke-GitHubApi -ModuleName WinGetGitHubRepo { $Script:PR } -ParameterFilter {
      $Method -eq 'Post' -and $Body.head -ceq 'updates/new' -and -not $Body.ContainsKey('head_repo')
    }

    (New-WinGetGitHubPullRequest @Script:Plan).number | Should -Be 42
  }

  It 'identifies a different head repo under the same owner' {
    $Script:Plan.Head = 'upstream:updates/new'
    $Script:Plan.HeadRepoName = 'fork'
    $Script:PR.head.repo.full_name = 'upstream/fork'
    Mock Invoke-GitHubApi -ModuleName WinGetGitHubRepo {} -ParameterFilter { $Uri.Query -ceq '?state=all&head=upstream%3Aupdates%2Fnew&base=stable%2Fmain' }
    Mock Invoke-GitHubApi -ModuleName WinGetGitHubRepo { $Script:PR } -ParameterFilter {
      $Method -eq 'Post' -and $Body.head -ceq 'upstream:updates/new' -and $Body.head_repo -ceq 'fork'
    }

    (New-WinGetGitHubPullRequest @Script:Plan).number | Should -Be 42
  }

  It 'recovers a final <Kind> failure when the PR becomes visible' -ForEach @(
    @{ Kind = 'duplicate 422'; Status = 422; Message = 'Validation Failed | errors: resource=PullRequest, code=custom, message=A pull request already exists for writer:updates/new.' }
    @{ Kind = '502'; Status = 502; Message = 'Bad Gateway' }
    @{ Kind = 'timeout'; Status = 0; Message = 'The operation timed out' }
  ) {
    $Script:PostFailure = if ($Status) {
      $Response = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]$Status)
      [System.InvalidOperationException]::new($Message, [Microsoft.PowerShell.Commands.HttpResponseException]::new('HTTP request failed', $Response))
    } else {
      [System.InvalidOperationException]::new($Message, [TimeoutException]::new($Message))
    }
    Mock Invoke-GitHubApi -ModuleName WinGetGitHubRepo { throw $Script:PostFailure } -ParameterFilter { $Method -eq 'Post' }
    Mock Invoke-GitHubApi -ModuleName WinGetGitHubRepo {
      $Script:ListCalls += 1
      if ($Script:ListCalls -eq 3) { [pscustomobject]@{ number = 42 } }
    } -ParameterFilter { $Uri.Query -ceq '?state=all&head=writer%3Aupdates%2Fnew&base=stable%2Fmain' }

    (New-WinGetGitHubPullRequest @Script:Plan).html_url | Should -Be $Script:PR.html_url
    Should -Invoke Invoke-GitHubApi -ModuleName WinGetGitHubRepo -Exactly -Times 1 -ParameterFilter { $Method -eq 'Post' }
    Should -Invoke Invoke-GitHubApi -ModuleName WinGetGitHubRepo -Exactly -Times 3 -ParameterFilter { $Uri.Query -and $MaximumRetryCount -eq 0 }
  }

  It 'propagates an unrelated 422 even if the message contains a branch conflict' {
    Mock Invoke-GitHubApi -ModuleName WinGetGitHubRepo {
      $Response = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]422)
      throw [System.InvalidOperationException]::new('Validation Failed: head ref already exists', [Microsoft.PowerShell.Commands.HttpResponseException]::new('HTTP request failed', $Response))
    } -ParameterFilter { $Method -eq 'Post' }

    { New-WinGetGitHubPullRequest @Script:Plan } | Should -Throw '*Validation Failed: head ref already exists*'
    Should -Invoke Invoke-GitHubApi -ModuleName WinGetGitHubRepo -Exactly -Times 1 -ParameterFilter { $Uri.Query }
    Should -Invoke Invoke-GitHubApi -ModuleName WinGetGitHubRepo -Exactly -Times 1 -ParameterFilter { $Method -eq 'Post' }
  }

  It 'retries a transient reconciliation GET failure within the lookup budget' {
    Mock Invoke-GitHubApi -ModuleName WinGetGitHubRepo { throw [TimeoutException]::new('POST timed out') } -ParameterFilter { $Method -eq 'Post' }
    Mock Invoke-GitHubApi -ModuleName WinGetGitHubRepo {
      $Script:ListCalls += 1
      if ($Script:ListCalls -eq 2) { throw [TimeoutException]::new('GET timed out') }
      if ($Script:ListCalls -eq 3) { [pscustomobject]@{ number = 42 } }
    } -ParameterFilter { $Uri.Query }

    (New-WinGetGitHubPullRequest @Script:Plan).number | Should -Be 42
    Should -Invoke Invoke-GitHubApi -ModuleName WinGetGitHubRepo -Exactly -Times 3 -ParameterFilter { $Uri.Query }
  }

  It 'does not attempt a POST after an authorization failure during preflight' {
    Mock Invoke-GitHubApi -ModuleName WinGetGitHubRepo {
      $Response = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]403)
      throw [Microsoft.PowerShell.Commands.HttpResponseException]::new('Forbidden', $Response)
    } -ParameterFilter { $Uri.Query }

    { New-WinGetGitHubPullRequest @Script:Plan } | Should -Throw '*Forbidden*'
    Should -Invoke Invoke-GitHubApi -ModuleName WinGetGitHubRepo -Exactly -Times 1 -ParameterFilter { $Uri.Query }
    Should -Invoke Invoke-GitHubApi -ModuleName WinGetGitHubRepo -Exactly -Times 0 -ParameterFilter { $Method -eq 'Post' }
  }

  It 'preserves the branch and fails when no candidate appears within the bounded GET attempts' {
    Mock Invoke-GitHubApi -ModuleName WinGetGitHubRepo { throw [TimeoutException]::new('POST timed out') } -ParameterFilter { $Method -eq 'Post' }

    { New-WinGetGitHubPullRequest @Script:Plan } | Should -Throw '*Retain the branch for reconciliation*POST timed out*'
    Should -Invoke Invoke-GitHubApi -ModuleName WinGetGitHubRepo -Exactly -Times 4 -ParameterFilter { $Uri.Query }
    Should -Invoke Invoke-GitHubApi -ModuleName WinGetGitHubRepo -Exactly -Times 1 -ParameterFilter { $Method -eq 'Post' }
    Should -Invoke Invoke-GitHubApi -ModuleName WinGetGitHubRepo -Exactly -Times 0 -ParameterFilter { $Method -in 'Patch', 'Delete' }
  }

  It 'reconciles a provably merged PR from its detail response' {
    $Script:PR.state = 'closed'
    $Script:PR.merged = $true
    Mock Invoke-GitHubApi -ModuleName WinGetGitHubRepo { [pscustomobject]@{ number = 42 } } -ParameterFilter { $Uri.Query }

    (New-WinGetGitHubPullRequest @Script:Plan -TestChanges { param($PullRequest) $PullRequest.number -eq 42 }).merged | Should -BeTrue
    Should -Invoke Invoke-GitHubApi -ModuleName WinGetGitHubRepo -Exactly -Times 0 -ParameterFilter { $Method -eq 'Post' }
  }

  It 'fails on a closed unmerged PR instead of replacing it' {
    $Script:PR.state = 'closed'
    Mock Invoke-GitHubApi -ModuleName WinGetGitHubRepo { [pscustomobject]@{ number = 42 } } -ParameterFilter { $Uri.Query }

    { New-WinGetGitHubPullRequest @Script:Plan } | Should -Throw '*closed without merging*'
    Should -Invoke Invoke-GitHubApi -ModuleName WinGetGitHubRepo -Exactly -Times 0 -ParameterFilter { $Method -eq 'Post' }
  }

  It 'rejects a candidate with a different <Field>' -ForEach @(
    @{ Field = 'head SHA'; Side = 'head'; Property = 'sha'; Value = ('b' * 40) }
    @{ Field = 'head ref'; Side = 'head'; Property = 'ref'; Value = 'Updates/new' }
    @{ Field = 'head repo'; Side = 'head'; Property = 'repo'; Value = [pscustomobject]@{ full_name = 'unrelated/packages' } }
    @{ Field = 'base ref'; Side = 'base'; Property = 'ref'; Value = 'main' }
    @{ Field = 'base repo'; Side = 'base'; Property = 'repo'; Value = [pscustomobject]@{ full_name = 'elsewhere/packages' } }
  ) {
    $Script:PR.$Side.$Property = $Value
    Mock Invoke-GitHubApi -ModuleName WinGetGitHubRepo { [pscustomobject]@{ number = 42 } } -ParameterFilter { $Uri.Query }

    { New-WinGetGitHubPullRequest @Script:Plan } | Should -Throw '*does not match the planned repositories, refs and head commit*'
    Should -Invoke Invoke-GitHubApi -ModuleName WinGetGitHubRepo -Exactly -Times 0 -ParameterFilter { $Method -eq 'Post' }
  }

  It 'does not report successful recovery when the planned file changes differ' {
    Mock Invoke-GitHubApi -ModuleName WinGetGitHubRepo { throw [TimeoutException]::new('POST timed out') } -ParameterFilter { $Method -eq 'Post' }
    Mock Invoke-GitHubApi -ModuleName WinGetGitHubRepo {
      $Script:ListCalls += 1
      if ($Script:ListCalls -gt 1) { [pscustomobject]@{ number = 42 } }
    } -ParameterFilter { $Uri.Query }

    { New-WinGetGitHubPullRequest @Script:Plan -TestChanges { $false } } | Should -Throw '*does not match the planned file changes*'
    Should -Invoke Invoke-GitHubApi -ModuleName WinGetGitHubRepo -Exactly -Times 1 -ParameterFilter { $Method -eq 'Post' }
  }
}
