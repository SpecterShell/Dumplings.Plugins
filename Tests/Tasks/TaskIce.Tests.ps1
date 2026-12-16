# SPDX-License-Identifier: Apache-2.0
BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin Task.Package
  $savedPreference = $Global:DumplingsPreference
}

Describe 'Deferred task metadata' -Tag Unit {
  BeforeEach {
    $Global:DumplingsPreference = @{ EnableWrite = $true; EnableSubmit = $false }
    $pubTarget = [pscustomobject]@{ Id = 'winget-publication'; ManifestPath = 'manifests' }
    $task = [pscustomobject]@{
      Name = 'Example.Task'; Path = $TestDrive
      Config = @{ StateFormat = 2; Ice = @{ RetryRuns = 3; Fields = @('ReleaseNotes', 'ReleaseNotesUrl', 'ReleaseTime') } }
      CurrentState = @{ Version = '1'; Locale = @() }; IceSnapshot = $null
      Services = @{ publish = @($pubTarget) }
    }
    $target = @{ PackageIdentifier = 'Example.Task'; PackageVersion = '1'; PackageLocale = 'en-US'; SourceVersion = '1'; PublicationBindings = @([ordered]@{ TargetId = 'winget-publication' }) }
    $lookup = @{ CurrentVersion = '0' }
    $item = [ordered]@{ Target = $target; Lookup = $lookup; PendingFields = @('ReleaseNotes'); RemainingRuns = 3; Values = @{}; LastRunId = $null; SnapshotId = 42 }
    $data = @{ PendingMetadata = @($item) }
    Mock Get-DumplingsTaskData -ModuleName TaskIce { return $data }
    Mock Save-DumplingsTaskData -ModuleName TaskIce {}
    Mock Get-WinGetPublicationIceBinding -ModuleName WinGetPublicationIce { [ordered]@{ TargetId = $Publication.Id } }
    Mock Submit-DumplingsPublicationIceMetadata -ModuleName WinGetPublicationIce { 'Delivered' }
    Mock Write-DumplingsTaskWarning -ModuleName TaskIce {}
    Mock Write-DumplingsTaskLog -ModuleName TaskIce {}
    Set-Content "$TestDrive/Ice.ps1" 'param($Target, $Lookup, $Fields, $Response) if ($Response) { return $Response }; return @{}'
  }
  AfterEach { $Global:DumplingsPreference = $savedPreference }

  It 'does not dispatch code from an undeclared task or a path in saved lookup data' {
    $task.Config.DependsOn = @('#Trusted')
    $task.Config.Ice.Handler = 'TaskDependency'
    $task.Config.Ice.ProviderTask = '#Other'
    Register-DumplingsTaskIce $task $target @{ ProviderTask = '#Trusted' } -CurrentState $task.CurrentState
    $task.IceSnapshot.MissingFields.Count | Should -Be 3
    Should -Invoke Write-DumplingsTaskWarning -ModuleName TaskIce -Exactly -Times 1 -ParameterFilter {
      $ErrorRecord.Exception.Message -like '*declared shared task dependency*'
    }
  }

  It 'preserves existing fields and accepts independent values from the discovery response' {
    $task.CurrentState.Locale = @(@{ Locale = 'en-US'; Key = 'ReleaseNotes'; Value = 'Already authored' })
    Register-DumplingsTaskIce $task $target $lookup @{ ReleaseNotes = 'Replacement'; ReleaseTime = '2026-12-03T23:00:00-02:00'; ReleaseNotesUrl = 'file:///secret' } -CurrentState $task.CurrentState
    $task.CurrentState.Locale.Count | Should -Be 1
    $task.CurrentState.Locale[0].Value | Should -Be 'Already authored'
    $task.CurrentState.ReleaseTime.ToString('yyyy-MM-dd') | Should -Be '2026-12-04'
    $task.IceSnapshot.MissingFields | Should -Be @('ReleaseNotesUrl')
    $task.IceSnapshot.Contains('Response') | Should -BeFalse
  }

  It 'keeps locale registrations separate and queues a release-wide date only once' {
    $task.Config.Ice.Locales = @('en-US', 'zh-CN')
    $cn = $target.Clone()
    $cn.PackageLocale = 'zh-CN'
    Register-DumplingsTaskIce $task $target $lookup @{ ReleaseNotes = 'English' } -CurrentState $task.CurrentState
    Register-DumplingsTaskIce $task $cn $lookup @{ ReleaseNotesUrl = 'https://example.org/zh-cn/' } -CurrentState $task.CurrentState
    # A second call for the same locale must not create another retry budget.
    Register-DumplingsTaskIce $task $cn $lookup @{} -CurrentState $task.CurrentState
    $task.IceSnapshot | Should -HaveCount 2
    $task.IceSnapshot[0].MissingFields | Should -Be @('ReleaseNotesUrl', 'ReleaseTime')
    $task.IceSnapshot[1].MissingFields | Should -Be @('ReleaseNotes')
    $task.CurrentState.Locale.Locale | Should -Be @('en-US', 'zh-CN')
    $cn.PackageLocale = 'de-DE'
    { Register-DumplingsTaskIce $task $cn $lookup -CurrentState $task.CurrentState } | Should -Throw '*Ice.Locales*'
  }

  It 'enriches only the explicit candidate and checks its source and manifest versions' {
    $candidate = [ordered]@{ Version = '2'; RealVersion = '2.0'; Locale = @() }
    $target.SourceVersion = '2'
    { Register-DumplingsTaskIce $task $target $lookup -CurrentState $candidate } | Should -Throw '*target does not match*'
    $target.PackageVersion = '2.0'
    Register-DumplingsTaskIce $task $target $lookup @{ ReleaseNotes = 'Notes for 2.0' } -CurrentState $candidate
    $candidate.Locale[0].Value | Should -Be 'Notes for 2.0'
    $task.CurrentState.Locale | Should -BeNullOrEmpty
    $task.IceSnapshot.Target.PackageVersion | Should -BeExactly '2.0'
    $task.IceSnapshot.MissingFields | Should -Be @('ReleaseNotesUrl', 'ReleaseTime')
  }

  It 'round trips an offset timestamp from a deferred lookup as a scalar' {
    $item.PendingFields = @('ReleaseTime')
    Set-Content "$TestDrive/Ice.ps1" "param(`$Target, `$Lookup, `$Fields, `$Response) return @{ ReleaseTime = [datetimeoffset]'2026-12-03T23:00:00-02:00' }"
    Invoke-DumplingsTaskIce $task 'one'
    $restored = $item['Values'] | ConvertTo-Yaml | ConvertFrom-Yaml
    $restored.ReleaseTime | Should -Not -BeOfType ([Collections.IDictionary])
    ([datetimeoffset]$restored.ReleaseTime).UtcDateTime.ToString('yyyy-MM-dd HH:mm') | Should -Be '2026-12-04 01:00'
  }

  It 'counts only three distinct attempts and never delivers an exhausted empty lookup' {
    foreach ($id in 'first', 'first', 'second', 'third', 'fourth') { Invoke-DumplingsTaskIce $task $id }
    $item.RemainingRuns | Should -Be 0
    $item.LastRunId | Should -Be 'third'
    Should -Invoke Save-DumplingsTaskData -ModuleName TaskIce -Times 3 -Exactly
    Should -Invoke Submit-DumplingsPublicationIceMetadata -ModuleName WinGetPublicationIce -Times 0 -Exactly
  }

  It 'reopens only the explicitly selected exhausted snapshot and locale for one lookup' {
    $item.RemainingRuns = 0
    $item.LastRunId = 'exhausted'
    $item.PullRequestNumber = 17
    $other = Copy-Object $item
    $other.Target.PackageLocale = 'zh-CN'
    $data.PendingMetadata += $other
    Mock Invoke-TaskIceLookup -ModuleName TaskIce { @{ ReleaseNotes = 'Exact historical notes' } }

    $Global:DumplingsPreference.Force = $true
    Invoke-DumplingsTaskIce $task 'force-only'
    Should -Invoke Invoke-TaskIceLookup -ModuleName TaskIce -Times 0 -Exactly

    $Global:DumplingsPreference.Dry = $true
    Invoke-DumplingsTaskIce $task 'preview' -RetryExhaustedSnapshotId 42 -RetryExhaustedLocale 'en-US'
    $item.LastRunId | Should -BeExactly 'exhausted'
    $item.PendingFields | Should -Be 'ReleaseNotes'
    $item['Values'].Count | Should -Be 0
    Should -Invoke Save-DumplingsTaskData -ModuleName TaskIce -Times 0 -Exactly

    $Global:DumplingsPreference.Dry = $false
    Invoke-DumplingsTaskIce $task 'wrong-snapshot' -RetryExhaustedSnapshotId 43 -RetryExhaustedLocale 'en-US'
    Invoke-DumplingsTaskIce $task 'wrong-locale' -RetryExhaustedSnapshotId 42 -RetryExhaustedLocale 'fr-FR'
    Mock Invoke-TaskIceLookup -ModuleName TaskIce { @{} }
    Invoke-DumplingsTaskIce $task 'miss' -RetryExhaustedSnapshotId 42 -RetryExhaustedLocale 'en-US'
    Invoke-DumplingsTaskIce $task 'miss' -RetryExhaustedSnapshotId 42 -RetryExhaustedLocale 'en-US'
    Invoke-DumplingsTaskIce $task 'after-miss'
    $item.LastRunId | Should -BeExactly 'miss'
    $item.RemainingRuns | Should -Be 0
    $item.PendingFields | Should -Be 'ReleaseNotes'
    Should -Invoke Invoke-TaskIceLookup -ModuleName TaskIce -Times 2 -Exactly

    Mock Invoke-TaskIceLookup -ModuleName TaskIce { @{ ReleaseNotes = 'Exact historical notes' } }
    Invoke-DumplingsTaskIce $task 'explicit' -RetryExhaustedSnapshotId 42 -RetryExhaustedLocale 'en-US'
    Invoke-DumplingsTaskIce $task 'explicit' -RetryExhaustedSnapshotId 42 -RetryExhaustedLocale 'en-US'
    Invoke-DumplingsTaskIce $task 'ordinary'
    $item.LastRunId | Should -BeExactly 'explicit'
    $item.RemainingRuns | Should -Be 0
    $item.PendingFields | Should -BeNullOrEmpty
    $item['Values'].ReleaseNotes | Should -BeExactly 'Exact historical notes'
    $item.PullRequestNumber | Should -Be 17
    $item.DeliveryStatus | Should -BeNullOrEmpty
    $other.LastRunId | Should -BeExactly 'exhausted'
    $other.PendingFields | Should -Be 'ReleaseNotes'
    Should -Invoke Save-DumplingsTaskData -ModuleName TaskIce -Times 2 -Exactly
    Should -Invoke Invoke-TaskIceLookup -ModuleName TaskIce -Times 3 -Exactly
    Should -Invoke Invoke-TaskIceLookup -ModuleName TaskIce -Times 3 -Exactly -ParameterFilter {
      $Target.PackageLocale -ceq 'en-US' -and $Target.SourceVersion -ceq '1' -and $Lookup.CurrentVersion -ceq '0'
    }
    Should -Invoke Submit-DumplingsPublicationIceMetadata -ModuleName WinGetPublicationIce -Times 0 -Exactly
  }

  It 'persists recovered values before delivery and retries delivery without invoking the source again' {
    $Global:DumplingsPreference.EnableSubmit = $true
    Set-Content "$TestDrive/Ice.ps1" 'param($Target, $Lookup, $Fields, $Response) return @{ ReleaseNotes = "Notes for $($Target.SourceVersion)" }'
    Mock Submit-DumplingsPublicationIceMetadata -ModuleName WinGetPublicationIce { throw 'Lost response' }
    Invoke-DumplingsTaskIce $task 'one'
    $item.PendingFields.Count | Should -Be 0
    $item['Values'].ReleaseNotes | Should -Be 'Notes for 1'
    $item.RemainingRuns | Should -Be 2
    Remove-Item -LiteralPath "$TestDrive/Ice.ps1"
    Mock Submit-DumplingsPublicationIceMetadata -ModuleName WinGetPublicationIce { 'Delivered' }
    Invoke-DumplingsTaskIce $task 'two'
    Invoke-DumplingsTaskIce $task 'three'
    $item.DeliveryStatus | Should -Be 'Delivered'
    $item['Values'].Count | Should -Be 0
    Should -Invoke Submit-DumplingsPublicationIceMetadata -ModuleName WinGetPublicationIce -Times 2 -Exactly
  }

  It 'retains the undelivered values and warns once on a conflict' {
    $Global:DumplingsPreference.EnableSubmit = $true
    $item.PendingFields = @()
    $item['Values'].ReleaseNotes = 'Recovered notes'
    Mock Submit-DumplingsPublicationIceMetadata -ModuleName WinGetPublicationIce { 'Conflict' }
    Invoke-DumplingsTaskIce $task 'first'
    Invoke-DumplingsTaskIce $task 'second'
    $item.DeliveryStatus | Should -Be 'Conflict'
    $item['Values'].ReleaseNotes | Should -Be 'Recovered notes'
    Should -Invoke Write-DumplingsTaskLog -ModuleName TaskIce -Times 1 -Exactly -ParameterFilter { $Level -eq 'Warning' -and $Message -like '*Example.Task 1*ReleaseNotes*' }
  }

  It 'keeps an old pending target separate from discovery, and changes no live objects or files in dry mode' {
    $task.CurrentState.Version = '2'
    $Global:DumplingsPreference.EnableSubmit = $true
    $Global:DumplingsPreference.Dry = $true
    Set-Content "$TestDrive/Ice.ps1" 'param($Target, $Lookup, $Fields, $Response) return @{ ReleaseNotes = $Target.SourceVersion }'
    Mock Submit-DumplingsPublicationIceMetadata -ModuleName WinGetPublicationIce { 'DryRun' }
    Invoke-DumplingsTaskIce $task 'dry'
    $item.RemainingRuns | Should -Be 3
    $item['Values'].Count | Should -Be 0
    Should -Invoke Submit-DumplingsPublicationIceMetadata -ModuleName WinGetPublicationIce -Times 1 -Exactly -ParameterFilter { $Values.ReleaseNotes -ceq '1' }
    Should -Invoke Save-DumplingsTaskData -ModuleName TaskIce -Times 0 -Exactly
  }
}

Describe 'Ice delivery across process restarts' -Tag Offline {
  It 'reloads pending work, persists a late value before delivery, and leaves the release snapshot intact' {
    $pref = $Global:DumplingsPreference
    $contexts = [Collections.Generic.List[object]]::new()
    try {
      $Global:DumplingsPreference = @{ EnableWrite = $true; EnableSubmit = $true }
      $pubTarget = [pscustomobject]@{ Id = 'winget-publication'; ManifestPath = 'manifests' }
      $config = @{ StateFormat = 2; Ice = @{ Fields = @('ReleaseNotes'); RetryRuns = 3 } }
      $properties = @{ Name = 'Example.Task'; Path = $TestDrive; Config = $config; Services = @{ publish = @($pubTarget) } }
      Set-Content "$TestDrive/Script.ps1" ''
      Set-Content "$TestDrive/Ice.ps1" 'param($Target, $Lookup, $Fields, $Response) return @{}'
      Mock Get-WinGetPublicationIceBinding -ModuleName WinGetPublicationIce { [ordered]@{ TargetId = $Publication.Id } }
      $initial = New-DumplingsPackageTaskContext -Properties $properties
      $contexts.Add($initial)
      $initial.CurrentState.Version = '2.0'
      $target = @{ PackageIdentifier = 'Example.Task'; PackageVersion = '2.0'; SourceVersion = '2.0'; PackageLocale = 'en-US' }
      Register-DumplingsTaskIce $initial $target @{ currentVersion = '1.0' } -CurrentState $initial.CurrentState
      Write-DumplingsTaskSnapshot $initial $initial.CurrentState
      $snapshot = (Get-FileHash "$TestDrive/Log_1.yaml").Hash
      Mock Write-DumplingsTaskWarning -ModuleName TaskIce {}
      Mock Submit-DumplingsPublicationIceMetadata -ModuleName WinGetPublicationIce { throw 'Simulated lost GitHub response' }
      foreach ($run in 'no-notes', 'late-notes', 'retry-delivery') {
        $context = New-DumplingsPackageTaskContext -Properties $properties
        $contexts.Add($context)
        $item = $context.TaskData.PendingMetadata[0]
        if ($run -eq 'late-notes') {
          $item.RemainingRuns | Should -Be 2
          Set-Content "$TestDrive/Ice.ps1" 'param($Target, $Lookup, $Fields, $Response) return @{ ReleaseNotes = "Late notes for $($Target.SourceVersion)" }'
        } elseif ($run -eq 'retry-delivery') {
          $item['Values'].ReleaseNotes | Should -Be 'Late notes for 2.0'
          Remove-Item "$TestDrive/Ice.ps1"
          Mock Submit-DumplingsPublicationIceMetadata -ModuleName WinGetPublicationIce { 'Delivered' }
        }
        Invoke-DumplingsTaskIce $context $run
      }
      $persisted = (Get-Content "$TestDrive/Data.yaml" -Raw | ConvertFrom-Yaml).PendingMetadata[0]
      $persisted.DeliveryStatus | Should -Be 'Delivered'
      $persisted.RemainingRuns | Should -Be 1
      (Get-FileHash "$TestDrive/Log_1.yaml").Hash | Should -Be $snapshot
      Should -Invoke Submit-DumplingsPublicationIceMetadata -ModuleName WinGetPublicationIce -Times 2 -Exactly
      Should -Invoke Write-DumplingsTaskWarning -ModuleName TaskIce -Times 1 -Exactly
    } finally {
      foreach ($context in $contexts) { $context.ArtifactOwner.Dispose() }
      $Global:DumplingsPreference = $pref
    }
  }
}

Describe 'Ice auto-targeting, decision ownership, and dictionary contexts' -Tag Unit, Offline {
  BeforeEach {
    $Script:IceDir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $Script:IceDir -ItemType Directory -Force
    Set-Content -LiteralPath (Join-Path $Script:IceDir 'Script.ps1') -Value ''
    Set-Content -LiteralPath (Join-Path $Script:IceDir 'Ice.ps1') -Value 'param($Target, $Lookup, $Fields, $Response) return @{ ReleaseNotes = "Notes for $($Target.PackageVersion)" }'
  }

  It 'automatically targets PendingTaskUpdate.CandidateState when -CurrentState is omitted and supports explicit -Update' {
    $config = [ordered]@{
      StateFormat      = 2
      WinGetIdentifier = 'Example.AutoIce'
      Ice              = [ordered]@{ Fields = @('ReleaseNotes'); RetryRuns = 2 }
    }
    $pubTarget = [pscustomobject]@{ Id = 'winget-publication'; ManifestPath = 'manifests' }
    Mock Get-WinGetPublicationIceBinding -ModuleName WinGetPublicationIce { [ordered]@{ TargetId = $Publication.Id } }
    $ctx = New-DumplingsPackageTaskContext -Properties @{ Name = 'Example.AutoIce'; Path = $Script:IceDir; Config = $config; Services = @{ publish = @($pubTarget) } }
    try {
      $ctx.CurrentState.Version = '2.0.0'
      $ctx.CurrentState.Installer += [ordered]@{ InstallerUrl = 'https://example.test/app-2.0.0.exe' }
      $update = Get-DumplingsTaskUpdate -Context $ctx

      $target = [ordered]@{ PackageIdentifier = 'Example.AutoIce'; PackageVersion = '2.0.0'; SourceVersion = '2.0.0'; PackageLocale = 'en-US' }
      Register-DumplingsTaskIce -Context $ctx -Target $target -Lookup @{ Tag = 'v2.0.0' }
      # Must enrich detached CandidateState, NOT untouched CurrentState
      @($update.CandidateState.Locale | Where-Object { $_.Key -eq 'ReleaseNotes' })[0].Value | Should -BeExactly 'Notes for 2.0.0'
      @($ctx.CurrentState.Locale | Where-Object { $_.Key -eq 'ReleaseNotes' }).Count | Should -Be 0

      # Explicit -Update works and rejects conflicting -CurrentState
      $update.CandidateState.Locale = @()
      Register-DumplingsTaskIce -Context $ctx -Target $target -Lookup @{ Tag = 'v2.0.0' } -Update $update
      @($update.CandidateState.Locale | Where-Object { $_.Key -eq 'ReleaseNotes' })[0].Value | Should -BeExactly 'Notes for 2.0.0'
      { Register-DumplingsTaskIce -Context $ctx -Target $target -Lookup @{ Tag = 'v2.0.0' } -Update $update -CurrentState $update.CandidateState } | Should -Throw '*not both*'

      # Superseding decision clears prior IceSnapshot and rejects stale -Update
      $ctx.IceSnapshot | Should -Not -BeNullOrEmpty
      $ctx.CurrentState.Version = '3.0.0'
      $update2 = Get-DumplingsTaskUpdate -Context $ctx
      $ctx.IceSnapshot | Should -BeNullOrEmpty
      { Register-DumplingsTaskIce -Context $ctx -Target $target -Lookup @{ Tag = 'v2.0.0' } -Update $update } | Should -Throw '*superseded*'

      # Rejected pending update blocks BOTH implicit and explicit -CurrentState registration
      $ctx.LastState.Version = '4.0.0'
      $ctx.Status.Clear()
      $ctx.CurrentState.Version = '3.5.0'
      $rejected = Get-DumplingsTaskUpdate -Context $ctx
      $rejected.Accepted | Should -BeFalse
      $rejTarget = [ordered]@{ PackageIdentifier = 'Example.AutoIce'; PackageVersion = '3.5.0'; SourceVersion = '3.5.0'; PackageLocale = 'en-US' }
      { Register-DumplingsTaskIce -Context $ctx -Target $rejTarget -Lookup @{} -Update $rejected } | Should -Throw '*rejected*'
      { Register-DumplingsTaskIce -Context $ctx -Target $rejTarget -Lookup @{} } | Should -Throw '*rejected*'
      { Register-DumplingsTaskIce -Context $ctx -Target $rejTarget -Lookup @{} -CurrentState $rejected.CandidateState } | Should -Throw '*rejected*'

      # Explicit -Update against completed update throws
      $update2.Completed = $true
      $ctx.PendingTaskUpdate = $update2
      { Register-DumplingsTaskIce -Context $ctx -Target $target -Lookup @{} -Update $update2 } | Should -Throw '*completed*'
    } finally {
      $ctx.ArtifactOwner.Dispose()
    }
  }

  It 'honors Services.publish on dictionary contexts (populated, empty, and absent) and handles GitHubReleaseBody under StrictMode' {
    Set-StrictMode -Version 3.0
    try {
      $pubTarget = [pscustomobject]@{ Id = 'pub-1'; ManifestPath = 'manifests' }
      Mock Get-DumplingsTaskDeliveryProvider -ModuleName TaskIce {
        param($Kind)
        return @{ GetIceBinding = { param($p) [ordered]@{ TargetId = $p.Id } } }
      }
      $baseConfig = [ordered]@{
        StateFormat      = 2
        WinGetIdentifier = 'Example.DictIce'
        Ice              = [ordered]@{ Handler = 'GitHubReleaseBody'; Repository = 'example/app'; Locale = 'en-US'; Fields = @('ReleaseNotes'); RetryRuns = 2 }
      }
      $release = [pscustomobject]@{ tag_name = 'v1.2.3'; draft = $false; body = 'Hello **world**' }

      # Populated publish binding on hashtable context
      $dictPop = [ordered]@{
        Name              = 'Example.DictIce'
        Path              = $Script:IceDir
        Config            = $baseConfig
        Services          = @{ publish = @($pubTarget) }
        CurrentState      = [ordered]@{ Version = '1.2.3'; Installer = @(); Locale = @() }
        PendingTaskUpdate = $null
        IceSnapshot       = $null
      }
      Register-DumplingsTaskIce -Context $dictPop -GitHubRelease $release -CurrentState $dictPop.CurrentState
      $dictPop.IceSnapshot.Target.PublicationBindings[0].TargetId | Should -BeExactly 'pub-1'
      $dictPop.IceSnapshot.RetryRuns | Should -Be 2
      $dictPop.CurrentState.Locale[0].Value | Should -BeLike '*Hello*world*'

      # Explicitly empty publish binding disables delivery (budget 0)
      $dictEmpty = [ordered]@{
        Name              = 'Example.DictIce'
        Path              = $Script:IceDir
        Config            = $baseConfig
        Services          = @{ publish = @() }
        CurrentState      = [ordered]@{ Version = '1.2.3'; Installer = @(); Locale = @() }
        PendingTaskUpdate = $null
        IceSnapshot       = $null
      }
      Register-DumplingsTaskIce -Context $dictEmpty -GitHubRelease $release -CurrentState $dictEmpty.CurrentState
      $dictEmpty.IceSnapshot.Target.Contains('PublicationBindings') | Should -BeTrue
      $dictEmpty.IceSnapshot.Target.PublicationBindings.Count | Should -Be 0
      $dictEmpty.IceSnapshot.RetryRuns | Should -Be 0

      # Absent publish binding fails closed (no legacy fallback)
      $dictAbsent = [ordered]@{
        Name              = 'Example.DictIce'
        Path              = $Script:IceDir
        Config            = $baseConfig
        Services          = @{}
        CurrentState      = [ordered]@{ Version = '1.2.3'; Installer = @(); Locale = @() }
        PendingTaskUpdate = $null
        IceSnapshot       = $null
      }
      { Register-DumplingsTaskIce -Context $dictAbsent -GitHubRelease $release -CurrentState $dictAbsent.CurrentState } | Should -Throw '*No manifest publication services are bound*'
    } finally {
      Set-StrictMode -Off
    }
  }

  It 'does not allow an ambient Submit-DumplingsPublicationIceMetadata alias to bypass the registered Publication delivery provider' {
    $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $dir -ItemType Directory -Force
    Set-Content -LiteralPath (Join-Path $dir 'Script.ps1') -Value ''
    $savedPref = $Global:DumplingsPreference
    $savedPub = Get-DumplingsTaskDeliveryProvider -Kind 'Publication'
    $providerCalls = [Collections.Generic.List[string]]::new()
    function script:Fake-AmbientIceOverride { 'Delivered' }
    Set-Alias -Name 'Submit-DumplingsPublicationIceMetadata' -Value 'Fake-AmbientIceOverride' -Scope Global
    try {
      $Global:DumplingsPreference = @{ Dry = $false; EnableWrite = $true; EnableSubmit = $true }
      $config = [ordered]@{
        StateFormat      = 2
        WinGetIdentifier = 'Example.AliasGuard'
        Ice              = [ordered]@{ Fields = @('ReleaseNotes'); RetryRuns = 2 }
      }
      $wrapped = @{}
      if ($savedPub) { foreach ($k in $savedPub.Keys) { $wrapped[$k] = $savedPub[$k] } }
      $wrapped['SubmitIceMetadata'] = {
        param($Ctx, $Itm, $Vals)
        $providerCalls.Add($Itm.Target.PackageVersion)
        'Pending'
      }.GetNewClosure()
      Register-DumplingsTaskDeliveryProvider -Kind 'Publication' -Handlers $wrapped
      $ctx = New-DumplingsPackageTaskContext -Properties @{
        Name = 'Example.AliasGuard'; Path = $dir; Config = $config
        Services = @{ publish = @([pscustomobject]@{ Id = 'winget-publication'; ManifestPath = 'manifests' }) }
      }
      try {
        $ctx.TaskData.PendingMetadata = @([ordered]@{
            SnapshotId     = 1
            Target         = [ordered]@{ PackageIdentifier = 'Example.AliasGuard'; PackageVersion = '1.0.0'; SourceVersion = '1.0.0'; PackageLocale = 'en-US'; PublicationBindings = @([ordered]@{ TargetId = 'winget-publication' }) }
            Lookup         = @{}
            PendingFields  = @()
            RemainingRuns  = 1
            Values         = [ordered]@{ ReleaseNotes = 'Pending notes' }
            DeliveryStatus = 'Pending'
            LastRunId      = 'prev'
          })
        Save-DumplingsTaskData -Context $ctx
        Invoke-DumplingsTaskIce -Context $ctx -RunId 'alias-guard-run'
        $providerCalls.Count | Should -Be 1
        $ctx.TaskData.PendingMetadata[0].DeliveryStatus | Should -BeExactly 'Pending'
        $ctx.TaskData.PendingMetadata[0].Values['ReleaseNotes'] | Should -BeExactly 'Pending notes'
      } finally { $ctx.ArtifactOwner.Dispose() }
    } finally {
      Remove-Item -LiteralPath 'Alias:Submit-DumplingsPublicationIceMetadata' -ErrorAction Ignore
      if ($savedPub) { Register-DumplingsTaskDeliveryProvider -Kind 'Publication' -Handlers $savedPub }
      $Global:DumplingsPreference = $savedPref
    }
  }

  It 'does not contaminate a mismatched Context.CurrentState during RecordCheck Ice registration' {
    $config = [ordered]@{
      StateFormat      = 2
      WinGetIdentifier = 'Example.MismatchIce'
      Ice              = [ordered]@{ Fields = @('ReleaseNotes'); RetryRuns = 2 }
    }
    $pubTarget = [pscustomobject]@{ Id = 'winget-publication'; ManifestPath = 'manifests' }
    Mock Get-WinGetPublicationIceBinding -ModuleName WinGetPublicationIce { [ordered]@{ TargetId = $Publication.Id } }
    $ctx = New-DumplingsPackageTaskContext -Properties @{ Name = 'Example.MismatchIce'; Path = $Script:IceDir; Config = $config; Services = @{ publish = @($pubTarget) } }
    try {
      $ctx.CurrentState.Version = '1.0.0'
      $ctx.CurrentState.Locale = @([ordered]@{ Locale = 'en-US'; Key = 'ReleaseNotes'; Value = 'Original v1 notes' })
      $candidate = [ordered]@{
        Version   = '2.0.0'
        Installer = @([ordered]@{ InstallerUrl = 'https://example.test/app-2.0.0.exe' })
        Locale    = @()
      }
      $update = Get-DumplingsTaskUpdate -Context $ctx -CurrentState $candidate -RecordCheck
      $target = [ordered]@{ PackageIdentifier = 'Example.MismatchIce'; PackageVersion = '2.0.0'; SourceVersion = '2.0.0'; PackageLocale = 'en-US' }
      Register-DumplingsTaskIce -Context $ctx -Target $target -Lookup @{}
      @($update.CandidateState.Locale | Where-Object { $_.Key -eq 'ReleaseNotes' })[0].Value | Should -BeExactly 'Notes for 2.0.0'
      @($ctx.CurrentState.Locale | Where-Object { $_.Key -eq 'ReleaseNotes' })[0].Value | Should -BeExactly 'Original v1 notes'
    } finally {
      $ctx.ArtifactOwner.Dispose()
    }
  }

  It 'skips Invoke-DumplingsTaskIce cleanly for inline ScriptText and pathless tasks without writing Data.yaml' {
    $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $dir -ItemType Directory -Force
    $savedPref = $Global:DumplingsPreference
    try {
      $Global:DumplingsPreference = @{ Dry = $false; EnableWrite = $true; EnableSubmit = $true }
      $cfg = [ordered]@{
        WinGetIdentifier = 'Example.InlineIce'
        Ice              = [ordered]@{ Fields = @('ReleaseNotes'); RetryRuns = 2 }
      }
      $inlineWithDir = [pscustomobject]@{
        Type       = 'PackageTask'
        Path       = $dir
        ScriptPath = $null
        ScriptText = 'param($Context)'
        Config     = $cfg
      }
      $pathlessInline = [pscustomobject]@{
        Type       = 'PackageTask'
        Path       = $null
        ScriptPath = $null
        ScriptText = 'param($Context)'
        Config     = $cfg
      }
      $pathlessNoText = [pscustomobject]@{
        Type       = 'PackageTask'
        Path       = $null
        ScriptPath = $null
        Config     = $cfg
      }
      { Invoke-DumplingsTaskIce -Context $inlineWithDir -RunId 'inline-dir' } | Should -Not -Throw
      { Invoke-DumplingsTaskIce -Context $pathlessInline -RunId 'inline-pathless' } | Should -Not -Throw
      { Invoke-DumplingsTaskIce -Context $pathlessNoText -RunId 'no-path' } | Should -Not -Throw
      [IO.File]::Exists((Join-Path $dir 'Data.yaml')) | Should -BeFalse

      # Exercise Task.Package Runtime task:before hook directly with pathless ScriptText + Ice enabled.
      $runtimeDef = . (Join-Path $PSScriptRoot '../../Plugins/Task.Package/Runtime.ps1')
      $handlers = @{}
      $fakeContext = [pscustomobject]@{}
      $fakeContext | Add-Member ScriptMethod On { param($Name, $Handler) $handlers[$Name] = $Handler }.GetNewClosure()
      & $runtimeDef.Apply $fakeContext @{}
      { & $handlers['task:before'] ([pscustomobject]@{ Task = $pathlessInline; Preference = $Global:DumplingsPreference; InvocationId = 'hook-inline' }) } | Should -Not -Throw
      { & $handlers['task:before'] ([pscustomobject]@{ Task = $inlineWithDir; Preference = $Global:DumplingsPreference; InvocationId = 'hook-inline-dir' }) } | Should -Not -Throw
      [IO.File]::Exists((Join-Path $dir 'Data.yaml')) | Should -BeFalse

      # Disk-backed task:before must invoke BOTH ResumePublicationPlan and Invoke-DumplingsTaskIce for PSCustomObject AND dictionary tasks.
      $diskScript = Join-Path $dir 'Script.ps1'
      Set-Content -LiteralPath $diskScript -Value 'param($Context)'
      $resumeCalls = [Collections.Generic.List[string]]::new()
      $iceCalls = [Collections.Generic.List[string]]::new()
      $savedPub = Get-DumplingsTaskDeliveryProvider -Kind 'Publication'
      Mock Invoke-DumplingsTaskIce { param($Context, $RunId) $iceCalls.Add($RunId) }
      try {
        Register-DumplingsTaskDeliveryProvider -Kind 'Publication' -Handlers @{
          ResumePublicationPlan = { param($T) $resumeCalls.Add([string]$(if ($T -is [Collections.IDictionary]) { $T['Name'] } else { $T.Name })) }
        }
        $diskObjTask = [pscustomobject]@{
          Type       = 'PackageTask'
          Name       = 'Hook.ObjTask'
          Path       = $dir
          ScriptPath = $diskScript
          Config     = $cfg
        }
        $diskHashTask = @{
          Type       = 'PackageTask'
          Name       = 'Hook.HashTask'
          Path       = $dir
          ScriptPath = $diskScript
          Config     = $cfg
        }
        & $handlers['task:before'] ([pscustomobject]@{ Task = $diskObjTask; Preference = $Global:DumplingsPreference; InvocationId = 'hook-obj' })
        & $handlers['task:before'] ([pscustomobject]@{ Task = $diskHashTask; Preference = $Global:DumplingsPreference; InvocationId = 'hook-hash' })
        @($resumeCalls) | Should -Be @('Hook.ObjTask', 'Hook.HashTask')
        @($iceCalls) | Should -Be @('hook-obj', 'hook-hash')
      } finally {
        if ($savedPub) { Register-DumplingsTaskDeliveryProvider -Kind 'Publication' -Handlers $savedPub }
      }
    } finally {
      $Global:DumplingsPreference = $savedPref
    }
  }
}
