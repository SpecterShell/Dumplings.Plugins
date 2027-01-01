#Requires -Version 7.6
# SPDX-License-Identifier: MIT

function Invoke-MsiOptionalCommand {
  param ([Parameter(Mandatory)][string]$Name, [Collections.IDictionary]$Arguments = @{} )
  $Cmd = Get-Command -Name $Name -ErrorAction Stop | Select-Object -First 1
  & $Cmd @Arguments
}

# MSI domain interpretation is independent of the native database and payload readers.

$conditionSource = Join-Path $PSScriptRoot '../../Source/Managed/MSI/MsiConditionEvaluator.cs'
$null = Import-InstallerManagedSource -Path $conditionSource -TypeName 'Dumplings.WindowsInstaller.Conditions.MsiConditionEvaluator'

function Get-MsiAssociationInfoFromStaticTableInfo {
  <#
  .SYNOPSIS
    Read protocol and file-extension evidence from MSI registry and association tables
  .PARAMETER StaticTableInfo
    Previously validated layout evidence containing the coordinate ranges needed by this operation.
  #>
  [OutputType([pscustomobject])]
  param ([Parameter(Mandatory)][psobject]$StaticTableInfo)

  $RegistryAssociationInfo = Get-InstallerRegistryAssociationInfo -RegistryWrite $StaticTableInfo.RegistryRows
  $FileExtensionAssociations = [System.Collections.Generic.List[object]]::new()
  foreach ($Association in @($RegistryAssociationInfo.FileExtensionAssociations)) { $FileExtensionAssociations.Add($Association) }
  $SeenTableExtensions = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $Warnings = [System.Collections.Generic.List[object]]::new()
  foreach ($Warning in @($RegistryAssociationInfo.Diagnostics)) { $Warnings.Add($Warning) }

  $ExtensionRows = @($StaticTableInfo.ExtensionRows)
  if ($ExtensionRows.Count) {
    # Index the foreign rows once. Use the same comparison as -ieq and keep the first
    # ProgId and MIME row in table order. Verbs still need sequencing within each extension.
    $Comparer = [StringComparer]::InvariantCultureIgnoreCase
    $ProgIdIndex = [Collections.Generic.Dictionary[string, object]]::new($Comparer)
    $MimeIndex = [Collections.Generic.Dictionary[string, object]]::new($Comparer)
    $VerbIndex = [Collections.Generic.Dictionary[string, Collections.Generic.List[object]]]::new($Comparer)
    foreach ($Row in $StaticTableInfo.ProgIdRows) {
      if ($null -ne $Row.ProgId) { $null = $ProgIdIndex.TryAdd($Row.ProgId, $Row) }
    }
    foreach ($Row in $StaticTableInfo.MimeRows) {
      if ($null -ne $Row.Extension) { $null = $MimeIndex.TryAdd($Row.Extension, $Row) }
    }
    foreach ($Row in $StaticTableInfo.VerbRows) {
      if ($null -eq $Row.Extension) { continue }
      $Group = $null
      if (-not $VerbIndex.TryGetValue($Row.Extension, [ref]$Group)) {
        $Group = [Collections.Generic.List[object]]::new()
        $VerbIndex.Add($Row.Extension, $Group)
      }
      $Group.Add($Row)
    }
  }

  # Dedupe projected extensions, but join on the original cell from the Extension table.
  foreach ($ExtensionRow in $ExtensionRows) {
    $Extension = ([string]$ExtensionRow.Extension).Trim().TrimStart('.')
    if ($Extension -notmatch '^[A-Za-z0-9][A-Za-z0-9._+-]{0,254}$') {
      if (-not [string]::IsNullOrWhiteSpace($Extension)) { $Warnings.Add("Ignored non-literal MSI Extension table value '$Extension'.") }
      continue
    }
    if (-not $SeenTableExtensions.Add($Extension)) { continue }
    $ProgId = [string]$ExtensionRow.ProgId
    $ProgIdRow = $OpenVerb = $Mime = $Group = $null
    $null = $ProgIdIndex.TryGetValue($ProgId, [ref]$ProgIdRow)
    $null = $MimeIndex.TryGetValue($ExtensionRow.Extension, [ref]$Mime)
    if ($VerbIndex.TryGetValue($ExtensionRow.Extension, [ref]$Group)) {
      $Verbs = @($Group | Sort-Object { [int]$_.Sequence })
      $OpenVerb = $Verbs[0]
      foreach ($Verb in $Verbs) {
        if ($Verb.Verb -ieq 'open') { $OpenVerb = $Verb; break }
      }
    }
    $FileExtensionAssociations.Add([pscustomobject]@{
        FileExtension = $Extension.ToLowerInvariant()
        Extension     = ".$($Extension.ToLowerInvariant())"
        Root          = 'MSI'
        DefaultProgId = if ($ProgId) { $ProgId } else { $null }
        ProgIds       = if ($ProgId) { @($ProgId) } else { @() }
        Description   = if ($null -ne $ProgIdRow) { $ProgIdRow.Description } else { $null }
        Command       = if ($null -ne $OpenVerb) { $OpenVerb.Command } else { $null }
        Arguments     = if ($null -ne $OpenVerb) { $OpenVerb.Argument } else { $null }
        DefaultIcon   = if ($null -ne $ProgIdRow) { $ProgIdRow.Icon } else { $null }
        MimeType      = if ($null -ne $Mime) { $Mime.ContentType } else { $null }
        Component     = $ExtensionRow.Component
        Evidence      = [pscustomobject]@{
          Tables    = @('Extension', 'ProgId', 'Verb', 'MIME')
          Extension = $ExtensionRow
          ProgId    = @(if ($null -ne $ProgIdRow) { $ProgIdRow })
          Verb      = @(if ($null -ne $OpenVerb) { $OpenVerb })
          Mime      = @(if ($null -ne $Mime) { $Mime })
        }
      })
  }

  [pscustomobject]@{
    Protocols                 = @($RegistryAssociationInfo.Protocols | Sort-Object -Unique)
    FileExtensions            = @($FileExtensionAssociations | Select-Object -ExpandProperty FileExtension -Unique | Sort-Object)
    ProtocolAssociations      = @($RegistryAssociationInfo.ProtocolAssociations)
    FileExtensionAssociations = @($FileExtensionAssociations)
    RegistryAssociationInfo   = $RegistryAssociationInfo
    Diagnostics               = @(Merge-InstallerDiagnostics -Diagnostic @(ConvertTo-InstallerDiagnostic -InputObject @([object[]]$Warnings) -Source 'MSI' -Kind Incomplete -Areas Metadata))
  }
}

function Convert-MsiTemplatePlatformToSupportedArchitecture {
  <#
  .SYNOPSIS
    Convert MSI Summary Information template platforms to WinGet architecture names
  .PARAMETER Template
    The Summary Information Template value
  #>
  [OutputType([string[]])]
  param (
    [AllowNull()]
    [string]$Template
  )

  $Platforms = @($Template -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
  if (-not $Platforms) { return @() }

  $Architectures = [System.Collections.Generic.List[string]]::new()
  foreach ($Platform in $Platforms) {
    switch -Regex ($Platform) {
      '(?i)^Intel$' {
        foreach ($Architecture in @('x86', 'x64', 'arm64')) {
          if (-not $Architectures.Contains($Architecture)) { $Architectures.Add($Architecture) }
        }
      }
      '(?i)^(x64|AMD64)$' {
        foreach ($Architecture in @('x64', 'arm64')) {
          if (-not $Architectures.Contains($Architecture)) { $Architectures.Add($Architecture) }
        }
      }
      '(?i)^Arm64$' {
        if (-not $Architectures.Contains('arm64')) { $Architectures.Add('arm64') }
      }
      '(?i)^Arm$' {
        if (-not $Architectures.Contains('arm')) { $Architectures.Add('arm') }
      }
    }
  }

  return @('x86', 'x64', 'arm64') | Where-Object { $Architectures.Contains($_) }
}

function Convert-MsiTemplatePlatformToPackageArchitecture {
  <#
  .SYNOPSIS
    Convert an MSI Summary Information template platform to its package architecture
  .PARAMETER Template
    The Summary Information Template value
  #>
  [OutputType([string])]
  param (
    [AllowNull()]
    [string]$Template
  )

  $Platform = ([string]($Template -split ';' | Select-Object -First 1)).Trim()
  # Windows Installer treats an omitted Template platform as the 32-bit Intel platform.
  if ([string]::IsNullOrWhiteSpace($Platform)) { return 'x86' }
  switch -Regex ($Platform) {
    '(?i)^(x64|AMD64|Intel64)$' { return 'x64' }
    '(?i)^Arm64$' { return 'arm64' }
    '(?i)^Intel$' { return 'x86' }
    default { return $null }
  }
}

function Resolve-MsiConditionExpression {
  <#
  .SYNOPSIS
    Parse and statically evaluate a Windows Installer conditional expression.
  .DESCRIPTION
    Evaluates the documented MSI condition grammar against an explicit virtual
    installer session. Unprovided runtime symbols are unresolved by default,
    producing Unknown rather than borrowing state from the parser host.
  .PARAMETER Condition
    MSI conditional expression from LaunchCondition, Condition, or a sequence table.
  .PARAMETER Property
    Case-sensitive MSI property values known in the virtual session.
  .PARAMETER KnownPresentProperty
    Properties known to be nonempty whose exact values are unavailable. Their
    Boolean truth is known, while comparisons involving their values remain Unknown.
  .PARAMETER KnownAbsentProperty
    Properties known to be absent. Windows Installer evaluates them as empty strings.
  .PARAMETER EnvironmentVariable
    Case-insensitive process environment-variable values used by %Name symbols.
  .PARAMETER ComponentActionState
    Numeric action states used by $Component symbols.
  .PARAMETER ComponentInstalledState
    Numeric installed states used by ?Component symbols.
  .PARAMETER FeatureActionState
    Numeric action states used by &Feature symbols.
  .PARAMETER FeatureInstalledState
    Numeric installed states used by !Feature symbols.
  .PARAMETER UnspecifiedSymbolState
    Unknown preserves incomplete static evidence. Absent models a complete MSI
    session where missing properties and environment values are empty and missing
    feature or component states are INSTALLSTATE_UNKNOWN (-1).
  .PARAMETER MaximumTokenCount
    Maximum non-EOF tokens accepted from one condition.
  .PARAMETER MaximumDepth
    Maximum nested parentheses and unary NOT depth.
  .OUTPUTS
    A structured result with State, Value, referenced and unresolved symbols,
    token count, and deterministic syntax diagnostics.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, Position = 0, ValueFromPipeline, HelpMessage = 'The MSI conditional expression')]
    [AllowEmptyString()]
    [string]$Condition,

    [Parameter()]
    [AllowNull()]
    [Collections.IDictionary]$Property,

    [Parameter()]
    [string[]]$KnownPresentProperty = @(),

    [Parameter()]
    [string[]]$KnownAbsentProperty = @(),

    [Parameter()]
    [AllowNull()]
    [Collections.IDictionary]$EnvironmentVariable,

    [Parameter()]
    [AllowNull()]
    [Collections.IDictionary]$ComponentActionState,

    [Parameter()]
    [AllowNull()]
    [Collections.IDictionary]$ComponentInstalledState,

    [Parameter()]
    [AllowNull()]
    [Collections.IDictionary]$FeatureActionState,

    [Parameter()]
    [AllowNull()]
    [Collections.IDictionary]$FeatureInstalledState,

    [Parameter()]
    [ValidateSet('Unknown', 'Absent')]
    [string]$UnspecifiedSymbolState = 'Unknown',

    [Parameter()]
    [ValidateRange(1, 65536)]
    [int]$MaximumTokenCount = $(if (Get-Command Get-MsiReaderDefaults -ErrorAction Ignore) { [int](Get-MsiReaderDefaults).ConditionMaximumTokenCount } else { 1024 }),

    [Parameter()]
    [ValidateRange(1, 1024)]
    [int]$MaximumDepth = $(if (Get-Command Get-MsiReaderDefaults -ErrorAction Ignore) { [int](Get-MsiReaderDefaults).ConditionMaximumDepth } else { 64 })
  )

  process {
    $Context = [Dumplings.WindowsInstaller.Conditions.MsiConditionEvaluationContext]::new()
    $Context.UnspecifiedSymbolsAreAbsent = $UnspecifiedSymbolState -eq 'Absent'

    # Populate each MSI namespace independently because only environment names
    # are case-insensitive in the Windows Installer condition language.
    if ($Property) { foreach ($Entry in $Property.GetEnumerator()) { $Context.SetProperty([string]$Entry.Key, [string]$Entry.Value) } }
    foreach ($Name in $KnownPresentProperty) { if (-not [string]::IsNullOrEmpty($Name)) { $Context.MarkPropertyPresent($Name) } }
    foreach ($Name in $KnownAbsentProperty) { if (-not [string]::IsNullOrEmpty($Name)) { $Context.MarkPropertyAbsent($Name) } }
    if ($EnvironmentVariable) { foreach ($Entry in $EnvironmentVariable.GetEnumerator()) { $Context.SetEnvironmentVariable([string]$Entry.Key, [string]$Entry.Value) } }
    if ($ComponentActionState) { foreach ($Entry in $ComponentActionState.GetEnumerator()) { $Context.SetComponentActionState([string]$Entry.Key, [long]$Entry.Value) } }
    if ($ComponentInstalledState) { foreach ($Entry in $ComponentInstalledState.GetEnumerator()) { $Context.SetComponentInstalledState([string]$Entry.Key, [long]$Entry.Value) } }
    if ($FeatureActionState) { foreach ($Entry in $FeatureActionState.GetEnumerator()) { $Context.SetFeatureActionState([string]$Entry.Key, [long]$Entry.Value) } }
    if ($FeatureInstalledState) { foreach ($Entry in $FeatureInstalledState.GetEnumerator()) { $Context.SetFeatureInstalledState([string]$Entry.Key, [long]$Entry.Value) } }

    $Evaluation = [Dumplings.WindowsInstaller.Conditions.MsiConditionEvaluator]::Evaluate($Condition, $Context, $MaximumTokenCount, $MaximumDepth)
    [pscustomobject][ordered]@{
      Expression        = [string]$Evaluation.Expression
      State             = [string]$Evaluation.State
      Value             = $Evaluation.Value
      IsValid           = [bool]$Evaluation.IsValid
      IsComplete        = [bool]$Evaluation.IsComplete
      ReferencedSymbols = [object[]]@($Evaluation.Symbols | ForEach-Object {
          [pscustomobject][ordered]@{
            Kind      = [string]$_.Kind
            Name      = [string]$_.Name
            IsKnown   = [bool]$_.IsKnown
            IsPresent = $_.IsPresent
            Value     = $_.Value
          }
        })
      UnknownSymbols    = [string[]]@($Evaluation.UnknownSymbols)
      TokenCount        = [int]$Evaluation.TokenCount
      ErrorMessage      = [string]$Evaluation.ErrorMessage
      ErrorPosition     = [int]$Evaluation.ErrorPosition
    }
  }
}

function Test-MsiArchitectureCondition {
  <#
  .SYNOPSIS
    Evaluate simple MSI architecture launch-condition expressions
  .PARAMETER Condition
    The LaunchCondition condition text
  .PARAMETER Architecture
    The WinGet architecture to test
  #>
  [OutputType([bool])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The LaunchCondition condition text')]
    [string]$Condition,

    [Parameter(Mandatory, HelpMessage = 'The WinGet architecture to test')]
    [ValidateSet('x86', 'x64', 'arm64')]
    [string]$Architecture
  )

  # Launch conditions unrelated to processor architecture must not narrow the package platform.
  # They can contain product, feature, component, or runtime state that this projection does not model.
  if ($Condition -notmatch '(?i)\b(?:VersionNT64|Msix64|Arm64|Intel)\b') { return $true }

  $Properties = [ordered]@{ Intel = '1' }
  $PresentProperties = [Collections.Generic.List[string]]::new()
  $AbsentProperties = [Collections.Generic.List[string]]::new()
  switch ($Architecture) {
    'x86' {
      foreach ($Name in 'VersionNT64', 'Msix64', 'Arm64') { $AbsentProperties.Add($Name) }
    }
    'x64' {
      $PresentProperties.Add('VersionNT64')
      $Properties['Msix64'] = '1'
      $AbsentProperties.Add('Arm64')
    }
    'arm64' {
      $PresentProperties.Add('VersionNT64')
      $Properties['Arm64'] = '1'
      $AbsentProperties.Add('Msix64')
    }
  }

  $Result = Resolve-MsiConditionExpression -Condition $Condition -Property $Properties -KnownPresentProperty $PresentProperties.ToArray() -KnownAbsentProperty $AbsentProperties.ToArray()
  # Unknown runtime properties or malformed package-authored expressions cannot
  # prove that an architecture is unsupported. Narrow only on a conclusive false.
  return $Result.State -ne 'False'
}

function Get-MsiArchitectureInfoFromStaticTableInfo {
  <#
  .SYNOPSIS
    Derive supported and package architectures from MSI summary and launch-condition evidence.
  .PARAMETER StaticTableInfo
    Immutable table projection returned by Get-MsiStaticTableInfo.
  #>
  param (
    [Parameter(Mandatory)]
    [psobject]$StaticTableInfo
  )

  $Template = $StaticTableInfo.SummaryInfo.Template
  $Supported = [System.Collections.Generic.List[string]]::new()
  foreach ($Architecture in (Convert-MsiTemplatePlatformToSupportedArchitecture -Template $Template)) {
    if (-not $Supported.Contains($Architecture)) { $Supported.Add($Architecture) }
  }

  if ($Supported.Count -eq 0) {
    foreach ($Architecture in @('x86', 'x64', 'arm64')) {
      if (-not $Supported.Contains($Architecture)) { $Supported.Add($Architecture) }
    }
  }

  # Summary Template provides the baseline platform; simple architecture launch conditions may
  # narrow that set but never widen it.
  foreach ($Row in @($StaticTableInfo.LaunchConditionRows)) {
    foreach ($Architecture in @($Supported.ToArray())) {
      if (-not (Test-MsiArchitectureCondition -Condition $Row.Condition -Architecture $Architecture)) {
        $Supported.Remove($Architecture) | Out-Null
      }
    }
  }

  $SupportedArchitectures = @('x86', 'x64', 'arm64') | Where-Object { $Supported.Contains($_) }
  [PSCustomObject]@{
    Template                 = $Template
    SupportedArchitectures   = $SupportedArchitectures
    UnsupportedArchitectures = @('x86', 'x64', 'arm64') | Where-Object { $_ -notin $SupportedArchitectures }
  }
}

function Get-MsiElevationInfoFromStaticTableInfo {
  <#
  .SYNOPSIS
    Derive a WinGet elevation requirement from explicit MSI database behavior.
  .DESCRIPTION
    Treats launch conditions and scheduled custom actions as behavioral evidence.
    ALLUSERS, machine directories, privileged deferred actions, and a clear Word
    Count bit 3 are deliberately insufficient by themselves: Windows Installer
    documents a clear bit only as "elevation can be required".
  .PARAMETER StaticTableInfo
    Immutable table projection returned by Get-MsiStaticTableInfo. The function
    does not query or mutate the underlying MSI database.
  .PARAMETER ChromiumEnterpriseInfo
    Optional source-grounded Chromium enterprise MSI evidence. When supplied,
    an appended product tag overrides the default ProductTag action exactly as
    the MSI custom-action sequence does.
  .OUTPUTS
    An object containing ElevationRequirement, structured Evidence, the summary
    bit interpretation, and parser warnings for contradictory authored metadata.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)]
    [psobject]$StaticTableInfo,

    [AllowNull()]
    [psobject]$ChromiumEnterpriseInfo
  )

  $Evidence = [System.Collections.Generic.List[object]]::new()
  $Warnings = [System.Collections.Generic.List[object]]::new()
  $SummaryWordCount = [int]$StaticTableInfo.SummaryInfo.WordCount
  $AllowsInstallWithoutElevation = ($SummaryWordCount -band 0x08) -ne 0

  # A LaunchCondition row is authoritative when its authored message explicitly
  # states that elevation is required. Also accept the simple standard-property
  # forms whose truth directly requires an elevated Windows Installer context.
  $ElevationRequirementPattern = '(?i)(?:\b(?:requires?|required|needs?|needed|must)\b.{0,80}\b(?:elevat(?:e|ed|ion)|administrator|administrative|admin(?:istrator)?(?:\s+rights?)?|privileg(?:e|es|ed))\b|\b(?:elevat(?:e|ed|ion)|administrator|administrative|admin(?:istrator)?(?:\s+rights?)?|privileg(?:e|es|ed))\b.{0,80}\b(?:requires?|required|needs?|needed|must)\b)'
  $SimpleElevationConditionPattern = '(?i)^\s*\(*\s*(?:(?:Installed|REMOVE\s*~?=\s*"ALL")\s+OR\s+)?(?:MsiRunningElevated|Privileged|AdminUser)\s*\)*\s*$'
  foreach ($Row in @($StaticTableInfo.LaunchConditionRows)) {
    $Condition = [string]$Row.Condition
    $Description = [string]$Row.Description
    if ($Description -match $ElevationRequirementPattern -or $Condition -match $SimpleElevationConditionPattern) {
      $Evidence.Add([pscustomobject][ordered]@{
          Kind        = 'LaunchCondition'
          Confidence  = 'Explicit'
          Action      = 'LaunchConditions'
          Condition   = $Condition
          Description = $Description
          Source      = 'LaunchCondition table'
        })
    }
  }

  $SequenceByAction = [Collections.Generic.Dictionary[string, Collections.Generic.List[object]]]::new([StringComparer]::Ordinal)
  foreach ($SeqRow in @($StaticTableInfo.SequenceRows)) {
    if ($null -eq $SeqRow) { continue }
    $SeqTable = [string]$SeqRow.Table
    if ($SeqTable -ine 'InstallExecuteSequence' -and $SeqTable -ine 'InstallUISequence') { continue }
    $Key = [string]$SeqRow.Action
    $List = $null
    if (-not $SequenceByAction.TryGetValue($Key, [ref]$List)) {
      $List = [Collections.Generic.List[object]]::new()
      $SequenceByAction.Add($Key, $List)
    }
    $List.Add($SeqRow)
  }
  foreach ($Action in @($StaticTableInfo.CustomActionRows)) {
    $ActionName = [string]$Action.Action
    $ActionSource = [string]$Action.Source
    $ActionTarget = [string]$Action.Target
    $ScheduledRows = $null
    $HasScheduled = $SequenceByAction.TryGetValue($ActionName, [ref]$ScheduledRows)

    # Chromium's enterprise MSI source passes needsAdmin=True to the nested
    # updater. This literal field is target-installer behavior, not a heuristic
    # based on the product name or the presence of a deferred custom action.
    if ([int]$Action.Type -eq 51 -and $ActionTarget -match '(?i)(?:^|[&;])needsAdmin\s*=\s*True(?:[&;]|$)') {
      # The source-defined default is superseded by TAGSTRING in tagged MSI
      # variants. ChromiumEnterpriseInfo adds evidence for the effective value.
      if ($ChromiumEnterpriseInfo -and $ChromiumEnterpriseInfo.IsDetected) { continue }
      $Evidence.Add([pscustomobject][ordered]@{
          Kind        = 'NestedInstallerProductTag'
          Confidence  = 'Explicit'
          Action      = $ActionName
          Condition   = $null
          Description = 'The nested installer product tag contains needsAdmin=True.'
          Source      = $ActionSource
        })
      continue
    }

    # Some packages schedule an immediate action whose declared purpose is to
    # restart as administrator. Require an actual sequence row so an unused
    # Binary/CustomAction-table remnant does not affect the result.
    if ($HasScheduled -and ($ActionName -ieq 'RestartAsAdmin' -or $ActionTarget -ieq 'RestartAsAdmin')) {
      $Conditions = [Collections.Generic.List[string]]::new($ScheduledRows.Count)
      foreach ($R in $ScheduledRows) { $Conditions.Add([string]$R.Condition) }
      $Evidence.Add([pscustomobject][ordered]@{
          Kind        = 'ElevationCustomAction'
          Confidence  = 'Explicit'
          Action      = $ActionName
          Condition   = ($Conditions -join '; ')
          Description = 'A scheduled custom action attempts to restart installation as administrator; successful unattended continuation is not implied.'
          Source      = $ActionSource
        })
      continue
    }

    # InstallShield inserts ISSetAllUsers to synchronize upgrade context. It is
    # not itself an elevation declaration, but the early immediate action runs
    # before the normal installation transaction and is observed to terminate
    # quiet non-elevated installs in affected Basic MSI packages. Require the
    # exact vendor action layout, an early execute-sequence row, and a package
    # that has not declared non-elevated support.
    if (-not $AllowsInstallWithoutElevation -and
      $HasScheduled -and
      $ActionName -ceq 'ISSetAllUsers' -and
      $ActionSource -ieq 'SetAllUsers.dll' -and
      $ActionTarget -ieq 'SetAllUsers') {
      $EarlyConditions = [Collections.Generic.List[string]]::new()
      foreach ($R in $ScheduledRows) {
        if ($R.Table -eq 'InstallExecuteSequence' -and [int]$R.Sequence -gt 0 -and [int]$R.Sequence -lt 1500) {
          $EarlyConditions.Add([string]$R.Condition)
        }
      }
      if ($EarlyConditions.Count -gt 0) {
        $Evidence.Add([pscustomobject][ordered]@{
            Kind        = 'InstallShieldEarlyContextAction'
            Confidence  = 'Observed'
            Action      = $ActionName
            Condition   = ($EarlyConditions -join '; ')
            Description = 'InstallShield schedules ISSetAllUsers before the normal install transaction and does not declare non-elevated support.'
            Source      = $ActionSource
          })
      }
    }
  }

  if ($ChromiumEnterpriseInfo -and $ChromiumEnterpriseInfo.IsDetected) {
    if ($ChromiumEnterpriseInfo.RequiresPreElevationForSilent) {
      $Evidence.Add([pscustomobject][ordered]@{
          Kind        = 'ChromiumUpdaterSilentPreElevation'
          Confidence  = 'Explicit'
          Action      = 'DoInstall'
          Condition   = $ChromiumEnterpriseInfo.IsSilentAtBasicUi ? 'Nested updater is silent for no/basic UI.' : 'Nested updater is silent only for no UI.'
          Description = "The effective needsadmin value is '$($ChromiumEnterpriseInfo.EffectiveNeedsAdmin)' and plain --silent suppresses Chromium Updater UAC; silent installation requires an already elevated MSI context."
          Source      = $ChromiumEnterpriseInfo.ProductTagSource
        })
    } elseif ($ChromiumEnterpriseInfo.EffectiveNeedsAdmin -ieq 'true') {
      $Evidence.Add([pscustomobject][ordered]@{
          Kind        = 'NestedInstallerProductTag'
          Confidence  = 'Explicit'
          Action      = 'SetProductTagProperty'
          Condition   = $null
          Description = 'The effective Chromium updater product tag contains needsAdmin=True.'
          Source      = $ChromiumEnterpriseInfo.ProductTagSource
        })
    }
  }

  if ($Evidence.Count -gt 0 -and $AllowsInstallWithoutElevation) {
    $Warnings.Add('Explicit MSI elevation behavior conflicts with Summary Information Word Count bit 3, which declares that elevated privileges are not required.')
  }

  return [pscustomobject][ordered]@{
    ElevationRequirement          = $Evidence.Count -gt 0 ? 'elevationRequired' : $null
    Evidence                      = [object[]]$Evidence.ToArray()
    SummaryWordCount              = $SummaryWordCount
    AllowsInstallWithoutElevation = $AllowsInstallWithoutElevation
    Diagnostics                   = @(ConvertTo-InstallerDiagnostic -InputObject @([object[]]$Warnings.ToArray()) -Source 'MSI' -Kind Incomplete -Areas Metadata)
  }
}

function Get-MsiBuilderEvidenceFromStaticTableInfo {
  <#
  .SYNOPSIS
    Classify the MSI authoring system and report the source of that classification.
  .PARAMETER StaticTableInfo
    Immutable table projection returned by Get-MsiStaticTableInfo. Unknown evidence returns Unknown rather than guessing.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)]
    [psobject]$StaticTableInfo
  )

  $Properties = $StaticTableInfo.Properties
  $CustomActionNames = @($StaticTableInfo.CustomActionRows.Action)
  $CreatingApplication = [string]$StaticTableInfo.SummaryInfo.CreatingApp

  # PID_APPNAME is the database author's direct declaration of the creating
  # application. It outranks incidental property and custom-action names that
  # an application can carry independently of the MSI compiler.
  $SummaryBuilder = switch -Regex ($CreatingApplication) {
    '(?i)\bAKInstallerMSI\b' { 'AKInstallerMSI'; break }
    '(?i)\bAdvanced Installer\b' { 'AdvancedInstaller'; break }
    '(?i)\bInstallShield\b' { 'InstallShield'; break }
    '(?i)\b(WiX|Windows Installer XML|WixSharp)\b' { 'WiX'; break }
    '(?i)\bWise(?:\s+for\s+Windows Installer|\s+Installer)?\b' { 'Wise'; break }
    default { $null }
  }
  if ($SummaryBuilder) {
    return [pscustomobject][ordered]@{
      Builder = $SummaryBuilder
      Source  = 'SummaryInformation.CreatingApp'
      Value   = $CreatingApplication
    }
  }

  # Fallbacks use explicit compiler-owned identifiers. Table names are omitted:
  # packages can import vendor tables without having been authored by that tool.
  if ($Properties.Keys | Where-Object { $_ -like 'AI_*' -or $_ -in @('AI_PACKAGE_TYPE', 'AI_PRODUCTNAME_ARP') }) {
    return [pscustomobject][ordered]@{ Builder = 'AdvancedInstaller'; Source = 'Property'; Value = $null }
  }
  if ($CustomActionNames | Where-Object { $_ -like 'AI_*' }) {
    return [pscustomobject][ordered]@{ Builder = 'AdvancedInstaller'; Source = 'CustomAction'; Value = $null }
  }
  if ($Properties.Keys | Where-Object { $_ -clike 'Wise*' -or $_ -clike '_Wise*' }) {
    return [pscustomobject][ordered]@{ Builder = 'Wise'; Source = 'Property'; Value = $null }
  }
  if ($CustomActionNames | Where-Object { $_ -clike 'Wise*' }) {
    return [pscustomobject][ordered]@{ Builder = 'Wise'; Source = 'CustomAction'; Value = $null }
  }
  # Chromium enterprise MSIs are compiled from WiX source but do not retain
  # generic Wix tables or properties in the resulting database.
  # Source: https://chromium.googlesource.com/chromium/src/+/main/chrome/updater/win/signing/enterprise_standalone_installer.wxs.xml
  $ChromiumWiXActionNames = @('SetProductTagProperty', 'BuildInstallCommand', 'ExtractTagInfoFromInstaller', 'DoInstall')
  $HasChromiumWiXActions = -not ($ChromiumWiXActionNames | Where-Object { $_ -notin $CustomActionNames })
  $HasChromiumWiXBinaryAction = [bool]($StaticTableInfo.CustomActionRows | Where-Object {
      $_.Action -eq 'ExtractTagInfoFromInstaller' -and $_.Source -eq 'MsiInstallerCustomActionDll'
    })
  if ($HasChromiumWiXActions -and $HasChromiumWiXBinaryAction) {
    return [pscustomobject][ordered]@{ Builder = 'WiX'; Source = 'ChromiumEnterpriseActions'; Value = $null }
  }
  if ($Properties.Keys | Where-Object { $_ -like 'Wix*' -or $_ -eq 'WIXUI_INSTALLDIR' }) {
    return [pscustomobject][ordered]@{ Builder = 'WiX'; Source = 'Property'; Value = $null }
  }
  if ($CustomActionNames | Where-Object { $_ -clike 'IS*' -or $_ -clike 'InstallShield*' }) {
    return [pscustomobject][ordered]@{ Builder = 'InstallShield'; Source = 'CustomAction'; Value = $null }
  }
  if ($Properties.Keys | Where-Object { $_ -clike 'IS*' -or $_ -clike 'InstallShield*' }) {
    return [pscustomobject][ordered]@{ Builder = 'InstallShield'; Source = 'Property'; Value = $null }
  }

  return [pscustomobject][ordered]@{ Builder = 'Unknown'; Source = $null; Value = $null }
}

function Get-MsiBuilderFromStaticTableInfo {
  <#
  .SYNOPSIS
    Return the MSI authoring-system name from structured database evidence.
  .PARAMETER StaticTableInfo
    Immutable table projection returned by Get-MsiStaticTableInfo.
  #>
  [OutputType([string])]
  param ([Parameter(Mandatory)][psobject]$StaticTableInfo)

  return (Get-MsiBuilderEvidenceFromStaticTableInfo -StaticTableInfo $StaticTableInfo).Builder
}

function Get-MsiInstallerBuilderVersionInfo {
  <#
  .SYNOPSIS
    Read an explicitly recorded installer-builder version from MSI Summary Information.
  .PARAMETER StaticTableInfo
    Immutable table projection returned by Get-MsiStaticTableInfo.
  .PARAMETER InstallerBuilder
    Builder family already classified from structured MSI evidence.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][psobject]$StaticTableInfo,
    [Parameter(Mandatory)][string]$InstallerBuilder
  )

  # PID_APPNAME is an authored database field. Restrict exact version extraction to this source;
  # ProductVersion and outer EXE version resources identify the packaged application instead.
  $CreatingApplication = [string]$StaticTableInfo.SummaryInfo.CreatingApp
  $Pattern = switch ($InstallerBuilder) {
    'AdvancedInstaller' { '(?i)\bAdvanced Installer(?:\s+|/)(?<Version>\d+(?:\.\d+){1,3})\b' }
    'AKInstallerMSI' { '(?i)\bAKInstallerMSI(?:\s+V?)?(?<Version>\d+(?:\.\d+){1,3})\b' }
    default { $null }
  }
  if ($Pattern -and $CreatingApplication -match $Pattern) {
    return [pscustomobject][ordered]@{
      Version = $Matches.Version
      Source  = 'SummaryInformation.CreatingApp'
    }
  }

  return [pscustomobject][ordered]@{
    Version = $null
    Source  = $null
  }
}

function Get-MsiInstallLocationInfoFromStaticTableInfo {
  <#
  .SYNOPSIS
    Select an MSI public install-directory property that is connected to installed components.
  .PARAMETER StaticTableInfo
    Immutable table projection returned by Get-MsiStaticTableInfo, including Property, Directory, and Component rows.
  #>
  param (
    [Parameter(Mandatory)]
    [psobject]$StaticTableInfo
  )

  $Properties = $StaticTableInfo.Properties
  $DirectoryIdSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $UsedDirectoryIdSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $HasNonRootDefaultDir = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $AllUpperCandidates = [Collections.Generic.List[string]]::new()
  $ExcludedDirs = [Collections.Generic.HashSet[string]]::new([string[]]@('TARGETDIR', 'SourceDir', 'ProgramFilesFolder', 'ProgramFiles64Folder', 'CommonAppDataFolder', 'DesktopFolder', 'ProgramMenuFolder'), [StringComparer]::OrdinalIgnoreCase)

  foreach ($Row in $StaticTableInfo.DirectoryRows) {
    $DirId = [string]$Row.Directory
    if ($DirId) {
      $null = $DirectoryIdSet.Add($DirId)
      if ($Row.DefaultDir -and $Row.DefaultDir -ine 'SourceDir') { $null = $HasNonRootDefaultDir.Add($DirId) }
      if ($DirId -cmatch '^[A-Z][A-Z0-9_]*$' -and -not $ExcludedDirs.Contains($DirId)) { $AllUpperCandidates.Add($DirId) }
    }
    if ($Row.DirectoryParent) { $null = $UsedDirectoryIdSet.Add([string]$Row.DirectoryParent) }
  }
  foreach ($Row in $StaticTableInfo.ComponentRows) {
    if ($Row.Directory) { $null = $UsedDirectoryIdSet.Add([string]$Row.Directory) }
  }

  # Consider known public properties first, followed by authored all-uppercase directory IDs.
  $Candidates = [System.Collections.Generic.List[string]]::new()
  $SeenCandidates = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  if ($Properties['WIXUI_INSTALLDIR'] -and $SeenCandidates.Add($Properties['WIXUI_INSTALLDIR'])) { $Candidates.Add($Properties['WIXUI_INSTALLDIR']) }
  foreach ($Name in 'APPDIR', 'INSTALLDIR', 'INSTALLLOCATION', 'APPLICATIONROOTDIRECTORY', 'INSTALL_ROOT') {
    if ($SeenCandidates.Add($Name)) { $Candidates.Add($Name) }
  }
  foreach ($DirectoryId in $AllUpperCandidates) {
    if ($SeenCandidates.Add($DirectoryId)) { $Candidates.Add($DirectoryId) }
  }

  foreach ($Candidate in $Candidates) {
    if (-not $DirectoryIdSet.Contains($Candidate)) { continue }

    # Treat the directory property as usable only if the authored directory tree uses it.
    # This avoids reporting inert WIXUI_INSTALLDIR values from packages with no install-location UI.
    if (-not $UsedDirectoryIdSet.Contains($Candidate) -and -not $HasNonRootDefaultDir.Contains($Candidate)) { continue }

    return [PSCustomObject]@{
      Property = $Candidate
      Switch   = "$Candidate=`"<INSTALLPATH>`""
      Source   = ($Properties['WIXUI_INSTALLDIR'] -eq $Candidate) ? 'WIXUI_INSTALLDIR' : 'Directory'
    }
  }

  return [PSCustomObject]@{
    Property = $null
    Switch   = $null
    Source   = $null
  }
}

function Get-MsiAppsAndFeaturesInfoFromStaticTableInfo {
  <#
  .SYNOPSIS
    Project visible Apps & Features ownership from an existing MSI table snapshot.
  .PARAMETER StaticTableInfo
    Tables read after any requested transforms have been applied.
  #>
  [OutputType([pscustomobject])]
  param ([Parameter(Mandatory)][psobject]$StaticTableInfo)

  $Properties = $StaticTableInfo.Properties

  $ProductCode = $Properties['ProductCode']
  if (-not $ProductCode) { throw 'The ProductCode property could not be found' }

  $MsqProductCode = "$ProductCode.msq"
  $EscapedMsqProductCode = [regex]::Escape($MsqProductCode)
  $EscapedProductCode = [regex]::Escape($ProductCode)

  $RegistryRows = @($StaticTableInfo.RegistryRows)

  $ResolveMsiRegText = {
    param([string]$Raw)
    if ([string]::IsNullOrWhiteSpace($Raw)) { return $null }
    $Expanded = [regex]::Replace($Raw, '\[([A-Za-z_][A-Za-z0-9_.]*)\]', {
        param($m)
        $KeyName = $m.Groups[1].Value
        if ($Properties.Contains($KeyName) -and -not [string]::IsNullOrWhiteSpace([string]$Properties[$KeyName])) {
          return [string]$Properties[$KeyName]
        }
        return $m.Value
      })
    if ($Expanded -match '\[[A-Za-z_][A-Za-z0-9_.]*\]') { return $null }
    return $Expanded.Trim()
  }
  $TestMsiDwordOne = {
    param([string]$Raw)
    if ([string]::IsNullOrWhiteSpace($Raw)) { return $false }
    $Trimmed = $Raw.Trim()
    if ($Trimmed.StartsWith('#', [StringComparison]::Ordinal)) { $Trimmed = $Trimmed.Substring(1).Trim() }
    [long]$Num = 0
    if ($Trimmed -match '^(?i)0x([0-9a-f]+)$') {
      return [long]::TryParse($Matches[1], [Globalization.NumberStyles]::AllowHexSpecifier, [Globalization.CultureInfo]::InvariantCulture, [ref]$Num) -and $Num -ne 0
    }
    return [long]::TryParse($Trimmed, [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture, [ref]$Num) -and $Num -ne 0
  }
  $GetMsiRowHive = {
    param($Row)
    $RootProp = $Row.PSObject.Properties['Root']
    if ($null -eq $RootProp -or $null -eq $RootProp.Value) { return 'default' }
    switch ([string]$RootProp.Value) {
      '1' { 'HKCU' }
      '2' { 'HKLM' }
      '-1' { if ($Properties['ALLUSERS'] -ceq '1') { 'HKLM' } else { 'HKCU' } }
      default { [string]$RootProp.Value }
    }
  }
  $ComponentViewMap = @{}
  if ($StaticTableInfo.PSObject.Properties['ComponentRows']) {
    foreach ($CompRow in @($StaticTableInfo.ComponentRows)) {
      if ($null -eq $CompRow) { continue }
      $CompName = [string]$CompRow.Component
      if ([string]::IsNullOrWhiteSpace($CompName)) { continue }
      $AttrProp = $CompRow.PSObject.Properties['Attributes']
      if ($null -ne $AttrProp -and $null -ne $AttrProp.Value) {
        [int]$AttrInt = 0
        if ([int]::TryParse([string]$AttrProp.Value, [ref]$AttrInt)) {
          $ComponentViewMap[$CompName] = (($AttrInt -band 0x100) -ne 0) ? '64-bit' : '32-bit'
        }
      }
    }
  }
  $GetMsiRowView = {
    param($Row)
    $ViewProp = $Row.PSObject.Properties['RegistryView']
    if ($null -ne $ViewProp -and -not [string]::IsNullOrWhiteSpace([string]$ViewProp.Value)) {
      return ([string]$ViewProp.Value).Trim().ToLowerInvariant()
    }
    if ([string]$Row.Key -match '(?i)(^|\\)WOW6432Node(\\|$)') { return '32-bit' }
    $CompProp = $Row.PSObject.Properties['Component']
    if ($null -ne $CompProp -and -not [string]::IsNullOrWhiteSpace([string]$CompProp.Value) -and $ComponentViewMap.ContainsKey([string]$CompProp.Value)) {
      return $ComponentViewMap[[string]$CompProp.Value]
    }
    return 'default'
  }
  $IsVisibleUninstallRowGroup = {
    param($Rows)
    $Names = @($Rows | ForEach-Object Name)
    $HasSystemComp = [bool]($Rows | Where-Object { $_.Name -ieq 'SystemComponent' -and (& $TestMsiDwordOne ([string]$_.Value)) })
    if ($HasSystemComp) { return $false }
    $HasParent = [bool]($Rows | Where-Object { $_.Name -ieq 'ParentKeyName' -and -not [string]::IsNullOrWhiteSpace([string]$_.Value) })
    if ($HasParent) { return $false }
    $HasDisplayName = [bool]($Names | Where-Object { $_ -ieq 'DisplayName' })
    $HasUninstallCmd = [bool]($Names | Where-Object { $_ -iin @('UninstallString', 'QuietUninstallString', 'ModifyPath') })
    return ($HasDisplayName -and $HasUninstallCmd)
  }

  # MSI packages can write ARP entries under HKLM, HKLM\WOW6432Node, or HKCU.
  # The Registry table stores the path after the hive, so match only the Uninstall subkey.
  $MsqRegistryRows = @($RegistryRows | Where-Object {
      $_.Key -match "(?i)(^|\\)Microsoft\\Windows\\CurrentVersion\\Uninstall\\$EscapedMsqProductCode$"
    })
  $NativeRegistryRows = @($RegistryRows | Where-Object {
      $_.Key -match "(?i)(^|\\)Microsoft\\Windows\\CurrentVersion\\Uninstall\\$EscapedProductCode$"
    })

  # Group .msq rows by hive + registry view + normalized key so SystemComponent in one view does not hide another view.
  $MsqVisibleGroups = @(
    $MsqRegistryRows |
      Group-Object -Property { "$(& $GetMsiRowHive $_)`0$(& $GetMsiRowView $_)`0$($_.Key.ToLowerInvariant())" } |
      Where-Object { & $IsVisibleUninstallRowGroup $_.Group }
  )
  $HasMsqAppsAndFeaturesEntry = $MsqVisibleGroups.Count -gt 0
  $HidesMsiAppsAndFeaturesEntry = $Properties['ARPSYSTEMCOMPONENT'] -eq '1' -or [bool]($NativeRegistryRows | Where-Object {
      $_.Name -ieq 'SystemComponent' -and (& $TestMsiDwordOne ([string]$_.Value))
    })

  $CustomCandidates = @()
  if ($HidesMsiAppsAndFeaturesEntry) {
    $CustomCandidates = @(
      $RegistryRows |
        Where-Object { $_.Key -match '(?i)(^|\\)Microsoft\\Windows\\CurrentVersion\\Uninstall\\[^\\]+$' } |
        Where-Object { $_.Key -notmatch "(?i)(^|\\)Microsoft\\Windows\\CurrentVersion\\Uninstall\\$EscapedProductCode(\.msq)?$" } |
        Group-Object -Property { "$(& $GetMsiRowHive $_)`0$(& $GetMsiRowView $_)`0$($_.Key.ToLowerInvariant())" } |
        Where-Object { & $IsVisibleUninstallRowGroup $_.Group }
    )
  }
  $HasAmbiguousCustomArp = $CustomCandidates.Count -gt 1
  $CustomAppsAndFeaturesEntry = if ($CustomCandidates.Count -eq 1) { $CustomCandidates[0] } elseif ($CustomCandidates.Count -gt 1) { $CustomCandidates[0] } else { $null }
  $CustomAppsAndFeaturesRegistryRows = if ($CustomAppsAndFeaturesEntry) { @($CustomAppsAndFeaturesEntry.Group) } else { @() }
  $CustomAppsAndFeaturesKey = if ($CustomAppsAndFeaturesRegistryRows.Count -gt 0) { [string]$CustomAppsAndFeaturesRegistryRows[0].Key } else { $null }
  $CustomAppsAndFeaturesProductCode = if ($CustomAppsAndFeaturesKey) {
    [regex]::Match($CustomAppsAndFeaturesKey, '[^\\]+$').Value
  } else {
    $null
  }
  # Explicit visible custom keys outrank .msq, which in turn outranks the native MSI ProductCode.
  $AppsAndFeaturesProductCode = if ($CustomAppsAndFeaturesProductCode) {
    $CustomAppsAndFeaturesProductCode
  } elseif ($HasMsqAppsAndFeaturesEntry) {
    $MsqProductCode
  } else {
    $ProductCode
  }
  $InstallerBuilderEvidence = Get-MsiBuilderEvidenceFromStaticTableInfo -StaticTableInfo $StaticTableInfo
  $InstallerBuilder = $InstallerBuilderEvidence.Builder
  $InstallShieldProjectInfo = if (Get-Command -Name Get-MsiInstallShieldProjectTypeFromStaticTableInfo -ErrorAction Ignore) {
    Invoke-MsiOptionalCommand -Name 'Get-MsiInstallShieldProjectTypeFromStaticTableInfo' -Arguments @{
      StaticTableInfo  = $StaticTableInfo
      InstallerBuilder = $InstallerBuilder
    }
  } else {
    [pscustomobject]@{ ProjectType = $null }
  }
  $VisibleAppsAndFeaturesRegistryRows = if ($CustomAppsAndFeaturesProductCode) {
    $CustomAppsAndFeaturesRegistryRows
  } elseif ($HasMsqAppsAndFeaturesEntry) {
    @($MsqVisibleGroups[0].Group)
  } else {
    @()
  }
  # WinGet classifies an ARP entry as MSI only when WindowsInstaller is 1. Native MSI
  # registration implies that value even when no custom Registry-table row exists.
  $AppsAndFeaturesWindowsInstaller = if ($VisibleAppsAndFeaturesRegistryRows.Count -gt 0) {
    [bool]($VisibleAppsAndFeaturesRegistryRows | Where-Object { $_.Name -ieq 'WindowsInstaller' -and (& $TestMsiDwordOne ([string]$_.Value)) })
  } else {
    $true
  }
  $AppsAndFeaturesInstallerType = if (-not $AppsAndFeaturesWindowsInstaller) {
    'exe'
  } elseif ($InstallerBuilder -eq 'WiX') {
    'wix'
  } else {
    'msi'
  }

  $VisibleArpDisplayName = if ($CustomAppsAndFeaturesProductCode) { $null } else { $Properties['ProductName'] }
  $VisibleArpDisplayVersion = if ($CustomAppsAndFeaturesProductCode) { $null } else { $Properties['ProductVersion'] }
  $VisibleArpPublisher = if ($CustomAppsAndFeaturesProductCode) { $null } else { $Properties['Manufacturer'] }
  $VisibleArpHive = if ($Properties['ALLUSERS'] -ceq '1') { 'HKLM' } else { $null }
  $VisibleArpView = $null
  $VisibleArpVersionSource = if ($CustomAppsAndFeaturesProductCode) { 'Unknown' } else { 'PropertyTable' }
  if ($VisibleAppsAndFeaturesRegistryRows.Count -gt 0) {
    $VisibleArpHive = & $GetMsiRowHive $VisibleAppsAndFeaturesRegistryRows[0]
    $RowView = & $GetMsiRowView $VisibleAppsAndFeaturesRegistryRows[0]
    if ($RowView -cne 'default') { $VisibleArpView = $RowView }
    foreach ($Row in $VisibleAppsAndFeaturesRegistryRows) {
      if ($Row.Name -ieq 'DisplayName') {
        $Resolved = & $ResolveMsiRegText ([string]$Row.Value)
        if ($Resolved) { $VisibleArpDisplayName = $Resolved }
      } elseif ($Row.Name -ieq 'DisplayVersion') {
        $Resolved = & $ResolveMsiRegText ([string]$Row.Value)
        if ($Resolved) { $VisibleArpDisplayVersion = $Resolved; $VisibleArpVersionSource = 'Arp' }
      } elseif ($Row.Name -ieq 'Publisher') {
        $Resolved = & $ResolveMsiRegText ([string]$Row.Value)
        if ($Resolved) { $VisibleArpPublisher = $Resolved }
      }
    }
  }

  $WritesVisibleArp = $HasMsqAppsAndFeaturesEntry -or ([bool]$CustomAppsAndFeaturesProductCode) -or (-not $HidesMsiAppsAndFeaturesEntry)

  [PSCustomObject]@{
    InstallerType                     = $InstallerBuilder -eq 'WiX' ? 'wix' : 'msi'
    ProductCode                       = $ProductCode
    ProductName                       = $Properties['ProductName']
    ProductVersion                    = $Properties['ProductVersion']
    UpgradeCode                       = $Properties['UpgradeCode']
    InstallerBuilder                  = $InstallerBuilder
    InstallerBuilderSource            = $InstallerBuilderEvidence.Source
    InstallShieldProjectType          = $InstallShieldProjectInfo.ProjectType
    InstallShieldProjectTypeEvidence  = $InstallShieldProjectInfo
    AppsAndFeaturesInstallerType      = $AppsAndFeaturesInstallerType
    AppsAndFeaturesWindowsInstaller   = $AppsAndFeaturesWindowsInstaller
    AppsAndFeaturesProductCode        = $AppsAndFeaturesProductCode
    HasCustomAppsAndFeaturesEntry     = [bool]$CustomAppsAndFeaturesProductCode
    HasAmbiguousCustomArp             = $HasAmbiguousCustomArp
    HasMsqAppsAndFeaturesEntry        = $HasMsqAppsAndFeaturesEntry
    HidesMsiAppsAndFeaturesEntry      = $HidesMsiAppsAndFeaturesEntry
    WritesAppsAndFeaturesEntry        = $WritesVisibleArp
    VisibleDisplayName                = $VisibleArpDisplayName
    VisibleDisplayVersion             = $VisibleArpDisplayVersion
    VisibleDisplayVersionSource       = $VisibleArpVersionSource
    VisiblePublisher                  = $VisibleArpPublisher
    VisibleHive                       = $VisibleArpHive
    VisibleRegistryView               = $VisibleArpView
    CustomAppsAndFeaturesRegistryKey  = $CustomAppsAndFeaturesKey
    CustomAppsAndFeaturesRegistryRows = $CustomAppsAndFeaturesRegistryRows
    MsqAppsAndFeaturesRegistryKey     = $MsqRegistryRows.Count -gt 0 ? $MsqRegistryRows[0].Key : $null
    MsqAppsAndFeaturesRegistryRows    = $MsqRegistryRows
  }
}

function Get-MsiInspectionFromStaticSnapshot {
  <#
  .SYNOPSIS
    Compose MSI installer metadata from a detached snapshot and backend-supplied enrichers.
  .PARAMETER StaticTableInfo
    Detached base or effective snapshot. The caller owns any database or stream it came from.
  .PARAMETER InspectScript
    Synchronous callback accepting the snapshot and script actions, returning embedded InstallScript evidence.
  .PARAMETER InspectChromium
    Synchronous callback accepting the snapshot and returning outer Chromium enterprise tag evidence.
  .PARAMETER Path
    Optional resolved source identity. No file is opened by this function.
  .OUTPUTS
    The installer metadata contract shared by native and managed MSI inspection.
  #>
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][psobject]$StaticTableInfo,
    [Parameter(Mandatory)][scriptblock]$InspectScript,
    [Parameter(Mandatory)][scriptblock]$InspectChromium,
    [AllowNull()][string]$Path
  )

  $Properties = $StaticTableInfo.Properties
  $InstallLocationInfo = Get-MsiInstallLocationInfoFromStaticTableInfo -StaticTableInfo $StaticTableInfo
  $AppsAndFeaturesInfo = Get-MsiAppsAndFeaturesInfoFromStaticTableInfo -StaticTableInfo $StaticTableInfo
  $ArchitectureInfo = Get-MsiArchitectureInfoFromStaticTableInfo -StaticTableInfo $StaticTableInfo
  $AssociationInfo = Get-MsiAssociationInfoFromStaticTableInfo -StaticTableInfo $StaticTableInfo
  $InstallShieldProjectInfo = if (Get-Command -Name Get-MsiInstallShieldProjectTypeFromStaticTableInfo -ErrorAction Ignore) {
    Invoke-MsiOptionalCommand -Name 'Get-MsiInstallShieldProjectTypeFromStaticTableInfo' -Arguments @{
      StaticTableInfo  = $StaticTableInfo
      InstallerBuilder = $AppsAndFeaturesInfo.InstallerBuilder
    }
  } else {
    [pscustomobject]@{ ProjectType = $null }
  }
  $InstallShieldScriptActions = [object[]]@(if (Get-Command -Name Get-MsiInstallShieldScriptActionInfo -ErrorAction Ignore) {
      Invoke-MsiOptionalCommand -Name 'Get-MsiInstallShieldScriptActionInfo' -Arguments @{
        StaticTableInfo = $StaticTableInfo
        ProjectTypeInfo = $InstallShieldProjectInfo
      }
    })
  $InstallShieldLauncherRequirement = if (Get-Command -Name Get-MsiInstallShieldLauncherRequirement -ErrorAction Ignore) {
    Invoke-MsiOptionalCommand -Name 'Get-MsiInstallShieldLauncherRequirement' -Arguments @{
      ProjectTypeInfo = $InstallShieldProjectInfo
      ScriptActions   = $InstallShieldScriptActions
    }
  } else {
    $null
  }
  # Basic MSI and InstallScript MSI can both carry compiled InstallScript
  # actions. Recover Binary.ISSetup.dll once while the database is open and
  # replace opaque fN targets with their IsConfig.ini function names.
  $InstallShieldScriptInfo = & $InspectScript $StaticTableInfo $InstallShieldScriptActions
  if ($InstallShieldScriptInfo) {
    $InstallShieldScriptActions = [object[]]$InstallShieldScriptInfo.Actions
  }
  $ChromiumEnterpriseInfo = & $InspectChromium $StaticTableInfo
  $ElevationInfo = Get-MsiElevationInfoFromStaticTableInfo -StaticTableInfo $StaticTableInfo -ChromiumEnterpriseInfo $ChromiumEnterpriseInfo
  $InstallerBuilderVersionInfo = Get-MsiInstallerBuilderVersionInfo -StaticTableInfo $StaticTableInfo -InstallerBuilder $AppsAndFeaturesInfo.InstallerBuilder

  $MsiScope = $Properties['ALLUSERS'] -ceq '1' ? 'machine' : $null
  $MsiWritesArp = [bool]$AppsAndFeaturesInfo.WritesAppsAndFeaturesEntry
  $MsiUnresolved = [Collections.Generic.List[string]]::new()
  $MsiExtraDiagnostics = [Collections.Generic.List[object]]::new()
  if ($AppsAndFeaturesInfo.HasAmbiguousCustomArp) {
    $MsiUnresolved.Add('AppsAndFeaturesEntries')
    $MsiExtraDiagnostics.Add((New-InstallerDiagnostic -Id 'WindowsInstaller.ARP.AmbiguousCustomEntries' -Source 'Windows Installer' -Message 'Multiple visible custom Uninstall registry entries were found alongside a hidden native MSI entry; ARP ownership remains ambiguous.' -Kind Ambiguous -Areas Metadata -AffectedFields @('ProductCode', 'AppsAndFeaturesEntries')))
  }
  $MsiArpProfile = if ($AppsAndFeaturesInfo.HasAmbiguousCustomArp) {
    New-InstallerArpProfile -State 'Unknown' -IdentityMode 'Unknown' -OwnerKind 'Unknown' -Source 'Windows Installer' -UnresolvedFields @('ProductCode', 'AppsAndFeaturesEntries')
  } elseif ($MsiWritesArp) {
    $MsiArpEntry = New-InstallerArpEntry `
      -ProductCode $AppsAndFeaturesInfo.AppsAndFeaturesProductCode `
      -NativeProductCode $Properties['ProductCode'] `
      -UpgradeCode ($AppsAndFeaturesInfo.AppsAndFeaturesWindowsInstaller ? $Properties['UpgradeCode'] : $null) `
      -DisplayName $AppsAndFeaturesInfo.VisibleDisplayName `
      -DisplayVersion $AppsAndFeaturesInfo.VisibleDisplayVersion `
      -DisplayVersionSource $AppsAndFeaturesInfo.VisibleDisplayVersionSource `
      -Publisher $AppsAndFeaturesInfo.VisiblePublisher `
      -InstallerType $AppsAndFeaturesInfo.AppsAndFeaturesInstallerType `
      -Hive $AppsAndFeaturesInfo.VisibleHive `
      -RegistryView $AppsAndFeaturesInfo.VisibleRegistryView `
      -Scope $MsiScope
    New-InstallerArpProfile -State 'Present' -IdentityMode 'Single' -OwnerKind 'Product' -Source 'Windows Installer' -Entries @($MsiArpEntry)
  } else {
    New-InstallerArpProfile -State 'Hidden' -IdentityMode 'Unknown' -OwnerKind 'Unknown' -Source 'Windows Installer'
  }

  [pscustomobject][ordered]@{
    Path                                = [string]::IsNullOrEmpty($Path) ? $null : $Path
    InstallerType                       = $AppsAndFeaturesInfo.InstallerType
    ProductCode                         = $Properties['ProductCode']
    UpgradeCode                         = $Properties['UpgradeCode']
    DisplayName                         = $AppsAndFeaturesInfo.VisibleDisplayName ?? $Properties['ProductName']
    DisplayVersion                      = $AppsAndFeaturesInfo.VisibleDisplayVersion ?? $Properties['ProductVersion']
    Publisher                           = $AppsAndFeaturesInfo.VisiblePublisher ?? $Properties['Manufacturer']
    Scope                               = $MsiScope
    DefaultInstallLocation              = $null
    WritesAppsAndFeaturesEntry          = $MsiWritesArp
    AppsAndFeaturesProductCode          = $AppsAndFeaturesInfo.AppsAndFeaturesProductCode
    AppsAndFeaturesInstallerType        = $AppsAndFeaturesInfo.AppsAndFeaturesInstallerType
    Diagnostics                         = @(
      Merge-InstallerDiagnostics -Diagnostic @(
        $ElevationInfo.Diagnostics
        if ($InstallShieldLauncherRequirement) { $InstallShieldLauncherRequirement.Diagnostics }
        if ($InstallShieldScriptInfo) { $InstallShieldScriptInfo.Diagnostics }
        $MsiExtraDiagnostics.ToArray()
      )
    )
    UnresolvedFields                    = [string[]]@($MsiUnresolved.ToArray())
    ArpProfile                          = $MsiArpProfile

    AllUsers                            = $Properties['ALLUSERS']
    InstallerBuilder                    = $AppsAndFeaturesInfo.InstallerBuilder
    InstallerBuilderSource              = $AppsAndFeaturesInfo.InstallerBuilderSource
    InstallerBuilderVersion             = $InstallerBuilderVersionInfo.Version
    InstallerBuilderVersionSource       = $InstallerBuilderVersionInfo.Source
    SummaryCreatingApplication          = [string]$StaticTableInfo.SummaryInfo.CreatingApp
    SummaryComments                     = [string]$StaticTableInfo.SummaryInfo.Comments
    InstallShieldProjectType            = $InstallShieldProjectInfo.ProjectType
    InstallShieldProjectTypeEvidence    = $InstallShieldProjectInfo
    InstallShieldLauncherRequirement    = $InstallShieldLauncherRequirement
    SummaryWordCount                    = $ElevationInfo.SummaryWordCount
    AllowsInstallWithoutElevation       = $ElevationInfo.AllowsInstallWithoutElevation
    ElevationRequirement                = $ElevationInfo.ElevationRequirement
    ElevationRequirementEvidence        = [object[]]$ElevationInfo.Evidence
    ChromiumEnterpriseMsiInfo           = $ChromiumEnterpriseInfo
    HasInstallScript                    = [bool]($InstallShieldScriptInfo -and $InstallShieldScriptInfo.HasCompiledScript)
    InstallShieldScriptInfo             = $InstallShieldScriptInfo
    InstallShieldScriptActions          = [object[]]@($InstallShieldScriptActions)
    MsiSequenceRows                     = [object[]]@($StaticTableInfo.SequenceRows)
    InstallShieldPrerequisiteReferences = [object[]]@($StaticTableInfo.InstallShieldPrerequisiteRows)
    InstallShieldFeaturePrerequisites   = [object[]]@($StaticTableInfo.InstallShieldFeaturePrerequisiteRows)
    InstallLocationProperty             = $InstallLocationInfo.Property
    InstallLocationSwitch               = $InstallLocationInfo.Switch
    InstallLocationSource               = $InstallLocationInfo.Source
    AppsAndFeaturesWindowsInstaller     = $AppsAndFeaturesInfo.AppsAndFeaturesWindowsInstaller
    HasCustomAppsAndFeaturesEntry       = $AppsAndFeaturesInfo.HasCustomAppsAndFeaturesEntry
    HidesMsiAppsAndFeaturesEntry        = $AppsAndFeaturesInfo.HidesMsiAppsAndFeaturesEntry
    Template                            = $ArchitectureInfo.Template
    PackageArchitecture                 = Convert-MsiTemplatePlatformToPackageArchitecture -Template $ArchitectureInfo.Template
    SupportedArchitectures              = $ArchitectureInfo.SupportedArchitectures
    UnsupportedArchitectures            = $ArchitectureInfo.UnsupportedArchitectures
    Protocols                           = $AssociationInfo.Protocols
    FileExtensions                      = $AssociationInfo.FileExtensions
    RegistryAssociationInfo             = $AssociationInfo
    AppsAndFeaturesEntries              = $AppsAndFeaturesInfo
  }
}

Export-ModuleMember -Function 'Get-MsiAssociationInfoFromStaticTableInfo', 'Convert-MsiTemplatePlatformToSupportedArchitecture', 'Convert-MsiTemplatePlatformToPackageArchitecture', 'Resolve-MsiConditionExpression', 'Test-MsiArchitectureCondition', 'Get-MsiArchitectureInfoFromStaticTableInfo', 'Get-MsiElevationInfoFromStaticTableInfo', 'Get-MsiBuilderEvidenceFromStaticTableInfo', 'Get-MsiBuilderFromStaticTableInfo', 'Get-MsiInstallerBuilderVersionInfo', 'Get-MsiInstallLocationInfoFromStaticTableInfo', 'Get-MsiAppsAndFeaturesInfoFromStaticTableInfo', 'Get-MsiInspectionFromStaticSnapshot'

