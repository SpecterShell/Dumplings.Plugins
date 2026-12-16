# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Network.InstallerTracking'
  Version           = '0.1.0'
  Description       = 'Track installer validators and file signatures.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Dependencies      = @(
    'Data.Conversion', 'Data.Versioning', 'Installer.Toolkit'
    'Network.Http', 'Network.Web'
  )
  Modules           = @(
    'Libraries/Networking/InstallerTracking.psm1'
    'Libraries/Infrastructure/InstallerSignature.psm1'
    'Libraries/Infrastructure/InstallerVerification.psm1'
  )
  Initialize        = 'Initialize.ps1'
}
