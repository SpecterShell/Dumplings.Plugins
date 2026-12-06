# SPDX-License-Identifier: Apache-2.0

param (
  [Parameter(Mandatory)][Collections.IDictionary]$Options,
  [Parameter(Mandatory)]$Services,
  $Scope
)

function Get-TauriFeedString ([Text.Json.JsonElement]$Element, [string]$Name, [switch]$Required) {
  $Property = [Text.Json.JsonElement]::new()
  if (!$Element.TryGetProperty($Name, [ref]$Property) -or $Property.ValueKind -eq 'Null') {
    if ($Required) { throw "The Tauri updater feed is missing '$Name'." }
    return
  }
  if ($Property.ValueKind -ne 'String') { throw "The Tauri updater feed field '$Name' must be a string." }
  $Property.GetString()
}

[Net.Http.HttpClient]$Client = $Services['http']
$Content = $Client.GetStringAsync([uri]$Options['Uri']).GetAwaiter().GetResult()
$Document = [Text.Json.JsonDocument]::Parse($Content, [Text.Json.JsonDocumentOptions]@{ MaxDepth = 16 })
try {
  $Root = $Document.RootElement
  $Entries = [Text.Json.JsonElement]::new()
  if ($Root.ValueKind -ne 'Object' -or !$Root.TryGetProperty('platforms', [ref]$Entries) -or $Entries.ValueKind -ne 'Object') {
    throw 'Expected a static Tauri updater JSON object with a platforms map.'
  }
  $Version = Get-TauriFeedString $Root 'version' -Required
  $ParsedVersion = $null
  if (![semver]::TryParse(($Version -creplace '^v'), [ref]$ParsedVersion)) {
    throw 'The Tauri updater feed version must be a SemVer string with an optional leading v.'
  }

  $Platforms = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
  foreach ($Entry in $Entries.EnumerateObject()) {
    if ($Entry.Value.ValueKind -ne 'Object') { throw "The Tauri updater platform '$($Entry.Name)' must be an object." }
    $Url = Get-TauriFeedString $Entry.Value 'url' -Required
    $AssetUri = $null
    if (![uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$AssetUri) -or
      $AssetUri.Scheme -notin 'https', 'http' -or !$AssetUri.Host -or $AssetUri.UserInfo) {
      throw "The Tauri updater platform '$($Entry.Name)' must have an absolute HTTP(S) asset URL without credentials."
    }
    $ArtifactKind = switch -Regex ($AssetUri.AbsolutePath) {
      '\.(exe|msi)$' { 'WindowsInstallerCandidate'; break }
      '\.(zip|tar\.gz|tgz)$' { 'Archive'; break }
      default { 'Other' }
    }
    $Platforms.Add($Entry.Name, [pscustomobject]@{
        Url          = $Url
        ArtifactKind = $ArtifactKind
        Signature    = Get-TauriFeedString $Entry.Value 'signature'
      })
  }
  if (!$Platforms.get_Count()) { throw 'The Tauri updater platforms map is empty.' }

  [pscustomobject]@{
    Version   = $Version
    Published = Get-TauriFeedString $Root 'pub_date'
    Notes     = Get-TauriFeedString $Root 'notes'
    Platforms = $Platforms
  }
} finally { $Document.Dispose() }
