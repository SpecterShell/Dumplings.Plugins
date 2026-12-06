#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

function Get-WinGetGitHubTransportUrl {
  param ([Collections.IDictionary]$Identity)

  $Owner = $Identity['Owner']
  $Repository = $Identity['Repository']
  $Id = 0L
  if ($Owner -isnot [string] -or $Owner -cnotmatch '\A[A-Za-z0-9]+(?:-[A-Za-z0-9]+)*\z' -or
    $Repository -isnot [string] -or $Repository -cnotmatch '\A[A-Za-z0-9_.-]+\z' -or $Repository -in '.', '..' -or
    ![long]::TryParse($Identity['RepositoryId'], [ref]$Id) -or $Id -le 0) {
    throw 'Git branch transport requires a resolved GitHub repository identity.'
  }
  "https://github.com/$Owner/$Repository.git"
}

function Get-WinGetGitHubGitStartInfo {
  param ([string]$Git, [string]$Workspace, [string[]]$Arguments, [string[]]$Urls, [string]$Authorization)

  $StartInfo = [Diagnostics.ProcessStartInfo]::new($Git)
  $StartInfo.WorkingDirectory = $Workspace
  $StartInfo.UseShellExecute = $false
  $StartInfo.CreateNoWindow = $true
  $StartInfo.RedirectStandardInput = $true
  $StartInfo.RedirectStandardOutput = $true
  $StartInfo.RedirectStandardError = $true
  $StartInfo.StandardOutputEncoding = [Text.Encoding]::UTF8
  foreach ($Argument in $Arguments) { $StartInfo.ArgumentList.Add($Argument) }

  # In particular, don't inherit Git config, trace sinks, askpass, proxies or TLS overrides.
  $Environment = $StartInfo.Environment
  $Environment.Clear()
  foreach ($Name in 'PATH', 'SystemRoot', 'WINDIR', 'COMSPEC', 'PATHEXT', 'TEMP', 'TMP', 'TMPDIR') {
    $Value = [Environment]::GetEnvironmentVariable($Name)
    if ($Value) { $Environment[$Name] = $Value }
  }
  $Environment['HOME'] = $Workspace
  $Environment['LC_ALL'] = 'C'
  $Environment['GIT_CONFIG_NOSYSTEM'] = '1'
  $Environment['GIT_CONFIG_GLOBAL'] = [IO.Path]::Combine($Workspace, 'no-global-config')
  $Environment['GIT_TERMINAL_PROMPT'] = '0'
  $Environment['GIT_ALLOW_PROTOCOL'] = 'https'
  $Config = [ordered]@{
    'core.hooksPath'       = [IO.Path]::Combine($Workspace, 'no-hooks')
    'credential.helper'    = ''
    'http.followRedirects' = 'false'
  }
  if ($Authorization) {
    foreach ($Url in $Urls) { $Config["http.$Url/.extraHeader"] = $Authorization }
  } else {
    $Environment['GIT_NO_LAZY_FETCH'] = '1'
  }
  $Index = 0
  foreach ($Entry in $Config.GetEnumerator()) {
    $Environment["GIT_CONFIG_KEY_$Index"] = $Entry.Key
    $Environment["GIT_CONFIG_VALUE_$Index"] = $Entry.Value
    $Index++
  }
  $Environment['GIT_CONFIG_COUNT'] = [string]$Index
  $StartInfo
}

function Invoke-WinGetGitHubGitProcess {
  param (
    [Diagnostics.ProcessStartInfo]$StartInfo,
    [string]$Stage,
    [Diagnostics.Stopwatch]$Clock,
    [int]$TimeoutSeconds,
    [Threading.CancellationToken]$CancellationToken
  )

  $CancellationToken.ThrowIfCancellationRequested()
  if ($Clock.Elapsed.TotalSeconds -ge $TimeoutSeconds) { throw "Git branch transport timed out during $Stage." }
  $Process = [Diagnostics.Process]::Start($StartInfo)
  try {
    $Process.StandardInput.Close()
    $Output = $Process.StandardOutput.ReadToEndAsync()
    # Discard stderr. Error output from a native client/server is not safe to log with credentials in use.
    $Drain = $Process.StandardError.BaseStream.CopyToAsync([IO.Stream]::Null)
    while ($true) {
      $CancellationToken.ThrowIfCancellationRequested()
      if ($Clock.Elapsed.TotalSeconds -ge $TimeoutSeconds) { throw "Git branch transport timed out during $Stage." }
      if ($Process.WaitForExit(100) -and [Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($Output, $Drain), 100)) { break }
    }
    if ($Process.ExitCode -ne 0) { throw "Git branch transport failed during $Stage (exit code $($Process.ExitCode))." }
    $Output.GetAwaiter().GetResult()
  } finally {
    try {
      if (!$Process.HasExited) {
        try { $Process.Kill($true) } catch [InvalidOperationException] { if (!$Process.HasExited) { throw } }
        $null = $Process.WaitForExit(4000)
      }
    } finally {
      $Process.Dispose()
    }
  }
}

function Invoke-WinGetGitHubBranchTransport {
  <#
  .SYNOPSIS
    Create a new GitHub fork topic branch at a pinned upstream commit.
  .DESCRIPTION
    Use only after the GitHub reference API cannot address the upstream object in the fork.
    Fetches in a disposable bare workspace. Never updates an existing ref or retries a push.
    The caller resolves repository identities and verifies their GitHub fork relationship.
  .PARAMETER WriterIdentity
    Resolved identity of the fork that will receive the topic branch: Owner, Repository and RepositoryId.
  .PARAMETER TargetIdentity
    Resolved identity of the upstream source, in the same shape as WriterIdentity.
  .PARAMETER BaseRef
    Target branch name without refs/heads/. Cannot also be the topic branch.
  .PARAMETER BaseCommit
    Full commit SHA already resolved from the target. A moving ref is never substituted for it.
  .PARAMETER Branch
    New topic branch name without refs/heads/. The writer default branch is rejected.
  .PARAMETER Credential
    Borrowed provider. GetToken() must return an owned SecureString copy which this command disposes.
    The provider itself is not disposed. The token is passed only in Git's child environment.
  .PARAMETER TimeoutSeconds
    Total native operation budget in seconds. Defaults to 180.
  .PARAMETER CancellationToken
    Optional cancellation token checked before and during the native commands.
  .OUTPUTS
    System.String. The pinned commit SHA after Git confirms a new branch was created.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUsePSCredentialType', '', Justification = 'Borrowed credential provider service, not a username/password credential.')]
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', '', Justification = 'The service returns an owned SecureString token through GetToken().')]
  [CmdletBinding()]
  [OutputType([string])]
  param (
    [Parameter(Mandatory)][Collections.IDictionary]$WriterIdentity,
    [Parameter(Mandatory)][Collections.IDictionary]$TargetIdentity,
    [Parameter(Mandatory)][string]$BaseRef,
    [Parameter(Mandatory)][ValidatePattern('\A(?:[0-9a-fA-F]{40}|[0-9a-fA-F]{64})\z')][string]$BaseCommit,
    [Parameter(Mandatory)][string]$Branch,
    [Parameter(Mandatory)][object]$Credential,
    [ValidateRange(1, 3600)][int]$TimeoutSeconds = 180,
    [Threading.CancellationToken]$CancellationToken = [Threading.CancellationToken]::None
  )

  $WriterUrl = Get-WinGetGitHubTransportUrl $WriterIdentity
  $TargetUrl = Get-WinGetGitHubTransportUrl $TargetIdentity
  if ($WriterUrl -ieq $TargetUrl -or [long]$WriterIdentity['RepositoryId'] -eq [long]$TargetIdentity['RepositoryId']) {
    throw 'Git branch transport requires distinct fork and upstream repositories.'
  }
  if ($Branch -ieq $BaseRef -or $Branch -ilike 'refs/*' -or $BaseRef -ilike 'refs/*' -or
    $Branch.StartsWith('-') -or $BaseRef.StartsWith('-')) {
    throw 'Specify distinct, unqualified topic and upstream base branch names.'
  }
  if (!$Credential.PSObject.Methods['GetToken']) { throw 'Git branch transport requires a GitHub credential provider.' }

  $CancellationToken.ThrowIfCancellationRequested()
  $Git = (Get-Command git -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
  $TempRoot = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath([IO.Path]::GetTempPath()))
  $Directory = [IO.Directory]::CreateTempSubdirectory('Dumplings-Git-')
  $Workspace = $Directory.FullName
  $Clock = [Diagnostics.Stopwatch]::StartNew()
  $BaseCommit = $BaseCommit.ToLowerInvariant()
  $TopicRef = "refs/heads/$Branch"
  $Authorization = $null

  function Invoke-TransportGit([string]$Stage, [string[]]$Arguments, [string[]]$Urls = @()) {
    $StartInfo = Get-WinGetGitHubGitStartInfo -Git $Git -Workspace $Workspace -Arguments $Arguments -Urls $Urls -Authorization $(if ($Urls.Count) { $Authorization })
    try {
      Invoke-WinGetGitHubGitProcess -StartInfo $StartInfo -Stage $Stage -Clock $Clock -TimeoutSeconds $TimeoutSeconds -CancellationToken $CancellationToken
    } finally {
      $StartInfo.Environment.Clear()
    }
  }

  try {
    $null = Invoke-TransportGit 'topic ref validation' @('check-ref-format', $TopicRef)
    $null = Invoke-TransportGit 'base ref validation' @('check-ref-format', "refs/heads/$BaseRef")
    $ObjectFormat = if ($BaseCommit.Length -eq 40) { 'sha1' } else { 'sha256' }
    $null = Invoke-TransportGit 'workspace initialization' @('init', '--bare', '--template=', "--object-format=$ObjectFormat")
    $null = Invoke-TransportGit 'target configuration' @('remote', 'add', 'target', $TargetUrl)

    $Token = $Credential.GetToken()
    try {
      if ($Token -isnot [securestring] -or !$Token.Length) { throw 'The bound GitHub credential does not supply a token.' }
      $Bytes = [Text.Encoding]::UTF8.GetBytes('x-access-token:' + [Net.NetworkCredential]::new('', $Token).Password)
      try { $Authorization = 'Authorization: Basic ' + [Convert]::ToBase64String($Bytes) }
      finally { [Array]::Clear($Bytes) }
    } finally {
      if ($Token -is [securestring]) { $Token.Dispose() }
    }

    $Refs = Invoke-TransportGit 'writer ref discovery' @('ls-remote', '--symref', $WriterUrl, 'HEAD', $TopicRef) -Urls @($WriterUrl)
    $DefaultRef = [regex]::Match($Refs, '(?m)^ref: (refs/heads/[^\t\r\n]+)\tHEAD\r?$')
    if (!$DefaultRef.Success) { throw 'Git branch transport could not confirm the writer default branch.' }
    if ($DefaultRef.Groups[1].Value -ieq $TopicRef) { throw 'Git branch transport will not write the writer default branch.' }
    if ($Refs -cmatch "(?m)\t$([regex]::Escape($TopicRef))\r?$") { throw 'The Git branch transport topic branch already exists.' }

    # Fetch enough ancestry to push across an ordinary short fork lag. A server that
    # needs older missing objects can reject this push rather than trigger an unbounded deepen.
    $null = Invoke-TransportGit 'pinned fetch' @('fetch', '--depth=64', '--filter=blob:none', '--no-tags', '--no-recurse-submodules', '--no-auto-maintenance', 'target', $BaseCommit) -Urls @($TargetUrl)
    $Fetched = Invoke-TransportGit 'commit verification' @('rev-parse', '--verify', 'FETCH_HEAD^{commit}')
    if (([string]$Fetched).Trim() -cne $BaseCommit) { throw 'Git branch transport did not fetch the requested commit.' }

    # The empty lease requires absence, including a branch created since ls-remote.
    # Despite the option name, no lease against an existing SHA and no force refspec are used.
    $Push = Invoke-TransportGit 'topic branch creation' @('push', '--porcelain', '--no-verify', '--no-follow-tags', '--recurse-submodules=no', "--force-with-lease=${TopicRef}:", $WriterUrl, "${BaseCommit}:${TopicRef}") -Urls @($WriterUrl, $TargetUrl)
    if ($Push -cnotmatch "(?m)^\*\t[^\t\r\n]*:$([regex]::Escape($TopicRef))\t") {
      throw 'Git did not confirm creation of the new topic branch.'
    }
    $BaseCommit
  } finally {
    $Authorization = $null
    # Git makes pack files read-only. Force removal only within the verified temp root.
    if ($Directory.Parent.FullName -cne $TempRoot -or $Directory.Name -cnotlike 'Dumplings-Git-*') {
      throw 'Git branch transport refused to remove a path outside its temporary workspace.'
    }
    Remove-Item -LiteralPath $Workspace -Recurse -Force -ErrorAction Stop
  }
}

Export-ModuleMember -Function Invoke-WinGetGitHubBranchTransport
