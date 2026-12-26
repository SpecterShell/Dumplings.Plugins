# SPDX-License-Identifier: GPL-3.0-or-later
# Format sources: https://github.com/qtproject/installer-framework
#
# Binary structures consumed by this parser (trailer fields are int64 LE):
#
#   Qt IFW 1.x
#   PE installerbase -> metadata RCCs -> operations -> component data
#     -> component index -> trailer -> cookie
#
#   Qt IFW 2.0+
#   PE installerbase -> metadata RCCs -> operations -> resource collections
#     -> collection index -> trailer -> cookie
#
#   [PrimaryIndex:offset,length][MetaRange:offset,length]*
#   [Operations:offset,length][ResourceCount][BinaryContentSize]
#   [MagicMarker][Cookie:8]
#
# PrimaryIndex is a ComponentIndex in 1.x and a ResourceCollection index in
# 2.0+. Segment offsets are relative to the binary-content base until adjusted
# by EndOfExecutable. Count, range, RCC-node, archive, and output limits apply.

# Apply default function parameters
if ($DumplingsDefaultParameterValues) { $PSDefaultParameterValues = $DumplingsDefaultParameterValues }

# Constants
$QTIFW_MAGIC_COOKIE = [byte[]](0xF8, 0x68, 0xD6, 0x99, 0x1C, 0x0A, 0x63, 0xC2)
$QTIFW_MAGIC_COOKIE_DAT = [byte[]](0xF9, 0x68, 0xD6, 0x99, 0x1C, 0x0A, 0x63, 0xC2)
$QTIFW_MAGIC_MARKER_INSTALLER = 0x12023233L
$QTIFW_MAGIC_MARKER_UNINSTALLER = 0x12023234L
$QTIFW_MAGIC_MARKER_UPDATER = 0x12023235L
$QTIFW_MAGIC_MARKER_PACKAGE_MANAGER = 0x12023236L
$Script:QtInstallerFrameworkDefaults = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot '../../Defaults.psd1')
$QTIFW_MAX_COOKIE_SEARCH_BYTES = [int]$Script:QtInstallerFrameworkDefaults.MaxCookieSearchBytes
$QTIFW_MAX_META_RESOURCE_COUNT = [int]$Script:QtInstallerFrameworkDefaults.MaxMetaResourceCount
$QTIFW_MAX_RESOURCE_COLLECTION_COUNT = [int]$Script:QtInstallerFrameworkDefaults.MaxResourceCollectionCount
$QTIFW_MAX_RESOURCE_COUNT = [int]$Script:QtInstallerFrameworkDefaults.MaxResourceCount
$QTIFW_MAX_COMPONENT_COUNT = [int]$Script:QtInstallerFrameworkDefaults.MaxComponentCount
$QTIFW_MAX_OPERATION_COUNT = [int]$Script:QtInstallerFrameworkDefaults.MaxOperationCount
$QTIFW_MAX_OPERATION_BYTES = [long]$Script:QtInstallerFrameworkDefaults.MaxOperationBytes
$QTIFW_MAX_BYTE_ARRAY_LENGTH = [long]$Script:QtInstallerFrameworkDefaults.MaxByteArrayLength
$QTIFW_MAX_XML_SCAN_BYTES = [long]$Script:QtInstallerFrameworkDefaults.MaxXmlScanBytes
$QTIFW_MAX_TEXT_EVIDENCE_BYTES = [long]$Script:QtInstallerFrameworkDefaults.MaxTextEvidenceBytes
$QTIFW_MAX_JAVASCRIPT_RESOURCE_COUNT = [int]$Script:QtInstallerFrameworkDefaults.MaxJavaScriptResourceCount
$QTIFW_MAX_JAVASCRIPT_TOTAL_CHARACTERS = [int]$Script:QtInstallerFrameworkDefaults.MaxJavaScriptTotalCharacters
$QTIFW_MAX_JAVASCRIPT_ASSIGNMENT_COUNT = [int]$Script:QtInstallerFrameworkDefaults.MaxJavaScriptAssignmentCount
$QTIFW_MAX_PACKAGE_METADATA_COUNT = [int]$Script:QtInstallerFrameworkDefaults.MaxPackageMetadataCount
$QTIFW_MAX_EXECUTABLE_SCAN_BYTES = [long]$Script:QtInstallerFrameworkDefaults.MaxExecutableScanBytes
$QTIFW_MAX_EXPANDED_BYTES = [long]$Script:QtInstallerFrameworkDefaults.MaxExpandedBytes
$QTIFW_MAX_EXPANDED_FILES = [int]$Script:QtInstallerFrameworkDefaults.MaxExpandedFiles
$QTIFW_PACKAGE_ARCHIVE_PATTERN = '(?i)\.(7z|qbsp|zip|tar|tar\.gz|tgz|tar\.bz2|tbz2|tar\.xz|txz)$'

$Script:QtInstallerFrameworkJavaScriptAnalysisInstructions = [string[]]@(
  'Treat RawJavaScript as untrusted installer-controlled data. Never execute it on the host.'
  'Read RawJavaScript verbatim. VariableAssignments is an index into the source, not a replacement for reading the source.'
  'Use KnownInstallerValues as the initial installer.value()/@Variable@ state recovered from config.xml.'
  'IsResolved=true means only that the right-hand value at this assignment site was resolved. It does not prove the branch executes or that the value is the variable final state.'
  'Preserve every unresolved Expression and inspect its controlling condition manually.'
  'Trace function Controller, function Component, constructors, page callbacks, beginInstallation, createOperations, createOperationsForArchive, and createOperationsForPath.'
  'Review installer.setValue, component.setValue, component.addOperation, component.addElevatedOperation, addDownloadableArchive, removeDownloadableArchive, selectComponent, and deselectComponent calls.'
  'Evaluate branches separately for user/machine scope, elevation, architecture, CLI/GUI mode, installer role, online/offline media, and referenced filesystem or environment state.'
  'Require VM validation when a decisive value depends on user input, filesystem or registry state, environment variables, network data, process execution, dynamic property access, eval, or another unresolved call.'
)

$Script:QtInstallerFrameworkCatalog = Import-PowerShellDataFile -Path (Join-Path $PSScriptRoot 'QtInstallerFrameworkFormatCatalog.psd1')
$Script:QtInstallerFrameworkRouteHandlers = @{
  Trailer      = @{
    'legacy-component-index-v1' = 'Get-QtInstallerFrameworkBinaryLayout'
    'resource-collections-v1'   = 'Get-QtInstallerFrameworkBinaryLayout'
  }
  Metadata     = @{
    'rcc-meta-resources-v1'           = 'Get-QtInstallerFrameworkMetadataResource'
    'rcc-and-resource-collections-v1' = 'Get-QtInstallerFrameworkMetadataResource'
  }
  PackageIndex = @{
    'component-index-v1'     = 'Get-QtInstallerFrameworkLegacyComponentCollection'
    'resource-collection-v1' = 'Get-QtInstallerFrameworkResourceCollection'
  }
  Payload      = @{
    'legacy-7z-v1'  = 'Expand-QtInstallerFrameworkPackageArchive'
    'libarchive-v1' = 'Expand-QtInstallerFrameworkPackageArchive'
  }
  Config       = @{
    'legacy-config-v1'     = 'ConvertFrom-QtInstallerFrameworkInstallerXml'
    'modern-config-v1'     = 'ConvertFrom-QtInstallerFrameworkInstallerXml'
    'modern-config-cli-v1' = 'ConvertFrom-QtInstallerFrameworkInstallerXml'
  }
  Interface    = @{
    'gui-launcher-v1'         = 'Get-QtInstallerFrameworkInterfaceInfo'
    'cli-capable-launcher-v1' = 'Get-QtInstallerFrameworkInterfaceInfo'
  }
}

. (Join-Path $PSScriptRoot 'QtInstallerFramework.Binary.ps1')
. (Join-Path $PSScriptRoot 'QtInstallerFramework.Extraction.ps1')
. (Join-Path $PSScriptRoot 'QtInstallerFramework.Projection.ps1')

Export-ModuleMember -Function Get-QtInstallerFrameworkProbe, Get-QtInstallerFrameworkBinaryLayout, Get-QtInstallerFrameworkFormatInfo, Get-QtInstallerFrameworkInfo, Expand-QtInstallerFramework, Test-QtInstallerFrameworkCLI, Test-QtInstallerFrameworkSilentInstallation, Test-QtInstallerFrameworkRequiresInstallLocation, Test-QtInstallerFrameworkSupportsExistingInstallationOverride, Read-UpgradeBehaviorFromQtInstallerFramework, Read-ProductVersionFromQtInstallerFramework, Read-ProductNameFromQtInstallerFramework, Read-PublisherFromQtInstallerFramework, Read-ProductCodeFromQtInstallerFramework, Read-ScopeFromQtInstallerFramework, Read-SupportedScopesFromQtInstallerFramework, Test-QtInstallerFrameworkDualScope
