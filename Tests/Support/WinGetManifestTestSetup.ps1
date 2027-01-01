BeforeDiscovery {
  Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\Installer.Toolkit\Libraries\Infrastructure\Runtime.psm1') -Force
  Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\Installer.Toolkit\Libraries\Infrastructure\Binary.psm1') -Force
  Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\Installer.Toolkit\Libraries\Infrastructure\FileSystem.psm1') -Force
  Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\Installer.Toolkit\Libraries\Infrastructure\Archive.psm1') -Force
  Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\Installer.Toolkit\Libraries\Infrastructure\Cabinet.psm1') -Force
  Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\Installer.Toolkit\Libraries\Infrastructure\InstallerDiagnostics.psm1') -Force
  Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\Installer.Toolkit\Libraries\Infrastructure\InstallerEvidence.psm1') -Force
  Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\Installer.Toolkit\Libraries\Infrastructure\InstallerInspectionContract.psm1') -Force
  . (Resolve-DumplingsTestModulePath 'Tests\Support\Import-DataInfrastructure.ps1')
  . (Join-Path $Script:DumplingsModuleRoot 'Plugins\Data.Versioning\Initialize.ps1')
  Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\Data.YamlSchema\Libraries\Data\YamlSchema.psm1') -Force
  Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\WinGet.Manifest\Libraries\WinGet\WinGetManifestSchema.psm1') -Force
  Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\WinGet.Manifest\Libraries\WinGet\WinGetManifestModel.psm1') -Force
  Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\WinGet.Manifest\Libraries\WinGet\WinGetManifestNormalization.psm1') -Force
  Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\WinGet.Inventory\Libraries\WinGet\WinGetMatching.psm1') -Force
  Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\WinGet.Manifest\Libraries\WinGet\WinGetManifestSerialization.psm1') -Force
  Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\Installer.MSI\Libraries\Installers\MSI.psm1') -Force -ErrorAction Stop
  Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\Installer.MSIX\Libraries\Installers\MSIX.psm1') -Force -ErrorAction Stop
  Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\Installer.Burn\Libraries\Installers\Burn.psm1') -Force -ErrorAction Stop
  Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\Installer.NSIS\Libraries\Installers\NSIS.psm1') -Force -ErrorAction Stop
  Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\Installer.Inno\Libraries\Installers\Inno.psm1') -Force -ErrorAction Stop
  Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\Installer.DotNetInstaller\Libraries\Installers\DotNetInstaller.psm1') -Force -ErrorAction Stop
  Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\Installer.AdvancedInstaller\Libraries\Installers\AdvancedInstaller.psm1') -Force -ErrorAction Stop
  Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\Installer.InstallShield\Libraries\Installers\InstallShield.psm1') -Force -ErrorAction Stop
  Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\Installer.ChromiumSetup\Libraries\Installers\ChromiumSetup.psm1') -Force -ErrorAction Stop
  Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\WinGet.Analysis\Libraries\WinGet\WinGetArpPipeline.psm1') -Force
  Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\WinGet.Analysis\Libraries\WinGet\WinGetAnalysis.psm1') -Force
  Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\WinGet.Download\Libraries\WinGet\WinGetDownload.psm1') -Force
  Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\Network.InstallerTracking\Libraries\Infrastructure\InstallerVerification.psm1') -Force
  Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\Network.InstallerTracking\Libraries\Networking\InstallerTracking.psm1') -Force
  Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\Network.InstallerTracking\Libraries\Infrastructure\InstallerSignature.psm1') -Force
  Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\WinGet.Update\Libraries\WinGet\WinGetManifestUpdate.psm1') -Force
}

BeforeAll {
  . (Join-Path $PSScriptRoot 'TestFixture.ps1')
  Reset-DumplingsTestPluginSelection
  # Parser fixtures deliberately contain incomplete executable bytes. Signature
  # behavior has its own suite and must not depend on the host's trust providers.
  Mock Get-InstallerSignatureObservation -ModuleName InstallerSignature {
    [ordered]@{ Presence = 'Unsigned'; VerificationStatus = 'NotSigned'; SignatureType = 'None' }
  }
}
