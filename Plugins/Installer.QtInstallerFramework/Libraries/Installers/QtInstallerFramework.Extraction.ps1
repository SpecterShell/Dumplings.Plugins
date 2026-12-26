# SPDX-License-Identifier: GPL-3.0-or-later

function Test-QtInstallerFrameworkJavaScriptText {
  <#
  .SYNOPSIS
    Identify a named Qt IFW controller or component JavaScript resource.
  .PARAMETER Text
    Decoded resource text. The caller retains ownership of the source bytes.
  .PARAMETER Source
    RCC or package resource path used as filename evidence.
  #>
  [OutputType([bool])]
  param (
    [Parameter(Mandatory)]
    [AllowEmptyString()]
    [string]$Text,

    [Parameter(Mandatory)]
    [string]$Source
  )

  if ($Source -match '(?i)\.(?:js|qs)$') { return $true }
  return $Text -match '(?m)^\s*function\s+(?:Controller|Component)\s*\('
}

function ConvertFrom-QtInstallerFrameworkJavaScriptStringLiteral {
  <#
  .SYNOPSIS
    Decode one bounded JavaScript single- or double-quoted string literal without executing code.
  .PARAMETER Expression
    Complete quoted literal, including its opening and closing quote.
  .OUTPUTS
    An object containing Success and Value. Unsupported escapes return Success=false.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)]
    [string]$Expression
  )

  if ($Expression.Length -lt 2) { return [pscustomobject]@{ Success = $false; Value = $null } }
  $Quote = $Expression[0]
  if (($Quote -ne [char]39 -and $Quote -ne [char]34) -or $Expression[$Expression.Length - 1] -ne $Quote) {
    return [pscustomobject]@{ Success = $false; Value = $null }
  }

  $Builder = [System.Text.StringBuilder]::new($Expression.Length - 2)
  for ($Index = 1; $Index -lt ($Expression.Length - 1); $Index++) {
    $Character = $Expression[$Index]
    if ($Character -ne [char]92) {
      # An unescaped matching quote before the final delimiter means this is a compound expression,
      # not one complete string literal (for example, "a" + "b").
      if ($Character -eq $Quote) { return [pscustomobject]@{ Success = $false; Value = $null } }
      $null = $Builder.Append($Character)
      continue
    }

    $Index++
    if ($Index -ge ($Expression.Length - 1)) { return [pscustomobject]@{ Success = $false; Value = $null } }
    $Escape = $Expression[$Index]
    switch ($Escape) {
      "'" { $null = $Builder.Append([char]39) }
      '"' { $null = $Builder.Append([char]34) }
      '\' { $null = $Builder.Append([char]92) }
      'b' { $null = $Builder.Append([char]8) }
      'f' { $null = $Builder.Append([char]12) }
      'n' { $null = $Builder.Append("`n") }
      'r' { $null = $Builder.Append("`r") }
      't' { $null = $Builder.Append("`t") }
      'v' { $null = $Builder.Append([char]11) }
      '0' {
        if (($Index + 1) -lt ($Expression.Length - 1) -and [char]::IsDigit($Expression[$Index + 1])) {
          return [pscustomobject]@{ Success = $false; Value = $null }
        }
        $null = $Builder.Append([char]0)
      }
      'x' {
        if (($Index + 2) -ge $Expression.Length) { return [pscustomobject]@{ Success = $false; Value = $null } }
        $Hex = $Expression.Substring($Index + 1, 2)
        if ($Hex -notmatch '^[0-9A-Fa-f]{2}$') { return [pscustomobject]@{ Success = $false; Value = $null } }
        $null = $Builder.Append([char][Convert]::ToUInt16($Hex, 16))
        $Index += 2
      }
      'u' {
        if (($Index + 4) -ge $Expression.Length) { return [pscustomobject]@{ Success = $false; Value = $null } }
        $Hex = $Expression.Substring($Index + 1, 4)
        if ($Hex -notmatch '^[0-9A-Fa-f]{4}$') { return [pscustomobject]@{ Success = $false; Value = $null } }
        $null = $Builder.Append([char][Convert]::ToUInt16($Hex, 16))
        $Index += 4
      }
      default { return [pscustomobject]@{ Success = $false; Value = $null } }
    }
  }

  return [pscustomobject]@{ Success = $true; Value = $Builder.ToString() }
}

function Resolve-QtInstallerFrameworkJavaScriptValue {
  <#
  .SYNOPSIS
    Resolve a JavaScript expression only when it is a literal, known variable, or known IFW value.
  .PARAMETER Expression
    Verbatim right-hand-side expression from one assignment.
  .PARAMETER VariableState
    Case-sensitive map of assignments resolved earlier in source order.
  .PARAMETER InstallerValues
    Values recovered from installer config.xml and available through installer.value().
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)]
    [string]$Expression,

    [Parameter(Mandatory)]
    [System.Collections.Generic.Dictionary[string, object]]$VariableState,

    [Parameter(Mandatory)]
    [System.Collections.IDictionary]$InstallerValues
  )

  $Candidate = $Expression.Trim()
  if ($Candidate.Length -ge 2 -and $Candidate[0] -in @([char]39, [char]34)) {
    $StringValue = ConvertFrom-QtInstallerFrameworkJavaScriptStringLiteral -Expression $Candidate
    if ($StringValue.Success) {
      return [pscustomobject]@{ IsResolved = $true; Value = $StringValue.Value; ValueType = 'String'; ResolutionSource = 'Literal' }
    }
  }
  if ($Candidate -ceq 'true' -or $Candidate -ceq 'false') {
    return [pscustomobject]@{ IsResolved = $true; Value = ($Candidate -ceq 'true'); ValueType = 'Boolean'; ResolutionSource = 'Literal' }
  }
  if ($Candidate -ceq 'null') {
    return [pscustomobject]@{ IsResolved = $true; Value = $null; ValueType = 'Null'; ResolutionSource = 'Literal' }
  }
  if ($Candidate -match '^[+-]?0[xX](?<hex>[0-9A-Fa-f]+)$') {
    try {
      $HexValue = [Convert]::ToInt64($Matches.hex, 16)
      if ($Candidate[0] -eq '-') { $HexValue = - $HexValue }
      return [pscustomobject]@{ IsResolved = $true; Value = $HexValue; ValueType = 'Number'; ResolutionSource = 'Literal' }
    } catch {
      # Oversized numeric literals remain unresolved instead of failing the complete installer parse.
    }
  }
  if ($Candidate -match '^[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?$') {
    $Integer = [int64]0
    if ($Candidate -match '^[+-]?\d+$' -and [int64]::TryParse($Candidate, [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture, [ref]$Integer)) {
      return [pscustomobject]@{ IsResolved = $true; Value = $Integer; ValueType = 'Number'; ResolutionSource = 'Literal' }
    }
    $Number = [double]0
    if ([double]::TryParse($Candidate, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$Number)) {
      return [pscustomobject]@{ IsResolved = $true; Value = $Number; ValueType = 'Number'; ResolutionSource = 'Literal' }
    }
  }
  if ($Candidate -match '^(?<receiver>installer|component)\.value\(\s*(?<name>["''][^"'']*["''])\s*\)$') {
    $NameValue = ConvertFrom-QtInstallerFrameworkJavaScriptStringLiteral -Expression $Matches.name
    if ($NameValue.Success -and $InstallerValues.Contains([string]$NameValue.Value)) {
      return [pscustomobject]@{ IsResolved = $true; Value = $InstallerValues[[string]$NameValue.Value]; ValueType = 'String'; ResolutionSource = "$($Matches.receiver).value/config.xml" }
    }
  }
  if ($Candidate -match '^(?:this\.)?[A-Za-z_$][A-Za-z0-9_$]*(?:\.[A-Za-z_$][A-Za-z0-9_$]*)*$' -and $VariableState.ContainsKey($Candidate)) {
    $PriorValue = $VariableState[$Candidate]
    if ($PriorValue.IsResolved) {
      return [pscustomobject]@{ IsResolved = $true; Value = $PriorValue.Value; ValueType = $PriorValue.ValueType; ResolutionSource = "Variable:$Candidate" }
    }
  }

  return [pscustomobject]@{ IsResolved = $false; Value = $null; ValueType = $null; ResolutionSource = $null }
}

function Get-QtInstallerFrameworkJavaScriptVariableAssignment {
  <#
  .SYNOPSIS
    Index conservative, single-line JavaScript assignments in source order.
  .PARAMETER Text
    Verbatim JavaScript source. It is not modified or executed.
  .PARAMETER InstallerValues
    Values recovered from installer config.xml for safe installer.value() resolution.
  .OUTPUTS
    Assignment records with the raw expression and an optional statically resolved value.
  #>
  [OutputType([pscustomobject[]])]
  param (
    [Parameter(Mandatory)]
    [string]$Text,

    [Parameter(Mandatory)]
    [System.Collections.IDictionary]$InstallerValues
  )

  Import-QtInstallerFrameworkManaged
  return [Dumplings.InstallerParsers.QtInstallerFramework.QtIfwJavaScriptAnalyzer]::GetVariableAssignments(
    $Text,
    $InstallerValues,
    $QTIFW_MAX_JAVASCRIPT_ASSIGNMENT_COUNT
  )
}

function Get-QtInstallerFrameworkJavaScriptInfo {
  <#
  .SYNOPSIS
    Project verbatim Qt IFW scripts with an assistive variable index and review instructions.
  .PARAMETER TextResource
    Named text resources recovered from RCC and package metadata.
  .PARAMETER InstallerValues
    Raw installer config values that form the initial Qt IFW variable state.
  #>
  [OutputType([pscustomobject[]])]
  param (
    [Parameter(Mandatory)]
    [AllowEmptyCollection()]
    [object[]]$TextResource,

    [Parameter(Mandatory)]
    [System.Collections.IDictionary]$InstallerValues
  )

  $Scripts = [System.Collections.Generic.List[object]]::new()
  $Seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
  $TotalCharacters = 0
  foreach ($Resource in $TextResource) {
    $Text = [string]$Resource.Text
    $Source = [string]$Resource.Source
    if ($Resource.Kind -ne 'JavaScript' -and -not (Test-QtInstallerFrameworkJavaScriptText -Text $Text -Source $Source)) { continue }
    if (-not $Seen.Add("$Source`0$Text")) { continue }

    $TotalCharacters += $Text.Length
    if ($TotalCharacters -gt $QTIFW_MAX_JAVASCRIPT_TOTAL_CHARACTERS) {
      throw "The Qt Installer Framework JavaScript resources exceed the $QTIFW_MAX_JAVASCRIPT_TOTAL_CHARACTERS-character limit"
    }
    if ($Scripts.Count -ge $QTIFW_MAX_JAVASCRIPT_RESOURCE_COUNT) {
      throw "The Qt Installer Framework installer contains more than $QTIFW_MAX_JAVASCRIPT_RESOURCE_COUNT JavaScript resources"
    }

    $Role = if ($Text -match '(?m)^\s*function\s+Controller\s*\(') {
      'Controller'
    } elseif ($Text -match '(?m)^\s*function\s+Component\s*\(' -or $Source -match '(?i)(?:^|[/\\])installscript\.(?:js|qs)$') {
      'Component'
    } elseif ($InstallerValues.Contains('ControlScript') -and $Source -match "(?i)(?:^|[/\\])$([regex]::Escape([string]$InstallerValues['ControlScript']))(?:\.(?:js|qs))?$") {
      'Controller'
    } else {
      'Unknown'
    }

    $Scripts.Add([pscustomobject][ordered]@{
        Source              = $Source
        Role                = $Role
        RawJavaScript       = $Text
        VariableAssignments = @(Get-QtInstallerFrameworkJavaScriptVariableAssignment -Text $Text -InstallerValues $InstallerValues)
      })
  }

  return $Scripts.ToArray()
}

function Get-QtInstallerFrameworkMetadataBundle {
  <#
  .SYNOPSIS
    Scan IFW metadata segments and non-archive collection resources once for XML and text evidence.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)][pscustomobject]$Layout,
    [AllowEmptyCollection()][object[]]$Collection,
    [string]$PackageIndexRoute = 'resource-collection-v1',
    [System.IO.Stream]$Stream,
    [bool]$CollectXml = $true,
    [bool]$CollectText = $true
  )

  Import-QtInstallerFrameworkManaged
  $OwnsStream = -not $PSBoundParameters.ContainsKey('Stream')
  if ($OwnsStream) { $Stream = [System.IO.File]::Open((Get-Item -Path $Path -Force).FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite) }
  try {
    $Collections = if ($PSBoundParameters.ContainsKey('Collection')) { @($Collection) } elseif ($PackageIndexRoute -eq 'resource-collection-v1') { @(Get-QtInstallerFrameworkResourceCollection -Path $Path -Layout $Layout -Stream $Stream) } else { @() }
    $MetaSegments = [Collections.Generic.List[Dumplings.InstallerParsers.QtInstallerFramework.QtIfwRange]]::new()
    foreach ($Segment in @($Layout.MetaResourceSegments)) {
      if ($Segment -is [Dumplings.InstallerParsers.QtInstallerFramework.QtIfwRange]) {
        $MetaSegments.Add($Segment)
      } else {
        $MetaSegments.Add([Dumplings.InstallerParsers.QtInstallerFramework.QtIfwRange]::new([int64]$Segment.Start, [int64]$Segment.Length))
      }
    }

    $ExtraResources = [Collections.Generic.List[Dumplings.InstallerParsers.QtInstallerFramework.QtIfwExtraResourceInput]]::new()
    foreach ($CollectionItem in $Collections) {
      foreach ($Resource in @($CollectionItem.Resources)) {
        if ([string]$Resource.Name -match $QTIFW_PACKAGE_ARCHIVE_PATTERN) { continue }
        $ExtraResources.Add([Dumplings.InstallerParsers.QtInstallerFramework.QtIfwExtraResourceInput]::new(
            "$($CollectionItem.Name)/$($Resource.Name)",
            [int64]$Resource.Segment.Start,
            [int64]$Resource.Segment.Length
          ))
      }
    }

    return [Dumplings.InstallerParsers.QtInstallerFramework.QtIfwMetadataScanner]::ScanAll(
      $Stream,
      $MetaSegments.ToArray(),
      $ExtraResources.ToArray(),
      $CollectXml,
      $CollectText,
      $QTIFW_MAX_RESOURCE_COUNT,
      $QTIFW_MAX_BYTE_ARRAY_LENGTH,
      $QTIFW_MAX_XML_SCAN_BYTES,
      $QTIFW_MAX_TEXT_EVIDENCE_BYTES
    )
  } finally {
    if ($OwnsStream) { $Stream.Dispose() }
  }
}

function Get-QtInstallerFrameworkMetadataResource {
  <#
  .SYNOPSIS
    Extract Qt Installer Framework metadata resources from the IFW binary-content area
  .PARAMETER Path
    The path to the Qt Installer Framework installer
  .PARAMETER Layout
    The parsed IFW binary-content layout
  #>
  [OutputType([pscustomobject[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The path to the Qt Installer Framework installer')]
    [string]$Path,

    [Parameter(Mandatory, HelpMessage = 'The parsed IFW binary-content layout')]
    [pscustomobject]$Layout,

    [AllowEmptyCollection()][object[]]$Collection,

    [string]$PackageIndexRoute = 'resource-collection-v1',

    [System.IO.Stream]$Stream
  )

  $ScanParams = @{ Path = $Path; Layout = $Layout; PackageIndexRoute = $PackageIndexRoute; CollectXml = $true; CollectText = $false }
  if ($PSBoundParameters.ContainsKey('Collection')) { $ScanParams.Collection = $Collection }
  if ($PSBoundParameters.ContainsKey('Stream')) { $ScanParams.Stream = $Stream }
  return (Get-QtInstallerFrameworkMetadataBundle @ScanParams).XmlResources
}

function Get-QtInstallerFrameworkMetadataTextResource {
  <#
  .SYNOPSIS
    Extract text evidence resources from the IFW binary-content metadata area
  .PARAMETER Path
    The path to the Qt Installer Framework installer
  .PARAMETER Layout
    The parsed IFW binary-content layout
  #>
  [OutputType([pscustomobject[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The path to the Qt Installer Framework installer')]
    [string]$Path,

    [Parameter(Mandatory, HelpMessage = 'The parsed IFW binary-content layout')]
    [pscustomobject]$Layout,

    [AllowEmptyCollection()][object[]]$Collection,

    [string]$PackageIndexRoute = 'resource-collection-v1',

    [System.IO.Stream]$Stream
  )

  $ScanParams = @{ Path = $Path; Layout = $Layout; PackageIndexRoute = $PackageIndexRoute; CollectXml = $false; CollectText = $true }
  if ($PSBoundParameters.ContainsKey('Collection')) { $ScanParams.Collection = $Collection }
  if ($PSBoundParameters.ContainsKey('Stream')) { $ScanParams.Stream = $Stream }
  return (Get-QtInstallerFrameworkMetadataBundle @ScanParams).TextResources
}

function Resolve-QtInstallerFrameworkExtractionPath {
  <#
  .SYNOPSIS
    Resolve an IFW resource path while preventing extraction outside the destination
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The extraction destination directory')]
    [string]$DestinationPath,

    [Parameter(Mandatory, HelpMessage = 'The relative resource path')]
    [string]$RelativePath
  )

  return Resolve-SafeExtractionPath -DestinationPath $DestinationPath -RelativePath $RelativePath
}

function Test-QtInstallerFrameworkExtractionMatch {
  <#
  .SYNOPSIS
    Test an IFW resource path against an extraction selector
  #>
  [OutputType([bool])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The resource path')]
    [string]$Path,

    [Parameter(Mandatory, HelpMessage = 'The file name or wildcard pattern')]
    [string]$Name
  )

  return Test-ExtractionPattern -Path $Path -Pattern $Name
}

function Write-QtInstallerFrameworkBuffer {
  <#
  .SYNOPSIS
    Write a bounded IFW resource buffer to a validated output path
  #>
  [OutputType([System.IO.FileInfo])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The resource bytes')]
    [byte[]]$Bytes,

    [Parameter(Mandatory, HelpMessage = 'The destination directory')]
    [string]$DestinationPath,

    [Parameter(Mandatory, HelpMessage = 'The relative output path')]
    [string]$RelativePath
  )

  $OutputPath = Resolve-QtInstallerFrameworkExtractionPath -DestinationPath $DestinationPath -RelativePath $RelativePath
  $null = New-Item -Path ([System.IO.Path]::GetDirectoryName($OutputPath)) -ItemType Directory -Force
  [System.IO.File]::WriteAllBytes($OutputPath, $Bytes)
  return Get-Item -Path $OutputPath -Force
}

function Copy-QtInstallerFrameworkSegment {
  <#
  .SYNOPSIS
    Copy an IFW file segment to another stream without loading it into memory
  #>
  [OutputType([long])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The installer file stream')]
    [System.IO.Stream]$SourceStream,

    [Parameter(Mandatory, HelpMessage = 'The source segment')]
    [pscustomobject]$Segment,

    [Parameter(Mandatory, HelpMessage = 'The destination stream')]
    [System.IO.Stream]$DestinationStream
  )

  $Range = New-BoundedReadStream -Stream $SourceStream -Offset $Segment.Start -Length $Segment.Length -LeaveOpen
  try { return Copy-BoundedStream -Source $Range -Destination $DestinationStream -MaximumBytes $Segment.Length -ExpectedBytes $Segment.Length }
  finally { $Range.Dispose() }
}

function Read-QtInstallerFrameworkRepositoryManifest {
  <#
  .SYNOPSIS
    Read a bounded local Qt IFW repository Updates.xml document.
  .PARAMETER Path
    Repository directory or explicit Updates.xml path. Network URLs are intentionally unsupported.
  #>
  [OutputType([pscustomobject])]
  param ([Parameter(Mandatory)][string]$Path)

  $Resolved = Resolve-InstallerFileSystemPath -Path $Path
  $UpdatesPath = if (Test-Path -LiteralPath $Resolved -PathType Container) { Join-Path $Resolved 'Updates.xml' } else { $Resolved }
  $UpdatesPath = Resolve-InstallerFileSystemPath -Path $UpdatesPath -PathType Leaf
  $File = Get-Item -LiteralPath $UpdatesPath -Force -ErrorAction Stop
  if ($File.Length -gt $QTIFW_MAX_XML_SCAN_BYTES) { throw "Qt IFW repository metadata exceeds the $QTIFW_MAX_XML_SCAN_BYTES-byte limit: $UpdatesPath" }
  $Document = Read-QtInstallerFrameworkXml -Path $UpdatesPath -MaximumCharacters $QTIFW_MAX_XML_SCAN_BYTES
  if ($Document.DocumentElement.LocalName -ne 'Updates') { throw "The Qt IFW repository metadata root is not Updates: $UpdatesPath" }
  $Resource = [pscustomobject]@{ Xml = $Document; Root = 'Updates'; Source = $UpdatesPath }
  [pscustomobject][ordered]@{
    RootPath = (Get-Item -LiteralPath ([IO.Path]::GetDirectoryName($UpdatesPath)) -Force).FullName
    Path     = $UpdatesPath
    Packages = [object[]]@(Get-QtInstallerFrameworkPackageManifestInfo -Resource @($Resource) -SourceKind Repository)
  }
}

function Resolve-QtInstallerFrameworkExternalPackageSource {
  <#
  .SYNOPSIS
    Resolve caller-provided repository roots and package files to bounded local archives.
  .PARAMETER RepositoryPath
    Local Qt IFW repository roots or Updates.xml files.
  .PARAMETER PackagePath
    Explicit package archive files or directories containing package archives.
  .PARAMETER PackageMetadata
    Embedded package declarations used to resolve explicit package directories.
  .OUTPUTS
    Resolved archive path, package name, declared archive name, and evidence source.
  #>
  [OutputType([pscustomobject[]])]
  param (
    [string[]]$RepositoryPath,
    [string[]]$PackagePath,
    [object[]]$PackageMetadata = @()
  )

  $Sources = [Collections.Generic.List[object]]::new()
  $Seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $AddSource = {
    param([string]$Candidate, [string]$PackageName, [string]$ArchiveName, [string]$SourceKind)
    if (-not (Test-Path -LiteralPath $Candidate -PathType Leaf)) { return }
    $ResolvedCandidate = (Get-Item -LiteralPath $Candidate -Force).FullName
    if ([string]$ResolvedCandidate -notmatch $QTIFW_PACKAGE_ARCHIVE_PATTERN -or -not $Seen.Add($ResolvedCandidate)) { return }
    $Sources.Add([pscustomobject][ordered]@{
        Path        = $ResolvedCandidate
        PackageName = $PackageName
        ArchiveName = if ([string]::IsNullOrWhiteSpace($ArchiveName)) { [IO.Path]::GetFileName($ResolvedCandidate) } else { $ArchiveName }
        SourceKind  = $SourceKind
      })
  }

  foreach ($RepositoryItem in @($RepositoryPath)) {
    if ([string]::IsNullOrWhiteSpace($RepositoryItem)) { continue }
    $Repository = Read-QtInstallerFrameworkRepositoryManifest -Path $RepositoryItem
    foreach ($Package in @($Repository.Packages)) {
      foreach ($Reference in @($Package.ArchiveReferences)) {
        $RelativePath = ([string]$Reference.RelativePath).Replace('/', [IO.Path]::DirectorySeparatorChar)
        $Candidate = [IO.Path]::GetFullPath((Join-Path $Repository.RootPath $RelativePath))
        $RootPrefix = $Repository.RootPath.TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar) + [IO.Path]::DirectorySeparatorChar
        if (-not $Candidate.StartsWith($RootPrefix, [StringComparison]::OrdinalIgnoreCase)) {
          throw "Qt IFW repository archive path escapes its repository root: $($Reference.RelativePath)"
        }
        & $AddSource $Candidate $Package.Name $Reference.Name 'Repository'
      }
    }
  }

  foreach ($PackageItem in @($PackagePath)) {
    if ([string]::IsNullOrWhiteSpace($PackageItem)) { continue }
    $ResolvedPackageItem = Resolve-InstallerFileSystemPath -Path $PackageItem
    if (Test-Path -LiteralPath $ResolvedPackageItem -PathType Leaf) {
      & $AddSource $ResolvedPackageItem $null ([IO.Path]::GetFileName($ResolvedPackageItem)) 'ExplicitPackage'
      continue
    }
    $Directory = (Get-Item -LiteralPath $ResolvedPackageItem -Force).FullName
    if ($PackageMetadata.Count -gt 0) {
      foreach ($Package in @($PackageMetadata)) {
        foreach ($Reference in @($Package.ArchiveReferences)) {
          foreach ($RelativePath in @($Reference.RelativePath, $Reference.VersionedName, $Reference.Name)) {
            if ([string]::IsNullOrWhiteSpace([string]$RelativePath)) { continue }
            $Candidate = [IO.Path]::GetFullPath((Join-Path $Directory ([string]$RelativePath).Replace('/', [IO.Path]::DirectorySeparatorChar)))
            $RootPrefix = $Directory.TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar) + [IO.Path]::DirectorySeparatorChar
            if ($Candidate.StartsWith($RootPrefix, [StringComparison]::OrdinalIgnoreCase)) { & $AddSource $Candidate $Package.Name $Reference.Name 'ExplicitPackageDirectory' }
          }
        }
      }
    } else {
      $VisitedFileCount = 0
      $CandidateFileCount = 0
      foreach ($CandidatePath in [IO.Directory]::EnumerateFiles($Directory, '*', [IO.SearchOption]::AllDirectories)) {
        $VisitedFileCount++
        if ($VisitedFileCount -gt $QTIFW_MAX_EXPANDED_FILES) { throw "The Qt IFW external package directory contains more than $QTIFW_MAX_EXPANDED_FILES files" }
        $CandidateFile = [IO.FileInfo]::new($CandidatePath)
        if ($CandidateFile.Name -notmatch $QTIFW_PACKAGE_ARCHIVE_PATTERN) { continue }
        $CandidateFileCount++
        if ($CandidateFileCount -gt $QTIFW_MAX_RESOURCE_COUNT) { throw "The Qt IFW external package directory contains more than $QTIFW_MAX_RESOURCE_COUNT archives" }
        & $AddSource $CandidateFile.FullName $CandidateFile.Directory.Name $CandidateFile.Name 'ExplicitPackageDirectory'
      }
    }
  }
  return $Sources.ToArray()
}

function Open-QtInstallerFrameworkPackageArchive {
  <#
  .SYNOPSIS
    Open one Qt IFW package archive through the source-defined suffix route.
  .DESCRIPTION
    Qt IFW's libarchive backend treats gzip, bzip2, and xz as filters around a TAR archive. SharpCompress's generic factory does not consistently recurse through those filters, so this helper unwraps the filter into a bounded seekable stream before opening the TAR catalog. A .qbsp file is a 7z archive with a Qt-specific suffix.
  .PARAMETER Path
    Resolved package-archive path.
  .PARAMETER Stream
    Caller-owned seekable stream positioned at the start of an embedded package archive.
  .PARAMETER ArchiveName
    Archive file name used to select the suffix route when opening from Stream.
  .PARAMETER MaximumArchiveBytes
    Maximum decompressed TAR stream size before parsing archive entries.
  #>
  [CmdletBinding(DefaultParameterSetName = 'Path')]
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, ParameterSetName = 'Path')][string]$Path,
    [Parameter(Mandatory, ParameterSetName = 'Stream')][IO.Stream]$Stream,
    [Parameter(Mandatory, ParameterSetName = 'Stream')][string]$ArchiveName,
    [Parameter(Mandatory)][ValidateRange(1, [long]::MaxValue)][long]$MaximumArchiveBytes
  )

  Import-QtInstallerFrameworkSharpCompress
  $UsingStream = $PSCmdlet.ParameterSetName -eq 'Stream'
  $ResolvedPath = if (-not $UsingStream) { Resolve-InstallerFileSystemPath -Path $Path -PathType Leaf } else { $null }
  $LowerName = if ($UsingStream) { [IO.Path]::GetFileName($ArchiveName).ToLowerInvariant() } else { [IO.Path]::GetFileName($ResolvedPath).ToLowerInvariant() }
  $Filter = if ($LowerName.EndsWith('.tar.gz') -or $LowerName.EndsWith('.tgz')) {
    'GZip'
  } elseif ($LowerName.EndsWith('.tar.bz2') -or $LowerName.EndsWith('.tbz2')) {
    'BZip2'
  } elseif ($LowerName.EndsWith('.tar.xz') -or $LowerName.EndsWith('.txz')) {
    'Xz'
  } else {
    $null
  }

  if (-not $Filter) {
    $OpenedArchive = if ($UsingStream) {
      [SharpCompress.Archives.ArchiveFactory]::Open($Stream)
    } else {
      [SharpCompress.Archives.ArchiveFactory]::Open($ResolvedPath)
    }
    return [pscustomobject]@{
      Archive  = $OpenedArchive
      Source   = $null
      Filter   = $null
      Seekable = $null
      Format   = if ($LowerName.EndsWith('.qbsp')) { 'qbsp/7z' } else { [IO.Path]::GetExtension($LowerName).TrimStart('.') }
    }
  }

  $OwnedSource = if ($UsingStream) { $null } else { [IO.File]::Open($ResolvedPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite) }
  $InputStream = if ($UsingStream) { $Stream } else { $OwnedSource }
  try {
    $FilterStream = switch ($Filter) {
      'GZip' { [IO.Compression.GZipStream]::new($InputStream, [IO.Compression.CompressionMode]::Decompress, $true) }
      'BZip2' { New-InstallerDecompressionStream -Algorithm BZip2 -Stream $InputStream -LeaveOpen }
      'Xz' { [SharpCompress.Compressors.Xz.XZStream]::new($InputStream) }
    }
    try {
      $Seekable = New-InstallerSeekableStream -SourceStream $FilterStream -MaximumBytes $MaximumArchiveBytes
      try {
        $ReaderOptions = [SharpCompress.Readers.ReaderOptions]::new()
        $Archive = [SharpCompress.Archives.Tar.TarArchive]::Open($Seekable.Stream, $ReaderOptions)
        return [pscustomobject]@{
          Archive  = $Archive
          Source   = $OwnedSource
          Filter   = $FilterStream
          Seekable = $Seekable
          Format   = "tar.$($Filter.ToLowerInvariant())"
        }
      } catch {
        $Seekable.Dispose()
        throw
      }
    } catch {
      $FilterStream.Dispose()
      throw
    }
  } catch {
    if ($OwnedSource) { $OwnedSource.Dispose() }
    throw
  }
}

function Close-QtInstallerFrameworkPackageArchive {
  <#
  .SYNOPSIS
    Dispose a package archive and every owned filter or spill stream in dependency order.
  .PARAMETER Context
    Context returned by Open-QtInstallerFrameworkPackageArchive.
  #>
  param ([Parameter(Mandatory)][psobject]$Context)

  if ($Context.Archive) { $Context.Archive.Dispose() }
  if ($Context.Seekable) { $Context.Seekable.Dispose() }
  if ($Context.Filter) { $Context.Filter.Dispose() }
  if ($Context.Source) { $Context.Source.Dispose() }
}

function Expand-QtInstallerFrameworkPackageArchive {
  <#
  .SYNOPSIS
    Extract selected files from an IFW package archive using validated output paths
  #>
  [CmdletBinding(DefaultParameterSetName = 'Path')]
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, ParameterSetName = 'Path', HelpMessage = 'The path to the package archive')]
    [string]$Path,

    [Parameter(Mandatory, ParameterSetName = 'Stream', HelpMessage = 'The seekable package archive stream')]
    [IO.Stream]$Stream,

    [Parameter(Mandatory, ParameterSetName = 'Stream', HelpMessage = 'The archive name for suffix routing')]
    [string]$ArchiveName,

    [Parameter(Mandatory, HelpMessage = 'The destination directory')]
    [string]$DestinationPath,

    [Parameter(Mandatory, HelpMessage = 'The relative directory for expanded files')]
    [string]$RelativeRoot,

    [Parameter(Mandatory, HelpMessage = 'The file name or wildcard pattern')]
    [string]$Name,

    [ValidateSet('Prompt', 'Error', 'Skip', 'Overwrite', 'Rename')]
    [string]$CollisionAction = 'Rename',

    [AllowEmptyCollection()][System.Collections.Generic.ISet[string]]$ReservedPath,

    [Parameter(Mandatory, HelpMessage = 'The maximum number of expanded bytes')]
    [long]$MaximumExpandedBytes
  )

  Import-QtInstallerFrameworkManaged
  $UsingStream = $PSCmdlet.ParameterSetName -eq 'Stream'
  if (-not $UsingStream) { $Path = Resolve-InstallerFileSystemPath -Path $Path -PathType Leaf }
  $DestinationPath = Resolve-InstallerFileSystemPath -Path $DestinationPath -AllowNonexistent
  if (-not $ReservedPath) { $ReservedPath = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase) }
  $ArchiveContext = if ($UsingStream) {
    Open-QtInstallerFrameworkPackageArchive -Stream $Stream -ArchiveName $ArchiveName -MaximumArchiveBytes $QTIFW_MAX_EXPANDED_BYTES
  } else {
    Open-QtInstallerFrameworkPackageArchive -Path $Path -MaximumArchiveBytes $QTIFW_MAX_EXPANDED_BYTES
  }
  $Archive = $ArchiveContext.Archive
  try {
    $NormalizedPattern = $Name.Replace('\', '/')
    $MatchAll = $NormalizedPattern -ceq '*'
    $Wildcard = if (-not $MatchAll) {
      [System.Management.Automation.WildcardPattern]::new(
        $NormalizedPattern,
        [System.Management.Automation.WildcardOptions]::IgnoreCase -bor [System.Management.Automation.WildcardOptions]::Compiled
      )
    } else {
      $null
    }
    $NormalizedRoot = $RelativeRoot.Replace('\', '/').TrimEnd('/')

    $EntryCount = 0
    $MatchedItems = [System.Collections.Generic.List[object]]::new()
    $ExpandedBytes = [long]0
    # Pre-filter and validate matched regular entries before decompressing payload streams.
    foreach ($ArchiveEntry in $Archive.Entries) {
      $EntryCount++
      if ($EntryCount -gt $QTIFW_MAX_EXPANDED_FILES) {
        throw "The Qt Installer Framework package archive contains too many entries: $EntryCount"
      }
      if ($ArchiveEntry.IsDirectory -or [string]::IsNullOrWhiteSpace($ArchiveEntry.Key)) { continue }

      if (-not $MatchAll) {
        $NormalizedKey = ([string]$ArchiveEntry.Key).Replace('\', '/').TrimStart('/')
        $NormalizedRelative = if ($NormalizedRoot.Length -gt 0) { "$NormalizedRoot/$NormalizedKey" } else { $NormalizedKey }
        $LastSlash = $NormalizedRelative.LastIndexOf('/')
        $FileName = if ($LastSlash -ge 0) { $NormalizedRelative.Substring($LastSlash + 1) } else { $NormalizedRelative }
        if (-not $Wildcard.IsMatch($NormalizedRelative) -and -not $Wildcard.IsMatch($FileName)) { continue }
      }

      $EncryptedProperty = $ArchiveEntry.PSObject.Properties['IsEncrypted']
      if ($EncryptedProperty -and [bool]$EncryptedProperty.Value) {
        throw "The Qt Installer Framework package archive entry '$($ArchiveEntry.Key)' is password-protected; encrypted package extraction is unsupported"
      }

      $LinkTargetProperty = $ArchiveEntry.PSObject.Properties['LinkTarget']
      if ($LinkTargetProperty -and -not [string]::IsNullOrWhiteSpace([string]$LinkTargetProperty.Value)) {
        throw "The Qt Installer Framework package archive contains an unsupported link: $($ArchiveEntry.Key)"
      }

      $EntrySize = [long]$ArchiveEntry.Size
      if ($EntrySize -lt 0) { throw "The Qt Installer Framework package entry has an unknown size: $($ArchiveEntry.Key)" }
      $RelativePath = Join-Path $RelativeRoot ([string]$ArchiveEntry.Key)
      $Target = Resolve-InstallerExtractionTarget -DestinationPath $DestinationPath -RelativePath $RelativePath `
        -CollisionAction $CollisionAction -ReservedPath $ReservedPath
      if (-not $Target.ShouldWrite) { continue }

      $PriorBytes = $ExpandedBytes
      $ExpandedBytes += $EntrySize
      if ($ExpandedBytes -gt $MaximumExpandedBytes) {
        throw "The selected Qt Installer Framework package files exceed the $MaximumExpandedBytes-byte limit"
      }

      $MatchedItems.Add([pscustomobject]@{
          Entry      = $ArchiveEntry
          Key        = [string]$ArchiveEntry.Key
          Size       = $EntrySize
          PriorBytes = $PriorBytes
          OutputPath = $Target.Path
          Written    = $false
        })
    }

    if ($MatchedItems.Count -eq 0) {
      return [pscustomobject]@{
        Bytes = [long]0
        Files = [System.IO.FileInfo[]]@()
      }
    }

    $Files = [System.Collections.Generic.List[System.IO.FileInfo]]::new($MatchedItems.Count)
    $CreatedDirs = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)

    if ($Archive.IsSolid -and $MatchedItems.Count -gt 1) {
      # Walk solid archives in one sequential reader pass instead of re-decompressing solid blocks per entry.
      $PendingByKey = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.Queue[object]]]::new([StringComparer]::Ordinal)
      foreach ($Item in $MatchedItems) {
        $Queue = $null
        if (-not $PendingByKey.TryGetValue($Item.Key, [ref]$Queue)) {
          $Queue = [System.Collections.Generic.Queue[object]]::new()
          $PendingByKey[$Item.Key] = $Queue
        }
        $Queue.Enqueue($Item)
      }

      $Remaining = $MatchedItems.Count
      $Reader = $Archive.ExtractAllEntries()
      try {
        while ($Remaining -gt 0 -and $Reader.MoveToNextEntry()) {
          $ReaderEntry = $Reader.Entry
          if ($ReaderEntry.IsDirectory -or [string]::IsNullOrWhiteSpace($ReaderEntry.Key)) { continue }
          $Queue = $null
          if (-not $PendingByKey.TryGetValue([string]$ReaderEntry.Key, [ref]$Queue) -or $Queue.Count -eq 0) { continue }
          $Item = $Queue.Dequeue()
          $Remaining--

          $ParentDir = [System.IO.Path]::GetDirectoryName($Item.OutputPath)
          if ($ParentDir -and $CreatedDirs.Add($ParentDir)) {
            $null = [System.IO.Directory]::CreateDirectory($ParentDir)
          }

          $EntryStream = $null
          try {
            $EntryStream = $Reader.OpenEntryStream()
          } catch {
            if ($Item.Size -eq 0 -and $_.Exception.Message -match 'does not have a stream') {
              [System.IO.File]::Open($Item.OutputPath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::Read).Dispose()
              $Item.Written = $true
              continue
            }
            throw
          }
          try {
            [Dumplings.InstallerParsers.QtInstallerFramework.QtIfwBinaryReader]::CopyEntryStreamToFile(
              $EntryStream,
              $Item.OutputPath,
              $Item.Key,
              $Item.Size,
              $Item.PriorBytes,
              $MaximumExpandedBytes
            )
            $Item.Written = $true
          } finally {
            $EntryStream.Dispose()
          }
        }
      } finally {
        $Reader.Dispose()
      }

      # Handle any remaining entries not yielded by the solid reader (for example zero-byte entries without a stream).
      foreach ($Item in $MatchedItems) {
        if ($Item.Written) { continue }
        $ParentDir = [System.IO.Path]::GetDirectoryName($Item.OutputPath)
        if ($ParentDir -and $CreatedDirs.Add($ParentDir)) {
          $null = [System.IO.Directory]::CreateDirectory($ParentDir)
        }
        if ($Item.Size -eq 0) {
          [System.IO.File]::Open($Item.OutputPath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::Read).Dispose()
          $Item.Written = $true
        } else {
          $EntryStream = $Item.Entry.OpenEntryStream()
          try {
            [Dumplings.InstallerParsers.QtInstallerFramework.QtIfwBinaryReader]::CopyEntryStreamToFile(
              $EntryStream,
              $Item.OutputPath,
              $Item.Key,
              $Item.Size,
              $Item.PriorBytes,
              $MaximumExpandedBytes
            )
            $Item.Written = $true
          } finally {
            $EntryStream.Dispose()
          }
        }
      }

      foreach ($Item in $MatchedItems) {
        $Files.Add([System.IO.FileInfo]::new($Item.OutputPath))
      }
    } else {
      foreach ($Item in $MatchedItems) {
        $ParentDir = [System.IO.Path]::GetDirectoryName($Item.OutputPath)
        if ($ParentDir -and $CreatedDirs.Add($ParentDir)) {
          $null = [System.IO.Directory]::CreateDirectory($ParentDir)
        }

        try {
          # SharpCompress represents some valid zero-byte entries without an entry stream; create
          # only that exact case and propagate all other archive failures.
          $EntryStream = $Item.Entry.OpenEntryStream()
        } catch {
          if ($Item.Size -eq 0 -and $_.Exception.Message -match 'does not have a stream') {
            [System.IO.File]::Open($Item.OutputPath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::Read).Dispose()
            $Files.Add([System.IO.FileInfo]::new($Item.OutputPath))
            continue
          }
          throw
        }

        try {
          [Dumplings.InstallerParsers.QtInstallerFramework.QtIfwBinaryReader]::CopyEntryStreamToFile(
            $EntryStream,
            $Item.OutputPath,
            $Item.Key,
            $Item.Size,
            $Item.PriorBytes,
            $MaximumExpandedBytes
          )
        } finally {
          $EntryStream.Dispose()
        }
        $Files.Add([System.IO.FileInfo]::new($Item.OutputPath))
      }
    }

    return [pscustomobject]@{
      Bytes = $ExpandedBytes
      Files = $Files.ToArray()
    }
  } finally {
    Close-QtInstallerFrameworkPackageArchive -Context $ArchiveContext
  }
}

function Expand-QtInstallerFrameworkContent {
  <#
  .SYNOPSIS
    Expand one already-open Qt IFW executable or DAT content source.
  .PARAMETER Stream
    Caller-owned seekable stream. The helper does not dispose it.
  .PARAMETER Layout
    Validated binary layout for the stream.
  .PARAMETER FormatInfo
    Catalog result containing package collections and the payload route.
  .OUTPUTS
    Number of files and bytes written from this content source.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][IO.Stream]$Stream,
    [Parameter(Mandatory)][pscustomobject]$Layout,
    [Parameter(Mandatory)][pscustomobject]$FormatInfo,
    [Parameter(Mandatory)][string]$DestinationPath,
    [Parameter(Mandatory)][string]$Name,
    [Parameter(Mandatory)][ValidateSet('Prompt', 'Error', 'Skip', 'Overwrite', 'Rename')][string]$CollisionAction,
    [Parameter(Mandatory)][AllowEmptyCollection()][Collections.Generic.ISet[string]]$ReservedPath,
    [Parameter(Mandatory)][long]$MaximumExpandedBytes
  )

  Import-QtInstallerFrameworkManaged
  $PayloadHandler = Get-QtInstallerFrameworkRouteHandler -Category Payload -Route $FormatInfo.PayloadRoute
  $WrittenFileCount = 0
  $WrittenBytes = [long]0
  $MetaIndex = 0
  foreach ($Segment in @($Layout.MetaResourceSegments)) {
    $Bytes = Read-QtInstallerFrameworkBytes -Stream $Stream -Offset $Segment.Start -Count $Segment.Length
    $RccResources = @()
    if ([Dumplings.InstallerParsers.QtInstallerFramework.QtIfwRccReader]::HasRccMagic($Bytes)) {
      try { $RccResources = @(Get-QtInstallerFrameworkRccResource -Bytes $Bytes) } catch { $RccResources = @() }
    }
    if ($RccResources) {
      foreach ($Resource in $RccResources) {
        $RelativePath = ([string]$Resource.Path).TrimStart(':', '/', '\')
        if (-not (Test-QtInstallerFrameworkExtractionMatch -Path $RelativePath -Name $Name)) { continue }
        $Target = Resolve-InstallerExtractionTarget -DestinationPath $DestinationPath -RelativePath $RelativePath -CollisionAction $CollisionAction -ReservedPath $ReservedPath
        if (-not $Target.ShouldWrite) { continue }
        $WrittenBytes += $Resource.Data.Length
        if ($WrittenBytes -gt $MaximumExpandedBytes) { throw "The Qt Installer Framework extraction exceeds the $MaximumExpandedBytes-byte limit" }
        $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Target.Path))
        [IO.File]::WriteAllBytes($Target.Path, $Resource.Data)
        $WrittenFileCount++
        if ($WrittenFileCount -gt $QTIFW_MAX_EXPANDED_FILES) { throw "The Qt Installer Framework extraction contains too many files: $WrittenFileCount" }
      }
    } else {
      $RelativePath = "metadata/QResources/$MetaIndex.rcc"
      if (Test-QtInstallerFrameworkExtractionMatch -Path $RelativePath -Name $Name) {
        $Target = Resolve-InstallerExtractionTarget -DestinationPath $DestinationPath -RelativePath $RelativePath -CollisionAction $CollisionAction -ReservedPath $ReservedPath
        if ($Target.ShouldWrite) {
          $WrittenBytes += $Bytes.Length
          if ($WrittenBytes -gt $MaximumExpandedBytes) { throw "The Qt Installer Framework extraction exceeds the $MaximumExpandedBytes-byte limit" }
          $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Target.Path))
          [IO.File]::WriteAllBytes($Target.Path, $Bytes)
          $WrittenFileCount++
        }
      }
    }
    $MetaIndex++
  }

  foreach ($Collection in @($FormatInfo.PackageCollections)) {
    foreach ($Resource in @($Collection.Resources)) {
      if ($Resource.Segment.Length -gt $MaximumExpandedBytes) { throw "The Qt Installer Framework resource '$($Resource.Name)' exceeds the $MaximumExpandedBytes-byte limit" }
      $RawRelativePath = if ($FormatInfo.PackageIndexRoute -eq 'component-index-v1') { "packages/$($Collection.Name)/$($Resource.Name)" } else { "metadata/$($Collection.Name)/$($Resource.Name)" }
      if (Test-QtInstallerFrameworkExtractionMatch -Path $RawRelativePath -Name $Name) {
        $Target = Resolve-InstallerExtractionTarget -DestinationPath $DestinationPath -RelativePath $RawRelativePath -CollisionAction $CollisionAction -ReservedPath $ReservedPath
        if ($Target.ShouldWrite) {
          $WrittenBytes += $Resource.Segment.Length
          if ($WrittenBytes -gt $MaximumExpandedBytes) { throw "The Qt Installer Framework extraction exceeds the $MaximumExpandedBytes-byte limit" }
          $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Target.Path))
          $OutStream = [IO.File]::Open($Target.Path, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::Read)
          try { $null = Copy-QtInstallerFrameworkSegment -SourceStream $Stream -Segment $Resource.Segment -DestinationStream $OutStream } finally { $OutStream.Dispose() }
          $WrittenFileCount++
        }
      }
      if ([string]$Resource.Name -match $QTIFW_PACKAGE_ARCHIVE_PATTERN) {
        $ArchiveRoot = "packages/$($Collection.Name)/$([IO.Path]::GetFileNameWithoutExtension([string]$Resource.Name))"
        $RemainingExpandedBytes = $MaximumExpandedBytes - $WrittenBytes
        if ($RemainingExpandedBytes -le 0) { throw "The Qt Installer Framework extraction exceeds the $MaximumExpandedBytes-byte limit" }
        $BoundedArchiveStream = New-BoundedReadStream -Stream $Stream -Offset $Resource.Segment.Start -Length $Resource.Segment.Length -LeaveOpen
        try {
          $ArchiveResult = & $PayloadHandler -Stream $BoundedArchiveStream -ArchiveName ([string]$Resource.Name) -DestinationPath $DestinationPath -RelativeRoot $ArchiveRoot -Name $Name -CollisionAction $CollisionAction -ReservedPath $ReservedPath -MaximumExpandedBytes $RemainingExpandedBytes
        } finally {
          $BoundedArchiveStream.Dispose()
        }
        $WrittenBytes += $ArchiveResult.Bytes
        $WrittenFileCount += @($ArchiveResult.Files).Count
      }
      if ($WrittenFileCount -gt $QTIFW_MAX_EXPANDED_FILES) { throw "The Qt Installer Framework extraction contains too many files: $WrittenFileCount" }
    }
  }

  [pscustomobject]@{ Bytes = $WrittenBytes; FileCount = $WrittenFileCount }
}

function Expand-QtInstallerFramework {
  <#
  .SYNOPSIS
    Extract metadata, package archives, and package payloads from a Qt Installer Framework installer
  .PARAMETER Path
    The path to the Qt Installer Framework installer
  .PARAMETER DestinationPath
    The destination directory for extracted files
  .PARAMETER Name
    The file name or wildcard pattern to extract
  .PARAMETER MaximumExpandedBytes
    The maximum total number of bytes written to the destination
  .PARAMETER CollisionAction
    Behavior when a resource path already exists or multiple resources resolve to the same path.
  .PARAMETER DataPath
    Paired Qt IFW DAT binary-content files to parse and extract with the installer.
  .PARAMETER RepositoryPath
    Local Qt IFW repository roots or Updates.xml files. The parser never downloads repositories.
  .PARAMETER PackagePath
    Explicit package archives or directories containing package archives.
  #>
  [OutputType([string])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the Qt Installer Framework installer')]
    [string]$Path,

    [Parameter(HelpMessage = 'The destination directory for extracted files')]
    [string]$DestinationPath,

    [Parameter(HelpMessage = 'The file name or wildcard pattern to extract')]
    [string]$Name = '*',

    [Parameter(HelpMessage = 'The maximum total number of expanded bytes')]
    [ValidateRange(1, [long]::MaxValue)]
    [long]$MaximumExpandedBytes = $QTIFW_MAX_EXPANDED_BYTES,

    [ValidateSet('Prompt', 'Error', 'Skip', 'Overwrite', 'Rename')]
    [string]$CollisionAction = 'Prompt',

    [string[]]$DataPath,

    [string[]]$RepositoryPath,

    [string[]]$PackagePath
  )

  process {
    # Parse and validate the trailer once, then keep one installer stream open for all segment
    # copies. Nested archive readers receive isolated temporary files because they require seeking.
    $InstallerPath = Resolve-InstallerFileSystemPath -Path $Path -PathType Leaf
    $WrittenPaths = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $WrittenFileCount = 0
    $WrittenBytes = [long]0
    $InstallerStream = [System.IO.File]::Open($InstallerPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try {
      $Layout = Get-QtInstallerFrameworkBinaryLayout -Path $InstallerPath -Stream $InstallerStream
      if ($Layout.MagicMarkerName -eq 'Unknown') { throw "Unsupported Qt Installer Framework magic marker: $($Layout.MagicMarker)" }
      $PELayout = try { Get-PELayout -Stream $InstallerStream } catch { $null }
      $FormatInfo = Get-QtInstallerFrameworkFormatInfoInternal -Path $InstallerPath -Layout $Layout -Stream $InstallerStream -PELayout $PELayout
      if (-not $FormatInfo.IsSupported) { throw (@($FormatInfo.Diagnostics).Message -join ' ') }

      if ([string]::IsNullOrWhiteSpace($DestinationPath)) {
        $DestinationPath = Join-Path ([System.IO.Path]::GetTempPath()) "Dumplings-QtIFW-$([System.Guid]::NewGuid())"
      }
      $DestinationPath = Resolve-InstallerFileSystemPath -Path $DestinationPath -AllowNonexistent
      $DestinationPath = (New-Item -Path $DestinationPath -ItemType Directory -Force).FullName

      $PrimaryResult = Expand-QtInstallerFrameworkContent -Stream $InstallerStream -Layout $Layout -FormatInfo $FormatInfo -DestinationPath $DestinationPath -Name $Name -CollisionAction $CollisionAction -ReservedPath $WrittenPaths -MaximumExpandedBytes $MaximumExpandedBytes
      $WrittenBytes = $PrimaryResult.Bytes
      $WrittenFileCount = $PrimaryResult.FileCount
    } finally {
      $InstallerStream.Dispose()
    }

    # A paired DAT file has the same trailer and resource catalogs as an executable, but no PE
    # launcher. Parse each caller-provided DAT once and account its output against the same limits.
    foreach ($DataItem in @($DataPath)) {
      if ([string]::IsNullOrWhiteSpace($DataItem)) { continue }
      $ResolvedDataPath = Resolve-InstallerFileSystemPath -Path $DataItem -PathType Leaf
      if ($ResolvedDataPath -eq $InstallerPath) { continue }
      $DataStream = [IO.File]::Open($ResolvedDataPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
      try {
        $DataLayout = Get-QtInstallerFrameworkBinaryLayout -Path $ResolvedDataPath -Stream $DataStream
        if ($DataLayout.CookieKind -ne 'Data') { throw "The external Qt IFW data path does not contain a DAT cookie: $ResolvedDataPath" }
        # Paired DAT files inherit the launcher's format profile. They usually omit the launcher's
        # version marker and configuration RCC, so resolving them as standalone media would lose
        # the exact profile evidence already validated on the executable.
        $DataPackageIndexHandler = Get-QtInstallerFrameworkRouteHandler -Category PackageIndex -Route $FormatInfo.PackageIndexRoute
        $DataCollections = @(& $DataPackageIndexHandler -Path $ResolvedDataPath -Layout $DataLayout -Stream $DataStream)
        $DataFormatInfo = $FormatInfo.PSObject.Copy()
        $DataFormatInfo.PackageCollections = $DataCollections
        $RemainingExpandedBytes = $MaximumExpandedBytes - $WrittenBytes
        if ($RemainingExpandedBytes -le 0) { throw "The Qt Installer Framework extraction exceeds the $MaximumExpandedBytes-byte limit" }
        $DataResult = Expand-QtInstallerFrameworkContent -Stream $DataStream -Layout $DataLayout -FormatInfo $DataFormatInfo -DestinationPath $DestinationPath -Name $Name -CollisionAction $CollisionAction -ReservedPath $WrittenPaths -MaximumExpandedBytes $RemainingExpandedBytes
        $WrittenBytes += $DataResult.Bytes
        $WrittenFileCount += $DataResult.FileCount
      } finally {
        $DataStream.Dispose()
      }
    }

    # Resolve Qt repository paths exactly as the runtime does: <component>/<version><archive>.
    # Explicit package files are also accepted for media whose Updates.xml is unavailable.
    $ExternalSources = @(Resolve-QtInstallerFrameworkExternalPackageSource -RepositoryPath $RepositoryPath -PackagePath $PackagePath -PackageMetadata @($FormatInfo.PackageMetadata))
    if (($RepositoryPath -or $PackagePath) -and $ExternalSources.Count -eq 0) {
      throw 'No Qt Installer Framework package archives were resolved from the caller-provided repository or package paths'
    }
    foreach ($ExternalSource in $ExternalSources) {
      $ArchiveName = [IO.Path]::GetFileName([string]$ExternalSource.Path)
      $PackageName = if ([string]::IsNullOrWhiteSpace([string]$ExternalSource.PackageName)) { 'external' } else { [string]$ExternalSource.PackageName }
      $RawRelativePath = "packages/$PackageName/$ArchiveName"
      if (Test-QtInstallerFrameworkExtractionMatch -Path $RawRelativePath -Name $Name) {
        $Target = Resolve-InstallerExtractionTarget -DestinationPath $DestinationPath -RelativePath $RawRelativePath -CollisionAction $CollisionAction -ReservedPath $WrittenPaths
        if ($Target.ShouldWrite) {
          $Length = (Get-Item -LiteralPath $ExternalSource.Path -Force).Length
          $WrittenBytes += $Length
          if ($WrittenBytes -gt $MaximumExpandedBytes) { throw "The Qt Installer Framework extraction exceeds the $MaximumExpandedBytes-byte limit" }
          $null = New-Item -Path ([IO.Path]::GetDirectoryName($Target.Path)) -ItemType Directory -Force
          [IO.File]::Copy($ExternalSource.Path, $Target.Path, $true)
          $WrittenFileCount++
        }
      }
      $ArchiveRoot = "packages/$PackageName/$([IO.Path]::GetFileNameWithoutExtension([string]$ExternalSource.ArchiveName))"
      $RemainingExpandedBytes = $MaximumExpandedBytes - $WrittenBytes
      if ($RemainingExpandedBytes -le 0) { throw "The Qt Installer Framework extraction exceeds the $MaximumExpandedBytes-byte limit" }
      $ArchiveResult = Expand-QtInstallerFrameworkPackageArchive -Path $ExternalSource.Path -DestinationPath $DestinationPath -RelativeRoot $ArchiveRoot -Name $Name -CollisionAction $CollisionAction -ReservedPath $WrittenPaths -MaximumExpandedBytes $RemainingExpandedBytes
      $WrittenBytes += $ArchiveResult.Bytes
      $WrittenFileCount += @($ArchiveResult.Files).Count
      if ($WrittenFileCount -gt $QTIFW_MAX_EXPANDED_FILES) { throw "The Qt Installer Framework extraction contains too many files: $WrittenFileCount" }
    }

    if ($WrittenFileCount -eq 0) { throw "No Qt Installer Framework resources matched the extraction selector: $Name" }
    return $DestinationPath
  }
}

