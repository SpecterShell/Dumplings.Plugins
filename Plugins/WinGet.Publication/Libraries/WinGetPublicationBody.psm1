# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

$Script:WinGetPullRequestBodyDefaultMaxLength = 65536
$Script:WinGetPullRequestBodyMinLength = 128
$Script:WinGetPullRequestBodyAllowedPlaceholders = [Collections.Generic.HashSet[string]]::new([string[]]@(
    'RepositoryOwner', 'RunNumber', 'RunId', 'OriginOwner', 'PublicationId',
    'PackageIdentifier', 'PackageVersion', 'SourceVersion', 'Title', 'Kind', 'ActionShape'
  ), [StringComparer]::Ordinal)

function Test-WinGetBodyKey {
  param ($Target, [string]$Name)
  if ($Target -is [Collections.IDictionary]) { return ([Collections.IDictionary]$Target).Contains($Name) }
  return $false
}

function Get-WinGetBodyField {
  param ($Target, [string]$Name)
  if ($null -eq $Target) { return $null }
  if ($Target -is [Collections.IDictionary]) {
    if (([Collections.IDictionary]$Target).Contains($Name)) { return , $Target[$Name] }
    return $null
  }
  $Prop = $Target.PSObject.Properties[$Name]
  if ($Prop) { return , $Prop.Value }
  return $null
}

function Get-WinGetRuneCount {
  <#
  .SYNOPSIS
    Count Unicode scalar values (runes) in a string, matching GitHub's PR body character budget.
  #>
  [OutputType([int])]
  param ([AllowNull()][AllowEmptyString()][string]$Text)
  if ([string]::IsNullOrEmpty($Text)) { return 0 }
  $Count = 0
  foreach ($null in $Text.EnumerateRunes()) { $Count++ }
  return $Count
}

function Get-WinGetSafeRunePrefix {
  <#
  .SYNOPSIS
    Return a prefix of at most MaxRunes Unicode scalar values without splitting any UTF-16 surrogate pair.
  #>
  [OutputType([string])]
  param ([AllowNull()][AllowEmptyString()][string]$Text, [int]$MaxRunes)
  if ([string]::IsNullOrEmpty($Text) -or $MaxRunes -le 0) { return '' }
  $Builder = [Text.StringBuilder]::new()
  $Taken = 0
  foreach ($Rune in $Text.EnumerateRunes()) {
    if ($Taken -ge $MaxRunes) { break }
    $null = $Builder.Append($Rune.ToString())
    $Taken++
  }
  return $Builder.ToString()
}

function ConvertTo-WinGetPublicationBodyBase64 {
  [OutputType([string])]
  param ([AllowNull()][AllowEmptyString()][string]$Body)
  if ([string]::IsNullOrEmpty($Body)) { return '' }
  return [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Body))
}

function ConvertFrom-WinGetPublicationBodyBase64 {
  [OutputType([string])]
  param ([AllowNull()][AllowEmptyString()][string]$BodyBase64)
  if ([string]::IsNullOrEmpty($BodyBase64)) { return '' }
  return [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($BodyBase64))
}

function Test-WinGetPublicationBodyTemplate {
  <#
  .SYNOPSIS
    Validate a PullRequestBody template string against the strict double-brace grammar.
  #>
  param (
    [AllowEmptyString()][string]$Template,
    [Parameter(Mandatory)][string]$SettingName
  )

  if ([string]::IsNullOrEmpty($Template)) { return }
  $TokenPattern = [regex]'\\\{\{|\\\}\}|\{\{([^{}]*)\}\}'
  # Replace valid tokens with a non-brace sentinel so adjacent literal braces (e.g. '}{{Title}}}')
  # are never glued together into a false '}}' or '{{' pair.
  $Remainder = $TokenPattern.Replace($Template, {
      param($Match)
      if ($Match.Value -ceq '\{{' -or $Match.Value -ceq '\}}') { return "`0" }
      $Inner = $Match.Groups[1].Value
      if ([string]::IsNullOrEmpty($Inner) -or -not $Script:WinGetPullRequestBodyAllowedPlaceholders.Contains($Inner)) {
        throw "PullRequestBody.$SettingName contains unknown or invalid placeholder '{{$Inner}}'."
      }
      return "`0"
    })
  if ($Remainder.Contains('{{') -or $Remainder.Contains('}}')) {
    throw "PullRequestBody.$SettingName contains unmatched double braces. Escape literal braces as '\{{' or '\}}'."
  }
}

function Format-WinGetPublicationBodyTemplate {
  <#
  .SYNOPSIS
    Render a validated PullRequestBody template in a single pass without re-expanding substituted values.
  #>
  [OutputType([string])]
  param (
    [AllowEmptyString()][string]$Template,
    [Parameter(Mandatory)][Collections.IDictionary]$Tokens,
    [string]$SettingName = 'Template'
  )

  if ([string]::IsNullOrEmpty($Template)) { return '' }
  Test-WinGetPublicationBodyTemplate -Template $Template -SettingName $SettingName
  $TokenPattern = [regex]'\\\{\{|\\\}\}|\{\{([A-Za-z0-9_]+)\}\}'
  return $TokenPattern.Replace($Template, {
      param($Match)
      if ($Match.Value -ceq '\{{') { return '{{' }
      if ($Match.Value -ceq '\}}') { return '}}' }
      $Key = $Match.Groups[1].Value
      if ($Tokens.Contains($Key)) { return [string]($Tokens[$Key] ?? '') }
      throw "PullRequestBody.$SettingName contains unknown placeholder '{{$Key}}'."
    })
}

function Get-WinGetPublicationBodyPolicy {
  <#
  .SYNOPSIS
    Resolve effective PullRequestBody configuration for a publication instance.
  #>
  [OutputType([Collections.Specialized.OrderedDictionary])]
  param ([AllowNull()]$Publication)

  $PubCfg = if ($null -ne $Publication) { Get-WinGetBodyField $Publication 'Config' } else { $null }
  $BodyCfg = if ($PubCfg -is [Collections.IDictionary] -and (Test-WinGetBodyKey $PubCfg 'PullRequestBody') -and $PubCfg['PullRequestBody'] -is [Collections.IDictionary]) {
    $PubCfg['PullRequestBody']
  } else { $null }

  $HasTemplate = $null -ne $BodyCfg -and (Test-WinGetBodyKey $BodyCfg 'Template') -and $null -ne $BodyCfg['Template']
  $HasActionsTemplate = $null -ne $BodyCfg -and (Test-WinGetBodyKey $BodyCfg 'ActionsTemplate') -and $null -ne $BodyCfg['ActionsTemplate']
  $HasLocalTemplate = $null -ne $BodyCfg -and (Test-WinGetBodyKey $BodyCfg 'LocalTemplate') -and $null -ne $BodyCfg['LocalTemplate']
  $MaxLength = if ($null -ne $BodyCfg -and (Test-WinGetBodyKey $BodyCfg 'MaxLength') -and $null -ne $BodyCfg['MaxLength']) { [int]$BodyCfg['MaxLength'] } else { $Script:WinGetPullRequestBodyDefaultMaxLength }
  $OverflowBehavior = if ($null -ne $BodyCfg -and (Test-WinGetBodyKey $BodyCfg 'OverflowBehavior') -and -not [string]::IsNullOrWhiteSpace([string]$BodyCfg['OverflowBehavior'])) { [string]$BodyCfg['OverflowBehavior'] } else { 'Truncate' }
  $Separator = if ($null -ne $BodyCfg -and (Test-WinGetBodyKey $BodyCfg 'SectionSeparator') -and $null -ne $BodyCfg['SectionSeparator']) {
    ([string]$BodyCfg['SectionSeparator']).Replace("`r`n", "`n").Replace("`r", "`n")
  } else { "`n`n" }

  return [ordered]@{
    HasTemplate        = $HasTemplate
    Template           = if ($HasTemplate) { [string]$BodyCfg['Template'] } else { $null }
    HasActionsTemplate = $HasActionsTemplate
    ActionsTemplate    = if ($HasActionsTemplate) { [string]$BodyCfg['ActionsTemplate'] } else { $null }
    HasLocalTemplate   = $HasLocalTemplate
    LocalTemplate      = if ($HasLocalTemplate) { [string]$BodyCfg['LocalTemplate'] } else { $null }
    MaxLength          = $MaxLength
    OverflowBehavior   = $OverflowBehavior
    SectionSeparator   = $Separator
  }
}

function Assert-WinGetPublicationPullRequestBodyLength {
  <#
  .SYNOPSIS
    Enforce hard send-time PR body length limit without mutating saved verbatim text.
  #>
  param (
    [AllowNull()][AllowEmptyString()][string]$Body,
    [AllowNull()]$Publication,
    [switch]$VerbatimSaved
  )

  $Text = if ($null -eq $Body) { '' } else { $Body }
  $Policy = Get-WinGetPublicationBodyPolicy -Publication $Publication
  # Saved verbatim bodies (replayed from durable PendingPublicationPlans or Ice Attempt.Body)
  # must never be silently re-truncated under a later config change, but must still obey GitHub's hard 65,536-rune cap.
  $Limit = if ($VerbatimSaved) { $Script:WinGetPullRequestBodyDefaultMaxLength } else { [int]$Policy.MaxLength }
  $RuneCount = Get-WinGetRuneCount -Text $Text
  if ($RuneCount -gt $Limit) {
    throw "Pull request body length ($RuneCount characters) exceeds maximum allowed length ($Limit)."
  }
}

function Get-WinGetPublicationPullRequestBody {
  <#
  .SYNOPSIS
    Compose a WinGet PR body from preset attribution, winget:pull-request-body plugin hooks, and system markers.
  .DESCRIPTION
    Emits 'winget:pull-request-body' in the publication's worker realm (failing visibly if the runtime was disposed),
    enforces the configured Unicode scalar (Rune) MaxLength, and never truncates required system or plugin sections.
  #>
  [CmdletBinding()]
  [OutputType([string])]
  param (
    [AllowNull()]$Publication,
    [AllowNull()][Collections.IDictionary]$Writer,
    [AllowNull()]$Reference,
    [AllowNull()]$Task,
    [AllowNull()][Collections.IDictionary]$Receipt,
    [AllowNull()]$Manifest,
    [ValidateSet('Primary', 'Removal', 'IceMetadata')][string]$Kind = 'Primary',
    [AllowNull()][string]$ActionShape,
    [AllowNull()][string]$Identifier,
    [AllowNull()][string]$Version,
    [AllowNull()][string]$SourceVersion,
    [AllowNull()][string]$Title,
    [switch]$SkipHooks,
    [scriptblock]$Logger = { param($Message, $Level) if ($Level -ceq 'Warning') { Write-Warning $Message } else { Write-Verbose "[$Level] $Message" } }
  )

  $Policy = Get-WinGetPublicationBodyPolicy -Publication $Publication
  $MaxLength = [int]$Policy.MaxLength
  $Sep = [string]$Policy.SectionSeparator
  $SepRunes = Get-WinGetRuneCount -Text $Sep

  $OriginOwner = if ($Writer -is [Collections.IDictionary] -and (Test-WinGetBodyKey $Writer 'Owner') -and -not [string]::IsNullOrWhiteSpace([string]$Writer['Owner'])) {
    [string]$Writer['Owner']
  } else {
    'SpecterShell'
  }
  $IsActions = Test-Path -Path 'Env:\GITHUB_ACTIONS'
  $RepoOwner = if ($IsActions -and -not [string]::IsNullOrWhiteSpace([string]$Env:GITHUB_REPOSITORY_OWNER)) {
    [string]$Env:GITHUB_REPOSITORY_OWNER
  } else {
    $OriginOwner
  }

  $DefaultActionsTemplate = 'Automated by [🥟 {{RepositoryOwner}}/Dumplings](https://github.com/{{RepositoryOwner}}/Dumplings) in workflow run [#{{RunNumber}}](https://github.com/{{RepositoryOwner}}/Dumplings/actions/runs/{{RunId}}).'
  $DefaultLocalTemplate = 'Created by [🥟 Dumplings](https://github.com/{{OriginOwner}}/Dumplings).'
  $SelectedSettingName = 'Template'
  $SelectedTemplate = if ($Policy.HasTemplate) {
    $SelectedSettingName = 'Template'
    $Policy.Template
  } elseif ($IsActions) {
    $SelectedSettingName = 'ActionsTemplate'
    if ($Policy.HasActionsTemplate) { $Policy.ActionsTemplate } else { $DefaultActionsTemplate }
  } else {
    $SelectedSettingName = 'LocalTemplate'
    if ($Policy.HasLocalTemplate) { $Policy.LocalTemplate } else { $DefaultLocalTemplate }
  }

  $Tokens = [ordered]@{
    RepositoryOwner   = $RepoOwner
    RunNumber         = if ($IsActions) { [string]$Env:GITHUB_RUN_NUMBER } else { '' }
    RunId             = if ($IsActions) { [string]$Env:GITHUB_RUN_ID } else { '' }
    OriginOwner       = $OriginOwner
    PublicationId     = if ($null -ne $Publication) { [string](Get-WinGetBodyField $Publication 'Id') } else { '' }
    PackageIdentifier = [string]($Identifier ?? '')
    PackageVersion    = [string]($Version ?? '')
    SourceVersion     = [string]($SourceVersion ?? $Version ?? '')
    Title             = [string]($Title ?? '')
    Kind              = $Kind
    ActionShape       = [string]($ActionShape ?? $Kind)
  }
  $BaseAttribution = (Format-WinGetPublicationBodyTemplate -Template $SelectedTemplate -Tokens $Tokens -SettingName $SelectedSettingName).Replace("`r`n", "`n").Replace("`r", "`n").Trim()

  $BodyContext = [ordered]@{
    PublicationId     = $Tokens.PublicationId
    Kind              = $Kind
    ActionShape       = $Tokens.ActionShape
    PackageIdentifier = $Tokens.PackageIdentifier
    PackageVersion    = $Tokens.PackageVersion
    SourceVersion     = $Tokens.SourceVersion
    Title             = $Tokens.Title
    BaseBody          = $BaseAttribution
    MaxLength         = $MaxLength
    Task              = $Task
    Receipt           = $Receipt
    Reference         = $Reference
    Manifest          = $Manifest
    Sections          = [Collections.Generic.List[object]]::new()
  }

  if (-not $SkipHooks) {
    $Runtime = if ($null -ne $Publication) { Get-WinGetBodyField $Publication 'Runtime' } else { $null }
    if ($null -ne $Runtime) {
      if (-not $Runtime.PSObject.Methods['Emit']) {
        throw 'Configured publication Runtime does not expose Emit for winget:pull-request-body.'
      }
      # Intentionally allow ObjectDisposedException to propagate if the Cordis realm was disposed,
      # rather than silently dropping required plugin disclosures.
      $Runtime.Emit('winget:pull-request-body', $BodyContext)
    }
    $InlineContributors = if ($null -ne $Publication) { Get-WinGetBodyField $Publication 'BodyContributors' } else { $null }
    foreach ($Contributor in @($InlineContributors)) {
      if ($Contributor -is [scriptblock]) {
        & $Contributor $BodyContext
      }
    }
  }

  $BeforePlugin = [Collections.Generic.List[object]]::new()
  $AfterPlugin = [Collections.Generic.List[object]]::new()
  $PluginIdx = 0
  foreach ($Raw in @($BodyContext.Sections)) {
    if ($null -eq $Raw) { continue }
    $SecId = "plugin-$PluginIdx"
    $SecContent = ''
    $SecPriority = 0
    $SecPosition = 'After'
    $SecRequired = $false
    if ($Raw -is [string]) {
      $SecContent = $Raw
    } elseif ($Raw -is [Collections.IDictionary]) {
      foreach ($Key in $Raw.psbase.Keys) {
        if ($Key -cnotin 'Id', 'Content', 'Priority', 'Position', 'Required') {
          throw "Unknown PR body section key '$Key'."
        }
      }
      if ((Test-WinGetBodyKey $Raw 'Id') -and $null -ne $Raw['Id']) {
        if ($Raw['Id'] -isnot [string] -or [string]::IsNullOrWhiteSpace($Raw['Id'])) { throw 'PR body section Id must be a non-empty string.' }
        $SecId = [string]$Raw['Id']
      }
      if ((Test-WinGetBodyKey $Raw 'Content') -and $null -ne $Raw['Content']) {
        if ($Raw['Content'] -isnot [string]) { throw "PR body section '$SecId' Content must be a string." }
        $SecContent = [string]$Raw['Content']
      }
      if ((Test-WinGetBodyKey $Raw 'Priority') -and $null -ne $Raw['Priority']) {
        if ($Raw['Priority'] -isnot [int]) { throw "PR body section '$SecId' Priority must be an integer." }
        $SecPriority = [int]$Raw['Priority']
      }
      if ((Test-WinGetBodyKey $Raw 'Position') -and $null -ne $Raw['Position']) {
        if ($Raw['Position'] -isnot [string] -or $Raw['Position'] -cnotin 'Before', 'After') { throw "PR body section '$SecId' Position must be Before or After." }
        $SecPosition = [string]$Raw['Position']
      }
      if ((Test-WinGetBodyKey $Raw 'Required') -and $null -ne $Raw['Required']) {
        if ($Raw['Required'] -isnot [bool]) { throw "PR body section '$SecId' Required must be a boolean." }
        $SecRequired = [bool]$Raw['Required']
      }
    } else {
      throw "Unsupported PR body contribution of type '$($Raw.GetType().FullName)'; expected string or dictionary."
    }
    $NormalizedSec = $SecContent.Replace("`r`n", "`n").Replace("`r", "`n").Trim()
    if ([string]::IsNullOrEmpty($NormalizedSec)) { $PluginIdx++; continue }
    $Entry = [pscustomobject]@{
      Id       = $SecId
      Content  = $NormalizedSec
      Runes    = (Get-WinGetRuneCount -Text $NormalizedSec)
      Priority = $SecPriority
      Required = $SecRequired
      Order    = $PluginIdx
    }
    if ($SecPosition -ceq 'Before') { $BeforePlugin.Add($Entry) } else { $AfterPlugin.Add($Entry) }
    $PluginIdx++
  }

  $AllEntries = [Collections.Generic.List[object]]::new()
  if ($Kind -ceq 'IceMetadata') {
    $IceMarker = '<!-- dumplings:ice-metadata -->'
    $AllEntries.Add([pscustomobject]@{ Id = 'system:ice-marker'; Content = $IceMarker; Runes = (Get-WinGetRuneCount -Text $IceMarker); Priority = [int]::MinValue; Required = $true; Order = -3 })
  }
  foreach ($B in @($BeforePlugin | Sort-Object Priority, Order)) { $AllEntries.Add($B) }
  if ($Kind -ceq 'IceMetadata') {
    $IceSummary = 'Fill missing release metadata for this exact version.'
    $AllEntries.Add([pscustomobject]@{ Id = 'system:ice-summary'; Content = $IceSummary; Runes = (Get-WinGetRuneCount -Text $IceSummary); Priority = [int]::MinValue; Required = $true; Order = -2 })
  }
  if (-not [string]::IsNullOrEmpty($BaseAttribution)) {
    $AllEntries.Add([pscustomobject]@{ Id = 'system:attribution'; Content = $BaseAttribution; Runes = (Get-WinGetRuneCount -Text $BaseAttribution); Priority = [int]::MinValue; Required = $true; Order = -1 })
  }
  foreach ($A in @($AfterPlugin | Sort-Object Priority, Order)) { $AllEntries.Add($A) }
  if ($null -ne $Reference -and $Reference.PullRequest) {
    $RefText = "Reference manifests: $($Reference.PullRequest.html_url), version $($Reference.PackageVersion), commit $($Reference.HeadSha). The referenced PR remains open."
    $AllEntries.Add([pscustomobject]@{ Id = 'system:reference'; Content = $RefText; Runes = (Get-WinGetRuneCount -Text $RefText); Priority = [int]::MinValue; Required = $true; Order = [int]::MaxValue })
  }

  $SlotIdx = 0
  foreach ($Item in $AllEntries) {
    $Item | Add-Member NoteProperty SlotIndex $SlotIdx -Force
    $SlotIdx++
  }

  $FullBody = (@($AllEntries | ForEach-Object { $_.Content }) -join $Sep)
  $FullRunes = Get-WinGetRuneCount -Text $FullBody
  if ($FullRunes -le $MaxLength) { return $FullBody }

  if ($Policy.OverflowBehavior -ceq 'Throw') {
    throw "Pull request body length ($FullRunes characters) exceeds configured MaxLength ($MaxLength)."
  }

  $ReqEntries = @($AllEntries | Where-Object { $_.Required })
  $ReqBody = (@($ReqEntries | ForEach-Object { $_.Content }) -join $Sep)
  $ReqRunes = Get-WinGetRuneCount -Text $ReqBody
  if ($ReqRunes -gt $MaxLength) {
    throw "Required pull request body sections ($ReqRunes characters) exceed configured MaxLength ($MaxLength) and cannot be safely truncated."
  }

  $KeptMap = @{}
  foreach ($R in $ReqEntries) { $KeptMap[$R.SlotIndex] = $R.Content }
  $CurrentRunes = $ReqRunes
  $KeptCount = $ReqEntries.Count
  $TruncNotice = "... (truncated to fit $MaxLength-character PR body limit)"
  $TruncNoticeRunes = Get-WinGetRuneCount -Text $TruncNotice
  $AffectedIds = [Collections.Generic.List[string]]::new()
  $Exhausted = $false

  foreach ($Opt in @($AllEntries | Where-Object { -not $_.Required } | Sort-Object Priority, Order)) {
    if ($Exhausted) {
      $AffectedIds.Add($Opt.Id)
      continue
    }
    $SepCost = if ($KeptCount -gt 0) { $SepRunes } else { 0 }
    if (($CurrentRunes + $SepCost + $Opt.Runes) -le $MaxLength) {
      $KeptMap[$Opt.SlotIndex] = $Opt.Content
      $CurrentRunes += $SepCost + $Opt.Runes
      $KeptCount++
    } else {
      $AffectedIds.Add($Opt.Id)
      $Avail = $MaxLength - $CurrentRunes - $SepCost
      if ($Avail -ge ($TruncNoticeRunes + 1)) {
        $SafePrefix = Get-WinGetSafeRunePrefix -Text $Opt.Content -MaxRunes ($Avail - $TruncNoticeRunes)
        if ($SafePrefix.Length -gt 0) {
          $Truncated = $SafePrefix + $TruncNotice
          $KeptMap[$Opt.SlotIndex] = $Truncated
          $CurrentRunes += $SepCost + (Get-WinGetRuneCount -Text $Truncated)
          $KeptCount++
        }
      }
      $Exhausted = $true
    }
  }

  $FinalParts = [Collections.Generic.List[string]]::new()
  for ($i = 0; $i -lt $AllEntries.Count; $i++) {
    if ($KeptMap.ContainsKey($i)) { $FinalParts.Add([string]$KeptMap[$i]) }
  }
  $FinalBody = ($FinalParts.ToArray() -join $Sep)
  $FinalRunes = Get-WinGetRuneCount -Text $FinalBody
  if ($FinalRunes -gt $MaxLength) {
    throw "Assembled pull request body length ($FinalRunes characters) still exceeds configured MaxLength ($MaxLength)."
  }
  $null = & $Logger "Pull request body exceeded MaxLength ($MaxLength chars, actual $FullRunes); truncated/omitted optional section(s): $($AffectedIds -join ', ')." 'Warning'
  return $FinalBody
}

Export-ModuleMember -Function Get-WinGetRuneCount, Get-WinGetSafeRunePrefix, ConvertTo-WinGetPublicationBodyBase64, ConvertFrom-WinGetPublicationBodyBase64, Test-WinGetPublicationBodyTemplate, Format-WinGetPublicationBodyTemplate, Get-WinGetPublicationBodyPolicy, Assert-WinGetPublicationPullRequestBodyLength, Get-WinGetPublicationPullRequestBody
