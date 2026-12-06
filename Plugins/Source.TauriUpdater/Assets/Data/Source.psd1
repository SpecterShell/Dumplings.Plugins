# SPDX-License-Identifier: Apache-2.0
@{
  ContractVersion = 1
  Provider        = 'tauri-updater'
  Requires        = @{ 'http' = 'Source.TauriUpdater' }
  Reader          = 'Libraries/Read-TauriUpdater.ps1'
  Validator       = 'Libraries/Test-TauriUpdaterOptions.ps1'
}
