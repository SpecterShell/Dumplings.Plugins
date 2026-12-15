# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Network.Web'
  Version           = '0.1.0'
  Description       = 'Inspect HTTP responses and work with URIs and redirects.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Dependencies      = @('Network.Http')
  Modules           = @('Libraries/Networking/Web.psm1')
}
