#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0
# This consumer projects qualified base identity fields, not final installed-state
# evidence. Families and source acquisition are injected and remain independently owned.

function Test-WinGetPartialSourceBinding {
  <#
  .SYNOPSIS
    Check whether direct metadata describes the complete hash-verified local file.
  .PARAMETER Source
    Borrowed open file inspected by the family. Hashing advances its position to EOF.
  .PARAMETER Evidence
    Family envelope with a SourceRange measured from the start of Source.
  .PARAMETER ExpectedHash
    Declared whole-file SHA-256. Missing or malformed hashes do not qualify fields.
  .OUTPUTS
    Boolean. A selected member cannot qualify the identity of its containing file.
  #>
  param ([IO.FileStream]$Source, $Evidence, $ExpectedHash)

  if ($ExpectedHash -isnot [string] -or $ExpectedHash -cnotmatch '\A[0-9A-Fa-f]{64}\z') { return $false }
  $Envelope = [pscustomobject]$Evidence
  $Range = [pscustomobject](($Envelope.PSObject.Properties['SourceRange'])?.Value)
  if (!$Range) { return $false }
  $Offset = ($Range.PSObject.Properties['Offset'])?.Value
  $Length = ($Range.PSObject.Properties['Length'])?.Value
  if (($Offset -isnot [long] -and $Offset -isnot [int]) -or $Offset -ne 0 -or
    ($Length -isnot [long] -and $Length -isnot [int]) -or $Length -ne $Source.Length) { return $false }

  # Hash the same open file the reader inspected, not a second open of its path.
  $Source.Position = 0
  [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Source)) -ieq $ExpectedHash
}

function Read-WinGetPartialInstallerMetadata {
  <#
  .SYNOPSIS
    Read qualified identity fields through an explicitly supplied partial family.
  .PARAMETER Installer
    Effective authored installer entry. Only direct MSI/WiX and MSIX/AppX route
    implicitly. An explicit wrapper route accepts exe, or burn for Burn.
  .PARAMETER Family
    Explicit wrapper family ID. Only selected-MSI evidence is returned for wrappers,
    even for a caller-supplied local file. No wrapper identity fields are projected.
  .PARAMETER Registry
    Borrowed registry containing the selected family. No family is enabled implicitly.
  .PARAMETER Path
    Complete local file already acquired by the caller. This command owns only its stream.
    Direct fields require a whole-source range and a matching InstallerSha256 on that stream.
  .PARAMETER OpenStream
    Optional trusted factory accepting Uri and returning one owned readable, seekable
    stream. Configure HTTP request, response-byte and timeout bounds in that factory.
    It is never called when Path is supplied. There is no full-download fallback.
  .PARAMETER Options
    Family partial-reader options, including logical read bounds. Path and Stream are reserved.
    Wrapper routes require a trusted aggregate ReadMsi callback and any family-specific
    selectors. The MSI callback accepts Stream, Offset, Length and MaximumReadBytes.
  .OUTPUTS
    Detached evidence, qualified metadata names and transport counters. Metadata describes
    base MSI identity or the outer MSIX signature-part hash. Remote reads, subranges
    and selected MSI members are evidence only. WholeFileVerified stays false in the
    partial service envelope; the hash gate only qualifies direct field projection.
  #>
  [CmdletBinding()]
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][Collections.IDictionary]$Installer,
    [Parameter(Mandatory)]$Registry,
    [ValidateSet('burn', 'installshield', 'advanced-installer')][string]$Family,
    [string]$Path,
    [scriptblock]$OpenStream,
    [Collections.IDictionary]$Options = @{}
  )

  $Wrapper = $PSBoundParameters.ContainsKey('Family')
  $Type = $Installer['InstallerType']
  $SelectedFamily = if ($Wrapper) { $Family.ToLowerInvariant() } else {
    switch -CaseSensitive ($Type) {
      { $_ -cin 'msi', 'wix' } { 'msi' }
      { $_ -cin 'msix', 'appx' } { 'msix' }
    }
  }
  $Result = [pscustomobject][ordered]@{
    Status = 'Incomplete'; Reason = 'Unsupported'; Diagnostic = 'No qualified partial reader is selected for this installer.'
    Family = $SelectedFamily; EvidenceOnly = $true; WholeFileVerified = $false
    Evidence = $null; Metadata = $null; AvailableFields = [string[]]@(); Transport = $null
  }
  if ($Wrapper -and $Type -cne 'exe' -and !($SelectedFamily -ceq 'burn' -and $Type -ceq 'burn')) { return $Result }
  if (!$SelectedFamily -or !$Registry.ByName.ContainsKey($SelectedFamily) -or !$Registry.ByName[$SelectedFamily].PartialInspection) { return $Result }
  if ($Options.get_Keys() -icontains 'Path' -or $Options.get_Keys() -icontains 'Stream') { throw 'Specify partial input through Path or OpenStream, not Options.' }
  if ($Wrapper -and $Options['ReadMsi'] -isnot [scriptblock]) { throw 'Wrapper partial inspection requires an aggregate ReadMsi scriptblock in Options.' }
  if (!$Path -and !$OpenStream) { $Result.Diagnostic = 'No partial source factory was supplied.'; return $Result }

  $Source = $null
  try {
    if ($Path) {
      $File = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
      if ($File -isnot [IO.FileInfo]) { throw [ArgumentException]::new('Partial inspection requires a filesystem file.') }
      $Source = $File.OpenRead()
    } else {
      $Opened = @(& $OpenStream -Uri $Installer['InstallerUrl'])
      if ($Opened.Count -ne 1 -or $Opened[0] -isnot [IO.Stream]) {
        foreach ($Item in $Opened) { if ($Item -is [IO.Stream]) { $Item.Dispose() } }
        throw [ArgumentException]::new('The partial source factory must return exactly one stream.')
      }
      $Source = $Opened[0]
    }
    $Read = Invoke-InstallerFamilyOperation -Registry $Registry -Family $SelectedFamily -Operation InspectPartial -Stream $Source -Options $Options
    $Result.Evidence = $Read.Result
    if ($Read.Result) {
      $Result.Status = $Read.Result.Status
      $Result.Reason = $Read.Result.Reason
      $Result.Diagnostic = $Read.Result.Diagnostic
    }
    if ($Result.Status -ceq 'Complete') {
      $Metadata = [ordered]@{}
      # A Property table cannot prove ARP overrides, scope, location or switches.
      # Wrapper members do not qualify any outer identity fields, even with a local source.
      if ($SelectedFamily -ceq 'msi' -and $Read.Result.ObtainedFields -ccontains 'Properties') {
        if ($Read.Result.TransformsApplied -isnot [bool] -or $Read.Result.TransformsApplied -cne $false) { throw [IO.InvalidDataException]::new('Expected an untransformed base MSI database.') }
        foreach ($Name in 'ProductCode', 'UpgradeCode') {
          $Value = $Read.Result.Metadata.Properties.$Name
          # A successfully read table can still lack an optional property.
          # Keep that absence in the raw evidence, not in qualified update fields.
          if ($null -ne $Value -and $Value -cne '') { $Metadata[$Name] = $Value }
        }
      } elseif ($SelectedFamily -ceq 'msix' -and $Read.Result.ObtainedFields -ccontains 'SignatureSha256') {
        $Value = $Read.Result.Metadata.SignatureSha256
        if ($null -ne $Value -and $Value -cne '') { $Metadata.SignatureSha256 = $Value }
      }
      if ($Metadata.Count -and (!$Path -or !(Test-WinGetPartialSourceBinding -Source $Source -Evidence $Read.Result -ExpectedHash $Installer['InstallerSha256']))) {
        $Metadata.Clear()
      }
      $Result.Metadata = $Metadata
      $Result.AvailableFields = [string[]]@($Metadata.Keys)
    }
  } catch [Management.Automation.PipelineStoppedException], [OperationCanceledException] { throw }
  catch {
    # Factory exceptions can contain a signed URL. Keep acquisition details in
    # the owning transport and publish only a safe failure category here.
    $Result.Status = 'Incomplete'; $Result.Reason = 'ReadError'
    $Result.Diagnostic = 'Partial source inspection failed; existing fields are retained.'
    $Result.Evidence = $null; $Result.Metadata = $null; $Result.AvailableFields = [string[]]@()
  } finally {
    if ($Source) {
      try {
        $Requests = $Source.PSObject.Properties['RequestsUsed']
        $Bytes = $Source.PSObject.Properties['ResponseBytesRead']
        $Ranges = $Source.PSObject.Properties['CompletedRanges']
        if ($Requests -and $Bytes) {
          $Result.Transport = [pscustomobject][ordered]@{
            Requests = $Requests.Value; ResponseBodyBytes = $Bytes.Value
            Ranges = @($(if ($Ranges) { foreach ($Range in $Ranges.Value) { [pscustomobject]@{ Offset = $Range.Offset; Length = $Range.Length } } }))
          }
        }
      } finally { $Source.Dispose() }
    }
  }
  $Result
}

function New-WinGetPartialInstallerService {
  <#
  .SYNOPSIS
    Bind a registry and source factory into the updater's partial service contract.
  .PARAMETER Registry
    Caller-owned family registry, kept alive for the lifetime of the returned service.
  .PARAMETER OpenStream
    Trusted bounded source factory. The service disposes each returned stream after reading.
  .PARAMETER Family
    Explicit wrapper route for this service. Without it, only direct families are routed.
  .PARAMETER Options
    Per-operation family options. The top-level map is copied when the service is created.
  .OUTPUTS
    A read-only command map with InspectPartial, for Services['WinGet.Update.Partial'].
    The callback accepts Installer and optional Path and returns detached evidence.
  #>
  [CmdletBinding()]
  [OutputType([Collections.ObjectModel.ReadOnlyDictionary[string, object]])]
  param (
    [Parameter(Mandatory)]$Registry,
    [ValidateSet('burn', 'installshield', 'advanced-installer')][string]$Family,
    [scriptblock]$OpenStream,
    [Collections.IDictionary]$Options = @{}
  )
  $SavedOptions = @{}
  foreach ($Key in $Options.get_Keys()) { $SavedOptions[$Key] = $Options[$Key] }
  $Route = @{}
  if ($PSBoundParameters.ContainsKey('Family')) { $Route.Family = $Family }
  $Command = ${function:Read-WinGetPartialInstallerMetadata}
  $Callback = {
    param([Collections.IDictionary]$Installer, [string]$Path)
    & $Command -Installer $Installer -Path $Path -Registry $Registry -OpenStream $OpenStream -Options $SavedOptions @Route
  }.GetNewClosure()
  $Commands = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
  $Commands.Add('InspectPartial', $Callback)
  [Collections.ObjectModel.ReadOnlyDictionary[string, object]]::new($Commands)
}

Export-ModuleMember -Function Read-WinGetPartialInstallerMetadata, New-WinGetPartialInstallerService
