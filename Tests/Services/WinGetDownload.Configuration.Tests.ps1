#Requires -Version 7.4
# SPDX-License-Identifier: MIT

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
  $Core = & (Join-Path $Script:DumplingsModuleRoot 'Utilities/Resolve-CoreCheckout.ps1')
  Import-Module (Join-Path $Core 'Libraries/PluginStore.psm1') -Global -ErrorAction Stop
  Import-Module (Join-Path $Core 'Libraries/PluginRuntime.psm1') -Global -ErrorAction Stop
  Import-Module powershell-yaml -ErrorAction Stop
  $Script:DownloadRoot = Join-Path $Script:DumplingsPluginRoot 'Plugins/WinGet.Download'
  $Script:DownloadModule = Import-Module (Join-Path $Script:DownloadRoot 'Libraries/WinGet/WinGetDownload.psm1') -Global -PassThru -ErrorAction Stop

  function Get-DownloadOwnerTestPlan ([string]$Settings) {
    $Store = [IO.Path]::GetRelativePath($TestDrive, $Script:DumplingsModuleRoot).Replace("'", "''")
    $Preset = Join-Path $TestDrive 'DownloadPreset.yaml'
    [IO.File]::WriteAllText($Preset, @"
- { id: test-store, name: 'core:plugin-store', config: { path: '$Store' } }
- { id: download, name: WinGet.Download, config: { $Settings } }
"@)
    Get-DumplingsPluginLoadPlan -Path $Preset
  }
}

Describe 'WinGet.Download owner configuration' -Tag Unit {
  BeforeEach {
    $Destination = Join-Path $TestDrive 'mock-installer.bin'
    $Arguments = @{ Uri = 'https://example.invalid/installer.bin'; DestinationPath = $Destination }
    Mock Get-WinGetDownloadUserAgent -ModuleName WinGetDownload { 'Dumplings-Test' }
  }

  It 'binds standalone, preset and explicit defaults for <Command>' -ForEach @(
    @{ Command = 'Invoke-WinGetWinINetDownload' }
    @{ Command = 'Invoke-WinGetDeliveryOptimizationDownload' }
  ) {
    $CaptureTimeouts = { @($ConnectionTimeoutSeconds, $OperationTimeoutSeconds) }
    Mock Open-WinGetWinINetDownloadOperation -ModuleName WinGetDownload -MockWith $CaptureTimeouts
    Mock Open-WinGetDeliveryOptimizationDownloadOperation -ModuleName WinGetDownload -MockWith $CaptureTimeouts
    Mock Invoke-WinGetDownloadOperation -ModuleName WinGetDownload {
      @{
        Poller = @($ConnectionTimeoutSeconds, $OperationTimeoutSeconds, $MaximumRetryCount, $RetryIntervalSec, $MaximumRetryDelaySeconds, $MaximumTotalRetryDelaySeconds)
        Native = @(& $StartOperation 1 $OperationArgument)
      }
    }

    $Standalone = & $Command @Arguments
    $Standalone.Poller | Should -Be @(15, 15, 3, 3, 30, 60)
    $Standalone.Native | Should -Be @(15, 15)

    $Plan = Get-DownloadOwnerTestPlan 'ConnectionTimeoutSeconds: 7, OperationTimeoutSeconds: 43, MaximumRetryCount: 2, RetryIntervalSec: 4, MaximumRetryDelaySeconds: 8, MaximumTotalRetryDelaySeconds: 12'
    $Loaded = . Import-DumplingsPluginLoadPlan -Plan $Plan -PassThru
    try {
      $Configured = & $Command @Arguments
      $Configured.Poller | Should -Be @(7, 43, 2, 4, 8, 12)
      $Configured.Native | Should -Be @(7, 43)

      $Explicit = & $Command @Arguments -TimeoutSec 0 -OperationTimeoutSeconds 0 -MaximumRetryCount 0 -RetryIntervalSec 1 -MaximumRetryDelaySeconds 0 -MaximumTotalRetryDelaySeconds 0
      $Explicit.Poller | Should -Be @(0, 0, 0, 1, 0, 0)
      $Explicit.Native | Should -Be @(0, 0)
    } finally { $Loaded.Runtime.Dispose() }

    (& $Command @Arguments).Poller | Should -Be @(15, 15, 3, 3, 30, 60)
  }

  It 'applies the configured retry budget in the real loop before falling back to WinINet' {
    Mock Start-Sleep -ModuleName WinGetDownload {}
    Mock Open-WinGetDeliveryOptimizationDownloadOperation -ModuleName WinGetDownload {
      $Result = [Dumplings.WinGetDownload.DownloadResult]::new()
      $Result.Method = 'DeliveryOptimization'
      $Result.HttpStatusCode = 503
      $Operation = [pscustomobject]@{ IsCompleted = $true; Result = $Result }
      $Operation | Add-Member ScriptMethod Wait { return $true }
      $Operation | Add-Member ScriptMethod Dispose {}
      $Operation
    }
    Mock Open-WinGetWinINetDownloadOperation -ModuleName WinGetDownload {
      [IO.File]::WriteAllBytes($DestinationPath, [byte[]]@(0x4D, 0x5A, 1, 2))
      $Result = [Dumplings.WinGetDownload.DownloadResult]::new()
      $Result.Method = 'WinINet'
      $Result.HttpStatusCode = 200
      $Result.Success = $true
      $Operation = [pscustomobject]@{ IsCompleted = $true; Result = $Result }
      $Operation | Add-Member ScriptMethod Wait { return $true }
      $Operation | Add-Member ScriptMethod Dispose {}
      $Operation
    }

    $Plan = Get-DownloadOwnerTestPlan 'ConnectionTimeoutSeconds: 9, OperationTimeoutSeconds: 41, RetryIntervalSec: 4, MaximumRetryDelaySeconds: 6, MaximumTotalRetryDelaySeconds: 7'
    $Loaded = . Import-DumplingsPluginLoadPlan -Plan $Plan -PassThru
    try {
      $Result = Invoke-WinGetInstallerDownload @Arguments -WarningAction SilentlyContinue
      $Result.Method | Should -BeExactly 'WinINet'
      $Result.FallbackOccurred | Should -BeTrue
      Should -Invoke Open-WinGetDeliveryOptimizationDownloadOperation -ModuleName WinGetDownload -Exactly 2 -ParameterFilter {
        $ConnectionTimeoutSeconds -eq 9 -and $OperationTimeoutSeconds -eq 41
      }
      Should -Invoke Open-WinGetWinINetDownloadOperation -ModuleName WinGetDownload -Exactly 1 -ParameterFilter {
        $ConnectionTimeoutSeconds -eq 9 -and $OperationTimeoutSeconds -eq 41
      }
      Should -Invoke Start-Sleep -ModuleName WinGetDownload -Exactly 1 -ParameterFilter { $Seconds -eq 4 }
    } finally { $Loaded.Runtime.Dispose() }
  }

  It 'leaves the diagnostic probe defaults unchanged under an active owner configuration' {
    $Failure = {
      $Result = [Dumplings.WinGetDownload.DownloadResult]::new()
      $Result.Method = 'WinINet'
      $Result.HttpStatusCode = 403
      $Result.DestinationPath = $DestinationPath
      $Result
    }
    Mock Invoke-WinGetWinINetDownload -ModuleName WinGetDownload -MockWith $Failure
    Mock Invoke-WinGetDeliveryOptimizationDownload -ModuleName WinGetDownload -MockWith $Failure
    $Plan = Get-DownloadOwnerTestPlan 'ConnectionTimeoutSeconds: 9, OperationTimeoutSeconds: 41, MaximumRetryCount: 0'
    $Loaded = . Import-DumplingsPluginLoadPlan -Plan $Plan -PassThru
    try {
      $null = Test-WinGetInstallerDownload -Uri $Arguments.Uri -Method Both -DestinationDirectory $TestDrive
      Should -Invoke Invoke-WinGetWinINetDownload -ModuleName WinGetDownload -Exactly 1 -ParameterFilter {
        $ConnectionTimeoutSeconds -eq 15 -and $OperationTimeoutSeconds -eq 15 -and $MaximumRetryCount -eq 3
      }
      Should -Invoke Invoke-WinGetDeliveryOptimizationDownload -ModuleName WinGetDownload -Exactly 1 -ParameterFilter {
        $ConnectionTimeoutSeconds -eq 15 -and $OperationTimeoutSeconds -eq 15 -and $MaximumRetryCount -eq 3
      }
    } finally { $Loaded.Runtime.Dispose() }
  }

  It 'restores the standalone settings when a later runtime activation fails' {
    Mock Invoke-WinGetDownloadOperation -ModuleName WinGetDownload { $OperationTimeoutSeconds }
    $Definition = & (Join-Path $Script:DownloadRoot 'Runtime.ps1')
    $Definition.Id = 'WinGet.Download'
    $Definition.Config = Import-PowerShellDataFile (Join-Path $Script:DownloadRoot 'Defaults.psd1')
    $Definition.Config.OperationTimeoutSeconds = 52
    $Later = @{
      Id    = 'ZZ.Rollback'
      Apply = {
        if ((Invoke-WinGetWinINetDownload @Arguments -UserAgent 'Dumplings-Test') -ne 52) { throw 'Download settings were not activated.' }
        throw 'Intentional downstream startup failure.'
      }.GetNewClosure()
    }
    { Start-DumplingsPluginRuntime -Plugin $Definition, $Later -Confirm:$false } | Should -Throw '*Intentional downstream startup failure*'
    Invoke-WinGetWinINetDownload @Arguments -UserAgent 'Dumplings-Test' | Should -Be 15
    (& $Script:DownloadModule { Get-Variable -Name DumplingsPluginConfigurationOwner -Scope Script -ErrorAction Ignore }) |
      Should -BeNullOrEmpty
  }

  It 'rejects <Settings> before taking ownership of the module' -ForEach @(
    @{ Settings = 'OperationTimeoutSeconds: -1' }
    @{ Settings = 'ConnectionTimeoutSeconds: 2147483648' }
    @{ Settings = 'MaximumRetryCount: 1.5' }
    @{ Settings = 'RetryIntervalSec: 0' }
    @{ Settings = "MaximumRetryDelaySeconds: '3'" }
    @{ Settings = 'MaximumTotalRetryDelaySeconds: null' }
    @{ Settings = 'UnknownSetting: 1' }
  ) {
    $Plan = Get-DownloadOwnerTestPlan $Settings
    { . Import-DumplingsPluginLoadPlan -Plan $Plan -PassThru } | Should -Throw '*does not satisfy its schema*'
    (& $Script:DownloadModule { Get-Variable -Name DumplingsPluginConfigurationOwner -Scope Script -ErrorAction Ignore }) |
      Should -BeNullOrEmpty
  }
}
