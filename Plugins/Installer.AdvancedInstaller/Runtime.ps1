# SPDX-License-Identifier: GPL-2.0-or-later

New-InstallerPipelinePluginDefinition -ManifestPath (Join-Path $PSScriptRoot 'Installer.AdvancedInstaller.psd1') -Descriptor @{
  Tier            = 'Known'
  Priority        = 400
  DetectorName    = 'Advanced Installer'
  CandidateNames  = @('Advanced Installer', 'AdvancedInstaller', 'advanced-installer')
  StructuralProbe = {
    param($File, $Resources, $Layout, $ParserContexts)
    $Magic = [Text.Encoding]::ASCII.GetBytes('ADVINSTSFX')
    if (@(Find-BinaryPattern -Path $File.FullName -Pattern $Magic -Maximum 1 -Reverse).Count -gt 0) {
      $FormatInfo = Get-AdvancedInstallerFormatInfo -Path $File.FullName -ErrorAction SilentlyContinue
      if ($FormatInfo -and $FormatInfo.IsAdvancedInstaller -and $FormatInfo.IsSupported) {
        [pscustomobject]@{
          Family         = 'Advanced Installer'
          Confidence     = 'high'
          MatchedMarkers = @("$($FormatInfo.FormatProfileId): $($FormatInfo.FooterRoute) + $($FormatInfo.CatalogRoute)")
          FormatInfo     = $FormatInfo
        }
      }
    }
  }
  Analyze         = {
    param($AnalysisContext)
    $Info = Get-AdvancedInstallerInfo -Path $AnalysisContext.InstallerPath
    $MsiInfo = if ($AnalysisContext.ExtractEmbeddedMsi) {
      Get-AdvancedInstallerMsiInfo -Installer $Info -ErrorAction SilentlyContinue
    } else { $null }
    [pscustomobject]@{
      Family                  = 'Advanced Installer'
      Confidence              = 'high'
      InstallerType           = 'exe'
      Metadata                = $Info
      MsiInfo                 = $MsiInfo
      Protocols               = if ($MsiInfo) { $MsiInfo.Protocols } else { @() }
      FileExtensions          = if ($MsiInfo) { $MsiInfo.FileExtensions } else { @() }
      RegistryAssociationInfo = if ($MsiInfo) { $MsiInfo.RegistryAssociationInfo } else { $null }
    }
  }
}
