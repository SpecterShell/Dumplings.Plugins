# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

BeforeAll {
  $Script:PluginsRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../..'))
  $Script:RepoRoot = [IO.Path]::GetFullPath((Join-Path $Script:PluginsRoot '../..'))
  $Script:CoreRoot = Join-Path $Script:RepoRoot 'Core'
  $Script:PluginsDir = Join-Path $Script:PluginsRoot 'Plugins'
  Import-Module (Join-Path $Script:CoreRoot 'Libraries/Host.psm1') -Force -ErrorAction Stop
  Import-Module (Join-Path $Script:CoreRoot 'Libraries/PluginStore.psm1') -Force -ErrorAction Stop
  Import-Module (Join-Path $Script:CoreRoot 'Libraries/TaskLoop.psm1') -Force -ErrorAction Stop
}

Describe 'Process mode plugin integration via Coordinator IPC broker and providers:register' -Tag Unit {
  It 'arbitrates WinGet.Submission claims, records Host.StatusReport status.json with PassThru off, and registers Source.GitHubRelease in Process mode' {
    $Root = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))) -Force).FullName
    $LocalStore = (New-Item -ItemType Directory -Path (Join-Path $Root 'LocalStore/Proc.PluginProbe') -Force).FullName
    Set-Content -LiteralPath (Join-Path $LocalStore 'README.md') '# Proc.PluginProbe'
    Set-Content -LiteralPath (Join-Path $LocalStore 'LICENSE') 'Apache-2.0'
    Set-Content -LiteralPath (Join-Path $LocalStore 'Plugin.psd1') @'
@{
  Id                = 'Proc.PluginProbe'
  Version           = '1.0.0'
  Description       = 'Probe task provider for Process-mode plugin broker integration.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Dependencies      = @()
  Modules           = @()
  Initialize        = 'Initialize.ps1'
}
'@
    Set-Content -LiteralPath (Join-Path $LocalStore 'Initialize.ps1') @'
Register-DumplingsTaskProvider -Name ProbeTask -Create {
  param($Properties)
  [pscustomobject]@{
    Name                = $Properties.Name
    Path                = $Properties.Path
    Config              = $Properties.Config
    ScriptPath          = Join-Path $Properties.Path 'Script.ps1'
    InvocationSucceeded = $false
    InvocationSkipped   = $false
    CurrentState        = [ordered]@{ Version = '1.2.3' }
    Status              = @('Updated')
    Logs                = @('probe ok')
  }
}
'@

    foreach ($TName in 'PkgAlpha', 'PkgBeta') {
      $TDir = (New-Item -ItemType Directory -Path (Join-Path $Root "Tasks/$TName") -Force).FullName
      Set-Content -LiteralPath (Join-Path $TDir 'Config.yaml') "Type: ProbeTask`nWinGetIdentifier: Contoso.SharedApp"
      Set-Content -LiteralPath (Join-Path $TDir 'Script.ps1') @'
param($Context)
$Claim = Request-WinGetSubmissionClaim -Key 'Contoso.SharedApp' -Owner $Context.Name
$Registry = $Global:DumplingsSessionStorage.PluginRuntime
# Also verify Source.GitHubRelease registered via providers:register in this child process
$TaskHook = $Global:DumplingsSessionStorage.TaskScope
$Claim | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $Global:DumplingsOutput "$($Context.Name)-claim.json")
'@
    }

    # Add a third task that resolves github-release from ProviderRegistry via task:before
    $SourceCheckDir = (New-Item -ItemType Directory -Path (Join-Path $Root 'LocalStore/Proc.SourceProbe') -Force).FullName
    Set-Content -LiteralPath (Join-Path $SourceCheckDir 'README.md') '# Proc.SourceProbe'
    Set-Content -LiteralPath (Join-Path $SourceCheckDir 'LICENSE') 'Apache-2.0'
    Set-Content -LiteralPath (Join-Path $SourceCheckDir 'Plugin.psd1') @'
@{
  Id                = 'Proc.SourceProbe'
  Version           = '1.0.0'
  Description       = 'Checks ProviderRegistry has github-release registered in ProcessWorker.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Dependencies      = @()
  Modules           = @()
  Runtime           = 'Runtime.ps1'
}
'@
    Set-Content -LiteralPath (Join-Path $SourceCheckDir 'Runtime.ps1') @'
@{
  Apply = {
    param($Context)
    $Context.On('task:before', {
      param($Payload)
      $Desc = $Payload.Registry.Resolve('source', 'github-release')
      if ($null -eq $Desc -or -not $Desc.ScriptPath) {
        throw 'Source.GitHubRelease was not registered in ProcessWorker ProviderRegistry.'
      }
      Set-Content -LiteralPath (Join-Path $Payload.OutputPath "$($Payload.TaskName)-source.txt") $Desc.ScriptPath
    })
  }
}
'@

    $null = Export-DumplingsPluginStore -StorePath @($Script:PluginsDir) -Plugin @('Host.StatusReport', 'Messaging.Core', 'WinGet.Submission', 'Source.GitHubRelease') -Destination (Join-Path $Root 'ShippedBundle')
    $Preset = Join-Path $Root 'Preset.yaml'
    Set-Content -LiteralPath $Preset @'
- { id: shippedStore, name: 'core:plugin-store', config: { path: ShippedBundle/Plugins } }
- { id: localStore, name: 'core:plugin-store', config: { path: LocalStore } }
- { id: statusRep, name: Host.StatusReport }
- { id: msgCore, name: Messaging.Core }
- { id: wgSub, name: WinGet.Submission }
- { id: ghSrc, name: Source.GitHubRelease }
- { id: probeTasks, name: Proc.PluginProbe }
- { id: srcProbe, name: Proc.SourceProbe }
'@

    $Cmd = @"
Set-StrictMode -Version 3
`$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath '$($Root.Replace("'", "''"))'
Import-Module '$(Join-Path $Script:CoreRoot 'Libraries/Host.psm1')' -Force -ErrorAction Stop
Import-Module '$(Join-Path $Script:CoreRoot 'Libraries/TaskLoop.psm1')' -Force -ErrorAction Stop
`$null = Start-DumplingsHost -PresetPath '$($Preset.Replace("'", "''"))' -FallbackEntrypoint {
  param(`$HostContext)
  TaskLoop\Invoke-DumplingsTaskLoop -HostContext `$HostContext -Path (Join-Path `$HostContext.RootPath 'Tasks') -ThrottleLimit 2 -WorkerIsolation Process
}
"@
    $LogPath = Join-Path $Root 'run.log'
    & pwsh -NoProfile -NonInteractive -EncodedCommand ([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Cmd))) *> $LogPath
    if ($LASTEXITCODE -ne 0) { throw (Get-Content -LiteralPath $LogPath -Raw) }

    # 1. Exactly one of PkgAlpha / PkgBeta won the WinGet submission claim across OS processes
    $ClaimA = Get-Content -LiteralPath (Join-Path $Root 'Outputs/PkgAlpha-claim.json') -Raw | ConvertFrom-Json
    $ClaimB = Get-Content -LiteralPath (Join-Path $Root 'Outputs/PkgBeta-claim.json') -Raw | ConvertFrom-Json
    (@($ClaimA.Acquired, $ClaimB.Acquired) | Where-Object { $_ -eq $true }).Count | Should -Be 1
    (@($ClaimA.Acquired, $ClaimB.Acquired) | Where-Object { $_ -eq $false }).Count | Should -Be 1
    $ClaimA.Owner | Should -BeExactly $ClaimB.Owner

    # 2. Both child processes resolved Source.GitHubRelease from ProviderRegistry via providers:register
    Test-Path -LiteralPath (Join-Path $Root 'Outputs/PkgAlpha-source.txt') | Should -BeTrue
    Test-Path -LiteralPath (Join-Path $Root 'Outputs/PkgBeta-source.txt') | Should -BeTrue

    # 3. Coordinator status.json captured both tasks even with -PassThru off
    $StatusPath = Join-Path $Root 'Outputs/Status/status.json'
    Test-Path -LiteralPath $StatusPath | Should -BeTrue
    $Status = Get-Content -LiteralPath $StatusPath -Raw | ConvertFrom-Json
    @($Status.tasks | ForEach-Object name) | Should -Contain 'PkgAlpha'
    @($Status.tasks | ForEach-Object name) | Should -Contain 'PkgBeta'
    ($Status.tasks | Where-Object name -EQ 'PkgAlpha').version | Should -BeExactly '1.2.3'
  }

  It 'accepts queued messages on a cold coordinator via Send-QueuedTelegramMessage even after an unrelated Process worker times out' {
    $Root = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))) -Force).FullName
    $null = Export-DumplingsPluginStore -StorePath @($Script:PluginsDir) -Plugin @('Messaging.Core', 'Messaging.Telegram') -Destination (Join-Path $Root 'ShippedBundle')

    # Offline mock transport plugin that overrides Telegram send on the coordinator to write to disk
    $MockTransport = (New-Item -ItemType Directory -Path (Join-Path $Root 'LocalStore/Proc.MockTelegram') -Force).FullName
    Set-Content -LiteralPath (Join-Path $MockTransport 'README.md') '# Proc.MockTelegram'
    Set-Content -LiteralPath (Join-Path $MockTransport 'LICENSE') 'Apache-2.0'
    Set-Content -LiteralPath (Join-Path $MockTransport 'Plugin.psd1') @'
@{
  Id = 'Proc.MockTelegram'; Version = '1.0.0'; Description = 'Offline Telegram transport sink'
  License = 'Apache-2.0'; PowerShellVersion = '7.6'; Dependencies = @('Messaging.Telegram'); Modules = @('MockTransport.psm1'); Runtime = 'Runtime.ps1'
}
'@
    Set-Content -LiteralPath (Join-Path $MockTransport 'MockTransport.psm1') @'
function Send-MockTelegramSink {
  param($Message, $ChatID, $Token, $MaximumMessageLength, $Session, $RateLimitContext)
  $OutFile = Join-Path $ChatID 'sent-messages.log'
  Add-Content -LiteralPath $OutFile -Value $Message
}
Export-ModuleMember -Function Send-MockTelegramSink
'@
    Set-Content -LiteralPath (Join-Path $MockTransport 'Runtime.ps1') @'
$ModPath = Join-Path $PSScriptRoot 'MockTransport.psm1'
@{
  Apply = {
    param($Context)
    $SinkModPath = $ModPath
    $Context.On('runner:starting', {
      param($EventContext)
      Register-MessageQueueTransport -Name 'Telegram' -SendCommand 'Send-MockTelegramSink' -ModulePaths @($SinkModPath)
    }.GetNewClosure())
  }.GetNewClosure()
}
'@

    $MsgTaskPlugin = (New-Item -ItemType Directory -Path (Join-Path $Root 'LocalStore/Proc.MsgTasks') -Force).FullName
    Set-Content -LiteralPath (Join-Path $MsgTaskPlugin 'README.md') '# Proc.MsgTasks'
    Set-Content -LiteralPath (Join-Path $MsgTaskPlugin 'LICENSE') 'Apache-2.0'
    Set-Content -LiteralPath (Join-Path $MsgTaskPlugin 'Plugin.psd1') @'
@{
  Id = 'Proc.MsgTasks'; Version = '1.0.0'; Description = 'Task provider for queued messaging test'
  License = 'Apache-2.0'; PowerShellVersion = '7.6'; Dependencies = @(); Modules = @(); Initialize = 'Initialize.ps1'
}
'@
    Set-Content -LiteralPath (Join-Path $MsgTaskPlugin 'Initialize.ps1') @'
Register-DumplingsTaskProvider -Name MsgProbeTask -Create {
  param($Properties)
  [pscustomobject]@{
    Name = $Properties.Name; Path = $Properties.Path; Config = $Properties.Config
    ScriptPath = Join-Path $Properties.Path 'Script.ps1'
    InvocationSucceeded = $false; InvocationSkipped = $false; CurrentState = [ordered]@{}
  }
}
'@

    $SlowDir = (New-Item -ItemType Directory -Path (Join-Path $Root 'Tasks/ASlow') -Force).FullName
    Set-Content -LiteralPath (Join-Path $SlowDir 'Config.yaml') 'Type: MsgProbeTask'
    Set-Content -LiteralPath (Join-Path $SlowDir 'Script.ps1') 'param($Context); Start-Sleep -Seconds 30'

    $SenderDir = (New-Item -ItemType Directory -Path (Join-Path $Root 'Tasks/BSender') -Force).FullName
    Set-Content -LiteralPath (Join-Path $SenderDir 'Config.yaml') 'Type: MsgProbeTask'
    Set-Content -LiteralPath (Join-Path $SenderDir 'Script.ps1') @'
param($Context)
# Runs AFTER ASlow has timed out (ThrottleLimit=1), verifying the shared queue stays open
$Ticket1 = Send-QueuedTelegramMessage -Message 'first-msg' -ChatID $Global:DumplingsOutput -Token 'fake-token'
$null = Wait-MessageQueueRequest -Ticket $Ticket1 -TimeoutSeconds 10
$Ticket2 = Send-QueuedTelegramMessage -Message 'after-timeout-msg' -ChatID $Global:DumplingsOutput -Token 'fake-token'
$null = Wait-MessageQueueRequest -Ticket $Ticket2 -TimeoutSeconds 10
'@

    $Preset = Join-Path $Root 'Preset.yaml'
    Set-Content -LiteralPath $Preset @'
- { id: shippedStore, name: 'core:plugin-store', config: { path: ShippedBundle/Plugins } }
- { id: localStore, name: 'core:plugin-store', config: { path: LocalStore } }
- { id: msgCore, name: Messaging.Core }
- { id: msgTg, name: Messaging.Telegram }
- { id: mockTg, name: Proc.MockTelegram }
- { id: msgTasks, name: Proc.MsgTasks }
'@

    $Cmd = @"
Set-StrictMode -Version 3
`$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath '$($Root.Replace("'", "''"))'
Import-Module '$(Join-Path $Script:CoreRoot 'Libraries/Host.psm1')' -Force -ErrorAction Stop
Import-Module '$(Join-Path $Script:CoreRoot 'Libraries/TaskLoop.psm1')' -Force -ErrorAction Stop
`$null = Start-DumplingsHost -PresetPath '$($Preset.Replace("'", "''"))' -FallbackEntrypoint {
  param(`$HostContext)
  TaskLoop\Invoke-DumplingsTaskLoop -HostContext `$HostContext -Path (Join-Path `$HostContext.RootPath 'Tasks') -ThrottleLimit 1 -Timeout 8 -WorkerIsolation Process
}
"@
    $LogPath = Join-Path $Root 'run-msg.log'
    & pwsh -NoProfile -NonInteractive -EncodedCommand ([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Cmd))) *> $LogPath
    if ($LASTEXITCODE -ne 0) { throw (Get-Content -LiteralPath $LogPath -Raw) }

    $SentPath = Join-Path $Root 'Outputs/sent-messages.log'
    Test-Path -LiteralPath $SentPath | Should -BeTrue
    $Sent = @(Get-Content -LiteralPath $SentPath)
    $Sent | Should -Contain 'first-msg'
    $Sent | Should -Contain 'after-timeout-msg'
  }

  It 'arbitrates claims for WinGet.Publication in Process mode without an explicit WinGet.Submission preset row' {
    $Root = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))) -Force).FullName
    $null = Export-DumplingsPluginStore -StorePath @($Script:PluginsDir) -Plugin @('WinGet.Publication') -Destination (Join-Path $Root 'ShippedBundle')

    $ProbeDir = (New-Item -ItemType Directory -Path (Join-Path $Root 'LocalStore/Proc.PubOnly') -Force).FullName
    Set-Content -LiteralPath (Join-Path $ProbeDir 'README.md') '# Proc.PubOnly'
    Set-Content -LiteralPath (Join-Path $ProbeDir 'LICENSE') 'Apache-2.0'
    Set-Content -LiteralPath (Join-Path $ProbeDir 'Plugin.psd1') @'
@{
  Id = 'Proc.PubOnly'; Version = '1.0.0'; Description = 'Pub-only claim probe'
  License = 'Apache-2.0'; PowerShellVersion = '7.6'; Dependencies = @('WinGet.Publication'); Modules = @(); Initialize = 'Initialize.ps1'
}
'@
    Set-Content -LiteralPath (Join-Path $ProbeDir 'Initialize.ps1') @'
Register-DumplingsTaskProvider -Name PubProbeTask -Create {
  param($Properties)
  [pscustomobject]@{
    Name = $Properties.Name; Path = $Properties.Path; Config = $Properties.Config
    ScriptPath = Join-Path $Properties.Path 'Script.ps1'
    InvocationSucceeded = $false; InvocationSkipped = $false; CurrentState = [ordered]@{}
  }
}
'@
    foreach ($Name in 'PubA', 'PubB') {
      $Dir = (New-Item -ItemType Directory -Path (Join-Path $Root "Tasks/$Name") -Force).FullName
      Set-Content -LiteralPath (Join-Path $Dir 'Config.yaml') 'Type: PubProbeTask'
      Set-Content -LiteralPath (Join-Path $Dir 'Script.ps1') @'
param($Context)
# WinGet.Submission is loaded ONLY as a dependency of WinGet.Publication, NOT explicitly selected in Preset.yaml
$Claim = Invoke-DumplingsCoordinatorRpc -Method 'core.claim.acquire' -Params @{
  Namespace  = 'winget.submission'
  Key        = '["github","org/repo","manifests","Contoso.PubOnly"]'
  Owner      = $Context.Name
  AllowOwner = @()
}
$Claim | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $Global:DumplingsOutput "$($Context.Name).json")
'@
    }
    $Preset = Join-Path $Root 'Preset.yaml'
    Set-Content -LiteralPath $Preset @'
- { id: shippedStore, name: 'core:plugin-store', config: { path: ShippedBundle/Plugins } }
- { id: localStore, name: 'core:plugin-store', config: { path: LocalStore } }
- { id: pubOnly, name: Proc.PubOnly }
'@

    $Cmd = @"
Set-StrictMode -Version 3
`$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath '$($Root.Replace("'", "''"))'
Import-Module '$(Join-Path $Script:CoreRoot 'Libraries/Host.psm1')' -Force -ErrorAction Stop
Import-Module '$(Join-Path $Script:CoreRoot 'Libraries/TaskLoop.psm1')' -Force -ErrorAction Stop
`$null = Start-DumplingsHost -PresetPath '$($Preset.Replace("'", "''"))' -FallbackEntrypoint {
  param(`$HostContext)
  TaskLoop\Invoke-DumplingsTaskLoop -HostContext `$HostContext -Path (Join-Path `$HostContext.RootPath 'Tasks') -ThrottleLimit 2 -WorkerIsolation Process
}
"@
    $LogPath = Join-Path $Root 'run-pub.log'
    & pwsh -NoProfile -NonInteractive -EncodedCommand ([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Cmd))) *> $LogPath
    if ($LASTEXITCODE -ne 0) { throw (Get-Content -LiteralPath $LogPath -Raw) }

    $A = Get-Content -LiteralPath (Join-Path $Root 'Outputs/PubA.json') -Raw | ConvertFrom-Json
    $B = Get-Content -LiteralPath (Join-Path $Root 'Outputs/PubB.json') -Raw | ConvertFrom-Json
    (@($A.Acquired, $B.Acquired) | Where-Object { $_ -eq $true }).Count | Should -Be 1
    (@($A.Acquired, $B.Acquired) | Where-Object { $_ -eq $false }).Count | Should -Be 1
    $A.Owner | Should -BeExactly $B.Owner
  }
}
