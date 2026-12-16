# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

Import-Module (Join-Path $PSScriptRoot 'Libraries/WinGetPublicationPolicy.psm1') -Scope Local
Import-Module (Join-Path $PSScriptRoot 'Libraries/WinGetPublicationReference.psm1') -Scope Local

function Get-WinGetPublicationContentHash {
  <#
  .SYNOPSIS
    Hash a raw manifest bundle deterministically without temporary files.
  .PARAMETER Content
    Version, Installer and Locale content returned by the manifest serializer.
  .OUTPUTS
    SHA-256 of sorted named UTF-8 documents, including their boundaries.
  #>
  [CmdletBinding()]
  [OutputType([string])]
  param ([Parameter(Mandatory)][Collections.IDictionary]$Content)

  $Documents = [Collections.Generic.SortedDictionary[string, string]]::new([StringComparer]::Ordinal)
  foreach ($Name in 'Version', 'Installer') {
    if ($Content[$Name]) { $Documents.Add($Name, [string]$Content[$Name]) }
  }
  foreach ($Locale in $Content.Locale.Keys) { $Documents.Add("Locale/$Locale", [string]$Content.Locale[$Locale]) }
  $Hash = [Security.Cryptography.IncrementalHash]::CreateHash([Security.Cryptography.HashAlgorithmName]::SHA256)
  try {
    foreach ($Document in $Documents.GetEnumerator()) {
      foreach ($Part in $Document.Key, $Document.Value) {
        $Bytes = [Text.Encoding]::UTF8.GetBytes($Part)
        $Length = [BitConverter]::GetBytes([long]$Bytes.LongLength)
        if (![BitConverter]::IsLittleEndian) { [Array]::Reverse($Length) }
        $Hash.AppendData($Length)
        $Hash.AppendData($Bytes)
      }
    }
    return [Convert]::ToHexString($Hash.GetHashAndReset()).ToLowerInvariant()
  } finally { $Hash.Dispose() }
}

function New-WinGetManifestPublicationDefinition {
  <#
  .SYNOPSIS
    Define a publisher with explicitly injected repository services.
  .OUTPUTS
    A Core runtime definition. Activation borrows services and performs no writes.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Constructs a service definition without activating it or writing files.')]
  [CmdletBinding()]
  [OutputType([hashtable])]
  param ()
  @{
    Provides = @('winget.manifest.publication')
    Requires = @{
      read        = @{ Capability = 'winget.repository.read' }
      write       = @{ Capability = 'winget.repository.write' }
      pullRequest = @{ Capability = 'winget.repository.pull-request'; Optional = $true }
    }
    Apply    = {
      param($Context, $Config)
      foreach ($Key in $Config.Keys) {
        if ($Key -cnotin 'Mode', 'Branch', 'BaseRef', 'ForkBaseRef', 'ManifestVersion', 'PendingPackage', 'ExistingPackage', 'BlockingAuthors', 'RemoveLastVersion', 'CloseOldPullRequests') { throw "Unknown publication setting '$Key'." }
      }
      if ($Config['Mode'] -cnotin 'Commit', 'PullRequest') { throw 'Publication Mode must be Commit or PullRequest.' }
      if ($Config['Mode'] -ceq 'Commit' -and [string]::IsNullOrWhiteSpace($Config['Branch'])) { throw 'Commit publication requires Branch.' }
      if ($Config['Mode'] -ceq 'PullRequest' -and (!$Context.Services['pullRequest'] -or [string]::IsNullOrWhiteSpace($Config['BaseRef']))) { throw 'PullRequest publication requires a target and BaseRef.' }
      if ($Config.Contains('ManifestVersion')) { $null = Get-WinGetAuthoringManifestVersion -ManifestVersion $Config['ManifestVersion'] }
      Assert-WinGetPublicationPolicy -Config $Config
      $Context.Provide('winget.manifest.publication', [pscustomobject]@{
          Id = $Context.Id; Config = $Config
          Reader = $Context.Services['read']; Writer = $Context.Services['write']; PullRequest = $Context.Services['pullRequest']
        })
    }
  }
}

function Get-WinGetPublicationPlanHash {
  param ([string]$ContentHash, [string[]]$Deletions)
  $Paths = [Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
  foreach ($Path in $Deletions) { $null = $Paths.Add($Path) }
  $Json = ConvertTo-Json -InputObject @($ContentHash, [string[]]@($Paths)) -Compress
  [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Json))).ToLowerInvariant()
}

function Complete-WinGetPublicationInstanceId {
  param([string]$WordToComplete)

  $Prefix = if ($null -eq $WordToComplete) { '' } else { $WordToComplete.Trim("'", '"') }
  $Ids = [ordered]@{}
  $BaseDir = try { (Get-Location -PSProvider FileSystem -ErrorAction Stop).ProviderPath } catch { $null }
  if ($BaseDir) {
    foreach ($FileName in @('Preset.yaml', 'Preset.Local.yaml', 'Presets/core.yaml', 'Presets/parsers.yaml')) {
          $PresetFile = [IO.Path]::Combine($BaseDir, $FileName)
      if (-not [IO.File]::Exists($PresetFile)) { continue }
      try {
        $Text = [IO.File]::ReadAllText($PresetFile)
        foreach ($Match in [regex]::Matches($Text, '(?m)^\s*-\s*id:\s*([A-Za-z][A-Za-z0-9._-]*)\s*\r?\n\s*name:\s*([^\r\n]+)')) {
          $IdVal = $Match.Groups[1].Value.Trim()
          $NameVal = $Match.Groups[2].Value.Trim()
          if (($NameVal -ilike '*WinGet.Publication*' -or $NameVal -ilike '*WinGet.Repository*' -or $NameVal -ilike '*WinGet.Submission*') -and -not $Ids.Contains($IdVal)) {
            $Ids[$IdVal] = "$NameVal instance from $FileName"
          }
        }
      } catch { $null = $_ }
    }
  }
  foreach ($Key in $Ids.Keys) {
    if ([string]::IsNullOrEmpty($Prefix) -or $Key -like "$Prefix*") {
      [System.Management.Automation.CompletionResult]::new($Key, $Key, [System.Management.Automation.CompletionResultType]::ParameterValue, $Ids[$Key])
    }
  }
}

function Invoke-WinGetManifestPublication {
  <#
  .SYNOPSIS
    Generate, validate and publish one candidate through its bound repository services.
  .PARAMETER Publication
    Service supplied by a configured WinGet.Publication instance.
  .PARAMETER Task
    Task context or explicit-state view. Installer files are borrowed.
  .PARAMETER Dry
    Return the complete plan and write review manifests, but perform no remote writes.
  .PARAMETER OutputPath
    Optional output leaf. Without it the caller receives content without writing files.
  .PARAMETER SkipInstallerAnalysis
    Pass the task's explicit installer-analysis policy to manifest projection.
  .PARAMETER Logger
    Message and severity callback. Does not receive credentials or transport objects.
  .OUTPUTS
    A receipt with destination identities, content hash, baseline provenance and outcome.
  #>
  [CmdletBinding()]
  [OutputType([Collections.Specialized.OrderedDictionary])]
  param (
    [Parameter(Mandatory)]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Mod = Get-Module -Name 'WinGet.Publication' | Select-Object -First 1
        if ($Mod) { & $Mod { param($w) Complete-WinGetPublicationInstanceId -WordToComplete $w } $wordToComplete }
      })]
    $Publication,
    [Parameter(Mandatory)]$Task,
    [switch]$Dry,
    [string]$OutputPath,
    [switch]$SkipInstallerAnalysis,
    [scriptblock]$Logger = { param($Message, $Level) Write-Verbose "[$Level] $Message" }
  )

  $ReferenceId = $Task.Config['WinGetPackageIdentifier'] ?? $Task.Config['WinGetIdentifier']
  $Identifier = $Task.Config['WinGetNewPackageIdentifier'] ?? $Task.Config['WinGetNewIdentifier'] ?? $ReferenceId
  $Version = $Task.CurrentState.Contains('RealVersion') ? $Task.CurrentState.RealVersion : $Task.CurrentState.Version
  $ReaderGetVersions = $Publication.Reader.PSObject.Methods['GetVersions']
  $Versions = if (-not $Dry -and $null -ne $ReaderGetVersions -and @($ReaderGetVersions.OverloadDefinitions | Where-Object { $_ -match ',' }).Count -gt 0) {
    $Publication.Reader.GetVersions($ReferenceId, @{ AllowUpstreamSync = $true })
  } else {
    $Publication.Reader.GetVersions($ReferenceId)
  }
  $TraceText = if ($Versions -is [Collections.IDictionary] -and $Versions.Contains('Trace') -and $null -ne $Versions['Trace']) {
    Format-WinGetRepositoryReadTrace -Trace $Versions['Trace']
  } else {
    ''
  }
  if ($TraceText) {
    $null = & $Logger "WinGet baseline resolution ($ReferenceId): $TraceText" 'Verbose'
  }
  $TraceSuffix = if ($TraceText) { " ($TraceText)" } else { '' }
  Assert-WinGetPublicationPolicy -Config $Publication.Config
  $PublishedManifest = $null
  $Reference = $null
  if ($Versions.Status -ceq 'Found' -and $Versions.Versions.Count) {
    $ReferenceVersion = $Versions.Versions | Sort-Object { [WinGetVersion]$_ } -Stable | Select-Object -Last 1
    $Baseline = if ($Versions['Snapshot']) {
      $Publication.Reader.ReadManifests($ReferenceId, $ReferenceVersion, $Versions.Snapshot)
    } else {
      $Publication.Reader.ReadManifests($ReferenceId, $ReferenceVersion)
    }
    if ($Baseline.Status -cne 'Found') { throw "The selected baseline '$ReferenceId/$ReferenceVersion' is unavailable." }
    $PublishedManifest = ConvertFrom-WinGetManifestYaml -Content $Baseline.Documents
    $Manifest = Copy-Object $PublishedManifest
    if ($Publication.Config['ExistingPackage'] -and $Publication.Config.ExistingPackage['Action'] -ceq 'UpdatePullRequest') {
      $Reference = Find-WinGetPublicationReference -Publication $Publication -PackageIdentifier $ReferenceId -PublishedVersion $ReferenceVersion -Logger $Logger
    }
  } elseif ($Versions.Status -in 'PackageNotFound', 'MissingLocalRoot' -and $Publication.Config['PendingPackage'] -and $Publication.Config.PendingPackage['Enabled']) {
    $Reference = Find-WinGetPublicationReference -Publication $Publication -PackageIdentifier $ReferenceId -Logger $Logger
    if (!$Reference) { throw "No trusted pending baseline was found for '$ReferenceId'$TraceSuffix." }
  } else {
    throw "No baseline manifests were found for '$ReferenceId' in publication '$($Publication.Id)'$TraceSuffix."
  }
  if ($Reference) {
    if ([WinGetVersion]$Version -lt [WinGetVersion]$Reference.PackageVersion) { throw 'The candidate version sorts below the trusted pending baseline.' }
    $Manifest = Copy-Object $Reference.Manifest
    $Baseline = @{ Provenance = @{ PullRequestNumber = $Reference.PullRequest.number; Revision = $Reference.HeadSha; Identity = $Publication.PullRequest.GetIdentity() } }
  }
  $Options = @{}
  if ($Publication.Config.Contains('ManifestVersion')) { $Options.ManifestVersion = $Publication.Config['ManifestVersion'] }
  $Updated = New-WinGetPublicationManifest -Task $Task -Manifest $Manifest @Options -SkipInstallerAnalysis:$SkipInstallerAnalysis -Logger $Logger
  $Validation = Get-WinGetManifestValidationResult -Manifest $Updated
  if (!$Validation.IsValid) { throw "Manifest validation failed: $($Validation.Errors.Message -join '; ')" }
  $Content = ConvertTo-WinGetManifestYaml -Manifest $Updated
  $ContentHash = Get-WinGetPublicationContentHash -Content $Content
  $Writer = $Publication.Writer.GetIdentity()
  $Target = if ($Publication.Config.Mode -ceq 'PullRequest') { $Publication.PullRequest.GetIdentity() } else { $Writer }
  if ($Writer.ManifestPath -cne $Target.ManifestPath) { throw 'The writer and PR target must use the same manifest root.' }
  $BaseRef = if ($Publication.Config.Mode -ceq 'Commit') { $Publication.Config.Branch } else { $Publication.Config.BaseRef }
  $Receipt = [ordered]@{
    TargetId = $Publication.Id; Mode = $Publication.Config.Mode; PackageIdentifier = $Identifier; PackageVersion = $Version
    Writer = $Writer; Destination = $Target; BaseRef = $BaseRef; ContentHash = $ContentHash
    Baseline = $Baseline.Provenance; Status = 'Planned'; Content = $Content
    SourceVersion = $Task.CurrentState.Version; SnapshotId = $(if ($Task.PSObject.Properties['SnapshotId']) { $Task.SnapshotId })
  }
  $Open = if ($Publication.Config.Mode -ceq 'PullRequest') { Get-WinGetPublicationOpenPullRequests -Publication $Publication -Identifier $Identifier -Logger $Logger } else { @{ SelfPullRequests = @(); BlockingPullRequests = @() } }
  # A trusted reference is intentionally handled by its selected policy, not as
  # an unrelated competing PR from another author.
  $Blocking = @($Open.BlockingPullRequests | Where-Object { !$Reference -or $_.number -ne $Reference.PullRequest.number })
  if ($Blocking.Count) {
    $Receipt.Status = 'BlockedByPullRequest'
    $Receipt.BlockingPullRequests = @($Blocking.number)
    return $Receipt
  }
  $Removal = @{ Deletions = @(); Reason = $null }
  $NeedsRemoval = $PublishedManifest -and $PublishedManifest.PackageVersion -cne $Updated.PackageVersion -and (
    $Publication.Config['RemoveLastVersion'] -or ('RemoveLastVersion' -notin $Publication.Config.Keys -and $ReferenceId -ceq $Identifier -and $PublishedManifest.Installers.Count))
  $Destination = $Publication.Config.Mode -ceq 'Commit' ? $Publication.Writer : $Publication.PullRequest
  $Base = $null
  if ($NeedsRemoval) {
    $Base = $Destination.GetHead($BaseRef)
    $Removal = Get-WinGetPublicationRemoval -Publication $Publication -Identifier $Identifier -ReferenceIdentifier $ReferenceId -ReferenceManifest $PublishedManifest -UpdatedManifest $Updated -Revision $Base.Sha -Logger $Logger
  }
  if ($Reference -and $Reference.RemovedPaths.Count) {
    if (!$Base) { $Base = $Destination.GetHead($BaseRef) }
    $Paths = [string[]]@($Destination.ReadVersionFiles($ReferenceId, $Reference.RemovedPackageVersion, $Base.Sha))
    $Expected = [Collections.Generic.HashSet[string]]::new([string[]]$Reference.RemovedPaths, [StringComparer]::Ordinal)
    if (!$Expected.SetEquals($Paths)) { throw 'The pending reference removal no longer matches the complete published version.' }
    if ($Removal.Deletions.Count) {
      $CurrentRemoval = [Collections.Generic.HashSet[string]]::new([string[]]$Removal.Deletions, [StringComparer]::Ordinal)
      if (!$CurrentRemoval.SetEquals($Paths)) { throw 'The publication policy and pending reference remove different versions; choose one removal before publishing.' }
    }
    $Removal.Deletions = $Paths
    $Removal.Reason = $Removal.Reason ?? 'Preserve the pending reference version removal'
  }
  $Receipt.Deletions = @($Removal.Deletions)
  $Receipt.RemovalReason = $Removal.Reason
  $Receipt.PlanHash = Get-WinGetPublicationPlanHash -ContentHash $ContentHash -Deletions $Receipt.Deletions
  $CloseCandidates = [Collections.Generic.List[object]]::new()
  if (!('CloseOldPullRequests' -in $Publication.Config.Keys) -or $Publication.Config.CloseOldPullRequests) {
    foreach ($Pull in $Open.SelfPullRequests) {
      try {
        if (Test-WinGetPublicationPullRequestEquality -Publication $Publication -PullRequest $Pull -Identifier $Identifier -Version $Version -Content $Content -Deletions $Receipt.Deletions) {
          $Receipt.Status = 'ExistingPullRequest'
          $Receipt.PullRequestNumber = $Pull.number
          $Receipt.PullRequestUrl = $Pull.html_url
          $Receipt.Branch = $Pull.head.ref
          $Receipt.Commit = $Pull.head.sha
          $Receipt.BaseCommit = $Pull.base.sha
          return $Receipt
        }
        $PackagePrefix = (Get-WinGetGitHubPackagePath -PackageIdentifier $Identifier -RootPath $Target.ManifestPath) + '/'
        $PackageFile = '\A' + [regex]::Escape($PackagePrefix) + '[^/]+/' + [regex]::Escape($Identifier) + '(?:\.installer|\.locale\.[A-Za-z0-9-]+)?\.yaml\z'
        $OtherFiles = @($Pull.Files | Where-Object { $_.filename -cnotmatch $PackageFile -or ($_.previous_filename -and $_.previous_filename -cnotmatch $PackageFile) })
        $VersionPrefix = "$PackagePrefix$Version/"
        $SameVersion = @($Pull.Files | Where-Object { $_.filename.StartsWith($VersionPrefix, [StringComparison]::Ordinal) }).Count -gt 0
        $Newer = @($Pull.Files | Where-Object {
            if ($_.filename -cmatch $PackageFile) {
              $Leaf = $_.filename.Substring($PackagePrefix.Length).Split('/')[0]
              [WinGetVersion]$Leaf -gt [WinGetVersion]$Version
            }
          }).Count -gt 0
        if (!$OtherFiles.Count -and !$Newer -and ($SameVersion -or $Removal.Reason)) { $CloseCandidates.Add($Pull) }
      } catch { $null = & $Logger "Failed to compare candidate changes with PR #$($Pull.number): $_. Submission will continue and that PR will remain open." 'Warning' }
    }
  }
  if ($OutputPath) {
    $null = Add-WinGetLocalManifests -PackageIdentifier $Identifier -Manifest $Content -Path $OutputPath
    $Receipt.OutputPath = [IO.Path]::GetFullPath($OutputPath)
  }
  if ($Dry) { return $Receipt }

  $Prior = Get-WinGetPublicationReceipt -Task $Task -Receipt $Receipt

  # Claims are scoped to the actual publication destination, never to the fork or token.
  $KeyParts = @($Target.Kind, $Target.RepositoryId, $Target.ManifestPath, $Identifier)
  if ($Publication.Config.Mode -ceq 'Commit') { $KeyParts += $BaseRef }
  $ClaimKey = ConvertTo-Json -InputObject $KeyParts -Compress
  if ((Get-Command -Name Test-DumplingsCoordinatorRpc -ErrorAction Ignore) -and (Test-DumplingsCoordinatorRpc)) {
    $ClaimResult = Invoke-DumplingsCoordinatorRpc -Method 'core.claim.acquire' -Params @{
      Namespace  = 'winget.submission'
      Key        = $ClaimKey
      Owner      = $Task.Name
      AllowOwner = @()
    }
    if (-not [bool]$ClaimResult['Acquired']) {
      $Owner = [string]$ClaimResult['Owner']
      $Receipt.Status = 'ClaimedByAnotherTask'
      $null = & $Logger "Skipping '$Identifier' for '$($Publication.Id)'; task '$Owner' owns the destination claim." 'Warning'
      return $Receipt
    }
  } else {
    $Storage = Get-Variable DumplingsStorage -Scope Global -ValueOnly -ErrorAction Ignore
    $Claims = if ($Storage -and (Get-Command -Name Get-WinGetSubmissionClaimRegistry -ErrorAction Ignore)) {
      Get-WinGetSubmissionClaimRegistry -Storage $Storage -Create
    } elseif ($Storage) {
      $Storage['__DumplingsWinGetSubmissionClaims']
    } else { $null }
    if ($Claims -is [Collections.Concurrent.ConcurrentDictionary[string, string]]) {
      $Owner = $null
      if (!$Claims.TryAdd($ClaimKey, $Task.Name)) {
        $null = $Claims.TryGetValue($ClaimKey, [ref]$Owner)
        if ($Owner -cne $Task.Name) {
          $Receipt.Status = 'ClaimedByAnotherTask'
          $null = & $Logger "Skipping '$Identifier' for '$($Publication.Id)'; task '$Owner' owns the destination claim." 'Warning'
          return $Receipt
        }
      }
    }
  }

  if (!$Base) { $Base = $Destination.GetHead($BaseRef) }
  if ($Base.Sha -notmatch '\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z') { throw 'The publication base did not return a valid commit.' }
  $Branch = $BaseRef
  if ($Publication.Config.Mode -ceq 'PullRequest') {
    if ($Writer.RepositoryId -cne $Target.RepositoryId) {
      if ([string]::IsNullOrWhiteSpace($Publication.Config['ForkBaseRef'])) { throw 'Fork publication requires ForkBaseRef.' }
      $WriterFastForward = $Publication.Writer.PSObject.Methods['FastForward']
      if ($null -ne $WriterFastForward -and @($WriterFastForward.OverloadDefinitions | Where-Object { ($_ -split ',').Count -ge 4 }).Count -gt 0) {
        $null = $Publication.Writer.FastForward($Publication.Config.ForkBaseRef, $Target, $Base.Sha, $BaseRef)
      } else {
        $null = $Publication.Writer.FastForward($Publication.Config.ForkBaseRef, $Target, $Base.Sha)
      }
      # Keep the pinned target revision used to validate version removals.
    }
    $Branch = "dumplings/$Identifier-$Version-" + $Receipt.PlanHash.Substring(0, 16)
  }
  $Prefix = Get-WinGetGitHubPackagePath -PackageIdentifier $Identifier -PackageVersion $Version -RootPath $Writer.ManifestPath
  $Additions = [ordered]@{}
  $Additions["$Prefix/$Identifier.yaml"] = $Content.Version
  if ($Content.Installer) { $Additions["$Prefix/$Identifier.installer.yaml"] = $Content.Installer }
  foreach ($Locale in $Content.Locale.Keys) { $Additions["$Prefix/$Identifier.locale.$Locale.yaml"] = $Content.Locale[$Locale] }
  $Recoverable = $Prior -and $Prior.Status -cin 'Prepared', 'AwaitingPullRequest', 'Submitted', 'AlreadyPublished'
  $SourceBase = if ($Recoverable -and $Prior['BaseCommit']) { $Prior.BaseCommit } else { $Base.Sha }
  $Changes = @{ Message = "$Identifier version $Version"; Additions = $Additions; Deletions = $Receipt.Deletions; BaseSha = $SourceBase }
  $Recovered = $false
  if ($Recoverable -and $Publication.Config.Mode -ceq 'PullRequest' -and $Prior['Commit']) {
    # A confirmed commit is reusable only if its entire delta still matches
    # this plan, including deletion paths. A branch-name match is insufficient.
    $Head = $Publication.Writer.GetPlanCommit($Prior.Branch, $Changes)
    if ($Head -cne $Prior.Commit) { throw 'The saved publication branch changed; refusing to overwrite it.' }
    $Branch = $Prior.Branch
    $Recovered = $true
  }
  $Policy = if ($PublishedManifest) { $Publication.Config['ExistingPackage'] } else { $Publication.Config['PendingPackage'] }
  $Action = if ($Policy -and $Policy['Action']) { $Policy.Action } elseif (!$PublishedManifest) { 'UpdatePullRequest' } else { 'NewPullRequest' }
  if ($Reference -and $Action -ceq 'UpdatePullRequest') {
    # A bound writer may only amend its own configured repository. Trusted
    # authorship never grants permission to write a different fork.
    $Pull = $Publication.PullRequest.GetPullRequest($Reference.PullRequest.number)
    if ($Pull.state -cne 'open' -or $Pull.head.sha -cne $Reference.HeadSha -or $Pull.head.repo.id -ne $Writer.RepositoryId -or $Pull.base.ref -cne $BaseRef -or
      $Pull.base.repo.id -ne $Target.RepositoryId -or $Pull.base.sha -cne $Reference.PullRequest.base.sha -or $Pull.changed_files -ne $Reference.PullRequest.changed_files) { throw 'The pending PR no longer matches the captured head and configured writer.' }
    if ($Pull.head.ref -ceq $Pull.head.repo.default_branch -or $Pull.head.ref -ceq $BaseRef -or $Pull.head.ref -ceq $Publication.Config['ForkBaseRef'] -or $Pull.head.ref -ceq $Writer['Ref']) { throw 'An in-place pending update cannot write a default or configured base branch.' }
    if ($Identifier -cne $Reference.Manifest.PackageIdentifier) { throw 'In-place pending PR updates cannot change package identity.' }
    $Changes.Deletions = @($Changes.Deletions) + @($Reference.Paths | Where-Object { $_ -cnotin $Additions.Keys })
    $Changes.Deletions = @($Changes.Deletions | Select-Object -Unique)
    $Receipt.Branch = $Pull.head.ref
    $Receipt.BaseCommit = $Reference.HeadSha
    $Receipt.Commit = $Publication.Writer.Commit($Pull.head.ref, $Reference.HeadSha, $Changes)
    $Receipt.PullRequestNumber = $Pull.number
    $Receipt.PullRequestUrl = $Pull.html_url
    $Receipt.Status = 'AwaitingTitle'
    Save-WinGetPublicationReceipt -Task $Task -Receipt $Receipt
    try { $null = $Publication.PullRequest.SetPullRequestTitle($Pull.number, $Changes.Message) }
    catch { throw "Manifest commit '$($Receipt.Commit)' reached PR #$($Pull.number), but its title could not be updated: $_. Retry the title through the selected pending-PR policy." }
    $Receipt.Status = 'UpdatedPullRequest'
    return $Receipt
  }
  $Receipt.Branch = $Branch
  $Receipt.BaseCommit = $Changes.BaseSha
  $Receipt.Status = 'Prepared'
  Save-WinGetPublicationReceipt -Task $Task -Receipt $Receipt
  if (!$Recovered -and $Publication.Config.Mode -ceq 'PullRequest') {
    try {
      if ($Writer.RepositoryId -cne $Target.RepositoryId -and $Publication.Writer.PSObject.Methods['CreateBranchFromTarget']) {
        $Publication.Writer.CreateBranchFromTarget($Branch, $Changes.BaseSha, $Target, $BaseRef)
      } else { $Publication.Writer.CreateBranch($Branch, $Changes.BaseSha) }
    } catch {
      # A branch or commit response can be lost. Recovery must prove the exact
      # file payload and exclude unrelated changes, not merely find the branch.
      if (!$Publication.Writer.PSObject.Methods['GetPlanCommit']) { throw }
      $Head = $Publication.Writer.GetPlanCommit($Branch, $Changes)
      $Recovered = $true
    }
  }
  if (!$Recovered) {
    try { $Head = $Publication.Writer.Commit($Branch, $Changes.BaseSha, $Changes) }
    catch {
      if ($Publication.Config.Mode -ceq 'Commit' -or !$Publication.Writer.PSObject.Methods['GetPlanCommit']) { throw }
      $Head = $Publication.Writer.GetPlanCommit($Branch, $Changes)
    }
  }
  $Receipt.Branch = $Branch
  $Receipt.Commit = $Head
  if ($Head -ceq $Base.Sha) { $Receipt.Status = 'Unchanged'; return $Receipt }
  if ($Publication.Config.Mode -ceq 'Commit') { $Receipt.Status = 'Committed'; return $Receipt }
  if ($Publication.PullRequest.PSObject.Methods['IsPlanApplied']) {
    try {
      if ($Publication.PullRequest.IsPlanApplied($BaseRef, $Changes)) { $Receipt.Status = 'Unchanged'; return $Receipt }
    } catch {
      $null = & $Logger "Failed to compare candidate changes with the current target: $_. Continuing PR submission." 'Warning'
    }
  }

  $Receipt.Status = 'AwaitingPullRequest'
  Save-WinGetPublicationReceipt -Task $Task -Receipt $Receipt
  $Result = Complete-WinGetPublicationPullRequest -Publication $Publication -Receipt $Receipt
  $Closed = [Collections.Generic.HashSet[int]]::new()
  foreach ($Pull in $CloseCandidates) {
    if ($Pull.number -eq $Result.PullRequestNumber -or !$Closed.Add([int]$Pull.number)) { continue }
    try {
      $Current = $Publication.PullRequest.GetPullRequest($Pull.number)
      if ($Current.state -cne 'open') { continue }
      if ($Current.head.sha -cne $Pull.head.sha) { throw 'The PR head changed after comparison.' }
      $null = $Publication.PullRequest.ClosePullRequest($Pull.number)
    } catch { $null = & $Logger "Could not close superseded PR #$($Pull.number): $_" 'Warning' }
  }
  return $Result
}

function Get-WinGetPublicationBinding {
  <#
  .SYNOPSIS
    Capture an immutable publication route for deferred task metadata.
  .PARAMETER Publication
    Bound service. Credentials and local filesystem paths are never persisted.
  .OUTPUTS
    Detached publication identity, writer, destination and base ref.
  #>
  [OutputType([Collections.Specialized.OrderedDictionary])]
  param ([Parameter(Mandatory)]$Publication)
  $Writer = $Publication.Writer.GetIdentity()
  $Target = if ($Publication.Config.Mode -ceq 'PullRequest') { $Publication.PullRequest.GetIdentity() } else { $Writer }
  [ordered]@{
    TargetId = $Publication.Id; Mode = $Publication.Config.Mode
    Writer      = ConvertTo-PublicationReceiptIdentity $Writer
    Destination = ConvertTo-PublicationReceiptIdentity $Target
    BaseRef     = if ($Publication.Config.Mode -ceq 'Commit') { $Publication.Config.Branch } else { $Publication.Config.BaseRef }
  }
}

function Complete-WinGetPublicationPullRequest {
  param ($Publication, [Collections.IDictionary]$Receipt)

  $Writer = $Receipt.Writer
  # Keep the branch on ambiguous PR failures so the next attempt can reconcile it.
  $PullRequest = $Publication.PullRequest.OpenPullRequest(@{
      Title = "$($Receipt.PackageIdentifier) version $($Receipt.PackageVersion)"; Body = "Update $($Receipt.PackageIdentifier) to $($Receipt.PackageVersion)."
      HeadOwner = $Writer.Owner; HeadRepository = $Writer.Repository; HeadBranch = $Receipt.Branch; HeadSha = $Receipt.Commit; BaseRef = $Receipt.BaseRef
    })
  $Receipt.PullRequestNumber = $PullRequest.number
  $Receipt.PullRequestUrl = $PullRequest.html_url
  $Receipt.Status = if ($PullRequest.merged -or $PullRequest.merged_at) { 'AlreadyPublished' } else { 'Submitted' }
  return $Receipt
}

function Get-WinGetPublicationReceiptKey {
  param ([Collections.IDictionary]$Receipt)
  $Identity = ConvertTo-Json -InputObject @($Receipt.Mode, $Receipt.Writer.Kind, $Receipt.Writer.RepositoryId, $Receipt.Writer.ManifestPath, $Receipt.Destination.Kind, $Receipt.Destination.RepositoryId, $Receipt.Destination.ManifestPath, $Receipt.BaseRef, $Receipt.PackageIdentifier, $Receipt.PackageVersion, $Receipt.ContentHash, $Receipt['PlanHash'], $Receipt['SnapshotId']) -Compress
  [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Identity))).ToLowerInvariant()
}

function Get-WinGetPublicationReceipt {
  param ($Task, [Collections.IDictionary]$Receipt)
  if ($Task.Config['StateFormat'] -ne 2 -or !$Task.PSObject.Properties['TaskData']) { return }
  $Data = Get-DumplingsTaskData -Context $Task
  if ($Data['Publications']) { return $Data.Publications[(Get-WinGetPublicationReceiptKey $Receipt)] }
}

function ConvertTo-PublicationReceiptIdentity {
  param ([Collections.IDictionary]$Identity)
  $Saved = [ordered]@{}
  foreach ($Key in 'Kind', 'RepositoryId', 'Owner', 'Repository', 'Ref', 'ManifestPath') {
    if ($Identity.Contains($Key)) { $Saved[$Key] = $Identity[$Key] }
  }
  if ($Saved.Kind -ceq 'Local') {
    # A local path identifies a reader in memory, but must not become a host path
    # in committed task data. Keep an opaque fingerprint alongside file hashes.
    $Saved.RepositoryId = 'sha256:' + [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes([string]$Saved.RepositoryId))).ToLowerInvariant()
  }
  return $Saved
}

function Save-WinGetPublicationReceipt {
  <#
  .SYNOPSIS
    Persist a target-scoped receipt without embedding manifest content or providers.
  .PARAMETER Task
    The owning StateFormat 2 context. Explicit-state views without a data owner do not persist.
  .PARAMETER Receipt
    Detached outcome from Invoke-WinGetManifestPublication.
  #>
  [CmdletBinding()]
  param ([Parameter(Mandatory)]$Task, [Parameter(Mandatory)][Collections.IDictionary]$Receipt)

  if ($Task.Config['StateFormat'] -ne 2 -or !$Task.PSObject.Properties['TaskData'] -or $Receipt.Status -in 'Planned', 'ClaimedByAnotherTask') { return }
  $Preference = Get-Variable DumplingsPreference -Scope Global -ValueOnly -ErrorAction Ignore
  if (!$Preference -or !$Preference['EnableWrite'] -or $Preference['Dry']) { return }
  $Data = Get-DumplingsTaskData -Context $Task
  if (!$Data.Contains('Publications')) { $Data.Publications = [ordered]@{} }
  $Key = Get-WinGetPublicationReceiptKey $Receipt
  $Saved = [ordered]@{}
  foreach ($Name in $Receipt.Keys) { if ($Name -cnotin 'Content', 'OutputPath') { $Saved[$Name] = Copy-Object $Receipt[$Name] } }
  foreach ($Name in 'Writer', 'Destination') { $Saved[$Name] = ConvertTo-PublicationReceiptIdentity $Receipt[$Name] }
  if ($Saved.Baseline -and $Saved.Baseline['Identity']) { $Saved.Baseline.Identity = ConvertTo-PublicationReceiptIdentity $Saved.Baseline.Identity }
  # Keep all historical snapshots, but one confirmed result per route within a
  # snapshot. A forced re-publication can replace its content without creating
  # two competing destinations for the same deferred metadata item.
  if ($Saved['SnapshotId'] -and $Saved.Status -cin 'Submitted', 'AlreadyPublished', 'UpdatedPullRequest', 'ExistingPullRequest', 'Committed', 'Unchanged') {
    foreach ($OldKey in @($Data.Publications.Keys)) {
      $Old = $Data.Publications[$OldKey]
      if ($Old.SnapshotId -ne $Saved.SnapshotId -or $Old.PackageIdentifier -cne $Saved.PackageIdentifier -or $Old.PackageVersion -cne $Saved.PackageVersion) { continue }
      $OldRoute = Copy-Object $Old
      $OldRoute.ContentHash = $Saved.ContentHash
      $OldRoute.PlanHash = $Saved['PlanHash']
      if ((Get-WinGetPublicationReceiptKey $OldRoute) -ceq $Key -and $OldKey -cne $Key) { $Data.Publications.Remove($OldKey) }
    }
  }
  $Data.Publications[$Key] = $Saved
  Save-DumplingsTaskData -Context $Task
}

if (Get-Command -Name Register-DumplingsTaskDeliveryProvider -ErrorAction Ignore) {
  Register-DumplingsTaskDeliveryProvider -Kind 'Publication' -Handlers @{
    InvokePublication = {
      param($Publication, $Task, [bool]$Dry, [string]$OutputPath, [bool]$SkipInstallerAnalysis, $Logger)
      Invoke-WinGetManifestPublication -Publication $Publication -Task $Task -Dry:$Dry -OutputPath $OutputPath -SkipInstallerAnalysis:$SkipInstallerAnalysis -Logger $Logger
    }
    SaveReceipt       = { param($Task, $Receipt) Save-WinGetPublicationReceipt -Task $Task -Receipt $Receipt }
  }
}

Export-ModuleMember -Function Get-WinGetPublicationContentHash, New-WinGetManifestPublicationDefinition, Invoke-WinGetManifestPublication, Save-WinGetPublicationReceipt, Get-WinGetPublicationBinding
