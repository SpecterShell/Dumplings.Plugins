# SPDX-License-Identifier: Apache-2.0

BeforeAll {
  Import-Module powershell-yaml -RequiredVersion 0.4.12 -ErrorAction Stop
  . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin Task.Package

  function New-IceTestPullRequest {
    param (
      [int]$Number = 7,
      [string]$Author = 'icebot',
      [string]$State = 'open',
      [string]$Repository = 'icebot/winget-pkgs',
      [string]$Branch = 'release-1',
      [switch]$Merged
    )
    return [pscustomobject]@{
      number = $Number; user = [pscustomobject]@{ login = $Author }; state = $State; merged = [bool]$Merged
      html_url = "https://example.invalid/pull/$Number"
      base     = [pscustomobject]@{ ref = 'main'; repo = [pscustomobject]@{ full_name = 'upstream/winget-pkgs' } }
      head     = [pscustomobject]@{ sha = $Ice.PrSha; ref = $Branch; repo = [pscustomobject]@{ full_name = $Repository } }
    }
  }

  function Throw-IceTestHttpError {
    param ([Net.HttpStatusCode]$Status)
    $Response = [Net.Http.HttpResponseMessage]::new($Status)
    throw [InvalidOperationException]::new('Mock HTTP failure', [Microsoft.PowerShell.Commands.HttpResponseException]::new('Mock HTTP failure', $Response))
  }

  function Invoke-IceTestApi {
    param ([uri]$Uri, $Method, $Body)
    $Ice.Requests.Add(@{ Uri = $Uri; Method = $Method; Body = $Body })
    $Path = $Uri.AbsolutePath
    switch -Regex ($Path) {
      '^/user$' { return [pscustomobject]@{ login = 'icebot' } }
      '^/repos/icebot/winget-pkgs$' { return [pscustomobject]@{ permissions = [pscustomobject]@{ push = $Ice.Push } } }
      '^/search/issues$' {
        if ($Ice.SearchError) { Throw-IceTestHttpError ServiceUnavailable }
        $Items = @($Ice.SearchNumbers | ForEach-Object { [pscustomobject]@{ number = $_ } })
        return [pscustomobject]@{ incomplete_results = $false; total_count = $Items.Count; items = $Items }
      }
      '^/repos/upstream/winget-pkgs/pulls$' {
        if ($Method -eq 'Post') {
          if ($Ice.RejectPr) { Throw-IceTestHttpError ServiceUnavailable }
          $Branch = $Body.head.Split(':')[1]
          $Pr = New-IceTestPullRequest -Number 9 -Branch $Branch
          $Pr.head.sha = $Ice.BranchSha
          $Ice.Prs[9] = $Pr
          $Ice.Files[9] = @($Ice.Additions | ForEach-Object { [pscustomobject]@{ filename = $_.path; status = 'modified' } })
          if ($Ice.LosePrResponse) { Throw-IceTestHttpError ServiceUnavailable }
          return $Pr
        }
        $Head = ([Uri]::UnescapeDataString($Uri.Query) -split '&' | Where-Object { $_ -like 'head=*' }) -replace '^head=icebot:'
        return , @($Ice.Prs.Values | Where-Object { $_.head.ref -ceq $Head })
      }
      '^/repos/upstream/winget-pkgs/pulls/(?<Number>\d+)$' {
        $Number = [int]$Matches.Number
        if ($Method -in 'Patch', 'Post') { throw 'An Ice delivery must not edit PR state or title.' }
        if ($Ice.CloseBeforeWrite -and $Ice.Requests.Where({ $_.Uri.AbsolutePath -eq $Path }).Count -gt 1) {
          $Ice.Prs[$Number].state = 'closed'
        }
        return $Ice.Prs[$Number]
      }
      '^/repos/upstream/winget-pkgs/pulls/(?<Number>\d+)/files$' { return , @($Ice.Files[[int]$Matches.Number]) }
      '^/repos/upstream/winget-pkgs/git/ref/heads/main$' {
        $Sha = ($Ice.Additions -and $Ice.AdvancedBaseSha) ? $Ice.AdvancedBaseSha : $Ice.BaseSha
        return [pscustomobject]@{ object = [pscustomobject]@{ sha = $Sha } }
      }
      '^/repos/icebot/winget-pkgs/git/ref/heads/' {
        if (-not $Ice.BranchSha) { Throw-IceTestHttpError NotFound }
        return [pscustomobject]@{ object = [pscustomobject]@{ sha = $Ice.BranchSha } }
      }
      '^/repos/icebot/winget-pkgs/git/refs$' {
        if ($Method -ne 'Post') { throw "Unexpected method $Method." }
        $Ice.BranchSha = $Body.sha
        return [pscustomobject]@{ object = [pscustomobject]@{ sha = $Ice.BranchSha } }
      }
      '^/repos/(upstream|icebot)/winget-pkgs/contents/(?<File>.+)$' {
        $File = [Uri]::UnescapeDataString($Matches.File)
        $Sha = $Uri.Query -replace '^\?ref='
        if (-not $Ice.Trees[$Sha] -or -not $Ice.Trees[$Sha].ContainsKey($File)) { Throw-IceTestHttpError NotFound }
        return [pscustomobject]@{ content = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Ice.Trees[$Sha][$File])) }
      }
      '^/graphql$' {
        $InputRecord = $Body.variables.input
        if ($Ice.RejectCommit) { Throw-IceTestHttpError ServiceUnavailable }
        $Ice.Additions = @($InputRecord.fileChanges.additions)
        $Tree = $Ice.Trees[$InputRecord.expectedHeadOid].Clone()
        foreach ($Addition in $Ice.Additions) {
          $Tree[$Addition.path] = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Addition.contents))
        }
        $Ice.Trees[$Ice.NewSha] = $Tree
        $Ice.BranchSha = $Ice.NewSha
        if ($InputRecord.branch.branchName -eq 'release-1') { $Ice.Prs[7].head.sha = $Ice.NewSha }
        return [pscustomobject]@{ data = [pscustomobject]@{ createCommitOnBranch = [pscustomobject]@{ commit = [pscustomobject]@{ oid = $Ice.NewSha } } } }
      }
      '^/repos/icebot/winget-pkgs/compare/' {
        return [pscustomobject]@{ files = $Ice.ComparisonFiles }
      }
      default { throw "Unexpected mocked GitHub request: $Method $Uri" }
    }
  }

  function Add-IceTestPullRequest {
    param ($PullRequest, [string]$Status = 'modified', [string]$Path = $Ice.LocalePath)
    $Ice.Prs[[int]$PullRequest.number] = $PullRequest
    $Ice.SearchNumbers += [int]$PullRequest.number
    $Ice.Files[[int]$PullRequest.number] = @([pscustomobject]@{ filename = $Path; status = $Status })
  }

  function Get-IceTestWrites {
    $Ice.Requests | Where-Object { $_.Method -in 'Post', 'Patch', 'Delete', 'Put' }
  }
}

Describe 'Deferred Ice metadata delivery' -Tag Unit {
  BeforeEach {
    $previousIcePreference = Get-Variable DumplingsPreference -Scope Global -ErrorAction Ignore
    $savedIcePreference = $previousIcePreference.Value
    $Global:DumplingsPreference = @{ Dry = $false }
    $Ice = @{
      BaseSha = 'a' * 40; PrSha = 'b' * 40; NewSha = 'c' * 40; BranchSha = $null
      SearchNumbers = @(); Prs = @{}; Files = @{}; Trees = @{}; Push = $true
      Requests = [Collections.Generic.List[object]]::new()
    }
    $Context = [pscustomobject]@{ Config = @{
        WinGetUpstreamRepoOwner = 'upstream'; WinGetUpstreamRepoBranch = 'main'
        WinGetOriginRepoOwner = 'icebot'; WinGetOriginRepoBranch = 'main'
      } 
    }
    $Item = @{ Target = @{
        PackageIdentifier = 'Vendor.Product'; PackageVersion = '1.0'
        PackageLocale = 'en-US'; SourceVersion = 'source-1'
        Repository = Get-WinGetSubmissionRepository -Config $Context.Config -IceBinding
      } 
    }
    $Prefix = 'manifests/v/Vendor/Product/1.0/Vendor.Product'
    $Ice.VersionPath = "${Prefix}.yaml"
    $Ice.LocalePath = "${Prefix}.locale.en-US.yaml"
    $Ice.InstallerPath = "${Prefix}.installer.yaml"
    $Identity = "PackageIdentifier: Vendor.Product`nPackageVersion: 1.0`nManifestVersion: 1.12.0`n"
    $Ice.Fixture = @{
      $Ice.VersionPath   = $Identity + "ManifestType: version`nDefaultLocale: en-US`n"
      $Ice.LocalePath    = "# keep CRLF, comment and quoting`r`n" +
      ($Identity + "ManifestType: defaultLocale`nPackageLocale: en-US`nPackageName: 'Product'`n").ReplaceLineEndings("`r`n")
      $Ice.InstallerPath = $Identity + "ManifestType: installer`nInstallers:`n- Architecture: x64`n- Architecture: arm64`n  ReleaseDate: 2024-08-20`n"
    }
    $Ice.Trees[$Ice.BaseSha] = $Ice.Fixture.Clone()
    $Ice.Trees[$Ice.PrSha] = $Ice.Fixture.Clone()
    Mock Invoke-GitHubApi -ModuleName WinGetGitHubRepo { Invoke-IceTestApi $Uri $Method $Body }
    Mock Invoke-GitHubApi -ModuleName WinGetSubmission { Invoke-IceTestApi $Uri $Method $Body }
    Mock Invoke-RestMethod -ModuleName Network.GitHub { throw 'Unmocked HTTP is forbidden in Ice delivery tests.' }
  }

  AfterEach {
    if ($previousIcePreference) { $Global:DumplingsPreference = $savedIcePreference }
    else { Remove-Variable DumplingsPreference -Scope Global -ErrorAction Ignore }
  }

  It 'does not access GitHub when dry or when no values are ready' {
    Submit-DumplingsIceMetadata -Context @{ Dry = $true } -Item $Item -Values @{ ReleaseNotes = 'Notes' } | Should -BeExactly 'DryRun'
    Submit-DumplingsIceMetadata -Context $Context -Item $Item -Values @{} | Should -BeExactly 'Pending'
    $Ice.Requests.Count | Should -Be 0
  }

  It 'refuses an original PR receipt without a registered repository' {
    $Item.Target.Remove('Repository')
    $Item.PullRequestNumber = 7
    Submit-DumplingsIceMetadata -Context $Context -Item $Item -Values @{ ReleaseNotes = 'Notes' } | Should -BeExactly 'Conflict'
    $Ice.Requests.Count | Should -Be 0
  }

  It 'does not contact GitHub after a change to <Setting>' -ForEach @(
    @{ Setting = 'WinGetUpstreamRepoOwner'; Value = 'another-upstream' }
    @{ Setting = 'WinGetUpstreamRepoName'; Value = 'other-pkgs' }
    @{ Setting = 'WinGetUpstreamRepoBranch'; Value = 'Main' }
    @{ Setting = 'WinGetOriginRepoOwner'; Value = 'another-fork' }
    @{ Setting = 'WinGetOriginRepoName'; Value = 'other-fork' }
    @{ Setting = 'WinGetOriginRepoBranch'; Value = 'test' }
    @{ Setting = 'WinGetRootPath'; Value = 'other-manifests' }
  ) {
    $Item.PullRequestNumber = 7
    $Context.Config[$Setting] = $Value
    Submit-DumplingsIceMetadata -Context $Context -Item $Item -Values @{ ReleaseNotes = 'Notes' } | Should -BeExactly 'Conflict'
    $Ice.Requests.Count | Should -Be 0
  }

  It 'keeps a normalized repository binding across public registration, persistence, and snapshot recovery' {
    $OriginalPreference = $Global:DumplingsPreference
    $Tasks = [Collections.Generic.List[object]]::new()
    try {
      $Global:DumplingsPreference = @{ EnableWrite = $true; WinGetUpstreamRepoBranch = 'main' }
      $TaskPath = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'release')).FullName
      [IO.File]::WriteAllText((Join-Path $TaskPath 'Script.ps1'), '')
      [IO.File]::WriteAllText((Join-Path $TaskPath 'Ice.ps1'), 'param($Target, $Lookup, $Fields, $Response) @{}')
      $Properties = @{ Path = $TaskPath; Name = 'Vendor.Product'; Config = @{
          StateFormat = 2; Ice = @{ Fields = @('ReleaseNotes'); RetryRuns = 2 }
          WinGetUpstreamRepoOwner = 'UPSTREAM'; WinGetOriginRepoOwner = 'ICEBOT'; GitHubToken = 'must-not-be-persisted'
        } 
      }
      $Task = New-DumplingsPackageTaskContext -Properties $Properties
      $Tasks.Add($Task)
      $InitialTarget = $Item.Target.Clone()
      $InitialTarget.Remove('Repository')
      $InitialTarget.Token = 'must-not-be-persisted'
      $Task.CurrentState.Version = $InitialTarget.SourceVersion
      $Task.CurrentState.RealVersion = $InitialTarget.PackageVersion
      Register-DumplingsTaskIce -Context $Task -Target $InitialTarget -Lookup @{}
      $InitialTarget.PackageLocale = 'fr-FR'
      Write-DumplingsTaskSnapshot -Context $Task -CurrentState $Task.CurrentState

      $Snapshot = [IO.File]::ReadAllText((Join-Path $TaskPath 'Log_1.yaml'))
      $DataPath = Join-Path $TaskPath 'Data.yaml'
      $Data = [IO.File]::ReadAllText($DataPath)
      $Snapshot | Should -Not -Match 'must-not-be-persisted'
      $Data | Should -Not -Match 'must-not-be-persisted'
      (ConvertFrom-Yaml -Yaml $Snapshot).IceSnapshot.Target.Repository.UpstreamBranch | Should -BeExactly 'main'
      (ConvertFrom-Yaml -Yaml $Data).PendingMetadata[0].Target.Repository.OriginOwner | Should -BeExactly 'icebot'

      # Rebuild the item from the immutable log with different runner preferences.
      [IO.File]::Delete($DataPath)
      $Global:DumplingsPreference.WinGetUpstreamRepoBranch = 'other'
      $Restarted = New-DumplingsPackageTaskContext -Properties $Properties
      $Tasks.Add($Restarted)
      $Pending = (Get-DumplingsTaskData -Context $Restarted).PendingMetadata[0]
      $Pending.Target.PackageLocale | Should -BeExactly 'en-US'
      $Pending.Target.Repository.UpstreamBranch | Should -BeExactly 'main'
      Submit-DumplingsIceMetadata -Context $Restarted -Item $Pending -Values @{ ReleaseNotes = 'Notes' } | Should -BeExactly 'Conflict'
      $Ice.Requests.Count | Should -Be 0

      $Global:DumplingsPreference.WinGetUpstreamRepoBranch = 'main'
      Add-IceTestPullRequest (New-IceTestPullRequest)
      Submit-DumplingsIceMetadata -Context $Restarted -Item $Pending -Values @{ ReleaseNotes = 'Notes' } | Should -BeExactly 'Delivered'
      @(Get-IceTestWrites).Count | Should -Be 1
    } finally {
      foreach ($Task in $Tasks) { $Task.ArtifactOwner.Dispose() }
      $Global:DumplingsPreference = $OriginalPreference
    }
  }

  It 'uses the live bot head and commits only changed YAML while preserving authored bytes' {
    Add-IceTestPullRequest (New-IceTestPullRequest)
    $Ice.Trees[$Ice.PrSha][$Ice.LocalePath] += "# hand edit on this PR`r`n"
    $Values = @{ ReleaseNotes = "New notes`n# second line"; ReleaseTime = '2025-12-14T00:15:00+08:00' }
    Submit-DumplingsIceMetadata -Context $Context -Item $Item -Values $Values | Should -BeExactly 'Delivered'
    $Writes = @(Get-IceTestWrites)
    $Writes.Count | Should -Be 1
    $InputRecord = $Writes[0].Body.variables.input
    $InputRecord.branch.branchName | Should -BeExactly 'release-1'
    $InputRecord.expectedHeadOid | Should -BeExactly $Ice.PrSha
    $InputRecord.fileChanges.additions.path | Should -Be @($Ice.LocalePath, $Ice.InstallerPath)
    $Locale = $Ice.Trees[$Ice.NewSha][$Ice.LocalePath]
    $Locale.Replace("ReleaseNotes: |-`r`n  New notes`r`n  # second line`r`n", '') | Should -BeExactly $Ice.Trees[$Ice.PrSha][$Ice.LocalePath]
    $Installer = $Ice.Trees[$Ice.NewSha][$Ice.InstallerPath]
    $Installer.Replace("ReleaseDate: 2025-12-13`n", '') | Should -BeExactly $Ice.Fixture[$Ice.InstallerPath]
    Submit-DumplingsIceMetadata -Context $Context -Item $Item -Values $Values | Should -BeExactly 'Delivered'
    @(Get-IceTestWrites).Count | Should -Be 1
  }

  It 'uses an existing inherited release date without changing the installer manifest' {
    Add-IceTestPullRequest (New-IceTestPullRequest)
    $Ice.Trees[$Ice.PrSha][$Ice.InstallerPath] += "ReleaseDate: 2025-12-14`n"
    Submit-DumplingsIceMetadata -Context $Context -Item $Item -Values @{ ReleaseTime = '2025-12-14'; ReleaseNotes = 'Notes' } | Should -BeExactly 'Delivered'
    $Ice.Additions.path | Should -BeExactly $Ice.LocalePath
  }

  It 'does not touch any files for conflicting authored <Field>' -ForEach @(
    @{ Field = 'ReleaseNotes'; Document = 'LocalePath'; Existing = "ReleaseNotes: Previous`r`n"; NewValues = @{ ReleaseNotes = 'Notes'; ReleaseTime = '2025-12-14' } }
    @{ Field = 'ReleaseDate'; Document = 'InstallerPath'; Existing = "ReleaseDate: 2025-12-15`n"; NewValues = @{ ReleaseNotes = 'Notes'; ReleaseTime = '2025-12-14' } }
  ) {
    Add-IceTestPullRequest (New-IceTestPullRequest)
    $Ice.Trees[$Ice.PrSha][$Ice[$Document]] += $Existing
    Submit-DumplingsIceMetadata -Context $Context -Item $Item -Values $NewValues | Should -BeExactly 'Conflict'
    @(Get-IceTestWrites).Count | Should -Be 0
  }

  It 'does not use a similar version path, even for the same package' {
    Add-IceTestPullRequest (New-IceTestPullRequest) -Path ($Ice.LocalePath.Replace('/1.0/', '/1.0.0/'))
    $Ice.Trees[$Ice.BaseSha].Clear()
    Submit-DumplingsIceMetadata -Context $Context -Item $Item -Values @{ ReleaseNotes = 'Notes' } | Should -BeExactly 'Pending'
    @(Get-IceTestWrites).Count | Should -Be 0
  }

  It 'does not use a file whose declared version differs from its directory' {
    Add-IceTestPullRequest (New-IceTestPullRequest)
    $Ice.Trees[$Ice.PrSha][$Ice.LocalePath] = $Ice.Fixture[$Ice.LocalePath].Replace('PackageVersion: 1.0', 'PackageVersion: 1.0.0')
    Submit-DumplingsIceMetadata -Context $Context -Item $Item -Values @{ ReleaseNotes = 'Notes' } | Should -BeExactly 'Conflict'
    @(Get-IceTestWrites).Count | Should -Be 0
  }

  It 'does not create a missing target locale' {
    $Item.Target.PackageLocale = 'fr-FR'
    Submit-DumplingsIceMetadata -Context $Context -Item $Item -Values @{ ReleaseNotes = 'Notes' } | Should -BeExactly 'Conflict'
    @(Get-IceTestWrites).Count | Should -Be 0
  }

  It 'does not update a closed, foreign, or non-writable matching PR: <Case>' -ForEach @(
    @{ Case = 'closed and unmerged'; Pull = @{ State = 'closed' }; Push = $true }
    @{ Case = 'foreign author'; Pull = @{ Author = 'human' }; Push = $true }
    @{ Case = 'foreign head'; Pull = @{ Repository = 'human/winget-pkgs' }; Push = $true }
    @{ Case = 'no push permission'; Pull = @{}; Push = $false }
    @{ Case = 'fork default branch'; Pull = @{ Branch = 'main' }; Push = $true }
  ) {
    $Ice.Push = $Push
    Add-IceTestPullRequest (New-IceTestPullRequest @Pull)
    Submit-DumplingsIceMetadata -Context $Context -Item $Item -Values @{ ReleaseNotes = 'Notes' } | Should -BeExactly 'Conflict'
    @(Get-IceTestWrites).Count | Should -Be 0
  }

  It 'honors an explicitly tracked closed PR even when search no longer finds it' {
    $Item.PullRequestNumber = 7
    $Ice.Prs[7] = New-IceTestPullRequest -State closed
    Submit-DumplingsIceMetadata -Context $Context -Item $Item -Values @{ ReleaseNotes = 'Notes' } | Should -BeExactly 'Conflict'
    @(Get-IceTestWrites).Count | Should -Be 0
  }

  It 'does not write after the live PR closes during the read' {
    Add-IceTestPullRequest (New-IceTestPullRequest)
    $Ice.CloseBeforeWrite = $true
    Submit-DumplingsIceMetadata -Context $Context -Item $Item -Values @{ ReleaseNotes = 'Notes' } | Should -BeExactly 'Conflict'
    @(Get-IceTestWrites).Count | Should -Be 0
  }

  It 'does not restore a version known to have merged and since disappeared' {
    Add-IceTestPullRequest (New-IceTestPullRequest -State closed -Merged)
    $Ice.Trees[$Ice.BaseSha].Clear()
    Submit-DumplingsIceMetadata -Context $Context -Item $Item -Values @{ ReleaseNotes = 'Notes' } | Should -BeExactly 'Conflict'
    @(Get-IceTestWrites).Count | Should -Be 0
  }

  It 'opens a same-version metadata PR from published main, then reuses it without search indexing' {
    Add-IceTestPullRequest (New-IceTestPullRequest -Number 4 -State closed -Merged)
    Add-IceTestPullRequest (New-IceTestPullRequest -Number 8 -Author 'human') -Status removed
    $Values = @{ ReleaseNotesUrl = 'https://vendor.example/releases/1.0' }
    $Ice.LosePrResponse = $true
    Submit-DumplingsIceMetadata -Context $Context -Item $Item -Values $Values | Should -BeExactly 'Delivered'
    Submit-DumplingsIceMetadata -Context $Context -Item $Item -Values $Values | Should -BeExactly 'Delivered'
    $Writes = @(Get-IceTestWrites)
    $Writes.Count | Should -Be 3
    $Writes[0].Body.ref | Should -Match '^refs/heads/dumplings-ice/'
    $Writes[0].Body.sha | Should -BeExactly $Ice.BaseSha
    $Writes[1].Body.variables.input.fileChanges.additions.path | Should -BeExactly $Ice.LocalePath
    $Writes[2].Body.title | Should -BeExactly 'Update: Vendor.Product version 1.0 (deferred metadata)'
    $Writes[2].Body.body | Should -Match '<!-- dumplings:ice-metadata -->'
    $Ice.Prs[8].state | Should -BeExactly 'open'
  }

  It 'reuses a committed candidate after PR creation failed, using the exact disposable Git diff' {
    $Ice.RejectPr = $true
    $Values = @{ ReleaseNotes = 'Notes' }
    { Submit-DumplingsIceMetadata -Context $Context -Item $Item -Values $Values } | Should -Throw '*Mock HTTP failure*'

    git -C $TestDrive init --quiet -b main
    foreach ($File in $Ice.Fixture.Keys) {
      $Path = Join-Path $TestDrive $File
      $null = New-Item -ItemType Directory -Path (Split-Path -Parent $Path) -Force
      [IO.File]::WriteAllText($Path, $Ice.Fixture[$File])
    }
    git -C $TestDrive -c core.autocrlf=false add .
    git -C $TestDrive -c user.name=Fixture -c user.email=fixture@example.invalid -c commit.gpgSign=false -c core.hooksPath=NUL commit --quiet -m baseline
    $LASTEXITCODE | Should -Be 0
    [IO.File]::WriteAllText((Join-Path $TestDrive $Ice.LocalePath), $Ice.Trees[$Ice.NewSha][$Ice.LocalePath])
    git -C $TestDrive -c core.autocrlf=false add .
    git -C $TestDrive -c user.name=Fixture -c user.email=fixture@example.invalid -c commit.gpgSign=false -c core.hooksPath=NUL commit --quiet -m metadata
    $LASTEXITCODE | Should -Be 0
    git -C $TestDrive diff-tree --no-commit-id --name-status -r HEAD | Should -BeExactly "M`t$($Ice.LocalePath)"

    $Ice.ComparisonFiles = @([pscustomobject]@{
        filename = $Ice.LocalePath; status = 'modified'; sha = (git -C $TestDrive rev-parse "HEAD:$($Ice.LocalePath)")
      })
    $Ice.RejectPr = $false
    Submit-DumplingsIceMetadata -Context $Context -Item $Item -Values $Values | Should -BeExactly 'Delivered'
    @(Get-IceTestWrites | Where-Object { $_.Uri.AbsolutePath -eq '/graphql' }).Count | Should -Be 1
    @(Get-IceTestWrites | Where-Object { $_.Uri.AbsolutePath -eq '/repos/icebot/winget-pkgs/git/refs' }).Count | Should -Be 1
  }

  It 'does not open a PR when upstream supplies a conflicting value before creation' {
    $Ice.AdvancedBaseSha = 'e' * 40
    $Ice.Trees[$Ice.AdvancedBaseSha] = $Ice.Fixture.Clone()
    $Ice.Trees[$Ice.AdvancedBaseSha][$Ice.LocalePath] += "ReleaseNotes: Human notes`r`n"
    Submit-DumplingsIceMetadata -Context $Context -Item $Item -Values @{ ReleaseNotes = 'Notes' } | Should -BeExactly 'Conflict'
    @(Get-IceTestWrites | Where-Object { $_.Uri.AbsolutePath -like '*/pulls' }).Count | Should -Be 0
  }

  It 'throws on a transient discovery failure rather than assuming a PR is absent' {
    $Ice.SearchError = $true
    { Submit-DumplingsIceMetadata -Context $Context -Item $Item -Values @{ ReleaseNotes = 'Notes' } } | Should -Throw '*Mock HTTP failure*'
    @(Get-IceTestWrites).Count | Should -Be 0
  }

  It 'throws without retrying the patch onto an unrelated advanced head' {
    Add-IceTestPullRequest (New-IceTestPullRequest)
    $Ice.BranchSha = 'd' * 40
    $Ice.RejectCommit = $true
    Mock Invoke-GitHubApi -ModuleName WinGetGitHubRepo {
      $Ice.Requests.Add(@{ Uri = $Uri; Method = $Method; Body = $Body })
      [pscustomobject]@{ parents = @([pscustomobject]@{ sha = $Ice.PrSha }); message = 'Human edit' }
    } -ParameterFilter { $Uri.AbsolutePath -like '*/git/commits/*' }
    { Submit-DumplingsIceMetadata -Context $Context -Item $Item -Values @{ ReleaseNotes = 'Notes' } } | Should -Throw '*refusing to overwrite concurrent changes*'
    @(Get-IceTestWrites).Count | Should -Be 1
  }
}

Describe 'Package-wide supersession of Ice metadata PRs' -Tag Unit {
  It 'preserves metadata PRs by either marker without exempting ordinary or newer PRs' {
    $Requests = @(
      [pscustomobject]@{ number = 1; title = 'Update: Vendor.Product version 1.0 (deferred metadata)' }
      [pscustomobject]@{ number = 2; title = 'Human-edited title'; body = '<!-- dumplings:ice-metadata -->' }
      [pscustomobject]@{ number = 3; title = 'New version: Vendor.Product version 2.0' }
      [pscustomobject]@{ number = 4; title = 'New version: Vendor.Product version 3.0'; body = $null }
    )
    (Select-WinGetPullRequestForClosure -PullRequest $Requests -ExcludedNumber 4 -PreserveIceMetadata).number | Should -Be @(3)
    (Select-WinGetPullRequestForClosure -PullRequest $Requests -ExcludedNumber 4).number | Should -Be @(1, 2, 3)
  }
}
