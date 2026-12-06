# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'WinGet.Repository.Local'
  Version           = '0.1.0'
  Description       = 'Provide a read-only local WinGet manifest repository service.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Dependencies      = @('Data.Versioning', 'WinGet.Repository')
  Modules           = @('Libraries/WinGet/WinGetLocalManifestRepository.psm1')
  Runtime           = 'Runtime.ps1'
}
