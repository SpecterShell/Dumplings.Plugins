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

  [hashtable] GetIdentity() {
    return @{ Kind = 'ReadChain'; Sources = @($this.GetSources().ForEach({ $_.GetIdentity() })) }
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
    $Versions = [Collections.Generic.List[string]]::new()
    $Seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $Provenance = [Collections.Generic.List[object]]::new()
    $Listings = [Collections.Generic.List[hashtable]]::new()
    $Missing = $null
    $Readers = $this.GetSources()
    for ($Index = 0; $Index -lt $Readers.Count; $Index++) {
      $Reader = $Readers[$Index]
      $Result = $Reader.GetVersions($PackageIdentifier)
      if ($Result.Status -ceq 'Found') {
        foreach ($Version in $Result.Versions) {
          if ($Seen.Add($Version)) { $Versions.Add($Version) }
        }
        $Listings.Add(@{ Status = 'Found'; Versions = [string[]]@($Result.Versions); Snapshot = $Result.Snapshot })
        $Provenance.Add($Result.Provenance)
        if ($this.ListingMode -ceq 'FirstFound') {
          for ($Rest = $Index + 1; $Rest -lt $Readers.Count; $Rest++) {
            $Listings.Add(@{ Status = 'NotQueried' })
          }
          break
        }
      } else {
        if (!$this.CanFallback($Result)) { return @{ Status = $Result.Status; Versions = [string[]]@(); Provenance = $null } }
        if ($this.IsBetterAbsence($Missing, $Result)) { $Missing = $Result }
        $Listings.Add(@{ Status = $Result.Status })
      }
    }
    if ($Versions.Count) {
      return @{
        Status = 'Found'; Versions = [string[]]@($Versions | Sort-Object -Property { [WinGetVersion]$_ } -Stable)
        Provenance = $Provenance.ToArray()
        Snapshot = @{ Owner = $this.SnapshotOwner; PackageIdentifier = $PackageIdentifier; Listings = $Listings.ToArray() }
      }
    }
    return $Missing
  }

  [hashtable] ReadManifests([string]$PackageIdentifier, [string]$PackageVersion) {
    $Missing = $null
    foreach ($Reader in $this.GetSources()) {
      $Result = $Reader.ReadManifests($PackageIdentifier, $PackageVersion)
      if ($Result.Status -ceq 'Found' -or !$this.CanFallback($Result)) { return $Result }
      if ($this.IsBetterAbsence($Missing, $Result)) { $Missing = $Result }
    }
    return $Missing
  }

  [hashtable] ReadManifests([string]$PackageIdentifier, [string]$PackageVersion, [Collections.IDictionary]$Snapshot) {
    $Readers = $this.GetSources()
    if (!$Snapshot -or $Snapshot['Owner'] -ne $this.SnapshotOwner -or $Snapshot['PackageIdentifier'] -cne $PackageIdentifier -or
      $Snapshot['Listings'].Count -ne $Readers.Count) {
      throw 'Use the version listing snapshot from this repository read chain for the same package.'
    }
    # Follow the precedence captured by listing. Do not retry earlier missing
    # sources or substitute another source if the selected snapshot fails.
    for ($Index = 0; $Index -lt $Readers.Count; $Index++) {
      $Listing = $Snapshot['Listings'][$Index]
      if ($Listing.Status -cne 'Found') { continue }
      if ($PackageVersion -cnotin $Listing.Versions) {
        if (!$this.Fallback.Contains('VersionNotFound')) { break }
        continue
      }
      if (!$Listing.Snapshot) { throw 'The selected repository source does not provide version listing snapshots.' }
      $Result = $Readers[$Index].ReadManifests($PackageIdentifier, $PackageVersion, $Listing.Snapshot)
      if ($Result.Status -cne 'Found') { throw "Version '$PackageVersion' is unavailable at its listed source. List versions again." }
      return $Result
    }
    return @{ Status = 'VersionNotFound'; Documents = $null; Provenance = $null }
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
