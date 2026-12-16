# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'WinGet.Submission'
  Version           = '0.1.0'
  Description       = 'Prepare and submit WinGet manifest changes.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Dependencies      = @('Network.Http', 'Task.Commands', 'WinGet.Manifest', 'WinGet.Publication', 'WinGet.Repository', 'WinGet.Update')
  Modules           = @('Libraries/WinGet/WinGetPendingPackage.psm1', 'Libraries/WinGet/WinGetSubmission.psm1')
  Runtime           = 'Runtime.ps1'
  Defaults          = 'Defaults.psd1'
  ConfigSchema      = 'Config.schema.json'
}
