# SPDX-License-Identifier: GPL-3.0-or-later
# Internal Inno implementation. See Inno.psm1 for format sources and the binary layout.
# Pass parsed contexts explicitly and keep caller-owned streams local.

# Inno format implementation, imported locally by the public facade.

if ($DumplingsDefaultParameterValues) { $PSDefaultParameterValues = $DumplingsDefaultParameterValues }

$INNO_SETUP_ID_SIZE = 64

$INNO_SETUP_LDR_OFFSET_TABLE_RESOURCE = 11111

$INNO_RT_RCDATA = 10

$INNO_SIGNATURE_PATTERN = '^(?<Prefix>Inno Setup Setup Data|My Inno Setup Extensions Setup Data) \((?<Version>[^)]+)\)(?: \((?<Unicode>[uU])\))?(?<Suffix>.*)$'

$INNO_OFFSET_TABLE_ID = [System.Text.Encoding]::ASCII.GetString([byte[]](0x72, 0x44, 0x6C, 0x50, 0x74, 0x53, 0xCD, 0xE6, 0xD7, 0x7B, 0x0B, 0x2A))

$INNO_LEGACY_LOADER_HEADER_OFFSET = 0x30

$INNO_LEGACY_LOADER_HEADER_ID = 0x6F6E6E49

$INNO_LEGACY_OFFSET_TABLE_IDS = @{
  'rDlPtS02' = 'legacy-s02'
  'rDlPtS04' = 'legacy-s04'
  'rDlPtS05' = 'legacy-s05'
  'rDlPtS06' = 'legacy-s06'
  'rDlPtS07' = 'legacy-s07'
}

$INNO_ENCRYPTION_HEADER_SIZE_6500 = 49

$INNO_MAX_CHUNK_SIZE = 4096

$Script:InnoDefaults = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot '../../Defaults.psd1')
$INNO_MAX_DECOMPRESSED_BLOCK_SIZE = [int]$Script:InnoDefaults.MaximumDecompressedBlockSize
$INNO_MAX_ENTRY_STRING_SIZE = [int]$Script:InnoDefaults.MaximumEntryStringSize
$INNO_MAX_FILE_ENTRY_PATH_SCAN = [int]$Script:InnoDefaults.MaximumFileEntryPathScan
$Script:InnoInvalidFilePathCharacter = [regex]::new('[\p{Cc}\uFFFD]', [Text.RegularExpressions.RegexOptions]::Compiled)
$INNO_MAX_COMPILED_CODE_SIZE = [int]$Script:InnoDefaults.MaximumCompiledCodeSize

$INNO_LEAD_BYTES_SIZE = 32

$Script:InnoFormatCatalog = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot 'InnoFormatCatalog.psd1') -SkipLimitCheck

$Script:InnoResourceOffsetTableRoutes = @{
  1 = [pscustomobject]@{ Route = 'resource-v1'; MinimumSize = 44; CrcOffset = 40; CrcLength = 40; IntegerSize = 4; Signed = $false; TotalSizeOffset = 16; Offset0Offset = 32; Offset1Offset = 36 }
  2 = [pscustomobject]@{ Route = 'resource-v2'; MinimumSize = 64; CrcOffset = 60; CrcLength = 60; IntegerSize = 8; Signed = $true; TotalSizeOffset = 16; Offset0Offset = 40; Offset1Offset = 48 }
}

$Script:InnoLegacyOffsetTableRoutes = @{
  'legacy-s02' = [pscustomobject]@{ MinimumSize = 44; CrcOffset = $null; CrcLength = 0; TotalSizeOffset = 12; Offset0Offset = 36; Offset1Offset = 40 }
  'legacy-s04' = [pscustomobject]@{ MinimumSize = 40; CrcOffset = $null; CrcLength = 0; TotalSizeOffset = 12; Offset0Offset = 32; Offset1Offset = 36 }
  'legacy-s05' = [pscustomobject]@{ MinimumSize = 40; CrcOffset = $null; CrcLength = 0; TotalSizeOffset = 12; Offset0Offset = 32; Offset1Offset = 36 }
  'legacy-s06' = [pscustomobject]@{ MinimumSize = 44; CrcOffset = 40; CrcLength = 40; TotalSizeOffset = 12; Offset0Offset = 32; Offset1Offset = 36 }
  'legacy-s07' = [pscustomobject]@{ MinimumSize = 40; CrcOffset = 36; CrcLength = 36; TotalSizeOffset = 12; Offset0Offset = 28; Offset1Offset = 32 }
}

. (Join-Path $PSScriptRoot 'InnoFormat.Catalog.ps1')
. (Join-Path $PSScriptRoot 'InnoFormat.Header.ps1')
. (Join-Path $PSScriptRoot 'InnoFormat.Records.ps1')

Export-ModuleMember -Function Copy-InnoCatalogMap, Test-InnoCatalogDelta, Resolve-InnoCatalogFormat, Copy-InnoResolvedCatalogFormat, Test-InnoResToolsEdition, Import-InnoCallTransform, Get-InstallerCrc32, Get-InnoResourceBytes, Read-InnoOffsetTableInteger, Get-InnoOffsetTable, Get-InnoVersionNumber, Get-InnoSignatureInfo, Get-InnoLayout, Get-InnoAnalysisContext, Get-InnoAnsiEncoding, Read-InnoReaderStrings, Test-InnoCompressedBlockHeader, Expand-InnoLzmaBytes, Expand-InnoLzma2Bytes, Read-InnoCompressedBlock, Read-InnoLegacyCompressedBlock, Read-InnoMetadataBlock, Read-InnoSetupEncryptionHeader, Get-InnoHeaderBlockInfo, Get-InnoHeaderBlock, Read-InnoWideStrings, Read-InnoAnsiStrings, Read-InnoHeaderData, Get-InnoPEInfo, Get-InnoHeaderArchitectureData, ConvertTo-InnoArchitectureExpressionToken, Test-InnoArchitectureIdentifier, Test-InnoArchitectureExpression, Get-InnoBooleanDirectiveInfo, Resolve-InnoBooleanDirective, Get-InnoAppsAndFeaturesEntryInfo, Get-InnoUnsupportedArchitectureList, Get-InnoSupportedArchitectureList, Read-InnoHeaderFixedData, Convert-InnoPrivilegeToScope, Find-InnoConstantEnd, Get-InnoStaticStringInfo, Get-InnoArchitectureConstantRequirement, ConvertFrom-InnoEscapedString, Get-InnoDefaultDirectoryConstantMap, Get-InnoUninstallRegKeyBaseName, Get-InnoProductCode, Resolve-InnoDefaultDirectory, Test-InnoResolvedValue, Assert-InnoCatalogLayout, Resolve-InnoParsedLayout, ConvertFrom-InnoVersion5FileLocationFlags, Get-InnoExtractionHeader, Read-InnoFileEntryAtOffset, Get-InnoFileEntries, Read-InnoCatalogRecord, Read-InnoCatalogRecordTable, ConvertFrom-InnoRegistryRootKey, ConvertFrom-InnoRegistryRecord, Get-InnoPostFileRecordInfo, Get-InnoRegistryAssociationInfo, Find-InnoFileEntry, ConvertFrom-InnoFileLocationFlags, Read-InnoFileLocation
