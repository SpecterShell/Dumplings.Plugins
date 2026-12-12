# SPDX-License-Identifier: Apache-2.0
Import-Module (Join-Path $PSScriptRoot 'Runtime.psm1') -Scope Local -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Binary.psm1') -Scope Local -ErrorAction Stop

function Get-InstallerZipMemberRange {
  <#
  .SYNOPSIS
    Locate one exact stored ZIP file without opening its payload.
  .PARAMETER Stream
    Borrowed readable, seekable ZIP at offset zero. The position is restored and
    the stream remains open. To inspect a ZIP member, supply a bounded view.
  .PARAMETER RelativeFilePath
    Exact case-sensitive slash-separated file path. Case aliases are ambiguous.
  .PARAMETER MaximumReadBytes
    Cumulative logical bytes across footer, directory, local header and any
    data descriptor. Configure HTTP budgets separately. A caller can pass a
    shared bounded view to charge this lookup and subsequent payload reads.
  .OUTPUTS
    Detached name, source-relative Offset, Length, declared Crc32, UsesZip64Footer
    and BytesRead. The range excludes the data descriptor. Only a single-disk
    classic or fixed ZIP64 footer with ordinary member fields is supported.
    The selected file must be unencrypted and stored. The payload CRC and
    whole archive are not verified.
  #>
  [CmdletBinding()]
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][IO.Stream]$Stream,
    [Parameter(Mandatory)][ValidateNotNullOrWhiteSpace()][string]$RelativeFilePath,
    [ValidateRange(1, [long]::MaxValue)][long]$MaximumReadBytes = [long](Get-InstallerToolkitLimits).ZipMemberMaximumReadBytes
  )
  if (!$Stream.CanSeek -or !$Stream.CanRead) { throw [ArgumentException]::new('Expected a readable, seekable ZIP.', 'Stream') }
  $Source = Join-Path $PSScriptRoot '../../Source/Managed/InstallerInfrastructure/ZipStoredMember.cs'
  $null = Import-InstallerManagedSource -Path $Source -TypeName 'Dumplings.InstallerInfrastructure.ZipStoredMember'
  $Saved = $Stream.Position
  $View = $null
  $Complete = $false
  try {
    $View = New-BoundedReadStream -Stream $Stream -Offset 0 -Length $Stream.Length -LeaveOpen -MaximumReadBytes $MaximumReadBytes
    $Member = [Dumplings.InstallerInfrastructure.ZipStoredMember]::Find($View, $RelativeFilePath)
    $Result = [pscustomobject][ordered]@{
      Name = $Member.Name; Offset = $Member.Offset; Length = $Member.Length; Crc32 = $Member.Crc32
      UsesZip64Footer = $Member.UsesZip64Footer; BytesRead = $View.BytesRead
    }
    $Complete = $true
  } finally {
    ${View}?.Dispose()
    try { $Stream.Position = $Saved }
    catch { if ($Complete) { throw } }
  }
  $Result
}

function Get-InstallerZipPackageStructure {
  <#
  .SYNOPSIS
    Inspect an already-open ZIP archive for canonical AppX/MSIX OPC package or bundle parts.
  .DESCRIPTION
    Single shared structural classifier used by container detection and portable CMS extraction.
    Requires exact canonical relative part names (does not strip leading '/' so '/AppxManifest.xml'
    is not accepted as canonical) and tracks duplicate core/signature parts.
  #>
  [CmdletBinding()]
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][IO.Compression.ZipArchive]$Archive
  )

  $AppxManifestCount = 0
  $BundleManifestCount = 0
  $ContentTypesCount = 0
  $BlockMapCount = 0
  $SignatureCount = 0
  $SignatureEntry = $null
  foreach ($Entry in $Archive.Entries) {
    $Normalized = $Entry.FullName.Replace('\', '/')
    if ($Normalized -ieq 'AppxManifest.xml') { $AppxManifestCount++ }
    elseif ($Normalized -ieq 'AppxMetadata/AppxBundleManifest.xml') { $BundleManifestCount++ }
    elseif ($Normalized -ieq '[Content_Types].xml') { $ContentTypesCount++ }
    elseif ($Normalized -ieq 'AppxBlockMap.xml') { $BlockMapCount++ }
    elseif ($Normalized -ieq 'AppxSignature.p7x') {
      $SignatureEntry = $Entry
      $SignatureCount++
    }
  }
  $HasDuplicateCorePart = ($AppxManifestCount -gt 1) -or ($BundleManifestCount -gt 1) -or ($ContentTypesCount -gt 1) -or ($BlockMapCount -gt 1) -or ($SignatureCount -gt 1)
  $IsValidPackage = ($AppxManifestCount -eq 1) -and ($BundleManifestCount -eq 0) -and ($ContentTypesCount -eq 1) -and ($BlockMapCount -eq 1)
  $IsValidBundle = ($BundleManifestCount -eq 1) -and ($AppxManifestCount -eq 0) -and ($ContentTypesCount -eq 1) -and ($BlockMapCount -eq 1)
  $Kind = if ($IsValidBundle) { 'AppxBundle' } elseif ($IsValidPackage) { 'AppxPackage' } else { 'PlainZip' }
  $PreferredExtension = if ($IsValidBundle) { '.msixbundle' } elseif ($IsValidPackage) { '.msix' } else { $null }
  return [pscustomobject]@{
    Kind                 = $Kind
    HasDuplicateCorePart = $HasDuplicateCorePart
    HasSignaturePart     = ($SignatureCount -gt 0)
    SignaturePartCount   = $SignatureCount
    SignatureEntry       = $SignatureEntry
    PreferredExtension   = $PreferredExtension
  }
}

function Get-InstallerArchiveContainerKind {
  <#
  .SYNOPSIS
    Classify a local file's bounded ZIP/AppX/MSIX container structure without extracting payloads.
  .DESCRIPTION
    Distinguishes non-ZIP files (including PE self-extracting archives starting with MZ),
    canonical AppX/MSIX packages and bundles, plain ZIP archives, and unreadable/corrupt ZIP files.
  .OUTPUTS
    PSCustomObject with Kind (NotZip, PlainZip, AppxPackage, AppxBundle, CorruptZip),
    HasSignaturePart (bool), and PreferredExtension (string or null).
  #>
  [CmdletBinding()]
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][string]$Path,
    [ValidateRange(65536, 134217728)][long]$MaximumMetadataReadBytes = 16777216
  )

  $Stream = $null
  $View = $null
  $Archive = $null
  try {
    $File = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($File -isnot [IO.FileInfo] -or $File.Length -lt 4) {
      return [pscustomobject]@{ Kind = 'NotZip'; HasSignaturePart = $false; PreferredExtension = $null }
    }
    $Stream = [IO.File]::Open($File.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    $Header = [byte[]]::new(4)
    $Read = $Stream.Read($Header, 0, 4)
    if ($Read -lt 4) {
      return [pscustomobject]@{ Kind = 'NotZip'; HasSignaturePart = $false; PreferredExtension = $null }
    }
    # Never classify a PE self-extracting archive as a conventional ZIP.
    if ($Header[0] -eq 0x4D -and $Header[1] -eq 0x5A) {
      return [pscustomobject]@{ Kind = 'NotZip'; HasSignaturePart = $false; PreferredExtension = $null }
    }
    $IsZipMagic = $Header[0] -eq 0x50 -and $Header[1] -eq 0x4B -and (
      ($Header[2] -eq 0x03 -and $Header[3] -eq 0x04) -or
      ($Header[2] -eq 0x05 -and $Header[3] -eq 0x06)
    )
    if (-not $IsZipMagic) {
      return [pscustomobject]@{ Kind = 'NotZip'; HasSignaturePart = $false; PreferredExtension = $null }
    }

    $Stream.Position = 0
    $View = New-BoundedReadStream -Stream $Stream -Offset 0 -Length $Stream.Length -LeaveOpen -MaximumReadBytes $MaximumMetadataReadBytes
    try {
      $Archive = [IO.Compression.ZipArchive]::new($View, [IO.Compression.ZipArchiveMode]::Read, $true)
      $Structure = Get-InstallerZipPackageStructure -Archive $Archive
      if ($Structure.HasDuplicateCorePart -and $Structure.Kind -cne 'PlainZip') {
        return [pscustomobject]@{ Kind = 'CorruptZip'; HasSignaturePart = $Structure.HasSignaturePart; PreferredExtension = $null }
      }
      return [pscustomobject]@{
        Kind               = $Structure.Kind
        HasSignaturePart   = $Structure.HasSignaturePart
        PreferredExtension = $Structure.PreferredExtension
      }
    } catch {
      return [pscustomobject]@{ Kind = 'CorruptZip'; HasSignaturePart = $false; PreferredExtension = $null }
    }
  } finally {
    if ($Archive) { $Archive.Dispose() }
    if ($View) { $View.Dispose() }
    if ($Stream) { $Stream.Dispose() }
  }
}

Export-ModuleMember -Function Get-InstallerZipMemberRange, Get-InstallerZipPackageStructure, Get-InstallerArchiveContainerKind

