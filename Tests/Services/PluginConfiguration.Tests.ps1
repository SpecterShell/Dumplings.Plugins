. (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
  $Core = & (Join-Path $Script:DumplingsModuleRoot 'Utilities/Resolve-CoreCheckout.ps1')
  Import-Module (Join-Path $Core 'Libraries/PluginStore.psm1') -Global
  Import-Module (Join-Path $Core 'Libraries/PluginRuntime.psm1') -Global
  Import-Module powershell-yaml
  $Script:SettingsModules = @{}
  foreach ($Pair in @{
      'Browser.WebDriver'  = 'Libraries/Browser/WebDriver.psm1'
      'Browser.Playwright' = 'Libraries/Browser/Playwright.psm1'
      'Messaging.Core'     = 'Libraries/Messaging/MessageQueue.psm1'
    }.GetEnumerator()) {
    $Script:SettingsModules[$Pair.Key] = Import-Module (Join-Path $Script:DumplingsModuleRoot "Plugins/$($Pair.Key)/$($Pair.Value)") -Global -PassThru
  }
}

Describe 'Preset-owned browser and queue settings' {
  It 'uses package defaults when called without Core activation' {
    (& $SettingsModules['Browser.WebDriver'] { (Get-WebDriverLeaseDuration).TotalSeconds }) | Should -Be 30
    (& $SettingsModules['Browser.Playwright'] { (Get-PlaywrightLeaseDuration).TotalSeconds }) | Should -Be 30
    (& $SettingsModules['Browser.Playwright'] { Get-PlaywrightOperationTimeout }) | Should -Be 30000
    $Queue = & $SettingsModules['Messaging.Core'] { New-MessageQueueRuntime }
    try {
      $Queue.IntervalSeconds | Should -Be 1
      $Queue.DefaultDrainTimeoutSeconds | Should -Be 300
    } finally { $Queue.Broker.Dispose(); $Queue.Cancellation.Dispose() }
  }

  It 'configures modules through the actual preset loader and restores standalone defaults' {
    $StorePath = [IO.Path]::GetRelativePath($TestDrive, $Script:DumplingsModuleRoot).Replace("'", "''")
    $PresetPath = Join-Path $TestDrive 'Preset.yaml'
    [IO.File]::WriteAllText($PresetPath, @"
- id: store
  name: core:plugin-store
  config:
    path: '$StorePath'
- id: selenium
  name: Browser.WebDriver
  config:
    LeaseDurationSeconds: 61
- id: playwright
  name: Browser.Playwright
  config:
    LeaseDurationSeconds: 62
    OperationTimeoutMilliseconds: 42000
- id: messages
  name: Messaging.Core
  config:
    IntervalSeconds: 0.25
    MaximumRetryDelaySeconds: 10
    MaximumTotalRetryDelaySeconds: 20
    DrainTimeoutSeconds: 120
"@)
    $Plan = Get-DumplingsPluginLoadPlan -Path $PresetPath
    $Loaded = . Import-DumplingsPluginLoadPlan -Plan $Plan -PassThru
    try {
      (& $SettingsModules['Browser.WebDriver'] { (Get-WebDriverLeaseDuration).TotalSeconds }) | Should -Be 61
      (& $SettingsModules['Browser.Playwright'] { (Get-PlaywrightLeaseDuration).TotalSeconds }) | Should -Be 62
      (& $SettingsModules['Browser.Playwright'] { Get-PlaywrightOperationTimeout }) | Should -Be 42000
      $Queue = & $SettingsModules['Messaging.Core'] { New-MessageQueueRuntime }
      try {
        $Queue.IntervalSeconds | Should -Be 0.25
        $Queue.MaximumRetryDelaySeconds | Should -Be 10
        $Queue.MaximumTotalDelaySeconds | Should -Be 20
        $Queue.DefaultDrainTimeoutSeconds | Should -Be 120
      } finally { $Queue.Broker.Dispose(); $Queue.Cancellation.Dispose() }
    } finally { $Loaded.Runtime.Dispose() }
    (& $SettingsModules['Browser.WebDriver'] { (Get-WebDriverLeaseDuration).TotalSeconds }) | Should -Be 30
    (& $SettingsModules['Browser.Playwright'] { Get-PlaywrightOperationTimeout }) | Should -Be 30000
  }

  It 'rejects invalid configuration before activating an owner' -ForEach @(
    @{ Owner = 'Browser.WebDriver'; Setting = 'LeaseDurationSeconds: 0' }
    @{ Owner = 'Browser.Playwright'; Setting = 'OperationTimeoutMilliseconds: -1' }
    @{ Owner = 'Messaging.Core'; Setting = 'IntervalSeconds: -1' }
    @{ Owner = 'Messaging.Core'; Setting = 'MaximumRetryDelaySeconds: 1.5' }
    @{ Owner = 'Messaging.Core'; Setting = 'UnknownSetting: 1' }
  ) {
    $StorePath = [IO.Path]::GetRelativePath($TestDrive, $Script:DumplingsModuleRoot).Replace("'", "''")
    $PresetPath = Join-Path $TestDrive 'Invalid.yaml'
    [IO.File]::WriteAllText($PresetPath, "- id: store`n  name: core:plugin-store`n  config:`n    path: '$StorePath'`n- id: target`n  name: $Owner`n  config:`n    $Setting`n")
    $Plan = Get-DumplingsPluginLoadPlan -Path $PresetPath
    { . Import-DumplingsPluginLoadPlan -Plan $Plan -PassThru } | Should -Throw '*does not satisfy its schema*'
    (& $SettingsModules[$Owner] { Get-Variable DumplingsPluginConfigurationOwner -Scope Script -ErrorAction Ignore }) | Should -BeNullOrEmpty
  }
}
