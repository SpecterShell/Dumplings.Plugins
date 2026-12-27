# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

Import-Module (Join-Path $PSScriptRoot 'WinGetPublicationBody.psm1') -Scope Local

$Script:IcePullRequestReceiptStatuses = @('Submitted', 'AlreadyPublished', 'UpdatedPullRequest', 'ExistingPullRequest')

function Select-PublicationIceIdentity {
  param ($Identity)

  if (!$Identity.Kind -or !$Identity.RepositoryId -or $Identity.ManifestPath -isnot [string]) {
    throw 'The Ice publication service did not return a repository identity and manifest root.'
  }
  return [ordered]@{ Kind = [string]$Identity.Kind; RepositoryId = [string]$Identity.RepositoryId; ManifestPath = $Identity.ManifestPath }
}

function Get-WinGetPublicationIceBinding {
  <#
  .SYNOPSIS
    Capture the publication coordinates for an immutable Ice target.
  .PARAMETER Publication
    A bound publication service. Only detached repository identities and refs are returned.
  #>
  [CmdletBinding()]
  [OutputType([Collections.Specialized.OrderedDictionary])]
  param ([Parameter(Mandatory)]$Publication)

  $Binding = Get-WinGetPublicationBinding -Publication $Publication -ErrorAction Stop
  return [ordered]@{
    Mode        = $Binding.Mode
    Writer      = Select-PublicationIceIdentity $Binding.Writer
    Destination = Select-PublicationIceIdentity $Binding.Destination
    BaseRef     = $Binding.BaseRef
  }
}

function Get-PublicationIceBindingKey {
  param ($Binding)

  if ($Binding.Mode -cnotin 'Commit', 'PullRequest' -or !$Binding.BaseRef -or !$Binding.Writer.Kind -or !$Binding.Destination.Kind -or
    !$Binding.Writer.RepositoryId -or !$Binding.Destination.RepositoryId -or $Binding.Writer.ManifestPath -isnot [string] -or
    $Binding.Writer.ManifestPath -cne $Binding.Destination.ManifestPath) { return }
  $Parts = @($Binding.Mode, $Binding.Writer.Kind, [string]$Binding.Writer.RepositoryId, $Binding.Writer.ManifestPath,
    $Binding.Destination.Kind, [string]$Binding.Destination.RepositoryId, $Binding.Destination.ManifestPath, $Binding.BaseRef)
  $Bytes = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Parts -Compress))
  return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Bytes)).ToLowerInvariant()
}

function Get-PublicationIceField {
  param ($Mapping, [string]$Name)

  return , $Mapping.Children[[YamlDotNet.RepresentationModel.YamlScalarNode]::new($Name)]
}

function Get-PublicationIceScalar {
  param ($Mapping, [string]$Name)

  $Field = Get-PublicationIceField $Mapping $Name
  if ($Field -is [YamlDotNet.RepresentationModel.YamlScalarNode]) { return $Field.Value }
}

function Get-PublicationIcePatch {
  param ($Target, $Documents, [Collections.IDictionary]$Values, [string]$Prefix)

  if (-not ('YamlDotNet.RepresentationModel.YamlStream' -as [type])) {
    Import-Module powershell-yaml -ErrorAction Stop
  }
  $Id = $Target.PackageIdentifier
  $Locale = $Target.PackageLocale
  $LocaleValues = [ordered]@{}
  $InstallerValues = [ordered]@{}
  foreach ($Field in $Values.psbase.Keys) {
    $Value = $Values[$Field]
    switch -CaseSensitive ($Field) {
      { $_ -cin 'ReleaseNotes', 'ReleaseNotesUrl' } {
        if ($Value -isnot [string] -or [string]::IsNullOrWhiteSpace($Value)) { return @{ Status = 'Conflict' } }
        if ($Field -ceq 'ReleaseNotesUrl') {
          $Uri = $null
          if (![uri]::TryCreate($Value, 'Absolute', [ref]$Uri) -or $Uri.Scheme -notin 'http', 'https' -or !$Uri.Host -or $Uri.UserInfo) {
            return @{ Status = 'Conflict' }
          }
        }
        $LocaleValues[$Field] = $Value.ReplaceLineEndings("`n")
      }
      ReleaseTime {
        $Date = [datetimeoffset]::MinValue
        $Culture = [Globalization.CultureInfo]::InvariantCulture
        $InstallerValues.ReleaseDate = if ($Value -is [DateOnly]) { $Value.ToString('yyyy-MM-dd', $Culture) }
        elseif ($Value -is [datetime] -or $Value -is [datetimeoffset]) { $Value.ToUniversalTime().ToString('yyyy-MM-dd', $Culture) }
        elseif ($Value -is [string] -and [datetimeoffset]::TryParse($Value, $Culture, 'AssumeUniversal', [ref]$Date)) { $Date.UtcDateTime.ToString('yyyy-MM-dd', $Culture) }
        if (!$InstallerValues.ReleaseDate) { return @{ Status = 'Conflict' } }
      }
      default { return @{ Status = 'Conflict' } }
    }
  }
  $Checks = @(@{ Content = $Documents.Version; Types = @('version'); Values = @{} })
  if ($LocaleValues.Count) {
    $Checks += @{ Content = ($Documents.Locale)?[$Locale]; Types = @('locale', 'defaultLocale'); Locale = $Locale; File = "$Id.locale.$Locale.yaml"; Values = $LocaleValues }
  }
  if ($InstallerValues.Count) {
    $Checks += @{ Content = $Documents.Installer; Types = @('installer'); File = "$Id.installer.yaml"; Values = $InstallerValues }
  }
  $Additions = [ordered]@{}
  foreach ($Check in $Checks) {
    if ($Check.Content -isnot [string] -or !$Check.Content) { return @{ Status = 'Conflict' } }
    $Body = if ($Check.Content.Length -gt 0 -and $Check.Content[0] -eq [char]0xFEFF) { $Check.Content.Substring(1) } else { $Check.Content }
    $Stream = [YamlDotNet.RepresentationModel.YamlStream]::new()
    $Reader = [IO.StringReader]::new($Body)
    try { $Stream.Load($Reader) }
    catch [YamlDotNet.Core.YamlException] { return @{ Status = 'Conflict' } }
    finally { $Reader.Dispose() }
    if ($Stream.Documents.Count -ne 1 -or $Stream.Documents[0].RootNode -isnot [YamlDotNet.RepresentationModel.YamlMappingNode]) {
      return @{ Status = 'Conflict' }
    }
    $Root = $Stream.Documents[0].RootNode
    if (-not (Test-WinGetManifestYamlMapping -Mapping $Root)) { return @{ Status = 'Conflict' } }
    $Type = Get-PublicationIceScalar $Root ManifestType
    if ($Type -cnotin $Check.Types -or (Get-PublicationIceScalar $Root PackageIdentifier) -cne $Id -or
      (Get-PublicationIceScalar $Root PackageVersion) -cne $Target.PackageVersion -or
      ($Check.Locale -and (Get-PublicationIceScalar $Root PackageLocale) -cne $Locale)) { return @{ Status = 'Conflict' } }

    $Version = Get-PublicationIceScalar $Root ManifestVersion
    if ($Version -notmatch '\A\d+\.\d+\.\d+\z') { return @{ Status = 'Conflict' } }
    $Schema = try { Get-WinGetManifestSchema -ManifestType $Type -ManifestVersion $Version -ErrorAction Stop } catch { $null }
    if ($null -eq $Schema) { return @{ Status = 'Conflict' } }

    $InstallersNode = $null
    if ($Type -ceq 'installer') {
      $InstallersNode = Get-PublicationIceField $Root Installers
      if ($InstallersNode -isnot [YamlDotNet.RepresentationModel.YamlSequenceNode] -or !$InstallersNode.Children.Count) { return @{ Status = 'Conflict' } }
      foreach ($Installer in $InstallersNode.Children) {
        if ($Installer -isnot [YamlDotNet.RepresentationModel.YamlMappingNode] -or -not (Test-WinGetManifestYamlMapping -Mapping $Installer)) { return @{ Status = 'Conflict' } }
      }
    }

    $Missing = [ordered]@{}
    foreach ($Field in $Check.Values.psbase.Keys) {
      $Desired = $Check.Values[$Field]
      $Existing = Get-PublicationIceField $Root $Field
      if ($null -ne $Existing) {
        if ($Existing -isnot [YamlDotNet.RepresentationModel.YamlScalarNode] -or ([string]$Existing.Value).ReplaceLineEndings("`n") -cne $Desired) {
          return @{ Status = 'Conflict' }
        }
        continue
      }
      if ($Field -ceq 'ReleaseDate') {
        $Undated = $Different = $false
        foreach ($Installer in $InstallersNode.Children) {
          $Date = Get-PublicationIceField $Installer ReleaseDate
          if ($null -eq $Date) { $Undated = $true }
          elseif ($Date -isnot [YamlDotNet.RepresentationModel.YamlScalarNode] -or $Date.Value -cne $Desired) { $Different = $true }
        }
        # A new root default fills only installers that have no explicit date.
        if (!$Undated) {
          if ($Different) { return @{ Status = 'Conflict' } }
          continue
        }
      }
      $Missing[$Field] = $Desired
    }
    if (!$Missing.Count) { continue }

    foreach ($Field in $Missing.psbase.Keys) {
      if (!$Schema.properties.Contains($Field) -or !(Test-YamlObject -InputObject $Missing[$Field] -Schema $Schema.properties[$Field])) {
        return @{ Status = 'Conflict' }
      }
    }

    # Splice validated keys in schema order so comments, quoting, BOM, and unrelated bytes survive.
    $NewContent = Add-WinGetManifestTopLevelField -Content $Check.Content -Schema $Schema -Fields $Missing
    if ($null -eq $NewContent) { return @{ Status = 'Conflict' } }
    $Additions["$Prefix/$($Check.File)"] = $NewContent
  }
  return @{ Status = ($Additions.Count ? 'Changed' : 'Delivered'); Additions = $Additions }
}

function Test-PublicationIcePullRequest {
  param ($Pull, $Binding, [string]$Branch)

  return ($Pull -and $Pull.base.ref -ceq $Binding.BaseRef -and $Pull.head.ref -ceq $Branch -and
    [string]$Pull.base.repo.id -ceq [string]$Binding.Destination.RepositoryId -and
    [string]$Pull.head.repo.id -ceq [string]$Binding.Writer.RepositoryId)
}

function Invoke-PublicationIceTarget {
  param ($Context, $Publication, $Receipt, $Target, $State, [Collections.IDictionary]$Values)

  $Id = $Target.PackageIdentifier
  $Version = $Target.PackageVersion
  $Writer = $Publication.Writer
  $Pulls = $Publication.PullRequest
  $BaseRef = $Receipt.BaseRef
  try {
    $Prefix = Get-WinGetGitHubPackagePath -PackageIdentifier $Id -PackageVersion $Version -RootPath $Receipt.Writer.ManifestPath
    $null = Get-WinGetGitHubPackagePath -PackageIdentifier $Id -PackageVersion $Version -ManifestType locale -Locale $Target.PackageLocale
  } catch [System.Management.Automation.ParameterBindingException] { return 'Conflict' }
  $Open = $null
  $OpenWriterSha = $null
  if ($Receipt.Mode -ceq 'PullRequest' -and ($State.Followup -or $Receipt.Status -cin $Script:IcePullRequestReceiptStatuses)) {
    $Reference = $State.Followup ?? $Receipt
    if ([int]$Reference.PullRequestNumber -le 0 -or !$Reference.Branch) { return 'Conflict' }
    $Pull = $Pulls.GetPullRequest([int]$Reference.PullRequestNumber)
    if ($Pull.number -ne $Reference.PullRequestNumber -or !(Test-PublicationIcePullRequest -Pull $Pull -Binding $Receipt -Branch $Reference.Branch)) { return 'Conflict' }
    if ($Pull.state -ceq 'open') {
      # Never edit a default branch or a PR that no longer contains this version.
      if ($Pull.head.ref -ceq $BaseRef -or $Pull.head.ref -ceq $Publication.Config.ForkBaseRef) { return 'Conflict' }
      $Leaf = '\A' + [regex]::Escape("$Prefix/$Id") + '(?:\.installer|\.locale\.[^/]+)?\.yaml\z'
      $WriterIdentity = if ($Writer.PSObject.Methods['GetIdentity']) { $Writer.GetIdentity() } else { $null }
      $UseWriterBranchIce = (
        $null -ne $WriterIdentity -and
        -not [string]::IsNullOrWhiteSpace([string]$WriterIdentity['Owner']) -and
        $Writer.PSObject.Methods['GetHead'] -and
        $Pulls.PSObject.Methods['CompareBranchFiles']
      )
      if ($UseWriterBranchIce) {
        $BranchHead = $Writer.GetHead([string]$Pull.head.ref)
        $BranchSha = if ($null -ne $BranchHead) { [string]$BranchHead.Sha } else { '' }
        if ($BranchSha -notmatch '\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z') { return 'Conflict' }
        $Compare = $Pulls.CompareBranchFiles($BaseRef, [string]$WriterIdentity.Owner, [string]$Pull.head.ref)
        if ($null -eq $Compare -or [string]$Compare['HeadSha'] -cne $BranchSha) { return 'Conflict' }
        if (!@($Compare['Files'] | Where-Object { $_.status -cin 'added', 'modified', 'renamed' -and $_.filename -cmatch $Leaf }).Count) { return 'Conflict' }
        $OpenWriterSha = $BranchSha
      } else {
        if (!@($Pulls.GetPullRequestFiles([int]$Pull.number) | Where-Object { $_.status -cin 'added', 'modified', 'renamed' -and $_.filename -cmatch $Leaf }).Count) { return 'Conflict' }
      }
      $Open = $Pull
    } elseif ($Pull.state -cne 'closed' -or (!$Pull.merged -and !$Pull.merged_at)) { return 'Conflict' }
  }

  $Reader = if ($Open -or $Receipt.Mode -ceq 'Commit') { $Writer } else { $Pulls }
  $Sha = if ($Open) { if ($OpenWriterSha) { $OpenWriterSha } else { $Open.head.sha } } else { $Reader.GetHead($BaseRef).Sha }
  if ($Sha -notmatch '\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z') { throw 'The historical Ice target did not return a valid commit.' }
  $Read = $Reader.ReadManifestsAt($Id, $Version, $Sha)
  if ($Read.Status -cne 'Found') { return 'Conflict' }
  $Patch = Get-PublicationIcePatch -Target $Target -Documents $Read.Documents -Values $Values -Prefix $Prefix
  if ($Patch.Status -cne 'Changed') { return $Patch.Status }
  $Title = "Update: $Id version $Version (deferred metadata)"
  $Changes = @{ Message = $Title; Additions = $Patch.Additions; Deletions = @(); BaseSha = $Sha }
  if ($Open) {
    $Current = $Pulls.GetPullRequest([int]$Open.number)
    if ($Current.number -ne $Open.number -or $Current.state -cne 'open' -or
      !(Test-PublicationIcePullRequest -Pull $Current -Binding $Receipt -Branch $Open.head.ref)) { throw 'The original Ice PR changed during inspection; retry from its current head.' }
    if ($OpenWriterSha) {
      $CurrentBranchHead = $Writer.GetHead([string]$Open.head.ref)
      if ($null -eq $CurrentBranchHead -or [string]$CurrentBranchHead.Sha -cne $Sha) {
        throw 'The original Ice PR branch changed during inspection; retry from its current head.'
      }
    } elseif ($Current.head.sha -cne $Sha) {
      throw 'The original Ice PR changed during inspection; retry from its current head.'
    }
    $null = $Writer.Commit($Open.head.ref, $Sha, $Changes)
  } elseif ($Receipt.Mode -ceq 'Commit') {
    $null = $Writer.Commit($BaseRef, $Sha, $Changes)
  } else {
    $Result = Submit-PublicationIceFollowup -Context $Context -Publication $Publication -Receipt $Receipt -Target $Target -State $State -Values $Values -Prefix $Prefix -Changes $Changes
    if ($Result -cne 'Delivered') { return $Result }
  }
  return 'Delivered'
}

function Submit-PublicationIceFollowup {
  param ($Context, $Publication, $Receipt, $Target, $State, $Values, [string]$Prefix, $Changes)

  $Writer = $Publication.Writer
  $Pulls = $Publication.PullRequest
  $Identity = $Writer.GetIdentity()
  $IceLogger = if (Get-Command -Name 'New-DumplingsTaskLogger' -CommandType Function, Alias -ErrorAction Ignore) {
    New-DumplingsTaskLogger -Context $Context
  } else {
    { param($Msg, $Lvl) if ($Lvl -ceq 'Warning') { Write-Warning $Msg } else { Write-Verbose "[$Lvl] $Msg" } }
  }
  $AttemptBody = $null
  $VerbatimSavedBody = $false
  if ($State.Attempt) {
    # Resume a lost branch/commit/PR response from the original base, not a new topic branch.
    $Read = $Pulls.ReadManifestsAt($Target.PackageIdentifier, $Target.PackageVersion, $State.Attempt.BaseSha)
    if ($Read.Status -cne 'Found') { return 'Conflict' }
    $Original = Get-PublicationIcePatch -Target $Target -Documents $Read.Documents -Values $Values -Prefix $Prefix
    if ($Original.Status -cne 'Changed' -or !(Test-ObjectValueEqual $Original.Additions $Changes.Additions)) { return 'Conflict' }
    $Changes.BaseSha = $State.Attempt.BaseSha
    if ($State.Attempt -is [Collections.IDictionary] -and ([Collections.IDictionary]$State.Attempt).Contains('BodyBase64') -and $null -ne $State.Attempt['BodyBase64']) {
      $AttemptBody = ConvertFrom-WinGetPublicationBodyBase64 -BodyBase64 ([string]$State.Attempt['BodyBase64'])
      $VerbatimSavedBody = $true
    } elseif ($State.Attempt -is [Collections.IDictionary] -and ([Collections.IDictionary]$State.Attempt).Contains('Body') -and $null -ne $State.Attempt['Body']) {
      $AttemptBody = [string]$State.Attempt['Body']
      $VerbatimSavedBody = $true
    } else {
      # Hook-free deterministic fallback for legacy attempts persisted before Attempt.BodyBase64 existed.
      # Persist BodyBase64 BEFORE OpenPullRequest so subsequent retries replay the exact fallback verbatim.
      $AttemptBody = Get-WinGetPublicationPullRequestBody -Publication $Publication -Writer $Identity -Task $Context -Receipt $Receipt -Kind 'IceMetadata' -ActionShape 'IceMetadata' -Identifier $Target.PackageIdentifier -Version $Target.PackageVersion -SourceVersion ([string]$Receipt.SourceVersion) -Title $Changes.Message -SkipHooks -Logger $IceLogger
      if ($State.Attempt -is [Collections.IDictionary]) {
        $State.Attempt['BodyBase64'] = ConvertTo-WinGetPublicationBodyBase64 -Body $AttemptBody
        Save-DumplingsTaskData -Context $Context -ErrorAction Stop
      }
      $VerbatimSavedBody = $true
    }
  } else {
    $AttemptBody = Get-WinGetPublicationPullRequestBody -Publication $Publication -Writer $Identity -Task $Context -Receipt $Receipt -Kind 'IceMetadata' -ActionShape 'IceMetadata' -Identifier $Target.PackageIdentifier -Version $Target.PackageVersion -SourceVersion ([string]$Receipt.SourceVersion) -Title $Changes.Message -Logger $IceLogger
    $State.Attempt = [ordered]@{ BaseSha = $Changes.BaseSha; Fields = @($Values.psbase.Keys); BodyBase64 = (ConvertTo-WinGetPublicationBodyBase64 -Body $AttemptBody) }
    Save-DumplingsTaskData -Context $Context -ErrorAction Stop
    $VerbatimSavedBody = $true
  }

  $Bytes = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject @($Receipt.BaseRef, $Changes.BaseSha, $Changes.Additions) -Depth 5 -Compress))
  $Branch = 'dumplings-ice/' + [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Bytes)).ToLowerInvariant()
  $Head = $Changes.BaseSha
  try {
    # A fork may not have the pinned upstream object. Let the writer use its
    # verified Git transport without advancing or writing the fork base branch.
    if ($Receipt.Writer.RepositoryId -cne $Receipt.Destination.RepositoryId -and $Writer.PSObject.Methods['CreateBranchFromTarget']) {
      $null = $Writer.CreateBranchFromTarget($Branch, $Changes.BaseSha, $Pulls.GetIdentity(), $Receipt.BaseRef)
    } else {
      $null = $Writer.CreateBranch($Branch, $Changes.BaseSha)
    }
  } catch {
    $Failure = $_
    try { $Head = $Writer.GetHead($Branch).Sha } catch { throw $Failure }
    if (!$Head) { throw $Failure }
  }
  if ($Head -ceq $Changes.BaseSha) {
    try { $Head = $Writer.Commit($Branch, $Head, $Changes) }
    catch { $Head = $Writer.GetPlanCommit($Branch, $Changes) }
  } else { $Head = $Writer.GetPlanCommit($Branch, $Changes) }
  if (!$Head -or $Head -ceq $Changes.BaseSha) { throw 'The Ice metadata branch does not contain a verified commit.' }

  $Latest = $Pulls.GetHead($Receipt.BaseRef).Sha
  if ($Latest -cne $Changes.BaseSha) {
    $Read = $Pulls.ReadManifestsAt($Target.PackageIdentifier, $Target.PackageVersion, $Latest)
    if ($Read.Status -cne 'Found') { return 'Conflict' }
    $Current = Get-PublicationIcePatch -Target $Target -Documents $Read.Documents -Values $Values -Prefix $Prefix
    if ($Current.Status -ceq 'Delivered') { return 'Delivered' }
    if ($Current.Status -cne 'Changed' -or !(Test-ObjectValueEqual $Current.Additions $Changes.Additions)) { return 'Conflict' }
  }
  Assert-WinGetPublicationPullRequestBodyLength -Body $AttemptBody -Publication $Publication -VerbatimSaved:$VerbatimSavedBody
  $Pull = $Pulls.OpenPullRequest(@{
      Title = $Changes.Message; Body = $AttemptBody
      HeadOwner = $Identity.Owner; HeadRepository = $Identity.Repository; HeadBranch = $Branch; HeadSha = $Head; BaseRef = $Receipt.BaseRef
    })
  if ([int]$Pull.number -le 0) { throw 'The metadata PR was not confirmed.' }
  $State.Followup = [ordered]@{ PullRequestNumber = [int]$Pull.number; Branch = $Branch }
  return 'Delivered'
}

function Submit-DumplingsPublicationIceMetadata {
  <#
  .SYNOPSIS
    Deliver optional release fields to the exact snapshot's original publication targets.
  .PARAMETER Context
    Package task context owning Data.yaml and its currently bound publication services.
  .PARAMETER Item
    Saved Ice queue item with immutable target bindings and its originating snapshot ID.
  .PARAMETER Values
    Recovered release notes, notes URL, or release time. Existing different values are preserved.
  .OUTPUTS
    Delivered, Pending, Conflict, or DryRun. The item records independent target and field outcomes.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'Ice delivery command contract.')]
  [CmdletBinding()]
  [OutputType([string])]
  param ([Parameter(Mandatory)]$Context, [Parameter(Mandatory)][Collections.IDictionary]$Item, [Parameter(Mandatory)][Collections.IDictionary]$Values)

  $Preference = Get-Variable -Name DumplingsPreference -Scope Global -ValueOnly -ErrorAction Ignore
  $ContextDry = if ($Context -is [Collections.IDictionary]) { $Context['Dry'] } else { ($Context.PSObject.Properties['Dry'])?.Value }
  if (${Preference}?['Dry'] -or $ContextDry) { return 'DryRun' }
  if (!$Values.Count -or !${Preference}?['EnableWrite']) { return 'Pending' }
  $Target = $Item.Target
  if ($Target -isnot [Collections.IDictionary] -or $Item.SnapshotId -le 0 -or $Target.PublicationBindings -isnot [Collections.IList]) { return 'Conflict' }
  if (!$Target.PublicationBindings.Count) { return 'Delivered' }
  foreach ($Name in 'PackageIdentifier', 'PackageVersion', 'SourceVersion', 'PackageLocale') {
    if ($Target[$Name] -isnot [string] -or [string]::IsNullOrWhiteSpace($Target[$Name])) { return 'Conflict' }
  }
  if ($Target.PackageVersion -cne $Target.PackageVersion.Trim() -or $Target.PackageVersion.EndsWith('.')) { return 'Conflict' }

  $Services = if ($Context -is [Collections.IDictionary]) { $Context['Services'] } else { ($Context.PSObject.Properties['Services'])?.Value }
  $AllPublications = [Collections.Generic.List[object]]::new()
  $BoundList = $null
  if ($Services -is [Collections.Generic.IReadOnlyDictionary[string, object]]) {
    $null = $Services.TryGetValue('publish', [ref]$BoundList)
  } elseif ($Services -is [Collections.IDictionary] -and ([Collections.IDictionary]$Services).Contains('publish')) {
    $BoundList = $Services['publish']
  }
  foreach ($PubItem in @($BoundList)) {
    if ($null -ne $PubItem) { $AllPublications.Add($PubItem) }
  }
  $Available = @{}
  $Unresolved = $false
  foreach ($Publication in $AllPublications) {
    try {
      $Key = Get-PublicationIceBindingKey (Get-WinGetPublicationIceBinding -Publication $Publication)
      # Two indistinguishable active bindings do not prove which service should receive the write.
      if ($Available.ContainsKey($Key)) { $Available[$Key] = $null } else { $Available[$Key] = $Publication }
    } catch {
      $Unresolved = $true
      Write-DumplingsTaskWarning -Context $Context -Message 'Could not resolve an Ice publication binding' -ErrorRecord $_
    }
  }
  $Data = Get-DumplingsTaskData -Context $Context -ErrorAction Stop
  if (!$Item.PublicationDelivery) { $Item.PublicationDelivery = [ordered]@{} }
  $Pending = $Conflict = $false
  foreach ($Binding in $Target.PublicationBindings) {
    $Key = Get-PublicationIceBindingKey $Binding
    if (!$Key) { $Conflict = $true; continue }
    $State = $Item.PublicationDelivery[$Key]
    if (!$State) {
      $State = [ordered]@{ Status = 'Pending'; DeliveredFields = @() }
      $Item.PublicationDelivery[$Key] = $State
    }
    $Outstanding = [ordered]@{}
    $Fields = $State.Attempt ? $State.Attempt.Fields : $Values.psbase.Keys
    foreach ($Field in $Fields) {
      if ($Field -cnotin $State.DeliveredFields -and $Field -cin $Values.psbase.Keys) { $Outstanding[$Field] = $Values[$Field] }
    }
    if (!$Outstanding.Count) { continue }
    if ($State.Status -ceq 'Conflict') { $Conflict = $true; continue }

    $Publication = $Available[$Key]
    if (!$Publication) {
      if ($Unresolved -and !$Available.ContainsKey($Key)) { $Pending = $true; continue }
      $State.Status = 'Conflict'; $Conflict = $true; continue
    }
    $SnapshotId = $State.ReceiptSnapshotId ?? $Item.PublicationSnapshotId ?? $Item.SnapshotId
    $Receipts = @(foreach ($Receipt in $Data.Publications.psbase.Values) {
        if ($Receipt.SnapshotId -eq $SnapshotId -and $Receipt.PackageIdentifier -ceq $Target.PackageIdentifier -and
          $Receipt.PackageVersion -ceq $Target.PackageVersion -and $Receipt.SourceVersion -ceq $Target.SourceVersion -and
          (Get-PublicationIceBindingKey $Receipt) -ceq $Key) { $Receipt }
      })
    $Confirmed = @($Receipts | Where-Object {
        if ($_.Mode -ceq 'Commit') { $_.Status -cin 'Committed', 'Unchanged' }
        else { $_.Status -ceq 'Unchanged' -or $_.Status -cin $Script:IcePullRequestReceiptStatuses }
      })
    if ($Confirmed.Count -gt 1) { $State.Status = 'Conflict'; $Conflict = $true; continue }
    # A forced submission can stage a replacement before pruning the old
    # receipt. Wait for confirmation instead of editing the PR being replaced.
    if ($Confirmed.Count -ne 1 -or $Receipts.Count -ne 1) {
      $State.Status = 'Pending'; $Pending = $true; continue
    }
    $Receipt = $Confirmed[0]
    $State.ReceiptSnapshotId = $SnapshotId
    try { $State.Status = Invoke-PublicationIceTarget -Context $Context -Publication $Publication -Receipt $Receipt -Target $Target -State $State -Values $Outstanding }
    catch {
      $Ex = $_.Exception
      $IsPermanentManifestError = $false
      while ($null -ne $Ex) {
        if ($Ex -is [System.IO.InvalidDataException] -or $Ex -is [YamlDotNet.Core.YamlException]) {
          $IsPermanentManifestError = $true
          break
        }
        $Ex = $Ex.InnerException
      }
      if ($IsPermanentManifestError) {
        $State.Status = 'Conflict'
        Write-DumplingsTaskWarning -Context $Context -Message "Deferred metadata for $($Target.PackageVersion) encountered invalid manifest data at its saved publication target" -ErrorRecord $_
      } else {
        $State.Status = 'Pending'
        Write-DumplingsTaskWarning -Context $Context -Message "Deferred metadata for $($Target.PackageVersion) will be retried at its saved publication target" -ErrorRecord $_
      }
    }
    switch -CaseSensitive ($State.Status) {
      Delivered {
        $State.DeliveredFields = @($State.DeliveredFields) + @($Outstanding.psbase.Keys)
        $null = $State.Remove('Attempt')
        if (@($Values.psbase.Keys | Where-Object { $_ -cnotin $State.DeliveredFields }).Count) { $State.Status = 'Pending'; $Pending = $true }
      }
      Conflict { $Conflict = $true }
      default { $Pending = $true }
    }
  }
  if ($Pending) { return 'Pending' }
  if ($Conflict) { return 'Conflict' }
  return 'Delivered'
}

if (Get-Command -Name Register-DumplingsTaskDeliveryProvider -CommandType Function, Alias -ErrorAction Ignore) {
  Register-DumplingsTaskDeliveryProvider -Kind 'Publication' -Handlers @{
    GetIceBinding     = { param($Publication) WinGetPublicationIce\Get-WinGetPublicationIceBinding -Publication $Publication -ErrorAction Stop }
    SubmitIceMetadata = { param($Context, $Item, $Values) WinGetPublicationIce\Submit-DumplingsPublicationIceMetadata -Context $Context -Item $Item -Values $Values -ErrorAction Stop }
  }
}

Export-ModuleMember -Function Get-WinGetPublicationIceBinding, Submit-DumplingsPublicationIceMetadata
