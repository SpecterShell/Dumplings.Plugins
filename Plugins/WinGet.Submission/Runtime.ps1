#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

$Definition = New-DumplingsModuleConfigurationDefinition -ModulePath (Join-Path $PSScriptRoot 'Libraries/WinGet/WinGetSubmission.psm1')
$BaseApply = $Definition.Apply
$Definition.Apply = {
  param($Context, $Config)
  & $BaseApply $Context $Config
  $Context.On('runner:starting', {
      param($EventContext)
      if ($EventContext.Storage -is [Collections.IDictionary]) {
        $null = Get-WinGetSubmissionClaimRegistry -Storage $EventContext.Storage -Create
      }
    })
}.GetNewClosure()
$Definition
