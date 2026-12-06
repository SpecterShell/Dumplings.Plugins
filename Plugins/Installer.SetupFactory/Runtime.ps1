# SPDX-License-Identifier: GPL-3.0-or-later

New-InstallerPipelinePluginDefinition -ManifestPath (Join-Path $PSScriptRoot 'Installer.SetupFactory.psd1') -Descriptor @{
  Tier           = 'Structured'
  Priority       = 100
  DetectorName   = 'Setup Factory'
  CandidateNames = @('Setup Factory', 'SetupFactory', 'setup-factory')
  Analyze        = {
    param($AnalysisContext)
    $Info = Get-SetupFactoryInfo -Path $AnalysisContext.InstallerPath
    [pscustomobject]@{
      Family                  = 'Setup Factory'
      Confidence              = 'high'
      InstallerType           = 'exe'
      Metadata                = $Info
      ProductVersion          = $Info.DisplayVersion
      ProductName             = $Info.DisplayName
      Publisher               = $Info.Publisher
      ProductCode             = $Info.ProductCode
      Scope                   = $Info.Scope
      Protocols               = $Info.Protocols
      FileExtensions          = $Info.FileExtensions
      RegistryAssociationInfo = $Info.RegistryAssociationInfo
    }
  }
}
