# SPDX-License-Identifier: GPL-3.0-or-later

New-InstallerPipelinePluginDefinition -ManifestPath (Join-Path $PSScriptRoot 'Installer.QtInstallerFramework.psd1') -Descriptor @{
  Tier           = 'Known'
  Priority       = 500
  DetectorName   = 'Qt Installer Framework'
  CandidateNames = @('Qt Installer Framework', 'QtInstallerFramework', 'QtIFW', 'qt-installer-framework')
  Analyze        = {
    param($AnalysisContext)
    $FormatInfo = Get-QtInstallerFrameworkFormatInfo -Path $AnalysisContext.InstallerPath
    if (-not $FormatInfo.IsQtInstallerFramework -or -not $FormatInfo.IsSupported) {
      throw 'The file does not contain a structurally supported Qt Installer Framework format.'
    }
    if ($FormatInfo.MediaRole -ne 'Installer') {
      throw "The Qt Installer Framework media role is '$($FormatInfo.MediaRole)', not Installer."
    }
    $Info = Get-QtInstallerFrameworkInfo -Path $AnalysisContext.InstallerPath
    [pscustomobject]@{
      Family                               = 'Qt Installer Framework'
      Confidence                           = 'high'
      InstallerType                        = 'exe'
      Metadata                             = $Info
      FormatInfo                           = $FormatInfo
      ProductVersion                       = $Info.DisplayVersion
      ProductName                          = $Info.DisplayName
      Publisher                            = $Info.Publisher
      ProductCode                          = $Info.ProductCode
      Scope                                = $Info.Scope
      SupportedScopes                      = $Info.SupportedScopes
      SupportsDualScope                    = $Info.SupportsDualScope
      Protocols                            = $Info.Protocols
      FileExtensions                       = $Info.FileExtensions
      RegistryAssociationInfo              = $Info.RegistryAssociationInfo
      InterfaceVariant                     = $Info.InterfaceVariant
      SupportsSilentInstallation           = $Info.SupportsSilentInstallation
      RequiresExplicitInstallLocation      = $Info.RequiresExplicitInstallLocation
      SupportsExistingInstallationOverride = $Info.SupportsExistingInstallationOverride
      RecommendedUpgradeBehavior           = $Info.RecommendedUpgradeBehavior
    }
  }
}
