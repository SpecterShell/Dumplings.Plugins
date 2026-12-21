# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

Import-Module (Join-Path $PSScriptRoot 'WinGetPublicationBody.psm1') -Scope Local

function ConvertTo-WinGetPendingPackageFileChange {
  <#
  .SYNOPSIS
    Expand GitHub rename records into their added and removed paths.
  .DESCRIPTION
    GitHub can report a version replacement as renames based on file similarity.
    Normalize discovery and pre-write reads alike. Callers still validate both
    paths against the permitted package, versions, and complete manifest sets.
  .PARAMETER File
    Complete changed-file records returned by the GitHub PR files endpoint.
  .OUTPUTS
    File records with filename and status. Each rename emits two records.
  #>
  [CmdletBinding()]
  param ([Parameter(Mandatory)][object[]]$File)

  foreach ($Change in $File) {
    if ($Change.status -ceq 'renamed') {
      if ([string]::IsNullOrWhiteSpace($Change.previous_filename) -or $Change.previous_filename -ceq $Change.filename) {
        throw "The renamed file '$($Change.filename)' does not identify a distinct source path."
      }
      [pscustomobject]@{ filename = $Change.filename; status = 'added' }
      [pscustomobject]@{ filename = $Change.previous_filename; status = 'removed' }
    } else {
      $Change
    }
  }
}

function Get-WinGetPullRequestConflictInfo {
  <#
  .SYNOPSIS
    Classify matching WinGet pull requests for duplicate-submission handling.
  .DESCRIPTION
    Pull requests created by the GitHub token owner are always classified as
    self-authored and never block submission. When a blocking-user list is in
    use, only other authors in that case-insensitive list block submission.
    Without a configured list, every other pull request blocks as before.
  #>
  [CmdletBinding()]
  [OutputType([pscustomobject])]
  param (
    [Parameter(ValueFromPipeline)]
    [AllowNull()]
    [object[]]$PullRequest,
    [AllowNull()]
    [string]$TokenUsername,
    [AllowNull()]
    [AllowEmptyCollection()]
    [object[]]$BlockingUsername,
    [switch]$UseConfiguredBlockingUsers
  )

  begin {
    $ConfiguredUsers = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($Username in @($BlockingUsername)) {
      if (-not [string]::IsNullOrWhiteSpace([string]$Username)) {
        $null = $ConfiguredUsers.Add(([string]$Username).Trim())
      }
    }
    $SelfPullRequests = [System.Collections.Generic.List[object]]::new()
    $BlockingPullRequests = [System.Collections.Generic.List[object]]::new()
    $IgnoredPullRequests = [System.Collections.Generic.List[object]]::new()
  }

  process {
    foreach ($Item in @($PullRequest)) {
      if ($null -eq $Item) { continue }
      $Author = [string]$Item.user.login
      if (-not [string]::IsNullOrWhiteSpace($TokenUsername) -and $Author -ieq $TokenUsername) {
        $SelfPullRequests.Add($Item)
      } elseif (-not $UseConfiguredBlockingUsers -or $ConfiguredUsers.Contains($Author)) {
        $BlockingPullRequests.Add($Item)
      } else {
        $IgnoredPullRequests.Add($Item)
      }
    }
  }

  end {
    [pscustomobject]@{
      SelfPullRequests        = $SelfPullRequests.ToArray()
      BlockingPullRequests    = $BlockingPullRequests.ToArray()
      IgnoredPullRequests     = $IgnoredPullRequests.ToArray()
      ConfiguredBlockingUsers = @($ConfiguredUsers | Sort-Object)
      UsesConfiguredUserList  = [bool]$UseConfiguredBlockingUsers
    }
  }
}

function Test-WinGetInstallerUrlIntersection {
  <#
  .SYNOPSIS
    Test whether two installer collections contain an identical installer URL.
  #>
  [CmdletBinding()]
  [OutputType([bool])]
  param (
    [AllowNull()]
    [object[]]$ReferenceInstaller,
    [AllowNull()]
    [object[]]$DifferenceInstaller
  )

  $ReferenceUrls = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($Installer in @($ReferenceInstaller)) {
    if ($null -eq $Installer) { continue }
    $InstallerUrl = if ($Installer -is [System.Collections.IDictionary]) {
      if (([Collections.IDictionary]$Installer).Contains('InstallerUrl')) { [string]$Installer['InstallerUrl'] }
    } else {
      $Property = $Installer.PSObject.Properties['InstallerUrl']
      if ($null -ne $Property) { [string]$Property.Value }
    }
    if (-not [string]::IsNullOrWhiteSpace($InstallerUrl)) {
      $null = $ReferenceUrls.Add($InstallerUrl)
    }
  }
  if ($ReferenceUrls.Count -eq 0) { return $false }

  foreach ($Installer in @($DifferenceInstaller)) {
    if ($null -eq $Installer) { continue }
    $InstallerUrl = if ($Installer -is [System.Collections.IDictionary]) {
      if (([Collections.IDictionary]$Installer).Contains('InstallerUrl')) { [string]$Installer['InstallerUrl'] }
    } else {
      $Property = $Installer.PSObject.Properties['InstallerUrl']
      if ($null -ne $Property) { [string]$Property.Value }
    }
    if (-not [string]::IsNullOrWhiteSpace($InstallerUrl) -and $ReferenceUrls.Contains($InstallerUrl)) {
      return $true
    }
  }
  return $false
}

function New-WinGetSubmissionPlan {
  <#
  .SYNOPSIS
    Build an ordered list of winget-pkgs PR actions enforcing the 4 legal PR shapes.
  .DESCRIPTION
    Enforces winget-pkgs's 4 legal PR shapes per pull request:
      1. Add: add 1 new version
      2. Remove: remove 1 existing version
      3. Update: update 1 existing version in place
      4. AddAndRemove: add 1 new version + remove 1 existing version
    Never combines Update + Remove or Remove >1 version in a single PR, and enforces
    MaxRollbackRemovalPullRequests against standalone 'Remove version' PRs.
    When -HistoricalUpdate is set, restricts planning to an in-place Update of an
    existing TargetVersion and forbids rollback detection or higher-version removal.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Pure planning helper with no external side effects.')]
  [CmdletBinding()]
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][string]$PackageIdentifier,
    [Parameter(Mandatory)][string]$TargetVersion,
    [AllowEmptyCollection()][string[]]$PublishedVersions = @(),
    [AllowEmptyCollection()][string[]]$RemoveVersions = @(),
    [ValidateRange(0, [int]::MaxValue)][int]$MaxRollbackRemovalPullRequests = 2,
    [switch]$PackageIsMissing,
    [switch]$IsIdentifierChange,
    [switch]$HistoricalUpdate
  )

  [string[]]$PublishedList = @(if (-not $PackageIsMissing -and -not $IsIdentifierChange) {
      $PublishedVersions | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Sort-Object -Property { [WinGetVersion]$_ }
    })
  $PublishedSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($Ver in $PublishedList) { $null = $PublishedSet.Add($Ver) }

  $TargetVersionExists = $PublishedSet.Contains($TargetVersion)
  $LatestPublished = if ($PublishedList.Length -gt 0) { $PublishedList[$PublishedList.Length - 1] } else { $null }

  if ($HistoricalUpdate) {
    if ($PackageIsMissing -or $IsIdentifierChange -or -not $TargetVersionExists) {
      throw "HistoricalUpdate requires published target version '$PackageIdentifier/$TargetVersion' to exist."
    }
    $HistAction = [pscustomobject]@{ Shape = 'Update'; PackageIdentifier = $PackageIdentifier; TargetVersion = $TargetVersion; RemoveVersion = $null }
    return [pscustomobject]@{
      PackageIdentifier       = $PackageIdentifier
      TargetVersion           = $TargetVersion
      TargetVersionExists     = $true
      IsRollback              = $false
      LatestPublishedVersion  = $LatestPublished
      HigherPublishedVersions = [string[]]@()
      Removals                = [string[]]@()
      Actions                 = [object[]]@($HistAction)
    }
  }

  $IsRollback = $null -ne $LatestPublished -and (([WinGetVersion]$TargetVersion).CompareTo([WinGetVersion]$LatestPublished) -lt 0)

  [string[]]$HigherPublished = @(if ($IsRollback) {
      $PublishedList | Where-Object { ([WinGetVersion]$_).CompareTo([WinGetVersion]$TargetVersion) -gt 0 } | Sort-Object -Property { [WinGetVersion]$_ } -Descending
    })

  $RemovalSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  $CombinedRemovals = [Collections.Generic.List[string]]::new()
  foreach ($Candidate in (@($RemoveVersions) + @($HigherPublished))) {
    if ([string]::IsNullOrWhiteSpace($Candidate) -or (-not $IsIdentifierChange -and $Candidate -ceq $TargetVersion)) { continue }
    if ($PublishedSet.Count -gt 0 -and -not $PublishedSet.Contains($Candidate)) { continue }
    if ($RemovalSet.Add($Candidate)) { $CombinedRemovals.Add($Candidate) }
  }
  [string[]]$OrderedRemovals = @($CombinedRemovals | Sort-Object -Property { [WinGetVersion]$_ } -Descending)

  $Actions = [Collections.Generic.List[object]]::new()
  if (-not $TargetVersionExists) {
    if ($OrderedRemovals.Length -eq 0) {
      $Actions.Add([pscustomobject]@{ Shape = 'Add'; PackageIdentifier = $PackageIdentifier; TargetVersion = $TargetVersion; RemoveVersion = $null })
    } elseif ($OrderedRemovals.Length -eq 1) {
      $Actions.Add([pscustomobject]@{ Shape = 'AddAndRemove'; PackageIdentifier = $PackageIdentifier; TargetVersion = $TargetVersion; RemoveVersion = $OrderedRemovals[0] })
    } else {
      $StandaloneRemovalCount = $OrderedRemovals.Length - 1
      if ($StandaloneRemovalCount -gt $MaxRollbackRemovalPullRequests) {
        throw "Refusing to create ${StandaloneRemovalCount} standalone 'Remove version' pull requests for ${PackageIdentifier} (target ${TargetVersion}); exceeds MaxRollbackRemovalPullRequests (${MaxRollbackRemovalPullRequests})."
      }
      $Actions.Add([pscustomobject]@{ Shape = 'AddAndRemove'; PackageIdentifier = $PackageIdentifier; TargetVersion = $TargetVersion; RemoveVersion = $OrderedRemovals[0] })
      for ($i = 1; $i -lt $OrderedRemovals.Length; $i++) {
        $Actions.Add([pscustomobject]@{ Shape = 'Remove'; PackageIdentifier = $PackageIdentifier; TargetVersion = $null; RemoveVersion = $OrderedRemovals[$i] })
      }
    }
  } else {
    if ($OrderedRemovals.Length -gt $MaxRollbackRemovalPullRequests) {
      throw "Refusing to create $($OrderedRemovals.Length) standalone 'Remove version' pull requests for ${PackageIdentifier} (target ${TargetVersion}); exceeds MaxRollbackRemovalPullRequests (${MaxRollbackRemovalPullRequests})."
    }
    $Actions.Add([pscustomobject]@{ Shape = 'Update'; PackageIdentifier = $PackageIdentifier; TargetVersion = $TargetVersion; RemoveVersion = $null })
    foreach ($RemVer in $OrderedRemovals) {
      $Actions.Add([pscustomobject]@{ Shape = 'Remove'; PackageIdentifier = $PackageIdentifier; TargetVersion = $null; RemoveVersion = $RemVer })
    }
  }

  return [pscustomobject]@{
    PackageIdentifier       = $PackageIdentifier
    TargetVersion           = $TargetVersion
    TargetVersionExists     = $TargetVersionExists
    IsRollback              = $IsRollback
    LatestPublishedVersion  = $LatestPublished
    HigherPublishedVersions = $HigherPublished
    Removals                = $OrderedRemovals
    Actions                 = [object[]]$Actions.ToArray()
  }
}

function Get-WinGetDestinationClaimKey {
  <#
  .SYNOPSIS
    Build a canonical physical destination claim key for WinGet.Publication.
  .DESCRIPTION
    For GitHub destinations, normalizes Owner/Repository to lowercase so legacy submission
    (which knows Owner/Repo without querying RepositoryId) and Cordis WinGet.Publication
    ALWAYS contend on the exact same physical destination claim during coexistence and rollback.
  #>
  [CmdletBinding()]
  [OutputType([string])]
  param (
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Kind,
    [string]$Owner,
    [string]$Repository,
    [string]$RepositoryId,
    [AllowEmptyString()][string]$ManifestPath = 'manifests',
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$PackageIdentifier,
    [string]$Mode = 'PullRequest',
    [string]$Branch
  )

  $RepoKey = if ($Kind -ceq 'GitHub' -and -not [string]::IsNullOrWhiteSpace($Owner) -and -not [string]::IsNullOrWhiteSpace($Repository)) {
    "$($Owner.Trim().ToLowerInvariant())/$($Repository.Trim().ToLowerInvariant())"
  } elseif (-not [string]::IsNullOrWhiteSpace($RepositoryId)) {
    $RepositoryId.Trim()
  } else {
    throw 'Destination claim key requires Owner/Repository (for GitHub) or RepositoryId.'
  }
  $Root = if ($null -eq $ManifestPath) { '' } else { $ManifestPath.Replace('\', '/').Trim('/') }
  $Parts = [Collections.Generic.List[string]]::new()
  $Parts.Add($Kind)
  $Parts.Add($RepoKey)
  $Parts.Add($Root)
  $Parts.Add($PackageIdentifier)
  if ($Kind -cne 'GitHub' -and $Mode -ceq 'Commit' -and -not [string]::IsNullOrWhiteSpace($Branch)) {
    $Parts.Add($Branch)
  }
  return (ConvertTo-Json -InputObject $Parts.ToArray() -Compress)
}

function Get-WinGetPublicationDescriptor {
  <#
  .SYNOPSIS
    Read offline destination descriptor (Kind, ManifestPath, Owner, Repository, Ref) without network requests.
  #>
  [CmdletBinding()]
  [OutputType([hashtable])]
  param ([Parameter(Mandatory)]$Publication)

  $ReadField = {
    param ($Obj, [string]$Name)
    if ($null -eq $Obj) { return $null }
    if ($Obj -is [Collections.IDictionary]) {
      if (([Collections.IDictionary]$Obj).Contains($Name)) { return , $Obj[$Name] }
      return $null
    }
    $Prop = $Obj.PSObject.Properties[$Name]
    if ($Prop) { return , $Prop.Value }
    return $null
  }
  $HasKey = {
    param ($Obj, [string]$Name)
    if ($Obj -is [Collections.IDictionary]) {
      return ([Collections.IDictionary]$Obj).Contains($Name)
    }
    return $false
  }
  $RawCfg = & $ReadField $Publication 'Config'
  $Cfg = if ($RawCfg -is [Collections.IDictionary]) { $RawCfg } else { @{} }
  $Mode = if (& $HasKey $Cfg 'Mode') { [string]$Cfg['Mode'] } else { '' }
  $Writer = & $ReadField $Publication 'Writer'
  $PullRequest = & $ReadField $Publication 'PullRequest'
  $PubId = [string](& $ReadField $Publication 'Id')
  $PubDescriptor = & $ReadField $Publication 'Descriptor'
  $PubManifestPath = & $ReadField $Publication 'ManifestPath'

  $TargetService = if ($Mode -ceq 'PullRequest' -and $PullRequest) {
    $PullRequest
  } else {
    $Writer
  }
  $WriterDesc = if ($Writer -and $Writer.PSObject.Methods['GetDescriptor']) {
    $Writer.GetDescriptor()
  } elseif ($PubDescriptor -is [Collections.IDictionary]) {
    $PubDescriptor
  } else {
    $null
  }
  $TargetDesc = if ($TargetService -and $TargetService.PSObject.Methods['GetDescriptor']) {
    $TargetService.GetDescriptor()
  } else {
    $WriterDesc
  }
  $ManifestPath = if ($null -ne $PubManifestPath) {
    [string]$PubManifestPath
  } elseif (& $HasKey $WriterDesc 'ManifestPath') {
    [string]$WriterDesc['ManifestPath']
  } else {
    $null
  }
  if ($null -eq $ManifestPath) {
    throw "Publication '$PubId' does not expose a ManifestPath descriptor."
  }
  $NormalizedRoot = $ManifestPath.Replace('\', '/').Trim('/')
  if ((& $HasKey $WriterDesc 'ManifestPath') -and (& $HasKey $TargetDesc 'ManifestPath')) {
    if (([string]$WriterDesc['ManifestPath']).Replace('\', '/').Trim('/') -cne ([string]$TargetDesc['ManifestPath']).Replace('\', '/').Trim('/')) {
      throw "Publication '$PubId' writer and PR target have different ManifestPath values."
    }
  }
  return @{
    Id           = $PubId
    Mode         = $Mode
    ManifestPath = $NormalizedRoot
    Kind         = if (& $HasKey $TargetDesc 'Kind') { [string]$TargetDesc['Kind'] } else { '' }
    Owner        = if (& $HasKey $TargetDesc 'Owner') { [string]$TargetDesc['Owner'] } else { '' }
    Repository   = if (& $HasKey $TargetDesc 'Repository') { [string]$TargetDesc['Repository'] } else { '' }
    RepositoryId = if (& $HasKey $TargetDesc 'RepositoryId') { [string]$TargetDesc['RepositoryId'] } else { '' }
    BaseRef      = if ($Mode -ceq 'Commit') { if (& $HasKey $Cfg 'Branch') { [string]$Cfg['Branch'] } else { '' } } else { if (& $HasKey $Cfg 'BaseRef') { [string]$Cfg['BaseRef'] } else { '' } }
  }
}

function Select-WinGetTaskPublications {
  <#
  .SYNOPSIS
    Select the bound publication routes matching a task's effective WinGetRootPath offline.
  .DESCRIPTION
    Preserves explicit empty publish bindings (@()). When nonempty bindings exist,
    matches publications whose offline ManifestPath equals WinGetRootPath (default 'manifests').
    Fails closed when no bound publication matches the requested root or when duplicate
    routes target the same physical destination and root.
  #>
  [CmdletBinding()]
  [OutputType([object[]])]
  param (
    [AllowNull()][object[]]$Publications,
    [AllowNull()][Collections.IDictionary]$Config
  )

  $All = @($Publications | Where-Object { $null -ne $_ })
  if ($All.Count -eq 0) {
    return @()
  }
  $TargetRoot = if ($Config -is [Collections.IDictionary] -and ([Collections.IDictionary]$Config).Contains('WinGetRootPath') -and -not [string]::IsNullOrWhiteSpace([string]$Config['WinGetRootPath'])) {
    ([string]$Config['WinGetRootPath']).Replace('\', '/').Trim('/')
  } else {
    'manifests'
  }
  $Matched = [Collections.Generic.List[object]]::new()
  $SeenDestinations = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($Pub in $All) {
    $Desc = Get-WinGetPublicationDescriptor -Publication $Pub
    if ($Desc.ManifestPath -cne $TargetRoot) { continue }
    $DestFingerprint = if (-not [string]::IsNullOrWhiteSpace($Desc.Owner) -and -not [string]::IsNullOrWhiteSpace($Desc.Repository)) {
      "$($Desc.Kind)|$($Desc.Owner.ToLowerInvariant())/$($Desc.Repository.ToLowerInvariant())|$($Desc.ManifestPath)|$($Desc.Mode)|$($Desc.BaseRef)"
    } elseif (-not [string]::IsNullOrWhiteSpace($Desc.RepositoryId)) {
      "$($Desc.Kind)|$($Desc.RepositoryId)|$($Desc.ManifestPath)|$($Desc.Mode)|$($Desc.BaseRef)"
    } else {
      "id|$($Desc.Id)|$($Desc.ManifestPath)"
    }
    if (-not $SeenDestinations.Add($DestFingerprint)) {
      throw "Ambiguous publication routes bound for root '$TargetRoot' and destination '$DestFingerprint'."
    }
    $Matched.Add($Pub)
  }
  if ($Matched.Count -eq 0) {
    $Available = @($All | ForEach-Object { (Get-WinGetPublicationDescriptor -Publication $_).ManifestPath } | Select-Object -Unique) -join ', '
    throw "No bound WinGet publication matches WinGetRootPath '$TargetRoot' (available roots: $Available)."
  }
  return $Matched.ToArray()
}

function Assert-WinGetPublicationPolicy {
  <#
  .SYNOPSIS
    Validate publication policy before any repository operation.
  .PARAMETER Config
    Settings owned by one publication instance. Missing author lists and empty lists differ.
  #>
  param ([Collections.IDictionary]$Config)
  foreach ($Name in 'PendingPackage', 'ExistingPackage') {
    if ($Name -notin $Config.Keys) { continue }
    $Policy = $Config[$Name]
    if ($Policy -isnot [Collections.IDictionary]) { throw "$Name must be a dictionary." }
    foreach ($Key in $Policy.Keys) {
      if ($Key -cnotin 'Enabled', 'Action', 'TrustedAuthors', 'SearchLimit') { throw "Unknown $Name setting '$Key'." }
    }
    if ('Enabled' -in $Policy.Keys -and $Policy.Enabled -isnot [bool]) { throw "$Name.Enabled must be a boolean." }
    if ($Policy['Action'] -and $Policy.Action -cnotin 'NewPullRequest', 'UpdatePullRequest') { throw "$Name.Action must be NewPullRequest or UpdatePullRequest." }
    if ('SearchLimit' -in $Policy.Keys -and ($Policy.SearchLimit -isnot [int] -or $Policy.SearchLimit -lt 1 -or $Policy.SearchLimit -gt 100)) { throw "$Name.SearchLimit must be between 1 and 100." }
    foreach ($Author in @($Policy['TrustedAuthors'] | Where-Object { $null -ne $_ })) {
      if ($Author -isnot [string] -or $Author -cnotmatch '\A[A-Za-z0-9]+(?:-[A-Za-z0-9]+)*\z') { throw "$Name.TrustedAuthors contains an invalid GitHub login." }
    }
    if (($Policy['Enabled'] -or $Policy['Action'] -ceq 'UpdatePullRequest') -and !@($Policy['TrustedAuthors'] | Where-Object { $null -ne $_ }).Count) { throw "$Name requires TrustedAuthors." }
  }
  if ('RemoveLastVersion' -in $Config.Keys -and $Config.RemoveLastVersion -isnot [bool]) { throw 'RemoveLastVersion must be a boolean.' }
  if ('CloseOldPullRequests' -in $Config.Keys -and $Config.CloseOldPullRequests -isnot [bool]) { throw 'CloseOldPullRequests must be a boolean.' }
  if ('MaxRollbackRemovalPullRequests' -in $Config.Keys) {
    $MaxRem = $Config.MaxRollbackRemovalPullRequests
    if ($MaxRem -isnot [int] -or $MaxRem -lt 0) { throw 'MaxRollbackRemovalPullRequests must be a nonnegative integer.' }
  }
  if ('BlockingAuthors' -in $Config.Keys) {
    if ($null -eq $Config.BlockingAuthors -or $Config.BlockingAuthors -is [string]) { throw 'BlockingAuthors must be an array of GitHub logins, including an empty array.' }
    foreach ($Author in $Config.BlockingAuthors) {
      if ($Author -isnot [string] -or $Author -cnotmatch '\A[A-Za-z0-9]+(?:-[A-Za-z0-9]+)*\z') { throw 'BlockingAuthors contains an invalid GitHub login.' }
    }
  }
  if ($Config.Contains('PullRequestBody')) {
    $BodyCfg = $Config['PullRequestBody']
    if ($BodyCfg -isnot [Collections.IDictionary]) { throw 'PullRequestBody must be a dictionary.' }
    $AllowedBodyKeys = @('Template', 'ActionsTemplate', 'LocalTemplate', 'MaxLength', 'OverflowBehavior', 'SectionSeparator')
    foreach ($Key in $BodyCfg.psbase.Keys) {
      if ($Key -cnotin $AllowedBodyKeys) { throw "Unknown PullRequestBody setting '$Key'." }
    }
    foreach ($TplKey in 'Template', 'ActionsTemplate', 'LocalTemplate') {
      if ($BodyCfg.Contains($TplKey) -and $null -ne $BodyCfg[$TplKey]) {
        if ($BodyCfg[$TplKey] -isnot [string]) { throw "PullRequestBody.$TplKey must be a string." }
        Test-WinGetPublicationBodyTemplate -Template $BodyCfg[$TplKey] -SettingName $TplKey
      }
    }
    if ($BodyCfg.Contains('SectionSeparator') -and $null -ne $BodyCfg['SectionSeparator'] -and $BodyCfg['SectionSeparator'] -isnot [string]) {
      throw 'PullRequestBody.SectionSeparator must be a string.'
    }
    if ($BodyCfg.Contains('MaxLength')) {
      $MaxLen = $BodyCfg['MaxLength']
      if ($MaxLen -isnot [int] -or $MaxLen -lt 128 -or $MaxLen -gt 65536) {
        throw 'PullRequestBody.MaxLength must be an integer between 128 and 65536.'
      }
    }
    if ($BodyCfg.Contains('OverflowBehavior')) {
      $Overflow = $BodyCfg['OverflowBehavior']
      if ($Overflow -isnot [string] -or $Overflow -cnotin 'Truncate', 'Throw') {
        throw 'PullRequestBody.OverflowBehavior must be Truncate or Throw.'
      }
    }
  }
}

function Get-WinGetPublicationOpenPullRequests {
  <#
  .SYNOPSIS
    Resolve search hints into open PRs whose complete file list affects this package.
  .DESCRIPTION
    When CandidateVersion is supplied, blocking PR classification matches PRs touching
    that candidate version (matching legacy version-specific blocking semantics), while
    SelfPullRequests retains all package-wide self PRs for equality checks and justified cleanup.
  #>
  param (
    $Publication,
    [string]$Identifier,
    [scriptblock]$Logger,
    [string]$CandidateVersion,
    [switch]$FailOnSearchError
  )
  $Empty = @{ SelfPullRequests = @(); BlockingPullRequests = @(); IgnoredPullRequests = @() }
  if (!$Publication.PullRequest.PSObject.Methods['FindPackagePullRequests']) {
    if ($FailOnSearchError) { throw "Publication '$($Publication.Id)' pull request provider does not support FindPackagePullRequests." }
    return $Empty
  }
  try {
    $User = $Publication.PullRequest.GetAuthenticatedUser()
    $Root = $Publication.PullRequest.GetIdentity().ManifestPath
    $Prefix = (Get-WinGetGitHubPackagePath -PackageIdentifier $Identifier -RootPath $Root) + '/'
    $Pattern = '\A' + [regex]::Escape($Prefix) + '[^/]+/' + [regex]::Escape($Identifier) + '(?:\.installer|\.locale\.[A-Za-z0-9-]+)?\.yaml\z'
    $VersionPrefix = if (-not [string]::IsNullOrWhiteSpace($CandidateVersion)) { "$Prefix$CandidateVersion/" } else { $null }
    $AllItems = [Collections.Generic.List[object]]::new()
    $BlockingCandidates = [Collections.Generic.List[object]]::new()
    $FindMethod = $Publication.PullRequest.PSObject.Methods['FindPackagePullRequests']
    $SupportsStrictTruncation = $null -ne $FindMethod -and @($FindMethod.OverloadDefinitions | Where-Object { ($_ -split ',').Count -ge 4 }).Count -gt 0
    # Always search by PackageIdentifier (never filter by CandidateVersion in title!) so PRs
    # whose titles omit the version number are still discovered and classified by exact changed paths.
    $RawHints = if ($FailOnSearchError -and $SupportsStrictTruncation) {
      @($Publication.PullRequest.FindPackagePullRequests($Identifier, $null, 100, $true))
    } else {
      @($Publication.PullRequest.FindPackagePullRequests($Identifier, $null, 100))
    }
    if ($FailOnSearchError -and -not $SupportsStrictTruncation -and $RawHints.Count -ge 100) {
      throw "Pull request search for '$Identifier' reached the 100-result cap without truncation metadata; cannot confirm absence of blocking pull requests."
    }
    foreach ($Hint in $RawHints) {
      try {
        $Pull = $Publication.PullRequest.GetPullRequest($Hint.number)
        if ($Pull.state -cne 'open' -or $Pull.base.ref -cne $Publication.Config.BaseRef) { continue }
        $Files = @($Publication.PullRequest.GetPullRequestFiles($Pull.number))
        $GetFileProp = {
          param($Item, [string]$PropName)
          if ($null -eq $Item) { return $null }
          if ($Item -is [Collections.IDictionary]) {
            if (([Collections.IDictionary]$Item).Contains($PropName)) { return ([Collections.IDictionary]$Item)[$PropName] }
            return $null
          }
          $P = $Item.PSObject.Properties[$PropName]
          if ($null -ne $P) { return $P.Value }
          return $null
        }
        if (!@($Files | Where-Object {
              $Fn = [string](& $GetFileProp $_ 'filename')
              $Pn = [string](& $GetFileProp $_ 'previous_filename')
              $Fn -cmatch $Pattern -or (-not [string]::IsNullOrWhiteSpace($Pn) -and $Pn -cmatch $Pattern)
            }).Count) { continue }
        if ($Pull -is [Collections.IDictionary]) { $Pull['Files'] = $Files }
        else { $Pull | Add-Member NoteProperty Files $Files -Force }
        $AllItems.Add($Pull)
        if ($null -eq $VersionPrefix -or @($Files | Where-Object {
              $Fn = [string](& $GetFileProp $_ 'filename')
              $Pn = [string](& $GetFileProp $_ 'previous_filename')
              $Fn.StartsWith($VersionPrefix, [StringComparison]::Ordinal) -or
              (-not [string]::IsNullOrWhiteSpace($Pn) -and $Pn.StartsWith($VersionPrefix, [StringComparison]::Ordinal))
            }).Count -gt 0) {
          $BlockingCandidates.Add($Pull)
        }
      } catch {
        if ($FailOnSearchError) { throw }
        $null = & $Logger "Could not verify package PR #$($Hint.number): $_. It will not be closed automatically." 'Warning'
      }
    }
    $AllClassified = Get-WinGetPullRequestConflictInfo -PullRequest $AllItems.ToArray() -TokenUsername $User.login -BlockingUsername $Publication.Config['BlockingAuthors'] -UseConfiguredBlockingUsers:('BlockingAuthors' -in $Publication.Config.Keys)
    if ($null -eq $VersionPrefix) {
      return $AllClassified
    }
    $VersionClassified = Get-WinGetPullRequestConflictInfo -PullRequest $BlockingCandidates.ToArray() -TokenUsername $User.login -BlockingUsername $Publication.Config['BlockingAuthors'] -UseConfiguredBlockingUsers:('BlockingAuthors' -in $Publication.Config.Keys)
    return [pscustomobject]@{
      SelfPullRequests        = $AllClassified.SelfPullRequests
      BlockingPullRequests    = $VersionClassified.BlockingPullRequests
      IgnoredPullRequests     = $VersionClassified.IgnoredPullRequests
      ConfiguredBlockingUsers = $VersionClassified.ConfiguredBlockingUsers
    }
  } catch {
    if ($FailOnSearchError) { throw }
    $null = & $Logger "Could not check existing package pull requests: $_. Continuing without closing unverified PRs." 'Warning'
    return $Empty
  }
}

function Test-WinGetPublicationPullRequestEquality {
  <#
  .SYNOPSIS
    Compare the entire candidate file delta with a captured pending PR.
  #>
  param ($Publication, $PullRequest, [string]$Identifier, [string]$Version, [Collections.IDictionary]$Content, [string[]]$Deletions)
  $Root = $Publication.PullRequest.GetIdentity().ManifestPath
  $Prefix = Get-WinGetGitHubPackagePath -PackageIdentifier $Identifier -PackageVersion $Version -RootPath $Root
  $Expected = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($Name in "$Identifier.yaml", "$Identifier.installer.yaml") { $null = $Expected.Add("$Prefix/$Name") }
  foreach ($Locale in $Content.Locale.Keys) { $null = $Expected.Add("$Prefix/$Identifier.locale.$Locale.yaml") }
  if (!$Content.Installer) { $null = $Expected.Remove("$Prefix/$Identifier.installer.yaml") }
  $Removed = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($Path in $Deletions) { $null = $Removed.Add($Path) }
  $AddedPaths = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  $RemovedPaths = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  $Changes = ConvertTo-WinGetPendingPackageFileChange -File $PullRequest.Files
  foreach ($File in @($Changes)) {
    if ($File.status -in 'added', 'modified') { $null = $AddedPaths.Add($File.filename) }
    elseif ($File.status -ceq 'removed') { $null = $RemovedPaths.Add($File.filename) }
    else { return $false }
  }
  if (!$Expected.SetEquals($AddedPaths) -or !$Removed.SetEquals($RemovedPaths)) { return $false }
  $Read = $Publication.PullRequest.ReadPullRequestManifests($PullRequest.number, $Identifier, $Version)
  if ($Read.Status -cne 'Found' -or $Read.Provenance.HeadSha -cne $PullRequest.head.sha) { throw 'The pending PR head changed during candidate comparison.' }
  foreach ($Name in 'Version', 'Installer') {
    if (($Read.Documents[$Name] -replace "`r`n", "`n") -cne ($Content[$Name] -replace "`r`n", "`n")) { return $false }
  }
  foreach ($Locale in $Content.Locale.Keys) {
    if (($Read.Documents.Locale[$Locale] -replace "`r`n", "`n") -cne ($Content.Locale[$Locale] -replace "`r`n", "`n")) { return $false }
  }
  $Current = $Publication.PullRequest.GetPullRequest($PullRequest.number)
  if ($Current.state -cne 'open' -or $Current.head.sha -cne $PullRequest.head.sha -or $Current.base.sha -cne $PullRequest.base.sha) { throw 'The pending PR changed during candidate comparison.' }
  return $true
}

function Get-WinGetPublicationRemoval {
  <#
  .SYNOPSIS
    Resolve complete version deletions against the pinned publication base.
  .DESCRIPTION
    Honors RemoveLastVersion precedence: TaskConfig (including SubmissionOptions) > Publication.Config > URL-intersection inference.
    Explicit boolean false suppresses inference. Explicit-removal failures terminate; inferred-removal failures warn and continue.
  #>
  param (
    $Publication,
    [string]$Identifier,
    [string]$ReferenceIdentifier,
    $ReferenceManifest,
    $UpdatedManifest,
    [string]$Revision,
    [scriptblock]$Logger,
    [Collections.IDictionary]$TaskConfig,
    [string]$ReferenceVersion
  )
  $Plan = @{ Deletions = @(); Reason = $null; Inferred = $false; RemoveVersion = $null; LookupStatus = $null }
  $TargetRemovalVersion = if (-not [string]::IsNullOrWhiteSpace($ReferenceVersion)) { $ReferenceVersion } elseif ($ReferenceManifest) { [string]$ReferenceManifest.PackageVersion } else { '' }
  if ([string]::IsNullOrWhiteSpace($TargetRemovalVersion) -or ($ReferenceIdentifier -ceq $Identifier -and $TargetRemovalVersion -ceq $UpdatedManifest.PackageVersion)) { return $Plan }

  $HasExplicit = $false
  $ExplicitValue = $false
  if ($TaskConfig -is [Collections.IDictionary] -and ([Collections.IDictionary]$TaskConfig).Contains('RemoveLastVersion')) {
    if ($TaskConfig['RemoveLastVersion'] -isnot [bool]) { throw 'Task RemoveLastVersion must be a boolean.' }
    $HasExplicit = $true
    $ExplicitValue = [bool]$TaskConfig['RemoveLastVersion']
  } elseif ('RemoveLastVersion' -in $Publication.Config.Keys) {
    if ($Publication.Config['RemoveLastVersion'] -isnot [bool]) { throw 'Publication RemoveLastVersion must be a boolean.' }
    $HasExplicit = $true
    $ExplicitValue = [bool]$Publication.Config['RemoveLastVersion']
  }

  if ($HasExplicit -and -not $ExplicitValue) { return $Plan }
  $Plan.Inferred = -not $HasExplicit
  if ($Plan.Inferred -and $ReferenceIdentifier -cne $Identifier) { return $Plan }
  try {
    $Reader = if ($Publication.Config.Mode -ceq 'Commit') { $Publication.Writer } else { $Publication.PullRequest }
    $Read = $Reader.ReadManifestsAt($ReferenceIdentifier, $TargetRemovalVersion, $Revision)
    $Plan.LookupStatus = [string]$Read.Status
    if ($Read.Status -cne 'Found') {
      if ($Plan.Inferred -and $Read.Status -cin 'PackageNotFound', 'VersionNotFound') { return $Plan }
      throw 'The published version selected for removal is unavailable.'
    }
    $Published = ConvertFrom-WinGetManifestYaml -Content $Read.Documents -ErrorAction Stop
    if ($Published.PackageIdentifier -cne $ReferenceIdentifier -or $Published.PackageVersion -cne $TargetRemovalVersion) { throw 'The removal read returned a different package or version.' }
    if ($Plan.Inferred) {
      if (!(Test-WinGetInstallerUrlIntersection -ReferenceInstaller $Published.Installers -DifferenceInstaller $UpdatedManifest.Installers)) { return $Plan }
      $Plan.Reason = 'An installer URL is reused for a different version'
    } else { $Plan.Reason = 'RemoveLastVersion is configured' }
    $Files = @($Reader.ReadVersionFiles($ReferenceIdentifier, $TargetRemovalVersion, $Revision))
    if ($Files.Count -lt 3) { throw 'A complete version manifest set was not returned.' }
    $Plan.Deletions = $Files
    $Plan.RemoveVersion = $TargetRemovalVersion
  } catch {
    if (!$Plan.Inferred) { throw }
    $null = & $Logger "Could not remove '$ReferenceIdentifier/${TargetRemovalVersion}': $_. Continuing without inferred removal." 'Warning'
    $Plan.Reason = $null
  }
  return $Plan
}

Export-ModuleMember -Function ConvertTo-WinGetPendingPackageFileChange, Get-WinGetPullRequestConflictInfo, Test-WinGetInstallerUrlIntersection, New-WinGetSubmissionPlan, Get-WinGetDestinationClaimKey, Get-WinGetPublicationDescriptor, Select-WinGetTaskPublications, Assert-WinGetPublicationPolicy, Get-WinGetPublicationOpenPullRequests, Test-WinGetPublicationPullRequestEquality, Get-WinGetPublicationRemoval
