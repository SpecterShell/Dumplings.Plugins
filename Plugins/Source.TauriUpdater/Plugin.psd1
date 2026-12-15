# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Source.TauriUpdater'
  Version           = '0.1.0'
  Description       = 'Reads public static Tauri updater feeds.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Activation        = 'Lazy'
  Dependencies      = @('Source.Core', 'Network.Http')
  Modules           = @()
  Runtime           = 'Runtime.ps1'
}
