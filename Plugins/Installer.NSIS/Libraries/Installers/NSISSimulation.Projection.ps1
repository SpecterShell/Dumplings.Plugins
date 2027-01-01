# SPDX-License-Identifier: GPL-3.0-or-later

function ConvertTo-NSISManifestPath {
  <#
  .SYNOPSIS
    Convert a symbolic NSIS target path to the WinGet environment-variable form
  .DESCRIPTION
    NSIS simulation uses target tokens rather than directories from the parser
    host. This function normalizes equivalent NSIS spellings to WinGet tokens.
  .PARAMETER Path
    The resolved path to convert
  #>
  [OutputType([string])]
  param (
    [Parameter(HelpMessage = 'The resolved path to convert')]
    [AllowNull()]
    [string]$Path
  )

  if ([string]::IsNullOrWhiteSpace($Path)) { return $Path }

  # Longest aliases go first so Common Files wins over Program Files.
  $Mappings = @(
    @('$COMMONFILES32', '%ProgramFiles(x86)%\Common Files'),
    @('$COMMONFILES64', '%ProgramFiles%\Common Files'),
    @('$PROGRAMFILES32', '%ProgramFiles(x86)%'),
    @('$PROGRAMFILES64', '%ProgramFiles%'),
    @('$PROGRAMFILES', '%ProgramFiles%'),
    @('$LOCALAPPDATA', '%LocalAppData%'),
    @('$APPDATA', '%AppData%'),
    @('$PROGRAMDATA', '%ProgramData%'),
    @('$PROFILE', '%UserProfile%'),
    @('$WINDIR', '%SystemRoot%'),
    @('$SYSDIR', '%SystemRoot%\System32')
  ) | Sort-Object -Property { - $_[0].Length } -Stable

  foreach ($Mapping in $Mappings) {
    $Prefix = $Mapping[0]
    if ($Path.Equals($Prefix, [System.StringComparison]::OrdinalIgnoreCase)) { return $Mapping[1] }
    if ($Path.StartsWith("$Prefix\", [System.StringComparison]::OrdinalIgnoreCase)) {
      return $Mapping[1] + $Path.Substring($Prefix.Length)
    }
  }
  return $Path
}

function Get-NSISLanguageLocaleName {
  <#
  .SYNOPSIS
    Convert an NSIS Windows language identifier to a BCP47 culture name
  .PARAMETER LanguageId
    The unsigned Windows language identifier stored in the NSIS language record
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The Windows language identifier')]
    [uint16]$LanguageId
  )

  try {
    return [System.Globalization.CultureInfo]::GetCultureInfo([int]$LanguageId).Name
  } catch {
    # Custom or obsolete LANGIDs remain useful numeric evidence even when .NET
    # cannot map them to a current BCP47 culture name.
    return $null
  }
}

function Get-NSISAppsAndFeaturesEntryInfo {
  <#
  .SYNOPSIS
    Resolve visible uninstall registry identities across every compiled NSIS language
  .DESCRIPTION
    NSIS language strings are selected at runtime. This function reevaluates only
    explicit EW_WRITEREG commands for each compiled language table; it does not
    probe arbitrary strings or execute the installer. The simulation's primary
    scalar metadata remains unchanged for compatibility.
  .PARAMETER State
    The mutable NSIS execution state after direct or simulated registry discovery
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The mutable NSIS execution state')]
    [pscustomobject]$State
  )

  $LanguageTables = if ($State.PSObject.Properties.Name -contains 'LanguageTables') {
    @($State.LanguageTables)
  } elseif ($State.LanguageTable) {
    @($State.LanguageTable)
  } else {
    @()
  }
  if ($LanguageTables.Count -eq 0) {
    # Installers without a language block still need one pass for literal ARP writes.
    $LanguageTables = @([pscustomobject]@{
        LanguageId = [uint16]$Script:NSIS_DEFAULT_LANGUAGE; DialogOffset = [uint32]0
        RightToLeft = $false; StringOffsets = [int[]]@()
      })
  }

  $TargetArchitectureProperty = $State.PSObject.Properties['TargetArchitecture']
  $HasTargetArchitecture = $null -ne $TargetArchitectureProperty -and
  -not [string]::IsNullOrWhiteSpace([string]$TargetArchitectureProperty.Value)
  $TargetScopeProperty = $State.PSObject.Properties['TargetScope']
  $HasTargetScope = $null -ne $TargetScopeProperty -and
  -not [string]::IsNullOrWhiteSpace([string]$TargetScopeProperty.Value)
  $AllowedRegistryIdentities = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
  if ($HasTargetArchitecture -and $State.PSObject.Properties.Name -contains 'RegistryWrites') {
    foreach ($RegistryWrite in @($State.RegistryWrites)) {
      if ($RegistryWrite.IsUninstallKey) {
        $null = $AllowedRegistryIdentities.Add("$($RegistryWrite.Root)`0$($RegistryWrite.Key)")
      }
    }
  }

  $Evidence = [System.Collections.Generic.List[object]]::new()
  if ($HasTargetScope -and $State.PSObject.Properties.Name -contains 'RegistryWrites') {
    $EntriesByRegistryKey = [ordered]@{}

    # A selected MultiUser branch has already resolved temporary variables and
    # SHCTX. Preserve only the uninstall writes reached by that branch instead
    # of re-reading every compiled EW_WRITEREG instruction from both scopes.
    foreach ($Write in @($State.RegistryWrites)) {
      if (-not $Write.IsUninstallKey) { continue }
      $ResolvedScope = if ($Write.Root -eq 'HKLM') { 'machine' } elseif ($Write.Root -eq 'HKCU') { 'user' } else { $null }
      if ($ResolvedScope -ne $TargetScopeProperty.Value) { continue }

      $RegistryIdentity = "$($Write.Root)`0$($Write.Key)"
      if (-not $EntriesByRegistryKey.Contains($RegistryIdentity)) {
        $EntriesByRegistryKey[$RegistryIdentity] = [pscustomobject]@{
          Root   = $Write.Root
          Key    = $Write.Key
          Scope  = $ResolvedScope
          Values = [ordered]@{}
        }
      }
      $EntriesByRegistryKey[$RegistryIdentity].Values[$Write.Name] = $Write.Value
    }

    $SelectedLanguageTable = if ($State.LanguageTable) {
      $State.LanguageTable
    } else {
      $LanguageTables | Select-Object -First 1
    }
    foreach ($RegistryEntry in $EntriesByRegistryKey.Values) {
      $Values = $RegistryEntry.Values
      if ([string]::IsNullOrWhiteSpace([string]$Values['DisplayName']) -and
        [string]::IsNullOrWhiteSpace([string]$Values['DisplayVersion']) -and
        [string]::IsNullOrWhiteSpace([string]$Values['Publisher'])) { continue }

      $SystemComponent = [string]$Values['SystemComponent']
      $IsSystemComponentHidden = $SystemComponent.Trim() -match '^(?i:#?0x0*[1-9a-f][0-9a-f]*|#?[1-9][0-9]*)$'
      $Evidence.Add([pscustomobject][ordered]@{
          LanguageId      = [uint16]$SelectedLanguageTable.LanguageId
          Locale          = Get-NSISLanguageLocaleName -LanguageId $SelectedLanguageTable.LanguageId
          RegistryRoot    = $RegistryEntry.Root
          RegistryKey     = $RegistryEntry.Key
          Scope           = $RegistryEntry.Scope
          ProductCode     = $RegistryEntry.Key.Substring($RegistryEntry.Key.LastIndexOf('\') + 1)
          DisplayName     = $Values['DisplayName']
          DisplayVersion  = $Values['DisplayVersion']
          Publisher       = $Values['Publisher']
          InstallerType   = 'nullsoft'
          SystemComponent = $SystemComponent
          IsVisible       = -not $IsSystemComponentHidden
        })
    }
  }

  $HadLanguageTableProperty = $State.PSObject.Properties.Name -contains 'LanguageTable'
  $OriginalLanguageTable = if ($HadLanguageTableProperty) { $State.LanguageTable } else { $null }
  if (-not $HadLanguageTableProperty) {
    $State | Add-Member -NotePropertyName LanguageTable -NotePropertyValue $null
  }
  $HadLanguageVariable = $State.Variables.ContainsKey($Script:NSIS_PREDEFINED_VAR_LANGUAGE)
  $OriginalLanguageVariable = if ($HadLanguageVariable) { $State.Variables[$Script:NSIS_PREDEFINED_VAR_LANGUAGE] } else { $null }
  $LanguageTablesToScan = if ($HasTargetScope) { @() } else { $LanguageTables }
  $Table = Get-NSISStateCommandTable -State $State
  $WriteRegIndices = if ($LanguageTablesToScan.Count -gt 0) {
    $Table.FindIndicesByOpcode($Script:NSIS_OPCODE_WRITE_REG)
  } else {
    [int[]]@()
  }
  try {
    # Untargeted analysis evaluates every language table. A
    # targeted scope uses reached writes above because rescanning source entries
    # would lose runtime-computed key suffixes such as " (current user)".
    foreach ($LanguageTable in $LanguageTablesToScan) {
      $EntriesByRegistryKey = [ordered]@{}

      # Re-resolve only source-backed registry commands. This catches $(LangString)
      # values while retaining the exact uninstall key, hive, and registry type.
      $LangWrites = [Dumplings.InstallerParsers.NSIS.NsisVm]::EvaluateWriteRegEntriesForLanguage(
        $State,
        $Table,
        $WriteRegIndices,
        [int]$LanguageTable.LanguageId,
        [int[]]$LanguageTable.StringOffsets
      )
      foreach ($Write in $LangWrites) {

        $RegistryIdentity = "$($Write.Root)`0$($Write.Key)"
        if ($HasTargetArchitecture -and $AllowedRegistryIdentities.Count -gt 0 -and
          -not $AllowedRegistryIdentities.Contains($RegistryIdentity)) { continue }
        if (-not $EntriesByRegistryKey.Contains($RegistryIdentity)) {
          $EntriesByRegistryKey[$RegistryIdentity] = [pscustomobject]@{
            Root   = $Write.Root
            Key    = $Write.Key
            Values = [ordered]@{}
          }
        }
        $EntriesByRegistryKey[$RegistryIdentity].Values[$Write.Name] = $Write.Value
      }

      foreach ($RegistryEntry in $EntriesByRegistryKey.Values) {
        $Values = $RegistryEntry.Values
        $SystemComponent = [string]$Values['SystemComponent']
        $IsVisible = -not ($SystemComponent.Trim() -match '^(?i:#?0x0*[1-9a-f][0-9a-f]*|#?[1-9][0-9]*)$')
        $ProductCode = $RegistryEntry.Key.Substring($RegistryEntry.Key.LastIndexOf('\') + 1)
        $Scope = if ($RegistryEntry.Root -eq 'HKLM') { 'machine' } elseif ($RegistryEntry.Root -eq 'HKCU') { 'user' } else { $null }

        # Omit empty registry shells that do not establish an ARP identity.
        if ([string]::IsNullOrWhiteSpace([string]$Values['DisplayName']) -and
          [string]::IsNullOrWhiteSpace([string]$Values['DisplayVersion']) -and
          [string]::IsNullOrWhiteSpace([string]$Values['Publisher'])) { continue }

        $Evidence.Add([pscustomobject][ordered]@{
            LanguageId      = [uint16]$LanguageTable.LanguageId
            Locale          = Get-NSISLanguageLocaleName -LanguageId $LanguageTable.LanguageId
            RegistryRoot    = $RegistryEntry.Root
            RegistryKey     = $RegistryEntry.Key
            Scope           = $Scope
            ProductCode     = $ProductCode
            DisplayName     = $Values['DisplayName']
            DisplayVersion  = $Values['DisplayVersion']
            Publisher       = $Values['Publisher']
            InstallerType   = 'nullsoft'
            SystemComponent = $SystemComponent
            IsVisible       = $IsVisible
          })
      }
    }
  } finally {
    if ($HadLanguageTableProperty) {
      $State.LanguageTable = $OriginalLanguageTable
    } else {
      $State.PSObject.Properties.Remove('LanguageTable')
    }
    if ($HadLanguageVariable) {
      $State.Variables[$Script:NSIS_PREDEFINED_VAR_LANGUAGE] = $OriginalLanguageVariable
    } else {
      $null = $State.Variables.Remove($Script:NSIS_PREDEFINED_VAR_LANGUAGE)
    }
  }

  $ManifestEntries = [System.Collections.Generic.List[object]]::new()
  $SeenManifestEntries = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
  foreach ($Entry in $Evidence) {
    if (-not $Entry.IsVisible) { continue }
    $Identity = "$($Entry.ProductCode)`0$($Entry.DisplayName)`0$($Entry.DisplayVersion)`0$($Entry.Publisher)`0$($Entry.InstallerType)"
    if (-not $SeenManifestEntries.Add($Identity)) { continue }

    # Keep this projection schema-shaped. Language and registry provenance stay
    # in AppsAndFeaturesEntryEvidence for analyzer display and VM correlation.
    $ManifestEntry = [ordered]@{}
    foreach ($Name in @('DisplayName', 'DisplayVersion', 'Publisher', 'ProductCode', 'InstallerType')) {
      if (-not [string]::IsNullOrWhiteSpace([string]$Entry.$Name)) { $ManifestEntry[$Name] = $Entry.$Name }
    }
    $ManifestEntries.Add([pscustomobject]$ManifestEntry)
  }

  $LocalizedRegistryKeys = [System.Collections.Generic.List[string]]::new()
  foreach ($Group in @($Evidence | Where-Object IsVisible | Group-Object { "$($_.RegistryRoot)`0$($_.RegistryKey)" })) {
    $Identities = @($Group.Group | ForEach-Object { "$($_.DisplayName)`0$($_.Publisher)" } | Select-Object -Unique)
    if ($Identities.Count -gt 1) { $LocalizedRegistryKeys.Add($Group.Name) }
  }

  $InformationMessages = [System.Collections.Generic.List[string]]::new()
  if ($LocalizedRegistryKeys.Count -gt 0) {
    $Locales = @($Evidence | Where-Object IsVisible | ForEach-Object { $_.Locale ?? "LANGID-$($_.LanguageId)" } | Select-Object -Unique)
    $InformationMessages.Add("NSIS uninstall DisplayName or Publisher varies by installer language ($($Locales -join ', ')); AppsAndFeaturesEntries contains $($ManifestEntries.Count) distinct visible ARP identities. Preserve the applicable localized identities and validate installed-language behavior in a VM when authoring the manifest.")
  }

  return [pscustomobject][ordered]@{
    AppsAndFeaturesEntries       = $ManifestEntries.ToArray()
    AppsAndFeaturesEntryEvidence = $Evidence.ToArray()
    Diagnostics                  = @(ConvertTo-InstallerDiagnostic -InputObject @([object[]]$InformationMessages.ToArray()) -Source 'NSISSimulation' -Kind Information -Areas Metadata)
    HasLocalizedEntries          = $LocalizedRegistryKeys.Count -gt 0
  }
}

function Repair-NSISIncompleteInstallMetadata {
  <#
  .SYNOPSIS
    Recover an incomplete install path without replaying registry writes
  .DESCRIPTION
    Custom directory pages can initialize INSTDIR only after UI interaction. If
    static simulation observes an incomplete path, prefer an unambiguous full
    StrCpy to INSTDIR and use the already observed uninstall identity to bound
    repair. Compiled paths corroborated by an observed uninstall payload are
    scalar hints, not simulated registry writes.
  .PARAMETER State
    The mutable NSIS execution state and metadata to repair
  #>
  [OutputType([void])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The mutable NSIS execution state')]
    [pscustomobject]$State
  )

  $ObservedInstallRoot = Get-NSISVariableValue -State $State -Index $Script:NSIS_PREDEFINED_VAR_INSTDIR
  if ([string]::IsNullOrWhiteSpace($ObservedInstallRoot)) { $ObservedInstallRoot = [string]$State.Metadata.DefaultInstallLocation }
  $ObservedInstallRoot = $ObservedInstallRoot.Replace('/', '\').TrimEnd('\')
  $IsRootRelative = $ObservedInstallRoot -match '^\\(?!\\)'
  $IsTemporaryRoot = $ObservedInstallRoot -match '^(?i:\$TEMP|%TEMP%)\\'
  if (-not ($IsRootRelative -or $IsTemporaryRoot) -or $ObservedInstallRoot -match '(?:^|\\)\.{1,2}(?:\\|$)') { return }
  if (-not $State.PSObject.Properties['RegistryWrites'] -or -not $State.PSObject.Properties['Registry']) { return }

  # Require one surviving uninstall identity, not a registry-looking opcode or
  # a conditional write from another path. Unresolved SHCTX cannot select a hive.
  $UninstallEntries = @{}
  foreach ($Write in $State.RegistryWrites) {
    if (-not $Write.IsUninstallKey -or $Write.Root -notin 'HKLM', 'HKCU' -or $Write.Conditional) { continue }
    if ($State.Metadata.ProductCode -and $Write.Key.Substring($Write.Key.LastIndexOf('\') + 1) -ine $State.Metadata.ProductCode) { continue }
    $Hive = $State.Registry[$Write.Root]
    if ($null -eq $Hive) { continue }
    $Values = $Hive[$Write.Key]
    if ($null -eq $Values -or -not $Values.Contains($Write.Name) -or $Values[$Write.Name] -cne $Write.Value) { continue }
    $UninstallEntries["$($Write.Root)`0$($Write.Key)"] = $Write
  }
  if ($UninstallEntries.Count -ne 1) { return }
  $UninstallEntry = @($UninstallEntries.Values)[0]
  $EffectiveScope = $UninstallEntry.Root -eq 'HKLM' ? 'machine' : 'user'
  if ($State.Metadata.Scope -in 'machine', 'user' -and $State.Metadata.Scope -ne $EffectiveScope) { return }
  if ($State.PSObject.Properties['TargetScope'] -and $State.TargetScope -and $State.TargetScope -ne $EffectiveScope) { return }
  if ($IsTemporaryRoot -and $EffectiveScope -ne 'machine') { return }

  $InstallSuffix = $IsRootRelative ? $ObservedInstallRoot.Substring(1) : $ObservedInstallRoot.Substring($ObservedInstallRoot.LastIndexOf('\') + 1)
  $SuffixPath = '\' + $InstallSuffix
  $KnownRoots = if ($EffectiveScope -eq 'machine') {
    '$PROGRAMFILES', '$PROGRAMFILES32', '$PROGRAMFILES64', '%ProgramFiles%', '%ProgramFiles(x86)%'
  } else {
    '$LOCALAPPDATA', '$APPDATA', '%LocalAppData%', '%AppData%'
  }
  $DirectInstallDirectoryCandidates = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
  $SuffixCandidates = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

  $Table = Get-NSISStateCommandTable -State $State
  foreach ($EntryIndex in $Table.FindIndicesByOpcode($Script:NSIS_OPCODE_ASSIGN_VAR)) {
    $Entry = $Table.GetEntryObject($EntryIndex)
    if ($Entry.Values[3] -ne 0 -or $Entry.Values[4] -ne 0) { continue }
    $Candidate = ([string](Get-NSISString -State $State -RelativeOffset $Entry.Values[2])).Replace('/', '\')
    if (($Candidate -split '\\', 2)[0] -notin $KnownRoots -or $Candidate -match '(?:^|\\)\.{1,2}(?:\\|$)') { continue }
    if (@(Get-NSISStringVariableIndex -State $State -RelativeOffset $Entry.Values[2]).Count) { continue }

    $Root = $Candidate.TrimEnd('\')
    $HasSuffix = $Root.EndsWith($SuffixPath, [StringComparison]::OrdinalIgnoreCase)
    if ([Math]::Abs($Entry.Values[1]) -eq $Script:NSIS_PREDEFINED_VAR_INSTDIR) {
      if ($HasSuffix) { $null = $DirectInstallDirectoryCandidates.Add($Root) }
      # A trailing separator identifies a directory prefix. An unrelated
      # complete assignment is not a prefix and makes recovery ambiguous.
      elseif ($Root.Length -lt $Candidate.Length) { $null = $DirectInstallDirectoryCandidates.Add("$Root\$InstallSuffix") }
      else { return }
    } elseif ($HasSuffix) { $null = $SuffixCandidates.Add($Root) }
  }

  # Multiple explicit roots represent conditional behavior and must remain
  # unresolved until the caller supplies scope/architecture or VM evidence.
  $Candidates = if ($DirectInstallDirectoryCandidates.Count -gt 0) { $DirectInstallDirectoryCandidates } else { $SuffixCandidates }
  if ($Candidates.Count -ne 1) { return }
  $InstallRoot = @($Candidates)[0]

  $RebasePath = {
    param ([string]$Value)
    $Offset = $Value.StartsWith('"', [StringComparison]::Ordinal) ? 1 : 0
    $Path = $Value.Substring($Offset).Replace('/', '\')
    if (-not $Path.Equals($ObservedInstallRoot, [StringComparison]::OrdinalIgnoreCase) -and
      -not $Path.StartsWith("$ObservedInstallRoot\", [StringComparison]::OrdinalIgnoreCase) -and
      -not ($Offset -and $Path.StartsWith(($ObservedInstallRoot + '"'), [StringComparison]::OrdinalIgnoreCase))) { return }
    if ($Path -match '(?:^|\\)\.{1,2}(?:\\|"|$)') { return }
    $Value.Substring(0, $Offset) + $InstallRoot + $Value.Substring($Offset + $ObservedInstallRoot.Length)
  }
  $MetadataFields = @{ InstallLocation = 'DefaultInstallLocation'; UninstallString = 'UninstallString'; QuietUninstallString = 'QuietUninstallString'; DisplayIcon = 'DisplayIcon' }
  $Values = $State.Registry[$UninstallEntry.Root][$UninstallEntry.Key]
  $ObservedNames = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $Replacements = @{}
  foreach ($Write in $State.RegistryWrites) {
    if (-not $Write.IsUninstallKey -or $Write.Root -ine $UninstallEntry.Root -or $Write.Key -ine $UninstallEntry.Key -or
      -not $MetadataFields.ContainsKey($Write.Name)) { continue }
    $null = $ObservedNames.Add($Write.Name)
    $OldValue = [string]$Write.Value
    if ($Write.Conditional -or -not $Values.Contains($Write.Name) -or $Values[$Write.Name] -cne $OldValue) { continue }
    $Repaired = & $RebasePath $OldValue
    if (-not $Repaired) { continue }
    $Replacements[$Write.Name] = $Write.Value = $Repaired
  }
  foreach ($Name in $Replacements.Keys) {
    $OldValue = $Values[$Name]
    $Values[$Name] = $Repaired = $Replacements[$Name]
    if ($State.Metadata.RegistryValues[$Name] -ceq $OldValue) { $State.Metadata.RegistryValues[$Name] = $Repaired }
    $Field = $MetadataFields[$Name]
    if ($Name -eq 'InstallLocation') {
      $OldValue = $OldValue.Trim('"')
      $Repaired = $Repaired.Trim('"')
    }
    if ($State.Metadata[$Field] -ceq $OldValue) { $State.Metadata[$Field] = $Repaired }
  }
  if (([string]$State.Metadata.DefaultInstallLocation).Replace('/', '\').TrimEnd('\') -ieq $ObservedInstallRoot) {
    $State.Metadata.DefaultInstallLocation = $InstallRoot
  }

  # A lexical path is only a scalar hint: require an existing identity, one
  # consistent value per field, and a recorded uninstaller under InstallLocation.
  # Do not add a registry field or alter the live variables used by later projections.
  if ($State.Metadata.UninstallString -or $ObservedNames.Contains('UninstallString') -or $Values.Contains('UninstallString') -or
    -not ($Values['DisplayName'] -or $Values['DisplayVersion'] -or $Values['Publisher']) -or -not $State.Files) { return }
  $Hints = @{}
  foreach ($EntryIndex in $Table.FindIndicesByOpcode($Script:NSIS_OPCODE_WRITE_REG)) {
    $Entry = $Table.GetEntryObject($EntryIndex)
    $Write = Get-NSISRegistryWriteFromEntry -State $State -Entry $Entry
    if (-not $Write.IsUninstallKey -or $Write.Root -ine $UninstallEntry.Root -or $Write.Key -ine $UninstallEntry.Key -or
      -not $MetadataFields.ContainsKey($Write.Name)) { continue }
    if (-not $Hints.ContainsKey($Write.Name)) { $Hints[$Write.Name] = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal) }
    $null = $Hints[$Write.Name].Add([string]$Write.Value)
  }
  if (-not $Hints.ContainsKey('InstallLocation') -or $Hints['InstallLocation'].Count -ne 1 -or
    -not $Hints.ContainsKey('UninstallString') -or $Hints['UninstallString'].Count -ne 1) { return }
  $Location = @($Hints['InstallLocation'])[0].Trim('"').Replace('/', '\').TrimEnd('\')
  $Uninstall = @($Hints['UninstallString'])[0]
  $RepairedLocation = & $RebasePath $Location
  $RepairedUninstall = & $RebasePath $Uninstall
  if (-not ($RepairedLocation -and $RepairedUninstall) -or
    $Uninstall -notmatch '^(?:"(?<Exe>[^"\r\n]+\.exe)"|(?<Exe>[^\s"]+\.exe))(?=\s|$)') { return }
  $Executable = $Matches.Exe.Replace('/', '\')
  if (-not $Executable.StartsWith("$Location\", [StringComparison]::OrdinalIgnoreCase) -or
    -not ($State.Files.Contains($Executable) -or $State.Files.Contains($Executable.TrimStart('\')))) { return }
  if ($State.Metadata.DefaultInstallLocation -ine $InstallRoot -and $State.Metadata.DefaultInstallLocation -ine $RepairedLocation) { return }

  $State.Metadata.UninstallString = $RepairedUninstall
  if (-not $ObservedNames.Contains('InstallLocation') -and -not $Values.Contains('InstallLocation')) {
    $State.Metadata.DefaultInstallLocation = $RepairedLocation
  }
  if (-not $State.Metadata.DisplayIcon -and -not $ObservedNames.Contains('DisplayIcon') -and -not $Values.Contains('DisplayIcon') -and
    $Hints.ContainsKey('DisplayIcon') -and $Hints['DisplayIcon'].Count -eq 1) {
    $Icon = & $RebasePath (@($Hints['DisplayIcon'])[0])
    if ($Icon) { $State.Metadata.DisplayIcon = $Icon }
  }
}

function Get-NSISPortableLauncherInfo {
  <#
  .SYNOPSIS
    Detect a source-backed NSIS portable-launcher layout
  .DESCRIPTION
    electron-builder's portable.nsi template sets three PORTABLE_EXECUTABLE_*
    environment variables before executing the unpacked application from a
    temporary directory. Requiring that complete marker set, temporary payload
    execution, and no visible uninstall write avoids classifying ordinary NSIS
    bootstrappers as portable merely because they also unpack into TEMP.
  .PARAMETER State
    The completed NSIS simulation state containing strings, files, execution,
    and Apps & Features evidence
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The completed NSIS simulation state')]
    [pscustomobject]$State
  )

  $RequiredMarkers = [string[]]@(
    'PORTABLE_EXECUTABLE_DIR'
    'PORTABLE_EXECUTABLE_FILE'
    'PORTABLE_EXECUTABLE_APP_FILENAME'
  )
  $PresentMarkers = [System.Collections.Generic.List[string]]::new()
  $MarkerEncoding = if ($State.VersionInfo.Unicode) { [System.Text.Encoding]::Unicode } else { [System.Text.Encoding]::ASCII }
  foreach ($Marker in $RequiredMarkers) {
    # Search the bounded decoded strings block directly. Materializing every
    # string solely for three exact markers is slower and allocates many
    # short-lived PowerShell objects on large generated installers.
    $Pattern = $MarkerEncoding.GetBytes($Marker)
    if (@(Find-BinaryPattern -Bytes $State.StringsBlock -Pattern $Pattern -Maximum 1).Count -gt 0) {
      $PresentMarkers.Add($Marker)
    }
  }

  # The portable template extracts under $PLUGINSDIR or an optional $TEMP
  # unpack directory, then waits for the application before deleting that tree.
  $TemporaryRoots = [System.Collections.Generic.List[string]]::new()
  foreach ($Root in @(
      '$TEMP'
      '%TEMP%'
      '$PLUGINSDIR'
      (Get-NSISVariableValue -State $State -Index $Script:NSIS_PREDEFINED_VAR_PLUGINSDIR)
    )) {
    if (-not [string]::IsNullOrWhiteSpace($Root) -and -not $TemporaryRoots.Contains($Root)) {
      $TemporaryRoots.Add($Root)
    }
  }
  $TemporaryPayloads = [System.Collections.Generic.List[string]]::new()
  foreach ($Payload in @($State.ExecutedPayloads)) {
    $Command = ([string]$Payload.Command).Trim().TrimStart('"')
    if (@($TemporaryRoots).Where({
          $Command.Equals($_, [System.StringComparison]::OrdinalIgnoreCase) -or
          $Command.StartsWith("$_\", [System.StringComparison]::OrdinalIgnoreCase)
        }, 'First').Count -gt 0) {
      $TemporaryPayloads.Add([string]$Payload.Command)
    }
  }

  $AppPackageFiles = @(
    foreach ($Value in @($State.Files)) {
      if ($Value -match '(?i)(app-(?:32|64|arm64)(?:\.(?:7z|zip))?)') {
        $Matches[1].ToLowerInvariant()
      }
    }
  ) | Select-Object -Unique
  $HasPortableMarkers = $PresentMarkers.Count -eq $RequiredMarkers.Count
  $IsPortable = $HasPortableMarkers -and $TemporaryPayloads.Count -gt 0 -and -not $State.Metadata.WritesAppsAndFeaturesEntry

  $Evidence = [System.Collections.Generic.List[string]]::new()
  foreach ($Marker in $PresentMarkers) { $Evidence.Add("EnvironmentVariable:$Marker") }
  foreach ($AppPackageFile in $AppPackageFiles) { $Evidence.Add("AppPackage:$AppPackageFile") }
  foreach ($Payload in $TemporaryPayloads) { $Evidence.Add("TemporaryExecution:$Payload") }
  if (-not $State.Metadata.WritesAppsAndFeaturesEntry) { $Evidence.Add('NoAppsAndFeaturesEntry') }

  return [pscustomobject][ordered]@{
    IsPortable                = $IsPortable
    Family                    = if ($HasPortableMarkers) { 'electron-builder' } else { $null }
    EnvironmentVariables      = [string[]]$PresentMarkers.ToArray()
    AppPackageFiles           = [string[]]@($AppPackageFiles)
    TemporaryExecutedPayloads = [string[]]$TemporaryPayloads.ToArray()
    Evidence                  = [string[]]$Evidence.ToArray()
  }
}

function Test-NSISStringBlockLiteral {
  <#
  .SYNOPSIS
    Test whether the decoded NSIS string block contains one exact template marker
  .PARAMETER State
    The mutable NSIS execution state containing the decoded strings block
  .PARAMETER Value
    The case-sensitive literal emitted by the installer template
  #>
  [OutputType([bool])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The mutable NSIS execution state')]
    [pscustomobject]$State,

    [Parameter(Mandatory, HelpMessage = 'The exact template marker to locate')]
    [string]$Value
  )

  # Search bytes directly instead of materializing every decoded string merely
  # to identify a few compiler-generated markers on large installers.
  $Encoding = if ($State.VersionInfo.Unicode) { [Text.Encoding]::Unicode } else { [Text.Encoding]::Default }
  $Pattern = $Encoding.GetBytes($Value)
  return @(Find-BinaryPattern -Bytes $State.StringsBlock -Pattern $Pattern -Maximum 1).Count -gt 0
}

function Test-NSISExactStringLiteral {
  <#
  .SYNOPSIS
    Test whether the decoded NSIS string block contains one standalone exact string entry
  .PARAMETER State
    The mutable NSIS execution state containing the decoded strings block
  .PARAMETER Value
    The exact standalone case-sensitive string to match (bounded by NUL terminators)
  #>
  [OutputType([bool])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The mutable NSIS execution state')]
    [pscustomobject]$State,

    [Parameter(Mandatory, HelpMessage = 'The exact standalone string to locate')]
    [string]$Value
  )

  $Block = [byte[]]$State.StringsBlock
  if ($null -eq $Block -or $Block.Length -eq 0) { return $false }
  $IsUnicode = [bool]$State.VersionInfo.Unicode
  $Encoding = if ($IsUnicode) { [Text.Encoding]::Unicode } else { [Text.Encoding]::Default }
  $Step = if ($IsUnicode) { 2 } else { 1 }
  $Pattern = $Encoding.GetBytes($Value)
  if ($Pattern.Length -eq 0) { return $false }

  # Check exact entry starting at byte offset 0 (<Value>\0).
  if ($Block.Length -ge ($Pattern.Length + $Step)) {
    $StartMatches = $true
    for ($i = 0; $i -lt $Pattern.Length; $i++) {
      if ($Block[$i] -ne $Pattern[$i]) { $StartMatches = $false; break }
    }
    if ($StartMatches) {
      $EndNull = if ($IsUnicode) { $Block[$Pattern.Length] -eq 0 -and $Block[$Pattern.Length + 1] -eq 0 } else { $Block[$Pattern.Length] -eq 0 }
      if ($EndNull) { return $true }
    }
  }

  # Search directly for the NUL-bounded standalone string (\0<Value>\0) with
  # character-width alignment so arbitrary numbers of prefixed decoys (e.g.
  # /AllUsers) cannot exhaust Find-BinaryPattern's match cap.
  $Bounded = [byte[]]::new($Pattern.Length + (2 * $Step))
  [Array]::Copy($Pattern, 0, $Bounded, $Step, $Pattern.Length)
  if ($Block.Length -lt $Bounded.Length) { return $false }
  return @(Find-BinaryPattern -Bytes $Block -Pattern $Bounded -Alignment $Step -Maximum 1).Count -gt 0
}

function Get-NSISTauriInstallerInfo {
  <#
  .SYNOPSIS
    Identify the standard Tauri NSIS template and its compiled install mode
  .DESCRIPTION
    Tauri permits custom NSIS templates, so generic product strings are not
    enough. Detection requires three markers emitted together by Tauri's
    standard template: its native utility plug-in, MainBinaryName registry
    value, and placeholder installation directory. The mode then comes from
    compiled MultiUser setters, the visible ARP scope, and the PE execution
    level rather than a package-name allowlist.
  .PARAMETER State
    The mutable NSIS execution state after scope selectors were discovered
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The mutable NSIS execution state')]
    [pscustomobject]$State
  )

  if (-not $State.PSObject.Properties['TauriTemplateEvidence']) {
    $Markers = [System.Collections.Generic.List[string]]::new()
    foreach ($Marker in @('nsis_tauri_utils.dll', 'MainBinaryName', 'placeholder\')) {
      if (Test-NSISStringBlockLiteral -State $State -Value $Marker) { $Markers.Add($Marker) }
    }

    $IsTauri = $Markers.Count -eq 3
    $CurrentUserProcessMarkers = [System.Collections.Generic.List[string]]::new()
    if ($IsTauri) {
      # Tauri compiles these plug-in calls only for INSTALLMODE=currentUser.
      # They remain decisive when an older/custom launcher omits a recoverable
      # requestedExecutionLevel manifest from the outer PE.
      foreach ($Marker in @('FindProcessCurrentUser', 'KillProcessCurrentUser')) {
        if (Test-NSISStringBlockLiteral -State $State -Value $Marker) { $CurrentUserProcessMarkers.Add($Marker) }
      }
    }
    $RequestedExecutionLevel = if ($IsTauri) { $State.Metadata.RequestedExecutionLevel } else { $null }
    $HasMultiUserModeLiterals = if ($IsTauri) {
      (Test-NSISExactStringLiteral -State $State -Value 'AllUsers') -and
      (Test-NSISExactStringLiteral -State $State -Value 'CurrentUser')
    } else {
      $false
    }
    $State | Add-Member -NotePropertyName TauriTemplateEvidence -NotePropertyValue ([pscustomobject]@{
        IsTauri                   = $IsTauri
        Markers                   = [string[]]$Markers.ToArray()
        CurrentUserProcessMarkers = [string[]]$CurrentUserProcessMarkers.ToArray()
        RequestedExecutionLevel   = $RequestedExecutionLevel
        HasMultiUserModeLiterals  = $HasMultiUserModeLiterals
      })
  }

  $Template = $State.TauriTemplateEvidence
  $InstallerMode = $null
  if ($Template.IsTauri) {
    $SupportedScopes = @($State.Metadata.SupportedScopes)
    if ($SupportedScopes -contains 'user' -and $SupportedScopes -contains 'machine') {
      $InstallerMode = 'both'
    } elseif ($Template.CurrentUserProcessMarkers.Count -gt 0 -and $SupportedScopes -notcontains 'machine') {
      $InstallerMode = 'currentUser'
    } elseif ($State.Metadata.Scope -eq 'user' -and $Template.RequestedExecutionLevel -eq 'asInvoker') {
      $InstallerMode = 'currentUser'
    } elseif ($State.Metadata.Scope -eq 'machine' -and
      $SupportedScopes -notcontains 'user' -and
      $Template.CurrentUserProcessMarkers.Count -eq 0 -and
      ($Template.RequestedExecutionLevel -eq 'requireAdministrator' -or
        ($Template.RequestedExecutionLevel -eq 'highestAvailable' -and -not $Template.HasMultiUserModeLiterals))) {
      $InstallerMode = 'perMachine'
    }
  }

  $Evidence = [System.Collections.Generic.List[string]]::new()
  foreach ($Marker in @($Template.Markers)) { $Evidence.Add("String:$Marker") }
  foreach ($Marker in @($Template.CurrentUserProcessMarkers)) { $Evidence.Add("CompiledCurrentUserCall:$Marker") }
  if ($Template.RequestedExecutionLevel) { $Evidence.Add("RequestedExecutionLevel:$($Template.RequestedExecutionLevel)") }
  foreach ($SupportedScope in @($State.Metadata.SupportedScopes)) { $Evidence.Add("CompiledScope:$SupportedScope") }
  if ($State.Metadata.Scope) { $Evidence.Add("ObservedArpScope:$($State.Metadata.Scope)") }

  return [pscustomobject][ordered]@{
    IsTauri                 = [bool]$Template.IsTauri
    InstallerMode           = $InstallerMode
    RequestedExecutionLevel = $Template.RequestedExecutionLevel
    Evidence                = [string[]]$Evidence.ToArray()
  }
}

function Complete-NSISMetadata {
  <#
  .SYNOPSIS
    Apply deterministic fallbacks after the NSIS simulation completes
  .PARAMETER State
    The mutable NSIS execution state
  .PARAMETER SkipLocalizedAppsAndFeaturesEntries
    Skip the all-language registry projection during intermediate completeness checks
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The mutable NSIS execution state')]
    [pscustomobject]$State,

    [Parameter(HelpMessage = 'Skip localized ARP projection during an intermediate parser pass')]
    [switch]$SkipLocalizedAppsAndFeaturesEntries
  )

  # Language-table name and split VersionMajor/VersionMinor values are structured
  # fallbacks only; arbitrary strings are never probed as metadata candidates.
  if (-not $State.Metadata.DisplayName -and $State.LanguageTable -and $State.LanguageTable.StringOffsets.Count -gt 2) {
    $NameOffset = $State.LanguageTable.StringOffsets[2]
    if ($NameOffset -ne 0) { $State.Metadata.DisplayName = Get-NSISString -State $State -RelativeOffset $NameOffset }
  }

  if (-not $State.Metadata.DisplayVersion) {
    $Major = $State.Metadata.RegistryValues['VersionMajor']
    $Minor = $State.Metadata.RegistryValues['VersionMinor']
    if (-not [string]::IsNullOrWhiteSpace($Major) -and -not [string]::IsNullOrWhiteSpace($Minor)) {
      $State.Metadata.DisplayVersion = "$Major.$Minor"
    }
  }

  if (-not $State.Metadata.DefaultInstallLocation) {
    $State.Metadata.DefaultInstallLocation = Get-NSISVariableValue -State $State -Index $Script:NSIS_PREDEFINED_VAR_INSTDIR
  }

  if (-not $SkipLocalizedAppsAndFeaturesEntries) {
    # Some custom directory pages establish the root only after UI interaction.
    # Run this only for the final projection; intermediate completeness checks
    # must not mutate variables before section simulation selects its branches.
    Repair-NSISIncompleteInstallMetadata -State $State
  }

  if (-not $SkipLocalizedAppsAndFeaturesEntries -and
    -not $State.Metadata.Scope -and
    $State.Metadata.UnresolvedFields -notcontains 'Scope') {
    # Scope fallback uses the resolved install root only at final projection
    # when no explicit uninstall hive or ShellVarContext evidence established it
    # and scope was not already marked unresolved by truncated control flow.
    if ($State.Metadata.DefaultInstallLocation -match '^(?i:\$(?:PROGRAMFILES|PROGRAMFILES32|PROGRAMFILES64)|%ProgramFiles(?:\(x86\))?%)(?:\\|$)') {
      $State.Metadata.Scope = 'machine'
    } else {
      $State.Metadata.Scope = 'user'
    }
  }

  # Control-flow joins can represent an unresolved empty array element as an
  # empty string. Normalize parser-owned scope evidence before Tauri mode
  # inference so that absence is not mistaken for an unsupported scope.
  $State.Metadata.SupportedScopes = [string[]]@(
    @($State.Metadata.SupportedScopes) |
      ForEach-Object { ([string]$_).Trim().ToLowerInvariant() } |
      Where-Object { $_ -in @('user', 'machine') } |
      Select-Object -Unique
  )
  if ($State.Metadata.UnresolvedFields -contains 'Scope') {
    $State.Metadata.UserScopeSwitch = $null
    $State.Metadata.MachineScopeSwitch = $null
  } elseif ($State.Metadata.HasScopeRuntimeCheck -and
    $State.Metadata.SupportedScopes -contains 'user' -and
    $State.Metadata.SupportedScopes -contains 'machine') {
    $State.Metadata.UserScopeSwitch = '/CurrentUser'
    $State.Metadata.MachineScopeSwitch = '/AllUsers'
  }

  # Tauri's standard template has three install-mode variants. Record only a
  # mode proven by its template markers plus compiled scope/execution evidence;
  # custom templates remain ordinary NSIS when those markers do not agree.
  $TauriInfo = Get-NSISTauriInstallerInfo -State $State
  $State.Metadata.IsTauri = $TauriInfo.IsTauri
  $State.Metadata.TauriInstallerMode = $TauriInfo.InstallerMode
  if ($TauriInfo.IsTauri) {
    $State.Metadata.RequestedExecutionLevel = $TauriInfo.RequestedExecutionLevel
  }
  $State.Metadata.TauriEvidence = [string[]]$TauriInfo.Evidence
  if ($TauriInfo.IsTauri) {
    if ($TauriInfo.InstallerMode -eq 'currentUser' -and $State.Metadata.SupportedScopes.Count -eq 0) {
      $State.Metadata.SupportedScopes = [string[]]@('user')
    } elseif ($TauriInfo.InstallerMode -eq 'perMachine' -and $State.Metadata.SupportedScopes.Count -eq 0) {
      $State.Metadata.SupportedScopes = [string[]]@('machine')
    } elseif (-not $TauriInfo.InstallerMode -and -not $SkipLocalizedAppsAndFeaturesEntries) {
      $State.Diagnostics.Add((New-InstallerDiagnostic -Id 'NSIS.Tauri.InstallModeUnresolved' -Source 'NSIS' -Message 'The standard Tauri NSIS template was detected, but its compiled installer mode could not be resolved from scope and PE execution-level evidence.' -Kind Ambiguous -Areas Metadata, Installability -AffectedFields Scope -Evidence ([ordered]@{
              RequestedExecutionLevel = $TauriInfo.RequestedExecutionLevel
              ObservedScope           = $State.Metadata.Scope
              SupportedScopes         = [string[]]$State.Metadata.SupportedScopes
            })))
    }

    # Intermediate completion runs precede .onInit and section simulation.
    # Defer mode diagnostics until the final projection so provisional scope
    # values cannot leak stale warnings into an otherwise resolved result.
    if (-not $SkipLocalizedAppsAndFeaturesEntries -and
      -not [string]::IsNullOrWhiteSpace([string]$State.TargetScope) -and
      $State.Metadata.SupportedScopes.Count -gt 0 -and
      $State.Metadata.SupportedScopes -notcontains $State.TargetScope) {
      $State.Diagnostics.Add((New-InstallerDiagnostic -Id 'NSIS.Tauri.ScopeMismatch' -Source 'NSIS' -Message "The Tauri installer supports '$($State.Metadata.SupportedScopes -join ', ')' scope, not the requested '$($State.TargetScope)' scope." -Kind Mismatch -Areas Metadata, Installability -AffectedFields Scope -Evidence ([ordered]@{
              RequestedScope  = $State.TargetScope
              SupportedScopes = [string[]]$State.Metadata.SupportedScopes
            })))
    }
  }

  $TestNsisSystemComponentHidden = {
    param([AllowNull()][string]$Raw)
    if ([string]::IsNullOrWhiteSpace($Raw)) { return $false }
    return ($Raw.Trim() -match '^(?i:#?0x0*[1-9a-f][0-9a-f]*|#?[1-9][0-9]*)$')
  }
  $PrecomputedAppsAndFeaturesInfo = $null
  $VisibleNsisArpRows = @()
  if (-not $SkipLocalizedAppsAndFeaturesEntries) {
    $PrecomputedAppsAndFeaturesInfo = Get-NSISAppsAndFeaturesEntryInfo -State $State
    $VisibleNsisArpRows = @($PrecomputedAppsAndFeaturesInfo.AppsAndFeaturesEntryEvidence | Where-Object IsVisible)
    $HiddenNsisRows = @($PrecomputedAppsAndFeaturesInfo.AppsAndFeaturesEntryEvidence | Where-Object { -not $_.IsVisible })
    if ($VisibleNsisArpRows.Count -gt 0) {
      $State.Metadata.WritesAppsAndFeaturesEntry = $true
      # Whenever any hidden Uninstall key (SystemComponent!=0) exists alongside visible
      # Uninstall keys, derive scalar ARP fields strictly from the visible rows so hidden-key
      # writes (even under the same ProductCode in another hive) cannot contaminate visible fields.
      if ($HiddenNsisRows.Count -gt 0) {
        foreach ($PropertyName in @('ProductCode', 'DisplayName', 'DisplayVersion', 'Publisher')) {
          $Values = @($VisibleNsisArpRows | ForEach-Object { $_.$PropertyName } | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | Select-Object -Unique)
          $State.Metadata[$PropertyName] = if ($Values.Count -eq 1) { $Values[0] } else { $null }
        }
      }
    } elseif ($PrecomputedAppsAndFeaturesInfo.AppsAndFeaturesEntryEvidence.Count -gt 0) {
      $State.Metadata.WritesAppsAndFeaturesEntry = $false
    } elseif (& $TestNsisSystemComponentHidden $State.Metadata.SystemComponent) {
      $State.Metadata.WritesAppsAndFeaturesEntry = $false
    }
  } elseif (& $TestNsisSystemComponentHidden $State.Metadata.SystemComponent) {
    $State.Metadata.WritesAppsAndFeaturesEntry = $false
  }

  if (-not $SkipLocalizedAppsAndFeaturesEntries) {
    # Portable launchers have an extraction directory rather than a persistent
    # installation location. Detect the compiled template before path
    # normalization and prevent that transient directory entering manifests.
    $PortableInfo = Get-NSISPortableLauncherInfo -State $State
    $State.Metadata.IsPortable = $PortableInfo.IsPortable
    $State.Metadata.PortableEvidence = [string[]]$PortableInfo.Evidence
    if ($PortableInfo.IsPortable) {
      $State.Metadata.DefaultInstallLocation = $null
      $State.Diagnostics.Add('The NSIS executable is an electron-builder portable launcher: it sets the PORTABLE_EXECUTABLE_* environment variables, executes the unpacked application from a temporary directory, and writes no visible Apps & Features entry. Treat the outer EXE as portable payload evidence rather than an installed NSIS package.')
    }
  }

  # Manifests carry environment-variable install roots, not host-absolute paths.
  # Scope detection above already consumed the resolved path, so normalize only
  # the reported value.
  if (-not $SkipLocalizedAppsAndFeaturesEntries -and
    ([string]$State.Metadata.DefaultInstallLocation).Trim('"') -match '^\$PLUGINSDIR(?:[\\/]|$)') {
    # SetOutPath can seed an empty INSTDIR from a plug-in work directory.
    # Keep the simulated filesystem and variables, but do not report it as an install root.
    $State.Metadata.DefaultInstallLocation = $null
  } elseif ($State.Metadata.DefaultInstallLocation) {
    $State.Metadata.DefaultInstallLocation = ConvertTo-NSISManifestPath -Path $State.Metadata.DefaultInstallLocation
  }

  $ExtractedFiles = @($State.Files) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Sort-Object -Unique
  $ExecutedPayloads = @($State.ExecutedPayloads)
  $SeenRegistryWrites = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
  $ConcreteRegistryWrites = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
  foreach ($Write in @($State.RegistryWrites | Where-Object Root -CNE 'SHCTX')) {
    $null = $ConcreteRegistryWrites.Add("$($Write.Key)`0$($Write.Name)`0$($Write.Type)")
  }

  # Deduplicate exact registry evidence while preserving first-observed order.
  $RegistryWrites = @(
    foreach ($Write in @($State.RegistryWrites)) {
      # A literal pre-simulation scan can observe SHCTX before initialization,
      # then normal execution resolves the same write to HKCU or HKLM. Keep the
      # concrete evidence and discard only that exact unresolved duplicate.
      $RootlessKey = "$($Write.Key)`0$($Write.Name)`0$($Write.Type)"
      if ($Write.Root -ceq 'SHCTX' -and $ConcreteRegistryWrites.Contains($RootlessKey)) { continue }
      $WriteKey = "$($Write.Root)`0$($Write.Key)`0$($Write.Name)`0$($Write.Value)`0$($Write.Type)"
      if ($SeenRegistryWrites.Add($WriteKey)) { $Write }
    }
  )
  $NestedInstallerEvidence = @($ExtractedFiles + @($ExecutedPayloads | ForEach-Object { "$($_.Command) $($_.Parameters)" })).Where({
      $_ -match '(?i)\.(msi|msp|msu)(\s|$)|(^|[\\/])(setup|install|installer)\.exe(\s|$)'
    })

  if (-not $State.Metadata.WritesAppsAndFeaturesEntry -and $NestedInstallerEvidence.Count -gt 0) {
    # A wrapper that extracts or executes another installer may delegate ARP
    # ownership; surface that ambiguity instead of inventing an NSIS ProductCode.
    $State.Diagnostics.Add('The NSIS installer has nested installer evidence but no visible uninstall registry write was found; inspect the nested payload or validate ARP in a VM.')
  }
  if (-not $SkipLocalizedAppsAndFeaturesEntries -and
    -not $State.Metadata.IsPortable -and
    $State.Metadata.HasArchitectureRuntimeCheck -and
    [string]::IsNullOrWhiteSpace([string]$State.TargetArchitecture) -and
    [string]::IsNullOrWhiteSpace([string]$State.Metadata.ProductCode)) {
    $State.Diagnostics.Add('The installer contains a runtime architecture branch; pass -Architecture x86, x64, or arm64 to resolve architecture-specific ARP metadata deterministically.')
  }
  if (-not $SkipLocalizedAppsAndFeaturesEntries -and
    $State.Metadata.HasScopeRuntimeCheck -and
    [string]::IsNullOrWhiteSpace([string]$State.TargetScope) -and
    @($State.Metadata.SupportedScopes).Count -gt 1) {
    $State.Diagnostics.Add('The installer contains runtime user and machine scope branches; pass -Scope user or machine to resolve scope-specific ARP metadata deterministically.')
  }
  if (-not $SkipLocalizedAppsAndFeaturesEntries -and
    $State.PSObject.Properties['ScopeOverrideInfo'] -and
    $null -ne $State.ScopeOverrideInfo) {
    $Override = $State.ScopeOverrideInfo
    $State.Diagnostics.Add((New-InstallerDiagnostic -Id 'NSIS.Scope.OverriddenInInit' -Source 'NSIS' -Message "Dual-scope template markers were detected, but .onInit unconditionally overrode '$($Override.OverriddenScope)' scope to '$($Override.EffectiveScope)' and no reachable scope page remains." -Kind Information -Areas Metadata, Installability -AffectedFields Scope -Evidence ([ordered]@{
            OverriddenScope = $Override.OverriddenScope
            EffectiveScope  = $Override.EffectiveScope
          })))
  } elseif (-not $SkipLocalizedAppsAndFeaturesEntries -and
    $State.PSObject.Properties['ScopeOverrideTruncatedReason'] -and
    -not [string]::IsNullOrWhiteSpace([string]$State.ScopeOverrideTruncatedReason)) {
    $State.Diagnostics.Add((New-InstallerDiagnostic -Id 'NSIS.Scope.InitOverrideProbeTruncated' -Source 'NSIS' -Message "Dual-scope template markers were detected, but scope reachability could not be proved because control-flow simulation could not complete ($($State.ScopeOverrideTruncatedReason))." -Kind Incomplete -Areas Metadata, Installability -AffectedFields Scope -Evidence ([ordered]@{
            Reason = [string]$State.ScopeOverrideTruncatedReason
          })))
  } elseif (-not $SkipLocalizedAppsAndFeaturesEntries -and
    $State.PSObject.Properties['ScopeOverrideExitedEarlyReason'] -and
    -not [string]::IsNullOrWhiteSpace([string]$State.ScopeOverrideExitedEarlyReason)) {
    $State.Diagnostics.Add((New-InstallerDiagnostic -Id 'NSIS.Scope.InitOverrideProbeExitedEarly' -Source 'NSIS' -Message "Dual-scope template markers were detected, but scope reachability could not be proved because the .onInit probe exited early without truncation ($($State.ScopeOverrideExitedEarlyReason))." -Kind Incomplete -Areas Metadata, Installability -AffectedFields Scope -Evidence ([ordered]@{
            Reason = [string]$State.ScopeOverrideExitedEarlyReason
          })))
  }
  if (-not $SkipLocalizedAppsAndFeaturesEntries -and
    ($State.Metadata.HasScopeRuntimeCheck -or ($State.PSObject.Properties['ScopeOverrideInfo'] -and $null -ne $State.ScopeOverrideInfo)) -and
    -not [string]::IsNullOrWhiteSpace([string]$State.TargetScope) -and
    -not [string]::IsNullOrWhiteSpace([string]$State.Metadata.Scope) -and
    $State.TargetScope -ne $State.Metadata.Scope) {
    $State.Diagnostics.Add("The requested '$($State.TargetScope)' scope did not resolve to matching uninstall registry evidence; the parser observed '$($State.Metadata.Scope)' scope instead.")
  }

  $State.Metadata.RegistryWrites = @($RegistryWrites)
  $State.Metadata.IniWrites = @($State.IniWrites)
  $State.Metadata.CreatedShortcuts = @($State.CreatedShortcuts)
  if (-not $SkipLocalizedAppsAndFeaturesEntries) {
    $AppsAndFeaturesInfo = if ($null -ne $PrecomputedAppsAndFeaturesInfo) { $PrecomputedAppsAndFeaturesInfo } else { Get-NSISAppsAndFeaturesEntryInfo -State $State }
    $State.Metadata.AppsAndFeaturesEntries = @($AppsAndFeaturesInfo.AppsAndFeaturesEntries)
    $State.Metadata.AppsAndFeaturesEntryEvidence = @($AppsAndFeaturesInfo.AppsAndFeaturesEntryEvidence)
    $State.Metadata.Diagnostics = @(
      Merge-InstallerDiagnostics -Diagnostic @(
        $State.Metadata.Diagnostics
        $AppsAndFeaturesInfo.Diagnostics
        @(ConvertTo-InstallerDiagnostic -InputObject @($State.InformationalDiagnosticMessages) -Source 'NSISSimulation' -Kind Information -Areas Metadata)
      )
    )
    $State.Metadata.HasLocalizedAppsAndFeaturesEntries = $AppsAndFeaturesInfo.HasLocalizedEntries

    # Architecture-targeted simulation can skip a direct scan.
    # Recover a missing scalar only when every explicit visible ARP projection
    # agrees, preserving localized or architecture-specific differences.
    foreach ($PropertyName in @('ProductCode', 'DisplayName', 'DisplayVersion', 'Publisher')) {
      if (-not [string]::IsNullOrWhiteSpace([string]$State.Metadata[$PropertyName])) { continue }
      $Values = @($AppsAndFeaturesInfo.AppsAndFeaturesEntryEvidence | Where-Object IsVisible | ForEach-Object { $_.$PropertyName } | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | Select-Object -Unique)
      if ($Values.Count -eq 1) { $State.Metadata[$PropertyName] = $Values[0] }
    }
    if (@($AppsAndFeaturesInfo.AppsAndFeaturesEntryEvidence | Where-Object IsVisible).Count -gt 0) {
      $State.Metadata.WritesAppsAndFeaturesEntry = $true
    }
  }
  $State.Metadata.AppsAndFeaturesProductCode = if ($State.Metadata.WritesAppsAndFeaturesEntry) { $State.Metadata.ProductCode } else { $null }
  $State.Metadata.AppsAndFeaturesInstallerType = if ($State.Metadata.WritesAppsAndFeaturesEntry) { 'nullsoft' } else { $null }
  $RegistryAssociationInfo = Get-InstallerRegistryAssociationInfo -RegistryWrite $RegistryWrites
  foreach ($Warning in @($RegistryAssociationInfo.Diagnostics)) { $State.Diagnostics.Add($Warning) }
  $State.Metadata.RegistryAssociationInfo = $RegistryAssociationInfo
  $State.Metadata.Protocols = $RegistryAssociationInfo.Protocols
  $State.Metadata.FileExtensions = $RegistryAssociationInfo.FileExtensions
  $State.Metadata.ExtractedFiles = @($ExtractedFiles)
  $State.Metadata.ConditionalExtractedFiles = @($State.ConditionalExtractedFiles)
  $State.Metadata.ExecutedPayloads = @($ExecutedPayloads)
  $State.Metadata.Diagnostics = @(
    Merge-InstallerDiagnostics -Diagnostic @(
      $State.Metadata.Diagnostics
      @(ConvertTo-InstallerDiagnostic -InputObject @($State.Diagnostics) -Source 'NSISSimulation' -Kind Incomplete -Areas Metadata -AffectedFields $State.Metadata.UnresolvedFields)
    )
  )
  $State.Metadata.UnresolvedFields = [string[]]@($State.Metadata.UnresolvedFields | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | Select-Object -Unique)

  $NsisArpProfile = if ($State.Metadata.WritesAppsAndFeaturesEntry -eq $true) {
    $NsisEntry = New-InstallerArpEntry `
      -ProductCode $State.Metadata.AppsAndFeaturesProductCode `
      -DisplayName $State.Metadata.DisplayName `
      -DisplayVersion $State.Metadata.DisplayVersion `
      -Publisher $State.Metadata.Publisher `
      -InstallerType 'nullsoft' `
      -Scope $State.Metadata.Scope
    New-InstallerArpProfile -State 'Present' -IdentityMode 'Single' -OwnerKind 'Product' -Source 'NSIS' -Entries @($NsisEntry) -UnresolvedFields $State.Metadata.UnresolvedFields
  } elseif ($State.Metadata.IsPortable) {
    New-InstallerArpProfile -State 'None' -IdentityMode 'Unknown' -OwnerKind 'Product' -Source 'NSIS' -UnresolvedFields $State.Metadata.UnresolvedFields
  } elseif ((& $TestNsisSystemComponentHidden $State.Metadata.SystemComponent) -or $NestedInstallerEvidence.Count -gt 0) {
    New-InstallerArpProfile -State 'Hidden' -IdentityMode 'Unknown' -OwnerKind 'Unknown' -Source 'NSIS' -UnresolvedFields $State.Metadata.UnresolvedFields
  } else {
    New-InstallerArpProfile -State 'Unknown' -IdentityMode 'Unknown' -OwnerKind 'Unknown' -Source 'NSIS' -UnresolvedFields $State.Metadata.UnresolvedFields
  }
  $State.Metadata['ArpProfile'] = $NsisArpProfile
  $State.VersionInfo | Add-Member -NotePropertyName UnresolvedFileSystemPredicates -NotePropertyValue ([string[]]@($State.UnknownFileSystemPredicates | Sort-Object)) -Force
  $State.VersionInfo | Add-Member -NotePropertyName UnresolvedProcessPredicates -NotePropertyValue ([string[]]@($State.UnknownProcessPredicates | Sort-Object)) -Force
  $State.VersionInfo | Add-Member -NotePropertyName BranchPredicates -NotePropertyValue ([string[]]@($State.BranchPredicates | Sort-Object)) -Force
  $State.VersionInfo | Add-Member -NotePropertyName ExploredBranchCount -NotePropertyValue ([int]$State.ExploredBranchCount) -Force
  $State.VersionInfo | Add-Member -NotePropertyName TruncatedBranchCount -NotePropertyValue ([int]$State.TruncatedBranchCount) -Force
  $State.Metadata.ParserVersionInfo = $State.VersionInfo

  return [pscustomobject]$State.Metadata
}

function Test-NSISInitScopeOverride {
  <#
  .SYNOPSIS
    Verify whether a dual-scope NSIS template unconditionally overrides one scope in .onInit
    and leaves no reachable interactive page callback for the overridden scope.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][pscustomobject]$FormatContext,
    [Parameter(Mandatory)][pscustomobject]$Layout,
    [Parameter(Mandatory)][pscustomobject]$BaseState,
    [hashtable]$FileSystem = @{},
    [switch]$FileSystemComplete,
    [string]$Architecture = '',
    [int]$AnsiCodePage = 0,
    [hashtable]$Environment = @{},
    [AllowNull()][Collections.IDictionary]$ProbeReport
  )

  $SetProbeReport = {
    param([string]$Status, [string]$Reason)
    if ($null -ne $ProbeReport) {
      $ProbeReport['Status'] = $Status
      $ProbeReport['Reason'] = $Reason
    }
  }
  $TestProbeUncertain = {
    param([psobject]$St)
    ($St.TruncatedBranchCount -gt 0) -or
      [bool]$St.HasUnknownControlFlow -or
      ($St.Metadata.UnresolvedFields -contains 'ControlFlowOutcome')
  }

  & $SetProbeReport 'NotOverridden' $null
  if ($Layout.CodeOnInit -lt 0) { return $null }

  $NewProbeState = {
    param([string]$ProbeScope, [string]$ProbeArgs, [bool]$Silent)
    $ProbeInitArgs = @{ FormatContext = $FormatContext; FileSystem = $FileSystem }
    if ($FileSystemComplete) { $ProbeInitArgs.FileSystemComplete = $true }
    if (-not [string]::IsNullOrWhiteSpace($Architecture)) { $ProbeInitArgs.Architecture = $Architecture }
    if (-not [string]::IsNullOrWhiteSpace($ProbeScope)) { $ProbeInitArgs.Scope = $ProbeScope }
    if ($AnsiCodePage -gt 0) { $ProbeInitArgs.AnsiCodePage = $AnsiCodePage }
    $Init = Initialize-NSISState @ProbeInitArgs
    $St = $Init.State
    $St.Environment = @{} + $Environment
    $BaseExe = '"' + [string]$FormatContext.HeaderData.Path + '"'
    $Cmd = if ([string]::IsNullOrWhiteSpace($ProbeArgs)) { $BaseExe } else { "$BaseExe $ProbeArgs" }
    $St.CommandLine = $Cmd
    Set-NSISVariableValue -State $St -Index $Script:NSIS_PREDEFINED_VAR_CMDLINE -Value $Cmd
    $St.ExecFlags[$Script:NSIS_EXEC_FLAG_SILENT] = [int]$Silent
    return $St
  }

  $RunOnInit = {
    param([pscustomobject]$St)
    try {
      $Outcome = Invoke-NSISCodeSegment -State $St -Position $Layout.CodeOnInit
      return [pscustomobject]@{
        Completed = $true
        Outcome   = $Outcome
        InstDir   = [string](Get-NSISVariableValue -State $St -Index $Script:NSIS_PREDEFINED_VAR_INSTDIR)
      }
    } catch {
      return [pscustomobject]@{ Completed = $false; Outcome = 'Error'; InstDir = '' }
    }
  }

  $UserRootPattern = '^(?i:\$(?:LOCALAPPDATA|APPDATA)|%LocalAppData%|%AppData%)(?:\\|$)'
  $MachineRootPattern = '^(?i:\$(?:PROGRAMFILES|PROGRAMFILES32|PROGRAMFILES64)|%ProgramFiles(?:\(x86\))?%)(?:\\|$)'

  $MachineProbe = & $NewProbeState 'machine' '/S /AllUsers' $true
  $MachineRun = & $RunOnInit $MachineProbe
  if (-not $MachineRun.Completed -or (& $TestProbeUncertain $MachineProbe)) {
    & $SetProbeReport 'Truncated' "machine .onInit probe incomplete (Completed=$($MachineRun.Completed), Outcome=$($MachineRun.Outcome), Truncated=$($MachineProbe.TruncatedBranchCount), UnknownFlow=$($MachineProbe.HasUnknownControlFlow))"
    return $null
  }
  if ($MachineRun.Outcome -cne 'Return') {
    & $SetProbeReport 'ExitedEarly' "machine .onInit probe exited early (Outcome=$($MachineRun.Outcome))"
    return $null
  }

  $UserProbe = & $NewProbeState 'user' '/S /CurrentUser' $true
  $UserRun = & $RunOnInit $UserProbe
  if (-not $UserRun.Completed -or (& $TestProbeUncertain $UserProbe)) {
    & $SetProbeReport 'Truncated' "user .onInit probe incomplete (Completed=$($UserRun.Completed), Outcome=$($UserRun.Outcome), Truncated=$($UserProbe.TruncatedBranchCount), UnknownFlow=$($UserProbe.HasUnknownControlFlow))"
    return $null
  }
  if ($UserRun.Outcome -cne 'Return') {
    & $SetProbeReport 'ExitedEarly' "user .onInit probe exited early (Outcome=$($UserRun.Outcome))"
    return $null
  }

  $OverriddenScope = $null
  $EffectiveScope = $null
  $ExpectedEffectiveCtx = $null
  $OverriddenSilentProbe = $null
  if ($MachineProbe.SawMachineToUserContextTransition -and
    $MachineProbe.ShellVarContext -ceq 'HKCU' -and
    $MachineRun.InstDir -match $UserRootPattern -and
    $UserProbe.ShellVarContext -ceq 'HKCU' -and
    $UserRun.InstDir -match $UserRootPattern) {
    $OverriddenScope = 'machine'
    $EffectiveScope = 'user'
    $ExpectedEffectiveCtx = 'HKCU'
    $OverriddenSilentProbe = $MachineProbe
  } elseif ($UserProbe.SawUserToMachineContextTransition -and
    $UserProbe.ShellVarContext -ceq 'HKLM' -and
    $UserRun.InstDir -match $MachineRootPattern -and
    $MachineProbe.ShellVarContext -ceq 'HKLM' -and
    $MachineRun.InstDir -match $MachineRootPattern) {
    $OverriddenScope = 'user'
    $EffectiveScope = 'machine'
    $ExpectedEffectiveCtx = 'HKLM'
    $OverriddenSilentProbe = $UserProbe
  } else {
    return $null
  }

  # Re-run initialization from a fresh non-silent outer-process state to verify
  # interactive paths and check every compiled setter for the overridden scope.
  $InteractiveProbe = & $NewProbeState $OverriddenScope '' $false
  $InteractiveRun = & $RunOnInit $InteractiveProbe
  if (-not $InteractiveRun.Completed -or (& $TestProbeUncertain $InteractiveProbe)) {
    & $SetProbeReport 'Truncated' "interactive .onInit probe incomplete (Completed=$($InteractiveRun.Completed), Outcome=$($InteractiveRun.Outcome), Truncated=$($InteractiveProbe.TruncatedBranchCount), UnknownFlow=$($InteractiveProbe.HasUnknownControlFlow))"
    return $null
  }
  if ($InteractiveRun.Outcome -cne 'Return') {
    & $SetProbeReport 'ExitedEarly' "interactive .onInit probe exited early (Outcome=$($InteractiveRun.Outcome))"
    return $null
  }
  if ($InteractiveProbe.ShellVarContext -cne $ExpectedEffectiveCtx -or
    $InteractiveProbe.SawUacElevateCall) {
    return $null
  }

  $Table = Get-NSISStateCommandTable -State $BaseState
  $OverriddenStarts = @(Get-NSISScopeSelectionStartIndex -State $BaseState -Scope $OverriddenScope)
  if ($OverriddenStarts.Count -eq 0) { return $null }

  $Pages = if ($BaseState.PSObject.Properties['Pages'] -and $null -ne $BaseState.Pages) { @($BaseState.Pages) } else { @() }
  $Sections = if ($BaseState.PSObject.Properties['Sections'] -and $null -ne $BaseState.Sections) { @($BaseState.Sections) } else { @() }
  $Boundaries = [System.Collections.Generic.List[int]]::new()
  if ($Layout.CodeOnInit -ge 0) { $Boundaries.Add([int]$Layout.CodeOnInit) }
  if ($Layout.PSObject.Properties['CodeOnInstSuccess'] -and $null -ne $Layout.CodeOnInstSuccess -and [int]$Layout.CodeOnInstSuccess -ge 0) {
    $Boundaries.Add([int]$Layout.CodeOnInstSuccess)
  }
  foreach ($Section in $Sections) {
    if ($Section.CodeOffset -ge 0) { $Boundaries.Add([int]$Section.CodeOffset) }
  }
  foreach ($Page in $Pages) {
    foreach ($FnName in 'PreFunc', 'ShowFunc', 'LeaveFunc') {
      $Pos = [int]$Page.$FnName
      if ($Pos -ge 0) { $Boundaries.Add($Pos) }
    }
  }
  $Boundaries.Add([int]$Table.Count)
  $SortedBoundaries = @($Boundaries | Sort-Object -Unique)

  $GetEndBoundary = {
    param([int]$Start)
    foreach ($B in $SortedBoundaries) {
      if ($B -gt $Start) { return $B }
    }
    return [int]$Table.Count
  }

  $PageRanges = [System.Collections.Generic.List[object]]::new()
  foreach ($Page in $Pages) {
    foreach ($FnName in 'PreFunc', 'ShowFunc', 'LeaveFunc') {
      $FnStart = [int]$Page.$FnName
      if ($FnStart -lt 0) { continue }
      $PageRanges.Add([pscustomobject]@{
          Page  = $Page
          Start = $FnStart
          End   = (& $GetEndBoundary $FnStart)
        })
    }
  }

  $OnInitStart = [int]$Layout.CodeOnInit
  $OnInitEnd = (& $GetEndBoundary $OnInitStart)
  $OnInitHasExternalRef = [Dumplings.InstallerParsers.NSIS.NsisVm]::HasExternalControlFlowReference($Table, $OnInitStart, $OnInitEnd, $OnInitStart, $OnInitEnd)

  $ExecutedOnInitCtxIndices = [System.Collections.Generic.HashSet[int]]::new()
  if ($OverriddenSilentProbe.PSObject.Properties['ExecutedShellVarContextIndices'] -and $null -ne $OverriddenSilentProbe.ExecutedShellVarContextIndices) {
    foreach ($Idx in $OverriddenSilentProbe.ExecutedShellVarContextIndices) { $null = $ExecutedOnInitCtxIndices.Add([int]$Idx) }
  }

  $CheckedPreFuncs = @{}
  $SectionMaxTargetStop = @{}
  $MaxOwningSectionIdx = -1
  $OverriddenCtxFlag = if ($OverriddenScope -eq 'machine') { 'SawShellVarContextMachine' } else { 'SawShellVarContextUser' }
  foreach ($RawSetterPos in $OverriddenStarts) {
    [int]$SetterPos = [int]$RawSetterPos

    # 1. Setter directly inside .onInit's own body (with no external call/jump
    #    targets into .onInit) that was actually executed during .onInit and
    #    proven overwritten back to $EffectiveScope before returning. Shared
    #    helpers outside .onInit or callable from outside .onInit are NOT exempted.
    $ExecutedInOnInit = $false
    if (-not $OnInitHasExternalRef -and $SetterPos -ge $OnInitStart -and $SetterPos -lt $OnInitEnd) {
      for ($ProbeIdx = $SetterPos; $ProbeIdx -le ($SetterPos + 4); $ProbeIdx++) {
        if ($ExecutedOnInitCtxIndices.Contains($ProbeIdx)) { $ExecutedInOnInit = $true; break }
      }
    }
    if ($ExecutedInOnInit) { continue }

    # 2. Setter inside an install Section (e.g., electron-builder Section 0's
    #    silent UAC guard): record the section index and exact SetFlag end so
    #    preceding and owning sections are replayed in order after page checks.
    $OwningSectionIdx = -1
    for ($SecIdx = 0; $SecIdx -lt $Sections.Count; $SecIdx++) {
      $CandidateSec = $Sections[$SecIdx]
      if ($CandidateSec.CodeOffset -ge 0 -and $CandidateSec.CodeSize -gt 0 -and
        $SetterPos -ge $CandidateSec.CodeOffset -and $SetterPos -lt ($CandidateSec.CodeOffset + $CandidateSec.CodeSize)) {
        $OwningSectionIdx = $SecIdx
        break
      }
    }
    if ($OwningSectionIdx -ge 0) {
      $OwningSec = $Sections[$OwningSectionIdx]
      if ($BaseState.HasComponentPage -and ($OwningSec.Flags -band $Script:NSIS_SECTION_FLAG_SELECTED) -eq 0) {
        return $null
      }
      $SetterFlagIdx = $SetterPos
      $MaxFlagSearch = [Math]::Min($SetterPos + 4, ([int]$OwningSec.CodeOffset + [int]$OwningSec.CodeSize - 1))
      for ($ProbeIdx = $SetterPos; $ProbeIdx -le $MaxFlagSearch; $ProbeIdx++) {
        if ($Table.Opcodes[$ProbeIdx] -eq $Script:NSIS_OPCODE_SET_FLAG -and
          $Table.Data[$ProbeIdx * $Table.Words + 1] -eq $Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT) {
          $SetterFlagIdx = $ProbeIdx
          break
        }
      }
      $TargetStop = $SetterFlagIdx + 1
      if (-not $SectionMaxTargetStop.ContainsKey($OwningSectionIdx) -or $TargetStop -gt [int]$SectionMaxTargetStop[$OwningSectionIdx]) {
        $SectionMaxTargetStop[$OwningSectionIdx] = $TargetStop
      }
      if ($OwningSectionIdx -gt $MaxOwningSectionIdx) { $MaxOwningSectionIdx = $OwningSectionIdx }
      continue
    }

    # 3. Setter inside one or more page callbacks: require EVERY owning page to
    #    have a Pre callback that aborts cleanly without unknown control flow,
    #    without entering the overridden scope, and without UAC elevation.
    $OwningRanges = @($PageRanges | Where-Object { $SetterPos -ge $_.Start -and $SetterPos -lt $_.End })
    if ($OwningRanges.Count -eq 0) { return $null }
    foreach ($Range in $OwningRanges) {
      $PreFunc = [int]$Range.Page.PreFunc
      if ($PreFunc -lt 0) { return $null }
      if (-not $CheckedPreFuncs.ContainsKey($PreFunc)) {
        $PreState = Copy-NSISExecutionState -State $InteractiveProbe
        $PreState.SawShellVarContextMachine = $false
        $PreState.SawShellVarContextUser = $false
        $PreState.SawUacElevateCall = $false
        try {
          $PreOutcome = Invoke-NSISCodeSegment -State $PreState -Position $PreFunc
        } catch {
          & $SetProbeReport 'Truncated' "page Pre callback ($PreFunc) failed during scope reachability check"
          return $null
        }
        if (& $TestProbeUncertain $PreState) {
          & $SetProbeReport 'Truncated' "page Pre callback ($PreFunc) hit truncated or unknown control flow"
          return $null
        }
        $PreAbortedCleanly = ($PreOutcome -ceq 'Abort') -and
          (-not [bool]$PreState.$OverriddenCtxFlag) -and
          ($PreState.ShellVarContext -ceq $ExpectedEffectiveCtx) -and
          (-not [bool]$PreState.SawUacElevateCall)
        $CheckedPreFuncs[$PreFunc] = $PreAbortedCleanly
      }
      if (-not $CheckedPreFuncs[$PreFunc]) { return $null }
    }
  }

  # Replay selected install sections in order up through the highest section
  # containing an overridden setter on both silent and interactive post-.onInit
  # states so preceding sections propagate state cleanly and no early Abort
  # masks an unreached setter.
  if ($MaxOwningSectionIdx -ge 0) {
    foreach ($BaseProbe in @($OverriddenSilentProbe, $InteractiveProbe)) {
      $SecState = Copy-NSISExecutionState -State $BaseProbe
      $SecState.SawShellVarContextMachine = $false
      $SecState.SawShellVarContextUser = $false
      $SecState.SawUacElevateCall = $false
      for ($SecIdx = 0; $SecIdx -le $MaxOwningSectionIdx; $SecIdx++) {
        $LiveSections = if ($SecState.PSObject.Properties['Sections'] -and $null -ne $SecState.Sections) { @($SecState.Sections) } else { $Sections }
        $Sec = if ($SecIdx -lt $LiveSections.Count) { $LiveSections[$SecIdx] } else { $Sections[$SecIdx] }
        if ($Sec.CodeOffset -lt 0) { continue }
        if ($BaseState.HasComponentPage -and ($Sec.Flags -band $Script:NSIS_SECTION_FLAG_SELECTED) -eq 0) {
          if ($SectionMaxTargetStop.ContainsKey($SecIdx)) { return $null }
          continue
        }

        if ($SecIdx -lt $MaxOwningSectionIdx) {
          try {
            $SecOutcome = Invoke-NSISCodeSegment -State $SecState -Position ([int]$Sec.CodeOffset)
          } catch {
            & $SetProbeReport 'Truncated' "section $SecIdx replay failed during scope reachability check"
            return $null
          }
          if (& $TestProbeUncertain $SecState) {
            & $SetProbeReport 'Truncated' "section $SecIdx replay hit truncated or unknown control flow"
            return $null
          }
          if ($SecOutcome -cne 'Return' -or
            [bool]$SecState.$OverriddenCtxFlag -or
            $SecState.ShellVarContext -cne $ExpectedEffectiveCtx -or
            [bool]$SecState.SawUacElevateCall) {
            return $null
          }
        } else {
          $TargetStop = [int]$SectionMaxTargetStop[$SecIdx]
          try {
            $SecOutcome = [Dumplings.InstallerParsers.NSIS.NsisVm]::ExecuteCodeSegmentUntil(
              $SecState,
              $Table,
              [int]$Sec.CodeOffset,
              $TargetStop,
              $Script:NSIS_MAX_WATCHDOG_MULTIPLIER,
              $Script:NSIS_MAX_BRANCH_PATHS,
              $Script:NSIS_MAX_BRANCH_DEPTH,
              $Script:NSIS_MAX_VIRTUAL_FILE_BYTES
            )
          } catch {
            & $SetProbeReport 'Truncated' "section $SecIdx bounded replay failed during scope reachability check"
            return $null
          }
          if (& $TestProbeUncertain $SecState) {
            & $SetProbeReport 'Truncated' "section $SecIdx bounded replay hit truncated or unknown control flow"
            return $null
          }
          if (($SecOutcome -cne 'Return' -and $SecOutcome -cne 'PassedTarget') -or
            [bool]$SecState.$OverriddenCtxFlag -or
            $SecState.ShellVarContext -cne $ExpectedEffectiveCtx -or
            [bool]$SecState.SawUacElevateCall) {
            return $null
          }
          if ($SecOutcome -ceq 'PassedTarget' -and
            [Dumplings.InstallerParsers.NSIS.NsisVm]::HasExternalControlFlowReference($Table, [int]$Sec.CodeOffset, $TargetStop, [int]$Sec.CodeOffset, $TargetStop)) {
            return $null
          }
        }
      }
    }
  }

  & $SetProbeReport 'Overridden' $null
  return [pscustomobject]@{
    OverriddenScope = $OverriddenScope
    EffectiveScope  = $EffectiveScope
  }
}

function Invoke-NSISStaticSimulation {
  <#
  .SYNOPSIS
    Simulate NSIS installer code paths needed for deterministic static metadata
  .PARAMETER Path
    The path to the NSIS installer
  .PARAMETER FormatContext
    A previously parsed catalog-selected context. Internal callers use this to avoid decoding the installer twice.
  .PARAMETER Mode
    The simulation mode. Full runs initialization and sections; Fast returns early when direct uninstall metadata is complete.
  .PARAMETER Architecture
    The target Windows architecture used to resolve compiled runtime architecture checks
  .PARAMETER Scope
    The target installation scope used to resolve compiled MultiUser scope setters
  .PARAMETER AnsiCodePage
    Explicit source code page for ANSI compiler output when language metadata is insufficient.
  .PARAMETER Environment
    Virtual target environment variables. Missing variables remain unresolved and never read the parser host.
  .PARAMETER CommandLine
    Virtual installer command line exposed through the NSIS $CMDLINE variable.
  .PARAMETER FileSystem
    Explicit virtual target filesystem facts keyed by Windows path.
  .PARAMETER FileSystemComplete
    Treat unlisted target paths as absent rather than unknown.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, ParameterSetName = 'Path', HelpMessage = 'The path to the NSIS installer')]
    [string]$Path,

    [Parameter(Mandatory, ParameterSetName = 'FormatContext', HelpMessage = 'The catalog-selected NSIS format context')]
    [pscustomobject]$FormatContext,

    [Parameter(HelpMessage = 'The simulation mode')]
    [ValidateSet('Full', 'Fast')]
    [string]$Mode = 'Full',

    [Parameter(HelpMessage = 'The target Windows architecture used to resolve runtime architecture checks')]
    [ValidateSet('x86', 'x64', 'arm64')]
    [string]$Architecture,

    [Parameter(HelpMessage = 'The target installation scope used to resolve runtime scope checks')]
    [ValidateSet('user', 'machine')]
    [string]$Scope,

    [hashtable]$Environment = @{},

    [AllowEmptyString()][string]$CommandLine = '',

    [hashtable]$FileSystem = @{},

    [switch]$FileSystemComplete,

    [ValidateRange(1, 65535)][int]$AnsiCodePage
  )

  process {
    # Parse and normalize the compiled header once; all later phases share the
    # same mutable state so callbacks and sections observe prior variable writes.
    if ($PSCmdlet.ParameterSetName -eq 'Path') { $FormatContext = Get-NSISFormatContext -Path $Path }
    $FormatInfo = ConvertTo-NSISFormatInfo -Context $FormatContext
    if (-not $FormatInfo.IsSupported) {
      throw "The NSIS command layout '$($FormatInfo.CatalogProfileId)' is structurally unsupported: $($FormatInfo.Diagnostics.Message -join ' ')"
    }
    $HeaderData = $FormatContext.HeaderData
    $InitializationArguments = @{ FormatContext = $FormatContext; FileSystem = $FileSystem }
    if ($FileSystemComplete) { $InitializationArguments.FileSystemComplete = $true }
    if (-not [string]::IsNullOrWhiteSpace($Architecture)) { $InitializationArguments.Architecture = $Architecture }
    if (-not [string]::IsNullOrWhiteSpace($Scope)) { $InitializationArguments.Scope = $Scope }
    if ($AnsiCodePage -gt 0) { $InitializationArguments.AnsiCodePage = $AnsiCodePage }
    $InitializedState = Initialize-NSISState @InitializationArguments
    $State = $InitializedState.State
    $State.Environment = @{} + $Environment
    # CreateProcess always exposes at least the executable path in $CMDLINE.
    # Preserve an explicitly supplied test command line, including an explicit
    # empty value, but otherwise model the quoted resolved installer path.
    $EffectiveCommandLine = if ($PSBoundParameters.ContainsKey('CommandLine')) {
      $CommandLine
    } else {
      '"' + [string]$HeaderData.Path + '"'
    }
    $State.CommandLine = $EffectiveCommandLine
    Set-NSISVariableValue -State $State -Index $Script:NSIS_PREDEFINED_VAR_CMDLINE -Value $EffectiveCommandLine
    $Parameters = Get-NSISCommandLineParameters -CommandLine $EffectiveCommandLine
    $State.ExecFlags[$Script:NSIS_EXEC_FLAG_SILENT] = [int]([regex]::IsMatch($Parameters, '(?:^|\s)/S(?:\s|$)', [Text.RegularExpressions.RegexOptions]::CultureInvariant))
    $InstallDirectoryOverride = Get-NSISCommandLineOption -Parameters $Parameters -Option '/D='
    if (-not [string]::IsNullOrWhiteSpace($InstallDirectoryOverride)) {
      # Stock NSIS accepts /D only as the final command-line argument and uses
      # it to replace the compiled directory before initialization callbacks.
      Set-NSISVariableValue -State $State -Index $Script:NSIS_PREDEFINED_VAR_INSTDIR -Value $InstallDirectoryOverride
    }
    $Layout = $InitializedState.Layout
    $ArchitectureProbeStart = Get-NSISArchitectureProbeStart -State $State
    $State.Metadata.HasArchitectureRuntimeCheck = $ArchitectureProbeStart -ge 0
    $ScopeSelectionStarts = [ordered]@{
      user    = Get-NSISScopeSelectionStart -State $State -Scope user
      machine = Get-NSISScopeSelectionStart -State $State -Scope machine
    }
    $RegistryPluginScopeVariables = @(Get-NSISRegistryPluginScopeVariable -State $State)
    $State.RegistryPluginScopeVariables = [int[]]$RegistryPluginScopeVariables
    $ScopeOverrideInfo = $null
    $ScopeOverrideReport = @{ Status = 'NotOverridden'; Reason = $null }
    if ($ScopeSelectionStarts['user'] -ge 0 -and $ScopeSelectionStarts['machine'] -ge 0 -and
      $Layout.CodeOnInit -ge 0 -and $RegistryPluginScopeVariables.Count -eq 0) {
      $OverrideProbeArgs = @{
        FormatContext = $FormatContext
        Layout        = $Layout
        BaseState     = $State
        FileSystem    = $FileSystem
        Environment   = $Environment
        ProbeReport   = $ScopeOverrideReport
      }
      if ($FileSystemComplete) { $OverrideProbeArgs.FileSystemComplete = $true }
      if (-not [string]::IsNullOrWhiteSpace($Architecture)) { $OverrideProbeArgs.Architecture = $Architecture }
      if ($AnsiCodePage -gt 0) { $OverrideProbeArgs.AnsiCodePage = $AnsiCodePage }
      $ScopeOverrideInfo = Test-NSISInitScopeOverride @OverrideProbeArgs
    }
    if ($null -ne $ScopeOverrideInfo) {
      $State.ScopeOverrideInfo = $ScopeOverrideInfo
      $ScopeSelectionStarts['user'] = -1
      $ScopeSelectionStarts['machine'] = -1
      $State.Metadata.SupportedScopes = [string[]]@($ScopeOverrideInfo.EffectiveScope)
      $State.Metadata.HasScopeRuntimeCheck = $false
    } elseif ($ScopeOverrideReport['Status'] -ceq 'Truncated') {
      # Truncation or incomplete flow removed decisive control flow while checking dual-scope reachability;
      # preserve uncertainty instead of publishing actionable dual-scope or switch claims
      # and prevent -Scope from force-entering an unproven setter.
      $State | Add-Member -NotePropertyName ScopeOverrideTruncatedReason -NotePropertyValue ([string]$ScopeOverrideReport['Reason']) -Force
      $State.Metadata.UnresolvedFields = [string[]]@($State.Metadata.UnresolvedFields + 'Scope' | Select-Object -Unique)
      $ScopeSelectionStarts['user'] = -1
      $ScopeSelectionStarts['machine'] = -1
      $State.Metadata.SupportedScopes = [string[]]@()
      $State.Metadata.HasScopeRuntimeCheck = $true
    } elseif ($ScopeOverrideReport['Status'] -ceq 'ExitedEarly') {
      # A clean non-truncated Quit/Abort in .onInit prevented proving dual-scope reachability;
      # withhold actionable scope/switch claims conservatively without mislabeling it as truncation.
      $State | Add-Member -NotePropertyName ScopeOverrideExitedEarlyReason -NotePropertyValue ([string]$ScopeOverrideReport['Reason']) -Force
      $State.Metadata.UnresolvedFields = [string[]]@($State.Metadata.UnresolvedFields + 'Scope' | Select-Object -Unique)
      $ScopeSelectionStarts['user'] = -1
      $ScopeSelectionStarts['machine'] = -1
      $State.Metadata.SupportedScopes = [string[]]@()
      $State.Metadata.HasScopeRuntimeCheck = $true
    } else {
      $State.Metadata.SupportedScopes = [string[]]@(@(
          @($ScopeSelectionStarts.Keys | Where-Object { $ScopeSelectionStarts[$_] -ge 0 })
          if ($RegistryPluginScopeVariables.Count -gt 0) { 'user'; 'machine' }
        ) | Select-Object -Unique)
      $State.Metadata.HasScopeRuntimeCheck = $State.Metadata.SupportedScopes.Count -gt 0
    }
    $ScopeSelectionStart = if (-not [string]::IsNullOrWhiteSpace($Scope)) { $ScopeSelectionStarts[$Scope] } else { -1 }
    $HasTargetArchitectureResolver = $ArchitectureProbeStart -ge 0 -and -not [string]::IsNullOrWhiteSpace($Architecture)
    $HasCompiledTargetScopeResolver = $ScopeSelectionStart -ge 0 -and -not [string]::IsNullOrWhiteSpace($Scope)
    $HasRegistryPluginTargetScopeResolver = $RegistryPluginScopeVariables.Count -gt 0 -and -not [string]::IsNullOrWhiteSpace($Scope)
    $HasTargetScopeResolver = $HasCompiledTargetScopeResolver -or $HasRegistryPluginTargetScopeResolver
    $UseDirectRegistryFallback = -not ($HasTargetArchitectureResolver -or $HasTargetScopeResolver)

    # Prefer direct uninstall registry writes when they already expose a single deterministic ARP identity.
    # Defer when .onInit overrides a dual-scope template so concrete post-init SHCTX drives the scan.
    if ($UseDirectRegistryFallback -and $null -eq $ScopeOverrideInfo) { Add-NSISDirectUninstallWrites -State $State }
    $Metadata = Complete-NSISMetadata -State $State -SkipLocalizedAppsAndFeaturesEntries
    if ($Mode -eq 'Fast' -and $null -eq $ScopeOverrideInfo -and -not [string]::IsNullOrWhiteSpace($Metadata.DisplayName) -and -not [string]::IsNullOrWhiteSpace($Metadata.DisplayVersion) -and -not [string]::IsNullOrWhiteSpace($Metadata.ProductCode)) {
      # Fast mode is an explicit optimization: direct uninstall writes must
      # already provide complete deterministic identity before callbacks are skipped.
      return [pscustomobject]@{
        State       = $State
        Layout      = $Layout
        HeaderData  = $HeaderData
        Metadata    = Complete-NSISMetadata -State $State
        IsEarlyExit = $true
      }
    }

    $InitializationCompleted = $true
    $OnInitOutcome = 'Return'
    $OnInitUncertain = $false
    if ($Layout.CodeOnInit -ge 0) {
      try {
        $OnInitOutcome = Invoke-NSISCodeSegment -State $State -Position $Layout.CodeOnInit
      } catch {
        # Initialization can establish variables and scope used by every later
        # section. Retain partial evidence, but mark subsequent effects conditional.
        $InitializationCompleted = $false
        $OnInitOutcome = 'Error'
        $State.Diagnostics.Add("The .onInit callback could not be simulated completely: $($_.Exception.Message)")
        $State.Metadata.UnresolvedFields = [string[]]@($State.Metadata.UnresolvedFields + 'Callback:.onInit' | Select-Object -Unique)
      }
      $OnInitUncertain = (-not $InitializationCompleted) -or
        ($OnInitOutcome -cne 'Return') -or
        ($State.TruncatedBranchCount -gt 0) -or
        [bool]$State.HasUnknownControlFlow -or
        ($State.Metadata.UnresolvedFields -contains 'ControlFlowOutcome')
    }

    if (-not $InitializationCompleted -and -not [string]::IsNullOrWhiteSpace($Architecture)) {
      # Some legacy installers execute complex UI helpers before their x64.nsh
      # probe. If that prefix exceeds the watchdog, resume at the source-backed
      # architecture macro rather than losing architecture-selected ARP values.
      if ($ArchitectureProbeStart -ge 0) {
        try {
          $null = Invoke-NSISCodeSegment -State $State -Position $ArchitectureProbeStart
        } catch {
          $State.Diagnostics.Add("The source-backed architecture probe could not be simulated completely: $($_.Exception.Message)")
          $State.Metadata.UnresolvedFields = [string[]]@($State.Metadata.UnresolvedFields + 'Architecture' | Select-Object -Unique)
        }
      }
    }

    if ($HasTargetScopeResolver) {
      Initialize-NSISTargetRegistryState -State $State
    }
    if ($HasCompiledTargetScopeResolver) {
      # Enter the compiled scope setter directly after initialization. This
      # mirrors the deterministic MultiUser macro branch without emulating UAC,
      # account privilege checks, dialogs, or command-line parsing.
      Initialize-NSISScopeSelectionInput -State $State -Position $ScopeSelectionStart -Scope $Scope
      try {
        $null = Invoke-NSISCodeSegment -State $State -Position $ScopeSelectionStart
      } catch {
        $State.Diagnostics.Add("The compiled '$Scope' scope selector could not be simulated completely: $($_.Exception.Message)")
      }
    }
    if ($HasRegistryPluginTargetScopeResolver) {
      # Registry plug-in based installers can keep the hive in a script
      # variable rather than SHCTX. Select only variables proven to have both
      # HKCU and HKLM assignments and to feed an explicit uninstall _Write.
      Set-NSISRegistryPluginScope -State $State -VariableIndex $RegistryPluginScopeVariables -Scope $Scope
    }

    # Initialization commonly establishes SHCTX before install sections begin.
    # Replay explicit writes so their scope reflects that context instead of the
    # conservative pre-simulation fallback used by the first literal scan.
    if ($State.ShellVarContext -and -not $HasTargetScopeResolver) { Add-NSISDirectUninstallWrites -State $State }

    # Large generated installers can contain one extraction command per payload
    # file. Walking all commands adds no identity evidence once initialization
    # and explicit uninstall writes are complete, and can exceed the parser CLI
    # timeout. Keep Full as the normal behavior while bounding this path only
    # after deterministic ARP identity has been recovered.
    $InitializedMetadata = Complete-NSISMetadata -State $State -SkipLocalizedAppsAndFeaturesEntries
    if ($Mode -eq 'Fast' -and $null -ne $ScopeOverrideInfo -and
      -not [string]::IsNullOrWhiteSpace($InitializedMetadata.DisplayName) -and
      -not [string]::IsNullOrWhiteSpace($InitializedMetadata.DisplayVersion) -and
      -not [string]::IsNullOrWhiteSpace($InitializedMetadata.ProductCode)) {
      return [pscustomobject]@{
        State       = $State
        Layout      = $Layout
        HeaderData  = $HeaderData
        Metadata    = Complete-NSISMetadata -State $State
        IsEarlyExit = $true
      }
    }
    $EntryCount = (Get-NSISStateCommandTable -State $State).Count
    if ($EntryCount -gt $Script:NSIS_MAX_FULL_SIMULATION_ENTRY_COUNT -and
      -not [string]::IsNullOrWhiteSpace($InitializedMetadata.DisplayName) -and
      -not [string]::IsNullOrWhiteSpace($InitializedMetadata.DisplayVersion) -and
      -not [string]::IsNullOrWhiteSpace($InitializedMetadata.ProductCode)) {
      $HasConcreteScope = (-not [string]::IsNullOrWhiteSpace([string]$State.Metadata.Scope)) -or
        (-not [string]::IsNullOrWhiteSpace([string]$State.ShellVarContext))
      if ($OnInitUncertain -or -not $HasConcreteScope) {
        $State.Metadata.UnresolvedFields = [string[]]@($State.Metadata.UnresolvedFields + 'Scope' | Select-Object -Unique)
        $State.Diagnostics.Add((New-InstallerDiagnostic -Id 'NSIS.Simulation.LargeTableScopeUnresolved' -Source 'NSIS' -Message "Full section simulation was skipped on a large NSIS command table ($EntryCount entries) while scope was unresolved or .onInit control flow was incomplete." -Kind Incomplete -Areas Metadata, Installability -AffectedFields @('Scope') -Evidence ([ordered]@{
                EntryCount        = $EntryCount
                OnInitUncertain   = $OnInitUncertain
                HasConcreteScope  = $HasConcreteScope
              })))
      } else {
        $State.InformationalDiagnosticMessages.Add("Full section simulation was skipped after deterministic uninstall metadata was recovered because the validated NSIS command table contains $EntryCount entries.")
      }
      return [pscustomobject]@{
        State           = $State
        Layout          = $Layout
        HeaderData      = $HeaderData
        Metadata        = Complete-NSISMetadata -State $State
        IsEarlyExit     = $true
        EarlyExitReason = 'LargeCommandTable'
      }
    }

    foreach ($Section in $State.Sections) {
      if ($Section.CodeOffset -lt 0) { continue }
      if ($State.HasComponentPage -and ($Section.Flags -band $Script:NSIS_SECTION_FLAG_SELECTED) -eq 0) { continue }

      # Component-page stubs execute selected sections only; feature-stripped
      # stubs compile the selection guard out and execute every section.
      try {
        $Result = Invoke-NSISCodeSegment -State $State -Position $Section.CodeOffset
      } catch {
        $State.Diagnostics.Add("NSIS section $($Section.Index) could not be simulated completely: $($_.Exception.Message)")
        $State.Metadata.UnresolvedFields = [string[]]@($State.Metadata.UnresolvedFields + "Section:$($Section.Index)" | Select-Object -Unique)
        continue
      }
      if ($Result -eq 'Quit') { break }
    }

    if ($Layout.CodeOnInstSuccess -ge 0) {
      try {
        $null = Invoke-NSISCodeSegment -State $State -Position $Layout.CodeOnInstSuccess
      } catch {
        $State.Diagnostics.Add("The .onInstSuccess callback could not be simulated completely: $($_.Exception.Message)")
        $State.Metadata.UnresolvedFields = [string[]]@($State.Metadata.UnresolvedFields + 'Callback:.onInstSuccess' | Select-Object -Unique)
      }
    }

    if ($HasTargetArchitectureResolver -or $HasTargetScopeResolver) {
      # A selected architecture branch or an electron-builder custom scope hook
      # can stop the bounded simulator before every uninstall value is reached.
      # Reconcile one identity in the caller-requested hive idempotently; stable
      # values are deduplicated and only missing dynamic values stay unresolved.
      $null = Add-NSISUnambiguousTargetUninstallWrites -State $State
    }

    if ($UseDirectRegistryFallback -and
      ([string]::IsNullOrWhiteSpace($State.Metadata.DisplayVersion) -or [string]::IsNullOrWhiteSpace($State.Metadata.ProductCode))) {
      # Re-scan literal EW_WRITEREG instructions only when dynamic control flow
      # did not reach enough explicit uninstall metadata.
      Add-NSISDirectUninstallWrites -State $State
    }

    return [pscustomobject]@{
      State       = $State
      Layout      = $Layout
      HeaderData  = $HeaderData
      Metadata    = Complete-NSISMetadata -State $State
      IsEarlyExit = $false
    }
  }
}

function Get-NSISPlainStrings {
  <#
  .SYNOPSIS
    Recover plain strings from the decoded NSIS strings block for static feature detection
  .PARAMETER State
    The mutable NSIS execution state
  #>
  [OutputType([string[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The mutable NSIS execution state')]
    [pscustomobject]$State
  )

  Import-NSISStringReader
  $Encoding = if ($State.VersionInfo.Unicode) { [System.Text.Encoding]::Unicode } else { $State.AnsiEncoding }
  $Strings = [Dumplings.InstallerParsers.NSIS.NsisStringReader]::CollectTerminatedStrings($State.StringsBlock, $State.VersionInfo.Unicode, $Encoding)

  if ($State.LanguageTable) {
    foreach ($Offset in $State.LanguageTable.StringOffsets) {
      if ($Offset -eq 0) { continue }
      $Text = Get-NSISString -State $State -RelativeOffset $Offset
      if (-not [string]::IsNullOrWhiteSpace($Text)) { $null = $Strings.Add($Text) }
    }
  }

  return @($Strings)
}

function Get-NSISInstallerSwitchInfo {
  <#
  .SYNOPSIS
    Extract command-line switch evidence from a Nullsoft installer
  .PARAMETER Path
    The path to the NSIS installer
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the NSIS installer')]
    [string]$Path
  )

  process {
    # Reuse one full parse/simulation and inspect its decoded string table; do not
    # invoke individual metadata readers, which would parse the installer again.
    $Simulation = Invoke-NSISStaticSimulation -Path $Path
    $Strings = Get-NSISPlainStrings -State $Simulation.State
    $TauriInfo = Get-NSISTauriInstallerInfo -State $Simulation.State
    $Switches = [System.Collections.Generic.List[object]]::new()
    $RejectedSwitches = [System.Collections.Generic.List[object]]::new()
    $Seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $Pattern = '(?<![A-Za-z0-9_./\\-])(?:--[A-Za-z][A-Za-z0-9._-]+|/[A-Za-z](?:[A-Za-z0-9._-]+)?)(?::[^\s"''<>]+|=[^\s"''<>]+)?'
    $DefaultSwitches = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($CommandLineSwitch in @('/S', '/NCRC', '/D', '/SD', '/LANG', '/LOG')) { $null = $DefaultSwitches.Add($CommandLineSwitch) }
    $ScopeSwitches = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($CommandLineSwitch in @('/CURRENTUSER', '/currentuser', '/AllUsers', '/ALLUSERS', '/allusers', '--all-users', '--current-user')) { $null = $ScopeSwitches.Add($CommandLineSwitch) }
    $SilentSwitches = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($CommandLineSwitch in @('/S', '/silent', '/verysilent', '--silent', '--updated')) { $null = $SilentSwitches.Add($CommandLineSwitch) }
    $TauriSwitchPurposes = [ordered]@{
      '/P'      = 'Passive installation with progress'
      '/NS'     = 'Suppress shortcut creation'
      '/UPDATE' = 'Internal updater mode'
      '/R'      = 'Run the application after silent or passive installation'
      '/ARGS'   = 'Arguments passed to the application launched by /R'
    }
    $ParsingMarkers = @($Strings | Where-Object {
        $_ -match '(?i)\b(TestParameter|GetParameters|GetOptions|IfSilent|StrStr|CommandLine|Parameters)\b'
      } | Select-Object -First 20)

    # A slash token is accepted only when known, adjacent to command-line parser
    # evidence, or a short standalone token. This filters nested process switches.
    foreach ($String in $Strings) {
      foreach ($Match in [regex]::Matches($String, $Pattern)) {
        $Value = $Match.Value
        $Name = if ($Value -match '^([^:=]+)') { $Matches[1] } else { $Value }
        if ($Name -match '\.(exe|dll|msi|zip|7z|ico|png|jpg|jpeg|json|yml|yaml|txt|html?)$') { continue }
        if ($Name -match '^/[A-Z]:$') { continue }

        $IsTauriSwitch = $TauriInfo.IsTauri -and $TauriSwitchPurposes.Contains($Name)
        $IsKnownSwitch = $DefaultSwitches.Contains($Name) -or $ScopeSwitches.Contains($Name) -or $SilentSwitches.Contains($Name) -or $IsTauriSwitch
        $HasParsingEvidence = $String -match '(?i)\b(TestParameter|GetParameters|GetOptions|IfSilent|StrStr|CommandLine|Parameters)\b'
        $EscapedValue = [regex]::Escape($Value)
        $TrimmedString = $String.Trim()
        $IsStandaloneEvidence = $TrimmedString -eq $Value -or ($TrimmedString.Length -le 160 -and $TrimmedString -match "(^|\s)$EscapedValue(\s|$)")
        $LooksLikeNestedCommand = $String -match '(?i)\b(taskkill|cmd(?:\.exe)?|powershell(?:\.exe)?|reg(?:\.exe)?|regsvr32(?:\.exe)?|msiexec(?:\.exe)?|rundll32(?:\.exe)?)\b'
        if (-not ($IsKnownSwitch -or $HasParsingEvidence -or ($IsStandaloneEvidence -and -not $LooksLikeNestedCommand))) {
          $RejectedSwitches.Add([pscustomobject]@{
              Switch   = $Value
              Reason   = 'Internal command-line or non-installer switch evidence'
              Evidence = $String
            })
          continue
        }
        if (-not $Seen.Add($Value)) { continue }
        $Evidence = @($Strings | Where-Object { $_ -like "*$Value*" } | Select-Object -First 5)
        $Switches.Add([pscustomobject]@{
            Switch              = $Value
            Name                = $Name
            IsDefaultNsisSwitch = $DefaultSwitches.Contains($Name)
            IsScopeSwitch       = $ScopeSwitches.Contains($Name)
            IsSilentSwitch      = $SilentSwitches.Contains($Name)
            IsTauriSwitch       = $IsTauriSwitch
            Purpose             = if ($IsTauriSwitch) { $TauriSwitchPurposes[$Name] } else { $null }
            IsCustomCandidate   = -not $DefaultSwitches.Contains($Name)
            Evidence            = $Evidence
          })
      }
    }

    $AdditionalSwitches = @($Switches | Where-Object { $_.IsCustomCandidate } | Select-Object -ExpandProperty Switch)

    $Warnings = [System.Collections.Generic.List[string]]::new()
    $Warnings.Add('Switch extraction is static string evidence. Confirm switch control-flow in the NSIS script or a VM before using custom switches in manifests.')
    if ($TauriInfo.IsTauri) {
      $Warnings.Add('Tauri /P is passive installation with progress; /R launches the application after installation, while /UPDATE and /ARGS are internal update/run arguments rather than general manifest switches.')
    }

    [pscustomobject]@{
      Path                       = (Get-Item -LiteralPath $Path -Force).FullName
      InstallerType              = 'nullsoft'
      Family                     = 'NSIS/Nullsoft'
      IsTauri                    = $TauriInfo.IsTauri
      TauriInstallerMode         = $TauriInfo.InstallerMode
      Switches                   = $Switches.ToArray()
      TauriSwitches              = @($Switches | Where-Object { $_.IsTauriSwitch })
      AdditionalSwitches         = $AdditionalSwitches
      ScopeSwitches              = @($Switches | Where-Object { $_.IsScopeSwitch } | Select-Object -ExpandProperty Switch)
      SilentSwitches             = @($Switches | Where-Object { $_.IsSilentSwitch } | Select-Object -ExpandProperty Switch)
      CommandLineParsingEvidence = $ParsingMarkers
      RejectedSwitchCandidates   = $RejectedSwitches.ToArray()
      Diagnostics                = @(ConvertTo-InstallerDiagnostic -InputObject @([object[]]$Warnings.ToArray()) -Source 'NSISSimulation' -Kind Incomplete -Areas Metadata)
    }
  }
}

function Read-AdditionalInstallerSwitchesFromNSIS {
  <#
  .SYNOPSIS
    Read non-default command-line switch candidates from a Nullsoft installer
  .PARAMETER Path
    The path to the NSIS installer
  #>
  [OutputType([string[]])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the NSIS installer')]
    [string]$Path
  )

  process {
    (Get-NSISInstallerSwitchInfo -Path $Path).AdditionalSwitches
  }
}

function Get-ElectronBuilderNSISArchitecture {
  <#
  .SYNOPSIS
    Infer the preferred WinGet architecture from electron-builder app package files
  .PARAMETER Architectures
    The detected electron-builder app package architectures
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The detected electron-builder app package architectures')]
    [string[]]$Architectures
  )

  # electron-builder universal installers with x86 payloads are x86-compatible,
  if ($Architectures -contains 'x86') { return 'x86' }
  if ($Architectures -contains 'x64') { return 'x64' }
  if ($Architectures -contains 'arm64') { return 'arm64' }
  return $null
}

function Get-ElectronBuilderNSISDetection {
  <#
  .SYNOPSIS
    Detect electron-builder payload evidence from simulated NSIS state
  .PARAMETER State
    The mutable NSIS execution state, including the caller's TargetArchitecture.
  .PARAMETER Strings
    Plain strings recovered from the NSIS strings block
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The mutable NSIS execution state')]
    [pscustomobject]$State,

    [Parameter(Mandatory, HelpMessage = 'Plain strings recovered from the NSIS strings block')]
    [string[]]$Strings
  )

  # electron-builder's architecture payload names are compiler-generated format
  # evidence; generic Electron strings or `--updated` alone are insufficient.
  Import-NSISManagedEngine
  $Analysis = [Dumplings.InstallerParsers.NSIS.NsisFormatEngine]::AnalyzeElectronBuilder($State.Files, $Strings)
  $OrderedArchitectures = [string[]]@($Analysis.Architectures)
  $AppPackageEvidence = [string[]]@($Analysis.AppPackageFiles)
  $HasDualScopeUi = [bool]$Analysis.HasDualScopeUi
  $PortableInfo = Get-NSISPortableLauncherInfo -State $State

  # These names are emitted by extractAppPackage.nsh for APP_32, APP_64, and
  # APP_ARM64. Check the entry's payload architecture, not whether Windows could
  # emulate a different payload or run the common x86 NSIS launcher.
  $Diagnostics = [System.Collections.Generic.List[object]]::new()
  $RequestedArchitecture = [string]$State.TargetArchitecture
  if ($OrderedArchitectures.Count -gt 0 -and -not [string]::IsNullOrWhiteSpace($RequestedArchitecture) -and
    $OrderedArchitectures -notcontains $RequestedArchitecture) {
    $Diagnostics.Add((New-InstallerDiagnostic -Id 'NSIS.ElectronBuilder.ArchitectureMismatch' -Source 'NSIS' -Message "The electron-builder installer packages '$($OrderedArchitectures -join ', ')' application architecture(s), not the requested '$RequestedArchitecture' installer-entry architecture." -Kind Mismatch -Areas Metadata, Installability -AffectedFields Architecture -Evidence ([ordered]@{
            RequestedArchitecture  = $RequestedArchitecture
            SupportedArchitectures = [string[]]$OrderedArchitectures
            AppPackageFiles        = [string[]]@($AppPackageEvidence)
          })))
  }

  return [pscustomobject]@{
    IsElectronBuilder = $OrderedArchitectures.Count -gt 0
    IsPortable        = $PortableInfo.IsPortable
    PortableEvidence  = [string[]]$PortableInfo.Evidence
    Architectures     = $OrderedArchitectures
    AppPackageFiles   = $AppPackageEvidence
    HasUpdatedSwitch  = [bool]$Analysis.HasUpdatedSwitch
    HasDualScopeUi    = $HasDualScopeUi
    Diagnostics       = [object[]]$Diagnostics.ToArray()
  }
}

function Test-ElectronBuilder {
  <#
  .SYNOPSIS
    Test whether a Nullsoft installer was built by electron-builder
  .PARAMETER Path
    The path to the NSIS installer
  #>
  [OutputType([bool])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the NSIS installer')]
    [string]$Path
  )

  process {
    $Simulation = Invoke-NSISStaticSimulation -Path $Path
    $Strings = Get-NSISPlainStrings -State $Simulation.State
    return (Get-ElectronBuilderNSISDetection -State $Simulation.State -Strings $Strings).IsElectronBuilder
  }
}

function Get-ElectronBuilderNSISInfo {
  <#
  .SYNOPSIS
    Get static electron-builder traits from a Nullsoft installer
  .PARAMETER Path
    The path to the NSIS installer
  .PARAMETER Architecture
    Installer-entry architecture to compare with the compiled application payloads.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the NSIS installer')]
    [string]$Path,
    [ValidateSet('x86', 'x64', 'arm64')]
    [string]$Architecture
  )

  process {
    $Arguments = @{ Path = $Path }
    if ($PSBoundParameters.ContainsKey('Architecture')) { $Arguments.Architecture = $Architecture }
    $Simulation = Invoke-NSISStaticSimulation @Arguments
    $State = $Simulation.State
    $Strings = Get-NSISPlainStrings -State $State
    $Detection = Get-ElectronBuilderNSISDetection -State $State -Strings $Strings
    $Architectures = @($Detection.Architectures)

    # Prefer explicit dual-scope UI evidence unless .onInit proved the template
    # overrides one scope or truncated control flow left scope unresolved.
    $HasOverriddenScope = $State.PSObject.Properties['ScopeOverrideInfo'] -and $null -ne $State.ScopeOverrideInfo
    $ScopeUnresolved = $State.Metadata.UnresolvedFields -contains 'Scope'
    $EffectiveHasDualScopeUi = if ($HasOverriddenScope -or $ScopeUnresolved) { $false } else { [bool]$Detection.HasDualScopeUi }
    [string[]]$SupportedScopes = @()
    if ($HasOverriddenScope) {
      $SupportedScopes = [string[]]@($State.ScopeOverrideInfo.EffectiveScope)
    } elseif (-not $ScopeUnresolved) {
      if ($EffectiveHasDualScopeUi) {
        $SupportedScopes = [string[]]@('user', 'machine')
      } elseif ($State.Metadata.Scope -eq 'machine') {
        $SupportedScopes = [string[]]@('machine')
      } else {
        $SupportedScopes = [string[]]@('user')
      }
    }

    [pscustomobject]@{
      Path                   = (Get-Item -Path $Path -Force).FullName
      InstallerType          = 'exe'
      Family                 = 'electron-builder'
      IsElectronBuilder      = $Detection.IsElectronBuilder
      IsPortable             = $Detection.IsPortable
      Architectures          = @($Architectures)
      Architecture           = if ($Architectures.Count -gt 0) { Get-ElectronBuilderNSISArchitecture -Architectures @($Architectures) } else { $null }
      SupportedScopes        = [string[]]$SupportedScopes
      SupportsUserScope      = $SupportedScopes -contains 'user'
      SupportsMachineScope   = $SupportedScopes -contains 'machine'
      SupportsDualScope      = $SupportedScopes.Count -gt 1
      ProductCode            = $State.Metadata.ProductCode
      DisplayName            = $State.Metadata.DisplayName
      DisplayVersion         = $State.Metadata.DisplayVersion
      Publisher              = $State.Metadata.Publisher
      DefaultInstallLocation = $State.Metadata.DefaultInstallLocation
      UnresolvedFields       = [string[]]$State.Metadata.UnresolvedFields
      Diagnostics            = @(Merge-InstallerDiagnostics -Diagnostic @($State.Metadata.Diagnostics, $Detection.Diagnostics))
      Evidence               = [pscustomobject]@{
        AppPackageFiles  = $Detection.AppPackageFiles
        HasUpdatedSwitch = $Detection.HasUpdatedSwitch
        HasDualScopeUi   = if ($HasOverriddenScope) { $false } else { [bool]$Detection.HasDualScopeUi }
        PortableEvidence = [string[]]$Detection.PortableEvidence
      }
    }
  }
}

# Simulation helpers remain callable by the public facade and extraction layer.
