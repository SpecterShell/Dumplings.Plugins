#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

BeforeAll {
  Import-Module (Join-Path $PSScriptRoot '../Libraries/WinGet.GitHubBranchTransport.psm1') -Force
}

Describe 'GitHub branch transport command plan' -Tag Unit {
  BeforeEach {
    $Commit = 'a' * 40
    $WriterUrl = 'https://github.com/fork/catalog.git'
    $TargetUrl = 'https://github.com/upstream/catalog.git'
    $Credential = [pscustomobject]@{ Calls = 0; Disposed = $false; Token = 'fake_git_transport_token' }
    $Credential | Add-Member ScriptMethod GetToken {
      $this.Calls++
      ConvertTo-SecureString $this.Token -AsPlainText -Force
    }
    $Credential | Add-Member ScriptMethod Dispose { $this.Disposed = $true }
    $Parameters = @{
      WriterIdentity = @{ Owner = 'fork'; Repository = 'catalog'; RepositoryId = 100 }
      TargetIdentity = @{ Owner = 'upstream'; Repository = 'catalog'; RepositoryId = 200 }
      BaseRef = 'main'; BaseCommit = $Commit; Branch = 'updates/widget-2'; Credential = $Credential
    }
    $Plan = [Collections.Generic.List[object]]::new()
    Mock Invoke-WinGetGitHubGitProcess -ModuleName WinGet.GitHubBranchTransport {
      $Copy = @{}
      foreach ($Entry in $StartInfo.Environment.GetEnumerator()) { $Copy[$Entry.Key] = $Entry.Value }
      $Plan.Add(@{ Stage = $Stage; Args = @($StartInfo.ArgumentList); Environment = $Copy; Workspace = $StartInfo.WorkingDirectory })
      switch ($Stage) {
        'writer ref discovery' { "ref: refs/heads/master`tHEAD`n$('b' * 40)`tHEAD" }
        'commit verification' { $Commit }
        'topic branch creation' { "*`t${Commit}:refs/heads/updates/widget-2`t[new branch]" }
      }
    }
  }

  It 'pins the fetch, scopes auth per operation and creates only the expected branch' {
    $Prior = $env:GIT_TRACE_CURL
    $PriorGitDir = $env:GIT_DIR
    $PriorConfig = $env:GIT_CONFIG_PARAMETERS
    try {
      $env:GIT_TRACE_CURL = '1'
      $env:GIT_DIR = 'unexpected-parent-repo'
      $env:GIT_CONFIG_PARAMETERS = 'unexpected-parent-config'
      Invoke-WinGetGitHubBranchTransport @Parameters | Should -BeExactly $Commit
    } finally {
      $env:GIT_TRACE_CURL = $Prior
      $env:GIT_DIR = $PriorGitDir
      $env:GIT_CONFIG_PARAMETERS = $PriorConfig
    }
    $Credential.Calls | Should -Be 1
    $Credential.Disposed | Should -BeFalse
    $Plan.Count | Should -Be 8
    $Plan[2].Args | Should -Contain '--template='
    $Plan[4].Args | Should -Contain $WriterUrl
    $Plan[5].Args | Should -Contain $Commit
    $Plan[5].Args | Should -Contain '--depth=64'
    $Plan[5].Args | Should -Contain '--filter=blob:none'
    $Plan[5].Args | Should -Not -Contain 'main'
    $ExpectedRef = 'refs/heads/updates/widget-2'
    ($Plan[-1].Args -join ' ') | Should -BeExactly "push --porcelain --no-verify --no-follow-tags --recurse-submodules=no --force-with-lease=${ExpectedRef}: $WriterUrl ${Commit}:${ExpectedRef}"
    $Header = 'Authorization: Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('x-access-token:' + $Credential.Token))
    foreach ($Step in $Plan) {
      $Step.Environment['GIT_TRACE_CURL'] | Should -BeNullOrEmpty
      $Step.Environment['GIT_DIR'] | Should -BeNullOrEmpty
      $Step.Environment['GIT_CONFIG_PARAMETERS'] | Should -BeNullOrEmpty
      $Step.Environment['GIT_TERMINAL_PROMPT'] | Should -BeExactly '0'
      $Step.Environment['GIT_ALLOW_PROTOCOL'] | Should -BeExactly 'https'
      $Step.Environment['GIT_CONFIG_NOSYSTEM'] | Should -BeExactly '1'
      $Step.Environment['GIT_CONFIG_KEY_1'] | Should -BeExactly 'credential.helper'
      $Step.Environment['GIT_CONFIG_VALUE_1'] | Should -BeExactly ''
      $Step.Environment['GIT_CONFIG_KEY_2'] | Should -BeExactly 'http.followRedirects'
      $Step.Environment['GIT_CONFIG_VALUE_2'] | Should -BeExactly 'false'
      ($Step.Args -join ' ') | Should -Not -Match ([regex]::Escape($Header) + '|' + $Credential.Token)
    }
    $Plan[4].Environment['GIT_CONFIG_KEY_3'] | Should -BeExactly "http.$WriterUrl/.extraHeader"
    $Plan[5].Environment['GIT_CONFIG_KEY_3'] | Should -BeExactly "http.$TargetUrl/.extraHeader"
    $Plan[5].Environment['GIT_CONFIG_VALUE_3'] | Should -BeExactly $Header
    $Plan[6].Environment['GIT_CONFIG_COUNT'] | Should -BeExactly '3'
    $Plan[-1].Environment['GIT_CONFIG_KEY_4'] | Should -BeExactly "http.$TargetUrl/.extraHeader"
    Test-Path -LiteralPath $Plan[0].Workspace | Should -BeFalse
  }

  It 'does not start Git with a forged identity or the same repository ID' {
    $Parameters.WriterIdentity.Owner = 'evil.example/../fork'
    { Invoke-WinGetGitHubBranchTransport @Parameters } | Should -Throw '*resolved GitHub repository identity*'
    $Parameters.WriterIdentity.Owner = 'fork'
    $Parameters.WriterIdentity.RepositoryId = $Parameters.TargetIdentity.RepositoryId
    { Invoke-WinGetGitHubBranchTransport @Parameters } | Should -Throw '*distinct fork and upstream*'
    Should -Invoke Invoke-WinGetGitHubGitProcess -ModuleName WinGet.GitHubBranchTransport -Exactly 0
  }

  It 'rejects the upstream or writer default branch without fetching' {
    $Parameters.Branch = 'main'
    { Invoke-WinGetGitHubBranchTransport @Parameters } | Should -Throw '*distinct, unqualified*'
    $Parameters.Branch = 'master'
    { Invoke-WinGetGitHubBranchTransport @Parameters } | Should -Throw '*will not write the writer default branch*'
    Should -Invoke Invoke-WinGetGitHubGitProcess -ModuleName WinGet.GitHubBranchTransport -Exactly 0 -ParameterFilter { $Stage -in 'pinned fetch', 'topic branch creation' }
    Test-Path -LiteralPath $Plan[0].Workspace | Should -BeFalse
  }

  It 'never pushes a different commit, even when the fetch succeeded' {
    Mock Invoke-WinGetGitHubGitProcess -ModuleName WinGet.GitHubBranchTransport { '0' * 40 } -ParameterFilter { $Stage -eq 'commit verification' }
    { Invoke-WinGetGitHubBranchTransport @Parameters } | Should -Throw '*did not fetch the requested commit*'
    Should -Invoke Invoke-WinGetGitHubGitProcess -ModuleName WinGet.GitHubBranchTransport -Exactly 0 -ParameterFilter { $Stage -eq 'topic branch creation' }
    Test-Path -LiteralPath $Plan[0].Workspace | Should -BeFalse
  }

  It 'does not report an up-to-date result as a new branch' {
    Mock Invoke-WinGetGitHubGitProcess -ModuleName WinGet.GitHubBranchTransport {
      "=`t${Commit}:refs/heads/updates/widget-2`t[up to date]"
    } -ParameterFilter { $Stage -eq 'topic branch creation' }
    { Invoke-WinGetGitHubBranchTransport @Parameters } | Should -Throw '*did not confirm creation*'
    Test-Path -LiteralPath $Plan[0].Workspace | Should -BeFalse
  }

  It 'does not request a credential or run Git when already cancelled' {
    $Parameters.CancellationToken = [Threading.CancellationToken]::new($true)
    { Invoke-WinGetGitHubBranchTransport @Parameters } | Should -Throw '*canceled*'
    $Credential.Calls | Should -Be 0
    Should -Invoke Invoke-WinGetGitHubGitProcess -ModuleName WinGet.GitHubBranchTransport -Exactly 0
  }
}

Describe 'GitHub branch transport with disposable local Git repositories' -Tag Unit {
  BeforeAll {
    $Git = (Get-Command git -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    $StartInfoBuilder = & (Get-Module WinGet.GitHubBranchTransport) { (Get-Command Get-WinGetGitHubGitStartInfo).ScriptBlock }

    function Invoke-FixtureGit([string[]]$Arguments) {
      $Output = & $Git @Arguments
      if ($LASTEXITCODE -ne 0) { throw "Fixture Git command failed: $Arguments" }
      $Output
    }

    $Source = Join-Path $TestDrive 'source'
    $null = Invoke-FixtureGit @('init', '--quiet', '--template=', '--initial-branch=main', $Source)
    Set-Content -LiteralPath (Join-Path $Source 'manifest.yaml') -Value 'PackageVersion: 1'
    Invoke-FixtureGit @('-C', $Source, 'add', '--', 'manifest.yaml')
    $null = Invoke-FixtureGit @('-C', $Source, '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid', 'commit', '--quiet', '--no-gpg-sign', '-m', 'Fork point')
    $ForkPoint = Invoke-FixtureGit @('-C', $Source, 'rev-parse', 'HEAD')
    $Seed = Join-Path $TestDrive 'seed.git'
    Invoke-FixtureGit @('clone', '--quiet', '--bare', $Source, $Seed)
    Set-Content -LiteralPath (Join-Path $Source 'manifest.yaml') -Value 'PackageVersion: 2'
    $null = Invoke-FixtureGit @('-C', $Source, '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid', 'commit', '--quiet', '--no-gpg-sign', '-am', 'Pinned base')
    $Commit = Invoke-FixtureGit @('-C', $Source, 'rev-parse', 'HEAD')
    Set-Content -LiteralPath (Join-Path $Source 'manifest.yaml') -Value 'PackageVersion: 3'
    $null = Invoke-FixtureGit @('-C', $Source, '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid', 'commit', '--quiet', '--no-gpg-sign', '-am', 'Upstream moved')
    $Target = Join-Path $TestDrive 'target.git'
    Invoke-FixtureGit @('clone', '--quiet', '--bare', $Source, $Target)
    Invoke-FixtureGit @('-C', $Target, 'config', 'uploadpack.allowFilter', 'true')
    Invoke-FixtureGit @('-C', $Target, 'config', 'uploadpack.allowReachableSHA1InWant', 'true')
    $TargetFileUrl = [uri]::new($Target).AbsoluteUri
    $Credential = [pscustomobject]@{} | Add-Member ScriptMethod GetToken { ConvertTo-SecureString 'offline-fixture' -AsPlainText -Force } -PassThru
    $Parameters = @{
      WriterIdentity = @{ Owner = 'fork'; Repository = 'catalog'; RepositoryId = 100 }
      TargetIdentity = @{ Owner = 'upstream'; Repository = 'catalog'; RepositoryId = 200 }
      BaseRef = 'main'; BaseCommit = $Commit; Branch = 'updates/widget-2'; Credential = $Credential
    }
  }

  BeforeEach {
    $Writer = Join-Path $TestDrive "$([guid]::NewGuid()).git"
    Invoke-FixtureGit @('clone', '--quiet', '--bare', $Seed, $Writer)
    $WriterFileUrl = [uri]::new($Writer).AbsoluteUri
    $Race = $false
    Mock Get-WinGetGitHubGitStartInfo -ModuleName WinGet.GitHubBranchTransport {
      # Change only the endpoints and the protocol allowlist. No child can reach GitHub.
      $LocalArguments = foreach ($Argument in $Arguments) {
        switch -CaseSensitive ($Argument) {
          'https://github.com/fork/catalog.git' { $WriterFileUrl }
          'https://github.com/upstream/catalog.git' { $TargetFileUrl }
          default { $Argument }
        }
      }
      if ($Race -and $Arguments[0] -eq 'push') {
        $null = & $Git -C $Writer update-ref refs/heads/updates/widget-2 $ForkPoint
        if ($LASTEXITCODE -ne 0) { throw 'Could not set up the competing topic branch.' }
        $null = & $Git -C $Writer symbolic-ref HEAD refs/heads/updates/widget-2
        if ($LASTEXITCODE -ne 0) { throw 'Could not make the competing topic the default branch.' }
      }
      $Info = & $StartInfoBuilder $Git $Workspace $LocalArguments $Urls $Authorization
      $Info.Environment['GIT_ALLOW_PROTOCOL'] = 'file'
      $Info
    }
  }

  It 'fetches a non-tip commit and creates a topic branch without moving the fork base' {
    Invoke-WinGetGitHubBranchTransport @Parameters | Should -BeExactly $Commit
    (Invoke-FixtureGit @('-C', $Writer, 'rev-parse', 'refs/heads/updates/widget-2')) | Should -BeExactly $Commit
    (Invoke-FixtureGit @('-C', $Writer, 'rev-parse', 'refs/heads/main')) | Should -BeExactly $ForkPoint
    { Invoke-WinGetGitHubBranchTransport @Parameters } | Should -Throw '*topic branch already exists*'
  }

  It 'cannot fast-forward a competing branch made the default after ref discovery' {
    $Race = $true
    { Invoke-WinGetGitHubBranchTransport @Parameters } | Should -Throw '*failed during topic branch creation*'
    (Invoke-FixtureGit @('-C', $Writer, 'symbolic-ref', 'HEAD')) | Should -BeExactly 'refs/heads/updates/widget-2'
    (Invoke-FixtureGit @('-C', $Writer, 'rev-parse', 'refs/heads/updates/widget-2')) | Should -BeExactly $ForkPoint
    (Invoke-FixtureGit @('-C', $Writer, 'rev-parse', 'refs/heads/main')) | Should -BeExactly $ForkPoint
  }
}

Describe 'GitHub branch transport native process' -Tag Unit {
  It 'allows Git to match the authorization header only on the intended repository path' {
    InModuleScope WinGet.GitHubBranchTransport -Parameters @{ WorkingDirectory = $TestDrive } {
      $Git = (Get-Command git -CommandType Application | Select-Object -First 1).Source
      $Url = 'https://github.com/upstream/catalog.git'
      $Clock = [Diagnostics.Stopwatch]::StartNew()
      $Info = Get-WinGetGitHubGitStartInfo $Git $WorkingDirectory @('config', '--get-urlmatch', 'http.extraHeader', "$Url/info/refs") @($Url) 'fixture-header'
      (Invoke-WinGetGitHubGitProcess $Info 'authorized match' $Clock 10 ([Threading.CancellationToken]::None)).Trim() | Should -BeExactly 'fixture-header'
      $Info = Get-WinGetGitHubGitStartInfo $Git $WorkingDirectory @('config', '--get-urlmatch', 'http.extraHeader', 'https://github.com/upstream/catalog-extra.git/info/refs') @($Url) 'fixture-header'
      { Invoke-WinGetGitHubGitProcess $Info 'unauthorized path match' $Clock 10 ([Threading.CancellationToken]::None) } | Should -Throw '*(exit code 1)*'
    }
  }

  It 'bounds a stalled native command' {
    InModuleScope WinGet.GitHubBranchTransport {
      $Info = Get-WinGetGitHubGitStartInfo (Get-Command pwsh -CommandType Application | Select-Object -First 1).Source ([IO.Path]::GetTempPath()) @('-NoProfile', '-Command', '[Threading.Thread]::Sleep(30000)')
      $Clock = [Diagnostics.Stopwatch]::StartNew()
      { Invoke-WinGetGitHubGitProcess $Info 'fixture timeout' $Clock 1 ([Threading.CancellationToken]::None) } | Should -Throw '*timed out during fixture timeout*'
      $Clock.Elapsed.TotalSeconds | Should -BeLessThan 10
    }
  }

  It 'cancels a running native command without waiting for the timeout' {
    InModuleScope WinGet.GitHubBranchTransport {
      $Info = Get-WinGetGitHubGitStartInfo (Get-Command pwsh -CommandType Application | Select-Object -First 1).Source ([IO.Path]::GetTempPath()) @('-NoProfile', '-Command', '[Threading.Thread]::Sleep(30000)')
      $Cancel = [Threading.CancellationTokenSource]::new()
      $Clock = [Diagnostics.Stopwatch]::StartNew()
      try {
        $Cancel.CancelAfter(500)
        { Invoke-WinGetGitHubGitProcess $Info 'fixture cancellation' $Clock 30 $Cancel.Token } | Should -Throw '*canceled*'
        $Clock.Elapsed.TotalSeconds | Should -BeLessThan 10
      } finally { $Cancel.Dispose() }
    }
  }

  It 'does not echo native stderr or stdout on failure' {
    InModuleScope WinGet.GitHubBranchTransport {
      $Info = Get-WinGetGitHubGitStartInfo (Get-Command pwsh -CommandType Application | Select-Object -First 1).Source ([IO.Path]::GetTempPath()) @('-NoProfile', '-Command', '[Console]::Error.WriteLine("credential-like-value"); [Console]::WriteLine("credential-like-value"); exit 5')
      $Failure = try { Invoke-WinGetGitHubGitProcess $Info 'fixture failure' ([Diagnostics.Stopwatch]::StartNew()) 10 ([Threading.CancellationToken]::None) } catch { $_ }
      $Failure.Exception.Message | Should -BeExactly 'Git branch transport failed during fixture failure (exit code 5).'
    }
  }
}
