# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Task.Simple'
  Version           = '0.1.0'
  Description       = 'Register the simple task context.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  TaskType          = 'SimpleTask'
  Dependencies      = @('Task.Base')
  Modules           = @('Task.Simple.psm1')
  Initialize        = 'Initialize.ps1'
  Runtime           = 'Runtime.ps1'
}
