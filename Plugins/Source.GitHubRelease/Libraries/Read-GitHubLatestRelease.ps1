# SPDX-License-Identifier: Apache-2.0

# Return the release verbatim so each task can use its own asset and metadata rules.
param (
  [Parameter(Mandatory)][System.Collections.IDictionary]$Options,
  $Services,
  $Scope,
  [scriptblock]$Request
)

$IncludePrerelease = $Options.Contains('IncludePrerelease') -and [bool]$Options['IncludePrerelease']
$TagPattern = if ($Options.Contains('TagPattern')) { [string]$Options['TagPattern'] } else { $null }
$AssetPattern = if ($Options.Contains('AssetPattern')) { [string]$Options['AssetPattern'] } else { $null }
$NeedsListQuery = $IncludePrerelease -or -not [string]::IsNullOrWhiteSpace($TagPattern) -or -not [string]::IsNullOrWhiteSpace($AssetPattern)

if (-not $NeedsListQuery) {
  $Uri = [uri]"https://api.github.com/repos/$($Options.Repository)/releases/latest"
  if ($Request) { return (& $Request $Uri) }
  return (Invoke-GitHubApi -Uri $Uri -ErrorAction Stop)
}

$PerPage = if ($Options.Contains('PerPage')) { [int]$Options['PerPage'] } else { 30 }
$Uri = [uri]"https://api.github.com/repos/$($Options.Repository)/releases?per_page=$PerPage"
$Releases = @(if ($Request) { & $Request $Uri } else { Invoke-GitHubApi -Uri $Uri -ErrorAction Stop })
if ($Releases.Count -eq 1 -and $Releases[0] -is [System.Collections.IList]) {
  $Releases = @($Releases[0])
}

foreach ($Release in $Releases) {
  if ($null -eq $Release) { continue }
  if ($Release.draft) { continue }
  if (-not $IncludePrerelease -and $Release.prerelease) { continue }
  if ($TagPattern -and [string]$Release.tag_name -notmatch $TagPattern) { continue }
  if ($AssetPattern) {
    $MatchedAssets = @($Release.assets | Where-Object { $_ -and [string]$_.name -match $AssetPattern })
    if ($MatchedAssets.Count -eq 0) { continue }
  }
  return $Release
}

$Filters = [Collections.Generic.List[string]]::new()
if ($IncludePrerelease) { $Filters.Add('IncludePrerelease=true') }
if ($TagPattern) { $Filters.Add("TagPattern='$TagPattern'") }
if ($AssetPattern) { $Filters.Add("AssetPattern='$AssetPattern'") }
$CandidateTags = @($Releases | Select-Object -First 5 | ForEach-Object { [string]$_.tag_name }) -join ', '
throw "No matching GitHub release found in '$($Options.Repository)' ($($Filters -join ', '); inspected $($Releases.Count) release(s): [$CandidateTags])."
