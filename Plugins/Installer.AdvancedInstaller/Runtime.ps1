# SPDX-License-Identifier: GPL-2.0-or-later

New-InstallerPipelinePluginDefinition -ManifestPath (Join-Path $PSScriptRoot 'Installer.AdvancedInstaller.psd1') -Descriptor @{
  Tier            = 'Known'
  Priority        = 400
  DetectorName    = 'Advanced Installer'
  CandidateNames  = @('Advanced Installer', 'AdvancedInstaller', 'advanced-installer')
  PreFilter       = {
    param($File, $Resources, $Layout, $ParserContexts, $ProbeContext)
    # Fast terminal check BEFORE lazy-loading Installer.AdvancedInstaller.
    # Non-terminal layouts remain eligible for the analyzer's combined single-pass fallback.
    $Magic = [Text.Encoding]::ASCII.GetBytes('ADVINSTSFX')
    $TailLength = [Math]::Min([long]$File.Length, 1048576L)
    if ($TailLength -le 0) { return $false }
    $TailStart = [long]$File.Length - $TailLength
    $StreamArg = if ($null -ne $ProbeContext -and $null -ne $ProbeContext.Stream) { @{ Stream = $ProbeContext.Stream } } else { @{ Path = $File.FullName } }
    if (@(Find-BinaryPattern @StreamArg -Pattern $Magic -StartOffset $TailStart -Length $TailLength -Maximum 1 -Reverse).Count -gt 0) {
      return $true
    }
    $CertOffset = if ($null -ne $ProbeContext) {
      $ProbeContext.GetCertificateOffset()
    } elseif ($Layout -and $Layout.DataDirectories) {
      $Cert = $Layout.DataDirectories['Certificate']
      ($null -ne $Cert -and [long]$Cert.Offset -gt 0 -and [long]$Cert.Offset -lt [long]$File.Length) ? [long]$Cert.Offset : 0L
    } else { 0L }
    if ($CertOffset -gt 0) {
      $CertWindowStart = [Math]::Max(0L, $CertOffset - 1048576L)
      if ($CertWindowStart -lt $TailStart) {
        $CertWindowEnd = [Math]::Min([long]$File.Length, $CertOffset + $Magic.Length - 1L)
        $CertWindowLength = $CertWindowEnd - $CertWindowStart
        if ($CertWindowLength -ge $Magic.Length -and
          @(Find-BinaryPattern @StreamArg -Pattern $Magic -StartOffset $CertWindowStart -Length $CertWindowLength -Maximum 1 -Reverse).Count -gt 0) {
          return $true
        }
      }
    }
    return $false
  }
  StructuralProbe = {
    param($File, $Resources, $Layout, $ParserContexts, $ProbeContext)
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
  Analyze         = {
    param($AnalysisContext)
    $Info = Get-AdvancedInstallerInfo -Path $AnalysisContext.InstallerPath
    $MsiInfo = if ($AnalysisContext.ExtractEmbeddedMsi) {
      $MsiArgs = @{ Installer = $Info }
      $ArchProp = $AnalysisContext.PSObject.Properties['Architecture']
      if ($null -ne $ArchProp -and [string]$ArchProp.Value -cin @('x86', 'x64', 'arm64')) { $MsiArgs['Architecture'] = [string]$ArchProp.Value }
      $LocProp = $AnalysisContext.PSObject.Properties['Locale']
      if ($null -ne $LocProp -and -not [string]::IsNullOrWhiteSpace([string]$LocProp.Value)) { $MsiArgs['Locale'] = [string]$LocProp.Value }
      $CmdProp = $AnalysisContext.PSObject.Properties['CommandLine']
      if ($null -ne $CmdProp -and -not [string]::IsNullOrWhiteSpace([string]$CmdProp.Value)) { $MsiArgs['CommandLine'] = [string]$CmdProp.Value }
      Get-AdvancedInstallerMsiInfo @MsiArgs -ErrorAction SilentlyContinue
    } else { $null }
    [pscustomobject]@{
      Family                  = 'Advanced Installer'
      Confidence              = 'high'
      InstallerType           = 'exe'
      Metadata                = $Info
      MsiInfo                 = $MsiInfo
      ArpProfile              = if ($MsiInfo -and $MsiInfo.PSObject.Properties['ArpProfile']) { $MsiInfo.ArpProfile } else { $Info.ArpProfile }
      Protocols               = if ($MsiInfo) { $MsiInfo.Protocols } else { @() }
      FileExtensions          = if ($MsiInfo) { $MsiInfo.FileExtensions } else { @() }
      RegistryAssociationInfo = if ($MsiInfo) { $MsiInfo.RegistryAssociationInfo } else { $null }
    }
  }
}
