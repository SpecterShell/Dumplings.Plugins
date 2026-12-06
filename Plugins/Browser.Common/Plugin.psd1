# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Browser.Common'
  Version           = '0.1.0'
  Description       = 'Shared browser task lease hook and broker cleanup helpers.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Dependencies      = @()
  Modules           = @('Libraries/Browser/BrowserCommon.psm1')
  Runtime           = 'Runtime.ps1'
}
