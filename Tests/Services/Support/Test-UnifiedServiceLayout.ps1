# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

param (
  [Parameter(Mandatory)][string]$Root,
  [Parameter(Mandatory)][string]$Store,
  [Parameter(Mandatory)][string]$Work,
  [Parameter(Mandatory)][string]$Plugin,
  [switch]$Staged
)

$ErrorActionPreference = 'Stop'

function Assert-Owner([string]$Command, [string]$RelativePath) {
  $Expected = Join-Path $Store "Plugins/$RelativePath"
  if ((Get-Command $Command).Module.Path -ne $Expected) { throw "Unexpected module for $Command." }
}

Set-Location -LiteralPath $Work
$Selected = $Plugin.Split(',')
$PresetName = $Staged ? 'Relocated.yaml' : 'Checkout.yaml'
$Preset = Join-Path $Work $PresetName
$Repository = New-Item -Path (Join-Path $Work "Manifests-$PresetName") -ItemType Directory
$RelativeStore = [IO.Path]::GetRelativePath($Work, $Store).Replace('\', '/').Replace("'", "''")
$Rows = @('- id: builtin', '  name: core:plugin-store', '  config:', "    path: '$RelativeStore'")
$Rows += foreach ($Name in $Selected) {
  "- name: $Name"
  if ($Name -eq 'WinGet.Repository.Local') {
    '  config:'
    "    Path: '$($Repository.Name)'"
    "    ManifestPath: ''"
  }
}
[IO.File]::WriteAllLines($Preset, $Rows)

Import-Module powershell-yaml -RequiredVersion 0.4.12
Import-Module (Join-Path $Root 'Core/Libraries/PluginStore.psm1')
Import-Module (Join-Path $Root 'Core/Libraries/TaskProviders.psm1')
Import-Module (Join-Path $Root 'Core/Libraries/PluginRuntime.psm1')
Initialize-DumplingsTaskProviders
try {
  $Plan = Get-DumplingsPluginLoadPlan $Preset
  foreach ($Item in $Plan.Entries) {
    if (!$Item.Metadata) { throw "Unexpected legacy declaration for $($Item.Id)." }
  }
  if ($Staged) {
    $null = & (Join-Path $Store 'Import-Plugins.ps1') -Plugin $Selected
  } else {
    $null = . Import-DumplingsPluginLoadPlan -Plan $Plan
  }

  Assert-Owner Use-PlaywrightPage 'Browser.Playwright/Libraries/Browser/Playwright.psm1'
  Assert-Owner Format-Text 'Content.Format/Libraries/Data/Format.psm1'
  Assert-Owner MessageQueue\Send-QueuedTelegramMessage 'Messaging.Core/Libraries/Messaging/MessageQueue.psm1'
  Assert-Owner Telegram\Send-TelegramMessage 'Messaging.Telegram/Libraries/Messaging/Telegram.psm1'
  Assert-Owner Matrix\Send-MatrixMessage 'Messaging.Matrix/Libraries/Messaging/Matrix.psm1'
  Assert-Owner Test-TauriExecutable 'Provider.Tauri/Libraries/Installers/Tauri.psm1'
  Assert-Owner Get-WinGetRepositoryChange 'Validation.Repository/Libraries/RepositoryChange.psm1'
  Assert-Owner Get-WinGetAuthoringManifestVersion 'WinGet.Manifest/Libraries/WinGet/WinGetManifestSchema.psm1'
  Assert-Owner New-WinGetLocalManifestRepositoryDefinition 'WinGet.Repository.Local/Libraries/WinGet/WinGetLocalManifestRepository.psm1'
  Assert-Owner Get-WinGetLocalPackagePath 'WinGet.Repository/Libraries/WinGet/WinGetLocalRepo.psm1'
  Assert-Owner ConvertTo-WinGetNormalizedNameAndPublisher 'WinGet.Manifest/Libraries/WinGet/WinGetManifestNormalization.psm1'

  $Artifact = New-DumplingsTaskArtifactOwner
  $Artifact.Dispose()
  $TaskDirectory = New-Item -Path (Join-Path $Work "Task-$PresetName") -ItemType Directory
  $null = New-Item -Path (Join-Path $TaskDirectory.FullName 'Script.ps1') -ItemType File
  $Factory = & (Get-Module TaskProviders) { $Script:TaskProviders['SimpleTask'] }
  if ((& $Factory @{ Name = 'OfflineTask'; Path = $TaskDirectory.FullName; Config = @{} }).Type -ne 'SimpleTask') { throw 'SimpleTask factory did not register.' }

  $Context = @{
    WorkerName   = 'offline'
    TaskName     = 'probe'
    InvocationId = 1
    Items        = @{}
    Task         = @{ InvocationSucceeded = $true }
    Storage      = [hashtable]::Synchronized(@{})
  }
  $Browser = $Plan.Entries | Where-Object Id -EQ 'Browser.Playwright'
  if ($Browser.Hooks -cnotcontains 'BeforeForcedWorkerStop') { throw 'Missing Playwright cleanup hook.' }
  & (Join-Path $Browser.Directory 'Hooks/BeforeTask.ps1') -Context $Context
  if ((Get-Variable -Name DumplingsPlaywrightLeaseOwnerId -Scope Global -ValueOnly) -ne 'offline/probe/1') { throw 'Playwright did not set its task owner.' }
  & (Join-Path $Browser.Directory 'Hooks/AfterTask.ps1') -Context $Context
  if ($Context.Items.Count -or (Get-Variable DumplingsPlaywrightLeaseOwnerId -Scope Global -ErrorAction Ignore)) {
    throw 'Playwright left task lease state after cleanup.'
  }

  $Configuration = Import-PowerShellDataFile (Join-Path $Store 'Plugins/WinGet.Manifest/Assets/Data/Configuration.psd1')
  if ((Get-WinGetAuthoringManifestVersion) -ne $Configuration.ManifestVersion) { throw 'Manifest configuration was not loaded.' }
  Set-Variable -Name DumplingsPreference -Scope Global -Value @{ WinGetManifestVersion = '1.10.0' }
  try {
    if ((Get-WinGetAuthoringManifestVersion) -ne '1.10.0') { throw 'Runner manifest preference was ignored.' }
    if ((Get-WinGetAuthoringManifestVersion -ManifestVersion '1.12.0') -ne '1.12.0') { throw 'Explicit manifest version was ignored.' }
  } finally {
    Remove-Variable DumplingsPreference -Scope Global
  }

  $Package = New-Item -Path (Join-Path $Repository.FullName 'e/Example/Offline/1.0.0') -ItemType Directory -Force
  $null = New-Item -Path (Join-Path $Package.FullName 'Example.Offline.yaml') -ItemType File
  $Runtime = Start-DumplingsPluginRuntime -Plugin (New-WinGetLocalManifestRepositoryDefinition -RootPath $Repository.FullName)
  try {
    $Reader = $Runtime.Registry.Resolve('winget.manifest-repository', 'WinGet.Repository.Local')
    if ($Reader.GetVersions('Example.Offline')[0] -ne $Package.Name) { throw 'Local repository could not resolve its version directory.' }
  } finally {
    $Runtime.Dispose()
  }

  # An empty desired state in a new Telegram session makes no HTTP request.
  $Ticket = Send-QueuedTelegramMessage -Message '' -SessionKey 'offline' -ChatID 'fake-chat' -Token 'fake-token'
  $null = $Ticket | Wait-MessageQueueRequest -TimeoutSeconds 10
} finally {
  if (Get-Command Stop-MessageQueue -ErrorAction Ignore) { Stop-MessageQueue -DrainTimeoutSeconds 10 }
  Clear-DumplingsTaskProviders
}
