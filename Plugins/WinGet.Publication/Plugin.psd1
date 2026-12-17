# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'WinGet.Publication'
  Version           = '0.1.0'
  Description       = 'Publish validated manifest plans through bound repository services.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Dependencies      = @('Network.Http', 'Task.Commands', 'WinGet.Manifest', 'WinGet.Repository', 'WinGet.Update')
  Modules           = @(
    'Libraries/WinGetPublicationBody.psm1'
    'Libraries/WinGetPublicationManifest.psm1'
    'Libraries/WinGetPublicationPolicy.psm1'
    'Libraries/WinGetPublicationReference.psm1'
    'WinGet.Publication.psm1'
    'Libraries/WinGetPublicationIce.psm1'
  )
  Runtime           = 'Runtime.ps1'
  ConfigSchema      = 'Config.schema.json'
}
