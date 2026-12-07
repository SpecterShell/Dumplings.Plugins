# SPDX-License-Identifier: Apache-2.0

param ([Parameter(Mandatory)][System.Collections.IDictionary]$Options)

$AllowedKeys = @('Repository', 'IncludePrerelease', 'TagPattern', 'AssetPattern', 'PerPage')
if ($Options.get_Keys() -cnotcontains 'Repository') {
  throw "github-release requires an option named 'Repository'."
}
foreach ($Key in $Options.get_Keys()) {
  if ($AllowedKeys -cnotcontains $Key) {
    throw "github-release does not support option '$Key'."
  }
}

# Only interpolate owner/name into the fixed API path. Reject URL and dot segments.
$Repository = $Options['Repository']
if ($Repository -isnot [string] -or $Repository -cnotmatch '\A[A-Za-z0-9-]+/(?!\.{1,2}\z)[A-Za-z0-9_.-]+\z') {
  throw "github-release Repository must be an owner/repository name such as 'qyzhg/prism'."
}

if ($Options.get_Keys() -ccontains 'IncludePrerelease' -and $Options['IncludePrerelease'] -isnot [bool]) {
  throw 'github-release IncludePrerelease must be a boolean.'
}

foreach ($PatternKey in 'TagPattern', 'AssetPattern') {
  if ($Options.get_Keys() -ccontains $PatternKey) {
    $Pattern = $Options[$PatternKey]
    if ($Pattern -isnot [string] -or [string]::IsNullOrWhiteSpace($Pattern)) {
      throw "github-release $PatternKey must be a non-empty regular expression string."
    }
    try { $null = [regex]::new($Pattern) } catch { throw "github-release $PatternKey is not a valid regular expression: $($_.Exception.Message)" }
  }
}

if ($Options.get_Keys() -ccontains 'PerPage') {
  $PerPage = $Options['PerPage']
  if ($PerPage -isnot [int] -or $PerPage -lt 1 -or $PerPage -gt 100) {
    throw 'github-release PerPage must be an integer between 1 and 100.'
  }
}
