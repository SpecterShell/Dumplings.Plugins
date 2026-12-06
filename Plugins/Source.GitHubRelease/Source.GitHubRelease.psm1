#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

$Script:DumplingsPluginConfiguration = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot 'Defaults.psd1')
$Script:ValidateReleaseOptions = Join-Path $PSScriptRoot 'Libraries/Test-GitHubReleaseOptions.ps1'
$Script:ReadRelease = Join-Path $PSScriptRoot 'Libraries/Read-GitHubLatestRelease.ps1'

function Invoke-GitHubReleaseRest {
  param ([Collections.IDictionary]$Request)
  # This standalone transport must not inherit caller authentication defaults.
  $PSDefaultParameterValues = @{}
  $Result = Microsoft.PowerShell.Utility\Invoke-RestMethod @Request -SkipHttpErrorCheck -StatusCodeVariable Status
  if ($Status -ge 200 -and $Status -lt 300) { return $Result }
  return
}

function Invoke-GitHubReleaseGet {
  param ([uri]$Uri, [securestring]$Token, [scriptblock]$Send, $SenderState, [powershell]$Session)

  if (!$Uri.IsAbsoluteUri -or $Uri.Scheme -cne 'https' -or $Uri.DnsSafeHost -ine 'api.github.com' -or
    $Uri.Port -ne 443 -or $Uri.UserInfo -or $Uri.Query -or $Uri.Fragment -or
    $Uri.AbsolutePath -cnotmatch '\A/repos/[A-Za-z0-9-]+/[A-Za-z0-9_.-]+/releases/latest\z') {
    throw 'The GitHub Releases transport accepts only the official HTTPS latest-release endpoint.'
  }
  $Request = @{
    Uri = $Uri; Method = 'Get'; MaximumRedirection = 0; Authentication = 'None'
    Headers = @{ Accept = 'application/vnd.github+json' }; UserAgent = $Script:DumplingsPluginConfiguration.UserAgent
    ConnectionTimeoutSeconds = $Script:DumplingsPluginConfiguration.ConnectionTimeoutSeconds
    OperationTimeoutSeconds  = $Script:DumplingsPluginConfiguration.OperationTimeoutSeconds
    ErrorAction = 'Stop'; Verbose = $false; Debug = $false
  }
  if ($null -ne $Token) {
    $Request.Authentication = 'Bearer'
    $Request.Token = $Token
  }
  try {
    $Release = Invoke-IsolatedSecretOperation -Operation $Send -Arguments @($Request, $SenderState) -Session $Session
    if ($null -eq $Release) { throw 'The GitHub latest-release request failed.' }
    return $Release
  } finally { $Request.Remove('Token') }
}

function New-GitHubReleaseHttpDefinition {
  <#
  .SYNOPSIS
    Define a standalone read-only transport for the GitHub latest-release endpoint.
  .PARAMETER Send
    Trusted request sender, used to substitute HTTP in offline tests. Its source runs
    in the transport's private runspace with a request dictionary and optional SenderState.
    It cannot use caller closures and must not retain or log the token.
  .PARAMETER SenderState
    Explicit fixture state passed by reference to the trusted sender. Neither
    the sender nor its state can be configured in a preset.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Defines callbacks without activating them.')]
  [CmdletBinding()]
  [OutputType([hashtable])]
  param ([ValidateNotNull()][scriptblock]$Send = ${function:Invoke-GitHubReleaseRest}, $SenderState)

  $Get = ${function:Invoke-GitHubReleaseGet}
  $SendRequest = $Send
  $State = $SenderState
  @{
    Id = 'Network.GitHubReleaseHttp'; Provides = @('github.release-http')
    Apply = {
      param ($Context, $Config)
      if ($Config.get_Count()) { throw 'The GitHub Releases HTTP transport takes no instance configuration.' }
      # PowerShell owns its lazily created private runspace; the instance owns PowerShell.
      $Session = [powershell]::Create()
      $Context.Scope.Own($Session)
      $InvokeGet, $Sender, $FixtureState = $Get, $SendRequest, $State
      $Transport = { param ($Uri, $Token) & $InvokeGet $Uri $Token $Sender $FixtureState $Session }.GetNewClosure()
      $Context.Provide('github.release-http', $Transport)
    }.GetNewClosure()
  }
}

function New-GitHubReleaseServiceDefinition {
  <#
  .SYNOPSIS
    Define a read-only GitHub release reader using explicitly selected credentials and HTTP.
  .OUTPUTS
    A Core definition providing github.release, a callback taking one owner/repository string.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Defines callbacks without activating them.')]
  [CmdletBinding()]
  [OutputType([hashtable])]
  param ()

  @{
    Id = 'Source.GitHubRelease.Standalone'; Provides = @('github.release')
    Requires = @{ 'credential.token' = $null; 'github.release-http' = $null }
    Apply    = {
      param ($Context, $Config)
      if ($Config.get_Count()) { throw 'The GitHub Releases reader takes a repository at call time, not in instance configuration.' }
      $Validate = $Script:ValidateReleaseOptions
      $Reader = $Script:ReadRelease
      $Credential = $Context.Services['credential.token']
      $Transport = $Context.Services['github.release-http']
      if (!$Credential.PSObject.Methods['GetToken'] -or $Transport -isnot [scriptblock]) {
        throw 'The GitHub Releases reader requires a token provider and HTTP callback.'
      }
      $Request = {
        param ($Uri)
        $Token = $Credential.GetToken()
        if ($null -ne $Token -and $Token -isnot [securestring]) { throw 'The credential provider must return a SecureString or null.' }
        try { & $Transport $Uri $Token }
        finally { if ($null -ne $Token) { $Token.Dispose() } }
      }.GetNewClosure()
      $Read = {
        param ($Repository)
        $Options = @{ Repository = $Repository }
        & $Validate -Options $Options
        & $Reader -Options $Options -Request $Request
      }.GetNewClosure()
      $Context.Provide('github.release', $Read)
    }
  }
}

Export-ModuleMember -Function New-GitHubReleaseServiceDefinition, New-GitHubReleaseHttpDefinition
