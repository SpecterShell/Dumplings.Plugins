#Requires -Version 7.4
# SPDX-License-Identifier: MIT
<#
.SYNOPSIS
  Export an installer owner and its declared dependencies without changing their paths.
.PARAMETER Plugin
  Exact plugin ID in this store.
.PARAMETER Destination
  New ZIP file in an existing directory. Existing files are never replaced.
.PARAMETER CorePath
  Core checkout providing the shared descriptor reader and store exporter.
#>
[CmdletBinding()]
[OutputType([IO.FileInfo])]
param(
  [Parameter(Mandatory)][ValidatePattern('\A[A-Za-z][A-Za-z0-9.-]*\z')][string]$Plugin,
  [Parameter(Mandatory)][string]$Destination,
  [string]$CorePath
)

$CorePath = & (Join-Path $PSScriptRoot 'Resolve-CoreCheckout.ps1') -Path $CorePath
Import-Module (Join-Path $CorePath 'Libraries/PluginStore.psm1') -Scope Local -ErrorAction Stop
$Root = Split-Path -Parent $PSScriptRoot
$Path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Destination)
if (Test-Path -LiteralPath $Path) { throw "Destination already exists: $Destination" }
$Parent = [IO.Path]::GetDirectoryName($Path)
if (![IO.Directory]::Exists($Parent)) { throw 'The destination parent must exist.' }
$Scratch = Join-Path $Parent ('.dumplings-plugin-' + [guid]::NewGuid().ToString('N'))
$ArchivePath = Join-Path $Parent ([IO.Path]::GetRandomFileName())
try {
  $Store = Export-DumplingsPluginStore -StorePath $Root -Plugin $Plugin -DestinationPath $Scratch
  [IO.Compression.ZipFile]::CreateFromDirectory($Store.FullName, $ArchivePath, [IO.Compression.CompressionLevel]::Optimal, $false)
  [IO.File]::Move($ArchivePath, $Path, $false)
  Get-Item -LiteralPath $Path
} finally {
  [IO.File]::Delete($ArchivePath)
  if ([IO.Path]::GetDirectoryName($Scratch) -cne $Parent -or [IO.Path]::GetFileName($Scratch) -notlike '.dumplings-plugin-*') { throw 'Unexpected export scratch path.' }
  if ([IO.Directory]::Exists($Scratch)) { Remove-Item -LiteralPath $Scratch -Recurse -Force }
}
