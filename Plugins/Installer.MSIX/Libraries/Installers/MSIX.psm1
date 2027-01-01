# SPDX-License-Identifier: Apache-2.0
# Format sources: https://github.com/microsoft/msix-packaging
# MSIX/AppX binary structure consumed here:
#
#   ZIP/OPC -> [Content_Types].xml, AppxManifest.xml, AppxBlockMap.xml,
#              AppxSignature.p7x, payload files
#   bundle  -> AppxMetadata/AppxBundleManifest.xml -> nested packages
#
# Type detection uses required entries, not filename extension. ZIP paths and
# sizes are bounded; XML supplies identity/dependencies/capabilities. Signature
# presence/hash and Windows trust validation are separate checks.

# Apply default function parameters
if ($DumplingsDefaultParameterValues) { $PSDefaultParameterValues = $DumplingsDefaultParameterValues }

# AppX manifests use framework package identity names, which are not always the identifiers used by
# winget-pkgs. Each accepted identity pattern maps explicitly to a WinGet package. A null target means
# the source identity is already the corresponding WinGet identifier and should pass through unchanged.
$Script:MSIXDependencyPackageMappings = @(
  [pscustomobject][ordered]@{
    PackageIdentityPatterns = @('Microsoft.VCLibs.140.00.UWPDesktop', 'Microsoft.VCLibs.Desktop.14')
    PackageIdentifier       = 'Microsoft.VCLibs.Desktop.14'
  }
  [pscustomobject][ordered]@{
    PackageIdentityPatterns = @('Microsoft.VCLibs.140.00', 'Microsoft.VCLibs.14')
    PackageIdentifier       = 'Microsoft.VCLibs.14'
  }
  [pscustomobject][ordered]@{
    # Windows App Runtime 2 uses a major-only framework identity in some
    # packages, while winget-pkgs publishes that runtime line as 2.0.
    PackageIdentityPatterns = @('Microsoft.WindowsAppRuntime.2')
    PackageIdentifier       = 'Microsoft.WindowsAppRuntime.2.0'
  }
  [pscustomobject][ordered]@{
    PackageIdentityPatterns = @('Microsoft.WindowsAppRuntime.*.*')
    PackageIdentifier       = $null
  }
  [pscustomobject][ordered]@{
    PackageIdentityPatterns = @('Microsoft.UI.Xaml.*.*')
    PackageIdentifier       = $null
  }
)

function Get-MSIXZipArchive {
  <#
  .SYNOPSIS
    Open the MSIX/AppX package ZIP archive
  .PARAMETER Path
    The path to the MSIX/AppX package
  #>
  [OutputType([System.IO.Compression.ZipArchive])]
  param (
    [Parameter(Position = 0, Mandatory, HelpMessage = 'The path to the MSIX/AppX package')]
    [string]$Path
  )

  Add-Type -AssemblyName System.IO.Compression.FileSystem
  [System.IO.Compression.ZipFile]::OpenRead((Get-Item -Path $Path -Force -ErrorAction Stop).FullName)
}

function Read-MSIXZipEntryText {
  <#
  .SYNOPSIS
    Read a text entry from an opened ZIP archive
  .PARAMETER Archive
    The ZIP archive to inspect
  .PARAMETER Name
    The entry name to read
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The ZIP archive to inspect')]
    [System.IO.Compression.ZipArchive]$Archive,

    [Parameter(Mandatory, HelpMessage = 'The entry name to read')]
    [string]$Name
  )

  $Entry = $Archive.GetEntry($Name)
  if (-not $Entry) { return $null }

  Import-InstallerInfrastructure
  $Bytes = Read-MSIXBoundedEntry -Entry $Entry -MaximumBytes 4MB
  $Stream = [IO.MemoryStream]::new($Bytes, $false)
  $Reader = [System.IO.StreamReader]::new($Stream, [Text.Encoding]::UTF8, $true)
  try {
    $Reader.ReadToEnd()
  } finally {
    $Reader.Dispose()
    $Stream.Dispose()
  }
}

function Read-MSIXBoundedXmlDocument {
  <#
  .SYNOPSIS
    Read and parse an MSIX/AppX XML entry under a bounded byte and DTD-prohibited XML budget.
  #>
  [OutputType([xml])]
  param (
    [Parameter(Mandatory)][System.IO.Compression.ZipArchive]$Archive,
    [Parameter(Mandatory)][string]$Name,
    [ValidateRange(1, 16777216)][int]$MaximumBytes = 4MB
  )

  $Entry = $Archive.GetEntry($Name)
  if (-not $Entry) { return $null }

  Import-InstallerInfrastructure
  $Bytes = Read-MSIXBoundedEntry -Entry $Entry -MaximumBytes $MaximumBytes
  return (Read-InstallerXmlDocument -Bytes $Bytes -MaximumBytes $MaximumBytes -MaximumCharacters $MaximumBytes)
}

function Get-MSIXManifestXmlList {
  <#
  .SYNOPSIS
    Read package manifests from a direct MSIX/AppX package or bundle
  .PARAMETER Path
    The path to the MSIX/AppX package
  #>
  [OutputType([xml[]])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the MSIX/AppX package')]
    [string]$Path
  )

  process {
    $Archive = Get-MSIXZipArchive -Path $Path

    try {
      # A direct package contributes one manifest. A bundle contributes its bundle manifest plus
      # each nested package manifest needed for architecture/dependency evidence.
      $ManifestXml = Read-MSIXBoundedXmlDocument -Archive $Archive -Name 'AppxManifest.xml'
      if ($ManifestXml) {
        $ManifestXml
        return
      }

      $BundleManifestXml = Read-MSIXBoundedXmlDocument -Archive $Archive -Name 'AppxMetadata/AppxBundleManifest.xml'
      if ($BundleManifestXml) { $BundleManifestXml }

      # Bundles store real package metadata in nested appx/msix payloads.
      # Nested package entries may be non-seekable; use the shared spill-to-disk context instead of
      # loading multi-gigabyte bundle members into a PowerShell byte array.
      foreach ($Entry in $Archive.Entries | Where-Object { $_.FullName -match '\.(appx|msix)$' }) {
        $EntryStream = $Entry.Open()
        $SeekableContext = $null
        try {
          $SeekableContext = New-InstallerSeekableStream -SourceStream $EntryStream -MaximumBytes 4294967296
          $NestedArchive = [System.IO.Compression.ZipArchive]::new($SeekableContext.Stream, [System.IO.Compression.ZipArchiveMode]::Read, $true)
          try {
            $NestedManifestXml = Read-MSIXBoundedXmlDocument -Archive $NestedArchive -Name 'AppxManifest.xml'
            if ($NestedManifestXml) { $NestedManifestXml }
          } finally {
            $NestedArchive.Dispose()
          }
        } finally {
          if ($SeekableContext) { $SeekableContext.Dispose() }
          $EntryStream.Dispose()
        }
      }
    } finally {
      $Archive.Dispose()
    }
  }
}

function Get-MSIXPackageLayout {
  <#
  .SYNOPSIS
    Detect an AppX/MSIX package or bundle from its archive contents
  .PARAMETER Path
    The local package path
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The local package path')]
    [string]$Path
  )

  process {
    $Archive = Get-MSIXZipArchive -Path $Path
    try {
      # Package-vs-bundle classification comes from mutually exclusive OPC manifest paths, not the
      # local filename extension.
      $HasPackageManifest = $HasBundleManifest = $HasContentTypes = $HasBlockMap = $HasSignature = $false
      foreach ($Entry in $Archive.Entries) {
        switch ($Entry.FullName.Replace('\', '/').TrimStart('/')) {
          'AppxManifest.xml' { $HasPackageManifest = $true }
          'AppxMetadata/AppxBundleManifest.xml' { $HasBundleManifest = $true }
          '[Content_Types].xml' { $HasContentTypes = $true }
          'AppxBlockMap.xml' { $HasBlockMap = $true }
          'AppxSignature.p7x' { $HasSignature = $true }
        }
      }

      if ($HasPackageManifest -eq $HasBundleManifest) {
        if ($HasPackageManifest) { throw 'The archive contains both package and bundle manifests' }
        throw 'The archive does not contain an AppxManifest.xml or AppxBundleManifest.xml file'
      }

      $Warnings = [System.Collections.Generic.List[object]]::new()
      $PayloadInstallerTypes = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
      if ($HasBundleManifest) {
        # Bundle package declarations are primary type evidence; nested root filenames are retained
        # only as a fallback for incomplete bundle metadata.
        try {
          $BundleManifest = Read-MSIXBoundedXmlDocument -Archive $Archive -Name 'AppxMetadata/AppxBundleManifest.xml'
          if ($BundleManifest) {
            foreach ($Package in $BundleManifest.GetElementsByTagName('Package')) {
              switch ([System.IO.Path]::GetExtension([string]$Package.FileName).ToLowerInvariant()) {
                '.appx' { $null = $PayloadInstallerTypes.Add('appx') }
                '.msix' { $null = $PayloadInstallerTypes.Add('msix') }
              }
            }
          }
        } catch {
          $Warnings.Add("The AppX/MSIX bundle manifest could not be parsed: $($_.Exception.Message)")
        }

        # Retain root archive names as secondary evidence when bundle XML omits a payload filename.
        foreach ($Entry in $Archive.Entries) {
          switch ([System.IO.Path]::GetExtension($Entry.FullName.Replace('\', '/')).ToLowerInvariant()) {
            '.appx' { $null = $PayloadInstallerTypes.Add('appx') }
            '.msix' { $null = $PayloadInstallerTypes.Add('msix') }
          }
        }
      }

      [pscustomobject]@{
        PackageKind        = $HasBundleManifest ? 'Bundle' : 'Package'
        HasContentTypes    = $HasContentTypes
        HasBlockMap        = $HasBlockMap
        HasSignature       = $HasSignature
        ManifestPath       = $HasBundleManifest ? 'AppxMetadata/AppxBundleManifest.xml' : 'AppxManifest.xml'
        BundlePayloadTypes = @($PayloadInstallerTypes | Sort-Object)
        Diagnostics        = @(ConvertTo-InstallerDiagnostic -InputObject @(@($Warnings)) -Source 'MSIX' -Kind Incomplete -Areas Metadata)
      }
    } finally {
      $Archive.Dispose()
    }
  }
}

function Read-MSIXIdentityDocument {
  <#
  .SYNOPSIS
    Read a package or bundle manifest and require a recognized outer identity.
  .PARAMETER Stream
    Caller-owned manifest entry stream, positioned at its XML.
  .PARAMETER Bundle
    Expect an AppX bundle manifest rather than a package manifest.
  #>
  [OutputType([xml])]
  param ([Parameter(Mandatory)][IO.Stream]$Stream, [switch]$Bundle)

  $Document = Read-InstallerXmlDocument -Stream $Stream -MaximumBytes 4MB -MaximumCharacters 4MB

  $Root = $Document.DocumentElement
  if ($Bundle) {
    if ($Root.LocalName -cne 'Bundle' -or $Root.NamespaceURI -cne 'http://schemas.microsoft.com/appx/2013/bundle') { return }
  } elseif ($Root.LocalName -cne 'Package' -or $Root.NamespaceURI -cnotin 'http://schemas.microsoft.com/appx/2010/manifest', 'http://schemas.microsoft.com/appx/manifest/foundation/windows10') { return }
  $Identity = $Root['Identity', $Root.NamespaceURI]
  if ($null -ne $Identity -and -not [string]::IsNullOrWhiteSpace($Identity.GetAttribute('Name')) -and
    -not [string]::IsNullOrWhiteSpace($Identity.GetAttribute('Publisher')) -and $Identity.GetAttribute('Version') -match '\A[0-9]+(?:\.[0-9]+){3}\z') {
    return $Document
  }
}

function Read-MSIXBoundedEntry {
  <#
  .SYNOPSIS
    Read one ZIP metadata entry and check its declared and actual expanded length.
  .PARAMETER Entry
    Entry in an already opened MSIX/AppX archive.
  .PARAMETER MaximumBytes
    Expanded bytes permitted for this entry.
  #>
  [OutputType([byte[]])]
  param ([Parameter(Mandatory)][IO.Compression.ZipArchiveEntry]$Entry, [Parameter(Mandatory)][int]$MaximumBytes)

  if ($Entry.Length -gt $MaximumBytes) {
    throw [Dumplings.InstallerInfrastructure.ReadBudgetExceededException]::new(
      $MaximumBytes, 0, $Entry.Length, "MSIX metadata entry '$($Entry.FullName)' exceeds the $MaximumBytes-byte expanded limit.")
  }
  $Stream = $Entry.Open()
  try { return , ([Dumplings.InstallerInfrastructure.BinaryIO]::ReadBounded($Stream, $MaximumBytes, $Entry.Length)) }
  finally { $Stream.Dispose() }
}

function Read-MSIXOuterMetadata {
  <#
  .SYNOPSIS
    Read the outer OPC manifest and optional signature part without opening bundle payloads.
  .PARAMETER View
    Caller-owned, readable, seekable archive view starting at byte zero. The view tracks BytesRead.
  .PARAMETER MaximumMetadataEntryBytes
    Maximum expanded size of each metadata entry read.
  .PARAMETER IncludeSignature
    Hash AppxSignature.p7x if present. This does not verify the signature.
  .PARAMETER RequireUniqueParts
    Reject duplicate OPC parts and identity elements for selected bundle-package reads.
  #>
  param (
    [Parameter(Mandatory)][IO.Stream]$View,
    [Parameter(Mandatory)][int]$MaximumMetadataEntryBytes,
    [switch]$IncludeSignature,
    [switch]$RequireUniqueParts
  )

  $Archive = $XmlStream = $null
  try {
    $Archive = [IO.Compression.ZipArchive]::new($View, 'Read', $true)
    if ($RequireUniqueParts) {
      $Parts = @('AppxManifest.xml', 'AppxMetadata/AppxBundleManifest.xml', '[Content_Types].xml', 'AppxBlockMap.xml')
      if ($IncludeSignature) { $Parts += 'AppxSignature.p7x' }
      $Seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
      foreach ($Entry in $Archive.Entries) {
        $Name = $Entry.FullName.Replace('\', '/').TrimStart('/')
        if ($Name -iin $Parts -and !$Seen.Add($Name)) { throw [IO.InvalidDataException]::new("Duplicate MSIX OPC part '$Name'.") }
      }
    }
    $Package = $Archive.GetEntry('AppxManifest.xml')
    $Bundle = $Archive.GetEntry('AppxMetadata/AppxBundleManifest.xml')
    if ([bool]$Package -eq [bool]$Bundle -or !$Archive.GetEntry('[Content_Types].xml') -or !$Archive.GetEntry('AppxBlockMap.xml')) {
      throw [IO.InvalidDataException]::new('Expected one MSIX package or bundle manifest and the required OPC parts.')
    }

    $ManifestEntry = $Package ?? $Bundle
    $ManifestBytes = Read-MSIXBoundedEntry -Entry $ManifestEntry -MaximumBytes $MaximumMetadataEntryBytes
    $XmlStream = [IO.MemoryStream]::new($ManifestBytes, $false)
    $Manifest = Read-MSIXIdentityDocument -Stream $XmlStream -Bundle:([bool]$Bundle)
    if (!$Manifest) { throw [IO.InvalidDataException]::new('The outer MSIX manifest does not contain a recognized identity.') }
    if ($RequireUniqueParts -and $Manifest.DocumentElement.SelectNodes('*[local-name()="Identity"]').Count -ne 1) {
      throw [IO.InvalidDataException]::new('The MSIX manifest does not contain one unambiguous identity.')
    }

    $SignatureSha256 = if ($IncludeSignature) {
      $SignatureEntry = $Archive.GetEntry('AppxSignature.p7x')
      if ($SignatureEntry) {
        $SignatureBytes = Read-MSIXBoundedEntry -Entry $SignatureEntry -MaximumBytes $MaximumMetadataEntryBytes
        [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($SignatureBytes))
      }
    }
    [pscustomobject][ordered]@{
      PackageKind      = $Bundle ? 'Bundle' : 'Package'
      ManifestPath     = $ManifestEntry.FullName
      Manifest         = $Manifest
      SignatureSha256  = $SignatureSha256
      ArchiveBytesRead = $View.BytesRead
    }
  } finally {
    if ($XmlStream) { $XmlStream.Dispose() }
    if ($Archive) { $Archive.Dispose() }
  }
}

function Get-MSIXTopLevelInfo {
  <#
  .SYNOPSIS
    Read only the outer AppX/MSIX manifest and optional signature part.
  .PARAMETER Stream
    Caller-owned, readable, seekable stream for the entire archive address space, starting at byte
    zero. The parser restores the original position and does not close the stream.
  .PARAMETER Uri
    HTTP(S) package or bundle URI. Requires New-HttpRangeStream from Network.Web and
    uses its default request, transfer, and time limits. This command closes the stream it opens
    and does not fall back to a full download on transport or metadata failure.
  .PARAMETER MaximumArchiveReadBytes
    Cumulative bytes read from Stream, including ZIP directory reads. A range transport must also
    bound its own requests and fetched bytes, which can exceed logical reads due to read-ahead.
  .PARAMETER MaximumMetadataEntryBytes
    Maximum expanded bytes per metadata entry.
  .OUTPUTS
    Outer manifest XML and optional signature-part SHA-256. The signature is not verified; this
    operation does not hash the whole installer or inspect packages inside a bundle.
  .EXAMPLE
    Get-MSIXTopLevelInfo -Uri $InstallerUrl
  #>
  [CmdletBinding(DefaultParameterSetName = 'Stream')]
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, Position = 0, ParameterSetName = 'Stream')][IO.Stream]$Stream,
    [Parameter(Mandatory, ParameterSetName = 'Uri')][uri]$Uri,
    [ValidateRange(1, 67108864)][int]$MaximumArchiveReadBytes = 8MB,
    [ValidateRange(1, 4194304)][int]$MaximumMetadataEntryBytes = 4MB
  )

  $OwnsStream = $PSCmdlet.ParameterSetName -eq 'Uri'
  $Position = $InputView = $null
  try {
    if ($OwnsStream) {
      if (!(Get-Command -Name New-HttpRangeStream -ErrorAction Ignore)) {
        throw 'MSIX HTTP inspection requires the New-HttpRangeStream transport command.'
      }
      $Stream = New-HttpRangeStream -Uri $Uri -ErrorAction Stop
    }
    if (!$Stream.CanRead -or !$Stream.CanSeek) { throw 'MSIX metadata requires a readable, seekable archive stream.' }
    $Position = $Stream.Position
    Import-InstallerInfrastructure
    $Source = Join-Path $PSScriptRoot '../../Source/Managed/MSIX/MetadataReadStream.cs'
    $null = Import-InstallerManagedSource -Path $Source -TypeName 'Dumplings.Msix.MetadataReadStream'
    $Stream.Position = 0
    $InputView = [Dumplings.Msix.MetadataReadStream]::new($Stream, $MaximumArchiveReadBytes)
    Read-MSIXOuterMetadata -View $InputView -MaximumMetadataEntryBytes $MaximumMetadataEntryBytes -IncludeSignature
  } finally {
    if ($InputView) { $InputView.Dispose() }
    if ($OwnsStream) {
      if ($Stream) { $Stream.Dispose() }
    } elseif ($null -ne $Position) { $Stream.Position = $Position }
  }
}

function Get-MSIXPartialInfo {
  <#
  .SYNOPSIS
    Read selected outer MSIX or AppX metadata within a bounded source range.
  .PARAMETER Path
    Local source file opened and closed by this command.
  .PARAMETER Stream
    Caller-owned readable, seekable source. This command restores its position and leaves it open.
  .PARAMETER Offset
    Absolute start of the package or bundle within the source.
  .PARAMETER Length
    Archive member length. Omit to use the remainder after Offset.
  .PARAMETER Field
    Metadata to return. The outer manifest identity is checked for every selection.
    SignatureSha256 hashes only AppxSignature.p7x and is null when that part is absent.
  .PARAMETER MaximumReadBytes
    Cumulative source bytes, including logical rereads. Set HTTP transport budgets separately.
  .PARAMETER MaximumMetadataEntryBytes
    Maximum expanded bytes per selected metadata entry.
  .OUTPUTS
    Detached outer metadata evidence. A failure returns no metadata. This command never downloads
    a fallback, opens nested bundle payloads, or verifies the whole file or signature.
  #>
  [CmdletBinding(DefaultParameterSetName = 'Path')]
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, Position = 0, ParameterSetName = 'Path')][string]$Path,
    [Parameter(Mandatory, ParameterSetName = 'Stream')][IO.Stream]$Stream,
    [ValidateRange(0, [long]::MaxValue)][long]$Offset = 0,
    [ValidateRange(0, [long]::MaxValue)][long]$Length,
    [ValidateSet('Manifest', 'PackageKind', 'SignatureSha256')][string[]]$Field = @('Manifest', 'PackageKind', 'SignatureSha256'),
    [ValidateRange(1, [long]::MaxValue)][long]$MaximumReadBytes = 8MB,
    [ValidateRange(1, 4194304)][int]$MaximumMetadataEntryBytes = 4MB
  )

  $Requested = @('Manifest', 'PackageKind', 'SignatureSha256').Where({ $Field -contains $_ })
  if (!$Requested.Count) { throw 'Select at least one MSIX metadata field.' }
  $OwnsStream = $PSCmdlet.ParameterSetName -eq 'Path'
  $Source = $View = $Position = $MemberLength = $Metadata = $null
  $Status = 'Incomplete'
  $Reason = $Diagnostic = $null
  try {
    $Source = $OwnsStream ? [IO.File]::OpenRead((Get-Item -LiteralPath $Path -Force -ErrorAction Stop).FullName) : $Stream
    if (!$Source.CanRead -or !$Source.CanSeek) { throw [NotSupportedException]::new('MSIX metadata requires a readable, seekable archive stream.') }
    $Position = $Source.Position
    $MemberLength = $PSBoundParameters.ContainsKey('Length') ? $Length : $Source.Length - $Offset
    $View = New-BoundedReadStream -Stream $Source -Offset $Offset -Length $MemberLength -LeaveOpen -MaximumReadBytes $MaximumReadBytes
    $Result = Read-MSIXOuterMetadata -View $View -MaximumMetadataEntryBytes $MaximumMetadataEntryBytes -IncludeSignature:($Requested -contains 'SignatureSha256')
    $Metadata = $Result | Select-Object -Property $Requested
    $Status = 'Complete'
  } catch {
    $Failure = $_.Exception.GetBaseException()
    $Reason = if ($Failure.GetType().FullName -ceq 'Dumplings.InstallerInfrastructure.ReadBudgetExceededException') { 'LimitExceeded' }
    elseif ($Failure -is [NotSupportedException]) { 'Unsupported' }
    elseif ($Failure -is [IO.InvalidDataException] -or $Failure -is [IO.EndOfStreamException] -or $Failure -is [Xml.XmlException]) { 'Malformed' }
    else { 'ReadError' }
    $Diagnostic = $Failure.Message
  } finally {
    if ($View) { $View.Dispose() }
    if ($Source) {
      if ($OwnsStream) { $Source.Dispose() }
      elseif ($null -ne $Position) { $Source.Position = $Position }
    }
  }
  [pscustomobject][ordered]@{
    Status = $Status; Reason = $Reason; Diagnostic = $Diagnostic
    EvidenceScope = 'MSIXOuterMetadata'; EvidenceOnly = $true; WholeFileVerified = $false
    SourceRange       = [pscustomobject]@{ Offset = $Offset; Length = $MemberLength }
    RequestedFields   = [string[]]$Requested
    ObtainedFields    = [string[]]($Status -eq 'Complete' ? $Requested : @())
    UnavailableFields = [string[]]($Status -eq 'Complete' ? @() : $Requested)
    BytesRead         = $View ? $View.BytesRead : 0L
    Metadata          = $Metadata
  }
}

function Get-MSIXBundleApplicationRow {
  param ([xml]$Manifest, [string]$Architecture)

  $Root = $Manifest.DocumentElement
  $Lists = @($Root.ChildNodes | Where-Object { $_.LocalName -ceq 'Packages' -and $_.NamespaceURI -ceq $Root.NamespaceURI })
  if ($Lists.Count -ne 1) { throw [IO.InvalidDataException]::new('Expected one MSIX bundle package list.') }
  $Rows = @($Lists[0].ChildNodes | Where-Object {
      $_.LocalName -ceq 'Package' -and $_.NamespaceURI -ceq $Root.NamespaceURI -and
      $_.GetAttribute('Type') -ceq 'application' -and $_.GetAttribute('Architecture') -ieq $Architecture
    })
  if (!$Rows.Count) { throw [NotSupportedException]::new("The bundle does not author an application package for '$Architecture'.") }
  if ($Rows.Count -ne 1) { throw [IO.InvalidDataException]::new("The application package for '$Architecture' is ambiguous.") }
  $Rows[0]
}

function Get-MSIXBundlePackagePartialInfo {
  <#
  .SYNOPSIS
    Read one exact architecture-selected application package in an MSIX or AppX bundle.
  .PARAMETER Path
    Local bundle file. This operation owns the stream it opens.
  .PARAMETER Stream
    Borrowed readable, seekable source. Left open and restored to its original position.
  .PARAMETER Architecture
    Exact authored application architecture. No emulation or neutral fallback is inferred.
  .PARAMETER Offset
    Absolute bundle start in the source, default zero.
  .PARAMETER Length
    Bundle length. Omit to use the source remainder after Offset.
  .PARAMETER MaximumReadBytes
    Cumulative source reads for bundle and nested package together. Configure transport limits separately.
  .PARAMETER MaximumPackageReadBytes
    Additional cumulative read cap within the selected application member.
  .PARAMETER MaximumMetadataEntryBytes
    Maximum expanded size of each requested ZIP metadata entry.
  .PARAMETER IncludePackageSignature
    Hash the selected package's signature part if present. Does not hash the outer bundle's signature part or verify either signature.
  .OUTPUTS
    Detached bundle identity and selected package manifest. Only stored application members are supported.
    Incomplete evidence never returns metadata. Neither source is verified in full.
  #>
  [CmdletBinding(DefaultParameterSetName = 'Path')]
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, Position = 0, ParameterSetName = 'Path')][string]$Path,
    [Parameter(Mandatory, ParameterSetName = 'Stream')][IO.Stream]$Stream,
    [Parameter(Mandatory)][ValidateSet('x86', 'x64', 'arm', 'arm64', 'neutral')][string]$Architecture,
    [ValidateRange(0, [long]::MaxValue)][long]$Offset = 0,
    [ValidateRange(0, [long]::MaxValue)][long]$Length,
    [ValidateRange(1, [long]::MaxValue)][long]$MaximumReadBytes = 8MB,
    [ValidateRange(1, [long]::MaxValue)][long]$MaximumPackageReadBytes = 4MB,
    [ValidateRange(1, 4194304)][int]$MaximumMetadataEntryBytes = 4MB,
    [switch]$IncludePackageSignature
  )

  $Requested = [string[]]@('BundleIdentity'; 'PackageManifest'; if ($IncludePackageSignature) { 'PackageSignaturePartSha256' })
  $OwnsStream = $PSCmdlet.ParameterSetName -eq 'Path'
  $Source = $View = $PackageView = $Position = $BundleLength = $Selection = $Metadata = $null
  $Status = 'Incomplete'
  $Reason = $Diagnostic = $null
  try {
    $Source = $OwnsStream ? [IO.File]::OpenRead((Get-Item -LiteralPath $Path -Force -ErrorAction Stop).FullName) : $Stream
    if (!$Source.CanRead -or !$Source.CanSeek) { throw [NotSupportedException]::new('MSIX bundle selection requires a readable, seekable source.') }
    $Position = $Source.Position
    $BundleLength = $PSBoundParameters.ContainsKey('Length') ? $Length : $Source.Length - $Offset
    if ($Offset -gt $Source.Length -or $BundleLength -gt $Source.Length - $Offset) {
      throw [IO.InvalidDataException]::new('The MSIX bundle range is outside the source.')
    }
    $View = New-BoundedReadStream -Stream $Source -Offset $Offset -Length $BundleLength -LeaveOpen -MaximumReadBytes $MaximumReadBytes
    $Outer = Read-MSIXOuterMetadata -View $View -MaximumMetadataEntryBytes $MaximumMetadataEntryBytes -RequireUniqueParts
    if ($Outer.PackageKind -cne 'Bundle') { throw [NotSupportedException]::new('The outer archive is not an MSIX bundle.') }
    $Row = Get-MSIXBundleApplicationRow -Manifest $Outer.Manifest -Architecture $Architecture
    $Name = $Row.GetAttribute('FileName')
    $Version = $Row.GetAttribute('Version')
    $ResourceId = $Row.GetAttribute('ResourceId')
    if ($Name -notmatch '\.(appx|msix)\z' -or $Name -match '[\\:\x00-\x1f<>"|?*]' -or
      @($Name.Split('/') | Where-Object { !$_ -or $_ -match '[. ]\z' }).Count -or
      $Version -notmatch '\A[0-9]+(?:\.[0-9]+){3}\z') {
      throw [IO.InvalidDataException]::new('The authored application path or version is invalid.')
    }
    $OffsetText = $Row.GetAttribute('Offset')
    $SizeText = $Row.GetAttribute('Size')
    $DeclaredOffset = $DeclaredLength = 0L
    if ($OffsetText -cnotmatch '\A[0-9]+\z' -or $SizeText -cnotmatch '\A[0-9]+\z' -or
      ![long]::TryParse($OffsetText, [ref]$DeclaredOffset) -or ![long]::TryParse($SizeText, [ref]$DeclaredLength) -or
      $DeclaredLength -le 0 -or $DeclaredOffset -ge $BundleLength) {
      throw [IO.InvalidDataException]::new('The authored application coordinates are missing or invalid.')
    }

    $Member = Get-InstallerZipMemberRange -Stream $View -RelativeFilePath $Name
    if ($Member.Name -cne $Name -or $Member.Offset -ne $DeclaredOffset -or $Member.Length -ne $DeclaredLength) {
      throw [IO.InvalidDataException]::new('The authored application path and range disagree with the ZIP member.')
    }
    $Selection = [pscustomobject][ordered]@{
      FileName = $Name; Architecture = $Row.GetAttribute('Architecture'); Version = $Version; ResourceId = $ResourceId
      Offset = $Offset + $Member.Offset; Length = $Member.Length; Acquisition = 'StoredZipMember'; UsesZip64Footer = $Member.UsesZip64Footer
    }
    $PackageView = New-BoundedReadStream -Stream $View -Offset $Member.Offset -Length $Member.Length -LeaveOpen -MaximumReadBytes $MaximumPackageReadBytes
    $Inner = Read-MSIXOuterMetadata -View $PackageView -MaximumMetadataEntryBytes $MaximumMetadataEntryBytes `
      -RequireUniqueParts -IncludeSignature:$IncludePackageSignature
    if ($Inner.PackageKind -cne 'Package') { throw [IO.InvalidDataException]::new('The selected application member is not an MSIX package.') }
    $BundleRoot = $Outer.Manifest.DocumentElement
    $PackageRoot = $Inner.Manifest.DocumentElement
    $BundleId = $BundleRoot['Identity', $BundleRoot.NamespaceURI]
    $PackageId = $PackageRoot['Identity', $PackageRoot.NamespaceURI]
    if ($PackageId.GetAttribute('Name') -cne $BundleId.GetAttribute('Name') -or
      $PackageId.GetAttribute('Publisher') -cne $BundleId.GetAttribute('Publisher') -or
      $PackageId.GetAttribute('ProcessorArchitecture') -ine $Selection.Architecture -or
      $PackageId.GetAttribute('Version') -cne $Version -or $PackageId.GetAttribute('ResourceId') -cne $ResourceId) {
      throw [IO.InvalidDataException]::new('The selected package identity disagrees with its bundle declaration.')
    }
    $Values = [ordered]@{
      BundleIdentity  = [pscustomobject]@{ Name = $BundleId.GetAttribute('Name'); Publisher = $BundleId.GetAttribute('Publisher'); Version = $BundleId.GetAttribute('Version') }
      PackageManifest = $Inner.Manifest
    }
    if ($IncludePackageSignature) { $Values.PackageSignaturePartSha256 = $Inner.SignatureSha256 }
    $Metadata = [pscustomobject]$Values
    $Status = 'Complete'
  } catch [Management.Automation.PipelineStoppedException], [OperationCanceledException] { throw }
  catch {
    $Failure = $_.Exception.GetBaseException()
    $Reason = if ($Failure.GetType().FullName -ceq 'Dumplings.InstallerInfrastructure.ReadBudgetExceededException') { 'LimitExceeded' }
    elseif ($Failure -is [NotSupportedException]) { 'Unsupported' }
    elseif ($Failure -is [IO.InvalidDataException] -or $Failure -is [IO.EndOfStreamException] -or
      $Failure -is [IO.FileNotFoundException] -or $Failure -is [Xml.XmlException]) { 'Malformed' }
    else { 'ReadError' }
    $Diagnostic = $Failure.Message
  } finally {
    $CleanupFailure = $null
    foreach ($Resource in $PackageView, $View) {
      if ($Resource) { try { $Resource.Dispose() } catch { $CleanupFailure ??= $_.Exception.GetBaseException().Message } }
    }
    try {
      if ($Source) { if ($OwnsStream) { $Source.Dispose() } elseif ($null -ne $Position) { $Source.Position = $Position } }
    } catch { $CleanupFailure ??= $_.Exception.GetBaseException().Message }
    if ($CleanupFailure -and $Status -ceq 'Complete') {
      $Status = 'Incomplete'; $Reason = 'ReadError'; $Diagnostic = $CleanupFailure; $Metadata = $null
    }
  }
  [pscustomobject][ordered]@{
    Status = $Status; Reason = $Reason; Diagnostic = $Diagnostic
    EvidenceScope = 'MSIXSelectedBundlePackage'; EvidenceOnly = $true; WholeFileVerified = $false
    SourceRange = [pscustomobject]@{ Offset = $Offset; Length = $BundleLength }; Selection = $Selection
    RequestedFields   = $Requested
    ObtainedFields    = [string[]]($Status -ceq 'Complete' ? $Requested : @())
    UnavailableFields = [string[]]($Status -ceq 'Complete' ? @() : $Requested)
    BytesRead = $View ? $View.BytesRead : 0L; PackageBytesRead = $PackageView ? $PackageView.BytesRead : 0L
    Metadata          = $Metadata
  }
}

function Test-MSIXInstaller {
  <#
  .SYNOPSIS
    Identify a local AppX/MSIX package or bundle by OPC parts and manifest identity.
  .PARAMETER Path
    Local package candidate. Its extension and signature do not affect recognition.
  #>
  [OutputType([bool])]
  param ([Parameter(Mandatory, Position = 0)][string]$Path)

  $File = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
  try { $Archive = [IO.Compression.ZipFile]::OpenRead($File.FullName) }
  catch [IO.InvalidDataException] { return $false }

  try {
    $Package = $Archive.GetEntry('AppxManifest.xml')
    $Bundle = $Archive.GetEntry('AppxMetadata/AppxBundleManifest.xml')
    if ([bool]$Package -eq [bool]$Bundle -or -not $Archive.GetEntry('[Content_Types].xml') -or -not $Archive.GetEntry('AppxBlockMap.xml')) { return $false }

    $Stream = ($Package ?? $Bundle).Open()
    try {
      return $null -ne (Read-MSIXIdentityDocument -Stream $Stream -Bundle:([bool]$Bundle))
    } finally { $Stream.Dispose() }
  } catch [Xml.XmlException], [IO.InvalidDataException] {
    return $false
  } finally { $Archive.Dispose() }
}

function Get-MSIXPackageKind {
  <#
  .SYNOPSIS
    Read whether an AppX/MSIX archive is a direct package or bundle
  .PARAMETER Path
    The local package path
  #>
  [OutputType([string])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The local package path')]
    [string]$Path
  )

  process { (Get-MSIXPackageLayout -Path $Path).PackageKind }
}

function Get-MSIXPackageTypeInfo {
  <#
  .SYNOPSIS
    Resolve the WinGet installer type and package kind from authoritative hints and package contents
  .PARAMETER Path
    The package path or URI
  .PARAMETER InstallerTypeHint
    The known WinGet installer type, such as the type retained from an existing manifest
  .PARAMETER ContentType
    The package HTTP Content-Type value
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The package path or URI')]
    [string]$Path,

    [Parameter(HelpMessage = 'The known WinGet installer type')]
    [AllowNull()]
    [AllowEmptyString()]
    [ValidateScript({ [string]::IsNullOrWhiteSpace($_) -or $_ -in @('appx', 'msix') })]
    [string]$InstallerTypeHint,

    [Parameter(HelpMessage = 'The package HTTP Content-Type value')]
    [string]$ContentType
  )

  process {
    $Warnings = [System.Collections.Generic.List[object]]::new()
    $Layout = if (Test-Path -LiteralPath $Path -PathType Leaf) { Get-MSIXPackageLayout -Path $Path } else { $null }
    if ($Layout) { foreach ($Warning in $Layout.Diagnostics) { $Warnings.Add($Warning) } }

    # Extension and content type distinguish AppX from MSIX when available. Their physical OPC
    # structures are otherwise equivalent, so content alone can prove only package/bundle.
    $PathForExtension = if ([uri]::IsWellFormedUriString($Path, [System.UriKind]::Absolute)) { ([uri]$Path).AbsolutePath } else { $Path }
    $Extension = [System.IO.Path]::GetExtension($PathForExtension).ToLowerInvariant()
    $ExtensionInstallerType = switch ($Extension) {
      { $_ -in @('.appx', '.appxbundle') } { 'appx'; break }
      { $_ -in @('.msix', '.msixbundle') } { 'msix'; break }
    }
    $ExtensionPackageKind = switch ($Extension) {
      { $_ -in @('.appxbundle', '.msixbundle') } { 'Bundle'; break }
      { $_ -in @('.appx', '.msix') } { 'Package'; break }
    }

    $NormalizedContentType = if ([string]::IsNullOrWhiteSpace($ContentType)) { '' } else { $ContentType.Split(';', 2)[0].Trim().ToLowerInvariant() }
    $ContentTypeInstallerType = switch ($NormalizedContentType) {
      { $_ -in @('application/vnd.ms-appx', 'application/vnd.ms-appx.bundle', 'application/vns.ms-appx') } { 'appx'; break }
      { $_ -in @('application/msix', 'application/msixbundle') } { 'msix'; break }
    }
    $ContentTypePackageKind = switch ($NormalizedContentType) {
      { $_ -in @('application/vnd.ms-appx.bundle', 'application/msixbundle') } { 'Bundle'; break }
      { $_ -in @('application/vnd.ms-appx', 'application/msix') } { 'Package'; break }
    }

    $InstallerType = $null
    $Evidence = $null
    $IsAmbiguous = $false
    # Prefer the authored URL/path extension, then a manifest hint, HTTP type, and finally bundle
    # member names. Direct ambiguous packages use WinGet's compatible msix path with a warning.
    if ($ExtensionInstallerType) {
      $InstallerType = $ExtensionInstallerType
      $Evidence = 'PathExtension'
    } elseif (-not [string]::IsNullOrWhiteSpace($InstallerTypeHint)) {
      $InstallerType = $InstallerTypeHint
      $Evidence = 'InstallerTypeHint'
    } elseif ($ContentTypeInstallerType) {
      $InstallerType = $ContentTypeInstallerType
      $Evidence = 'HttpContentType'
    } elseif ($Layout -and $Layout.PackageKind -eq 'Bundle' -and $Layout.BundlePayloadTypes.Count -eq 1) {
      $InstallerType = $Layout.BundlePayloadTypes[0]
      $Evidence = 'BundlePayloadFileName'
    } elseif ($Layout) {
      # AppX and MSIX direct packages share the same package structures and WinGet execution path.
      $InstallerType = 'msix'
      $Evidence = 'WinGetCompatibleFallback'
      $IsAmbiguous = $true
      $Warnings.Add('The archive is an AppX/MSIX package, but AppX and MSIX cannot be distinguished from package content alone. Using the WinGet-compatible msix fallback.')
    } else {
      throw "Unsupported AppX/MSIX installer extension: $Extension. Supply a local package, InstallerTypeHint, or ContentType."
    }

    if ($Layout -and $ExtensionPackageKind -and $Layout.PackageKind -ne $ExtensionPackageKind) {
      $Warnings.Add("The extension indicates an AppX/MSIX $ExtensionPackageKind, but package content identifies a $($Layout.PackageKind).")
    }
    if ($Layout -and $ContentTypePackageKind -and $Layout.PackageKind -ne $ContentTypePackageKind) {
      $Warnings.Add("The HTTP content type indicates an AppX/MSIX $ContentTypePackageKind, but package content identifies a $($Layout.PackageKind).")
    }
    if ($ExtensionInstallerType -and $InstallerTypeHint -and $ExtensionInstallerType -ne $InstallerTypeHint) {
      $Warnings.Add("The path extension indicates installer type '$ExtensionInstallerType', but the supplied hint is '$InstallerTypeHint'. The path extension was preferred.")
    }

    [pscustomobject]@{
      InstallerType   = $InstallerType
      PackageKind     = $Layout ? $Layout.PackageKind : ($ExtensionPackageKind ?? $ContentTypePackageKind)
      Evidence        = $Evidence
      IsAmbiguous     = $IsAmbiguous
      ContentEvidence = $Layout
      Diagnostics     = @(Merge-InstallerDiagnostics -Diagnostic @(ConvertTo-InstallerDiagnostic -InputObject @([object[]]$Warnings) -Source 'MSIX' -Kind Incomplete -Areas Metadata))
    }
  }
}

function Get-MSIXInstallerType {
  <#
  .SYNOPSIS
    Get the WinGet installer type from AppX/MSIX package evidence
  .PARAMETER Path
    The package path or URI
  .PARAMETER InstallerTypeHint
    The known WinGet installer type when the local package path has no meaningful extension
  .PARAMETER ContentType
    The package HTTP Content-Type value
  #>
  [OutputType([string])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The package path or URI')]
    [string]$Path,

    [Parameter(HelpMessage = 'The known WinGet installer type')]
    [ValidateSet('appx', 'msix')]
    [string]$InstallerTypeHint,

    [Parameter(HelpMessage = 'The package HTTP Content-Type value')]
    [string]$ContentType
  )

  process { (Get-MSIXPackageTypeInfo -Path $Path -InstallerTypeHint $InstallerTypeHint -ContentType $ContentType).InstallerType }
}

function Get-MSIXManifest {
  <#
  .SYNOPSIS
    Read the MSIX/AppX package manifest
  .PARAMETER Path
    The path to the MSIX/AppX package
  #>
  [OutputType([string])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the MSIX/AppX package')]
    [string]$Path
  )

  process {
    $ZipFile = Get-MSIXZipArchive -Path $Path

    try {
      $ManifestText = (Read-MSIXZipEntryText -Archive $ZipFile -Name 'AppxManifest.xml') ?? (Read-MSIXZipEntryText -Archive $ZipFile -Name 'AppxMetadata/AppxBundleManifest.xml')
      if (-not $ManifestText) { throw 'The AppxManifest.xml or AppxBundleManifest.xml file does not exist in the package' }
      Write-Output -InputObject $ManifestText
    } finally {
      $ZipFile.Dispose()
    }
  }
}

function Get-MSIXPublisherHash {
  <#
  .SYNOPSIS
    Calculate the hash part of the MSIX package family name
  .PARAMETER PublisherName
    The publisher name
  .LINK
    https://marcinotorowski.com/2021/12/19/calculating-hash-part-of-msix-package-family-name
  #>
  [OutputType([string])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The publisher name')]
    [ValidateNotNullOrEmpty()]
    [string]$PublisherName
  )

  begin {
    $EncodingTable = '0123456789abcdefghjkmnpqrstvwxyz'
  }

  process {
    # Package family names encode the first 64 SHA-256 bits of the UTF-16 publisher using Microsoft's
    # 32-character alphabet; the padded 65th bit completes thirteen groups.
    $PublisherNameSha256 = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::Unicode.GetBytes($PublisherName))
    $PublisherNameSha256First8Binary = $PublisherNameSha256[0..7] | ForEach-Object { [System.Convert]::ToString($_, 2).PadLeft(8, '0') }
    $PublisherNameSha256Fisrt8BinaryPadded = [System.String]::Concat($PublisherNameSha256First8Binary).PadRight(65, '0')

    $Result = for ($i = 0; $i -lt $PublisherNameSha256Fisrt8BinaryPadded.Length; $i += 5) {
      $EncodingTable[[System.Convert]::ToInt32($PublisherNameSha256Fisrt8BinaryPadded.Substring($i, 5), 2)]
    }

    return [System.String]::Concat($Result)
  }
}

function Read-FamilyNameFromMSIX {
  <#
  .SYNOPSIS
    Read the family name of the MSIX/AppX package
  .PARAMETER Path
    The path to the MSIX/AppX package
  #>
  [OutputType([string])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the MSIX/AppX package')]
    [string]$Path
  )

  process {
    (Get-MSIXInfo -Path $Path).PackageFamilyName
  }
}

function Read-ProductVersionFromMSIX {
  <#
  .SYNOPSIS
    Read the product version of the MSIX/AppX package
  .PARAMETER Path
    The path to the MSIX/AppX package
  #>
  [OutputType([string])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the MSIX/AppX package')]
    [string]$Path
  )

  process {
    (Get-MSIXInfo -Path $Path).Version
  }
}

function Get-MSIXSignatureHash {
  <#
  .SYNOPSIS
    Calculate the hash of the MSIX/AppX package signature
  .PARAMETER Path
    The path to the MSIX/AppX package
  #>
  [OutputType([string])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the MSIX/AppX package')]
    [string]$Path
  )

  process {
    $ZipFile = Get-MSIXZipArchive -Path $Path

    try {
      $SignatureEntry = $ZipFile.GetEntry('AppxSignature.p7x')
      if (-not $SignatureEntry) { throw 'The AppxSignature.p7x file does not exist in the package' }

      $SignatureStream = $SignatureEntry.Open()
      try {
        Write-Output -InputObject ([Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($SignatureStream)))
      } finally {
        $SignatureStream.Dispose()
      }
    } finally {
      $ZipFile.Dispose()
    }
  }
}

# Keep the manifest-field name available without duplicating the implementation.
Set-Alias -Name 'Read-SignatureSha256FromMSIX' -Value 'Get-MSIXSignatureHash'


function Find-MSIXManifestDependencyPackageMapping {
  <#
  .SYNOPSIS
    Find the WinGet package mapping for an AppX framework identity.
  .PARAMETER PackageIdentifier
    The dependency identity read from a PackageDependency Name attribute.
  .OUTPUTS
    The matching mapping record, or no output when the framework is not approved for manifest dependencies.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory)]
    [ValidateNotNullOrWhiteSpace()]
    [string]$PackageIdentifier
  )

  process {
    foreach ($Mapping in $Script:MSIXDependencyPackageMappings) {
      foreach ($Pattern in $Mapping.PackageIdentityPatterns) {
        if ($PackageIdentifier -clike $Pattern) { return $Mapping }
      }
    }
  }
}


function Resolve-MSIXManifestDependencyPackageIdentifier {
  <#
  .SYNOPSIS
    Resolve an AppX framework identity name to its WinGet package identifier.
  .PARAMETER PackageIdentifier
    The dependency identity read from a PackageDependency Name attribute.
  .OUTPUTS
    The mapped WinGet package identifier. Known same-name package families and unknown identities are returned unchanged.
  #>
  [OutputType([string])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory)]
    [ValidateNotNullOrWhiteSpace()]
    [string]$PackageIdentifier
  )

  process {
    $Mapping = Find-MSIXManifestDependencyPackageMapping -PackageIdentifier $PackageIdentifier
    if ($Mapping -and -not [string]::IsNullOrWhiteSpace($Mapping.PackageIdentifier)) {
      return [string]$Mapping.PackageIdentifier
    }

    return $PackageIdentifier
  }
}


function Test-MSIXAllowedDependencyPackage {
  <#
  .SYNOPSIS
    Test whether an MSIX/AppX dependency package should be written to a WinGet manifest
  .PARAMETER PackageIdentifier
    The dependency package identity name
  #>
  [OutputType([bool])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The dependency package identity name')]
    [string]$PackageIdentifier
  )

  process {
    return $null -ne (Find-MSIXManifestDependencyPackageMapping -PackageIdentifier $PackageIdentifier)
  }
}

function Compare-MSIXDependencyMinimumVersion {
  <#
  .SYNOPSIS
    Compare two MSIX framework dependency minimum-version strings.
  .PARAMETER Left
    First version string. A missing value sorts before a present value.
  .PARAMETER Right
    Second version string. Valid System.Version values use numeric ordering; malformed values use ordinal ordering.
  #>
  param (
    [Parameter()]
    [string]$Left,

    [Parameter()]
    [string]$Right
  )

  if ([string]::IsNullOrWhiteSpace($Left)) { return -1 }
  if ([string]::IsNullOrWhiteSpace($Right)) { return 1 }

  try {
    return ([version]$Left).CompareTo([version]$Right)
  } catch {
    return [string]::CompareOrdinal($Left, $Right)
  }
}

function ConvertTo-MSIXManifestDependencyInfo {
  <#
  .SYNOPSIS
    Filter MSIX/AppX package dependencies for WinGet manifest authoring
  .DESCRIPTION
    Include only framework dependencies accepted by the Dumplings MSIX/AppX workflow, and report unknown dependencies as warnings for manual review.
  .PARAMETER PackageDependencies
    Raw dependency entries read from AppxManifest.xml files
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Position = 0, Mandatory, HelpMessage = 'Raw dependency entries read from AppxManifest.xml files')]
    [AllowEmptyCollection()]
    [psobject[]]$PackageDependencies
  )

  $AllowedById = [ordered]@{}
  $UnknownById = [ordered]@{}

  # Keep only the framework package families accepted by the authoring workflow. Unknown identities
  # remain explicit warnings rather than silently becoming manifest dependencies.
  foreach ($Dependency in $PackageDependencies) {
    if ([string]::IsNullOrWhiteSpace($Dependency.PackageIdentifier)) { continue }

    # Normalize package-family identities before allowlisting and deduplication. This preserves the
    # source MinVersion while emitting the package identifier that winget-pkgs can resolve.
    $SourcePackageIdentifier = [string]$Dependency.PackageIdentifier
    $PackageIdentifier = Resolve-MSIXManifestDependencyPackageIdentifier -PackageIdentifier $SourcePackageIdentifier
    $MinimumVersion = [string]$Dependency.MinimumVersion
    $Publisher = [string]$Dependency.Publisher
    $Target = (Test-MSIXAllowedDependencyPackage -PackageIdentifier $SourcePackageIdentifier) ? $AllowedById : $UnknownById

    if (-not $Target.Contains($PackageIdentifier)) {
      $Target[$PackageIdentifier] = [pscustomobject]@{
        PackageIdentifier = $PackageIdentifier
        MinimumVersion    = $MinimumVersion
        Publisher         = $Publisher
      }
      continue
    }

    # Preserve the highest minimum version when bundles contain duplicate dependency entries.
    if ((Compare-MSIXDependencyMinimumVersion -Left $MinimumVersion -Right $Target[$PackageIdentifier].MinimumVersion) -gt 0) {
      $Target[$PackageIdentifier].MinimumVersion = $MinimumVersion
    }
    if ([string]::IsNullOrWhiteSpace($Target[$PackageIdentifier].Publisher) -and -not [string]::IsNullOrWhiteSpace($Publisher)) {
      $Target[$PackageIdentifier].Publisher = $Publisher
    }
  }

  $Allowed = @($AllowedById.Values | Sort-Object -Property PackageIdentifier | ForEach-Object -Process {
      $Entry = [ordered]@{
        PackageIdentifier = $_.PackageIdentifier
      }
      if (-not [string]::IsNullOrWhiteSpace($_.MinimumVersion)) { $Entry.MinimumVersion = $_.MinimumVersion }
      [pscustomobject]$Entry
    })

  $Unknown = @($UnknownById.Values | Sort-Object -Property PackageIdentifier)
  $Diagnostics = @($Unknown | ForEach-Object -Process {
      New-InstallerDiagnostic -Id 'MSIX.Dependency.UnknownPackage' -Source 'MSIX' `
        -Message "Unknown MSIX/AppX package dependency '$($_.PackageIdentifier)' was found and was not included in manifest Dependencies." `
        -Kind Incomplete -Areas Metadata -AffectedFields Dependencies -Evidence $_
    })

  [pscustomobject]@{
    Dependencies               = [pscustomobject]@{
      PackageDependencies = $Allowed
    }
    UnknownPackageDependencies = $Unknown
    Diagnostics                = [object[]]$Diagnostics
  }
}

function ConvertTo-MSIXManifestAssociationInfo {
  <#
  .SYNOPSIS
    Extract protocol and file-extension declarations from AppX/MSIX manifests
  .PARAMETER Manifest
    Parsed context or metadata object produced by the corresponding format reader.
  #>
  [OutputType([pscustomobject])]
  param ([Parameter(Mandatory)][xml[]]$Manifest)

  $Protocols = [System.Collections.Generic.List[object]]::new()
  $FileExtensions = [System.Collections.Generic.List[object]]::new()
  $Warnings = [System.Collections.Generic.List[object]]::new()
  $SeenProtocols = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $SeenExtensions = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)

  # Namespace prefixes vary across manifest schema revisions, so classify extension declarations by
  # LocalName and Category instead of hard-coding one XML namespace.
  foreach ($Item in $Manifest) {
    foreach ($Extension in @($Item.GetElementsByTagName('*') | Where-Object { $_.LocalName -eq 'Extension' })) {
      $Category = [string]$Extension.GetAttribute('Category')
      if ($Category -eq 'windows.protocol') {
        foreach ($ProtocolNode in @($Extension.SelectNodes('.//*[local-name()="Protocol"]'))) {
          $Name = [string]$ProtocolNode.GetAttribute('Name')
          if ($Name -notmatch '^[A-Za-z][A-Za-z0-9+.-]{0,254}$') {
            if (-not [string]::IsNullOrWhiteSpace($Name)) { $Warnings.Add("Ignored non-literal MSIX protocol '$Name'.") }
            continue
          }
          if (-not $SeenProtocols.Add($Name)) { continue }
          $Protocols.Add([pscustomobject]@{
              Protocol    = $Name.ToLowerInvariant()
              Executable  = if ($Extension.HasAttribute('Executable')) { [string]$Extension.GetAttribute('Executable') } else { $null }
              EntryPoint  = if ($Extension.HasAttribute('EntryPoint')) { [string]$Extension.GetAttribute('EntryPoint') } else { $null }
              Source      = 'AppxManifest.xml windows.protocol extension'
              Declaration = $ProtocolNode.OuterXml
            })
        }
      } elseif ($Category -eq 'windows.fileTypeAssociation') {
        foreach ($AssociationNode in @($Extension.SelectNodes('.//*[local-name()="FileTypeAssociation"]'))) {
          $AssociationName = [string]$AssociationNode.GetAttribute('Name')
          foreach ($FileTypeNode in @($AssociationNode.SelectNodes('.//*[local-name()="FileType"]'))) {
            $ExtensionValue = ([string]$FileTypeNode.InnerText).Trim()
            if ($ExtensionValue -notmatch '^\.[A-Za-z0-9][A-Za-z0-9._+-]{0,254}$') {
              if (-not [string]::IsNullOrWhiteSpace($ExtensionValue)) { $Warnings.Add("Ignored non-literal MSIX file extension '$ExtensionValue'.") }
              continue
            }
            if (-not $SeenExtensions.Add($ExtensionValue)) { continue }
            $FileExtensions.Add([pscustomobject]@{
                FileExtension   = $ExtensionValue.TrimStart('.').ToLowerInvariant()
                Extension       = $ExtensionValue.ToLowerInvariant()
                AssociationName = $AssociationName
                Executable      = if ($Extension.HasAttribute('Executable')) { [string]$Extension.GetAttribute('Executable') } else { $null }
                EntryPoint      = if ($Extension.HasAttribute('EntryPoint')) { [string]$Extension.GetAttribute('EntryPoint') } else { $null }
                Source          = 'AppxManifest.xml windows.fileTypeAssociation extension'
                Declaration     = $AssociationNode.OuterXml
              })
          }
        }
      }
    }
  }

  [pscustomobject]@{
    Protocols                 = @($Protocols | Select-Object -ExpandProperty Protocol -Unique | Sort-Object)
    FileExtensions            = @($FileExtensions | Select-Object -ExpandProperty FileExtension -Unique | Sort-Object)
    ProtocolAssociations      = @($Protocols)
    FileExtensionAssociations = @($FileExtensions)
    Diagnostics               = @(Merge-InstallerDiagnostics -Diagnostic @(ConvertTo-InstallerDiagnostic -InputObject @([object[]]$Warnings) -Source 'MSIX' -Kind Incomplete -Areas Metadata))
  }
}

function Get-MSIXAssociationInfo {
  <#
  .SYNOPSIS
    Read declared protocol and file-extension associations from an MSIX/AppX package
  .PARAMETER Path
    Path to the installer or format artifact read by this function.
  #>
  [OutputType([pscustomobject])]
  param ([Parameter(Position = 0, ValueFromPipeline, Mandatory)][string]$Path)
  process { ConvertTo-MSIXManifestAssociationInfo -Manifest @(Get-MSIXManifestXmlList -Path $Path) }
}


function Get-MSIXInfo {
  <#
  .SYNOPSIS
    Read WinGet manifest metadata from an MSIX/AppX package
  .PARAMETER Path
    The path to the MSIX/AppX package
  .PARAMETER InstallerTypeHint
    The known WinGet installer type when the local package path has no meaningful extension
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the MSIX/AppX package')]
    [string]$Path,

    [Parameter(HelpMessage = 'The known WinGet installer type')]
    [ValidateSet('appx', 'msix')]
    [string]$InstallerTypeHint
  )

  process {
    $File = Get-Item -Path $Path -Force -ErrorAction Stop
    $PackageTypeInfo = Get-MSIXPackageTypeInfo -Path $File.FullName -InstallerTypeHint $InstallerTypeHint
    $Manifests = @(Get-MSIXManifestXmlList -Path $File.FullName)
    if ($Manifests.Count -eq 0) { throw 'No AppX/MSIX manifest could be read from the package' }

    # The first complete package identity supplies family-name fields; all manifests still
    # contribute platform, dependency, capability, and association evidence.
    $Identity = $Manifests | ForEach-Object { $_.GetElementsByTagName('Identity')[0] } | Where-Object { $_ -and $_.Name -and $_.Publisher } | Select-Object -First 1
    if (-not $Identity) { throw 'No package identity could be read from the AppX/MSIX manifest' }

    $TargetDeviceFamilies = foreach ($Manifest in $Manifests) {
      foreach ($Element in $Manifest.GetElementsByTagName('TargetDeviceFamily')) {
        [pscustomobject]@{
          Name       = [string]$Element.Name
          MinVersion = [string]$Element.MinVersion
        }
      }
    }

    $PackageDependencies = foreach ($Manifest in $Manifests) {
      foreach ($Element in $Manifest.GetElementsByTagName('PackageDependency')) {
        [pscustomobject]@{
          PackageIdentifier = [string]$Element.Name
          MinimumVersion    = [string]$Element.MinVersion
          Publisher         = [string]$Element.Publisher
        }
      }
    }
    $DependencyInfo = ConvertTo-MSIXManifestDependencyInfo -PackageDependencies @($PackageDependencies)
    $AssociationInfo = ConvertTo-MSIXManifestAssociationInfo -Manifest $Manifests

    # Separate restricted capabilities by the rescap prefix while retaining ordinary and device
    # capabilities in the normal manifest field.
    $Capabilities = foreach ($Manifest in $Manifests) {
      foreach ($Element in $Manifest.GetElementsByTagName('*')) {
        if ($Element.LocalName -notin @('Capability', 'DeviceCapability')) { continue }
        if ($Element.Prefix -eq 'rescap') { continue }
        if (-not [string]::IsNullOrWhiteSpace($Element.Name)) { [string]$Element.Name }
      }
    }

    $RestrictedCapabilities = foreach ($Manifest in $Manifests) {
      foreach ($Element in $Manifest.GetElementsByTagName('*')) {
        if ($Element.LocalName -ne 'Capability' -or $Element.Prefix -ne 'rescap') { continue }
        if (-not [string]::IsNullOrWhiteSpace($Element.Name)) { [string]$Element.Name }
      }
    }

    $DisplayName = ($Manifests | ForEach-Object { $_.GetElementsByTagName('DisplayName')[0] } | Where-Object { $_ } | Select-Object -First 1).'#text'
    $PublisherDisplayName = ($Manifests | ForEach-Object { $_.GetElementsByTagName('PublisherDisplayName')[0] } | Where-Object { $_ } | Select-Object -First 1).'#text'

    # WinGet can represent only the desktop and universal target families in
    # its Platform enum. Keep vendor-specific families such as MSIXCore.Desktop
    # as raw evidence, but do not emit them into a manifest or let their lower
    # MinVersion replace the minimum for a WinGet-supported platform.
    # Source: winget-cli AppInstallerCommonCore/MsixManifest.cpp
    $SupportedTargetDeviceFamilies = @($TargetDeviceFamilies | Where-Object { $_.Name -cin @('Windows.Desktop', 'Windows.Universal') })
    $MinimumOSVersion = ($SupportedTargetDeviceFamilies | Where-Object { -not [string]::IsNullOrWhiteSpace($_.MinVersion) } | Sort-Object -Property { [System.Version]$_.MinVersion } | Select-Object -First 1).MinVersion

    # Package identity and registration are defined by AppxManifest.xml rather
    # than an uninstall registry key. Keep ProductCode null and expose PFN as
    # its own structured identity field.
    [pscustomobject][ordered]@{
      Path                            = $File.FullName
      InstallerType                   = $PackageTypeInfo.InstallerType
      ProductCode                     = $null
      UpgradeCode                     = $null
      DisplayName                     = [string]$DisplayName
      DisplayVersion                  = [string]$Identity.Version
      Publisher                       = [string]$PublisherDisplayName
      Scope                           = $null
      DefaultInstallLocation          = $null
      WritesAppsAndFeaturesEntry      = $true
      AppsAndFeaturesProductCode      = $null
      AppsAndFeaturesInstallerType    = $PackageTypeInfo.InstallerType.ToLowerInvariant()
      Diagnostics                     = @(Merge-InstallerDiagnostics -Diagnostic @($PackageTypeInfo.Diagnostics, $DependencyInfo.Diagnostics, $AssociationInfo.Diagnostics))
      UnresolvedFields                = [string[]]@()
      ArpProfile                      = New-InstallerArpProfile -State 'None' -IdentityMode 'Unknown' -OwnerKind 'Product' -Source 'MSIX'
      PackageKind                     = $PackageTypeInfo.PackageKind
      InstallerTypeEvidence           = $PackageTypeInfo.Evidence
      InstallerTypeAmbiguous          = $PackageTypeInfo.IsAmbiguous
      IdentityName                    = [string]$Identity.Name
      Name                            = [string]$Identity.Name
      IdentityPublisher               = [string]$Identity.Publisher
      IdentityVersion                 = [string]$Identity.Version
      Version                         = [string]$Identity.Version
      Architecture                    = [string]$Identity.ProcessorArchitecture
      PublisherDisplayName            = [string]$PublisherDisplayName
      PackageFamilyName               = "$($Identity.Name)_$(Get-MSIXPublisherHash -PublisherName $Identity.Publisher)"
      Platform                        = @($SupportedTargetDeviceFamilies | Select-Object -ExpandProperty Name -Unique)
      MinimumOSVersion                = $MinimumOSVersion
      TargetDeviceFamilies            = @($TargetDeviceFamilies)
      UnsupportedTargetDeviceFamilies = @($TargetDeviceFamilies | Where-Object { $_.Name -cnotin @('Windows.Desktop', 'Windows.Universal') })
      Dependencies                    = $DependencyInfo.Dependencies
      UnknownPackageDependencies      = $DependencyInfo.UnknownPackageDependencies
      Protocols                       = $AssociationInfo.Protocols
      FileExtensions                  = $AssociationInfo.FileExtensions
      RegistryAssociationInfo         = $AssociationInfo
      Capabilities                    = @($Capabilities | Sort-Object -Unique)
      RestrictedCapabilities          = @($RestrictedCapabilities | Sort-Object -Unique)
      SignatureSha256                 = Read-SignatureSha256FromMSIX -Path $File.FullName
      AppsAndFeaturesEntries          = @([pscustomobject]@{
          DisplayName    = [string]$DisplayName
          Publisher      = [string]$PublisherDisplayName
          DisplayVersion = [string]$Identity.Version
        })
    }
  }
}

function Read-ProtocolsFromMSIX {
  <#
  .SYNOPSIS
    Read declared URL protocol names from an MSIX/AppX package
  .PARAMETER Path
    Path to the installer or format artifact read by this function.
  #>
  [OutputType([string[]])]
  param ([Parameter(Position = 0, ValueFromPipeline, Mandatory)][string]$Path)
  process { (Get-MSIXAssociationInfo -Path $Path).Protocols }
}

function Read-FileExtensionsFromMSIX {
  <#
  .SYNOPSIS
    Read declared file extensions from an MSIX/AppX package
  .PARAMETER Path
    Path to the installer or format artifact read by this function.
  #>
  [OutputType([string[]])]
  param ([Parameter(Position = 0, ValueFromPipeline, Mandatory)][string]$Path)
  process { (Get-MSIXAssociationInfo -Path $Path).FileExtensions }
}

function Read-PlatformFromMSIX {
  <#
  .SYNOPSIS
    Read Platform values from the MSIX/AppX package
  .PARAMETER Path
    The path to the MSIX/AppX package
  #>
  [OutputType([string[]])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the MSIX/AppX package')]
    [string]$Path
  )

  process { (Get-MSIXInfo -Path $Path).Platform }
}

function Read-MinimumOSVersionFromMSIX {
  <#
  .SYNOPSIS
    Read the MinimumOSVersion value from the MSIX/AppX package
  .PARAMETER Path
    The path to the MSIX/AppX package
  #>
  [OutputType([string])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the MSIX/AppX package')]
    [string]$Path
  )

  process { (Get-MSIXInfo -Path $Path).MinimumOSVersion }
}

function Read-DependenciesFromMSIX {
  <#
  .SYNOPSIS
    Read Dependencies values from the MSIX/AppX package
  .PARAMETER Path
    The path to the MSIX/AppX package
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the MSIX/AppX package')]
    [string]$Path
  )

  process { (Get-MSIXInfo -Path $Path).Dependencies }
}

function Read-CapabilitiesFromMSIX {
  <#
  .SYNOPSIS
    Read Capabilities values from the MSIX/AppX package
  .PARAMETER Path
    The path to the MSIX/AppX package
  #>
  [OutputType([string[]])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the MSIX/AppX package')]
    [string]$Path
  )

  process { (Get-MSIXInfo -Path $Path).Capabilities }
}

function Read-RestrictedCapabilitiesFromMSIX {
  <#
  .SYNOPSIS
    Read RestrictedCapabilities values from the MSIX/AppX package
  .PARAMETER Path
    The path to the MSIX/AppX package
  #>
  [OutputType([string[]])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the MSIX/AppX package')]
    [string]$Path
  )

  process { (Get-MSIXInfo -Path $Path).RestrictedCapabilities }
}

function Get-AppInstallerInfo {
  <#
  .SYNOPSIS
    Read the real AppX/MSIX package URL from an .appinstaller file
  .PARAMETER Uri
    The URI to the .appinstaller file
  .PARAMETER Path
    The path to the .appinstaller file
  .PARAMETER Content
    The .appinstaller XML content
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(ParameterSetName = 'Uri', Position = 0, Mandatory, HelpMessage = 'The URI to the .appinstaller file')]
    [uri]$Uri,

    [Parameter(ParameterSetName = 'Path', Position = 0, Mandatory, HelpMessage = 'The path to the .appinstaller file')]
    [string]$Path,

    [Parameter(ParameterSetName = 'Content', Position = 0, Mandatory, ValueFromPipeline, HelpMessage = 'The .appinstaller XML content')]
    [string]$Content
  )

  process {
    # Preserve the document URI so relative MainPackage/MainBundle references can
    # be resolved exactly as an App Installer client would resolve them.
    $BaseUri = $null
    $Xml = switch ($PSCmdlet.ParameterSetName) {
      'Uri' {
        $BaseUri = $Uri
        $Response = Invoke-WebRequest -Uri $Uri -ErrorAction Stop
        # Pass raw bytes or stream directly to the bounded XML reader so byte
        # limits apply before parsing and XML-declared encodings/BOMs survive.
        if ($Response.RawContentStream) {
          if ($Response.RawContentStream.CanSeek) { $Response.RawContentStream.Position = 0 }
          Read-InstallerXmlDocument -Stream $Response.RawContentStream -MaximumBytes 4MB
        } elseif ($Response.Content -is [byte[]]) {
          Read-InstallerXmlDocument -Bytes $Response.Content -MaximumBytes 4MB
        } else {
          ConvertFrom-InstallerXml -Content ([string]$Response.Content) -MaximumCharacters 4MB
        }
      }
      'Path' {
        $ContentPath = Get-Item -LiteralPath (Resolve-InstallerFileSystemPath -Path $Path -PathType Leaf) -Force
        $BaseUri = [uri]$ContentPath.FullName
        if (-not $BaseUri.IsAbsoluteUri) {
          $EscapedUnixPath = ($ContentPath.FullName -split '/' | ForEach-Object { [uri]::EscapeDataString($_) }) -join '/'
          $BaseUri = [uri]"file://$EscapedUnixPath"
        }
        Read-InstallerXmlDocument -Path $ContentPath.FullName -MaximumBytes 4MB
      }
      'Content' { ConvertFrom-InstallerXml -Content $Content -MaximumCharacters 4MB }
      default { throw 'Invalid parameter set.' }
    }

    # AppInstaller itself is not a WinGet-supported installer. It is a signed-
    # package locator, so require exactly one direct-child MainPackage or MainBundle.
    $AppInstaller = $Xml.DocumentElement
    if (-not $AppInstaller -or $AppInstaller.LocalName -cne 'AppInstaller') {
      throw 'The AppInstaller element does not exist in the .appinstaller file'
    }

    $MainCandidates = @($AppInstaller.ChildNodes | Where-Object {
        $_.NodeType -eq [System.Xml.XmlNodeType]::Element -and
        $_.NamespaceURI -ceq $AppInstaller.NamespaceURI -and
        $_.LocalName -cin @('MainPackage', 'MainBundle')
      })
    if ($MainCandidates.Count -eq 0) {
      throw 'The .appinstaller file does not contain MainPackage or MainBundle'
    }
    if ($MainCandidates.Count -gt 1) {
      throw 'The .appinstaller file must contain exactly one MainPackage or MainBundle element'
    }
    $MainElement = $MainCandidates[0]

    # Resolve relative URIs against the source document; raw Content input has no
    # trustworthy base and therefore leaves the authored value unchanged.
    $InstallerUri = if ($BaseUri -and -not [uri]::IsWellFormedUriString($MainElement.Uri, [System.UriKind]::Absolute)) {
      [uri]::new($BaseUri, [string]$MainElement.Uri).AbsoluteUri
    } else {
      [string]$MainElement.Uri
    }

    [pscustomobject]@{
      Version       = [string]($AppInstaller.Version ?? $MainElement.Version)
      MainKind      = $MainElement.LocalName
      InstallerUrl  = $InstallerUri
      # Get-MSIXInstallerType may inspect content when the URL suffix is absent or
      # misleading, avoiding extension-only package classification.
      InstallerType = Get-MSIXInstallerType -Path $InstallerUri
      Name          = [string]$MainElement.Name
      Publisher     = [string]$MainElement.Publisher
      Architecture  = [string]$MainElement.ProcessorArchitecture
    }
  }
}

Export-ModuleMember -Function @(
  'Get-MSIXZipArchive'
  'Read-MSIXZipEntryText'
  'Get-MSIXManifestXmlList'
  'Get-MSIXPackageLayout'
  'Read-MSIXIdentityDocument'
  'Read-MSIXBoundedEntry'
  'Get-MSIXTopLevelInfo'
  'Get-MSIXPartialInfo'
  'Get-MSIXBundlePackagePartialInfo'
  'Test-MSIXInstaller'
  'Get-MSIXPackageKind'
  'Get-MSIXPackageTypeInfo'
  'Get-MSIXInstallerType'
  'Get-MSIXManifest'
  'Get-MSIXPublisherHash'
  'Read-FamilyNameFromMSIX'
  'Read-ProductVersionFromMSIX'
  'Get-MSIXSignatureHash'
  'Find-MSIXManifestDependencyPackageMapping'
  'Resolve-MSIXManifestDependencyPackageIdentifier'
  'Test-MSIXAllowedDependencyPackage'
  'Compare-MSIXDependencyMinimumVersion'
  'ConvertTo-MSIXManifestDependencyInfo'
  'ConvertTo-MSIXManifestAssociationInfo'
  'Get-MSIXAssociationInfo'
  'Get-MSIXInfo'
  'Read-ProtocolsFromMSIX'
  'Read-FileExtensionsFromMSIX'
  'Read-PlatformFromMSIX'
  'Read-MinimumOSVersionFromMSIX'
  'Read-DependenciesFromMSIX'
  'Read-CapabilitiesFromMSIX'
  'Read-RestrictedCapabilitiesFromMSIX'
  'Get-AppInstallerInfo'
) -Alias Read-SignatureSha256FromMSIX
