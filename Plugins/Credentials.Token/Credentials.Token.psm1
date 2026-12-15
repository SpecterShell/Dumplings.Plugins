#Requires -Version 7.6
# SPDX-License-Identifier: Apache-2.0

. (Join-Path $PSScriptRoot 'Libraries/Invoke-IsolatedSecretOperation.ps1')

class DumplingsTokenCredential : IDisposable {
  hidden [securestring]$Token
  hidden [bool]$Disposed

  DumplingsTokenCredential([securestring]$Token) { $this.Token = $Token }

  [securestring] GetToken() {
    if ($this.Disposed) { throw [ObjectDisposedException]::new('Token credential provider') }
    if ($null -eq $this.Token) { return $null }
    return $this.Token.Copy()
  }

  [void] Dispose() {
    if ($this.Disposed) { return }
    $this.Disposed = $true
    if ($null -ne $this.Token) { $this.Token.Dispose() }
    $this.Token = $null
  }
}

function New-DumplingsTokenCredential {
  <#
  .SYNOPSIS
    Wrap a token already selected by a trusted host.
  .PARAMETER Token
    A SecureString whose ownership transfers to the returned credential, or null
    for anonymous access. GetToken() returns a caller-owned copy.
  .OUTPUTS
    A disposable credential. The caller must arrange for its disposal.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Creates only an in-memory credential.')]
  [OutputType([DumplingsTokenCredential])]
  param ([AllowNull()][securestring]$Token)

  [DumplingsTokenCredential]::new($Token)
}

function New-DumplingsTokenCredentialDefinition {
  <#
  .SYNOPSIS
    Define a standalone credential.token provider without reading credentials.
  .DESCRIPTION
    Configure Backend as Environment (EnvironmentVariable and optional boolean
    AllowMissing), LocalYaml (absolute Path and top-level Key), or Anonymous
    (no other fields). Activation reads the configured source once. GetToken()
    returns a caller-owned SecureString copy, or null for Anonymous or an
    Environment instance with AllowMissing enabled when unset/empty. Dispose
    each copy after use.
  .PARAMETER Id
    Catalog identity for hosts composing definitions directly. The store factory
    leaves identity to Plugin.psd1 and instance selection to the preset.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Defines callbacks without activating them.')]
  [CmdletBinding()]
  [OutputType([hashtable])]
  param ([ValidatePattern('\A[A-Za-z][A-Za-z0-9.-]*\z')][string]$Id = 'Credentials.Token')

  @{
    Id = $Id; Provides = @('credential.token')
    Apply = {
      param ($Context, $Config)
      $Token = $null
      $Backend = $Config['Backend']
      if ($Backend -isnot [string]) { throw 'Credentials.Token requires a Backend.' }
      $AllowMissing = $false
      switch -CaseSensitive ($Backend) {
        'Environment' {
          $Name = $Config['EnvironmentVariable']
          $AllowedKeys = @('Backend', 'EnvironmentVariable', 'AllowMissing')
          $UnknownKeys = @($Config.get_Keys() | Where-Object { $_ -cnotin $AllowedKeys })
          $HasAllowMissing = $Config.get_Keys() -ccontains 'AllowMissing'
          if ($UnknownKeys.Count -gt 0 -or $Name -isnot [string] -or $Name -cnotmatch '\A[A-Za-z_][A-Za-z0-9_]*\z') {
            throw 'The Environment backend requires Backend, EnvironmentVariable, and optional boolean AllowMissing.'
          }
          if ($HasAllowMissing) {
            if ($Config['AllowMissing'] -isnot [bool]) {
              throw 'The Environment backend AllowMissing setting must be a boolean.'
            }
            $AllowMissing = [bool]$Config['AllowMissing']
          }
          $Value = [Environment]::GetEnvironmentVariable($Name, 'Process')
        }
        'LocalYaml' {
          $Path, $Key = $Config['Path'], $Config['Key']
          if ($Config.get_Count() -ne 3 -or $Path -isnot [string] -or ![IO.Path]::IsPathFullyQualified($Path) -or
            $Path -match '\A[\\/]{2}' -or $Key -isnot [string] -or [string]::IsNullOrWhiteSpace($Key)) {
            throw 'The LocalYaml backend requires only Backend, an absolute local Path, and Key.'
          }
          $Selected = Invoke-IsolatedSecretOperation -Arguments @($Path, $Key) -Operation {
            param ($Path, $Key)
            $Document = powershell-yaml\ConvertFrom-Yaml -Yaml ([IO.File]::ReadAllText($Path)) -Ordered -AllDocuments -ErrorAction Stop
            if ($Document -isnot [Collections.IDictionary] -or $Document.get_Keys() -cnotcontains $Key) {
              return @{ Found = $false }
            }
            @{ Found = $true; Value = $Document[$Key] }
          }
          if ($null -eq $Selected) {
            throw 'The configured credential YAML could not be read as a single mapping.'
          }
          if (!$Selected.Found) {
            throw 'The credential YAML does not contain the configured key.'
          }
          $Value = $Selected.Value
          $Selected = $null
        }
        'Anonymous' {
          if ($Config.get_Count() -ne 1) { throw 'The Anonymous backend does not accept other fields.' }
        }
        default { throw 'Unknown credential backend. Use Environment, LocalYaml or Anonymous.' }
      }
      if ($Backend -cne 'Anonymous') {
        if ($AllowMissing -and ($null -eq $Value -or ($Value -is [string] -and $Value.Length -eq 0))) {
          $Token = $null
        } else {
          if ($Value -isnot [string] -or !$Value.Length -or $Value -match '[\s\p{Cc}]') {
            throw 'The configured credential must be a nonempty token string without whitespace or control characters.'
          }
          $Token = [securestring]::new()
          foreach ($Character in $Value.GetEnumerator()) { $Token.AppendChar($Character) }
          $Token.MakeReadOnly()
          $Value = $null
        }
      }
      $Credential = New-DumplingsTokenCredential -Token $Token
      $Context.Scope.Own($Credential)
      $Context.Provide('credential.token', $Credential)
    }
  }
}

Export-ModuleMember -Function Invoke-IsolatedSecretOperation, New-DumplingsTokenCredential, New-DumplingsTokenCredentialDefinition
