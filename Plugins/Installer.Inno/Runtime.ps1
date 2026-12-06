# SPDX-License-Identifier: GPL-3.0-or-later

New-InstallerPipelinePluginDefinition -ManifestPath (Join-Path $PSScriptRoot 'Installer.Inno.psd1') -Descriptor @{
  Tier           = 'Known'
  Priority       = 200
  DetectorName   = 'Inno'
  CandidateNames = @('Inno Setup', 'InnoSetup', 'inno')
  Analyze        = {
    param($AnalysisContext)
    $Info = Get-InnoInfo -Path $AnalysisContext.InstallerPath
    [pscustomobject]@{
      Family         = 'Inno Setup'
      Confidence     = 'high'
      InstallerType  = 'inno'
      Metadata       = $Info
      ProductVersion = $Info.DisplayVersion
      ProductName    = $Info.DisplayName
      Publisher      = $Info.Publisher
      ProductCode    = $Info.ProductCode
    }
  }
}
