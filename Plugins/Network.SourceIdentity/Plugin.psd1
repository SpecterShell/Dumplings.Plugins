# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Network.SourceIdentity'
  Version           = '0.1.0'
  Description       = 'Normalize installer URLs into source identity records.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Dependencies      = @()
  Modules           = @('Libraries/Networking/SourceIdentity.psm1')
}
