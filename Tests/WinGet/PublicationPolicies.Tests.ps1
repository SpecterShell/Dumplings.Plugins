# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin Task.Package
  Import-Module (Join-Path $PSScriptRoot '../../Plugins/WinGet.Publication/WinGet.Publication.psm1') -Force
  Import-Module (Join-Path $PSScriptRoot '../../Plugins/WinGet.Publication/Libraries/WinGetPublicationPolicy.psm1')
}

Describe 'Publication policies' -Tag Unit, Offline {
  BeforeEach {
    $Script:Messages = [Collections.Generic.List[string]]::new()
    $Logger = { param($Message, $Level) $Script:Messages.Add("${Level}:$Message") }
    $Target = [pscustomobject]@{ Files = @('fonts/e/Example/Package/1.0/Example.Package.yaml', 'fonts/e/Example/Package/1.0/Example.Package.installer.yaml', 'fonts/e/Example/Package/1.0/Example.Package.locale.en-US.yaml'); Fail = $false }
    $Target | Add-Member ScriptMethod GetIdentity { @{ ManifestPath = 'fonts' } }
    $Target | Add-Member ScriptMethod ReadVersionFiles { param($Id, $Version, $Sha) if ($this.Fail) { throw 'temporary API failure' }; $this.Files }
    $Target | Add-Member ScriptMethod ReadManifestsAt { param($Id, $Version, $Sha) @{ Status = 'Found'; Documents = @{ Version = 'remote'; Locale = @{} } } }
    $Publication = @{ Config = @{ Mode = 'PullRequest'; BaseRef = 'main' }; PullRequest = $Target }
    $Old = @{ PackageVersion = '1.0'; Installers = @(@{ InstallerUrl = 'https://example.test/app.exe' }) }
    $New = @{ PackageVersion = '2.0'; Installers = @(@{ InstallerUrl = 'https://example.test/app.exe' }) }
    $Script:Published = @{ PackageIdentifier = 'Example.Package'; PackageVersion = '1.0'; Installers = @(@{ InstallerUrl = 'https://example.test/app.exe' }) }
    Mock ConvertFrom-WinGetManifestYaml -ModuleName WinGetPublicationPolicy { $Script:Published }
  }

  It 'accepts an empty blocking list and validates explicit policy types' {
    { Assert-WinGetPublicationPolicy @{ BlockingAuthors = @(); PendingPackage = @{ Enabled = $true; TrustedAuthors = @('author'); Action = 'NewPullRequest' } } } | Should -Not -Throw
    { Assert-WinGetPublicationPolicy @{ RemoveLastVersion = 'false' } } | Should -Throw '*boolean*'
    { Assert-WinGetPublicationPolicy @{ BlockingAuthors = 'author' } } | Should -Throw '*array*'
    { Assert-WinGetPublicationPolicy @{ PendingPackage = @{ Enabled = $true; TrustedAuthors = @() } } } | Should -Throw '*TrustedAuthors*'
    { Assert-WinGetPublicationPolicy @{ ExistingPackage = @{ Action = 'unknown' } } } | Should -Throw '*Action*'
  }

  It 'uses a complete pinned removal for reused installer URLs' {
    $Plan = Get-WinGetPublicationRemoval $Publication Example.Package Example.Package $Old $New ('a' * 40) $Logger
    $Plan.Inferred | Should -BeTrue
    $Plan.Deletions.Count | Should -Be 3
  }

  It 'honors explicit removal opt-out' {
    $Publication.Config.RemoveLastVersion = $false
    (Get-WinGetPublicationRemoval $Publication Example.Package Example.Package $Old $New ('a' * 40) $Logger).Deletions.Count | Should -Be 0
  }

  It 'warns on inferred removal failure but throws on explicit removal failure' {
    $Target.Fail = $true
    (Get-WinGetPublicationRemoval $Publication Example.Package Example.Package $Old $New ('a' * 40) $Logger).Deletions.Count | Should -Be 0
    $Script:Messages[0] | Should -BeLike '*Continuing without inferred removal*'
    $Publication.Config.RemoveLastVersion = $true
    { Get-WinGetPublicationRemoval $Publication Example.Package Example.Package $Old $New ('a' * 40) $Logger } | Should -Throw '*temporary API failure*'
  }

  It 'never infers removal during an identifier migration or a same-version update' {
    (Get-WinGetPublicationRemoval $Publication Other.Package Example.Package $Old $New ('a' * 40) $Logger).Deletions.Count | Should -Be 0
    $New.PackageVersion = '1.0'
    (Get-WinGetPublicationRemoval $Publication Example.Package Example.Package $Old $New ('a' * 40) $Logger).Deletions.Count | Should -Be 0
  }

  It 'rejects an incomplete version deletion without deleting any paths' {
    $Target.Files = @('one.yaml')
    $Publication.Config.RemoveLastVersion = $true
    { Get-WinGetPublicationRemoval $Publication Example.Package Example.Package $Old $New ('a' * 40) $Logger } | Should -Throw '*complete*'
  }

  It 'uses pinned published URLs rather than the local draft for inference' {
    $Script:Published.Installers[0].InstallerUrl = 'https://example.test/published.exe'
    (Get-WinGetPublicationRemoval $Publication Example.Package Example.Package $Old $New ('a' * 40) $Logger).Deletions.Count | Should -Be 0
    $New.Installers[0].InstallerUrl = 'https://example.test/published.exe'
    (Get-WinGetPublicationRemoval $Publication Example.Package Example.Package $Old $New ('a' * 40) $Logger).Deletions.Count | Should -Be 3
  }
}

Describe 'Bound pending PR classification and exact comparison' -Tag Unit, Offline {
  BeforeEach {
    $Script:Messages = [Collections.Generic.List[string]]::new()
    $Logger = { param($Message, $Level) $Script:Messages.Add("${Level}:$Message") }
    $Content = @{ Version = "version`r`n"; Installer = 'installer'; Locale = @{ 'en-US' = 'locale' } }
    $Files = @('Example.Package.yaml', 'Example.Package.installer.yaml', 'Example.Package.locale.en-US.yaml') | ForEach-Object { @{ filename = "fonts/e/Example/Package/2.0/$_"; status = 'added' } }
    $Pull = @{ number = 42; state = 'open'; user = @{ login = 'token-account' }; head = @{ sha = ('b' * 40) }; base = @{ ref = 'main'; sha = ('a' * 40) }; Files = $Files }
    $Target = [pscustomobject]@{ Pull = $Pull; Content = $Content; Fail = $false }
    $Target | Add-Member ScriptMethod GetIdentity { @{ ManifestPath = 'fonts' } }
    $Target | Add-Member ScriptMethod GetAuthenticatedUser { @{ login = 'token-account' } }
    $Target | Add-Member ScriptMethod FindPackagePullRequests { param($Id, $Version, $Limit) if ($this.Fail) { throw 'offline' }; @($this.Pull) }
    $Target | Add-Member ScriptMethod GetPullRequest { param($Number) $this.Pull }
    $Target | Add-Member ScriptMethod GetPullRequestFiles { param($Number) $this.Pull.Files }
    $Target | Add-Member ScriptMethod ReadPullRequestManifests { param($Number, $Id, $Version) @{ Status = 'Found'; Documents = $this.Content; Provenance = @{ HeadSha = $this.Pull.head.sha } } }
    $Publication = @{ Config = @{ Mode = 'PullRequest'; BaseRef = 'main' }; PullRequest = $Target }
  }

  It 'never blocks the actual token account even when the writer has a different owner' {
    $Publication.Config.BlockingAuthors = @('token-account')
    $Result = Get-WinGetPublicationOpenPullRequests $Publication Example.Package $Logger
    $Result.SelfPullRequests.Count | Should -Be 1
    $Result.BlockingPullRequests.Count | Should -Be 0
  }

  It 'distinguishes an omitted blocking list from an explicit empty list' {
    $Pull.user.login = 'other-author'
    (Get-WinGetPublicationOpenPullRequests $Publication Example.Package $Logger).BlockingPullRequests.Count | Should -Be 1
    $Publication.Config.BlockingAuthors = @()
    (Get-WinGetPublicationOpenPullRequests $Publication Example.Package $Logger).IgnoredPullRequests.Count | Should -Be 1
  }

  It 'ignores title-prefix collisions by inspecting exact package paths' {
    $Pull.Files = @(@{ filename = 'fonts/e/Example/Package/Other/2.0/Example.Package.Other.yaml'; status = 'added' })
    # A nested identifier has the same directory prefix, so require a version
    # document name belonging to this identifier rather than prefix membership.
    $Result = Get-WinGetPublicationOpenPullRequests $Publication Example.Package $Logger
    $Result.SelfPullRequests.Count | Should -Be 0
  }

  It 'warns and continues after temporary discovery failures' {
    $Target.Fail = $true
    (Get-WinGetPublicationOpenPullRequests $Publication Example.Package $Logger).SelfPullRequests.Count | Should -Be 0
    $Script:Messages[0] | Should -BeLike '*Continuing*'
  }

  It 'recognizes an identical entire PR delta with normalized line endings' {
    $Copy = @{ Version = "version`n"; Installer = 'installer'; Locale = @{ 'en-US' = 'locale' } }
    Test-WinGetPublicationPullRequestEquality $Publication $Pull Example.Package 2.0 $Copy @() | Should -BeTrue
    $Copy.Installer = 'different'
    Test-WinGetPublicationPullRequestEquality $Publication $Pull Example.Package 2.0 $Copy @() | Should -BeFalse
  }

  It 'does not mistake extra files or different deletion sets for identical changes' {
    $Pull.Files += @{ filename = 'unrelated.txt'; status = 'added' }
    Test-WinGetPublicationPullRequestEquality $Publication $Pull Example.Package 2.0 $Content @() | Should -BeFalse
    $Pull.Files = $Files + @{ filename = 'old.yaml'; status = 'removed' }
    Test-WinGetPublicationPullRequestEquality $Publication $Pull Example.Package 2.0 $Content @('old.yaml') | Should -BeTrue
    Test-WinGetPublicationPullRequestEquality $Publication $Pull Example.Package 2.0 $Content @() | Should -BeFalse
  }
}
