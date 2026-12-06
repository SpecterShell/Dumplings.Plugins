# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'WinGet.Analysis.Partial'
  Version           = '0.1.0'
  Description       = 'Analyze supported installer metadata through bounded partial reads.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Dependencies      = @('Installer.Toolkit')
  Modules           = @('Libraries/WinGet/WinGetPartialAnalysis.psm1')
}
