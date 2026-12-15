# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Source.CodebergRelease'
  Version           = '0.1.0'
  Description       = 'Reads the latest public Codeberg release.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Activation        = 'Lazy'
  Dependencies      = @('Source.Core', 'Network.Http')
  Modules           = @()
  Runtime           = 'Runtime.ps1'
}
