#Requires -Version 7.6
# SPDX-License-Identifier: Apache-2.0

Describe 'Native task context factories' {
  BeforeAll {
    . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin Task.Package, Task.Simple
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
    $disk.Logs | Should -Be @('loaded from YAML')
    $disk.PSObject.Properties['ArtifactOwner'] | Should -BeNullOrEmpty
    $disk.PSObject.Properties['MessageEnabled'] | Should -BeNullOrEmpty
    $disk.PSObject.Methods.Where({ $_.MemberType -eq 'ScriptMethod' }) | Should -BeNullOrEmpty
    $dictionary = [Collections.Generic.Dictionary[string, object]]::new()
    $dictionary.Add('Name', $properties.Name)
    $dictionary.Add('Path', $properties.Path)
    $dictionary.Add('Config', @{})
    $explicit = New-DumplingsSimpleTaskContext -Properties $dictionary
    $explicit.Config.Count | Should -Be 0
    $explicit.Logs.Count | Should -Be 0
    $explicit.Logs.Add('isolated simple log')
    $disk.Logs | Should -Be @('loaded from YAML')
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
    [IO.File]::WriteAllText((Join-Path $directory 'Log_1.yaml'), "StateFormat: 2`nState:`n  Version: '1.2.3'`n  Evidence: retained`n")
    $task = New-DumplingsPackageTaskContext -Properties @{ Name = 'Fixture.Existing'; Path = $directory; Config = @{} }
    try {
      $task.Status | Should -BeNullOrEmpty
      $task.LastState.Version | Should -BeExactly '1.2.3'
      $task.LastState.Evidence | Should -BeExactly 'retained'
      $task.LastState.Installer | Should -HaveCount 0
      $task.LastState.Locale | Should -HaveCount 0
    } finally { $task.ArtifactOwner.Dispose() }
  }

  It 'creates in-memory dynamic SimpleTask and PackageTask contexts without disk files' {
    $simple = New-DumplingsSimpleTaskContext -Properties @{
      Name       = 'Fixture.DynamicSimple'
      Path       = $null
      Config     = @{ Type = 'SimpleTask'; Tag = 'dyn' }
      ScriptText = 'param($Context); $Context.Data.Count'
      Data       = @{ Count = 3 }
      ParentTask = 'Fixture.Parent'
      IsDynamic  = $true
    }
    $simple.Path | Should -BeNullOrEmpty
    $simple.ScriptPath | Should -BeNullOrEmpty
    $simple.ScriptText | Should -BeExactly 'param($Context); $Context.Data.Count'
    $simple.IsDynamic | Should -BeTrue
    $simple.ParentTask | Should -BeExactly 'Fixture.Parent'
    $simple.Data.Count | Should -Be 3
    $simple.Logs.Count | Should -Be 0
    $simple.Logs.Add('dyn log')
    $simple.Logs | Should -Be @('dyn log')

    $pkg = New-DumplingsPackageTaskContext -Properties @{
      Name         = 'Fixture.DynamicPackage#archive-1.0'
      Path         = $null
      Config       = @{ Type = 'PackageTask'; WinGetIdentifier = 'Fixture.App'; IgnorePRCheck = $true }
      ScriptText   = 'param($Context); $Context.CurrentState.Version'
      InitialState = [ordered]@{ Version = '1.0.0'; Installer = @(@{ InstallerUrl = 'https://example.invalid/archive/1.0.0.exe' }) }
      LastState    = [ordered]@{ Version = '0.9.0' }
      ParentTask   = 'Fixture.App'
      IsDynamic    = $true
    }
    try {
      $pkg.Path | Should -BeNullOrEmpty
      $pkg.ScriptPath | Should -BeNullOrEmpty
      $pkg.IsDynamic | Should -BeTrue
      $pkg.Config.IgnorePRCheck | Should -BeTrue
      $pkg.CurrentState.Version | Should -BeExactly '1.0.0'
      $pkg.CurrentState.Installer[0].InstallerUrl | Should -BeExactly 'https://example.invalid/archive/1.0.0.exe'
      $pkg.LastState.Version | Should -BeExactly '0.9.0'
      $pkg.Status | Should -BeNullOrEmpty
      $pkg.ArtifactOwner | Should -BeOfType ([IDisposable])
    } finally {
      $pkg.ArtifactOwner.Dispose()
    }
  }
}
