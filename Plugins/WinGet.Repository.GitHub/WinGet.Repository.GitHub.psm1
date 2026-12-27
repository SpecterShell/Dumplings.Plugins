#Requires -Version 7.6
# SPDX-License-Identifier: Apache-2.0

[NoRunspaceAffinity()]
class WinGetGitHubRepositoryClient : IDisposable {
  hidden [string]$Owner
  hidden [string]$Repository
  hidden [string]$Ref
  hidden [string]$ManifestPath
  hidden [bool]$SyncUpstream = $false
  hidden [bool]$ForceSyncUpstream = $false
  hidden [string]$Endpoint
  hidden [long]$RepositoryId
  hidden [bool]$MetadataLoaded = $false
  hidden [bool]$IsFork = $false
  hidden [object]$ForkParent = $null
  hidden [guid]$SnapshotOwner = [guid]::NewGuid()
  hidden [object]$Credential
  hidden [Collections.Concurrent.ConcurrentDictionary[string, object]]$SyncAttempts

  WinGetGitHubRepositoryClient([Collections.IDictionary]$Config, [object]$TokenProvider, [Collections.Concurrent.ConcurrentDictionary[string, object]]$SyncAttempts) {
    foreach ($Key in $Config.get_Keys()) {
      if ($Key -cnotin 'Owner', 'Repository', 'Ref', 'ManifestPath', 'SyncUpstream', 'ForceSyncUpstream') { throw "Unknown GitHub repository setting '$Key'." }
    }
    $ConfiguredOwner = $Config['Owner']
    $ConfiguredRepository = $Config['Repository']
    if ($ConfiguredOwner -isnot [string] -or $ConfiguredOwner -cnotmatch '\A[A-Za-z0-9]+(?:-[A-Za-z0-9]+)*\z' -or
      $ConfiguredRepository -isnot [string] -or $ConfiguredRepository -cnotmatch '\A[A-Za-z0-9_.-]+\z' -or $ConfiguredRepository -in '.', '..') {
      throw 'GitHub repository Owner and Repository must be explicitly configured names.'
    }
    $this.Ref = $Config['Ref']
    if ($Config.Contains('Ref')) { $this.AssertRef($this.Ref) }
    if ($Config.Contains('SyncUpstream')) {
      $ConfiguredSync = $Config['SyncUpstream']
      if ($ConfiguredSync -isnot [bool]) { throw 'GitHub repository SyncUpstream must be a Boolean.' }
      $this.SyncUpstream = $ConfiguredSync
    }
    if ($Config.Contains('ForceSyncUpstream')) {
      $ConfiguredForceSync = $Config['ForceSyncUpstream']
      if ($ConfiguredForceSync -isnot [bool]) { throw 'GitHub repository ForceSyncUpstream must be a Boolean.' }
      $this.ForceSyncUpstream = $ConfiguredForceSync
    }
    if ($this.ForceSyncUpstream -and -not $this.SyncUpstream) {
      throw 'GitHub repository ForceSyncUpstream requires SyncUpstream: true.'
    }
    if ($this.SyncUpstream) {
      if ([string]::IsNullOrWhiteSpace($this.Ref) -or $this.Ref -imatch '\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z' -or $this.Ref -ilike 'refs/*') {
        throw 'GitHub repository SyncUpstream requires an explicit unqualified branch Ref.'
      }
    }
    $Root = $Config['ManifestPath']
    if ($Root -isnot [string]) { throw 'A GitHub repository requires ManifestPath, which may be empty.' }
    if ($Root -ceq '.') { $Root = '' }
    if ($Root) { $this.AssertPath($Root) }
    if ($null -eq $TokenProvider -or !$TokenProvider.PSObject.Methods['GetToken']) { throw 'A GitHub repository requires a credential.token service.' }
    $this.Owner = $ConfiguredOwner
    $this.Repository = $ConfiguredRepository
    $this.ManifestPath = $Root
    $this.Endpoint = "https://api.github.com/repos/$ConfiguredOwner/$ConfiguredRepository"
    $this.Credential = $TokenProvider
    $this.SyncAttempts = $SyncAttempts
  }

  hidden [void] AssertPath([string]$Path) {
    if (!$Path -or $Path -match '\A/|//|[\\<>:"|?*\p{Cc}]|(?:\A|/)(?:\.{1,2}|[^/]*[. ])(?:/|\z)|/\z') {
      throw 'Expected a repository-relative path without traversal segments.'
    }
  }

  hidden [void] AssertRef([string]$Reference) {
    if (!$Reference -or $Reference -match '[\s\p{Cc}~^:?*\[\\]|\.\.|@\{|\A[-/.@]|//|[./]\z|(?:\A|/)\.|\.lock(?:/|\z)') {
      throw 'Expected a Git revision or branch name without ref expressions.'
    }
  }

  hidden [void] AssertSha([string]$Sha) {
    if ($Sha -cnotmatch '\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z') { throw 'Expected a full Git object SHA.' }
  }

  hidden [securestring] GetToken() {
    if (!$this.Credential) { throw [ObjectDisposedException]::new('GitHub WinGet repository') }
    $Token = $this.Credential.GetToken()
    # Never allow an empty provider result to select ambient credentials.
    if ($Token -isnot [securestring] -or !$Token.Length) {
      if ($Token -is [securestring]) { $Token.Dispose() }
      throw 'The bound GitHub credential does not supply a token.'
    }
    return $Token
  }

  hidden [object] RequestWithToken([string]$Uri, [string]$Method, [object]$Body, [int]$Retries, [securestring]$Token) {
    if (!$this.Credential) { throw [ObjectDisposedException]::new('GitHub WinGet repository') }
    if ($Token -isnot [securestring] -or !$Token.Length) {
      throw 'An explicit GitHub credential must supply a nonempty SecureString token.'
    }
    $TokenCopy = $Token.Copy()
    try {
      $Arguments = @{ Uri = $Uri; Method = $Method; Token = $TokenCopy; ErrorAction = 'Stop' }
      if ($null -ne $Body) { $Arguments.Body = $Body }
      if ($Retries -ge 0) { $Arguments.MaximumRetryCount = $Retries }
      return (Invoke-GitHubApi @Arguments)
    } finally {
      $TokenCopy.Dispose()
    }
  }

  hidden [object] Request([string]$Uri, [string]$Method, [object]$Body, [int]$Retries) {
    $Token = $this.GetToken()
    try {
      return $this.RequestWithToken($Uri, $Method, $Body, $Retries, $Token)
    } finally {
      $Token.Dispose()
    }
  }

  hidden [object] ReadRepositoryMetadata() {
    $Metadata = $this.Request($this.Endpoint, 'Get', $null, -1)
    if ([long]$Metadata.id -le 0 -or $Metadata.full_name -ine "$($this.Owner)/$($this.Repository)" -or
      ($this.RepositoryId -and $Metadata.id -ne $this.RepositoryId)) {
      throw 'GitHub did not resolve the configured repository identity.'
    }
    $this.RepositoryId = $Metadata.id
    $this.MetadataLoaded = $true
    $ForkVal = [WinGetGitHubRepositoryClient]::GetErrorField($Metadata, 'fork')
    $this.IsFork = ($ForkVal -is [bool] -and [bool]$ForkVal)
    $this.ForkParent = [WinGetGitHubRepositoryClient]::GetErrorField($Metadata, 'parent')
    return $Metadata
  }

  [hashtable] GetDescriptor() {
    if (!$this.Credential) { throw [ObjectDisposedException]::new('GitHub WinGet repository') }
    return @{
      Kind = 'GitHub'; Owner = $this.Owner; Repository = $this.Repository
      Ref = $this.Ref; ManifestPath = $this.ManifestPath
    }
  }

  [hashtable] GetIdentity() {
    if (!$this.Credential) { throw [ObjectDisposedException]::new('GitHub WinGet repository') }
    if (!$this.RepositoryId) { $null = $this.ReadRepositoryMetadata() }
    return @{
      Kind = 'GitHub'; RepositoryId = $this.RepositoryId; Owner = $this.Owner; Repository = $this.Repository
      Ref = $this.Ref; ManifestPath = $this.ManifestPath
    }
  }

  hidden [hashtable] GetCommit([string]$Reference) {
    if (!$Reference) { $Reference = $this.Ref }
    $this.AssertRef($Reference)
    $Commit = $this.Request("$($this.Endpoint)/commits/$([Uri]::EscapeDataString($Reference))", 'Get', $null, -1)
    $this.AssertSha($Commit.sha)
    $this.AssertSha($Commit.commit.tree.sha)
    return @{ Sha = [string]$Commit.sha; TreeSha = [string]$Commit.commit.tree.sha }
  }

  [hashtable] GetHead([string]$Reference) {
    if (!$Reference) { $Reference = $this.Ref }
    $this.AssertRef($Reference)
    # A branch and tag can have the same short name. Publication must resolve
    # the branch explicitly before using its SHA as an expected head.
    $Encoded = ($Reference.Split('/') | ForEach-Object { [Uri]::EscapeDataString($_) }) -join '/'
    $Head = $this.Request("$($this.Endpoint)/git/ref/heads/$Encoded", 'Get', $null, -1)
    if ($Head.ref -cne "refs/heads/$Reference" -or $Head.object.type -cne 'commit') { throw 'GitHub did not return the requested branch head.' }
    $this.AssertSha($Head.object.sha)
    $Commit = $this.GetCommit($Head.object.sha)
    if ($Commit.Sha -cne $Head.object.sha) { throw 'GitHub did not return the requested branch commit.' }
    return $Commit
  }

  hidden [object[]] Tree([string]$Sha, [bool]$Recursive, [hashtable]$Cache) {
    $this.AssertSha($Sha)
    $Suffix = $Recursive ? '?recursive=1' : ''
    $Key = "$Sha$Suffix"
    if ($Cache.ContainsKey($Key)) { return $Cache[$Key] }
    $Tree = $this.Request("$($this.Endpoint)/git/trees/$Sha$Suffix", 'Get', $null, -1)
    if ($Tree.truncated -isnot [bool] -or $Tree.tree -isnot [array]) { throw 'GitHub returned an invalid tree listing.' }
    if ($Tree.truncated) {
      # Never use a partial tree to prove absence.
      if ($Recursive) { return $null }
      throw 'GitHub truncated a nonrecursive tree listing.'
    }
    $Cache[$Key] = $Tree.tree
    return $Tree.tree
  }

  hidden [string] FindTree([string]$RootSha, [string]$Relative, [hashtable]$Cache) {
    $Sha = $RootSha
    if (!$Relative) { return $Sha }
    foreach ($Part in $Relative.Split('/')) {
      $Entries = @($this.Tree($Sha, $false, $Cache).Where({ $_.path -ceq $Part }, 'First'))
      if (!$Entries.Count) { return '' }
      if ($Entries[0].type -cne 'tree') { throw "GitHub repository path component '$Part' is not a directory." }
      $Sha = $Entries[0].sha
      $this.AssertSha($Sha)
    }
    return $Sha
  }

  hidden [string] FindPackage([string]$RootSha, [string]$PackagePath, [hashtable]$Cache) {
    $ManifestSha = $this.FindTree($RootSha, $this.ManifestPath, $Cache)
    if (!$ManifestSha) { throw 'The configured GitHub manifest root does not exist at this revision.' }
    return $this.FindTree($ManifestSha, $PackagePath, $Cache)
  }

  hidden [string] ReadBlob([object]$Entry) {
    if ($Entry.type -cne 'blob' -or $Entry.mode -notin '100644', '100755') { throw "GitHub manifest '$($Entry.path)' is not a regular file." }
    $this.AssertSha($Entry.sha)
    $Blob = $this.Request("$($this.Endpoint)/git/blobs/$($Entry.sha)", 'Get', $null, -1)
    if ($Blob.encoding -cne 'base64' -or $Blob.content -isnot [string]) { throw 'GitHub did not return base64 manifest content.' }
    return [Text.UTF8Encoding]::new($false, $true).GetString([Convert]::FromBase64String($Blob.content))
  }

  hidden [object] FindFile([string]$TreeSha, [string]$Path, [hashtable]$Cache) {
    $Separator = $Path.LastIndexOf('/')
    $Directory = if ($Separator -lt 0) { $TreeSha } else { $this.FindTree($TreeSha, $Path.Substring(0, $Separator), $Cache) }
    if (!$Directory) { return $null }
    $Name = $Path.Substring($Separator + 1)
    return ($this.Tree($Directory, $false, $Cache) | Where-Object { $_.path -ceq $Name } | Select-Object -First 1)
  }

  hidden [string[]] ListPackage([string]$PackageSha, [string]$PackageIdentifier, [hashtable]$Cache) {
    if (!$PackageSha) { return @() }
    $Name = [regex]::Escape($PackageIdentifier)
    $Pattern = [regex]::new("\A([^/]+)/$Name(?:\.installer|\.locale\.[^/]+)?\.yaml\z")
    $Versions = [Collections.Generic.Dictionary[string, bool]]::new([StringComparer]::Ordinal)
    $Entries = $this.Tree($PackageSha, $true, $Cache)
    if ($null -eq $Entries) {
      # Retry only the package subtree, one version/namespace tree at a time.
      $Entries = @(foreach ($Child in $this.Tree($PackageSha, $false, $Cache)) {
          if ($Child.type -cne 'tree') { continue }
          foreach ($File in $this.Tree($Child.sha, $false, $Cache)) {
            @{ path = "$($Child.path)/$($File.path)"; type = $File.type; mode = $File.mode }
          }
        })
    }
    foreach ($Entry in $Entries) {
      $Match = $Pattern.Match($Entry.path)
      if ($Match.Success) {
        $Version = $Match.Groups[1].Value
        if ($Entry.type -cne 'blob' -or $Entry.mode -notin '100644', '100755') { throw "GitHub manifest '$($Entry.path)' is not a regular file." }
        if ($Entry.path -ceq "$Version/$PackageIdentifier.yaml") { $Versions[$Version] = $true }
        else { $null = $Versions.TryAdd($Version, $false) }
      }
    }
    foreach ($Pair in $Versions.GetEnumerator()) {
      if (!$Pair.Value) { throw "Incomplete GitHub manifest set for '$PackageIdentifier' in '$($Pair.Key)'." }
    }
    return @($Versions.Keys | Sort-Object -Property { [WinGetVersion]$_ } -Stable)
  }

  [hashtable] GetVersions([string]$PackageIdentifier) {
    return $this.GetVersions($PackageIdentifier, $null)
  }

  [hashtable] GetVersions([string]$PackageIdentifier, [Collections.IDictionary]$Options) {
    $Path = Get-WinGetGitHubPackagePath -PackageIdentifier $PackageIdentifier
    $AllowSync = $false
    if ($null -ne $Options -and $Options.Contains('AllowUpstreamSync')) {
      $RawAllow = $Options['AllowUpstreamSync']
      if ($RawAllow -is [bool] -and $RawAllow) { $AllowSync = $true }
    }
    $Head = $null
    if ($this.SyncUpstream -and $AllowSync) {
      $null = $this.SyncUpstreamOnce()
      $Identity = $this.GetIdentity()
      $Head = $this.GetHead($this.Ref)
    } else {
      $Identity = $this.GetIdentity()
      $Head = $this.GetCommit($this.Ref)
    }
    $Cache = @{}
    $Sha = $this.FindPackage($Head.TreeSha, $Path, $Cache)
    $Versions = $this.ListPackage($Sha, $PackageIdentifier, $Cache)
    if (!$Versions.Count) { return @{ Status = 'PackageNotFound'; Versions = [string[]]@(); Provenance = $null } }
    return @{
      Status = 'Found'; Versions = $Versions
      Provenance = @{ Identity = $Identity; PackageIdentifier = $PackageIdentifier; Revision = $Head.Sha }
      Snapshot = @{
        Owner = $this.SnapshotOwner; PackageIdentifier = $PackageIdentifier; Versions = $Versions.Clone()
        Revision = $Head.Sha; TreeSha = $Head.TreeSha
      }
    }
  }

  [hashtable] ReadManifests([string]$PackageIdentifier, [string]$PackageVersion) {
    return $this.ReadAt($PackageIdentifier, $PackageVersion, $null)
  }

  [hashtable] ReadManifests([string]$PackageIdentifier, [string]$PackageVersion, [Collections.IDictionary]$Snapshot) {
    if (!$Snapshot -or $Snapshot['Owner'] -ne $this.SnapshotOwner -or $Snapshot['PackageIdentifier'] -cne $PackageIdentifier) {
      throw 'Use the version listing snapshot from this repository reader for the same package.'
    }
    if ($PackageVersion -cnotin $Snapshot['Versions']) { return @{ Status = 'VersionNotFound'; Documents = $null; Provenance = $null } }
    $this.AssertSha($Snapshot['Revision'])
    $this.AssertSha($Snapshot['TreeSha'])
    return $this.ReadAt($PackageIdentifier, $PackageVersion, @{ Sha = $Snapshot['Revision']; TreeSha = $Snapshot['TreeSha'] })
  }

  [hashtable] ReadManifestsAt([string]$PackageIdentifier, [string]$PackageVersion, [string]$Revision) {
    $this.AssertSha($Revision)
    $Head = $this.GetCommit($Revision)
    if ($Head.Sha -cne $Revision) { throw 'GitHub did not return the requested manifest revision.' }
    return $this.ReadAt($PackageIdentifier, $PackageVersion, $Head)
  }

  [hashtable] GetVersionsAt([string]$PackageIdentifier, [string]$Revision) {
    $this.AssertSha($Revision)
    $Path = Get-WinGetGitHubPackagePath -PackageIdentifier $PackageIdentifier
    $Identity = $this.GetIdentity()
    $Head = $this.GetCommit($Revision)
    if ($Head.Sha -cne $Revision) { throw 'GitHub did not return the requested manifest revision.' }
    $Cache = @{}
    $Sha = $this.FindPackage($Head.TreeSha, $Path, $Cache)
    $Versions = $this.ListPackage($Sha, $PackageIdentifier, $Cache)
    if (!$Versions.Count) { return @{ Status = 'PackageNotFound'; Versions = [string[]]@(); Provenance = $null } }
    return @{
      Status = 'Found'; Versions = $Versions
      Provenance = @{ Identity = $Identity; PackageIdentifier = $PackageIdentifier; Revision = $Head.Sha }
    }
  }

  [string[]] ReadVersionFiles([string]$PackageIdentifier, [string]$PackageVersion, [string]$Revision) {
    # Establish the complete document set before offering any deletion paths.
    $Result = $this.ReadManifestsAt($PackageIdentifier, $PackageVersion, $Revision)
    if ($Result.Status -cne 'Found') { return @() }
    $Directory = Get-WinGetGitHubPackagePath -PackageIdentifier $PackageIdentifier -PackageVersion $PackageVersion -RootPath $this.ManifestPath
    $Paths = [Collections.Generic.List[string]]::new()
    $Paths.Add("$Directory/$PackageIdentifier.yaml")
    if ($Result.Documents.Installer) { $Paths.Add("$Directory/$PackageIdentifier.installer.yaml") }
    foreach ($Locale in $Result.Documents.Locale.get_Keys()) {
      $Paths.Add("$Directory/$PackageIdentifier.locale.$Locale.yaml")
    }
    foreach ($Path in $Paths) { $this.AssertManifestFile($Path) }
    return $Paths.ToArray()
  }

  hidden [hashtable] ReadAt([string]$PackageIdentifier, [string]$PackageVersion, [hashtable]$Head) {
    if ([string]::IsNullOrWhiteSpace($PackageVersion) -or $PackageVersion -cne $PackageVersion.Trim() -or $PackageVersion.EndsWith('.')) {
      throw 'The package version must be a version directory name without surrounding whitespace or a trailing dot.'
    }
    $null = Get-WinGetGitHubPackagePath -PackageIdentifier $PackageIdentifier -PackageVersion $PackageVersion
    $Path = Get-WinGetGitHubPackagePath -PackageIdentifier $PackageIdentifier
    $Identity = $this.GetIdentity()
    if (!$Head) { $Head = $this.GetCommit($this.Ref) }
    $Cache = @{}
    $PackageSha = $this.FindPackage($Head.TreeSha, $Path, $Cache)
    $VersionSha = if ($PackageSha) { $this.FindTree($PackageSha, $PackageVersion, $Cache) }
    if (!$VersionSha) {
      $Status = $this.ListPackage($PackageSha, $PackageIdentifier, $Cache).Count ? 'VersionNotFound' : 'PackageNotFound'
      return @{ Status = $Status; Documents = $null; Provenance = $null }
    }
    $Documents = [ordered]@{ Version = $null; Installer = $null; Locale = [ordered]@{} }
    $ParseDocuments = [ordered]@{ Version = $null; Installer = $null; Locale = [ordered]@{} }
    $Pattern = [regex]::new("\A$([regex]::Escape($PackageIdentifier))(?:\.installer|\.locale\.([^/]+))?\.yaml\z")
    $Count = 0
    foreach ($Entry in ($this.Tree($VersionSha, $false, $Cache) | Sort-Object path)) {
      $Match = $Pattern.Match($Entry.path)
      if (!$Match.Success) { continue }
      $Locale = $Match.Groups[1].Value
      $RawContent = $this.ReadBlob($Entry)
      $ParseContent = $RawContent.TrimStart([char]0xfeff)
      if ([string]::IsNullOrWhiteSpace($ParseContent)) { throw [IO.InvalidDataException]::new("GitHub manifest '$($Entry.path)' is empty.") }
      if ($Locale) {
        $Documents.Locale.Add($Locale, $RawContent)
        $ParseDocuments.Locale.Add($Locale, $ParseContent)
      } elseif ($Entry.path -ceq "$PackageIdentifier.installer.yaml") {
        $Documents.Installer = $RawContent
        $ParseDocuments.Installer = $ParseContent
      } else {
        $Documents.Version = $RawContent
        $ParseDocuments.Version = $ParseContent
      }
      $Count++
    }
    if (!$Count -and !$this.ListPackage($PackageSha, $PackageIdentifier, $Cache).Count) {
      return @{ Status = 'PackageNotFound'; Documents = $null; Provenance = $null }
    }
    if ([string]::IsNullOrWhiteSpace($ParseDocuments.Version)) { throw [IO.InvalidDataException]::new("Incomplete GitHub manifest set for '$PackageIdentifier' in '$PackageVersion'.") }
    $Model = ConvertFrom-WinGetManifestYaml -Content $ParseDocuments
    if ($Model.PackageIdentifier -cne $PackageIdentifier -or $Model.PackageVersion -cne $PackageVersion) {
      throw [IO.InvalidDataException]::new("The GitHub manifest identity does not match '$PackageIdentifier' version '$PackageVersion'.")
    }
    return @{
      Status = 'Found'; Documents = $Documents
      Provenance = @{ Identity = $Identity; PackageIdentifier = $PackageIdentifier; PackageVersion = $PackageVersion; Revision = $Head.Sha }
    }
  }

  [void] CreateBranch([string]$Reference, [string]$Sha) {
    $null = $this.TryCreateBranch($Reference, $Sha, $false)
  }

  hidden [bool] TryCreateBranch([string]$Reference, [string]$Sha, [bool]$AllowTransport) {
    $this.AssertRef($Reference)
    $this.AssertSha($Sha)
    try {
      $null = $this.Request("$($this.Endpoint)/git/refs", 'Post', @{ ref = "refs/heads/$Reference"; sha = $Sha }, 0)
    } catch {
      $Status = [WinGetGitHubRepositoryClient]::GetHttpStatus($_.Exception)
      if (!($Status -eq 422 -and $_.Exception.Message -match '\bref(?:erence)? already exists\b') -and
        ![WinGetGitHubRepositoryClient]::IsAmbiguousRequest($_.Exception)) {
        # Match a specific GitHub response message from this POST, not arbitrary
        # validation details or a failure from the reconciliation GET below.
        $MissingObject = '(?:\A| \| )(?:Object does not exist|(?:(?:the (?:provided )?sha(?: parameter)?|[''"]?' + $Sha + '[''"]?) is )?not a valid sha1)\.?(?= \| |\z)'
        if ($AllowTransport -and $Status -eq 422 -and $_.Exception.Message -match $MissingObject) { return $false }
        throw
      }
      $Head = $this.GetHead($Reference)
      if ($Head.Sha -cne $Sha) { throw "Branch '$Reference' already exists at a different commit." }
    }
    return $true
  }

  [void] CreateBranchFromTarget([string]$Reference, [string]$Sha, [Collections.IDictionary]$Target, [string]$BaseRef) {
    $this.AssertRef($BaseRef)
    if ($Reference -ieq $BaseRef -or $Reference -ieq $this.Ref -or $Reference -ilike 'refs/*' -or $BaseRef -ilike 'refs/*') {
      throw 'Specify a distinct, unqualified topic branch for the fork.'
    }
    if ($this.TryCreateBranch($Reference, $Sha, $true)) { return }

    $Metadata = $this.ReadRepositoryMetadata()
    # GitHub supplies the direct parent and the root source of the fork network.
    # Verify both name and ID so an unrelated or recycled repo name cannot select a Git endpoint.
    $TargetName = "$($Target['Owner'])/$($Target['Repository'])"
    $TargetId = 0L
    if ($Metadata.fork -isnot [bool] -or !$Metadata.fork -or
      ![long]::TryParse([string]$Target['RepositoryId'], [ref]$TargetId) -or $TargetId -le 0 -or $TargetId -eq $this.RepositoryId -or
      !(($Metadata.parent.id -eq $TargetId -and $Metadata.parent.full_name -ieq $TargetName) -or
        ($Metadata.source.id -eq $TargetId -and $Metadata.source.full_name -ieq $TargetName))) {
      throw 'GitHub metadata did not verify the target as an upstream repository of the configured fork.'
    }
    if ($Metadata.default_branch -isnot [string] -or !$Metadata.default_branch -or $Metadata.default_branch -ieq $Reference) {
      throw 'Git branch transport requires a confirmed fork default branch distinct from the topic.'
    }
    $Resolved = Invoke-WinGetGitHubBranchTransport -WriterIdentity ($this.GetIdentity()) -TargetIdentity $Target -BaseRef $BaseRef -BaseCommit $Sha -Branch $Reference -Credential $this.Credential
    if ($Resolved -cne $Sha) { throw 'Git branch transport did not confirm the requested commit.' }
  }

  hidden [void] AssertManifestFile([string]$Path) {
    $this.AssertPath($Path)
    if (($this.ManifestPath -and !$Path.StartsWith("$($this.ManifestPath)/", [StringComparison]::Ordinal)) -or !$Path.EndsWith('.yaml', [StringComparison]::Ordinal)) {
      throw 'The change must name a YAML file inside the configured manifest root.'
    }
  }

  hidden [Collections.IDictionary] AssertChanges([Collections.IDictionary]$Changes) {
    $Additions = $Changes['Additions'] ?? @{}
    if ($Additions -isnot [Collections.IDictionary]) { throw 'Manifest additions must map repository paths to raw YAML text.' }
    foreach ($Entry in $Additions.GetEnumerator()) {
      $this.AssertManifestFile($Entry.Key)
      if ($Entry.Value -isnot [string]) { throw 'Manifest additions must contain raw YAML text.' }
    }
    foreach ($Path in $Changes['Deletions']) {
      $this.AssertManifestFile($Path)
      if ($Additions.Contains($Path)) { throw 'A manifest cannot be added and deleted in one commit.' }
    }
    return $Additions
  }

  hidden [hashtable] GetFileChanges([string]$TreeSha, [Collections.IDictionary]$Changes) {
    $Additions = $this.AssertChanges($Changes)
    # Compare only the planned paths at the pinned head. A replay of an already
    # applied plan needs neither a commit nor a PR.
    $Cache = @{}
    $Changed = @(foreach ($Entry in $Additions.GetEnumerator()) {
        $Current = $this.FindFile($TreeSha, $Entry.Key, $Cache)
        if (!$Current -or $this.ReadBlob($Current) -cne $Entry.Value) {
          @{ path = $Entry.Key; contents = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Entry.Value)) }
        }
      })
    $Deleted = @(foreach ($Path in $Changes['Deletions']) {
        $Current = $this.FindFile($TreeSha, $Path, $Cache)
        if ($Current) {
          if ($Current.type -cne 'blob' -or $Current.mode -notin '100644', '100755') { throw "Manifest '$Path' is not a regular file." }
          @{ path = $Path }
        }
      })
    $FileChanges = @{}
    if ($Changed.Count) { $FileChanges.additions = $Changed }
    if ($Deleted.Count) { $FileChanges.deletions = $Deleted }
    return $FileChanges
  }

  [bool] IsPlanApplied([string]$Reference, [Collections.IDictionary]$Changes) {
    $Head = $this.GetHead($Reference)
    return ($this.GetFileChanges($Head.TreeSha, $Changes).Count -eq 0)
  }

  [string] GetPlanCommit([string]$Reference, [Collections.IDictionary]$Changes) {
    $BaseSha = $Changes['BaseSha']
    $this.AssertSha($BaseSha)
    $Head = $this.GetHead($Reference)
    if ($this.GetFileChanges($Head.TreeSha, $Changes).Count) { throw "Branch '$Reference' does not contain the planned manifest changes." }
    if ($Head.Sha -ceq $BaseSha) { return $Head.Sha }

    # A matching touched-file snapshot alone is insufficient: an existing
    # branch could include extra files or diverge from the approved base.
    $Comparison = $this.Request("$($this.Endpoint)/compare/$BaseSha...$($Head.Sha)", 'Get', $null, 0)
    if ($Comparison.status -cne 'ahead' -or $Comparison.ahead_by -ne 1 -or $Comparison.behind_by -ne 0 -or
      $Comparison.files -isnot [array] -or !$Comparison.files.Count -or $Comparison.files.Count -ge 300) {
      throw "Branch '$Reference' is not one verified commit ahead of the planned base."
    }
    $Added = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $Removed = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($Path in ($Changes['Additions'] ?? @{}).get_Keys()) { $null = $Added.Add($Path) }
    foreach ($Path in $Changes['Deletions']) { $null = $Removed.Add($Path) }
    foreach ($File in $Comparison.files) {
      $PrevPath = [string]([WinGetGitHubRepositoryClient]::GetErrorField($File, 'previous_filename') ?? '')
      if (!(($File.status -cin 'added', 'modified' -and $Added.Contains($File.filename)) -or
        ($File.status -ceq 'removed' -and $Removed.Contains($File.filename)) -or
        ($File.status -ceq 'renamed' -and $Added.Contains($File.filename) -and
          -not [string]::IsNullOrWhiteSpace($PrevPath) -and $PrevPath -cne $File.filename -and $Removed.Contains($PrevPath)))) {
        throw "Branch '$Reference' contains a file change outside the plan."
      }
    }
    return $Head.Sha
  }

  [string] Commit([string]$Reference, [string]$ExpectedSha, [Collections.IDictionary]$Changes) {
    $this.AssertRef($Reference)
    $this.AssertSha($ExpectedSha)
    if ([string]::IsNullOrWhiteSpace($Changes['Message'])) { throw 'A manifest commit requires a message.' }
    $null = $this.AssertChanges($Changes)
    $Head = $this.GetHead($Reference)
    if ($Head.Sha -cne $ExpectedSha) { throw "Branch '$Reference' no longer points to the expected commit." }
    $FileChanges = $this.GetFileChanges($Head.TreeSha, $Changes)
    if (!$FileChanges.Count) { return $ExpectedSha }
    $Response = $this.Request('https://api.github.com/graphql', 'Post', @{
        query = 'mutation($input: CreateCommitOnBranchInput!) { createCommitOnBranch(input: $input) { commit { oid } } }'
        variables = @{ input = @{
            branch = @{ repositoryNameWithOwner = "$($this.Owner)/$($this.Repository)"; branchName = $Reference }
            expectedHeadOid = $ExpectedSha; message = @{ headline = $Changes['Message'] }; fileChanges = $FileChanges
          } }
      }, 0)
    $Sha = Assert-WinGetGitHubGraphQLCommit -Response $Response -Operation 'configured repository manifest commit'
    $this.AssertSha($Sha)
    return $Sha
  }

  hidden [hashtable] GetForkSyncEntry([long]$RepoId, [string]$Branch) {
    $Key = "fork-sync:${RepoId}:${Branch}"
    return $this.SyncAttempts.GetOrAdd($Key, [hashtable]@{
        MergeResult = $null; MergeError = $null; ParentRepositoryId = 0L; ParentBranch = $null
        UpstreamHeadVerified = $false
        FastForwardMergeAttempted = $false
        FastForwards = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
      })
  }

  hidden [hashtable] GetOrCreateForkSyncAttempt([hashtable]$Entry, [string]$TargetKey) {
    if (-not $Entry.FastForwards.ContainsKey($TargetKey)) {
      $Entry.FastForwards[$TargetKey] = @{ Result = $null; Error = $null; CooldownUntilUtc = $null }
    }
    return $Entry.FastForwards[$TargetKey]
  }

  hidden [string] GetValidatedParentFullName([object]$Parent) {
    $ParentFullName = [string]([WinGetGitHubRepositoryClient]::GetErrorField($Parent, 'full_name') ?? '')
    if ($ParentFullName -cnotmatch '\A([A-Za-z0-9]+(?:-[A-Za-z0-9]+)*)/([A-Za-z0-9_.-]+)\z') { return '' }
    if ($Matches[2] -in '.', '..') { return '' }
    return $ParentFullName
  }

  hidden [string] ResolveVerifiedParentBranch([object]$Response, [object]$Parent) {
    $RawBaseBranch = [string]([WinGetGitHubRepositoryClient]::GetErrorField($Response, 'base_branch') ?? '')
    $ColonIndex = $RawBaseBranch.IndexOf(':')
    if ($ColonIndex -le 0 -or $ColonIndex -ge ($RawBaseBranch.Length - 1)) { return $null }
    $RespOwner = $RawBaseBranch.Substring(0, $ColonIndex)
    $RespBranch = $RawBaseBranch.Substring($ColonIndex + 1)
    if ([string]::IsNullOrWhiteSpace($RespBranch)) { return $null }
    $ParentOwnerObj = [WinGetGitHubRepositoryClient]::GetErrorField($Parent, 'owner')
    $ParentOwnerLogin = [string]([WinGetGitHubRepositoryClient]::GetErrorField($ParentOwnerObj, 'login') ?? '')
    $ParentFullName = [string]([WinGetGitHubRepositoryClient]::GetErrorField($Parent, 'full_name') ?? '')
    $OwnerMatches = ($ParentOwnerLogin -and [string]::Equals($RespOwner, $ParentOwnerLogin, [StringComparison]::OrdinalIgnoreCase)) -or
      ($ParentFullName -and $ParentFullName.StartsWith("$RespOwner/", [StringComparison]::OrdinalIgnoreCase))
    if ($OwnerMatches) { return $RespBranch }
    return $null
  }

  hidden [bool] CanForceResetTrackedBranch([string]$Reference, [object]$Parent, [long]$ParentId, [Collections.IDictionary]$Upstream, [string]$UpstreamBranch) {
    if (-not $this.SyncUpstream -or -not $this.ForceSyncUpstream) { return $false }
    if (-not $this.MetadataLoaded -or -not $this.IsFork -or $ParentId -le 0 -or $ParentId -eq $this.RepositoryId) { return $false }
    if (-not [string]::Equals($Reference, $this.Ref, [StringComparison]::Ordinal)) { return $false }
    if (-not [string]::Equals($UpstreamBranch, $this.Ref, [StringComparison]::Ordinal)) { return $false }
    $ParentFullName = $this.GetValidatedParentFullName($Parent)
    if ([string]::IsNullOrWhiteSpace($ParentFullName)) { return $false }
    $ParentDefaultBranch = [string]([WinGetGitHubRepositoryClient]::GetErrorField($Parent, 'default_branch') ?? '')
    if ([string]::IsNullOrWhiteSpace($ParentDefaultBranch) -or -not [string]::Equals($ParentDefaultBranch, $this.Ref, [StringComparison]::Ordinal)) { return $false }
    if ($null -ne $Upstream) {
      $ExpectedParentName = "$($Upstream['Owner'])/$($Upstream['Repository'])"
      if ($ParentId -ne [long]$Upstream['RepositoryId'] -or
        -not [string]::Equals($ParentFullName, $ExpectedParentName, [StringComparison]::OrdinalIgnoreCase)) {
        return $false
      }
    }
    return $true
  }

  hidden [string] GetUpstreamBranchHead([string]$ParentFullName, [string]$UpstreamBranch) {
    $this.AssertRef($UpstreamBranch)
    $Encoded = (($UpstreamBranch -split '/') | ForEach-Object { [Uri]::EscapeDataString($_) }) -join '/'
    $RefResp = $this.Request("https://api.github.com/repos/${ParentFullName}/git/ref/heads/$Encoded", 'Get', $null, -1)
    $RefName = [string]([WinGetGitHubRepositoryClient]::GetErrorField($RefResp, 'ref') ?? '')
    $Obj = [WinGetGitHubRepositoryClient]::GetErrorField($RefResp, 'object')
    $ObjType = [string]([WinGetGitHubRepositoryClient]::GetErrorField($Obj, 'type') ?? '')
    $Sha = [string]([WinGetGitHubRepositoryClient]::GetErrorField($Obj, 'sha') ?? '')
    if (-not [string]::Equals($RefName, "refs/heads/$UpstreamBranch", [StringComparison]::Ordinal) -or
      -not [string]::Equals($ObjType, 'commit', [StringComparison]::Ordinal)) {
      throw 'GitHub did not return the requested upstream branch head.'
    }
    $this.AssertSha($Sha)
    return $Sha
  }

  hidden [void] RecordForceResetOutcome([hashtable]$Entry, [hashtable]$Attempt, [bool]$IsWriterPath, [bool]$IsTransient) {
    if (-not $IsWriterPath) {
      $Entry.MergeResult = 'Skipped'
      $Entry.MergeError = $null
    }
    $Attempt.Error = $null
    if ($IsTransient) {
      $Attempt.Result = $null
      $Attempt['CooldownUntilUtc'] = [DateTimeOffset]::UtcNow.AddSeconds(60)
    } else {
      $Attempt.Result = 'Skipped'
      $Attempt['CooldownUntilUtc'] = $null
    }
  }

  hidden [string] TryForceResetTrackedBranchToUpstream([hashtable]$Entry, [hashtable]$Attempt, [object]$Parent, [long]$ParentId, [string]$UpstreamBranch, [string]$ResolvedUpstreamSha, [bool]$IsWriterPath) {
    $TargetAttempt = if ($null -ne $Attempt) { $Attempt } else { $this.GetOrCreateForkSyncAttempt($Entry, "${ParentId}:$UpstreamBranch") }
    $ParentFullName = $this.GetValidatedParentFullName($Parent)
    $UpstreamSha = $ResolvedUpstreamSha
    if ([string]::IsNullOrWhiteSpace($UpstreamSha)) {
      try {
        $UpstreamSha = $this.GetUpstreamBranchHead($ParentFullName, $UpstreamBranch)
      } catch {
        $Ex = $_.Exception
        $Status = [WinGetGitHubRepositoryClient]::GetHttpStatus($Ex)
        if ([WinGetGitHubRepositoryClient]::IsRateLimitOrCancellation($Ex) -or $Status -eq 401) {
          if (-not $IsWriterPath) { $Entry.MergeError = $Ex }
          throw
        }
        if ([WinGetGitHubRepositoryClient]::IsForceResetBenignRefusal($Ex)) {
          $this.RecordForceResetOutcome($Entry, $TargetAttempt, $IsWriterPath, $false)
          Write-Warning "Could not resolve upstream head '${ParentFullName}:$UpstreamBranch' to reset fork branch '$($this.Owner)/$($this.Repository):$($this.Ref)' (HTTP $Status); skipping fork reset for this run."
          return 'Skipped'
        }
        if ([WinGetGitHubRepositoryClient]::IsAmbiguousRequest($Ex)) {
          $this.RecordForceResetOutcome($Entry, $TargetAttempt, $IsWriterPath, $true)
          Write-Warning "Transient error resolving upstream head '${ParentFullName}:$UpstreamBranch' for fork reset of '$($this.Owner)/$($this.Repository):$($this.Ref)'; cooling down for 60s."
          return 'Skipped'
        }
        if (-not $IsWriterPath) { $Entry.MergeError = $Ex }
        throw
      }
    }

    $EncodedForkBranch = (($this.Ref -split '/') | ForEach-Object { [Uri]::EscapeDataString($_) }) -join '/'
    $PatchResp = $null
    $PatchAmbiguous = $false
    try {
      $PatchResp = $this.Request("$($this.Endpoint)/git/refs/heads/$EncodedForkBranch", 'Patch', @{ sha = $UpstreamSha; force = $true }, 0)
    } catch {
      $Ex = $_.Exception
      $Status = [WinGetGitHubRepositoryClient]::GetHttpStatus($Ex)
      if ([WinGetGitHubRepositoryClient]::IsRateLimitOrCancellation($Ex) -or $Status -eq 401) {
        if (-not $IsWriterPath) { $Entry.MergeError = $Ex }
        throw
      }
      if ([WinGetGitHubRepositoryClient]::IsForceResetBenignRefusal($Ex)) {
        $this.RecordForceResetOutcome($Entry, $TargetAttempt, $IsWriterPath, $false)
        Write-Warning "GitHub refused force-reset of fork branch '$($this.Owner)/$($this.Repository):$($this.Ref)' to '${ParentFullName}:$UpstreamBranch' ($UpstreamSha) (HTTP $Status); skipping fork reset for this run."
        return 'Skipped'
      }
      if ([WinGetGitHubRepositoryClient]::IsAmbiguousRequest($Ex)) {
        $PatchAmbiguous = $true
      } else {
        if (-not $IsWriterPath) { $Entry.MergeError = $Ex }
        throw
      }
    }

    if (-not $PatchAmbiguous) {
      $PatchObj = [WinGetGitHubRepositoryClient]::GetErrorField($PatchResp, 'object')
      $PatchSha = [string]([WinGetGitHubRepositoryClient]::GetErrorField($PatchObj, 'sha') ?? '')
      if (-not [string]::IsNullOrWhiteSpace($PatchSha) -and -not [string]::Equals($PatchSha, $UpstreamSha, [StringComparison]::Ordinal)) {
        $this.RecordForceResetOutcome($Entry, $TargetAttempt, $IsWriterPath, $false)
        Write-Warning "Force-reset PATCH response for '$($this.Owner)/$($this.Repository):$($this.Ref)' returned '$PatchSha' instead of expected '$UpstreamSha'; skipping fork reset for this run."
        return 'Skipped'
      }
    }

    $LiveForkHead = $null
    try {
      $LiveForkHead = $this.GetHead($this.Ref)
    } catch {
      $Ex = $_.Exception
      $Status = [WinGetGitHubRepositoryClient]::GetHttpStatus($Ex)
      if ([WinGetGitHubRepositoryClient]::IsRateLimitOrCancellation($Ex) -or $Status -eq 401) {
        if (-not $IsWriterPath) { $Entry.MergeError = $Ex }
        throw
      }
      if ([WinGetGitHubRepositoryClient]::IsAmbiguousRequest($Ex)) {
        $this.RecordForceResetOutcome($Entry, $TargetAttempt, $IsWriterPath, $true)
        Write-Warning "Transient error verifying fork branch '$($this.Owner)/$($this.Repository):$($this.Ref)' after force-reset; cooling down for 60s."
        return 'Skipped'
      }
      if ([WinGetGitHubRepositoryClient]::IsForceResetBenignRefusal($Ex)) {
        $this.RecordForceResetOutcome($Entry, $TargetAttempt, $IsWriterPath, $PatchAmbiguous)
        Write-Warning "Could not verify fork branch '$($this.Owner)/$($this.Repository):$($this.Ref)' after force-reset (HTTP $Status); skipping fork reset for this run."
        return 'Skipped'
      }
      if (-not $IsWriterPath) { $Entry.MergeError = $Ex }
      throw
    }

    $LiveSha = [string]$LiveForkHead.Sha
    if ([string]::Equals($LiveSha, $UpstreamSha, [StringComparison]::Ordinal)) {
      $Entry.ParentRepositoryId = $ParentId
      $Entry.ParentBranch = $UpstreamBranch
      $Entry.MergeResult = 'Reset'
      $Entry.MergeError = $null
      $Entry.UpstreamHeadVerified = $true
      $TargetAttempt.Result = 'Reset'
      $TargetAttempt.Error = $null
      $TargetAttempt['CooldownUntilUtc'] = $null
      Write-Warning "Force-reset fork branch '$($this.Owner)/$($this.Repository):$($this.Ref)' to upstream '${ParentFullName}:$UpstreamBranch' ($UpstreamSha)."
      return 'Reset'
    }

    if ($PatchAmbiguous) {
      $this.RecordForceResetOutcome($Entry, $TargetAttempt, $IsWriterPath, $true)
      Write-Warning "Transient error during force-reset of '$($this.Owner)/$($this.Repository):$($this.Ref)' and read-back observed '$LiveSha' instead of '$UpstreamSha'; cooling down for 60s."
      return 'Skipped'
    }

    $this.RecordForceResetOutcome($Entry, $TargetAttempt, $IsWriterPath, $false)
    Write-Warning "Verification after force-reset of '$($this.Owner)/$($this.Repository):$($this.Ref)' expected '$UpstreamSha' but observed '$LiveSha'; skipping fork reset for this run."
    return 'Skipped'
  }

  hidden [string] EnsureTrackedBranchMatchesUpstream([hashtable]$Entry, [hashtable]$Attempt, [object]$Parent, [long]$ParentId, [string]$UpstreamBranch, [hashtable]$KnownForkHead, [bool]$IsWriterPath) {
    $TargetAttempt = if ($null -ne $Attempt) { $Attempt } else { $this.GetOrCreateForkSyncAttempt($Entry, "${ParentId}:$UpstreamBranch") }
    $ParentFullName = $this.GetValidatedParentFullName($Parent)
    $ForkHead = $KnownForkHead
    $UpstreamSha = $null
    try {
      if ($null -eq $ForkHead) { $ForkHead = $this.GetHead($this.Ref) }
      $UpstreamSha = $this.GetUpstreamBranchHead($ParentFullName, $UpstreamBranch)
    } catch {
      $Ex = $_.Exception
      $Status = [WinGetGitHubRepositoryClient]::GetHttpStatus($Ex)
      if ([WinGetGitHubRepositoryClient]::IsRateLimitOrCancellation($Ex) -or $Status -eq 401) {
        if (-not $IsWriterPath) { $Entry.MergeError = $Ex }
        throw
      }
      if ([WinGetGitHubRepositoryClient]::IsForceResetBenignRefusal($Ex)) {
        $this.RecordForceResetOutcome($Entry, $TargetAttempt, $IsWriterPath, $false)
        Write-Warning "Could not verify fork branch '$($this.Owner)/$($this.Repository):$($this.Ref)' against upstream '${ParentFullName}:$UpstreamBranch' (HTTP $Status); skipping fork reset for this run."
        return 'Skipped'
      }
      if ([WinGetGitHubRepositoryClient]::IsAmbiguousRequest($Ex)) {
        $this.RecordForceResetOutcome($Entry, $TargetAttempt, $IsWriterPath, $true)
        Write-Warning "Transient error verifying fork branch '$($this.Owner)/$($this.Repository):$($this.Ref)' against upstream '${ParentFullName}:$UpstreamBranch'; cooling down for 60s."
        return 'Skipped'
      }
      if (-not $IsWriterPath) { $Entry.MergeError = $Ex }
      throw
    }

    if ([string]::Equals([string]$ForkHead.Sha, $UpstreamSha, [StringComparison]::Ordinal)) {
      $Entry.ParentRepositoryId = $ParentId
      $Entry.ParentBranch = $UpstreamBranch
      $Entry.MergeResult = 'Unchanged'
      $Entry.MergeError = $null
      $Entry.UpstreamHeadVerified = $true
      return 'Unchanged'
    }

    return $this.TryForceResetTrackedBranchToUpstream($Entry, $TargetAttempt, $Parent, $ParentId, $UpstreamBranch, $UpstreamSha, $IsWriterPath)
  }

  hidden [string] SyncUpstreamOnce() {
    if (!$this.MetadataLoaded) { $null = $this.ReadRepositoryMetadata() }
    $Parent = $this.ForkParent
    $ParentId = [long]([WinGetGitHubRepositoryClient]::GetErrorField($Parent, 'id') ?? 0L)
    if (!$this.IsFork -or $ParentId -le 0 -or $ParentId -eq $this.RepositoryId) {
      throw 'GitHub repository SyncUpstream requires a fork repository with an upstream parent.'
    }
    $Entry = $this.GetForkSyncEntry($this.RepositoryId, $this.Ref)
    $Operation = { $this.ExecuteMergeUpstream($Entry, $Parent, $ParentId) }
    if (Get-Command Use-Monitor -CommandType Function, Alias -ErrorAction Ignore) { return (Use-Monitor -InputObject $Entry -ScriptBlock $Operation) }
    [Threading.Monitor]::Enter($Entry)
    try { return (& $Operation) } finally { [Threading.Monitor]::Exit($Entry) }
  }

  hidden static [string] ResolveMergeUpstreamResult([object]$Response) {
    $MergeType = [string]([WinGetGitHubRepositoryClient]::GetErrorField($Response, 'merge_type') ?? '')
    if ([string]::Equals($MergeType, 'fast-forward', [StringComparison]::OrdinalIgnoreCase)) { return 'Synced' }
    if ([string]::Equals($MergeType, 'merge', [StringComparison]::OrdinalIgnoreCase)) { return 'Merged' }
    if ([string]::Equals($MergeType, 'none', [StringComparison]::OrdinalIgnoreCase)) { return 'Unchanged' }
    return 'Unknown'
  }

  hidden [string] ExecuteMergeUpstream([hashtable]$Entry, [object]$Parent, [long]$ParentId) {
    if ($Entry.MergeError) { throw $Entry.MergeError }
    if ($Entry.MergeResult) {
      if ($this.ForceSyncUpstream -and $Entry.ParentRepositoryId -eq $ParentId -and
        [string]::Equals([string]$Entry.ParentBranch, $this.Ref, [StringComparison]::Ordinal) -and
        $this.CanForceResetTrackedBranch($this.Ref, $Parent, $ParentId, $null, $this.Ref)) {
        $CachedAttempt = $this.GetOrCreateForkSyncAttempt($Entry, "${ParentId}:$($this.Ref)")
        if ([string]::Equals([string]$Entry.MergeResult, 'Merged', [StringComparison]::Ordinal) -or
          ([string]::Equals([string]$Entry.MergeResult, 'Unchanged', [StringComparison]::Ordinal) -and -not $Entry.UpstreamHeadVerified)) {
          if ($CachedAttempt.Result) { return [string]$CachedAttempt.Result }
          $CachedCooldown = if ($CachedAttempt.ContainsKey('CooldownUntilUtc')) { $CachedAttempt['CooldownUntilUtc'] } else { $null }
          if ($CachedCooldown -is [DateTimeOffset] -and [DateTimeOffset]::UtcNow -lt $CachedCooldown) { return 'Skipped' }
          if ([string]::Equals([string]$Entry.MergeResult, 'Merged', [StringComparison]::Ordinal)) {
            return $this.TryForceResetTrackedBranchToUpstream($Entry, $CachedAttempt, $Parent, $ParentId, $this.Ref, $null, $false)
          }
          return $this.EnsureTrackedBranchMatchesUpstream($Entry, $CachedAttempt, $Parent, $ParentId, $this.Ref, $null, $false)
        }
      }
      return $Entry.MergeResult
    }
    if ($Entry.FastForwardMergeAttempted) { return 'Skipped' }
    # Reserve before I/O so a failed or interrupted merge cannot be repeated.
    $Entry.MergeError = [InvalidOperationException]::new('The one-time upstream fork synchronization did not complete.')

    # Preliminary fork-head check runs outside POST /merge-upstream error handling so a GET error never triggers force-reset.
    $ForkHead = $null
    try {
      $ForkHead = $this.GetHead($this.Ref)
    } catch {
      $Entry.MergeError = $_.Exception
      throw
    }

    $Resp = $null
    $MergeException = $null
    try {
      $Resp = $this.Request("$($this.Endpoint)/merge-upstream", 'Post', @{ branch = $this.Ref }, 0)
    } catch {
      $MergeException = $_.Exception
    }

    if ($null -ne $MergeException) {
      if ($this.ForceSyncUpstream -and
        [WinGetGitHubRepositoryClient]::IsMergeUpstreamForceResettable($MergeException) -and
        $this.CanForceResetTrackedBranch($this.Ref, $Parent, $ParentId, $null, $this.Ref)) {
        $Attempt = $this.GetOrCreateForkSyncAttempt($Entry, "${ParentId}:$($this.Ref)")
        return $this.TryForceResetTrackedBranchToUpstream($Entry, $Attempt, $Parent, $ParentId, $this.Ref, $null, $false)
      }
      $Entry.MergeError = $MergeException
      if ([WinGetGitHubRepositoryClient]::IsMergeUpstreamBenignRefusal($MergeException)) {
        $Entry.MergeResult = 'Skipped'
        $Entry.MergeError = $null
        Write-Warning "GitHub could not merge upstream into '$($this.Owner)/$($this.Repository):$($this.Ref)'; continuing with current fork state for this run."
        return $Entry.MergeResult
      }
      throw $MergeException
    }

    $VerifiedParentBranch = $this.ResolveVerifiedParentBranch($Resp, $Parent)
    $Resolved = [WinGetGitHubRepositoryClient]::ResolveMergeUpstreamResult($Resp)
    if ($this.ForceSyncUpstream) {
      $Attempt = $this.GetOrCreateForkSyncAttempt($Entry, "${ParentId}:$($this.Ref)")
      if (-not [string]::Equals([string]$VerifiedParentBranch, $this.Ref, [StringComparison]::Ordinal)) {
        $Entry.ParentRepositoryId = $ParentId
        $Entry.ParentBranch = $VerifiedParentBranch
        $Entry.MergeResult = 'Skipped'
        $Entry.MergeError = $null
        $Attempt.Result = 'Skipped'
        $Attempt['CooldownUntilUtc'] = $null
        Write-Warning "GitHub merge-upstream for '$($this.Owner)/$($this.Repository):$($this.Ref)' returned unexpected base_branch; skipping fork reset for this run."
        return 'Skipped'
      }
      if ($this.CanForceResetTrackedBranch($this.Ref, $Parent, $ParentId, $null, $this.Ref)) {
        if ([string]::Equals($Resolved, 'Merged', [StringComparison]::Ordinal)) {
          return $this.TryForceResetTrackedBranchToUpstream($Entry, $Attempt, $Parent, $ParentId, $this.Ref, $null, $false)
        }
        if ([string]::Equals($Resolved, 'Unchanged', [StringComparison]::Ordinal)) {
          return $this.EnsureTrackedBranchMatchesUpstream($Entry, $Attempt, $Parent, $ParentId, $this.Ref, $ForkHead, $false)
        }
      }
    }

    $Entry.ParentRepositoryId = $ParentId
    $Entry.ParentBranch = $VerifiedParentBranch
    $Entry.MergeResult = $Resolved
    $Entry.MergeError = $null
    return $Entry.MergeResult
  }

  [string] FastForward([string]$Reference, [Collections.IDictionary]$Upstream, [string]$BaseCommit) {
    $UpstreamBranch = if ($null -ne $Upstream -and $Upstream.Contains('Ref')) { [string]$Upstream['Ref'] } else { '' }
    return $this.FastForward($Reference, $Upstream, $BaseCommit, $UpstreamBranch)
  }

  hidden [string] TryFastForwardMergeUpstream([hashtable]$Entry, [hashtable]$Attempt, [Collections.IDictionary]$Upstream, [string]$UpstreamBranch) {
    if (!$this.MetadataLoaded) { $null = $this.ReadRepositoryMetadata() }
    $Parent = $this.ForkParent
    $ParentId = [long]([WinGetGitHubRepositoryClient]::GetErrorField($Parent, 'id') ?? 0L)
    $ParentFullName = [string]([WinGetGitHubRepositoryClient]::GetErrorField($Parent, 'full_name') ?? '')
    $ParentDefaultBranch = [string]([WinGetGitHubRepositoryClient]::GetErrorField($Parent, 'default_branch') ?? '')
    $ExpectedParentName = "$($Upstream['Owner'])/$($Upstream['Repository'])"
    if (!$this.IsFork -or $ParentId -le 0 -or $ParentId -ne [long]$Upstream['RepositoryId'] -or
      -not [string]::Equals($ParentFullName, $ExpectedParentName, [StringComparison]::OrdinalIgnoreCase) -or
      [string]::IsNullOrWhiteSpace($ParentDefaultBranch) -or
      -not [string]::Equals($ParentDefaultBranch, $UpstreamBranch, [StringComparison]::Ordinal)) {
      return $null
    }
    $Entry.FastForwardMergeAttempted = $true

    $Resp = $null
    $MergeException = $null
    try {
      $Resp = $this.Request("$($this.Endpoint)/merge-upstream", 'Post', @{ branch = $this.Ref }, 0)
    } catch {
      $MergeException = $_.Exception
    }

    if ($null -ne $MergeException) {
      # Never poison $Entry.MergeError from optional writer fast-forward maintenance; keep read-path error state separate.
      $Status = [WinGetGitHubRepositoryClient]::GetHttpStatus($MergeException)
      if ([WinGetGitHubRepositoryClient]::IsRateLimitOrCancellation($MergeException) -or $Status -eq 401) { throw $MergeException }
      if ($this.ForceSyncUpstream -and
        [WinGetGitHubRepositoryClient]::IsMergeUpstreamForceResettable($MergeException) -and
        $this.CanForceResetTrackedBranch($this.Ref, $Parent, $ParentId, $Upstream, $UpstreamBranch)) {
        return $this.TryForceResetTrackedBranchToUpstream($Entry, $Attempt, $Parent, $ParentId, $UpstreamBranch, $null, $true)
      }
      if ([WinGetGitHubRepositoryClient]::IsMergeUpstreamBenignRefusal($MergeException) -or [WinGetGitHubRepositoryClient]::IsSyncForkBenignRefusal($MergeException)) {
        Write-Warning "GitHub declined optional merge-upstream for '$($this.Owner)/$($this.Repository):$($this.Ref)' (HTTP $Status); falling back to fork ref sync."
        return $null
      }
      if ([WinGetGitHubRepositoryClient]::IsAmbiguousRequest($MergeException)) {
        Write-Warning "Transient error during optional merge-upstream for '$($this.Owner)/$($this.Repository):$($this.Ref)'; continuing without failing publication."
        return $null
      }
      throw $MergeException
    }

    $VerifiedParentBranch = $this.ResolveVerifiedParentBranch($Resp, $Parent)
    if (-not [string]::IsNullOrWhiteSpace($VerifiedParentBranch) -and [string]::Equals($VerifiedParentBranch, $UpstreamBranch, [StringComparison]::Ordinal)) {
      $ResolvedMergeResult = [WinGetGitHubRepositoryClient]::ResolveMergeUpstreamResult($Resp)
      if ($this.ForceSyncUpstream -and $this.CanForceResetTrackedBranch($this.Ref, $Parent, $ParentId, $Upstream, $UpstreamBranch)) {
        if ([string]::Equals($ResolvedMergeResult, 'Merged', [StringComparison]::Ordinal)) {
          return $this.TryForceResetTrackedBranchToUpstream($Entry, $Attempt, $Parent, $ParentId, $UpstreamBranch, $null, $true)
        }
        if ([string]::Equals($ResolvedMergeResult, 'Unchanged', [StringComparison]::Ordinal)) {
          return $this.EnsureTrackedBranchMatchesUpstream($Entry, $Attempt, $Parent, $ParentId, $UpstreamBranch, $null, $true)
        }
      }
      $Entry.ParentRepositoryId = $ParentId
      $Entry.ParentBranch = $VerifiedParentBranch
      $Entry.MergeResult = $ResolvedMergeResult
      $Entry.MergeError = $null
      return $ResolvedMergeResult
    }

    if ($this.ForceSyncUpstream) {
      $Attempt.Result = 'Skipped'
      $Attempt.Error = $null
      $Attempt['CooldownUntilUtc'] = $null
      Write-Warning "GitHub merge-upstream for '$($this.Owner)/$($this.Repository):$($this.Ref)' returned unexpected base_branch; skipping fork synchronization for this run."
      return 'Skipped'
    }
    return $null
  }

  [string] FastForward([string]$Reference, [Collections.IDictionary]$Upstream, [string]$BaseCommit, [string]$UpstreamBranch) {
    $this.AssertRef($Reference)
    $this.AssertSha($BaseCommit)
    $Identity = $this.GetIdentity()
    if ($Upstream['Kind'] -cne 'GitHub' -or !$Upstream['RepositoryId'] -or $Upstream['RepositoryId'] -eq $Identity.RepositoryId) {
      throw 'Fork synchronization requires a different GitHub upstream repository.'
    }
    $this.AssertRef($UpstreamBranch)
    if ($Upstream['ManifestPath'] -cne $this.ManifestPath) { throw 'The fork and upstream must use the same manifest root.' }
    # Force-enabled clients must only synchronize the configured tracked branch against the same-named upstream branch.
    if ($this.ForceSyncUpstream -and (
        -not [string]::Equals($Reference, $this.Ref, [StringComparison]::Ordinal) -or
        -not [string]::Equals($UpstreamBranch, $this.Ref, [StringComparison]::Ordinal))) {
      return 'Skipped'
    }
    $Entry = $this.GetForkSyncEntry($Identity.RepositoryId, $Reference)
    $TargetKey = "$($Upstream['RepositoryId']):$UpstreamBranch"
    $Operation = {
      $Attempt = $this.GetOrCreateForkSyncAttempt($Entry, $TargetKey)
      $ParentMatches = ($Entry.ParentRepositoryId -eq [long]$Upstream['RepositoryId'] -and
        -not [string]::IsNullOrWhiteSpace([string]$Entry.ParentBranch) -and
        [string]::Equals([string]$Entry.ParentBranch, $UpstreamBranch, [StringComparison]::Ordinal))

      # If a prior merge-upstream response recorded an unexpected parent branch, never fall through to forced sync.
      if ($this.ForceSyncUpstream -and $null -ne $Entry.MergeResult -and $Entry.ParentRepositoryId -gt 0 -and -not $ParentMatches) {
        return 'Skipped'
      }

      # Evaluate forced-upgrade for cached Merged or unverified Unchanged BEFORE returning cached results,
      # while respecting any prior forced-upgrade refusal or active cooldown on $Attempt.
      if ($this.ForceSyncUpstream -and $ParentMatches) {
        $CachedMerge = [string]$Entry.MergeResult
        if ([string]::Equals($CachedMerge, 'Merged', [StringComparison]::Ordinal) -or
          ([string]::Equals($CachedMerge, 'Unchanged', [StringComparison]::Ordinal) -and -not $Entry.UpstreamHeadVerified)) {
          if ($Attempt.Result) { return [string]$Attempt.Result }
          $UpgradeCooldown = if ($Attempt.ContainsKey('CooldownUntilUtc')) { $Attempt['CooldownUntilUtc'] } else { $null }
          if ($UpgradeCooldown -is [DateTimeOffset] -and [DateTimeOffset]::UtcNow -lt $UpgradeCooldown) { return 'Skipped' }
          if (!$this.MetadataLoaded) { $null = $this.ReadRepositoryMetadata() }
          $Parent = $this.ForkParent
          $ParentId = [long]([WinGetGitHubRepositoryClient]::GetErrorField($Parent, 'id') ?? 0L)
          if ($this.CanForceResetTrackedBranch($Reference, $Parent, $ParentId, $Upstream, $UpstreamBranch)) {
            if ([string]::Equals($CachedMerge, 'Merged', [StringComparison]::Ordinal)) {
              return $this.TryForceResetTrackedBranchToUpstream($Entry, $Attempt, $Parent, $ParentId, $UpstreamBranch, $null, $true)
            }
            return $this.EnsureTrackedBranchMatchesUpstream($Entry, $Attempt, $Parent, $ParentId, $UpstreamBranch, $null, $true)
          }
        }
      }

      if ($ParentMatches -and ([string]$Entry.MergeResult -cin 'Synced', 'Reset', 'Unchanged' -or
          (-not $this.ForceSyncUpstream -and [string]::Equals([string]$Entry.MergeResult, 'Merged', [StringComparison]::Ordinal)))) {
        return [string]$Entry.MergeResult
      }
      if ($Attempt.Result) { return [string]$Attempt.Result }
      $Cooldown = if ($Attempt.ContainsKey('CooldownUntilUtc')) { $Attempt['CooldownUntilUtc'] } else { $null }
      if ($Cooldown -is [DateTimeOffset] -and [DateTimeOffset]::UtcNow -lt $Cooldown) {
        return 'Skipped'
      }
      if ($this.SyncUpstream -and [string]::Equals($Reference, $this.Ref, [StringComparison]::Ordinal) -and $null -eq $Entry.MergeResult -and $null -eq $Entry.MergeError -and -not $Entry.FastForwardMergeAttempted) {
        $Merged = $this.TryFastForwardMergeUpstream($Entry, $Attempt, $Upstream, $UpstreamBranch)
        if ($Merged -cin 'Synced', 'Reset', 'Merged', 'Unchanged', 'Skipped') { return $Merged }
      }
      return $this.SyncFork($Entry, $Attempt, $Reference, $Upstream, $BaseCommit, $UpstreamBranch)
    }
    if (Get-Command Use-Monitor -CommandType Function, Alias -ErrorAction Ignore) { return (Use-Monitor -InputObject $Entry -ScriptBlock $Operation) }
    [Threading.Monitor]::Enter($Entry)
    try { return (& $Operation) } finally { [Threading.Monitor]::Exit($Entry) }
  }

  hidden [string] SyncFork([hashtable]$Entry, [hashtable]$Attempt, [string]$Reference, [Collections.IDictionary]$Upstream, [string]$BaseCommit, [string]$UpstreamBranch) {
    if ($Attempt.Result) { return $Attempt.Result }
    $Cooldown = if ($Attempt.ContainsKey('CooldownUntilUtc')) { $Attempt['CooldownUntilUtc'] } else { $null }
    if ($Cooldown -is [DateTimeOffset] -and [DateTimeOffset]::UtcNow -lt $Cooldown) {
      return 'Skipped'
    }
    $Encoded = (($Reference -split '/') | ForEach-Object { [Uri]::EscapeDataString($_) }) -join '/'
    $PatchException = $null
    try {
      $null = $this.Request("$($this.Endpoint)/git/refs/heads/$Encoded", 'Patch', @{ sha = $BaseCommit; force = $false }, 0)
      $Attempt.Result = 'Updated'
      $Attempt.Error = $null
      $Attempt['CooldownUntilUtc'] = $null
      return $Attempt.Result
    } catch {
      $PatchException = $_.Exception
    }

    $Attempt.Error = $null
    $Status = [WinGetGitHubRepositoryClient]::GetHttpStatus($PatchException)
    if ([WinGetGitHubRepositoryClient]::IsRateLimitOrCancellation($PatchException) -or $Status -eq 401) {
      throw $PatchException
    }
    if ($this.ForceSyncUpstream -and [WinGetGitHubRepositoryClient]::IsNonFastForwardSyncError($PatchException)) {
      if (!$this.MetadataLoaded) { $null = $this.ReadRepositoryMetadata() }
      $Parent = $this.ForkParent
      $ParentId = [long]([WinGetGitHubRepositoryClient]::GetErrorField($Parent, 'id') ?? 0L)
      if ($this.CanForceResetTrackedBranch($Reference, $Parent, $ParentId, $Upstream, $UpstreamBranch)) {
        return $this.TryForceResetTrackedBranchToUpstream($Entry, $Attempt, $Parent, $ParentId, $UpstreamBranch, $null, $true)
      }
    }
    if ([WinGetGitHubRepositoryClient]::IsSyncForkBenignRefusal($PatchException)) {
      $Attempt.Result = 'Skipped'
      $Attempt['CooldownUntilUtc'] = $null
      Write-Warning "GitHub refused optional fork synchronization for '$($this.Owner)/$($this.Repository):$Reference' (HTTP $Status); skipping default-branch sync for this run and continuing with pinned branch creation."
      return $Attempt.Result
    }
    if ([WinGetGitHubRepositoryClient]::IsAmbiguousRequest($PatchException)) {
      $Attempt['CooldownUntilUtc'] = [DateTimeOffset]::UtcNow.AddSeconds(60)
      Write-Warning "Transient error during optional fork synchronization for '$($this.Owner)/$($this.Repository):$Reference'; cooling down for 60s and continuing with pinned branch creation."
      return 'Skipped'
    }
    throw $PatchException
  }

  [object[]] FindPullRequests([string]$HeadOwner, [string]$HeadBranch, [string]$BaseRef) {
    if ($HeadOwner -cnotmatch '\A[A-Za-z0-9]+(?:-[A-Za-z0-9]+)*\z') { throw 'Expected an explicit pull request head owner.' }
    $this.AssertRef($HeadBranch)
    $this.AssertRef($BaseRef)
    $Head = [Uri]::EscapeDataString("${HeadOwner}:${HeadBranch}")
    $Base = [Uri]::EscapeDataString($BaseRef)
    return @($this.Request("$($this.Endpoint)/pulls?state=all&head=$Head&base=$Base&per_page=100", 'Get', $null, 0) | Where-Object { $null -ne $_ })
  }

  hidden [hashtable] AssertAuthenticatedUser([object]$User) {
    $Login = $null
    $IdRaw = $null
    if ($User -is [Collections.IDictionary]) {
      foreach ($Entry in ([Collections.IDictionary]$User).GetEnumerator()) {
        if ($Entry.Key -is [string] -and $Entry.Key -ceq 'login') { $Login = $Entry.Value }
        elseif ($Entry.Key -is [string] -and $Entry.Key -ceq 'id') { $IdRaw = $Entry.Value }
      }
    } elseif ($null -ne $User) {
      $LoginProp = $User.PSObject.Properties['login']
      if ($null -ne $LoginProp) { $Login = $LoginProp.Value }
      $IdProp = $User.PSObject.Properties['id']
      if ($null -ne $IdProp) { $IdRaw = $IdProp.Value }
    }
    $Id = 0L
    $HasValidId = if ($IdRaw -is [int] -or $IdRaw -is [long] -or $IdRaw -is [int16] -or $IdRaw -is [uint32]) {
      $Id = [long]$IdRaw
      $Id -gt 0
    } elseif ($IdRaw -is [uint64]) {
      $IdRaw -gt 0 -and $IdRaw -le [uint64][long]::MaxValue -and [long]::TryParse($IdRaw.ToString([Globalization.CultureInfo]::InvariantCulture), [ref]$Id) -and $Id -gt 0
    } elseif ($IdRaw -is [string] -and $IdRaw -cmatch '\A[1-9][0-9]*\z') {
      [long]::TryParse($IdRaw, [Globalization.NumberStyles]::None, [Globalization.CultureInfo]::InvariantCulture, [ref]$Id) -and $Id -gt 0
    } else {
      $false
    }
    if ($Login -isnot [string] -or $Login -cnotmatch '\A[A-Za-z0-9]+(?:-[A-Za-z0-9]+)*(?:\[bot\])?\z' -or -not $HasValidId) {
      throw 'GitHub did not return the identity of the authenticated account.'
    }
    return @{ login = $Login; id = $Id }
  }

  [hashtable] GetAuthenticatedUser() {
    $User = $this.Request('https://api.github.com/user', 'Get', $null, -1)
    return $this.AssertAuthenticatedUser($User)
  }

  [hashtable] GetAuthenticatedUser([securestring]$Token) {
    $User = $this.RequestWithToken('https://api.github.com/user', 'Get', $null, -1, $Token)
    return $this.AssertAuthenticatedUser($User)
  }

  [object[]] FindPackagePullRequests([string]$PackageIdentifier, [string]$PackageVersion, [int]$Limit) {
    return $this.FindPackagePullRequests($PackageIdentifier, $PackageVersion, $Limit, $false)
  }

  [object[]] FindPackagePullRequests([string]$PackageIdentifier, [string]$PackageVersion, [int]$Limit, [bool]$FailOnTruncation) {
    if ($Limit -lt 1 -or $Limit -gt 100) { throw 'The pull request search limit must be between 1 and 100.' }
    $null = Get-WinGetGitHubPackagePath -PackageIdentifier $PackageIdentifier
    # Titles are search hints only; the caller must check exact changed paths.
    $Query = "repo:$($this.Owner)/$($this.Repository) is:pr is:open in:title `"$PackageIdentifier`" sort:updated-desc"
    if ($PackageVersion) {
      $null = Get-WinGetGitHubPackagePath -PackageIdentifier $PackageIdentifier -PackageVersion $PackageVersion
      $Query += " `"$PackageVersion`""
    }
    $Search = $this.Request("https://api.github.com/search/issues?q=$([Uri]::EscapeDataString($Query))&per_page=$Limit", 'Get', $null, -1)
    if ($Search.incomplete_results -isnot [bool] -or $Search.incomplete_results -or
      $null -eq $Search.total_count -or $Search.total_count -lt 0 -or $Search.items -isnot [array] -or
      $Search.items.Count -ne [Math]::Min($Limit, [long]$Search.total_count)) {
      throw 'GitHub returned incomplete package pull request search results.'
    }
    if ($FailOnTruncation -and [long]$Search.total_count -gt $Search.items.Count) {
      throw "GitHub pull request search results for '$PackageIdentifier' were truncated ($($Search.items.Count)/$($Search.total_count)); cannot confirm absence of blocking pull requests."
    }
    # Search hits can become stale between indexing and this read.
    $Seen = [Collections.Generic.HashSet[int]]::new()
    $Open = [Collections.Generic.List[object]]::new()
    foreach ($Item in $Search.items) {
      if (!$Item.pull_request -or [int]$Item.number -le 0 -or !$Seen.Add([int]$Item.number)) {
        throw 'GitHub returned an invalid or repeated package pull request search hit.'
      }
      if ($Item.state -ceq 'open') { $Open.Add($Item) }
      elseif ($Item.state -cne 'closed') { throw 'GitHub returned a search hit without a valid pull request state.' }
    }
    return $Open.ToArray()
  }

  hidden [string] PullRequestUri([int]$Number) {
    if ($Number -le 0) { throw 'Expected a positive pull request number.' }
    return "$($this.Endpoint)/pulls/$Number"
  }

  hidden [void] AssertPullRequest([object]$Pull, [int]$Number) {
    $Identity = $this.GetIdentity()
    if ($Pull.number -ne $Number -or $Pull.base.repo.id -ne $Identity.RepositoryId) {
      throw "Pull request #$Number does not match the configured repository and number."
    }
  }

  [object] GetPullRequest([int]$Number) {
    $Pull = $this.Request($this.PullRequestUri($Number), 'Get', $null, -1)
    $this.AssertPullRequest($Pull, $Number)
    return $Pull
  }

  [hashtable] CompareBranchFiles([string]$BaseRef, [string]$HeadOwner, [string]$HeadBranch) {
    $this.AssertRef($BaseRef)
    $this.AssertRef($HeadBranch)
    if ($HeadOwner -cnotmatch '\A[A-Za-z0-9]+(?:-[A-Za-z0-9]+)*\z') {
      throw 'Expected an explicit comparison head owner.'
    }
    $BaseSeg = [Uri]::EscapeDataString($BaseRef)
    $HeadSeg = [Uri]::EscapeDataString("${HeadOwner}:${HeadBranch}")
    $Comparison = $this.Request("$($this.Endpoint)/compare/${BaseSeg}...${HeadSeg}", 'Get', $null, -1)
    if ($null -eq $Comparison) {
      throw "GitHub comparison for '${BaseRef}...${HeadOwner}:${HeadBranch}' returned an empty response."
    }
    $Status = [string]$Comparison.status
    $AheadBy = [int]($Comparison.ahead_by ?? 0)
    $BehindBy = [int]($Comparison.behind_by ?? 0)
    if ($Status -cnotin 'ahead', 'diverged' -or $AheadBy -le 0) {
      throw "Branch '${HeadOwner}:${HeadBranch}' is not ahead of '${BaseRef}' (status '$Status', ahead_by $AheadBy)."
    }
    $Commits = @(if ($null -ne $Comparison.commits) { $Comparison.commits | Where-Object { $null -ne $_ } })
    if ($Commits.Count -eq 0) {
      throw "GitHub comparison for '${BaseRef}...${HeadOwner}:${HeadBranch}' returned no commits."
    }
    $HeadSha = [string]$Commits[-1].sha
    $this.AssertSha($HeadSha)
    $MergeBaseSha = if ($null -ne $Comparison.merge_base_commit) { [string]$Comparison.merge_base_commit.sha } else { '' }
    $this.AssertSha($MergeBaseSha)
    $RawFiles = @(if ($null -ne $Comparison.files) { $Comparison.files | Where-Object { $null -ne $_ } })
    if ($RawFiles.Count -eq 0 -or $RawFiles.Count -ge 300) {
      throw "GitHub comparison for '${BaseRef}...${HeadOwner}:${HeadBranch}' returned an empty or truncated file list ($($RawFiles.Count) file(s))."
    }
    $Names = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($File in $RawFiles) {
      if ($File.filename -isnot [string] -or [string]::IsNullOrWhiteSpace($File.filename) -or
        [string]::IsNullOrWhiteSpace([string]$File.status) -or -not $Names.Add($File.filename)) {
        throw "GitHub comparison for '${BaseRef}...${HeadOwner}:${HeadBranch}' returned an invalid or repeated file change."
      }
    }
    return @{
      Status        = $Status
      AheadBy       = $AheadBy
      BehindBy      = $BehindBy
      HeadSha       = $HeadSha
      BaseCommitSha = $MergeBaseSha
      Files         = $RawFiles
    }
  }

  [object[]] GetPullRequestFiles([int]$Number) {
    $Pull = $this.GetPullRequest($Number)
    $Expected = 0
    if (![int]::TryParse([string]$Pull.changed_files, [ref]$Expected) -or $Expected -lt 0 -or $Expected -gt 3000) {
      throw "Pull request #$Number does not have a verifiable full file count within GitHub's 3,000-file limit."
    }
    $this.AssertSha($Pull.head.sha)
    $this.AssertSha($Pull.base.sha)
    $Uri = $this.PullRequestUri($Number)
    $Files = [Collections.Generic.List[object]]::new($Expected)
    $Names = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    for ($Page = 1; $Page -eq 1 -or $Files.Count -lt $Expected; $Page++) {
      $Response = $this.Request("$Uri/files?per_page=100&page=$Page", 'Get', $null, -1)
      if ($null -eq $Response) { $Response = @() }
      $Batch = [object[]]$Response
      if ($Batch.Count -ne [Math]::Min(100, $Expected - $Files.Count)) {
        throw "Pull request #$Number returned an incomplete or changed file list."
      }
      foreach ($File in $Batch) {
        if ($File.filename -isnot [string] -or [string]::IsNullOrWhiteSpace($File.filename) -or
          [string]::IsNullOrWhiteSpace($File.status) -or !$Names.Add($File.filename)) {
          throw "Pull request #$Number returned an invalid or repeated file change."
        }
        $Files.Add($File)
      }
    }
    # The file-list endpoint has no revision parameter. Reject a list collected
    # while its head, base or file count changed.
    $Current = $this.GetPullRequest($Number)
    if ($Current.head.sha -cne $Pull.head.sha -or $Current.base.sha -cne $Pull.base.sha -or
      $Current.head.repo.id -ne $Pull.head.repo.id -or $Current.head.ref -cne $Pull.head.ref -or
      $Current.base.ref -cne $Pull.base.ref -or $Current.changed_files -ne $Expected) {
      throw "Pull request #$Number changed while reading its files."
    }
    return $Files.ToArray()
  }

  [hashtable] ReadPullRequestManifests([int]$Number, [string]$PackageIdentifier, [string]$PackageVersion) {
    $Pull = $this.GetPullRequest($Number)
    $this.AssertRef($Pull.base.ref)
    $this.AssertSha($Pull.base.sha)
    $this.AssertSha($Pull.head.sha)
    $HeadRepositoryId = [long]$Pull.head.repo.id
    $HeadName = [string]$Pull.head.repo.full_name
    if ($HeadRepositoryId -le 0 -or $HeadName -cnotmatch '\A[^/]+/[^/]+\z') {
      throw "Pull request #$Number did not provide an identifiable head repository."
    }
    $HeadOwner, $HeadRepository = $HeadName.Split('/')
    # Resolve a narrowly scoped child using the same credential service. Do
    # not follow PR-provided URLs or use ambient GitHub authentication.
    $HeadClient = [WinGetGitHubRepositoryClient]::new(@{
        Owner = $HeadOwner; Repository = $HeadRepository; Ref = $Pull.head.ref; ManifestPath = $this.ManifestPath
      }, $this.Credential, $this.SyncAttempts)
    try {
      if ($HeadClient.GetIdentity().RepositoryId -ne $HeadRepositoryId) {
        throw "Pull request #$Number head repository does not match its captured identity."
      }
      $Result = $HeadClient.ReadManifestsAt($PackageIdentifier, $PackageVersion, $Pull.head.sha)
      if ($Result.Status -ceq 'Found') {
        $Result.Provenance.PullRequestNumber = $Number
        $Result.Provenance.BaseRepositoryId = $this.RepositoryId
        $Result.Provenance.BaseRef = [string]$Pull.base.ref
        $Result.Provenance.BaseSha = [string]$Pull.base.sha
        $Result.Provenance.HeadRepositoryId = $HeadRepositoryId
        $Result.Provenance.HeadRef = [string]$Pull.head.ref
        $Result.Provenance.HeadSha = [string]$Pull.head.sha
        $Result.Provenance.ManifestPath = $this.ManifestPath
      }
      return $Result
    } finally { $HeadClient.Dispose() }
  }

  [object] ClosePullRequest([int]$Number) {
    $Pull = $this.GetPullRequest($Number)
    if ($Pull.state -ceq 'closed') { return $Pull }
    $Updated = $this.Request($this.PullRequestUri($Number), 'Patch', @{ state = 'closed' }, -1)
    $this.AssertPullRequest($Updated, $Number)
    if ($Updated.state -cne 'closed') { throw "GitHub did not close pull request #$Number." }
    return $Updated
  }

  hidden [void] AssertPullRequestMutable([object]$Pull, [int]$Number, [string]$ExpectedAuthor, [bool]$RequireEligibilityFlags, [string]$FieldLabel) {
    $State = $null
    if ($Pull -is [Collections.IDictionary]) {
      foreach ($Entry in ([Collections.IDictionary]$Pull).GetEnumerator()) {
        if ($Entry.Key -is [string] -and [string]::Equals($Entry.Key, 'state', [StringComparison]::Ordinal)) { $State = $Entry.Value; break }
      }
    } elseif ($null -ne $Pull) {
      $StateProp = $Pull.PSObject.Properties['state']
      if ($null -ne $StateProp) { $State = $StateProp.Value }
    }
    if ($State -isnot [string] -or -not [string]::Equals($State, 'open', [StringComparison]::Ordinal)) {
      throw "Pull request #$Number is not open and its $FieldLabel cannot be updated."
    }
    $HasDraft = $false; $Draft = $null
    $HasMerged = $false; $Merged = $null
    if ($Pull -is [Collections.IDictionary]) {
      foreach ($Entry in ([Collections.IDictionary]$Pull).GetEnumerator()) {
        if ($Entry.Key -is [string] -and $Entry.Key -ceq 'draft') { $HasDraft = $true; $Draft = $Entry.Value }
        elseif ($Entry.Key -is [string] -and $Entry.Key -ceq 'merged') { $HasMerged = $true; $Merged = $Entry.Value }
      }
    } else {
      $DraftProp = $Pull.PSObject.Properties['draft']
      if ($null -ne $DraftProp) { $HasDraft = $true; $Draft = $DraftProp.Value }
      $MergedProp = $Pull.PSObject.Properties['merged']
      if ($null -ne $MergedProp) { $HasMerged = $true; $Merged = $MergedProp.Value }
    }
    if ($RequireEligibilityFlags) {
      if (-not $HasDraft -or $Draft -isnot [bool] -or $Draft -or -not $HasMerged -or $Merged -isnot [bool] -or $Merged) {
        throw "Pull request #$Number must be affirmatively non-draft and unmerged before updating its $FieldLabel."
      }
    } else {
      if (($HasDraft -and ($Draft -isnot [bool] -or $Draft)) -or ($HasMerged -and ($Merged -isnot [bool] -or $Merged))) {
        throw "Pull request #$Number is draft or merged and its $FieldLabel cannot be updated."
      }
    }
    $HasUser = $false
    $UserObj = $null
    if ($Pull -is [Collections.IDictionary]) {
      foreach ($Entry in ([Collections.IDictionary]$Pull).GetEnumerator()) {
        if ($Entry.Key -is [string] -and [string]::Equals($Entry.Key, 'user', [StringComparison]::Ordinal)) { $HasUser = $true; $UserObj = $Entry.Value; break }
      }
    } elseif ($null -ne $Pull) {
      $UserProp = $Pull.PSObject.Properties['user']
      if ($null -ne $UserProp) { $HasUser = $true; $UserObj = $UserProp.Value }
    }
    $Login = $null
    if ($HasUser) {
      if ($UserObj -is [Collections.IDictionary]) {
        foreach ($Entry in ([Collections.IDictionary]$UserObj).GetEnumerator()) {
          if ($Entry.Key -is [string] -and [string]::Equals($Entry.Key, 'login', [StringComparison]::Ordinal)) { $Login = $Entry.Value; break }
        }
      } elseif ($null -ne $UserObj -and $UserObj -isnot [Array] -and $UserObj -isnot [string] -and $UserObj -isnot [ValueType]) {
        $LoginProp = $UserObj.PSObject.Properties['login']
        if ($null -ne $LoginProp) { $Login = $LoginProp.Value }
      }
      if ($Login -isnot [string] -or $Login -cnotmatch '\A[A-Za-z0-9]+(?:-[A-Za-z0-9]+)*(?:\[bot\])?\z') {
        throw "Pull request #$Number returned a malformed author identity."
      }
    }
    if (-not [string]::IsNullOrWhiteSpace($ExpectedAuthor)) {
      if (-not $HasUser -or -not [string]::Equals($Login, $ExpectedAuthor, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Pull request #$Number author no longer matches expected author '$ExpectedAuthor'."
      }
    }
  }

  hidden [void] AssertPullRequestTitleMutable([object]$Pull, [int]$Number, [string]$ExpectedAuthor, [bool]$RequireEligibilityFlags) {
    $this.AssertPullRequestMutable($Pull, $Number, $ExpectedAuthor, $RequireEligibilityFlags, 'title')
  }

  hidden static [string] ReadPullRequestBodyText([object]$Pull) {
    $Raw = $null
    if ($Pull -is [Collections.IDictionary]) {
      foreach ($Entry in ([Collections.IDictionary]$Pull).GetEnumerator()) {
        if ($Entry.Key -is [string] -and [string]::Equals($Entry.Key, 'body', [StringComparison]::Ordinal)) { $Raw = $Entry.Value; break }
      }
    } elseif ($null -ne $Pull) {
      $BodyProp = $Pull.PSObject.Properties['body']
      if ($null -ne $BodyProp) { $Raw = $BodyProp.Value }
    }
    if ($null -eq $Raw) { return '' }
    return ([string]$Raw).Replace("`r`n", "`n").Replace("`r", "`n")
  }

  hidden static [string] NormalizePullRequestBodyText([string]$Body) {
    if ($null -eq $Body) { return '' }
    $Normalized = $Body.Replace("`r`n", "`n").Replace("`r", "`n")
    $Count = 0
    foreach ($null in $Normalized.EnumerateRunes()) { $Count++ }
    if ($Count -gt 65536) {
      throw "Pull request body length ($Count characters) exceeds maximum allowed length (65536)."
    }
    return $Normalized
  }

  hidden [object] PatchPullRequestBody([int]$Number, [object]$Pull, [string]$NormalizedBody, [securestring]$Token) {
    $LiveBody = [WinGetGitHubRepositoryClient]::ReadPullRequestBodyText($Pull)
    if ($LiveBody -ceq $NormalizedBody) { return $Pull }
    $Updated = if ($null -ne $Token) {
      $this.RequestWithToken($this.PullRequestUri($Number), 'Patch', @{ body = $NormalizedBody }, -1, $Token)
    } else {
      $this.Request($this.PullRequestUri($Number), 'Patch', @{ body = $NormalizedBody }, -1)
    }
    $this.AssertPullRequest($Updated, $Number)
    $ReturnedBody = [WinGetGitHubRepositoryClient]::ReadPullRequestBodyText($Updated)
    if ($ReturnedBody -cne $NormalizedBody) { throw "GitHub did not return the requested body for pull request #$Number." }
    return $Updated
  }

  hidden [object] ApplyPullRequestBodyTransform([int]$Number, [scriptblock]$Transform, [securestring]$Token, [string]$ExpectedAuthor, [bool]$RequireEligibilityFlags) {
    if ($null -eq $Transform) { throw 'A pull request body transform scriptblock is required.' }
    $Pull = $this.GetPullRequest($Number)
    $this.AssertPullRequestMutable($Pull, $Number, $ExpectedAuthor, $RequireEligibilityFlags, 'body')
    $LiveBody = [WinGetGitHubRepositoryClient]::ReadPullRequestBodyText($Pull)
    $NextRaw = & $Transform $LiveBody $Pull
    if ($NextRaw -isnot [string]) {
      throw 'Pull request body transform must return a string.'
    }
    $NormalizedBody = [WinGetGitHubRepositoryClient]::NormalizePullRequestBodyText($NextRaw)
    return $this.PatchPullRequestBody($Number, $Pull, $NormalizedBody, $Token)
  }

  [object] SetPullRequestTitle([int]$Number, [string]$Title) {
    if ([string]::IsNullOrWhiteSpace($Title)) { throw 'A pull request title cannot be blank.' }
    $Pull = $this.GetPullRequest($Number)
    $this.AssertPullRequestTitleMutable($Pull, $Number, '', $false)
    if ($Pull.title -ceq $Title) { return $Pull }
    $Updated = $this.Request($this.PullRequestUri($Number), 'Patch', @{ title = $Title }, -1)
    $this.AssertPullRequest($Updated, $Number)
    if ($Updated.title -cne $Title) { throw "GitHub did not return the requested title for pull request #$Number." }
    return $Updated
  }

  [object] SetPullRequestTitle([int]$Number, [string]$Title, [string]$ExpectedAuthor) {
    if ([string]::IsNullOrWhiteSpace($Title)) { throw 'A pull request title cannot be blank.' }
    if ([string]::IsNullOrWhiteSpace($ExpectedAuthor)) { throw 'Expected a pull request author login.' }
    $Pull = $this.GetPullRequest($Number)
    $this.AssertPullRequestTitleMutable($Pull, $Number, $ExpectedAuthor, $true)
    if ($Pull.title -ceq $Title) { return $Pull }
    $Updated = $this.Request($this.PullRequestUri($Number), 'Patch', @{ title = $Title }, -1)
    $this.AssertPullRequest($Updated, $Number)
    if ($Updated.title -cne $Title) { throw "GitHub did not return the requested title for pull request #$Number." }
    return $Updated
  }

  [object] SetPullRequestTitle([int]$Number, [string]$Title, [securestring]$Token) {
    if ([string]::IsNullOrWhiteSpace($Title)) { throw 'A pull request title cannot be blank.' }
    if ($Token -isnot [securestring] -or !$Token.Length) {
      throw 'An explicit GitHub credential must supply a nonempty SecureString token.'
    }
    $Pull = $this.GetPullRequest($Number)
    $this.AssertPullRequestTitleMutable($Pull, $Number, '', $false)
    if ($Pull.title -ceq $Title) { return $Pull }
    $Updated = $this.RequestWithToken($this.PullRequestUri($Number), 'Patch', @{ title = $Title }, -1, $Token)
    $this.AssertPullRequest($Updated, $Number)
    if ($Updated.title -cne $Title) { throw "GitHub did not return the requested title for pull request #$Number." }
    return $Updated
  }

  [object] SetPullRequestTitle([int]$Number, [string]$Title, [securestring]$Token, [string]$ExpectedAuthor) {
    if ([string]::IsNullOrWhiteSpace($Title)) { throw 'A pull request title cannot be blank.' }
    if ($Token -isnot [securestring] -or !$Token.Length) {
      throw 'An explicit GitHub credential must supply a nonempty SecureString token.'
    }
    if ([string]::IsNullOrWhiteSpace($ExpectedAuthor)) { throw 'Expected a pull request author login.' }
    $Pull = $this.GetPullRequest($Number)
    $this.AssertPullRequestTitleMutable($Pull, $Number, $ExpectedAuthor, $true)
    if ($Pull.title -ceq $Title) { return $Pull }
    $Updated = $this.RequestWithToken($this.PullRequestUri($Number), 'Patch', @{ title = $Title }, -1, $Token)
    $this.AssertPullRequest($Updated, $Number)
    if ($Updated.title -cne $Title) { throw "GitHub did not return the requested title for pull request #$Number." }
    return $Updated
  }

  [object] SetPullRequestBody([int]$Number, [string]$Body) {
    $NormalizedBody = [WinGetGitHubRepositoryClient]::NormalizePullRequestBodyText($Body)
    $Pull = $this.GetPullRequest($Number)
    $this.AssertPullRequestMutable($Pull, $Number, '', $false, 'body')
    return $this.PatchPullRequestBody($Number, $Pull, $NormalizedBody, $null)
  }

  [object] SetPullRequestBody([int]$Number, [string]$Body, [string]$ExpectedAuthor) {
    if ([string]::IsNullOrWhiteSpace($ExpectedAuthor)) { throw 'Expected a pull request author login.' }
    $NormalizedBody = [WinGetGitHubRepositoryClient]::NormalizePullRequestBodyText($Body)
    $Pull = $this.GetPullRequest($Number)
    $this.AssertPullRequestMutable($Pull, $Number, $ExpectedAuthor, $true, 'body')
    return $this.PatchPullRequestBody($Number, $Pull, $NormalizedBody, $null)
  }

  [object] SetPullRequestBody([int]$Number, [string]$Body, [securestring]$Token) {
    if ($Token -isnot [securestring] -or !$Token.Length) {
      throw 'An explicit GitHub credential must supply a nonempty SecureString token.'
    }
    $NormalizedBody = [WinGetGitHubRepositoryClient]::NormalizePullRequestBodyText($Body)
    $Pull = $this.GetPullRequest($Number)
    $this.AssertPullRequestMutable($Pull, $Number, '', $false, 'body')
    return $this.PatchPullRequestBody($Number, $Pull, $NormalizedBody, $Token)
  }

  [object] SetPullRequestBody([int]$Number, [string]$Body, [securestring]$Token, [string]$ExpectedAuthor) {
    if ($Token -isnot [securestring] -or !$Token.Length) {
      throw 'An explicit GitHub credential must supply a nonempty SecureString token.'
    }
    if ([string]::IsNullOrWhiteSpace($ExpectedAuthor)) { throw 'Expected a pull request author login.' }
    $NormalizedBody = [WinGetGitHubRepositoryClient]::NormalizePullRequestBodyText($Body)
    $Pull = $this.GetPullRequest($Number)
    $this.AssertPullRequestMutable($Pull, $Number, $ExpectedAuthor, $true, 'body')
    return $this.PatchPullRequestBody($Number, $Pull, $NormalizedBody, $Token)
  }

  [object] UpdatePullRequestBody([int]$Number, [scriptblock]$Transform) {
    return $this.ApplyPullRequestBodyTransform($Number, $Transform, $null, '', $false)
  }

  [object] UpdatePullRequestBody([int]$Number, [scriptblock]$Transform, [string]$ExpectedAuthor) {
    if ([string]::IsNullOrWhiteSpace($ExpectedAuthor)) { throw 'Expected a pull request author login.' }
    return $this.ApplyPullRequestBodyTransform($Number, $Transform, $null, $ExpectedAuthor, $true)
  }

  [object] UpdatePullRequestBody([int]$Number, [scriptblock]$Transform, [securestring]$Token) {
    if ($Token -isnot [securestring] -or !$Token.Length) {
      throw 'An explicit GitHub credential must supply a nonempty SecureString token.'
    }
    return $this.ApplyPullRequestBodyTransform($Number, $Transform, $Token, '', $false)
  }

  [object] UpdatePullRequestBody([int]$Number, [scriptblock]$Transform, [securestring]$Token, [string]$ExpectedAuthor) {
    if ($Token -isnot [securestring] -or !$Token.Length) {
      throw 'An explicit GitHub credential must supply a nonempty SecureString token.'
    }
    if ([string]::IsNullOrWhiteSpace($ExpectedAuthor)) { throw 'Expected a pull request author login.' }
    return $this.ApplyPullRequestBodyTransform($Number, $Transform, $Token, $ExpectedAuthor, $true)
  }

  [object] OpenPullRequest([Collections.IDictionary]$Plan) {
    $Identity = $this.GetIdentity()
    $this.AssertSha($Plan['HeadSha'])
    if ([string]::IsNullOrWhiteSpace($Plan['Title']) -or $Plan['HeadRepository'] -cnotmatch '\A[A-Za-z0-9_.-]+\z' -or $Plan['HeadRepository'] -in '.', '..') {
      throw 'A pull request plan requires its title and explicit head repository.'
    }
    if ($Plan['HeadOwner'] -cnotmatch '\A[A-Za-z0-9]+(?:-[A-Za-z0-9]+)*\z') { throw 'Expected an explicit pull request head owner.' }
    $this.AssertRef($Plan['HeadBranch'])
    $this.AssertRef($Plan['BaseRef'])
    $Token = $this.GetToken()
    try {
      $Arguments = @{
        RepoOwner = $this.Owner; RepoName = $this.Repository; Head = "$($Plan['HeadOwner']):$($Plan['HeadBranch'])"
        HeadRepoName = $Plan['HeadRepository']; Base = $Plan['BaseRef']; ExpectedHeadSha = $Plan['HeadSha']
        Token = $Token; Title = $Plan['Title']; Body = [string]$Plan['Body']
      }
      if ($Plan['TestChanges']) { $Arguments.TestChanges = $Plan['TestChanges'] }
      $Pull = New-WinGetGitHubPullRequest @Arguments
      if ($Pull.base.repo.id -ne $Identity.RepositoryId) { throw 'The pull request does not match the configured repository ID.' }
      return $Pull
    } finally {
      $Token.Dispose()
    }
  }

  hidden static [int] GetHttpStatus([Exception]$Exception) {
    for ($Cause = $Exception; $Cause; $Cause = $Cause.InnerException) {
      $Response = ($Cause.PSObject.Properties['Response'])?.Value
      $Status = if ($Response) { ($Response.PSObject.Properties['StatusCode'])?.Value }
      $Status = $Status ?? ($Cause.PSObject.Properties['StatusCode'])?.Value
      if ($null -eq $Status -and $null -ne $Cause.Data -and $Cause.Data.Contains('GitHubError')) {
        $GhErr = $Cause.Data['GitHubError']
        if ($null -ne $GhErr) {
          $Status = [WinGetGitHubRepositoryClient]::GetErrorField($GhErr, 'StatusCode')
        }
      }
      if ($null -ne $Status) { return [int]$Status }
    }
    return 0
  }

  hidden static [object] GetErrorField([object]$Object, [string]$Name) {
    if ($null -eq $Object) { return $null }
    if ($Object -is [Collections.IDictionary]) {
      if (([Collections.IDictionary]$Object).Contains($Name)) { return ([Collections.IDictionary]$Object)[$Name] }
      return $null
    }
    $Prop = $Object.PSObject.Properties[$Name]
    if ($null -ne $Prop) { return $Prop.Value }
    return $null
  }

  hidden static [bool] IsTimeoutException([Exception]$Exception) {
    # Scan the complete exception chain for affirmative TimeoutException FIRST.
    # Real .NET HttpClient.Timeout throws TaskCanceledException(IsCancellationRequested=true)
    # wrapping TimeoutException, so checking CancellationToken before walking the chain misclassifies timeouts!
    for ($Cause = $Exception; $Cause; $Cause = $Cause.InnerException) {
      if ($Cause -is [TimeoutException]) { return $true }
    }
    $SawUnrequestedTaskCanceled = $false
    for ($Cause = $Exception; $Cause; $Cause = $Cause.InnerException) {
      if ($Cause -is [Threading.Tasks.TaskCanceledException]) {
        if ($Cause.CancellationToken.IsCancellationRequested) { return $false }
        $SawUnrequestedTaskCanceled = $true
      } elseif ($Cause -is [OperationCanceledException]) {
        return $false
      }
    }
    return $SawUnrequestedTaskCanceled
  }

  hidden static [string] GetErrorClassificationText([Exception]$Exception) {
    $Structured = [Collections.Generic.List[string]]::new()
    $Fallback = [Collections.Generic.List[string]]::new()
    for ($Cause = $Exception; $Cause; $Cause = $Cause.InnerException) {
      if ($null -ne $Cause.Data -and $Cause.Data.Contains('GitHubError')) {
        $GhErr = $Cause.Data['GitHubError']
        if ($null -ne $GhErr) {
          $GhMsg = [string]([WinGetGitHubRepositoryClient]::GetErrorField($GhErr, 'Message') ?? '')
          if (-not [string]::IsNullOrWhiteSpace($GhMsg)) { $Structured.Add($GhMsg) }
          $GhErrors = [WinGetGitHubRepositoryClient]::GetErrorField($GhErr, 'Errors')
          if ($null -ne $GhErrors) {
            foreach ($Item in @($GhErrors)) {
              $ItemMsg = if ($Item -is [string]) { $Item } else { [string]([WinGetGitHubRepositoryClient]::GetErrorField($Item, 'message') ?? [WinGetGitHubRepositoryClient]::GetErrorField($Item, 'Message') ?? '') }
              if (-not [string]::IsNullOrWhiteSpace($ItemMsg)) { $Structured.Add($ItemMsg) }
            }
          }
        }
      }
      if (-not [string]::IsNullOrWhiteSpace($Cause.Message)) {
        $Cleaned = [regex]::Replace($Cause.Message, '(?i)\AGitHub API request [A-Z]+ https?://\S+ failed:\s*HTTP\s+\d+[^|]*\|\s*', '')
        $Cleaned = [regex]::Replace($Cleaned, 'https?://\S+', '')
        if (-not [string]::IsNullOrWhiteSpace($Cleaned)) { $Fallback.Add($Cleaned.Trim()) }
      }
    }
    if ($Structured.Count -gt 0) { return ($Structured -join ' ') }
    return ($Fallback -join ' ')
  }

  hidden static [bool] IsRateLimitOrCancellation([Exception]$Exception) {
    $Status = [WinGetGitHubRepositoryClient]::GetHttpStatus($Exception)
    if ($Status -eq 429) { return $true }
    $IsTimeout = [WinGetGitHubRepositoryClient]::IsTimeoutException($Exception)
    for ($Cause = $Exception; $Cause; $Cause = $Cause.InnerException) {
      if ([string]::Equals($Cause.GetType().FullName, 'Dumplings.Networking.NetworkRateLimitException', [StringComparison]::Ordinal)) { return $true }
      if (-not $IsTimeout -and $Cause -is [OperationCanceledException]) { return $true }
      if ($null -ne $Cause.Data -and $Cause.Data.Contains('GitHubError')) {
        $GhErr = $Cause.Data['GitHubError']
        if ($null -ne $GhErr) {
          $IsRate = [bool]([WinGetGitHubRepositoryClient]::GetErrorField($GhErr, 'IsRateLimited') ?? $false) -or
            [bool]([WinGetGitHubRepositoryClient]::GetErrorField($GhErr, 'IsPrimaryRateLimit') ?? $false) -or
            [bool]([WinGetGitHubRepositoryClient]::GetErrorField($GhErr, 'IsSecondaryRateLimit') ?? $false)
          if ($IsRate) { return $true }
        }
      }
      if (-not [string]::IsNullOrWhiteSpace($Cause.Message) -and
        $Cause.Message -match '(?i)secondary rate limit|API rate limit exceeded|Too Many Requests|\bHTTP\s+429\b') {
        return $true
      }
    }
    return $false
  }

  hidden static [bool] IsSyncForkBenignRefusal([Exception]$Exception) {
    if ([WinGetGitHubRepositoryClient]::IsRateLimitOrCancellation($Exception)) { return $false }
    $Status = [WinGetGitHubRepositoryClient]::GetHttpStatus($Exception)
    if ($Status -eq 401) { return $false }
    if ($Status -in 403, 404) { return $true }
    if ($Status -eq 422) {
      $Text = [WinGetGitHubRepositoryClient]::GetErrorClassificationText($Exception)
      if ($Text -match '(?i)(?:^|[\s:|=])(?:git )?ref(?:erence)? (?:not found|does not exist)(?:[.\s|]|$)|not a fast[- ]forward|cannot fast[- ]forward|already up to date|protected branch|refusing to allow .+ to create or update workflow') {
        return $true
      }
    }
    return $false
  }

  hidden static [bool] IsMergeUpstreamBenignRefusal([Exception]$Exception) {
    if ([WinGetGitHubRepositoryClient]::IsRateLimitOrCancellation($Exception)) { return $false }
    $Status = [WinGetGitHubRepositoryClient]::GetHttpStatus($Exception)
    if ($Status -eq 409) { return $true }
    if ($Status -eq 422) {
      $Text = [WinGetGitHubRepositoryClient]::GetErrorClassificationText($Exception)
      if ($Text -match '(?i)merge conflict|cannot be synced|could not be synced|not a fork|cannot fast-forward|already up to date|no such branch') {
        return $true
      }
    }
    return $false
  }

  hidden static [bool] IsMergeUpstreamForceResettable([Exception]$Exception) {
    if ([WinGetGitHubRepositoryClient]::IsRateLimitOrCancellation($Exception)) { return $false }
    $Status = [WinGetGitHubRepositoryClient]::GetHttpStatus($Exception)
    if ($Status -eq 409) { return $true }
    if ($Status -eq 422) {
      $Text = [WinGetGitHubRepositoryClient]::GetErrorClassificationText($Exception)
      if ($Text -match '(?i)not a fork|no such branch|already up to date') { return $false }
      if ($Text -match '(?i)merge conflict|cannot be synced|could not be synced|cannot fast[- ]forward') {
        return $true
      }
    }
    return $false
  }

  hidden static [bool] IsNonFastForwardSyncError([Exception]$Exception) {
    if ([WinGetGitHubRepositoryClient]::IsRateLimitOrCancellation($Exception)) { return $false }
    if ([WinGetGitHubRepositoryClient]::GetHttpStatus($Exception) -ne 422) { return $false }
    $Text = [WinGetGitHubRepositoryClient]::GetErrorClassificationText($Exception)
    return ($Text -match '(?i)not a fast[- ]forward|cannot fast[- ]forward')
  }

  hidden static [bool] IsForceResetBenignRefusal([Exception]$Exception) {
    if ([WinGetGitHubRepositoryClient]::IsSyncForkBenignRefusal($Exception)) { return $true }
    if ([WinGetGitHubRepositoryClient]::IsRateLimitOrCancellation($Exception)) { return $false }
    if ([WinGetGitHubRepositoryClient]::GetHttpStatus($Exception) -eq 422) {
      $Text = [WinGetGitHubRepositoryClient]::GetErrorClassificationText($Exception)
      if ($Text -match '(?i)(?:git )?object does not exist') { return $true }
    }
    return $false
  }

  hidden static [bool] IsAmbiguousRequest([Exception]$Exception) {
    if ([WinGetGitHubRepositoryClient]::IsRateLimitOrCancellation($Exception)) { return $false }
    $Status = [WinGetGitHubRepositoryClient]::GetHttpStatus($Exception)
    if ($Status) { return ($Status -eq 408 -or ($Status -ge 500 -and $Status -lt 600)) }
    if ([WinGetGitHubRepositoryClient]::IsTimeoutException($Exception)) { return $true }
    for ($Cause = $Exception; $Cause; $Cause = $Cause.InnerException) {
      if ($Cause -is [Net.Http.HttpRequestException]) { return $true }
    }
    return $false
  }

  [void] Dispose() { $this.Credential = $null; $this.SyncAttempts = $null }
}

[NoRunspaceAffinity()]
class WinGetGitHubRepositoryReader {
  hidden [WinGetGitHubRepositoryClient]$Client
  WinGetGitHubRepositoryReader([WinGetGitHubRepositoryClient]$Client) { $this.Client = $Client }
  [hashtable] GetDescriptor() { return $this.Client.GetDescriptor() }
  [hashtable] GetIdentity() { return $this.Client.GetIdentity() }
  [hashtable] GetVersions([string]$PackageIdentifier) { return $this.Client.GetVersions($PackageIdentifier) }
  [hashtable] GetVersions([string]$PackageIdentifier, [Collections.IDictionary]$Options) { return $this.Client.GetVersions($PackageIdentifier, $Options) }
  [hashtable] ReadManifests([string]$PackageIdentifier, [string]$PackageVersion) { return $this.Client.ReadManifests($PackageIdentifier, $PackageVersion) }
  [hashtable] ReadManifests([string]$PackageIdentifier, [string]$PackageVersion, [Collections.IDictionary]$Snapshot) {
    return $this.Client.ReadManifests($PackageIdentifier, $PackageVersion, $Snapshot)
  }
}

[NoRunspaceAffinity()]
class WinGetGitHubRepositoryWriter {
  hidden [WinGetGitHubRepositoryClient]$Client
  WinGetGitHubRepositoryWriter([WinGetGitHubRepositoryClient]$Client) { $this.Client = $Client }
  [hashtable] GetDescriptor() { return $this.Client.GetDescriptor() }
  [hashtable] GetIdentity() { return $this.Client.GetIdentity() }
  [hashtable] GetHead([string]$Reference) { return $this.Client.GetHead($Reference) }
  [bool] IsPlanApplied([string]$Reference, [Collections.IDictionary]$Changes) { return $this.Client.IsPlanApplied($Reference, $Changes) }
  [hashtable] ReadManifestsAt([string]$PackageIdentifier, [string]$PackageVersion, [string]$Revision) {
    return $this.Client.ReadManifestsAt($PackageIdentifier, $PackageVersion, $Revision)
  }
  [hashtable] GetVersionsAt([string]$PackageIdentifier, [string]$Revision) {
    return $this.Client.GetVersionsAt($PackageIdentifier, $Revision)
  }
  [string[]] ReadVersionFiles([string]$PackageIdentifier, [string]$PackageVersion, [string]$Revision) {
    return $this.Client.ReadVersionFiles($PackageIdentifier, $PackageVersion, $Revision)
  }
  [void] CreateBranch([string]$Reference, [string]$Sha) { $this.Client.CreateBranch($Reference, $Sha) }
  [void] CreateBranchFromTarget([string]$Reference, [string]$Sha, [Collections.IDictionary]$Target, [string]$BaseRef) {
    $this.Client.CreateBranchFromTarget($Reference, $Sha, $Target, $BaseRef)
  }
  [string] GetPlanCommit([string]$Reference, [Collections.IDictionary]$Changes) { return $this.Client.GetPlanCommit($Reference, $Changes) }
  [string] Commit([string]$Reference, [string]$ExpectedSha, [Collections.IDictionary]$Changes) { return $this.Client.Commit($Reference, $ExpectedSha, $Changes) }
  [string] FastForward([string]$Reference, [Collections.IDictionary]$Upstream, [string]$BaseCommit) { return $this.Client.FastForward($Reference, $Upstream, $BaseCommit) }
  [string] FastForward([string]$Reference, [Collections.IDictionary]$Upstream, [string]$BaseCommit, [string]$UpstreamBranch) { return $this.Client.FastForward($Reference, $Upstream, $BaseCommit, $UpstreamBranch) }
}

[NoRunspaceAffinity()]
class WinGetGitHubRepositoryPullRequests {
  hidden [WinGetGitHubRepositoryClient]$Client
  WinGetGitHubRepositoryPullRequests([WinGetGitHubRepositoryClient]$Client) { $this.Client = $Client }
  [hashtable] GetDescriptor() { return $this.Client.GetDescriptor() }
  [hashtable] GetIdentity() { return $this.Client.GetIdentity() }
  [hashtable] GetHead([string]$Reference) { return $this.Client.GetHead($Reference) }
  [bool] IsPlanApplied([string]$Reference, [Collections.IDictionary]$Changes) { return $this.Client.IsPlanApplied($Reference, $Changes) }
  [hashtable] GetAuthenticatedUser() { return $this.Client.GetAuthenticatedUser() }
  [hashtable] GetAuthenticatedUser([securestring]$Token) { return $this.Client.GetAuthenticatedUser($Token) }
  [object[]] FindPackagePullRequests([string]$PackageIdentifier, [string]$PackageVersion, [int]$Limit) {
    return $this.Client.FindPackagePullRequests($PackageIdentifier, $PackageVersion, $Limit)
  }
  [object[]] FindPackagePullRequests([string]$PackageIdentifier, [string]$PackageVersion, [int]$Limit, [bool]$FailOnTruncation) {
    return $this.Client.FindPackagePullRequests($PackageIdentifier, $PackageVersion, $Limit, $FailOnTruncation)
  }
  [object] GetPullRequest([int]$Number) { return $this.Client.GetPullRequest($Number) }
  [hashtable] CompareBranchFiles([string]$BaseRef, [string]$HeadOwner, [string]$HeadBranch) {
    return $this.Client.CompareBranchFiles($BaseRef, $HeadOwner, $HeadBranch)
  }
  [object[]] GetPullRequestFiles([int]$Number) { return $this.Client.GetPullRequestFiles($Number) }
  [hashtable] ReadPullRequestManifests([int]$Number, [string]$PackageIdentifier, [string]$PackageVersion) {
    return $this.Client.ReadPullRequestManifests($Number, $PackageIdentifier, $PackageVersion)
  }
  [hashtable] ReadManifestsAt([string]$PackageIdentifier, [string]$PackageVersion, [string]$Revision) {
    return $this.Client.ReadManifestsAt($PackageIdentifier, $PackageVersion, $Revision)
  }
  [hashtable] GetVersionsAt([string]$PackageIdentifier, [string]$Revision) {
    return $this.Client.GetVersionsAt($PackageIdentifier, $Revision)
  }
  [string[]] ReadVersionFiles([string]$PackageIdentifier, [string]$PackageVersion, [string]$Revision) {
    return $this.Client.ReadVersionFiles($PackageIdentifier, $PackageVersion, $Revision)
  }
  [object] ClosePullRequest([int]$Number) { return $this.Client.ClosePullRequest($Number) }
  [object] SetPullRequestTitle([int]$Number, [string]$Title) { return $this.Client.SetPullRequestTitle($Number, $Title) }
  [object] SetPullRequestTitle([int]$Number, [string]$Title, [string]$ExpectedAuthor) { return $this.Client.SetPullRequestTitle($Number, $Title, $ExpectedAuthor) }
  [object] SetPullRequestTitle([int]$Number, [string]$Title, [securestring]$Token) { return $this.Client.SetPullRequestTitle($Number, $Title, $Token) }
  [object] SetPullRequestTitle([int]$Number, [string]$Title, [securestring]$Token, [string]$ExpectedAuthor) { return $this.Client.SetPullRequestTitle($Number, $Title, $Token, $ExpectedAuthor) }
  [object] SetPullRequestBody([int]$Number, [string]$Body) { return $this.Client.SetPullRequestBody($Number, $Body) }
  [object] SetPullRequestBody([int]$Number, [string]$Body, [string]$ExpectedAuthor) { return $this.Client.SetPullRequestBody($Number, $Body, $ExpectedAuthor) }
  [object] SetPullRequestBody([int]$Number, [string]$Body, [securestring]$Token) { return $this.Client.SetPullRequestBody($Number, $Body, $Token) }
  [object] SetPullRequestBody([int]$Number, [string]$Body, [securestring]$Token, [string]$ExpectedAuthor) { return $this.Client.SetPullRequestBody($Number, $Body, $Token, $ExpectedAuthor) }
  [object] UpdatePullRequestBody([int]$Number, [scriptblock]$Transform) { return $this.Client.UpdatePullRequestBody($Number, $Transform) }
  [object] UpdatePullRequestBody([int]$Number, [scriptblock]$Transform, [string]$ExpectedAuthor) { return $this.Client.UpdatePullRequestBody($Number, $Transform, $ExpectedAuthor) }
  [object] UpdatePullRequestBody([int]$Number, [scriptblock]$Transform, [securestring]$Token) { return $this.Client.UpdatePullRequestBody($Number, $Transform, $Token) }
  [object] UpdatePullRequestBody([int]$Number, [scriptblock]$Transform, [securestring]$Token, [string]$ExpectedAuthor) { return $this.Client.UpdatePullRequestBody($Number, $Transform, $Token, $ExpectedAuthor) }
  [object[]] FindPullRequests([string]$HeadOwner, [string]$HeadBranch, [string]$BaseRef) { return $this.Client.FindPullRequests($HeadOwner, $HeadBranch, $BaseRef) }
  [object] OpenPullRequest([Collections.IDictionary]$Plan) { return $this.Client.OpenPullRequest($Plan) }
}

function New-WinGetGitHubRepositoryDefinition {
  <#
  .SYNOPSIS
    Define read, write and pull request capabilities for one GitHub repository.
  .OUTPUTS
    A Core runtime definition. Bind credential.token and configure Owner, Repository, optional Ref, and ManifestPath.
    All three interfaces share one owned client. Activation performs no requests.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Defines callbacks without activating them.')]
  [CmdletBinding()]
  [OutputType([hashtable])]
  param ()

  @{
    Id = 'WinGet.Repository.GitHub'
    Requires = @{ 'credential.token' = $null }
    Provides = @('winget.repository.read', 'winget.repository.write', 'winget.repository.pull-request')
    Apply = {
      param ($Context, $Config)
      $Attempts = [Collections.Concurrent.ConcurrentDictionary[string, object]]::new([StringComparer]::Ordinal)
      $Storage = Get-Variable -Name DumplingsStorage -Scope Global -ValueOnly -ErrorAction Ignore
      if ($Storage -is [hashtable] -and $Storage.IsSynchronized) {
        $Key = '__DumplingsWinGetForkSync'
        $Initialize = {
          if (!$Storage.ContainsKey($Key)) { $Storage[$Key] = $Attempts }
        }
        if (Get-Command Use-Monitor -CommandType Function, Alias -ErrorAction Ignore) {
          Use-Monitor -InputObject $Storage.SyncRoot -ScriptBlock $Initialize
        } else {
          # Standalone Core hosts need not import the runner's synchronization commands.
          [Threading.Monitor]::Enter($Storage.SyncRoot)
          try { & $Initialize } finally { [Threading.Monitor]::Exit($Storage.SyncRoot) }
        }
        $Attempts = $Storage[$Key]
      }
      $Client = [WinGetGitHubRepositoryClient]::new($Config, $Context.Services['credential.token'], $Attempts)
      $Context.Scope.Own($Client)
      $Context.Provide('winget.repository.read', [WinGetGitHubRepositoryReader]::new($Client))
      $Context.Provide('winget.repository.write', [WinGetGitHubRepositoryWriter]::new($Client))
      $Context.Provide('winget.repository.pull-request', [WinGetGitHubRepositoryPullRequests]::new($Client))
    }
  }
}

Export-ModuleMember -Function New-WinGetGitHubRepositoryDefinition
