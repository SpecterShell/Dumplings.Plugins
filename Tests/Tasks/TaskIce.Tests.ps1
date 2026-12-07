# SPDX-License-Identifier: Apache-2.0
BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin Task.Package
  $savedPreference = $Global:DumplingsPreference
}

Describe 'Deferred task metadata' -Tag Unit {
  BeforeEach {
    $Global:DumplingsPreference = @{ EnableWrite = $true; EnableSubmit = $false }
    $task = [pscustomobject]@{
      Name = 'Example.Task'; Path = $TestDrive
      Config = @{ StateFormat = 2; Ice = @{ RetryRuns = 3; Fields = @('ReleaseNotes', 'ReleaseNotesUrl', 'ReleaseTime') } }
      CurrentState = @{ Version = '1'; Locale = @() }; IceSnapshot = $null
    }
    $target = @{ PackageIdentifier = 'Example.Task'; PackageVersion = '1'; PackageLocale = 'en-US'; SourceVersion = '1' }
    $lookup = @{ CurrentVersion = '0' }
    $item = [ordered]@{ Target = $target; Lookup = $lookup; PendingFields = @('ReleaseNotes'); RemainingRuns = 3; Values = @{}; LastRunId = $null; SnapshotId = 42 }
    $data = @{ PendingMetadata = @($item) }
    Mock Get-DumplingsTaskData -ModuleName TaskIce { return $data }
    Mock Save-DumplingsTaskData -ModuleName TaskIce {}
    Mock Submit-DumplingsIceMetadata -ModuleName WinGetSubmission { 'Delivered' }
    Mock Write-DumplingsTaskWarning -ModuleName TaskIce {}
    Mock Write-DumplingsTaskLog -ModuleName TaskIce {}
    Set-Content "$TestDrive/Ice.ps1" 'param($Target, $Lookup, $Fields, $Response) if ($Response) { return $Response }; return @{}'
  }
  AfterEach { $Global:DumplingsPreference = $savedPreference }

  It 'does not dispatch code from an undeclared task or a path in saved lookup data' {
    $task.Config.DependsOn = @('#Trusted')
    $task.Config.Ice.Handler = 'TaskDependency'
    $task.Config.Ice.ProviderTask = '#Other'
    Register-DumplingsTaskIce $task $target @{ ProviderTask = '#Trusted' }
    $task.IceSnapshot.MissingFields.Count | Should -Be 3
    Should -Invoke Write-DumplingsTaskWarning -ModuleName TaskIce -Exactly -Times 1 -ParameterFilter {
      $ErrorRecord.Exception.Message -like '*declared shared task dependency*'
    }
  }

  It 'preserves existing fields and accepts independent values from the discovery response' {
    $task.CurrentState.Locale = @(@{ Locale = 'en-US'; Key = 'ReleaseNotes'; Value = 'Already authored' })
    Register-DumplingsTaskIce $task $target $lookup @{ ReleaseNotes = 'Replacement'; ReleaseTime = '2026-12-03T23:00:00-02:00'; ReleaseNotesUrl = 'file:///secret' }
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
    Register-DumplingsTaskIce $task $target $lookup @{ ReleaseNotes = 'English' }
    Register-DumplingsTaskIce $task $cn $lookup @{ ReleaseNotesUrl = 'https://example.org/zh-cn/' }
    # A second call for the same locale must not create another retry budget.
    Register-DumplingsTaskIce $task $cn $lookup @{}
    $task.IceSnapshot | Should -HaveCount 2
    $task.IceSnapshot[0].MissingFields | Should -Be @('ReleaseNotesUrl', 'ReleaseTime')
    $task.IceSnapshot[1].MissingFields | Should -Be @('ReleaseNotes')
    $task.CurrentState.Locale.Locale | Should -Be @('en-US', 'zh-CN')
    $cn.PackageLocale = 'de-DE'
    { Register-DumplingsTaskIce $task $cn $lookup } | Should -Throw '*Ice.Locales*'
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
    Should -Invoke Submit-DumplingsIceMetadata -ModuleName WinGetSubmission -Times 0 -Exactly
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
    Should -Invoke Submit-DumplingsIceMetadata -ModuleName WinGetSubmission -Times 0 -Exactly
  }

  It 'persists recovered values before delivery and retries delivery without invoking the source again' {
    $Global:DumplingsPreference.EnableSubmit = $true
    Set-Content "$TestDrive/Ice.ps1" 'param($Target, $Lookup, $Fields, $Response) return @{ ReleaseNotes = "Notes for $($Target.SourceVersion)" }'
    Mock Submit-DumplingsIceMetadata -ModuleName WinGetSubmission { throw 'Lost response' }
    Invoke-DumplingsTaskIce $task 'one'
    $item.PendingFields.Count | Should -Be 0
    $item['Values'].ReleaseNotes | Should -Be 'Notes for 1'
    $item.RemainingRuns | Should -Be 2
    Remove-Item -LiteralPath "$TestDrive/Ice.ps1"
    Mock Submit-DumplingsIceMetadata -ModuleName WinGetSubmission { 'Delivered' }
    Invoke-DumplingsTaskIce $task 'two'
    Invoke-DumplingsTaskIce $task 'three'
    $item.DeliveryStatus | Should -Be 'Delivered'
    $item['Values'].Count | Should -Be 0
    Should -Invoke Submit-DumplingsIceMetadata -ModuleName WinGetSubmission -Times 2 -Exactly
  }

  It 'retains the undelivered values and warns once on a conflict' {
    $Global:DumplingsPreference.EnableSubmit = $true
    $item.PendingFields = @()
    $item['Values'].ReleaseNotes = 'Recovered notes'
    Mock Submit-DumplingsIceMetadata -ModuleName WinGetSubmission { 'Conflict' }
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
    Mock Submit-DumplingsIceMetadata -ModuleName WinGetSubmission { 'DryRun' }
    Invoke-DumplingsTaskIce $task 'dry'
    $item.RemainingRuns | Should -Be 3
    $item['Values'].Count | Should -Be 0
    Should -Invoke Submit-DumplingsIceMetadata -ModuleName WinGetSubmission -Times 1 -Exactly -ParameterFilter { $Values.ReleaseNotes -ceq '1' }
    Should -Invoke Save-DumplingsTaskData -ModuleName TaskIce -Times 0 -Exactly
  }

  It 'links the original self-owned PR only to the matching accepted snapshot' {
    $task | Add-Member SnapshotId 42
    $target.Repository = Get-WinGetSubmissionRepository -Config $task.Config -IceBinding
    $older = @{ SnapshotId = 41; Target = $target }
    $data.PendingMetadata += $older
    Mock Get-DumplingsTaskData -ModuleName WinGetSubmission { return $data }
    Mock Save-DumplingsTaskData -ModuleName WinGetSubmission {}
    & (Get-Module WinGetSubmission) { param($task) Save-TaskReleaseReceipt $task 'Example.Task' '1' 17 } $task
    $data.Submissions.Log_42.PullRequestNumber | Should -Be 17
    $item.PullRequestNumber | Should -Be 17
    $older.Contains('PullRequestNumber') | Should -BeFalse
    Should -Invoke Save-DumplingsTaskData -ModuleName WinGetSubmission -Times 1 -Exactly
  }
}

Describe 'Ice delivery across process restarts' -Tag Offline {
  It 'reloads pending work, persists a late value before delivery, and leaves the release snapshot intact' {
    $pref = $Global:DumplingsPreference
    $contexts = [Collections.Generic.List[object]]::new()
    try {
      $Global:DumplingsPreference = @{ EnableWrite = $true; EnableSubmit = $true }
      $config = @{ StateFormat = 2; Ice = @{ Fields = @('ReleaseNotes'); RetryRuns = 3 } }
      $properties = @{ Name = 'Example.Task'; Path = $TestDrive; Config = $config }
      Set-Content "$TestDrive/Script.ps1" ''
      Set-Content "$TestDrive/Ice.ps1" 'param($Target, $Lookup, $Fields, $Response) return @{}'
      $initial = New-DumplingsPackageTaskContext -Properties $properties
      $contexts.Add($initial)
      $initial.CurrentState.Version = '2.0'
      $target = @{ PackageIdentifier = 'Example.Task'; PackageVersion = '2.0'; SourceVersion = '2.0'; PackageLocale = 'en-US' }
      Register-DumplingsTaskIce $initial $target @{ currentVersion = '1.0' }
      Write-DumplingsTaskSnapshot $initial $initial.CurrentState
      $snapshot = (Get-FileHash "$TestDrive/Log_1.yaml").Hash
      Mock Write-DumplingsTaskWarning -ModuleName TaskIce {}
      Mock Submit-DumplingsIceMetadata -ModuleName WinGetSubmission { throw 'Simulated lost GitHub response' }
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
          Mock Submit-DumplingsIceMetadata -ModuleName WinGetSubmission { 'Delivered' }
        }
        Invoke-DumplingsTaskIce $context $run
      }
      $persisted = (Get-Content "$TestDrive/Data.yaml" -Raw | ConvertFrom-Yaml).PendingMetadata[0]
      $persisted.DeliveryStatus | Should -Be 'Delivered'
      $persisted.RemainingRuns | Should -Be 1
      (Get-FileHash "$TestDrive/Log_1.yaml").Hash | Should -Be $snapshot
      Should -Invoke Submit-DumplingsIceMetadata -ModuleName WinGetSubmission -Times 2 -Exactly
      Should -Invoke Write-DumplingsTaskWarning -ModuleName TaskIce -Times 1 -Exactly
    } finally {
      foreach ($context in $contexts) { $context.ArtifactOwner.Dispose() }
      $Global:DumplingsPreference = $pref
    }
  }
}
