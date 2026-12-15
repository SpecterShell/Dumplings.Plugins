# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Source.GiteeRelease'
  Version           = '0.1.0'
  Description       = 'Reads the latest Gitee release with a bound token.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Activation        = 'Lazy'
  Dependencies      = @('Source.Core', 'Credentials.Token', 'Network.Http')
  Modules           = @()
  Runtime           = 'Runtime.ps1'
}
