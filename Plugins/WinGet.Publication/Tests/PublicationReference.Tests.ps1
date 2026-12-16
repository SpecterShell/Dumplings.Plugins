# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

Describe 'Bound publication reference policy' -Tag Unit, Offline {
  BeforeAll {
    if (-not (Get-Command -Name 'Get-WinGetGitHubPackagePath' -ErrorAction Ignore)) {
      . (Join-Path $PSScriptRoot '../../../Tests/Support/Import-TestPluginSelection.ps1') -Plugin WinGet.Repository
    }
    Import-Module (Join-Path $PSScriptRoot '../Libraries/WinGetPublicationPolicy.psm1') -Force -ErrorAction Stop
    Import-Module (Join-Path $PSScriptRoot '../Libraries/WinGetPublicationReference.psm1') -Force -ErrorAction Stop

    function New-ReferenceContent([string]$Version, [switch]$AdditionalLocale) {
      $Model = New-WinGetManifestModel -PackageIdentifier 'Vendor.Package' -PackageVersion $Version -ManifestVersion '1.12.0' -InstallerDefaults @{} -Installers @(@{
          Architecture = 'x64'; InstallerType = 'nullsoft'; InstallerUrl = 'https://example.test/setup.exe'; InstallerSha256 = 'A' * 64
        }) -DefaultLocalization @{
        PackageLocale = 'en-US'; Publisher = 'Vendor'; PackageName = 'Package'; License = 'MIT'; ShortDescription = 'Offline fixture.'
      } -Localizations @(
        if ($AdditionalLocale) { @{ PackageLocale = 'zh-CN'; ShortDescription = 'Additional locale fixture.' } }
      )
      return ConvertTo-WinGetManifestYaml -Manifest $Model
    }

    function New-ReferenceCandidate([int]$Number, [string]$Version, [string]$Root = 'fonts', [switch]$AdditionalLocale) {
      $Content = New-ReferenceContent $Version -AdditionalLocale:$AdditionalLocale
      $Prefix = Get-WinGetGitHubPackagePath -PackageIdentifier 'Vendor.Package' -PackageVersion $Version -RootPath $Root
      $Files = @(foreach ($File in (ConvertTo-WinGetGitHubManifestFileAddition -Manifest $Content -PackageIdentifier 'Vendor.Package' -Prefix $Prefix)) {
          @{ filename = $File.path; status = 'added' }
        })
      $PR = @{
        number = $Number; state = 'open'; draft = $false; merged = $false; changed_files = $Files.Count
        title = 'Title with intentionally wrong package and version'; updated_at = '2026-12-01T00:00:00Z'
        user = @{ login = 'TrustedBot'; id = 8 }
        base = @{ ref = 'main'; repo = @{ id = 7 }; sha = ('a' * 40) }
        head = @{ ref = "topic-$Number"; repo = @{ id = 13 }; sha = $Number.ToString('x40') }
      }
      @{
        PR = $PR; Content = $Content; Files = $Files; Version = $Version; Reads = 0; HeadMoves = $false; PinOverride = @{}
      }
    }

    function New-ReferenceService {
      $Service = [pscustomobject]@{
        Identity    = @{ Kind = 'GitHub'; RepositoryId = 7; ManifestPath = 'fonts' }
        Candidates = @{}; RemovedFiles = @(); Calls = [Collections.Generic.List[string]]::new()
        SearchError = $false
      }
      $Service | Add-Member ScriptMethod GetIdentity { $this.Calls.Add('identity'); $this.Identity }
      $Service | Add-Member ScriptMethod FindPackagePullRequests {
        param($Id, $Version, $Limit)
        $this.Calls.Add("search:${Id}:${Version}:$Limit")
        if ($this.SearchError) { throw 'incomplete search' }
        foreach ($Number in $this.Candidates.Keys) { @{ number = $Number; title = 'Not identity evidence' } }
      }
      $Service | Add-Member ScriptMethod GetPullRequest {
        param($Number)
        $this.Calls.Add("pr:$Number")
        $Candidate = $this.Candidates[$Number]
        $Candidate.Reads++
        if ($Candidate.HeadMoves -and $Candidate.Reads -gt 1) {
          $Updated = $Candidate.PR.Clone()
          $Updated.head = $Candidate.PR.head.Clone()
          $Updated.head.sha = 'f' * 40
          return $Updated
        }
        return $Candidate.PR
      }
      $Service | Add-Member ScriptMethod GetPullRequestFiles {
        param($Number)
        $this.Calls.Add("files:$Number")
        $this.Candidates[$Number].Files
      }
      $Service | Add-Member ScriptMethod ReadVersionFiles {
        param($Id, $Version, $Revision)
        $this.Calls.Add("removed:${Id}:${Version}:$Revision")
        $this.RemovedFiles
      }
      $Service | Add-Member ScriptMethod ReadPullRequestManifests {
        param($Number, $Id, $Version)
        $this.Calls.Add("content:${Number}:${Id}:$Version")
        $Candidate = $this.Candidates[$Number]
        $PR = $Candidate.PR
        $Pin = @{
          Revision = $PR.head.sha; HeadSha = $PR.head.sha; HeadRepositoryId = $PR.head.repo.id; HeadRef = $PR.head.ref
          BaseRepositoryId = $PR.base.repo.id; BaseRef = $PR.base.ref; BaseSha = $PR.base.sha; ManifestPath = $this.Identity.ManifestPath
        }
        foreach ($Entry in $Candidate.PinOverride.GetEnumerator()) { $Pin[$Entry.Key] = $Entry.Value }
        @{ Status = 'Found'; Documents = $Candidate.Content; Provenance = $Pin }
      }
      return $Service
    }
  }

  BeforeEach {
    $Script:ReferenceService = New-ReferenceService
    $Script:ReferenceLog = [Collections.Generic.List[object]]::new()
    $Script:ReferencePublication = @{
      PullRequest = $Script:ReferenceService
      Config      = @{
        Mode = 'PullRequest'; BaseRef = 'main'
        PendingPackage  = @{ Enabled = $true; Action = 'UpdatePullRequest'; TrustedAuthors = @('trustedbot'); SearchLimit = 25 }
        ExistingPackage = @{ Action = 'NewPullRequest'; TrustedAuthors = @('trustedbot'); SearchLimit = 65 }
      }
    }
    $Script:ReferenceArguments = @{
      Publication       = $Script:ReferencePublication
      PackageIdentifier = 'Vendor.Package'
      Logger            = { param($Message, $Level) $Script:ReferenceLog.Add(@{ Message = $Message; Level = $Level }); 'log output' }
    }
    $Script:ReferenceService.Candidates[42] = New-ReferenceCandidate 42 '2.0'
    Mock Invoke-GitHubApi -ModuleName WinGetPublicationReference { throw 'This selector must use the bound service only.' }
  }

  AfterEach {
    Should -Invoke Invoke-GitHubApi -ModuleName WinGetPublicationReference -Times 0 -Exactly
  }

  It 'does not request a reference when the relevant policy is not enabled' {
    $Script:ReferencePublication.Config.PendingPackage.Enabled = $false
    Find-WinGetPublicationReference @Script:ReferenceArguments | Should -BeNullOrEmpty
    $Script:ReferencePublication.Config.PendingPackage.Enabled = $true
    $Script:ReferencePublication.Config.PendingPackage.TrustedAuthors = @()
    Find-WinGetPublicationReference @Script:ReferenceArguments | Should -BeNullOrEmpty
    $Script:ReferencePublication.Config.Remove('ExistingPackage')
    Find-WinGetPublicationReference @Script:ReferenceArguments -PublishedVersion '1.0' | Should -BeNullOrEmpty
    $Script:ReferencePublication.Config.Mode = 'Commit'
    Find-WinGetPublicationReference @Script:ReferenceArguments | Should -BeNullOrEmpty
    $Script:ReferenceService.Calls | Should -BeNullOrEmpty
  }

  It 'uses exact paths and a pinned document set rather than advertised titles' {
    $Reference = Find-WinGetPublicationReference @Script:ReferenceArguments
    $Script:ReferenceLog.Message | Should -BeNullOrEmpty
    $Reference.PackageVersion | Should -BeExactly '2.0'
    $Reference.Manifest.PackageIdentifier | Should -BeExactly 'Vendor.Package'
    $Reference.Paths | Should -HaveCount 3
    $Reference.RemovedPaths | Should -HaveCount 0
    $Reference.HeadSha | Should -BeExactly (42).ToString('x40')
    $Reference.Content.Version | Should -BeExactly $Script:ReferenceService.Candidates[42].Content.Version
    $Script:ReferenceService.Calls | Should -Be @('identity', 'search:Vendor.Package::25', 'pr:42', 'files:42', 'content:42:Vendor.Package:2.0', 'pr:42')
  }

  It 'selects by WinGet version and uses timestamp then number for ties' {
    $Candidates = $Script:ReferenceService.Candidates
    $Candidates[43] = New-ReferenceCandidate 43 '2.10' -AdditionalLocale
    $Candidates[44] = New-ReferenceCandidate 44 '2.10'
    $Candidates[45] = New-ReferenceCandidate 45 '2.9'
    $Candidates[46] = New-ReferenceCandidate 46 '2.10'
    $Candidates[43].PR.updated_at = $Candidates[44].PR.updated_at = '2026-12-02T00:00:00Z'
    $Reference = Find-WinGetPublicationReference @Script:ReferenceArguments
    $Reference.PullRequest.number | Should -Be 44
    $Reference.PackageVersion | Should -BeExactly '2.10'
  }

  It 'supports a repository-root manifest namespace' {
    $Script:ReferenceService.Identity.ManifestPath = ''
    $Script:ReferenceService.Candidates[42] = New-ReferenceCandidate 42 '2.0' -Root '' -AdditionalLocale
    $Reference = Find-WinGetPublicationReference @Script:ReferenceArguments
    $Reference.Paths | Should -Contain 'v/Vendor/Package/2.0/Vendor.Package.locale.zh-CN.yaml'
  }

  It 'skips candidates with invalid trust or incomplete/moving evidence' -TestCases @(
    @{ Scenario = 'author'; Expected = '*trusted author*' }
    @{ Scenario = 'draft'; Expected = '*non-draft*' }
    @{ Scenario = 'closed'; Expected = '*open*' }
    @{ Scenario = 'other repository'; Expected = '*different repository*' }
    @{ Scenario = 'other base'; Expected = '*base branch*' }
    @{ Scenario = 'wrong root'; Expected = '*unrelated*' }
    @{ Scenario = 'longer identifier'; Expected = '*unrelated*' }
    @{ Scenario = 'modified'; Expected = '*supported single-version addition*' }
    @{ Scenario = 'duplicate'; Expected = '*duplicate paths*' }
    @{ Scenario = 'another added version'; Expected = '*exactly one package version*' }
    @{ Scenario = 'missing file'; Expected = '*complete multi-file addition*' }
    @{ Scenario = 'missing locale'; Expected = '*every file*' }
    @{ Scenario = 'invalid model'; Expected = '*validation failed*' }
    @{ Scenario = 'mismatched pin'; Expected = '*pinned manifest read*' }
    @{ Scenario = 'moving head'; Expected = '*changed during*' }
  ) {
    param($Scenario, $Expected)
    $Candidate = $Script:ReferenceService.Candidates[42]
    switch ($Scenario) {
      'author' { $Candidate.PR.user.login = 'untrusted' }
      'draft' { $Candidate.PR.draft = $true }
      'closed' { $Candidate.PR.state = 'closed' }
      'other repository' { $Candidate.PR.base.repo.id = 18 }
      'other base' { $Candidate.PR.base.ref = 'other' }
      'wrong root' { $Candidate.Files[0].filename = $Candidate.Files[0].filename.Replace('fonts/', 'manifests/') }
      'longer identifier' { $Candidate.Files[0].filename = 'fonts/v/Vendor/Package/Extra/2.0/Vendor.Package.Extra.yaml' }
      'modified' { $Candidate.Files[0].status = 'modified' }
      'duplicate' { $Candidate.Files[1] = $Candidate.Files[0] }
      'another added version' { $Candidate.Files[0].filename = $Candidate.Files[0].filename.Replace('/2.0/', '/3.0/') }
      'missing file' { $Candidate.PR.changed_files++ }
      'missing locale' { $Candidate.Content = New-ReferenceContent '2.0' -AdditionalLocale }
      'invalid model' { $Candidate.Content.Installer = $Candidate.Content.Installer.Replace(('A' * 64), 'invalid') }
      'mismatched pin' { $Candidate.PinOverride.BaseSha = '0' * 40 }
      'moving head' { $Candidate.HeadMoves = $true }
    }
    $Script:ReferenceService.Candidates[43] = New-ReferenceCandidate 43 '1.9'
    $Reference = Find-WinGetPublicationReference @Script:ReferenceArguments
    $Reference.PullRequest.number | Should -Be 43
    $Script:ReferenceLog.Level | Should -BeExactly 'Warning'
    $Script:ReferenceLog.Message | Should -BeLike $Expected
  }

  It 'accepts a replacement only under existing-package policy and verifies normalized renames against the pinned base' {
    $Candidate = $Script:ReferenceService.Candidates[42]
    $Removed = New-ReferenceCandidate 9 '1.0'
    $Script:ReferenceService.RemovedFiles = @($Removed.Files.filename)
    for ($Index = 0; $Index -lt $Candidate.Files.Count; $Index++) {
      $Candidate.Files[$Index].status = 'renamed'
      $Candidate.Files[$Index].previous_filename = $Removed.Files[$Index].filename
    }
    Find-WinGetPublicationReference @Script:ReferenceArguments | Should -BeNullOrEmpty
    $Reference = Find-WinGetPublicationReference @Script:ReferenceArguments -PublishedVersion '1.5'
    $Reference.RemovedPackageVersion | Should -BeExactly '1.0'
    $Reference.RemovedPaths | Should -Be $Script:ReferenceService.RemovedFiles
    $Script:ReferenceService.Calls | Should -Contain ('removed:Vendor.Package:1.0:' + ('a' * 40))
    $Script:ReferenceService.Calls | Should -Contain 'search:Vendor.Package::65'
    $Script:ReferenceService.RemovedFiles += 'fonts/v/Vendor/Package/1.0/Vendor.Package.locale.zh-CN.yaml'
    Find-WinGetPublicationReference @Script:ReferenceArguments -PublishedVersion '1.5' | Should -BeNullOrEmpty
    $Script:ReferenceLog.Message[-1] | Should -BeLike '*complete older manifest set*'
  }

  It 'does not reference a version that does not sort above the published version' {
    Find-WinGetPublicationReference @Script:ReferenceArguments -PublishedVersion '2.0.0' | Should -BeNullOrEmpty
    $Script:ReferenceLog.Message | Should -BeLike '*does not sort above*'
  }

  It 'does not convert search failure to a missing reference' {
    $Script:ReferenceService.SearchError = $true
    { Find-WinGetPublicationReference @Script:ReferenceArguments } | Should -Throw '*incomplete search*'
  }
}
