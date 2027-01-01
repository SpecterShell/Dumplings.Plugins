# SPDX-License-Identifier: Apache-2.0
# Provider-neutral static installer detection and parser orchestration.

if ($DumplingsDefaultParameterValues) { $PSDefaultParameterValues = $DumplingsDefaultParameterValues }
$script:AnalysisDefaults = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot '../../Defaults.psd1')
$script:AnalysisPipeline = $null
$script:AnalysisConfiguration = @{} + $script:AnalysisDefaults

function Set-WinGetAnalysisRuntimeState {
  <#
  .SYNOPSIS
    Bind the active installer.pipeline and configuration for WinGet.Analysis and return the previous state.
  .PARAMETER Pipeline
    Optional installer.pipeline instance injected by Cordis Runtime.ps1.
  .PARAMETER Configuration
    Optional configuration overrides merged with Defaults.psd1.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Updates module-local runtime state for Cordis Effect scoping.')]
  [CmdletBinding()]
  param (
    [AllowNull()]$Pipeline,
    [AllowNull()][Collections.IDictionary]$Configuration
  )

  $Previous = @{
    Pipeline      = $script:AnalysisPipeline
    Configuration = @{} + $script:AnalysisConfiguration
  }
  $script:AnalysisPipeline = $Pipeline
  $Merged = @{} + $script:AnalysisDefaults
  if ($null -ne $Configuration) {
    foreach ($Key in $Configuration.Keys) {
      if ($null -ne $Configuration[$Key]) { $Merged[$Key] = $Configuration[$Key] }
    }
  }
  $script:AnalysisConfiguration = $Merged
  return $Previous
}

function Get-ActiveAnalysisPipeline {
  if ($null -ne $script:AnalysisPipeline) { return $script:AnalysisPipeline }
  if (Get-Command -Name Get-InstallerPipeline -ErrorAction Ignore) {
    return Get-InstallerPipeline
  }
  return $null
}

function Invoke-InstallerDetector {
  <#
  .SYNOPSIS
    Run one installer detector and normalize success/failure output
  .PARAMETER Name
    The detector name
  .PARAMETER ScriptBlock
    The detector logic to run
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The detector name')]
    [string]$Name,

    [Parameter(Mandatory, HelpMessage = 'The detector logic to run')]
    [scriptblock]$ScriptBlock
  )

  try {
    [pscustomobject]@{
      Name        = $Name
      Success     = $true
      Result      = & $ScriptBlock
      Diagnostics = [object[]]@()
    }
  } catch {
    [pscustomobject]@{
      Name        = $Name
      Success     = $false
      Result      = $null
      Diagnostics = [object[]]@(
        New-InstallerDiagnostic -Id "InstallerDetection.$(($Name -replace '[^A-Za-z0-9]+', '.').Trim('.')).ParserRejected" -Source $Name -Message $_.Exception.Message -Kind Fallback -Areas Detection
      )
    }
  }
}

function Get-InstallerFileVersionEvidence {
  <#
  .SYNOPSIS
    Get version resource evidence from an installer file
  .PARAMETER File
    The installer file
  .PARAMETER PortableOnly
    Force cross-platform PEImageReader version-string extraction even on Windows.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The installer file')]
    [System.IO.FileInfo]$File,

    [switch]$PortableOnly
  )

  if ($IsWindows -and -not $PortableOnly) {
    $VersionInfo = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($File.FullName)
    return [pscustomobject]@{
      FileDescription = $VersionInfo.FileDescription
      FileVersion     = $VersionInfo.FileVersion
      ProductName     = $VersionInfo.ProductName
      ProductVersion  = $VersionInfo.ProductVersion
      CompanyName     = $VersionInfo.CompanyName
      OriginalName    = $VersionInfo.OriginalFilename
    }
  }

  # Cross-platform PE version-resource extraction via PEImageReader.ReadVersionStrings.
  try {
    if (Get-Command -Name 'Import-InstallerInfrastructure' -ErrorAction Ignore) {
      Import-InstallerInfrastructure
    }
    if (([Management.Automation.PSTypeName]'Dumplings.InstallerInfrastructure.PEImageReader').Type) {
      $Stream = [IO.File]::OpenRead($File.FullName)
      try {
        $Layout = [Dumplings.InstallerInfrastructure.PEImageReader]::ReadLayout($Stream, $false)
        if ($null -ne $Layout) {
          $Resources = [Dumplings.InstallerInfrastructure.PEImageReader]::ReadResources($Stream, $Layout, 10000, $false)
          $Ver = [Dumplings.InstallerInfrastructure.PEImageReader]::ReadVersionStrings($Stream, $Resources, 1048576, $false)
          if ($null -ne $Ver -and $null -ne $Ver.Entries -and $Ver.Entries.Count -gt 0) {
            $Map = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
            foreach ($Entry in $Ver.Entries) {
              if (-not [string]::IsNullOrEmpty($Entry.Key) -and -not $Map.ContainsKey($Entry.Key)) {
                $Map[$Entry.Key] = $Entry.Value
              }
            }
            return [pscustomobject]@{
              FileDescription = if ($Map.ContainsKey('FileDescription')) { $Map['FileDescription'] } else { $null }
              FileVersion     = if ($Map.ContainsKey('FileVersion')) { $Map['FileVersion'] } else { $null }
              ProductName     = if ($Map.ContainsKey('ProductName')) { $Map['ProductName'] } else { $null }
              ProductVersion  = if ($Map.ContainsKey('ProductVersion')) { $Map['ProductVersion'] } else { $null }
              CompanyName     = if ($Map.ContainsKey('CompanyName')) { $Map['CompanyName'] } else { $null }
              OriginalName    = if ($Map.ContainsKey('OriginalFilename')) { $Map['OriginalFilename'] } else { $null }
            }
          }
        }
      } finally {
        $Stream.Dispose()
      }
    }
  } catch {
    $null = $_
  }
  return [pscustomobject]@{
    FileDescription = $null
    FileVersion     = $null
    ProductName     = $null
    ProductVersion  = $null
    CompanyName     = $null
    OriginalName    = $null
  }
}

function Get-InstallerAuthenticodeEvidence {
  <#
  .SYNOPSIS
    Inspect PE or package Authenticode signer metadata using Windows WinVerifyTrust on Windows
    or portable PE IMAGE_DIRECTORY_ENTRY_SECURITY PKCS#7 (SignedCms) parsing cross-platform.
  .PARAMETER Path
    Path to the installer file.
  .PARAMETER PortableOnly
    Force cross-platform PKCS#7 extraction even on Windows.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][string]$Path,
    [switch]$PortableOnly
  )

  if ($IsWindows -and -not $PortableOnly -and (Get-Command -Name 'Get-AuthenticodeSignature' -ErrorAction Ignore)) {
    try {
      $Sig = Get-AuthenticodeSignature -LiteralPath $Path -ErrorAction Stop
      return [pscustomobject]@{
        SignerCertificate      = $Sig.SignerCertificate
        TimeStamperCertificate = $Sig.TimeStamperCertificate
        Status                 = $Sig.Status.ToString()
        StatusMessage          = $Sig.StatusMessage
        IsTrusted              = ($Sig.Status -eq [System.Management.Automation.SignatureStatus]::Valid)
      }
    } catch {
      $null = $_
    }
  }

  # Cross-platform PE IMAGE_DIRECTORY_ENTRY_SECURITY PKCS#7 fallback via SignedCms.
  try {
    if (Get-Command -Name 'Import-InstallerInfrastructure' -ErrorAction Ignore) {
      Import-InstallerInfrastructure
    }
    if (([Management.Automation.PSTypeName]'Dumplings.InstallerInfrastructure.PEImageReader').Type) {
      $Stream = [IO.File]::OpenRead($Path)
      try {
        $Layout = [Dumplings.InstallerInfrastructure.PEImageReader]::ReadLayout($Stream, $false)
        $Pkcs7 = if ($null -ne $Layout) {
          [Dumplings.InstallerInfrastructure.PEImageReader]::ReadSecurityCertificateBytes($Stream, $Layout, 4194304, $false)
        } else {
          $null
        }
      } finally {
        $Stream.Dispose()
      }
      if ($null -ne $Pkcs7 -and $Pkcs7.Length -gt 0) {
        if (-not ([Management.Automation.PSTypeName]'System.Security.Cryptography.Pkcs.SignedCms').Type) {
          $PkcsDll = Join-Path $PSHOME 'System.Security.Cryptography.Pkcs.dll'
          if ([IO.File]::Exists($PkcsDll)) { $null = [Reflection.Assembly]::LoadFrom($PkcsDll) }
        }
        if (([Management.Automation.PSTypeName]'System.Security.Cryptography.Pkcs.SignedCms').Type) {
          $Cms = [System.Security.Cryptography.Pkcs.SignedCms]::new()
          $Cms.Decode($Pkcs7)
          $SignerCert = if ($Cms.SignerInfos.Count -gt 0) { $Cms.SignerInfos[0].Certificate } else { $null }
          $TimestampCert = $null
          if ($Cms.SignerInfos.Count -gt 0 -and $Cms.SignerInfos[0].CounterSignerInfos.Count -gt 0) {
            $TimestampCert = $Cms.SignerInfos[0].CounterSignerInfos[0].Certificate
          }
          if ($null -ne $SignerCert) {
            return [pscustomobject]@{
              SignerCertificate      = $SignerCert
              TimeStamperCertificate = $TimestampCert
              Status                 = 'UnverifiedPortable'
              StatusMessage          = 'Extracted PE PKCS#7 signer metadata without OS WinVerifyTrust policy verification.'
              IsTrusted              = $false
            }
          }
        }
      }
    }
  } catch {
    $null = $_
  }
  return [pscustomobject]@{
    SignerCertificate      = $null
    TimeStamperCertificate = $null
    Status                 = 'NotSigned'
    StatusMessage          = 'No Authenticode signature found.'
    IsTrusted              = $false
  }
}

function Test-InstallerBytePrefix {
  <#
  .SYNOPSIS
    Test whether a byte array starts with a specific byte prefix
  .PARAMETER Bytes
    The byte array to test
  .PARAMETER Prefix
    The byte prefix to match
  #>
  [OutputType([bool])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The byte array to test')]
    [byte[]]$Bytes,

    [Parameter(Mandatory, HelpMessage = 'The byte prefix to match')]
    [byte[]]$Prefix
  )

  if ($Bytes.Length -lt $Prefix.Length) { return $false }
  for ($Index = 0; $Index -lt $Prefix.Length; $Index++) {
    if ($Bytes[$Index] -ne $Prefix[$Index]) { return $false }
  }

  return $true
}

function Read-InstallerHeader {
  <#
  .SYNOPSIS
    Read the first bytes from a file for magic-byte detection
  .PARAMETER File
    The file to read
  .PARAMETER Count
    The maximum number of bytes to read
  #>
  [OutputType([byte[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The file to read')]
    [System.IO.FileInfo]$File,

    [Parameter(HelpMessage = 'The maximum number of bytes to read')]
    [int]$Count = 4096
  )

  $ReadCount = [int][Math]::Min($Count, [Math]::Min($File.Length, [int]::MaxValue))
  if ($ReadCount -le 0) { return , ([byte[]]::new(0)) }

  $Stream = [System.IO.File]::Open($File.FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
  try {
    return , (Read-PEFileBytes -Stream $Stream -Offset 0 -Count $ReadCount)
  } finally {
    $Stream.Dispose()
  }
}

function Read-InstallerCfbRootStorageClassId {
  <#
  .SYNOPSIS
    Read the root storage CLSID from a Compound File Binary file
  .PARAMETER File
    The CFB file to inspect
  #>
  [OutputType([guid])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The CFB file to inspect')]
    [System.IO.FileInfo]$File
  )

  $Header = Read-InstallerHeader -File $File -Count 512
  $CfbMagic = [byte[]](0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1)
  if (-not (Test-InstallerBytePrefix -Bytes $Header -Prefix $CfbMagic)) { return $null }

  $SectorShift = [System.BitConverter]::ToUInt16($Header, 0x1E)
  $SectorSize = 1 -shl $SectorShift
  $FirstDirectorySector = [System.BitConverter]::ToUInt32($Header, 0x30)
  if ($FirstDirectorySector -eq [uint32]::MaxValue) { return $null }

  # The first directory entry is the root storage; its CLSID distinguishes MSI/MSP/MST.
  $RootDirectoryOffset = ([int64]$FirstDirectorySector + 1) * $SectorSize
  $Stream = [System.IO.File]::Open($File.FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
  try {
    $RootDirectoryEntry = Read-PEFileBytes -Stream $Stream -Offset $RootDirectoryOffset -Count 128
    if ($RootDirectoryEntry.Length -lt 96) { return $null }

    $ClassIdBytes = [byte[]]::new(16)
    [Array]::Copy($RootDirectoryEntry, 0x50, $ClassIdBytes, 0, 16)
    [guid]::new($ClassIdBytes)
  } finally {
    $Stream.Dispose()
  }
}

function Get-InstallerCfbTypeEvidence {
  <#
  .SYNOPSIS
    Classify a Windows Installer CFB file by its root storage CLSID
  .PARAMETER File
    The CFB file to classify
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The CFB file to classify')]
    [System.IO.FileInfo]$File
  )

  $ClassId = Read-InstallerCfbRootStorageClassId -File $File
  $ClassIdText = if ($ClassId) { $ClassId.ToString('B').ToUpperInvariant() } else { $null }
  $Format = switch ($ClassIdText) {
    '{000C1084-0000-0000-C000-000000000046}' { 'Windows Installer Package' }
    '{000C1086-0000-0000-C000-000000000046}' { 'Windows Installer Patch' }
    '{000C1082-0000-0000-C000-000000000046}' { 'Windows Installer Transform' }
    default { 'Compound File Binary' }
  }
  $Type = switch ($ClassIdText) {
    '{000C1084-0000-0000-C000-000000000046}' { 'MSI' }
    '{000C1086-0000-0000-C000-000000000046}' { 'MSP' }
    '{000C1082-0000-0000-C000-000000000046}' { 'MST' }
    default { 'WindowsInstallerDatabase' }
  }

  [pscustomobject]@{
    Type    = $Type
    Format  = $Format
    ClassId = $ClassIdText
    Note    = 'Windows Installer CFB root storage CLSID, not filename extension, identifies MSI/MSP/MST.'
  }
}

function Get-InstallerZipTypeEvidence {
  <#
  .SYNOPSIS
    Inspect ZIP entries to distinguish archives from MSIX/AppX packages
  .PARAMETER Path
    The ZIP-like file path
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The ZIP-like file path')]
    [string]$Path
  )

  $Archive = Get-InstallerArchive -Path $Path
  try {
    $Entries = @(Get-InstallerArchiveEntry -Archive $Archive)
    $EntryNames = @($Entries.FullName)
    $SampleEntries = @($EntryNames | Select-Object -First 250)
    $HasAppxManifest = $EntryNames -contains 'AppxManifest.xml'
    $HasBundleManifest = $EntryNames -contains 'AppxMetadata/AppxBundleManifest.xml'
    $HasAppxSignature = $EntryNames -contains 'AppxSignature.p7x'

    [pscustomobject]@{
      EntryCount        = $Entries.Count
      SampleEntries     = $SampleEntries
      HasAppxManifest   = $HasAppxManifest
      HasBundleManifest = $HasBundleManifest
      HasAppxSignature  = $HasAppxSignature
      IsAppxMsixFamily  = $HasAppxManifest -or $HasBundleManifest -or $HasAppxSignature
    }
  } finally {
    $Archive.Dispose()
  }
}

function Get-InstallerPeTypeEvidence {
  <#
  .SYNOPSIS
    Inspect PE layout evidence for EXE-family routing
  .PARAMETER Path
    The PE file path
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The PE file path')]
    [string]$Path
  )

  $Layout = Get-PELayout -Path $Path
  if (-not $Layout) { return $null }

  $SectionNames = @($Layout.Sections | Select-Object -ExpandProperty Name)
  [pscustomobject]@{
    PeOffset          = $Layout.PeOffset
    Machine           = ('0x{0:X4}' -f $Layout.Machine)
    MachineName       = $Layout.MachineName
    OptionalHeader    = $Layout.OptionalHeaderFormat
    SectionNames      = $SectionNames
    HasResourceTable  = $Layout.ResourceOffset -ge 0
    HasWixBurnSection = $SectionNames -contains '.wixburn'
  }
}

$Script:AnalyzerLazyFamilyOwners = @{
  'ConvertTo-MSIXManifestAssociationInfo' = 'Installer.MSIX'
  'ConvertTo-MSIXManifestDependencyInfo'  = 'Installer.MSIX'
  'Get-ActualInstallerInfo'               = 'Installer.ActualInstaller'
  'Get-AdvancedInstallerFormatInfo'       = 'Installer.AdvancedInstaller'
  'Get-AdvancedInstallerInfo'             = 'Installer.AdvancedInstaller'
  'Get-AdvancedInstallerMsiInfo'          = 'Installer.AdvancedInstaller'
  'Get-AKInstallerInfo'                   = 'Installer.AKInstaller'
  'Get-AstrumInstallWizardInfo'           = 'Installer.AstrumInstallWizard'
  'Get-BurnBootstrapperApplicationData'   = 'Installer.Burn'
  'Get-BurnEngineInfo'                    = 'Installer.Burn'
  'Get-BurnManifest'                      = 'Installer.Burn'
  'Get-BurnStub'                          = 'Installer.Burn'
  'Get-ChromiumSetupInfo'                 = 'Installer.ChromiumSetup'
  'Get-CreateInstallInfo'                 = 'Installer.CreateInstall'
  'Get-DellUpdatePackageInfo'             = 'Installer.DellUpdatePackage'
  'Get-DeployMasterInfo'                  = 'Installer.DeployMaster'
  'Get-DotNetInstallerInfo'               = 'Installer.DotNetInstaller'
  'Get-IExpressInfo'                      = 'Installer.IExpress'
  'Get-InnoInfo'                          = 'Installer.Inno'
  'Get-Install4jInfo'                     = 'Installer.Install4j'
  'Get-InstallAnywhereInfo'               = 'Installer.InstallAnywhere'
  'Get-InstallAwareInfo'                  = 'Installer.InstallAware'
  'Get-InstallBuilderInfo'                = 'Installer.InstallBuilder'
  'Get-InstallForgeInfo'                  = 'Installer.InstallForge'
  'Get-InstallMateInfo'                   = 'Installer.InstallMate'
  'Get-InstallShieldInfo'                 = 'Installer.InstallShield'
  'Get-InstallShieldMsiInfo'              = 'Installer.InstallShield'
  'Get-KachinaInfo'                       = 'Installer.Kachina'
  'Get-MicaSetupInfo'                     = 'Installer.MicaSetup'
  'Get-MsiInstallerInfo'                  = 'Installer.MSI'
  'Get-MSIXManifestXmlList'               = 'Installer.MSIX'
  'Get-MSIXPackageTypeInfo'               = 'Installer.MSIX'
  'Get-MSIXPublisherHash'                 = 'Installer.MSIX'
  'Get-MSIXSignatureHash'                 = 'Installer.MSIX'
  'Get-NSISInfo'                          = 'Installer.NSIS'
  'Get-PaquetBuilderInfo'                 = 'Installer.PaquetBuilder'
  'Get-PEDependencyInfo'                  = 'Installer.PE'
  'Get-QSetupInfo'                        = 'Installer.QSetup'
  'Get-QtInstallerFrameworkFormatInfo'    = 'Installer.QtInstallerFramework'
  'Get-QtInstallerFrameworkInfo'          = 'Installer.QtInstallerFramework'
  'Get-SetupFactoryInfo'                  = 'Installer.SetupFactory'
  'Get-SevenZipSfxInfo'                   = 'Installer.SevenZipSfx'
  'Get-SquirrelInfo'                      = 'Installer.Squirrel'
  'Get-TauriExecutableInfo'               = 'Provider.Tauri'
  'Get-TigerSetupInfo'                    = 'Installer.TigerSetup'
  'Get-WinRarSfxInfo'                     = 'Installer.WinRarSfx'
  'Get-WiseInfo'                          = 'Installer.Wise'
  'Get-ZeroInstallInfo'                   = 'Installer.ZeroInstall'
  'Read-FamilyNameFromMSIX'               = 'Installer.MSIX'
  'Read-ProductVersionFromMSIX'           = 'Installer.MSIX'
  'Test-AKInstaller'                      = 'Installer.AKInstaller'
  'Test-AstrumInstallWizard'              = 'Installer.AstrumInstallWizard'
  'Test-CreateInstall'                    = 'Installer.CreateInstall'
  'Test-DellUpdatePackage'                = 'Installer.DellUpdatePackage'
  'Test-DotNetInstaller'                  = 'Installer.DotNetInstaller'
  'Test-KachinaInstaller'                 = 'Installer.Kachina'
  'Test-MicaSetupInstaller'               = 'Installer.MicaSetup'
  'Test-TigerSetupInstaller'              = 'Installer.TigerSetup'
  'Test-ZeroInstallInstaller'             = 'Installer.ZeroInstall'
}

function Test-AnalyzerFamilyCommandAvailable {
  param ([Parameter(Mandatory)][string]$Name)
  $OwnerPluginId = $Script:AnalyzerLazyFamilyOwners[$Name]
  if ($OwnerPluginId -and
    (Get-Command -Name 'Test-DumplingsPluginLoaderActive' -CommandType Function, Alias -ErrorAction Ignore) -and
    (Test-DumplingsPluginLoaderActive)) {
    if (Get-Command -Name 'Test-DumplingsPluginSelected' -CommandType Function, Alias -ErrorAction Ignore) {
      return (Test-DumplingsPluginSelected -Id $OwnerPluginId)
    }
  }
  return ($null -ne (Get-Command -Name $Name -CommandType Alias, Function -ErrorAction Ignore))
}

function Invoke-AnalyzerFamilyCommand {
  param ([Parameter(Mandatory)][string]$Name, [Collections.IDictionary]$Arguments = @{} )
  $OwnerPluginId = $Script:AnalyzerLazyFamilyOwners[$Name]
  if ($OwnerPluginId -and
    (Get-Command -Name 'Test-DumplingsPluginLoaderActive' -CommandType Function, Alias -ErrorAction Ignore) -and
    (Test-DumplingsPluginLoaderActive)) {
    if (Get-Command -Name 'Test-DumplingsPluginSelected' -CommandType Function, Alias -ErrorAction Ignore) {
      if (-not (Test-DumplingsPluginSelected -Id $OwnerPluginId)) {
        throw "Cannot load plugin '$OwnerPluginId' outside the active selection."
      }
      $Cmd = Get-Command -Name $Name -ListImported -CommandType Alias, Function -ErrorAction Ignore | Select-Object -First 1
      if ($null -eq $Cmd) {
        Import-DumplingsPlugin -Id $OwnerPluginId
        $Cmd = Get-Command -Name $Name -CommandType Alias, Function -ErrorAction Stop | Select-Object -First 1
      }
    } else {
      Import-DumplingsPlugin -Id $OwnerPluginId
      $Cmd = Get-Command -Name $Name -CommandType Alias, Function -ErrorAction Stop | Select-Object -First 1
    }
    return (& $Cmd @Arguments)
  }
  $Cmd = Get-Command -Name $Name -CommandType Alias, Function -ErrorAction Stop | Select-Object -First 1
  & $Cmd @Arguments
}

function Get-InstallerPortableEvidence {
  <#
  .SYNOPSIS
    Build portable executable architecture and runtime evidence
  .PARAMETER Path
    The PE file path
  .PARAMETER RelatedFile
    Related PE and sidecar files
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The PE file path')]
    [string]$Path,

    [Parameter(HelpMessage = 'Related PE and sidecar files')]
    [string[]]$RelatedFile = @()
  )

  $RelatedPEFiles = @($RelatedFile | Where-Object {
      try {
        $RelatedLayout = Get-PELayout -Path $_
        $null -ne $RelatedLayout
      } catch {
        $false
      }
    })
  $ArchitectureInfo = Get-PEArchitectureInfo -Path $Path -RelatedFile $RelatedPEFiles
  $DependencyInfo = if (Test-AnalyzerFamilyCommandAvailable -Name 'Get-PEDependencyInfo') {
    Invoke-AnalyzerFamilyCommand -Name 'Get-PEDependencyInfo' -Arguments @{ Path = $Path; RelatedFile = $RelatedFile }
  } else {
    $null
  }

  # Gate the complete Tauri asset scan with one bounded pass over immutable PE
  # data. The dedicated legacy section is itself sufficient source evidence.
  $TauriExecutableInfo = $null
  $TauriDiagnostics = [Collections.Generic.List[object]]::new()
  $TauriMarkerPatterns = @('tauri://localhost', '__TAURI_PATTERN__', '__TAURI_INTERNALS__', '__TAURI_BUNDLE_TYPE_VAR_')
  $TauriGateMarker = $null
  try {
    $TauriLayout = Get-PELayout -Path $Path
    if ($TauriLayout.Sections.Name -contains '.taubndl') {
      $TauriGateMarker = '.taubndl'
    } else {
      $TauriSections = [Collections.Generic.List[Dumplings.Tauri.TauriPeSection]]::new()
      foreach ($Section in $TauriLayout.Sections) {
        $TauriSections.Add([Dumplings.Tauri.TauriPeSection]@{
            Name            = [string]$Section.Name
            VirtualAddress  = [uint32]$Section.VirtualAddress
            RawOffset       = [uint32]$Section.RawOffset
            RawSize         = [uint32]$Section.RawSize
            Characteristics = [uint32]$Section.Characteristics
          })
      }
      $TauriGateStream = [IO.File]::Open($Path, 'Open', 'Read', 'Read')
      try {
        $TauriGateMarker = [Dumplings.Tauri.TauriExecutableScanner]::FindFirstAsciiPattern(
          $TauriGateStream, $TauriSections.ToArray(), [string[]]$TauriMarkerPatterns, 1073741824)
      } finally { $TauriGateStream.Dispose() }
    }
  } catch { $null = $_ }
  if ($TauriGateMarker) {
    try {
      $TauriExecutableInfo = Invoke-AnalyzerFamilyCommand -Name 'Get-TauriExecutableInfo' -Arguments @{ Path = $Path; ErrorAction = 'Stop' }
    } catch {
      $TauriDiagnostics.Add((New-InstallerDiagnostic -Id 'Tauri.ParserFailed' -Source 'Tauri' `
            -Message $_.Exception.Message -Kind Incomplete -Areas @('Detection', 'Metadata', 'Extraction') `
            -AffectedFields @('TauriExecutableInfo', 'EmbeddedAssets') `
            -Evidence ([pscustomobject]@{ GateMarker = $TauriGateMarker; ExceptionType = $_.Exception.GetType().FullName })))
    }
  }
  $Diagnostics = [Collections.Generic.List[object]]::new()
  $DependencyDiagnostics = if ($null -ne $DependencyInfo) { @($DependencyInfo.Diagnostics) } else { @() }
  foreach ($Diagnostic in @($ArchitectureInfo.Diagnostics) + $DependencyDiagnostics + @($TauriExecutableInfo.Diagnostics) + $TauriDiagnostics.ToArray()) {
    if ($null -ne $Diagnostic) { $Diagnostics.Add($Diagnostic) }
  }
  [pscustomobject]@{
    ArchitectureInfo                = $ArchitectureInfo
    DependencyInfo                  = $DependencyInfo
    TauriExecutableInfo             = $TauriExecutableInfo
    RecommendedWinGetArchitecture   = $ArchitectureInfo.RecommendedWinGetArchitecture
    RecommendedWinGetArchitectures  = $ArchitectureInfo.RecommendedWinGetArchitectures
    RecommendedPackageDependencies  = @(if ($null -ne $DependencyInfo) { $DependencyInfo.RecommendedPackageDependencies })
    RecommendedPackageDependencyIds = @(if ($null -ne $DependencyInfo) { $DependencyInfo.RecommendedPackageDependencyIds })
    Diagnostics                     = @(Merge-InstallerDiagnostics -Diagnostic $Diagnostics.ToArray())
  }
}

function Get-InstallerPackageSignatureEvidence {
  <#
  .SYNOPSIS
    Validate an MSIX/AppX-family package signature against local trust roots
  .PARAMETER Path
    The MSIX/AppX-family package path
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The MSIX/AppX-family package path')]
    [string]$Path
  )

  try {
    $SignatureSha256 = Invoke-AnalyzerFamilyCommand -Name 'Get-MSIXSignatureHash' -Arguments @{ Path = $Path; ErrorAction = 'SilentlyContinue' }
  } catch {
    $SignatureSha256 = $null
  }
  $AuthenticodeSignature = Get-InstallerAuthenticodeEvidence -Path $Path
  $SignerCertificate = $AuthenticodeSignature.SignerCertificate
  $IsSigned = [bool]$SignatureSha256 -or ($null -ne $SignerCertificate)
  $IsTrusted = [bool]$AuthenticodeSignature.IsTrusted

  [pscustomobject]@{
    IsSigned           = $IsSigned
    IsTrusted          = $IsTrusted
    Status             = $AuthenticodeSignature.Status.ToString()
    StatusMessage      = $AuthenticodeSignature.StatusMessage
    SignatureSha256    = $SignatureSha256
    SignerSubject      = if ($SignerCertificate) { $SignerCertificate.Subject } else { $null }
    SignerThumbprint   = if ($SignerCertificate) { $SignerCertificate.Thumbprint } else { $null }
    TimeStamperSubject = if ($AuthenticodeSignature.TimeStamperCertificate) { $AuthenticodeSignature.TimeStamperCertificate.Subject } else { $null }
    RequiredAction     = if (-not $IsSigned) { 'Reject: MSIX/AppX-family packages must contain a signature.' } elseif (-not $IsTrusted) { 'Reject: MSIX/AppX-family package signature is not valid and trusted by this system.' } else { $null }
  }
}

function Get-InstallerFileTypeEvidence {
  <#
  .SYNOPSIS
    Detect installer container type from magic bytes and static content evidence
  .PARAMETER File
    The file to classify
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The file to classify')]
    [System.IO.FileInfo]$File
  )

  $Header = Read-InstallerHeader -File $File
  $HeaderHex = ($Header | Select-Object -First 16 | ForEach-Object { $_.ToString('X2') }) -join ' '
  $Extension = $File.Extension.ToLowerInvariant()

  $CfbMagic = [byte[]](0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1)
  if (Test-InstallerBytePrefix -Bytes $Header -Prefix $CfbMagic) {
    $CfbEvidence = Get-InstallerCfbTypeEvidence -File $File
    return [pscustomobject]@{
      Type       = $CfbEvidence.Type
      Confidence = 'high'
      Magic      = 'D0 CF 11 E0 A1 B1 1A E1'
      Extension  = $Extension
      Evidence   = $CfbEvidence
    }
  }

  $ZipMagics = @(
    [byte[]](0x50, 0x4B, 0x03, 0x04),
    [byte[]](0x50, 0x4B, 0x05, 0x06),
    [byte[]](0x50, 0x4B, 0x07, 0x08)
  )
  foreach ($ZipMagic in $ZipMagics) {
    if (Test-InstallerBytePrefix -Bytes $Header -Prefix $ZipMagic) {
      $ZipEvidence = Get-InstallerZipTypeEvidence -Path $File.FullName -ErrorAction SilentlyContinue
      $Type = if ($ZipEvidence -and $ZipEvidence.IsAppxMsixFamily) { 'MSIXAppX' } else { 'ZipArchive' }
      return [pscustomobject]@{
        Type       = $Type
        Confidence = 'high'
        Magic      = ($ZipMagic | ForEach-Object { $_.ToString('X2') }) -join ' '
        Extension  = $Extension
        Evidence   = $ZipEvidence
      }
    }
  }

  if (Test-InstallerBytePrefix -Bytes $Header -Prefix ([byte[]](0x4D, 0x5A))) {
    $PeEvidence = try { Get-InstallerPeTypeEvidence -Path $File.FullName } catch { $null }
    return [pscustomobject]@{
      Type       = 'PE'
      Confidence = if ($PeEvidence) { 'high' } else { 'medium' }
      Magic      = '4D 5A'
      Extension  = $Extension
      Evidence   = $PeEvidence
    }
  }

  $HeaderText = [System.Text.Encoding]::UTF8.GetString($Header).TrimStart([char]0xFEFF, [char]0xFFFE, [char]0x200B, [char]0)
  if ($HeaderText -match '^\s*<' -and $HeaderText -match '<\s*AppInstaller\b') {
    return [pscustomobject]@{
      Type       = 'AppInstaller'
      Confidence = 'high'
      Magic      = 'XML AppInstaller'
      Extension  = $Extension
      Evidence   = [pscustomobject]@{ Note = '.appinstaller is not accepted by winget-pkgs; resolve the referenced AppX/MSIX package.' }
    }
  }

  # Download servers sometimes return a branded error or landing page with
  # HTTP 200. Treat an explicit HTML document as content, not an unknown
  # installer, so declared-family validation can report a definite mismatch.
  if ($HeaderText -match '(?is)^\s*(?:<\?xml\b[^>]*>\s*)?(?:<!doctype\s+html\b|<html(?:\s|>)|<head(?:\s|>)|<body(?:\s|>))') {
    return [pscustomobject]@{
      Type       = 'HTMLDocument'
      Confidence = 'high'
      Magic      = 'HTML document'
      Extension  = $Extension
      Evidence   = [pscustomobject]@{ Note = 'The downloaded response is an HTML document rather than an installer.' }
    }
  }

  [pscustomobject]@{
    Type       = 'Unknown'
    Confidence = 'low'
    Magic      = $HeaderHex
    Extension  = $Extension
    Evidence   = $null
  }
}

function Read-InstallerStringWindows {
  <#
  .SYNOPSIS
    Read bounded ASCII and UTF-16LE string windows from a file
  .PARAMETER File
    The file to scan
  .PARAMETER Budget
    The total byte budget across all scan windows
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The file to scan')]
    [System.IO.FileInfo]$File,

    [Parameter(Mandatory, HelpMessage = 'The total byte budget across all scan windows')]
    [int64]$Budget
  )

  $WindowCount = [Math]::Min(5, [Math]::Max(1, [int][Math]::Ceiling($File.Length / [Math]::Max(1, ($Budget / 5)))))
  $WindowSize = [Math]::Max(2048, [int64]($Budget / $WindowCount))
  $WindowSize = [Math]::Min($WindowSize, $File.Length)
  $Buffer = [byte[]]::new([int]$WindowSize)
  $Chunks = [System.Collections.Generic.List[string]]::new()
  $Offsets = [System.Collections.Generic.SortedSet[int64]]::new()
  if ($WindowCount -eq 1 -or $File.Length -le $WindowSize) {
    $null = $Offsets.Add(0)
  } else {
    for ($Index = 0; $Index -lt $WindowCount; $Index++) {
      $Offset = [int64][Math]::Round((($File.Length - $WindowSize) * $Index) / ($WindowCount - 1))
      $null = $Offsets.Add($Offset)
    }
  }

  $Stream = [System.IO.File]::Open($File.FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
  try {
    foreach ($Offset in $Offsets) {
      $Stream.Seek($Offset, [System.IO.SeekOrigin]::Begin) | Out-Null
      [Array]::Clear($Buffer, 0, $Buffer.Length)
      $Read = $Stream.Read($Buffer, 0, $Buffer.Length)
      if ($Read -gt 0) {
        $Chunks.Add([System.Text.Encoding]::ASCII.GetString($Buffer, 0, $Read))
        $Chunks.Add([System.Text.Encoding]::Unicode.GetString($Buffer, 0, $Read - ($Read % 2)))
      }
    }
  } finally {
    $Stream.Dispose()
  }

  return ($Chunks -join "`n")
}

function Test-InstallerTextPattern {
  <#
  .SYNOPSIS
    Return all patterns present in a text block
  .PARAMETER Text
    The text block to scan
  .PARAMETER Patterns
    The case-insensitive patterns to locate
  #>
  [OutputType([string[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The text block to scan')]
    [string]$Text,

    [Parameter(Mandatory, HelpMessage = 'The case-insensitive patterns to locate')]
    [string[]]$Patterns
  )

  $MatchedPatterns = foreach ($Pattern in $Patterns) {
    if ($Text.IndexOf($Pattern, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
      $Pattern
    }
  }

  @($MatchedPatterns)
}

function Get-InstallerGenericExeFamilyCandidate {
  <#
  .SYNOPSIS
    Detect generic EXE family candidates from bounded string windows
  .PARAMETER File
    The installer file
  .PARAMETER Budget
    The scan byte budget
  .PARAMETER Text
    A previously collected bounded string scan
  .PARAMETER Stream
    Optional caller-owned readable, seekable stream to avoid reopening the file
  #>
  [OutputType([pscustomobject[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The installer file')]
    [System.IO.FileInfo]$File,

    [Parameter(Mandatory, HelpMessage = 'The scan byte budget')]
    [int64]$Budget,

    [Parameter(HelpMessage = 'A previously collected bounded string scan')]
    [AllowEmptyString()][string]$Text,

    [AllowNull()][System.IO.Stream]$Stream
  )

  $Families = @(
    @{ Name = 'Advanced Installer'; Patterns = @('Advanced Installer', 'aicustact', 'AI_SETUPEXEPATH') },
    @{ Name = 'InstallShield'; Patterns = @('InstallShield', 'ISSetup.dll', 'InstallScript', 'setup.inx', 'ISScript') },
    @{ Name = 'Velopack'; Patterns = @('Velopack', 'vpk_', 'RELEASES.json') },
    @{ Name = 'Squirrel'; Patterns = @('Squirrel', 'SquirrelSetup', 'Update.exe', '.nupkg', 'RELEASES') },
    @{ Name = 'Zero Install'; Patterns = @('ZeroInstall.EmbeddedConfig.txt', 'ZeroInstall.config.ini', 'ZeroInstall.BootstrapConfig.ini', 'Downloads and runs Zero Install', 'Downloads and integrates') },
    @{ Name = 'Setup Factory'; Patterns = @('Setup Factory', 'Indigo Rose', 'IRSetup') },
    @{ Name = 'InstallAnywhere'; Patterns = @('InstallAnywhere', 'Zero G', 'lax.nl.current.vm', 'com.zerog', 'IAClasses.zip', 'Execute.zip', 'InstallScript.iap_xml') },
    @{ Name = 'InstallAware'; Patterns = @('InstallAware', 'MimarSinan') },
    @{ Name = 'Actual Installer'; Patterns = @('Actual Installer', 'actualinstaller', 'aisetup.ini', 'Englishai.lng') },
    @{ Name = 'DeployMaster'; Patterns = @('DeployMaster', 'DeployMaster Installation', 'deploymaster.com') },
    @{ Name = '7z SFX'; Patterns = @('7zS.sfx', '7zSD.sfx', '7-Zip SFX', ';!@Install@!UTF-8!', ';!@InstallEnd@!') },
    @{ Name = 'WinRAR GUI SFX'; Patterns = @('WinRAR SFX', 'WinRAR self-extracting archive', 'RarSFX', 'SFX module by Alexander Roshal') },
    @{ Name = 'InstallMate'; Patterns = @('InstallMate', 'Tarma Installer', 'Tarma Software') },
    @{ Name = 'QSetup'; Patterns = @('QSetup', 'Pantaray') },
    @{ Name = 'install4j'; Patterns = @('install4j', 'ej-technologies', '.install4j') },
    @{ Name = 'dotNetInstaller'; Patterns = @('dotNetInstaller', 'dotNetInstaller Bootstrapper') },
    @{ Name = 'IExpress'; Patterns = @('IExpress', 'WExtract', 'WEXTRACT', 'RunProgram=', 'InstallPrompt=', 'Extracting files') },
    @{ Name = 'Wise'; Patterns = @('WiseForWindowsInstaller', 'Wise for Windows Installer', 'WISE_SETUP_EXE_PATH', 'Wise Installation Wizard') },
    @{ Name = 'Chromium Setup'; Patterns = @('chrome.packed.7z', 'updater.packed.7z', 'Gact2.0Omaha', '--system-level', '--install-archive') },
    @{ Name = 'InstallBuilder'; Patterns = @('InstallBuilder', 'BitRock InstallBuilder', 'BitRock', 'unattendedmodeui', '--mode unattended') },
    @{ Name = 'Paquet Builder'; Patterns = @('Paquet Builder', 'G.D.G. Software', 'installpackbuilder.com', 'PaquetBuilder') },
    @{ Name = 'CreateInstall'; Patterns = @('CreateInstall', 'Novostrim', '.ciq') },
    @{ Name = 'InstallForge'; Patterns = @('InstallForge', 'InstallForge Setup', 'installforge.net') },
    @{ Name = 'Astrum InstallWizard'; Patterns = @('Astrum InstallWizard', 'Thraex Software') },
    @{ Name = 'AKInstaller'; Patterns = @('>AKINST_SETUP<', '>KAPI_SETUP<', '>INSTALLMSI_SETUP<', 'AKInstallerMSI', 'AKApplications') },
    @{ Name = 'Qt Installer Framework'; Patterns = @('Qt Installer Framework', 'org.qtproject.ifw', 'installerbase', 'MaintenanceTool') }
  )

  if (-not $PSBoundParameters.ContainsKey('Text') -and (Get-Command -Name 'Find-InstallerStringWindowPattern' -CommandType Function, Alias -ErrorAction Ignore)) {
    $FlatPatterns = [Collections.Generic.List[string]]::new()
    $FamilyRanges = [object[]]::new($Families.Count)
    for ($FamilyIndex = 0; $FamilyIndex -lt $Families.Count; $FamilyIndex++) {
      $StartIdx = $FlatPatterns.Count
      foreach ($Pat in $Families[$FamilyIndex].Patterns) { $FlatPatterns.Add([string]$Pat) }
      $FamilyRanges[$FamilyIndex] = [pscustomobject]@{ Start = $StartIdx; End = $FlatPatterns.Count - 1 }
    }
    $HitIndices = if ($null -ne $Stream) {
      Find-InstallerStringWindowPattern -Stream $Stream -Budget $Budget -Pattern $FlatPatterns.ToArray()
    } else {
      Find-InstallerStringWindowPattern -Path $File.FullName -Budget $Budget -Pattern $FlatPatterns.ToArray()
    }
    if ($HitIndices.Count -eq 0) { return }
    $HitSet = [Collections.Generic.HashSet[int]]::new([int[]]$HitIndices)
    for ($FamilyIndex = 0; $FamilyIndex -lt $Families.Count; $FamilyIndex++) {
      $Range = $FamilyRanges[$FamilyIndex]
      $MatchedMarkers = [Collections.Generic.List[string]]::new()
      for ($PatIdx = $Range.Start; $PatIdx -le $Range.End; $PatIdx++) {
        if ($HitSet.Contains($PatIdx)) { $MatchedMarkers.Add($FlatPatterns[$PatIdx]) }
      }
      if ($MatchedMarkers.Count -gt 0) {
        $Confidence = if ($MatchedMarkers.Count -gt 1) { 'medium' } else { 'low' }
        [pscustomobject]@{
          Family         = $Families[$FamilyIndex].Name
          Confidence     = $Confidence
          MatchedMarkers = $MatchedMarkers.ToArray()
        }
      }
    }
    return
  }

  if (-not $PSBoundParameters.ContainsKey('Text')) { $Text = Read-InstallerStringWindows -File $File -Budget $Budget }
  foreach ($Family in $Families) {
    $MatchedMarkers = Test-InstallerTextPattern -Text $Text -Patterns $Family.Patterns
    if ($MatchedMarkers.Count -gt 0) {
      $Confidence = if ($MatchedMarkers.Count -gt 1) { 'medium' } else { 'low' }
      [pscustomobject]@{
        Family         = $Family.Name
        Confidence     = $Confidence
        MatchedMarkers = $MatchedMarkers
      }
    }
  }
}

function Get-InstallerStructuralExeFamilyCandidate {
  <#
  .SYNOPSIS
    Detect installer families from bounded structural signatures before invoking parsers
  .PARAMETER ParserContexts
    Optional caller-owned dictionary for validated container contexts. The
    caller releases their ArchiveContext after parsing, including failures.
  .PARAMETER ProbeContext
    Optional caller-owned PE probe context sharing a FileStream and cached PE metadata.
  .PARAMETER VersionInfo
    Optional previously extracted FileVersionInfo evidence to avoid re-reading version resources.
  #>
  [OutputType([pscustomobject[]])]
  param (
    [Parameter(Mandatory)][IO.FileInfo]$File,
    [Collections.IDictionary]$ParserContexts,
    [psobject]$ProbeContext,
    [psobject]$VersionInfo,
    [AllowNull()][Collections.Generic.HashSet[string]]$ConfirmedOuterFamilies
  )

  $OwnsProbeContext = $null -eq $ProbeContext
  if ($OwnsProbeContext) {
    $ProbeContext = New-InstallerProbeContext -Path $File.FullName
  }
  try {
    $Seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $HasConfirmedOuterContainer = $false
    $Layout = $ProbeContext.GetLayout()
    $Stream = $ProbeContext.Stream
    $HasClrHeader = $ProbeContext.HasClrHeader()
    $OverlayOffset = $ProbeContext.GetOverlayOffset()
    $CertOffset = $ProbeContext.GetCertificateOffset()
    $HasOverlay = ($OverlayOffset -gt 0 -and $OverlayOffset -lt $File.Length)
    $PreCertEnd = if ($CertOffset -gt 0 -and $CertOffset -lt $File.Length) { $CertOffset } else { $File.Length }
    $PreCertOverlayBytes = if ($OverlayOffset -gt 0 -and $PreCertEnd -gt $OverlayOffset) { $PreCertEnd - $OverlayOffset } else { 0L }

    $WixBurnSection = if ($Layout) { $Layout.Sections | Where-Object { $_.Name -ceq '.wixburn' } | Select-Object -First 1 } else { $null }
    if ($WixBurnSection -and $Seen.Add('Burn')) {
      # Short-circuit Tier 2 only when the .wixburn section meets the minimum
      # 52-byte header size and starts with Burn v2 magic (0x00F14300) and version (2).
      if ([long]$WixBurnSection.RawSize -ge 52 -and [long]$WixBurnSection.RawOffset + 52 -le $File.Length) {
        $BurnHeader = Read-BinaryBytes -Stream $Stream -Offset ([long]$WixBurnSection.RawOffset) -Count 8
        if ([BitConverter]::ToUInt32($BurnHeader, 0) -eq 0x00F14300u -and [BitConverter]::ToUInt32($BurnHeader, 4) -eq 2u) {
          $HasConfirmedOuterContainer = $true
          if ($null -ne $ConfirmedOuterFamilies) { $null = $ConfirmedOuterFamilies.Add('Burn') }
        }
      }
      [pscustomobject]@{ Family = 'Burn'; Confidence = 'high'; MatchedMarkers = @('.wixburn PE section') }
    }

    # InstallShield 3 distributed a reusable setup32 engine without an embedded
    # package overlay. Exact version-resource identity is structural runtime
    # evidence and is narrower than an InstallShield text marker.
    $EffectiveVersionInfo = if ($null -ne $VersionInfo) { $VersionInfo } else { Get-InstallerFileVersionEvidence -File $File }
    if ($EffectiveVersionInfo.ProductName -ieq 'InstallShield' -and
      $EffectiveVersionInfo.FileDescription -ieq 'InstallShield Engine EXE' -and
      $EffectiveVersionInfo.CompanyName -match '(?i)^InstallShield Corporation' -and
      $EffectiveVersionInfo.ProductVersion -match '^3(?:\.|$)' -and
      $Seen.Add('InstallShield')) {
      [pscustomobject]@{ Family = 'InstallShield'; Confidence = 'high'; MatchedMarkers = @('InstallShield 3 setup32 PE version identity') }
    }

    $Resources = $ProbeContext.GetResources(16384)

    $InnoOffsetTableResource = $Resources | Where-Object { $_.TypeId -eq 10 -and $_.Id -eq 11111 } | Select-Object -First 1
    if ($InnoOffsetTableResource -and $Seen.Add('Inno Setup')) {
      # Short-circuit Tier 2 only when RCDATA/11111 starts with the documented
      # 12-byte Inno Setup loader offset-table identifier and a supported v1/v2 size.
      if ([long]$InnoOffsetTableResource.Size -ge 44 -and [long]$InnoOffsetTableResource.Offset + 16 -le $File.Length) {
        $InnoHeader = Read-BinaryBytes -Stream $Stream -Offset ([long]$InnoOffsetTableResource.Offset) -Count 16
        $InnoId = [byte[]]::new(12)
        [Array]::Copy($InnoHeader, 0, $InnoId, 0, 12)
        $InnoVersion = [BitConverter]::ToUInt32($InnoHeader, 12)
        $ExpectedInnoId = [byte[]](0x72, 0x44, 0x6C, 0x50, 0x74, 0x53, 0xCD, 0xE6, 0xD7, 0x7B, 0x0B, 0x2A)
        $HasValidSize = ($InnoVersion -eq 1u -and [long]$InnoOffsetTableResource.Size -ge 44) -or ($InnoVersion -eq 2u -and [long]$InnoOffsetTableResource.Size -ge 64)
        if ($HasValidSize -and (Test-BinarySequence -Left $InnoId -Right $ExpectedInnoId)) {
          $HasConfirmedOuterContainer = $true
          if ($null -ne $ConfirmedOuterFamilies) { $null = $ConfirmedOuterFamilies.Add('Inno Setup') }
        }
      }
      [pscustomobject]@{ Family = 'Inno Setup'; Confidence = 'high'; MatchedMarkers = @('RCDATA/11111 loader offset table') }
    }

    $PipelineProbedFamilies = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $Pipeline = Get-ActiveAnalysisPipeline
    $InvokePipelineStructuralPhase = {
      param([string]$TargetPhase, [ref]$ConfirmedOuter)
      if ($null -eq $Pipeline) { return }
      foreach ($Entry in $Pipeline.GetDescriptors($null)) {
        if (-not ($Entry.PSObject.Properties['StructuralProbe'] -and $Entry.StructuralProbe -is [scriptblock])) { continue }
        $EntryPhase = if ($Entry.PSObject.Properties['ProbePhase'] -and -not [string]::IsNullOrWhiteSpace([string]$Entry.ProbePhase)) {
          [string]$Entry.ProbePhase
        } else { 'Early' }
        if ($EntryPhase -cne $TargetPhase) { continue }
        if ($Entry.PSObject.Properties['DetectorName'] -and -not [string]::IsNullOrWhiteSpace([string]$Entry.DetectorName)) {
          $null = $PipelineProbedFamilies.Add([string]$Entry.DetectorName)
        }
        if ($Entry.PSObject.Properties['CandidateNames']) {
          foreach ($CName in @($Entry.CandidateNames)) {
            if (-not [string]::IsNullOrWhiteSpace([string]$CName)) { $null = $PipelineProbedFamilies.Add([string]$CName) }
          }
        }
        # Evaluate unwrapped PreFilter before invoking the lazy-wrapped StructuralProbe
        # so non-matching PEs never trigger demand-loading of heavy parser plugins.
        if ($Entry.PSObject.Properties['PreFilter'] -and $Entry.PreFilter -is [scriptblock]) {
          if (-not (& $Entry.PreFilter $File $Resources $Layout $ParserContexts $ProbeContext)) { continue }
        }
        $ProbeHit = & $Entry.StructuralProbe $File $Resources $Layout $ParserContexts $ProbeContext
        foreach ($Candidate in @($ProbeHit)) {
          if ($null -ne $Candidate -and $Candidate.Family) {
            if ($Candidate.Family -ceq 'Advanced Installer' -and
              $Candidate.PSObject.Properties['FormatInfo'] -and
              $Candidate.FormatInfo -and
              $Candidate.FormatInfo.IsAdvancedInstaller -and
              $Candidate.FormatInfo.IsSupported) {
              $ConfirmedOuter.Value = $true
              if ($null -ne $ConfirmedOuterFamilies) { $null = $ConfirmedOuterFamilies.Add('Advanced Installer') }
            } elseif ($Candidate.PSObject.Properties['IsExclusiveOuterContainer'] -and $Candidate.IsExclusiveOuterContainer) {
              $ConfirmedOuter.Value = $true
              if ($null -ne $ConfirmedOuterFamilies) { $null = $ConfirmedOuterFamilies.Add([string]$Candidate.Family) }
            }
            if ($Seen.Add([string]$Candidate.Family)) {
              $Candidate
            }
          }
        }
        if ($ConfirmedOuter.Value) { break }
      }
    }
    if (-not $HasConfirmedOuterContainer -and $null -ne $Pipeline) {
      & $InvokePipelineStructuralPhase 'Early' ([ref]$HasConfirmedOuterContainer)
    }

    # Zero Install and MicaSetup are managed .NET executables. Native PEs without
    # a CLR runtime header cannot belong to either family, so skip managed metadata reads.
    if (-not $HasConfirmedOuterContainer -and $HasClrHeader) {
      $ManagedConfig = try { Get-PEManagedResourceInfo -Stream $Stream -Layout $Layout -Name @('ZeroInstall.EmbeddedConfig.txt', 'ZeroInstall.config.ini', 'ZeroInstall.BootstrapConfig.ini') -MaximumResources 16384 -MaximumResourceBytes 1048576 -ErrorAction SilentlyContinue | Select-Object -First 1 } catch { $null }
      if ($ManagedConfig -and $Seen.Add('Zero Install')) {
        $HasConfirmedOuterContainer = $true
        if ($null -ne $ConfirmedOuterFamilies) { $null = $ConfirmedOuterFamilies.Add('Zero Install') }
        [pscustomobject]@{ Family = 'Zero Install'; Confidence = 'high'; MatchedMarkers = @("CLR ManifestResource $($ManagedConfig.Name)") }
      } elseif ((Test-AnalyzerFamilyCommandAvailable -Name 'Test-ZeroInstallInstaller') -and (Invoke-AnalyzerFamilyCommand -Name 'Test-ZeroInstallInstaller' -Arguments @{ Path = $File.FullName }) -and $Seen.Add('Zero Install')) {
        # The 2.11.0-2.11.5 bootstrapper predates customizable resources. Its
        # exact CLR type identity is the structural record used by the family probe.
        $HasConfirmedOuterContainer = $true
        if ($null -ne $ConfirmedOuterFamilies) { $null = $ConfirmedOuterFamilies.Add('Zero Install') }
        [pscustomobject]@{ Family = 'Zero Install'; Confidence = 'high'; MatchedMarkers = @('CLR type ZeroInstall.Bootstrap.BootstrapProcess') }
      }

      # MicaSetup detection requires both its managed host model and the WPF payload
      # stream. This rejects ordinary WPF applications and native Kachina installers.
      if (-not $HasConfirmedOuterContainer -and (Test-AnalyzerFamilyCommandAvailable -Name 'Test-MicaSetupInstaller') -and (Invoke-AnalyzerFamilyCommand -Name 'Test-MicaSetupInstaller' -Arguments @{ Path = $File.FullName }) -and $Seen.Add('MicaSetup')) {
        $HasConfirmedOuterContainer = $true
        if ($null -ne $ConfirmedOuterFamilies) { $null = $ConfirmedOuterFamilies.Add('MicaSetup') }
        [pscustomobject]@{ Family = 'MicaSetup'; Confidence = 'high'; MatchedMarkers = @('CLR MicaSetup configuration host + WPF resources/setups/publish.7z') }
      }
    }

    # dotNetInstaller requires CUSTOM/RES_CONFIGURATION; check already-read resources
    # inline before calling Get-Command so unrelated PEs do not load the lazy plugin.
    $HasDotNetInstallerResource = $false
    if (-not $HasConfirmedOuterContainer -and $null -ne $Resources) {
      foreach ($ResEntry in $Resources) {
        if ($ResEntry.TypeName -ceq 'CUSTOM' -and $ResEntry.Name -ceq 'RES_CONFIGURATION') {
          $HasDotNetInstallerResource = $true
          break
        }
      }
    }
    if (-not $HasConfirmedOuterContainer -and $HasDotNetInstallerResource -and (Test-AnalyzerFamilyCommandAvailable -Name 'Test-DotNetInstaller') -and (Invoke-AnalyzerFamilyCommand -Name 'Test-DotNetInstaller' -Arguments @{ Path = $File.FullName; Resource = $Resources }) -and $Seen.Add('dotNetInstaller')) {
      $HasConfirmedOuterContainer = $true
      if ($null -ne $ConfirmedOuterFamilies) { $null = $ConfirmedOuterFamilies.Add('dotNetInstaller') }
      [pscustomobject]@{ Family = 'dotNetInstaller'; Confidence = 'high'; MatchedMarkers = @('CUSTOM/RES_CONFIGURATION + configurations XML root') }
    }

    # Dell Update Package requires at least 32 bytes of overlay before any Authenticode certificate.
    $DellDetected = if ($HasConfirmedOuterContainer -or $PreCertOverlayBytes -lt 32 -or -not (Test-AnalyzerFamilyCommandAvailable -Name 'Test-DellUpdatePackage')) {
      $false
    } elseif ($null -ne $ParserContexts) {
      # Keep the complete validated container alive through the parser call. No
      # stream or mutable catalog is added to public family evidence or JSON.
      $DellContext = Invoke-AnalyzerFamilyCommand -Name 'Test-DellUpdatePackage' -Arguments @{ Path = $File.FullName; PassThru = $true }
      if ($DellContext) { $ParserContexts['Dell Update Package'] = $DellContext }
      $null -ne $DellContext
    } else { Invoke-AnalyzerFamilyCommand -Name 'Test-DellUpdatePackage' -Arguments @{ Path = $File.FullName } }
    if ($DellDetected -and $Seen.Add('Dell Update Package')) {
      $HasConfirmedOuterContainer = $true
      if ($null -ne $ConfirmedOuterFamilies) { $null = $ConfirmedOuterFamilies.Add('Dell Update Package') }
      [pscustomobject]@{ Family = 'Dell Update Package'; Confidence = 'high'; MatchedMarkers = @('DUPFramework PE identity + bounded ZIP/7z overlay + MUPDefinition') }
    }

    # Astrum detection validates a post-section footer/tiny-wrapper, protected configuration,
    # and complete payload catalog; PEs without an overlay cannot match.
    if (-not $HasConfirmedOuterContainer -and $HasOverlay -and (Test-AnalyzerFamilyCommandAvailable -Name 'Test-AstrumInstallWizard') -and (Invoke-AnalyzerFamilyCommand -Name 'Test-AstrumInstallWizard' -Arguments @{ Path = $File.FullName }) -and $Seen.Add('Astrum InstallWizard')) {
      $HasConfirmedOuterContainer = $true
      if ($null -ne $ConfirmedOuterFamilies) { $null = $ConfirmedOuterFamilies.Add('Astrum InstallWizard') }
      [pscustomobject]@{ Family = 'Astrum InstallWizard'; Confidence = 'high'; MatchedMarkers = @('Astrum 1.x/2.x footer + protected configuration + bounded payload catalog') }
    }

    # TigerSetup has a CRC-protected overlay footer and hashed metadata.
    if (-not $HasConfirmedOuterContainer -and $HasOverlay -and (Test-AnalyzerFamilyCommandAvailable -Name 'Test-TigerSetupInstaller') -and (Invoke-AnalyzerFamilyCommand -Name 'Test-TigerSetupInstaller' -Arguments @{ Path = $File.FullName }) -and $Seen.Add('TigerSetup')) {
      $HasConfirmedOuterContainer = $true
      if ($null -ne $ConfirmedOuterFamilies) { $null = $ConfirmedOuterFamilies.Add('TigerSetup') }
      [pscustomobject]@{ Family = 'TigerSetup'; Confidence = 'high'; MatchedMarkers = @('PE + TigerSetup generation-specific footer/layout + hashed metadata') }
    }

    # CreateInstall Gentee launcher requires a .gentee PE section (case-insensitive).
    $HasGenteeSection = $false
    if (-not $HasConfirmedOuterContainer -and $null -ne $Layout -and $null -ne $Layout.Sections) {
      foreach ($Sec in $Layout.Sections) {
        if ($Sec.Name -ieq '.gentee') { $HasGenteeSection = $true; break }
      }
    }
    if (-not $HasConfirmedOuterContainer -and $HasGenteeSection -and (Test-AnalyzerFamilyCommandAvailable -Name 'Test-CreateInstall') -and (Invoke-AnalyzerFamilyCommand -Name 'Test-CreateInstall' -Arguments @{ Path = $File.FullName }) -and $Seen.Add('CreateInstall')) {
      $HasConfirmedOuterContainer = $true
      if ($null -ne $ConfirmedOuterFamilies) { $null = $ConfirmedOuterFamilies.Add('CreateInstall') }
      [pscustomobject]@{ Family = 'CreateInstall'; Confidence = 'high'; MatchedMarkers = @('.gentee GE4 program + referenced MAINVAR table') }
    }

    $QtCookie = [byte[]](0xF8, 0x68, 0xD6, 0x99, 0x1C, 0x0A, 0x63, 0xC2)
    $TailLength = [Math]::Min($File.Length, 1048576L)
    if (-not $HasConfirmedOuterContainer -and $TailLength -gt 0 -and @(Find-BinaryPattern -Stream $Stream -Pattern $QtCookie -StartOffset ($File.Length - $TailLength) -Length $TailLength -Maximum 1 -Reverse).Count -gt 0 -and $Seen.Add('Qt Installer Framework')) {
      [pscustomobject]@{ Family = 'Qt Installer Framework'; Confidence = 'high'; MatchedMarkers = @('Qt IFW magic cookie') }
    }

    # Fast terminal check for Advanced Installer footers BEFORE calling Get-Command on the lazy plugin.
    $AdvancedInstallerRegistered = (Get-EnabledInstallerFamilyRegistry).ByName.ContainsKey('Advanced Installer')
    $AdvancedInstallerMagic = [Text.Encoding]::ASCII.GetBytes('ADVINSTSFX')
    $AdvancedInstallerTailHit = $false
    if (-not $HasConfirmedOuterContainer -and -not $PipelineProbedFamilies.Contains('Advanced Installer') -and $AdvancedInstallerRegistered -and $TailLength -gt 0) {
      $TailStart = $File.Length - $TailLength
      if (@(Find-BinaryPattern -Stream $Stream -Pattern $AdvancedInstallerMagic -StartOffset $TailStart -Length $TailLength -Maximum 1 -Reverse).Count -gt 0) {
        $AdvancedInstallerTailHit = $true
      } elseif ($CertOffset -gt 0) {
        $CertWindowStart = [Math]::Max(0L, $CertOffset - 1048576L)
        if ($CertWindowStart -lt $TailStart) {
          $CertWindowEnd = [Math]::Min($File.Length, $CertOffset + $AdvancedInstallerMagic.Length - 1L)
          $CertWindowLength = $CertWindowEnd - $CertWindowStart
          if ($CertWindowLength -ge $AdvancedInstallerMagic.Length -and
            @(Find-BinaryPattern -Stream $Stream -Pattern $AdvancedInstallerMagic -StartOffset $CertWindowStart -Length $CertWindowLength -Maximum 1 -Reverse).Count -gt 0) {
            $AdvancedInstallerTailHit = $true
          }
        }
      }
      if ($AdvancedInstallerTailHit -and (Test-AnalyzerFamilyCommandAvailable -Name 'Get-AdvancedInstallerFormatInfo')) {
        $FormatInfo = Invoke-AnalyzerFamilyCommand -Name 'Get-AdvancedInstallerFormatInfo' -Arguments @{ Path = $File.FullName; ErrorAction = 'SilentlyContinue' }
        if ($FormatInfo -and $FormatInfo.IsAdvancedInstaller -and $FormatInfo.IsSupported) {
          $HasConfirmedOuterContainer = $true
          if ($null -ne $ConfirmedOuterFamilies) { $null = $ConfirmedOuterFamilies.Add('Advanced Installer') }
          if ($Seen.Add('Advanced Installer')) {
            [pscustomobject]@{
              Family         = 'Advanced Installer'
              Confidence     = 'high'
              MatchedMarkers = @("$($FormatInfo.FormatProfileId): $($FormatInfo.FooterRoute) + $($FormatInfo.CatalogRoute)")
              FormatInfo     = $FormatInfo
            }
          }
        }
      }
    }

    # Only run heavy full-file/overlay scans when no validated exclusive outer
    # container was already established in Tier 1. Raw byte markers such as NSIS,
    # Qt cookie, or InstallBuilder project.xml never set HasConfirmedOuterContainer.
    if (-not $HasConfirmedOuterContainer) {
      # AKInstaller validates either the classic GZip catalog or the later footer,
      # protected password/configuration, bounded archive, and compiled catalog.
      # The direct-MSI route additionally requires AKInstallerMSI Summary
      # Information from the nested database.
      if ((Test-AnalyzerFamilyCommandAvailable -Name 'Test-AKInstaller') -and (Invoke-AnalyzerFamilyCommand -Name 'Test-AKInstaller' -Arguments @{ Path = $File.FullName; Stream = $Stream; Layout = $Layout }) -and $Seen.Add('AKInstaller')) {
        $HasConfirmedOuterContainer = $true
        if ($null -ne $ConfirmedOuterFamilies) { $null = $ConfirmedOuterFamilies.Add('AKInstaller') }
        [pscustomobject]@{ Family = 'AKInstaller'; Confidence = 'high'; MatchedMarkers = @('AKInstaller classic/legacy/modern footer and catalog or AKInstallerMSI nested database identity') }
      }

      # Pipeline overlay-phase structural probes (such as the Kachina pilot) run
      # at Kachina's precedence point after AKInstaller and before raw marker scans.
      if (-not $HasConfirmedOuterContainer -and $null -ne $Pipeline) {
        & $InvokePipelineStructuralPhase 'Overlay' ([ref]$HasConfirmedOuterContainer)
      }

      # Kachina is a native Tauri executable with a validated JSON-bearing TLV
      # stream in the PE overlay. Route it before generic heuristics when no active pipeline handled it.
      if (-not $HasConfirmedOuterContainer -and $HasOverlay -and -not $PipelineProbedFamilies.Contains('Kachina') -and (Test-AnalyzerFamilyCommandAvailable -Name 'Test-KachinaInstaller') -and (Invoke-AnalyzerFamilyCommand -Name 'Test-KachinaInstaller' -Arguments @{ Path = $File.FullName; Stream = $Stream; Layout = $Layout }) -and $Seen.Add('Kachina')) {
        $HasConfirmedOuterContainer = $true
        if ($null -ne $ConfirmedOuterFamilies) { $null = $ConfirmedOuterFamilies.Add('Kachina') }
        [pscustomobject]@{ Family = 'Kachina'; Confidence = 'high'; MatchedMarkers = @('PE overlay Kachina TLV stream + compiled configuration') }
      }

      if (-not $HasConfirmedOuterContainer) {
        # Combine the remaining marker scans (NSIS <= 64 MiB, fallback ADVINSTSFX,
        # and InstallBuilder project.xml) into one single-pass SIMD stream scan.
        $NsisSignature = [byte[]](0xEF, 0xBE, 0xAD, 0xDE) + [Text.Encoding]::ASCII.GetBytes('NullsoftInst')
        $InstallBuilderProjectMarker = [Text.Encoding]::ASCII.GetBytes('project.xml')
        $CheckAiFallback = $AdvancedInstallerRegistered -and -not $AdvancedInstallerTailHit
        $ScanPatterns = if ($CheckAiFallback) {
          [byte[][]]@($NsisSignature, $InstallBuilderProjectMarker, $AdvancedInstallerMagic)
        } else {
          [byte[][]]@($NsisSignature, $InstallBuilderProjectMarker)
        }
        $PatternHits = Find-FirstBinaryPattern -Stream $Stream -Pattern $ScanPatterns

        if ($PatternHits[0] -ge 0 -and $PatternHits[0] -le (67108864L - $NsisSignature.Length) -and $Seen.Add('NSIS/Nullsoft')) {
          [pscustomobject]@{ Family = 'NSIS/Nullsoft'; Confidence = 'high'; MatchedMarkers = @('DEADBEEF + NullsoftInst') }
        }

        if ($CheckAiFallback -and $PatternHits[2] -ge 0 -and (Test-AnalyzerFamilyCommandAvailable -Name 'Get-AdvancedInstallerFormatInfo')) {
          # ADVINSTSFX can occur in unrelated payload bytes. Classification requires the GPL parser to
          # validate the complete footer, catalog records, payload ranges, and selected format profile.
          $FormatInfo = Invoke-AnalyzerFamilyCommand -Name 'Get-AdvancedInstallerFormatInfo' -Arguments @{ Path = $File.FullName; ErrorAction = 'SilentlyContinue' }
          if ($FormatInfo -and $FormatInfo.IsAdvancedInstaller -and $FormatInfo.IsSupported -and $Seen.Add('Advanced Installer')) {
            if ($null -ne $ConfirmedOuterFamilies) { $null = $ConfirmedOuterFamilies.Add('Advanced Installer') }
            [pscustomobject]@{
              Family         = 'Advanced Installer'
              Confidence     = 'high'
              MatchedMarkers = @("$($FormatInfo.FormatProfileId): $($FormatInfo.FooterRoute) + $($FormatInfo.CatalogRoute)")
              FormatInfo     = $FormatInfo
            }
          }
        }

        if ($PatternHits[1] -ge 0 -and $Seen.Add('InstallBuilder')) {
          [pscustomobject]@{ Family = 'InstallBuilder'; Confidence = 'medium'; MatchedMarkers = @('embedded project.xml record') }
        }
      }
    }
  } finally {
    if ($OwnsProbeContext -and $ProbeContext) { $ProbeContext.Dispose() }
  }
}

function ConvertTo-InstallerFamilyEvidence {
  <#
  .SYNOPSIS
    Add provenance and validation state to an installer-family candidate.
  .PARAMETER Candidate
    Candidate produced by a structural detector or bounded text scan.
  .PARAMETER EvidenceKind
    Whether the candidate came from a structured binary check or a text heuristic.
  .PARAMETER IsOuterContainer
    Indicates that the structural marker identifies the outer installer container
    without requiring the metadata parser to complete successfully.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][psobject]$Candidate,
    [Parameter(Mandatory)][ValidateSet('Structural', 'Heuristic')][string]$EvidenceKind,
    [switch]$IsOuterContainer
  )

  [pscustomobject][ordered]@{
    Family           = [string]$Candidate.Family
    Confidence       = [string]$Candidate.Confidence
    EvidenceKind     = $EvidenceKind
    ValidationStatus = $IsOuterContainer ? 'ConfirmedStructure' : 'RoutingHint'
    IsOuterContainer = $IsOuterContainer.IsPresent
    MatchedMarkers   = @($Candidate.MatchedMarkers)
  }
}

function Get-InstallerParserNameForFamily {
  <#
  .SYNOPSIS
    Map analyzer family aliases to the parser result that validates them.
  .PARAMETER Family
    Candidate family name emitted by a structural or heuristic detector.
  #>
  [OutputType([string])]
  param ([Parameter(Mandatory)][string]$Family)

  switch ($Family) {
    'Inno Setup' { 'Inno' }
    'NSIS/Nullsoft' { 'NSIS' }
    { $_ -cin @('Squirrel', 'Velopack') } { 'Squirrel/Velopack' }
    default { $Family }
  }
}

function Resolve-InstallerFamilyEvidence {
  <#
  .SYNOPSIS
    Separate confirmed installer families from rejected and unvalidated routes.
  .PARAMETER Candidates
    Annotated structural and heuristic candidates used to route parsers.
  .PARAMETER ParserResults
    Parser invocation results produced for those candidates.
  .OUTPUTS
    One object containing DetectedFamilies, RoutingHints, and RejectedCandidates.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Candidates,
    [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$ParserResults
  )

  $Detected = [Collections.Generic.List[object]]::new()
  $Rejected = [Collections.Generic.List[object]]::new()
  $ConfirmedParserNames = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)

  foreach ($Candidate in $Candidates) {
    $ParserName = Get-InstallerParserNameForFamily -Family $Candidate.Family
    $MatchingRuns = @($ParserResults | Where-Object { $_.Name -ceq $ParserName })
    $SuccessfulRun = $MatchingRuns | Where-Object { $_.Success -and $_.Result } | Select-Object -First 1

    if ($SuccessfulRun) {
      # A parser success validates the family even when the initial route came
      # from a weak marker such as .ciq, RELEASES, or Update.exe.
      $null = $ConfirmedParserNames.Add($ParserName)
      $ResultFamilyProperty = $SuccessfulRun.Result.PSObject.Properties['Family']
      $ResultFamily = if ($null -ne $ResultFamilyProperty -and -not [string]::IsNullOrWhiteSpace([string]$ResultFamilyProperty.Value)) {
        [string]$ResultFamilyProperty.Value
      } else {
        [string]$Candidate.Family
      }
      $ResultConfidenceProperty = $SuccessfulRun.Result.PSObject.Properties['Confidence']
      $Detected.Add([pscustomobject][ordered]@{
          Family           = $ResultFamily
          Confidence       = $null -eq $ResultConfidenceProperty ? 'high' : [string]$ResultConfidenceProperty.Value
          EvidenceKind     = 'Parser'
          ValidationStatus = 'ConfirmedParser'
          IsOuterContainer = $true
          ParserName       = $ParserName
          MatchedMarkers   = @($Candidate.MatchedMarkers)
        })
      continue
    }

    # Some signatures, such as a .wixburn section or the Advanced Installer
    # footer, identify the outer container independently from metadata decoding.
    if ($Candidate.IsOuterContainer) {
      $Detected.Add($Candidate)
    }

    $FailedRun = $MatchingRuns | Where-Object { $_.Success -eq $false -and @($_.Diagnostics).Count } | Select-Object -First 1
    if ($FailedRun) {
      $FailureDiagnostics = if ($Candidate.IsOuterContainer) {
        foreach ($Diagnostic in @($FailedRun.Diagnostics)) {
          $OriginalId = [string]$Diagnostic.Id
          New-InstallerDiagnostic `
            -Id "InstallerDetection.$(($Candidate.Family -replace '[^A-Za-z0-9]+', '.').Trim('.')).ConfirmedParserFailure" `
            -Source $ParserName `
            -Message ([string]$Diagnostic.Message) `
            -Kind Incomplete `
            -Areas Detection, Metadata `
            -AffectedFields InstallerType `
            -Evidence ([ordered]@{
              Family               = [string]$Candidate.Family
              Confidence           = [string]$Candidate.Confidence
              EvidenceKind         = [string]$Candidate.EvidenceKind
              MatchedMarkers       = [string[]]@($Candidate.MatchedMarkers)
              OriginalDiagnosticId = $OriginalId
            })
        }
      } else {
        [object[]]@($FailedRun.Diagnostics)
      }
      $Rejected.Add([pscustomobject][ordered]@{
          Family           = [string]$Candidate.Family
          Confidence       = [string]$Candidate.Confidence
          EvidenceKind     = [string]$Candidate.EvidenceKind
          ValidationStatus = 'RejectedByParser'
          IsOuterContainer = [bool]$Candidate.IsOuterContainer
          ParserName       = $ParserName
          MatchedMarkers   = @($Candidate.MatchedMarkers)
          Diagnostics      = [object[]]@($FailureDiagnostics)
        })
    }
  }

  # A parser can occasionally be invoked without an equivalent candidate alias.
  # Preserve its successful structured result as confirmed family evidence.
  foreach ($ParserResult in @($ParserResults | Where-Object { $_.Success -and $_.Result })) {
    $ResultFamilyProperty = $ParserResult.Result.PSObject.Properties['Family']
    if ($null -eq $ResultFamilyProperty -or [string]::IsNullOrWhiteSpace([string]$ResultFamilyProperty.Value)) { continue }
    $Family = [string]$ResultFamilyProperty.Value
    if ($Detected | Where-Object { $_.Family -ceq $Family } | Select-Object -First 1) { continue }
    $null = $ConfirmedParserNames.Add([string]$ParserResult.Name)
    $ResultConfidenceProperty = $ParserResult.Result.PSObject.Properties['Confidence']
    $Detected.Add([pscustomobject][ordered]@{
        Family           = $Family
        Confidence       = $null -eq $ResultConfidenceProperty ? 'high' : [string]$ResultConfidenceProperty.Value
        EvidenceKind     = 'Parser'
        ValidationStatus = 'ConfirmedParser'
        IsOuterContainer = $true
        ParserName       = [string]$ParserResult.Name
        MatchedMarkers   = @()
      })
  }

  $DetectedFamilies = @($Detected | Group-Object Family | ForEach-Object {
      $_.Group | Sort-Object { if ($_.ValidationStatus -ceq 'ConfirmedParser') { 0 } else { 1 } } | Select-Object -First 1
    })
  $RoutingHints = @($Candidates | Where-Object {
      -not $_.IsOuterContainer -and -not $ConfirmedParserNames.Contains((Get-InstallerParserNameForFamily -Family $_.Family))
    } | Group-Object Family | ForEach-Object {
      $_.Group | Sort-Object { if ($_.Confidence -ceq 'high') { 0 } elseif ($_.Confidence -ceq 'medium') { 1 } else { 2 } } | Select-Object -First 1
    })

  [pscustomobject]@{
    DetectedFamilies   = $DetectedFamilies
    RoutingHints       = $RoutingHints
    RejectedCandidates = @($Rejected)
  }
}

function Get-InstallerWrapperDiagnostic {
  <#
  .SYNOPSIS
    Detect NSIS/Inno wrapper evidence from bounded string windows
  .PARAMETER File
    The installer file
  .PARAMETER Budget
    The scan byte budget
  .PARAMETER ParserRuns
    The parser result records for the installer
  #>
  [OutputType([pscustomobject[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The installer file')]
    [System.IO.FileInfo]$File,

    [Parameter(Mandatory, HelpMessage = 'The scan byte budget')]
    [int64]$Budget,

    [Parameter(Mandatory, HelpMessage = 'The parser result records for the installer')]
    [AllowEmptyCollection()][object[]]$ParserRuns,

    [Parameter(HelpMessage = 'A previously collected bounded string scan')]
    [AllowEmptyString()][string]$Text,

    [AllowNull()][System.IO.Stream]$Stream
  )

  $OuterInstallers = @($ParserRuns | Where-Object {
      $_.Success -and ($_.Name -eq 'NSIS' -or $_.Name -eq 'Inno')
    })
  if ($OuterInstallers.Count -eq 0) { return }

  $MsiMarkerList = @(
    '.msi',
    '.msp',
    '.msu',
    'msiexec',
    'Windows Installer',
    'WindowsInstaller',
    'ProductCode',
    'UpgradeCode',
    'MsiPackage'
  )
  $NestedExeMarkerList = @(
    'setup.exe',
    'installer.exe',
    'install.exe',
    'bootstrapper.exe'
  )
  $LaunchMarkerList = @(
    'ExecWait',
    'ShellExec',
    'nsExec::Exec',
    '$PLUGINSDIR',
    '{tmp}',
    '[Run]',
    'Filename:',
    'runascurrentuser'
  )

  if (-not $PSBoundParameters.ContainsKey('Text') -and (Get-Command -Name 'Find-InstallerStringWindowPattern' -CommandType Function, Alias -ErrorAction Ignore)) {
    $AllWrapperMarkers = [string[]]@($MsiMarkerList + $NestedExeMarkerList + $LaunchMarkerList)
    $WrapperHits = if ($null -ne $Stream) {
      Find-InstallerStringWindowPattern -Stream $Stream -Budget $Budget -Pattern $AllWrapperMarkers
    } else {
      Find-InstallerStringWindowPattern -Path $File.FullName -Budget $Budget -Pattern $AllWrapperMarkers
    }
    $HitSet = [Collections.Generic.HashSet[int]]::new([int[]]$WrapperHits)
    $MsiEnd = $MsiMarkerList.Count
    $NestedEnd = $MsiEnd + $NestedExeMarkerList.Count
    $MsiPayloadMarkers = @(for ($i = 0; $i -lt $MsiEnd; $i++) { if ($HitSet.Contains($i)) { $AllWrapperMarkers[$i] } })
    $NestedExeMarkers = @(for ($i = $MsiEnd; $i -lt $NestedEnd; $i++) { if ($HitSet.Contains($i)) { $AllWrapperMarkers[$i] } })
    $LaunchMarkers = @(for ($i = $NestedEnd; $i -lt $AllWrapperMarkers.Count; $i++) { if ($HitSet.Contains($i)) { $AllWrapperMarkers[$i] } })
  } else {
    if (-not $PSBoundParameters.ContainsKey('Text')) { $Text = Read-InstallerStringWindows -File $File -Budget $Budget }
    $MsiPayloadMarkers = Test-InstallerTextPattern -Text $Text -Patterns $MsiMarkerList
    $NestedExeMarkers = Test-InstallerTextPattern -Text $Text -Patterns $NestedExeMarkerList
    $LaunchMarkers = Test-InstallerTextPattern -Text $Text -Patterns $LaunchMarkerList
  }

  foreach ($OuterInstaller in $OuterInstallers) {
    $Metadata = $OuterInstaller.Result.Metadata
    $ParserExtractedFiles = @()
    $ParserExecutedPayloads = @()
    $ParserWarnings = @()
    $ParserWritesAppsAndFeaturesEntry = $null

    if ($Metadata) {
      if ($Metadata.PSObject.Properties.Name -contains 'ExtractedFiles') { $ParserExtractedFiles = @($Metadata.ExtractedFiles) }
      if ($Metadata.PSObject.Properties.Name -contains 'ExecutedPayloads') { $ParserExecutedPayloads = @($Metadata.ExecutedPayloads) }
      if ($Metadata.PSObject.Properties.Name -contains 'Diagnostics') { $ParserWarnings = @($Metadata.Diagnostics) }
      if ($Metadata.PSObject.Properties.Name -contains 'WritesAppsAndFeaturesEntry') { $ParserWritesAppsAndFeaturesEntry = [bool]$Metadata.WritesAppsAndFeaturesEntry }
    }

    $ParserPayloadStrings = @(
      @($ParserExtractedFiles)
      @($ParserExecutedPayloads | ForEach-Object { "$($_.Command) $($_.Parameters)" })
    ) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    $ParserMsiPayloadMarkers = @($ParserPayloadStrings | Where-Object { $_ -match '(?i)\.(msi|msp|msu)(\s|$)|msiexec|WindowsInstaller' })
    $ParserNestedExeMarkers = @($ParserPayloadStrings | Where-Object { $_ -match '(?i)(^|[\\/])(setup|install|installer|bootstrapper)\.exe(\s|$)|\b(setup|install|installer|bootstrapper)\.exe(\s|$)' })
    $ParserLaunchMarkers = @($ParserExecutedPayloads | Where-Object { -not [string]::IsNullOrWhiteSpace($_.Command) })
    $HasParserWrapperEvidence = ($ParserMsiPayloadMarkers.Count + $ParserNestedExeMarkers.Count + $ParserLaunchMarkers.Count + $ParserWarnings.Count) -gt 0

    if (($MsiPayloadMarkers.Count + $NestedExeMarkers.Count + $ParserMsiPayloadMarkers.Count + $ParserNestedExeMarkers.Count) -eq 0 -and -not ($ParserWritesAppsAndFeaturesEntry -eq $false -and $HasParserWrapperEvidence)) { continue }

    $Confidence = if ($ParserWarnings.Count -gt 0 -or $ParserWritesAppsAndFeaturesEntry -eq $false -or $ParserLaunchMarkers.Count -gt 0 -or $LaunchMarkers.Count -gt 0 -or ($MsiPayloadMarkers.Count + $ParserMsiPayloadMarkers.Count) -gt 1) { 'medium' } else { 'low' }
    $Evidence = [pscustomobject][ordered]@{
      AppliesTo                 = $OuterInstaller.Name
      Confidence                = $Confidence
      MsiOrWindowsInstallerTags = [string[]]$MsiPayloadMarkers
      NestedExeTags             = [string[]]$NestedExeMarkers
      LaunchTags                = [string[]]$LaunchMarkers
      ParserEvidence            = [pscustomobject][ordered]@{
        WritesAppsAndFeaturesEntry = $ParserWritesAppsAndFeaturesEntry
        ExtractedPayloads          = @($ParserExtractedFiles)
        ExecutedPayloads           = @($ParserExecutedPayloads)
        MsiOrWindowsInstallerTags  = @($ParserMsiPayloadMarkers)
        NestedExeTags              = @($ParserNestedExeMarkers)
        Diagnostics                = [object[]]@($ParserWarnings)
      }
      RequiredAction            = 'Inspect the nested payload or install in a VM and compare visible ARP entries excluding SystemComponent=1. Use the nested MSI/WiX/custom installer metadata when that payload writes Apps & Features.'
    }
    New-InstallerDiagnostic -Id "InstallerWrapper.$($OuterInstaller.Name -replace '[^A-Za-z0-9]+', '.').NestedPayload" -Source 'InstallerAnalyzer' -Message 'This NSIS/Inno installer may be a wrapper around a nested installer. Do not assume the outer installer writes the visible ARP entry.' -Kind Risk -Areas Metadata, Installability -AffectedFields ProductCode, AppsAndFeaturesEntries -Evidence $Evidence
  }
}

function Invoke-InstallerMsiAnalysis {
  <#
  .SYNOPSIS
    Analyze a direct MSI installer
  .PARAMETER InstallerPath
    The installer path
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The installer path')]
    [string]$InstallerPath
  )

  $AnalyzerInstallerPath = $InstallerPath
  $MsiInfo = Invoke-AnalyzerFamilyCommand -Name 'Get-MsiInstallerInfo' -Arguments @{ Path = $AnalyzerInstallerPath }
  $AllUsers = $MsiInfo.AllUsers
  # WinGet distinguishes MSI databases authored by WiX from other MSI packages.
  # Preserve that distinction only when the structured table classifier proves it;
  # an unknown builder remains the schema-valid generic MSI type.
  $ManifestInstallerType = $MsiInfo.InstallerBuilder -ceq 'WiX' ? 'wix' : 'msi'
  $ScopeRecommendation = if ($AllUsers -eq '1') {
    [pscustomobject]@{ Scope = 'machine'; Reason = 'MSI Property table contains ALLUSERS=1' }
  } elseif ([string]::IsNullOrWhiteSpace($AllUsers)) {
    [pscustomobject]@{ Scope = $null; Reason = 'MSI Property table does not contain ALLUSERS; omit Scope because ARP is still written under HKLM' }
  } else {
    [pscustomobject]@{ Scope = $null; Reason = "MSI Property table contains ALLUSERS=$AllUsers; verify package-specific scope before declaring Scope" }
  }

  [pscustomobject]@{
    Family                       = 'MSI'
    Confidence                   = 'high'
    InstallerType                = $ManifestInstallerType
    InstallerBuilder             = $MsiInfo.InstallerBuilder
    InstallerBuilderSource       = $MsiInfo.InstallerBuilderSource
    ProductVersion               = $MsiInfo.DisplayVersion
    ProductName                  = $MsiInfo.DisplayName
    Publisher                    = $MsiInfo.Publisher
    ProductCode                  = $MsiInfo.ProductCode
    UpgradeCode                  = $MsiInfo.UpgradeCode
    PackageArchitecture          = $MsiInfo.PackageArchitecture
    SupportedArchitectures       = $MsiInfo.SupportedArchitectures
    DefaultInstallLocation       = $MsiInfo.DefaultInstallLocation
    InstallLocationSwitch        = $MsiInfo.InstallLocationSwitch
    AppsAndFeaturesInstallerType = $MsiInfo.AppsAndFeaturesInstallerType
    AppsAndFeaturesProductCode   = $MsiInfo.AppsAndFeaturesProductCode
    WritesAppsAndFeaturesEntry   = $MsiInfo.WritesAppsAndFeaturesEntry
    ArpProfile                   = $MsiInfo.ArpProfile
    Protocols                    = $MsiInfo.Protocols
    FileExtensions               = $MsiInfo.FileExtensions
    RegistryAssociationInfo      = $MsiInfo.RegistryAssociationInfo
    AllUsers                     = $AllUsers
    Scope                        = $ScopeRecommendation.Scope
    ScopeRecommendation          = $ScopeRecommendation
    Diagnostics                  = [object[]]@($MsiInfo.Diagnostics)
  }
}

function Invoke-InstallerMsixAnalysis {
  <#
  .SYNOPSIS
    Analyze an MSIX/AppX-family installer
  .PARAMETER InstallerPath
    The installer path
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The installer path')]
    [string]$InstallerPath
  )

  $AnalyzerInstallerPath = $InstallerPath
  $PackageTypeInfo = Invoke-AnalyzerFamilyCommand -Name 'Get-MSIXPackageTypeInfo' -Arguments @{ Path = $InstallerPath }
  $Manifests = @(Invoke-AnalyzerFamilyCommand -Name 'Get-MSIXManifestXmlList' -Arguments @{ Path = $InstallerPath; ErrorAction = 'SilentlyContinue' })
  $Identity = @($Manifests | ForEach-Object { $_.Package.Identity } | Where-Object { $_ } | Select-Object -First 1)[0]
  $SignatureEvidence = Get-InstallerPackageSignatureEvidence -Path $InstallerPath
  $PackageDependencies = foreach ($Manifest in $Manifests) {
    foreach ($Element in $Manifest.GetElementsByTagName('PackageDependency')) {
      [pscustomobject]@{
        PackageIdentifier = [string]$Element.Name
        MinimumVersion    = [string]$Element.MinVersion
        Publisher         = [string]$Element.Publisher
      }
    }
  }
  $DependencyInfo = Invoke-AnalyzerFamilyCommand -Name 'ConvertTo-MSIXManifestDependencyInfo' -Arguments @{ PackageDependencies = @($PackageDependencies) }
  $AssociationInfo = Invoke-AnalyzerFamilyCommand -Name 'ConvertTo-MSIXManifestAssociationInfo' -Arguments @{ Manifest = $Manifests }
  $TargetDeviceFamilies = foreach ($Manifest in $Manifests) {
    foreach ($Element in $Manifest.GetElementsByTagName('TargetDeviceFamily')) {
      [pscustomobject]@{ Name = [string]$Element.Name; MinVersion = [string]$Element.MinVersion }
    }
  }
  $SupportedTargetDeviceFamilies = @($TargetDeviceFamilies | Where-Object { $_.Name -cin @('Windows.Desktop', 'Windows.Universal') })
  $MinimumOSVersion = ($SupportedTargetDeviceFamilies | Where-Object { -not [string]::IsNullOrWhiteSpace($_.MinVersion) } | Sort-Object -Property { [System.Version]$_.MinVersion } | Select-Object -First 1).MinVersion
  $Capabilities = foreach ($Manifest in $Manifests) {
    foreach ($Element in $Manifest.GetElementsByTagName('*')) {
      if ($Element.LocalName -in @('Capability', 'DeviceCapability') -and $Element.Prefix -cne 'rescap' -and $Element.Name) { [string]$Element.Name }
    }
  }
  $RestrictedCapabilities = foreach ($Manifest in $Manifests) {
    foreach ($Element in $Manifest.GetElementsByTagName('*')) {
      if ($Element.LocalName -ceq 'Capability' -and $Element.Prefix -ceq 'rescap' -and $Element.Name) { [string]$Element.Name }
    }
  }

  [pscustomobject]@{
    Family                     = 'MSIX/AppX'
    Confidence                 = 'high'
    InstallerType              = $PackageTypeInfo.InstallerType
    PackageKind                = $PackageTypeInfo.PackageKind
    InstallerTypeEvidence      = $PackageTypeInfo.Evidence
    InstallerTypeAmbiguous     = $PackageTypeInfo.IsAmbiguous
    ProductVersion             = if ($Identity) { $Identity.Version } else { Invoke-AnalyzerFamilyCommand -Name 'Read-ProductVersionFromMSIX' -Arguments @{ Path = $AnalyzerInstallerPath; ErrorAction = 'SilentlyContinue' } }
    PackageFamilyName          = if ($Identity) { "$($Identity.Name)_$(Invoke-AnalyzerFamilyCommand -Name 'Get-MSIXPublisherHash' -Arguments @{ PublisherName = $Identity.Publisher })" } else { Invoke-AnalyzerFamilyCommand -Name 'Read-FamilyNameFromMSIX' -Arguments @{ Path = $AnalyzerInstallerPath; ErrorAction = 'SilentlyContinue' } }
    Architecture               = if ($Identity) { [string]$Identity.ProcessorArchitecture } else { $null }
    Platform                   = @($SupportedTargetDeviceFamilies | Select-Object -ExpandProperty Name -Unique)
    MinimumOSVersion           = $MinimumOSVersion
    Capabilities               = @($Capabilities | Sort-Object -Unique)
    RestrictedCapabilities     = @($RestrictedCapabilities | Sort-Object -Unique)
    Dependencies               = $DependencyInfo.Dependencies
    UnknownPackageDependencies = $DependencyInfo.UnknownPackageDependencies
    Diagnostics                = @(ConvertTo-InstallerDiagnostic -InputObject @(@($PackageTypeInfo.Diagnostics + $DependencyInfo.Diagnostics + $AssociationInfo.Diagnostics)) -Source 'InstallerAnalyzer' -Kind Incomplete -Areas Metadata)
    ArpProfile                 = New-InstallerArpProfile -State 'None' -IdentityMode 'Unknown' -OwnerKind 'Product' -Source 'MSIX'
    Protocols                  = $AssociationInfo.Protocols
    FileExtensions             = $AssociationInfo.FileExtensions
    RegistryAssociationInfo    = $AssociationInfo
    SignatureSha256            = $SignatureEvidence.SignatureSha256
    SignatureEvidence          = $SignatureEvidence
    Rejected                   = -not $SignatureEvidence.IsTrusted
    RejectionReason            = $SignatureEvidence.RequiredAction
  }
}

function Get-InstallerArchiveEntryDirectoryName {
  <#
  .SYNOPSIS
    Get a normalized ZIP entry directory name
  .PARAMETER EntryName
    The ZIP entry full name
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The ZIP entry full name')]
    [string]$EntryName
  )

  $Normalized = $EntryName -replace '\\', '/'
  $LastSlash = $Normalized.LastIndexOf('/')
  if ($LastSlash -lt 0) { return '' }
  $Normalized.Substring(0, $LastSlash)
}

function Get-InstallerArchiveEntryFileName {
  <#
  .SYNOPSIS
    Get a normalized ZIP entry file name
  .PARAMETER EntryName
    The ZIP entry full name
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The ZIP entry full name')]
    [string]$EntryName
  )

  $Normalized = $EntryName -replace '\\', '/'
  $LastSlash = $Normalized.LastIndexOf('/')
  if ($LastSlash -lt 0) { return $Normalized }
  $Normalized.Substring($LastSlash + 1)
}

function Copy-InstallerArchiveEntryToFile {
  <#
  .SYNOPSIS
    Copy a ZIP entry to a local file without executing it
  .PARAMETER Entry
    The ZIP entry to copy
  .PARAMETER DestinationPath
    The destination file path
  #>
  param (
    [Parameter(Mandatory, HelpMessage = 'The ZIP entry to copy')]
    [psobject]$Entry,

    [Parameter(Mandatory, HelpMessage = 'The destination file path')]
    [string]$DestinationPath
  )

  $null = Export-InstallerArchiveEntry -Entry $Entry -DestinationPath $DestinationPath -MaximumBytes 104857600
}

function Get-InstallerPortableArchiveCandidate {
  <#
  .SYNOPSIS
    Select bounded portable PE candidates from ZIP entries
  .PARAMETER Entries
    ZIP entries
  #>
  [OutputType([pscustomobject[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'ZIP entries')]
    [psobject[]]$Entries
  )

  $RuntimeConfigKeys = @{}
  $ExeCandidateKeys = @{}
  foreach ($Entry in $Entries) {
    $FileName = Get-InstallerArchiveEntryFileName -EntryName $Entry.FullName
    $DirectoryName = Get-InstallerArchiveEntryDirectoryName -EntryName $Entry.FullName
    $BaseName = [System.IO.Path]::GetFileNameWithoutExtension($FileName)
    if ($FileName -match '(?i)\.exe$' -and $FileName -notmatch '(?i)(setup|install|uninstall|update|maintenancetool)') {
      $ExeCandidateKeys["$($DirectoryName.ToLowerInvariant())/$($BaseName.ToLowerInvariant())"] = $true
    }
    if ($FileName -notmatch '(?i)\.runtimeconfig\.json$') { continue }
    $BaseName = $FileName -replace '(?i)\.runtimeconfig\.json$', ''
    $RuntimeConfigKeys["$($DirectoryName.ToLowerInvariant())/$($BaseName.ToLowerInvariant())"] = $true
  }

  $CandidateRecords = foreach ($Entry in $Entries) {
    if ($Entry.Length -le 0 -or $Entry.Length -gt 104857600) { continue }
    $FileName = Get-InstallerArchiveEntryFileName -EntryName $Entry.FullName
    $DirectoryName = Get-InstallerArchiveEntryDirectoryName -EntryName $Entry.FullName
    $BaseName = [System.IO.Path]::GetFileNameWithoutExtension($FileName)
    $CandidateKey = "$($DirectoryName.ToLowerInvariant())/$($BaseName.ToLowerInvariant())"
    $HasRuntimeConfig = $RuntimeConfigKeys.ContainsKey($CandidateKey)
    $IsRuntimeHelper = $FileName -match '(?i)^(createdump|singlefilehost|apphost|dotnet)\.exe$'

    if ($FileName -match '(?i)\.exe$' -and $FileName -notmatch '(?i)(setup|install|uninstall|update|maintenancetool)') {
      [pscustomobject]@{
        Entry            = $Entry
        HasRuntimeConfig = $HasRuntimeConfig
        IsExe            = $true
        IsRuntimeHelper  = $IsRuntimeHelper
      }
      continue
    }

    if ($FileName -match '(?i)\.dll$') {
      if ($RuntimeConfigKeys.ContainsKey($CandidateKey) -and -not $ExeCandidateKeys.ContainsKey($CandidateKey)) {
        [pscustomobject]@{
          Entry            = $Entry
          HasRuntimeConfig = $true
          IsExe            = $false
          IsRuntimeHelper  = $false
        }
      }
    }
  }

  if (@($CandidateRecords | Where-Object { -not $_.IsRuntimeHelper }).Count -gt 0) {
    $CandidateRecords = @($CandidateRecords | Where-Object { -not $_.IsRuntimeHelper })
  }

  $SeenCandidates = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
  foreach ($Record in @($CandidateRecords | Sort-Object -Property @{ Expression = { if ($_.HasRuntimeConfig) { 0 } else { 1 } } }, @{ Expression = { if ($_.IsRuntimeHelper) { 1 } else { 0 } } }, @{ Expression = { if ($_.IsExe) { 0 } else { 1 } } }, @{ Expression = { $_.Entry.FullName } })) {
    if ($SeenCandidates.Add($Record.Entry.FullName)) {
      $Record.Entry
    }
  }
}

function Get-InstallerPortableArchiveRelatedEntry {
  <#
  .SYNOPSIS
    Select same-directory sidecars and DLLs for a ZIP portable PE candidate
  .PARAMETER Entries
    ZIP entries
  .PARAMETER Candidate
    The portable candidate entry
  #>
  [OutputType([pscustomobject[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'ZIP entries')]
    [psobject[]]$Entries,

    [Parameter(Mandatory, HelpMessage = 'The portable candidate entry')]
    [psobject]$Candidate
  )

  $CandidateDirectoryName = Get-InstallerArchiveEntryDirectoryName -EntryName $Candidate.FullName
  $CandidateFileName = Get-InstallerArchiveEntryFileName -EntryName $Candidate.FullName
  $CandidateBaseName = [System.IO.Path]::GetFileNameWithoutExtension($CandidateFileName)
  $ExactSidecarNames = @(
    "$CandidateBaseName.runtimeconfig.json",
    "$CandidateBaseName.deps.json",
    "$CandidateBaseName.dll",
    "$CandidateBaseName.exe"
  ) | ForEach-Object -Process { $_.ToLowerInvariant() }
  $BundledRuntimeNames = @('hostfxr.dll', 'hostpolicy.dll', 'coreclr.dll', 'System.Private.CoreLib.dll') | ForEach-Object -Process { $_.ToLowerInvariant() }

  $RelatedEntryRecords = foreach ($Entry in $Entries) {
    if ($Entry.FullName -eq $Candidate.FullName) { continue }
    if ($Entry.Length -le 0 -or $Entry.Length -gt 104857600) { continue }
    if ((Get-InstallerArchiveEntryDirectoryName -EntryName $Entry.FullName) -ne $CandidateDirectoryName) { continue }

    $FileName = Get-InstallerArchiveEntryFileName -EntryName $Entry.FullName
    $LowerFileName = $FileName.ToLowerInvariant()
    $Priority = if ($LowerFileName -in $ExactSidecarNames) {
      0
    } elseif ($LowerFileName -in $BundledRuntimeNames) {
      1
    } elseif ($LowerFileName -match '\.dll$') {
      2
    } else {
      $null
    }
    if ($null -ne $Priority) {
      [pscustomobject]@{
        Entry    = $Entry
        Priority = $Priority
      }
    }
  }

  $SeenRelatedEntries = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
  $RelatedEntries = [System.Collections.Generic.List[psobject]]::new()
  foreach ($Record in @($RelatedEntryRecords | Sort-Object -Property Priority, @{ Expression = { $_.Entry.FullName } })) {
    if ($SeenRelatedEntries.Add($Record.Entry.FullName)) {
      $RelatedEntries.Add($Record.Entry)
    }
    if ($RelatedEntries.Count -ge 50) { break }
  }

  @($RelatedEntries)
}

function Invoke-InstallerZipAnalysis {
  <#
  .SYNOPSIS
    Analyze a ZIP/archive installer
  .PARAMETER InstallerPath
    The installer path
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The installer path')]
    [string]$InstallerPath
  )

  $Archive = Get-InstallerArchive -Path $InstallerPath
  try {
    $Entries = @(Get-InstallerArchiveEntry -Archive $Archive)
    $NestedInstallers = @($Entries | Where-Object { $_.FullName -match '\.(exe|msi|msix|appx|appxbundle|msixbundle)$' })
    $PortableCandidates = @(Get-InstallerPortableArchiveCandidate -Entries $Entries)
    $PortableCandidateEvidence = [System.Collections.Generic.List[psobject]]::new()
    $TempFolder = $null

    try {
      foreach ($Candidate in @($PortableCandidates | Select-Object -First 10)) {
        if ($Candidate.Length -le 0 -or $Candidate.Length -gt 104857600) { continue }

        $ArchiveEntry = $Candidate
        if (-not $ArchiveEntry) { continue }
        if (-not $TempFolder) { $TempFolder = New-TempFolder }

        $CandidateFolder = Join-Path -Path $TempFolder -ChildPath "Candidate$($PortableCandidateEvidence.Count)"
        $null = New-Item -Path $CandidateFolder -ItemType Directory -Force
        try {
          $CandidateFileName = ([System.IO.Path]::GetFileName($Candidate.FullName) -replace '[^\w.\-]', '_')
          if ([string]::IsNullOrWhiteSpace($CandidateFileName)) { $CandidateFileName = "PortableCandidate$($PortableCandidateEvidence.Count).exe" }
          $CandidatePath = Join-Path -Path $CandidateFolder -ChildPath $CandidateFileName
          Copy-InstallerArchiveEntryToFile -Entry $ArchiveEntry -DestinationPath $CandidatePath

          $RelatedPaths = [System.Collections.Generic.List[string]]::new()
          foreach ($RelatedEntry in @(Get-InstallerPortableArchiveRelatedEntry -Entries $Entries -Candidate $Candidate)) {
            $RelatedArchiveEntry = $RelatedEntry
            if (-not $RelatedArchiveEntry) { continue }
            $RelatedFileName = (Get-InstallerArchiveEntryFileName -EntryName $RelatedEntry.FullName) -replace '[^\w.\-]', '_'
            if ([string]::IsNullOrWhiteSpace($RelatedFileName)) { continue }
            $RelatedPath = Join-Path -Path $CandidateFolder -ChildPath $RelatedFileName
            Copy-InstallerArchiveEntryToFile -Entry $RelatedArchiveEntry -DestinationPath $RelatedPath
            $RelatedPaths.Add($RelatedPath)
          }

          $PortableCandidateEvidence.Add([pscustomobject]@{
              RelativeFilePath = $Candidate.FullName
              RelatedFilePaths = @($RelatedPaths)
              Length           = $Candidate.Length
              Evidence         = Get-InstallerPortableEvidence -Path $CandidatePath -RelatedFile @($RelatedPaths)
            })
        } finally {
          if (Test-Path -LiteralPath $CandidateFolder) {
            Remove-Item -LiteralPath $CandidateFolder -Recurse -Force -ErrorAction SilentlyContinue
          }
        }
      }
    } finally {
      if ($TempFolder -and (Test-Path -LiteralPath $TempFolder)) {
        Remove-Item -LiteralPath $TempFolder -Recurse -Force
      }
    }

    [pscustomobject]@{
      Family                    = 'ZIP/archive'
      Confidence                = 'high'
      InstallerType             = 'zip'
      EntryCount                = $Entries.Count
      NestedInstallerFiles      = $NestedInstallers
      PortableCandidates        = $PortableCandidates
      PortableCandidateEvidence = @($PortableCandidateEvidence)
    }
  } finally {
    $Archive.Dispose()
  }
}

function Invoke-InstallerExeParser {
  <#
  .SYNOPSIS
    Run static EXE installer parsers in the current PackageModule session
  .PARAMETER InstallerPath
    The installer path
  .PARAMETER ExtractEmbeddedMsi
    Also extract embedded MSI metadata for Advanced Installer when available
  .PARAMETER CommandLine
    Virtual command line for NSIS simulation and Dell vendor argument routing.
  .PARAMETER Scope
    Optional installation scope ('user' or 'machine') forwarded to scope-aware parsers such as NSIS.
  .PARAMETER ParserContexts
    Optional validated contexts owned by the enclosing analysis operation.
  #>
  [OutputType([pscustomobject[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The installer path')]
    [string]$InstallerPath,

    [Parameter(HelpMessage = 'Also extract embedded MSI metadata for Advanced Installer when available')]
    [bool]$ExtractEmbeddedMsi,

    [Parameter(HelpMessage = 'Bounded generic-family candidates collected by the analyzer')]
    [object[]]$FamilyCandidates = @(),

    [AllowEmptyString()][string]$CommandLine = '',
    [ValidateSet('user', 'machine')][string]$Scope,
    [ValidateSet('x86', 'x64', 'arm', 'arm64', 'neutral')][string]$Architecture,
    [AllowNull()][AllowEmptyString()][string]$Locale,
    [Collections.IDictionary]$ParserContexts,
    [bool]$SkipPayloadAnalysis = $false,
    [AllowNull()][Collections.Generic.HashSet[string]]$HandledFamilies
  )

  $AnalyzerInstallerPath = $InstallerPath
  $ShouldExtractEmbeddedMsi = $ExtractEmbeddedMsi
  $RouteByCandidates = $PSBoundParameters.ContainsKey('FamilyCandidates')
  $CandidateFamilies = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $CandidateByFamily = @{}
  foreach ($Candidate in $FamilyCandidates) {
    if ($Candidate.Family) {
      $null = $CandidateFamilies.Add([string]$Candidate.Family)
      $CandidateByFamily[[string]$Candidate.Family] = $Candidate
    }
  }

  if ($null -eq $HandledFamilies) {
    $HandledFamilies = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  }

  function Test-InstallerCandidateFamily {
    param (
      [Parameter(Mandatory)][string]$Family,
      [ValidateSet('low', 'medium', 'high')][string]$MinimumConfidence = 'low',
      [string]$CommandName
    )
    if ($HandledFamilies.Contains($Family)) { return $false }
    if ($RouteByCandidates) {
      if (-not $CandidateFamilies.Contains($Family)) { return $false }
      $Rank = @{ low = 0; medium = 1; high = 2 }
      if ($Rank[[string]$CandidateByFamily[$Family].Confidence] -lt $Rank[$MinimumConfidence]) { return $false }
    }
    if ($Family -in 'Setup Factory', 'Inno Setup', 'NSIS/Nullsoft', 'Advanced Installer', 'Qt Installer Framework' -and
      !(Get-EnabledInstallerFamilyRegistry).ByName.ContainsKey($Family)) { return $false }
    if ($CommandName -and -not (Test-AnalyzerFamilyCommandAvailable -Name $CommandName)) { return $false }
    $null = $HandledFamilies.Add($Family)
    return $true
  }

  function ConvertTo-GenericExeParserEvidence {
    <#
    .SYNOPSIS
      Normalize static metadata returned by a PackageModule EXE parser
    #>
    param (
      [Parameter(Mandatory)][string]$Family,
      [Parameter(Mandatory)][psobject]$Info,
      [ValidateSet('low', 'medium', 'high')][string]$Confidence = 'high'
    )

    [pscustomobject]@{
      Family                      = $Family
      Confidence                  = $Confidence
      InstallerType               = 'exe'
      Metadata                    = $Info
      ProductVersion              = $Info.PSObject.Properties['ProductVersion'] ? $Info.ProductVersion : $Info.DisplayVersion
      ProductName                 = $Info.DisplayName
      Publisher                   = $Info.Publisher
      ProductCode                 = $Info.ProductCode
      Scope                       = $Info.Scope
      SupportedScopes             = @($Info.SupportedScopes)
      SupportsDualScope           = [bool]($Info.PSObject.Properties['SupportsDualScope'] -and $Info.SupportsDualScope)
      UserScopeSwitch             = $Info.PSObject.Properties['UserScopeSwitch'] ? $Info.UserScopeSwitch : $null
      MachineScopeSwitch          = $Info.PSObject.Properties['MachineScopeSwitch'] ? $Info.MachineScopeSwitch : $null
      DefaultScopeIsAuthoritative = [bool]($Info.PSObject.Properties['DefaultScopeIsAuthoritative'] -and $Info.DefaultScopeIsAuthoritative)
      AppsAndFeaturesEntries      = if ($Info.PSObject.Properties['AppsAndFeaturesEntries']) { @($Info.AppsAndFeaturesEntries) } else { @() }
      Protocols                   = @($Info.Protocols)
      FileExtensions              = @($Info.FileExtensions)
      RegistryAssociationInfo     = $Info.RegistryAssociationInfo
      NestedInstallerFiles        = @($Info.ExtractedFiles)
      ExecutedPayloads            = if ($Info.PSObject.Properties['ExecutedPayloads']) { @($Info.ExecutedPayloads) } else { @() }
      CanExpand                   = $Info.CanExpand

      Diagnostics                 = [object[]]@($Info.Diagnostics)
    }
  }

  $ActivePipeline = Get-ActiveAnalysisPipeline
  $ConvertGenericCommand = Get-Command -Name ConvertTo-GenericExeParserEvidence -CommandType Function
  $AnalysisContext = [pscustomobject]@{
    InstallerPath            = $AnalyzerInstallerPath
    ExtractEmbeddedMsi       = $ShouldExtractEmbeddedMsi
    CommandLine              = $CommandLine
    Scope                    = $Scope
    Architecture             = $Architecture
    Locale                   = $Locale
    ParserContexts           = $ParserContexts
    ConvertToGenericEvidence = $ConvertGenericCommand
  }

  function Invoke-PipelineTier {
    param (
      [Parameter(Mandatory)][ValidateSet('Structured', 'Wrapper', 'Known')][string]$Tier,
      [switch]$StopOnFirst
    )
    if ($null -eq $ActivePipeline) { return }
    $Rank = @{ low = 0; medium = 1; high = 2 }
    foreach ($Descriptor in $ActivePipeline.GetDescriptors($Tier)) {
      if (-not ($Descriptor.PSObject.Properties['Analyze'] -and $Descriptor.Analyze -is [scriptblock])) { continue }
      $MinConfidence = if ($Descriptor.PSObject.Properties['MinimumConfidence'] -and $Descriptor.MinimumConfidence) {
        [string]$Descriptor.MinimumConfidence
      } else { 'low' }
      $Names = if ($Descriptor.PSObject.Properties['CandidateNames'] -and @($Descriptor.CandidateNames).Count -gt 0) {
        @($Descriptor.CandidateNames)
      } else {
        @($Descriptor.Id) + @($Descriptor.Aliases)
      }
      $Matched = -not $RouteByCandidates
      if ($RouteByCandidates) {
        foreach ($CandidateName in $Names) {
          if ([string]::IsNullOrWhiteSpace([string]$CandidateName)) { continue }
          if (-not $HandledFamilies.Contains([string]$CandidateName) -and $CandidateFamilies.Contains([string]$CandidateName) -and $Rank[[string]$CandidateByFamily[[string]$CandidateName].Confidence] -ge $Rank[$MinConfidence]) {
            $Matched = $true
            break
          }
        }
      } else {
        $AlreadyHandled = $false
        foreach ($CandidateName in $Names) {
          if (-not [string]::IsNullOrWhiteSpace([string]$CandidateName) -and $HandledFamilies.Contains([string]$CandidateName)) {
            $AlreadyHandled = $true
            break
          }
        }
        if ($AlreadyHandled) { $Matched = $false }
      }
      if (-not $Matched) { continue }
      foreach ($CandidateName in $Names) {
        if (-not [string]::IsNullOrWhiteSpace([string]$CandidateName)) { $null = $HandledFamilies.Add([string]$CandidateName) }
      }
      $DetectorName = if ($Descriptor.PSObject.Properties['DetectorName'] -and -not [string]::IsNullOrWhiteSpace([string]$Descriptor.DetectorName)) {
        [string]$Descriptor.DetectorName
      } else { [string]$Descriptor.Id }
      $RunResult = Invoke-InstallerDetector -Name $DetectorName -ScriptBlock {
        & $Descriptor.Analyze $AnalysisContext
      }
      $RunResult
      if ($StopOnFirst -and $RunResult.Success) { return }
    }
  }

  # Structured generic-family parsers are authoritative. Stop before broad SFX
  # heuristics when one succeeds because many installer engines embed archives.
  $StructuredParserResults = @(
    Invoke-PipelineTier -Tier Structured
    if (Test-InstallerCandidateFamily -Family 'Dell Update Package' -CommandName Get-DellUpdatePackageInfo) {
      Invoke-InstallerDetector -Name 'Dell Update Package' -ScriptBlock {
        $DellArguments = @{ Path = $AnalyzerInstallerPath; CommandLine = $CommandLine }
        if ($null -ne $ParserContexts -and $ParserContexts.Contains('Dell Update Package')) { $DellArguments.AnalysisContext = $ParserContexts['Dell Update Package'] }
        $Info = Invoke-AnalyzerFamilyCommand -Name 'Get-DellUpdatePackageInfo' -Arguments $DellArguments
        ConvertTo-GenericExeParserEvidence -Family 'Dell Update Package' -Info $Info
      }
    }

    if (Test-InstallerCandidateFamily -Family 'AKInstaller' -CommandName Get-AKInstallerInfo) {
      Invoke-InstallerDetector -Name 'AKInstaller' -ScriptBlock {
        $Info = Invoke-AnalyzerFamilyCommand -Name 'Get-AKInstallerInfo' -Arguments @{ Path = $AnalyzerInstallerPath }
        $Evidence = ConvertTo-GenericExeParserEvidence -Family 'AKInstaller' -Info $Info
        $Evidence.NestedInstallerFiles = @($Info.PayloadFiles.Path)
        $Evidence | Add-Member -NotePropertyName ProductLine -NotePropertyValue $Info.ProductLine -Force
        $Evidence | Add-Member -NotePropertyName Route -NotePropertyValue $Info.Route -Force
        $Evidence
      }
    }

    if (Test-InstallerCandidateFamily -Family 'Astrum InstallWizard' -CommandName Get-AstrumInstallWizardInfo) {
      Invoke-InstallerDetector -Name 'Astrum InstallWizard' -ScriptBlock {
        $Info = Invoke-AnalyzerFamilyCommand -Name 'Get-AstrumInstallWizardInfo' -Arguments @{ Path = $AnalyzerInstallerPath }
        $Evidence = ConvertTo-GenericExeParserEvidence -Family 'Astrum InstallWizard' -Info $Info
        $Evidence.NestedInstallerFiles = @($Info.PayloadCatalog.Path)
        $Evidence | Add-Member -NotePropertyName PayloadArchitectures -NotePropertyValue @($Info.PayloadArchitectures) -Force
        $Evidence | Add-Member -NotePropertyName DependencyInfo -NotePropertyValue $Info.DependencyInfo -Force
        $Evidence
      }
    }

    if (Test-InstallerCandidateFamily -Family 'TigerSetup' -CommandName Get-TigerSetupInfo) {
      Invoke-InstallerDetector -Name 'TigerSetup' -ScriptBlock {
        $Info = Invoke-AnalyzerFamilyCommand -Name 'Get-TigerSetupInfo' -Arguments @{ Path = $AnalyzerInstallerPath; CommandLine = $CommandLine }
        ConvertTo-GenericExeParserEvidence -Family 'TigerSetup' -Info $Info
      }
    }

    if (Test-InstallerCandidateFamily -Family 'Kachina' -CommandName Get-KachinaInfo) {
      Invoke-InstallerDetector -Name 'Kachina' -ScriptBlock {
        $Info = Invoke-AnalyzerFamilyCommand -Name 'Get-KachinaInfo' -Arguments @{ Path = $AnalyzerInstallerPath }
        $Evidence = ConvertTo-GenericExeParserEvidence -Family 'Kachina' -Info $Info
        $Evidence.NestedInstallerFiles = @($Info.PayloadFiles.Path)
        $Evidence | Add-Member -NotePropertyName PayloadArchitectures -NotePropertyValue @($Info.PayloadArchitectures) -Force
        $Evidence | Add-Member -NotePropertyName DependencyInfo -NotePropertyValue $Info.DependencyInfo -Force
        $Evidence | Add-Member -NotePropertyName RuntimePackages -NotePropertyValue @($Info.RuntimePackages) -Force
        $Evidence | Add-Member -NotePropertyName EmbeddedRuntimePackages -NotePropertyValue @($Info.EmbeddedRuntimePackages) -Force
        $Evidence | Add-Member -NotePropertyName PatchFiles -NotePropertyValue @($Info.PatchFiles) -Force
        $Evidence
      }
    }

    if (Test-InstallerCandidateFamily -Family 'MicaSetup' -CommandName Get-MicaSetupInfo) {
      Invoke-InstallerDetector -Name 'MicaSetup' -ScriptBlock {
        $Info = Invoke-AnalyzerFamilyCommand -Name 'Get-MicaSetupInfo' -Arguments @{ Path = $AnalyzerInstallerPath }
        $Evidence = ConvertTo-GenericExeParserEvidence -Family 'MicaSetup' -Info $Info
        $Evidence.NestedInstallerFiles = @($Info.PayloadFiles.Path)
        $Evidence | Add-Member -NotePropertyName PayloadArchitectures -NotePropertyValue @($Info.PayloadArchitectures) -Force
        $Evidence | Add-Member -NotePropertyName DependencyInfo -NotePropertyValue $Info.DependencyInfo -Force
        $Evidence
      }
    }

    if (Test-InstallerCandidateFamily -Family 'Zero Install' -CommandName Get-ZeroInstallInfo) {
      Invoke-InstallerDetector -Name 'Zero Install' -ScriptBlock {
        $Info = Invoke-AnalyzerFamilyCommand -Name 'Get-ZeroInstallInfo' -Arguments @{ Path = $AnalyzerInstallerPath }
        $Evidence = ConvertTo-GenericExeParserEvidence -Family 'Zero Install' -Info $Info

        $Evidence
      }
    }

    if (Test-InstallerCandidateFamily -Family 'Chromium Setup' -CommandName Get-ChromiumSetupInfo) {
      Invoke-InstallerDetector -Name 'Chromium Setup' -ScriptBlock {
        $Info = Invoke-AnalyzerFamilyCommand -Name 'Get-ChromiumSetupInfo' -Arguments @{ Path = $AnalyzerInstallerPath }
        [pscustomobject]@{
          Family               = 'Chromium Setup'
          Confidence           = 'high'
          InstallerType        = 'exe'
          Metadata             = $Info
          Variant              = $Info.Variant
          ProductVersion       = $Info.DisplayVersion
          ProductName          = $Info.DisplayName
          Publisher            = $Info.Publisher
          ProductCode          = $Info.ProductCode
          ApplicationId        = $Info.ApplicationId
          Scope                = $Info.Scope
          SupportedScopes      = $Info.SupportedScopes
          SupportsDualScope    = $Info.SupportsDualScope
          IsOnlineBootstrapper = $Info.IsOnlineBootstrapper
          OfflineManifest      = $Info.OfflineManifest
          ArchiveResourceName  = $Info.ArchiveResourceName
          SetupResourceName    = $Info.SetupResourceName
          ExecutedPayloads     = $Info.ExecutedPayloads
          NestedInstallerFiles = $Info.NestedFiles
          Diagnostics          = @(ConvertTo-InstallerDiagnostic -InputObject @($Info.Diagnostics) -Source 'InstallerAnalyzer' -Kind Incomplete -Areas Metadata)
        }
      }
    }

    if (Test-InstallerCandidateFamily -Family 'Wise' -CommandName Get-WiseInfo) {
      Invoke-InstallerDetector -Name 'Wise' -ScriptBlock {
        $Info = Invoke-AnalyzerFamilyCommand -Name 'Get-WiseInfo' -Arguments @{ Path = $AnalyzerInstallerPath }
        [pscustomobject]@{
          Family                  = 'Wise'
          Confidence              = 'high'
          InstallerType           = 'exe'
          Metadata                = $Info
          ProductVersion          = $Info.DisplayVersion
          ProductName             = $Info.DisplayName
          Publisher               = $Info.Publisher
          ProductCode             = $Info.ProductCode
          UpgradeCode             = $Info.UpgradeCode
          Scope                   = $Info.Scope
          SupportedScopes         = $Info.SupportedScopes
          MsiInfo                 = $Info.AppsAndFeaturesEntries
          Protocols               = $Info.Protocols
          FileExtensions          = $Info.FileExtensions
          RegistryAssociationInfo = $Info.RegistryAssociationInfo
          NestedInstallerFiles    = $Info.ExtractedFiles
          CanExpand               = $Info.CanExpand
          Diagnostics             = @(ConvertTo-InstallerDiagnostic -InputObject @($Info.Diagnostics) -Source 'InstallerAnalyzer' -Kind Incomplete -Areas Metadata)
        }
      }
    }

    if (Test-InstallerCandidateFamily -Family 'Setup Factory' -CommandName Get-SetupFactoryInfo) {
      Invoke-InstallerDetector -Name 'Setup Factory' -ScriptBlock {
        $Info = Invoke-AnalyzerFamilyCommand -Name 'Get-SetupFactoryInfo' -Arguments @{ Path = $AnalyzerInstallerPath }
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

    if (Test-InstallerCandidateFamily -Family 'InstallAnywhere' -CommandName Get-InstallAnywhereInfo) {
      Invoke-InstallerDetector -Name 'InstallAnywhere' -ScriptBlock {
        $Info = Invoke-AnalyzerFamilyCommand -Name 'Get-InstallAnywhereInfo' -Arguments @{ Path = $AnalyzerInstallerPath }
        [pscustomobject]@{
          Family                  = 'InstallAnywhere'
          Confidence              = 'high'
          InstallerType           = 'exe'
          Metadata                = $Info
          ProductVersion          = $Info.DisplayVersion
          ProductName             = $Info.DisplayName
          Publisher               = $Info.Publisher
          ProductCode             = $Info.ProductCode
          UpgradeCode             = $Info.UpgradeCode
          Scope                   = $Info.Scope
          Protocols               = $Info.Protocols
          FileExtensions          = $Info.FileExtensions
          RegistryAssociationInfo = $Info.RegistryAssociationInfo
        }
      }
    }

    if (Test-InstallerCandidateFamily -Family 'Actual Installer' -CommandName Get-ActualInstallerInfo) {
      Invoke-InstallerDetector -Name 'Actual Installer' -ScriptBlock {
        $Info = Invoke-AnalyzerFamilyCommand -Name 'Get-ActualInstallerInfo' -Arguments @{ Path = $AnalyzerInstallerPath }
        [pscustomobject]@{
          Family                  = 'Actual Installer'
          Confidence              = 'high'
          InstallerType           = 'exe'
          Metadata                = $Info
          ProductVersion          = $Info.DisplayVersion
          ProductName             = $Info.DisplayName
          Publisher               = $Info.Publisher
          ProductCode             = $Info.ProductCode
          Scope                   = $Info.Scope
          SupportedScopes         = $Info.SupportedScopes
          Protocols               = $Info.Protocols
          FileExtensions          = $Info.FileExtensions
          RegistryAssociationInfo = $Info.RegistryAssociationInfo
        }
      }
    }

    if (Test-InstallerCandidateFamily -Family 'InstallBuilder' -CommandName Get-InstallBuilderInfo) {
      Invoke-InstallerDetector -Name 'InstallBuilder' -ScriptBlock {
        if (-not (Get-PELayout -Path $AnalyzerInstallerPath)) {
          throw 'The candidate does not contain a valid PE and structured InstallBuilder container.'
        }
        $Info = Invoke-AnalyzerFamilyCommand -Name 'Get-InstallBuilderInfo' -Arguments @{ Path = $AnalyzerInstallerPath }
        if (-not $Info.CookfsInfo -and @($Info.MetakitLayouts).Count -eq 0) {
          throw 'The candidate does not contain a validated InstallBuilder Metakit or CookFS container.'
        }
        [pscustomobject]@{
          Family                  = 'InstallBuilder'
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
          SupportedScopes         = $Info.SupportedScopes
          NestedInstallerFiles    = $Info.PayloadFiles
          PayloadCompression      = if ($Info.CookfsInfo) { $Info.CookfsInfo.CompressionTypes } elseif ($Info.MetakitInfo) { $Info.MetakitInfo.CompressionTypes } else { @() }
        }
      }
    }

    if (Test-InstallerCandidateFamily -Family 'InstallForge' -CommandName Get-InstallForgeInfo) {
      Invoke-InstallerDetector -Name 'InstallForge' -ScriptBlock {
        ConvertTo-GenericExeParserEvidence -Family 'InstallForge' -Info (Invoke-AnalyzerFamilyCommand -Name 'Get-InstallForgeInfo' -Arguments @{ Path = $AnalyzerInstallerPath })
      }
    }

    if (Test-InstallerCandidateFamily -Family 'InstallAware' -CommandName Get-InstallAwareInfo) {
      Invoke-InstallerDetector -Name 'InstallAware' -ScriptBlock {
        ConvertTo-GenericExeParserEvidence -Family 'InstallAware' -Info (Invoke-AnalyzerFamilyCommand -Name 'Get-InstallAwareInfo' -Arguments @{ Path = $AnalyzerInstallerPath })
      }
    }

    if (Test-InstallerCandidateFamily -Family 'Paquet Builder' -CommandName Get-PaquetBuilderInfo) {
      Invoke-InstallerDetector -Name 'Paquet Builder' -ScriptBlock {
        ConvertTo-GenericExeParserEvidence -Family 'Paquet Builder' -Info (Invoke-AnalyzerFamilyCommand -Name 'Get-PaquetBuilderInfo' -Arguments @{ Path = $AnalyzerInstallerPath })
      }
    }

    if (Test-InstallerCandidateFamily -Family 'QSetup' -CommandName Get-QSetupInfo) {
      Invoke-InstallerDetector -Name 'QSetup' -ScriptBlock {
        ConvertTo-GenericExeParserEvidence -Family 'QSetup' -Info (Invoke-AnalyzerFamilyCommand -Name 'Get-QSetupInfo' -Arguments @{ Path = $AnalyzerInstallerPath })
      }
    }

    if (Test-InstallerCandidateFamily -Family 'DeployMaster' -CommandName Get-DeployMasterInfo) {
      Invoke-InstallerDetector -Name 'DeployMaster' -ScriptBlock {
        $Info = Invoke-AnalyzerFamilyCommand -Name 'Get-DeployMasterInfo' -Arguments @{ Path = $AnalyzerInstallerPath }
        $Confidence = if ($Info.RuntimeProductName -match '(?i)DeployMaster' -or $Info.FileDescription -match '(?i)DeployMaster') { 'high' } else { 'medium' }
        ConvertTo-GenericExeParserEvidence -Family 'DeployMaster' -Info $Info -Confidence $Confidence
      }
    }

    if (Test-InstallerCandidateFamily -Family 'CreateInstall' -CommandName Get-CreateInstallInfo) {
      Invoke-InstallerDetector -Name 'CreateInstall' -ScriptBlock {
        $CreateInstallArguments = @{ Path = $AnalyzerInstallerPath }
        if ($SkipPayloadAnalysis) { $CreateInstallArguments.SkipPayloadAnalysis = $true }
        ConvertTo-GenericExeParserEvidence -Family 'CreateInstall' -Info (Invoke-AnalyzerFamilyCommand -Name 'Get-CreateInstallInfo' -Arguments $CreateInstallArguments)
      }
    }

    if (Test-InstallerCandidateFamily -Family 'InstallMate' -CommandName Get-InstallMateInfo) {
      Invoke-InstallerDetector -Name 'InstallMate' -ScriptBlock {
        ConvertTo-GenericExeParserEvidence -Family 'InstallMate' -Info (Invoke-AnalyzerFamilyCommand -Name 'Get-InstallMateInfo' -Arguments @{ Path = $AnalyzerInstallerPath })
      }
    }

    if (Test-InstallerCandidateFamily -Family 'InstallShield' -MinimumConfidence medium -CommandName Get-InstallShieldInfo) {
      Invoke-InstallerDetector -Name 'InstallShield' -ScriptBlock {
        $TemporaryPath = New-TempFolder
        try {
          $Info = Invoke-AnalyzerFamilyCommand -Name 'Get-InstallShieldInfo' -Arguments @{ Path = $AnalyzerInstallerPath; DestinationPath = $TemporaryPath }
          # Parse a Setup.ini-selected MSI before deleting the extraction tree.
          # The detached MSI result remains usable by manifest updates, while
          # the outer metadata retains InstallShield variant/selection evidence.
          $MsiInfo = $Info.HasMsi -and $Info.Variant -ne 'Advanced UI' ? (Invoke-AnalyzerFamilyCommand -Name 'Get-InstallShieldMsiInfo' -Arguments @{ Installer = $Info }) : $null
          $Evidence = ConvertTo-GenericExeParserEvidence -Family 'InstallShield' -Info ($null -eq $MsiInfo ? $Info : $MsiInfo)
          $Evidence.Metadata = $Info
          $Evidence | Add-Member -NotePropertyName Variant -NotePropertyValue $Info.Variant -Force
          $Evidence | Add-Member -NotePropertyName MsiInfo -NotePropertyValue $MsiInfo -Force
          $Evidence | Add-Member -NotePropertyName InstallScriptInfo -NotePropertyValue $Info.InstallScriptInfo -Force

          $Evidence
        } finally {
          Remove-Item -LiteralPath $TemporaryPath -Recurse -Force -ErrorAction SilentlyContinue
        }
      }
    }
  )
  $StructuredParserResults
  if ($StructuredParserResults.Success -contains $true) { return }

  $WrapperPipelineResults = @(Invoke-PipelineTier -Tier Wrapper -StopOnFirst)
  $WrapperPipelineResults
  if ($WrapperPipelineResults.Success -contains $true) { return }

  if (Test-InstallerCandidateFamily -Family '7z SFX' -MinimumConfidence medium -CommandName Get-SevenZipSfxInfo) {
    $WrapperResult = Invoke-InstallerDetector -Name '7z SFX' -ScriptBlock {
      $Info = Invoke-AnalyzerFamilyCommand -Name 'Get-SevenZipSfxInfo' -Arguments @{ Path = $AnalyzerInstallerPath }
      [pscustomobject]@{
        Family               = '7z SFX'
        Confidence           = 'high'
        InstallerType        = 'exe'
        Metadata             = $Info
        ExecutedPayload      = $Info.ExecutedPayload
        ExecutedPayloads     = $Info.ExecutedPayloads
        PayloadArguments     = $Info.PayloadArguments
        NestedInstallerFiles = $Info.NestedFiles
      }
    }
    $WrapperResult
    if ($WrapperResult.Success) { return }
  }

  if (Test-InstallerCandidateFamily -Family 'WinRAR GUI SFX' -MinimumConfidence medium -CommandName Get-WinRarSfxInfo) {
    $WrapperResult = Invoke-InstallerDetector -Name 'WinRAR GUI SFX' -ScriptBlock {
      $Info = Invoke-AnalyzerFamilyCommand -Name 'Get-WinRarSfxInfo' -Arguments @{ Path = $AnalyzerInstallerPath }
      [pscustomobject]@{
        Family               = 'WinRAR GUI SFX'
        Confidence           = 'high'
        InstallerType        = 'exe'
        Metadata             = $Info
        ExecutedPayloads     = $Info.ExecutedPayloads
        NestedInstallerFiles = $Info.NestedFiles
      }
    }
    $WrapperResult
    if ($WrapperResult.Success) { return }
  }

  if (Test-InstallerCandidateFamily -Family 'IExpress' -MinimumConfidence medium -CommandName Get-IExpressInfo) {
    $WrapperResult = Invoke-InstallerDetector -Name 'IExpress' -ScriptBlock {
      $Info = Invoke-AnalyzerFamilyCommand -Name 'Get-IExpressInfo' -Arguments @{ Path = $AnalyzerInstallerPath }
      [pscustomobject]@{
        Family               = 'IExpress'
        Confidence           = 'high'
        InstallerType        = 'exe'
        Metadata             = $Info
        ExecutedPayloads     = $Info.ExecutedPayloads
        NestedInstallerFiles = $Info.NestedFiles
      }
    }
    $WrapperResult
    if ($WrapperResult.Success) { return }
  }

  if (Test-InstallerCandidateFamily -Family 'dotNetInstaller' -MinimumConfidence medium -CommandName Get-DotNetInstallerInfo) {
    $WrapperResult = Invoke-InstallerDetector -Name 'dotNetInstaller' -ScriptBlock {
      $Info = Invoke-AnalyzerFamilyCommand -Name 'Get-DotNetInstallerInfo' -Arguments @{ Path = $AnalyzerInstallerPath }
      [pscustomobject]@{
        Family               = 'dotNetInstaller'
        Confidence           = 'high'
        InstallerType        = 'exe'
        Metadata             = $Info
        ProductVersion       = $Info.ConfigurationProductVersion
        ExecutedPayloads     = $Info.ExecutedPayloads
        NestedInstallerFiles = $Info.NestedFiles
      }
    }
    $WrapperResult
    if ($WrapperResult.Success) { return }
  }

  $KnownPipelineResults = @(Invoke-PipelineTier -Tier Known -StopOnFirst)
  $KnownPipelineResults
  if ($KnownPipelineResults.Success -contains $true) { return }

  if (Test-InstallerCandidateFamily -Family 'Burn' -CommandName Get-BurnEngineInfo) {
    $KnownResult = Invoke-InstallerDetector -Name 'Burn' -ScriptBlock {
      $Info = Invoke-AnalyzerFamilyCommand -Name 'Get-BurnEngineInfo' -Arguments @{ Path = $AnalyzerInstallerPath }
      $StubPath = Invoke-AnalyzerFamilyCommand -Name 'Get-BurnStub' -Arguments @{ Path = $AnalyzerInstallerPath }
      try {
        $BootstrapperApplicationData = Invoke-AnalyzerFamilyCommand -Name 'Get-BurnBootstrapperApplicationData' -Arguments @{ StubPath = $StubPath; ErrorAction = 'SilentlyContinue' }
        $Manifest = Invoke-AnalyzerFamilyCommand -Name 'Get-BurnManifest' -Arguments @{ StubPath = $StubPath }
      } finally {
        Remove-Item -LiteralPath $StubPath -Force -ErrorAction SilentlyContinue
      }
      $BundleProperties = $BootstrapperApplicationData.BootstrapperApplicationData.WixBundleProperties
      $Registration = $Manifest.BurnManifest.Registration
      $ProductCode = if ($BundleProperties) {
        if ($BundleProperties.HasAttribute('Code')) { $BundleProperties.Code } else { $BundleProperties.Id }
      } elseif ($Registration.HasAttribute('Code')) { $Registration.Code } else { $Registration.Id }
      $UpgradeCode = if ($BundleProperties) { $BundleProperties.UpgradeCode } elseif ($Manifest.BurnManifest.RelatedBundle.HasAttribute('Code')) { $Manifest.BurnManifest.RelatedBundle.Code } else { $Manifest.BurnManifest.RelatedBundle.Id }
      $ProductName = if ($BundleProperties) { $BundleProperties.DisplayName } else { $Registration.Arp.DisplayName }
      [pscustomobject]@{
        Family        = 'Burn'
        Confidence    = 'high'
        InstallerType = 'burn'
        Metadata      = $Info
        ProductCode   = $ProductCode
        UpgradeCode   = $UpgradeCode
        ProductName   = $ProductName
      }
    }
    $KnownResult
    if ($KnownResult.Success) { return }
  }

  if (Test-InstallerCandidateFamily -Family 'Inno Setup' -CommandName Get-InnoInfo) {
    $KnownResult = Invoke-InstallerDetector -Name 'Inno' -ScriptBlock {
      $InnoArguments = @{ Path = $AnalyzerInstallerPath }
      if (-not [string]::IsNullOrWhiteSpace($Scope)) { $InnoArguments.Scope = $Scope }
      $Info = Invoke-AnalyzerFamilyCommand -Name 'Get-InnoInfo' -Arguments $InnoArguments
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
    $KnownResult
    if ($KnownResult.Success) { return }
  }

  if (Test-InstallerCandidateFamily -Family 'NSIS/Nullsoft' -CommandName Get-NSISInfo) {
    $KnownResult = Invoke-InstallerDetector -Name 'NSIS' -ScriptBlock {
      # Generic analysis projects fresh-install evidence. Avoid expanding
      # unknown existing-file predicates into upgrade and maintenance paths;
      # installed-state analysis remains available through Get-NSISInfo's
      # explicit virtual filesystem parameters.
      $NsisArguments = @{ Path = $AnalyzerInstallerPath; FileSystemComplete = $true; CommandLine = $CommandLine }
      if (-not [string]::IsNullOrWhiteSpace($Scope)) { $NsisArguments.Scope = $Scope }
      $Info = Invoke-AnalyzerFamilyCommand -Name 'Get-NSISInfo' -Arguments $NsisArguments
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
    $KnownResult
    if ($KnownResult.Success) { return }
  }

  if (Test-InstallerCandidateFamily -Family 'Advanced Installer' -CommandName Get-AdvancedInstallerInfo) {
    $KnownResult = Invoke-InstallerDetector -Name 'Advanced Installer' -ScriptBlock {
      $Info = Invoke-AnalyzerFamilyCommand -Name 'Get-AdvancedInstallerInfo' -Arguments @{ Path = $AnalyzerInstallerPath }
      $MsiInfo = if ($ShouldExtractEmbeddedMsi) { Invoke-AnalyzerFamilyCommand -Name 'Get-AdvancedInstallerMsiInfo' -Arguments @{ Installer = $Info; ErrorAction = 'SilentlyContinue' } } else { $null }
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
    $KnownResult
    if ($KnownResult.Success) { return }
  }

  if (Test-InstallerCandidateFamily -Family 'Qt Installer Framework' -CommandName Get-QtInstallerFrameworkInfo) {
    $KnownResult = Invoke-InstallerDetector -Name 'Qt Installer Framework' -ScriptBlock {
      $FormatInfo = Invoke-AnalyzerFamilyCommand -Name 'Get-QtInstallerFrameworkFormatInfo' -Arguments @{ Path = $AnalyzerInstallerPath }
      if (-not $FormatInfo.IsQtInstallerFramework -or -not $FormatInfo.IsSupported) {
        throw 'The file does not contain a structurally supported Qt Installer Framework format.'
      }
      if ($FormatInfo.MediaRole -ne 'Installer') {
        throw "The Qt Installer Framework media role is '$($FormatInfo.MediaRole)', not Installer."
      }
      $Info = Invoke-AnalyzerFamilyCommand -Name 'Get-QtInstallerFrameworkInfo' -Arguments @{ Path = $AnalyzerInstallerPath }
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
    $KnownResult
    if ($KnownResult.Success) { return }
  }

  if (Test-InstallerCandidateFamily -Family 'install4j' -CommandName Get-Install4jInfo) {
    $KnownResult = Invoke-InstallerDetector -Name 'install4j' -ScriptBlock {
      $Info = Invoke-AnalyzerFamilyCommand -Name 'Get-Install4jInfo' -Arguments @{ Path = $AnalyzerInstallerPath }
      [pscustomobject]@{
        Family            = 'install4j'
        Confidence        = if ($Info.Config) { 'high' } else { 'medium' }
        InstallerType     = 'exe'
        Metadata          = $Info
        ProductVersion    = $Info.DisplayVersion
        ProductName       = $Info.DisplayName
        Publisher         = $Info.Publisher
        ProductCode       = $Info.ProductCode
        Scope             = $Info.Scope
        SupportedScopes   = $Info.SupportedScopes
        SupportsDualScope = $Info.SupportsDualScope
      }
    }
    $KnownResult
    if ($KnownResult.Success) { return }
  }

  if ((Test-InstallerCandidateFamily -Family 'Squirrel' -CommandName Get-SquirrelInfo) -or (Test-InstallerCandidateFamily -Family 'Velopack' -CommandName Get-SquirrelInfo)) {
    $KnownResult = Invoke-InstallerDetector -Name 'Squirrel/Velopack' -ScriptBlock {
      $Info = Invoke-AnalyzerFamilyCommand -Name 'Get-SquirrelInfo' -Arguments @{ Path = $AnalyzerInstallerPath }
      [pscustomobject]@{
        Family                 = $Info.Family
        Confidence             = $Info.Confidence
        InstallerType          = 'exe'
        Metadata               = $Info
        ProductVersion         = $Info.PSObject.Properties['PackageVersion'] ? $Info.PackageVersion : $Info.DisplayVersion
        ProductName            = $Info.DisplayName
        Publisher              = $Info.Publisher
        ProductCode            = $Info.ProductCode
        Scope                  = $Info.Scope
        AppsAndFeaturesEntries = @($Info.AppsAndFeaturesEntries)
      }
    }
    $KnownResult
    if ($KnownResult.Success) { return }
  }
}

function Invoke-InstallerAnalysisCore {
  <#
  .SYNOPSIS
    Statically identify and summarize a Windows installer
  .DESCRIPTION
    This function is read-only. It runs PackageModule parser functions that are already
    loaded by Dumplings, scans bounded string windows for generic EXE families, and
    returns structured evidence for manifest decisions. It does not execute installers
    and does not format or serialize output for callers. DetectedFamilies contains only
    structurally confirmed or successfully parsed families. RoutingHints and
    RejectedCandidates retain unvalidated routing evidence without promoting it to a
    detected installer family.
  .PARAMETER Path
    The installer path to inspect
  .PARAMETER ScanBytes
    Total byte budget used for bounded multi-window string heuristics
  .PARAMETER ExtractEmbeddedMsi
    For Advanced Installer, also try static extraction of embedded MSI metadata
  .PARAMETER CommandLine
    Virtual command line for NSIS simulation and Dell vendor argument routing.
  .PARAMETER Scope
    Optional installation scope ('user' or 'machine') forwarded to scope-aware parsers such as NSIS.
  .PARAMETER SkipAuthenticode
    Skip outer PE/package Authenticode signature inspection. MSIX/AppX packages still retain mandatory signature validation inside Invoke-InstallerMsixAnalysis.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName, HelpMessage = 'The installer path to inspect')]
    [string]$Path,

    [Parameter(HelpMessage = 'Total byte budget used for bounded multi-window string heuristics')]
    [ValidateRange(4096, 268435456)]
    [int64]$ScanBytes = ([int64]$script:AnalysisConfiguration['ScanBytes']),

    [Parameter(HelpMessage = 'For Advanced Installer, also try static extraction of embedded MSI metadata')]
    [switch]$ExtractEmbeddedMsi,

    [AllowEmptyString()][string]$CommandLine = '',

    [ValidateSet('user', 'machine')][string]$Scope,
    [ValidateSet('x86', 'x64', 'arm', 'arm64', 'neutral')][string]$Architecture,
    [AllowNull()][AllowEmptyString()][string]$Locale,

    [switch]$SkipHash,
    [switch]$SkipAuthenticode,
    [switch]$SkipPortableEvidence,
    [switch]$SkipPayloadAnalysis,
    [switch]$SkipHeuristicOnConfirmedContainer
  )

  process {
    $Installer = Get-Item -LiteralPath $Path -Force
    $Extension = $Installer.Extension.ToLowerInvariant()
    $FileType = Get-InstallerFileTypeEvidence -File $Installer
    $AuthenticodeEvidence = if ($SkipAuthenticode) { $null } else { Get-InstallerAuthenticodeEvidence -Path $Installer.FullName }
    $AuthenticodeSigner = if ($null -ne $AuthenticodeEvidence -and $null -ne $AuthenticodeEvidence.SignerCertificate) {
      $AuthenticodeEvidence.SignerCertificate.Subject
    } else {
      $null
    }
    $Analysis = [ordered]@{
      Path                   = $Installer.FullName
      FileName               = $Installer.Name
      Length                 = $Installer.Length
      Sha256                 = if ($SkipHash) { $null } else { (Get-FileHash -LiteralPath $Installer.FullName -Algorithm SHA256).Hash }
      Extension              = $Extension
      DetectedFileType       = $FileType
      AuthenticodeSigner     = $AuthenticodeSigner
      AuthenticodeEvidence   = $AuthenticodeEvidence
      VersionInfo            = Get-InstallerFileVersionEvidence -File $Installer -ErrorAction SilentlyContinue
      ParserResults          = @()
      DetectedFamilies       = @()
      RoutingHints           = @()
      RejectedCandidates     = @()
      PortableEvidence       = $null
      Diagnostics            = @()
      HasWarningDiagnostics  = $false
      HasErrorDiagnostics    = $false
      HasBlockingDiagnostics = $false
      SuggestedNextSteps     = @()
    }

    switch ($FileType.Type) {
      'MSI' {
        $Analysis.ParserResults += Invoke-InstallerDetector -Name 'Windows Installer' -ScriptBlock {
          Invoke-InstallerMsiAnalysis -InstallerPath $Installer.FullName
        }
      }
      'MSP' {
        $Analysis.ParserResults += [pscustomobject]@{
          Name    = 'Windows Installer Patch'
          Success = $true
          Result  = [pscustomobject]@{
            Family        = 'MSP'
            Confidence    = 'high'
            InstallerType = 'msp'
          }
        }
        $Analysis.SuggestedNextSteps += 'This file is a Windows Installer patch package by CFB root storage CLSID. Verify patch-package behavior before authoring.'
      }
      'MST' {
        $Analysis.Diagnostics += New-InstallerDiagnostic -Id 'InstallerArtifact.MstNotStandalone' -Source 'InstallerAnalyzer' -Message 'Windows Installer transform files are not standalone installer entries.' -Kind Invalid -Areas Detection, Installability
        $Analysis.SuggestedNextSteps += 'Use the base MSI/MSP package instead of the MST transform.'
      }
      'WindowsInstallerDatabase' {
        $Analysis.ParserResults += Invoke-InstallerDetector -Name 'Windows Installer' -ScriptBlock {
          Invoke-InstallerMsiAnalysis -InstallerPath $Installer.FullName
        }
        $Analysis.SuggestedNextSteps += 'This file uses CFB structured storage but has an unknown Windows Installer CLSID; verify whether it is MSI, MSP, MSM, MST, or another CFB document before authoring.'
      }
      'MSIXAppX' {
        $MsixResult = Invoke-InstallerDetector -Name 'MSIX/AppX' -ScriptBlock {
          Invoke-InstallerMsixAnalysis -InstallerPath $Installer.FullName
        }
        $Analysis.ParserResults += $MsixResult
        if ($MsixResult.Success -and $MsixResult.Result.Rejected) {
          $Analysis.Diagnostics += New-InstallerDiagnostic -Id 'MSIX.RejectedInstaller' -Source 'MSIX/AppX' -Message $MsixResult.Result.RejectionReason -Kind Invalid -Areas Detection, Installability -Evidence $MsixResult.Result
          $Analysis.SuggestedNextSteps += $MsixResult.Result.RejectionReason
        }
      }
      'ZipArchive' {
        # ParserResults is a collection of detector envelopes. Keep archive
        # analysis behind the same success/error boundary as every other
        # family so consumers never need to special-case raw ZIP results.
        $Analysis.ParserResults += Invoke-InstallerDetector -Name 'ZIP/archive' -ScriptBlock {
          Invoke-InstallerZipAnalysis -InstallerPath $Installer.FullName
        }
      }
      'PE' {
        $ParserContexts = @{}
        $ProbeContext = New-InstallerProbeContext -Path $Installer.FullName
        try {
          $ConfirmedOuterFamilies = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
          $StructuralCandidates = @(Get-InstallerStructuralExeFamilyCandidate -File $Installer -ParserContexts $ParserContexts -ProbeContext $ProbeContext -VersionInfo $Analysis.VersionInfo -ConfirmedOuterFamilies $ConfirmedOuterFamilies | ForEach-Object {
              # These structures identify the outer container by format. The raw
              # NSIS signature and InstallBuilder project marker remain routes until
              # their parsers validate surrounding offsets and records.
              $OuterContainer = $_.Family -cin @('Burn', 'Inno Setup', 'Dell Update Package', 'AKInstaller', 'Astrum InstallWizard', 'TigerSetup', 'Kachina', 'MicaSetup', 'CreateInstall', 'Zero Install', 'Qt Installer Framework', 'Advanced Installer')
              ConvertTo-InstallerFamilyEvidence -Candidate $_ -EvidenceKind Structural -IsOuterContainer:$OuterContainer
            })

          $AttemptedFamilies = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
          $FamilyCandidates = $null
          $ParserRuns = @()

          if ($SkipHeuristicOnConfirmedContainer -and $ConfirmedOuterFamilies.Count -gt 0) {
            $StructuralGrouped = @($StructuralCandidates | Group-Object Family | ForEach-Object { $_.Group | Sort-Object { if ($_.Confidence -eq 'high') { 0 } elseif ($_.Confidence -eq 'medium') { 1 } else { 2 } } | Select-Object -First 1 })
            $FirstPassArgs = @{
              InstallerPath       = $Installer.FullName
              ExtractEmbeddedMsi  = $ExtractEmbeddedMsi.IsPresent
              FamilyCandidates    = $StructuralGrouped
              CommandLine         = $CommandLine
              ParserContexts      = $ParserContexts
              SkipPayloadAnalysis = $SkipPayloadAnalysis.IsPresent
              HandledFamilies     = $AttemptedFamilies
            }
            if (-not [string]::IsNullOrWhiteSpace($Scope)) { $FirstPassArgs.Scope = $Scope }
            if (-not [string]::IsNullOrWhiteSpace($Architecture)) { $FirstPassArgs.Architecture = $Architecture }
            if (-not [string]::IsNullOrWhiteSpace($Locale)) { $FirstPassArgs.Locale = $Locale }
            $ParserRuns = @(Invoke-InstallerExeParser @FirstPassArgs)
            $ConfirmedSucceeded = $false
            foreach ($Run in $ParserRuns) {
              if (-not ($Run.Success -and $Run.Result)) { continue }
              $RunFamily = if ($Run.Result.PSObject.Properties['Family'] -and -not [string]::IsNullOrWhiteSpace([string]$Run.Result.Family)) {
                [string]$Run.Result.Family
              } else { [string]$Run.Name }
              if ($ConfirmedOuterFamilies.Contains($RunFamily)) {
                $ConfirmedSucceeded = $true
                break
              }
            }
            if ($ConfirmedSucceeded) {
              $FamilyCandidates = $StructuralGrouped
            } else {
              $HeuristicCandidates = @(Get-InstallerGenericExeFamilyCandidate -File $Installer -Budget $ScanBytes -Stream $ProbeContext.Stream | ForEach-Object {
                  ConvertTo-InstallerFamilyEvidence -Candidate $_ -EvidenceKind Heuristic
                })
              $AllCandidates = @($StructuralCandidates; $HeuristicCandidates)
              $FamilyCandidates = @($AllCandidates | Group-Object Family | ForEach-Object { $_.Group | Sort-Object { if ($_.Confidence -eq 'high') { 0 } elseif ($_.Confidence -eq 'medium') { 1 } else { 2 } } | Select-Object -First 1 })
              $FallbackArgs = @{
                InstallerPath       = $Installer.FullName
                ExtractEmbeddedMsi  = $ExtractEmbeddedMsi.IsPresent
                FamilyCandidates    = $FamilyCandidates
                CommandLine         = $CommandLine
                ParserContexts      = $ParserContexts
                SkipPayloadAnalysis = $SkipPayloadAnalysis.IsPresent
                HandledFamilies     = $AttemptedFamilies
              }
              if (-not [string]::IsNullOrWhiteSpace($Scope)) { $FallbackArgs.Scope = $Scope }
              if (-not [string]::IsNullOrWhiteSpace($Architecture)) { $FallbackArgs.Architecture = $Architecture }
              if (-not [string]::IsNullOrWhiteSpace($Locale)) { $FallbackArgs.Locale = $Locale }
              $ParserRuns = @($ParserRuns + @(Invoke-InstallerExeParser @FallbackArgs))
            }
          } else {
            $HeuristicCandidates = @(Get-InstallerGenericExeFamilyCandidate -File $Installer -Budget $ScanBytes -Stream $ProbeContext.Stream | ForEach-Object {
                ConvertTo-InstallerFamilyEvidence -Candidate $_ -EvidenceKind Heuristic
              })
            $AllCandidates = @(
              $StructuralCandidates
              $HeuristicCandidates
            )
            $FamilyCandidates = @($AllCandidates | Group-Object Family | ForEach-Object { $_.Group | Sort-Object { if ($_.Confidence -eq 'high') { 0 } elseif ($_.Confidence -eq 'medium') { 1 } else { 2 } } | Select-Object -First 1 })
            $ExeParserArguments = @{
              InstallerPath       = $Installer.FullName
              ExtractEmbeddedMsi  = $ExtractEmbeddedMsi.IsPresent
              FamilyCandidates    = $FamilyCandidates
              CommandLine         = $CommandLine
              ParserContexts      = $ParserContexts
              SkipPayloadAnalysis = $SkipPayloadAnalysis.IsPresent
              HandledFamilies     = $AttemptedFamilies
            }
            if (-not [string]::IsNullOrWhiteSpace($Scope)) { $ExeParserArguments.Scope = $Scope }
            if (-not [string]::IsNullOrWhiteSpace($Architecture)) { $ExeParserArguments.Architecture = $Architecture }
            if (-not [string]::IsNullOrWhiteSpace($Locale)) { $ExeParserArguments.Locale = $Locale }
            $ParserRuns = @(Invoke-InstallerExeParser @ExeParserArguments)
          }
          $Analysis.ParserResults += $ParserRuns
          $ResolvedFamilies = Resolve-InstallerFamilyEvidence -Candidates $FamilyCandidates -ParserResults $ParserRuns
          $Analysis.DetectedFamilies += @($ResolvedFamilies.DetectedFamilies)
          $Analysis.RoutingHints += @($ResolvedFamilies.RoutingHints)
          $Analysis.RejectedCandidates += @($ResolvedFamilies.RejectedCandidates)
          $Analysis.Diagnostics += @(Get-InstallerWrapperDiagnostic -File $Installer -Budget $ScanBytes -ParserRuns $ParserRuns -Stream $ProbeContext.Stream)
          if (-not $SkipPortableEvidence -and -not ($ParserRuns.Success -contains $true)) {
            $Analysis.PortableEvidence = try { Get-InstallerPortableEvidence -Path $Installer.FullName } catch { $null }
          }
          if ($Analysis.PortableEvidence -and $Analysis.PortableEvidence.RecommendedPackageDependencyIds.Count -gt 0) {
            $Analysis.SuggestedNextSteps += "Portable evidence: static dependency evidence maps to package dependencies: $($Analysis.PortableEvidence.RecommendedPackageDependencyIds -join ', ')."
          }
          if (@($Analysis.Diagnostics | Where-Object Id -Like 'InstallerWrapper.*').Count -gt 0) {
            $Analysis.SuggestedNextSteps += 'Wrapper warning: the NSIS/Inno outer installer appears to contain nested installer payloads. Inspect the nested payload or use VM ARP-delta validation before setting AppsAndFeaturesEntries.'
          }
          $Analysis.SuggestedNextSteps += 'Use high-confidence parser results first. Use heuristic candidates only to choose which family-specific static or VM validation to run next.'
          $Analysis.SuggestedNextSteps += 'For generic EXE families, confirm silent switches and visible ARP entries in a VM unless publisher docs or existing manifest evidence is exact.'
        } finally {
          if ($ProbeContext) { $ProbeContext.Dispose() }
          foreach ($Context in $ParserContexts.Values) { Close-InstallerArchiveRange -Context $Context.ArchiveContext }
        }
      }
      'AppInstaller' {
        $Analysis.SuggestedNextSteps += '.appinstaller is not accepted by winget-pkgs manifests. Parse its XML and analyze the referenced MSIX/AppX package instead.'
      }
      'HTMLDocument' {
        $Analysis.Diagnostics += New-InstallerDiagnostic -Id 'InstallerArtifact.HtmlResponse' -Source 'InstallerAnalyzer' -Message 'The downloaded response is an HTML document, not an installer.' -Kind Invalid -Areas Detection, Installability
        $Analysis.SuggestedNextSteps += 'Retry the official installer URL or inspect its redirect, authentication, and rate-limit behavior.'
      }
      default {
        $Analysis.SuggestedNextSteps += 'Unknown file signature; inspect as archive or PE manually before choosing a installer type.'
      }
    }

    # Non-PE parsers already operate on decisive container evidence. Project
    # their successful family result into the same confirmed-family contract.
    if ($FileType.Type -cne 'PE') {
      foreach ($ParserResult in @($Analysis.ParserResults | Where-Object { $_.Success -and $_.Result })) {
        $FamilyProperty = $ParserResult.Result.PSObject.Properties['Family']
        if ($null -eq $FamilyProperty -or [string]::IsNullOrWhiteSpace([string]$FamilyProperty.Value)) { continue }
        $Analysis.DetectedFamilies += [pscustomobject][ordered]@{
          Family           = [string]$FamilyProperty.Value
          Confidence       = 'high'
          EvidenceKind     = 'Parser'
          ValidationStatus = 'ConfirmedParser'
          IsOuterContainer = $true
          ParserName       = [string]$ParserResult.Name
          MatchedMarkers   = @()
        }
      }
      $Analysis.DetectedFamilies = @($Analysis.DetectedFamilies | Group-Object Family | ForEach-Object { $_.Group | Select-Object -First 1 })
    }

    # Parser results remain context-neutral. The analyzer is the first concrete
    # workflow boundary, so it resolves all nested and detector diagnostics for
    # a complete static-analysis report only after every family has run.
    $RawDiagnostics = [Collections.Generic.List[object]]::new()
    foreach ($Diagnostic in @($Analysis.Diagnostics)) { if ($Diagnostic) { $RawDiagnostics.Add($Diagnostic) } }
    foreach ($ParserResult in @($Analysis.ParserResults)) {
      if (($FileType.Type -cne 'PE' -or $ParserResult.Success) -and $ParserResult.PSObject.Properties['Diagnostics']) {
        foreach ($Diagnostic in @($ParserResult.Diagnostics)) { if ($Diagnostic) { $RawDiagnostics.Add($Diagnostic) } }
      }
      if ($ParserResult.Success -and $ParserResult.Result) {
        if ($ParserResult.Result.PSObject.Properties['Diagnostics']) {
          foreach ($Diagnostic in @($ParserResult.Result.Diagnostics)) { if ($Diagnostic) { $RawDiagnostics.Add($Diagnostic) } }
        }
        if ($ParserResult.Result.PSObject.Properties['Metadata']) {
          if ($ParserResult.Result.Metadata -and $ParserResult.Result.Metadata.PSObject.Properties['Diagnostics']) {
            foreach ($Diagnostic in @($ParserResult.Result.Metadata.Diagnostics)) { if ($Diagnostic) { $RawDiagnostics.Add($Diagnostic) } }
          }
        }
      }
    }
    foreach ($RejectedCandidate in @($Analysis.RejectedCandidates)) {
      foreach ($Diagnostic in @($RejectedCandidate.Diagnostics)) { if ($Diagnostic) { $RawDiagnostics.Add($Diagnostic) } }
    }
    if ($Analysis.PortableEvidence -and $Analysis.PortableEvidence.PSObject.Properties['Diagnostics']) {
      foreach ($Diagnostic in @($Analysis.PortableEvidence.Diagnostics)) { if ($Diagnostic) { $RawDiagnostics.Add($Diagnostic) } }
    }
    $Analysis.Diagnostics = @(Resolve-InstallerDiagnostics -Diagnostic $RawDiagnostics.ToArray() -Scenario FullAnalysis)
    $Analysis.HasWarningDiagnostics = @($Analysis.Diagnostics | Where-Object Level -EQ Warning).Count -gt 0
    $Analysis.HasErrorDiagnostics = @($Analysis.Diagnostics | Where-Object Level -EQ Error).Count -gt 0
    $Analysis.HasBlockingDiagnostics = @($Analysis.Diagnostics | Where-Object IsBlocking).Count -gt 0

    [pscustomobject]$Analysis
  }
}

function Get-InstallerAnalysis {
  <#
  .SYNOPSIS
    Statically identify and summarize a Windows installer.
  .PARAMETER Path
    The installer path to inspect.
  .PARAMETER ScanBytes
    Total byte budget used for bounded multi-window string heuristics.
  .PARAMETER ExtractEmbeddedMsi
    Also extract embedded MSI metadata from supported wrappers.
  .PARAMETER CommandLine
    Virtual command line for NSIS simulation and Dell vendor argument routing.
  .PARAMETER Scope
    Optional installation scope ('user' or 'machine') forwarded to scope-aware parsers such as NSIS.
  .PARAMETER SkipAuthenticode
    Skip outer PE/package Authenticode signature inspection. MSIX/AppX packages still retain mandatory signature validation inside Invoke-InstallerMsixAnalysis.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName)][string]$Path,
    [ValidateRange(4096, 268435456)][int64]$ScanBytes = ([int64]$script:AnalysisConfiguration['ScanBytes']),
    [switch]$ExtractEmbeddedMsi,
    [AllowEmptyString()][string]$CommandLine = '',
    [ValidateSet('user', 'machine')][string]$Scope,
    [ValidateSet('x86', 'x64', 'arm', 'arm64', 'neutral')][string]$Architecture,
    [AllowNull()][AllowEmptyString()][string]$Locale,
    [switch]$SkipHash,
    [switch]$SkipAuthenticode,
    [switch]$SkipPortableEvidence,
    [switch]$SkipPayloadAnalysis,
    [switch]$SkipHeuristicOnConfirmedContainer
  )
  process {
    $CoreArguments = @{
      Path                              = $Path
      ScanBytes                         = $ScanBytes
      ExtractEmbeddedMsi                = $ExtractEmbeddedMsi.IsPresent
      CommandLine                       = $CommandLine
      SkipHash                          = $SkipHash.IsPresent
      SkipAuthenticode                  = $SkipAuthenticode.IsPresent
      SkipPortableEvidence              = $SkipPortableEvidence.IsPresent
      SkipPayloadAnalysis               = $SkipPayloadAnalysis.IsPresent
      SkipHeuristicOnConfirmedContainer = $SkipHeuristicOnConfirmedContainer.IsPresent
    }
    if (-not [string]::IsNullOrWhiteSpace($Scope)) { $CoreArguments.Scope = $Scope }
    if (-not [string]::IsNullOrWhiteSpace($Architecture)) { $CoreArguments.Architecture = $Architecture }
    if (-not [string]::IsNullOrWhiteSpace($Locale)) { $CoreArguments.Locale = $Locale }
    Invoke-InstallerAnalysisCore @CoreArguments
  }
}

if (Get-Command -Name Register-InstallerNestedAnalyzer -ErrorAction Ignore) {
  Register-InstallerNestedAnalyzer -Mode 'Generic' -Handler { param($Arguments) Get-InstallerAnalysis @Arguments }
}

Export-ModuleMember -Function Get-InstallerAnalysis, Set-WinGetAnalysisRuntimeState
