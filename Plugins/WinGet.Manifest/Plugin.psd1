# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'WinGet.Manifest'
  Version           = '0.1.0'
  Description       = 'Read, normalize, serialize and validate WinGet manifests.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Dependencies      = @(
    'Data.Conversion', 'Data.Versioning', 'Data.YamlSchema'
    'Installer.Toolkit'
  )
  Modules           = @(
    'Libraries/WinGet/WinGetManifestSchema.psm1', 'Libraries/WinGet/WinGetManifestModel.psm1', 'Libraries/WinGet/WinGetManifestNormalization.psm1'
    'Libraries/WinGet/WinGetManifestSerialization.psm1', 'Libraries/WinGet/WinGetManifestValidation.psm1'
  )
  Initialize        = 'Initialize.ps1'
}
