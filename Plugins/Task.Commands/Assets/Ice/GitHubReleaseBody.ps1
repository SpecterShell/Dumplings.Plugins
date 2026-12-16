# SPDX-License-Identifier: Apache-2.0
param([string]$Repository, $Target, $Lookup, [string[]]$Fields, $Response, $TagPrefix)

function Get-OptionalField ($Object, [string]$Name) {
  if ($null -eq $Object) { return $null }
  if ($Object -is [Collections.IDictionary]) {
    if ($Object.Contains($Name)) { return $Object[$Name] }
    return $null
  }
  $Prop = $Object.PSObject.Properties[$Name]
  if ($null -ne $Prop) { return $Prop.Value }
  return $null
}

$Tag = Get-OptionalField $Lookup Tag
$RawId = Get-OptionalField $Lookup ReleaseId
$Id = if ($null -ne $RawId) { [string]$RawId } else { '' }
$LookupRepo = [string](Get-OptionalField $Lookup Repository)
$SourceVersion = Get-OptionalField $Target SourceVersion
if ('ReleaseNotes' -cnotin $Fields -or $Repository -ine $LookupRepo -or
  $Repository -notmatch '\A[a-z0-9][a-z0-9-]*/(?!\.{1,2}\z)[a-z0-9_.-]+\z' -or
  $Tag -isnot [string] -or ($Id -and $Id -notmatch '\A[1-9][0-9]*\z')) { return @{} }

if ($PSBoundParameters.ContainsKey('TagPrefix')) {
  if ($TagPrefix -isnot [string] -or [string]::IsNullOrWhiteSpace($TagPrefix) -or !$Id -or
    $SourceVersion -isnot [string] -or $SourceVersion -notmatch '\A[0-9][0-9a-z._+-]*\z' -or
    $Tag -cne "$TagPrefix$SourceVersion") { return @{} }
} elseif ($Tag -notmatch '\Av?[0-9][0-9a-z._+-]*\z' -or ($Tag -replace '^v') -cne $SourceVersion) {
  return @{}
}

$Releases = "https://api.github.com/repos/$Repository/releases"
if ($null -eq $Response) {
  $Uri = if ($Id) { "$Releases/$Id" } else { "$Releases/tags/$([Uri]::EscapeDataString($Tag))" }
  $Response = Invoke-GitHubApi -Uri $Uri
}
$RespTag = Get-OptionalField $Response tag_name
$RespDraft = [bool](Get-OptionalField $Response draft)
$RespId = Get-OptionalField $Response id
$RespUrl = [string](Get-OptionalField $Response url)
$RespBody = Get-OptionalField $Response body
if ($RespTag -cne $Tag -or $RespDraft -or
  ($Id -and ([string]$RespId -cne $Id -or $RespUrl -ine "$Releases/$Id")) -or
  $RespBody -isnot [string] -or [string]::IsNullOrWhiteSpace($RespBody)) { return @{} }

$Notes = $RespBody | Convert-MarkdownToHtml -Extensions 'advanced', 'emojis', 'hardlinebreak' -ErrorAction Stop | Get-TextContent -ErrorAction Stop | Format-Text
if (-not [string]::IsNullOrWhiteSpace($Notes)) { return @{ ReleaseNotes = $Notes } }
return @{}
