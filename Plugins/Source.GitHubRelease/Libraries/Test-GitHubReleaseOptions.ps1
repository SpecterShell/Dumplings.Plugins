# SPDX-License-Identifier: Apache-2.0

param ([Parameter(Mandatory)][System.Collections.IDictionary]$Options)

if ($Options.get_Count() -ne 1 -or $Options.get_Keys() -cnotcontains 'Repository') {
  throw "github-release expects a single option named 'Repository'."
}

# Only interpolate owner/name into the fixed API path. Reject URL and dot segments.
$Repository = $Options['Repository']
if ($Repository -isnot [string] -or $Repository -cnotmatch '\A[A-Za-z0-9-]+/(?!\.{1,2}\z)[A-Za-z0-9_.-]+\z') {
  throw "github-release Repository must be an owner/repository name such as 'qyzhg/prism'."
}
