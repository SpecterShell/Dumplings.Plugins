# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'WinGet.Repository.GitHub'
  Version           = '0.1.0'
  Description       = 'Read and publish WinGet manifests in a configured GitHub repository.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Dependencies      = @('WinGet.Repository')
  Modules           = @('Libraries/WinGet.GitHubBranchTransport.psm1', 'WinGet.Repository.GitHub.psm1')
  Runtime           = 'Runtime.ps1'
}
