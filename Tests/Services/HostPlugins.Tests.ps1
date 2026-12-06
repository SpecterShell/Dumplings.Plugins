#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

Describe 'Cordis Host.* plugins and Lazy pipeline activation' {
  BeforeAll {
    $Script:PluginsRoot = (Resolve-Path (Join-Path $PSScriptRoot '../../Plugins')).Path
    $Script:CoreRoot = (Resolve-Path (Join-Path $PSScriptRoot '../../../../Core')).Path

    Import-Module (Join-Path $Script:CoreRoot 'Libraries/Framework.psm1') -Force -ErrorAction Stop
    Import-Module (Join-Path $Script:CoreRoot 'Libraries/Execution.psm1') -Force -ErrorAction Stop
    Import-Module (Join-Path $Script:CoreRoot 'Libraries/Logging.psm1') -Force -ErrorAction Stop
    Import-Module (Join-Path $Script:CoreRoot 'Libraries/PluginRuntime.psm1') -Force -ErrorAction Stop
    Import-Module (Join-Path $Script:PluginsRoot 'Installer.Toolkit/Libraries/Infrastructure/Runtime.psm1') -Force -ErrorAction Stop
    Import-Module (Join-Path $Script:PluginsRoot 'Installer.Toolkit/Libraries/Infrastructure/InstallerFamilyRegistry.psm1') -Force -ErrorAction Stop

    function Script:New-TestHostPluginDef {
      param([Parameter(Mandatory)][string]$PluginId, [hashtable]$Config = @{})
      $RuntimePath = Join-Path $Script:PluginsRoot "$PluginId/Runtime.ps1"
      $Def = & $RuntimePath
      @{
        Id       = $PluginId
        Provides = @($Def.Provides)
        Requires = $Def.Requires
        Apply    = $Def.Apply
        Config   = $Config
      }
    }
  }

  It 'Host.Environment loads .env, respects OverrideExisting, and restores on dispose' {
    $Dir = Join-Path $TestDrive 'host-env'
    $null = New-Item -ItemType Directory -Path $Dir -Force
    [IO.File]::WriteAllText((Join-Path $Dir '.env'), "DUMPLINGS_TEST_ENV_A=hello`r`nDUMPLINGS_TEST_ENV_B='quoted value'`r`n")
    [Environment]::SetEnvironmentVariable('DUMPLINGS_TEST_ENV_A', [NullString]::Value)
    [Environment]::SetEnvironmentVariable('DUMPLINGS_TEST_ENV_B', 'existing')

    try {
      $HostCtx = [ordered]@{ RootPath = $Dir }
      $CoreDef = @{ Id = 'Core.Host'; Provides = @('core.host'); Apply = { param($Ctx) $Ctx.Provide('core.host', $HostCtx) }.GetNewClosure() }
      $EnvDef = New-TestHostPluginDef -PluginId 'Host.Environment' -Config @{ ForceUtf8Console = $false }
      $Rt = Start-DumplingsPluginRuntime -Plugin @($CoreDef, $EnvDef) -Confirm:$false
      try {
        $Svc = $Rt.Registry.Resolve('host.environment', '')
        $Svc.LoadedKeys | Should -Contain 'DUMPLINGS_TEST_ENV_A'
        $Svc.LoadedKeys | Should -Not -Contain 'DUMPLINGS_TEST_ENV_B'
        [Environment]::GetEnvironmentVariable('DUMPLINGS_TEST_ENV_A') | Should -Be 'hello'
        [Environment]::GetEnvironmentVariable('DUMPLINGS_TEST_ENV_B') | Should -Be 'existing'
      } finally {
        $Rt.Dispose()
      }
      [Environment]::GetEnvironmentVariable('DUMPLINGS_TEST_ENV_A') | Should -BeNullOrEmpty
      [Environment]::GetEnvironmentVariable('DUMPLINGS_TEST_ENV_B') | Should -Be 'existing'
    } finally {
      [Environment]::SetEnvironmentVariable('DUMPLINGS_TEST_ENV_A', [NullString]::Value)
      [Environment]::SetEnvironmentVariable('DUMPLINGS_TEST_ENV_B', [NullString]::Value)
    }
  }

  It 'Host.Preferences loads Preference.yaml, overlays CLI Params, and restores globals on dispose' {
    $Dir = Join-Path $TestDrive 'host-pref'
    $null = New-Item -ItemType Directory -Path $Dir -Force
    [IO.File]::WriteAllText((Join-Path $Dir 'Preference.yaml'), "ThrottleLimit: 4`r`nCustomFlag: false`r`n")

    $PriorPref = Get-Variable -Name DumplingsPreference -Scope Global -ValueOnly -ErrorAction Ignore
    $HostCtx = [ordered]@{ RootPath = $Dir; Params = @('-CustomFlag', '-Extra', '42') }
    $CoreDef = @{ Id = 'Core.Host'; Provides = @('core.host'); Apply = { param($Ctx) $Ctx.Provide('core.host', $HostCtx) }.GetNewClosure() }
    $PrefDef = New-TestHostPluginDef -PluginId 'Host.Preferences' -Config @{ InstallMissingModules = $false }
    $Rt = Start-DumplingsPluginRuntime -Plugin @($CoreDef, $PrefDef) -Confirm:$false
    try {
      $Svc = $Rt.Registry.Resolve('host.preferences', '')
      (& $Svc.Get 'ThrottleLimit') | Should -Be 4
      (& $Svc.Get 'CustomFlag') | Should -BeTrue
      (& $Svc.Get 'Extra') | Should -Be '42'
      $HostCtx['Preference']['Extra'] | Should -Be '42'
    } finally {
      $Rt.Dispose()
    }
    (Get-Variable -Name DumplingsPreference -Scope Global -ValueOnly -ErrorAction Ignore) | Should -Be $PriorPref
  }

  It 'Host.Secrets loads env YAML + Secret.yaml overlay and restores globals on dispose' {
    $Dir = Join-Path $TestDrive 'host-secret'
    $null = New-Item -ItemType Directory -Path $Dir -Force
    [IO.File]::WriteAllText((Join-Path $Dir 'Secret.yaml'), "FileKey: from-file`r`nSharedKey: file-wins`r`n")
    [Environment]::SetEnvironmentVariable('DUMPLINGS_TEST_SECRET_VAR', "EnvKey: from-env`nSharedKey: env-loses")

    try {
      $PriorSec = Get-Variable -Name DumplingsSecret -Scope Global -ValueOnly -ErrorAction Ignore
      $HostCtx = [ordered]@{ RootPath = $Dir }
      $CoreDef = @{ Id = 'Core.Host'; Provides = @('core.host'); Apply = { param($Ctx) $Ctx.Provide('core.host', $HostCtx) }.GetNewClosure() }
      $SecDef = New-TestHostPluginDef -PluginId 'Host.Secrets' -Config @{ EnvVariable = 'DUMPLINGS_TEST_SECRET_VAR' }
      $Rt = Start-DumplingsPluginRuntime -Plugin @($CoreDef, $SecDef) -Confirm:$false
      try {
        $Svc = $Rt.Registry.Resolve('host.secrets', '')
        (& $Svc.Get 'EnvKey') | Should -Be 'from-env'
        (& $Svc.Get 'FileKey') | Should -Be 'from-file'
        (& $Svc.Get 'SharedKey') | Should -Be 'file-wins'
        $Svc.Keys | Should -Contain 'FileKey'
      } finally {
        $Rt.Dispose()
      }
      (Get-Variable -Name DumplingsSecret -Scope Global -ValueOnly -ErrorAction Ignore) | Should -Be $PriorSec
    } finally {
      [Environment]::SetEnvironmentVariable('DUMPLINGS_TEST_SECRET_VAR', $null)
    }
  }

  It 'Host.Logging and Host.Telemetry register services and export telemetry on host:stopping' {
    $Dir = Join-Path $TestDrive 'host-telemetry'
    $null = New-Item -ItemType Directory -Path $Dir -Force
    $HostCtx = [ordered]@{
      RootPath           = $Dir
      OutputPath         = $Dir
      MeasurePerformance = $true
      Storage            = [hashtable]::Synchronized(@{})
      Performance        = $null
    }
    $CoreDef = @{ Id = 'Core.Host'; Provides = @('core.host'); Apply = { param($Ctx) $Ctx.Provide('core.host', $HostCtx) }.GetNewClosure() }
    $LogDef = New-TestHostPluginDef -PluginId 'Host.Logging' -Config @{ DefaultLevel = 'Warning'; Identifier = @('TestHost') }
    $TelDef = New-TestHostPluginDef -PluginId 'Host.Telemetry' -Config @{ OutputFileName = 'perf-test.json' }
    $Rt = Start-DumplingsPluginRuntime -Plugin @($CoreDef, $LogDef, $TelDef) -Confirm:$false
    try {
      $LogSvc = $Rt.Registry.Resolve('host.logger', '')
      $LogSvc.DefaultLevel | Should -Be 'Warning'
      $Global:DumplingsLogIdentifier | Should -Be @('TestHost')

      $TelSvc = $Rt.Registry.Resolve('host.telemetry', '')
      $TelSvc.Enabled | Should -BeTrue
      $TelSvc.Recorder | Should -Not -BeNullOrEmpty
      $HostCtx['Storage']['__DumplingsPerformance'] | Should -Be $TelSvc.Recorder

      Invoke-DumplingsPluginHook -Runtime $Rt -Name 'host:stopping' -Context $HostCtx -Reverse
      Test-Path -LiteralPath (Join-Path $Dir 'perf-test.json') | Should -BeTrue
    } finally {
      $Rt.Dispose()
    }
    $HostCtx['Storage'].ContainsKey('__DumplingsPerformance') | Should -BeFalse
  }

  It 'New-InstallerPipelinePluginDefinition defers LoadModules until first Analyze call' {
    $Pipeline = New-InstallerPipeline
    $LoadCalls = @{ Count = 0 }
    $FakeContext = [pscustomobject]@{
      Id       = 'Installer.FakeLazy'
      Services = @{ 'installer.pipeline' = $Pipeline }
    }
    $FakeContext | Add-Member -MemberType ScriptMethod -Name LoadModules -Value { $LoadCalls.Count++ }.GetNewClosure()
    $FakeContext | Add-Member -MemberType ScriptMethod -Name Effect -Value { param($Fn) & $Fn $FakeContext }.GetNewClosure()

    $Def = New-InstallerPipelinePluginDefinition -Descriptor @{
      Id      = 'FakeLazy'
      Tier    = 'Known'
      Analyze = { param($Ctx) "analyzed:$($Ctx.Name)" }
    }
    & $Def.Apply $FakeContext @{}
    $LoadCalls.Count | Should -Be 0

    $Desc = $Pipeline.GetDescriptors('Known') | Where-Object Id -ceq 'FakeLazy' | Select-Object -First 1
    $Desc | Should -Not -BeNullOrEmpty
    (& $Desc.Analyze @{ Name = 'pkg' }) | Should -Be 'analyzed:pkg'
    $LoadCalls.Count | Should -Be 1

    (& $Desc.Analyze @{ Name = 'pkg2' }) | Should -Be 'analyzed:pkg2'
    $LoadCalls.Count | Should -Be 1
  }
}
