# SPDX-License-Identifier: Apache-2.0
param([string]$Repository, $Target, $Lookup, [string[]]$Fields, $Response, $TagPrefix)

$Tag = $Lookup.Tag
$Id = [string]$Lookup.ReleaseId
if ('ReleaseNotes' -cnotin $Fields -or $Repository -ine $Lookup.Repository -or
  $Repository -notmatch '\A[a-z0-9][a-z0-9-]*/(?!\.{1,2}\z)[a-z0-9_.-]+\z' -or
  $Tag -isnot [string] -or ($Id -and $Id -notmatch '\A[1-9][0-9]*\z')) { return @{} }

if ($PSBoundParameters.ContainsKey('TagPrefix')) {
  if ($TagPrefix -isnot [string] -or [string]::IsNullOrWhiteSpace($TagPrefix) -or !$Id -or
    $Target.SourceVersion -isnot [string] -or $Target.SourceVersion -notmatch '\A[0-9][0-9a-z._+-]*\z' -or
    $Tag -cne "$TagPrefix$($Target.SourceVersion)") { return @{} }
} elseif ($Tag -notmatch '\Av?[0-9][0-9a-z._+-]*\z' -or ($Tag -replace '^v') -cne $Target.SourceVersion) {
  return @{}
}

$Releases = "https://api.github.com/repos/$Repository/releases"
if ($null -eq $Response) {
  $Uri = if ($Id) { "$Releases/$Id" } else { "$Releases/tags/$([Uri]::EscapeDataString($Tag))" }
  $Response = Invoke-GitHubApi -Uri $Uri
}
if ($Response.tag_name -cne $Tag -or $Response.draft -or
  ($Id -and ([string]$Response.id -cne $Id -or $Response.url -ine "$Releases/$Id")) -or
  [string]::IsNullOrWhiteSpace($Response.body)) { return @{} }

$Notes = $Response.body | Convert-MarkdownToHtml -Extensions 'advanced', 'emojis', 'hardlinebreak' -ErrorAction Stop | Get-TextContent -ErrorAction Stop | Format-Text
if (-not [string]::IsNullOrWhiteSpace($Notes)) { return @{ ReleaseNotes = $Notes } }
return @{}
