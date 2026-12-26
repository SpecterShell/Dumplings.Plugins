# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

BeforeAll {
  $Script:RepoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../../../..'))
  $Script:PluginsRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../..'))
  Import-Module (Join-Path $Script:RepoRoot 'Core/Libraries/PluginRuntime.psm1') -Global -ErrorAction Stop
  Import-Module (Join-Path $Script:RepoRoot 'Core/Libraries/Execution.psm1') -Global -ErrorAction Stop
  . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin Task.Package
  Import-Module (Join-Path $Script:PluginsRoot 'Plugins/WinGet.Publication/Libraries/WinGetPublicationBody.psm1') -Global -ErrorAction Stop
  Import-Module (Join-Path $Script:PluginsRoot 'Plugins/WinGet.Publication/Libraries/WinGetPublicationPolicy.psm1') -Global -ErrorAction Stop
  Import-Module (Join-Path $Script:PluginsRoot 'Plugins/WinGet.Publication/WinGet.Publication.psm1') -Global -ErrorAction Stop
  Import-Module (Join-Path $Script:PluginsRoot 'Plugins/WinGet.Publication/Libraries/WinGetPublicationIce.psm1') -Global -ErrorAction Stop
  Import-Module (Join-Path $Script:PluginsRoot 'Plugins/WinGet.Repository/Libraries/WinGet/WinGetGitHubRepo.psm1') -Global -ErrorAction Stop
}

Describe 'WinGet.Publication PullRequestBody configuration, hooks, Rune limits, and exact replay' -Tag Unit, Offline {
  It 'validates PullRequestBody settings and strict double-brace template grammar at activation' {
    { Assert-WinGetPublicationPolicy @{ PullRequestBody = 'bad' } } | Should -Throw '*must be a dictionary*'
    { Assert-WinGetPublicationPolicy @{ PullRequestBody = @{ UnknownKey = 1 } } } | Should -Throw "*Unknown PullRequestBody setting 'UnknownKey'*"
    { Assert-WinGetPublicationPolicy @{ PullRequestBody = @{ Keys = 'Template'; MaxLength = 99999 } } } | Should -Throw "*Unknown PullRequestBody setting 'Keys'*"
    { Assert-WinGetPublicationPolicy @{ PullRequestBody = @{ Template = 'By {{UnknownToken}}' } } } | Should -Throw "*invalid placeholder '{{UnknownToken}}'*"
    { Assert-WinGetPublicationPolicy @{ PullRequestBody = @{ Template = 'By {{Package-Version}}' } } } | Should -Throw "*invalid placeholder '{{Package-Version}}'*"
    { Assert-WinGetPublicationPolicy @{ PullRequestBody = @{ Template = 'By {{ Title }}' } } } | Should -Throw "*invalid placeholder '{{ Title }}'*"
    { Assert-WinGetPublicationPolicy @{ PullRequestBody = @{ Template = 'By {{}}' } } } | Should -Throw "*invalid placeholder '{{}}'*"
    { Assert-WinGetPublicationPolicy @{ PullRequestBody = @{ Template = 'Unmatched {{ open' } } } | Should -Throw '*unmatched double braces*'
    { Assert-WinGetPublicationPolicy @{ PullRequestBody = @{ ActionsTemplate = 'Bad {{InactiveToken}}' } } } | Should -Throw "*invalid placeholder '{{InactiveToken}}'*"
    { Assert-WinGetPublicationPolicy @{ PullRequestBody = @{ LocalTemplate = 'Bad }} stray' } } } | Should -Throw '*unmatched double braces*'
    { Assert-WinGetPublicationPolicy @{ PullRequestBody = @{ MaxLength = 64 } } } | Should -Throw '*between 128 and 65536*'
    { Assert-WinGetPublicationPolicy @{ PullRequestBody = @{ MaxLength = 70000 } } } | Should -Throw '*between 128 and 65536*'
    { Assert-WinGetPublicationPolicy @{ PullRequestBody = @{ OverflowBehavior = 'Silent' } } } | Should -Throw '*Truncate or Throw*'

    {
      Assert-WinGetPublicationPolicy @{
        PullRequestBody = @{
          Template         = 'Shipped {{PackageIdentifier}} {{PackageVersion}} (\{{literal\}}) via {{OriginOwner}}'
          ActionsTemplate  = 'Run {{RunNumber}}/{{RunId}} by {{RepositoryOwner}}'
          LocalTemplate    = 'Local by {{OriginOwner}}'
          MaxLength        = 4096
          OverflowBehavior = 'Throw'
          SectionSeparator = "`n---`n"
        }
      }
    } | Should -Not -Throw
  }

  It 'renders preset templates in a single pass, supports escaped braces, and allows empty Body end-to-end' {
    $Pub = [pscustomobject]@{
      Id     = 'pub-custom'
      Config = @{
        PullRequestBody = @{
          Template = 'Bot {{OriginOwner}} -> {{PackageIdentifier}} {{PackageVersion}} ({{SourceVersion}}) \{{kept\}} [{{Kind}}/{{ActionShape}}]'
        }
      }
    }
    $Body = Get-WinGetPublicationPullRequestBody `
      -Publication $Pub `
      -Writer @{ Owner = 'ContosoOrg' } `
      -Kind 'Primary' `
      -ActionShape 'Add' `
      -Identifier 'Contoso.App' `
      -Version '2.0.0' `
      -SourceVersion '{{OriginOwner}}' `
      -Title 'New version: Contoso.App version 2.0.0'

    $Body | Should -BeExactly 'Bot ContosoOrg -> Contoso.App 2.0.0 ({{OriginOwner}}) {{kept}} [Primary/Add]'

    # Adjacent literal single braces around a placeholder (e.g. '}{{Title}}}' or '{{{Title}}}') must validate and render cleanly.
    $PubBraces = [pscustomobject]@{ Id = 'pub-braces'; Config = @{ PullRequestBody = @{ Template = '}{{Title}}} and {{{PackageVersion}}}' } } }
    (Get-WinGetPublicationPullRequestBody -Publication $PubBraces -Writer @{ Owner = 'SpecterShell' } -Identifier 'Contoso.App' -Version '2.0.0' -Title 'New') | Should -BeExactly '}New} and {2.0.0}'

    # Empty template suppresses attribution and produces '' cleanly; New-WinGetGitHubPullRequest accepts [AllowEmptyString()] Body.
    $PubEmpty = [pscustomobject]@{ Id = 'pub-empty'; Config = @{ PullRequestBody = @{ Template = '' } } }
    (Get-WinGetPublicationPullRequestBody -Publication $PubEmpty -Writer @{ Owner = 'SpecterShell' } -Identifier 'Contoso.App' -Version '1.0.0') | Should -BeExactly ''
    $BodyParam = (Get-Command New-WinGetGitHubPullRequest).Parameters['Body']
    @($BodyParam.Attributes | Where-Object { $_ -is [System.Management.Automation.AllowEmptyStringAttribute] }).Count | Should -Be 1
  }

  It 'invokes Cordis winget:pull-request-body hooks in worker realm, enforces strict validation, and fails visibly when disposed' {
    $FakeRepo = [pscustomobject]@{}
    $FakeRepo | Add-Member ScriptMethod GetDescriptor { @{ Kind = 'GitHub'; Owner = 'Contoso'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } }
    $PubDef = New-WinGetManifestPublicationDefinition

    $Runtime = Start-DumplingsPluginRuntime -Plugin @(
      @{
        Id       = 'repo'
        Provides = @('winget.repository.read', 'winget.repository.write', 'winget.repository.pull-request')
        Apply    = {
          param($Context, $Config)
          $Context.Provide('winget.repository.read', $FakeRepo)
          $Context.Provide('winget.repository.write', $FakeRepo)
          $Context.Provide('winget.repository.pull-request', $FakeRepo)
        }
      }
      @{
        Id       = 'pub'
        Provides = $PubDef.Provides
        Requires = $PubDef.Requires
        Config   = @{
          Mode            = 'PullRequest'
          BaseRef         = 'master'
          PullRequestBody = @{ Template = 'Base attribution for {{PackageVersion}}' }
        }
        Bind     = @{ read = 'repo'; write = 'repo'; pullRequest = 'repo' }
        Apply    = $PubDef.Apply
      }
      @{
        Id    = 'contrib-a'
        Apply = {
          param($Context, $Config)
          $Context.On('winget:pull-request-body', {
              param($Payload)
              $Payload.Sections.Add([ordered]@{ Id = 'after-low'; Content = 'After low priority'; Priority = 20; Position = 'After' })
              $Payload.Sections.Add([ordered]@{ Id = 'before-top'; Content = "Header for $($Payload.PackageIdentifier)"; Priority = -10; Position = 'Before' })
            })
        }
      }
      @{
        Id    = 'contrib-b'
        Apply = {
          param($Context, $Config)
          $Context.On('winget:pull-request-body', {
              param($Payload)
              $Payload.Sections.Add([ordered]@{ Id = 'after-high'; Content = 'After high priority'; Priority = 5; Position = 'After' })
              $Payload.Sections.Add('Plain default section')
            })
        }
      }
    )
    $Publication = $Runtime.Resolve('winget.manifest.publication', 'pub')
    try {
      $Body = Get-WinGetPublicationPullRequestBody `
        -Publication $Publication `
        -Writer @{ Owner = 'Contoso' } `
        -Identifier 'Contoso.Hooked' `
        -Version '3.1.0' `
        -Title 'New version: Contoso.Hooked version 3.1.0'

      $Expected = @(
        'Header for Contoso.Hooked'
        'Base attribution for 3.1.0'
        'Plain default section'
        'After high priority'
        'After low priority'
      ) -join "`n`n"
      $Body | Should -BeExactly $Expected
    } finally {
      $Runtime.Dispose()
    }

    # Disposed publication runtime must fail visibly (never silently drop disclosures).
    { Get-WinGetPublicationPullRequestBody -Publication $Publication -Writer @{ Owner = 'Contoso' } -Identifier 'Contoso.Hooked' -Version '3.1.0' } | Should -Throw '*disposed*'

    # Strict contribution validation rejects non-bool Required and unknown keys.
    $BadReqPub = [pscustomobject]@{
      Id = 'pub-bad-sec'; Config = @{}; BodyContributors = @({ param($Ctx) $Ctx.Sections.Add(@{ Content = 'x'; Required = 'true' }) })
    }
    { Get-WinGetPublicationPullRequestBody -Publication $BadReqPub -Writer @{ Owner = 'Contoso' } -Identifier 'Contoso.Bad' -Version '1.0' } | Should -Throw '*Required must be a boolean*'
  }

  It 'counts Unicode scalar values (Runes) for GitHub 65536 limit, preserves required markers, and handles exact-fit truncation' {
    # 65,535 ASCII + '🥟' = 65,536 Unicode scalar values (UTF-16 Length = 65,537) must PASS 65,536 limit!
    $ExactGithubMax = ('a' * 65535) + '🥟'
    $ExactGithubMax.Length | Should -Be 65537
    (Get-WinGetRuneCount -Text $ExactGithubMax) | Should -Be 65536
    { Assert-WinGetPublicationPullRequestBodyLength -Body $ExactGithubMax } | Should -Not -Throw

    $OneOverGithubMax = ('a' * 65536) + '🥟'
    (Get-WinGetRuneCount -Text $OneOverGithubMax) | Should -Be 65537
    { Assert-WinGetPublicationPullRequestBodyLength -Body $OneOverGithubMax } | Should -Throw '*exceeds maximum allowed length (65536)*'

    $Warnings = [Collections.Generic.List[string]]::new()
    $Logger = { param($Msg, $Level) if ($Level -ceq 'Warning') { $Warnings.Add($Msg) } }

    $EmojiSpam = ('🥟' * 120)
    $PubTrunc = [pscustomobject]@{
      Id               = 'pub-trunc'
      Config           = @{
        PullRequestBody = @{
          Template         = 'Attr'
          MaxLength        = 320
          OverflowBehavior = 'Truncate'
        }
      }
      BodyContributors = @(
        {
          param($Ctx)
          $Ctx.Sections.Add([ordered]@{ Id = 'must-keep'; Content = 'Required note'; Priority = 1; Required = $true })
          $Ctx.Sections.Add([ordered]@{ Id = 'emoji-opt'; Content = $EmojiSpam; Priority = 2; Required = $false })
          $Ctx.Sections.Add([ordered]@{ Id = 'dropped-opt'; Content = 'Should be omitted'; Priority = 3; Required = $false })
        }
      )
    }
    $Ref = [pscustomobject]@{
      PullRequest    = @{ html_url = 'https://github.com/microsoft/winget-pkgs/pull/1' }
      PackageVersion = '1.0.0'
      HeadSha        = 'abcdef'
    }
    $TruncatedBody = Get-WinGetPublicationPullRequestBody `
      -Publication $PubTrunc `
      -Writer @{ Owner = 'SpecterShell' } `
      -Reference $Ref `
      -Kind 'IceMetadata' `
      -Identifier 'Contoso.Long' `
      -Version '1.0.0' `
      -Logger $Logger

    (Get-WinGetRuneCount -Text $TruncatedBody) | Should -BeLessOrEqual 320
    $TruncatedBody | Should -BeLike '<!-- dumplings:ice-metadata -->*'
    $TruncatedBody | Should -Match 'Required note'
    $TruncatedBody | Should -Match 'The referenced PR remains open\.'
    $TruncatedBody | Should -Match '\.\.\. \(truncated to fit 320-character PR body limit\)'
    $TruncatedBody | Should -Not -Match 'Should be omitted'
    $Warnings.Count | Should -Be 1
    for ($i = 0; $i -lt $TruncatedBody.Length; $i++) {
      if ([char]::IsHighSurrogate($TruncatedBody[$i])) {
        ($i + 1) | Should -BeLessThan $TruncatedBody.Length
        [char]::IsLowSurrogate($TruncatedBody[$i + 1]) | Should -BeTrue
      } elseif ([char]::IsLowSurrogate($TruncatedBody[$i])) {
        $i | Should -BeGreaterThan 0
        [char]::IsHighSurrogate($TruncatedBody[$i - 1]) | Should -BeTrue
      }
    }

    # Exact-fit required sections drop optional content cleanly and STILL log a warning!
    $WarningsExact = [Collections.Generic.List[string]]::new()
    $ExactReqPub = [pscustomobject]@{
      Id               = 'pub-exact'
      Config           = @{ PullRequestBody = @{ Template = ('R' * 128); MaxLength = 128; OverflowBehavior = 'Truncate' } }
      BodyContributors = @({ param($Ctx) $Ctx.Sections.Add([ordered]@{ Id = 'opt-1'; Content = 'Optional text'; Required = $false }) })
    }
    $ExactBody = Get-WinGetPublicationPullRequestBody -Publication $ExactReqPub -Writer @{ Owner = 'SpecterShell' } -Identifier 'Contoso.Exact' -Version '1.0.0' -Logger { param($m, $l) if ($l -ceq 'Warning') { $WarningsExact.Add($m) } }
    $ExactBody | Should -BeExactly ('R' * 128)
    $WarningsExact.Count | Should -Be 1
    $WarningsExact[0] | Should -Match 'opt-1'

    # Required sections exceeding MaxLength must throw even in Truncate mode.
    $PubReqOverflow = [pscustomobject]@{
      Id     = 'pub-req-ovf'
      Config = @{ PullRequestBody = @{ Template = ('A' * 150); MaxLength = 128; OverflowBehavior = 'Truncate' } }
    }
    { Get-WinGetPublicationPullRequestBody -Publication $PubReqOverflow -Writer @{ Owner = 'SpecterShell' } -Identifier 'Contoso.Req' -Version '1.0.0' } | Should -Throw '*Required pull request body sections*'

    # Throw mode throws immediately when optional sections overflow MaxLength.
    $PubThrow = [pscustomobject]@{
      Id               = 'pub-throw'
      Config           = @{ PullRequestBody = @{ Template = 'Attr'; MaxLength = 128; OverflowBehavior = 'Throw' } }
      BodyContributors = @({ param($Ctx) $Ctx.Sections.Add(('X' * 200)) })
    }
    { Get-WinGetPublicationPullRequestBody -Publication $PubThrow -Writer @{ Owner = 'SpecterShell' } -Identifier 'Contoso.Throw' -Version '1.0.0' } | Should -Throw '*exceeds configured MaxLength (128)*'
  }

  It 'persists and replays Attempt.Body verbatim on Ice follow-up PR retry without re-emitting contributors' {
    $SavedPref = $Global:DumplingsPreference
    try {
      $Global:DumplingsPreference = @{ EnableWrite = $true; EnableSubmit = $true; Dry = $false }
      $Calls = 0
      $ContribText = 'Ice disclosure v1'
      $Writer = [pscustomobject]@{
        Identity  = @{ Kind = 'GitHub'; RepositoryId = '123'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; ManifestPath = 'manifests' }
        CommitSha = 'b' * 40
        Branch    = $null
      }
      $Writer | Add-Member ScriptMethod GetIdentity { $this.Identity }
      $Writer | Add-Member ScriptMethod CreateBranchFromTarget { param($b, $s, $t, $r) $this.Branch = $b }
      $Writer | Add-Member ScriptMethod CreateBranch { param($b, $s) $this.Branch = $b }
      $Writer | Add-Member ScriptMethod GetHead { param($b) @{ Sha = $this.CommitSha } }
      $Writer | Add-Member ScriptMethod Commit { param($b, $s, $c) $this.CommitSha }
      $Writer | Add-Member ScriptMethod GetPlanCommit { param($b, $c) $this.CommitSha }

      $Pulls = [pscustomobject]@{
        Identity   = @{ Kind = 'GitHub'; RepositoryId = '456'; Owner = 'microsoft'; Repository = 'winget-pkgs'; ManifestPath = 'manifests' }
        FailOpen   = $true
        LastPlan   = $null
        Sha        = 'a' * 40
        Pr         = @{ number = 10; state = 'closed'; merged = $true; base = @{ ref = 'master'; repo = @{ id = '456' } }; head = @{ ref = 'orig'; sha = 'a' * 40; repo = @{ id = '123' } } }
        Documents  = @{
          Version   = "PackageIdentifier: Contoso.IceBody`nPackageVersion: 1.0`nManifestType: version`nManifestVersion: 1.12.0`n"
          Installer = "PackageIdentifier: Contoso.IceBody`nPackageVersion: 1.0`nManifestType: installer`nManifestVersion: 1.12.0`nInstallers:`n- Architecture: x64`n"
          Locale    = @{ 'en-US' = "PackageIdentifier: Contoso.IceBody`nPackageVersion: 1.0`nPackageLocale: en-US`nManifestType: defaultLocale`nManifestVersion: 1.12.0`n" }
        }
      }
      $Pulls | Add-Member ScriptMethod GetIdentity { $this.Identity }
      $Pulls | Add-Member ScriptMethod GetHead { param($r) @{ Sha = $this.Sha } }
      $Pulls | Add-Member ScriptMethod GetPullRequest { param($n) $this.Pr }
      $Pulls | Add-Member ScriptMethod ReadManifestsAt { param($p, $v, $s) @{ Status = 'Found'; Documents = $this.Documents } }
      $Pulls | Add-Member ScriptMethod OpenPullRequest {
        param($Plan)
        $this.LastPlan = $Plan
        if ($this.FailOpen) { throw 'Simulated Ice OpenPullRequest timeout' }
        @{ number = 222 }
      }

      $Pub = [pscustomobject]@{
        Id               = 'ice-pub'
        ManifestPath     = 'manifests'
        Config           = @{ Mode = 'PullRequest'; BaseRef = 'master'; ForkBaseRef = 'master'; PullRequestBody = @{ Template = 'Ice by {{OriginOwner}}' } }
        Writer           = $Writer
        PullRequest      = $Pulls
        BodyContributors = @({ param($Ctx) $Script:IceBodyCalls++; $Ctx.Sections.Add($Script:IceBodyText) })
      }
      $Script:IceBodyCalls = 0
      # Include U+0085 NEXT LINE to prove cold YAML reload preserves exact bytes via BodyBase64!
      $Script:IceBodyText = "Ice disclosure v1 a`u{0085}b"
      $Binding = Get-WinGetPublicationIceBinding -Publication $Pub
      $Dir = Join-Path $TestDrive ("ice-body-" + [guid]::NewGuid().ToString('N'))
      $null = New-Item -Path $Dir -ItemType Directory -Force
      Set-Content -LiteralPath (Join-Path $Dir 'Script.ps1') 'param($Context)'
      $Task = New-DumplingsPackageTaskContext -Properties @{
        Name     = 'Contoso.IceBody'
        Path     = $Dir
        Services = @{ publish = @($Pub) }
        Config   = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.IceBody' }
      }
      try {
        $Data = Get-DumplingsTaskData -Context $Task
        $IceReceipt = Get-WinGetPublicationIceBinding -Publication $Pub
        $IceReceipt.SnapshotId = 1L
        $IceReceipt.PackageIdentifier = 'Contoso.IceBody'
        $IceReceipt.PackageVersion = '1.0'
        $IceReceipt.SourceVersion = '1.0'
        $IceReceipt.ContentHash = 'f' * 64
        $IceReceipt.Status = 'Submitted'
        $IceReceipt.PullRequestNumber = 10
        $IceReceipt.Branch = 'orig'
        $Data['Publications'] = [ordered]@{ 'p1' = $IceReceipt }
        $Item = [ordered]@{
          SnapshotId = 1L
          Target     = [ordered]@{ PackageIdentifier = 'Contoso.IceBody'; PackageVersion = '1.0'; SourceVersion = '1.0'; PackageLocale = 'en-US'; PublicationBindings = @($Binding) }
          Values     = [ordered]@{ ReleaseNotes = 'Recovered notes' }
        }
        $Data['IceQueue'] = @($Item)
        Save-DumplingsTaskData -Context $Task
        # First attempt fails at OpenPullRequest, persisting State.Attempt.BodyBase64 to Data.yaml!
        (Submit-DumplingsPublicationIceMetadata -Context $Task -Item $Item -Values $Item.Values) | Should -BeExactly 'Pending'
        Save-DumplingsTaskData -Context $Task
        $Script:IceBodyCalls | Should -Be 1

        # Cold restart: reload Data.yaml from disk in a brand-new task context with mutated contributor!
        $Script:IceBodyText = 'Ice disclosure v2 CHANGED'
        $Pulls.FailOpen = $false
        $TaskReloaded = New-DumplingsPackageTaskContext -Properties @{
          Name     = 'Contoso.IceBody'
          Path     = $Dir
          Services = @{ publish = @($Pub) }
          Config   = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.IceBody' }
        }
        try {
          $ReloadedData = Get-DumplingsTaskData -Context $TaskReloaded
          $ReloadedItem = $ReloadedData['IceQueue'][0]
          (Submit-DumplingsPublicationIceMetadata -Context $TaskReloaded -Item $ReloadedItem -Values $ReloadedItem.Values) | Should -BeExactly 'Delivered'
          $Script:IceBodyCalls | Should -Be 1
          $Pulls.LastPlan.Body | Should -BeLike '<!-- dumplings:ice-metadata -->*'
          $Pulls.LastPlan.Body | Should -Match 'Ice by SpecterShell'
          $Pulls.LastPlan.Body.Contains("Ice disclosure v1 a`u{0085}b") | Should -BeTrue
          $Pulls.LastPlan.Body | Should -Not -Match 'v2 CHANGED'
        } finally {
          $TaskReloaded.ArtifactOwner.Dispose()
        }

        # Verify Ice truncation writes a Warning directly into $Task.Logs and legacy missing-Body attempts do NOT invoke hooks!
        $PubTruncIce = [pscustomobject]@{
          Id               = 'ice-pub-trunc'
          ManifestPath     = 'manifests'
          Config           = @{ Mode = 'PullRequest'; BaseRef = 'master'; ForkBaseRef = 'master'; PullRequestBody = @{ Template = 'IceAttr'; MaxLength = 128; OverflowBehavior = 'Truncate' } }
          Writer           = $Writer
          PullRequest      = $Pulls
          BodyContributors = @({ param($Ctx) $Script:IceTruncHookCount++; $Ctx.Sections.Add([ordered]@{ Id = 'ice-opt'; Content = ('Z' * 200); Required = $false }) })
        }
        $Script:IceTruncHookCount = 0
        $DirT = Join-Path $TestDrive ("ice-trunc-log-" + [guid]::NewGuid().ToString('N'))
        $null = New-Item -Path $DirT -ItemType Directory -Force
        Set-Content -LiteralPath (Join-Path $DirT 'Script.ps1') 'param($Context)'
        $TaskT = New-DumplingsPackageTaskContext -Properties @{
          Name = 'Contoso.IceBody'; Path = $DirT; Services = @{ publish = @($PubTruncIce) }
          Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.IceBody' }
        }
        try {
          $BindingT = Get-WinGetPublicationIceBinding -Publication $PubTruncIce
          $DataT = Get-DumplingsTaskData -Context $TaskT
          $RecT = Get-WinGetPublicationIceBinding -Publication $PubTruncIce
          $RecT.SnapshotId = 1L; $RecT.PackageIdentifier = 'Contoso.IceBody'; $RecT.PackageVersion = '1.0'; $RecT.SourceVersion = '1.0'
          $RecT.ContentHash = 'f' * 64; $RecT.Status = 'Submitted'; $RecT.PullRequestNumber = 10; $RecT.Branch = 'orig'
          $DataT['Publications'] = [ordered]@{ 'p1' = $RecT }
          Save-DumplingsTaskData -Context $TaskT
          $ItemT = [ordered]@{
            SnapshotId = 1L
            Target     = [ordered]@{ PackageIdentifier = 'Contoso.IceBody'; PackageVersion = '1.0'; SourceVersion = '1.0'; PackageLocale = 'en-US'; PublicationBindings = @($BindingT) }
            Values     = [ordered]@{ ReleaseNotes = 'Recovered notes' }
          }
          (Submit-DumplingsPublicationIceMetadata -Context $TaskT -Item $ItemT -Values $ItemT.Values) | Should -BeExactly 'Delivered'
          $Script:IceTruncHookCount | Should -Be 1
          @($TaskT.Logs | Where-Object { $_ -like '*truncated/omitted optional section(s): ice-opt*' }).Count | Should -BeGreaterThan 0

          # Legacy Attempt without Body/BodyBase64 must use hook-free fallback (0 hook invocations)!
          $Script:IceTruncHookCount = 0
          $ItemLegacy = [ordered]@{
            SnapshotId          = 1L
            Target              = [ordered]@{ PackageIdentifier = 'Contoso.IceBody'; PackageVersion = '1.0'; SourceVersion = '1.0'; PackageLocale = 'en-US'; PublicationBindings = @($BindingT) }
            Values              = [ordered]@{ ReleaseNotes = 'Recovered notes' }
            PublicationDelivery = [ordered]@{
              (InModuleScope WinGetPublicationIce -Parameters @{ B = $BindingT } { Get-PublicationIceBindingKey $B }) = [ordered]@{
                Status          = 'Pending'
                DeliveredFields = @()
                Attempt         = [ordered]@{ BaseSha = ('a' * 40); Fields = @('ReleaseNotes') }
              }
            }
          }
          (Submit-DumplingsPublicationIceMetadata -Context $TaskT -Item $ItemLegacy -Values $ItemLegacy.Values) | Should -BeExactly 'Delivered'
          $Script:IceTruncHookCount | Should -Be 0
        } finally { $TaskT.ArtifactOwner.Dispose() }
      } finally {
        $Task.ArtifactOwner.Dispose()
      }
    } finally {
      $Global:DumplingsPreference = $SavedPref
    }
  }

  It 'replays saved empty and contributor-composed bodies verbatim on normal resume and skips hooks for Commit mode and matched primary' {
    $SavedPref = $Global:DumplingsPreference
    $SavedSession = $Global:DumplingsSessionStorage
    try {
      $Global:DumplingsPreference = @{ EnableWrite = $true; EnableSubmit = $true; Dry = $false }
      $Global:DumplingsSessionStorage = @{ ClaimNamespaces = [Collections.Concurrent.ConcurrentDictionary[string, Collections.Concurrent.ConcurrentDictionary[string, string]]]::new([StringComparer]::Ordinal) }

      $OpenedBodies = [Collections.Generic.List[string]]::new()
      $HookCalls = [Collections.Generic.List[string]]::new()
      $Script:ResumeContribText = 'Original contributor v1'

      $WriterId = @{ Kind = 'GitHub'; RepositoryId = 2001; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' }
      $DestId = @{ Kind = 'GitHub'; RepositoryId = 1001; Owner = 'microsoft'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' }
      $Writer = [pscustomobject]@{}
      $Writer | Add-Member ScriptMethod GetDescriptor { $WriterId }.GetNewClosure()
      $Writer | Add-Member ScriptMethod GetIdentity { $WriterId }.GetNewClosure()
      $Writer | Add-Member ScriptMethod GetHead { param($r) if ($r -ceq 'mp-1.0.0') { return @{ Sha = '8' * 40 } }; @{ Sha = '1' * 40 } }
      $Writer | Add-Member ScriptMethod CreateBranch { param($b, $s) }
      $Writer | Add-Member ScriptMethod CreateBranchFromTarget { param($b, $s, $t, $r) }
      $Writer | Add-Member ScriptMethod FastForward { param($r, $u, $s, $ub) 'Skipped' }
      $Writer | Add-Member ScriptMethod Commit { param($b, $s, $c) '2' * 40 }
      $Writer | Add-Member ScriptMethod GetPlanCommit { param($b, $c) '2' * 40 }

      $Target = [pscustomobject]@{ FailOpen = $false }
      $Target | Add-Member ScriptMethod GetDescriptor { $DestId }.GetNewClosure()
      $Target | Add-Member ScriptMethod GetIdentity { $DestId }.GetNewClosure()
      $Target | Add-Member ScriptMethod GetHead { param($r) @{ Sha = '1' * 40 } }
      $Target | Add-Member ScriptMethod GetAuthenticatedUser { @{ login = 'SpecterShell' } }
      $Target | Add-Member ScriptMethod FindPackagePullRequests { param($p, $v, $l) @() }
      $Target | Add-Member ScriptMethod FindPullRequests { param($o, $b, $base) @() }
      $Target | Add-Member ScriptMethod IsPlanApplied { param($r, $c) $false }
      $Target | Add-Member ScriptMethod OpenPullRequest {
        param($Plan)
        if ($this.FailOpen) { throw 'Simulated OpenPullRequest error' }
        $OpenedBodies.Add([string]$Plan.Body)
        @{ number = 300 + $OpenedBodies.Count; html_url = 'https://github.com/microsoft/winget-pkgs/pull/301'; state = 'open'; merged = $false }
      }.GetNewClosure()

      $Pub = [pscustomobject]@{
        Id               = 'pub-resume-body'
        Config           = @{ Mode = 'PullRequest'; BaseRef = 'master'; PullRequestBody = @{ Template = 'Attr {{PackageVersion}}' } }
        Writer           = $Writer
        PullRequest      = $Target
        BodyContributors = @({
            param($Ctx)
            $HookCalls.Add("$($Ctx.Kind):$($Ctx.PackageVersion)")
            $Ctx.Sections.Add($Script:ResumeContribText)
          }.GetNewClosure())
      }

      # 1. Resume saved plan with intentionally empty Body '' AND saved contributor body verbatim (zero hook calls!).
      $Dir = Join-Path $TestDrive ("resume-body-" + [guid]::NewGuid().ToString('N'))
      $null = New-Item -Path $Dir -ItemType Directory -Force
      Set-Content -LiteralPath (Join-Path $Dir 'Script.ps1') 'param($Context)'
      $Task = New-DumplingsPackageTaskContext -Properties @{
        Name     = 'Contoso.ResumeBody'
        Path     = $Dir
        Services = @{ publish = @($Pub) }
        Config   = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.ResumeBody' }
      }
      try {
        $Binding = Get-WinGetPublicationBinding -Publication $Pub
        $Data = Get-DumplingsTaskData -Context $Task
        $Data['PendingPublicationPlans'] = [ordered]@{
          'plan-empty' = [ordered]@{
            PlanKey = 'plan-empty'; SnapshotId = 1L; PackageIdentifier = 'Contoso.ResumeBody'; PackageVersion = '1.0.0'
            SourceVersion = '1.0.0'; TargetBinding = $Binding
            Actions = @([ordered]@{
                ActionIndex = 0; Kind = 'BranchAction'; Shape = 'Add'; TargetVersion = '1.0.0'; Branch = 'b-empty'
                BaseSha = '1' * 40; Commit = '2' * 40; Message = 'New version: Contoso.ResumeBody version 1.0.0'
                Body = ''; Additions = [ordered]@{}; Deletions = @(); ContentHash = 'c1'; PlanHash = 'p1'; Status = 'AwaitingPullRequest'
              })
          }
          'plan-saved' = [ordered]@{
            PlanKey = 'plan-saved'; SnapshotId = 2L; PackageIdentifier = 'Contoso.ResumeBody'; PackageVersion = '2.0.0'
            SourceVersion = '2.0.0'; TargetBinding = $Binding
            Actions = @([ordered]@{
                ActionIndex = 0; Kind = 'BranchAction'; Shape = 'Add'; TargetVersion = '2.0.0'; Branch = 'b-saved'
                BaseSha = '1' * 40; Commit = '2' * 40; Message = 'New version: Contoso.ResumeBody version 2.0.0'
                BodyBase64 = (ConvertTo-WinGetPublicationBodyBase64 -Body "Attr 2.0.0`n`nOriginal a`u{0085}b")
                Additions = [ordered]@{}; Deletions = @(); ContentHash = 'c2'; PlanHash = 'p2'; Status = 'AwaitingPullRequest'
              })
          }
          'plan-legacy-nobody' = [ordered]@{
            PlanKey = 'plan-legacy-nobody'; SnapshotId = 3L; PackageIdentifier = 'Contoso.ResumeBody'; PackageVersion = '3.0.0'
            SourceVersion = '3.0.0'; TargetBinding = $Binding
            Actions = @([ordered]@{
                ActionIndex = 0; Kind = 'BranchAction'; Shape = 'Add'; TargetVersion = '3.0.0'; Branch = 'b-legacy'
                BaseSha = '1' * 40; Commit = '2' * 40; Message = 'New version: Contoso.ResumeBody version 3.0.0'
                Additions = [ordered]@{}; Deletions = @(); ContentHash = 'c3'; PlanHash = 'p3'; Status = 'AwaitingPullRequest'
              })
          }
        }
        Save-DumplingsTaskData -Context $Task
        # Cold restart from disk with mutated contributor: all three plans invoke ZERO hooks and preserve exact U+0085 bytes!
        $Script:ResumeContribText = 'MUTATED contributor v2'
        $TaskCold = New-DumplingsPackageTaskContext -Properties @{
          Name = 'Contoso.ResumeBody'; Path = $Dir; Services = @{ publish = @($Pub) }
          Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.ResumeBody' }
        }
        try {
          Resume-DumplingsTaskPublicationPlan -Context $TaskCold
          $HookCalls.Count | Should -Be 0
          $OpenedBodies.Count | Should -Be 3
          $OpenedBodies[0] | Should -BeExactly ''
          $OpenedBodies[1] | Should -BeExactly "Attr 2.0.0`n`nOriginal a`u{0085}b"
          $OpenedBodies[2] | Should -BeExactly 'Attr 3.0.0'
        } finally { $TaskCold.ArtifactOwner.Dispose() }
      } finally { $Task.ArtifactOwner.Dispose() }

      # 2. Commit-mode publication invokes ZERO PR body hooks!
      $CommitHookCalls = 0
      $CommitWriter = [pscustomobject]@{}
      $CommitWriter | Add-Member ScriptMethod GetDescriptor { $WriterId }.GetNewClosure()
      $CommitWriter | Add-Member ScriptMethod GetIdentity { $WriterId }.GetNewClosure()
      $CommitWriter | Add-Member ScriptMethod GetHead { param($r) @{ Sha = '1' * 40 } }
      $CommitWriter | Add-Member ScriptMethod Commit { param($b, $s, $c) '3' * 40 }
      $CommitWriter | Add-Member ScriptMethod GetVersions { param($p, $o) @{ Status = 'Found'; Versions = @('1.0.0') } }
      $CommitWriter | Add-Member ScriptMethod ReadManifests {
        param($p, $v, $s)
        @{
          Status    = 'Found'
          Documents = @{
            Version   = "PackageIdentifier: $p`nPackageVersion: $v`nDefaultLocale: en-US`nManifestType: version`nManifestVersion: 1.10.0`n"
            Installer = "PackageIdentifier: $p`nPackageVersion: $v`nInstallers:`n- Architecture: x64`n  InstallerType: inno`n  InstallerUrl: https://example.test/1.exe`n  InstallerSha256: $('A' * 64)`nManifestType: installer`nManifestVersion: 1.10.0`n"
            Locale    = @{ 'en-US' = "PackageIdentifier: $p`nPackageVersion: $v`nPackageLocale: en-US`nPublisher: Example`nPackageName: Example`nLicense: MIT`nShortDescription: Example`nManifestType: defaultLocale`nManifestVersion: 1.10.0`n" }
          }
        }
      }
      $CommitPub = [pscustomobject]@{
        Id               = 'pub-commit-nohook'
        Config           = @{ Mode = 'Commit'; Branch = 'master'; RemoveLastVersion = $false }
        Reader           = $CommitWriter
        Writer           = $CommitWriter
        PullRequest      = $null
        BodyContributors = @({ param($Ctx) $Script:CommitHookCount++ })
      }
      $Script:CommitHookCount = 0
      $DirC = Join-Path $TestDrive ("commit-nohook-" + [guid]::NewGuid().ToString('N'))
      $null = New-Item -Path $DirC -ItemType Directory -Force
      Set-Content -LiteralPath (Join-Path $DirC 'Script.ps1') 'param($Context)'
      $TaskC = New-DumplingsPackageTaskContext -Properties @{
        Name     = 'Contoso.CommitNoHook'
        Path     = $DirC
        Services = @{ publish = @($CommitPub) }
        Config   = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.CommitNoHook'; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
      }
      try {
        $TaskC.SnapshotId = 1L
        $TaskC.CurrentState = [ordered]@{ Version = '2.0.0'; ReleaseTime = [datetimeoffset]'2026-12-17T00:00:00Z'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/2.exe'; InstallerSha256 = ('B' * 64) }); Locale = @() }
        $ResC = Invoke-WinGetManifestPublication -Publication $CommitPub -Task $TaskC -SkipInstallerAnalysis
        $ResC.Status | Should -BeExactly 'Committed'
        $Script:CommitHookCount | Should -Be 0
      } finally { $TaskC.ArtifactOwner.Dispose() }

      # 3. Matched primary self-PR with a standalone rollback removal invokes hooks ONLY for the Removal action (Version = 2.0.0)!
      $Script:MatchedPrimaryHookCalls = [Collections.Generic.List[string]]::new()
      $MpDir = Join-Path $TestDrive ("matched-primary-" + [guid]::NewGuid().ToString('N'))
      $null = New-Item -Path $MpDir -ItemType Directory -Force
      Set-Content -LiteralPath (Join-Path $MpDir 'Script.ps1') 'param($Context)'
      $MpPfx1 = Get-WinGetGitHubPackagePath -PackageIdentifier 'Contoso.MpRem' -PackageVersion '1.0.0' -RootPath 'manifests'
      $MpPfx2 = Get-WinGetGitHubPackagePath -PackageIdentifier 'Contoso.MpRem' -PackageVersion '2.0.0' -RootPath 'manifests'
      $MpVerYaml = "PackageIdentifier: Contoso.MpRem`nPackageVersion: 1.0.0`nDefaultLocale: en-US`nManifestType: version`nManifestVersion: 1.10.0`n"
      $MpInstYaml = "PackageIdentifier: Contoso.MpRem`nPackageVersion: 1.0.0`nInstallers:`n- Architecture: x64`n  InstallerType: inno`n  InstallerUrl: https://example.test/1-new.exe`n  InstallerSha256: $('B' * 64)`nReleaseDate: 2026-12-17`nManifestType: installer`nManifestVersion: 1.10.0`n"
      $MpLocYaml = "PackageIdentifier: Contoso.MpRem`nPackageVersion: 1.0.0`nPackageLocale: en-US`nPublisher: Example`nPackageName: Example`nLicense: MIT`nShortDescription: Example`nManifestType: defaultLocale`nManifestVersion: 1.10.0`n"
      $MpDocs = @{ Version = $MpVerYaml; Installer = $MpInstYaml; Locale = @{ 'en-US' = $MpLocYaml } }
      $MpPr = [pscustomobject]@{
        number = 888; html_url = 'https://github.com/microsoft/winget-pkgs/pull/888'; state = 'open'; merged = $false; draft = $false
        title = 'Update: Contoso.MpRem version 1.0.0'; user = @{ login = 'SpecterShell' }
        head = @{ ref = 'mp-1.0.0'; sha = '8' * 40; repo = @{ id = 2001 } }
        base = @{ ref = 'master'; sha = '1' * 40; repo = @{ id = 1001 } }
        Files = @(
          [pscustomobject]@{ filename = "$MpPfx1/Contoso.MpRem.yaml"; status = 'modified' }
          [pscustomobject]@{ filename = "$MpPfx1/Contoso.MpRem.installer.yaml"; status = 'modified' }
          [pscustomobject]@{ filename = "$MpPfx1/Contoso.MpRem.locale.en-US.yaml"; status = 'modified' }
        )
      }
      $MpReader = [pscustomobject]@{}
      $MpReader | Add-Member ScriptMethod GetDescriptor { $WriterId }.GetNewClosure()
      $MpReader | Add-Member ScriptMethod GetVersions { param($p, $o) @{ Status = 'Found'; Versions = @('1.0.0', '2.0.0') } }
      $MpReader | Add-Member ScriptMethod ReadManifests {
        param($p, $v, $s)
        @{
          Status    = 'Found'
          Documents = @{
            Version   = "PackageIdentifier: $p`nPackageVersion: $v`nDefaultLocale: en-US`nManifestType: version`nManifestVersion: 1.10.0`n"
            Installer = "PackageIdentifier: $p`nPackageVersion: $v`nInstallers:`n- Architecture: x64`n  InstallerType: inno`n  InstallerUrl: https://example.test/$v.exe`n  InstallerSha256: $('A' * 64)`nManifestType: installer`nManifestVersion: 1.10.0`n"
            Locale    = @{ 'en-US' = "PackageIdentifier: $p`nPackageVersion: $v`nPackageLocale: en-US`nPublisher: Example`nPackageName: Example`nLicense: MIT`nShortDescription: Example`nManifestType: defaultLocale`nManifestVersion: 1.10.0`n" }
          }
        }
      }
      $MpTarget = [pscustomobject]@{ Opened = [Collections.Generic.List[object]]::new() }
      $MpTarget | Add-Member ScriptMethod GetDescriptor { $DestId }.GetNewClosure()
      $MpTarget | Add-Member ScriptMethod GetIdentity { $DestId }.GetNewClosure()
      $MpTarget | Add-Member ScriptMethod GetHead { param($r) @{ Sha = '1' * 40 } }
      $MpTarget | Add-Member ScriptMethod GetAuthenticatedUser { @{ login = 'SpecterShell' } }
      $MpTarget | Add-Member ScriptMethod FindPackagePullRequests { param($p, $v, $l) @($MpPr) }.GetNewClosure()
      $MpTarget | Add-Member ScriptMethod GetPullRequest { param($n) $MpPr }.GetNewClosure()
      $MpTarget | Add-Member ScriptMethod GetPullRequestFiles { param($n) $MpPr.Files }.GetNewClosure()
      $MpTarget | Add-Member ScriptMethod ReadPullRequestManifests { param($n, $p, $v) @{ Status = 'Found'; Documents = $Script:MpExactDocs; Provenance = @{ HeadSha = '8' * 40 } } }
      $MpTarget | Add-Member ScriptMethod ReadVersionFiles { param($p, $v, $s) @("$MpPfx2/Contoso.MpRem.yaml", "$MpPfx2/Contoso.MpRem.installer.yaml", "$MpPfx2/Contoso.MpRem.locale.en-US.yaml") }.GetNewClosure()
      $MpTarget | Add-Member ScriptMethod FindPullRequests { param($o, $b, $base) @() }
      $MpTarget | Add-Member ScriptMethod IsPlanApplied { param($r, $c) $false }
      $MpTarget | Add-Member ScriptMethod OpenPullRequest { param($Plan) $this.Opened.Add($Plan); @{ number = 889; html_url = 'https://github.com/microsoft/winget-pkgs/pull/889'; state = 'open'; merged = $false } }
      $MpPub = [pscustomobject]@{
        Id               = 'pub-mp-rem'
        Config           = @{ Mode = 'PullRequest'; BaseRef = 'master'; ForkBaseRef = 'master'; RemoveLastVersion = $false; PullRequestBody = @{ Template = 'Rem {{Kind}} {{PackageVersion}}' } }
        Reader           = $MpReader
        Writer           = $Writer
        PullRequest      = $MpTarget
        BodyContributors = @({ param($Ctx) $Script:MatchedPrimaryHookCalls.Add("$($Ctx.Kind):$($Ctx.PackageVersion)"); $Ctx.Sections.Add("Note $($Ctx.PackageVersion)") })
      }
      $MpTask = New-DumplingsPackageTaskContext -Properties @{
        Name = 'Contoso.MpRem'; Path = $MpDir; Services = @{ publish = @($MpPub) }
        Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.MpRem'; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
      }
      try {
        $MpTask.SnapshotId = 1L
        $MpTask.CurrentState = [ordered]@{ Version = '1.0.0'; ReleaseTime = [datetimeoffset]'2026-12-17T00:00:00Z'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/1-new.exe'; InstallerSha256 = ('B' * 64) }); Locale = @() }
        # First capture exact serialized YAML via Dry so the fake PR matches byte-for-byte.
        $Script:MpExactDocs = $MpDocs
        $DryMp = Invoke-WinGetManifestPublication -Publication $MpPub -Task $MpTask -SkipInstallerAnalysis -Dry
        $Script:MpExactDocs = $DryMp.Content
        $Global:DumplingsSessionStorage.ClaimNamespaces.Clear()
        $ResMp = Invoke-WinGetManifestPublication -Publication $MpPub -Task $MpTask -SkipInstallerAnalysis
        $ResMp.Status | Should -BeExactly 'ExistingPullRequest'
        $Script:MatchedPrimaryHookCalls.Count | Should -Be 1
        $Script:MatchedPrimaryHookCalls[0] | Should -BeExactly 'Removal:2.0.0'
        $MpTarget.Opened.Count | Should -Be 1
        $MpTarget.Opened[0].Body | Should -BeExactly "Rem Removal 2.0.0`n`nNote 2.0.0"
      } finally { $MpTask.ArtifactOwner.Dispose() }

      # 4. Legacy body-less plan pins computed fallback BodyBase64 BEFORE first OpenPullRequest so changing GITHUB_RUN_NUMBER replays Run 100 verbatim!
      $SavedGha = $Env:GITHUB_ACTIONS; $SavedRunNum = $Env:GITHUB_RUN_NUMBER; $SavedRunId = $Env:GITHUB_RUN_ID; $SavedRepoOwner = $Env:GITHUB_REPOSITORY_OWNER
      try {
        $Env:GITHUB_ACTIONS = 'true'; $Env:GITHUB_REPOSITORY_OWNER = 'SpecterShell'; $Env:GITHUB_RUN_NUMBER = '100'; $Env:GITHUB_RUN_ID = '9001'
        $DirLeg = Join-Path $TestDrive ("legacy-pin-" + [guid]::NewGuid().ToString('N'))
        $null = New-Item -Path $DirLeg -ItemType Directory -Force
        Set-Content -LiteralPath (Join-Path $DirLeg 'Script.ps1') 'param($Context)'
        $LegBodies = [Collections.Generic.List[string]]::new()
        $LegTarget = [pscustomobject]@{ FailOnce = $true }
        $LegTarget | Add-Member ScriptMethod GetDescriptor { $DestId }.GetNewClosure()
        $LegTarget | Add-Member ScriptMethod GetIdentity { $DestId }.GetNewClosure()
        $LegTarget | Add-Member ScriptMethod GetHead { param($r) @{ Sha = '1' * 40 } }
        $LegTarget | Add-Member ScriptMethod GetAuthenticatedUser { @{ login = 'SpecterShell' } }
        $LegTarget | Add-Member ScriptMethod FindPackagePullRequests { param($p, $v, $l) @() }
        $LegTarget | Add-Member ScriptMethod FindPullRequests { param($o, $b, $base) @() }
        $LegTarget | Add-Member ScriptMethod IsPlanApplied { param($r, $c) $false }
        $LegTarget | Add-Member ScriptMethod OpenPullRequest {
          param($Plan)
          $LegBodies.Add([string]$Plan.Body)
          if ($this.FailOnce) { $this.FailOnce = $false; throw 'Simulated transient legacy open failure' }
          @{ number = 990; html_url = 'https://github.com/microsoft/winget-pkgs/pull/990'; state = 'open'; merged = $false }
        }.GetNewClosure()
        $LegPub = [pscustomobject]@{
          Id = 'pub-leg-pin'; Config = @{ Mode = 'PullRequest'; BaseRef = 'master'; ForkBaseRef = 'master'; PullRequestBody = @{ ActionsTemplate = 'Run {{RunNumber}}' } }
          Writer = $Writer; PullRequest = $LegTarget
        }
        $TaskLeg1 = New-DumplingsPackageTaskContext -Properties @{
          Name = 'Contoso.LegPin'; Path = $DirLeg; Services = @{ publish = @($LegPub) }
          Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.LegPin' }
        }
        try {
          $DataLeg = Get-DumplingsTaskData -Context $TaskLeg1
          $DataLeg['PendingPublicationPlans'] = [ordered]@{
            'leg-1' = [ordered]@{
              PlanKey = 'leg-1'; SnapshotId = 1L; PackageIdentifier = 'Contoso.LegPin'; PackageVersion = '1.0.0'
              SourceVersion = '1.0.0'; TargetBinding = (Get-WinGetPublicationBinding -Publication $LegPub)
              Actions = @([ordered]@{
                  ActionIndex = 0; Kind = 'BranchAction'; Shape = 'Add'; TargetVersion = '1.0.0'; Branch = 'b-leg'
                  BaseSha = '1' * 40; Commit = '2' * 40; Message = 'New version: Contoso.LegPin version 1.0.0'
                  Additions = [ordered]@{}; Deletions = @(); ContentHash = 'c1'; PlanHash = 'p1'; Status = 'AwaitingPullRequest'
                })
            }
          }
          Save-DumplingsTaskData -Context $TaskLeg1
          $Global:DumplingsSessionStorage.ClaimNamespaces.Clear()
          Resume-DumplingsTaskPublicationPlan -Context $TaskLeg1
          $LegBodies.Count | Should -Be 1
          $LegBodies[0] | Should -BeExactly 'Run 100'
        } finally { $TaskLeg1.ArtifactOwner.Dispose() }

        # Next workflow run (101) reloads Data.yaml from disk and MUST replay pinned 'Run 100' verbatim!
        $Env:GITHUB_RUN_NUMBER = '101'
        $Global:DumplingsSessionStorage.ClaimNamespaces.Clear()
        $TaskLeg2 = New-DumplingsPackageTaskContext -Properties @{
          Name = 'Contoso.LegPin'; Path = $DirLeg; Services = @{ publish = @($LegPub) }
          Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.LegPin' }
        }
        try {
          Resume-DumplingsTaskPublicationPlan -Context $TaskLeg2
          $LegBodies.Count | Should -Be 2
          $LegBodies[1] | Should -BeExactly 'Run 100'
        } finally { $TaskLeg2.ArtifactOwner.Dispose() }
      } finally {
        if ($null -eq $SavedGha) { Remove-Item Env:\GITHUB_ACTIONS -ErrorAction Ignore } else { $Env:GITHUB_ACTIONS = $SavedGha }
        if ($null -eq $SavedRunNum) { Remove-Item Env:\GITHUB_RUN_NUMBER -ErrorAction Ignore } else { $Env:GITHUB_RUN_NUMBER = $SavedRunNum }
        if ($null -eq $SavedRunId) { Remove-Item Env:\GITHUB_RUN_ID -ErrorAction Ignore } else { $Env:GITHUB_RUN_ID = $SavedRunId }
        if ($null -eq $SavedRepoOwner) { Remove-Item Env:\GITHUB_REPOSITORY_OWNER -ErrorAction Ignore } else { $Env:GITHUB_REPOSITORY_OWNER = $SavedRepoOwner }
      }
    } finally {
      $Global:DumplingsPreference = $SavedPref
      $Global:DumplingsSessionStorage = $SavedSession
    }
  }

  It 'supports managed create-time sections, omits oversized optional managed sections whole, and merges/preserves winget-pkgs trailing bot metadata' {
    # 1. Create-time Managed = $true requires explicit Id, rejects duplicate Id, and omits optional managed section whole when MaxLength cuts inside its end marker.
    $PubNoId = [pscustomobject]@{
      Id = 'pub-managed-noid'; Config = @{}; BodyContributors = @({ param($Ctx) $Ctx.Sections.Add([ordered]@{ Content = 'Body'; Managed = $true }) })
    }
    { Get-WinGetPublicationPullRequestBody -Publication $PubNoId -Writer @{ Owner = 'SpecterShell' } -Identifier 'Contoso.App' -Version '1.0.0' } | Should -Throw '*require an explicit Id*'

    $PubDup = [pscustomobject]@{
      Id = 'pub-managed-dup'; Config = @{}; BodyContributors = @({
          param($Ctx)
          $Ctx.Sections.Add([ordered]@{ Id = 'dup-id'; Content = 'One'; Managed = $true })
          $Ctx.Sections.Add([ordered]@{ Id = 'dup-id'; Content = 'Two'; Managed = $true })
        })
    }
    { Get-WinGetPublicationPullRequestBody -Publication $PubDup -Writer @{ Owner = 'SpecterShell' } -Identifier 'Contoso.App' -Version '1.0.0' } | Should -Throw "*Duplicate managed PR body section Id 'dup-id'*"

    # Limit cuts directly through the closing marker of an optional managed section -> must omit whole, leaving a clean body that later merges cleanly!
    $Warnings = [Collections.Generic.List[string]]::new()
    $BaseAttr = 'B' * 50
    $OptManagedText = 'M' * 40
    # Full body with markers would be 50 + 2 + len(start=36) + 1 + 40 + 1 + len(end=34) = 164; set MaxLength = 150 (cuts through end marker!)
    $PubCut = [pscustomobject]@{
      Id               = 'pub-managed-cut'
      Config           = @{ PullRequestBody = @{ Template = $BaseAttr; MaxLength = 150; OverflowBehavior = 'Truncate' } }
      BodyContributors = @({
          param($Ctx)
          $Ctx.Sections.Add([ordered]@{ Id = 'opt-managed'; Content = $OptManagedText; Managed = $true; Required = $false })
        })
    }
    $CutBody = Get-WinGetPublicationPullRequestBody -Publication $PubCut -Writer @{ Owner = 'SpecterShell' } -Identifier 'Contoso.App' -Version '1.0.0' -Logger { param($m, $l) if ($l -ceq 'Warning') { $Warnings.Add($m) } }
    $CutBody | Should -BeExactly $BaseAttr
    $CutBody | Should -Not -Match 'dumplings:section:'
    $Warnings.Count | Should -Be 1
    $MergedAfterCut = Merge-WinGetPublicationPullRequestBodySection -CurrentBody $CutBody -SectionId 'opt-managed' -Content 'Short note'
    $MergedAfterCut | Should -Match '<!-- dumplings:section:opt-managed:start -->'
    $MergedAfterCut | Should -Match '<!-- dumplings:section:opt-managed:end -->'

    # 2. Trailing winget-pkgs CodeFlow footer & non-Dumplings HTML comments are preserved verbatim at the tail.
    $CodeFlowBody = "Automated by [🥟 SpecterShell/Dumplings](https://github.com/SpecterShell/Dumplings) in workflow run [#26251](https://github.com/SpecterShell/Dumplings/actions/runs/51028536204).`n ###### Microsoft Reviewers: [Open in CodeFlow](https://microsoft.github.io/open-pr/?codeflow=https://github.com/microsoft/winget-pkgs/pull/514177)"
    $Inserted = Merge-WinGetPublicationPullRequestBodySection -CurrentBody $CodeFlowBody -SectionId 'foo.bar' -Content 'First note'
    $ExpectedInserted = "Automated by [🥟 SpecterShell/Dumplings](https://github.com/SpecterShell/Dumplings) in workflow run [#26251](https://github.com/SpecterShell/Dumplings/actions/runs/51028536204).`n`n<!-- dumplings:section:foo.bar:start -->`nFirst note`n<!-- dumplings:section:foo.bar:end -->`n ###### Microsoft Reviewers: [Open in CodeFlow](https://microsoft.github.io/open-pr/?codeflow=https://github.com/microsoft/winget-pkgs/pull/514177)"
    $Inserted | Should -BeExactly $ExpectedInserted

    # Literal '.' in section ID must not match 'fooxbar', and in-place replacement preserves footer byte-for-byte.
    $WithSibling = Merge-WinGetPublicationPullRequestBodySection -CurrentBody $Inserted -SectionId 'fooxbar' -Content 'Sibling note'
    $WithSibling | Should -Match 'First note'
    $WithSibling | Should -Match 'Sibling note'
    $UpdatedFooDot = Merge-WinGetPublicationPullRequestBodySection -CurrentBody $WithSibling -SectionId 'foo.bar' -Content 'Updated note'
    $UpdatedFooDot | Should -Match 'Updated note'
    $UpdatedFooDot | Should -Match 'Sibling note'
    $UpdatedFooDot.EndsWith("`n ###### Microsoft Reviewers: [Open in CodeFlow](https://microsoft.github.io/open-pr/?codeflow=https://github.com/microsoft/winget-pkgs/pull/514177)", [StringComparison]::Ordinal) | Should -BeTrue

    # Removing a managed section cleans up cleanly without disturbing footer or sibling section,
    # and consumes a custom SectionSeparator without leaving orphan rules behind.
    $RemovedFooDot = Merge-WinGetPublicationPullRequestBodySection -CurrentBody $UpdatedFooDot -SectionId 'foo.bar' -Content ''
    $RemovedFooDot | Should -Not -Match 'dumplings:section:foo\.bar'
    $RemovedFooDot | Should -Match 'Sibling note'
    $RemovedFooDot.EndsWith("`n ###### Microsoft Reviewers: [Open in CodeFlow](https://microsoft.github.io/open-pr/?codeflow=https://github.com/microsoft/winget-pkgs/pull/514177)", [StringComparison]::Ordinal) | Should -BeTrue
    $AddedHr = Merge-WinGetPublicationPullRequestBodySection -CurrentBody 'Original' -SectionId 'hr-sec' -Content 'Body' -SectionSeparator "`n---`n"
    $RemovedHr = Merge-WinGetPublicationPullRequestBodySection -CurrentBody $AddedHr -SectionId 'hr-sec' -Content '' -SectionSeparator "`n---`n"
    $RemovedHr | Should -BeExactly 'Original'

    # Explicit Position = 'End' places content after footer; 'Start' places at top; non-Dumplings trailing HTML comment is preserved on default BeforeTrailingMetadata.
    $AtEnd = Merge-WinGetPublicationPullRequestBodySection -CurrentBody $CodeFlowBody -SectionId 'tail-note' -Content 'After footer' -Position 'End'
    $AtEnd | Should -BeLike "*<!-- dumplings:section:tail-note:end -->"
    $WithHtmlComment = "Main text`n`n<!-- winget-bot:state=ok -->"
    $BeforeComment = Merge-WinGetPublicationPullRequestBodySection -CurrentBody $WithHtmlComment -SectionId 'info' -Content 'Middle'
    $BeforeComment | Should -BeExactly "Main text`n`n<!-- dumplings:section:info:start -->`nMiddle`n<!-- dumplings:section:info:end -->`n`n<!-- winget-bot:state=ok -->"

    # Strict grammar rejects trailing LF in ID, reserved markers in content, and nested/overlapping/unmatched markers in existing body.
    { Merge-WinGetPublicationPullRequestBodySection -CurrentBody 'Base' -SectionId "bad`n" -Content 'x' } | Should -Throw '*must match*'
    { Merge-WinGetPublicationPullRequestBodySection -CurrentBody 'Base' -SectionId 'ok' -Content '<!-- dumplings:section:evil:end -->' } | Should -Throw '*reserved Dumplings section markers*'
    $NestedBody = "<!-- dumplings:section:a:start -->`n<!-- dumplings:section:b:start -->`nhi`n<!-- dumplings:section:b:end -->`n<!-- dumplings:section:a:end -->"
    { Merge-WinGetPublicationPullRequestBodySection -CurrentBody $NestedBody -SectionId 'a' -Content 'new' } | Should -Throw '*nested or overlapping*'
  }

  It 'exposes Update-WinGetPublicationPullRequestBody, Publication.UpdatePullRequestBody, and winget:pull-request-published with strict token handling' {
    $FakeRepo = [pscustomobject]@{
      PrBody     = "Automated by Dumplings.`n ###### Microsoft Reviewers: [Open in CodeFlow](https://microsoft.github.io/open-pr/?codeflow=https://github.com/microsoft/winget-pkgs/pull/77)"
      GetCount   = 0
      PatchCount = 0
    }
    $FakeRepo | Add-Member ScriptMethod GetDescriptor { @{ Kind = 'GitHub'; Owner = 'microsoft'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } }
    $FakeRepo | Add-Member ScriptMethod UpdatePullRequestBody {
      param($Number, $Transform)
      $this.GetCount++
      $Next = & $Transform $this.PrBody @{ number = $Number; body = $this.PrBody; state = 'open' }
      if ($Next -cne $this.PrBody) {
        $this.PatchCount++
        $this.PrBody = $Next
      }
      @{ number = $Number; body = $this.PrBody; state = 'open' }
    }

    $PubDef = New-WinGetManifestPublicationDefinition
    $Runtime = Start-DumplingsPluginRuntime -Plugin @(
      @{
        Id       = 'repo'
        Provides = @('winget.repository.read', 'winget.repository.write', 'winget.repository.pull-request')
        Apply    = {
          param($Context, $Config)
          $Context.Provide('winget.repository.read', $FakeRepo)
          $Context.Provide('winget.repository.write', $FakeRepo)
          $Context.Provide('winget.repository.pull-request', $FakeRepo)
        }
      }
      @{
        Id       = 'pub'
        Provides = $PubDef.Provides
        Requires = $PubDef.Requires
        Config   = @{ Mode = 'PullRequest'; BaseRef = 'master' }
        Bind     = @{ read = 'repo'; write = 'repo'; pullRequest = 'repo' }
        Apply    = $PubDef.Apply
      }
    )
    try {
      $Pub = $Runtime.Resolve('winget.manifest.publication', 'pub')
      $Res1 = $Pub.UpdatePullRequestBody(77, 'plugin-note', 'Added by plugin')
      $Res1.Updated | Should -BeTrue
      $FakeRepo.GetCount | Should -Be 1
      $FakeRepo.PatchCount | Should -Be 1
      $FakeRepo.PrBody | Should -Match 'Added by plugin'
      $FakeRepo.PrBody.EndsWith("`n ###### Microsoft Reviewers: [Open in CodeFlow](https://microsoft.github.io/open-pr/?codeflow=https://github.com/microsoft/winget-pkgs/pull/77)", [StringComparison]::Ordinal) | Should -BeTrue

      # Repeat same update -> Updated=$false, no second PATCH.
      $Res2 = Update-WinGetPublicationPullRequestBody -Publication $Pub -PullRequestNumber 77 -SectionId 'plugin-note' -Content 'Added by plugin'
      $Res2.Updated | Should -BeFalse
      $FakeRepo.PatchCount | Should -Be 1

      # Explicit empty/null ExpectedAuthor and empty/unsupported token MUST fail closed (never dispatch unguarded).
      { Update-WinGetPublicationPullRequestBody -Publication $Pub -PullRequestNumber 77 -SectionId 'plugin-note' -Content 'Other' -ExpectedAuthor '' } | Should -Throw '*author login*'
      { Update-WinGetPublicationPullRequestBody -Publication $Pub -PullRequestNumber 77 -SectionId 'plugin-note' -Content 'Other' -ExpectedAuthor $null } | Should -Throw '*author login*'
      $EmptyTok = [securestring]::new()
      $RealTok = ConvertTo-SecureString 'tok-123' -AsPlainText -Force
      try {
        { Update-WinGetPublicationPullRequestBody -Publication $Pub -PullRequestNumber 77 -SectionId 'plugin-note' -Content 'Other' -Token $EmptyTok } | Should -Throw '*nonempty SecureString*'
        { Update-WinGetPublicationPullRequestBody -Publication $Pub -PullRequestNumber 77 -SectionId 'plugin-note' -Content 'Other' -Token $RealTok } | Should -Throw '*explicit token*'
      } finally {
        $EmptyTok.Dispose()
        $RealTok.Dispose()
      }
    } finally { $Runtime.Dispose() }
  }

  It 'uses Rollback title only for AddAndRemove downgrades, preserves Add version for pure Add, and recognizes Rollback in title satisfaction' {
    $PubMod = Get-Module WinGet.Publication
    & $PubMod {
      Get-WinGetPublicationTitle -Identifier 'Contoso.App' -Version '1.5.0' -PublishedVersions @('1.0.0', '2.0.0') -ActionShape 'AddAndRemove' |
        Should -BeExactly 'Rollback: Contoso.App version 1.5.0'
      Get-WinGetPublicationTitle -Identifier 'Contoso.App' -Version '1.5.0' -PublishedVersions @('1.0.0', '2.0.0') -ActionShape 'Add' |
        Should -BeExactly 'Add version: Contoso.App version 1.5.0'
      Get-WinGetPublicationTitle -Identifier 'Contoso.App' -Version '3.0.0' -PublishedVersions @('1.0.0', '2.0.0') -ActionShape 'AddAndRemove' |
        Should -BeExactly 'New version: Contoso.App version 3.0.0'
      Get-WinGetPublicationTitle -Identifier 'Contoso.App' -Version '1.0.0' -PublishedVersions @('1.0.0', '2.0.0') -ActionShape 'Update' |
        Should -BeExactly 'Update: Contoso.App version 1.0.0'
      Get-WinGetPublicationTitle -Identifier 'Contoso.App' -Version '1.5.0' -PublishedVersions @('1.0.0', '2.0.0') -ActionShape 'AddAndRemove' -SourceVersion '1.5' -HasRealVersion |
        Should -BeExactly 'Rollback: Contoso.App version 1.5.0 (1.5)'
      Get-WinGetPublicationTitle -Identifier 'Contoso.App' -Version '1.5.0' -PublishedVersions @('1.0.0', '2.0.0') -ActionShape 'AddAndRemove' -OverrideCommitType 'Custom' |
        Should -BeExactly 'Custom: Contoso.App version 1.5.0'
      Test-WinGetPullRequestTitleSatisfied -LiveTitle 'Rollback: Contoso.App version 1.5.0' -ExpectedTitle 'Contoso.App version 1.5.0' -Identifier 'Contoso.App' -Version '1.5.0' |
        Should -BeTrue

      # Single-action rollback must NOT be classified as multi-action under StrictMode v3.
      & {
        Set-StrictMode -Version 3
        $SinglePlan = [ordered]@{ IsRollback = $true; Actions = @([ordered]@{ ActionIndex = 0; Shape = 'AddAndRemove'; Status = 'Submitted'; PullRequestNumber = 1 }) }
        $FakePrPub = [pscustomobject]@{ Config = @{ Mode = 'PullRequest' } }
        Test-WinGetPendingPlanNeedsRollbackCrossLink -Publication $FakePrPub -PendingPlan $SinglePlan | Should -BeFalse
      }
    }
  }

  It 'cross-links multi-PR rollbacks while preserving CodeFlow footers, emits winget:pull-request-published after save, and recovers linking after interruption' {
    $SavedPref = $Global:DumplingsPreference
    $SavedSession = $Global:DumplingsSessionStorage
    try {
      $Global:DumplingsPreference = @{ EnableWrite = $true; EnableSubmit = $true; Dry = $false }
      $Global:DumplingsSessionStorage = @{ ClaimNamespaces = [Collections.Concurrent.ConcurrentDictionary[string, Collections.Concurrent.ConcurrentDictionary[string, string]]]::new([StringComparer]::Ordinal) }

      $WriterId = @{ Kind = 'GitHub'; RepositoryId = '2001'; Owner = 'SpecterShell'; Repository = 'winget-pkgs'; ManifestPath = 'manifests' }
      $DestId = @{ Kind = 'GitHub'; RepositoryId = '1001'; Owner = 'microsoft'; Repository = 'winget-pkgs'; ManifestPath = 'manifests' }
      $Script:HookEvents = [Collections.Generic.List[object]]::new()

      $MakeDocs = {
        param([string]$Id, [string]$Ver, [string]$Url)
        @{
          Version   = "PackageIdentifier: $Id`nPackageVersion: $Ver`nDefaultLocale: en-US`nManifestType: version`nManifestVersion: 1.12.0`n"
          Installer = "PackageIdentifier: $Id`nPackageVersion: $Ver`nInstallerType: exe`nInstallers:`n- Architecture: x64`n  InstallerUrl: $Url`n  InstallerSha256: $('A' * 64)`nManifestType: installer`nManifestVersion: 1.12.0`n"
          Locale    = @{ 'en-US' = "PackageIdentifier: $Id`nPackageVersion: $Ver`nPackageLocale: en-US`nPublisher: Contoso`nPackageName: RollbackApp`nLicense: MIT`nShortDescription: Sample`nManifestType: defaultLocale`nManifestVersion: 1.12.0`n" }
        }
      }

      # 1. Normal multi-PR rollback: published 1.0.0, 2.0.0, 3.0.0 -> target 1.5.0 produces AddAndRemove (Rollback 1.5.0, removes 3.0.0) + Remove 2.0.0.
      $State1 = @{
        NextPr   = 600
        Pulls    = @{}
        GetCount = @{}
        Versions = @{
          '1.0.0' = & $MakeDocs 'Contoso.MultiRb' '1.0.0' 'https://example.test/1.exe'
          '2.0.0' = & $MakeDocs 'Contoso.MultiRb' '2.0.0' 'https://example.test/2.exe'
          '3.0.0' = & $MakeDocs 'Contoso.MultiRb' '3.0.0' 'https://example.test/3.exe'
        }
      }
      $Writer1 = [pscustomobject]@{}
      $Writer1 | Add-Member ScriptMethod GetDescriptor { $WriterId }.GetNewClosure()
      $Writer1 | Add-Member ScriptMethod GetIdentity { $WriterId }.GetNewClosure()
      $Writer1 | Add-Member ScriptMethod FastForward { param($r, $t, $s, $b) 'UpToDate' }
      $Writer1 | Add-Member ScriptMethod CreateBranchFromTarget { param($b, $s, $t, $r) }
      $Writer1 | Add-Member ScriptMethod CreateBranch { param($b, $s) }
      $Writer1 | Add-Member ScriptMethod Commit { param($b, $s, $c) 'c' * 40 }
      $Writer1 | Add-Member ScriptMethod GetPlanCommit { param($b, $c) 'c' * 40 }

      $Target1 = [pscustomobject]@{}
      $Target1 | Add-Member ScriptMethod GetDescriptor { $DestId }.GetNewClosure()
      $Target1 | Add-Member ScriptMethod GetIdentity { $DestId }.GetNewClosure()
      $Target1 | Add-Member ScriptMethod GetHead { param($r) @{ Sha = '1' * 40 } }
      $Target1 | Add-Member ScriptMethod GetAuthenticatedUser { @{ login = 'SpecterShell' } }
      $Target1 | Add-Member ScriptMethod FindPackagePullRequests { param($p, $v, $l) @() }
      $Target1 | Add-Member ScriptMethod FindPullRequests { param($o, $b, $base) @() }
      $Target1 | Add-Member ScriptMethod IsPlanApplied { param($r, $c) $false }
      $Target1 | Add-Member ScriptMethod GetVersions { param($p) @{ Status = 'Found'; Versions = [string[]]@($State1.Versions.Keys) } }.GetNewClosure()
      $Target1 | Add-Member ScriptMethod GetVersionsAt { param($p, $rev) @{ Status = 'Found'; Versions = [string[]]@($State1.Versions.Keys) } }.GetNewClosure()
      $Target1 | Add-Member ScriptMethod ReadManifests { param($p, $v) @{ Status = 'Found'; Documents = $State1.Versions[$v] } }.GetNewClosure()
      $Target1 | Add-Member ScriptMethod ReadManifestsAt { param($p, $v, $rev) @{ Status = 'Found'; Documents = $State1.Versions[$v] } }.GetNewClosure()
      $Target1 | Add-Member ScriptMethod ReadVersionFiles {
        param($p, $v, $rev)
        if (-not $State1.Versions.ContainsKey($v)) { return , [string[]]@() }
        $Pfx = Get-WinGetGitHubPackagePath -PackageIdentifier $p -PackageVersion $v -RootPath 'manifests'
        return , [string[]]@("$Pfx/$p.yaml", "$Pfx/$p.installer.yaml", "$Pfx/$p.locale.en-US.yaml")
      }.GetNewClosure()
      $Target1 | Add-Member ScriptMethod OpenPullRequest {
        param($Plan)
        $State1.NextPr++
        $N = $State1.NextPr
        # Simulate winget-pkgs CodeFlow bot immediately appending its footer after PR creation!
        $PrObj = [pscustomobject]@{
          number   = $N
          html_url = "https://github.com/microsoft/winget-pkgs/pull/$N"
          title    = [string]$Plan.Title
          body     = [string]$Plan.Body + "`n ###### Microsoft Reviewers: [Open in CodeFlow](https://microsoft.github.io/open-pr/?codeflow=https://github.com/microsoft/winget-pkgs/pull/$N)"
          state    = 'open'
          draft    = $false
          merged   = $false
          user     = @{ login = 'SpecterShell' }
          head     = @{ ref = [string]$Plan.HeadBranch; sha = [string]$Plan.HeadSha; repo = @{ id = 2001 } }
          base     = @{ ref = [string]$Plan.BaseRef; sha = '1' * 40; repo = @{ id = 1001 } }
        }
        $State1.Pulls[$N] = $PrObj
        return $PrObj
      }.GetNewClosure()
      $Target1 | Add-Member ScriptMethod UpdatePullRequestBody {
        param($Number, $Transform)
        $State1.GetCount[$Number] = ($State1.GetCount[$Number] ?? 0) + 1
        $Pr = $State1.Pulls[$Number]
        $Next = & $Transform ([string]$Pr.body) $Pr
        $Pr.body = $Next
        return $Pr
      }.GetNewClosure()

      $PubDef = New-WinGetManifestPublicationDefinition
      $Runtime1 = Start-DumplingsPluginRuntime -Plugin @(
        @{
          Id       = 'repo1'
          Provides = @('winget.repository.read', 'winget.repository.write', 'winget.repository.pull-request')
          Apply    = {
            param($Context, $Config)
            $Context.Provide('winget.repository.read', $Target1)
            $Context.Provide('winget.repository.write', $Writer1)
            $Context.Provide('winget.repository.pull-request', $Target1)
          }.GetNewClosure()
        }
        @{
          Id       = 'pub1'
          Provides = $PubDef.Provides
          Requires = $PubDef.Requires
          Config   = @{ Mode = 'PullRequest'; BaseRef = 'master'; ForkBaseRef = 'master'; MaxRollbackRemovalPullRequests = 2 }
          Bind     = @{ read = 'repo1'; write = 'repo1'; pullRequest = 'repo1' }
          Apply    = $PubDef.Apply
        }
        @{
          Id    = 'hook-observer'
          Apply = {
            param($Context, $Config)
            $Context.On('winget:pull-request-published', {
                param($Payload)
                $Script:HookEvents.Add([pscustomobject]@{ Pr = $Payload.PullRequestNumber; Kind = $Payload.Kind; Title = $Payload.Title })
              })
          }
        }
      )
      $Dir1 = Join-Path $TestDrive ("rb-multi-" + [guid]::NewGuid().ToString('N'))
      $null = New-Item -Path $Dir1 -ItemType Directory -Force
      Set-Content -LiteralPath (Join-Path $Dir1 'Script.ps1') 'param($Context)'
      try {
        $Pub1 = $Runtime1.Resolve('winget.manifest.publication', 'pub1')
        $Task1 = New-DumplingsPackageTaskContext -Properties @{
          Name = 'Contoso.MultiRb'; Path = $Dir1; Services = @{ publish = @($Pub1) }
          Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.MultiRb'; StateFormat = 2; WinGetInstallerAcquisitionPolicy = 'CachedOnly' }
        }
        try {
          $Task1.SnapshotId = 1L
          $Task1.CurrentState = [ordered]@{ Version = '1.5.0'; ReleaseTime = [datetimeoffset]'2026-12-25T00:00:00Z'; Installer = @([ordered]@{ Architecture = 'x64'; InstallerUrl = 'https://example.test/1.5.exe'; InstallerSha256 = ('B' * 64) }); Locale = @() }
          $Receipt1 = Invoke-WinGetManifestPublication -Publication $Pub1 -Task $Task1 -SkipInstallerAnalysis
          $Receipt1.Status | Should -BeExactly 'Submitted'
          $Receipt1.PullRequestNumber | Should -Be 601
          $Receipt1.PullRequestTitle | Should -BeExactly 'Rollback: Contoso.MultiRb version 1.5.0'
          $Receipt1.RemovalReceipts.Count | Should -Be 1
          $Receipt1.RemovalReceipts[0].PullRequestNumber | Should -Be 602
          $Receipt1.RemovalReceipts[0].PullRequestTitle | Should -BeExactly 'Remove version: Contoso.MultiRb version 2.0.0'

          # Hook observed both published PRs.
          @($Script:HookEvents | ForEach-Object { $_.Pr }) | Should -Be @(601, 602)

          # Both PRs are cross-linked with rollback explanation AND preserve their CodeFlow footers at the tail with 1 GET each!
          $State1.GetCount[601] | Should -Be 1
          $State1.GetCount[602] | Should -Be 1
          $Body601 = $State1.Pulls[601].body
          $Body602 = $State1.Pulls[602].body
          $Body601 | Should -Match '<!-- dumplings:section:rollback-context:start -->'
          $Body601 | Should -Match '#601 — Rollback: Contoso\.MultiRb version 1\.5\.0 \(adds `1\.5\.0`, removes `3\.0\.0`\) \*\(this PR\)\*'
          $Body601 | Should -Match '#602 — Remove version: Contoso\.MultiRb version 2\.0\.0 \(removes `2\.0\.0`\)'
          $Body601.EndsWith("`n ###### Microsoft Reviewers: [Open in CodeFlow](https://microsoft.github.io/open-pr/?codeflow=https://github.com/microsoft/winget-pkgs/pull/601)", [StringComparison]::Ordinal) | Should -BeTrue

          $Body602 | Should -Match '<!-- dumplings:section:rollback-context:start -->'
          $Body602 | Should -Match '#601 — Rollback: Contoso\.MultiRb version 1\.5\.0'
          $Body602 | Should -Match '#602 — Remove version: Contoso\.MultiRb version 2\.0\.0 \(removes `2\.0\.0`\) \*\(this PR\)\*'
          $Body602.EndsWith("`n ###### Microsoft Reviewers: [Open in CodeFlow](https://microsoft.github.io/open-pr/?codeflow=https://github.com/microsoft/winget-pkgs/pull/602)", [StringComparison]::Ordinal) | Should -BeTrue

          # Pending plan is cleaned up after cross-linking completes.
          $Data1 = Get-DumplingsTaskData -Context $Task1
          $Data1['PendingPublicationPlans'].Count | Should -Be 0
        } finally { $Task1.ArtifactOwner.Dispose() }
      } finally { $Runtime1.Dispose() }

      # 2. Decisive recovery interruption test: two submitted PRs (#701, #702) + one Prepared removal (#2) whose upstream files are already gone.
      # Interrupt right after the third action settles to Unchanged -> persisted plan MUST retain all 3 settled actions!
      # Then resume -> MUST cross-link #701 and #702 without opening any new PR, then delete the pending plan.
      $Dir2 = Join-Path $TestDrive ("rb-recover-" + [guid]::NewGuid().ToString('N'))
      $null = New-Item -Path $Dir2 -ItemType Directory -Force
      Set-Content -LiteralPath (Join-Path $Dir2 'Script.ps1') 'param($Context)'
      $State2 = @{
        OpenCalls   = 0
        AbortOnLink = $true
        Pulls       = @{
          701 = [pscustomobject]@{ number = 701; state = 'open'; draft = $false; merged = $false; body = "Base 701`n ###### Microsoft Reviewers: [Open in CodeFlow](https://microsoft.github.io/open-pr/?codeflow=https://github.com/microsoft/winget-pkgs/pull/701)"; user = @{ login = 'SpecterShell' }; head = @{ ref = 'b1'; sha = 'a' * 40; repo = @{ id = 2001 } }; base = @{ ref = 'master'; sha = '1' * 40; repo = @{ id = 1001 } } }
          702 = [pscustomobject]@{ number = 702; state = 'open'; draft = $false; merged = $false; body = "Base 702`n ###### Microsoft Reviewers: [Open in CodeFlow](https://microsoft.github.io/open-pr/?codeflow=https://github.com/microsoft/winget-pkgs/pull/702)"; user = @{ login = 'SpecterShell' }; head = @{ ref = 'b2'; sha = 'b' * 40; repo = @{ id = 2001 } }; base = @{ ref = 'master'; sha = '1' * 40; repo = @{ id = 1001 } } }
        }
      }
      $Target2 = [pscustomobject]@{}
      $Target2 | Add-Member ScriptMethod GetDescriptor { $DestId }.GetNewClosure()
      $Target2 | Add-Member ScriptMethod GetIdentity { $DestId }.GetNewClosure()
      $Target2 | Add-Member ScriptMethod GetHead { param($r) @{ Sha = '1' * 40 } }
      $Target2 | Add-Member ScriptMethod GetAuthenticatedUser { @{ login = 'SpecterShell' } }
      $Target2 | Add-Member ScriptMethod FindPackagePullRequests { param($p, $v, $l) @() }
      $Target2 | Add-Member ScriptMethod FindPullRequests { param($o, $b, $base) @() }
      $Target2 | Add-Member ScriptMethod ReadVersionFiles { param($p, $v, $rev) , [string[]]@() }
      $Target2 | Add-Member ScriptMethod OpenPullRequest { param($Plan) $State2.OpenCalls++; throw 'Must not reopen PRs' }.GetNewClosure()
      $Target2 | Add-Member ScriptMethod UpdatePullRequestBody {
        param($Number, $Transform)
        if ($State2.AbortOnLink -and $Number -eq 702) { throw 'HTTP 503 Service Unavailable' }
        $Pr = $State2.Pulls[$Number]
        $Pr.body = & $Transform ([string]$Pr.body) $Pr
        return $Pr
      }.GetNewClosure()

      $Pub2 = [pscustomobject]@{
        Id = 'pub-rb-rec'; Config = @{ Mode = 'PullRequest'; BaseRef = 'master'; ForkBaseRef = 'master' }
        Writer = $Writer1; PullRequest = $Target2
      }
      $Task2A = New-DumplingsPackageTaskContext -Properties @{
        Name = 'Contoso.RbRec'; Path = $Dir2; Services = @{ publish = @($Pub2) }
        Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.RbRec'; StateFormat = 2 }
      }
      try {
        $Data2 = Get-DumplingsTaskData -Context $Task2A
        $Data2['PendingPublicationPlans'] = [ordered]@{
          'rb-rec-1' = [ordered]@{
            PlanKey                 = 'rb-rec-1'
            SnapshotId              = 1L
            PackageIdentifier       = 'Contoso.RbRec'
            PackageVersion          = '1.0.0'
            SourceVersion           = '1.0.0'
            IsRollback              = $true
            LatestPublishedVersion  = '3.0.0'
            HigherPublishedVersions = @('3.0.0', '2.0.0', '1.5.0')
            TargetBinding           = (Get-WinGetPublicationBinding -Publication $Pub2)
            Actions                 = @(
              [ordered]@{ ActionIndex = 0; Kind = 'BranchAction'; Shape = 'Update'; TargetVersion = '1.0.0'; Branch = 'b1'; BaseSha = '1' * 40; Commit = 'a' * 40; Message = 'Update: Contoso.RbRec version 1.0.0'; Additions = [ordered]@{}; Deletions = @(); ContentHash = 'c1'; PlanHash = 'p1'; Status = 'Submitted'; PullRequestNumber = 701; PullRequestUrl = 'https://github.com/microsoft/winget-pkgs/pull/701' }
              [ordered]@{ ActionIndex = 1; Kind = 'BranchAction'; Shape = 'Remove'; RemoveVersion = '3.0.0'; Branch = 'b2'; BaseSha = '1' * 40; Commit = 'b' * 40; Message = 'Remove version: Contoso.RbRec version 3.0.0'; Additions = [ordered]@{}; Deletions = @('manifests/c/Contoso/RbRec/3.0.0/Contoso.RbRec.yaml'); ContentHash = ''; PlanHash = 'p2'; Status = 'Submitted'; PullRequestNumber = 702; PullRequestUrl = 'https://github.com/microsoft/winget-pkgs/pull/702' }
              [ordered]@{ ActionIndex = 2; Kind = 'BranchAction'; Shape = 'Remove'; RemoveVersion = '2.0.0'; Branch = 'b3'; BaseSha = '1' * 40; Commit = $null; Message = 'Remove version: Contoso.RbRec version 2.0.0'; Additions = [ordered]@{}; Deletions = @('manifests/c/Contoso/RbRec/2.0.0/Contoso.RbRec.yaml'); ContentHash = ''; PlanHash = 'p3'; Status = 'Prepared' }
            )
          }
        }
        Save-DumplingsTaskData -Context $Task2A

        # Action #2 settles to Unchanged; #701 links cleanly while #702 hits transient HTTP 503 -> plan MUST stay persisted with all 3 settled actions and CrossLinkAttempts = 1!
        $Global:DumplingsSessionStorage.ClaimNamespaces.Clear()
        Resume-DumplingsTaskPublicationPlan -Context $Task2A
        $SavedAfterTransient = (Get-DumplingsTaskData -Context $Task2A)['PendingPublicationPlans']['rb-rec-1']
        $SavedAfterTransient | Should -Not -BeNullOrEmpty
        @($SavedAfterTransient['Actions'] | ForEach-Object { $_['Status'] }) | Should -Be @('Submitted', 'Submitted', 'Unchanged')
        $SavedAfterTransient['CrossLinkAttempts'] | Should -Be 1
        $State2.Pulls[701].body | Should -Match '#702 — Remove version: Contoso\.RbRec version 3\.0\.0'
        $State2.Pulls[702].body | Should -Not -Match 'rollback-context'
      } finally { $Task2A.ArtifactOwner.Dispose() }

      # Reload fresh from disk (with all 3 actions now persisted as settled) and resume cleanly -> must link #701 and #702, zero OpenPullRequest calls, then remove plan!
      $State2.AbortOnLink = $false
      $Global:DumplingsSessionStorage.ClaimNamespaces.Clear()
      $Task2B = New-DumplingsPackageTaskContext -Properties @{
        Name = 'Contoso.RbRec'; Path = $Dir2; Services = @{ publish = @($Pub2) }
        Config = [ordered]@{ Type = 'PackageTask'; WinGetIdentifier = 'Contoso.RbRec'; StateFormat = 2 }
      }
      try {
        Resume-DumplingsTaskPublicationPlan -Context $Task2B
        $State2.OpenCalls | Should -Be 0
        $State2.Pulls[701].body | Should -Match '#702 — Remove version: Contoso\.RbRec version 3\.0\.0'
        $State2.Pulls[701].body.EndsWith("`n ###### Microsoft Reviewers: [Open in CodeFlow](https://microsoft.github.io/open-pr/?codeflow=https://github.com/microsoft/winget-pkgs/pull/701)", [StringComparison]::Ordinal) | Should -BeTrue
        $State2.Pulls[702].body | Should -Match '#701 — Update: Contoso\.RbRec version 1\.0\.0'
        $State2.Pulls[702].body.EndsWith("`n ###### Microsoft Reviewers: [Open in CodeFlow](https://microsoft.github.io/open-pr/?codeflow=https://github.com/microsoft/winget-pkgs/pull/702)", [StringComparison]::Ordinal) | Should -BeTrue
        $Data2After = Get-DumplingsTaskData -Context $Task2B
        $Data2After['PendingPublicationPlans'].Count | Should -Be 0
      } finally { $Task2B.ArtifactOwner.Dispose() }
    } finally {
      $Global:DumplingsPreference = $SavedPref
      $Global:DumplingsSessionStorage = $SavedSession
    }
  }
}
