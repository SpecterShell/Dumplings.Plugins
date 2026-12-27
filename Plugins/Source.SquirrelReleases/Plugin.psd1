# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Source.SquirrelReleases'
  Version           = '0.1.0'
  Description       = 'Reads public Squirrel.Windows RELEASES feeds.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Activation        = 'Lazy'
  Dependencies      = @('Source.Core', 'Network.Http')
  Modules           = @('Source.SquirrelReleases.psm1')
  Exports           = @('ConvertFrom-SquirrelReleases')
  Runtime           = 'Runtime.ps1'
}
