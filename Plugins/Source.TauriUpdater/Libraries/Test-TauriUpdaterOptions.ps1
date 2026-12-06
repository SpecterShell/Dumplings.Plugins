# SPDX-License-Identifier: Apache-2.0

param ([Parameter(Mandatory)][Collections.IDictionary]$Options)

if ($Options.get_Count() -ne 1 -or $Options.get_Keys() -cnotcontains 'Uri') {
  throw "tauri-updater expects a single option named 'Uri'."
}

$Uri = $null
if ($Options['Uri'] -isnot [string] -or
  -not [uri]::TryCreate($Options['Uri'], [UriKind]::Absolute, [ref]$Uri) -or
  $Uri.Scheme -notin 'https', 'http' -or !$Uri.Host -or $Uri.UserInfo -or $Uri.Fragment -or
  $Uri.PathAndQuery -match '[{}]|%7[bd]') {
  throw 'tauri-updater Uri must be an absolute HTTP(S) feed URL without credentials, fragments or endpoint templates.'
}
