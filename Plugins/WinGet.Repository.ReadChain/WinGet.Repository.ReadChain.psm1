#Requires -Version 7.6
# SPDX-License-Identifier: Apache-2.0

[NoRunspaceAffinity()]
class WinGetRepositoryReadChain : IDisposable {
  hidden [object[]]$Sources
  hidden [Collections.Generic.HashSet[string]]$Fallback
  hidden [string]$ListingMode = 'Union'
  hidden [guid]$SnapshotOwner = [guid]::NewGuid()

  WinGetRepositoryReadChain([object[]]$Sources, [Collections.IDictionary]$Config) {
    foreach ($Key in $Config.get_Keys()) {
      if ($Key -cnotin 'FallbackOn', 'ListingMode') { throw "Unknown repository read chain setting '$Key'." }
    }
    if ($Config.get_Keys() -ccontains 'ListingMode') {
      $Mode = $Config['ListingMode']
      if ($Mode -isnot [string] -or $Mode -cnotin 'Union', 'FirstFound') {
        throw "Invalid repository read chain ListingMode '$Mode'. Use 'Union' or 'FirstFound'."
      }
      $this.ListingMode = $Mode
    }
    $Allowed = $Config['FallbackOn']
    $this.Fallback = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    if ($Allowed -isnot [Collections.IList]) { throw 'FallbackOn must be a list of typed missing results.' }
    foreach ($Status in $Allowed) {
      if ($Status -cnotin 'MissingLocalRoot', 'PackageNotFound', 'VersionNotFound' -or !$this.Fallback.Add($Status)) {
        throw "Invalid or duplicate repository fallback status '$Status'."
      }
    }
    if (!$Sources.Count) { throw 'A repository read chain requires at least one source.' }
    $Seen = [Collections.Generic.HashSet[object]]::new([Collections.Generic.ReferenceEqualityComparer]::Instance)
    foreach ($Reader in $Sources) {
      if ($null -eq $Reader -or !$Reader.PSObject.Methods['GetVersions'] -or !$Reader.PSObject.Methods['ReadManifests'] -or
        !$Reader.PSObject.Methods['GetIdentity'] -or !$Seen.Add($Reader)) { throw 'Read chain sources must be distinct repository readers.' }
    }
    $this.Sources = $Sources.Clone()
  }

  hidden [object[]] GetSources() {
    if (!$this.Sources) { throw [ObjectDisposedException]::new('WinGet repository read chain') }
    return $this.Sources
  }

  [hashtable] GetDescriptor() {
    return @{ Kind = 'ReadChain'; SourceCount = $this.GetSources().Count }
  }

  [hashtable] GetIdentity() {
    return @{ Kind = 'ReadChain'; Sources = @($this.GetSources().ForEach({ $_.GetIdentity() })) }
  }

  hidden [Collections.Specialized.OrderedDictionary] BuildTraceEntry([int]$Index, [object]$Reader, [string]$Status, [object]$Provenance) {
    $Identity = $null
    $Revision = $null
    if ($Provenance -is [Collections.IDictionary]) {
      if ($Provenance.Contains('Identity') -and $Provenance['Identity'] -is [Collections.IDictionary]) {
        $Identity = $Provenance['Identity']
      }
      if ($Provenance.Contains('Revision') -and -not [string]::IsNullOrWhiteSpace([string]$Provenance['Revision'])) {
        $Revision = [string]$Provenance['Revision']
      }
    }
    if ($null -eq $Identity -and $null -ne $Reader -and $Reader.PSObject.Methods['GetDescriptor']) {
      $Desc = $Reader.GetDescriptor()
      if ($Desc -is [Collections.IDictionary]) { $Identity = $Desc }
    }
    $Kind = if ($null -ne $Identity -and $Identity.Contains('Kind') -and -not [string]::IsNullOrWhiteSpace([string]$Identity['Kind'])) {
      [string]$Identity['Kind']
    } elseif ($null -ne $Reader) {
      $Reader.GetType().Name
    } else {
      'Source'
    }
    $Source = ''
    if ($null -ne $Identity) {
      if ($Kind -ceq 'Local' -and $Identity.Contains('Path') -and -not [string]::IsNullOrWhiteSpace([string]$Identity['Path'])) {
        $Source = [IO.Path]::GetFileName(([string]$Identity['Path']).TrimEnd('\', '/'))
      } elseif ($Kind -ceq 'GitHub' -and $Identity.Contains('Owner') -and $Identity.Contains('Repository')) {
        $RevLabel = if ($Revision) {
          if ($Revision.Length -gt 7) { $Revision.Substring(0, 7) } else { $Revision }
        } elseif ($Identity.Contains('Ref') -and -not [string]::IsNullOrWhiteSpace([string]$Identity['Ref'])) {
          [string]$Identity['Ref']
        } else {
          ''
        }
        $Source = if ($RevLabel) { "$($Identity['Owner'])/$($Identity['Repository'])@$RevLabel" } else { "$($Identity['Owner'])/$($Identity['Repository'])" }
      } elseif ($Kind -ceq 'ReadChain' -and $Identity.Contains('SourceCount')) {
        $Source = "$($Identity['SourceCount']) sources"
      }
    }
    return [ordered]@{
      Index    = $Index
      Kind     = $Kind
      Source   = $Source
      Status   = $Status
      Revision = $Revision
    }
  }

  hidden static [hashtable] WithTrace([Collections.IDictionary]$Result, [object[]]$Trace) {
    $Copy = @{}
    if ($null -ne $Result) {
      foreach ($Entry in $Result.GetEnumerator()) { $Copy[$Entry.Key] = $Entry.Value }
    }
    $Copy['Trace'] = [object[]]@($Trace)
    return $Copy
  }

  hidden static [hashtable] InvokeReaderGetVersions([object]$Reader, [string]$PackageIdentifier, [Collections.IDictionary]$Options) {
    if ($null -ne $Options) {
      $Method = $Reader.PSObject.Methods['GetVersions']
      if ($null -ne $Method -and @($Method.OverloadDefinitions | Where-Object { $_ -match ',' }).Count -gt 0) {
        return $Reader.GetVersions($PackageIdentifier, $Options)
      }
    }
    return $Reader.GetVersions($PackageIdentifier)
  }

  hidden [bool] CanFallback([object]$Result) {
    if ($Result.Status -cnotin 'MissingLocalRoot', 'PackageNotFound', 'VersionNotFound') { throw 'A repository reader returned an unknown result status.' }
    return $this.Fallback.Contains($Result.Status)
  }

  hidden [bool] IsBetterAbsence([object]$Missing, [object]$Result) {
    return (!$Missing -or $Result.Status -ceq 'VersionNotFound' -or
      ($Missing.Status -ceq 'MissingLocalRoot' -and $Result.Status -ceq 'PackageNotFound'))
  }

  [hashtable] GetVersions([string]$PackageIdentifier) {
    return $this.GetVersions($PackageIdentifier, $null)
  }

  [hashtable] GetVersions([string]$PackageIdentifier, [Collections.IDictionary]$Options) {
    $Versions = [Collections.Generic.List[string]]::new()
    $Seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $Provenance = [Collections.Generic.List[object]]::new()
    $Listings = [Collections.Generic.List[hashtable]]::new()
    $Trace = [Collections.Generic.List[object]]::new()
    $Missing = $null
    $Readers = $this.GetSources()
    for ($Index = 0; $Index -lt $Readers.Count; $Index++) {
      $Reader = $Readers[$Index]
      $Result = [WinGetRepositoryReadChain]::InvokeReaderGetVersions($Reader, $PackageIdentifier, $Options)
      if ($Result.Status -ceq 'Found') {
        foreach ($Version in $Result.Versions) {
          if ($Seen.Add($Version)) { $Versions.Add($Version) }
        }
        $TraceEntry = $this.BuildTraceEntry($Index, $Reader, 'Found', $Result.Provenance)
        $Listings.Add(@{ Status = 'Found'; Versions = [string[]]@($Result.Versions); Snapshot = $Result.Snapshot; TraceKind = $TraceEntry.Kind; TraceSource = $TraceEntry.Source; TraceRevision = $TraceEntry.Revision })
        $Provenance.Add($Result.Provenance)
        $Trace.Add($TraceEntry)
        if ($this.ListingMode -ceq 'FirstFound') {
          for ($Rest = $Index + 1; $Rest -lt $Readers.Count; $Rest++) {
            $SkippedTrace = $this.BuildTraceEntry($Rest, $Readers[$Rest], 'NotQueried', $null)
            $Listings.Add(@{ Status = 'NotQueried'; TraceKind = $SkippedTrace.Kind; TraceSource = $SkippedTrace.Source; TraceRevision = $SkippedTrace.Revision })
            $Trace.Add($SkippedTrace)
          }
          break
        }
      } else {
        $MissTrace = $this.BuildTraceEntry($Index, $Reader, [string]$Result.Status, $Result.Provenance)
        $Trace.Add($MissTrace)
        if (!$this.CanFallback($Result)) {
          for ($Rest = $Index + 1; $Rest -lt $Readers.Count; $Rest++) {
            $Trace.Add($this.BuildTraceEntry($Rest, $Readers[$Rest], 'NotQueried', $null))
          }
          return @{ Status = $Result.Status; Versions = [string[]]@(); Provenance = $null; Trace = [object[]]$Trace.ToArray() }
        }
        if ($this.IsBetterAbsence($Missing, $Result)) { $Missing = $Result }
        $Listings.Add(@{ Status = $Result.Status; TraceKind = $MissTrace.Kind; TraceSource = $MissTrace.Source; TraceRevision = $MissTrace.Revision })
      }
    }
    if ($Versions.Count) {
      return @{
        Status = 'Found'; Versions = [string[]]@($Versions | Sort-Object -Property { [WinGetVersion]$_ } -Stable)
        Provenance = $Provenance.ToArray()
        Snapshot = @{ Owner = $this.SnapshotOwner; PackageIdentifier = $PackageIdentifier; Listings = $Listings.ToArray() }
        Trace = [object[]]$Trace.ToArray()
      }
    }
    return [WinGetRepositoryReadChain]::WithTrace($Missing, [object[]]$Trace.ToArray())
  }

  [hashtable] ReadManifests([string]$PackageIdentifier, [string]$PackageVersion) {
    $Missing = $null
    $Trace = [Collections.Generic.List[object]]::new()
    $Readers = $this.GetSources()
    for ($Index = 0; $Index -lt $Readers.Count; $Index++) {
      $Reader = $Readers[$Index]
      $Result = $Reader.ReadManifests($PackageIdentifier, $PackageVersion)
      $Trace.Add($this.BuildTraceEntry($Index, $Reader, [string]$Result.Status, $Result.Provenance))
      if ($Result.Status -ceq 'Found' -or !$this.CanFallback($Result)) {
        for ($Rest = $Index + 1; $Rest -lt $Readers.Count; $Rest++) {
          $Trace.Add($this.BuildTraceEntry($Rest, $Readers[$Rest], 'NotQueried', $null))
        }
        return [WinGetRepositoryReadChain]::WithTrace($Result, [object[]]$Trace.ToArray())
      }
      if ($this.IsBetterAbsence($Missing, $Result)) { $Missing = $Result }
    }
    return [WinGetRepositoryReadChain]::WithTrace($Missing, [object[]]$Trace.ToArray())
  }

  [hashtable] ReadManifests([string]$PackageIdentifier, [string]$PackageVersion, [Collections.IDictionary]$Snapshot) {
    $Readers = $this.GetSources()
    if (!$Snapshot -or $Snapshot['Owner'] -ne $this.SnapshotOwner -or $Snapshot['PackageIdentifier'] -cne $PackageIdentifier -or
      $Snapshot['Listings'].Count -ne $Readers.Count) {
      throw 'Use the version listing snapshot from this repository read chain for the same package.'
    }
    # Follow the precedence captured by listing. Do not retry earlier missing
    # sources or substitute another source if the selected snapshot fails.
    $Trace = [Collections.Generic.List[object]]::new()
    for ($Index = 0; $Index -lt $Readers.Count; $Index++) {
      $Listing = $Snapshot['Listings'][$Index]
      $CapturedKind = if ($Listing.Contains('TraceKind')) { [string]$Listing['TraceKind'] } else { $null }
      $CapturedSource = if ($Listing.Contains('TraceSource')) { [string]$Listing['TraceSource'] } else { $null }
      $CapturedRevision = if ($Listing.Contains('TraceRevision')) { $Listing['TraceRevision'] } else { $null }
      if ($Listing.Status -cne 'Found') {
        if ($CapturedKind) {
          $Trace.Add([ordered]@{ Index = $Index; Kind = $CapturedKind; Source = $CapturedSource; Status = [string]$Listing.Status; Revision = $CapturedRevision })
        } else {
          $Trace.Add($this.BuildTraceEntry($Index, $Readers[$Index], [string]$Listing.Status, $null))
        }
        continue
      }
      if ($PackageVersion -cnotin $Listing.Versions) {
        if ($CapturedKind) {
          $Trace.Add([ordered]@{ Index = $Index; Kind = $CapturedKind; Source = $CapturedSource; Status = 'VersionNotFound'; Revision = $CapturedRevision })
        } else {
          $Trace.Add($this.BuildTraceEntry($Index, $Readers[$Index], 'VersionNotFound', $null))
        }
        if (!$this.Fallback.Contains('VersionNotFound')) {
          for ($Rest = $Index + 1; $Rest -lt $Readers.Count; $Rest++) {
            $RestListing = $Snapshot['Listings'][$Rest]
            if ($RestListing.Contains('TraceKind')) {
              $Trace.Add([ordered]@{ Index = $Rest; Kind = [string]$RestListing['TraceKind']; Source = [string]$RestListing['TraceSource']; Status = 'NotQueried'; Revision = $RestListing['TraceRevision'] })
            } else {
              $Trace.Add($this.BuildTraceEntry($Rest, $Readers[$Rest], 'NotQueried', $null))
            }
          }
          break
        }
        continue
      }
      if (!$Listing.Snapshot) { throw 'The selected repository source does not provide version listing snapshots.' }
      $Result = $Readers[$Index].ReadManifests($PackageIdentifier, $PackageVersion, $Listing.Snapshot)
      if ($Result.Status -cne 'Found') { throw "Version '$PackageVersion' is unavailable at its listed source. List versions again." }
      if ($CapturedKind) {
        $Trace.Add([ordered]@{ Index = $Index; Kind = $CapturedKind; Source = $CapturedSource; Status = 'Found'; Revision = $CapturedRevision })
      } else {
        $Trace.Add($this.BuildTraceEntry($Index, $Readers[$Index], 'Found', $Result.Provenance))
      }
      for ($Rest = $Index + 1; $Rest -lt $Readers.Count; $Rest++) {
        $RestListing = $Snapshot['Listings'][$Rest]
        if ($RestListing.Contains('TraceKind')) {
          $Trace.Add([ordered]@{ Index = $Rest; Kind = [string]$RestListing['TraceKind']; Source = [string]$RestListing['TraceSource']; Status = 'NotQueried'; Revision = $RestListing['TraceRevision'] })
        } else {
          $Trace.Add($this.BuildTraceEntry($Rest, $Readers[$Rest], 'NotQueried', $null))
        }
      }
      return [WinGetRepositoryReadChain]::WithTrace($Result, [object[]]$Trace.ToArray())
    }
    return @{ Status = 'VersionNotFound'; Documents = $null; Provenance = $null; Trace = [object[]]$Trace.ToArray() }
  }

  [void] Dispose() { $this.Sources = $null }
}

function New-WinGetRepositoryReadChainDefinition {
  <#
  .SYNOPSIS
    Define a reader that lists all source versions and reads exact versions in source order.
  .OUTPUTS
    A Core runtime definition. Bind sources to an ordered, nonempty list of winget.repository.read instances.
    The chain borrows its sources. Core owns their lifetimes.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Defines callbacks without activating them.')]
  [CmdletBinding()]
  [OutputType([hashtable])]
  param ()

  @{
    Id = 'WinGet.Repository.ReadChain'
    Requires = @{ sources = @{ Capability = 'winget.repository.read'; Multiple = $true } }
    Provides = @('winget.repository.read')
    Apply = {
      param ($Context, $Config)
      $Chain = [WinGetRepositoryReadChain]::new($Context.Services['sources'], $Config)
      $Context.Scope.Own($Chain)
      $Context.Provide('winget.repository.read', $Chain)
    }
  }
}

Export-ModuleMember -Function New-WinGetRepositoryReadChainDefinition
