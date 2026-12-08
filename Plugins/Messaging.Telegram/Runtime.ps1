#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

$Definition = New-DumplingsModuleConfigurationDefinition -ModulePath (Join-Path $PSScriptRoot 'Libraries/Messaging/Telegram.psm1')
$BaseApply = $Definition.Apply
$Definition.Apply = {
  param($Context, $Config)
  & $BaseApply $Context $Config
  # Ensure the coordinator loads and configures this selected transport in Process worker mode.
  $Context.On('runner:starting', { param($EventContext) })
}.GetNewClosure()
$Definition
