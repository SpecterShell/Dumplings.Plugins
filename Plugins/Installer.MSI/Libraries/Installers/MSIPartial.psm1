#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

Import-Module (Join-Path $PSScriptRoot 'MsiSnapshot.psm1') -Scope Local -ErrorAction Stop

$Script:MsiReaderDefaultOptions = @{
  MaximumReadBytes                  = 8388608
  StreamExportMaximumBytes          = 134217728
  StreamExportMaximumReadBytes      = 167772160
  ExtractionMaximumExpandedBytes    = 4294967296L
  ExtractionMaximumDecodedBytes     = 4294967296L
  ExtractionCatalogMaximumReadBytes = 33554432
  ExtractionMaximumCabinetEntries   = 65536
  ConditionMaximumTokenCount        = 1024
  ConditionMaximumDepth             = 64
}
$Script:MsiReaderActiveOptions = $Script:MsiReaderDefaultOptions.Clone()

function Get-MsiReaderDefaults {
  <#
  .SYNOPSIS
    Return the active configurable limit defaults for Installer.MSI.
  #>
  [OutputType([hashtable])]
  param ()
  return $Script:MsiReaderActiveOptions
}

function Set-MsiReaderDefaults {
  <#
  .SYNOPSIS
    Apply plugin configuration overrides to Installer.MSI defaults and return the previous snapshot.
  .PARAMETER Configuration
    Optional key-value overrides matching Installer.MSI Defaults.psd1 keys.
  #>
  [OutputType([hashtable])]
  param ([AllowNull()][Collections.IDictionary]$Configuration)
  $Previous = $Script:MsiReaderActiveOptions.Clone()
  $Next = $Script:MsiReaderDefaultOptions.Clone()
  if ($null -ne $Configuration) {
    foreach ($Key in $Script:MsiReaderDefaultOptions.Keys) {
      if ($Configuration.Contains($Key) -and $null -ne $Configuration[$Key]) {
        $Next[$Key] = $Configuration[$Key]
      }
    }
  }
  $Script:MsiReaderActiveOptions = $Next
  return $Previous
}

function Initialize-MsiManagedReader {
  $SourceRoot = Join-Path $PSScriptRoot '../../Source/Managed/MSI'
  $Sources = @(
    'MsiCompoundMember.cs', 'MsiPartialReader.cs', 'MsiStringPool.cs', 'MsiSummaryInformation.cs',
    'MsiTableCatalogReader.cs', 'MsiTableDataReader.cs', 'MsiStreamCatalogReader.cs', 'MsiStreamExporter.cs',
    'MsiQueryReader.cs', 'MsiCompoundLayout.cs', 'MsiPatchCatalogReader.cs', 'MsiSafeWriter.cs',
    'MsiTransformReader.cs', 'MsiTransformSummaryReader.cs', 'MsiTransformApplicability.cs',
    'MsiStringPoolWriter.cs', 'MsiRowWriter.cs', 'MsiBatchWriter.cs', 'MsiTransformWriter.cs', 'MsiDirectoryWriter.cs',
    'MsiFluentQuery.cs', 'MsiSummaryWriter.cs', 'MsiCfbCaseMapping.cs', 'MsiBinaryWriter.cs', 'MsiTransformSchema.cs', 'MsiSchemaWriter.cs',
    'MsiTransformChainWriter.cs', 'MsiCompoundWriter.cs', 'MsiTransformGenerator.cs', 'MsiTransformView.cs', 'MsiPatchSequencer.cs', 'MsiPatchUpgradeSequencer.cs',
    'MsiSnapshotProjector.cs', 'MsiDatabaseValidator.cs'
  ) | ForEach-Object { Join-Path $SourceRoot $_ }
  $null = Import-InstallerManagedSource -Path $Sources -TypeName 'Dumplings.WindowsInstaller.Partial.MsiPartialReader'
}

function Complete-MsiTableName {
  param(
    [string]$WordToComplete,
    [Collections.IDictionary]$FakeBoundParameters,
    [switch]$PatchTables
  )

  $Prefix = if ($null -eq $WordToComplete) { '' } else { $WordToComplete.Trim("'", '"') }
  $Standard = if ($PatchTables) {
    [ordered]@{
      MsiPatchMetadata        = 'Patch identity, display name, classification, and target metadata'
      MsiPatchSequence        = 'Patch family sequencing and superseding order'
      MsiPatchHeaders         = 'Binary patch header metadata'
      MsiPatchCertificate     = 'Digital certificates referenced by the patch'
      MsiPatchOldAssemblyFile = 'Previous assembly files updated by the patch'
      MsiPatchOldAssemblyName = 'Previous assembly names updated by the patch'
      MsiDigitalCertificate   = 'Embedded digital certificate blobs'
      MsiDigitalSignature     = 'Digital signatures covering patch streams'
    }
  } else {
    [ordered]@{
      Property               = 'Package properties (ProductName, ProductVersion, ProductCode, UpgradeCode, Manufacturer)'
      File                   = 'Installed files, sizes, versions, languages, and sequence numbers'
      Component              = 'Atomic installation components, GUIDs, conditions, and key paths'
      Directory              = 'Directory tree layout and default folder names'
      Feature                = 'Installable features, titles, levels, and parent hierarchy'
      FeatureComponents      = 'Mapping between features and their member components'
      Registry               = 'Registry keys and values written or removed during installation'
      Upgrade                = 'UpgradeCode ranges and version rules for major upgrades'
      Media                  = 'Cabinet and disk layout metadata for packaged files'
      Binary                 = 'Embedded binary streams (DLLs, scripts, icons, dialogs)'
      CustomAction           = 'Custom action types, sources, and target commands'
      Shortcut               = 'Start Menu, Desktop, and advertised shortcuts'
      InstallExecuteSequence = 'Ordered standard and custom actions during installation execution'
      InstallUISequence      = 'Ordered UI actions and dialogs during interactive installation'
      AdminExecuteSequence   = 'Ordered actions during administrative installation'
      LaunchCondition        = 'Prerequisite boolean conditions checked before installation'
      AppSearch              = 'System searches populating properties from registry/files/INI'
      RegLocator             = 'Registry search definitions referenced by AppSearch'
      Signature              = 'File signature criteria referenced by AppSearch'
      MsiAssembly            = 'Win32 and .NET assembly registration metadata'
      ServiceInstall         = 'Windows services registered by components'
      ServiceControl         = 'Windows service start/stop/delete operations'
      Icon                   = 'Embedded icon streams referenced by shortcuts and ARP'
      Class                  = 'COM CLSID registrations'
      ProgId                 = 'COM ProgID registrations'
      Extension              = 'File extension associations'
      Verb                   = 'Shell command verbs for file extensions'
      Environment            = 'Environment variable modifications'
      RemoveFile             = 'Files explicitly removed during install or uninstall'
      CreateFolder           = 'Empty directories explicitly created during installation'
    }
  }

  $Seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  $Results = [Collections.Generic.List[System.Management.Automation.CompletionResult]]::new()

  # Fast bounded live table inspection only when the managed reader is already loaded (cold-safe).
  if (-not $PatchTables -and $FakeBoundParameters -and $FakeBoundParameters.Contains('Path')) {
    $CatalogType = 'Dumplings.WindowsInstaller.Partial.MsiTableCatalogReader' -as [type]
    $RawPath = [string]$FakeBoundParameters['Path']
    if ($null -ne $CatalogType -and -not [string]::IsNullOrWhiteSpace($RawPath)) {
      $CandidatePath = $RawPath.Trim("'", '"')
      try {
        $Resolved = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($CandidatePath)
        if ([IO.File]::Exists($Resolved) -and [IO.Path]::GetExtension($Resolved) -ieq '.msi') {
          $Fs = [IO.File]::Open($Resolved, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
          try {
            $Catalog = $CatalogType::Read($Fs, 0L, $null, 262144)
            if ($Catalog -and $Catalog.Status -ceq 'Complete' -and $Catalog.Tables) {
              $FileName = [IO.Path]::GetFileName($Resolved)
              foreach ($Tbl in $Catalog.Tables) {
                $Name = [string]$Tbl.Name
                if ([string]::IsNullOrEmpty($Name) -or -not $Seen.Add($Name)) { continue }
                if ([string]::IsNullOrEmpty($Prefix) -or $Name -like "$Prefix*") {
                  $Tip = if ($Standard.Contains($Name)) { "$($Standard[$Name]) [present in $FileName]" } else { "Table present in $FileName" }
                  $Results.Add([System.Management.Automation.CompletionResult]::new($Name, $Name, [System.Management.Automation.CompletionResultType]::ParameterValue, $Tip))
                }
              }
            }
          } finally { $Fs.Dispose() }
        }
      } catch {
        $null = $_
      }
    }
  }

  foreach ($Key in $Standard.Keys) {
    if (-not $Seen.Add($Key)) { continue }
    if ([string]::IsNullOrEmpty($Prefix) -or $Key -like "$Prefix*") {
      $Results.Add([System.Management.Automation.CompletionResult]::new($Key, $Key, [System.Management.Automation.CompletionResultType]::ParameterValue, $Standard[$Key]))
    }
  }

  $Results
}

function Complete-MsiCodePage {
  param([string]$WordToComplete)

  $Prefix = if ($null -eq $WordToComplete) { '' } else { $WordToComplete.Trim("'", '"') }
  $CodePages = [ordered]@{
    '0'     = 'Neutral (ASCII-only, language-independent database)'
    '1252'  = 'Windows-1252 (Western European / ANSI default)'
    '65001' = 'UTF-8 (Unicode)'
    '932'   = 'Shift-JIS (Japanese)'
    '936'   = 'GBK (Simplified Chinese)'
    '950'   = 'Big5 (Traditional Chinese)'
    '949'   = 'Unified Hangul (Korean)'
    '1250'  = 'Windows-1250 (Central European)'
    '1251'  = 'Windows-1251 (Cyrillic)'
    '1253'  = 'Windows-1253 (Greek)'
    '1254'  = 'Windows-1254 (Turkish)'
  }
  foreach ($Key in $CodePages.Keys) {
    if ([string]::IsNullOrEmpty($Prefix) -or $Key -like "$Prefix*") {
      [System.Management.Automation.CompletionResult]::new($Key, "$Key - $($CodePages[$Key])", [System.Management.Automation.CompletionResultType]::ParameterValue, $CodePages[$Key])
    }
  }
}

function Complete-MsiRowFilterOperator {
  param([string]$WordToComplete)

  $Prefix = if ($null -eq $WordToComplete) { '' } else { $WordToComplete.Trim("'", '"') }
  $Operators = [ordered]@{
    Eq        = 'Equal (ordinal string or exact integer comparison)'
    Ne        = 'Not equal (null cells never match)'
    Lt        = 'Less than (ordinal string or integer comparison)'
    Le        = 'Less than or equal'
    Gt        = 'Greater than'
    Ge        = 'Greater than or equal'
    IsNull    = 'Cell is null (omit -Value)'
    IsNotNull = 'Cell is not null (omit -Value)'
  }
  foreach ($Key in $Operators.Keys) {
    if ([string]::IsNullOrEmpty($Prefix) -or $Key -like "$Prefix*") {
      [System.Management.Automation.CompletionResult]::new($Key, $Key, [System.Management.Automation.CompletionResultType]::ParameterValue, $Operators[$Key])
    }
  }
}

function Get-MsiPartialInfo {
  <#
  .SYNOPSIS
    Read selected values from a base MSI database's Property table as static evidence.
  .PARAMETER Stream
    Caller-owned readable, seekable stream. Its position is restored and it is never closed.
  .PARAMETER Offset
    Zero-based byte offset of the compound file, defaulting to zero regardless of stream position.
  .PARAMETER Length
    Byte length of the enclosing member. If omitted, the member extends to the end of the stream.
  .PARAMETER MaximumReadBytes
    Cumulative bytes the parser can read from the supplied stream, including CFB allocation metadata.
    A range-backed stream must independently limit fetched bytes, request count and timeout.
  .PARAMETER IncludeSummaryInformation
    Also read the root SummaryInformation stream, capped at 64 KiB and within MaximumReadBytes.
    Template, architecture, revision, package code, and creating application are static evidence.
  .OUTPUTS
    MsiPartialInfo with Status Complete or Incomplete. Incomplete results have a reason and null
    Metadata. Complete applies only to the requested base database evidence, without transforms,
    installation scope inference, signature verification or validation of the whole package.
  #>
  [CmdletBinding()]
  [OutputType('Dumplings.WindowsInstaller.Partial.MsiPartialInfo')]
  param (
    [Parameter(Mandatory, Position = 0)][IO.Stream]$Stream,
    [ValidateRange(0, [long]::MaxValue)][long]$Offset = 0,
    [ValidateRange(0, [long]::MaxValue)][long]$Length,
    [ValidateRange(1, 33554432)][int]$MaximumReadBytes = [int](Get-MsiReaderDefaults).MaximumReadBytes,
    [switch]$IncludeSummaryInformation
  )

  Initialize-MsiManagedReader
  $MemberLength = if ($PSBoundParameters.ContainsKey('Length')) { $Length }
  [Dumplings.WindowsInstaller.Partial.MsiPartialReader]::Read($Stream, $Offset, $MemberLength, $MaximumReadBytes, $IncludeSummaryInformation.IsPresent)
}

function Get-MsiPartialInspection {
  <#
  .SYNOPSIS
    Return grouped base-MSI metadata using the family partial-evidence contract.
  .PARAMETER Stream
    Borrowed readable, seekable source. Its position and ownership are preserved.
  .PARAMETER Offset
    Absolute byte offset of the MSI member, independent of the current position.
  .PARAMETER Length
    Member length in bytes. Defaults to the remainder of the source after Offset.
  .PARAMETER MaximumReadBytes
    Cumulative logical read budget. Configure HTTP transport limits separately.
  .PARAMETER IncludeSummaryInformation
    Read the bounded SummaryInformation stream as well as selected properties.
  .OUTPUTS
    Detached metadata groups and explicit requested, obtained and unavailable
    fields. Completion does not apply transforms or verify a whole-file hash.
  #>
  [CmdletBinding()]
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][IO.Stream]$Stream,
    [ValidateRange(0, [long]::MaxValue)][long]$Offset = 0,
    [ValidateRange(0, [long]::MaxValue)][long]$Length,
    [ValidateRange(1, 33554432)][int]$MaximumReadBytes = [int](Get-MsiReaderDefaults).MaximumReadBytes,
    [switch]$IncludeSummaryInformation
  )
  $Read = Get-MsiPartialInfo @PSBoundParameters
  $Fields = [string[]]@('Properties'; if ($IncludeSummaryInformation) { 'SummaryInformation' })
  $Values = $null
  if ($Read.Status -ceq 'Complete') {
    $Values = [ordered]@{ Properties = $Read.Metadata }
    if ($IncludeSummaryInformation) { $Values.SummaryInformation = $Read.SummaryInformation }
  }
  [pscustomobject][ordered]@{
    Status = $Read.Status; Reason = $Read.Reason; Diagnostic = $Read.Diagnostic
    EvidenceScope = 'BaseDatabase'; EvidenceOnly = $true; WholeFileVerified = $false; TransformsApplied = $false
    SourceRange       = [pscustomobject]@{ Offset = $Offset; Length = $PSBoundParameters.ContainsKey('Length') ? $Length : $Stream.Length - $Offset }
    RequestedFields   = $Fields
    ObtainedFields    = [string[]]($Values ? $Fields : @())
    UnavailableFields = [string[]]($Values ? @() : $Fields)
    BytesRead         = $Read.BytesRead
    Metadata          = $Values ? [pscustomobject]$Values : $null
  }
}

function Get-MsiTableCatalog {
  <#
  .SYNOPSIS
    Read persistent table and column definitions from a base MSI, without reading table data.
  .PARAMETER Stream
    Caller-owned readable, seekable stream. Left open at its original position.
  .PARAMETER Offset
    Byte offset of the MSI member in Stream.
  .PARAMETER Length
    Length of the MSI member in bytes. Defaults to the remaining stream length after Offset.
  .PARAMETER MaximumReadBytes
    Cumulative read budget for MSI catalog and allocation data.
  .OUTPUTS
    Complete returns raw names, one-based column ordinals, raw type words and storage classes.
    Incomplete returns a reason and no catalog. Reads only _Tables, _Columns and their shared
    strings, capped at 4096 table and 65536 column rows. No transforms or temporary columns.
  #>
  [CmdletBinding()]
  [OutputType('Dumplings.WindowsInstaller.Partial.MsiTableCatalogInfo')]
  param (
    [Parameter(Mandatory, Position = 0)][IO.Stream]$Stream,
    [ValidateRange(0, [long]::MaxValue)][long]$Offset = 0,
    [ValidateRange(0, [long]::MaxValue)][long]$Length,
    [ValidateRange(1, 33554432)][int]$MaximumReadBytes = [int](Get-MsiReaderDefaults).MaximumReadBytes
  )

  Initialize-MsiManagedReader
  $MemberLength = if ($PSBoundParameters.ContainsKey('Length')) { $Length }
  [Dumplings.WindowsInstaller.Partial.MsiTableCatalogReader]::Read($Stream, $Offset, $MemberLength, $MaximumReadBytes)
}

function Get-MsiTableData {
  <#
  .SYNOPSIS
    Decode requested persistent MSI tables without Windows Installer or reading binary payloads.
  .PARAMETER Stream
    Caller-owned readable, seekable stream, left open at its original position.
  .PARAMETER Table
    Exact case-sensitive table names, returned in requested order. A missing table fails the request.
  .PARAMETER Offset
    Zero-based byte offset of the MSI member.
  .PARAMETER Length
    Byte length of the MSI member, defaulting to the remaining stream length after Offset.
  .PARAMETER MaximumReadBytes
    Cumulative logical read budget, including the schema and shared string pool.
  .OUTPUTS
    MsiTableDataInfo. Complete contains named tables with Columns and Rows in schema order.
    Cells are strings, integers, nulls or MsiBinaryReference objects with logical StreamName.
    Incomplete contains a reason and no tables. No actions or transforms are applied.
  #>
  [CmdletBinding()]
  [OutputType('Dumplings.WindowsInstaller.Partial.MsiTableDataInfo')]
  param (
    [Parameter(Mandatory, Position = 0)][IO.Stream]$Stream,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Mod = Get-Module -Name 'MSIPartial' | Select-Object -First 1
        if ($Mod) { & $Mod { param($w, $f) Complete-MsiTableName -WordToComplete $w -FakeBoundParameters $f } $wordToComplete $fakeBoundParameters }
      })]
    [string[]]$Table,
    [ValidateRange(0, [long]::MaxValue)][long]$Offset = 0,
    [ValidateRange(0, [long]::MaxValue)][long]$Length,
    [ValidateRange(1, 33554432)][int]$MaximumReadBytes = [int](Get-MsiReaderDefaults).MaximumReadBytes
  )

  Initialize-MsiManagedReader
  $MemberLength = if ($PSBoundParameters.ContainsKey('Length')) { $Length }
  [Dumplings.WindowsInstaller.Partial.MsiTableCatalogReader]::ReadData($Stream, $Offset, $MemberLength, $MaximumReadBytes, $Table)
}

function Get-MsiStreamCatalog {
  <#
  .SYNOPSIS
    List exportable root streams in a base MSI without reading their payloads.
  .PARAMETER Stream
    Caller-owned readable, seekable stream. Left open at its original position.
  .PARAMETER Offset
    Zero-based byte offset of the MSI member in Stream.
  .PARAMETER Length
    Byte length of the MSI member, defaulting to the remaining stream after Offset.
  .PARAMETER MaximumReadBytes
    Cumulative logical source budget in bytes for allocation and directory metadata.
  .OUTPUTS
    An evidence-only result with an ordinally sorted Streams array on success.
    Names can be passed to Export-MsiStream. Tables, nested storages, and root
    names that cannot be selected by that exporter are omitted. Declared lengths
    do not attest to payload availability or integrity.
  #>
  [CmdletBinding()]
  [OutputType('Dumplings.WindowsInstaller.Partial.MsiStreamCatalogInfo')]
  param (
    [Parameter(Mandatory, Position = 0)][IO.Stream]$Stream,
    [ValidateRange(0, [long]::MaxValue)][long]$Offset = 0,
    [ValidateRange(0, [long]::MaxValue)][long]$Length,
    [ValidateRange(1, 33554432)][int]$MaximumReadBytes = [int](Get-MsiReaderDefaults).MaximumReadBytes
  )

  Initialize-MsiManagedReader
  $MemberLength = if ($PSBoundParameters.ContainsKey('Length')) { $Length }
  [Dumplings.WindowsInstaller.Partial.MsiStreamCatalogReader]::Read($Stream, $Offset, $MemberLength, $MaximumReadBytes)
}

function Export-MsiStream {
  <#
  .SYNOPSIS
    Copy one exact root stream from a base MSI to a new file without Windows Installer.
  .PARAMETER Stream
    Caller-owned readable, seekable stream. Left open at its original position.
  .PARAMETER Name
    Exact case-sensitive logical root name, such as Binary.ISSetup.dll, not an encoded
    directory name. OLE property-set names include their leading control character.
  .PARAMETER DestinationPath
    New literal filesystem path. Existing files are never overwritten.
  .PARAMETER Offset
    Zero-based byte offset of the MSI member.
  .PARAMETER Length
    Byte length of the MSI member, defaulting to the remaining stream length after Offset.
  .PARAMETER MaximumBytes
    Maximum output size, up to 128 MiB.
  .PARAMETER MaximumReadBytes
    Cumulative source byte budget including allocation metadata, up to 160 MiB.
  .PARAMETER AllowMissing
    Return no output and create no file if a validated MSI lacks the requested root stream.
    Invalid, truncated, and over-budget inputs still fail.
  .OUTPUTS
    The absolute destination path. Errors terminate the export and remove any partial output.
  #>
  [CmdletBinding()]
  [OutputType([string])]
  param (
    [Parameter(Mandatory)][IO.Stream]$Stream,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Name,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$DestinationPath,
    [ValidateRange(0, [long]::MaxValue)][long]$Offset = 0,
    [ValidateRange(0, [long]::MaxValue)][long]$Length,
    [ValidateRange(1, 134217728)][int]$MaximumBytes = [int](Get-MsiReaderDefaults).StreamExportMaximumBytes,
    [ValidateRange(1, 167772160)][int]$MaximumReadBytes = [int](Get-MsiReaderDefaults).StreamExportMaximumReadBytes,
    [switch]$AllowMissing
  )

  $Provider, $Drive = $null, $null
  $Resolved = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($DestinationPath, [ref]$Provider, [ref]$Drive)
  if ($Provider.Name -ne 'FileSystem') { throw "The destination is not in the FileSystem provider: $DestinationPath" }
  Initialize-MsiManagedReader
  $MemberLength = if ($PSBoundParameters.ContainsKey('Length')) { $Length }
  $OutputPath = [Dumplings.WindowsInstaller.Partial.MsiStreamExporter]::Export(
    $Stream, $Name, $Resolved, $Offset, $MemberLength, $MaximumBytes, $MaximumReadBytes, $AllowMissing.IsPresent)
  if ($null -ne $OutputPath) { $OutputPath }
}

function Get-MsiStaticSnapshot {
  <#
  .SYNOPSIS
    Read a detached classifier snapshot from a base MSI without Windows Installer.
  .PARAMETER Stream
    Caller-owned readable, seekable stream. Left open at its original position.
  .PARAMETER Offset
    Zero-based byte offset of a known MSI member within the stream.
  .PARAMETER Length
    MSI member length in bytes. Defaults to the stream length after Offset.
  .PARAMETER MaximumReadBytes
    Combined logical read budget for the catalog, strings, selected tables and summary.
  .OUTPUTS
    Status, Reason, Diagnostic, EvidenceOnly, BytesRead and Snapshot. Incomplete results have
    no snapshot. Optional absent tables are empty; malformed selected tables fail the request.
    EvidenceScope is BaseDatabase; TransformsApplied is false. RequestedTables lists the
    analysis inputs and ReadTables lists those obtained on a complete result.
    SummaryInfo contains detached Template, CreatingApp, Comments and WordCount values.
    Does not apply transforms or execute actions. Binary payloads are not loaded.
  #>
  [CmdletBinding()]
  param(
    [Parameter(Mandatory, Position = 0)][IO.Stream]$Stream,
    [ValidateRange(0, [long]::MaxValue)][long]$Offset = 0,
    [ValidateRange(0, [long]::MaxValue)][long]$Length,
    [ValidateRange(1, 33554432)][int]$MaximumReadBytes = [int](Get-MsiReaderDefaults).MaximumReadBytes
  )

  Initialize-MsiManagedReader
  $specs = @(Get-MsiSnapshotTableSpecification)
  $memberLength = if ($PSBoundParameters.ContainsKey('Length')) { $Length }
  $inputData = [Dumplings.WindowsInstaller.Partial.MsiTableCatalogReader]::ReadSnapshotData($Stream, $Offset, $memberLength, $MaximumReadBytes, [string[]]$specs.Table)
  $result = [pscustomobject][ordered]@{
    Status = $inputData.Status; Reason = $inputData.Reason; Diagnostic = $inputData.Diagnostic
    EvidenceOnly = $true; BytesRead = $inputData.BytesRead; Snapshot = $null
    EvidenceScope = 'BaseDatabase'; TransformsApplied = $false
    RequestedTables = [string[]]$specs.Table; ReadTables = [string[]]@()
  }
  if ($inputData.Status -cne 'Complete') { return $result }

  # Project decoded tables in compiled C# to match DTF string semantics without PowerShell per-row churn.
  try {
    $result.Snapshot = [Dumplings.WindowsInstaller.Partial.MsiSnapshotProjector]::ProjectFromManagedInput($inputData)
    $readNames = [string[]]::new($inputData.Tables.Length)
    for ($i = 0; $i -lt $inputData.Tables.Length; $i++) { $readNames[$i] = $inputData.Tables[$i].Name }
    $result.ReadTables = $readNames
  } catch {
    $result.Status = 'Incomplete'; $result.Reason = 'InvalidSchema'; $result.Diagnostic = $_.Exception.GetBaseException().Message
  }
  $result
}

function Get-MsiZipPartialInfo {
  <#
  .SYNOPSIS
    Inspect the base MSI properties of one named member of a classic ZIP.
  .PARAMETER Stream
    Readable, seekable ZIP, including an HTTP range stream. Left open at its original position.
  .PARAMETER RelativeFilePath
    Exact slash-separated archive path. Duplicate names and unsupported layouts are rejected.
  .PARAMETER MaximumSpoolBytes
    Opt in to decompressing a deflated member. Both compressed and expanded lengths must fit.
    Stored members are read in place. Partial evidence never verifies the archive's SHA-256.
  .PARAMETER MaximumReadBytes
    MSI sector budget. The transport separately limits requests and bytes for the entire ZIP.
  .PARAMETER IncludeSummaryInformation
    Also read the selected MSI's bounded SummaryInformation stream as static evidence.
  .OUTPUTS
    The same base Property evidence as Get-MsiPartialInfo. Throws for unsupported ZIPs.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)][IO.Stream]$Stream,
    [Parameter(Mandatory)][string]$RelativeFilePath,
    [ValidateRange(0, [int]::MaxValue)][int]$MaximumSpoolBytes = 0,
    [ValidateRange(1, 33554432)][int]$MaximumReadBytes = [int](Get-MsiReaderDefaults).MaximumReadBytes,
    [switch]$IncludeSummaryInformation
  )

  $null = Import-InstallerManagedSource -Path (Join-Path $PSScriptRoot '../../Source/Managed/MSI/MsiZipMember.cs') -TypeName 'Dumplings.WindowsInstaller.Partial.MsiZipMember'
  $Member = [Dumplings.WindowsInstaller.Partial.MsiZipMember]::Find($Stream, $RelativeFilePath)
  if ($Member.Method -eq 0) {
    return Get-MsiPartialInfo -Stream $Stream -Offset $Member.Offset -Length $Member.Length -MaximumReadBytes $MaximumReadBytes -IncludeSummaryInformation:$IncludeSummaryInformation
  }
  if (!$MaximumSpoolBytes -or $Member.PackedLength -gt $MaximumSpoolBytes -or $Member.Length -gt $MaximumSpoolBytes) {
    throw 'Deflated MSI member exceeds the spool budget. Set -MaximumSpoolBytes explicitly to allow decompression.'
  }

  Import-InstallerInfrastructure
  if (-not (Get-Command -Name New-BoundedReadStream -ErrorAction Ignore) -and (Get-Command -Name Get-InstallerToolkitLibraryRoot -ErrorAction Ignore)) {
    $InfraRoot = Join-Path (Get-InstallerToolkitLibraryRoot) 'Infrastructure'
    Import-Module (Join-Path $InfraRoot 'Binary.psm1') -Scope Local -ErrorAction Stop
    Import-Module (Join-Path $InfraRoot 'Archive.psm1') -Scope Local -ErrorAction Stop
  }
  $Saved = $Stream.Position
  $ReadFailed = $false
  $Range = $Decoder = $Spool = $null
  try {
    $Range = New-BoundedReadStream -Stream $Stream -Offset $Member.Offset -Length $Member.PackedLength -LeaveOpen
    $Decoder = New-InstallerDecompressionStream -Algorithm Deflate -Stream $Range -LeaveOpen
    $Spool = New-InstallerSeekableStream -SourceStream $Decoder -MaximumBytes $MaximumSpoolBytes -MemoryThresholdBytes ([Math]::Min(1MB, $MaximumSpoolBytes))
    if ($Spool.Stream.Length -ne $Member.Length -or (Get-BinaryCrc32 -Stream $Spool.Stream -MaximumBytes $MaximumSpoolBytes) -ne $Member.Crc32) {
      throw 'Decompressed MSI member does not match its ZIP length or CRC32.'
    }
    Get-MsiPartialInfo -Stream $Spool.Stream -MaximumReadBytes $MaximumReadBytes -IncludeSummaryInformation:$IncludeSummaryInformation
  } catch {
    $ReadFailed = $true
    throw
  } finally {
    ${Spool}?.Dispose()
    ${Decoder}?.Dispose()
    ${Range}?.Dispose()
    try { $Stream.Position = $Saved } catch { if (!$ReadFailed) { throw } }
  }
}

function Find-MsiTableRow {
  <#
  .SYNOPSIS
    Project and filter typed rows from one persistent base MSI table without SQL.
  .PARAMETER Stream
    Caller-owned seekable stream. Left open at its original position.
  .PARAMETER Table
    Exact case-sensitive table name.
  .PARAMETER Column
    Exact case-sensitive column names, in output order. Defaults to the table's schema order.
  .PARAMETER Filter
    Dictionaries with Column, Operator and, for comparisons, Value. All filters must match.
    Use Eq, Ne, Lt, Le, Gt, Ge, IsNull or IsNotNull. Strings compare ordinally and integers
    compare numerically without coercion. Nulls never match a comparison. Binary references
    support null checks only; their payloads are not read.
  .PARAMETER OrderBy
    Dictionaries with Column and optional Boolean Descending. Nulls sort first ascending.
    Ties retain source order. Without sort keys, results retain source order.
  .PARAMETER Limit
    Maximum number of rows after filtering and sorting. Zero returns only the projected schema.
    The input table is still decoded within the normal row, cell and read budgets.
  .PARAMETER Offset
    Zero-based byte offset of the MSI member.
  .PARAMETER Length
    MSI member size in bytes, defaulting to the remaining bytes after Offset.
  .PARAMETER MaximumReadBytes
    Logical read budget including the MSI schema and string pool.
  .OUTPUTS
    MsiTableDataInfo. Complete contains one table with projected Columns and typed Rows;
    column ordinals remain the source schema ordinals. Incomplete returns no tables.
    Unknown columns, invalid criteria and unsupported operators terminate the query.
  #>
  [CmdletBinding()]
  [OutputType('Dumplings.WindowsInstaller.Partial.MsiTableDataInfo')]
  param (
    [Parameter(Mandatory, Position = 0)][IO.Stream]$Stream,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Mod = Get-Module -Name 'MSIPartial' | Select-Object -First 1
        if ($Mod) { & $Mod { param($w, $f) Complete-MsiTableName -WordToComplete $w -FakeBoundParameters $f } $wordToComplete $fakeBoundParameters }
      })]
    [string]$Table,
    [ValidateNotNullOrEmpty()][string[]]$Column,
    [Collections.IDictionary[]]$Filter,
    [Collections.IDictionary[]]$OrderBy,
    [ValidateRange(0, 65536)][int]$Limit = 65536,
    [ValidateRange(0, [long]::MaxValue)][long]$Offset = 0,
    [ValidateRange(0, [long]::MaxValue)][long]$Length,
    [ValidateRange(1, 33554432)][int]$MaximumReadBytes = [int](Get-MsiReaderDefaults).MaximumReadBytes
  )

  Initialize-MsiManagedReader
  $MemberLength = if ($PSBoundParameters.ContainsKey('Length')) { $Length }
  try {
    [Dumplings.WindowsInstaller.Partial.MsiQueryReader]::Read(
      $Stream, $Offset, $MemberLength, $MaximumReadBytes, $Table, $Column, $Filter, $OrderBy, $Limit)
  } catch { $PSCmdlet.ThrowTerminatingError($_) }
}

function Resolve-MsiWriteFileSystemPath {
  param([Parameter(Mandatory)][string]$Path)

  $Provider, $Drive = $null, $null
  $Resolved = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path, [ref]$Provider, [ref]$Drive)
  if ($Provider.Name -ne 'FileSystem') { throw "The path is not in the FileSystem provider: $Path" }
  $Resolved
}

function Copy-MsiWithStreamReplacement {
  <#
  .SYNOPSIS
    Write a new copy of a base MSI with one existing root stream replaced.
  .PARAMETER Path
    Literal source MSI file path. The source file is never edited.
  .PARAMETER DestinationPath
    New literal filesystem path. The output is published only after the copy succeeds.
    Existing paths are never overwritten.
  .PARAMETER Name
    Exact case-sensitive logical ordinary root stream name. Tables, OLE property
    sets and nested streams cannot be replaced through this command.
  .PARAMETER ReplacementPath
    Literal path to 1 byte through 128 MiB of replacement data. The length may
    cross the 4 KiB mini-stream cutoff in either direction. A resize can use
    free sectors or append data, FAT and DIFAT sectors as needed. The source
    and output are each limited to 1 GiB. Existing allocation sectors stay in place.
  .OUTPUTS
    MsiWriteResult with the destination, target, byte count and signature notice.
    Other streams and the directory tree are preserved. Resizing can change
    allocation and stream-location metadata, but does not compact the file.
    The replacement's MSI semantics are not checked. Treat the result as
    unsigned even if signature streams remain.
  #>
  [CmdletBinding(SupportsShouldProcess)]
  [OutputType('Dumplings.WindowsInstaller.Partial.MsiWriteResult')]
  param (
    [Parameter(Mandatory, Position = 0)][ValidateNotNullOrEmpty()][string]$Path,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$DestinationPath,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Name,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$ReplacementPath
  )

  $Source = Resolve-MsiWriteFileSystemPath $Path
  $Destination = Resolve-MsiWriteFileSystemPath $DestinationPath
  $Replacement = Resolve-MsiWriteFileSystemPath $ReplacementPath
  if (!$PSCmdlet.ShouldProcess($Destination, "Create a new MSI with root stream '$Name' replaced")) { return }
  Initialize-MsiManagedReader
  try {
    $Result = [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::ReplaceStream($Source, $Destination, $Name, $Replacement)
  } catch { $PSCmdlet.ThrowTerminatingError($_) }
  Write-Warning $Result.SignatureNotice
  $Result
}

function New-MsiTableQuery {
  <#
  .SYNOPSIS
    Build an immutable fluent query plan for one base MSI table.
  .PARAMETER Table
    Exact case-sensitive table name. No stream is opened or retained by this command.
  .OUTPUTS
    MsiFluentQuery. Build Where, OrderBy/ThenBy, Select, Skip and Take clauses in that
    order, omitting unneeded clauses. Where-MsiRow, Sort-MsiRow and Select-MsiColumn
    build the same clauses through the pipeline. Read(stream) executes the plan and returns the
    structured bounded table result. Inspect Status before using Tables. Read accepts
    member bounds and a logical read budget, preserves position and leaves the stream
    open. Execution still decodes the complete selected table. This is not IQueryable
    or a streaming row cursor, and it does not execute PowerShell callbacks.
  #>
  [CmdletBinding()]
  [OutputType('Dumplings.WindowsInstaller.Partial.MsiFluentQuery')]
  param (
    [Parameter(Mandatory, Position = 0)][ValidateNotNullOrEmpty()]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Mod = Get-Module -Name 'MSIPartial' | Select-Object -First 1
        if ($Mod) { & $Mod { param($w, $f) Complete-MsiTableName -WordToComplete $w -FakeBoundParameters $f } $wordToComplete $fakeBoundParameters }
      })]
    [string]$Table
  )
  Initialize-MsiManagedReader
  [Dumplings.WindowsInstaller.Partial.MsiFluentQuery]::From($Table)
}

function Assert-MsiTableQueryPlan {
  param([object]$Query)

  # Resolve the managed type at invocation so help and tab completion work before it loads.
  $PlanType = 'Dumplings.WindowsInstaller.Partial.MsiFluentQuery' -as [type]
  if (-not $PlanType -or $Query -isnot $PlanType) {
    throw [ArgumentException]::new('Supply an MSI query plan from New-MsiTableQuery, not materialized rows.', 'Query')
  }
}

function Add-MsiRowFilter {
  <#
  .SYNOPSIS
    Add a row filter to an MSI query plan without reading the table.
  .PARAMETER Query
    Immutable plan from New-MsiTableQuery. Accepts a plan from the pipeline.
  .PARAMETER Column
    Exact case-sensitive column name.
  .PARAMETER Operator
    Case-sensitive operator: Eq, Ne, Lt, Le, Gt, Ge, IsNull or IsNotNull.
  .PARAMETER Value
    String or integral comparison operand, without type coercion. Omit for
    IsNull and IsNotNull. Other comparisons never match a null cell.
  .OUTPUTS
    One new MsiFluentQuery per input plan. All filters must match. Add filters
    before sorting, selecting columns or paging. The input plan is unchanged.
  #>
  [CmdletBinding(PositionalBinding = $false)]
  [OutputType('Dumplings.WindowsInstaller.Partial.MsiFluentQuery')]
  param (
    [Parameter(Mandatory, ValueFromPipeline)][object]$Query,
    [Parameter(Mandatory, Position = 0)][ValidateNotNullOrEmpty()][string]$Column,
    [Parameter(Mandatory, Position = 1)][ValidateNotNullOrEmpty()]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Mod = Get-Module -Name 'MSIPartial' | Select-Object -First 1
        if ($Mod) { & $Mod { param($w) Complete-MsiRowFilterOperator -WordToComplete $w } $wordToComplete }
      })]
    [string]$Operator,
    [Parameter(Position = 2)][AllowNull()][object]$Value
  )

  process {
    try {
      Assert-MsiTableQueryPlan -Query $Query
      if ($PSBoundParameters.ContainsKey('Value')) { $Query.Where($Column, $Operator, $Value) }
      else { $Query.Where($Column, $Operator) }
    } catch { $PSCmdlet.ThrowTerminatingError($_) }
  }
}

function Add-MsiRowSort {
  <#
  .SYNOPSIS
    Add ordered sort keys to an MSI query plan without reading the table.
  .PARAMETER Query
    Immutable plan from New-MsiTableQuery. Accepts a plan from the pipeline.
  .PARAMETER Column
    Exact case-sensitive column names in sort priority order.
  .PARAMETER Descending
    Sort every key supplied to this invocation in descending order. Ascending
    keys put nulls first. Rows tied on all keys retain their source order.
  .PARAMETER ThenBy
    Append keys to an existing sort instead of starting one. Use a separate
    invocation with ThenBy to add keys in a different direction.
  .OUTPUTS
    One new MsiFluentQuery per input plan. Add sort keys after filters and
    before selecting columns or paging. The input plan is unchanged.
  #>
  [CmdletBinding(PositionalBinding = $false)]
  [OutputType('Dumplings.WindowsInstaller.Partial.MsiFluentQuery')]
  param (
    [Parameter(Mandatory, ValueFromPipeline)][object]$Query,
    [Parameter(Mandatory, Position = 0)][ValidateNotNullOrEmpty()][string[]]$Column,
    [switch]$Descending,
    [switch]$ThenBy
  )

  process {
    try {
      Assert-MsiTableQueryPlan -Query $Query
      $Sorted = $ThenBy ? $Query.ThenBy($Column[0], [bool]$Descending) : $Query.OrderBy($Column[0], [bool]$Descending)
      for ($Index = 1; $Index -lt $Column.Length; $Index++) {
        $Sorted = $Sorted.ThenBy($Column[$Index], [bool]$Descending)
      }
      $Sorted
    } catch { $PSCmdlet.ThrowTerminatingError($_) }
  }
}

function Select-MsiColumn {
  <#
  .SYNOPSIS
    Specify the output columns of an MSI query plan without reading the table.
  .PARAMETER Query
    Immutable plan from New-MsiTableQuery. Accepts a plan from the pipeline.
  .PARAMETER Column
    Exact, distinct case-sensitive column names in output order. Columns
    retain their source schema ordinals when the plan is executed.
  .OUTPUTS
    One new MsiFluentQuery per input plan. Select columns once, after filters
    and sort keys and before paging. The input plan is unchanged.
  #>
  [CmdletBinding(PositionalBinding = $false)]
  [OutputType('Dumplings.WindowsInstaller.Partial.MsiFluentQuery')]
  param (
    [Parameter(Mandatory, ValueFromPipeline)][object]$Query,
    [Parameter(Mandatory, Position = 0)][ValidateNotNullOrEmpty()][string[]]$Column
  )

  process {
    try {
      Assert-MsiTableQueryPlan -Query $Query
      $Query.Select($Column)
    } catch { $PSCmdlet.ThrowTerminatingError($_) }
  }
}

Set-Alias -Name Where-MsiRow -Value Add-MsiRowFilter
Set-Alias -Name Sort-MsiRow -Value Add-MsiRowSort

function Copy-MsiWithCodePage {
  <#
  .SYNOPSIS
    Losslessly transcode MSI string data into a new copy.
  .PARAMETER Path
    Literal base MSI path, at most 1 GiB. The source remains unchanged.
  .PARAMETER DestinationPath
    New filesystem destination. Existing paths are never overwritten. All string
    and optional summary changes publish together after validation.
  .PARAMETER CodePage
    Target encoding number from 0 through 65535. Zero means ASCII-only neutral
    data. All strings must decode and round-trip losslessly. String IDs, reference
    counts and table vectors are preserved. Pool and data streams remain capped
    at 2 MiB. A same-page conversion without summary changes is byte-identical.
  .PARAMETER IncludeSummaryInformation
    Also transcode the existing SummaryInformation strings and code-page property.
    Missing summaries, read-only summaries and opaque encoding-dependent values
    fail the whole operation. Without this switch the summary stays unchanged.
  .OUTPUTS
    MsiWriteResult and a signature warning. Treat the copy as unsigned. This does
    not change language properties, foreign keys, installer behavior or signatures.
  #>
  [CmdletBinding(SupportsShouldProcess)]
  [OutputType('Dumplings.WindowsInstaller.Partial.MsiWriteResult')]
  param (
    [Parameter(Mandatory, Position = 0)][ValidateNotNullOrEmpty()][string]$Path,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$DestinationPath,
    [Parameter(Mandatory)][ValidateRange(0, 65535)]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Mod = Get-Module -Name 'MSIPartial' | Select-Object -First 1
        if ($Mod) { & $Mod { param($w) Complete-MsiCodePage -WordToComplete $w } $wordToComplete }
      })]
    [int]$CodePage,
    [switch]$IncludeSummaryInformation
  )
  $Source = Resolve-MsiWriteFileSystemPath $Path
  $Destination = Resolve-MsiWriteFileSystemPath $DestinationPath
  if (!$PSCmdlet.ShouldProcess($Destination, 'Create an MSI copy with losslessly transcoded strings')) { return }
  Initialize-MsiManagedReader
  try { $Result = [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::SetDatabaseCodePage($Source, $Destination, $CodePage, [bool]$IncludeSummaryInformation) }
  catch { $PSCmdlet.ThrowTerminatingError($_) }
  Write-Warning $Result.SignatureNotice
  $Result
}

function Copy-MsiWithSummaryProperties {
  <#
  .SYNOPSIS
    Edit or create SummaryInformation in a new MSI copy.
  .PARAMETER Path
    Literal base MSI path, at most 1 GiB. The source remains unchanged.
  .PARAMETER DestinationPath
    New filesystem destination. Existing paths are never overwritten. All changes
    are preflighted before one atomic copy is published.
  .PARAMETER Property
    Dictionary using supported DTF-style summary names. Values are typed strings,
    integers or UTC DateTime/DateTimeOffset values. Explicit null removes a property.
    A null property is omitted when creating a stream. Omitted and unknown existing
    properties remain unchanged. Binary properties and code-page conversion are
    unsupported. Source and output summaries are capped at 64 KiB.
  .PARAMETER CodePage
    Required if the base MSI has no SummaryInformation stream. For an existing
    stream, this must match its stored code page. Explicit zero selects neutral
    encoding, which allows only ASCII for new text.
  .OUTPUTS
    MsiWriteResult and a signature warning. This low-level edit does not establish
    installer compatibility or update table values. Treat the copy as unsigned.
  #>
  [CmdletBinding(SupportsShouldProcess)]
  [OutputType('Dumplings.WindowsInstaller.Partial.MsiWriteResult')]
  param (
    [Parameter(Mandatory, Position = 0)][ValidateNotNullOrEmpty()][string]$Path,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$DestinationPath,
    [Parameter(Mandatory)][Collections.IDictionary]$Property,
    [ValidateNotNull()][ValidateRange(0, 65535)]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Mod = Get-Module -Name 'MSIPartial' | Select-Object -First 1
        if ($Mod) { & $Mod { param($w) Complete-MsiCodePage -WordToComplete $w } $wordToComplete }
      })]
    [Nullable[int]]$CodePage
  )
  $Source = Resolve-MsiWriteFileSystemPath $Path
  $Destination = Resolve-MsiWriteFileSystemPath $DestinationPath
  if (!$PSCmdlet.ShouldProcess($Destination, 'Create a new MSI with updated summary properties')) { return }
  Initialize-MsiManagedReader
  try { $Result = [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::SetSummaryProperties($Source, $Destination, $Property, $CodePage) }
  catch { $PSCmdlet.ThrowTerminatingError($_) }
  Write-Warning $Result.SignatureNotice
  $Result
}

function Copy-MsiWithCreatedStream {
  <#
  .SYNOPSIS
    Create one ordinary root stream in a new MSI copy.
  .PARAMETER Path
    Literal source MSI path, at most 1 GiB. The source is unchanged.
  .PARAMETER DestinationPath
    New filesystem destination. Existing destinations are never overwritten.
  .PARAMETER Name
    Exact logical ordinary stream name. Existing streams or storages with the same
    encoded CFB name are rejected. Tables and OLE property sets use other APIs.
  .PARAMETER PayloadPath
    Literal file containing zero through 128 MiB. Empty streams are supported.
    Directory, mini-stream and FAT/DIFAT growth stay within the 1 GiB output limit.
  .OUTPUTS
    MsiWriteResult and a warning to treat the copy as unsigned. Related table rows
    are not created, repaired or validated. Supports WhatIf.
  #>
  [CmdletBinding(SupportsShouldProcess)]
  [OutputType('Dumplings.WindowsInstaller.Partial.MsiWriteResult')]
  param (
    [Parameter(Mandatory, Position = 0)][ValidateNotNullOrEmpty()][string]$Path,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$DestinationPath,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Name,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$PayloadPath
  )
  $Source = Resolve-MsiWriteFileSystemPath $Path
  $Destination = Resolve-MsiWriteFileSystemPath $DestinationPath
  $Payload = Resolve-MsiWriteFileSystemPath $PayloadPath
  if (!$PSCmdlet.ShouldProcess($Destination, "Create a new MSI with root stream '$Name' added")) { return }
  Initialize-MsiManagedReader
  try { $Result = [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::CreateStream($Source, $Destination, $Name, $Payload) }
  catch { $PSCmdlet.ThrowTerminatingError($_) }
  Write-Warning $Result.SignatureNotice
  $Result
}

function Copy-MsiWithDeletedStream {
  <#
  .SYNOPSIS
    Remove one ordinary root stream from a new MSI copy.
  .PARAMETER Path
    Literal source MSI path, at most 1 GiB. The source is unchanged.
  .PARAMETER DestinationPath
    New destination. The directory record and allocation entries are freed in one
    atomic copy. Physical file compaction is not performed.
  .PARAMETER Name
    Exact logical ordinary root stream name. Missing streams fail. Table streams,
    OLE property sets and nested storage members are excluded.
  .OUTPUTS
    MsiWriteResult and a signature warning. Rows referencing the removed stream
    are not repaired. This is a low-level database operation. Supports WhatIf.
  #>
  [CmdletBinding(SupportsShouldProcess)]
  [OutputType('Dumplings.WindowsInstaller.Partial.MsiWriteResult')]
  param (
    [Parameter(Mandatory, Position = 0)][ValidateNotNullOrEmpty()][string]$Path,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$DestinationPath,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Name
  )
  $Source = Resolve-MsiWriteFileSystemPath $Path
  $Destination = Resolve-MsiWriteFileSystemPath $DestinationPath
  if (!$PSCmdlet.ShouldProcess($Destination, "Create a new MSI with root stream '$Name' deleted")) { return }
  Initialize-MsiManagedReader
  try { $Result = [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::DeleteStream($Source, $Destination, $Name) }
  catch { $PSCmdlet.ThrowTerminatingError($_) }
  Write-Warning $Result.SignatureNotice
  $Result
}

function Copy-MsiWithIntegerCellEdit {
  <#
  .SYNOPSIS
    Write a new copy of a base MSI with one non-key integer cell changed.
  .PARAMETER Path
    Literal source MSI file path, up to 1 GiB. The source file is never edited.
  .PARAMETER DestinationPath
    New literal filesystem path. Existing paths are never overwritten.
  .PARAMETER Table
    Exact case-sensitive name of a persistent table that does not begin with an underscore.
  .PARAMETER Key
    All declared primary key column names and their typed values. Names and
    strings are ordinal and case-sensitive; integers cannot be numeric strings.
  .PARAMETER Column
    Exact case-sensitive name of a non-key Int16 or Int32 column.
  .PARAMETER Value
    A representable integer or, when the schema permits, null. The minimum
    signed integer for each width is reserved on disk and cannot be written.
  .OUTPUTS
    MsiWriteResult with the destination, target, byte count and signature notice.
    This does not update other rows or validate foreign keys, _Validation rules,
    or installer behavior. Treat the result as unsigned even if signature streams remain.
  #>
  [CmdletBinding(SupportsShouldProcess)]
  [OutputType('Dumplings.WindowsInstaller.Partial.MsiWriteResult')]
  param (
    [Parameter(Mandatory, Position = 0)][ValidateNotNullOrEmpty()][string]$Path,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$DestinationPath,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Mod = Get-Module -Name 'MSIPartial' | Select-Object -First 1
        if ($Mod) { & $Mod { param($w, $f) Complete-MsiTableName -WordToComplete $w -FakeBoundParameters $f } $wordToComplete $fakeBoundParameters }
      })]
    [string]$Table,
    [Parameter(Mandatory)][Collections.IDictionary]$Key,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Column,
    [Parameter(Mandatory)][AllowNull()][object]$Value
  )

  $Source = Resolve-MsiWriteFileSystemPath $Path
  $Destination = Resolve-MsiWriteFileSystemPath $DestinationPath
  if (!$PSCmdlet.ShouldProcess($Destination, "Create a new MSI with one '$Table.$Column' cell edited")) { return }
  Initialize-MsiManagedReader
  try {
    $Result = [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::SetIntegerCell($Source, $Destination, $Table, $Key, $Column, $Value)
  } catch { $PSCmdlet.ThrowTerminatingError($_) }
  Write-Warning $Result.SignatureNotice
  $Result
}

function Copy-MsiWithStringCellEdit {
  <#
  .SYNOPSIS
    Write a new MSI copy with one non-key string cell changed.
  .PARAMETER Path
    Literal source MSI path, up to 1 GiB. The source is never modified.
  .PARAMETER DestinationPath
    New literal filesystem path, published only after the table and string pool are written.
    Existing paths are never overwritten. FAT/DIFAT growth remains within the 1 GiB file limit.
  .PARAMETER Table
    Exact persistent table name, excluding system tables beginning with an underscore.
  .PARAMETER Key
    Complete typed primary key with exact case-sensitive column names and values.
  .PARAMETER Column
    Exact name of a non-key string column. Binary and numeric columns are not accepted.
  .PARAMETER Value
    Nonempty string within the column's declared length and database code page, or explicit
    null for a nullable column. New encoded values are limited to 2 MiB and the
    declared column width. Numeric objects are not converted to strings. Extended
    values and atomic two-to-three-byte string-ID widening are supported.
  .OUTPUTS
    MsiWriteResult and a signature warning. Unaffected string IDs and streams are preserved.
    This does not enforce foreign keys or _Validation rules. Treat the result as unsigned.
  #>
  [CmdletBinding(SupportsShouldProcess)]
  [OutputType('Dumplings.WindowsInstaller.Partial.MsiWriteResult')]
  param (
    [Parameter(Mandatory, Position = 0)][ValidateNotNullOrEmpty()][string]$Path,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$DestinationPath,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Mod = Get-Module -Name 'MSIPartial' | Select-Object -First 1
        if ($Mod) { & $Mod { param($w, $f) Complete-MsiTableName -WordToComplete $w -FakeBoundParameters $f } $wordToComplete $fakeBoundParameters }
      })]
    [string]$Table,
    [Parameter(Mandatory)][Collections.IDictionary]$Key,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Column,
    [Parameter(Mandatory)][AllowNull()][object]$Value
  )

  $Source = Resolve-MsiWriteFileSystemPath $Path
  $Destination = Resolve-MsiWriteFileSystemPath $DestinationPath
  if (!$PSCmdlet.ShouldProcess($Destination, "Create a new MSI with one '$Table.$Column' string cell edited")) { return }
  Initialize-MsiManagedReader
  try {
    $Result = [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::SetStringCell($Source, $Destination, $Table, $Key, $Column, $Value)
  } catch { $PSCmdlet.ThrowTerminatingError($_) }
  Write-Warning $Result.SignatureNotice
  $Result
}

function Copy-MsiWithBinaryCellEdit {
  <#
  .SYNOPSIS
    Write a new MSI copy with one non-key binary cell changed.
  .PARAMETER Path
    Literal source MSI path, up to 1 GiB. The source is never modified.
  .PARAMETER DestinationPath
    New literal filesystem path. The complete copy is published atomically without overwriting an existing path.
  .PARAMETER Table
    Exact persistent table name, excluding system tables beginning with an underscore.
  .PARAMETER Key
    Complete typed primary key with exact case-sensitive names and values. Supply an explicit null for a nullable key component.
  .PARAMETER Column
    Exact name of the non-key binary column. Ambiguous or unclaimed stream names are rejected.
  .PARAMETER PayloadPath
    Literal path to a file of at most 128 MiB. Its bytes are streamed into the copy. An empty file is a present value.
  .PARAMETER Clear
    Set a nullable binary cell to null and remove its owned payload stream, if present.
  .OUTPUTS
    MsiWriteResult and a signature warning. Unrelated streams and string IDs are preserved. Treat the new file as unsigned.
  #>
  [CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Payload')]
  [OutputType('Dumplings.WindowsInstaller.Partial.MsiWriteResult')]
  param (
    [Parameter(Mandatory, Position = 0)][ValidateNotNullOrEmpty()][string]$Path,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$DestinationPath,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Mod = Get-Module -Name 'MSIPartial' | Select-Object -First 1
        if ($Mod) { & $Mod { param($w, $f) Complete-MsiTableName -WordToComplete $w -FakeBoundParameters $f } $wordToComplete $fakeBoundParameters }
      })]
    [string]$Table,
    [Parameter(Mandatory)][Collections.IDictionary]$Key,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Column,
    [Parameter(Mandatory, ParameterSetName = 'Payload')][ValidateNotNullOrEmpty()][string]$PayloadPath,
    [Parameter(Mandatory, ParameterSetName = 'Clear')][switch]$Clear
  )

  $Source = Resolve-MsiWriteFileSystemPath $Path
  $Destination = Resolve-MsiWriteFileSystemPath $DestinationPath
  $Payload = if ($PSCmdlet.ParameterSetName -eq 'Payload') {
    Resolve-MsiWriteFileSystemPath $PayloadPath
  } else {
    if (!$Clear) { throw 'To clear a binary cell, specify -Clear.' }
    [NullString]::Value
  }
  if (!$PSCmdlet.ShouldProcess($Destination, "Create a new MSI with one '$Table.$Column' binary cell edited")) { return }
  Initialize-MsiManagedReader
  try { $Result = [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::SetBinaryCell($Source, $Destination, $Table, $Key, $Column, $Payload) }
  catch { $PSCmdlet.ThrowTerminatingError($_) }
  Write-Warning $Result.SignatureNotice
  $Result
}

function Copy-MsiWithInsertedRow {
  <#
  .SYNOPSIS
    Insert one scalar row into a declared MSI table in a new file.
  .PARAMETER Path
    Literal source MSI path, up to 1 GiB. The source is never modified.
  .PARAMETER DestinationPath
    New filesystem destination. Existing paths are never overwritten. Table and pool
    edits publish together, with FAT/DIFAT growth within the 1 GiB file limit.
  .PARAMETER Table
    Exact persistent table name, with 1 through 32 columns and at most one non-key
    binary column. An absent data stream is created for a declared empty table.
    Direct schema/system-table changes and new binary payload bytes are unsupported.
  .PARAMETER Row
    Exact column names and typed values. Include all required fields and primary keys.
    Omitted nullable fields become NULL. Existing keys are never replaced. String
    values must fit the declared width and code page. No numeric/string coercion occurs.
  .OUTPUTS
    MsiWriteResult with a signature warning. Unaffected string IDs and streams are
    preserved. Foreign keys and _Validation rules are not evaluated. Treat as unsigned.
  #>
  [CmdletBinding(SupportsShouldProcess)]
  [OutputType('Dumplings.WindowsInstaller.Partial.MsiWriteResult')]
  param (
    [Parameter(Mandatory, Position = 0)][ValidateNotNullOrEmpty()][string]$Path,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$DestinationPath,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Mod = Get-Module -Name 'MSIPartial' | Select-Object -First 1
        if ($Mod) { & $Mod { param($w, $f) Complete-MsiTableName -WordToComplete $w -FakeBoundParameters $f } $wordToComplete $fakeBoundParameters }
      })]
    [string]$Table,
    [Parameter(Mandatory)][Collections.IDictionary]$Row
  )

  $Source = Resolve-MsiWriteFileSystemPath $Path
  $Destination = Resolve-MsiWriteFileSystemPath $DestinationPath
  if (!$PSCmdlet.ShouldProcess($Destination, "Create a new MSI with a row inserted into '$Table'")) { return }
  Initialize-MsiManagedReader
  try { $Result = [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::InsertRow($Source, $Destination, $Table, $Row) }
  catch { $PSCmdlet.ThrowTerminatingError($_) }
  Write-Warning $Result.SignatureNotice
  $Result
}

function Copy-MsiWithInsertedBinaryRow {
  <#
  .SYNOPSIS
    Insert one row with a file-backed binary value into a new MSI copy.
  .PARAMETER Path
    Literal source MSI path, up to 1 GiB. The source is never modified.
  .PARAMETER DestinationPath
    New literal filesystem path. The complete copy is published atomically without overwriting an existing path.
  .PARAMETER Table
    Exact persistent table name, excluding system tables beginning with an underscore. The declared table can be empty.
  .PARAMETER Row
    Exact scalar column names and typed values, excluding the binary column. Include all primary key fields and required values.
    Supply an explicit null for a nullable primary key component. Existing keys are never replaced.
  .PARAMETER Column
    Exact name of the non-key binary column. Ambiguous or unclaimed stream names are rejected.
  .PARAMETER PayloadPath
    Literal path to a file of at most 128 MiB. An empty file is a present value. Use Copy-MsiWithInsertedRow for a null binary value.
  .OUTPUTS
    MsiWriteResult and a signature warning. Unaffected string IDs and streams are preserved. Treat the new file as unsigned.
    Foreign keys and _Validation rules are not evaluated.
  #>
  [CmdletBinding(SupportsShouldProcess)]
  [OutputType('Dumplings.WindowsInstaller.Partial.MsiWriteResult')]
  param (
    [Parameter(Mandatory, Position = 0)][ValidateNotNullOrEmpty()][string]$Path,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$DestinationPath,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Mod = Get-Module -Name 'MSIPartial' | Select-Object -First 1
        if ($Mod) { & $Mod { param($w, $f) Complete-MsiTableName -WordToComplete $w -FakeBoundParameters $f } $wordToComplete $fakeBoundParameters }
      })]
    [string]$Table,
    [Parameter(Mandatory)][Collections.IDictionary]$Row,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Column,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$PayloadPath
  )

  $Source = Resolve-MsiWriteFileSystemPath $Path
  $Destination = Resolve-MsiWriteFileSystemPath $DestinationPath
  $Payload = Resolve-MsiWriteFileSystemPath $PayloadPath
  if (!$PSCmdlet.ShouldProcess($Destination, "Create a new MSI with a binary row inserted into '$Table'")) { return }
  Initialize-MsiManagedReader
  try { $Result = [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::InsertBinaryRow($Source, $Destination, $Table, $Row, $Column, $Payload) }
  catch { $PSCmdlet.ThrowTerminatingError($_) }
  Write-Warning $Result.SignatureNotice
  $Result
}

function Copy-MsiWithDeletedRow {
  <#
  .SYNOPSIS
    Delete exactly one scalar row from an existing MSI table in a new file.
  .PARAMETER Path
    Literal source MSI path, up to 1 GiB. The source is never modified.
  .PARAMETER DestinationPath
    New filesystem destination. Existing paths are never overwritten. Publication is atomic.
  .PARAMETER Table
    Exact persistent table name. Deleting a binary row also removes its payload.
    Schema and system-table edits are unsupported. Deleting the last row retains
    a zero-length table stream.
  .PARAMETER Key
    Complete typed primary key with exact column names. Missing, duplicate and unmatched
    keys fail before publication. The string pool retains unaffected IDs and verifies
    persistent uses before removing the last references to an affected string.
  .OUTPUTS
    MsiWriteResult with a signature warning. Related rows and foreign keys are not
    modified or validated. Treat the new file as unsigned.
  #>
  [CmdletBinding(SupportsShouldProcess)]
  [OutputType('Dumplings.WindowsInstaller.Partial.MsiWriteResult')]
  param (
    [Parameter(Mandatory, Position = 0)][ValidateNotNullOrEmpty()][string]$Path,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$DestinationPath,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Mod = Get-Module -Name 'MSIPartial' | Select-Object -First 1
        if ($Mod) { & $Mod { param($w, $f) Complete-MsiTableName -WordToComplete $w -FakeBoundParameters $f } $wordToComplete $fakeBoundParameters }
      })]
    [string]$Table,
    [Parameter(Mandatory)][Collections.IDictionary]$Key
  )

  $Source = Resolve-MsiWriteFileSystemPath $Path
  $Destination = Resolve-MsiWriteFileSystemPath $DestinationPath
  if (!$PSCmdlet.ShouldProcess($Destination, "Create a new MSI with one '$Table' row deleted")) { return }
  Initialize-MsiManagedReader
  try { $Result = [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::DeleteRow($Source, $Destination, $Table, $Key) }
  catch { $PSCmdlet.ThrowTerminatingError($_) }
  Write-Warning $Result.SignatureNotice
  $Result
}

function ConvertTo-MsiTableChanges {
  # Keep the strict dictionary contract identical for row-only and schema transactions.
  param ([Collections.IDictionary[]]$Change)
  $Changes = [Dumplings.WindowsInstaller.Partial.MsiTableChange[]]::new($Change.Count)
  for ($i = 0; $i -lt $Change.Count; $i++) {
    $Entry = $Change[$i]
    if ($null -eq $Entry) { throw 'A table change cannot be null.' }
    foreach ($Name in $Entry.Keys) {
      if ($Name -isnot [string] -or $Name -cnotin 'Table', 'Operation', 'Key', 'Values') { throw "Unknown table-change field '$Name'." }
    }
    if ($Entry['Table'] -isnot [string] -or $Entry['Operation'] -isnot [string]) { throw 'Table and Operation must be strings.' }
    foreach ($Name in 'Key', 'Values') {
      if ($null -ne $Entry[$Name] -and $Entry[$Name] -isnot [Collections.IDictionary]) { throw "$Name must be a dictionary or null." }
    }
    $Changes[$i] = [Dumplings.WindowsInstaller.Partial.MsiTableChange]@{
      Table = $Entry['Table']; Operation = $Entry['Operation']; Key = $Entry['Key']; Values = $Entry['Values']
    }
  }
  return , $Changes
}

function Copy-MsiWithTableChanges {
  <#
  .SYNOPSIS
    Apply ordered scalar table changes to one new MSI copy.
  .PARAMETER Path
    Literal source MSI path, up to 1 GiB. The source is never modified.
  .PARAMETER DestinationPath
    New filesystem destination. Existing paths are never overwritten. All table and
    string-pool changes are preflighted before atomic publication.
  .PARAMETER Change
    Between 1 and 65,536 dictionaries with exact Table and Operation fields. Insert
    uses Values, Delete uses Key, and Update uses both. Operations are case-sensitive.
    Keys contain the complete typed primary key. Values contain declared typed columns.
    Nullable key components must be supplied explicitly, using null where intended.
    Update cannot change keys. Rekey changes only the supplied key fields and preserves
    other values, moving any unambiguous binary stream without buffering its payload.
    Omitted update fields stay unchanged; explicit null clears
    nullable values. Insert omits nullable fields as NULL. No type coercion occurs.
  .OUTPUTS
    MsiWriteResult and a signature warning. Supports declared tables with one non-key
    binary column, at most 512 changed tables and 1,048,576 cells. Direct schema edits,
    new binary payload bytes are unsupported. String references widen atomically when needed. Foreign keys and _Validation rules are
    not evaluated. Treat the new file as unsigned.
  #>
  [CmdletBinding(SupportsShouldProcess)]
  [OutputType('Dumplings.WindowsInstaller.Partial.MsiWriteResult')]
  param (
    [Parameter(Mandatory, Position = 0)][ValidateNotNullOrEmpty()][string]$Path,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$DestinationPath,
    [Parameter(Mandatory)][ValidateCount(1, 65536)][Collections.IDictionary[]]$Change
  )

  $Source = Resolve-MsiWriteFileSystemPath $Path
  $Destination = Resolve-MsiWriteFileSystemPath $DestinationPath
  if (!$PSCmdlet.ShouldProcess($Destination, 'Create a new MSI with ordered table changes')) { return }
  Initialize-MsiManagedReader
  $Changes = ConvertTo-MsiTableChanges $Change
  try { $Result = [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::ApplyChanges($Source, $Destination, $Changes) }
  catch { $PSCmdlet.ThrowTerminatingError($_) }
  Write-Warning $Result.SignatureNotice
  $Result
}

function ConvertTo-MsiSchemaChanges {
  <#
  .SYNOPSIS
    Convert creation and copy-edit declarations through one strict schema contract.
  .PARAMETER SchemaChange
    Ordered dictionaries with exact field names and typed column values.
  .OUTPUTS
    One non-enumerated MsiSchemaChange array. Unknown fields and implicit Boolean
    or numeric conversions fail before invoking the managed transaction planner.
  #>
  param ([Collections.IDictionary[]]$SchemaChange)
  $Schemas = [Dumplings.WindowsInstaller.Partial.MsiSchemaChange[]]::new($SchemaChange.Count)
  for ($i = 0; $i -lt $SchemaChange.Count; $i++) {
    $Entry = $SchemaChange[$i]
    if ($null -eq $Entry) { throw 'A schema change cannot be null.' }
    foreach ($Name in $Entry.Keys) {
      if ($Name -isnot [string] -or $Name -cnotin 'Table', 'Operation', 'Columns') { throw "Unknown schema-change field '$Name'." }
    }
    if ($Entry['Table'] -isnot [string] -or $Entry['Operation'] -isnot [string]) { throw 'Table and Operation must be strings.' }
    $Columns = [Collections.Generic.List[Dumplings.WindowsInstaller.Partial.MsiColumnDefinition]]::new()
    foreach ($Field in $Entry['Columns']) {
      if ($Field -isnot [Collections.IDictionary]) { throw 'Each column definition must be a dictionary.' }
      foreach ($Name in $Field.Keys) {
        if ($Name -isnot [string] -or $Name -cnotin 'Name', 'SourceName', 'StorageType', 'Width', 'Nullable', 'PrimaryKey', 'Localizable') { throw "Unknown column-definition field '$Name'." }
      }
      if ($Field['Name'] -isnot [string] -or $Field['StorageType'] -isnot [string]) { throw 'Name and StorageType must be strings.' }
      $Column = [Dumplings.WindowsInstaller.Partial.MsiColumnDefinition]::new()
      $Column.Name = $Field['Name']; $Column.StorageType = $Field['StorageType']
      if ('SourceName' -cin $Field.Keys) {
        if ($Field['SourceName'] -isnot [string] -or !$Field['SourceName']) { throw 'SourceName must be a nonempty string.' }
        $Column.SourceName = $Field['SourceName']
      }
      foreach ($Name in 'Nullable', 'PrimaryKey', 'Localizable') {
        if ($Name -cin $Field.Keys) {
          if ($Field[$Name] -isnot [bool]) { throw "$Name must be Boolean." }
          $Column.$Name = $Field[$Name]
        }
      }
      if ('Width' -cin $Field.Keys) {
        if ($Field['Width'] -isnot [int]) { throw 'Width must be a 32-bit integer.' }
        $Column.Width = $Field['Width']
      }
      $Columns.Add($Column)
    }
    $Schemas[$i] = [Dumplings.WindowsInstaller.Partial.MsiSchemaChange]@{
      Table = $Entry['Table']; Operation = $Entry['Operation']; Columns = $Columns.ToArray()
    }
  }
  return , $Schemas
}

function Copy-MsiWithSchemaChanges {
  <#
  .SYNOPSIS
    Create, drop or alter table schemas in one new MSI copy.
  .PARAMETER Path
    Literal source MSI path, up to 1 GiB. The source is never modified.
  .PARAMETER DestinationPath
    New filesystem destination. Existing paths are never overwritten. Schema, row,
    payload and string-pool edits publish atomically after validation.
  .PARAMETER SchemaChange
    One to 512 dictionaries with exact Table, Operation and optional Columns fields.
    Case-sensitive Create uses a full absent-table schema, Append adds trailing columns,
    Alter supplies a complete replacement schema, and Drop requires an existing table.
    Each column has Name and StorageType (Int16, Int32, String or Binary). Optional
    Width is a string limit of 0 (unbounded) through 255. Nullable defaults to true.
    PrimaryKey and Localizable default to false. Boolean fields require Boolean values.
    Only strings accept Width or Localizable. Create requires a primary key and at
    most one non-key Binary column. Append accepts only nullable non-key columns.
    Each table may appear once. Alter matches old columns by name or explicit SourceName,
    permits rename/reorder/removal and integer-width changes, and validates existing
    values against the resulting constraints. Unmatched new columns receive NULL.
    Key changes must remain unique. Text/integer/binary coercion is unsupported.
  .PARAMETER Change
    Optional ordered row changes using the Copy-MsiWithTableChanges contract, applied
    after all schema changes. Rows cannot target dropped tables. New binary bytes use
    Copy-MsiWithInsertedBinaryRow in a later operation; scalar insertion can use NULL.
  .OUTPUTS
    MsiWriteResult and a signature warning. Existing table, row, cell, string-pool and
    output-size limits apply. Does not evaluate foreign keys, _Validation, patch
    servicing or installer behavior. Treat the copy as unsigned. Supports WhatIf.
  #>
  [CmdletBinding(SupportsShouldProcess)]
  [OutputType('Dumplings.WindowsInstaller.Partial.MsiWriteResult')]
  param (
    [Parameter(Mandatory, Position = 0)][ValidateNotNullOrEmpty()][string]$Path,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$DestinationPath,
    [Parameter(Mandatory)][ValidateCount(1, 512)][Collections.IDictionary[]]$SchemaChange,
    [ValidateCount(0, 65536)][Collections.IDictionary[]]$Change = @()
  )

  $Source = Resolve-MsiWriteFileSystemPath $Path
  $Destination = Resolve-MsiWriteFileSystemPath $DestinationPath
  if (!$PSCmdlet.ShouldProcess($Destination, 'Create a new MSI with schema and row changes')) { return }
  Initialize-MsiManagedReader
  $Schemas = ConvertTo-MsiSchemaChanges $SchemaChange
  $Changes = ConvertTo-MsiTableChanges $Change
  try { $Result = [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::ApplySchemaChanges($Source, $Destination, $Schemas, $Changes) }
  catch { $PSCmdlet.ThrowTerminatingError($_) }
  Write-Warning $Result.SignatureNotice
  $Result
}

function New-MsiDatabase {
  <#
  .SYNOPSIS
    Create a managed MSI database without a native template.
  .PARAMETER DestinationPath
    New literal filesystem path. Existing destinations are never overwritten.
  .PARAMETER CodePage
    Explicit database string encoding. Zero permits ASCII-only neutral data.
  .PARAMETER SchemaChange
    Optional table declarations using Copy-MsiWithSchemaChanges. New databases
    normally use Create declarations. All row and schema limits still apply.
  .PARAMETER Change
    Optional ordered row changes using Copy-MsiWithTableChanges.
  .PARAMETER SectorSize
    CFB sector size: 512 creates version 3; 4096 creates version 4. Defaults to 512.
  .OUTPUTS
    MsiWriteResult. No installer identity, summary, actions, files or signature is
    invented. An empty database is not an installable package. Temporary seed
    files are removed on success and failure. Supports WhatIf.
  #>
  [CmdletBinding(SupportsShouldProcess)]
  [OutputType('Dumplings.WindowsInstaller.Partial.MsiWriteResult')]
  param (
    [Parameter(Mandatory, Position = 0)][Alias('Path')][ValidateNotNullOrEmpty()][string]$DestinationPath,
    [Parameter(Mandatory)][ValidateRange(0, 65535)]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Mod = Get-Module -Name 'MSIPartial' | Select-Object -First 1
        if ($Mod) { & $Mod { param($w) Complete-MsiCodePage -WordToComplete $w } $wordToComplete }
      })]
    [int]$CodePage,
    [ValidateCount(0, 512)][Collections.IDictionary[]]$SchemaChange = @(),
    [ValidateCount(0, 65536)][Collections.IDictionary[]]$Change = @(),
    [ValidateSet(512, 4096)][int]$SectorSize = 512
  )
  $Destination = Resolve-MsiWriteFileSystemPath $DestinationPath
  if (!$PSCmdlet.ShouldProcess($Destination, 'Create a new managed MSI database')) { return }
  Initialize-MsiManagedReader
  $Schemas = ConvertTo-MsiSchemaChanges $SchemaChange
  $Changes = ConvertTo-MsiTableChanges $Change
  try { $Result = [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::CreateDatabase($Destination, $CodePage, $Schemas, $Changes, $SectorSize) }
  catch { $PSCmdlet.ThrowTerminatingError($_) }
  $Result
}

function Copy-MsiWithCompaction {
  <#
  .SYNOPSIS
    Repack live MSI streams into a compact copy.
  .PARAMETER Path
    Literal complete source MSI, at most 1 GiB. The source remains unchanged.
  .PARAMETER DestinationPath
    New filesystem path. Existing destinations are never overwritten. Version,
    sector size, nested storages, live payloads and directory metadata are retained.
  .OUTPUTS
    MsiWriteResult and a signature warning. Free sectors and deleted stream bytes
    are omitted from the copy. It does not securely erase the original file or
    unreferenced bytes within live streams. Supports WhatIf. No installer runs.
  #>
  [CmdletBinding(SupportsShouldProcess)]
  [OutputType('Dumplings.WindowsInstaller.Partial.MsiWriteResult')]
  param (
    [Parameter(Mandatory, Position = 0)][ValidateNotNullOrEmpty()][string]$Path,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$DestinationPath
  )
  $Source = Resolve-MsiWriteFileSystemPath $Path
  $Destination = Resolve-MsiWriteFileSystemPath $DestinationPath
  if (!$PSCmdlet.ShouldProcess($Destination, 'Create a compacted MSI copy')) { return }
  Initialize-MsiManagedReader
  try { $Result = [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::Compact($Source, $Destination) }
  catch { $PSCmdlet.ThrowTerminatingError($_) }
  Write-Warning $Result.SignatureNotice
  $Result
}

function Copy-MsiWithTransform {
  <#
  .SYNOPSIS
    Apply one supported MST, standalone or explicitly selected inside an MSP, to a new MSI copy.
  .PARAMETER Path
    Literal source MSI path, up to 1 GiB. The source is never modified.
  .PARAMETER DestinationPath
    New filesystem destination. Existing paths are never overwritten. All supported
    changes are preflighted before publishing one atomic copy. Treat it as unsigned.
  .PARAMETER TransformPath
    Literal standalone MST path (up to 32 MiB), or MSP path (up to 1 GiB) with StorageName.
    Selected reads remain bounded at 32 MiB. Requires proven summary applicability,
    an explicit supported error-suppression mask and matching database code pages.
    Authored flags 0x0001, 0x0002 and 0x0010 skip duplicate row inserts, missing deletes
    and missing updates. Flags 0x0004 and 0x0008 suppress existing-table creation and
    missing-table deletion. Retained schemas must match the authored prefix, with only
    nullable non-key target columns afterward. Other mask bits are unsupported. Supports table
    creation/removal, nullable non-key column additions, scalar rows and one binary
    column per table. Opaque streams, nested transform storages, MSP servicing and
    ambiguous shared-payload changes are unsupported. String references widen
    atomically when needed. Existing column changes cannot be expressed by an MST.
    Unknown or incomplete applicability fails before publication.
  .PARAMETER StorageName
    Literal direct MST storage in the MSP, including any authored # prefix. Selection
    never defaults to the first transform. This applies only that database transform,
    without patch selection, companion transforms, sequencing or file deltas.
  .OUTPUTS
    MsiWriteResult and a signature warning. This performs database edits only, without
    installer actions, foreign-key validation, _Validation rules or patch sequencing.
  #>
  [CmdletBinding(SupportsShouldProcess)]
  [OutputType('Dumplings.WindowsInstaller.Partial.MsiWriteResult')]
  param (
    [Parameter(Mandatory, Position = 0)][ValidateNotNullOrEmpty()][string]$Path,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$DestinationPath,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$TransformPath,
    [ValidateNotNullOrEmpty()][string]$StorageName
  )

  $Source = Resolve-MsiWriteFileSystemPath $Path
  $Destination = Resolve-MsiWriteFileSystemPath $DestinationPath
  $Transform = Resolve-MsiWriteFileSystemPath $TransformPath
  if (!$PSCmdlet.ShouldProcess($Destination, 'Create a new MSI with one selected transform applied')) { return }
  Initialize-MsiManagedReader
  try {
    $Result = if ($PSBoundParameters.ContainsKey('StorageName')) {
      [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::ApplyTransform($Source, $Destination, $Transform, $StorageName)
    } else {
      [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::ApplyTransform($Source, $Destination, $Transform)
    }
  } catch { $PSCmdlet.ThrowTerminatingError($_) }
  Write-Warning $Result.SignatureNotice
  $Result
}

function Copy-MsiWithTransformChain {
  <#
  .SYNOPSIS
    Apply an ordered chain of selected database transforms to a new MSI copy.
  .PARAMETER Path
    Literal source MSI, up to 1 GiB. Never modified.
  .PARAMETER DestinationPath
    New filesystem destination. Published only after every transform succeeds. Existing
    paths are never overwritten. Staging uses up to two additional MSI copies on disk.
  .PARAMETER Transform
    One to 32 dictionaries with Path and optional StorageName. Path identifies a standalone
    MST or an MSP containing the explicitly selected direct MST storage. Each transform
    must satisfy Copy-MsiWithTransform's limits against the preceding result. This does
    not implement patch sequencing, companion-transform discovery or file deltas.
  .OUTPUTS
    One MsiWriteResult and one signature warning. Failed chains remove their staged copies.
  #>
  [CmdletBinding(SupportsShouldProcess)]
  [OutputType('Dumplings.WindowsInstaller.Partial.MsiWriteResult')]
  param (
    [Parameter(Mandatory, Position = 0)][ValidateNotNullOrEmpty()][string]$Path,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$DestinationPath,
    [Parameter(Mandatory)][ValidateCount(1, 32)][Collections.IDictionary[]]$Transform
  )

  $Source = Resolve-MsiWriteFileSystemPath $Path
  $Destination = Resolve-MsiWriteFileSystemPath $DestinationPath
  $Selections = foreach ($Entry in $Transform) {
    if ($null -eq $Entry) { throw 'A transform selection cannot be null.' }
    $Fields = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($Pair in $Entry.GetEnumerator()) {
      if ($Pair.Key -isnot [string] -or $Pair.Key -notin 'Path', 'StorageName' -or !$Fields.TryAdd($Pair.Key, $Pair.Value)) { throw "Unknown or duplicate transform field '$($Pair.Key)'." }
    }
    $TransformPath = $null
    if (!$Fields.TryGetValue('Path', [ref]$TransformPath) -or $TransformPath -isnot [string] -or [string]::IsNullOrWhiteSpace($TransformPath)) { throw 'A transform Path must be a nonempty string.' }
    $HasStorage = $Fields.ContainsKey('StorageName')
    if ($HasStorage -and ($Fields['StorageName'] -isnot [string] -or [string]::IsNullOrWhiteSpace($Fields['StorageName']))) { throw 'StorageName must be a nonempty string when supplied.' }
    [pscustomobject]@{ Path = (Resolve-MsiWriteFileSystemPath $TransformPath); HasStorage = $HasStorage; StorageName = $(if ($HasStorage) { $Fields['StorageName'] }) }
  }
  if (!$PSCmdlet.ShouldProcess($Destination, 'Create a new MSI with an ordered transform chain applied')) { return }
  Initialize-MsiManagedReader
  $InputFiles = [Dumplings.WindowsInstaller.Partial.MsiTransformSource[]]@(foreach ($Selection in $Selections) {
      if ($Selection.HasStorage) { [Dumplings.WindowsInstaller.Partial.MsiTransformSource]::new($Selection.Path, $Selection.StorageName) }
      else { [Dumplings.WindowsInstaller.Partial.MsiTransformSource]::new($Selection.Path) }
    })
  try { $Result = [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::ApplyTransformChain($Source, $Destination, $InputFiles) }
  catch { $PSCmdlet.ThrowTerminatingError($_) }
  Write-Warning $Result.SignatureNotice
  $Result
}

function Get-MsiTransformData {
  <#
  .SYNOPSIS
    Decode supported MST schema, row and binary-reference evidence against a base schema.
  .PARAMETER Stream
    Borrowed seekable MST source, or an MSP when StorageName selects a direct transform.
    Left open at its original position on success and failure.
  .PARAMETER BaseSchema
    Typed Tables from Get-MsiTableCatalog on the intended base MSI. A schema alone does
    not prove applicability. Supported schema records are applied to a detached copy
    before decoding data rows. Unsupported column changes return incomplete evidence.
  .PARAMETER StorageName
    Literal direct transform storage name in an MSP, matched case-insensitively, without a selector prefix.
    Omit for a standalone MST. There is no filename wildcard or first-member selection.
  .PARAMETER Offset
    Absolute zero-based byte offset of the enclosing MST or MSP compound file.
  .PARAMETER Length
    Enclosing member length in bytes. Defaults to the remaining source after Offset.
  .PARAMETER MaximumReadBytes
    Logical source-read limit, separate from transport request and response-byte budgets.
  .OUTPUTS
    MsiTransformReadInfo with typed rows, presence masks and authored summary conditions.
    FullRow does not assert whether a base row exists. Applicability remains NotEvaluated,
    TransformsApplied and PatchApplied remain false. No effective installer fields result.
  #>
  [CmdletBinding()]
  [OutputType('Dumplings.WindowsInstaller.Partial.MsiTransformReadInfo')]
  param (
    [Parameter(Mandatory, Position = 0)][IO.Stream]$Stream,
    [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$BaseSchema,
    [ValidateNotNullOrEmpty()][string]$StorageName,
    [ValidateRange(0, [long]::MaxValue)][long]$Offset = 0,
    [ValidateRange(0, [long]::MaxValue)][long]$Length,
    [ValidateRange(1, 33554432)][int]$MaximumReadBytes = [int](Get-MsiReaderDefaults).MaximumReadBytes
  )

  Initialize-MsiManagedReader
  $MemberLength = if ($PSBoundParameters.ContainsKey('Length')) { $Length }
  $Storage = if ($PSBoundParameters.ContainsKey('StorageName')) { $StorageName }
  try {
    [Dumplings.WindowsInstaller.Partial.MsiTransformReader]::Read($Stream, $Offset, $MemberLength, $MaximumReadBytes, $BaseSchema, $Storage)
  } catch { $PSCmdlet.ThrowTerminatingError($_) }
}

function Get-MsiPatchTableData {
  <#
  .SYNOPSIS
    Read authored root MSP table rows without servicing a product.
  .PARAMETER Stream
    Borrowed readable, seekable MSP source. Left open at its original position.
    Base MSI and MST roots are rejected rather than treated as patch evidence.
  .PARAMETER Table
    Exact root table names, such as MsiPatchSequence and MsiPatchMetadata. Tables
    inside embedded transforms are excluded. Missing or malformed requested tables
    return no row sets. A declared empty table returns an empty row array.
  .PARAMETER Offset
    Absolute zero-based byte offset of the enclosing MSP compound file.
  .PARAMETER Length
    Enclosing member length in bytes. Defaults to the remaining source after Offset.
  .PARAMETER MaximumReadBytes
    Cumulative logical read budget. Each table is also capped at 2 MiB and 65,536
    rows, with at most 1,048,576 cells per request. Bound network transport separately.
  .OUTPUTS
    MsiPatchTableDataInfo with typed rows and EvidenceScope PatchTables. Completion
    does not establish applicability, compute patch order or apply transforms or
    file deltas. Older MSPs without table streams return incomplete evidence.
  #>
  [CmdletBinding()]
  [OutputType('Dumplings.WindowsInstaller.Partial.MsiPatchTableDataInfo')]
  param (
    [Parameter(Mandatory, Position = 0)][IO.Stream]$Stream,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Mod = Get-Module -Name 'MSIPartial' | Select-Object -First 1
        if ($Mod) { & $Mod { param($w, $f) Complete-MsiTableName -WordToComplete $w -FakeBoundParameters $f -PatchTables } $wordToComplete $fakeBoundParameters }
      })]
    [string[]]$Table,
    [ValidateRange(0, [long]::MaxValue)][long]$Offset = 0,
    [ValidateRange(0, [long]::MaxValue)][long]$Length,
    [ValidateRange(1, 33554432)][int]$MaximumReadBytes = [int](Get-MsiReaderDefaults).MaximumReadBytes
  )

  Initialize-MsiManagedReader
  $MemberLength = if ($PSBoundParameters.ContainsKey('Length')) { $Length }
  try { [Dumplings.WindowsInstaller.Partial.MsiTableCatalogReader]::ReadPatchData($Stream, $Offset, $MemberLength, $MaximumReadBytes, $Table) }
  catch { $PSCmdlet.ThrowTerminatingError($_) }
}

function Get-MsiPatchMetadata {
  <#
  .SYNOPSIS
    Read authored MSP summary conditions and its direct transform summaries.
  .PARAMETER Stream
    Borrowed readable, seekable MSP source. Its position and ownership are preserved.
  .PARAMETER Offset
    Absolute byte offset of the MSP compound file, independent of stream position.
  .PARAMETER Length
    Member length in bytes. Defaults to the remaining source after Offset.
  .PARAMETER MaximumReadBytes
    Logical read budget for compound structures and bounded summary streams.
  .OUTPUTS
    MsiTransformReadInfo with summaries and exact embedded transform names. A complete
    result does not establish applicability, decode file deltas or apply a patch.
  #>
  [CmdletBinding()]
  [OutputType('Dumplings.WindowsInstaller.Partial.MsiTransformReadInfo')]
  param (
    [Parameter(Mandatory, Position = 0)][IO.Stream]$Stream,
    [ValidateRange(0, [long]::MaxValue)][long]$Offset = 0,
    [ValidateRange(0, [long]::MaxValue)][long]$Length,
    [ValidateRange(1, 33554432)][int]$MaximumReadBytes = [int](Get-MsiReaderDefaults).MaximumReadBytes
  )

  Initialize-MsiManagedReader
  $MemberLength = if ($PSBoundParameters.ContainsKey('Length')) { $Length }
  [Dumplings.WindowsInstaller.Partial.MsiTransformReader]::ReadPatchMetadata($Stream, $Offset, $MemberLength, $MaximumReadBytes)
}

function Get-MsiTransformApplicability {
  <#
  .SYNOPSIS
    Evaluate supported authored MST conditions against an unmodified base MSI.
  .PARAMETER Transform
    Complete result from Get-MsiTransformData or Get-MsiPatchMetadata. Incomplete,
    absent or malformed evidence cannot establish applicability.
  .PARAMETER BaseDatabase
    Result from Get-MsiPartialInfo on the intended unmodified base MSI. Include its
    summary when available. No installed-state or transformed identities are substituted.
  .OUTPUTS
    MsiApplicabilityResult with Applicable, Inapplicable or Indeterminate status and
    per-condition evidence. Applicable covers supported MST summary validation only.
    Platform and unknown validation flags remain indeterminate. MSP target screening
    cannot establish patch applicability or sequencing, even when a target is listed.
    No transform is applied and no effective installer metadata is produced.
  #>
  [CmdletBinding()]
  [OutputType('Dumplings.WindowsInstaller.Partial.MsiApplicabilityResult')]
  param (
    [Parameter(Mandatory)][AllowNull()][object]$Transform,
    [Parameter(Mandatory)][AllowNull()][object]$BaseDatabase
  )

  Initialize-MsiManagedReader
  try { [Dumplings.WindowsInstaller.Partial.MsiTransformApplicability]::Evaluate($Transform, $BaseDatabase) }
  catch { $PSCmdlet.ThrowTerminatingError($_) }
}

function Get-MsiPatchSequence {
  <#
  .SYNOPSIS
    Sequence supported MSPs against an unmodified base MSI without installing.
  .PARAMETER Path
    Literal path to the base MSI with complete product identity and summary.
  .PARAMETER PatchPath
    One through 127 literal MSP paths. Input order breaks unconstrained ties and
    preserves legacy patch order. Duplicate patch codes are rejected.
  .OUTPUTS
    MsiPatchSequenceInfo with per-patch outcomes and OrderedPaths when Complete.
    Supports small updates and same-product minor-upgrade chains, explicit
    normal/companion pairing, family ordering, target-specific sequence rows,
    small-update supersedence and legacy obsolescence. Small updates use the
    highest compatible product version. Major upgrades, minor-upgrade supersedence,
    ambiguous alternatives or unproven conditions
    return Indeterminate with no OrderedPaths. No transforms or file deltas are
    applied. This does not account for products or patches installed on the host.
  #>
  [CmdletBinding()]
  [OutputType('Dumplings.WindowsInstaller.Partial.MsiPatchSequenceInfo')]
  param (
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)][ValidateCount(1, 127)][string[]]$PatchPath
  )

  $Path = Resolve-MsiWriteFileSystemPath $Path
  $Paths = [string[]]@($PatchPath | ForEach-Object { Resolve-MsiWriteFileSystemPath $_ })
  Initialize-MsiManagedReader
  try { [Dumplings.WindowsInstaller.Partial.MsiPatchSequencer]::Read($Path, $Paths) }
  catch { $PSCmdlet.ThrowTerminatingError($_) }
}

function Get-MsiTransformView {
  <#
  .SYNOPSIS
    View one transform's schema and row changes against its intended base MSI.
  .PARAMETER Path
    Literal path to the unmodified base MSI. No writes or temporary copies are made.
  .PARAMETER TransformPath
    Literal path to a standalone MST or an MSP with an explicit StorageName.
  .PARAMETER StorageName
    Exact direct MST storage name inside an MSP, including an authored hash prefix.
  .OUTPUTS
    Detached MsiTransformViewInfo with Rows containing Table, Column, Row, Data and
    Current. Row keys are tab-separated and NULL key parts are single spaces.
    This is one transform's evidence, not applicability or cumulative native view
    state. Repeated field operations fail rather than merge or discard evidence.
  #>
  [CmdletBinding()]
  [OutputType('Dumplings.WindowsInstaller.Partial.MsiTransformViewInfo')]
  param (
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)][string]$TransformPath,
    [string]$StorageName
  )

  $Path = Resolve-MsiWriteFileSystemPath $Path
  $TransformPath = Resolve-MsiWriteFileSystemPath $TransformPath
  Initialize-MsiManagedReader
  $SelectedStorage = if ($PSBoundParameters.ContainsKey('StorageName')) { $StorageName }
  try { [Dumplings.WindowsInstaller.Partial.MsiTransformView]::Read($Path, $TransformPath, $SelectedStorage) }
  catch { $PSCmdlet.ThrowTerminatingError($_) }
}

function New-MsiTransform {
  <#
  .SYNOPSIS
    Generate an MST from two complete MSI databases without Windows Installer.
  .PARAMETER BasePath
    Literal path to the original MSI. The source is left unchanged.
  .PARAMETER UpdatedPath
    Literal path to the updated MSI. It must use the same database code page.
  .PARAMETER DestinationPath
    New MST path. Existing files are never overwritten. No file is created when
    both databases have identical transform-representable content.
  .OUTPUTS
    MsiTransformWriteResult with HasChanges, record counts and bytes written.
    Supports row and binary changes, table creation/deletion and nullable non-key
    column additions. SummaryInformation differences are excluded by the format.
    Changed opaque streams, cabinets, nested storages and existing columns fail.
    Output is limited to 32 MiB and uses strict product/language/version validation.
  #>
  [CmdletBinding(SupportsShouldProcess)]
  [OutputType('Dumplings.WindowsInstaller.Partial.MsiTransformWriteResult')]
  param (
    [Parameter(Mandatory)][string]$BasePath,
    [Parameter(Mandatory)][string]$UpdatedPath,
    [Parameter(Mandatory)][string]$DestinationPath
  )

  $BasePath = Resolve-MsiWriteFileSystemPath $BasePath
  $UpdatedPath = Resolve-MsiWriteFileSystemPath $UpdatedPath
  $DestinationPath = Resolve-MsiWriteFileSystemPath $DestinationPath
  if ($PSCmdlet.ShouldProcess($DestinationPath, 'Generate a standalone MSI transform')) {
    Initialize-MsiManagedReader
    try { [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::GenerateTransform($BasePath, $UpdatedPath, $DestinationPath) }
    catch { $PSCmdlet.ThrowTerminatingError($_) }
  }
}

function Get-MsiPatchCatalog {
  <#
  .SYNOPSIS
    List the storage tree and declared stream sizes of a Windows Installer MST or MSP.
  .PARAMETER Stream
    Caller-owned seekable stream. Left open at its original position.
  .PARAMETER Offset
    Zero-based byte offset of the CFB member.
  .PARAMETER Length
    Member size in bytes, defaulting to the remaining bytes after Offset.
  .PARAMETER MaximumReadBytes
    Logical read budget for reading allocation and directory metadata.
  .OUTPUTS
    MsiPatchCatalogInfo. On success, entries are in directory ID order. ParentId 0 is root.
    Entries include both raw directory and best-effort logical MSI names. Storage CLSIDs
    and stream lengths are reported without reading stream data. A complete catalog does
    not establish patch applicability, validate payloads, or apply row or cabinet deltas.
  #>
  [CmdletBinding()]
  [OutputType('Dumplings.WindowsInstaller.Partial.MsiPatchCatalogInfo')]
  param (
    [Parameter(Mandatory, Position = 0)][IO.Stream]$Stream,
    [ValidateRange(0, [long]::MaxValue)][long]$Offset = 0,
    [ValidateRange(0, [long]::MaxValue)][long]$Length,
    [ValidateRange(1, 33554432)][int]$MaximumReadBytes = [int](Get-MsiReaderDefaults).MaximumReadBytes
  )

  Initialize-MsiManagedReader
  $MemberLength = if ($PSBoundParameters.ContainsKey('Length')) { $Length }
  [Dumplings.WindowsInstaller.Partial.MsiPatchCatalogReader]::Read($Stream, $Offset, $MemberLength, $MaximumReadBytes)
}

function Test-MsiDatabaseValidation {
  <#
  .SYNOPSIS
    Validate persistent MSI table rows against the database's _Validation metadata without modifying the database.
  .PARAMETER Path
    Literal filesystem path to a base MSI database. Opened read-only without executing installer logic.
  .PARAMETER Stream
    Caller-owned readable, seekable stream. Left open at its original position.
  .PARAMETER Offset
    Zero-based byte offset of the MSI member in Stream.
  .PARAMETER Length
    Byte length of the MSI member, defaulting to the remaining stream after Offset.
  .PARAMETER Table
    Optional list of exact case-sensitive persistent table names to validate. When omitted, all present
    tables with _Validation rules are checked. Referenced foreign-key tables are loaded as needed.
  .PARAMETER MaximumReadBytes
    Cumulative logical read budget in bytes, up to 32 MiB.
  .PARAMETER MaximumDiagnostics
    Maximum number of diagnostics returned before stopping and setting Truncated, up to 65,536.
  .OUTPUTS
    MsiDatabaseValidationResult with Status (Complete or Incomplete), HasValidationTable, IsValid,
    counts, Truncated flag and structured Diagnostics for nullability, MinValue/MaxValue ranges,
    Set enumerations and KeyTable/KeyColumn foreign-key references. Advisory evidence only.
  #>
  [CmdletBinding(DefaultParameterSetName = 'Path')]
  [OutputType('Dumplings.WindowsInstaller.Partial.MsiDatabaseValidationResult')]
  param (
    [Parameter(Mandatory, Position = 0, ParameterSetName = 'Path')]
    [ValidateNotNullOrEmpty()]
    [string]$Path,
    [Parameter(Mandatory, Position = 0, ParameterSetName = 'Stream')]
    [IO.Stream]$Stream,
    [Parameter(ParameterSetName = 'Stream')]
    [ValidateRange(0, [long]::MaxValue)]
    [long]$Offset = 0,
    [Parameter(ParameterSetName = 'Stream')]
    [ValidateRange(0, [long]::MaxValue)]
    [long]$Length,
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Mod = Get-Module -Name 'MSIPartial' | Select-Object -First 1
        if ($Mod) { & $Mod { param($w, $f) Complete-MsiTableName -WordToComplete $w -FakeBoundParameters $f } $wordToComplete $fakeBoundParameters }
      })]
    [string[]]$Table,
    [ValidateRange(1, 33554432)]
    [int]$MaximumReadBytes = [int](Get-MsiReaderDefaults).MaximumReadBytes,
    [ValidateRange(1, 65536)]
    [int]$MaximumDiagnostics = 1024
  )

  Initialize-MsiManagedReader
  $SelectedTables = if ($PSBoundParameters.ContainsKey('Table')) { $Table } else { $null }
  if ($PSCmdlet.ParameterSetName -ceq 'Path') {
    $ResolvedPath = Resolve-MsiWriteFileSystemPath $Path
    try { [Dumplings.WindowsInstaller.Partial.MsiDatabaseValidator]::ValidateFile($ResolvedPath, $MaximumReadBytes, $SelectedTables, $MaximumDiagnostics) }
    catch { $PSCmdlet.ThrowTerminatingError($_) }
    return
  }
  $MemberLength = if ($PSBoundParameters.ContainsKey('Length')) { $Length } else { $null }
  try { [Dumplings.WindowsInstaller.Partial.MsiDatabaseValidator]::Validate($Stream, $Offset, $MemberLength, $MaximumReadBytes, $SelectedTables, $MaximumDiagnostics) }
  catch { $PSCmdlet.ThrowTerminatingError($_) }
}

Export-ModuleMember -Function @(
  'Get-MsiPartialInfo', 'Get-MsiPartialInspection', 'Get-MsiZipPartialInfo', 'Get-MsiTableCatalog',
  'Get-MsiTableData', 'Get-MsiStaticSnapshot', 'Get-MsiStreamCatalog', 'Export-MsiStream',
  'Find-MsiTableRow', 'Copy-MsiWithStreamReplacement', 'Copy-MsiWithIntegerCellEdit', 'Copy-MsiWithStringCellEdit', 'Copy-MsiWithBinaryCellEdit',
  'Get-MsiPatchCatalog', 'Get-MsiTransformData', 'Get-MsiPatchMetadata', 'Get-MsiTransformApplicability', 'Get-MsiPatchTableData',
  'Copy-MsiWithInsertedRow', 'Copy-MsiWithInsertedBinaryRow', 'Copy-MsiWithDeletedRow', 'Copy-MsiWithTableChanges', 'Copy-MsiWithSchemaChanges', 'Copy-MsiWithTransform', 'Copy-MsiWithTransformChain',
  'Copy-MsiWithCreatedStream', 'Copy-MsiWithDeletedStream', 'Copy-MsiWithSummaryProperties', 'Copy-MsiWithCodePage',
  'New-MsiDatabase', 'New-MsiTransform', 'Get-MsiTransformView', 'Get-MsiPatchSequence', 'Copy-MsiWithCompaction',
  'New-MsiTableQuery', 'Add-MsiRowFilter', 'Add-MsiRowSort', 'Select-MsiColumn',
  'Test-MsiDatabaseValidation',
  'Get-MsiReaderDefaults', 'Set-MsiReaderDefaults'
) -Alias @('Where-MsiRow', 'Sort-MsiRow')
