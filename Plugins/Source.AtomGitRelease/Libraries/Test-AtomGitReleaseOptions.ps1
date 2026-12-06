# SPDX-License-Identifier: Apache-2.0

param ([Parameter(Mandatory)][Collections.IDictionary]$Options)

if ($Options.get_Count() -ne 1 -or $Options.get_Keys() -cnotcontains 'Repository') {
  throw "atomgit-release expects a single option named 'Repository'."
}

$Repository = $Options['Repository']
if ($Repository -isnot [string] -or $Repository -cnotmatch '\A[A-Za-z0-9_-]+/(?!\.{1,2}\z)[A-Za-z0-9_.-]+\z') {
  throw "atomgit-release Repository must be an owner/repository name such as 'atomgit_atomcode/atomcode'."
}
