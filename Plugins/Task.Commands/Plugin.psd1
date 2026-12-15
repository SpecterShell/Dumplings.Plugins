# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Task.Commands'
  Version           = '0.1.0'
  Description       = 'Manage task state, artifacts, effects and metadata.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Dependencies      = @(
    'Content.Format', 'Content.Html', 'Data.Conversion'
    'Installer.Toolkit', 'Messaging.Core', 'Network.GitHub'
    'Network.InstallerTracking', 'Network.SourceIdentity', 'Task.Base'
  )
  Modules           = @(
    'Libraries/Tasks/TaskStateStore.psm1', 'Libraries/Tasks/TaskEffects.psm1', 'Libraries/Tasks/TaskUpdate.psm1'
    'Libraries/Tasks/TaskIce.psm1'
  )
  Runtime           = 'Runtime.ps1'
  Defaults          = 'Defaults.psd1'
  ConfigSchema      = 'Config.schema.json'
}
