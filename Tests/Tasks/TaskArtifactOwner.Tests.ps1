# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'Pester shares setup variables across test blocks.')]
param()

Describe 'Task artifact ownership and decisions' -Tag Unit, Offline {
  BeforeAll {
    . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin Task.Package
    function Get-LifecycleTestContext {
      $Owner = New-DumplingsTaskArtifactOwner
      [pscustomobject]@{
        ArtifactOwner = $Owner; InstallerFiles = $Owner.InstallerFiles; InstallerFileEvidence = @{}
        CurrentState = [ordered]@{ Version = '1.0'; Installer = @(); Locale = @() }
        LastState = $null; Config = @{}; Status = [Collections.Generic.List[string]]::new()
        Logs = [Collections.Generic.List[string]]::new(); MessageEnabled = $false; Effects = [Collections.Generic.List[string]]::new()
      }
    }
  }
  BeforeEach {
    $Task = Get-LifecycleTestContext
    $Url = 'https://example.test/installer.exe'
    $Candidate = [ordered]@{ Installer = @([ordered]@{ InstallerUrl = $Url }); Locale = @() }
    $Options = @{
      Validator = 'Hash'; RequestKey = 'offline'
      Download    = {
        param($Uri, $Destination)
        $null = $Uri
        [IO.File]::WriteAllText($Destination, '2.0')
        @{ Path = $Destination }
      }
      ReadVersion = { param($Path) [IO.File]::ReadAllText($Path) }
    }
    $Downloads = [Collections.Generic.List[string]]::new()
    Mock New-TempFile -ModuleName InstallerTracking {
      $Path = Join-Path $TestDrive "download [$($Downloads.Count)].bin"
      $Downloads.Add($Path)
      $Path
    }
    Mock Show-DumplingsTaskState -ModuleName TaskUpdate { $Context.Effects.Add('Print') }
    Mock Write-DumplingsTaskState -ModuleName TaskUpdate { $Context.Effects.Add('Write') }
    Mock Send-DumplingsTaskMessage -ModuleName TaskUpdate { $Context.Effects.Add('Message') }
    Mock Submit-DumplingsTaskManifest -ModuleName TaskUpdate { $Context.Effects.Add('Submit') }
  }
  AfterEach { $Task.ArtifactOwner.Dispose() }

  It 'resolves manual cache assignments at registration and disposes their literal files once' {
    $Task | Should -Not -BeOfType ([IDisposable])
    $File = Join-Path $TestDrive 'manual [1].bin'
    $Decoy = Join-Path $TestDrive 'manual 1.bin'
    [IO.File]::WriteAllText($File, 'owned')
    [IO.File]::WriteAllText($Decoy, 'not owned')
    Push-Location -LiteralPath $TestDrive
    try { $Task.InstallerFiles[$Url] = './manual [1].bin' } finally { Pop-Location }
    $Task.InstallerFiles[$Url] | Should -BeExactly $File
    $Task.ArtifactOwner.Dispose()
    $Task.ArtifactOwner.Dispose()
    Test-Path -LiteralPath $File | Should -BeFalse
    [IO.File]::ReadAllText($Decoy) | Should -BeExactly 'not owned'
  }

  It 'disposes owned files from another runspace without invoking the path resolver' {
    $File = Join-Path $TestDrive 'cross-runspace [1].bin'
    [IO.File]::WriteAllText($File, 'owned')
    $Task.InstallerFiles[$Url] = $File
    $Owner = $Task.ArtifactOwner
    $Job = Start-ThreadJob -ScriptBlock {
      $ThreadOwner = $using:Owner
      $ThreadOwner.Dispose()
    }
    try {
      Receive-Job -Job $Job -Wait -ErrorAction Stop
      $Job.State | Should -Be 'Completed'
    } finally {
      Remove-Job -Job $Job -Force
    }
    $Task.ArtifactOwner.IsDisposed | Should -BeTrue
    Test-Path -LiteralPath $File | Should -BeFalse
  }

  It 'releases a superseded pending download and adopts only the latest decision' {
    $First = Get-DumplingsTaskUpdate -Context $Task -CurrentState $Candidate -InstallerTracking $Options
    $Task.InstallerFiles.Count | Should -Be 0
    Test-Path -LiteralPath $Downloads[0] | Should -BeTrue
    $Next = Get-DumplingsTaskUpdate -Context $Task -CurrentState $Candidate -InstallerTracking $Options
    Test-Path -LiteralPath $Downloads[0] | Should -BeFalse
    Test-Path -LiteralPath $Downloads[1] | Should -BeTrue
    { Complete-DumplingsTaskUpdate -Context $Task -Update $First } | Should -Throw '*superseded*'
    $Other = Get-LifecycleTestContext
    try { { Complete-DumplingsTaskUpdate -Context $Other -Update $Next } | Should -Throw '*another task*' }
    finally { $Other.ArtifactOwner.Dispose() }
    Complete-DumplingsTaskUpdate -Context $Task -Update $Next
    Complete-DumplingsTaskUpdate -Context $Task -Update $Next
    $Task.Effects.ToArray() | Should -Be @('Print', 'Write')
    $Task.InstallerFiles[$Url] | Should -BeExactly $Downloads[1]
    $Task.InstallerFileEvidence[$Downloads[1]].Sha256 | Should -BeExactly $Next.Artifacts[0].Sha256
    $Task.ArtifactOwner.Dispose()
    Test-Path -LiteralPath $Downloads[1] | Should -BeFalse
  }

  It 'rolls back a failed registration without disturbing the current ticket or the borrowed input' {
    $Current = Get-DumplingsTaskUpdate -Context $Task -CurrentState $Candidate -InstallerTracking $Options
    Mock Add-Member -ModuleName TaskUpdate -ParameterFilter { $NotePropertyMembers } {
      Microsoft.PowerShell.Utility\Add-Member -InputObject $InputObject -NotePropertyMembers $NotePropertyMembers -Force
    }
    Mock Add-Member -ModuleName TaskUpdate -ParameterFilter { $NotePropertyName -eq 'PendingTaskUpdate' } { throw 'registration failed' }
    { Get-DumplingsTaskUpdate -Context $Task -CurrentState $Candidate -InstallerTracking $Options } | Should -Throw '*registration failed*'
    [object]::ReferenceEquals($Task.PendingTaskUpdate, $Current) | Should -BeTrue
    Test-Path -LiteralPath $Downloads[0] | Should -BeTrue
    Test-Path -LiteralPath $Downloads[1] | Should -BeFalse

    $Borrowed = Join-Path $TestDrive 'external [1].bin'
    [IO.File]::WriteAllText($Borrowed, '2.0')
    $Options.Download = { @{ Path = $Borrowed } }.GetNewClosure()
    { Get-DumplingsTaskUpdate -Context $Task -CurrentState $Candidate -InstallerTracking $Options } | Should -Throw '*registration failed*'
    $Task.ArtifactOwner.Dispose()
    [IO.File]::ReadAllText($Borrowed) | Should -BeExactly '2.0'
  }

  It 'retains a borrowed callback path registered under another URL before completing the decision' {
    $Manual = Join-Path $TestDrive 'old [machine].bin'
    $Borrowed = Join-Path $TestDrive 'borrowed [machine].bin'
    [IO.File]::WriteAllText($Manual, 'old')
    [IO.File]::WriteAllText($Borrowed, '2.0')
    $Task.InstallerFiles[$Url] = $Manual
    $Options.Download = { @{ Path = $Borrowed } }.GetNewClosure()
    $Decision = Get-DumplingsTaskUpdate -Context $Task -CurrentState $Candidate -InstallerTracking $Options
    $Task.InstallerFiles['another-url'] = $Borrowed
    Complete-DumplingsTaskUpdate -Context $Task -Update $Decision
    $Task.InstallerFiles[$Url] | Should -BeExactly $Borrowed
    $Task.ArtifactOwner.BorrowedTrackingFiles.Contains($Borrowed) | Should -BeTrue
    $Task.ArtifactOwner.Dispose()
    Test-Path -LiteralPath $Manual | Should -BeFalse
    [IO.File]::ReadAllText($Borrowed) | Should -BeExactly '2.0'
  }

  It 'preserves pending decisions independently of Compare-PackageTaskState' {
    $Existing = Get-DumplingsTaskUpdate -Context $Task
    $Task.LastState = @{ Version = '1.0'; Installer = @() }
    $Task.CurrentState.Version = '2.0'
    $Changes = @(Compare-PackageTaskState -CurrentState $Task.CurrentState -LastState $Task.LastState -New $false -Force $false -CheckVersionOnly $false)
    (@($Changes | ForEach-Object { $_.Flags } | Where-Object { $_ }) -join '|') | Should -BeExactly 'Updated'
    $Changes[0].Message | Should -Match '^Updated: 1\.0 .* 2\.0$'
    [object]::ReferenceEquals($Task.PendingTaskUpdate, $Existing) | Should -BeTrue
    $Task.Effects | Should -BeNullOrEmpty
  }

  It 'does not replay a completed decision after an effect fails' {
    Mock Write-DumplingsTaskState -ModuleName TaskUpdate {
      $Context.Effects.Add('Write')
      throw 'synthetic write failure'
    }
    $Decision = Get-DumplingsTaskUpdate -Context $Task
    { Complete-DumplingsTaskUpdate -Context $Task -Update $Decision } | Should -Throw '*synthetic write failure*'
    Complete-DumplingsTaskUpdate -Context $Task -Update $Decision
    $Decision.Completed | Should -BeTrue
    $Task.Effects.ToArray() | Should -Be @('Print', 'Write')
  }
}
