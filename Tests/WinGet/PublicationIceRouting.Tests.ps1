# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin Task.Package
  if (!(Get-Command Get-WinGetPublicationBinding -ErrorAction Ignore)) {
    Import-Module (Join-Path $PSScriptRoot '../../Plugins/WinGet.Publication/WinGet.Publication.psm1') -Global
  }
  if (!(Get-Command Submit-DumplingsPublicationIceMetadata -ErrorAction Ignore)) {
    Import-Module (Join-Path $PSScriptRoot '../../Plugins/WinGet.Publication/Libraries/WinGetPublicationIce.psm1') -Global
  }
  Import-Module (Join-Path $PSScriptRoot '../../Plugins/WinGet.Repository.GitHub/WinGet.Repository.GitHub.psm1') -Global -ErrorAction Stop
  $SavedPreference = $Global:DumplingsPreference

  function New-IceRoutingRepository {
    param ([long]$Id)

    $Repo = [pscustomobject]@{
      Identity  = @{ Kind = 'GitHub'; RepositoryId = $Id; Owner = "owner$Id"; Repository = 'packages'; ManifestPath = 'fonts' }
      Calls = [Collections.Generic.List[object]]::new(); Sha = 'a' * 40; TopicHead = $null; CommitSha = 'b' * 40
      Failure = $null; LostPrResponse = $false; AdvancePrHead = $false; LastPlan = $null; Pr = $null
      Documents = @{
        Version   = "PackageIdentifier: Example.Task`nPackageVersion: 2.7`nManifestType: version`nManifestVersion: 1.12.0`n"
        Installer = "PackageIdentifier: Example.Task`nPackageVersion: 2.7`nManifestType: installer`nManifestVersion: 1.12.0`nInstallers:`n- Architecture: x64`n"
        Locale    = @{ 'en-US' = "# preserved`r`nPackageIdentifier: Example.Task`r`nPackageVersion: 2.7`r`nPackageLocale: en-US`r`nManifestType: defaultLocale`r`nManifestVersion: 1.12.0`r`n" }
      }
    }
    $Repo | Add-Member ScriptMethod GetIdentity { $this.Identity }
    $Repo | Add-Member ScriptMethod GetHead {
      param($Ref)
      $this.Calls.Add(@{ Operation = 'GetHead'; Ref = $Ref })
      @{ Sha = $Ref.StartsWith('dumplings-ice/') ? $this.TopicHead : $this.Sha }
    }
    $Repo | Add-Member ScriptMethod ReadManifestsAt {
      param($Pkg, $Version, $Sha)
      $this.Calls.Add(@{ Operation = 'Read'; Package = $Pkg; Version = $Version; Sha = $Sha })
      if ($Version -cne '2.7') { throw 'Read a different package version.' }
      @{ Status = 'Found'; Documents = $this.Documents }
    }
    $Repo | Add-Member ScriptMethod Commit {
      param($Ref, $Sha, $Changes)
      $this.Calls.Add(@{ Operation = 'Commit'; Ref = $Ref; Sha = $Sha; Changes = $Changes })
      if ($this.Failure) { throw $this.Failure }
      if ($Ref.StartsWith('dumplings-ice/')) { $this.TopicHead = $this.CommitSha }
      return $this.CommitSha
    }
    $Repo | Add-Member ScriptMethod CreateBranch {
      param($Ref, $Sha)
      $this.Calls.Add(@{ Operation = 'CreateBranch'; Ref = $Ref; Sha = $Sha })
      if ($this.TopicHead) { throw 'The branch already exists.' }
      $this.TopicHead = $Sha
    }
    $Repo | Add-Member ScriptMethod GetPlanCommit {
      param($Ref, $Changes)
      $this.Calls.Add(@{ Operation = 'GetPlanCommit'; Ref = $Ref; Changes = $Changes })
      if ($this.TopicHead -cne $this.CommitSha) { throw 'The branch does not contain the approved change.' }
      return $this.TopicHead
    }
    $Repo | Add-Member ScriptMethod GetPullRequest {
      param($Number)
      if ($Number -ne $this.Pr.number) { throw 'Incorrect PR number.' }
      if ($this.AdvancePrHead -and @($this.Calls | Where-Object Operation -eq 'GetPullRequest').Count) { $this.Pr.head.sha = 'c' * 40 }
      $this.Calls.Add(@{ Operation = 'GetPullRequest'; Number = $Number })
      Copy-Object $this.Pr
    }
    $Repo | Add-Member ScriptMethod GetPullRequestFiles {
      param($Number)
      if ($Number -ne $this.Pr.number) { throw 'Incorrect PR number.' }
      @{ filename = 'fonts/e/Example/Task/2.7/Example.Task.yaml'; status = 'added' }
    }
    $Repo | Add-Member ScriptMethod OpenPullRequest {
      param($Plan)
      $this.Calls.Add(@{ Operation = 'OpenPullRequest'; Plan = $Plan })
      if ($this.LastPlan -and ! (Test-ObjectValueEqual $this.LastPlan $Plan)) { throw 'Follow-up did not reuse the original plan.' }
      $this.LastPlan = $Plan
      if ($this.LostPrResponse) { $this.LostPrResponse = $false; throw 'Lost PR response.' }
      @{ number = 200 }
    }
    return $Repo
  }

  function New-IceRoutingPublication {
    param ($Writer, $Pulls)
    [pscustomobject]@{
      Id = 'chosen'; ManifestPath = 'fonts'; Writer = $Writer; PullRequest = $Pulls
      Config = $Pulls ? @{ Mode = 'PullRequest'; BaseRef = 'stable'; ForkBaseRef = 'fork-default' } : @{ Mode = 'Commit'; Branch = 'stable' }
    }
  }

  function New-IceRoutingReceipt {
    param ($Publication)
    $Receipt = Get-WinGetPublicationIceBinding -Publication $Publication
    $Receipt.SnapshotId = 1
    $Receipt.PackageIdentifier = 'Example.Task'
    $Receipt.PackageVersion = '2.7'
    $Receipt.SourceVersion = '2025-release'
    $Receipt.ContentHash = 'f' * 64
    $Receipt.Status = if ($Publication.PullRequest) {
      $Receipt.PullRequestNumber = 42
      $Receipt.Branch = 'version-topic'
      $Publication.PullRequest.Pr = @{
        number = 42; state = 'open'; merged = $false
        base = @{ ref = 'stable'; repo = @{ id = $Publication.PullRequest.Identity.RepositoryId } }
        head = @{ ref = 'version-topic'; repo = @{ id = $Publication.Writer.Identity.RepositoryId }; sha = 'd' * 40 }
      }
      'Submitted'
    } else { 'Committed' }
    return $Receipt
  }
}

Describe 'Historical Ice publication routing' -Tag Unit, Offline {
  BeforeEach {
    $Global:DumplingsPreference = @{ EnableWrite = $true; EnableSubmit = $true }
    $Writer = New-IceRoutingRepository 123
    $Delivery = New-IceRoutingPublication $Writer
    $Task = [pscustomobject]@{ Name = 'example'; Services = @{ publish = @($Delivery) }; CurrentState = @{ Version = 'future-release' } }
    $Item = [ordered]@{
      SnapshotId = 1
      Target     = [ordered]@{
        PackageIdentifier = 'Example.Task'; PackageVersion = '2.7'; SourceVersion = '2025-release'; PackageLocale = 'en-US'
        PublicationBindings = @(Get-WinGetPublicationIceBinding -Publication $Delivery)
      }
      Values     = [ordered]@{ ReleaseNotes = 'Late notes' }
    }
    $Data = @{ Publications = @{ First = (New-IceRoutingReceipt $Delivery) } }
    Mock Get-DumplingsTaskData -ModuleName WinGetPublicationIce { $Data }
    Mock Save-DumplingsTaskData -ModuleName WinGetPublicationIce {}
    Mock Write-DumplingsTaskWarning -ModuleName WinGetPublicationIce {}
  }
  AfterEach { $Global:DumplingsPreference = $SavedPreference }

  It 'uses the historical receipt after a service rename and patches only the selected locale and release date' {
    $Delivery.Id = 'renamed'
    $Item.Values.ReleaseTime = [datetimeoffset]'2025-01-01T00:30:00+01:00'
    Submit-DumplingsPublicationIceMetadata -Context $Task -Item $Item -Values $Item.Values | Should -Be 'Delivered'
    $Commit = $Writer.Calls | Where-Object Operation -eq 'Commit'
    $Commit.Ref | Should -Be 'stable'
    $Commit.Sha | Should -Be ('a' * 40)
    $Commit.Changes.Deletions.Count | Should -Be 0
    $Commit.Changes.Additions.Count | Should -Be 2
    $LocaleOut = $Commit.Changes.Additions['fonts/e/Example/Task/2.7/Example.Task.locale.en-US.yaml']
    $LocaleOut | Should -BeExactly ($Writer.Documents.Locale['en-US'].Insert($Writer.Documents.Locale['en-US'].IndexOf('ManifestType:'), "ReleaseNotes: Late notes`r`n"))
    $LocaleOut.IndexOf('PackageIdentifier:') | Should -BeLessThan $LocaleOut.IndexOf('ReleaseNotes:')
    $LocaleOut.IndexOf('ReleaseNotes:') | Should -BeLessThan $LocaleOut.IndexOf('ManifestType:')
    $InstallerOut = $Commit.Changes.Additions['fonts/e/Example/Task/2.7/Example.Task.installer.yaml']
    $InstallerOut | Should -Match 'ReleaseDate: .*2024-12-31'
    $InstallerOut.IndexOf('PackageVersion:') | Should -BeLessThan $InstallerOut.IndexOf('ReleaseDate:')
    $InstallerOut.IndexOf('ReleaseDate:') | Should -BeLessThan $InstallerOut.IndexOf('Installers:')
  }

  It 'does not fall back to a receipt for a different <Field>' -ForEach @(
    @{ Field = 'SnapshotId'; Other = 2 }, @{ Field = 'SourceVersion'; Other = 'new-cursor' }, @{ Field = 'PackageVersion'; Other = '2.8' }
  ) {
    $Data.Publications.First[$Field] = $Other
    Submit-DumplingsPublicationIceMetadata -Context $Task -Item $Item -Values $Item.Values | Should -Be 'Pending'
    $Writer.Calls.Count | Should -Be 0
  }

  It 'waits for a prepared replacement receipt to settle without marking a conflict' {
    $Prepared = New-IceRoutingReceipt $Delivery
    $Prepared.Status = 'Prepared'
    $Prepared.ContentHash = 'e' * 64
    $Data.Publications.Prepared = $Prepared
    Submit-DumplingsPublicationIceMetadata -Context $Task -Item $Item -Values $Item.Values | Should -Be 'Pending'
    $Writer.Calls.Count | Should -Be 0
    $Data.Publications.Remove('First')
    $Prepared.Status = 'Committed'
    Submit-DumplingsPublicationIceMetadata -Context $Task -Item $Item -Values $Item.Values | Should -Be 'Delivered'
    @($Writer.Calls | Where-Object Operation -eq 'Commit').Count | Should -Be 1
  }

  It 'refuses a replaced binding (<Reason>)' -ForEach @(
    @{ Reason = 'root'; Change = { $Writer.Identity.ManifestPath = 'manifests' } }
    @{ Reason = 'base ref'; Change = { $Delivery.Config.Branch = 'another-ref' } }
    @{ Reason = 'repository'; Change = { $Writer.Identity.RepositoryId = 456 } }
    @{ Reason = 'missing'; Change = { $Task.Services = @{} } }
  ) {
    & $Change
    Submit-DumplingsPublicationIceMetadata -Context $Task -Item $Item -Values $Item.Values | Should -Be 'Conflict'
    $Writer.Calls.Count | Should -Be 0
  }

  It 'does not write over different authored metadata or create a missing locale' {
    $Writer.Documents.Locale['en-US'] += "ReleaseNotes: Authored text`r`n"
    Submit-DumplingsPublicationIceMetadata -Context $Task -Item $Item -Values $Item.Values | Should -Be 'Conflict'
    $Item.Remove('PublicationDelivery')
    $Writer.Documents.Locale.Clear()
    Submit-DumplingsPublicationIceMetadata -Context $Task -Item $Item -Values $Item.Values | Should -Be 'Conflict'
    @($Writer.Calls | Where-Object Operation -eq 'Commit').Count | Should -Be 0
  }

  It 'retries only the failed target and remembers completed fields across serialization' {
    $Other = New-IceRoutingRepository 456
    $OtherDelivery = New-IceRoutingPublication $Other
    $Task.Services.publish += $OtherDelivery
    $Item.Target.PublicationBindings += Get-WinGetPublicationIceBinding -Publication $OtherDelivery
    $Data.Publications.Other = New-IceRoutingReceipt $OtherDelivery
    $Other.Failure = 'Transient failure'
    Submit-DumplingsPublicationIceMetadata -Context $Task -Item $Item -Values $Item.Values | Should -Be 'Pending'
    $Item = ConvertFrom-Yaml -Ordered (ConvertTo-Yaml -Data $Item -Options DisableAliases)
    @($Item.PublicationDelivery.psbase.Values.Status) | Should -Contain 'Delivered'
    @($Item.PublicationDelivery.psbase.Values.Status) | Should -Contain 'Pending'
    $Other.Failure = $null
    Submit-DumplingsPublicationIceMetadata -Context $Task -Item $Item -Values $Item.Values | Should -Be 'Delivered'
    @($Writer.Calls | Where-Object Operation -eq 'Commit').Count | Should -Be 1
    @($Other.Calls | Where-Object Operation -eq 'Commit').Count | Should -Be 2
  }

  It 'edits the exact current PR head for a <Status> receipt' -ForEach @(
    @{ Status = 'Submitted' }, @{ Status = 'UpdatedPullRequest' }, @{ Status = 'ExistingPullRequest' }
  ) {
    $Pulls = New-IceRoutingRepository 456
    $Task.Services.publish = @(New-IceRoutingPublication $Writer $Pulls)
    $Item.Target.PublicationBindings = @(Get-WinGetPublicationIceBinding -Publication $Task.Services.publish[0])
    $Data.Publications.First = New-IceRoutingReceipt $Task.Services.publish[0]
    $Data.Publications.First.Status = $Status
    Submit-DumplingsPublicationIceMetadata -Context $Task -Item $Item -Values $Item.Values | Should -Be 'Delivered'
    $Commit = $Writer.Calls | Where-Object Operation -eq 'Commit'
    $Commit.Ref | Should -Be 'version-topic'
    $Commit.Sha | Should -Be ('d' * 40)
    $Pulls.LastPlan | Should -BeNullOrEmpty
  }

  It 'does not edit a PR after its head moves or after closure without merge' {
    $Pulls = New-IceRoutingRepository 456
    $Task.Services.publish = @(New-IceRoutingPublication $Writer $Pulls)
    $Item.Target.PublicationBindings = @(Get-WinGetPublicationIceBinding -Publication $Task.Services.publish[0])
    $Data.Publications.First = New-IceRoutingReceipt $Task.Services.publish[0]
    $Pulls.AdvancePrHead = $true
    Submit-DumplingsPublicationIceMetadata -Context $Task -Item $Item -Values $Item.Values | Should -Be 'Pending'
    $Pulls.Pr.state = 'closed'
    Submit-DumplingsPublicationIceMetadata -Context $Task -Item $Item -Values $Item.Values | Should -Be 'Conflict'
    @($Writer.Calls | Where-Object Operation -eq 'Commit').Count | Should -Be 0
  }

  It 'recovers a merged-version follow-up with the verified same branch after losing a response' {
    $Pulls = New-IceRoutingRepository 456
    $Task.Services.publish = @(New-IceRoutingPublication $Writer $Pulls)
    $Item.Target.PublicationBindings = @(Get-WinGetPublicationIceBinding -Publication $Task.Services.publish[0])
    $Data.Publications.First = New-IceRoutingReceipt $Task.Services.publish[0]
    $Pulls.Pr.state = 'closed'
    $Pulls.Pr.merged = $true
    $Pulls.LostPrResponse = $true
    Submit-DumplingsPublicationIceMetadata -Context $Task -Item $Item -Values $Item.Values | Should -Be 'Pending'
    $Item = ConvertFrom-Yaml -Ordered (ConvertTo-Yaml -Data $Item -Options DisableAliases)
    $Pulls.Sha = 'e' * 40 # Unrelated upstream commits do not change the saved patch.
    Submit-DumplingsPublicationIceMetadata -Context $Task -Item $Item -Values $Item.Values | Should -Be 'Delivered'
    @($Writer.Calls | Where-Object Operation -eq 'Commit').Count | Should -Be 1
    @($Writer.Calls | Where-Object Operation -eq 'GetPlanCommit').Count | Should -Be 1
    $Pulls.LastPlan.HeadOwner | Should -Be 'owner123'
    $Pulls.LastPlan.BaseRef | Should -Be 'stable'
    ($Item.PublicationDelivery.psbase.Values | Select-Object -First 1).Followup.PullRequestNumber | Should -Be 200
  }

  It 'creates a fork follow-up through the target-aware transport with the pinned base' {
    $Writer | Add-Member ScriptMethod CreateBranchFromTarget {
      param($Branch, $Sha, $Target, $BaseRef)
      $this.Calls.Add(@{ Operation = 'CreateBranchFromTarget'; Branch = $Branch; Sha = $Sha; Target = $Target; BaseRef = $BaseRef })
      $this.TopicHead = $Sha
    }
    $Pulls = New-IceRoutingRepository 456
    $Task.Services.publish = @(New-IceRoutingPublication $Writer $Pulls)
    $Item.Target.PublicationBindings = @(Get-WinGetPublicationIceBinding -Publication $Task.Services.publish[0])
    $Data.Publications.First = New-IceRoutingReceipt $Task.Services.publish[0]
    $Pulls.Pr.state = 'closed'
    $Pulls.Pr.merged = $true

    Submit-DumplingsPublicationIceMetadata -Context $Task -Item $Item -Values $Item.Values | Should -Be 'Delivered'
    $Transport = $Writer.Calls | Where-Object Operation -eq 'CreateBranchFromTarget'
    $Transport.Branch | Should -Be $Pulls.LastPlan.HeadBranch
    $Transport.Sha | Should -Be $Pulls.Sha
    $Transport.BaseRef | Should -Be 'stable'
    $Transport.Target.RepositoryId | Should -Be 456
    $Transport.Target.Owner | Should -Be 'owner456'
    $Transport.Target.ManifestPath | Should -Be 'fonts'
    @($Writer.Calls | Where-Object Operation -eq 'CreateBranch').Count | Should -Be 0
  }

  It 'routes later fields to the existing follow-up PR, not a fresh publication or a newer receipt' {
    $Pulls = New-IceRoutingRepository 456
    $Task.Services.publish = @(New-IceRoutingPublication $Writer $Pulls)
    $Item.Target.PublicationBindings = @(Get-WinGetPublicationIceBinding -Publication $Task.Services.publish[0])
    $Data.Publications.First = New-IceRoutingReceipt $Task.Services.publish[0]
    $Pulls.Pr.state = 'closed'
    $Pulls.Pr.merged = $true
    Submit-DumplingsPublicationIceMetadata -Context $Task -Item $Item -Values $Item.Values | Should -Be 'Delivered'

    # An accepted replay can advance the queue row without changing an already pinned receipt.
    $Item.SnapshotId = 2
    $Item.Values = [ordered]@{ ReleaseNotesUrl = 'https://example.com/release/2.7' }
    $Pulls.Pr = @{
      number = 200; state = 'open'; merged = $false; base = $Pulls.Pr.base
      head = @{ ref = $Pulls.LastPlan.HeadBranch; sha = $Writer.CommitSha; repo = @{ id = $Writer.Identity.RepositoryId } }
    }
    Submit-DumplingsPublicationIceMetadata -Context $Task -Item $Item -Values $Item.Values | Should -Be 'Delivered'
    @($Pulls.Calls | Where-Object Operation -eq 'OpenPullRequest').Count | Should -Be 1
    $Pulls.LastPlan.Title | Should -BeExactly 'Update: Example.Task version 2.7 (deferred metadata)'
    $Pulls.LastPlan.Body | Should -BeLike '*<!-- dumplings:ice-metadata -->*'
    $Commit = $Writer.Calls | Where-Object Operation -eq 'Commit' | Select-Object -Last 1
    $Commit.Ref | Should -Be $Pulls.LastPlan.HeadBranch
    $Commit.Sha | Should -Be $Writer.CommitSha
    $Commit.Changes.Additions.psbase.Values | Should -Match 'ReleaseNotesUrl: https://example.com/release/2.7'
  }

  It 'reuses the existing follow-up PR for later fields when the originating receipt status is Unchanged' {
    $Pulls = New-IceRoutingRepository 456
    $Task.Services.publish = @(New-IceRoutingPublication $Writer $Pulls)
    $Item.Target.PublicationBindings = @(Get-WinGetPublicationIceBinding -Publication $Task.Services.publish[0])
    $Receipt = New-IceRoutingReceipt $Task.Services.publish[0]
    $Receipt.Status = 'Unchanged'
    $Receipt.Remove('PullRequestNumber')
    $Receipt.Remove('Branch')
    $Data.Publications.First = $Receipt
    Submit-DumplingsPublicationIceMetadata -Context $Task -Item $Item -Values $Item.Values | Should -Be 'Delivered'

    $Item.Values = [ordered]@{ ReleaseNotesUrl = 'https://example.com/release/2.7' }
    $Pulls.Pr = @{
      number = 200; state = 'open'; merged = $false; base = $Pulls.Pr.base
      head = @{ ref = $Pulls.LastPlan.HeadBranch; sha = $Writer.CommitSha; repo = @{ id = $Writer.Identity.RepositoryId } }
    }
    Submit-DumplingsPublicationIceMetadata -Context $Task -Item $Item -Values $Item.Values | Should -Be 'Delivered'
    @($Pulls.Calls | Where-Object Operation -eq 'OpenPullRequest').Count | Should -Be 1
    $Commit = $Writer.Calls | Where-Object Operation -eq 'Commit' | Select-Object -Last 1
    $Commit.Ref | Should -Be $Pulls.LastPlan.HeadBranch
    $Commit.Sha | Should -Be $Writer.CommitSha
    $Commit.Changes.Additions.psbase.Values | Should -Match 'ReleaseNotesUrl: https://example.com/release/2.7'
  }

  It 'keeps a successful target complete when a sibling binding is missing' {
    $Other = New-IceRoutingPublication (New-IceRoutingRepository 456)
    $Item.Target.PublicationBindings += Get-WinGetPublicationIceBinding -Publication $Other
    $Data.Publications.Other = New-IceRoutingReceipt $Other
    Submit-DumplingsPublicationIceMetadata -Context $Task -Item $Item -Values $Item.Values | Should -Be 'Conflict'
    @($Item.PublicationDelivery.psbase.Values.Status) | Should -Contain 'Delivered'
    @($Item.PublicationDelivery.psbase.Values.Status) | Should -Contain 'Conflict'
    Submit-DumplingsPublicationIceMetadata -Context $Task -Item $Item -Values $Item.Values | Should -Be 'Conflict'
    @($Writer.Calls | Where-Object Operation -eq 'Commit').Count | Should -Be 1
  }

  It 'does not read or write through a dry publication' {
    $Global:DumplingsPreference.Dry = $true
    Submit-DumplingsPublicationIceMetadata -Context $Task -Item $Item -Values $Item.Values | Should -Be 'DryRun'
    $Item.Contains('PublicationDelivery') | Should -BeFalse
    $Writer.Calls.Count | Should -Be 0
    Should -Invoke Get-DumplingsTaskData -ModuleName WinGetPublicationIce -Times 0 -Exactly
    Should -Invoke Save-DumplingsTaskData -ModuleName WinGetPublicationIce -Times 0 -Exactly
  }
}

Describe 'Historical Ice task state' -Tag Unit, Offline {
  It 'keeps the original publication receipt after an unpublished replay (<Shape>)' -ForEach @(
    @{ Shape = 'current queue row'; RemoveOrigin = $false }
    @{ Shape = 'older queue row without an origin field'; RemoveOrigin = $true }
  ) {
    $Writer = New-IceRoutingRepository 123
    $Delivery = New-IceRoutingPublication $Writer
    $Directory = (New-Item -ItemType Directory -Path (Join-Path $TestDrive "origin-replay-$RemoveOrigin")).FullName
    $Properties = @{
      Name = 'Example.Task'; Path = $Directory; Services = @{ publish = @($Delivery) }
      Config = @{ StateFormat = 2; WinGetRootPath = 'fonts'; Ice = @{ Fields = @('ReleaseNotes'); RetryRuns = 3 } }
    }
    $Target = @{ PackageIdentifier = 'Example.Task'; PackageVersion = '2.7'; SourceVersion = '2025-release'; PackageLocale = 'en-US' }
    Set-Content "$Directory/Script.ps1" ''
    Set-Content "$Directory/Ice.ps1" 'param($Target, $Lookup, $Fields, $Response) if ($Response) { return $Response }; return @{}'
    $Global:DumplingsPreference = @{ EnableWrite = $true; EnableSubmit = $true }
    $Contexts = [Collections.Generic.List[object]]::new()
    try {
      $Original = New-DumplingsPackageTaskContext -Properties $Properties
      $Contexts.Add($Original)
      $Original.CurrentState.Version = $Target.SourceVersion
      $Original.CurrentState.RealVersion = $Target.PackageVersion
      Register-DumplingsTaskIce $Original $Target @{} -CurrentState $Original.CurrentState
      Write-DumplingsTaskSnapshot $Original $Original.CurrentState
      $Original.TaskData.PendingMetadata[0].PublicationSnapshotId | Should -Be 1
      if ($RemoveOrigin) { $Original.TaskData.PendingMetadata[0].Remove('PublicationSnapshotId') }
      Save-WinGetPublicationReceipt -Task $Original -Receipt (New-IceRoutingReceipt $Delivery)

      $Global:DumplingsPreference.EnableSubmit = $false
      $Replay = New-DumplingsPackageTaskContext -Properties $Properties
      $Contexts.Add($Replay)
      $Replay.CurrentState.Version = $Target.SourceVersion
      $Replay.CurrentState.RealVersion = $Target.PackageVersion
      Register-DumplingsTaskIce $Replay $Target @{} @{ ReleaseNotes = 'Discovered on replay' } -CurrentState $Replay.CurrentState
      Write-DumplingsTaskSnapshot $Replay $Replay.CurrentState

      $Saved = Get-Content "$Directory/Data.yaml" -Raw | ConvertFrom-Yaml -Ordered
      $Saved.PendingMetadata.Count | Should -Be 1
      $Saved.PendingMetadata[0].SnapshotId | Should -Be 2
      $Saved.PendingMetadata[0].PublicationSnapshotId | Should -Be 1
      $Saved.PendingMetadata[0].RemainingRuns | Should -Be 3
      $Saved.PendingMetadata[0].Contains('PublicationDelivery') | Should -BeFalse
      $Saved.Publications.psbase.Values.SnapshotId | Should -Be 1
      $OriginalHash = (Get-FileHash "$Directory/Log_1.yaml").Hash
      $ReplayHash = (Get-FileHash "$Directory/Log_2.yaml").Hash

      $Global:DumplingsPreference.EnableSubmit = $true
      $Reloaded = New-DumplingsPackageTaskContext -Properties $Properties
      $Contexts.Add($Reloaded)
      Invoke-DumplingsTaskIce $Reloaded 'deliver-replay'
      $Saved = (Get-Content "$Directory/Data.yaml" -Raw | ConvertFrom-Yaml -Ordered).PendingMetadata[0]
      $Saved.DeliveryStatus | Should -Be 'Delivered'
      $Saved.PublicationDelivery.psbase.Values.ReceiptSnapshotId | Should -Be 1
      $Saved.RemainingRuns | Should -Be 3
      @($Writer.Calls | Where-Object Operation -eq 'Commit').Count | Should -Be 1
      (Get-FileHash "$Directory/Log_1.yaml").Hash | Should -Be $OriginalHash
      (Get-FileHash "$Directory/Log_2.yaml").Hash | Should -Be $ReplayHash
    } finally {
      foreach ($Context in $Contexts) { $Context.ArtifactOwner.Dispose() }
      $Global:DumplingsPreference = $SavedPreference
    }
  }

  It 'round-trips selections through numbered logs, preserves retries in dry runs and never falls back to legacy submission' {
    $Writer = New-IceRoutingRepository 123
    $Delivery = New-IceRoutingPublication $Writer
    $Properties = @{ Name = 'Example.Task'; Path = $TestDrive; Config = @{ StateFormat = 2; WinGetRootPath = 'fonts'; Ice = @{ Fields = @('ReleaseNotes'); RetryRuns = 3 } } }
    Set-Content "$TestDrive/Script.ps1" ''
    Set-Content "$TestDrive/Ice.ps1" 'param($Target, $Lookup, $Fields, $Response) @{}'
    $Global:DumplingsPreference = @{ EnableWrite = $true; EnableSubmit = $true }
    try {
      $Initial = New-DumplingsPackageTaskContext -Properties $Properties
      $Initial | Add-Member NoteProperty Services @{ publish = @($Delivery) } -Force
      $Initial.CurrentState.Version = '2025-release'
      $Initial.CurrentState.RealVersion = '2.7'
      $Target = @{ PackageIdentifier = 'Example.Task'; PackageVersion = '2.7'; SourceVersion = '2025-release'; PackageLocale = 'en-US' }
      Register-DumplingsTaskIce $Initial $Target @{} -CurrentState $Initial.CurrentState
      Write-DumplingsTaskSnapshot $Initial $Initial.CurrentState
      Save-WinGetPublicationReceipt -Task $Initial -Receipt (New-IceRoutingReceipt $Delivery)
      $LogHash = (Get-FileHash "$TestDrive/Log_1.yaml").Hash
      $DataHash = (Get-FileHash "$TestDrive/Data.yaml").Hash
      $Reloaded = New-DumplingsPackageTaskContext -Properties $Properties
      $Reloaded | Add-Member NoteProperty Services @{ publish = @($Delivery) } -Force
      $Reloaded.TaskData.PendingMetadata[0].Target.PublicationBindings[0].Writer.ManifestPath | Should -Be 'fonts'
      Set-Content "$TestDrive/Ice.ps1" 'param($Target, $Lookup, $Fields, $Response) @{ ReleaseNotes = "Late notes for $($Target.SourceVersion)" }'
      $Global:DumplingsPreference.Dry = $true
      Invoke-DumplingsTaskIce $Reloaded 'dry'
      $Reloaded.TaskData.PendingMetadata[0].RemainingRuns | Should -Be 3
      (Get-FileHash "$TestDrive/Data.yaml").Hash | Should -Be $DataHash
      $Writer.Calls.Count | Should -Be 0
      $Global:DumplingsPreference.Dry = $false
      Invoke-DumplingsTaskIce $Reloaded 'live-mocked'
      $Saved = (Get-Content "$TestDrive/Data.yaml" -Raw | ConvertFrom-Yaml).PendingMetadata[0]
      $Saved.DeliveryStatus | Should -Be 'Delivered'
      $Saved.RemainingRuns | Should -Be 2
      (Get-FileHash "$TestDrive/Log_1.yaml").Hash | Should -Be $LogHash
    } finally {
      if ($Initial) { $Initial.ArtifactOwner.Dispose() }
      if ($Reloaded) { $Reloaded.ArtifactOwner.Dispose() }
      $Global:DumplingsPreference = $SavedPreference
    }
  }

  It 'treats an explicitly empty publish binding as disabled, not legacy' {
    $Context = [pscustomobject]@{
      Path = $TestDrive; Config = @{ StateFormat = 2; Ice = @{ Fields = @('ReleaseNotes'); RetryRuns = 3 } }
      Services = @{ publish = @() }; CurrentState = @{ Version = '2.7'; Locale = @() }; IceSnapshot = $null
    }
    $Target = @{ PackageIdentifier = 'Example.Task'; PackageVersion = '2.7'; SourceVersion = '2.7'; PackageLocale = 'en-US' }
    Set-Content "$TestDrive/Ice.ps1" 'param($Target, $Lookup, $Fields, $Response) @{ ReleaseNotes = "Discovered notes" }'
    Register-DumplingsTaskIce $Context $Target @{} -CurrentState $Context.CurrentState
    $Context.IceSnapshot.Target.Contains('PublicationBindings') | Should -BeTrue
    $Context.IceSnapshot.Target.PublicationBindings.Count | Should -Be 0
    $Context.IceSnapshot.RetryRuns | Should -Be 0
    $Context.CurrentState.Locale[0].Value | Should -Be 'Discovered notes'
  }

  It 'preserves UTF-8 BOM end-to-end through WinGetGitHubRepositoryClient ReadAt and Ice patch delivery' {
    $RepoMod = Get-Module -Name 'WinGet.Repository.GitHub' -ErrorAction Stop
    $Bom = [char]0xFEFF
    $VersionDoc = $Bom + "# leading comment after BOM`r`nPackageIdentifier: Example.Bom`r`nPackageVersion: 1.0.0`r`nDefaultLocale: en-US`r`nManifestType: version`r`nManifestVersion: 1.10.0`r`n"
    $InstallerDoc = $Bom + "PackageIdentifier: Example.Bom`r`nPackageVersion: 1.0.0`r`nInstallers:`r`n- Architecture: x64`r`n  InstallerType: inno`r`n  InstallerUrl: https://example.test/bom.exe`r`n  InstallerSha256: " + ('A' * 64) + "`r`nManifestType: installer`r`nManifestVersion: 1.10.0`r`n"
    $LocaleDoc = $Bom + "PackageIdentifier: Example.Bom`r`nPackageVersion: 1.0.0`r`nPackageLocale: en-US`r`nPublisher: Example`r`nPackageName: Bom`r`nLicense: MIT`r`nShortDescription: Desc`r`nReleaseNotesUrl: https://example.test/notes`r`nManifestType: defaultLocale`r`nManifestVersion: 1.10.0`r`n"
    $ShaRoot = '1' * 40; $ShaM = '2' * 40; $ShaE = '3' * 40; $ShaEx = '4' * 40; $ShaPkg = '5' * 40; $ShaVer = '6' * 40
    $ShaBlobV = 'a' * 40; $ShaBlobI = 'b' * 40; $ShaBlobL = 'c' * 40
    $Blobs = @{
      $ShaBlobV = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($VersionDoc))
      $ShaBlobI = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($InstallerDoc))
      $ShaBlobL = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($LocaleDoc))
    }
    $HeadSha = '9' * 40
    Mock -ModuleName Network.GitHub Initialize-GitHubApiRequest { throw 'Real GitHub transport is disabled.' }
    $BomReply = {
      param($Uri, $Method)
      if ($Uri -like '*/repos/octo/winget-pkgs') { return @{ id = 42; full_name = 'octo/winget-pkgs'; default_branch = 'master' } }
      if ($Uri -like '*/git/commits/*') { return @{ sha = $HeadSha; tree = @{ sha = $ShaRoot } } }
      if ($Uri -like "*/git/trees/$ShaRoot*") { return @{ truncated = $false; tree = @(@{ path = 'manifests'; type = 'tree'; sha = $ShaM }) } }
      if ($Uri -like "*/git/trees/$ShaM*") { return @{ truncated = $false; tree = @(@{ path = 'e'; type = 'tree'; sha = $ShaE }) } }
      if ($Uri -like "*/git/trees/$ShaE*") { return @{ truncated = $false; tree = @(@{ path = 'Example'; type = 'tree'; sha = $ShaEx }) } }
      if ($Uri -like "*/git/trees/$ShaEx*") { return @{ truncated = $false; tree = @(@{ path = 'Bom'; type = 'tree'; sha = $ShaPkg }) } }
      if ($Uri -like "*/git/trees/$ShaPkg*") { return @{ truncated = $false; tree = @(@{ path = '1.0.0'; type = 'tree'; sha = $ShaVer }) } }
      if ($Uri -like "*/git/trees/$ShaVer*") {
        return @{
          truncated = $false
          tree = @(
            @{ path = 'Example.Bom.yaml'; type = 'blob'; mode = '100644'; sha = $ShaBlobV }
            @{ path = 'Example.Bom.installer.yaml'; type = 'blob'; mode = '100644'; sha = $ShaBlobI }
            @{ path = 'Example.Bom.locale.en-US.yaml'; type = 'blob'; mode = '100644'; sha = $ShaBlobL }
          )
        }
      }
      if ($Uri -like '*/git/blobs/*') {
        $blobSha = ($Uri -split '/git/blobs/')[1]
        return @{ encoding = 'base64'; content = $Blobs[$blobSha] }
      }
      throw "Unexpected repo API call: $Uri"
    }
    Mock Invoke-GitHubApi $BomReply
    Mock -ModuleName WinGet.Repository.GitHub Invoke-GitHubApi $BomReply
    $Cred = [pscustomobject]@{}
    $Cred | Add-Member -MemberType ScriptMethod -Name GetToken -Value { ConvertTo-SecureString 'fake-token' -AsPlainText -Force }
    $Client = & $RepoMod {
      param($Cfg, $TokenProvider)
      [WinGetGitHubRepositoryClient]::new($Cfg, $TokenProvider, [Collections.Concurrent.ConcurrentDictionary[string, object]]::new([StringComparer]::Ordinal))
    } @{ Owner = 'octo'; Repository = 'winget-pkgs'; Ref = 'master'; ManifestPath = 'manifests' } $Cred
    $Read = $Client.ReadAt('Example.Bom', '1.0.0', @{ Sha = $HeadSha; TreeSha = $ShaRoot })
    $Read.Status | Should -BeExactly 'Found'
    $Read.Documents.Locale['en-US'][0] | Should -Be ([char]0xFEFF)
    # Ordinary publication reparses the raw BOM-bearing documents returned by the GitHub reader.
    $ParsedModel = ConvertFrom-WinGetManifestYaml -Content $Read.Documents
    $ParsedModel.PackageIdentifier | Should -BeExactly 'Example.Bom'
    $ParsedModel.PackageVersion | Should -BeExactly '1.0.0'
    $Patch = & (Get-Module WinGetPublicationIce) {
      param($Target, $Documents)
      Get-PublicationIcePatch -Target $Target -Documents $Documents -Values @{ ReleaseNotes = 'BOM notes' } -Prefix 'manifests/e/Example/Bom/1.0.0'
    } @{ PackageIdentifier = 'Example.Bom'; PackageVersion = '1.0.0'; PackageLocale = 'en-US' } $Read.Documents
    $Patch.Status | Should -BeExactly 'Changed'
    $PatchedLocale = $Patch.Additions['manifests/e/Example/Bom/1.0.0/Example.Bom.locale.en-US.yaml']
    $PatchedLocale[0] | Should -Be ([char]0xFEFF)
    $PatchedLocale.IndexOf('ReleaseNotes:', [StringComparison]::Ordinal) | Should -BeLessThan $PatchedLocale.IndexOf('ReleaseNotesUrl:', [StringComparison]::Ordinal)
    $FileChanges = $Client.GetFileChanges($ShaRoot, @{ Additions = $Patch.Additions; Deletions = @() })
    $EncodedBytes = [Convert]::FromBase64String($FileChanges.additions[0].contents)
    $EncodedBytes[0] | Should -Be 0xEF
    $EncodedBytes[1] | Should -Be 0xBB
    $EncodedBytes[2] | Should -Be 0xBF
  }

  It 'treats permanent manifest/schema and document-set errors during ReadManifestsAt as Conflict instead of retrying as Pending' {
    $Identity = [ordered]@{ Kind = 'GitHub'; Owner = 'octo'; Repository = 'pkgs'; RepositoryId = 1; ManifestPath = 'manifests' }
    $ReadCalls = [Collections.Generic.List[string]]::new()
    $CommitCalls = [Collections.Generic.List[string]]::new()
    $ErrorMode = [ordered]@{ Kind = 'Schema' }
    $Writer = [pscustomobject]@{}
    $Writer | Add-Member -MemberType ScriptMethod -Name GetIdentity -Value { $Identity }.GetNewClosure() -Force
    $Writer | Add-Member -MemberType ScriptMethod -Name GetHead -Value { param($Ref) @{ Sha = '2' * 40 } } -Force
    $Writer | Add-Member -MemberType ScriptMethod -Name Commit -Value {
      param($Ref, $Sha, $Changes)
      $CommitCalls.Add("$Ref@$Sha")
      return ('3' * 40)
    }.GetNewClosure() -Force
    $Writer | Add-Member -MemberType ScriptMethod -Name ReadManifestsAt -Value {
      param($Id, $Ver, $Sha)
      $ReadCalls.Add("$Id/$Ver@$Sha")
      switch ($ErrorMode.Kind) {
        'Schema' {
          $null = Resolve-WinGetManifestSchemaVersion -ManifestVersion '2.0.0'
        }
        'DocSet' {
          $null = ConvertFrom-WinGetManifestYaml -Content @{
            Version   = "PackageIdentifier: $Id`nPackageVersion: $Ver`nDefaultLocale: en-US`nManifestType: version`nManifestVersion: 1.10.0`n"
            Installer = "PackageIdentifier: $Id`nPackageVersion: $Ver`nManifestType: installer`nManifestVersion: 1.12.0`nInstallers:`n- Architecture: x64`n  InstallerType: inno`n  InstallerUrl: https://example.test/a.exe`n  InstallerSha256: $('A' * 64)`n"
            Locale    = @{ 'en-US' = "PackageIdentifier: $Id`nPackageVersion: $Ver`nPackageLocale: en-US`nPublisher: Example`nPackageName: Bad`nLicense: MIT`nShortDescription: Desc`nManifestType: defaultLocale`nManifestVersion: 1.10.0`n" }
          }
        }
        'MissingManifestVersion' {
          $null = ConvertFrom-WinGetManifestYaml -Content @{
            Version   = "PackageIdentifier: $Id`nPackageVersion: $Ver`nDefaultLocale: en-US`nManifestType: version`n"
            Installer = "PackageIdentifier: $Id`nPackageVersion: $Ver`nManifestType: installer`nInstallers:`n- Architecture: x64`n  InstallerType: inno`n  InstallerUrl: https://example.test/a.exe`n  InstallerSha256: $('A' * 64)`n"
            Locale    = @{ 'en-US' = "PackageIdentifier: $Id`nPackageVersion: $Ver`nPackageLocale: en-US`nPublisher: Example`nPackageName: Bad`nLicense: MIT`nShortDescription: Desc`nManifestType: defaultLocale`n" }
          }
        }
        'MissingInstallers' {
          $null = ConvertFrom-WinGetManifestYaml -Content @{
            Version   = "PackageIdentifier: $Id`nPackageVersion: $Ver`nDefaultLocale: en-US`nManifestType: version`nManifestVersion: 1.10.0`n"
            Installer = "PackageIdentifier: $Id`nPackageVersion: $Ver`nManifestType: installer`nManifestVersion: 1.10.0`n"
            Locale    = @{ 'en-US' = "PackageIdentifier: $Id`nPackageVersion: $Ver`nPackageLocale: en-US`nPublisher: Example`nPackageName: Bad`nLicense: MIT`nShortDescription: Desc`nManifestType: defaultLocale`nManifestVersion: 1.10.0`n" }
          }
        }
        'BadInstallerEntry' {
          $null = ConvertFrom-WinGetManifestYaml -Content @{
            Version   = "PackageIdentifier: $Id`nPackageVersion: $Ver`nDefaultLocale: en-US`nManifestType: version`nManifestVersion: 1.10.0`n"
            Installer = "PackageIdentifier: $Id`nPackageVersion: $Ver`nManifestType: installer`nManifestVersion: 1.10.0`nInstallers:`n- bad`n"
            Locale    = @{ 'en-US' = "PackageIdentifier: $Id`nPackageVersion: $Ver`nPackageLocale: en-US`nPublisher: Example`nPackageName: Bad`nLicense: MIT`nShortDescription: Desc`nManifestType: defaultLocale`nManifestVersion: 1.10.0`n" }
          }
        }
        'ArrayIdentityPackageId' {
          $null = ConvertFrom-WinGetManifestYaml -Content @{
            Version   = "PackageIdentifier: $Id`nPackageVersion: $Ver`nDefaultLocale: en-US`nManifestType: version`nManifestVersion: 1.10.0`n"
            Installer = "PackageIdentifier: [$Id]`nPackageVersion: $Ver`nManifestType: installer`nManifestVersion: 1.10.0`nInstallers:`n- Architecture: x64`n  InstallerType: inno`n  InstallerUrl: https://example.test/a.exe`n  InstallerSha256: $('A' * 64)`n"
            Locale    = @{ 'en-US' = "PackageIdentifier: $Id`nPackageVersion: $Ver`nPackageLocale: en-US`nPublisher: Example`nPackageName: Bad`nLicense: MIT`nShortDescription: Desc`nManifestType: defaultLocale`nManifestVersion: 1.10.0`n" }
          }
        }
        'ArrayIdentityPackageVersion' {
          $null = ConvertFrom-WinGetManifestYaml -Content @{
            Version   = "PackageIdentifier: $Id`nPackageVersion: $Ver`nDefaultLocale: en-US`nManifestType: version`nManifestVersion: 1.10.0`n"
            Installer = "PackageIdentifier: $Id`nPackageVersion: [$Ver]`nManifestType: installer`nManifestVersion: 1.10.0`nInstallers:`n- Architecture: x64`n  InstallerType: inno`n  InstallerUrl: https://example.test/a.exe`n  InstallerSha256: $('A' * 64)`n"
            Locale    = @{ 'en-US' = "PackageIdentifier: $Id`nPackageVersion: $Ver`nPackageLocale: en-US`nPublisher: Example`nPackageName: Bad`nLicense: MIT`nShortDescription: Desc`nManifestType: defaultLocale`nManifestVersion: 1.10.0`n" }
          }
        }
        'ArrayIdentityManifestVersion' {
          $null = ConvertFrom-WinGetManifestYaml -Content @{
            Version   = "PackageIdentifier: $Id`nPackageVersion: $Ver`nDefaultLocale: en-US`nManifestType: version`nManifestVersion: 1.10.0`n"
            Installer = "PackageIdentifier: $Id`nPackageVersion: $Ver`nManifestType: installer`nManifestVersion: [1.10.0]`nInstallers:`n- Architecture: x64`n  InstallerType: inno`n  InstallerUrl: https://example.test/a.exe`n  InstallerSha256: $('A' * 64)`n"
            Locale    = @{ 'en-US' = "PackageIdentifier: $Id`nPackageVersion: $Ver`nPackageLocale: en-US`nPublisher: Example`nPackageName: Bad`nLicense: MIT`nShortDescription: Desc`nManifestType: defaultLocale`nManifestVersion: 1.10.0`n" }
          }
        }
        'TransientTransport' {
          throw [System.Net.Http.HttpRequestException]::new('Simulated 502 Bad Gateway')
        }
      }
      throw 'Expected manifest failure'
    }.GetNewClosure() -Force
    $Publication = [pscustomobject]@{
      Writer = $Writer; PullRequest = $Writer
      Config = [ordered]@{ Mode = 'Commit'; Branch = 'main' }
    }
    $Binding = Get-WinGetPublicationIceBinding -Publication $Publication
    $SavedPref = $Global:DumplingsPreference
    try {
      $Global:DumplingsPreference = @{ Dry = $false; EnableWrite = $true }
      Mock Write-DumplingsTaskWarning -ModuleName WinGetPublicationIce {}
      $Cases = @(
        @{ Kind = 'Schema'; Expected = 'Conflict' }
        @{ Kind = 'DocSet'; Expected = 'Conflict' }
        @{ Kind = 'MissingManifestVersion'; Expected = 'Conflict' }
        @{ Kind = 'MissingInstallers'; Expected = 'Conflict' }
        @{ Kind = 'BadInstallerEntry'; Expected = 'Conflict' }
        @{ Kind = 'ArrayIdentityPackageId'; Expected = 'Conflict' }
        @{ Kind = 'ArrayIdentityPackageVersion'; Expected = 'Conflict' }
        @{ Kind = 'ArrayIdentityManifestVersion'; Expected = 'Conflict' }
        @{ Kind = 'TransientTransport'; Expected = 'Pending' }
      )
      foreach ($Case in $Cases) {
        $ErrorMode.Kind = $Case.Kind
        $BeforeReads = $ReadCalls.Count
        $BeforeCommits = $CommitCalls.Count
        $Target = [ordered]@{
          PackageIdentifier = 'Example.BadSchema'; PackageVersion = '1.0.0'; SourceVersion = '1.0.0'; PackageLocale = 'en-US'
          PublicationBindings = @($Binding)
        }
        $Item = [ordered]@{ SnapshotId = 1; Target = $Target }
        $Context = [pscustomobject]@{
          Path = $TestDrive; Services = @{ publish = @($Publication) }
          TaskData = [ordered]@{
            Publications = [ordered]@{
              'r1' = [ordered]@{
                SnapshotId = 1; Mode = 'Commit'; BaseRef = 'main'; Status = 'Committed'
                PackageIdentifier = 'Example.BadSchema'; PackageVersion = '1.0.0'; SourceVersion = '1.0.0'
                Writer = $Binding.Writer
                Destination = $Binding.Destination
              }
            }
          }
        }
        Mock Get-DumplingsTaskData -ModuleName WinGetPublicationIce { $Context.TaskData }
        Submit-DumplingsPublicationIceMetadata -Context $Context -Item $Item -Values @{ ReleaseNotes = 'Late notes' } | Should -BeExactly $Case.Expected -Because "$($Case.Kind) must classify as $($Case.Expected)"
        $ReadCalls.Count | Should -Be ($BeforeReads + 1) -Because "$($Case.Kind) must actually invoke ReadManifestsAt"
        $CommitCalls.Count | Should -Be $BeforeCommits -Because "$($Case.Kind) must perform zero writes"
      }
    } finally {
      $Global:DumplingsPreference = $SavedPref
    }
  }

  It 'updates open owned PR via live writer branch and CompareBranchFiles even when PR view head.sha is frozen' {
    $SavedPref = $Global:DumplingsPreference
    try {
      $Global:DumplingsPreference = @{ Dry = $false; EnableWrite = $true }
      $StalePrSha = '1' * 40
      $LiveBranchSha = '5' * 40
      $NewIceSha = '9' * 40
      $Writer = New-IceRoutingRepository -Id 10
      $Writer.Sha = $LiveBranchSha
      $Writer.CommitSha = $NewIceSha
      $Dest = New-IceRoutingRepository -Id 20
      $Dest.Pr = @{
        number = 77; state = 'open'; merged = $false
        head   = @{ ref = 'hydor-Newpackage'; sha = $StalePrSha; repo = @{ id = 10 } }
        base   = @{ ref = 'master'; repo = @{ id = 20 } }
      }
      $Dest | Add-Member ScriptMethod CompareBranchFiles {
        param($BaseRef, $HeadOwner, $HeadBranch)
        $this.Calls.Add(@{ Operation = 'CompareBranchFiles'; BaseRef = $BaseRef; HeadOwner = $HeadOwner; HeadBranch = $HeadBranch })
        @{
          Status        = 'diverged'
          AheadBy       = 4
          BehindBy      = 100
          HeadSha       = $LiveBranchSha
          BaseCommitSha = ('2' * 40)
          Files         = @(@{ filename = 'fonts/e/Example/Task/2.7/Example.Task.yaml'; status = 'added' })
        }
      }.GetNewClosure() -Force
      $Dest | Add-Member ScriptMethod GetPullRequestFiles {
        param($Number)
        throw 'Should not rely on stale PR files when CompareBranchFiles is available on open owned PR'
      } -Force

      $Pub = [pscustomobject]@{
        Id = 'pub-branch-ice'; Config = @{ Mode = 'PullRequest'; BaseRef = 'master' }
        Writer = $Writer; PullRequest = $Dest; Reader = $Dest
      }
      $Binding = Get-WinGetPublicationBinding -Publication $Pub
      $Item = [ordered]@{
        SnapshotId = 1
        Target     = [ordered]@{
          PackageIdentifier = 'Example.Task'; PackageVersion = '2.7'; SourceVersion = '2.7'; PackageLocale = 'en-US'
          PublicationBindings = @($Binding)
        }
      }
      $Context = [pscustomobject]@{
        Path = $TestDrive; Services = @{ publish = @($Pub) }
        TaskData = [ordered]@{
          Publications = [ordered]@{
            'r-open' = [ordered]@{
              SnapshotId = 1; Mode = 'PullRequest'; BaseRef = 'master'; Status = 'Submitted'
              PackageIdentifier = 'Example.Task'; PackageVersion = '2.7'; SourceVersion = '2.7'
              PullRequestNumber = 77; Branch = 'hydor-Newpackage'
              Writer = $Binding.Writer; Destination = $Binding.Destination
            }
          }
        }
      }
      Mock Get-DumplingsTaskData -ModuleName WinGetPublicationIce { $Context.TaskData }
      Submit-DumplingsPublicationIceMetadata -Context $Context -Item $Item -Values @{ ReleaseNotes = 'Fresh Ice notes' } | Should -BeExactly 'Delivered'
      @($Dest.Calls | Where-Object Operation -EQ 'CompareBranchFiles').Count | Should -Be 1
      @($Writer.Calls | Where-Object { $_.Operation -eq 'Read' -and $_.Sha -ceq $LiveBranchSha }).Count | Should -Be 1
      @($Writer.Calls | Where-Object { $_.Operation -eq 'Commit' -and $_.Ref -ceq 'hydor-Newpackage' -and $_.Sha -ceq $LiveBranchSha }).Count | Should -Be 1
    } finally {
      $Global:DumplingsPreference = $SavedPref
    }
  }
}
