# SPDX-License-Identifier: Apache-2.0

BeforeAll {
  $ProviderPath = Split-Path -Parent $PSScriptRoot
  $ClientPath = Join-Path (Split-Path -Parent $ProviderPath) 'Network.GitHub/Network.GitHub.psm1'
  $ReadPath = Join-Path $ProviderPath 'Libraries/Read-GitHubLatestRelease.ps1'
  $ValidatePath = Join-Path $ProviderPath 'Libraries/Test-GitHubReleaseOptions.ps1'
}

Describe 'github-release option validation' -Tag Unit {
  BeforeAll {
    $null = Get-Item -LiteralPath $ValidatePath -ErrorAction Stop
  }

  It 'accepts <Repository>' -ForEach @(
    @{ Repository = 'owner/repo' }
    @{ Repository = 'Example-Org/Release.Tool-x64' }
  ) {
    { & $ValidatePath -Options ([ordered]@{ Repository = $Repository }) } | Should -Not -Throw
  }

  It 'rejects <Case> repository values' -ForEach @(
    @{ Case = 'null'; Repository = $null }
    @{ Case = 'empty'; Repository = '' }
    @{ Case = 'non-string'; Repository = 123 }
    @{ Case = 'array'; Repository = @('owner/repo', 'other/repo') }
    @{ Case = 'missing owner'; Repository = '/repo' }
    @{ Case = 'missing repo'; Repository = 'owner/' }
    @{ Case = 'extra segment'; Repository = 'owner/repo/releases' }
    @{ Case = 'extra whitespace'; Repository = ' owner/repo ' }
    @{ Case = 'trailing newline'; Repository = "owner/repo`n" }
    @{ Case = 'full URL'; Repository = 'https://github.com/owner/repo' }
    @{ Case = 'scheme-relative URL'; Repository = '//example.invalid/owner/repo' }
    @{ Case = 'query injection'; Repository = 'owner/repo?per_page=1' }
    @{ Case = 'fragment injection'; Repository = 'owner/repo#latest' }
    @{ Case = 'encoded separator'; Repository = 'owner/repo%2Freleases' }
    @{ Case = 'backslash separator'; Repository = 'owner\repo' }
    @{ Case = 'current-directory segment'; Repository = 'owner/.' }
    @{ Case = 'parent-directory segment'; Repository = 'owner/..' }
  ) {
    { & $ValidatePath -Options ([ordered]@{ Repository = $Repository }) } | Should -Throw
  }

  It 'accepts optional IncludePrerelease, TagPattern, AssetPattern, and PerPage options' {
    {
      & $ValidatePath -Options ([ordered]@{
          Repository        = 'owner/repo'
          IncludePrerelease = $true
          TagPattern        = '^gui-v\d+'
          AssetPattern      = '\.exe$'
          PerPage           = 50
        })
    } | Should -Not -Throw
  }

  It 'rejects invalid filter option types and patterns' {
    { & $ValidatePath -Options ([ordered]@{ Repository = 'owner/repo'; IncludePrerelease = 'yes' }) } | Should -Throw
    { & $ValidatePath -Options ([ordered]@{ Repository = 'owner/repo'; TagPattern = '[' }) } | Should -Throw
    { & $ValidatePath -Options ([ordered]@{ Repository = 'owner/repo'; AssetPattern = '' }) } | Should -Throw
    { & $ValidatePath -Options ([ordered]@{ Repository = 'owner/repo'; PerPage = 0 }) } | Should -Throw
  }

  It 'rejects <Case> option keys' -ForEach @(
    @{ Case = 'missing'; Options = [ordered]@{} }
    @{ Case = 'mis-cased'; Options = [ordered]@{ repository = 'owner/repo' } }
    @{ Case = 'unexpected'; Options = [ordered]@{ Repository = 'owner/repo'; Ref = 'latest' } }
    @{ Case = 'host override'; Options = [ordered]@{ Repository = 'owner/repo'; Host = 'example.invalid' } }
  ) {
    { & $ValidatePath -Options $Options } | Should -Throw
  }
}

Describe 'github-release reader' -Tag Unit {
  BeforeAll {
    Import-Module $ClientPath -ErrorAction Stop
    $ReadArguments = @{
      Options  = [ordered]@{ Repository = 'Example-Org/Release.Tool-x64' }
      Services = @{}
      Scope    = [object]::new()
    }
  }

  It 'requests the fixed latest-release endpoint once and returns the API object unchanged' {
    $Release = [pscustomobject]@{
      tag_name = 'v1.2.3'
      assets   = @([pscustomobject]@{ name = 'setup-x64.exe' })
    }
    Mock Invoke-GitHubApi { $Release }

    $Result = @(& $ReadPath @ReadArguments)

    $Result.Count | Should -Be 1
    [object]::ReferenceEquals($Result[0], $Release) | Should -BeTrue
    Should -Invoke Invoke-GitHubApi -Exactly -Times 1
    Should -Invoke Invoke-GitHubApi -Exactly -Times 1 -ParameterFilter {
      $Uri.AbsoluteUri -ceq 'https://api.github.com/repos/Example-Org/Release.Tool-x64/releases/latest'
    }
  }

  It 'flattens a single nested release array returned by the list endpoint' {
    $Nested = , @(
      [pscustomobject]@{ tag_name = 'v2.0.0-beta'; draft = $false; prerelease = $true; assets = @([pscustomobject]@{ name = 'app-win-x64.exe' }) }
    )
    $Result = & $ReadPath -Options ([ordered]@{ Repository = 'Example-Org/Nested'; IncludePrerelease = $true; AssetPattern = 'win-x64\.exe$' }) -Request { , $Nested }
    $Result.tag_name | Should -BeExactly 'v2.0.0-beta'
  }

  It 'propagates a terminating API error without retrying' {
    Mock Invoke-GitHubApi { throw 'GitHub API test failure: HTTP 404 Not Found' }

    { & $ReadPath @ReadArguments } | Should -Throw '*GitHub API test failure: HTTP 404 Not Found*'
    Should -Invoke Invoke-GitHubApi -Exactly -Times 1
  }

  It 'selects the newest non-draft prerelease when IncludePrerelease is true' {
    $Draft = [pscustomobject]@{ tag_name = 'v2.1.0-draft'; draft = $true; prerelease = $true; assets = @() }
    $Beta = [pscustomobject]@{ tag_name = 'v2.0.0-beta'; draft = $false; prerelease = $true; assets = @([pscustomobject]@{ name = 'Setup.exe' }) }
    Mock Invoke-GitHubApi { @($Draft, $Beta) }

    $Result = & $ReadPath -Options ([ordered]@{ Repository = 'Example-Org/PreOnly'; IncludePrerelease = $true }) -Services @{} -Scope ([object]::new())

    $Result.tag_name | Should -BeExactly 'v2.0.0-beta'
    Should -Invoke Invoke-GitHubApi -Exactly -Times 1 -ParameterFilter {
      $Uri.AbsoluteUri -ceq 'https://api.github.com/repos/Example-Org/PreOnly/releases?per_page=30'
    }
  }

  It 'filters multi-stream releases by TagPattern and AssetPattern while skipping prereleases by default' {
    $Core = [pscustomobject]@{ tag_name = 'core-v195'; draft = $false; prerelease = $false; assets = @([pscustomobject]@{ name = 'core-linux.tar.gz' }) }
    $GuiPre = [pscustomobject]@{ tag_name = 'gui-v193-rc1'; draft = $false; prerelease = $true; assets = @([pscustomobject]@{ name = 'app-win-x64.exe' }) }
    $GuiNoWin = [pscustomobject]@{ tag_name = 'gui-v192.1'; draft = $false; prerelease = $false; assets = @([pscustomobject]@{ name = 'app-mac.dmg' }) }
    $GuiWin = [pscustomobject]@{ tag_name = 'gui-v192'; draft = $false; prerelease = $false; assets = @([pscustomobject]@{ name = 'app-win-x64.exe' }) }
    Mock Invoke-GitHubApi { @($Core, $GuiPre, $GuiNoWin, $GuiWin) }

    $Result = & $ReadPath -Options ([ordered]@{
        Repository   = 'Example-Org/MultiStream'
        TagPattern   = '^gui-v'
        AssetPattern = '-win-x64\.exe$'
        PerPage      = 20
      }) -Services @{} -Scope ([object]::new())

    $Result.tag_name | Should -BeExactly 'gui-v192'
    Should -Invoke Invoke-GitHubApi -Exactly -Times 1 -ParameterFilter {
      $Uri.AbsoluteUri -ceq 'https://api.github.com/repos/Example-Org/MultiStream/releases?per_page=20'
    }
  }

  It 'throws a diagnostic message listing inspected tags when no release matches' {
    Mock Invoke-GitHubApi { @([pscustomobject]@{ tag_name = 'core-v1'; draft = $false; prerelease = $false; assets = @() }) }

    { & $ReadPath -Options ([ordered]@{ Repository = 'Example-Org/Empty'; TagPattern = '^gui-' }) -Services @{} -Scope ([object]::new()) } |
      Should -Throw '*core-v1*'
  }
}

Describe 'github-release startup registration' -Tag Unit {
  BeforeAll {
    $RuntimePath = Join-Path $ProviderPath 'Runtime.ps1'
    $CoreLibraries = (Resolve-Path (Join-Path $ProviderPath '../../../../Core/Libraries')).Path
    $SourceProviderPath = Join-Path (Split-Path -Parent $ProviderPath) 'Source.Core/Libraries/Source/SourceProvider.psm1'
    Import-Module $SourceProviderPath -Global -ErrorAction Stop
    Import-Module (Join-Path $CoreLibraries 'PluginRuntime.psm1') -ErrorAction Stop
    Import-Module (Join-Path $ProviderPath 'Source.GitHubRelease.psm1') -ErrorAction Stop
    Import-Module $ClientPath -ErrorAction Stop
  }

  BeforeEach {
    # Real ProviderRegistry tests do not need command mocks.
  }

  It 'registers the bound reader, validator, and sibling client module via providers:register' {
    $ExpectedRegistry = [Dumplings.Core.ProviderRegistry]::new()
    try {
      $Definition = & $RuntimePath
      $Definition.Id = 'Source.GitHubRelease'
      $Runtime = Start-DumplingsPluginRuntime -Plugin $Definition -Confirm:$false
      try {
        Invoke-DumplingsPluginHook -Runtime $Runtime -Name 'providers:register' -Context @{ Registry = $ExpectedRegistry }
      } finally { $Runtime.Dispose() }

      $ExpectedRegistry.Seal()
      $ExpectedRegistry.Resolve('github-api', 'Network.GitHub') | Should -BeExactly $ClientPath
      $Provider = $ExpectedRegistry.Resolve('source', 'github-release')
      [IO.Path]::GetFullPath($Provider.ScriptPath) | Should -BeExactly (Join-Path $ProviderPath 'Libraries/Read-GitHubRelease.ps1')
      [IO.Path]::GetFullPath($Provider.ValidateOptionsPath) | Should -BeExactly $ValidatePath
      $Provider.Requires['github-api'] | Should -BeExactly 'Network.GitHub'
    } finally {
      $ExpectedRegistry.Dispose()
    }
  }

  It 'fails before registering if the context has no registry' {
    $Definition = & $RuntimePath
    $Definition.Id = 'Source.GitHubRelease'
    $Runtime = Start-DumplingsPluginRuntime -Plugin $Definition -Confirm:$false
    try {
      { Invoke-DumplingsPluginHook -Runtime $Runtime -Name 'providers:register' -Context @{ Other = $true } } | Should -Throw '*requires a provider registry*'
    } finally { $Runtime.Dispose() }
  }
}
