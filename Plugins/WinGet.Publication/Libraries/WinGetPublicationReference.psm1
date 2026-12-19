# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

function Assert-PublicationReferencePullRequest {
  param ($PullRequest, [int]$Number, $Destination, [string]$BaseRef, [Collections.Generic.HashSet[string]]$TrustedAuthors)

  if ($PullRequest.number -ne $Number -or $PullRequest.state -cne 'open' -or $PullRequest.draft -ne $false -or
    $PullRequest.merged -ne $false -or !$TrustedAuthors.Contains($PullRequest.user.login)) {
    throw 'The pull request is not an open, non-draft submission from a trusted author.'
  }
  if (!$Destination.RepositoryId -or $PullRequest.base.repo.id -ne $Destination.RepositoryId -or $PullRequest.base.ref -cne $BaseRef) {
    throw 'The pull request targets a different repository or base branch.'
  }
  $ShaPattern = '\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z'
  if ([long]$PullRequest.head.repo.id -le 0 -or !$PullRequest.head.ref -or
    $PullRequest.base.sha -cnotmatch $ShaPattern -or $PullRequest.head.sha -cnotmatch $ShaPattern) {
    throw 'The pull request did not provide immutable base and head coordinates.'
  }
}

function Get-PublicationReferenceDelta {
  param ([object[]]$Files, [regex]$FilePattern, [string]$PublishedVersion)

  $Paths = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  $RemovedPaths = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  $Version = $null
  $RemovedVersion = $null
  $Changes = ConvertTo-WinGetPendingPackageFileChange -File $Files
  foreach ($Change in $Changes) {
    $Match = $FilePattern.Match([string]$Change.filename)
    if (!$Match.Success) { throw 'The pull request contains unrelated or unrecognized files.' }
    $FileVersion = $Match.Groups['Version'].Value
    if ($FileVersion -cne $FileVersion.Trim() -or $FileVersion.EndsWith('.') -or $FileVersion -match '[\\<>:"|?*\p{Cc}]') {
      throw 'The version path is invalid.'
    }
    if ($Change.status -ceq 'added') {
      if (!$Paths.Add($Change.filename) -or ($Version -and $Version -cne $FileVersion)) {
        throw 'The pull request does not add exactly one package version without duplicate paths.'
      }
      $Version = $FileVersion
    } elseif ($PublishedVersion -and $Change.status -ceq 'removed') {
      if (!$RemovedPaths.Add($Change.filename) -or ($RemovedVersion -and $RemovedVersion -cne $FileVersion)) {
        throw 'The pull request removes more than one version or repeats removed paths.'
      }
      $RemovedVersion = $FileVersion
    } else { throw 'The pull request is not a supported single-version addition.' }
  }
  if ($Paths.Count -lt 3) { throw 'The pull request does not add a complete multi-file manifest set.' }
  if ($PublishedVersion -and [WinGetVersion]$Version -le [WinGetVersion]$PublishedVersion) {
    throw "Version '$Version' does not sort above published version '$PublishedVersion' under WinGet version ordering."
  }
  if ($RemovedVersion -and [WinGetVersion]$RemovedVersion -gt [WinGetVersion]$PublishedVersion) {
    throw 'The removed version is not an older published version.'
  }
  return @{ Version = $Version; Paths = $Paths; RemovedVersion = $RemovedVersion; RemovedPaths = $RemovedPaths }
}

function Find-WinGetPublicationReference {
  <#
  .SYNOPSIS
    Find the latest trusted, unmerged version through a publication's bound PR reader.
  .DESCRIPTION
    Uses PendingPackage policy if no published version is supplied, or
    ExistingPackage policy otherwise. Search results supply PR numbers only.
    Exact changed paths and manifests pinned to the PR revision establish the
    reference. This operation does not commit, update, or close any PR.
  .PARAMETER Publication
    Configured publication and its bound pull-request service.
  .PARAMETER PackageIdentifier
    Exact package identifier to match under the destination's manifest root.
  .PARAMETER PublishedVersion
    The latest published version, if present. Only newer PR additions can be
    selected. They may remove the complete manifest set of one older version.
  .PARAMETER Logger
    Callback accepting a message and level for rejected candidates.
  .OUTPUTS
    The highest valid reference; newer activity and then higher PR number
    break ties. No output when the policy is disabled or no candidate qualifies.
  #>
  [CmdletBinding()]
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)]$Publication,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$PackageIdentifier,
    [string]$PublishedVersion,
    [scriptblock]$Logger = { param($Message) Write-Warning $Message }
  )

  if ($Publication.Config['Mode'] -cne 'PullRequest') { return }
  $Policy = if ($PublishedVersion) { $Publication.Config['ExistingPackage'] } else { $Publication.Config['PendingPackage'] }
  if (!$Policy -or (!$PublishedVersion -and $Policy['Enabled'] -ne $true) -or !$Policy['TrustedAuthors'].Count) { return }
  $TrustedAuthors = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  foreach ($Author in $Policy['TrustedAuthors']) {
    if ($Author -notmatch '\A[A-Za-z0-9][A-Za-z0-9-]{0,38}\z') { throw "Invalid trusted GitHub account: '$Author'." }
    $null = $TrustedAuthors.Add($Author)
  }

  $Service = $Publication.PullRequest
  if (!$Service) { throw 'Reference discovery requires a bound pull-request service.' }
  $Destination = $Service.GetIdentity()
  $Writer = if ($Publication -is [Collections.IDictionary]) {
    if (([Collections.IDictionary]$Publication).Contains('Writer')) { $Publication['Writer'] } else { $null }
  } elseif ($null -ne $Publication.PSObject.Properties['Writer']) {
    $Publication.Writer
  } else {
    $null
  }
  $WriterIdentity = if ($null -ne $Writer -and $Writer.PSObject.Methods['GetIdentity']) { $Writer.GetIdentity() } else { $null }
  $WriterCanReadBranch = (
    $null -ne $Writer -and
    $null -ne $WriterIdentity -and
    [long]($WriterIdentity['RepositoryId'] ?? 0L) -gt 0 -and
    -not [string]::IsNullOrWhiteSpace([string]$WriterIdentity['Owner']) -and
    $Writer.PSObject.Methods['GetHead'] -and
    $Writer.PSObject.Methods['ReadManifestsAt'] -and
    $Service.PSObject.Methods['CompareBranchFiles']
  )
  $BaseRef = $Publication.Config['BaseRef']
  if (!$Destination.RepositoryId -or $Destination.ManifestPath -isnot [string] -or !$BaseRef) {
    throw 'Reference discovery requires a repository identity, manifest root and base branch.'
  }
  $Prefix = Get-WinGetGitHubPackagePath -PackageIdentifier $PackageIdentifier -RootPath $Destination.ManifestPath -ErrorAction Stop
  $FilePattern = [regex]::new('\A' + [regex]::Escape($Prefix) + '/(?<Version>[^/]+)/' +
    [regex]::Escape($PackageIdentifier) + '(?:\.installer|\.locale\.[A-Za-z0-9-]+)?\.yaml\z')

  $Seen = [Collections.Generic.HashSet[int]]::new()
  $Best = $null
  $BestActivity = [DateTimeOffset]::MinValue
  # Search failure is not evidence of absence. Errors in individual candidates
  # can be skipped after a complete bounded search succeeds.
  $Hits = $Service.FindPackagePullRequests($PackageIdentifier, $null, ($Policy['SearchLimit'] ?? 30))
  $ShaPattern = '\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z'
  foreach ($Hit in $Hits) {
    $Number = [int]$Hit.number
    if (!$Seen.Add($Number)) { continue }
    try {
      $PullRequest = $Service.GetPullRequest($Number)
      Assert-PublicationReferencePullRequest -PullRequest $PullRequest -Number $Number -Destination $Destination -BaseRef $BaseRef -TrustedAuthors $TrustedAuthors
      $UseWriterBranch = $WriterCanReadBranch -and ([long]$PullRequest.head.repo.id -eq [long]$WriterIdentity.RepositoryId)
      $SourceKind = 'PullRequestHead'
      $ResolvedHeadSha = $null
      $ResolvedBaseSha = $null
      $Files = @()
      $Content = $null
      $Delta = $null
      $Version = $null

      if ($UseWriterBranch) {
        $SourceKind = 'WriterBranch'
        $BranchRef = [string]$PullRequest.head.ref
        $BranchHead = $Writer.GetHead($BranchRef)
        $BranchSha = if ($null -ne $BranchHead) { [string]$BranchHead.Sha } else { '' }
        if ($BranchSha -cnotmatch $ShaPattern) {
          throw "Writer branch '$BranchRef' did not return a valid head commit."
        }
        $BranchCompare = $Service.CompareBranchFiles($BaseRef, [string]$WriterIdentity.Owner, $BranchRef)
        if ($null -eq $BranchCompare) {
          throw "Branch comparison for '$BranchRef' returned no data."
        }
        $CompareStatus = [string]$BranchCompare['Status']
        $CompareAhead = [int]($BranchCompare['AheadBy'] ?? 0)
        $CompareHeadSha = [string]$BranchCompare['HeadSha']
        $CompareBaseSha = [string]$BranchCompare['BaseCommitSha']
        $Files = @($BranchCompare['Files'] | Where-Object { $null -ne $_ })
        if ($CompareStatus -cnotin 'ahead', 'diverged' -or $CompareAhead -le 0 -or
          $CompareHeadSha -cnotmatch $ShaPattern -or $CompareHeadSha -cne $BranchSha -or
          $CompareBaseSha -cnotmatch $ShaPattern -or $Files.Count -lt 3 -or $Files.Count -ge 300) {
          throw "Writer branch '$BranchRef' comparison does not match a complete multi-file addition at head '$BranchSha'."
        }
        $Delta = Get-PublicationReferenceDelta -Files $Files -FilePattern $FilePattern -PublishedVersion $PublishedVersion
        $Version = $Delta.Version
        if ($Delta.RemovedPaths.Count) {
          $BaseFiles = [string[]]@($Service.ReadVersionFiles($PackageIdentifier, $Delta.RemovedVersion, $CompareBaseSha))
          if ($BaseFiles.Count -ne $Delta.RemovedPaths.Count -or !$Delta.RemovedPaths.SetEquals($BaseFiles)) {
            throw 'The branch does not remove the complete older manifest set.'
          }
        }
        $Read = $Writer.ReadManifestsAt($PackageIdentifier, $Version, $BranchSha)
        $Pin = if ($null -ne $Read -and $Read -is [Collections.IDictionary] -and $Read.Contains('Provenance')) { $Read['Provenance'] } else { $null }
        $PinRev = if ($null -ne $Pin -and $Pin -is [Collections.IDictionary] -and $Pin.Contains('Revision')) { [string]$Pin['Revision'] } else { '' }
        $PinIdent = if ($null -ne $Pin -and $Pin -is [Collections.IDictionary] -and $Pin.Contains('Identity')) { $Pin['Identity'] } else { $null }
        $PinRepoId = if ($null -ne $PinIdent -and $PinIdent -is [Collections.IDictionary] -and $PinIdent.Contains('RepositoryId')) { [long]($PinIdent['RepositoryId'] ?? 0L) } else { 0L }
        $PinManifestPath = if ($null -ne $PinIdent -and $PinIdent -is [Collections.IDictionary] -and $PinIdent.Contains('ManifestPath')) { $PinIdent['ManifestPath'] } else { $null }
        if ($null -eq $Read -or $Read.Status -cne 'Found' -or
          (-not [string]::IsNullOrWhiteSpace($PinRev) -and $PinRev -cne $BranchSha) -or
          ($PinRepoId -gt 0 -and $PinRepoId -ne [long]$WriterIdentity.RepositoryId) -or
          ($null -ne $PinManifestPath -and [string]$PinManifestPath -cne [string]$Destination.ManifestPath)) {
          throw "The pinned writer branch manifest read for '$BranchRef' does not match commit '$BranchSha'."
        }
        $Content = $Read.Documents
        $ResolvedHeadSha = $BranchSha
        $ResolvedBaseSha = $CompareBaseSha
      } else {
        $Files = @($Service.GetPullRequestFiles($Number))
        if ($Files.Count -lt 3 -or $Files.Count -ne $PullRequest.changed_files) {
          throw 'The complete multi-file addition could not be established.'
        }
        $Delta = Get-PublicationReferenceDelta -Files $Files -FilePattern $FilePattern -PublishedVersion $PublishedVersion
        $Version = $Delta.Version
        if ($Delta.RemovedPaths.Count) {
          $BaseFiles = [string[]]@($Service.ReadVersionFiles($PackageIdentifier, $Delta.RemovedVersion, $PullRequest.base.sha))
          if ($BaseFiles.Count -ne $Delta.RemovedPaths.Count -or !$Delta.RemovedPaths.SetEquals($BaseFiles)) {
            throw 'The pull request does not remove the complete older manifest set.'
          }
        }

        $Read = $Service.ReadPullRequestManifests($Number, $PackageIdentifier, $Version)
        $Pin = $Read.Provenance
        if ($Read.Status -cne 'Found' -or $Pin.Revision -cne $PullRequest.head.sha -or $Pin.HeadSha -cne $PullRequest.head.sha -or
          $Pin.HeadRepositoryId -ne $PullRequest.head.repo.id -or $Pin.HeadRef -cne $PullRequest.head.ref -or
          $Pin.BaseRepositoryId -ne $Destination.RepositoryId -or $Pin.BaseRef -cne $BaseRef -or
          $Pin.BaseSha -cne $PullRequest.base.sha -or $Pin.ManifestPath -cne $Destination.ManifestPath) {
          throw 'The pinned manifest read does not match the examined pull request.'
        }
        $Content = $Read.Documents
        $ResolvedHeadSha = [string]$Pin.HeadSha
        $ResolvedBaseSha = [string]$Pin.BaseSha
      }

      $Manifest = ConvertFrom-WinGetManifestYaml -Content $Content -ErrorAction Stop
      if ($Manifest.PackageIdentifier -cne $PackageIdentifier -or $Manifest.PackageVersion -cne $Version -or $Manifest.SourceFormat -cne 'MultiFile') {
        throw 'The pinned manifests do not match the exact added package and version in multi-file form.'
      }
      $LocaleNames = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
      $null = $LocaleNames.Add($Manifest.DefaultLocalization.PackageLocale)
      foreach ($Localization in $Manifest.Localizations) { $null = $LocaleNames.Add($Localization.PackageLocale) }
      $Directory = Get-WinGetGitHubPackagePath -PackageIdentifier $PackageIdentifier -PackageVersion $Version -RootPath $Destination.ManifestPath -ErrorAction Stop
      $Expected = [string[]]@(
        "$Directory/$PackageIdentifier.yaml"
        "$Directory/$PackageIdentifier.installer.yaml"
        foreach ($Locale in $LocaleNames) { "$Directory/$PackageIdentifier.locale.$Locale.yaml" }
      )
      if (!$LocaleNames.SetEquals([string[]]@($Content.Locale.Keys)) -or !$Delta.Paths.SetEquals($Expected)) {
        throw 'The changed paths do not match every file in the complete added manifest set.'
      }
      $Validation = Get-WinGetManifestValidationResult -Manifest $Manifest -ErrorAction Stop
      if ($Validation.HasErrors) { throw "Reference manifest validation failed: $($Validation.Errors.Message -join '; ')" }

      # Re-verify live PR lifecycle/coordinates (and live writer head when using WriterBranch) before qualifying.
      $Current = $Service.GetPullRequest($Number)
      Assert-PublicationReferencePullRequest -PullRequest $Current -Number $Number -Destination $Destination -BaseRef $BaseRef -TrustedAuthors $TrustedAuthors
      if ($UseWriterBranch) {
        $CurrentBranchHead = $Writer.GetHead([string]$PullRequest.head.ref)
        $CurrentBranchSha = if ($null -ne $CurrentBranchHead) { [string]$CurrentBranchHead.Sha } else { '' }
        if ($CurrentBranchSha -cne $ResolvedHeadSha -or
          $Current.head.ref -cne $PullRequest.head.ref -or
          [long]$Current.head.repo.id -ne [long]$PullRequest.head.repo.id -or
          $Current.base.ref -cne $BaseRef -or
          [long]$Current.base.repo.id -ne [long]$Destination.RepositoryId -or
          $Current.user.login -ine $PullRequest.user.login) {
          throw 'The pull request or writer branch changed during reference discovery.'
        }
      } else {
        if ($Current.head.sha -cne $ResolvedHeadSha -or $Current.head.ref -cne $PullRequest.head.ref -or $Current.head.repo.id -ne $PullRequest.head.repo.id -or
          $Current.base.sha -cne $ResolvedBaseSha -or $Current.changed_files -ne $Files.Count -or $Current.user.login -ine $PullRequest.user.login) {
          throw 'The pull request changed during reference discovery.'
        }
      }
      $Activity = [DateTimeOffset]$Current.updated_at
      $Comparison = if ($Best) { ([WinGetVersion]$Version).CompareTo([WinGetVersion]$Best.PackageVersion) } else { 1 }
      if ($Comparison -gt 0 -or ($Comparison -eq 0 -and ($Activity -gt $BestActivity -or ($Activity -eq $BestActivity -and $Number -gt $Best.PullRequest.number)))) {
        $Best = [pscustomobject]@{
          PullRequest = $Current; PackageVersion = $Version; Content = $Content; Manifest = $Manifest
          Paths = [string[]]@($Delta.Paths); RemovedPaths = [string[]]@($Delta.RemovedPaths)
          RemovedPackageVersion = $Delta.RemovedVersion; HeadSha = $ResolvedHeadSha
          SourceKind = $SourceKind; BaseCommitSha = $ResolvedBaseSha
        }
        $BestActivity = $Activity
      }
    } catch {
      $null = & $Logger "Skipping PR reference #${Number}: $($_.Exception.Message)" 'Warning'
    }
  }
  return $Best
}

Export-ModuleMember -Function Find-WinGetPublicationReference, Get-PublicationReferenceDelta
