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

  It 'Host.Telemetry stays idle when disabled and exports unified stage, memory, CPU, GC, and thread-pool telemetry when enabled' {
    $Dir = Join-Path $TestDrive 'host-telemetry-unified'
    $null = New-Item -ItemType Directory -Path $Dir -Force

    # Disabled by default when MeasurePerformance is false
    $IdleCtx = [ordered]@{
      RootPath           = $Dir
      OutputPath         = $Dir
      MeasurePerformance = $false
      Storage            = [hashtable]::Synchronized(@{})
      Performance        = $null
    }
    $CoreIdle = @{ Id = 'Core.Host'; Provides = @('core.host'); Apply = { param($Ctx) $Ctx.Provide('core.host', $IdleCtx) }.GetNewClosure() }
    $IdleDef = New-TestHostPluginDef -PluginId 'Host.Telemetry' -Config @{}
    $RtIdle = Start-DumplingsPluginRuntime -Plugin @($CoreIdle, $IdleDef) -Confirm:$false
    try {
      $Svc = $RtIdle.Registry.Resolve('host.telemetry', '')
      $Svc.Enabled | Should -BeFalse
      $Svc.Recorder | Should -BeNullOrEmpty
      $Svc.Sampler | Should -BeNullOrEmpty
      $IdleCtx['Storage'].ContainsKey('__DumplingsPerformance') | Should -BeFalse
      $IdleCtx['Storage'].ContainsKey('__DumplingsTelemetrySampler') | Should -BeFalse
      Invoke-DumplingsPluginHook -Runtime $RtIdle -Name 'host:bootstrap' -Context $IdleCtx
      Invoke-DumplingsPluginHook -Runtime $RtIdle -Name 'host:stopping' -Context $IdleCtx -Reverse
      Test-Path -LiteralPath (Join-Path $Dir 'performance.json') | Should -BeFalse
      Test-Path -LiteralPath (Join-Path $Dir 'telemetry-samples.jsonl') | Should -BeFalse
    } finally {
      $RtIdle.Dispose()
    }

    # Enabled via config with fast interval, incremental JSONL flush, and tight MaxSamples cap
    $ActiveCtx = [ordered]@{
      RootPath           = $Dir
      OutputPath         = $Dir
      MeasurePerformance = $false
      Storage            = [hashtable]::Synchronized(@{})
      Performance        = $null
    }
    $CoreActive = @{ Id = 'Core.Host'; Provides = @('core.host'); Apply = { param($Ctx) $Ctx.Provide('core.host', $ActiveCtx) }.GetNewClosure() }
    $ActiveDef = New-TestHostPluginDef -PluginId 'Host.Telemetry' -Config @{
      Enabled          = $true
      SampleIntervalMs = 100
      MaxSamples       = 10
      WriteSamples     = $true
      OutputFileName   = 'perf-unified.json'
      SamplesFileName  = 'perf-samples.jsonl'
      ConsoleHeartbeat = $false
    }
    $RtActive = Start-DumplingsPluginRuntime -Plugin @($CoreActive, $ActiveDef) -Confirm:$false
    try {
      $Svc = $RtActive.Registry.Resolve('host.telemetry', '')
      $Svc.Enabled | Should -BeTrue
      $Svc.Recorder | Should -Not -BeNullOrEmpty
      $Svc.Sampler | Should -Not -BeNullOrEmpty
      $ActiveCtx['Storage']['__DumplingsPerformance'] | Should -Be $Svc.Recorder
      $ActiveCtx['Storage']['__DumplingsTelemetrySampler'] | Should -Be $Svc.Sampler

      Invoke-DumplingsPluginHook -Runtime $RtActive -Name 'host:bootstrap' -Context $ActiveCtx
      $Svc.Sampler.RecordTaskTiming('Fast.Task', 12.5, 'Succeeded', 'DumplingsWok0')
      $Svc.Sampler.RecordTaskTiming('Slow.Task', 4321.25, 'Succeeded', 'DumplingsWok1')
      $Svc.Sampler.RecordTaskStart('InFlight.Task', 'DumplingsWok2')
      for ($i = 0; $i -lt 11; $i++) {
        $null = & $Svc.SampleNow 'manual'
      }
      $Svc.Sampler.RecordTaskComplete('InFlight.Task', 'Succeeded')
      Start-Sleep -Milliseconds 150
      # Incremental samples file should already exist before host:stopping
      Test-Path -LiteralPath (Join-Path $Dir 'perf-samples.jsonl') | Should -BeTrue

      Invoke-DumplingsPluginHook -Runtime $RtActive -Name 'host:stopping' -Context $ActiveCtx -Reverse

      $SummaryPath = Join-Path $Dir 'perf-unified.json'
      $SamplesPath = Join-Path $Dir 'perf-samples.jsonl'
      Test-Path -LiteralPath $SummaryPath | Should -BeTrue
      Test-Path -LiteralPath $SamplesPath | Should -BeTrue

      $Summary = Get-Content -LiteralPath $SummaryPath -Raw | ConvertFrom-Json -AsHashtable
      $Summary.SchemaVersion | Should -Be 2
      $Summary.PeakWorkingSetBytes | Should -BeGreaterThan 0
      $Summary.System.ProcessorCount | Should -BeGreaterThan 0
      $Summary.Sampling.RetainedSamples | Should -Be 10
      $Summary.Sampling.TotalSamples | Should -BeGreaterThan 10
      $Summary.Sampling.Truncated | Should -BeTrue
      $Summary.Baseline.Phase | Should -BeExactly 'bootstrap'
      $Summary.Final.Phase | Should -BeExactly 'stopping'
      $Summary.Peaks.WorkingSetBytes | Should -BeGreaterThan 0
      $Summary.Peaks.ManagedHeapBytes | Should -BeGreaterThan 0
      $Summary.Peaks.ThreadPoolThreadCount | Should -BeGreaterThan 0
      $Summary.Peaks.ContainsKey('ChildProcessCount') | Should -BeTrue
      $Summary.Peaks.ContainsKey('ChildWorkingSetBytes') | Should -BeTrue
      $Summary.Cpu.ContainsKey('AverageProcessCpuPercent') | Should -BeTrue
      $Summary.GcDelta.ContainsKey('Gen0') | Should -BeTrue
      $Summary.Disk.ContainsKey('MinFreeBytes') | Should -BeTrue
      $Summary.Disk.TotalBytes | Should -BeGreaterThan 0
      $Summary.TopSlowTasks.Count | Should -Be 3
      $Summary.TopSlowTasks[0].Task | Should -BeExactly 'Slow.Task'
      $Summary.TopSlowTasks[0].Worker | Should -BeExactly 'DumplingsWok1'
      $Summary.TopSlowTasks[0].ElapsedMs | Should -Be 4321.25
      $Summary.Sampling.ContainsKey('SlowTaskHeartbeatCount') | Should -BeTrue

      $SampleLines = @(Get-Content -LiteralPath $SamplesPath | Where-Object { $_ })
      $SampleLines.Count | Should -Be 10
      $FirstSample = $SampleLines[0] | ConvertFrom-Json -AsHashtable
      $FirstSample.Phase | Should -BeExactly 'bootstrap'
      $FirstSample.ContainsKey('ProcessCpuPercent') | Should -BeTrue
      $FirstSample.ContainsKey('SystemMemoryLoadPercent') | Should -BeTrue
      $FirstSample.ContainsKey('ThreadPoolPendingWorkItems') | Should -BeTrue
      $FirstSample.ContainsKey('ChildProcessCount') | Should -BeTrue
      $FirstSample.ContainsKey('DiskAvailableFreeBytes') | Should -BeTrue
      $FirstSample.ContainsKey('ActiveTaskCount') | Should -BeTrue
    } finally {
      $RtActive.Dispose()
    }
    $ActiveCtx['Storage'].ContainsKey('__DumplingsPerformance') | Should -BeFalse
    $ActiveCtx['Storage'].ContainsKey('__DumplingsTelemetrySampler') | Should -BeFalse
  }

  It 'Host.Telemetry subscribes via Core TaskObservers and emits [DumplingsWokN][TaskName] [Heartbeat] lines for long-running tasks' {
    $Dir = Join-Path $TestDrive 'host-telemetry-slow-heartbeat'
    $null = New-Item -ItemType Directory -Path $Dir -Force
    $Observers = New-DumplingsTaskObserverRegistry
    $Ctx = [ordered]@{
      RootPath           = $Dir
      OutputPath         = $Dir
      MeasurePerformance = $false
      Storage            = [hashtable]::Synchronized(@{})
      Performance        = $null
      TaskObservers      = $Observers
    }
    $CoreDef = @{ Id = 'Core.Host'; Provides = @('core.host'); Apply = { param($C) $C.Provide('core.host', $Ctx) }.GetNewClosure() }
    $TelDef = New-TestHostPluginDef -PluginId 'Host.Telemetry' -Config @{
      Enabled                      = $true
      SampleIntervalMs             = 100
      ConsoleHeartbeat             = $true
      ConsoleHeartbeatIntervalMs   = 60000
      SlowTaskHeartbeatThresholdMs = 150
      SlowTaskHeartbeatIntervalMs  = 200
      WriteSamples                 = $false
    }
    $OrigOut = [Console]::Out
    $Writer = [IO.StringWriter]::new()
    $Rt = Start-DumplingsPluginRuntime -Plugin @($CoreDef, $TelDef) -Confirm:$false
    try {
      $Observers.Count | Should -Be 1
      [Console]::SetOut($Writer)
      $Svc = $Rt.Registry.Resolve('host.telemetry', '')
      Invoke-DumplingsPluginHook -Runtime $Rt -Name 'host:bootstrap' -Context $Ctx
      $StartedAt = [Diagnostics.Stopwatch]::GetTimestamp()
      $Observers.NotifyStart('Contoso.SlowApp', 'DumplingsWok3', $StartedAt)
      Start-Sleep -Milliseconds 450
      $Observers.NotifyComplete('Contoso.SlowApp', 'DumplingsWok3', 'Succeeded', $StartedAt)
      Invoke-DumplingsPluginHook -Runtime $Rt -Name 'host:stopping' -Context $Ctx -Reverse
      $Snap = $Svc.Sampler.GetSnapshot()
      $Snap.SlowTaskHeartbeatCount | Should -BeGreaterOrEqual 1
      $Snap.TopSlowTasks.Count | Should -Be 1
      $Snap.TopSlowTasks[0].Task | Should -BeExactly 'Contoso.SlowApp'
      $Snap.TopSlowTasks[0].Worker | Should -BeExactly 'DumplingsWok3'
    } finally {
      [Console]::SetOut($OrigOut)
      $Writer.Dispose()
      $Rt.Dispose()
    }
    $Observers.Count | Should -Be 0
    $Captured = $Writer.ToString()
    $Captured | Should -Match '\[DumplingsWok3\]\[Contoso\.SlowApp\] \[Heartbeat\] Still running \(\d+s'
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
