#Requires -Version 7.6
# SPDX-License-Identifier: Apache-2.0

New-InstallerPipelinePluginDefinition -ManifestPath (Join-Path $PSScriptRoot 'Installer.Kachina.psd1') -Descriptor @{
  Tier            = 'Structured'
  Priority        = 100
  DetectorName    = 'Kachina'
  CandidateNames  = @('Kachina', 'Kachina Installer', 'kachina')
  ProbePhase      = 'Overlay'
  PreFilter       = {
    param($File, $Resources, $Layout, $ParserContexts, $ProbeContext)
    if ($null -eq $ProbeContext) { return $true }
    $OverlayOffset = $ProbeContext.GetOverlayOffset()
    return ($OverlayOffset -gt 0 -and $OverlayOffset -lt $File.Length)
  }
  StructuralProbe = {
    param($File, $Resources, $Layout, $ParserContexts, $ProbeContext)
    $ProbeArgs = @{ Path = $File.FullName }
    if ($null -ne $ProbeContext -and $null -ne $ProbeContext.Stream) {
      $ProbeArgs['Stream'] = $ProbeContext.Stream
    }
    if ($null -ne $Layout) {
      $ProbeArgs['Layout'] = $Layout
    }
    if (Test-KachinaInstaller @ProbeArgs) {
      [pscustomobject]@{
        Family                    = 'Kachina'
        Confidence                = 'high'
        MatchedMarkers            = @('PE overlay Kachina TLV stream + compiled configuration')
        IsExclusiveOuterContainer = $true
      }
    }
  }
  Analyze         = {
    param($AnalysisContext)
    $Info = Get-KachinaInfo -Path $AnalysisContext.InstallerPath
    $Evidence = & $AnalysisContext.ConvertToGenericEvidence -Family 'Kachina' -Info $Info
    $Evidence.NestedInstallerFiles = @($Info.PayloadFiles.Path)
    $Evidence | Add-Member -NotePropertyName PayloadArchitectures -NotePropertyValue @($Info.PayloadArchitectures) -Force
    $Evidence | Add-Member -NotePropertyName DependencyInfo -NotePropertyValue $Info.DependencyInfo -Force
    $Evidence | Add-Member -NotePropertyName RuntimePackages -NotePropertyValue @($Info.RuntimePackages) -Force
    $Evidence | Add-Member -NotePropertyName EmbeddedRuntimePackages -NotePropertyValue @($Info.EmbeddedRuntimePackages) -Force
    $Evidence | Add-Member -NotePropertyName PatchFiles -NotePropertyValue @($Info.PatchFiles) -Force
    $Evidence
  }
}
