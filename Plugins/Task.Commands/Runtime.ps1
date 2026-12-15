#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

$Definition = New-DumplingsModuleConfigurationDefinition -ModulePath (Join-Path $PSScriptRoot 'Libraries/Tasks/TaskEffects.psm1')
$BaseApply = $Definition.Apply
$PluginRoot = $PSScriptRoot
$Definition.Apply = {
  param($Context, $Config)
  & $BaseApply $Context $Config
  $TaskEffectsPath = Join-Path $PluginRoot 'Libraries/Tasks/TaskEffects.psm1'

  $Context.On('task:after', {
      param($EventContext)
      if ($null -eq $EventContext -or $null -eq $EventContext['InvocationError']) { return }
      try {
        $EffectsMod = Import-Module $TaskEffectsPath -Scope Local -PassThru -ErrorAction Stop
        & $EffectsMod {
          param($Task, $TaskName, $InvocationError)
          Invoke-DumplingsTaskUncaughtErrorNotification -Task $Task -TaskName $TaskName -InvocationError $InvocationError
        } $EventContext['Task'] ([string]$EventContext['TaskName']) $EventContext['InvocationError']
      } catch {
        Write-Warning "Failed to send uncaught-error notification for task '$($EventContext['TaskName'])': $($_.Exception.Message)"
      }
    }.GetNewClosure())
}.GetNewClosure()
$Definition
