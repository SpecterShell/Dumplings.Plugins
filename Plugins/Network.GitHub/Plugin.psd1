# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Network.GitHub'
  Version           = '0.1.0'
  Description       = 'Authenticated GitHub REST and GraphQL requests.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Dependencies      = @('Network.Http')
  Modules           = @('Network.GitHub.psm1')
}
