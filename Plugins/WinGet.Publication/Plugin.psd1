# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'WinGet.Publication'
  Version           = '0.1.0'
  Description       = 'Publish validated manifest plans through bound repository services.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Dependencies      = @('WinGet.Manifest', 'WinGet.Submission')
  Modules           = @('WinGet.Publication.psm1', 'Libraries/WinGetPublicationIce.psm1')
  Runtime           = 'Runtime.ps1'
}
