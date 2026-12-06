#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

$Defaults = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot 'Defaults.psd1')

@{
  Provides = @('host.secrets')
  Requires = @{
    'core.host' = $null
  }
  Apply    = {
    param($Context, $Config)
    $HostContext = $Context.Services['core.host']
    $EnvVarName = if ($Config -and $Config.Contains('EnvVariable') -and -not [string]::IsNullOrWhiteSpace([string]$Config['EnvVariable'])) {
      [string]$Config['EnvVariable']
    } else { [string]$Defaults.EnvVariable }
    $SecretRel = if ($Config -and $Config.Contains('SecretPath') -and -not [string]::IsNullOrWhiteSpace([string]$Config['SecretPath'])) {
      [string]$Config['SecretPath']
    } else { [string]$Defaults.SecretPath }

    $RootPath = if ($HostContext -and $HostContext.Contains('RootPath') -and $HostContext['RootPath']) { [string]$HostContext['RootPath'] } else { $PWD.Path }
    $SecretFull = if ([IO.Path]::IsPathRooted($SecretRel)) { $SecretRel } else { Join-Path $RootPath $SecretRel }

    $HadSecretVar = Test-Path -LiteralPath 'Variable:Global:DumplingsSecret'
    $PriorSecret = if ($HadSecretVar) { $Global:DumplingsSecret } else { $null }

    $Secret = [ordered]@{}
    $EnvYaml = [Environment]::GetEnvironmentVariable($EnvVarName)
    if (-not [string]::IsNullOrWhiteSpace($EnvYaml)) {
      try {
        $Parsed = $EnvYaml | ConvertFrom-Yaml -Ordered
        if ($Parsed -is [Collections.IDictionary]) {
          foreach ($Pair in $Parsed.GetEnumerator()) { $Secret[$Pair.Key] = $Pair.Value }
        }
      } catch {
        if (Get-Command -Name Write-Log -ErrorAction Ignore) {
          Write-Log -Object "Failed to load secrets from environment variable '$EnvVarName': $_" -Level Warning
        }
      }
    }

    if ([IO.File]::Exists($SecretFull)) {
      try {
        $FileParsed = [IO.File]::ReadAllText($SecretFull) | ConvertFrom-Yaml -Ordered
        if ($FileParsed -is [Collections.IDictionary]) {
          foreach ($Pair in $FileParsed.GetEnumerator()) { $Secret[$Pair.Key] = $Pair.Value }
        }
      } catch {
        if (Get-Command -Name Write-Log -ErrorAction Ignore) {
          Write-Log -Object "Failed to load secrets from '$SecretFull': $_" -Level Warning
        }
      }
    }

    $Global:DumplingsSecret = $Secret
    if ($HostContext -is [Collections.IDictionary]) {
      $HostContext['Secret'] = $Secret
    }

    $UndoSecret = {
      if ($HadSecretVar) { $Global:DumplingsSecret = $PriorSecret } else { Remove-Variable -Name DumplingsSecret -Scope Global -ErrorAction Ignore }
    }.GetNewClosure()
    $null = $Context.Effect({ $UndoSecret }.GetNewClosure())

    $SecretRef = $Secret
    $Context.Provide('host.secrets', [pscustomobject]@{
        Secret = $Secret
        Keys   = [string[]]@($Secret.Keys)
        Get    = {
          param([Parameter(Mandatory)][string]$Name, $Default = $null)
          if ($SecretRef.Contains($Name)) { $SecretRef[$Name] } else { $Default }
        }.GetNewClosure()
      })
  }.GetNewClosure()
}
