#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

Describe 'Native task context factories' {
  BeforeAll {
    $moduleRoot = (Get-Item -LiteralPath (Join-Path $PSScriptRoot '../..')).FullName
    Import-Module (Join-Path $moduleRoot 'Plugins/Task.Commands/Libraries/Tasks/TaskArtifactOwner.psm1') -Global -ErrorAction Stop
    foreach ($kind in 'Simple', 'Package') {
      Import-Module (Join-Path $moduleRoot "Plugins/Task.$kind/Task.$kind.psm1") -ErrorAction Stop
    }
    $taskDirectory = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'task [fixture]')).FullName
    [IO.File]::WriteAllText((Join-Path $taskDirectory 'Script.ps1'), 'throw "Do not execute a script during construction."')
    [IO.File]::WriteAllText((Join-Path $taskDirectory 'Config.yaml'), "Skip: true`nNotes: loaded from YAML`n")
  }

  It 'returns a data-only simple task using supplied or on-disk configuration' {
    $properties = @{ Name = 'Fixture.Simple'; Path = $taskDirectory }
    $disk = New-DumplingsSimpleTaskContext -Properties $properties
    $disk | Should -BeOfType ([pscustomobject])
    $disk.Type | Should -BeExactly 'SimpleTask'
    $disk.Name | Should -BeExactly $properties.Name
    $disk.Path | Should -BeExactly $taskDirectory
    $disk.ScriptPath | Should -BeExactly (Join-Path $taskDirectory 'Script.ps1')
    $disk.Config.Skip | Should -BeTrue
    $disk.InvocationSucceeded | Should -BeFalse
    $disk.InvocationSkipped | Should -BeFalse
    $disk.PSObject.Properties['ArtifactOwner'] | Should -BeNullOrEmpty
    $disk.PSObject.Methods.Where({ $_.MemberType -eq 'ScriptMethod' }) | Should -BeNullOrEmpty
    $dictionary = [Collections.Generic.Dictionary[string, object]]::new()
    $dictionary.Add('Name', $properties.Name)
    $dictionary.Add('Path', $properties.Path)
    $dictionary.Add('Config', @{})
    $explicit = New-DumplingsSimpleTaskContext -Properties $dictionary
    $explicit.Config.Count | Should -Be 0
  }

  It 'requires a named directory with a script and a dictionary config for <Constructor>' -ForEach @(
    @{ Constructor = 'New-DumplingsSimpleTaskContext' }
    @{ Constructor = 'New-DumplingsPackageTaskContext' }
  ) {
    { & $Constructor -Properties @{ Name = ' '; Path = $taskDirectory } } | Should -Throw '*Name must be a nonempty string*'
    { & $Constructor -Properties @{ Name = 'Fixture'; Path = (Join-Path $taskDirectory 'Script.ps1') } } | Should -Throw '*Path must be a filesystem directory*'
    { & $Constructor -Properties @{ Name = 'Fixture'; Path = $TestDrive } } | Should -Throw '*task script was not found*'
    { & $Constructor -Properties @{ Name = 'Fixture'; Path = $taskDirectory; Config = @('wrong shape') } } | Should -Throw '*Config must be a dictionary*'
  }

  It 'initializes independent package state, notes and typed messaging storage' {
    $config = [Collections.Generic.Dictionary[string, object]]::new()
    $config.Add('Notes', 'first log')
    $properties = @{ Name = 'Fixture.Package'; Path = $taskDirectory; Config = $config }
    $first = New-DumplingsPackageTaskContext -Properties $properties
    $second = New-DumplingsPackageTaskContext -Properties $properties
    try {
      $first.Type | Should -BeExactly 'PackageTask'
      $first.Status | Should -Be @('New')
      $first.Logs | Should -Be @('first log')
      $first.MessageEnabled | Should -BeFalse
      $first.MessageSession | Should -BeNullOrEmpty
      $first.MessageSessionGeneration | Should -BeOfType ([long])
      $first.PSObject.Properties['PendingTaskUpdate'].Value | Should -BeNullOrEmpty
      $first.PSObject.Methods.Where({ $_.MemberType -eq 'ScriptMethod' }) | Should -BeNullOrEmpty
      $first.ArtifactOwner | Should -BeOfType ([IDisposable])
      [object]::ReferenceEquals($first.InstallerFiles, $first.ArtifactOwner.InstallerFiles) | Should -BeTrue
      [object]::ReferenceEquals($first.InstallerFiles, $second.InstallerFiles) | Should -BeFalse
      $first.CurrentState.Version = '2'
      $first.Logs.Add('local log')
      $first.LastState.Version | Should -BeNullOrEmpty
      $second.CurrentState.Version | Should -BeNullOrEmpty
      $second.Logs | Should -Be @('first log')
    } finally {
      $first.ArtifactOwner.Dispose()
      $second.ArtifactOwner.Dispose()
    }
  }

  It 'reads persisted state without marking an existing package as new' {
    $directory = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'existing task')).FullName
    [IO.File]::WriteAllText((Join-Path $directory 'Script.ps1'), '')
    [IO.File]::WriteAllText((Join-Path $directory 'State.yaml'), "Version: '1.2.3'`nEvidence: retained`n")
    $task = New-DumplingsPackageTaskContext -Properties @{ Name = 'Fixture.Existing'; Path = $directory; Config = @{} }
    try {
      $task.Status | Should -BeNullOrEmpty
      $task.LastState.Version | Should -BeExactly '1.2.3'
      $task.LastState.Evidence | Should -BeExactly 'retained'
      $task.LastState.Installer | Should -HaveCount 0
      $task.LastState.Locale | Should -HaveCount 0
    } finally { $task.ArtifactOwner.Dispose() }
  }
}
