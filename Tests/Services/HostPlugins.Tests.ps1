#Requires -Version 7.6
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

Describe 'Host.Telemetry live Telegram streaming' -Tag Unit {
  BeforeAll {
    $Script:PluginsRoot = (Resolve-Path (Join-Path $PSScriptRoot '../../Plugins')).Path
    $Script:CoreRoot = (Resolve-Path (Join-Path $PSScriptRoot '../../../../Core')).Path

    Import-Module (Join-Path $Script:CoreRoot 'Libraries/Framework.psm1') -ErrorAction Stop
    Import-Module (Join-Path $Script:CoreRoot 'Libraries/Execution.psm1') -ErrorAction Stop
    Import-Module (Join-Path $Script:CoreRoot 'Libraries/Logging.psm1') -ErrorAction Stop
    Import-Module (Join-Path $Script:CoreRoot 'Libraries/PluginRuntime.psm1') -ErrorAction Stop
    Import-Module (Join-Path $Script:CoreRoot 'Libraries/AssemblyCache.psm1') -ErrorAction Stop
    Import-Module (Join-Path $Script:PluginsRoot 'Network.Http/Libraries/Networking/Http.psm1') -ErrorAction Stop
    Import-Module (Join-Path $Script:PluginsRoot 'Network.Web/Libraries/Networking/Web.psm1') -ErrorAction Stop
    Import-Module (Join-Path $Script:PluginsRoot 'Content.Text/Libraries/Data/Text.psm1') -ErrorAction Stop
    Import-Module (Join-Path $Script:PluginsRoot 'Messaging.Core/Libraries/Messaging/Messaging.psm1') -ErrorAction Stop
    Import-Module (Join-Path $Script:PluginsRoot 'Messaging.Core/Libraries/Messaging/MessageQueue.psm1') -ErrorAction Stop
    Import-Module (Join-Path $Script:PluginsRoot 'Messaging.Telegram/Libraries/Messaging/Telegram.psm1') -ErrorAction Stop
    $null = Get-NetworkRateLimiter

    $SamplerSrc = Join-Path $Script:PluginsRoot 'Host.Telemetry/Source/Managed/Telemetry/TelemetrySampler.cs'
    $SinkSrc = Join-Path $Script:PluginsRoot 'Host.Telemetry/Source/Managed/Telemetry/TelemetryTelegramSink.cs'
    $null = Import-DumplingsManagedAssembly `
      -Name 'Dumplings.Host.Telemetry' `
      -Path @($SamplerSrc, $SinkSrc) `
      -RequiredType @(
        'Dumplings.Host.TelemetrySampler'
        'Dumplings.Host.TelemetrySample'
        'Dumplings.Host.TelemetrySnapshot'
        'Dumplings.Host.TelemetryTaskTiming'
        'Dumplings.Host.ITelemetryClock'
        'Dumplings.Host.SystemTelemetryClock'
        'Dumplings.Host.TelemetryTelegramSink'
      )

    if (-not ([Management.Automation.PSTypeName]'Dumplings.TestSupport.FakeTelemetryTelegramHandler').Type) {
      Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Net;
using System.Net.Http;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using Dumplings.Host;
using Dumplings.Networking;

namespace Dumplings.TestSupport
{
    public sealed class FakeNetworkClock : INetworkClock
    {
        private long _monoMs;

        public FakeNetworkClock(long initialMonoMs = 10000)
        {
            _monoMs = initialMonoMs;
        }

        public long MonotonicMilliseconds { get { return Interlocked.Read(ref _monoMs); } }
        public DateTimeOffset UtcNow { get { return new DateTimeOffset(2026, 12, 20, 12, 0, 0, TimeSpan.Zero).AddMilliseconds(Interlocked.Read(ref _monoMs)); } }

        public void AdvanceMs(long deltaMs)
        {
            Interlocked.Add(ref _monoMs, deltaMs);
        }

        public void Wait(TimeSpan delay, CancellationToken cancellationToken)
        {
            cancellationToken.ThrowIfCancellationRequested();
            if (delay > TimeSpan.Zero)
            {
                AdvanceMs((long)Math.Ceiling(delay.TotalMilliseconds));
            }
        }
    }

    public sealed class FakeTelemetryClock : ITelemetryClock
    {
        private long _monoMs;
        private long _utcTicks;

        public FakeTelemetryClock(long initialMonoMs = 10000)
        {
            _monoMs = initialMonoMs;
            _utcTicks = new DateTimeOffset(2026, 12, 20, 12, 0, 0, TimeSpan.Zero).UtcTicks;
        }

        public long MonotonicMilliseconds { get { return Interlocked.Read(ref _monoMs); } }
        public DateTimeOffset UtcNow { get { return new DateTimeOffset(Interlocked.Read(ref _utcTicks), TimeSpan.Zero); } }

        public void AdvanceMs(long deltaMs)
        {
            Interlocked.Add(ref _monoMs, deltaMs);
            Interlocked.Add(ref _utcTicks, deltaMs * TimeSpan.TicksPerMillisecond);
        }
    }

    public sealed class FakeTelegramCall
    {
        public string Method { get; set; }
        public string Scheme { get; set; }
        public string Host { get; set; }
        public string Path { get; set; }
        public string AbsoluteUri { get; set; }
        public string Body { get; set; }
        public bool WasCancelled { get; set; }
    }

    public sealed class FakeTelegramScriptedResponse
    {
        public int StatusCode { get; set; } = 200;
        public string Body { get; set; } = "{\"ok\":true,\"result\":{\"message_id\":777}}";
        public bool ThrowTransport { get; set; }
        public int BlockMs { get; set; }
        public int? RetryAfterHeaderSec { get; set; }
    }

    public sealed class FakeTelemetryTelegramHandler : HttpMessageHandler
    {
        private readonly Queue<FakeTelegramScriptedResponse> _scripted = new Queue<FakeTelegramScriptedResponse>();
        private readonly List<FakeTelegramCall> _calls = new List<FakeTelegramCall>();
        private readonly object _sync = new object();
        private readonly ManualResetEventSlim _inFlightEntered = new ManualResetEventSlim(false);

        public ManualResetEventSlim InFlightEntered { get { return _inFlightEntered; } }

        public void EnqueueResponse(int statusCode, string body, bool throwTransport = false, int blockMs = 0, int? retryAfterHeaderSec = null)
        {
            lock (_sync)
            {
                _scripted.Enqueue(new FakeTelegramScriptedResponse
                {
                    StatusCode = statusCode,
                    Body = body,
                    ThrowTransport = throwTransport,
                    BlockMs = blockMs,
                    RetryAfterHeaderSec = retryAfterHeaderSec
                });
            }
        }

        public FakeTelegramCall[] GetCalls()
        {
            lock (_sync) return _calls.ToArray();
        }

        public bool WaitForCallCount(int count, int timeoutMs = 5000)
        {
            var sw = System.Diagnostics.Stopwatch.StartNew();
            lock (_sync)
            {
                while (_calls.Count < count)
                {
                    int rem = timeoutMs - (int)sw.ElapsedMilliseconds;
                    if (rem <= 0) return false;
                    Monitor.Wait(_sync, rem);
                }
                return true;
            }
        }

        protected override HttpResponseMessage Send(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            // Mirror SocketsHttpHandler: reject non-HTTP(S) schemes or missing host so RFC 3986 relative-URI bugs fail loudly
            if (request.RequestUri == null ||
                !request.RequestUri.IsAbsoluteUri ||
                (!string.Equals(request.RequestUri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase) &&
                 !string.Equals(request.RequestUri.Scheme, Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase)) ||
                string.IsNullOrEmpty(request.RequestUri.Host))
            {
                throw new NotSupportedException("Unsupported URI scheme or missing host: " + (request.RequestUri != null ? request.RequestUri.OriginalString : "<null>"));
            }

            string body = request.Content != null
                ? request.Content.ReadAsStringAsync(CancellationToken.None).GetAwaiter().GetResult()
                : string.Empty;
            string path = request.RequestUri.AbsolutePath;
            string method = path.EndsWith("/sendMessage", StringComparison.OrdinalIgnoreCase)
                ? "sendMessage"
                : (path.EndsWith("/editMessageText", StringComparison.OrdinalIgnoreCase) ? "editMessageText" : path);

            FakeTelegramScriptedResponse next;
            lock (_sync)
            {
                next = _scripted.Count > 0 ? _scripted.Dequeue() : new FakeTelegramScriptedResponse();
            }

            bool cancelled = false;
            if (next.BlockMs > 0)
            {
                _inFlightEntered.Set();
                if (cancellationToken.WaitHandle.WaitOne(next.BlockMs))
                {
                    cancelled = true;
                }
            }

            lock (_sync)
            {
                _calls.Add(new FakeTelegramCall
                {
                    Method = method,
                    Scheme = request.RequestUri.Scheme,
                    Host = request.RequestUri.Host,
                    Path = path,
                    AbsoluteUri = request.RequestUri.AbsoluteUri,
                    Body = body,
                    WasCancelled = cancelled
                });
                Monitor.PulseAll(_sync);
            }

            if (cancelled)
            {
                cancellationToken.ThrowIfCancellationRequested();
            }
            if (next.ThrowTransport)
            {
                throw new HttpRequestException("Simulated transport loss");
            }

            var resp = new HttpResponseMessage((HttpStatusCode)next.StatusCode);
            resp.Content = new StringContent(next.Body ?? string.Empty, Encoding.UTF8, "application/json");
            if (next.RetryAfterHeaderSec.HasValue)
            {
                resp.Headers.TryAddWithoutValidation("Retry-After", next.RetryAfterHeaderSec.Value.ToString());
            }
            return resp;
        }

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            return Task.FromResult(Send(request, cancellationToken));
        }
    }
}
'@ -ReferencedAssemblies @(
        [Dumplings.Host.TelemetryTelegramSink].Assembly.Location
        [Dumplings.Networking.INetworkClock].Assembly.Location
        'System.Runtime'
        'System.Collections'
        'System.Threading'
        'System.Net.Http'
        'System.Net.Primitives'
        'System.Diagnostics.Process'
      ) -ErrorAction Stop
    }

    function Script:New-TelemetryTestPluginDef {
      param([Parameter(Mandatory)][string]$PluginId, [hashtable]$Config = @{})
      $RuntimePath = Join-Path $Script:PluginsRoot "$PluginId/Runtime.ps1"
      $Def = & $RuntimePath
      @{
        Id       = $PluginId
        Provides = if ($Def.Provides) { @($Def.Provides) } else { @() }
        Requires = $Def.Requires
        Apply    = $Def.Apply
        Config   = $Config
      }
    }
  }

  It 'creates one Telegram message then edits in place, formats compact HTML safely, and never leaks the bot token' {
    $Handler = [Dumplings.TestSupport.FakeTelemetryTelegramHandler]::new()
    $Clock = [Dumplings.TestSupport.FakeTelemetryClock]::new(10000)
    $Handler.EnqueueResponse(200, '{"ok":true,"result":{"message_id":4242}}')
    $Handler.EnqueueResponse(200, '{"ok":true,"result":{"message_id":4242}}')
    $Handler.EnqueueResponse(200, '{"ok":true,"result":{"message_id":4242}}')

    $SecretToken = '123456:TEST_SECRET_TOKEN_XYZ'
    $Sink = [Dumplings.Host.TelemetryTelegramSink]::new($SecretToken, '-100999', 5000, $false, $Handler, $Clock, [Uri]'https://telegram.test/')
    $Sampler = [Dumplings.Host.TelemetrySampler]::new(1000, 100, $false, 60000, 80, 0, $null, 30000, 30000, 60000, 30000)
    try {
      $Sampler.AttachTelegramSink($Sink, 'Automation #99 <beta>', 'https://github.com/SpecterShell/Dumplings/actions/runs/555')
      $Sampler.SetTotalTaskCount(120)
      $Sampler.RecordTaskStart('Contoso.A&B', 'DumplingsWok0')
      $Sampler.RecordTaskComplete('Contoso.A&B', 'Succeeded')
      $Sampler.RecordTaskStart('Contoso.Failed', 'DumplingsWok1')
      $Sampler.RecordTaskComplete('Contoso.Failed', 'Failed')
      $Sampler.RecordTaskStart('Contoso.<Live>', 'DumplingsWok2')

      $null = $Sampler.SampleNow('running')
      $Sampler.EmitTelegramUpdateNow()
      $Handler.WaitForCallCount(1, 3000) | Should -BeTrue

      # Second edit updates the exact same message ID
      $Sampler.RecordTaskStart('Contoso.Second', 'DumplingsWok3')
      $null = $Sampler.SampleNow('running')
      $Sampler.EmitTelegramUpdateNow()
      $Handler.WaitForCallCount(2, 3000) | Should -BeTrue

      # Verify live plan collection reflects a dynamically queued child before completion (0/2, not 0/1)
      $DynSampler = [Dumplings.Host.TelemetrySampler]::new(1000, 50, $false, 60000, 80, 0)
      try {
        $DynPlanDict = [Collections.Concurrent.ConcurrentDictionary[string, object]]::new([StringComparer]::Ordinal)
        $null = $DynPlanDict.TryAdd('Contoso.Parent', @{})
        $DynSampler.SetTotalTaskCount(1)
        $DynSampler.SetTaskPlanCollection($DynPlanDict)
        $DynSampler.RecordTaskStart('Contoso.Parent', 'DumplingsWok0')
        $null = $DynPlanDict.TryAdd('Contoso.Child', @{})
        $DynHtml = $DynSampler.FormatTelegramSummary(($DynSampler.SampleNow('running')), $false)
        $DynHtml | Should -Match 'Tasks: 0/2'
      } finally {
        $DynSampler.Dispose()
      }

      # Complete remaining active tasks
      $Sampler.RecordTaskComplete('Contoso.<Live>', 'Succeeded')
      $Sampler.RecordTaskComplete('Contoso.Second', 'Succeeded')
      $Sampler.RecordTaskStart('Contoso.Parent', 'DumplingsWok0')
      $Sampler.RecordTaskComplete('Contoso.Parent', 'Succeeded')
      $Sampler.RecordTaskStart('Contoso.Child', 'DumplingsWok1')
      $Sampler.RecordTaskComplete('Contoso.Child', 'Succeeded')

      # Final flush edits the exact same message with Completed state
      $Sampler.SetStopReason('Completed')
      $FinalSample = $Sampler.SampleNow('stopping')
      $Sampler.Stop()
      $FinalHtml = $Sampler.FormatTelegramSummary($FinalSample, $true)
      $Sink.CompleteAndFlush($FinalHtml, 3000)

      $Calls = $Handler.GetCalls()
      $Calls.Count | Should -Be 3
      $Calls[0].Method | Should -BeExactly 'sendMessage'
      $Calls[0].Scheme | Should -BeExactly 'https'
      $Calls[0].Host | Should -BeExactly 'telegram.test'
      $Calls[0].Path | Should -BeExactly "/bot${SecretToken}/sendMessage"
      $Calls[1].Method | Should -BeExactly 'editMessageText'
      $Calls[1].Scheme | Should -BeExactly 'https'
      $Calls[1].Host | Should -BeExactly 'telegram.test'
      $Calls[1].Path | Should -BeExactly "/bot${SecretToken}/editMessageText"
      $Calls[2].Method | Should -BeExactly 'editMessageText'
      $Calls[2].Path | Should -BeExactly "/bot${SecretToken}/editMessageText"

      $Body0 = $Calls[0].Body | ConvertFrom-Json -AsHashtable
      $Body0.chat_id | Should -BeExactly '-100999'
      $Body0.parse_mode | Should -BeExactly 'HTML'
      $Body0.disable_notification | Should -BeTrue
      $Body0.disable_web_page_preview | Should -BeTrue
      # TopSlowTasksCount=0 must not block completed/failed counters
      $Body0.text | Should -Match 'Tasks: 2/120'
      $Body0.text | Should -Match '1 fail'
      $Body0.text | Should -Match 'lastDone \d+s'
      $Body0.text | Should -Match 'Automation #99 &lt;beta&gt;'
      $Body0.text | Should -Match 'Contoso\.&lt;Live&gt;'
      $Body0.text | Should -Match 'Sample: \d{2}:\d{2}:\d{2}Z'
      $Body0.text | Should -Not -Match ([regex]::Escape($SecretToken))

      $Body1 = $Calls[1].Body | ConvertFrom-Json -AsHashtable
      [long]$Body1.message_id | Should -Be 4242

      $Body2 = $Calls[2].Body | ConvertFrom-Json -AsHashtable
      [long]$Body2.message_id | Should -Be 4242
      $Body2.text | Should -Match 'completed'
      $Body2.text | Should -Match 'Tasks: 6/120'

      $Snap = $Sampler.GetSnapshot()
      $Snap.TelegramUpdateCount | Should -Be 3
      $Snap.TelegramErrorCount | Should -Be 0
    } finally {
      $Sink.Dispose()
      $Sampler.Dispose()
      $Handler.Dispose()
    }
  }

  It 'enforces at-most-once sendMessage after an ambiguous transport failure on initial create' {
    $Handler = [Dumplings.TestSupport.FakeTelemetryTelegramHandler]::new()
    $Clock = [Dumplings.TestSupport.FakeTelemetryClock]::new(10000)
    $Handler.EnqueueResponse(200, '', $true)

    $Sink = [Dumplings.Host.TelemetryTelegramSink]::new('111:TOKEN', '-1001', 5000, $false, $Handler, $Clock, [Uri]'https://telegram.test/')
    try {
      $Sink.Submit('<b>tick 1</b>')
      $Handler.WaitForCallCount(1, 3000) | Should -BeTrue
      $Sw = [Diagnostics.Stopwatch]::StartNew()
      while (-not $Sink.IsDisabled -and $Sw.ElapsedMilliseconds -lt 2000) { Start-Sleep -Milliseconds 10 }
      $Sink.IsDisabled | Should -BeTrue

      # Subsequent routine tick and final flush must never attempt a second sendMessage
      $Sink.Submit('<b>tick 2</b>')
      $Sink.CompleteAndFlush('<b>final</b>', 1000)

      $Calls = $Handler.GetCalls()
      $Calls.Count | Should -Be 1
      $Calls[0].Method | Should -BeExactly 'sendMessage'
      $Calls[0].Scheme | Should -BeExactly 'https'
      $Calls[0].Host | Should -BeExactly 'telegram.test'
      $Sink.MessageId | Should -Be 0
      $Sink.ErrorCount | Should -Be 1
      $Sink.LastError | Should -Match 'HttpRequestException'
      $Sink.LastError | Should -Not -Match '111:TOKEN'
    } finally {
      $Sink.Dispose()
      $Handler.Dispose()
    }
  }

  It 'builds valid HTTPS absolute URIs for colon-containing bot tokens with default and path-prefixed apiBaseUri' {
    $TokenWithColon = '7890123456:AAH-example_Token_With_Colon-99'

    # Default apiBaseUri ($null -> https://api.telegram.org/)
    $DefaultHandler = [Dumplings.TestSupport.FakeTelemetryTelegramHandler]::new()
    $DefaultHandler.EnqueueResponse(200, '{"ok":true,"result":{"message_id":301}}')
    $DefaultHandler.EnqueueResponse(200, '{"ok":true,"result":{"message_id":301}}')
    $DefaultSink = [Dumplings.Host.TelemetryTelegramSink]::new($TokenWithColon, '-100777', 5000, $false, $DefaultHandler, $null, $null)
    try {
      $DefaultSink.Submit('<b>default base create</b>')
      $DefaultHandler.WaitForCallCount(1, 3000) | Should -BeTrue
      $DefaultSink.CompleteAndFlush('<b>default base edit</b>', 2000)
      $DefaultHandler.WaitForCallCount(2, 3000) | Should -BeTrue
      $DC = $DefaultHandler.GetCalls()
      $DC[0].Scheme | Should -BeExactly 'https'
      $DC[0].Host | Should -BeExactly 'api.telegram.org'
      $DC[0].AbsoluteUri | Should -BeExactly "https://api.telegram.org/bot${TokenWithColon}/sendMessage"
      $DC[1].Scheme | Should -BeExactly 'https'
      $DC[1].Host | Should -BeExactly 'api.telegram.org'
      $DC[1].AbsoluteUri | Should -BeExactly "https://api.telegram.org/bot${TokenWithColon}/editMessageText"
    } finally {
      $DefaultSink.Dispose()
      $DefaultHandler.Dispose()
    }

    # Path-prefixed custom apiBaseUri (with trailing slash)
    $PrefixHandler = [Dumplings.TestSupport.FakeTelemetryTelegramHandler]::new()
    $PrefixHandler.EnqueueResponse(200, '{"ok":true,"result":{"message_id":302}}')
    $PrefixSink = [Dumplings.Host.TelemetryTelegramSink]::new($TokenWithColon, '-100777', 5000, $false, $PrefixHandler, $null, [Uri]'https://proxy.example.test/tg-api/')
    try {
      $PrefixSink.Submit('<b>prefixed base create</b>')
      $PrefixHandler.WaitForCallCount(1, 3000) | Should -BeTrue
      $PC = $PrefixHandler.GetCalls()
      $PC[0].Scheme | Should -BeExactly 'https'
      $PC[0].Host | Should -BeExactly 'proxy.example.test'
      $PC[0].AbsoluteUri | Should -BeExactly "https://proxy.example.test/tg-api/bot${TokenWithColon}/sendMessage"
    } finally {
      $PrefixSink.Dispose()
      $PrefixHandler.Dispose()
    }

    # Reject custom apiBaseUri containing query or fragment
    { [Dumplings.Host.TelemetryTelegramSink]::new($TokenWithColon, '-100777', 5000, $false, $null, $null, [Uri]'https://proxy.example.test/tg/?a=1') } | Should -Throw
    { [Dumplings.Host.TelemetryTelegramSink]::new($TokenWithColon, '-100777', 5000, $false, $null, $null, [Uri]'https://proxy.example.test/tg/#frag') } | Should -Throw

    # LastError redacts both literal and URL-escaped (lowercase %3a) token variants and caps single-line length at 200
    $RedactHandler = [Dumplings.TestSupport.FakeTelemetryTelegramHandler]::new()
    $LowerEscaped = ([Uri]::EscapeDataString($TokenWithColon)).Replace('%3A', '%3a')
    $LongPad = 'x' * 220
    $LeakyDesc = "Gateway failed for /bot${TokenWithColon}/sendMessage`nand /bot${LowerEscaped}/sendMessage ${LongPad}"
    $LeakyBody = @{ ok = $false; error_code = 502; description = $LeakyDesc } | ConvertTo-Json -Compress
    $RedactHandler.EnqueueResponse(502, $LeakyBody)
    $RedactSink = [Dumplings.Host.TelemetryTelegramSink]::new($TokenWithColon, '-100777', 5000, $false, $RedactHandler, $null, [Uri]'https://telegram.test/')
    try {
      $RedactSink.Submit('<b>redact test</b>')
      $RedactHandler.WaitForCallCount(1, 3000) | Should -BeTrue
      $RSw = [Diagnostics.Stopwatch]::StartNew()
      while (-not $RedactSink.IsDisabled -and $RSw.ElapsedMilliseconds -lt 2000) { Start-Sleep -Milliseconds 10 }
      $RedactSink.LastError | Should -Not -BeNullOrEmpty
      $RedactSink.LastError | Should -Not -Match ([regex]::Escape($TokenWithColon))
      $RedactSink.LastError | Should -Not -Match ([regex]::Escape($LowerEscaped))
      $RedactSink.LastError | Should -Match '<redacted>'
      $RedactSink.LastError | Should -Not -Match '[\r\n]'
      $RedactSink.LastError.Length | Should -BeLessOrEqual 200
    } finally {
      $RedactSink.Dispose()
      $RedactHandler.Dispose()
    }
  }

  It 'retries sendMessage only after confirmed Telegram 429, handles 400 not-modified, and disables on terminal 403' {
    $Handler = [Dumplings.TestSupport.FakeTelemetryTelegramHandler]::new()
    $Clock = [Dumplings.TestSupport.FakeTelemetryClock]::new(10000)
    $Handler.EnqueueResponse(429, '{"ok":false,"error_code":429,"description":"Too Many Requests","parameters":{"retry_after":1}}')
    $Handler.EnqueueResponse(200, '{"ok":true,"result":{"message_id":888}}')
    $Handler.EnqueueResponse(400, '{"ok":false,"error_code":400,"description":"Bad Request: message is not modified"}')
    $Handler.EnqueueResponse(403, '{"ok":false,"error_code":403,"description":"Forbidden: bot was kicked"}')

    $Sink = [Dumplings.Host.TelemetryTelegramSink]::new('111:TOKEN', '-1001', 5000, $false, $Handler, $Clock, [Uri]'https://telegram.test/')
    try {
      # Confirmed 429 on sendMessage triggers backoff without disabling creation
      $Sink.Submit('<b>tick 1</b>')
      $Handler.WaitForCallCount(1, 3000) | Should -BeTrue
      $Sw = [Diagnostics.Stopwatch]::StartNew()
      while ($Sink.ErrorCount -lt 1 -and $Sw.ElapsedMilliseconds -lt 2000) { Start-Sleep -Milliseconds 10 }
      $Sink.IsDisabled | Should -BeFalse

      # Submission during backoff is skipped
      $Sink.Submit('<b>tick skipped</b>')
      Start-Sleep -Milliseconds 80
      $Handler.GetCalls().Count | Should -Be 1

      # After backoff elapses, sendMessage succeeds and stores message_id=888
      $Clock.AdvanceMs(3000)
      $Sink.Submit('<b>tick 2</b>')
      $Handler.WaitForCallCount(2, 3000) | Should -BeTrue
      $Sw.Restart()
      while ($Sink.MessageId -ne 888 -and $Sw.ElapsedMilliseconds -lt 2000) { Start-Sleep -Milliseconds 10 }
      $Sink.MessageId | Should -Be 888

      # 400 message is not modified does not increment ErrorCount or disable
      $Sink.Submit('<b>tick 3</b>')
      $Handler.WaitForCallCount(3, 3000) | Should -BeTrue
      Start-Sleep -Milliseconds 60
      $Sink.ErrorCount | Should -Be 1
      $Sink.IsDisabled | Should -BeFalse

      # Terminal 403 disables sink without creating another message
      $Sink.Submit('<b>tick 4</b>')
      $Handler.WaitForCallCount(4, 3000) | Should -BeTrue
      $Sw.Restart()
      while (-not $Sink.IsDisabled -and $Sw.ElapsedMilliseconds -lt 2000) { Start-Sleep -Milliseconds 10 }
      $Sink.IsDisabled | Should -BeTrue
      $Sink.CompleteAndFlush('<b>final</b>', 500)
      $Handler.GetCalls().Count | Should -Be 4
    } finally {
      $Sink.Dispose()
      $Handler.Dispose()
    }
  }

  It 'enforces a single shutdown deadline on both a blocked in-flight request and a retry_after longer than the budget' {
    # Case 1: Blocked in-flight HTTP request is cancelled at the shutdown deadline
    $BlockedHandler = [Dumplings.TestSupport.FakeTelemetryTelegramHandler]::new()
    $BlockedClock = [Dumplings.TestSupport.FakeTelemetryClock]::new(10000)
    $BlockedHandler.EnqueueResponse(200, '{"ok":true,"result":{"message_id":1}}', $false, 15000)
    $BlockedSink = [Dumplings.Host.TelemetryTelegramSink]::new('111:TOKEN', '-1001', 15000, $false, $BlockedHandler, $BlockedClock, [Uri]'https://telegram.test/')
    try {
      $BlockedSink.Submit('<b>slow tick</b>')
      $BlockedHandler.InFlightEntered.Wait(3000) | Should -BeTrue
      $Sw = [Diagnostics.Stopwatch]::StartNew()
      $BlockedSink.CompleteAndFlush('<b>final</b>', 250)
      $Sw.Stop()
      $Sw.ElapsedMilliseconds | Should -BeLessThan 600
      $BlockedHandler.WaitForCallCount(1, 2000) | Should -BeTrue
      $Calls = $BlockedHandler.GetCalls()
      $Calls.Count | Should -Be 1
      $Calls[0].WasCancelled | Should -BeTrue
    } finally {
      $BlockedSink.Dispose()
      $BlockedHandler.Dispose()
    }

    # Case 2: retry_after exceeding the entire shutdown budget exits immediately without sleeping
    $CooldownHandler = [Dumplings.TestSupport.FakeTelemetryTelegramHandler]::new()
    $CooldownClock = [Dumplings.TestSupport.FakeTelemetryClock]::new(10000)
    $CooldownHandler.EnqueueResponse(200, '{"ok":true,"result":{"message_id":99}}')
    $CooldownHandler.EnqueueResponse(429, '{"ok":false,"error_code":429,"description":"Too Many Requests","parameters":{"retry_after":60}}')
    $CooldownSink = [Dumplings.Host.TelemetryTelegramSink]::new('111:TOKEN', '-1001', 5000, $false, $CooldownHandler, $CooldownClock, [Uri]'https://telegram.test/')
    try {
      $CooldownSink.Submit('<b>tick 1</b>')
      $CooldownHandler.WaitForCallCount(1, 3000) | Should -BeTrue
      $CooldownSink.Submit('<b>tick 2</b>')
      $CooldownHandler.WaitForCallCount(2, 3000) | Should -BeTrue
      $WaitSw = [Diagnostics.Stopwatch]::StartNew()
      while ($CooldownSink.ErrorCount -lt 1 -and $WaitSw.ElapsedMilliseconds -lt 2000) { Start-Sleep -Milliseconds 10 }

      $FlushSw = [Diagnostics.Stopwatch]::StartNew()
      $CooldownSink.CompleteAndFlush('<b>final</b>', 400)
      $FlushSw.Stop()
      $FlushSw.ElapsedMilliseconds | Should -BeLessThan 1500
      $CooldownHandler.GetCalls().Count | Should -Be 2
    } finally {
      $CooldownSink.Dispose()
      $CooldownHandler.Dispose()
    }
  }

  It 'shares NetworkRateLimiter buckets with custom group window and queue interval so telemetry first never breaks task notifications' {
    $HttpMod = Get-Module -Name Http | Select-Object -First 1
    $PriorHttpCfg = & $HttpMod { $Script:DumplingsPluginConfiguration }
    $FakeClock = [Dumplings.TestSupport.FakeNetworkClock]::new(10000)
    $SharedLimiter = [Dumplings.Networking.NetworkRateLimiter]::new($FakeClock, 25)
    $Handler = [Dumplings.TestSupport.FakeTelemetryTelegramHandler]::new()
    $SinkClock = [Dumplings.TestSupport.FakeTelemetryClock]::new(10000)
    $Handler.EnqueueResponse(200, '{"ok":true,"result":{"message_id":500}}')
    $Handler.EnqueueResponse(429, '{"ok":false,"error_code":429,"description":"Too Many Requests","parameters":{"retry_after":12}}')

    $CustomPolicies = @{
      'telegram.account' = @{ MaxConcurrency = 0; MinimumIntervalSeconds = 0.05; SpacingMode = 'StartToStart'; MaxRequestsPerWindow = 0; WindowSeconds = 0 }
      'telegram.group'   = @{ MaxConcurrency = 1; MinimumIntervalSeconds = 1; SpacingMode = 'CompletionToStart'; MaxRequestsPerWindow = 10; WindowSeconds = 90 }
      'telegram.chat'    = @{ MaxConcurrency = 1; MinimumIntervalSeconds = 1; SpacingMode = 'CompletionToStart'; MaxRequestsPerWindow = 0; WindowSeconds = 0 }
    }
    $QueueCtx = [pscustomobject]@{
      NetworkPolicies = $CustomPolicies
      IntervalSeconds = 3
    }

    $Token = '999:SHARED_TOKEN'
    $ChatId = '-100555666'
    $BucketSpec = Get-TelegramRateLimitBucketSpec -Token $Token -ChatID $ChatId -RateLimitContext $QueueCtx
    $BucketRequests = @(foreach ($Spec in @($BucketSpec.Buckets)) { ConvertTo-NetworkBucketRequest -Spec $Spec })

    $Sink = [Dumplings.Host.TelemetryTelegramSink]::new($Token, $ChatId, 5000, $true, $Handler, $SinkClock, [Uri]'https://telegram.test/')
    try {
      # Unbound sink must skip delivery when RequireRateLimiter is true
      $Sink.Submit('<b>before bind</b>')
      $Sw = [Diagnostics.Stopwatch]::StartNew()
      while ($Sink.SkippedCount -lt 1 -and $Sw.ElapsedMilliseconds -lt 2000) { Start-Sleep -Milliseconds 10 }
      $Handler.GetCalls().Count | Should -Be 0

      # Telemetry binds the shared limiter using the single builder and sends FIRST
      $Sink.BindRateLimiter($SharedLimiter, [object[]]$BucketRequests, [string[]]@($BucketSpec.CooldownBucketId))
      $Sink.Submit('<b>telemetry first</b>')
      $Handler.WaitForCallCount(1, 3000) | Should -BeTrue
      $Sw.Restart()
      while ($Sink.UpdateCount -lt 1 -and $Sw.ElapsedMilliseconds -lt 2000) { Start-Sleep -Milliseconds 10 }

      # Subsequent task notification using the exact same custom 90s window & 3s interval must NOT throw
      # Incompatible rolling window duration, and must observe the 3s completion spacing
      $TaskImmediate = $SharedLimiter.TryAcquire([Dumplings.Networking.NetworkBucketRequest[]]$BucketRequests, 'TaskWorker', 30000)
      $TaskImmediate.Granted | Should -BeFalse
      $TaskImmediate.RetryAfterMs | Should -BeGreaterOrEqual 2500

      $FakeClock.AdvanceMs(3000)
      $TaskAfterDelay = $SharedLimiter.TryAcquire([Dumplings.Networking.NetworkBucketRequest[]]$BucketRequests, 'TaskWorker', 30000)
      $TaskAfterDelay.Granted | Should -BeTrue
      $null = $SharedLimiter.CompleteAttempt($TaskAfterDelay.LeaseId, $null, $null, $true)

      # When telemetry receives a 429, it publishes cooldown back into the shared limiter for task workers
      $FakeClock.AdvanceMs(3000)
      $SinkClock.AdvanceMs(6000)
      $Sink.Submit('<b>telemetry 429</b>')
      $Handler.WaitForCallCount(2, 3000) | Should -BeTrue
      $Sw.Restart()
      while ($Sink.ErrorCount -lt 1 -and $Sw.ElapsedMilliseconds -lt 2000) { Start-Sleep -Milliseconds 10 }

      $TaskDuringCooldown = $SharedLimiter.TryAcquire([Dumplings.Networking.NetworkBucketRequest[]]$BucketRequests, 'TaskWorker', 30000)
      $TaskDuringCooldown.Granted | Should -BeFalse
      $TaskDuringCooldown.IsCooldown | Should -BeTrue
      $TaskDuringCooldown.CooldownRemainingMs | Should -BeGreaterOrEqual 11000
    } finally {
      & $HttpMod { param($C) $Script:DumplingsPluginConfiguration = $C } $PriorHttpCfg
      $Sink.Dispose()
      $Handler.Dispose()
    }

    # Gateway HTTP 429 with empty body + Retry-After: 60 must BOTH keep create at-most-once
    # (disable sink after 1 sendMessage) AND publish the 60s cooldown to the shared limiter
    $GwClock = [Dumplings.TestSupport.FakeNetworkClock]::new(20000)
    $GwLimiter = [Dumplings.Networking.NetworkRateLimiter]::new($GwClock, 25)
    $GwHandler = [Dumplings.TestSupport.FakeTelemetryTelegramHandler]::new()
    $GwSinkClock = [Dumplings.TestSupport.FakeTelemetryClock]::new(20000)
    $GwHandler.EnqueueResponse(429, '', $false, 0, 60)
    $GwSink = [Dumplings.Host.TelemetryTelegramSink]::new($Token, $ChatId, 5000, $true, $GwHandler, $GwSinkClock, [Uri]'https://telegram.test/')
    try {
      $GwSink.BindRateLimiter($GwLimiter, [object[]]$BucketRequests, [string[]]@($BucketSpec.CooldownBucketId))
      $GwSink.Submit('<b>gateway 429 create</b>')
      $GwHandler.WaitForCallCount(1, 3000) | Should -BeTrue
      $GwSw = [Diagnostics.Stopwatch]::StartNew()
      while (-not $GwSink.IsDisabled -and $GwSw.ElapsedMilliseconds -lt 2000) { Start-Sleep -Milliseconds 10 }
      $GwSink.IsDisabled | Should -BeTrue

      $GwSink.Submit('<b>must not retry create</b>')
      $GwSink.CompleteAndFlush('<b>final</b>', 500)
      $GwHandler.GetCalls().Count | Should -Be 1

      $GwTaskLease = $GwLimiter.TryAcquire([Dumplings.Networking.NetworkBucketRequest[]]$BucketRequests, 'TaskWorker', 30000)
      $GwTaskLease.Granted | Should -BeFalse
      $GwTaskLease.IsCooldown | Should -BeTrue
      $GwTaskLease.CooldownRemainingMs | Should -BeGreaterOrEqual 59000
    } finally {
      $GwSink.Dispose()
      $GwHandler.Dispose()
    }
  }

  It 'gates Telegram sink creation on EnableMessage and env vars, and distinguishes missing StopReason from Completed' {
    $Dir = Join-Path $TestDrive 'host-telemetry-tg-gate'
    $null = New-Item -ItemType Directory -Path $Dir -Force
    $PriorToken = [Environment]::GetEnvironmentVariable('TG_BOT_TOKEN')
    $PriorChat = [Environment]::GetEnvironmentVariable('TG_CHAT_ID')
    try {
      [Environment]::SetEnvironmentVariable('TG_BOT_TOKEN', '777:GATE_TEST_TOKEN')
      [Environment]::SetEnvironmentVariable('TG_CHAT_ID', '-10012345')

      # EnableMessage=$false must not attach a Telegram sink
      $DisabledCtx = [ordered]@{
        RootPath           = $Dir
        OutputPath         = $Dir
        MeasurePerformance = $false
        Preference         = [ordered]@{ EnableMessage = $false }
        Storage            = [hashtable]::Synchronized(@{})
        Performance        = $null
      }
      $Core1 = @{ Id = 'Core.Host'; Provides = @('core.host'); Apply = { param($C) $C.Provide('core.host', $DisabledCtx) }.GetNewClosure() }
      $Tel1 = New-TelemetryTestPluginDef -PluginId 'Host.Telemetry' -Config @{
        Enabled           = $true
        TelegramHeartbeat = $true
        WriteSamples      = $false
      }
      $Rt1 = Start-DumplingsPluginRuntime -Plugin @($Core1, $Tel1) -Confirm:$false
      try {
        Invoke-DumplingsPluginHook -Runtime $Rt1 -Name 'host:bootstrap' -Context $DisabledCtx
        Invoke-DumplingsPluginHook -Runtime $Rt1 -Name 'host:starting' -Context $DisabledCtx
        $DisabledCtx['Storage'].ContainsKey('__DumplingsTelemetryTelegramSink') | Should -BeFalse
        Invoke-DumplingsPluginHook -Runtime $Rt1 -Name 'host:stopping' -Context $DisabledCtx -Reverse
      } finally {
        $Rt1.Dispose()
      }

      # EnableMessage=$true attaches sink at host:starting, binds on Messaging.Telegram runner:starting,
      # and missing runner:stopping StopReason formats neutral 'stopped' rather than 'completed'
      $EnabledCtx = [ordered]@{
        RootPath           = $Dir
        OutputPath         = $Dir
        MeasurePerformance = $false
        Preference         = [ordered]@{ EnableMessage = $true }
        Storage            = [hashtable]::Synchronized(@{})
        Performance        = $null
      }
      $Core2 = @{ Id = 'Core.Host'; Provides = @('core.host'); Apply = { param($C) $C.Provide('core.host', $EnabledCtx) }.GetNewClosure() }
      $Tel2 = New-TelemetryTestPluginDef -PluginId 'Host.Telemetry' -Config @{
        Enabled           = $true
        TelegramHeartbeat = $true
        WriteSamples      = $false
      }
      $Rt2 = Start-DumplingsPluginRuntime -Plugin @($Core2, $Tel2) -Confirm:$false
      try {
        $Svc2 = $Rt2.Registry.Resolve('host.telemetry', '')
        Invoke-DumplingsPluginHook -Runtime $Rt2 -Name 'host:bootstrap' -Context $EnabledCtx
        Invoke-DumplingsPluginHook -Runtime $Rt2 -Name 'host:starting' -Context $EnabledCtx
        $EnabledCtx['Storage'].ContainsKey('__DumplingsTelemetryTelegramSink') | Should -BeTrue
        $SinkObj = $EnabledCtx['Storage']['__DumplingsTelemetryTelegramSink']
        $SinkObj.HasRateLimiterBinding | Should -BeFalse

        # Messaging.Telegram runner:starting binds the shared NetworkRateLimiter & effective buckets to Host.Telemetry
        # Swap in an offline fake-handler sink for the binding check so host:stopping never touches api.telegram.org
        $BindHandler = [Dumplings.TestSupport.FakeTelemetryTelegramHandler]::new()
        $FakeSink = [Dumplings.Host.TelemetryTelegramSink]::new('777:GATE_TEST_TOKEN', '-10012345', 5000, $true, $BindHandler, $null, [Uri]'https://telegram.test/')
        $TgDef = New-TelemetryTestPluginDef -PluginId 'Messaging.Telegram' -Config @{}
        $TgRt = Start-DumplingsPluginRuntime -Plugin @($TgDef) -Confirm:$false
        try {
          $EnabledCtx['Storage']['__DumplingsTelemetryTelegramSink'] = $FakeSink
          Invoke-DumplingsPluginHook -Runtime $TgRt -Name 'runner:starting' -Context $EnabledCtx
          $FakeSink.HasRateLimiterBinding | Should -BeTrue
          $EnabledCtx['Storage'].ContainsKey('__DumplingsNetworkRateLimiter') | Should -BeTrue
        } finally {
          $EnabledCtx['Storage']['__DumplingsTelemetryTelegramSink'] = $SinkObj
          $TgRt.Dispose()
          $FakeSink.Dispose()
          $BindHandler.Dispose()
        }

        # Absent StopReason must render neutral 'stopped', never 'completed'
        $Sample = $Svc2.Sampler.SampleNow('stopping')
        $NeutralHtml = $Svc2.Sampler.FormatTelegramSummary($Sample, $true)
        $NeutralHtml | Should -Match '\(stopped '
        $NeutralHtml | Should -Not -Match 'completed'

        # Explicit WorkerFailure StopReason is preserved
        $Svc2.Sampler.SetStopReason('WorkerFailure')
        $FailHtml = $Svc2.Sampler.FormatTelegramSummary($Sample, $true)
        $FailHtml | Should -Match '\(WorkerFailure '

        Invoke-DumplingsPluginHook -Runtime $Rt2 -Name 'host:stopping' -Context $EnabledCtx -Reverse
      } finally {
        $Rt2.Dispose()
      }
      $EnabledCtx['Storage'].ContainsKey('__DumplingsTelemetryTelegramSink') | Should -BeFalse
    } finally {
      [Environment]::SetEnvironmentVariable('TG_BOT_TOKEN', $PriorToken)
      [Environment]::SetEnvironmentVariable('TG_CHAT_ID', $PriorChat)
    }
  }
}
