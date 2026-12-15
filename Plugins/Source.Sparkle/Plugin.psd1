# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Source.Sparkle'
  Version           = '0.1.0'
  Description       = 'Reads public Sparkle appcasts.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Activation        = 'Lazy'
  Dependencies      = @('Source.Core', 'Network.Http')
  Modules           = @()
  Runtime           = 'Runtime.ps1'
}
