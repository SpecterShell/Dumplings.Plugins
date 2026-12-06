#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

$Definition = New-DumplingsModuleConfigurationDefinition -ModulePath (Join-Path $PSScriptRoot 'Libraries/Browser/Playwright.psm1')
$BaseApply = $Definition.Apply
$Definition.Apply = {
  param($Context, $Config)
  & $BaseApply $Context $Config

  $Context.On('task:before', {
      param($EventContext)
      Initialize-DumplingsBrowserHookTask -Context $EventContext -Name Playwright
    })

  $Context.On('task:after', {
      param($EventContext)
      Complete-DumplingsBrowserHookTask -Context $EventContext -Name Playwright
    })

  $Context.On('worker:before-forced-stop', {
      param($EventContext)
      try { Close-DumplingsBrowserHookPool -Storage $EventContext.Storage -Name Playwright -KeepInStorage }
      catch { Write-Warning "Playwright cleanup failed: $_" }
    })

  $Context.On('runner:stopping', {
      param($EventContext)
      try { Close-DumplingsBrowserHookPool -Storage $EventContext.Storage -Name Playwright }
      catch { Write-Warning "Playwright cleanup failed: $_" }
    })
}.GetNewClosure()
$Definition
