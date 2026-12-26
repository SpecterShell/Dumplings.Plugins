# SPDX-License-Identifier: GPL-3.0-or-later

New-InstallerPipelinePluginDefinition -ManifestPath (Join-Path $PSScriptRoot 'Installer.Inno.psd1') -Descriptor @{
  Tier           = 'Known'
  Priority       = 200
  DetectorName   = 'Inno'
  CandidateNames = @('Inno Setup', 'InnoSetup', 'inno')
  Analyze        = {
    param($AnalysisContext)
    $InnoArguments = @{ Path = $AnalysisContext.InstallerPath }
    $ScopeProperty = $AnalysisContext.PSObject.Properties['Scope']
    if ($null -ne $ScopeProperty -and -not [string]::IsNullOrWhiteSpace([string]$ScopeProperty.Value)) {
      $InnoArguments.Scope = [string]$ScopeProperty.Value
    }
    $Info = Get-InnoInfo @InnoArguments
    [pscustomobject]@{
      Family         = 'Inno Setup'
      Confidence     = 'high'
      InstallerType  = 'inno'
      Metadata       = $Info
      ProductVersion = $Info.DisplayVersion
      ProductName    = $Info.DisplayName
      Publisher      = $Info.Publisher
      ProductCode    = $Info.ProductCode
      Scope          = $Info.Scope
    }
  }
}
