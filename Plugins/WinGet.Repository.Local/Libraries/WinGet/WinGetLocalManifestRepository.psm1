#Requires -Version 7.6
# SPDX-License-Identifier: Apache-2.0

class WinGetLocalManifestRepository : IDisposable {
  hidden [string]$RootPath
  hidden [object]$FindPackage
  hidden [object]$ListVersions
  hidden [object]$ReadDocuments

  WinGetLocalManifestRepository([string]$RootPath, [Collections.IDictionary]$RepositoryIo = $null) {
    $this.RootPath = $RootPath
    $this.FindPackage = if ($RepositoryIo -and $RepositoryIo['GetPackagePath']) { $RepositoryIo['GetPackagePath'] } else { Get-Command -Name Get-WinGetLocalPackagePath -ErrorAction Stop }
    $this.ListVersions = if ($RepositoryIo -and $RepositoryIo['GetPackageVersion']) { $RepositoryIo['GetPackageVersion'] } else { Get-Command -Name Get-WinGetLocalPackageVersion -ErrorAction Stop }
    $this.ReadDocuments = if ($RepositoryIo -and $RepositoryIo['ReadManifests']) { $RepositoryIo['ReadManifests'] } else { Get-Command -Name Read-WinGetLocalManifests -ErrorAction Stop }
  }

  hidden [string] GetRootPath() {
    if (!$this.RootPath) { throw [ObjectDisposedException]::new('WinGet manifest repository') }
    return $this.RootPath
  }

  [string[]] GetVersions([string]$PackageIdentifier) {
    $Root = $this.GetRootPath()
    $Path = & $this.FindPackage -RootPath $Root -PackageIdentifier $PackageIdentifier
    if (!(Test-Path -LiteralPath $Path -PathType Container)) { return @() }
    $Versions = & $this.ListVersions -RootPath $Root -PackageIdentifier $PackageIdentifier
    return ($Versions ?? @())
  }

  [Collections.IDictionary] ReadManifests([string]$PackageIdentifier, [string]$PackageVersion) {
    $Root = $this.GetRootPath()
    if ([string]::IsNullOrWhiteSpace($PackageVersion) -or $PackageVersion -cne $PackageVersion.Trim() -or $PackageVersion.EndsWith('.')) {
      throw 'The package version must be a nonempty version directory name without surrounding whitespace or a trailing dot.'
    }
    return (& $this.ReadDocuments -RootPath $Root -PackageIdentifier $PackageIdentifier -PackageVersion $PackageVersion)
  }

  [void] Dispose() {
    $this.RootPath = $null
    $this.FindPackage = $this.ListVersions = $this.ReadDocuments = $null
  }
}

function New-WinGetLocalManifestRepositoryDefinition {
  <#
  .SYNOPSIS
    Define a runspace-owned, read-only local provider of winget.manifest-repository.
  .PARAMETER RootPath
    Absolute path to the trusted manifests directory. If omitted here, supply RootPath in the instance configuration.
  .PARAMETER Id
    Instance ID for explicit Core service binding. Defaults to WinGet.Repository.Local.
  .OUTPUTS
    A definition for Start-DumplingsPluginRuntime. Its repository is created during activation and disposed during teardown.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Constructs a definition without activating it.')]
  [CmdletBinding()]
  [OutputType([hashtable])]
  param (
    [ValidateNotNullOrEmpty()][string]$RootPath,
    [ValidatePattern('\A[A-Za-z][A-Za-z0-9.-]*\z')]
    [ArgumentCompleter({
      param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
      $Prefix = if ($null -eq $wordToComplete) { '' } else { $wordToComplete.Trim("'", '"') }
      $Ids = [ordered]@{
        'WinGet.Repository.Local' = 'Default local WinGet manifest repository instance ID'
      }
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
              if ($NameVal -ilike '*WinGet.Repository*' -and -not $Ids.Contains($IdVal)) {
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
    })]
    [string]$Id = 'WinGet.Repository.Local'
  )

  $Config = @{}
  if ($PSBoundParameters.ContainsKey('RootPath')) { $Config.RootPath = $RootPath }
  @{
    Id = $Id; Provides = @('winget.manifest-repository'); Config = $Config
    Apply = {
      param($Context, $Config)
      $Path = $Config['RootPath']
      if ($Config.get_Count() -ne 1 -or $Path -isnot [string] -or ![IO.Path]::IsPathFullyQualified($Path)) {
        throw 'WinGet.Repository.Local requires only RootPath, an absolute manifests directory.'
      }
      $Directory = Get-Item -LiteralPath $Path -ErrorAction Stop
      if ($Directory -isnot [IO.DirectoryInfo]) { throw "Manifest repository root is not a filesystem directory: $Path" }
      $RepositoryIo = if ($Context.Services.ContainsKey('winget.local-repo-io')) { $Context.Services['winget.local-repo-io'] } else { $null }
      $Repository = [WinGetLocalManifestRepository]::new($Directory.FullName, $RepositoryIo)
      $Context.Items['Repository'] = $Repository
      $Context.Effect({ param($Instance) { param($Instance) $Instance.Items['Repository'].Dispose() } })
      $Context.Provide('winget.manifest-repository', $Repository)
    }
  }
}

[NoRunspaceAffinity()]
class WinGetLocalRepositoryReader : IDisposable {
  hidden [string]$Root
  hidden [hashtable]$Identity
  hidden [guid]$SnapshotOwner = [guid]::NewGuid()
  hidden [int]$StaleWarningDays = 0
  hidden [object]$StalenessLock = [object]::new()
  hidden [bool]$StalenessChecked = $false

  WinGetLocalRepositoryReader([Collections.IDictionary]$Config, [string]$BasePath) {
    foreach ($Key in $Config.get_Keys()) {
      if ($Key -cnotin 'Path', 'ManifestPath', 'StaleWarningDays') { throw "Unknown local repository setting '$Key'." }
    }
    $Path = $Config['Path']
    if ($Path -isnot [string] -or [string]::IsNullOrWhiteSpace($Path)) { throw 'A local repository requires Path.' }
    $ManifestPath = $Config['ManifestPath']
    if ($ManifestPath -isnot [string]) { throw 'A local repository requires ManifestPath, which may be empty.' }
    $ManifestPath = $ManifestPath.Replace('\', '/')
    if ($ManifestPath -ceq '.') { $ManifestPath = '' }
    if ($ManifestPath -match '\A/|//|[<>:"|?*\p{Cc}]|(?:\A|/)(?:\.{1,2}|[^/]*[. ])(?:/|\z)|/\z') {
      throw 'ManifestPath must be relative to the repository and contain no traversal segments.'
    }
    if ($Config.Contains('StaleWarningDays')) {
      $RawDays = $Config['StaleWarningDays']
      if ($null -eq $RawDays -or $RawDays -is [bool] -or
        -not ($RawDays -is [int] -or $RawDays -is [long] -or $RawDays -is [short] -or $RawDays -is [byte]) -or
        [long]$RawDays -lt 1 -or [long]$RawDays -gt 36500) {
        throw 'StaleWarningDays must be an integer between 1 and 36500.'
      }
      $this.StaleWarningDays = [int]$RawDays
    }
    $Path = [IO.Path]::GetFullPath($Path, $BasePath)
    $this.Root = if ($ManifestPath) { [IO.Path]::GetFullPath($ManifestPath, $Path) } else { $Path }
    $this.Identity = @{ Kind = 'Local'; RepositoryId = $Path; Path = $Path; ManifestPath = $ManifestPath }
  }

  [hashtable] GetDescriptor() {
    if (!$this.Root) { throw [ObjectDisposedException]::new('Local WinGet repository') }
    return $this.Identity.Clone()
  }

  [hashtable] GetIdentity() {
    if (!$this.Root) { throw [ObjectDisposedException]::new('Local WinGet repository') }
    return $this.Identity.Clone()
  }

  hidden [void] WarnIfStale() {
    if ($this.StaleWarningDays -le 0) { return }
    $Self = $this
    $Claim = {
      if ($Self.StalenessChecked) { return $false }
      $Self.StalenessChecked = $true
      return $true
    }
    $ShouldCheck = if (Get-Command Use-Monitor -ErrorAction Ignore) {
      Use-Monitor -InputObject $this.StalenessLock -ScriptBlock $Claim
    } else {
      [Threading.Monitor]::Enter($this.StalenessLock)
      try { & $Claim } finally { [Threading.Monitor]::Exit($this.StalenessLock) }
    }
    if (-not $ShouldCheck) { return }
    $RepoPath = [string]$this.Identity.Path
    if ([string]::IsNullOrWhiteSpace($RepoPath) -or -not (Test-Path -LiteralPath (Join-Path $RepoPath '.git'))) { return }
    $Proc = $null
    try {
      $Psi = [Diagnostics.ProcessStartInfo]::new()
      $Psi.FileName = 'git'
      $Psi.UseShellExecute = $false
      $Psi.RedirectStandardOutput = $true
      $Psi.RedirectStandardError = $true
      $Psi.CreateNoWindow = $true
      $Psi.Environment['GIT_NO_LAZY_FETCH'] = '1'
      $Psi.Environment['GIT_TERMINAL_PROMPT'] = '0'
      foreach ($Arg in @('-C', $RepoPath, 'log', '-1', '--format=%ct')) { $null = $Psi.ArgumentList.Add($Arg) }
      $Proc = [Diagnostics.Process]::Start($Psi)
      if ($null -eq $Proc) { return }
      $OutTask = $Proc.StandardOutput.ReadToEndAsync()
      $ErrTask = $Proc.StandardError.ReadToEndAsync()
      if (-not $Proc.WaitForExit(5000)) {
        try { $Proc.Kill($true) } catch { $null = $_ }
        return
      }
      $null = $OutTask.Wait(1000)
      $null = $ErrTask.Wait(1000)
      if ($Proc.ExitCode -ne 0) { return }
      $Epoch = 0L
      if ([long]::TryParse($OutTask.Result.Trim(), [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture, [ref]$Epoch)) {
        $AgeDays = ([DateTimeOffset]::UtcNow - [DateTimeOffset]::FromUnixTimeSeconds($Epoch)).TotalDays
        if ($AgeDays -gt $this.StaleWarningDays) {
          Write-Warning "Local WinGet repository '$RepoPath' HEAD is $([Math]::Floor($AgeDays)) day(s) old (threshold: $($this.StaleWarningDays) day(s)); run 'git -C `"$RepoPath`" pull' to refresh."
        }
      }
    } catch {
      $null = $_
    } finally {
      if ($null -ne $Proc) { $Proc.Dispose() }
    }
  }

  hidden [IO.DirectoryInfo] Directory([string]$Path) {
    $Item = $null
    try { $Item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop }
    catch [Management.Automation.ItemNotFoundException] { return $null }
    if ($Item -isnot [IO.DirectoryInfo]) { throw "Manifest repository path is not a directory: $Path" }
    if ($Path -ne $this.Root -and ($Item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
      throw "A package directory must not be a symbolic link or junction: $Path"
    }
    return $Item
  }

  hidden [IO.DirectoryInfo] Package([string]$PackageIdentifier) {
    $Relative = Get-WinGetLocalPackagePath -PackageIdentifier $PackageIdentifier
    $Current = $this.Root
    $Item = $null
    foreach ($Part in ($Relative -split '[\\/]')) {
      $Current = [IO.Path]::Combine($Current, $Part)
      $Item = $this.Directory($Current)
      if ($null -eq $Item) { return $null }
    }
    return $Item
  }

  [hashtable] GetVersions([string]$PackageIdentifier, [Collections.IDictionary]$Options) {
    return $this.GetVersions($PackageIdentifier)
  }

  [hashtable] GetVersions([string]$PackageIdentifier) {
    $RepositoryIdentity = $this.GetIdentity()
    $null = Get-WinGetLocalPackagePath -PackageIdentifier $PackageIdentifier
    if (!$this.Directory($this.Root)) { return @{ Status = 'MissingLocalRoot'; Versions = [string[]]@(); Provenance = $null } }
    $this.WarnIfStale()
    $Package = $this.Package($PackageIdentifier)
    if (!$Package) { return @{ Status = 'PackageNotFound'; Versions = [string[]]@(); Provenance = $null } }
    $Versions = @(foreach ($Entry in (Get-ChildItem -LiteralPath $Package.FullName -Directory -Force -ErrorAction Stop)) {
        # A child namespace for a longer identifier is not a release directory.
        $null = $this.Directory($Entry.FullName)
        $Files = @(Get-WinGetLocalManifests -PackageIdentifier $PackageIdentifier -Path $Entry.FullName)
        if ($Files.Count -and (@($Files | ForEach-Object Name) -ccontains "${PackageIdentifier}.yaml")) { $Entry.Name }
        elseif ($Files.Count) { throw "Incomplete local manifest set for '$PackageIdentifier' in '$($Entry.Name)'." }
      })
    if (!$Versions.Count) { return @{ Status = 'PackageNotFound'; Versions = [string[]]@(); Provenance = $null } }
    $SortedVersions = [string[]]@($Versions | Sort-Object -Property { [WinGetVersion]$_ } -Stable)
    return @{
      Status = 'Found'; Versions = $SortedVersions
      Provenance = @{ Identity = $RepositoryIdentity; PackageIdentifier = $PackageIdentifier }
      Snapshot = @{ Owner = $this.SnapshotOwner; PackageIdentifier = $PackageIdentifier; Versions = $SortedVersions.Clone() }
    }
  }

  [hashtable] ReadManifests([string]$PackageIdentifier, [string]$PackageVersion, [Collections.IDictionary]$Snapshot) {
    if (!$Snapshot -or $Snapshot['Owner'] -ne $this.SnapshotOwner -or $Snapshot['PackageIdentifier'] -cne $PackageIdentifier) {
      throw 'Use the version listing snapshot from this repository reader for the same package.'
    }
    if ($PackageVersion -cnotin $Snapshot['Versions']) { return @{ Status = 'VersionNotFound'; Documents = $null; Provenance = $null } }
    # Worktree content is mutable. Preserve listing membership but report the
    # bytes actually read rather than treating local HEAD as a snapshot.
    $Result = $this.ReadManifests($PackageIdentifier, $PackageVersion)
    if ($Result.Status -cne 'Found') { throw "Local version '$PackageVersion' disappeared after listing. List versions again." }
    return $Result
  }

  [hashtable] ReadManifests([string]$PackageIdentifier, [string]$PackageVersion) {
    $RepositoryIdentity = $this.GetIdentity()
    if ([string]::IsNullOrWhiteSpace($PackageVersion) -or $PackageVersion -cne $PackageVersion.Trim() -or $PackageVersion.EndsWith('.')) {
      throw 'The package version must be a version directory name without surrounding whitespace or a trailing dot.'
    }
    $null = Get-WinGetLocalPackagePath -PackageIdentifier $PackageIdentifier -PackageVersion $PackageVersion
    if (!$this.Directory($this.Root)) { return @{ Status = 'MissingLocalRoot'; Documents = $null; Provenance = $null } }
    $this.WarnIfStale()
    $Package = $this.Package($PackageIdentifier)
    if (!$Package) { return @{ Status = 'PackageNotFound'; Documents = $null; Provenance = $null } }
    $Version = $this.Directory([IO.Path]::Combine($Package.FullName, $PackageVersion))
    if (!$Version) {
      $Status = $this.GetVersions($PackageIdentifier).Status
      return @{ Status = ($Status -eq 'Found' ? 'VersionNotFound' : $Status); Documents = $null; Provenance = $null }
    }
    $Content = [ordered]@{ Version = $null; Installer = $null; Locale = [ordered]@{} }
    $Hashes = [ordered]@{}
    $LocalePattern = [regex]::new("\A$([regex]::Escape($PackageIdentifier))\.locale\.(.+)\.yaml\z")
    foreach ($File in @(Get-WinGetLocalManifests -PackageIdentifier $PackageIdentifier -Path $Version.FullName | Sort-Object Name)) {
      if ($File.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "A manifest must not be a symbolic link: $($File.Name)" }
      # Hash and decode the same bytes so untracked and modified files have accurate provenance.
      $Bytes = [IO.File]::ReadAllBytes($File.FullName)
      $Hashes[$File.Name] = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Bytes))
      $Reader = [IO.StreamReader]::new([IO.MemoryStream]::new($Bytes), [Text.UTF8Encoding]::new($false, $true), $true)
      $Raw = $null
      try { $Raw = $Reader.ReadToEnd() } finally { $Reader.Dispose() }
      if ([string]::IsNullOrWhiteSpace($Raw)) { throw "Local manifest '$($File.Name)' is empty." }
      if ($File.Name -ceq "${PackageIdentifier}.yaml") { $Content.Version = $Raw }
      elseif ($File.Name -ceq "${PackageIdentifier}.installer.yaml") { $Content.Installer = $Raw }
      else {
        $Locale = $LocalePattern.Match($File.Name)
        if ($Locale.Success) { $Content.Locale.Add($Locale.Groups[1].Value, $Raw) }
      }
    }
    if (!$Hashes.Count -and $this.GetVersions($PackageIdentifier).Status -eq 'PackageNotFound') {
      return @{ Status = 'PackageNotFound'; Documents = $null; Provenance = $null }
    }
    if ([string]::IsNullOrWhiteSpace($Content.Version)) { throw "Incomplete local manifest set for '$PackageIdentifier' in '$PackageVersion'." }
    $Model = ConvertFrom-WinGetManifestYaml -Content $Content
    if ($Model.PackageIdentifier -cne $PackageIdentifier -or $Model.PackageVersion -cne $PackageVersion) {
      throw "The local manifest identity does not match '$PackageIdentifier' version '$PackageVersion'."
    }
    return @{
      Status = 'Found'; Documents = $Content
      Provenance = @{ Identity = $RepositoryIdentity; PackageIdentifier = $PackageIdentifier; PackageVersion = $PackageVersion; FileHashes = $Hashes }
    }
  }

  [void] Dispose() { $this.Root = $null; $this.Identity = $null }
}

function New-WinGetLocalRepositoryDefinition {
  <#
  .SYNOPSIS
    Define a local winget.repository.read service without accessing its directory.
  .PARAMETER BasePath
    Absolute directory used to resolve relative repository paths. Preset loaders pass the preset directory.
  .OUTPUTS
    A Core runtime definition. Set Path and ManifestPath in the instance configuration.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Defines callbacks without activating them.')]
  [CmdletBinding()]
  [OutputType([hashtable])]
  param ([string]$BasePath = $PWD.ProviderPath)

  $BasePath = [IO.Path]::GetFullPath($BasePath)
  @{
    Id = 'WinGet.Repository.Local'; Provides = @('winget.repository.read')
    Apply = {
      param ($Context, $Config)
      $Directory = $Context.GetConfigDirectory('/Path')
      $Reader = [WinGetLocalRepositoryReader]::new($Config, ($Directory ? $Directory : $BasePath))
      $Context.Scope.Own($Reader)
      $Context.Provide('winget.repository.read', $Reader)
    }.GetNewClosure()
  }
}

Export-ModuleMember -Function New-WinGetLocalManifestRepositoryDefinition, New-WinGetLocalRepositoryDefinition
