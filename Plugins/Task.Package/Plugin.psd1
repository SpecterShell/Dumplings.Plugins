# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Task.Package'
  Version           = '0.1.0'
  Description       = 'Register the package task context and its lifecycle hooks.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  TaskType          = 'PackageTask'
  Dependencies      = @(
    'Content.ElectronBuilderFeed', 'Messaging.Telegram', 'Task.Base'
    'Task.Commands', 'Task.InstallerCommands', 'WinGet.Submission'
  )
  Modules           = @('Task.Package.psm1')
  Initialize        = 'Initialize.ps1'
  Runtime           = 'Runtime.ps1'
  Hooks             = @('BeforeTask', 'AfterTask')
}
