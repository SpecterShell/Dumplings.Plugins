# SPDX-License-Identifier: GPL-2.0-or-later

New-InstallerPipelinePluginDefinition -ManifestPath (Join-Path $PSScriptRoot 'Installer.AdvancedInstaller.psd1') -Descriptor @{
  Tier            = 'Known'
  Priority        = 400
  DetectorName    = 'Advanced Installer'
  CandidateNames  = @('Advanced Installer', 'AdvancedInstaller', 'advanced-installer')
  StructuralProbe = {
    param($File, $Resources, $Layout, $ParserContexts)
    # Fast terminal check only (EOF 1 MiB + pre-Certificate 1 MiB with overlap).
    # Non-terminal layouts fall through to the analyzer's combined single-pass fallback.
    $Magic = [Text.Encoding]::ASCII.GetBytes('ADVINSTSFX')
    $TailLength = [Math]::Min([long]$File.Length, 1048576L)
    if ($TailLength -le 0) { return }
    $TailStart = [long]$File.Length - $TailLength
    $Matched = @(Find-BinaryPattern -Path $File.FullName -Pattern $Magic -StartOffset $TailStart -Length $TailLength -Maximum 1 -Reverse).Count -gt 0
    if (-not $Matched -and $Layout -and $Layout.DataDirectories) {
      $Cert = $Layout.DataDirectories['Certificate']
      $CertOffset = ($null -ne $Cert -and [long]$Cert.Offset -gt 0 -and [long]$Cert.Offset -lt [long]$File.Length) ? [long]$Cert.Offset : 0L
      if ($CertOffset -gt 0) {
        $CertWindowStart = [Math]::Max(0L, $CertOffset - 1048576L)
        if ($CertWindowStart -lt $TailStart) {
          $CertWindowEnd = [Math]::Min([long]$File.Length, $CertOffset + $Magic.Length - 1L)
          $CertWindowLength = $CertWindowEnd - $CertWindowStart
          if ($CertWindowLength -ge $Magic.Length) {
            $Matched = @(Find-BinaryPattern -Path $File.FullName -Pattern $Magic -StartOffset $CertWindowStart -Length $CertWindowLength -Maximum 1 -Reverse).Count -gt 0
          }
        }
      }
    }
    if ($Matched) {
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
