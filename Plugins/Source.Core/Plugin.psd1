# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Source.Core'
  Version           = '0.1.0'
  Description       = 'Provides source provider registration, task source binding, and task-scoped source invocation.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Dependencies      = @()
  Modules           = @('Libraries/Source/SourceProvider.psm1')
  Runtime           = 'Runtime.ps1'
}
