# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'WinGet.Inventory'
  Version           = '0.1.0'
  Description       = 'Read installed Windows applications and match WinGet manifests.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Activation        = 'Lazy'
  Dependencies      = @('Data.Conversion', 'WinGet.Manifest')
  Modules           = @('Libraries/Infrastructure/ARP.psm1', 'Libraries/WinGet/WinGetMatching.psm1')
  Exports           = @(
    'Compare-WinGetInstalledEntrySnapshot'
    'ConvertFrom-MsiPackedGuid'
    'ConvertTo-MsiPackedGuid'
    'Find-WinGetManifestInstalledEntryMatch'
    'Get-InstalledARPEntry'
    'Get-MsiUserDataProductEntry'
    'Get-WinGetInstalledAppXEntry'
    'Get-WinGetInstalledARPEntry'
    'Get-WinGetInstalledEntry'
    'Get-WinGetManifestMatchKey'
    'Resolve-MsiARPInstallContext'
    'Test-WinGetManifestInstalledEntryMatch'
  )
}
