. (Join-Path $PSScriptRoot '..\Support\TestBootstrap.ps1')

#Requires -Version 7.6

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
  $Script:BrowserCommonModule = Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins/Browser.Common/Libraries/Browser/BrowserCommon.psm1') -Force -PassThru -DisableNameChecking
  $Script:ModulePath = Join-Path $Script:DumplingsModuleRoot 'Plugins/Browser.Playwright/Libraries/Browser/Playwright.psm1'
  $Script:PlaywrightModule = Import-Module $Script:ModulePath -Force -PassThru -DisableNameChecking
}

AfterAll {
  Remove-Module -ModuleInfo $Script:PlaywrightModule -Force -ErrorAction SilentlyContinue
  Remove-Module -ModuleInfo $Script:BrowserCommonModule -Force -ErrorAction SilentlyContinue
}

Describe 'Playwright synchronous Task boundary' {
  It 'returns Task[T] results without AggregateException wrapping' {
    Wait-PlaywrightTask ([Threading.Tasks.Task]::FromResult([object]'result')) | Should -BeExactly 'result'
  }

  It 'returns no value for a completed non-generic Task' {
    @(Wait-PlaywrightTask ([Threading.Tasks.Task]::CompletedTask)) | Should -HaveCount 0
  }

  It 'preserves the original task exception' {
    $Task = [Threading.Tasks.Task]::FromException([InvalidOperationException]::new('playwright failure'))
    { Wait-PlaywrightTask $Task } | Should -Throw '*playwright failure*'
  }

  It 'bounds a task that does not complete' {
    { Wait-PlaywrightTask ([Threading.Tasks.Task]::Delay(2000)) -TimeoutMilliseconds 20 } |
      Should -Throw '*did not complete*'
  }
}

Describe 'Scoped Playwright PowerShell API' {
  BeforeEach {
    $Global:DumplingsPlaywrightLeaseOwnerId = 'DumplingsWok0/Test.Package/invocation'
    $Script:FakeSession = [pscustomobject]@{
      Page    = 'page'
      Context = 'context'
      Browser = 'browser'
    }
  }

  AfterEach {
    Remove-Variable -Name DumplingsPlaywrightLeaseOwnerId -Scope Global -ErrorAction SilentlyContinue
  }

  It 'returns script output unchanged and always releases a successful lease' {
    Mock Get-PlaywrightSession { $Script:FakeSession } -ModuleName Playwright
    Mock Exit-PlaywrightLease {} -ModuleName Playwright
    Mock Save-PlaywrightScreenshot {} -ModuleName Playwright

    $Result = @(Use-PlaywrightPage -Headless { param($Page, $Context, $Browser, $Session) "${Page}:${Context}"; $Browser })

    $Result | Should -Be @('page:context', 'browser')
    Should -Invoke Exit-PlaywrightLease -ModuleName Playwright -Times 1 -ParameterFilter { -not $Failed }
    Should -Invoke Save-PlaywrightScreenshot -ModuleName Playwright -Times 0
  }

  It 'captures failure evidence before recycling and preserves the script error' {
    Mock Get-PlaywrightSession { $Script:FakeSession } -ModuleName Playwright
    Mock Exit-PlaywrightLease {} -ModuleName Playwright
    Mock Save-PlaywrightScreenshot { 'failure.png' } -ModuleName Playwright

    { Use-PlaywrightPage -Screenshot { throw 'script failure' } } | Should -Throw '*script failure*'

    Should -Invoke Save-PlaywrightScreenshot -ModuleName Playwright -Times 1 -ParameterFilter { $Failed }
    Should -Invoke Exit-PlaywrightLease -ModuleName Playwright -Times 1 -ParameterFilter { $Failed }
  }

  It 'does not blame the browser lease for a downstream pipeline failure' {
    Mock Get-PlaywrightSession { $Script:FakeSession } -ModuleName Playwright
    Mock Exit-PlaywrightLease {} -ModuleName Playwright

    { Use-PlaywrightPage { '{invalid json' } | ConvertFrom-Json -ErrorAction Stop } |
      Should -Throw

    Should -Invoke Exit-PlaywrightLease -ModuleName Playwright -Times 1 -ParameterFilter { -not $Failed }
  }

  It 'does not expose a PowerShell route or event callback path' {
    $ModuleSource = Get-Content -LiteralPath $Script:ModulePath -Raw
    $SessionSource = Get-Content -LiteralPath (Join-Path $Script:DumplingsModuleRoot 'Plugins/Browser.Playwright/Source/Managed/Playwright/PlaywrightSession.cs') -Raw

    $ModuleSource | Should -Not -Match '(?is)RouteAsync\s*\([^\)]*\[scriptblock\]'
    $SessionSource | Should -Match 'Func<IRoute,Task>|HandleRouteAsync'
    $SessionSource | Should -Not -Match 'System\.Management\.Automation|\[scriptblock\]'
  }

  It 'passes StealthyFetcher-compatible context controls to the pooled lease' {
    Mock Get-PlaywrightLease { [pscustomobject]@{ Driver = 'stealth-session' } } -ModuleName Playwright

    $Result = Get-PlaywrightSession -Stealth -Headless -DisableResources -BlockedDomain 'example.com' `
      -Locale 'en-US' -TimezoneId 'Asia/Singapore' -BlockWebRTC

    $Result | Should -BeExactly 'stealth-session'
    Should -Invoke Get-PlaywrightLease -ModuleName Playwright -Times 1 -ParameterFilter {
      $Stealth -and $Headless -and $DisableResources -and $BlockWebRTC -and
      $BlockedDomain -contains 'example.com' -and $Locale -eq 'en-US' -and $TimezoneId -eq 'Asia/Singapore'
    }
  }

  It 'detects supported Cloudflare challenge markup without a browser callback' {
    & $Script:PlaywrightModule {
      Get-PlaywrightCloudflareChallengeType -Content "<script>window._cf_chl_opt={cType: 'interactive'}</script>"
    } | Should -BeExactly 'interactive'

    & $Script:PlaywrightModule {
      Get-PlaywrightCloudflareChallengeType -Content '<script src="https://challenges.cloudflare.com/turnstile/v0/api.js"></script>'
    } | Should -BeExactly 'embedded'

    & $Script:PlaywrightModule {
      Get-PlaywrightCloudflareChallengeType -Content '<main>ordinary content</main>'
    } | Should -BeNullOrEmpty
  }

  It 'calculates a bounded click point for a locator-invisible Turnstile checkbox' {
    $Point = & $Script:PlaywrightModule {
      Get-PlaywrightCloudflareFrameClickPoint -BoundingBox ([pscustomobject]@{
          X      = 512.0
          Y      = 304.0
          Width  = 300.0
          Height = 65.0
        })
    }

    $Point.X | Should -Be 28.0
    $Point.Y | Should -Be 32.5
    & $Script:PlaywrightModule {
      Get-PlaywrightCloudflareFrameClickPoint -BoundingBox ([pscustomobject]@{ X = 0; Y = 0; Width = 0; Height = 65 })
    } | Should -BeNullOrEmpty
  }

  It 'uses Patchright source-grounded command leak controls only for stealth sessions' {
    $SessionSource = Get-Content -LiteralPath (Join-Path $Script:DumplingsModuleRoot 'Plugins/Browser.Playwright/Source/Managed/Playwright/PlaywrightSession.cs') -Raw

    $SessionSource | Should -Match 'PatchrightIgnoredChromiumArguments'
    $SessionSource | Should -Match '--disable-blink-features=AutomationControlled'
    $SessionSource | Should -Match '--webrtc-ip-handling-policy=disable_non_proxied_udp'
  }

  It 'uses lock-free disposal visibility and disposal-scoped guards in PlaywrightSession' {
    $SessionSource = Get-Content -LiteralPath (Join-Path $Script:DumplingsModuleRoot 'Plugins/Browser.Playwright/Source/Managed/Playwright/PlaywrightSession.cs') -Raw

    $SessionSource | Should -Match 'IsDisposed\s*\{\s*get\s*\{\s*return\s+Volatile\.Read\(ref\s+_disposed\)\s*!=\s*0;'
    $SessionSource | Should -Match 'Interlocked\.Exchange\(ref\s+_disposed,\s*1\)\s*!=\s*0'
    $SessionSource | Should -Match 'BeginResponseCapture[\s\S]*?ObjectDisposedException\("PlaywrightSession"\)'
    $SessionSource | Should -Match 'catch\s*\(ObjectDisposedException\)\s*when\s*\(Volatile\.Read\(ref\s+_disposed\)\s*!=\s*0\)'
    $SessionSource | Should -Match 'catch\s*\(PlaywrightException\)\s*when\s*\(Volatile\.Read\(ref\s+_disposed\)\s*!=\s*0\)'
  }

  It 'surfaces lease preemption instead of SemaphoreSlim ObjectDisposedException and skips disposed screenshots' {
    $DisposedSession = [pscustomobject]@{
      Page       = 'page'
      Context    = 'context'
      Browser    = 'browser'
      IsDisposed = $true
    }
    Mock Get-PlaywrightSession { $DisposedSession } -ModuleName Playwright
    Mock Save-PlaywrightScreenshot { throw 'Screenshot should not run on a disposed session.' } -ModuleName Playwright
    Mock Exit-PlaywrightLease {
      [pscustomobject]@{
        OwnerId      = $OwnerId
        Outcome      = [Dumplings.WebDriver.WebDriverLeaseOutcome]::TimedOut
        Message      = 'The 60-second Playwright lease expired while another task was waiting.'
        TimestampUtc = [DateTime]::UtcNow
      }
    } -ModuleName Playwright

    $Exception = $null
    try {
      $null = Use-PlaywrightPage -Screenshot -WarningAction SilentlyContinue {
        throw [ObjectDisposedException]::new('System.Threading.SemaphoreSlim')
      }
    } catch {
      $Exception = $_
    }

    $Exception | Should -Not -BeNullOrEmpty
    $Exception.Exception.Message | Should -BeLike '*TimedOut*expired while another task was waiting*'
    $Exception.Exception.Message | Should -Not -BeLike '*SemaphoreSlim*'
    Should -Invoke Save-PlaywrightScreenshot -ModuleName Playwright -Times 0
  }

  It 'rethrows ObjectDisposedException immediately in Invoke-PlaywrightCloudflareChallenge without calling WaitForTimeoutAsync' {
    $Script:WaitCalled = $false
    $FakePage = [pscustomobject]@{ IsClosed = $false }
    $FakePage | Add-Member -MemberType ScriptMethod -Name ContentAsync -Value {
      [Threading.Tasks.Task[string]]::FromException([ObjectDisposedException]::new('System.Threading.SemaphoreSlim'))
    }
    $FakePage | Add-Member -MemberType ScriptMethod -Name WaitForTimeoutAsync -Value {
      param($Ms)
      $Script:WaitCalled = $true
      [Threading.Tasks.Task]::CompletedTask
    }

    { Invoke-PlaywrightCloudflareChallenge -Page $FakePage -TimeoutMilliseconds 5000 } |
      Should -Throw '*SemaphoreSlim*'
    $Script:WaitCalled | Should -BeFalse
  }

  It 'validates fetch-only stealth settings before acquiring a browser' {
    { Invoke-PlaywrightFetch https://example.com/ -SolveCloudflare -MaximumRetryCount 1 } |
      Should -Throw '*requires*Stealth*'
    { Invoke-PlaywrightFetch https://example.com/ -CaptureXhr '[' -MaximumRetryCount 1 } |
      Should -Throw '*valid regular expression*'
  }
}

Describe 'Playwright lease preemption, shutdown, and fetch retry lifecycle' {
  BeforeAll {
    if (-not ([Management.Automation.PSTypeName]'Dumplings.Playwright.Tests.SignalSession').Type) {
      Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Threading;
using System.Threading.Tasks;

namespace Dumplings.Playwright.Tests
{
    public sealed class FakeLocator
    {
        private readonly string _text;
        public FakeLocator(string text) { _text = text; }
        public Task<string> InnerTextAsync() { return Task.FromResult(_text); }
    }

    public sealed class FakePage
    {
        public string Url { get; set; } = "https://example.test/page";
        public bool IsClosed { get; set; }
        public string Html { get; set; } = "<main>ok</main>";
        public string BodyText { get; set; } = "ok";
        public Task<string> ContentAsync() { return Task.FromResult(Html); }
        public FakeLocator Locator(string selector) { return new FakeLocator(BodyText); }
    }

    public sealed class FakeResponse
    {
        public int Status { get; set; } = 200;
        public string StatusText { get; set; } = "OK";
        public bool Ok { get; set; } = true;
        public Task<Dictionary<string, string>> AllHeadersAsync()
        {
            return Task.FromResult(new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase));
        }
    }

    public sealed class FakeBrowser
    {
        public string Version { get; set; } = "136.0.0.0";
    }

    public sealed class SignalSession : IDisposable
    {
        private int _disposed;
        private readonly ManualResetEventSlim _disposedSignal = new ManualResetEventSlim(false);
        public Func<bool> OnReset { get; set; }
        public FakePage Page { get; } = new FakePage();
        public object Context { get; } = new object();
        public FakeBrowser Browser { get; } = new FakeBrowser();
        public bool IsDisposed { get { return Volatile.Read(ref _disposed) != 0; } }
        public bool WaitForDisposed(int milliseconds) { return _disposedSignal.Wait(milliseconds); }
        public bool Reset()
        {
            if (OnReset != null) return OnReset();
            return !IsDisposed;
        }
        public void Dispose()
        {
            if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
            Page.IsClosed = true;
            _disposedSignal.Set();
        }
    }
}
'@
    }
    $CoreRuntime = Join-Path $Script:DumplingsRepositoryRoot 'Core/Libraries/PluginRuntime.psm1'
    if (!(Test-Path -LiteralPath $CoreRuntime -PathType Leaf)) {
      throw "Missing Core plugin runtime at $CoreRuntime"
    }
    Import-Module $CoreRuntime -ErrorAction Stop
    $PluginRoot = Join-Path $Script:DumplingsModuleRoot 'Plugins/Browser.Playwright'
    $Definition = & (Join-Path $PluginRoot 'Runtime.ps1')
    $Definition.Id = 'Browser.Playwright'
    $Definition.Config = Import-PowerShellDataFile -LiteralPath (Join-Path $PluginRoot 'Defaults.psd1')
    $Script:FetchPluginRuntime = Start-DumplingsPluginRuntime -Plugin @($Definition)
  }

  AfterAll {
    if ($Script:FetchPluginRuntime) {
      $Script:FetchPluginRuntime.Dispose()
    }
  }

  BeforeEach {
    $Global:DumplingsStorage = [hashtable]::Synchronized(@{})
    $Global:DumplingsPreference = [ordered]@{ Timeout = 30 }
    $Global:DumplingsPlaywrightLeaseOwnerId = 'DumplingsWok0/Lifecycle.Package/inv-1'
    & $Script:PlaywrightModule {
      $Script:DumplingsPluginConfiguration.LeaseDurationSeconds = 30
      $Script:PlaywrightLeases.Clear()
      $Script:PlaywrightLeasePools.Clear()
    }
  }

  AfterEach {
    & $Script:PlaywrightModule {
      $Script:DumplingsPluginConfiguration.LeaseDurationSeconds = 30
      $Script:PlaywrightLeases.Clear()
      $Script:PlaywrightLeasePools.Clear()
    }
    if ($Global:DumplingsStorage.ContainsKey('__DumplingsPlaywrightLeasePool')) {
      $Global:DumplingsStorage['__DumplingsPlaywrightLeasePool'].Dispose()
      $Global:DumplingsStorage.Remove('__DumplingsPlaywrightLeasePool')
    }
    Remove-Variable -Name DumplingsPlaywrightLeaseOwnerId -Scope Global -ErrorAction SilentlyContinue
  }

  It 'fails fast on Attempt 1 with TimedOut when preempted under real pool contention' {
    & $Script:PlaywrightModule { $Script:DumplingsPluginConfiguration.LeaseDurationSeconds = 1 }
    $Script:AcquireCount = 0
    $Script:Owner1Session = $null
    $Script:WaiterJob = $null
    Mock Start-Sleep { throw 'Unexpected retry sleep after lease preemption.' } -ModuleName Playwright
    Mock Get-PlaywrightLease {
      $Script:AcquireCount++
      $Factory = [Func[Dumplings.WebDriver.WebDriverResource]] {
        $Session = [Dumplings.Playwright.Tests.SignalSession]::new()
        $Script:Owner1Session = $Session
        [Dumplings.WebDriver.WebDriverResource]::new($Session, $null, 0, 'Test:Headless', [string[]]@())
      }
      & $Script:PlaywrightModule {
        param($ResourceFactory)
        Request-PlaywrightPoolLease -OwnerId (Get-PlaywrightLeaseOwnerId) -Configuration 'Test:Headless' -Factory $ResourceFactory
      } $Factory
    } -ModuleName Playwright
    Mock Open-PlaywrightPage {
      $Pool = $Global:DumplingsStorage['__DumplingsPlaywrightLeasePool']
      $Script:WaiterJob = Start-ThreadJob -ArgumentList $Pool -ScriptBlock {
        param($SharedPool)
        $Factory = [Func[Dumplings.WebDriver.WebDriverResource]] {
          $Session = [Dumplings.Playwright.Tests.SignalSession]::new()
          [Dumplings.WebDriver.WebDriverResource]::new($Session, $null, 0, 'Test:Headless', [string[]]@())
        }
        $Next = $SharedPool.Acquire('owner-2', 'Test:Headless', $Factory, [timespan]::FromSeconds(5), [timespan]::FromSeconds(10))
        $null = $SharedPool.Release('owner-2', $Next.Generation, 'Released', $false, 'released')
        $Next.OwnerId
      }
      $QueueDeadline = [DateTime]::UtcNow.AddSeconds(5)
      while ($Pool.PendingCount -lt 1 -and [DateTime]::UtcNow -lt $QueueDeadline) { Start-Sleep -Milliseconds 10 }
      $Pool.PendingCount | Should -Be 1
      $Script:Owner1Session.WaitForDisposed(5000) | Should -BeTrue
      throw [ObjectDisposedException]::new('System.Threading.SemaphoreSlim')
    } -ModuleName Playwright

    try {
      $Caught = $null
      try {
        $null = Invoke-PlaywrightFetch -Uri 'https://example.test/page' -Headless -MaximumRetryCount 3 -RetryIntervalSeconds 1
      } catch {
        $Caught = $_
      }

      $Caught | Should -Not -BeNullOrEmpty
      $Caught.Exception.Message | Should -BeLike '*TimedOut*expired while another task was waiting*'
      $Caught.Exception.Message | Should -Not -BeLike '*SemaphoreSlim*'
      $Script:AcquireCount | Should -Be 1
      Should -Invoke Start-Sleep -ModuleName Playwright -Times 0
      $Script:WaiterJob | Wait-Job -Timeout 10 | Receive-Job -ErrorAction Stop | Should -BeExactly 'owner-2'
    } finally {
      if ($Script:WaiterJob) { $Script:WaiterJob | Remove-Job -Force -ErrorAction SilentlyContinue }
    }
  }

  It 'propagates factory failure immediately without sleeping or retrying' {
    $Script:AcquireCount = 0
    Mock Start-Sleep { throw 'Unexpected retry sleep after factory failure.' } -ModuleName Playwright
    Mock Get-PlaywrightLease {
      $Script:AcquireCount++
      $Factory = [Func[Dumplings.WebDriver.WebDriverResource]] {
        throw [InvalidOperationException]::new('browser launch failed')
      }
      & $Script:PlaywrightModule {
        param($ResourceFactory)
        Request-PlaywrightPoolLease -OwnerId (Get-PlaywrightLeaseOwnerId) -Configuration 'Test:Headless' -Factory $ResourceFactory
      } $Factory
    } -ModuleName Playwright

    { Invoke-PlaywrightFetch -Uri 'https://example.test/page' -Headless -MaximumRetryCount 3 -RetryIntervalSeconds 1 } |
      Should -Throw '*browser launch failed*'

    $Script:AcquireCount | Should -Be 1
    Should -Invoke Start-Sleep -ModuleName Playwright -Times 0
  }

  It 'propagates genuine reset failure after callback success without sleeping or retrying' {
    $Script:AcquireCount = 0
    Mock Start-Sleep { throw 'Unexpected retry sleep after reset failure.' } -ModuleName Playwright
    Mock Get-PlaywrightLease {
      $Script:AcquireCount++
      $Factory = [Func[Dumplings.WebDriver.WebDriverResource]] {
        $Session = [Dumplings.Playwright.Tests.SignalSession]::new()
        $Session.OnReset = [Func[bool]] { $false }
        [Dumplings.WebDriver.WebDriverResource]::new($Session, $null, 0, 'Test:Headless', [string[]]@())
      }
      & $Script:PlaywrightModule {
        param($ResourceFactory)
        Request-PlaywrightPoolLease -OwnerId (Get-PlaywrightLeaseOwnerId) -Configuration 'Test:Headless' -Factory $ResourceFactory
      } $Factory
    } -ModuleName Playwright
    Mock Open-PlaywrightPage { [Dumplings.Playwright.Tests.FakeResponse]::new() } -ModuleName Playwright

    $Emitted = [Collections.Generic.List[object]]::new()
    $Caught = $null
    try {
      Invoke-PlaywrightFetch -Uri 'https://example.test/page' -Headless -MaximumRetryCount 3 -RetryIntervalSeconds 1 |
        ForEach-Object { $Emitted.Add($_) }
    } catch {
      $Caught = $_
    }

    $Emitted.Count | Should -Be 0
    $Caught | Should -Not -BeNullOrEmpty
    $Caught.Exception.Message | Should -BeLike '*could not be reset and was recycled*'
    $Script:AcquireCount | Should -Be 1
    Should -Invoke Start-Sleep -ModuleName Playwright -Times 0
  }

  It 'propagates PageSetup failure immediately with failure screenshot and without sleeping or retrying' {
    $Script:AcquireCount = 0
    Mock Start-Sleep { throw 'Unexpected retry sleep after PageSetup failure.' } -ModuleName Playwright
    Mock Save-PlaywrightScreenshot { 'setup-failure.png' } -ModuleName Playwright
    Mock Get-PlaywrightLease {
      $Script:AcquireCount++
      $Factory = [Func[Dumplings.WebDriver.WebDriverResource]] {
        $Session = [Dumplings.Playwright.Tests.SignalSession]::new()
        [Dumplings.WebDriver.WebDriverResource]::new($Session, $null, 0, 'Test:Headless', [string[]]@())
      }
      & $Script:PlaywrightModule {
        param($ResourceFactory)
        Request-PlaywrightPoolLease -OwnerId (Get-PlaywrightLeaseOwnerId) -Configuration 'Test:Headless' -Factory $ResourceFactory
      } $Factory
    } -ModuleName Playwright

    { Invoke-PlaywrightFetch -Uri 'https://example.test/page' -Headless -Screenshot -PageSetup { throw 'page setup failed' } -MaximumRetryCount 3 -RetryIntervalSeconds 1 } |
      Should -Throw '*page setup failed*'

    $Script:AcquireCount | Should -Be 1
    Should -Invoke Save-PlaywrightScreenshot -ModuleName Playwright -Times 1 -ParameterFilter { $Failed }
    Should -Invoke Start-Sleep -ModuleName Playwright -Times 0
  }

  It 'surfaces cleanup failure and does not retry when both operation and recycle fail' {
    $Script:AcquireCount = 0
    Mock Start-Sleep { throw 'Unexpected retry sleep after cleanup failure.' } -ModuleName Playwright
    Mock Get-PlaywrightSession {
      $Script:AcquireCount++
      [Dumplings.Playwright.Tests.SignalSession]::new()
    } -ModuleName Playwright
    Mock Open-PlaywrightPage { throw 'operation failed' } -ModuleName Playwright
    Mock Exit-PlaywrightLease { throw 'recycle cleanup failed' } -ModuleName Playwright

    $Caught = $null
    try {
      $null = Invoke-PlaywrightFetch -Uri 'https://example.test/page' -Headless -MaximumRetryCount 3 -RetryIntervalSeconds 1
    } catch {
      $Caught = $_
    }

    $Caught | Should -Not -BeNullOrEmpty
    $Caught.Exception.Message | Should -BeLike '*recycle cleanup failed*'
    $Caught.Exception.Message | Should -BeLike '*operation failed*'
    $Script:AcquireCount | Should -Be 1
    Should -Invoke Start-Sleep -ModuleName Playwright -Times 0
  }

  It 'surfaces recorded Disposed outcome when pool is disposed while queued' {
    $Pool = [Dumplings.WebDriver.WebDriverLeasePool]::new()
    $Global:DumplingsStorage['__DumplingsPlaywrightLeasePool'] = $Pool
    $HolderFactory = [Func[Dumplings.WebDriver.WebDriverResource]] {
      $Session = [Dumplings.Playwright.Tests.SignalSession]::new()
      [Dumplings.WebDriver.WebDriverResource]::new($Session, $null, 0, 'Test:Headless', [string[]]@())
    }
    $null = $Pool.Acquire('holder-owner', 'Test:Headless', $HolderFactory, [timespan]::FromSeconds(30), [timespan]::FromSeconds(5))

    $Script:AcquireCount = 0
    Mock Start-Sleep { throw 'Unexpected retry sleep after queued disposal.' } -ModuleName Playwright
    Mock Get-PlaywrightLease {
      $Script:AcquireCount++
      $Factory = [Func[Dumplings.WebDriver.WebDriverResource]] {
        throw 'factory should not run for disposed waiter'
      }
      & $Script:PlaywrightModule {
        param($ResourceFactory)
        Request-PlaywrightPoolLease -OwnerId (Get-PlaywrightLeaseOwnerId) -Configuration 'Test:Headless' -Factory $ResourceFactory
      } $Factory
    } -ModuleName Playwright

    $Disposer = Start-ThreadJob -ArgumentList $Pool -ScriptBlock {
      param($SharedPool)
      $Deadline = [DateTime]::UtcNow.AddSeconds(5)
      while ($SharedPool.PendingCount -lt 1 -and [DateTime]::UtcNow -lt $Deadline) { Start-Sleep -Milliseconds 10 }
      $SharedPool.Dispose()
    }

    try {
      $Caught = $null
      try {
        $null = Invoke-PlaywrightFetch -Uri 'https://example.test/page' -Headless -MaximumRetryCount 3 -RetryIntervalSeconds 1
      } catch {
        $Caught = $_
      }

      $Caught | Should -Not -BeNullOrEmpty
      $Caught.Exception.Message | Should -BeLike "*$($Global:DumplingsPlaywrightLeaseOwnerId)*Disposed*while the task was waiting*"
      $Script:AcquireCount | Should -Be 1
      Should -Invoke Start-Sleep -ModuleName Playwright -Times 0
      $null = $Disposer | Wait-Job -Timeout 10
    } finally {
      $Disposer | Remove-Job -Force -ErrorAction SilentlyContinue
    }
  }

  It 'gives TimedOut precedence over reset failure when preempted during successful cleanup' {
    & $Script:PlaywrightModule { $Script:DumplingsPluginConfiguration.LeaseDurationSeconds = 1 }
    $WaiterRef = @{ Job = $null }
    Mock Get-PlaywrightLease {
      $Factory = [Func[Dumplings.WebDriver.WebDriverResource]] {
        $Session = [Dumplings.Playwright.Tests.SignalSession]::new()
        $Session.OnReset = [Func[bool]] {
          $null = $Session.WaitForDisposed(5000)
          $false
        }.GetNewClosure()
        [Dumplings.WebDriver.WebDriverResource]::new($Session, $null, 0, 'Test:Headless', [string[]]@())
      }
      & $Script:PlaywrightModule {
        param($ResourceFactory)
        Request-PlaywrightPoolLease -OwnerId (Get-PlaywrightLeaseOwnerId) -Configuration 'Test:Headless' -Factory $ResourceFactory
      } $Factory
    } -ModuleName Playwright

    try {
      $Emitted = [Collections.Generic.List[object]]::new()
      $Caught = $null
      try {
        Use-PlaywrightPage -Headless {
          $Pool = $Global:DumplingsStorage['__DumplingsPlaywrightLeasePool']
          $WaiterRef.Job = Start-ThreadJob -ArgumentList $Pool -ScriptBlock {
            param($SharedPool)
            $InnerFactory = [Func[Dumplings.WebDriver.WebDriverResource]] {
              $InnerSession = [Dumplings.Playwright.Tests.SignalSession]::new()
              [Dumplings.WebDriver.WebDriverResource]::new($InnerSession, $null, 0, 'Test:Headless', [string[]]@())
            }
            $Next = $SharedPool.Acquire('owner-reset-waiter', 'Test:Headless', $InnerFactory, [timespan]::FromSeconds(5), [timespan]::FromSeconds(10))
            $null = $SharedPool.Release('owner-reset-waiter', $Next.Generation, 'Released', $false, 'released')
            $Next.OwnerId
          }
          $QueueDeadline = [DateTime]::UtcNow.AddSeconds(5)
          while ($Pool.PendingCount -lt 1 -and [DateTime]::UtcNow -lt $QueueDeadline) { Start-Sleep -Milliseconds 10 }
          'should-not-emit'
        } | ForEach-Object { $Emitted.Add($_) }
      } catch {
        $Caught = $_
      }

      $Emitted.Count | Should -Be 0
      $Caught | Should -Not -BeNullOrEmpty
      $Caught.Exception.Message | Should -BeLike '*TimedOut*expired while another task was waiting*'
      $Caught.Exception.Message | Should -Not -BeLike '*could not be reset*'
      $WaiterRef.Job | Wait-Job -Timeout 10 | Receive-Job -ErrorAction Stop | Should -BeExactly 'owner-reset-waiter'
    } finally {
      if ($WaiterRef.Job) { $WaiterRef.Job | Remove-Job -Force -ErrorAction SilentlyContinue }
    }
  }

  It 'preserves Disposed outcome when pool is disposed and removed after acquisition before control returns to the scope' {
    $Script:AcquireCount = 0
    Mock Start-Sleep { throw 'Unexpected retry sleep after pool disposal.' } -ModuleName Playwright
    Mock Get-PlaywrightLease {
      $Script:AcquireCount++
      $Factory = [Func[Dumplings.WebDriver.WebDriverResource]] {
        $Session = [Dumplings.Playwright.Tests.SignalSession]::new()
        [Dumplings.WebDriver.WebDriverResource]::new($Session, $null, 0, 'Test:Headless', [string[]]@())
      }
      $Lease = & $Script:PlaywrightModule {
        param($ResourceFactory)
        Request-PlaywrightPoolLease -OwnerId (Get-PlaywrightLeaseOwnerId) -Configuration 'Test:Headless' -Factory $ResourceFactory
      } $Factory
      # Simulate runner:stopping disposing and removing the pool from shared storage
      # right after Acquire returns and before Invoke-PlaywrightPageScope resumes.
      $Pool = $Global:DumplingsStorage['__DumplingsPlaywrightLeasePool']
      $Pool.Dispose()
      $Global:DumplingsStorage.Remove('__DumplingsPlaywrightLeasePool')
      return $Lease
    } -ModuleName Playwright
    Mock Open-PlaywrightPage { [Dumplings.Playwright.Tests.FakeResponse]::new() } -ModuleName Playwright

    $Emitted = [Collections.Generic.List[object]]::new()
    $Caught = $null
    try {
      Invoke-PlaywrightFetch -Uri 'https://example.test/page' -Headless -MaximumRetryCount 3 -RetryIntervalSeconds 1 |
        ForEach-Object { $Emitted.Add($_) }
    } catch {
      $Caught = $_
    }

    $Emitted.Count | Should -Be 0
    $Caught | Should -Not -BeNullOrEmpty
    $Caught.Exception.Message | Should -BeLike '*Disposed*pool was disposed*'
    $Script:AcquireCount | Should -Be 1
    Should -Invoke Start-Sleep -ModuleName Playwright -Times 0
  }

  It 'fails fast when acquiring from an already-disposed pool with no owner record' {
    $DisposedPool = [Dumplings.WebDriver.WebDriverLeasePool]::new()
    $DisposedPool.Dispose()
    $Global:DumplingsStorage['__DumplingsPlaywrightLeasePool'] = $DisposedPool

    $Script:AcquireCount = 0
    Mock Start-Sleep { throw 'Unexpected retry sleep after pool disposal.' } -ModuleName Playwright
    Mock Get-PlaywrightLease {
      $Script:AcquireCount++
      $Factory = [Func[Dumplings.WebDriver.WebDriverResource]] {
        throw 'factory should not run on disposed pool'
      }
      & $Script:PlaywrightModule {
        param($ResourceFactory)
        Request-PlaywrightPoolLease -OwnerId (Get-PlaywrightLeaseOwnerId) -Configuration 'Test:Headless' -Factory $ResourceFactory
      } $Factory
    } -ModuleName Playwright

    { Invoke-PlaywrightFetch -Uri 'https://example.test/page' -Headless -MaximumRetryCount 3 -RetryIntervalSeconds 1 } |
      Should -Throw '*WebDriverLeasePool*'

    $DisposedPool.GetOutcome($Global:DumplingsPlaywrightLeaseOwnerId) | Should -BeNullOrEmpty
    $Script:AcquireCount | Should -Be 1
    Should -Invoke Start-Sleep -ModuleName Playwright -Times 0
  }

  It 'recycles with Stopped on transient Attempt 1 failure, succeeds on Attempt 2, and passes task:after hook' {
    $Script:OpenAttempts = 0
    $Script:SleepCount = 0
    Mock Start-Sleep { $Script:SleepCount++ } -ModuleName Playwright
    Mock Get-PlaywrightLease {
      $Factory = [Func[Dumplings.WebDriver.WebDriverResource]] {
        $Session = [Dumplings.Playwright.Tests.SignalSession]::new()
        [Dumplings.WebDriver.WebDriverResource]::new($Session, $null, 0, 'Test:Headless', [string[]]@())
      }
      & $Script:PlaywrightModule {
        param($ResourceFactory)
        Request-PlaywrightPoolLease -OwnerId (Get-PlaywrightLeaseOwnerId) -Configuration 'Test:Headless' -Factory $ResourceFactory
      } $Factory
    } -ModuleName Playwright
    Mock Open-PlaywrightPage {
      $Script:OpenAttempts++
      if ($Script:OpenAttempts -eq 1) { throw 'transient navigation failure' }
      [Dumplings.Playwright.Tests.FakeResponse]::new()
    } -ModuleName Playwright

    $HookContext = [ordered]@{
      Storage      = $Global:DumplingsStorage
      WorkerName   = 'DumplingsWok0'
      TaskName     = 'Retry.Package'
      InvocationId = 'retry-inv'
      Task         = [pscustomobject]@{ InvocationSucceeded = $true; InvocationSkipped = $false }
      Items        = [ordered]@{}
    }

    $null = Invoke-DumplingsPluginHook -Runtime $Script:FetchPluginRuntime -Name 'task:before' -Context $HookContext
    $OwnerId = $Global:DumplingsPlaywrightLeaseOwnerId

    $Result = Invoke-PlaywrightFetch -Uri 'https://example.test/page' -Headless -MaximumRetryCount 3 -RetryIntervalSeconds 1

    $Result.AttemptCount | Should -Be 2
    $Result.StatusCode | Should -Be 200
    $Script:OpenAttempts | Should -Be 2
    $Script:SleepCount | Should -Be 1

    $Pool = $Global:DumplingsStorage['__DumplingsPlaywrightLeasePool']
    $Events = @($Pool.DrainEvents().EventType)
    $Events | Should -Contain 'Stopped'
    $Events | Should -Contain 'Released'
    [string]$Pool.GetOutcome($OwnerId).Outcome | Should -BeExactly 'Stopped'

    $null = Invoke-DumplingsPluginHook -Runtime $Script:FetchPluginRuntime -Name 'task:after' -Context $HookContext -Reverse

    $HookContext.Task.InvocationSucceeded | Should -BeTrue
    $Pool.GetOutcome($OwnerId) | Should -BeNullOrEmpty
  }

  It 'does not retry or blame the lease when a downstream pipeline consumer fails after Invoke-PlaywrightFetch' {
    $Script:OpenAttempts = 0
    Mock Start-Sleep { throw 'Unexpected retry sleep on downstream failure.' } -ModuleName Playwright
    Mock Get-PlaywrightLease {
      $Factory = [Func[Dumplings.WebDriver.WebDriverResource]] {
        $Session = [Dumplings.Playwright.Tests.SignalSession]::new()
        [Dumplings.WebDriver.WebDriverResource]::new($Session, $null, 0, 'Test:Headless', [string[]]@())
      }
      & $Script:PlaywrightModule {
        param($ResourceFactory)
        Request-PlaywrightPoolLease -OwnerId (Get-PlaywrightLeaseOwnerId) -Configuration 'Test:Headless' -Factory $ResourceFactory
      } $Factory
    } -ModuleName Playwright
    Mock Open-PlaywrightPage {
      $Script:OpenAttempts++
      [Dumplings.Playwright.Tests.FakeResponse]::new()
    } -ModuleName Playwright

    { Invoke-PlaywrightFetch -Uri 'https://example.test/page' -Headless -MaximumRetryCount 3 -RetryIntervalSeconds 1 |
        ForEach-Object { throw 'downstream parse failure' } } | Should -Throw '*downstream parse failure*'

    $Script:OpenAttempts | Should -Be 1
    $Pool = $Global:DumplingsStorage['__DumplingsPlaywrightLeasePool']
    [string]$Pool.GetOutcome($Global:DumplingsPlaywrightLeaseOwnerId).Outcome | Should -BeExactly 'Released'
    Should -Invoke Start-Sleep -ModuleName Playwright -Times 0
  }
}

Describe 'Playwright runner lifecycle hooks' {
  BeforeAll {
    $CoreRuntime = Join-Path $Script:DumplingsRepositoryRoot 'Core/Libraries/PluginRuntime.psm1'
    if (!(Test-Path -LiteralPath $CoreRuntime -PathType Leaf)) {
      throw "Missing Core plugin runtime at $CoreRuntime"
    }
    Import-Module $CoreRuntime -ErrorAction Stop
    $PluginRoot = Join-Path $Script:DumplingsModuleRoot 'Plugins/Browser.Playwright'
    $Definition = & (Join-Path $PluginRoot 'Runtime.ps1')
    $Definition.Id = 'Browser.Playwright'
    $Definition.Config = Import-PowerShellDataFile -LiteralPath (Join-Path $PluginRoot 'Defaults.psd1')
    $Script:PlaywrightPluginRuntime = Start-DumplingsPluginRuntime -Plugin @($Definition)
  }

  AfterAll {
    if ($Script:PlaywrightPluginRuntime) {
      $Script:PlaywrightPluginRuntime.Dispose()
    }
  }

  BeforeEach {
    $Global:DumplingsStorage = [hashtable]::Synchronized(@{})
    $Global:DumplingsPreference = [ordered]@{ PlaywrightLeaseDurationSeconds = 30; Timeout = 60 }
    $Script:Context = [ordered]@{
      Storage      = $Global:DumplingsStorage
      WorkerName   = 'DumplingsWok0'
      TaskName     = 'Test.Package'
      InvocationId = 'invocation'
      Task         = [pscustomobject]@{ InvocationSucceeded = $true; InvocationSkipped = $false }
      Items        = [ordered]@{}
    }
  }

  AfterEach {
    if ($Global:DumplingsStorage.ContainsKey('__DumplingsPlaywrightLeasePool')) {
      $Global:DumplingsStorage['__DumplingsPlaywrightLeasePool'].Dispose()
      $Global:DumplingsStorage.Remove('__DumplingsPlaywrightLeasePool')
    }
    Remove-Variable -Name DumplingsPlaywrightLeaseOwnerId -Scope Global -ErrorAction SilentlyContinue
    Remove-Variable -Name DumplingsWebDriverLeaseOwnerId -Scope Global -ErrorAction SilentlyContinue
  }

  It 'assigns and clears the same task owner without creating an unused pool' {
    $null = Invoke-DumplingsPluginHook -Runtime $Script:PlaywrightPluginRuntime -Name 'task:before' -Context $Script:Context
    $Global:DumplingsPlaywrightLeaseOwnerId | Should -BeExactly 'DumplingsWok0/Test.Package/invocation'

    $null = Invoke-DumplingsPluginHook -Runtime $Script:PlaywrightPluginRuntime -Name 'task:after' -Context $Script:Context -Reverse

    $Global:DumplingsStorage.ContainsKey('__DumplingsPlaywrightLeasePool') | Should -BeFalse
    Get-Variable DumplingsPlaywrightLeaseOwnerId -Scope Global -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
  }

  It 'retains a disposed Playwright pool until final runner shutdown' {
    $Pool = [IO.MemoryStream]::new()
    $Global:DumplingsStorage['__DumplingsPlaywrightLeasePool'] = $Pool

    $null = Invoke-DumplingsPluginHook -Runtime $Script:PlaywrightPluginRuntime -Name 'worker:before-forced-stop' -Context $Script:Context -Reverse

    $Pool.CanRead | Should -BeFalse
    $Global:DumplingsStorage.ContainsKey('__DumplingsPlaywrightLeasePool') | Should -BeTrue

    $null = Invoke-DumplingsPluginHook -Runtime $Script:PlaywrightPluginRuntime -Name 'runner:stopping' -Context $Script:Context -Reverse
    $Global:DumplingsStorage.ContainsKey('__DumplingsPlaywrightLeasePool') | Should -BeFalse
  }

  It 'marks a successful task failed after Playwright lease preemption' {
    Mock -ModuleName BrowserCommon Complete-DumplingsPlaywrightLease {
      [pscustomobject]@{ Outcome = 'TimedOut'; Message = 'lease expired under contention' }
    }
    $null = Invoke-DumplingsPluginHook -Runtime $Script:PlaywrightPluginRuntime -Name 'task:before' -Context $Script:Context

    { $null = Invoke-DumplingsPluginHook -Runtime $Script:PlaywrightPluginRuntime -Name 'task:after' -Context $Script:Context -Reverse } |
      Should -Throw '*Test.Package*Playwright*TimedOut*'

    $Script:Context.Task.InvocationSucceeded | Should -BeFalse
    $Script:Context.Task.InvocationSkipped | Should -BeFalse
    $Script:Context.Items.Count | Should -Be 0
  }

  It 'clears owner state on ordinary task completion without firing CommandNotFoundAction when browser modules are unloaded' {
    Remove-Module -Name Playwright -Force -ErrorAction SilentlyContinue
    Remove-Module -Name WebDriver -Force -ErrorAction SilentlyContinue
    $OriginalCnf = $ExecutionContext.InvokeCommand.CommandNotFoundAction
    $CnfHits = [Collections.Generic.List[string]]::new()
    $ExecutionContext.InvokeCommand.CommandNotFoundAction = {
      param($CommandName, $EventArgs)
      $CnfHits.Add($CommandName)
    }.GetNewClosure()
    try {
      $null = Invoke-DumplingsPluginHook -Runtime $Script:PlaywrightPluginRuntime -Name 'task:before' -Context $Script:Context
      $Global:DumplingsPlaywrightLeaseOwnerId | Should -BeExactly 'DumplingsWok0/Test.Package/invocation'
      $Script:Context.Items.Contains('PackageModule.Playwright.OwnerId') | Should -BeTrue

      $null = Invoke-DumplingsPluginHook -Runtime $Script:PlaywrightPluginRuntime -Name 'task:after' -Context $Script:Context -Reverse

      @($CnfHits) | Should -HaveCount 0
      (Get-Module -Name Playwright) | Should -BeNullOrEmpty
      (Get-Module -Name WebDriver) | Should -BeNullOrEmpty
      $Script:Context.Items.Count | Should -Be 0
      (Get-Variable -Name DumplingsPlaywrightLeaseOwnerId -Scope Global -ErrorAction SilentlyContinue) | Should -BeNullOrEmpty
      (Get-Variable -Name DumplingsWebDriverLeaseOwnerId -Scope Global -ErrorAction SilentlyContinue) | Should -BeNullOrEmpty
    } finally {
      $ExecutionContext.InvokeCommand.CommandNotFoundAction = $OriginalCnf
      $Script:PlaywrightModule = Import-Module $Script:ModulePath -Force -PassThru -DisableNameChecking
    }
  }
}

Describe 'Playwright task integration contract' {
  BeforeEach {
    $TaskRoot = Join-Path $Script:DumplingsRepositoryRoot 'Tasks'
    if (!(Test-Path -LiteralPath $TaskRoot -PathType Container)) { Set-ItResult -Skipped -Because 'The superproject Tasks directory is unavailable.' }
  }

  It 'requires task scripts to use the scoped API' {
    $Violations = Get-ChildItem -LiteralPath $TaskRoot -Filter 'Script*.ps1' -File -Recurse |
      Select-String -Pattern '\bGet-Playwright(?:Session|Page)\b|\.RouteAsync\s*\('
    $Violations | Should -BeNullOrEmpty
  }

  It 'contains no task-side Selenium dependencies after migration' {
    $Violations = Get-ChildItem -LiteralPath $TaskRoot -Filter 'Script*.ps1' -File -Recurse |
      Select-String -Pattern '\b(?:Use|Get|New)-(?:Edge|Firefox)Driver\b|OpenQA\.Selenium|\bWebDriverWait\b'
    $Violations | Should -BeNullOrEmpty
  }
}

Describe 'Shared Playwright real runspace smoke' -Tag Integration {
  It 'reuses one browser across isolated task contexts without async PowerShell callbacks' -Skip:($env:DUMPLINGS_PLAYWRIGHT_INTEGRATION -ne '1') {
    $RuntimePath = $env:DUMPLINGS_PLAYWRIGHT_RUNTIME_PATH
    if ([string]::IsNullOrWhiteSpace($RuntimePath)) { throw 'DUMPLINGS_PLAYWRIGHT_RUNTIME_PATH is required for integration tests.' }
    $Storage = [hashtable]::Synchronized(@{})
    $Jobs = foreach ($Index in 1..3) {
      Start-ThreadJob -ArgumentList $Script:ModulePath, $RuntimePath, $Storage, $Index -ScriptBlock {
        param($ModulePath, $RuntimePath, $SharedStorage, $Number)
        $env:DUMPLINGS_PLAYWRIGHT_RUNTIME_PATH = $RuntimePath
        $Global:DumplingsStorage = $SharedStorage
        $Global:DumplingsPreference = [ordered]@{ PlaywrightLeaseDurationSeconds = 30; Timeout = 60 }
        $Global:DumplingsPlaywrightLeaseOwnerId = "integration-${Number}"
        Import-Module $ModulePath -Force -DisableNameChecking
        $Result = Use-PlaywrightPage -Stealth -Headless {
          param($Page, $Context, $Browser)
          # The image is aborted by the compiled C# route callback. Completion
          # verifies that Playwright never tries to invoke PowerShell asynchronously.
          $null = Wait-PlaywrightTask ($Page.GotoAsync("data:text/html,<main id='ready'>${Number}</main><img src='https://example.invalid/blocked.png'>"))
          [pscustomobject]@{
            BrowserVersion = $Browser.Version
            Text           = Wait-PlaywrightTask ($Page.Locator('#ready').TextContentAsync())
            WebDriver      = Wait-PlaywrightTask ($Page.EvaluateAsync[object]('() => navigator.webdriver', $null))
          }
        }
        $null = Complete-DumplingsPlaywrightLease -OwnerId "integration-${Number}"
        $Result
      }
    }

    try {
      $Jobs | Wait-Job -Timeout 90 | Should -HaveCount 3
      $Results = @($Jobs | Receive-Job -ErrorAction Stop)
      @($Results.Text | Sort-Object) | Should -Be @('1', '2', '3')
      @($Results.BrowserVersion | Sort-Object -Unique) | Should -HaveCount 1
      @($Results.WebDriver | Where-Object { $_ }) | Should -HaveCount 0
      $Pool = $Storage['__DumplingsPlaywrightLeasePool']
      $Pool.ActiveOwnerId | Should -BeNullOrEmpty
      $DriverProcessId = $Pool.ResourceServiceProcessId
      $DriverProcessId | Should -BeGreaterThan 0
      (Get-Process -Id $DriverProcessId -ErrorAction Stop).ProcessName | Should -BeExactly 'node'

      $Pool.Dispose()
      $Storage.Remove('__DumplingsPlaywrightLeasePool')
      $Deadline = [DateTime]::UtcNow.AddSeconds(10)
      while ((Get-Process -Id $DriverProcessId -ErrorAction SilentlyContinue) -and [DateTime]::UtcNow -lt $Deadline) {
        Start-Sleep -Milliseconds 100
      }
      Get-Process -Id $DriverProcessId -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
    } finally {
      $Jobs | Remove-Job -Force -ErrorAction SilentlyContinue
      if ($Storage.ContainsKey('__DumplingsPlaywrightLeasePool')) {
        $Storage['__DumplingsPlaywrightLeasePool'].Dispose()
        $Storage.Remove('__DumplingsPlaywrightLeasePool')
      }
    }
  }
}
