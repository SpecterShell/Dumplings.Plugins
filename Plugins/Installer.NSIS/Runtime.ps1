# SPDX-License-Identifier: GPL-3.0-or-later

New-InstallerPipelinePluginDefinition -ManifestPath (Join-Path $PSScriptRoot 'Installer.NSIS.psd1') -Descriptor @{
  Tier           = 'Known'
  Priority       = 300
  DetectorName   = 'NSIS'
  CandidateNames = @('NSIS/Nullsoft', 'nullsoft', 'nsis')
  Analyze        = {
    param($AnalysisContext)
    $NsisArguments = @{
      Path               = $AnalysisContext.InstallerPath
      FileSystemComplete = $true
      CommandLine        = $AnalysisContext.CommandLine
    }
    $ScopeProperty = $AnalysisContext.PSObject.Properties['Scope']
    if ($null -ne $ScopeProperty -and -not [string]::IsNullOrWhiteSpace([string]$ScopeProperty.Value)) {
      $NsisArguments.Scope = [string]$ScopeProperty.Value
    }
    $Info = Get-NSISInfo @NsisArguments
    [pscustomobject]@{
      Family                             = 'NSIS/Nullsoft'
      Confidence                         = 'high'
      InstallerType                      = 'nullsoft'
      Metadata                           = $Info
      ProductVersion                     = $Info.DisplayVersion
      ProductName                        = $Info.DisplayName
      Publisher                          = $Info.Publisher
      ProductCode                        = $Info.ProductCode
      Scope                              = $Info.Scope
      AppsAndFeaturesEntries             = @($Info.AppsAndFeaturesEntries)
      AppsAndFeaturesEvidence            = @($Info.AppsAndFeaturesEntryEvidence)
      HasLocalizedAppsAndFeaturesEntries = [bool]$Info.HasLocalizedAppsAndFeaturesEntries
      Diagnostics                        = [object[]]@($Info.Diagnostics)
      Protocols                          = $Info.Protocols
      FileExtensions                     = $Info.FileExtensions
      RegistryAssociationInfo            = $Info.RegistryAssociationInfo
    }
  }
}
