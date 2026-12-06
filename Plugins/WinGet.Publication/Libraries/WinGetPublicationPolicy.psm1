# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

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
  if ('BlockingAuthors' -in $Config.Keys) {
    if ($null -eq $Config.BlockingAuthors -or $Config.BlockingAuthors -is [string]) { throw 'BlockingAuthors must be an array of GitHub logins, including an empty array.' }
    foreach ($Author in $Config.BlockingAuthors) {
      if ($Author -isnot [string] -or $Author -cnotmatch '\A[A-Za-z0-9]+(?:-[A-Za-z0-9]+)*\z') { throw 'BlockingAuthors contains an invalid GitHub login.' }
    }
  }
}

function Get-WinGetPublicationOpenPullRequests {
  <#
  .SYNOPSIS
    Resolve search hints into open PRs whose complete file list affects this package.
  .PARAMETER Publication
    Bound target and policy settings. No ambient credential or repository is used.
  .PARAMETER Identifier
    Exact identifier whose physical package directory must appear in the changes.
  .PARAMETER Logger
    Best-effort search and comparison diagnostics. Failed candidates cannot be closed.
  .OUTPUTS
    Captured PRs with validated Files, grouped by the bound credential account.
  #>
  param ($Publication, [string]$Identifier, [scriptblock]$Logger)
  $Empty = @{ SelfPullRequests = @(); BlockingPullRequests = @(); IgnoredPullRequests = @() }
  if (!$Publication.PullRequest.PSObject.Methods['FindPackagePullRequests']) { return $Empty }
  try {
    $User = $Publication.PullRequest.GetAuthenticatedUser()
    $Root = $Publication.PullRequest.GetIdentity().ManifestPath
    $Prefix = (Get-WinGetGitHubPackagePath -PackageIdentifier $Identifier -RootPath $Root) + '/'
    $Pattern = '\A' + [regex]::Escape($Prefix) + '[^/]+/' + [regex]::Escape($Identifier) + '(?:\.installer|\.locale\.[A-Za-z0-9-]+)?\.yaml\z'
    $Items = [Collections.Generic.List[object]]::new()
    foreach ($Hint in $Publication.PullRequest.FindPackagePullRequests($Identifier, $null, 100)) {
      try {
        $Pull = $Publication.PullRequest.GetPullRequest($Hint.number)
        if ($Pull.state -cne 'open' -or $Pull.base.ref -cne $Publication.Config.BaseRef) { continue }
        $Files = @($Publication.PullRequest.GetPullRequestFiles($Pull.number))
        if (!@($Files | Where-Object { $_.filename -cmatch $Pattern -or ($_.previous_filename -and $_.previous_filename -cmatch $Pattern) }).Count) { continue }
        if ($Pull -is [Collections.IDictionary]) { $Pull['Files'] = $Files }
        else { $Pull | Add-Member NoteProperty Files $Files -Force }
        $Items.Add($Pull)
      } catch { $null = & $Logger "Could not verify package PR #$($Hint.number): $_. It will not be closed automatically." 'Warning' }
    }
    return Get-WinGetPullRequestConflictInfo -PullRequest $Items.ToArray() -TokenUsername $User.login -BlockingUsername $Publication.Config['BlockingAuthors'] -UseConfiguredBlockingUsers:('BlockingAuthors' -in $Publication.Config.Keys)
  } catch {
    $null = & $Logger "Could not check existing package pull requests: $_. Continuing without closing unverified PRs." 'Warning'
    return $Empty
  }
}

function Test-WinGetPublicationPullRequestEquality {
  <#
  .SYNOPSIS
    Compare the entire candidate file delta with a captured pending PR.
  .PARAMETER Publication
    Explicit PR read service.
  .PARAMETER PullRequest
    Validated PR including its complete Files list.
  .PARAMETER Identifier
    Exact package identifier.
  .PARAMETER Version
    Candidate version, never a latest-version substitution.
  .PARAMETER Content
    Serialized candidate document bundle.
  .PARAMETER Deletions
    Complete repository-relative paths that this candidate removes.
  .OUTPUTS
    True only when every added/modified and removed path and document agrees.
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
  $Normalizer = Get-Module WinGetPendingPackage | Select-Object -First 1
  if (!$Normalizer) { throw 'The manifest submission file-change normalizer is unavailable.' }
  $Changes = & $Normalizer { param($Files) ConvertTo-WinGetPendingPackageFileChange -File $Files } $PullRequest.Files
  foreach ($File in @($Changes)) {
    if ($File.status -in 'added', 'modified') { $null = $AddedPaths.Add($File.filename) }
    elseif ($File.status -ceq 'removed') { $null = $RemovedPaths.Add($File.filename) }
    else { return $false }
  }
  if (!$Expected.SetEquals($AddedPaths) -or !$Removed.SetEquals($RemovedPaths)) { return $false }
  $Read = $Publication.PullRequest.ReadPullRequestManifests($PullRequest.number, $Identifier, $Version)
  if ($Read.Status -cne 'Found' -or $Read.Provenance.HeadSha -cne $PullRequest.head.sha) { throw 'The pending PR head changed during candidate comparison.' }
  # Normalize line endings only, matching the repository writer's text comparison.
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
  .PARAMETER Publication
    Policy owner. Explicit RemoveLastVersion takes precedence over URL inference.
  .PARAMETER Identifier
    Candidate package identifier. Identifier migrations never infer deletion.
  .PARAMETER ReferenceIdentifier
    Identifier of the published baseline.
  .PARAMETER ReferenceManifest
    Published logical manifest, not an unmerged PR baseline.
  .PARAMETER UpdatedManifest
    Candidate logical manifest.
  .PARAMETER Revision
    Exact destination commit against which deletion paths are verified.
  .PARAMETER Logger
    Receives inferred-removal warnings. Explicit-removal failures terminate.
  .OUTPUTS
    A detached plan with Deletions and the explicit or inferred Reason.
  #>
  param ($Publication, [string]$Identifier, [string]$ReferenceIdentifier, $ReferenceManifest, $UpdatedManifest, [string]$Revision, [scriptblock]$Logger)
  $Plan = @{ Deletions = @(); Reason = $null; Inferred = $false }
  if (!$ReferenceManifest -or $ReferenceManifest.PackageVersion -ceq $UpdatedManifest.PackageVersion) { return $Plan }
  if ('RemoveLastVersion' -in $Publication.Config.Keys -and !$Publication.Config.RemoveLastVersion) { return $Plan }
  $Plan.Inferred = 'RemoveLastVersion' -notin $Publication.Config.Keys
  if ($Plan.Inferred -and $ReferenceIdentifier -cne $Identifier) { return $Plan }
  try {
    $Reader = if ($Publication.Config.Mode -ceq 'Commit') { $Publication.Writer } else { $Publication.PullRequest }
    # A local draft can be the update baseline. Only destination manifests at
    # the pinned commit can establish that a published version needs removal.
    $Read = $Reader.ReadManifestsAt($ReferenceIdentifier, $ReferenceManifest.PackageVersion, $Revision)
    if ($Read.Status -cne 'Found') {
      if ($Plan.Inferred -and $Read.Status -cin 'PackageNotFound', 'VersionNotFound') { return $Plan }
      throw 'The published version selected for removal is unavailable.'
    }
    $Published = ConvertFrom-WinGetManifestYaml -Content $Read.Documents -ErrorAction Stop
    if ($Published.PackageIdentifier -cne $ReferenceIdentifier -or $Published.PackageVersion -cne $ReferenceManifest.PackageVersion) { throw 'The removal read returned a different package or version.' }
    if ($Plan.Inferred) {
      if (!(Test-WinGetInstallerUrlIntersection -ReferenceInstaller $Published.Installers -DifferenceInstaller $UpdatedManifest.Installers)) { return $Plan }
      $Plan.Reason = 'An installer URL is reused for a different version'
    } else { $Plan.Reason = 'RemoveLastVersion is configured' }
    $Files = @($Reader.ReadVersionFiles($ReferenceIdentifier, $ReferenceManifest.PackageVersion, $Revision))
    if ($Files.Count -lt 3) { throw 'A complete version manifest set was not returned.' }
    $Plan.Deletions = $Files
  } catch {
    if (!$Plan.Inferred) { throw }
    $null = & $Logger "Could not remove '$ReferenceIdentifier/$($ReferenceManifest.PackageVersion)': $_. Continuing without inferred removal." 'Warning'
    $Plan.Reason = $null
  }
  return $Plan
}

Export-ModuleMember -Function Assert-WinGetPublicationPolicy, Get-WinGetPublicationOpenPullRequests, Test-WinGetPublicationPullRequestEquality, Get-WinGetPublicationRemoval
