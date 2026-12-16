# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'WinGet.Repository'
  Version           = '0.1.0'
  Description       = 'Read and write local and GitHub WinGet manifests.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Dependencies      = @(
    'Content.Text', 'Data.Versioning', 'Network.GitHub', 'Network.Http'
    'WinGet.Manifest'
  )
  Modules           = @('Libraries/WinGet/WinGetLocalRepo.psm1', 'Libraries/WinGet/WinGetGitHubRepo.psm1', 'Libraries/WinGet/WinGetReadTrace.psm1')
  Runtime           = 'Runtime.ps1'
  Defaults          = 'Defaults.psd1'
  ConfigSchema      = 'Config.schema.json'
}
