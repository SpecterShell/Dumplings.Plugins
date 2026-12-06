#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

@{
  Provides = @('browser.lease-coordinator')
  Apply    = {
    param($Context, $Config)
    $Coordinator = [pscustomobject]@{
      InitializeTask = (Get-Command Initialize-DumplingsBrowserHookTask -ErrorAction Stop)
      CompleteTask   = (Get-Command Complete-DumplingsBrowserHookTask -ErrorAction Stop)
      ClosePool      = (Get-Command Close-DumplingsBrowserHookPool -ErrorAction Stop)
    }
    $Context.Provide('browser.lease-coordinator', $Coordinator)
  }
}
