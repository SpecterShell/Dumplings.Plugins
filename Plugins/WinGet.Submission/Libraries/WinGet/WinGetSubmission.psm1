# Apply default function parameters
if ($DumplingsDefaultParameterValues) { $PSDefaultParameterValues = $DumplingsDefaultParameterValues }
# Force stop on error
$ErrorActionPreference = 'Stop'
# Force stop on undefined variables or properties
Set-StrictMode -Version 3

$Script:DumplingsPluginConfiguration = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot '../../Defaults.psd1')

function Get-WinGetSubmissionOption {
  param (
    [Parameter(Mandatory)][string]$Name,
    [Collections.IDictionary]$TaskConfig,
    [switch]$AsList
  )

  $Prefixed = "WinGet${Name}"
  # Precedence: Task.Config > global preference > plugin configuration (Preset.yaml over Defaults.psd1).
  # Collections are emitted as one object so an explicit empty list survives the pipeline.
  $Found = $false
  $Value = $null
  if ($null -ne $TaskConfig) {
    foreach ($Key in $Prefixed, $Name) {
      if (-not $Found -and $TaskConfig.Contains($Key) -and $null -ne $TaskConfig[$Key]) { $Value = $TaskConfig[$Key]; $Found = $true }
    }
  }
  $PrefVar = Get-Variable -Name DumplingsPreference -Scope Global -ValueOnly -ErrorAction Ignore
  if (-not $Found -and $PrefVar -is [Collections.IDictionary]) {
    foreach ($Key in $Prefixed, $Name) {
      if (-not $Found -and $PrefVar.Contains($Key) -and $null -ne $PrefVar[$Key]) { $Value = $PrefVar[$Key]; $Found = $true }
    }
  }
  if (-not $Found -and $Script:DumplingsPluginConfiguration -is [Collections.IDictionary] -and $Script:DumplingsPluginConfiguration.Contains($Name)) {
    $Value = $Script:DumplingsPluginConfiguration[$Name]
  }
  if ($AsList) { return , [string[]]@($Value | Where-Object { $null -ne $_ }) }
  if ($Value -is [Collections.IList]) { return , $Value }
  return $Value
}

function Invoke-WinGetSubmissionFailureBranchCleanup {
  param (
    [Parameter(Mandatory)][scriptblock]$Logger,
    [Parameter(Mandatory)][string]$BranchName,
    [Parameter(Mandatory)][string]$OriginRepoOwner,
    [Parameter(Mandatory)][string]$OriginRepoName,
    [Parameter(Mandatory)][string]$UpstreamRepoOwner,
    [Parameter(Mandatory)][string]$UpstreamRepoName
  )

  try {
    $ExistingHeadPrs = @(Get-WinGetGitHubPullRequestForHead -HeadOwner $OriginRepoOwner -HeadBranch $BranchName -RepoOwner $UpstreamRepoOwner -RepoName $UpstreamRepoName)
  } catch {
    $null = & $Logger "Failed to verify whether any pull request references branch '${BranchName}' after submission failure. Keeping branch for safety: ${_}" 'Warning'
    return
  }
  if ($ExistingHeadPrs.Count -gt 0) {
    $PrList = @($ExistingHeadPrs | ForEach-Object { "#$($_.number) ($($_.state))" }) -join ', '
    $null = & $Logger "Keeping branch '${BranchName}' after submission failure because pull request(s) already reference it: ${PrList}" 'Warning'
    return
  }
  Invoke-WinGetSubmissionCandidateBranchCleanup -Logger $Logger -BranchName $BranchName -RepoOwner $OriginRepoOwner -RepoName $OriginRepoName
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
  .OUTPUTS
    Plan object with TargetVersionExists, IsRollback, LatestPublishedVersion,
    HigherPublishedVersions, Removals, and ordered Actions.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Pure planning helper with no external side effects.')]
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][string]$PackageIdentifier,
    [Parameter(Mandatory)][string]$TargetVersion,
    [AllowEmptyCollection()][string[]]$PublishedVersions = @(),
    [AllowEmptyCollection()][string[]]$RemoveVersions = @(),
    [ValidateRange(0, [int]::MaxValue)][int]$MaxRollbackRemovalPullRequests = 2,
    [switch]$PackageIsMissing,
    [switch]$IsIdentifierChange
  )

  [string[]]$PublishedList = @(if (-not $PackageIsMissing -and -not $IsIdentifierChange) {
      $PublishedVersions | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Sort-Object -Property { [WinGetVersion]$_ }
    })
  $PublishedSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($Ver in $PublishedList) { $null = $PublishedSet.Add($Ver) }

  $TargetVersionExists = $PublishedSet.Contains($TargetVersion)
  $LatestPublished = if ($PublishedList.Length -gt 0) { $PublishedList[$PublishedList.Length - 1] } else { $null }
  $IsRollback = $null -ne $LatestPublished -and (([WinGetVersion]$TargetVersion).CompareTo([WinGetVersion]$LatestPublished) -lt 0)

  [string[]]$HigherPublished = @(if ($IsRollback) {
      $PublishedList | Where-Object { ([WinGetVersion]$_).CompareTo([WinGetVersion]$TargetVersion) -gt 0 } | Sort-Object -Property { [WinGetVersion]$_ } -Descending
    })

  $RemovalSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  $CombinedRemovals = [Collections.Generic.List[string]]::new()
  foreach ($Candidate in (@($RemoveVersions) + @($HigherPublished))) {
    if ([string]::IsNullOrWhiteSpace($Candidate) -or $Candidate -ceq $TargetVersion) { continue }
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

function Get-WinGetLocalRepoPath {
  <#
  .SYNOPSIS
    Get the location of local winget-pkgs repo
  .PARAMETER RepoName
    The name of the repo
  .PARAMETER RootPath
    The path to the folder containing the manifests
  #>
  [OutputType([string])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, HelpMessage = 'The name of the repo')]
    [string]$RepoName = 'winget-pkgs',
    [Parameter(HelpMessage = 'The path to the folder containing the manifests')]
    [string]$RootPath
  )

  if ((Test-Path -Path 'Variable:\DumplingsPreference') -and -not [string]::IsNullOrWhiteSpace($Global:DumplingsPreference['LocalRepoPath']) -and (Test-Path -Path ($Path = Join-Path $Global:DumplingsPreference.LocalRepoPath $RootPath))) {
    return Resolve-Path -Path $Path
  } elseif ((Test-Path -Path 'Env:\GITHUB_WORKSPACE') -and (Test-Path -Path ($Path = Join-Path $Env:GITHUB_WORKSPACE $RepoName $RootPath))) {
    return Resolve-Path -Path $Path
  } elseif ((Test-Path -Path 'Variable:\DumplingsRoot') -and (Test-Path -Path ($Path = Join-Path $Global:DumplingsRoot '..' $RepoName $RootPath))) {
    return Resolve-Path -Path $Path
  }

  $CheckoutRoot = Join-Path $PSScriptRoot '../../../..'
  $RepositoryParent = if (Test-Path -LiteralPath (Join-Path $CheckoutRoot 'PluginStore.psd1') -PathType Leaf) {
    Join-Path $CheckoutRoot '../../..'
  } else { Join-Path $PSScriptRoot '../../../../..' }
  $Path = Join-Path $RepositoryParent $RepoName $RootPath
  if (Test-Path -Path $Path) { return Resolve-Path -Path $Path }
}

$GitHubTokenUsername = $null
$IceMetadataPullRequestMarker = '<!-- dumplings:ice-metadata -->'
$IceMetadataPullRequestSuffix = ' (deferred metadata)'

function Get-WinGetLocalPackageVersionsStrict {
  <#
  .SYNOPSIS
    Discover local package versions with typed absence and integrity validation.
    Matches WinGetLocalRepositoryReader semantics so malformed directories,
    regular files, symlinks/junctions, or incomplete local manifest sets throw
    instead of silently falling back to remote GitHub.
  #>
  param (
    [Parameter(Mandatory)][string]$PackageIdentifier,
    [Parameter(Mandatory)][string]$RootPath
  )

  $ResolvedRoot = [IO.Path]::GetFullPath($RootPath)
  $RootItem = $null
  try { $RootItem = Get-Item -LiteralPath $ResolvedRoot -Force -ErrorAction Stop }
  catch [Management.Automation.ItemNotFoundException] { return @{ Status = 'MissingLocalRoot'; Versions = [string[]]@() } }
  if ($RootItem -isnot [IO.DirectoryInfo]) { throw "Manifest repository path is not a directory: $ResolvedRoot" }

  $Relative = Get-WinGetLocalPackagePath -PackageIdentifier $PackageIdentifier
  $Current = $ResolvedRoot
  $PackageItem = $null
  foreach ($Part in ($Relative -split '[\\/]')) {
    $Current = [IO.Path]::Combine($Current, $Part)
    $Item = $null
    try { $Item = Get-Item -LiteralPath $Current -Force -ErrorAction Stop }
    catch [Management.Automation.ItemNotFoundException] { return @{ Status = 'PackageNotFound'; Versions = [string[]]@() } }
    if ($Item -isnot [IO.DirectoryInfo]) { throw "Manifest repository path is not a directory: $Current" }
    if ($Item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
      throw "A package directory must not be a symbolic link or junction: $Current"
    }
    $PackageItem = $Item
  }

  $Versions = @(foreach ($Entry in (Get-ChildItem -LiteralPath $PackageItem.FullName -Directory -Force -ErrorAction Stop)) {
      if ($Entry.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw "A package directory must not be a symbolic link or junction: $($Entry.FullName)"
      }
      $Files = @(Get-WinGetLocalManifests -PackageIdentifier $PackageIdentifier -Path $Entry.FullName)
      if (-not $Files.Count) { continue }
      $HasVersionManifest = $false
      foreach ($File in $Files) {
        if ($File.Attributes -band [IO.FileAttributes]::ReparsePoint) {
          throw "A manifest must not be a symbolic link: $($File.Name)"
        }
        if ($File.Name -ceq "${PackageIdentifier}.yaml") { $HasVersionManifest = $true }
      }
      if ($HasVersionManifest) { $Entry.Name }
      else { throw "Incomplete local manifest set for '$PackageIdentifier' in '$($Entry.Name)'." }
    })
  if (-not $Versions.Count) { return @{ Status = 'PackageNotFound'; Versions = [string[]]@() } }
  $SortedVersions = [string[]]@($Versions | Sort-Object -Property { [WinGetVersion]$_ } -Stable)
  return @{ Status = 'Found'; Versions = $SortedVersions }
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
  .PARAMETER PullRequest
    Matching open pull request objects returned by the GitHub search API.
  .PARAMETER TokenUsername
    Login associated with the GitHub API token. Matching pull requests are
    excluded from blocking even if the login also appears in BlockingUsername.
  .PARAMETER BlockingUsername
    Optional GitHub logins whose pull requests should block submission.
  .PARAMETER UseConfiguredBlockingUsers
    Apply BlockingUsername as an allowlist of blocking authors. Without this
    switch, all authors other than TokenUsername are considered blocking.
  .OUTPUTS
    An object containing SelfPullRequests, BlockingPullRequests,
    IgnoredPullRequests, and the normalized configured usernames.
  #>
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
    # GitHub logins are case-insensitive, so normalize membership through an
    # ordinal-ignore-case set while retaining the API objects for diagnostics.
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

      # The token owner's PRs are managed after submission and never represent
      # a competing submission, regardless of the configured blocking list.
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

function ConvertTo-WinGetGitHubFileChangeFingerprint {
  <#
  .SYNOPSIS
    Convert GitHub changed-file objects into deterministic change identities.
  .DESCRIPTION
    Exact submission comparison needs more than filenames. Added, modified,
    copied, and renamed files include the resulting Git blob SHA; removals are
    identified by path and status because no resulting blob exists. Renames also
    retain the previous path. Input order does not affect the result.
  .PARAMETER FileChange
    File objects returned by the compare or pull-request files GitHub APIs.
  .OUTPUTS
    Ordinally sorted JSON identities suitable for exact sequence comparison.
  #>
  [OutputType([string[]])]
  param (
    [Parameter(ValueFromPipeline)]
    [AllowNull()]
    [object[]]$FileChange
  )

  begin {
    $Fingerprints = [System.Collections.Generic.List[string]]::new()
  }

  process {
    foreach ($Change in @($FileChange)) {
      if ($null -eq $Change) { continue }

      # GitHub responses are PSCustomObjects, while synthetic callers may use
      # dictionaries. Read both without relying on PowerShell's property adapter.
      $ReadValue = {
        param ($InputObject, [string]$Name)
        if ($InputObject -is [System.Collections.IDictionary]) {
          if ($InputObject.Contains($Name)) { return $InputObject[$Name] }
          return $null
        }
        $Property = $InputObject.PSObject.Properties[$Name]
        return $null -ne $Property ? $Property.Value : $null
      }

      $FileName = [string](& $ReadValue $Change 'filename')
      $Status = [string](& $ReadValue $Change 'status')
      if ([string]::IsNullOrWhiteSpace($FileName) -or [string]::IsNullOrWhiteSpace($Status)) {
        throw 'A GitHub file change is missing its filename or status and cannot be compared exactly.'
      }

      $NormalizedStatus = $Status.ToLowerInvariant()
      $BlobSha = $NormalizedStatus -eq 'removed' ? '' : [string](& $ReadValue $Change 'sha')
      if ($NormalizedStatus -ne 'removed' -and [string]::IsNullOrWhiteSpace($BlobSha)) {
        throw "GitHub did not return a resulting blob SHA for changed file '${FileName}'."
      }

      $Identity = [ordered]@{
        FileName         = $FileName
        Status           = $NormalizedStatus
        PreviousFileName = [string](& $ReadValue $Change 'previous_filename')
        BlobSha          = $BlobSha
      }
      $Fingerprints.Add(($Identity | ConvertTo-Json -Compress))
    }
  }

  end {
    [string[]]$Result = $Fingerprints.ToArray()
    [Array]::Sort($Result, [StringComparer]::Ordinal)
    return $Result
  }
}

function Test-WinGetSubmissionConfirmedRejection {
  param ([Parameter(Mandatory)]$ErrorObject)

  if (Get-Command -Name 'Get-NetworkConfirmedRejectionKind' -ErrorAction Ignore) {
    return $null -ne (Get-NetworkConfirmedRejectionKind -ErrorObject $ErrorObject)
  }
  if (Get-Command -Name 'Test-NetworkRateLimitException' -ErrorAction Ignore) {
    return [bool](Test-NetworkRateLimitException -ErrorObject $ErrorObject)
  }
  return $false
}

function Get-WinGetSubmissionCandidateChange {
  <#
  .SYNOPSIS
    Compare the candidate commit with the upstream base branch, tolerating compare-endpoint lag
  .DESCRIPTION
    The GitHub compare endpoint can briefly lag behind a newly created commit
    and report an empty diff or an unknown reference. Comparing the exact
    commit SHA instead of the branch name avoids stale branch references, and
    an empty result is accepted only after every attempt reports it.
  .PARAMETER Base
    Base branch, tag, commit SHA, or owner-qualified Git reference.
  .PARAMETER Head
    Head commit SHA or owner-qualified Git reference.
  .PARAMETER RepoOwner
    Owner of the repository whose fork network contains both references.
  .PARAMETER RepoName
    Name of the repository whose fork network contains both references.
  .PARAMETER MaxAttempts
    Maximum number of compare attempts before accepting an empty diff or the last error.
  .PARAMETER MaxRetryDelaySeconds
    Maximum delay between attempts, in seconds.
  .OUTPUTS
    The changed-file objects reported by the compare endpoint.
  #>
  [OutputType([object[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The base Git reference')]
    [string]$Base,
    [Parameter(Mandatory, HelpMessage = 'The head Git reference')]
    [string]$Head,
    [Parameter(Mandatory, HelpMessage = 'The owner of the repository')]
    [string]$RepoOwner,
    [Parameter(Mandatory, HelpMessage = 'The name of the repository')]
    [string]$RepoName,
    [Parameter(HelpMessage = 'The maximum number of compare attempts')]
    [int]$MaxAttempts = 6,
    [Parameter(HelpMessage = 'The maximum delay between attempts, in seconds')]
    [int]$MaxRetryDelaySeconds = 5
  )

  $LastError = $null
  foreach ($Attempt in 1..$MaxAttempts) {
    try {
      $Comparison = Get-WinGetGitHubComparison -Base $Base -Head $Head -RepoOwner $RepoOwner -RepoName $RepoName
      $Changes = @($Comparison.files)
      if ($Changes.Count -gt 0 -or $Attempt -eq $MaxAttempts) { return $Changes }
    } catch {
      if (Test-WinGetSubmissionConfirmedRejection -ErrorObject $_) {
        throw
      }
      $LastError = $_
    }
    if ($Attempt -lt $MaxAttempts) { Start-Sleep -Seconds ([Math]::Min($MaxRetryDelaySeconds, $Attempt)) }
  }

  throw "Failed to compare the candidate changes with ${RepoOwner}/${RepoName}:${Base}: $LastError"
}

function Test-WinGetGitHubFileChangeEquality {
  <#
  .SYNOPSIS
    Test whether two GitHub file-change collections describe the same change.
  .PARAMETER ReferenceChange
    Existing pull-request file changes.
  .PARAMETER DifferenceChange
    Candidate branch file changes.
  .OUTPUTS
    True only when paths, statuses, rename sources, and resulting blobs match.
  #>
  [OutputType([bool])]
  param (
    [AllowNull()]
    [object[]]$ReferenceChange,
    [AllowNull()]
    [object[]]$DifferenceChange
  )

  $ReferenceFingerprint = @(ConvertTo-WinGetGitHubFileChangeFingerprint -FileChange $ReferenceChange)
  $DifferenceFingerprint = @(ConvertTo-WinGetGitHubFileChangeFingerprint -FileChange $DifferenceChange)
  if ($ReferenceFingerprint.Count -ne $DifferenceFingerprint.Count) { return $false }

  for ($Index = 0; $Index -lt $ReferenceFingerprint.Count; $Index++) {
    if ($ReferenceFingerprint[$Index] -cne $DifferenceFingerprint[$Index]) { return $false }
  }
  return $true
}

function Select-WinGetPullRequestForClosure {
  <#
  .SYNOPSIS
    Select unique pull requests that have not already been closed in this run.
  .PARAMETER PullRequest
    Pull request objects to consider.
  .PARAMETER ExcludedNumber
    Pull request numbers that must not be selected, including newly created or
    already closed pull requests.
  .PARAMETER PreserveIceMetadata
    Skip deferred metadata PRs during package-wide version supersession.
  .OUTPUTS
    Unique pull request objects in their original order.
  #>
  [OutputType([object[]])]
  param (
    [AllowNull()]
    [object[]]$PullRequest,
    [AllowNull()]
    [long[]]$ExcludedNumber,
    [switch]$PreserveIceMetadata
  )

  $Excluded = [System.Collections.Generic.HashSet[long]]::new()
  foreach ($Number in @($ExcludedNumber)) { $null = $Excluded.Add($Number) }
  $Selected = [System.Collections.Generic.List[object]]::new()
  $Seen = [System.Collections.Generic.HashSet[long]]::new()

  foreach ($Item in @($PullRequest)) {
    if ($null -eq $Item) { continue }
    if ($PreserveIceMetadata -and ($Item.title -clike "*$Script:IceMetadataPullRequestSuffix" -or
        [string]($Item.PSObject.Properties['body'])?.Value -clike "*$Script:IceMetadataPullRequestMarker*")) { continue }
    $Number = [long]$Item.number
    if ($Number -gt 0 -and -not $Excluded.Contains($Number) -and $Seen.Add($Number)) {
      $Selected.Add($Item)
    }
  }

  return $Selected.ToArray()
}

function Invoke-WinGetSubmissionCandidateBranchCleanup {
  <#
  .SYNOPSIS
    Best-effort cleanup for a candidate branch that will not become a pull request.
  .PARAMETER Logger
    Callback accepting a message and log level.
  .PARAMETER BranchName
    Candidate branch to remove.
  .PARAMETER RepoOwner
    Owner of the fork containing the candidate branch.
  .PARAMETER RepoName
    Name of the fork containing the candidate branch.
  #>
  param (
    [Parameter(Mandatory)][scriptblock]$Logger,
    [Parameter(Mandatory)][string]$BranchName,
    [Parameter(Mandatory)][string]$RepoOwner,
    [Parameter(Mandatory)][string]$RepoName
  )

  try {
    $null = Remove-WinGetGitHubBranch -Name $BranchName -RepoOwner $RepoOwner -RepoName $RepoName
    $null = & $Logger "Removed unused candidate branch ${RepoOwner}:${BranchName}" 'Verbose'
  } catch {
    # Abort submission even if cleanup fails. Report the
    # orphaned branch without replacing the more important no-op decision.
    $null = & $Logger "Failed to remove unused candidate branch ${RepoOwner}:${BranchName}: ${_}" 'Warning'
  }
}

function Test-WinGetInstallerUrlIntersection {
  <#
  .SYNOPSIS
    Test whether two installer collections contain an identical installer URL.
  .DESCRIPTION
    Reads InstallerUrl explicitly from dictionary-backed or object-backed
    installer entries and performs an ordinal set comparison. Compare-Object's
    -Property adapter cannot read keys from OrderedDictionary instances and
    therefore incorrectly treats every missing adapted property as equal.
  .PARAMETER ReferenceInstaller
    Installer entries from the existing manifest version.
  .PARAMETER DifferenceInstaller
    Installer entries from the newly generated manifest version.
  .OUTPUTS
    True when at least one non-empty InstallerUrl occurs in both collections;
    otherwise false.
  #>
  [OutputType([bool])]
  param (
    [AllowNull()]
    [object[]]$ReferenceInstaller,
    [AllowNull()]
    [object[]]$DifferenceInstaller
  )

  # URL paths and query strings can be case-sensitive. Compare the authored
  # manifest values exactly instead of applying culture or URI normalization.
  $ReferenceUrls = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($Installer in @($ReferenceInstaller)) {
    if ($null -eq $Installer) { continue }

    # Logical WinGet models normally use ordered dictionaries, while callers
    # and tests may provide PSCustomObject entries. Read both representations.
    $InstallerUrl = if ($Installer -is [System.Collections.IDictionary]) {
      if ($Installer.Contains('InstallerUrl')) { [string]$Installer['InstallerUrl'] }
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
      if ($Installer.Contains('InstallerUrl')) { [string]$Installer['InstallerUrl'] }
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

function Invoke-WinGetSubmissionManifestRemoval {
  <#
  .SYNOPSIS
    Remove a previous package version while applying the submission failure policy.
  .DESCRIPTION
    Explicitly configured removals are required and propagate failures. Automatically inferred
    removals caused by a reused installer URL are best-effort: a failure keeps the successful
    new-version commit and emits a warning instead of aborting submission.
  .PARAMETER Logger
    Callback accepting a message and log level.
  .PARAMETER PackageIdentifier
    Identifier of the package version to remove.
  .PARAMETER PackageVersion
    Version whose manifest files should be removed.
  .PARAMETER RepoOwner
    Owner of the repository branch receiving the removal commit.
  .PARAMETER RepoName
    Name of the repository branch receiving the removal commit.
  .PARAMETER RepoBranch
    Branch that already contains the new-version commit.
  .PARAMETER RepoSha
    Current commit SHA. This is retained when a best-effort removal fails.
  .PARAMETER RootPath
    Manifest root path in the repository.
  .PARAMETER CommitMessage
    Headline for the removal commit.
  .PARAMETER WarnOnFailure
    Downgrade removal failures to warnings and return RepoSha unchanged.
  .OUTPUTS
    An object containing CommitSha, Succeeded, and ErrorMessage.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][scriptblock]$Logger,
    [Parameter(Mandatory)][string]$PackageIdentifier,
    [Parameter(Mandatory)][string]$PackageVersion,
    [Parameter(Mandatory)][string]$RepoOwner,
    [Parameter(Mandatory)][string]$RepoName,
    [Parameter(Mandatory)][string]$RepoBranch,
    [Parameter(Mandatory)][string]$RepoSha,
    [Parameter(Mandatory)][string]$RootPath,
    [Parameter(Mandatory)][string]$CommitMessage,
    [switch]$WarnOnFailure
  )

  try {
    $CommitSha = Remove-WinGetGitHubManifests -PackageIdentifier $PackageIdentifier -PackageVersion $PackageVersion -RepoOwner $RepoOwner -RepoName $RepoName -RepoBranch $RepoBranch -RepoSha $RepoSha -RootPath $RootPath -CommitMessage $CommitMessage
    return [pscustomobject]@{
      CommitSha    = $CommitSha
      Succeeded    = $true
      ErrorMessage = $null
    }
  } catch {
    if (-not $WarnOnFailure -or (Test-WinGetSubmissionConfirmedRejection -ErrorObject $_)) { throw }

    $ErrorMessage = [string]$_.Exception.Message
    $null = & $Logger "Failed to remove the manifests of version ${PackageVersion}: ${ErrorMessage}. Continuing with the new-version commit only." 'Warning'
    return [pscustomobject]@{
      CommitSha    = $RepoSha
      Succeeded    = $false
      ErrorMessage = $ErrorMessage
    }
  }
}

function Get-WinGetSubmissionRepository {
  <#
  .SYNOPSIS
    Resolve the WinGet submission destination without reading credentials or contacting GitHub.
  .PARAMETER Config
    Task settings, which take precedence over runner preferences and defaults.
  .PARAMETER IceBinding
    Normalize GitHub owner and repository names and validate the destination for persistence.
    An unconfigured fork owner is retained as empty and cannot authorize delivery.
  #>
  [CmdletBinding()]
  [OutputType([Collections.IDictionary])]
  param (
    [Parameter(Mandatory)][Collections.IDictionary]$Config,
    [switch]$IceBinding
  )

  $Preference = Get-Variable -Name DumplingsPreference -Scope Global -ValueOnly -ErrorAction Ignore
  $Repository = [ordered]@{
    UpstreamOwner  = [string]($Config['WinGetUpstreamRepoOwner'] ?? ${Preference}?['WinGetUpstreamRepoOwner'] ?? 'microsoft')
    UpstreamName   = [string]($Config['WinGetUpstreamRepoName'] ?? ${Preference}?['WinGetUpstreamRepoName'] ?? 'winget-pkgs')
    UpstreamBranch = [string]($Config['WinGetUpstreamRepoBranch'] ?? ${Preference}?['WinGetUpstreamRepoBranch'] ?? 'master')
    OriginOwner    = ($Script:SubmissionOriginOwner = [string](Get-WinGetSubmissionOption -Name 'OriginRepoOwner' -TaskConfig $Config)) ? $Script:SubmissionOriginOwner : [string]$env:GITHUB_REPOSITORY_OWNER
    OriginName     = [string]($Config['WinGetOriginRepoName'] ?? ${Preference}?['WinGetOriginRepoName'] ?? 'winget-pkgs')
    OriginBranch   = [string]($Config['WinGetOriginRepoBranch'] ?? ${Preference}?['WinGetOriginRepoBranch'] ?? 'master')
    RootPath       = [string]($Config['WinGetRootPath'] ?? ${Preference}?['WinGetRootPath'] ?? 'manifests')
  }
  if ($IceBinding) {
    if ($Repository.UpstreamOwner -notmatch '\A[a-z0-9][a-z0-9-]*\z' -or
      ($Repository.OriginOwner -and $Repository.OriginOwner -notmatch '\A[a-z0-9][a-z0-9-]*\z')) {
      throw [ArgumentException]::new('Invalid WinGet repository owner for Ice delivery.')
    }
    foreach ($Name in $Repository.UpstreamName, $Repository.OriginName) {
      if ($Name -notmatch '\A[a-z0-9_.-]+\z' -or $Name -in '.', '..') {
        throw [ArgumentException]::new('Invalid WinGet repository name for Ice delivery.')
      }
    }
    foreach ($Path in $Repository.UpstreamBranch, $Repository.OriginBranch, $Repository.RootPath) {
      if ($Path -notmatch '\A[a-z0-9_.+-]+(?:/[a-z0-9_.+-]+)*\z' -or $Path -match '(?:^|/)\.{1,2}(?:/|$)') {
        throw [ArgumentException]::new('Invalid WinGet branch or manifest root for Ice delivery.')
      }
    }
    foreach ($Key in 'UpstreamOwner', 'UpstreamName', 'OriginOwner', 'OriginName') {
      $Repository[$Key] = $Repository[$Key].ToLowerInvariant()
    }
  }
  return $Repository
}

function ConvertTo-SubmissionReleaseDate {
  param ($Time)

  $Culture = [Globalization.CultureInfo]::InvariantCulture
  $Date = [datetimeoffset]::MinValue
  if ($Time -is [DateOnly]) { return $Time.ToString('yyyy-MM-dd', $Culture) }
  if ($Time -is [datetimeoffset] -or $Time -is [datetime]) { return $Time.ToUniversalTime().ToString('yyyy-MM-dd', $Culture) }
  if ($Time -is [string] -and [datetimeoffset]::TryParse($Time, $Culture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$Date)) {
    return $Date.ToUniversalTime().ToString('yyyy-MM-dd', $Culture)
  }
}

function New-WinGetPublicationManifest {
  <#
  .SYNOPSIS
    Project a candidate release onto a repository's logical manifest baseline.
  .PARAMETER Task
    Task context containing candidate state and borrowed installer files.
  .PARAMETER Manifest
    Logical baseline from the selected reader. No repository operations occur here.
  .PARAMETER ManifestVersion
    Optional authoring policy supplied by the publication instance.
  .PARAMETER Services
    Optional installer update services, separate from repository bindings.
  .PARAMETER SkipInstallerAnalysis
    Preserve the caller's explicit analysis policy.
  .PARAMETER Logger
    Task logger receiving a message and level.
  .OUTPUTS
    One updated logical manifest. Candidate installer entries are not mutated.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Projects in-memory data and delegates installer acquisition to the existing updater.')]
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)]$Task,
    [Parameter(Mandatory)]$Manifest,
    [string]$ManifestVersion,
    [Collections.IDictionary]$Services,
    [switch]$SkipInstallerAnalysis,
    [switch]$PreserveReleaseNotes,
    [scriptblock]$Logger = { param($Message, $Level) Write-Verbose "[$Level] $Message" }
  )

  $Identifier = $Task.Config['WinGetNewPackageIdentifier'] ?? $Task.Config['WinGetNewIdentifier'] ?? $Task.Config['WinGetPackageIdentifier'] ?? $Task.Config['WinGetIdentifier']
  $Version = $Task.CurrentState.Contains('RealVersion') ? $Task.CurrentState.RealVersion : $Task.CurrentState.Version
  $Installers = Copy-Object $Task.CurrentState.Installer
  if ($Task.CurrentState['ReleaseTime']) {
    $Date = (ConvertTo-SubmissionReleaseDate $Task.CurrentState.ReleaseTime) ?? (throw 'Invalid WinGet ReleaseTime.')
    foreach ($Installer in $Installers) {
      $Installer.ReleaseDate = if ($null -eq $Installer['ReleaseDate']) { $Date } else {
        (ConvertTo-SubmissionReleaseDate $Installer['ReleaseDate']) ?? (throw 'Invalid installer ReleaseDate.')
      }
    }
  }
  $Options = @{}
  if ($Task.PSObject.Properties['InstallerFileEvidence']) { $Options.InstallerFileEvidence = $Task.InstallerFileEvidence }
  if ($Task.PSObject.Properties['InstallerVerifications'] -and $null -ne $Task.InstallerVerifications) { $Options.InstallerVerifications = $Task.InstallerVerifications }
  if ($Task.Config.Contains('InstallerVerification') -and $null -ne $Task.Config['InstallerVerification']) { $Options.InstallerVerificationConfig = $Task.Config['InstallerVerification'] }
  if ($Task.PSObject.Properties['Path'] -and -not [string]::IsNullOrWhiteSpace([string]$Task.Path)) { $Options.TaskRootPath = [string]$Task.Path }
  if ($Task.PSObject.Properties['InstallerSignatureRecords']) { $Options.SignatureTask = $Task }
  if ($Task.Config.Contains('WinGetInstallerAcquisitionPolicy')) { $Options.InstallerAcquisitionPolicy = $Task.Config['WinGetInstallerAcquisitionPolicy'] }
  if ($PSBoundParameters.ContainsKey('ManifestVersion')) {
    $Options.ManifestVersion = Get-WinGetAuthoringManifestVersion -ManifestVersion $ManifestVersion
  } elseif ($Task.Config.Contains('WinGetManifestVersion')) {
    $Options.ManifestVersion = Get-WinGetAuthoringManifestVersion -ManifestVersion $Task.Config['WinGetManifestVersion']
  }
  $EffectiveServices = @{}
  $TaskServices = if ($Task.PSObject.Properties['Services']) { $Task.Services } else { $null }
  if ($TaskServices -is [Collections.IDictionary]) {
    foreach ($SvcKey in 'WinGet.Download', 'Network.Web', 'WinGet.Update.Parser', 'WinGet.Update.Partial', 'Network.InstallerTracking.SidecarFetcher') {
      if ($TaskServices.Keys -ccontains $SvcKey) { $EffectiveServices[$SvcKey] = $TaskServices[$SvcKey] }
    }
  }
  if ($Services) {
    foreach ($SvcKey in $Services.Keys) { $EffectiveServices[$SvcKey] = $Services[$SvcKey] }
  }
  if ($EffectiveServices.Count -gt 0) { $Options.Services = $EffectiveServices }
  if ($SkipInstallerAnalysis) { $null = & $Logger 'Skipping installer analysis while generating WinGet manifests as configured' 'Info' }
  Update-WinGetManifest -Manifest $Manifest -NewPackageIdentifier $Identifier -PackageVersion $Version -InstallerEntries $Installers -LocaleEntries $Task.CurrentState.Locale -InstallerFiles $Task.InstallerFiles @Options -ReplaceInstallers:$Task.Config['WinGetReplaceMode'] -SkipInstallerAnalysis:$SkipInstallerAnalysis -PreserveReleaseNotes:$PreserveReleaseNotes -Logger $Logger
}

function Save-TaskReleaseReceipt {
  param($Task, [string]$Identifier, [string]$Version, [long]$PullRequestNumber, [string]$Status = 'Submitted')

  if ($Task.Config['StateFormat'] -ne 2 -or !($Task.PSObject.Properties['SnapshotId'])?.Value -or !$Global:DumplingsPreference['EnableWrite'] -or $Global:DumplingsPreference['Dry']) { return }
  $data = Get-DumplingsTaskData -Context $Task
  if (!$data.Contains('Submissions')) { $data.Submissions = [ordered]@{} }
  $receipt = [ordered]@{ PackageIdentifier = $Identifier; PackageVersion = $Version; Status = $Status }
  if ($PullRequestNumber -gt 0) {
    $receipt.PullRequestNumber = $PullRequestNumber
    $Binding = try { Get-WinGetSubmissionRepository -Config $Task.Config -IceBinding } catch [ArgumentException] { $null }
    foreach ($item in $data.PendingMetadata) {
      if ($Binding -and $item.SnapshotId -eq $Task.SnapshotId -and $item.Target.PackageIdentifier -ieq $Identifier -and $item.Target.PackageVersion -ceq $Version -and
        (Test-ObjectValueEqual -Left $item.Target['Repository'] -Right $Binding)) {
        $item.PullRequestNumber = $PullRequestNumber
      }
    }
  }
  $data.Submissions["Log_$($Task.SnapshotId)"] = $receipt
  Save-DumplingsTaskData -Context $Task
}

function Confirm-TaskFullPullRequestAttempt {
  param ($Repository, $Attempt)

  $Upstream = @{ RepoOwner = $Repository.UpstreamOwner; RepoName = $Repository.UpstreamName }
  $Head = "$($Repository.OriginOwner):$($Attempt.Branch)"
  $Base = $Repository.UpstreamBranch
  $Origin = "$($Repository.OriginOwner)/$($Repository.OriginName)"
  $Prs = Invoke-GitHubApi -Uri "https://api.github.com/repos/$($Upstream.RepoOwner)/$($Upstream.RepoName)/pulls?state=all&head=$([uri]::EscapeDataString($Head))&base=$([uri]::EscapeDataString($Base))"
  $Prs = @($Prs)
  if ($Prs.Count -eq 1 -and $Prs[0].number -gt 0) {
    $Pr = Get-WinGetGitHubPullRequest @Upstream -PullRequestNumber $Prs[0].number
    $Login = (Get-WinGetGitHubApiTokenUser).login
    if ($Login -and $Pr.number -eq $Prs[0].number -and ($Pr.state -eq 'open' -or $Pr.merged) -and $Pr.head.sha -ceq $Attempt.Commit -and
      $Pr.head.ref -ceq $Attempt.Branch -and $Pr.head.repo.full_name -ieq $Origin -and
      $Pr.base.ref -ceq $Base -and $Pr.user.login -ieq $Login) {
      return [long]$Pr.number
    }
  }
  throw "An earlier full PR request for '$Head' could not be confirmed. Inspect that head before retrying; no new PR was created."
}

function Send-WinGetManifest {
  <#
  .SYNOPSIS
    Generate and submit WinGet package manifests
  .DESCRIPTION
    Generate WinGet package manifests, upload them to the origin repo and create a pull request in the upstream repo
    Specifically, it does the following:
    1. Check existing pull requests in upstream.
    2. Generate new manifests using the information from current state.
    3. Validate new manifests.
    4. Upload new manifests to origin.
    5. Create pull requests in upstream.
  .PARAMETER Task
    Data context exposing the selected release, configuration, and installer files.
    Set Config.WinGetInstallerAcquisitionPolicy to Full to require complete bytes,
    or CachedOnly to reuse complete cached files without a new installer download.
    Omit it to retain existing task behavior.
  .PARAMETER SkipInstallerAnalysis
    Skip static installer parsing and family detection while retaining downloads, hashes, release-date handling, validation, and submission
  .PARAMETER Logger
    Callback accepting a message and log level. Defaults to console output.
  #>
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The task object to be handled')]
    $Task,

    [Parameter(HelpMessage = 'Skip static installer parsing and family detection')]
    [switch]$SkipInstallerAnalysis,

    [scriptblock]$Logger = { param($Message, $Level) if (Get-Command Write-Log -ErrorAction Ignore) { Write-Log -Object $Message -Level $Level } else { Write-Information -MessageData $Message -InformationAction Continue } }
  )

  process {
    #region Parameters
    $Repository = Get-WinGetSubmissionRepository -Config $Task.Config
    $UpstreamRepoOwner = $Repository.UpstreamOwner
    $UpstreamRepoName = $Repository.UpstreamName
    $UpstreamRepoBranch = $Repository.UpstreamBranch
    $OriginRepoOwner = $Repository.OriginOwner
    if (-not $OriginRepoOwner) { throw 'The WinGet origin repo owner is unset' }
    $OriginRepoName = $Repository.OriginName
    $OriginRepoBranch = $Repository.OriginBranch
    $RootPath = $Repository.RootPath
    $LocalRepoPath = Get-WinGetLocalRepoPath -RepoName $OriginRepoName -RootPath $RootPath -ErrorAction 'SilentlyContinue'

    [string]$RefPackageIdentifier = $Task.Config['WinGetPackageIdentifier'] ?? $Task.Config.WinGetIdentifier
    if (-not (Test-YamlObject -InputObject $RefPackageIdentifier -Schema (Get-WinGetManifestSchema -ManifestType version).properties.PackageIdentifier)) { throw "The PackageIdentifier `"${RefPackageIdentifier}`" is invalid" }
    [string]$NewPackageIdentifier = $Task.Config['WinGetNewPackageIdentifier'] ?? $Task.Config['WinGetNewIdentifier'] ?? $RefPackageIdentifier
    if (-not (Test-YamlObject -InputObject $NewPackageIdentifier -Schema (Get-WinGetManifestSchema -ManifestType version).properties.PackageIdentifier)) { throw "The PackageIdentifier `"${NewPackageIdentifier}`" is invalid" }
    [string]$NewPackageVersion = $Task.CurrentState.Contains('RealVersion') ? $Task.CurrentState.RealVersion : $Task.CurrentState.Version
    if (-not (Test-YamlObject -InputObject $NewPackageVersion -Schema (Get-WinGetManifestSchema -ManifestType version).properties.PackageVersion)) { throw "The PackageVersion `"${NewPackageVersion}`" is invalid" }
    $FullIntent = $Task.CurrentState['FullSubmissionIntent']
    if ($FullIntent) {
      $Binding = Get-WinGetSubmissionRepository -Config $Task.Config -IceBinding
      if (!$Global:DumplingsPreference['EnableWrite'] -or !$Global:DumplingsPreference['EnableSubmit'] -or $Global:DumplingsPreference['Dry'] -or
        !$Task.SnapshotId -or $FullIntent.ReferenceIdentifier -cne $RefPackageIdentifier -or $FullIntent.PackageIdentifier -cne $NewPackageIdentifier -or
        $FullIntent.PackageVersion -cne $NewPackageVersion -or !(Test-ObjectValueEqual -Left $FullIntent.Repository -Right $Binding)) {
        throw 'The saved full submission intent does not match the enabled WinGet profile.'
      }
      $Data = Get-DumplingsTaskData -Context $Task
      $ReceiptKey = "Log_$($Task.SnapshotId)"
      $Attempts = $Data['FullSubmissionAttempts']
      if ($Attempt = ${Attempts}?[$ReceiptKey]) {
        $Number = Confirm-TaskFullPullRequestAttempt $Binding $Attempt
        $Attempts.Remove($ReceiptKey)
        Save-TaskReleaseReceipt $Task $NewPackageIdentifier $NewPackageVersion $Number
        return
      }

      # A local checkout or fork can lag upstream. Never recover a full PR for an older release.
      $Upstream = @{ RepoOwner = $UpstreamRepoOwner; RepoName = $UpstreamRepoName }
      $UpstreamSha = (Get-WinGetGitHubBranch @Upstream -RepoBranch $UpstreamRepoBranch).object.sha
      if (!$UpstreamSha) { throw 'Could not confirm the upstream revision for the saved submission intent.' }
      $UpstreamVersion = Get-WinGetGitHubPackageVersion @Upstream -PackageIdentifier $NewPackageIdentifier -RepoBranch $UpstreamSha -RootPath $RootPath |
        Select-Object -Last 1
      if (!$UpstreamVersion -or [WinGetVersion]$UpstreamVersion -gt [WinGetVersion]$NewPackageVersion) {
        throw 'The saved submission is older than upstream or the published version could not be confirmed.'
      }
      if ($UpstreamVersion -ceq $NewPackageVersion) {
        Save-TaskReleaseReceipt $Task $NewPackageIdentifier $NewPackageVersion 0 'AlreadyPublished'
        return
      }
    }
    $PendingFallbackSetting = Get-WinGetSubmissionOption -Name 'PendingPackageFallback' -TaskConfig $Task.Config
    if ($PendingFallbackSetting -isnot [bool]) { throw 'WinGetPendingPackageFallback must be a YAML boolean, not a quoted string or number.' }
    $PendingFallbackEnabled = $PendingFallbackSetting
    $UseExactPublishedSetting = Get-WinGetSubmissionOption -Name 'UseExactPublishedVersionAsReference' -TaskConfig $Task.Config
    if ($null -ne $UseExactPublishedSetting -and $UseExactPublishedSetting -isnot [bool]) { throw 'UseExactPublishedVersionAsReference must be a boolean.' }
    $UseExactPublishedVersionAsReference = [bool]$UseExactPublishedSetting
    $AllowLowerPendingSetting = Get-WinGetSubmissionOption -Name 'AllowLowerVersionPendingPullRequestUpdate' -TaskConfig $Task.Config
    if ($null -ne $AllowLowerPendingSetting -and $AllowLowerPendingSetting -isnot [bool]) { throw 'AllowLowerVersionPendingPullRequestUpdate must be a boolean.' }
    $AllowLowerVersionPendingPullRequestUpdate = [bool]$AllowLowerPendingSetting
    $MaxRollbackRemovalSetting = Get-WinGetSubmissionOption -Name 'MaxRollbackRemovalPullRequests' -TaskConfig $Task.Config
    [int]$MaxRollbackRemovalPullRequests = if ($null -ne $MaxRollbackRemovalSetting) { [int]$MaxRollbackRemovalSetting } else { 2 }
    if ($MaxRollbackRemovalPullRequests -lt 0) { throw 'MaxRollbackRemovalPullRequests must be greater than or equal to 0.' }
    $LocalFallbackSetting = Get-WinGetSubmissionOption -Name 'LocalRepoFallbackToRemote' -TaskConfig $Task.Config
    if ($null -ne $LocalFallbackSetting -and $LocalFallbackSetting -isnot [bool]) { throw 'LocalRepoFallbackToRemote must be a boolean.' }
    $LocalFallbackEnabled = if ($null -ne $LocalFallbackSetting) { [bool]$LocalFallbackSetting } else { $true }
    $PendingReference = $null
    $PendingAction = $null
    # Version discovery, document reads, and branch creation must describe the
    # same source revision even when other tasks advance the origin branch.
    $ReferenceRevision = $null
    $ReferenceSource = $null
    $HasLocalRepo = $LocalRepoPath -and (Test-Path -Path $LocalRepoPath)
    $ReferenceVersions = $null
    if ($HasLocalRepo) {
      $LocalLookup = Get-WinGetLocalPackageVersionsStrict -PackageIdentifier $RefPackageIdentifier -RootPath $LocalRepoPath
      if ($LocalLookup.Status -ceq 'Found') {
        $ReferenceVersions = $LocalLookup.Versions
        $ReferenceSource = 'Local'
      } elseif ($LocalFallbackEnabled) {
        $null = & $Logger "Package ${RefPackageIdentifier} was not found in local repo at ${LocalRepoPath} ($($LocalLookup.Status)); falling back to remote ${OriginRepoOwner}/${OriginRepoName}:${OriginRepoBranch}." 'Verbose'
        $ReferenceRevision = (Get-WinGetGitHubBranch -RepoOwner $OriginRepoOwner -RepoName $OriginRepoName -RepoBranch $OriginRepoBranch).object.sha
        if ([string]::IsNullOrWhiteSpace($ReferenceRevision)) { throw 'The reference branch did not return a commit SHA.' }
        $ReferenceVersions = Get-WinGetGitHubPackageVersion -PackageIdentifier $RefPackageIdentifier -RepoOwner $OriginRepoOwner -RepoName $OriginRepoName -RepoBranch $ReferenceRevision -RootPath $RootPath -AllowMissing:$PendingFallbackEnabled
        $ReferenceSource = 'GitHub'
      } else {
        $ReferenceVersions = [string[]]@()
        $ReferenceSource = 'Local'
      }
    } else {
      $ReferenceRevision = (Get-WinGetGitHubBranch -RepoOwner $OriginRepoOwner -RepoName $OriginRepoName -RepoBranch $OriginRepoBranch).object.sha
      if ([string]::IsNullOrWhiteSpace($ReferenceRevision)) { throw 'The reference branch did not return a commit SHA.' }
      $ReferenceVersions = Get-WinGetGitHubPackageVersion -PackageIdentifier $RefPackageIdentifier -RepoOwner $OriginRepoOwner -RepoName $OriginRepoName -RepoBranch $ReferenceRevision -RootPath $RootPath -AllowMissing:$PendingFallbackEnabled
      $ReferenceSource = 'GitHub'
    }
    $RefPackageVersion = @($ReferenceVersions) | Select-Object -Last 1
    $PublishedPackageVersion = $RefPackageVersion
    $PackageIsMissing = -not $RefPackageVersion
    $TargetVersionExists = (-not $PackageIsMissing) -and ($NewPackageIdentifier -ceq $RefPackageIdentifier) -and (@($ReferenceVersions | Where-Object { $_ -ceq $NewPackageVersion }).Count -gt 0)
    if (-not $RefPackageVersion) {
      if (-not $PendingFallbackEnabled) { throw "Could not find any version of the package ${RefPackageIdentifier}" }
      if ($NewPackageIdentifier -cne $RefPackageIdentifier) { throw 'Pending-package fallback cannot change the package identifier.' }
      $PendingAction = [string](Get-WinGetSubmissionOption -Name 'PendingPackageAction' -TaskConfig $Task.Config)
      if ($PendingAction -notin @('UpdatePullRequest', 'NewPullRequest')) { throw "Invalid WinGetPendingPackageAction: '$PendingAction'" }
      $TrustedUsers = (Get-WinGetSubmissionOption -Name 'PendingPackageTrustedUsers' -TaskConfig $Task.Config -AsList)
      if (-not $TrustedUsers.Count) { throw 'Pending-package fallback requires WinGetPendingPackageTrustedUsers.' }
      $SearchLimit = [int](Get-WinGetSubmissionOption -Name 'PendingPackageSearchLimit' -TaskConfig $Task.Config)
      $PendingReference = Get-WinGetPendingPackageReference -Logger $Logger -PackageIdentifier $RefPackageIdentifier -TrustedUser $TrustedUsers -RepoOwner $UpstreamRepoOwner -RepoName $UpstreamRepoName -RepoBranch $UpstreamRepoBranch -RootPath $RootPath -SearchLimit $SearchLimit
      $RefPackageVersion = $PendingReference.PackageVersion
      if (([WinGetVersion]$NewPackageVersion).CompareTo([WinGetVersion]$RefPackageVersion) -lt 0) { throw "Refusing to downgrade pending version ${RefPackageVersion} to ${NewPackageVersion}." }
      $null = & $Logger "Using pending-package PR #$($PendingReference.PullRequest.number), version ${RefPackageVersion}, head $($PendingReference.HeadSha): $($PendingReference.PullRequest.html_url). Action: ${PendingAction}." 'Info'
    } else {
      $ExistingAction = [string](Get-WinGetSubmissionOption -Name 'ExistingPackageAction' -TaskConfig $Task.Config)
      if ($ExistingAction -notin @('UpdatePullRequest', 'NewPullRequest')) { throw "Invalid WinGetExistingPackageAction: '$ExistingAction'" }
      if ($ExistingAction -eq 'UpdatePullRequest' -and $NewPackageIdentifier -ceq $RefPackageIdentifier) {
        $TrustedUsers = (Get-WinGetSubmissionOption -Name 'ExistingPackageTrustedUsers' -TaskConfig $Task.Config -AsList)
        if (-not $TrustedUsers.Count) { throw 'Existing-package PR updates require WinGetExistingPackageTrustedUsers.' }
        $SearchLimit = [int](Get-WinGetSubmissionOption -Name 'ExistingPackageSearchLimit' -TaskConfig $Task.Config)
        $PendingLookupArgs = @{
          Logger                  = $Logger
          PackageIdentifier       = $RefPackageIdentifier
          TrustedUser             = $TrustedUsers
          RepoOwner               = $UpstreamRepoOwner
          RepoName                = $UpstreamRepoName
          RepoBranch              = $UpstreamRepoBranch
          RootPath                = $RootPath
          SearchLimit             = $SearchLimit
          PublishedPackageVersion = $PublishedPackageVersion
          AllowMissing            = $true
        }
        if ($AllowLowerVersionPendingPullRequestUpdate) {
          $PendingLookupArgs['SubmittedPackageVersion'] = $NewPackageVersion
        }
        $PendingReference = Get-WinGetPendingPackageReference @PendingLookupArgs
        if ($PendingReference) {
          $RefPackageVersion = $PendingReference.PackageVersion
          if ([WinGetVersion]$NewPackageVersion -lt [WinGetVersion]$RefPackageVersion) { throw "Refusing to downgrade pending version ${RefPackageVersion} to ${NewPackageVersion}." }
          $PendingAction = 'UpdatePullRequest'
          $null = & $Logger "Using existing-package PR #$($PendingReference.PullRequest.number), version ${RefPackageVersion}, head $($PendingReference.HeadSha): $($PendingReference.PullRequest.html_url)." 'Info'
        } else {
          $null = & $Logger 'No eligible trusted PR was found; using the published manifests and normal new-PR submission.' 'Verbose'
        }
      }
    }

    if ($FullIntent -and $PendingReference) { throw 'Recoverable full submissions do not update pending PRs in place.' }
    $NewManifestsPath = (New-Item -Path (Join-Path $Global:DumplingsOutput 'WinGet' $NewPackageIdentifier $NewPackageVersion) -ItemType Directory -Force).FullName
    $NewBranchName = "${NewPackageIdentifier}-${NewPackageVersion}-$(Get-Random)" -replace '[\~,\^,\:,\\,\?,\@\{,\*,\[,\s]{1,}|[.lock|/|\.]*$|^\.{1,}|\.\.', ''
    $NewCommitType = if ($Global:DumplingsPreference['NewCommitType']) { $Global:DumplingsPreference.NewCommitType }
    elseif ($PackageIsMissing -or $NewPackageIdentifier -cne $RefPackageIdentifier) { 'New package' }
    elseif ($TargetVersionExists) { 'Update' }
    else {
      switch (([WinGetVersion]$NewPackageVersion).CompareTo([WinGetVersion]$PublishedPackageVersion)) {
        { $_ -gt 0 } { 'New version'; continue }
        0 { 'Update'; continue }
        { $_ -lt 0 } { 'Add version'; continue }
      }
    }
    $NewCommitName = "${NewCommitType}: ${NewPackageIdentifier} version ${NewPackageVersion}$($Task.CurrentState.Contains('RealVersion') ? " ($($Task.CurrentState.Version))" : '')"

    $Script:GitHubTokenUsername ??= (Get-WinGetGitHubApiTokenUser).login
    #endregion

    #region Check existing pull requests in the upstream repo
    $PullRequests = $null
    $SelfPullRequests = $null
    $BlockingPullRequests = $null
    $IgnoredPullRequests = $null
    if (!$FullIntent -and ($Global:DumplingsPreference['SkipPRCheck'] -or $Task.Config['SkipPRCheck'])) { $null = & $Logger 'Skip checking pull requests in the upstream repo as configured' 'Info' }
    elseif ($Global:DumplingsPreference['Dry']) { $null = & $Logger 'Skip checking pull requests in the upstream repo in dry mode' 'Info' }
    else {
      $null = & $Logger 'Checking existing pull requests in the upstream repo' 'Verbose'
      try {
        $SearchArguments = @{}
        if ($FullIntent) { $SearchArguments.MaximumResults = 100 }
        $Search = Find-WinGetGitHubPullRequest -Query "is:pr repo:${UpstreamRepoOwner}/${UpstreamRepoName} $($NewPackageIdentifier.Replace('.', '/'))/${NewPackageVersion} in:path is:open" @SearchArguments
        if ($FullIntent -and (!$Search -or $Search.incomplete_results -or $Search.total_count -gt @($Search.items).Count)) {
          throw 'Could not confirm a complete existing-PR check for the saved submission intent.'
        }
        $PullRequests = $Search.items | Where-Object -FilterScript { $_.title -match "(\s|^)$([regex]::Escape($NewPackageIdentifier))(\s|$)" -and $_.title -match "(\s|^)$([regex]::Escape($NewPackageVersion))(\s|$)" -and (-not $PendingReference -or $_.number -ne $PendingReference.PullRequest.number) }
      } catch {
        if ($FullIntent -or (Test-WinGetSubmissionConfirmedRejection -ErrorObject $_)) { throw }
        $null = & $Logger "Failed to check existing pull requests in the upstream repo: ${_}" 'Warning'
      }
      if ($PullRequests) {
        # A null or absent preference preserves the legacy all-other-users
        # behavior. An explicitly empty YAML list blocks nobody.
        $ConfiguredBlockingUsers = Get-WinGetSubmissionOption -Name 'BlockingPullRequestUsers' -TaskConfig $Task.Config
        $UseConfiguredBlockingUsers = !$FullIntent -and $null -ne $ConfiguredBlockingUsers
        $PullRequestInfo = Get-WinGetPullRequestConflictInfo -PullRequest $PullRequests -TokenUsername $Script:GitHubTokenUsername -BlockingUsername @($ConfiguredBlockingUsers) -UseConfiguredBlockingUsers:$UseConfiguredBlockingUsers
        $SelfPullRequests = $PullRequestInfo.SelfPullRequests
        $BlockingPullRequests = $PullRequestInfo.BlockingPullRequests
        $IgnoredPullRequests = $PullRequestInfo.IgnoredPullRequests

        $PullRequestsMessage = "Found existing pull requests in the upstream repo ${UpstreamRepoOwner}/${UpstreamRepoName}."
        if ($SelfPullRequests) {
          $PullRequestsMessage += "`nPull requests created by the user (${Script:GitHubTokenUsername}):`n$($SelfPullRequests | Select-Object -First 3 | ForEach-Object -Process { "$($_.title) - $($_.html_url)" } | Join-String -Separator "`n")"
        }
        if ($BlockingPullRequests) {
          $PullRequestsMessage += "`nPull requests that block submission:`n$($BlockingPullRequests | Select-Object -First 3 | ForEach-Object -Process { "$($_.title) - $($_.html_url) (@$($_.user.login))" } | Join-String -Separator "`n")"
        }
        if ($IgnoredPullRequests) {
          $PullRequestsMessage += "`nPull requests ignored because their authors are not configured to block submission:`n$($IgnoredPullRequests | Select-Object -First 3 | ForEach-Object -Process { "$($_.title) - $($_.html_url) (@$($_.user.login))" } | Join-String -Separator "`n")"
        }
        if (!$FullIntent -and $Global:DumplingsPreference['Force']) {
          $PullRequestsMessage += "`nThe existing pull requests will be ignored in force mode"
          $null = & $Logger $PullRequestsMessage 'Warning'
        } elseif (!$FullIntent -and ($Global:DumplingsPreference['IgnorePRCheck'] -or $Task.Config['IgnorePRCheck'])) {
          $PullRequestsMessage += "`nThe existing pull requests will be ignored as configured"
          $null = & $Logger $PullRequestsMessage 'Warning'
        } elseif ($BlockingPullRequests) {
          $PullRequestsMessage += "`nThe process will be terminated"
          throw $PullRequestsMessage
        } else {
          if ($SelfPullRequests) {
            $PullRequestsMessage += if ($FullIntent) { "`nThe saved submission will not replace an existing PR" }
            elseif ($PendingAction -eq 'UpdatePullRequest') { "`nOther pull requests created by the token user will remain open during this in-place update" }
            else { "`nThe existing pull requests created by the token user will be closed" }
          }
          if ($IgnoredPullRequests) { $PullRequestsMessage += "`nThe non-blocking pull requests will be ignored" }
          $null = & $Logger $PullRequestsMessage 'Info'
        }
      }
    }
    #endregion

    #region Generate manifests
    # Read the manifests
    $PublishedManifest = $null
    $ExactPublishedManifest = $null
    $PreserveReleaseNotesForUpdate = $false
    if (-not $PackageIsMissing) {
      $ReadPublishedVersion = if ($UseExactPublishedVersionAsReference -and $TargetVersionExists -and -not $PendingReference) {
        $PreserveReleaseNotesForUpdate = $true
        $NewPackageVersion
      } else {
        $PublishedPackageVersion
      }
      if ($ReferenceSource -ceq 'Local') {
        $null = & $Logger "Reading existing manifests from local repo at $LocalRepoPath" 'Verbose'
        $PublishedManifest = Read-WinGetLocalManifests -PackageIdentifier $RefPackageIdentifier -PackageVersion $ReadPublishedVersion -RootPath $LocalRepoPath | ConvertFrom-WinGetManifestYaml
        if ($TargetVersionExists -and -not $PendingReference) {
          $ExactPublishedManifest = if ($ReadPublishedVersion -ceq $NewPackageVersion) { $PublishedManifest } else {
            Read-WinGetLocalManifests -PackageIdentifier $RefPackageIdentifier -PackageVersion $NewPackageVersion -RootPath $LocalRepoPath | ConvertFrom-WinGetManifestYaml
          }
        }
      } else {
        $PublishedManifest = Read-WinGetGitHubManifests -PackageIdentifier $RefPackageIdentifier -PackageVersion $ReadPublishedVersion -RepoOwner $OriginRepoOwner -RepoName $OriginRepoName -RepoBranch $ReferenceRevision -RootPath $RootPath | ConvertFrom-WinGetManifestYaml
        if ($TargetVersionExists -and -not $PendingReference) {
          $ExactPublishedManifest = if ($ReadPublishedVersion -ceq $NewPackageVersion) { $PublishedManifest } else {
            Read-WinGetGitHubManifests -PackageIdentifier $RefPackageIdentifier -PackageVersion $NewPackageVersion -RepoOwner $OriginRepoOwner -RepoName $OriginRepoName -RepoBranch $ReferenceRevision -RootPath $RootPath | ConvertFrom-WinGetManifestYaml
          }
        }
      }
    }
    $RefManifest = $PendingReference ? $PendingReference.Manifest : $PublishedManifest
    # Update the manifests (always authoring with configured ManifestVersion)
    $NewManifest = New-WinGetPublicationManifest -Task $Task -Manifest $RefManifest -SkipInstallerAnalysis:$SkipInstallerAnalysis -PreserveReleaseNotes:$PreserveReleaseNotesForUpdate -Logger $Logger
    $NewManifests = $NewManifest | ConvertTo-WinGetManifestYaml
    #endregion

    # Validate manifests using WinGet client
    $null = $NewManifests | Add-WinGetLocalManifests -PackageIdentifier $NewPackageIdentifier -Path $NewManifestsPath
    Test-WinGetManifest -Path $NewManifestsPath

    # Do not upload manifests in dry mode
    if ($Global:DumplingsPreference['Dry']) {
      $null = & $Logger 'Running in dry mode. Exiting...' 'Info'
      return
    }

    # Decide published-version removal from the published model, not the PR
    # template. Its version and URLs can differ from the version being replaced.
    $RemoveLastVersionReason = $null
    $RemoveLastVersionIsInferred = $false
    $RemoveLastVersionChangeApplied = $false
    $RequestedRemovalVersions = [Collections.Generic.List[string]]::new()
    if (-not $PackageIsMissing) {
      if ($Task.Config.Contains('RemoveLastVersion')) {
        if ($Task.Config.RemoveLastVersion) {
          $RemoveLastVersionReason = 'This task is configured to remove the last version'
          if ($PublishedPackageVersion -cne $NewPackageVersion) { $RequestedRemovalVersions.Add($PublishedPackageVersion) }
        }
      } elseif ($RefPackageIdentifier -ceq $NewPackageIdentifier -and $PublishedPackageVersion -cne $NewPackageVersion -and (Test-WinGetInstallerUrlIntersection -ReferenceInstaller $PublishedManifest.Installers -DifferenceInstaller $NewManifest.Installers)) {
        $RemoveLastVersionReason = 'At least one of the installer URLs is unchanged compared with the old manifests while the version is updated'
        $RemoveLastVersionIsInferred = $true
        $RequestedRemovalVersions.Add($PublishedPackageVersion)
      }
    }

    if ($PendingReference) {
      # In-place updates also reconcile the title when manifests are unchanged.
      if ($PendingAction -eq 'UpdatePullRequest') {
        $RemovalArguments = @{}
        if ($RemoveLastVersionReason -and $PublishedPackageVersion -cne $NewPackageVersion) {
          $RemovalArguments.RemovePackageVersion = $PublishedPackageVersion
          $RemovalArguments.WarnOnRemovalFailure = $RemoveLastVersionIsInferred
        }
        Update-WinGetPendingPackagePullRequest -Logger $Logger -Reference $PendingReference -Content $NewManifests -PackageIdentifier $NewPackageIdentifier -PackageVersion $NewPackageVersion -Title $NewCommitName -RepoOwner $UpstreamRepoOwner -RepoName $UpstreamRepoName -RootPath $RootPath @RemovalArguments
        Save-TaskReleaseReceipt $Task $NewPackageIdentifier $NewPackageVersion $PendingReference.PullRequest.number
        return
      }
      if (Test-WinGetPendingPackageContentEquality -Reference $PendingReference -Content $NewManifests -PackageIdentifier $NewPackageIdentifier -PackageVersion $NewPackageVersion -RootPath $RootPath) {
        $null = & $Logger "Pending PR #$($PendingReference.PullRequest.number) already contains these manifests. Preserving it without a new commit or PR." 'Info'
        Save-TaskReleaseReceipt $Task $NewPackageIdentifier $NewPackageVersion $PendingReference.PullRequest.number
        return
      }
    }

    # Build the legal winget-pkgs PR plan (enforcing the 4 legal PR shapes and rollback cap).
    $SubmissionPlan = New-WinGetSubmissionPlan `
      -PackageIdentifier $NewPackageIdentifier `
      -TargetVersion $NewPackageVersion `
      -PublishedVersions ([string[]]@($ReferenceVersions)) `
      -RemoveVersions ([string[]]$RequestedRemovalVersions.ToArray()) `
      -MaxRollbackRemovalPullRequests $MaxRollbackRemovalPullRequests `
      -PackageIsMissing:$PackageIsMissing `
      -IsIdentifierChange:($NewPackageIdentifier -cne $RefPackageIdentifier)

    $PrimaryAction = $SubmissionPlan.Actions[0]
    $StandaloneRemovalActions = @($SubmissionPlan.Actions | Where-Object { $_.Shape -ceq 'Remove' })

    # Detect stale published locales on in-place update (#36) and schedule their removal.
    $ReplacedLocalePaths = [Collections.Generic.List[string]]::new()
    if (-not $PackageIsMissing -and -not $PendingReference -and $TargetVersionExists -and $null -ne $ExactPublishedManifest) {
      $NewLocaleSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
      if ($NewManifests -is [Collections.IDictionary] -and $NewManifests.Contains('Locale') -and $NewManifests['Locale'] -is [Collections.IDictionary]) {
        foreach ($LocKey in $NewManifests['Locale'].Keys) {
          if (-not [string]::IsNullOrWhiteSpace([string]$LocKey)) { $null = $NewLocaleSet.Add([string]$LocKey) }
        }
      }
      $PublishedLocales = [Collections.Generic.List[string]]::new()
      if ($ExactPublishedManifest.DefaultLocalization -is [Collections.IDictionary] -and $ExactPublishedManifest.DefaultLocalization.Contains('PackageLocale') -and -not [string]::IsNullOrWhiteSpace([string]$ExactPublishedManifest.DefaultLocalization['PackageLocale'])) {
        $PublishedLocales.Add([string]$ExactPublishedManifest.DefaultLocalization['PackageLocale'])
      }
      if ($null -ne $ExactPublishedManifest.Localizations) {
        foreach ($PubLoc in @($ExactPublishedManifest.Localizations)) {
          if ($PubLoc -is [Collections.IDictionary] -and $PubLoc.Contains('PackageLocale') -and -not [string]::IsNullOrWhiteSpace([string]$PubLoc['PackageLocale'])) {
            $PublishedLocales.Add([string]$PubLoc['PackageLocale'])
          }
        }
      }
      $SeenStaleLocale = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
      foreach ($PubLocaleTag in $PublishedLocales) {
        if (-not $NewLocaleSet.Contains($PubLocaleTag) -and $SeenStaleLocale.Add($PubLocaleTag)) {
          $ReplacedLocalePaths.Add((Get-WinGetGitHubPackagePath -PackageIdentifier $NewPackageIdentifier -PackageVersion $NewPackageVersion -ManifestType locale -Locale $PubLocaleTag -RootPath $RootPath))
        }
      }
    }

    # Create a new branch in the origin repo
    # Base the new branch on the origin repository's default branch.
    # This is to mitigate the occasional and weird issue of "ref not found" when creating a branch based on the upstream default branch
    # The origin repo should be synced as early as possible to avoid conflicts with other commits
    $SourceArguments = @{}
    if ($ReferenceRevision) { $SourceArguments.SourceSha = $ReferenceRevision }
    $NewBranch = New-WinGetGitHubBranch -Name $NewBranchName -RepoOwner $OriginRepoOwner -RepoName $OriginRepoName -RepoBranch $OriginRepoBranch @SourceArguments

    $NewPullRequest = $null
    $PrimarySkippedNoChanges = $false
    $PrimaryAbortedDuplicate = $false
    try {
      # Upload new manifests (with stale locale removals on in-place update when needed)
      $AddManifestArgs = @{
        PackageIdentifier = $NewPackageIdentifier
        PackageVersion    = $NewPackageVersion
        RepoOwner         = $OriginRepoOwner
        RepoName          = $OriginRepoName
        RepoBranch        = $NewBranchName
        RepoSha           = $NewBranch.object.sha
        RootPath          = $RootPath
        Manifest          = $NewManifests
        CommitMessage     = $NewCommitName
      }
      if ($ReplacedLocalePaths.Count -gt 0) {
        $AddManifestArgs['RemovePath'] = [string[]]$ReplacedLocalePaths.ToArray()
      }
      $NewCommitSha = Add-WinGetGitHubManifests @AddManifestArgs

      #region Remove old manifests (only when primary action is AddAndRemove; Update+Remove is split into standalone Remove PRs)
      if ($PendingReference) {
        # New-PR mode uses the pending manifests as a template on the normal
        # origin base. The unmerged version is not present there to remove.
        $null = & $Logger 'The reference version exists only in a pending PR; no previous-version removal will be added to the new PR.' 'Verbose'
      }
      if ($PrimaryAction.Shape -ceq 'AddAndRemove' -and $PrimaryAction.RemoveVersion) {
        $PrimaryRemoveVer = [string]$PrimaryAction.RemoveVersion
        $ReasonText = if ($RemoveLastVersionReason) { $RemoveLastVersionReason } else { "Rollback removal of higher version ${PrimaryRemoveVer}" }
        $null = & $Logger "Removing the manifests of version ${PrimaryRemoveVer}: ${ReasonText}" 'Info'
        $CommitMessage = "Remove version: ${NewPackageIdentifier} version ${PrimaryRemoveVer}"
        $WarnOnFailure = $RemoveLastVersionIsInferred -and -not $SubmissionPlan.IsRollback
        $RemovalResult = Invoke-WinGetSubmissionManifestRemoval -Logger $Logger -PackageIdentifier $NewPackageIdentifier -PackageVersion $PrimaryRemoveVer -RepoOwner $OriginRepoOwner -RepoName $OriginRepoName -RepoBranch $NewBranchName -RepoSha $NewCommitSha -RootPath $RootPath -CommitMessage $CommitMessage -WarnOnFailure:$WarnOnFailure
        $NewCommitSha = $RemovalResult.CommitSha
        $RemoveLastVersionChangeApplied = $RemovalResult.Succeeded
      } elseif ($PrimaryAction.Shape -ceq 'Update' -and $RemoveLastVersionReason) {
        $null = & $Logger "Overriding the manifests of version ${NewPackageVersion}: ${RemoveLastVersionReason}" 'Info'
        $RemoveLastVersionChangeApplied = $true
      }
      #endregion

      # Compare the final candidate commit with the branch that the pull request
      # would merge into. Creating commits can still result in an empty effective
      # diff when an earlier automation pull request has already been merged.
      # The exact commit is compared because the compare endpoint can briefly lag
      # behind the branch created above and report a false empty diff.
      $null = & $Logger 'Checking the final candidate branch for effective changes' 'Verbose'
      $CandidateComparisonSucceeded = $false
      $CandidateChanges = @()
      try {
        $CandidateChanges = @(Get-WinGetSubmissionCandidateChange -Base "${UpstreamRepoOwner}:${UpstreamRepoBranch}" -Head $NewCommitSha -RepoOwner $UpstreamRepoOwner -RepoName $UpstreamRepoName)
        $CandidateComparisonSucceeded = $true
      } catch {
        if ($FullIntent -or (Test-WinGetSubmissionConfirmedRejection -ErrorObject $_)) { throw }
        # A failed comparison cannot establish an empty or identical diff. Keep
        # the uploaded branch and let normal pull-request creation proceed.
        $null = & $Logger "Failed to check the candidate branch for effective changes. Submission will continue without empty-change or exact duplicate pull-request checks: ${_}" 'Warning'
      }

      if ($CandidateComparisonSucceeded -and $CandidateChanges.Count -eq 0) {
        $PrimarySkippedNoChanges = $true
        $null = & $Logger "The candidate branch has no changes compared with ${UpstreamRepoOwner}/${UpstreamRepoName}:${UpstreamRepoBranch}. No pull request is necessary for ${NewPackageVersion}." 'Info'
        Invoke-WinGetSubmissionCandidateBranchCleanup -Logger $Logger -BranchName $NewBranchName -RepoOwner $OriginRepoOwner -RepoName $OriginRepoName
      } else {
        # Only compare existing self-authored pull requests when the normal cleanup
        # policy would close them. Keeping an identical PR preserves its completed or
        # in-progress validation results and avoids submitting a redundant branch.
        $ShouldCloseSelfPullRequests = $SelfPullRequests -and -not ($Global:DumplingsPreference['KeepOldPRs'] -or $Task.Config['KeepOldPRs'])
        if (($ShouldCloseSelfPullRequests -or ($FullIntent -and $SelfPullRequests)) -and $CandidateComparisonSucceeded) {
          if ($CandidateChanges.Count -ge 300) {
            if ($FullIntent) { throw 'Could not verify whether the saved submission duplicates an existing PR.' }
            $null = & $Logger 'The candidate comparison returned GitHub''s 300-file limit. Exact duplicate pull-request detection is skipped, and normal replacement submission will continue.' 'Warning'
          } else {
            foreach ($ExistingPullRequest in @($SelfPullRequests)) {
              try {
                $ExistingChanges = @(Get-WinGetGitHubPullRequestFile -PullRequestNumber $ExistingPullRequest.number -RepoOwner $UpstreamRepoOwner -RepoName $UpstreamRepoName)
                $ChangesAreIdentical = Test-WinGetGitHubFileChangeEquality -ReferenceChange $ExistingChanges -DifferenceChange $CandidateChanges
              } catch {
                if ($FullIntent -or (Test-WinGetSubmissionConfirmedRejection -ErrorObject $_)) { throw }
                $null = & $Logger "Unable to compare candidate changes exactly with existing pull request #$($ExistingPullRequest.number). Normal replacement submission will continue: ${_}" 'Warning'
                continue
              }

              if ($ChangesAreIdentical) {
                Save-TaskReleaseReceipt $Task $NewPackageIdentifier $NewPackageVersion $ExistingPullRequest.number
                $null = & $Logger "Existing pull request #$($ExistingPullRequest.number) contains exactly the same changes. Preserving it and aborting redundant submission: $($ExistingPullRequest.html_url)" 'Info'
                Invoke-WinGetSubmissionCandidateBranchCleanup -Logger $Logger -BranchName $NewBranchName -RepoOwner $OriginRepoOwner -RepoName $OriginRepoName
                $PrimaryAbortedDuplicate = $true
                break
              }
            }
          }
        }

        if (-not $PrimaryAbortedDuplicate) {
          if ($FullIntent -and $SelfPullRequests) {
            throw 'A different self-authored PR already exists for this version. The saved full submission will not replace it automatically.'
          }

          # Create a pull request in the upstream repo
          $NewPullRequestBody = (Test-Path -Path 'Env:\GITHUB_ACTIONS') ? `
            "Automated by [🥟 ${Env:GITHUB_REPOSITORY_OWNER}/Dumplings](https://github.com/${Env:GITHUB_REPOSITORY_OWNER}/Dumplings) in workflow run [#${Env:GITHUB_RUN_NUMBER}](https://github.com/${Env:GITHUB_REPOSITORY_OWNER}/Dumplings/actions/runs/${Env:GITHUB_RUN_ID})." : `
            "Created by [🥟 Dumplings](https://github.com/${OriginRepoOwner}/Dumplings)."
          if ($PendingReference) {
            $NewPullRequestBody += "`n`nReference manifests: $($PendingReference.PullRequest.html_url), version ${RefPackageVersion}, commit $($PendingReference.HeadSha). The referenced PR remains open."
          }
          if ($FullIntent) {
            # Persist the exact head before POST so a lost response cannot create another PR.
            if (!$Data.Contains('FullSubmissionAttempts')) { $Data.FullSubmissionAttempts = [ordered]@{} }
            $Data.FullSubmissionAttempts[$ReceiptKey] = [ordered]@{ Branch = $NewBranchName; Commit = $NewCommitSha }
            Save-DumplingsTaskData -Context $Task
          }
          $NewPullRequest = New-WinGetGitHubPullRequest -Title $NewCommitName -Body $NewPullRequestBody -Head "${OriginRepoOwner}:${NewBranchName}" -Base $UpstreamRepoBranch -RepoOwner $UpstreamRepoOwner -RepoName $UpstreamRepoName
          if ($FullIntent) {
            if (!$NewPullRequest -or $NewPullRequest.number -le 0) { throw 'The full PR request did not return a usable PR number.' }
            $Data.FullSubmissionAttempts.Remove($ReceiptKey)
          }
          Save-TaskReleaseReceipt $Task $NewPackageIdentifier $NewPackageVersion $NewPullRequest.number
          $null = & $Logger "Pull request created: $($NewPullRequest.title) - $($NewPullRequest.html_url)" 'Info'
        }
      }
    } catch {
      if ((Get-Command -Name 'Test-NetworkRateLimitException' -ErrorAction Ignore) -and (Test-NetworkRateLimitException -ErrorObject $_)) {
        $null = & $Logger "Retaining branch ${OriginRepoOwner}/${OriginRepoName}:${NewBranchName} because GitHub rate limiting interrupted submission." 'Warning'
        throw
      }
      Invoke-WinGetSubmissionFailureBranchCleanup -Logger $Logger -BranchName $NewBranchName -OriginRepoOwner $OriginRepoOwner -OriginRepoName $OriginRepoName -UpstreamRepoOwner $UpstreamRepoOwner -UpstreamRepoName $UpstreamRepoName
      throw
    }

    if ($PrimarySkippedNoChanges -and $StandaloneRemovalActions.Count -eq 0) {
      Save-TaskReleaseReceipt $Task $NewPackageIdentifier $NewPackageVersion 0 'NoChanges'
      return
    }
    if ($PrimaryAbortedDuplicate -and $StandaloneRemovalActions.Count -eq 0) {
      return
    }

    # Execute standalone 'Remove version' PRs (shape #2: 1 removed version per PR).
    $CreatedPullRequestNumbers = [System.Collections.Generic.List[long]]::new()
    if ($null -ne $NewPullRequest -and $NewPullRequest.number -gt 0) {
      $CreatedPullRequestNumbers.Add([long]$NewPullRequest.number)
    }
    foreach ($RemovalAction in $StandaloneRemovalActions) {
      $RemoveVer = [string]$RemovalAction.RemoveVersion
      $RemovalBranchName = "${NewPackageIdentifier}-remove-${RemoveVer}-$(Get-Random)" -replace '[\~,\^,\:,\\,\?,\@\{,\*,\[,\s]{1,}|[.lock|/|\.]*$|^\.{1,}|\.\.', ''
      $RemovalCommitMessage = "Remove version: ${NewPackageIdentifier} version ${RemoveVer}"
      $RemovalBranch = New-WinGetGitHubBranch -Name $RemovalBranchName -RepoOwner $OriginRepoOwner -RepoName $OriginRepoName -RepoBranch $OriginRepoBranch @SourceArguments
      try {
        $WarnOnFailure = $RemoveLastVersionIsInferred -and -not $SubmissionPlan.IsRollback
        $RemovalResult = Invoke-WinGetSubmissionManifestRemoval -Logger $Logger -PackageIdentifier $NewPackageIdentifier -PackageVersion $RemoveVer -RepoOwner $OriginRepoOwner -RepoName $OriginRepoName -RepoBranch $RemovalBranchName -RepoSha $RemovalBranch.object.sha -RootPath $RootPath -CommitMessage $RemovalCommitMessage -WarnOnFailure:$WarnOnFailure
        if (-not $RemovalResult.Succeeded) {
          Invoke-WinGetSubmissionFailureBranchCleanup -Logger $Logger -BranchName $RemovalBranchName -OriginRepoOwner $OriginRepoOwner -OriginRepoName $OriginRepoName -UpstreamRepoOwner $UpstreamRepoOwner -UpstreamRepoName $UpstreamRepoName
          continue
        }
        $RemoveLastVersionChangeApplied = $true
        $RemovalBody = (Test-Path -Path 'Env:\GITHUB_ACTIONS') ? `
          "Automated by [🥟 ${Env:GITHUB_REPOSITORY_OWNER}/Dumplings](https://github.com/${Env:GITHUB_REPOSITORY_OWNER}/Dumplings) in workflow run [#${Env:GITHUB_RUN_NUMBER}](https://github.com/${Env:GITHUB_REPOSITORY_OWNER}/Dumplings/actions/runs/${Env:GITHUB_RUN_ID})." : `
          "Created by [🥟 Dumplings](https://github.com/${OriginRepoOwner}/Dumplings)."
        $RemovalPr = New-WinGetGitHubPullRequest -Title $RemovalCommitMessage -Body $RemovalBody -Head "${OriginRepoOwner}:${RemovalBranchName}" -Base $UpstreamRepoBranch -RepoOwner $UpstreamRepoOwner -RepoName $UpstreamRepoName
        if ($null -ne $RemovalPr -and $RemovalPr.number -gt 0) {
          $CreatedPullRequestNumbers.Add([long]$RemovalPr.number)
          $null = & $Logger "Removal pull request created: $($RemovalPr.title) - $($RemovalPr.html_url)" 'Info'
        }
      } catch {
        if ((Get-Command -Name 'Test-NetworkRateLimitException' -ErrorAction Ignore) -and (Test-NetworkRateLimitException -ErrorObject $_)) {
          $null = & $Logger "Retaining branch ${OriginRepoOwner}/${OriginRepoName}:${RemovalBranchName} because GitHub rate limiting interrupted removal submission." 'Warning'
          throw
        }
        Invoke-WinGetSubmissionFailureBranchCleanup -Logger $Logger -BranchName $RemovalBranchName -OriginRepoOwner $OriginRepoOwner -OriginRepoName $OriginRepoName -UpstreamRepoOwner $UpstreamRepoOwner -UpstreamRepoName $UpstreamRepoName
        throw
      }
    }

    # GitHub search can continue returning an item briefly after it is closed.
    # Keep a run-local exclusion set so the broader package cleanup never sends
    # a second close request for a pull request handled above.
    $ClosedPullRequestNumbers = [System.Collections.Generic.HashSet[long]]::new()
    $ShouldCloseSelfPullRequests = $SelfPullRequests -and -not ($Global:DumplingsPreference['KeepOldPRs'] -or $Task.Config['KeepOldPRs'])

    # Close the old pull requests created by the bot user
    if ($ShouldCloseSelfPullRequests -and $null -ne $NewPullRequest) {
      Select-WinGetPullRequestForClosure -PullRequest $SelfPullRequests -ExcludedNumber $NewPullRequest.number | ForEach-Object -Process {
        Close-WinGetGitHubPullRequest -PullRequestNumber $_.number -RepoOwner $UpstreamRepoOwner -RepoName $UpstreamRepoName
        $null = $ClosedPullRequestNumbers.Add([long]$_.number)
        $null = & $Logger "Closed old pull request of the same version: $($_.title) - $($_.html_url)" 'Info'
      }
    }

    # On rollback, close own open PRs targeting versions strictly higher than NewPackageVersion.
    if ($SubmissionPlan.IsRollback -and $Script:GitHubTokenUsername -and -not ($Global:DumplingsPreference['KeepOldPRs'] -or $Task.Config['KeepOldPRs'])) {
      $RollbackSelfPrs = @((Find-WinGetGitHubPullRequest -Query "is:pr repo:${UpstreamRepoOwner}/${UpstreamRepoName} $($NewPackageIdentifier.Replace('.', '/')) in:path is:open author:${Script:GitHubTokenUsername}").items | Where-Object {
          $_.title -match "(\s|^)$([regex]::Escape($NewPackageIdentifier))(\s|$)"
        })
      $ExcludedNumbers = [long[]]@($ClosedPullRequestNumbers) + [long[]]@($CreatedPullRequestNumbers)
      foreach ($CandidatePr in @(Select-WinGetPullRequestForClosure -PullRequest $RollbackSelfPrs -ExcludedNumber $ExcludedNumbers -PreserveIceMetadata)) {
        $VerMatch = [regex]::Match([string]$CandidatePr.title, 'version\s+(?<Version>[^\s(]+)')
        if (-not $VerMatch.Success) { continue }
        $PrVer = $VerMatch.Groups['Version'].Value
        try {
          if (([WinGetVersion]$PrVer).CompareTo([WinGetVersion]$NewPackageVersion) -gt 0) {
            Close-WinGetGitHubPullRequest -PullRequestNumber $CandidatePr.number -RepoOwner $UpstreamRepoOwner -RepoName $UpstreamRepoName
            $null = $ClosedPullRequestNumbers.Add([long]$CandidatePr.number)
            $null = & $Logger "Closed higher-version pull request during rollback: $($CandidatePr.title) - $($CandidatePr.html_url)" 'Info'
          }
        } catch {
          $null = $_
        }
      }
    }

    # Close old package PRs only when the candidate actually removes or overrides the old manifests.
    if ($RemoveLastVersionChangeApplied -and $Script:GitHubTokenUsername -and ($SelfPackagePullRequests = (Find-WinGetGitHubPullRequest -Query "is:pr repo:${UpstreamRepoOwner}/${UpstreamRepoName} $($NewPackageIdentifier.Replace('.', '/')) in:path is:open author:${Script:GitHubTokenUsername}").items | Where-Object -FilterScript { $_.title -match "(\s|^)$([regex]::Escape($NewPackageIdentifier))(\s|$)" })) {
      $ExcludedPullRequestNumbers = [long[]]@($ClosedPullRequestNumbers) + [long[]]@($CreatedPullRequestNumbers)
      Select-WinGetPullRequestForClosure -PullRequest $SelfPackagePullRequests -ExcludedNumber $ExcludedPullRequestNumbers -PreserveIceMetadata | ForEach-Object -Process {
        Close-WinGetGitHubPullRequest -PullRequestNumber $_.number -RepoOwner $UpstreamRepoOwner -RepoName $UpstreamRepoName
        $null = $ClosedPullRequestNumbers.Add([long]$_.number)
        $null = & $Logger "Closed old pull request of the same package: $($_.title) - $($_.html_url)" 'Info'
      }
    }
  }
}

function Test-IceGitHubNotFound {
  param ([Exception]$Exception)

  for ($ErrorCause = $Exception; $ErrorCause; $ErrorCause = $ErrorCause.InnerException) {
    if ($ErrorCause -is [Microsoft.PowerShell.Commands.HttpResponseException]) {
      return $ErrorCause.Response.StatusCode -eq [Net.HttpStatusCode]::NotFound
    }
  }
  return $false
}

function Get-IceYamlField {
  param ($Mapping, [string]$Name)

  return , $Mapping.Children[[YamlDotNet.RepresentationModel.YamlScalarNode]::new($Name)]
}

function Read-IceManifestDocument {
  param ([string]$Content)

  if (-not ('YamlDotNet.RepresentationModel.YamlStream' -as [type])) {
    Import-Module powershell-yaml -ErrorAction Stop
  }
  $Body = if ($Content.Length -gt 0 -and $Content[0] -eq [char]0xFEFF) { $Content.Substring(1) } else { $Content }
  $Stream = [YamlDotNet.RepresentationModel.YamlStream]::new()
  $Reader = [IO.StringReader]::new($Body)
  try { $Stream.Load($Reader) } finally { $Reader.Dispose() }
  if ($Stream.Documents.Count -ne 1 -or $Stream.Documents[0].RootNode -isnot [YamlDotNet.RepresentationModel.YamlMappingNode]) {
    return $null
  }
  $Root = $Stream.Documents[0].RootNode
  if (-not (Test-WinGetManifestYamlMapping -Mapping $Root)) {
    return $null
  }
  return , $Root
}

function Get-IceYamlScalar {
  param ($Mapping, [string]$Name)

  $Field = Get-IceYamlField $Mapping $Name
  if ($Field -is [YamlDotNet.RepresentationModel.YamlScalarNode]) { return $Field.Value }
}

function Get-IceManifestPatch {
  param (
    [Collections.IDictionary]$Repository, [string]$Sha, [Collections.IDictionary]$Target,
    [Collections.IDictionary]$Documents
  )

  $Additions = [Collections.Generic.List[object]]::new()
  foreach ($Path in $Documents.Keys) {
    $EncodedPath = ($Path.Split('/') | ForEach-Object { [Uri]::EscapeDataString($_) }) -join '/'
    try {
      $Content = Read-WinGetGitHubManifestContent -Uri "https://api.github.com/repos/$($Repository.RepoOwner)/$($Repository.RepoName)/contents/${EncodedPath}?ref=${Sha}"
    } catch {
      if (-not (Test-IceGitHubNotFound $_.Exception)) { throw }
      return @{ Status = ($Documents[$Path].Type -eq 'version' ? 'MissingVersion' : 'Conflict') }
    }

    try { $Root = Read-IceManifestDocument $Content }
    catch [YamlDotNet.Core.YamlException] {
      Write-Verbose "Invalid YAML in $Path."
      return @{ Status = 'Conflict' }
    }
    $Document = $Documents[$Path]
    if ($null -eq $Root) { return @{ Status = 'Conflict' } }
    $ManifestType = Get-IceYamlScalar $Root 'ManifestType'
    if ((Get-IceYamlScalar $Root 'PackageIdentifier') -cne $Target.PackageIdentifier -or
      (Get-IceYamlScalar $Root 'PackageVersion') -cne $Target.PackageVersion -or
      $ManifestType -cnotin $Document.Type -or
      ($Document.Locale -and (Get-IceYamlScalar $Root 'PackageLocale') -cne $Target.PackageLocale)) {
      Write-Verbose "Physical manifest identity does not match the Ice target: $Path"
      return @{ Status = 'Conflict' }
    }

    $ManifestVersion = Get-IceYamlScalar $Root 'ManifestVersion'
    if ($ManifestVersion -notmatch '^\d+\.\d+\.\d+$') { return @{ Status = 'Conflict' } }
    $Schema = try { Get-WinGetManifestSchema -ManifestType $ManifestType -ManifestVersion $ManifestVersion -ErrorAction Stop } catch { $null }
    if ($null -eq $Schema) { return @{ Status = 'Conflict' } }

    $InstallersNode = $null
    if ($ManifestType -ceq 'installer') {
      $InstallersNode = Get-IceYamlField $Root 'Installers'
      if ($InstallersNode -isnot [YamlDotNet.RepresentationModel.YamlSequenceNode] -or -not $InstallersNode.Children.Count) {
        return @{ Status = 'Conflict' }
      }
      foreach ($Installer in $InstallersNode.Children) {
        if ($Installer -isnot [YamlDotNet.RepresentationModel.YamlMappingNode] -or -not (Test-WinGetManifestYamlMapping -Mapping $Installer)) {
          return @{ Status = 'Conflict' }
        }
      }
    }

    $Missing = [ordered]@{}
    foreach ($Field in $Document.Values.Keys) {
      $Desired = $Document.Values[$Field]
      $Existing = Get-IceYamlField $Root $Field
      if ($null -ne $Existing) {
        if ($Existing -isnot [YamlDotNet.RepresentationModel.YamlScalarNode] -or
          ([string]$Existing.Value).ReplaceLineEndings("`n") -cne $Desired) {
          Write-Verbose "An authored $Field differs in $Path."
          return @{ Status = 'Conflict' }
        }
        continue
      }

      if ($Field -ceq 'ReleaseDate') {
        $Undated = $false
        $Different = $false
        foreach ($Installer in $InstallersNode.Children) {
          $Date = Get-IceYamlField $Installer 'ReleaseDate'
          if ($null -eq $Date) { $Undated = $true }
          elseif ($Date -isnot [YamlDotNet.RepresentationModel.YamlScalarNode] -or $Date.Value -cne $Desired) { $Different = $true }
        }
        if (-not $Undated) {
          if ($Different) { return @{ Status = 'Conflict' } }
          continue
        }
        # One root default fills the undated installers without changing explicit overrides.
      }
      $Missing[$Field] = $Desired
    }
    if (-not $Missing.Count) { continue }

    foreach ($Field in $Missing.Keys) {
      if (-not $Schema.properties.Contains($Field) -or -not (Test-YamlObject -InputObject $Missing[$Field] -Schema $Schema.properties[$Field])) {
        return @{ Status = 'Conflict' }
      }
    }

    # Splice only new top-level keys in schema order. Re-serializing the document could
    # change comments, quoting, scalar types, and installer data authored in the PR.
    $NewContent = Add-WinGetManifestTopLevelField -Content $Content -Schema $Schema -Fields $Missing
    if ($null -eq $NewContent) {
      return @{ Status = 'Conflict' }
    }
    $Additions.Add([ordered]@{ path = $Path; contents = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($NewContent)) })
  }
  return @{ Status = ($Additions.Count ? 'Changed' : 'Delivered'); Additions = $Additions.ToArray() }
}

function Submit-DumplingsIceMetadata {
  <#
  .SYNOPSIS
    Deliver deferred metadata for one exact WinGet package version.
  .PARAMETER Context
    Package task context with Config. Honors the runner's Dry preference.
  .PARAMETER Item
    Work item with a Target dictionary containing PackageIdentifier, PackageVersion,
    PackageLocale, SourceVersion, and the Repository binding captured at registration.
    An optional PullRequestNumber identifies the original upstream PR even if renamed or closed.
  .PARAMETER Values
    ReleaseNotes, ReleaseNotesUrl, and/or ReleaseTime. Delivery is all-or-nothing
    on conflict. ReleaseTime is projected to the installer manifest's ReleaseDate.
  .OUTPUTS
    Delivered, Conflict, Pending, or DryRun. Transport and stale-head failures throw.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'Ice delivery command contract.')]
  [CmdletBinding()]
  [OutputType([string])]
  param (
    [Parameter(Mandatory)]$Context,
    [Parameter(Mandatory)]$Item,
    [Parameter(Mandatory)][Collections.IDictionary]$Values
  )

  $Preference = Get-Variable -Name DumplingsPreference -Scope Global -ValueOnly -ErrorAction Ignore
  $ContextDry = if ($Context -is [Collections.IDictionary]) { $Context['Dry'] } else { ($Context.PSObject.Properties['Dry'])?.Value }
  if (${Preference}?['Dry'] -or $ContextDry) { return 'DryRun' }
  if (-not $Values.Count) { return 'Pending' }
  $Target = $Item.Target
  if ($Target -isnot [Collections.IDictionary]) { return 'Conflict' }
  foreach ($Key in 'PackageIdentifier', 'PackageVersion', 'PackageLocale', 'SourceVersion') {
    if ($Target[$Key] -isnot [string] -or [string]::IsNullOrWhiteSpace($Target[$Key])) { return 'Conflict' }
  }
  if ($Target.PackageVersion -in '.', '..') { return 'Conflict' }
  if (@($Values.Keys | Where-Object { $_ -cnotin 'ReleaseNotes', 'ReleaseNotesUrl', 'ReleaseTime' }).Count) { return 'Conflict' }

  try { $Repository = Get-WinGetSubmissionRepository -Config $Context.Config -IceBinding }
  catch [ArgumentException] { return 'Conflict' }
  if (-not $Repository.OriginOwner -or $Target['Repository'] -isnot [Collections.IDictionary] -or
    -not (Test-ObjectValueEqual -Left $Target['Repository'] -Right $Repository)) {
    Write-Verbose 'The registered Ice repository is unavailable or differs from the current WinGet destination.'
    return 'Conflict'
  }
  $Upstream = @{ RepoOwner = $Repository.UpstreamOwner; RepoName = $Repository.UpstreamName }
  $Origin = @{ RepoOwner = $Repository.OriginOwner; RepoName = $Repository.OriginName }
  $Base = $Repository.UpstreamBranch
  $OriginBase = $Repository.OriginBranch
  $RootPath = $Repository.RootPath

  $LocaleValues = [ordered]@{}
  foreach ($Field in 'ReleaseNotes', 'ReleaseNotesUrl') {
    if (-not $Values.Contains($Field)) { continue }
    if ($Values[$Field] -isnot [string] -or [string]::IsNullOrWhiteSpace($Values[$Field])) { return 'Conflict' }
    $LocaleValues[$Field] = $Values[$Field].ReplaceLineEndings("`n")
  }
  if ($LocaleValues.Contains('ReleaseNotesUrl')) {
    $NotesUri = $null
    if (-not [Uri]::TryCreate($LocaleValues.ReleaseNotesUrl, [UriKind]::Absolute, [ref]$NotesUri) -or
      $NotesUri.Scheme -notin 'https', 'http' -or -not $NotesUri.Host) { return 'Conflict' }
  }
  $InstallerValues = [ordered]@{}
  if ($Values.Contains('ReleaseTime')) {
    $InstallerValues.ReleaseDate = ConvertTo-SubmissionReleaseDate $Values['ReleaseTime']
    if (-not $InstallerValues.ReleaseDate) { return 'Conflict' }
  }

  $Package = @{ PackageIdentifier = $Target.PackageIdentifier; PackageVersion = $Target.PackageVersion; RootPath = $RootPath }
  try {
    $Prefix = Get-WinGetGitHubPackagePath @Package
    $LocalePath = Get-WinGetGitHubPackagePath @Package -ManifestType locale -Locale $Target.PackageLocale
  } catch [System.Management.Automation.ParameterBindingException] { return 'Conflict' }
  $Id = $Package.PackageIdentifier
  $Version = $Package.PackageVersion
  $Documents = [ordered]@{ "${Prefix}/${Id}.yaml" = [ordered]@{ Type = 'version'; Values = @{}; Locale = $false } }
  if ($LocaleValues.Count) { $Documents[$LocalePath] = [ordered]@{ Type = 'locale', 'defaultLocale'; Values = $LocaleValues; Locale = $true } }
  if ($InstallerValues.Count) { $Documents["${Prefix}/${Id}.installer.yaml"] = [ordered]@{ Type = 'installer'; Values = $InstallerValues; Locale = $false } }

  # A stable head makes a lost PR-creation response discoverable without waiting
  # for GitHub's search index. Include the payload so later fields can get a new PR.
  $BranchKey = ConvertTo-Json -InputObject @($Upstream.RepoOwner, $Upstream.RepoName, $Base, $Prefix, $Documents) -Depth 8 -Compress
  $Branch = 'dumplings-ice/' + [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($BranchKey))).ToLowerInvariant()
  $Head = "$($Origin.RepoOwner):$Branch"
  $OriginName = "$($Origin.RepoOwner)/$($Origin.RepoName)"
  $UpstreamName = "$($Upstream.RepoOwner)/$($Upstream.RepoName)"
  $Candidates = [Collections.Generic.HashSet[int]]::new()
  $Known = [Collections.Generic.HashSet[int]]::new()
  $OriginalNumber = if ($Item -is [Collections.IDictionary]) { $Item['PullRequestNumber'] } else { ($Item.PSObject.Properties['PullRequestNumber'])?.Value }
  if ($null -ne $OriginalNumber) {
    $Number = 0
    if (-not [int]::TryParse([string]$OriginalNumber, [ref]$Number) -or $Number -lt 1) { return 'Conflict' }
    $null = $Known.Add($Number)
  }
  $ByHead = Invoke-GitHubApi -Uri "https://api.github.com/repos/${UpstreamName}/pulls?state=all&head=$([Uri]::EscapeDataString($Head))&base=$([Uri]::EscapeDataString($Base))"
  foreach ($Result in $ByHead) { $null = $Known.Add($Result.number) }
  $Candidates.UnionWith($Known)
  $Search = Find-WinGetGitHubPullRequest -Query "is:pr repo:${UpstreamName} in:title `"${Id}`" `"${Version}`"" -MaximumResults 100
  if ($Search.incomplete_results -or $Search.total_count -gt $Search.items.Count) {
    throw "GitHub did not return complete PR discovery for $Id $Version."
  }
  foreach ($Result in $Search.items) { $null = $Candidates.Add($Result.number) }

  $Login = (Get-WinGetGitHubApiTokenUser).login
  if (-not $Login) { throw 'GitHub did not return the submission token login.' }
  $Open = $null
  $WasMerged = $false
  $ClosedByBot = $false
  $ManifestFile = '^' + [regex]::Escape("${Prefix}/${Id}") + '(?:\.installer|\.locale\.[A-Za-z0-9-]+)?\.yaml$'
  foreach ($Number in $Candidates) {
    $Pr = Get-WinGetGitHubPullRequest @Upstream -PullRequestNumber $Number
    if ($Pr.base.ref -cne $Base) {
      if ($Known.Contains($Number)) { return 'Conflict' }
      continue
    }
    $IsBot = $Pr.user.login -ieq $Login
    if ($Pr.state -eq 'closed' -and -not $Pr.merged -and $Known.Contains($Number)) { return 'Conflict' }
    $Files = @(Get-WinGetGitHubPullRequestFile @Upstream -PullRequestNumber $Number)
    if (-not @($Files | Where-Object { $_.status -ne 'removed' -and $_.filename -cmatch $ManifestFile }).Count) {
      if ($Known.Contains($Number)) { return 'Conflict' }
      continue
    }
    if ($Pr.state -eq 'open') {
      if ($Open -or -not $IsBot -or -not $Pr.head.repo -or $Pr.head.repo.full_name -ine $OriginName -or
        -not $Pr.head.ref -or $Pr.head.ref -ceq $OriginBase -or ($OriginName -ieq $UpstreamName -and $Pr.head.ref -ceq $Base)) {
        return 'Conflict'
      }
      $Open = $Pr
    } elseif ($Pr.merged) { $WasMerged = $true }
    elseif ($IsBot) { $ClosedByBot = $true }
  }
  if (-not $Open -and $ClosedByBot -and -not $WasMerged) { return 'Conflict' }

  $Sha = if ($Open) { $Open.head.sha } else { (Get-WinGetGitHubBranch @Upstream -RepoBranch $Base).object.sha }
  if ($Sha -notmatch '^[0-9a-f]{40}$') { throw 'GitHub did not return a usable manifest head SHA.' }
  $Source = $Open ? $Origin : $Upstream
  $Patch = Get-IceManifestPatch -Repository $Source -Sha $Sha -Target $Target -Documents $Documents
  if ($Patch.Status -eq 'MissingVersion') { return ($Open -or $WasMerged) ? 'Conflict' : 'Pending' }
  if ($Patch.Status -ne 'Changed') { return $Patch.Status }

  $OriginRepository = Invoke-GitHubApi -Uri "https://api.github.com/repos/${OriginName}"
  if (($OriginRepository.PSObject.Properties['permissions'])?.Value?.PSObject.Properties['push']?.Value -ne $true) { return 'Conflict' }
  $Title = "Update: ${Id} version ${Version}$Script:IceMetadataPullRequestSuffix"
  $ChangeBytes = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Patch.Additions -Depth 4 -Compress))
  $ChangeId = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($ChangeBytes)).ToLowerInvariant()
  $CommitMessage = "$Title [$ChangeId]"
  if ($Open) {
    $Current = Get-WinGetGitHubPullRequest @Upstream -PullRequestNumber $Open.number
    if ($Current.state -eq 'closed' -and -not $Current.merged) { return 'Conflict' }
    if ($Current.state -ne 'open' -or $Current.base.ref -cne $Base -or $Current.head.sha -cne $Sha -or
      $Current.head.ref -cne $Open.head.ref -or -not $Current.head.repo -or $Current.head.repo.full_name -ine $OriginName) {
      throw 'The metadata PR changed while it was being read; retry from its current head.'
    }
    $null = Invoke-WinGetGitHubCommitMutation @Origin -RepoBranch $Open.head.ref -ExpectedHeadOid $Sha -CommitMessage $CommitMessage -FileChanges @{ additions = $Patch.Additions } -Operation 'deferred metadata update' -RequireUnchangedHead -MaximumAttempts 1
    return 'Delivered'
  }

  $BranchSha = $null
  try { $BranchSha = (Get-WinGetGitHubBranch @Origin -RepoBranch $Branch).object.sha }
  catch { if (-not (Test-IceGitHubNotFound $_.Exception)) { throw } }
  if (-not $BranchSha) {
    $BranchSha = (New-WinGetGitHubBranch @Origin -Name $Branch -RepoBranch $OriginBase -SourceSha $Sha).object.sha
  }
  if ($BranchSha -ceq $Sha) {
    $null = Invoke-WinGetGitHubCommitMutation @Origin -RepoBranch $Branch -ExpectedHeadOid $Sha -CommitMessage $CommitMessage -FileChanges @{ additions = $Patch.Additions } -Operation 'deferred metadata submission' -RequireUnchangedHead -MaximumAttempts 1
  } else {
    # A prior run may have committed the patch but not opened its PR. Reuse
    # the branch only after proving its entire PR diff is still the same patch.
    $Comparison = Get-WinGetGitHubComparison @Origin -Base $Sha -Head $BranchSha
    $Expected = foreach ($Addition in $Patch.Additions) {
      $Bytes = [Convert]::FromBase64String($Addition.contents)
      $Hasher = [Security.Cryptography.IncrementalHash]::CreateHash([Security.Cryptography.HashAlgorithmName]::SHA1)
      try {
        $Hasher.AppendData([Text.Encoding]::ASCII.GetBytes("blob $($Bytes.Length)`0"))
        $Hasher.AppendData($Bytes)
        @{ filename = $Addition.path; status = 'modified'; sha = [Convert]::ToHexString($Hasher.GetHashAndReset()).ToLowerInvariant() }
      } finally { $Hasher.Dispose() }
    }
    if (-not (Test-WinGetGitHubFileChangeEquality -ReferenceChange @($Expected) -DifferenceChange @($Comparison.files))) {
      Write-Verbose "The existing Ice branch $Head is not the expected metadata-only patch."
      return 'Conflict'
    }
  }
  # The upstream branch can move independently. Recheck the exact documents,
  # not the whole repository, before opening a PR from the pinned snapshot.
  $LatestSha = (Get-WinGetGitHubBranch @Upstream -RepoBranch $Base).object.sha
  if ($LatestSha -cne $Sha) {
    if ($LatestSha -notmatch '^[0-9a-f]{40}$') { throw 'GitHub did not return a usable upstream head SHA.' }
    $LatestPatch = Get-IceManifestPatch -Repository $Upstream -Sha $LatestSha -Target $Target -Documents $Documents
    if ($LatestPatch.Status -eq 'Delivered') { return 'Delivered' }
    if ($LatestPatch.Status -ne 'Changed' -or -not (Test-ObjectValueEqual -Left $Patch.Additions -Right $LatestPatch.Additions)) {
      return 'Conflict'
    }
  }
  $null = New-WinGetGitHubPullRequest @Upstream -Title $Title -Head $Head -Base $Base -Body "$Script:IceMetadataPullRequestMarker`n`nFill missing release metadata for this exact version."
  return 'Delivered'
}

function Get-WinGetSubmissionClaimRegistry {
  <#
  .SYNOPSIS
    Return the runner-wide WinGet submission claim registry owned by WinGet.Submission.
  .PARAMETER Storage
    Synchronized runner storage dictionary. Defaults to $Global:DumplingsStorage.
  .PARAMETER Create
    Initialize the registry in Storage when absent.
  .OUTPUTS
    ConcurrentDictionary[string, string] or $null when Storage is unavailable and -Create is not set.
  #>
  [CmdletBinding()]
  [OutputType([Collections.Concurrent.ConcurrentDictionary[string, string]])]
  param (
    [Collections.IDictionary]$Storage = (Get-Variable -Name DumplingsStorage -Scope Global -ValueOnly -ErrorAction Ignore),
    [switch]$Create
  )

  if ($null -eq $Storage) { return $null }
  $Key = '__DumplingsWinGetSubmissionClaims'
  $Existing = $Storage[$Key]
  if ($Existing -is [Collections.Concurrent.ConcurrentDictionary[string, string]]) { return $Existing }
  if ($null -ne $Existing) { return $null }
  if (-not $Create) { return $null }

  $Created = [Collections.Concurrent.ConcurrentDictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
  if ($Storage -is [hashtable] -and $Storage.IsSynchronized) {
    [Threading.Monitor]::Enter($Storage.SyncRoot)
    try {
      if ($null -eq $Storage[$Key]) { $Storage[$Key] = $Created }
      return $Storage[$Key]
    } finally {
      [Threading.Monitor]::Exit($Storage.SyncRoot)
    }
  }
  $Storage[$Key] = $Created
  return $Created
}

function Request-WinGetSubmissionClaim {
  <#
  .SYNOPSIS
    Atomically acquire a runner-wide WinGet submission or publication claim across ThreadJob and Process workers.
  .OUTPUTS
    Hashtable with Acquired ([bool]) and Owner ([string]).
  #>
  [CmdletBinding()]
  [OutputType([hashtable])]
  param (
    [Parameter(Mandatory)][ValidateNotNullOrWhiteSpace()][string]$Key,
    [Parameter(Mandatory)][ValidateNotNullOrWhiteSpace()][string]$Owner,
    [AllowEmptyCollection()][string[]]$AllowOwner = @(),
    [Collections.IDictionary]$Storage = (Get-Variable -Name DumplingsStorage -Scope Global -ValueOnly -ErrorAction Ignore)
  )

  if ((Get-Command -Name Test-DumplingsCoordinatorRpc -ErrorAction Ignore) -and (Test-DumplingsCoordinatorRpc)) {
    $Response = Invoke-DumplingsCoordinatorRpc -Method 'core.claim.acquire' -Params @{
      Namespace  = 'winget.submission'
      Key        = $Key
      Owner      = $Owner
      AllowOwner = @($AllowOwner | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    }
    return @{
      Acquired = [bool]$Response['Acquired']
      Owner    = [string]$Response['Owner']
    }
  }

  $Claims = Get-WinGetSubmissionClaimRegistry -Storage $Storage -Create
  if ($Claims -isnot [Collections.Concurrent.ConcurrentDictionary[string, string]]) {
    throw 'The runner-wide WinGet submission claim registry is unavailable or invalid'
  }
  [string]$ExistingOwner = $null
  if ($Claims.TryAdd($Key, $Owner)) {
    return @{ Acquired = $true; Owner = $Owner }
  }
  $null = $Claims.TryGetValue($Key, [ref]$ExistingOwner)
  $Allowed = ($ExistingOwner -ceq $Owner) -or (@($AllowOwner | Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and $ExistingOwner -ceq $_ }).Count -gt 0)
  return @{ Acquired = $Allowed; Owner = $ExistingOwner }
}

if (Get-Command -Name Register-DumplingsTaskDeliveryProvider -ErrorAction Ignore) {
  Register-DumplingsTaskDeliveryProvider -Kind 'Legacy' -Handlers @{
    GetClaimRegistry  = { param($Storage) WinGetSubmission\Get-WinGetSubmissionClaimRegistry -Storage $Storage -Create }
    RequestClaim      = { param([string]$Key, [string]$Owner, [string[]]$AllowOwner, $Storage) WinGetSubmission\Request-WinGetSubmissionClaim -Key $Key -Owner $Owner -AllowOwner $AllowOwner -Storage $Storage }
    SendManifest      = { param($Task, [bool]$SkipInstallerAnalysis, $Logger) WinGetSubmission\Send-WinGetManifest -Task $Task -SkipInstallerAnalysis:$SkipInstallerAnalysis -Logger $Logger }
    GetRepository     = { param($Config, [bool]$IceBinding) WinGetSubmission\Get-WinGetSubmissionRepository -Config $Config -IceBinding:$IceBinding }
    SubmitIceMetadata = { param($Context, $Item, $Values) WinGetSubmission\Submit-DumplingsIceMetadata -Context $Context -Item $Item -Values $Values -ErrorAction Stop }
  }
}

Export-ModuleMember -Function '*-WinGet*', Submit-DumplingsIceMetadata
