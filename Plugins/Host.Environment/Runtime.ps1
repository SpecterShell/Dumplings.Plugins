#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

$Defaults = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot 'Defaults.psd1')

@{
  Provides = @('host.environment')
  Requires = @{
    'core.host' = $null
  }
  Apply    = {
    param($Context, $Config)
    $HostContext = $Context.Services['core.host']
    $DotEnvRel = if ($Config -and $Config.Contains('DotEnvPath') -and -not [string]::IsNullOrWhiteSpace([string]$Config['DotEnvPath'])) {
      [string]$Config['DotEnvPath']
    } else { [string]$Defaults.DotEnvPath }
    $ForceUtf8 = if ($Config -and $Config.Contains('ForceUtf8Console')) { [bool]$Config['ForceUtf8Console'] } else { [bool]$Defaults.ForceUtf8Console }
    $OverrideExisting = if ($Config -and $Config.Contains('OverrideExisting')) { [bool]$Config['OverrideExisting'] } else { [bool]$Defaults.OverrideExisting }

    $RootPath = if ($HostContext -and $HostContext.Contains('RootPath') -and $HostContext['RootPath']) { [string]$HostContext['RootPath'] } else { $PWD.Path }
    $DotEnvFull = if ([IO.Path]::IsPathRooted($DotEnvRel)) { $DotEnvRel } else { Join-Path $RootPath $DotEnvRel }

    $PriorEnv = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    $LoadedKeys = [Collections.Generic.List[string]]::new()

    if ([IO.File]::Exists($DotEnvFull)) {
      foreach ($Line in [IO.File]::ReadAllLines($DotEnvFull)) {
        $LineMatch = [regex]::Match($Line, '^\s*(?:export\s+)?(?<Name>[A-Za-z_][A-Za-z0-9_]*)\s*=\s*(?<Value>.*)$')
        if (-not $LineMatch.Success) { continue }
        $Name = $LineMatch.Groups['Name'].Value
        $Existing = [Environment]::GetEnvironmentVariable($Name)
        if (-not [string]::IsNullOrEmpty($Existing) -and -not $OverrideExisting) { continue }
        $RawValue = $LineMatch.Groups['Value'].Value.Trim()
        $Value = if ($RawValue.Length -ge 2 -and (($RawValue.StartsWith("'") -and $RawValue.EndsWith("'")) -or ($RawValue.StartsWith('"') -and $RawValue.EndsWith('"')))) {
          $RawValue.Substring(1, $RawValue.Length - 2)
        } else {
          ($RawValue -split '\s+#', 2)[0].TrimEnd()
        }
        if (-not $PriorEnv.ContainsKey($Name)) { $PriorEnv[$Name] = $Existing }
        [Environment]::SetEnvironmentVariable($Name, $Value)
        if ($LoadedKeys -inotcontains $Name) { $LoadedKeys.Add($Name) }
      }
    }

    $SavedOutputEncoding = $null
    $SavedInputEncoding = $null
    if ($ForceUtf8) {
      $SavedOutputEncoding = [Console]::OutputEncoding
      $SavedInputEncoding = [Console]::InputEncoding
      $Utf8 = [Text.Encoding]::GetEncoding(65001)
      [Console]::OutputEncoding = $Utf8
      [Console]::InputEncoding = $Utf8
    }

    $Restored = @{ Done = $false }
    $Restore = {
      if ($Restored.Done) { return }
      $Restored.Done = $true
      foreach ($Pair in $PriorEnv.GetEnumerator()) {
        if ($null -eq $Pair.Value) {
          [Environment]::SetEnvironmentVariable($Pair.Key, [NullString]::Value)
        } else {
          [Environment]::SetEnvironmentVariable($Pair.Key, [string]$Pair.Value)
        }
      }
      if ($ForceUtf8) {
        if ($null -ne $SavedOutputEncoding) { [Console]::OutputEncoding = $SavedOutputEncoding }
        if ($null -ne $SavedInputEncoding) { [Console]::InputEncoding = $SavedInputEncoding }
      }
    }.GetNewClosure()

    $RestoreRef = $Restore
    $null = $Context.Effect({ $RestoreRef }.GetNewClosure())
    $Context.Provide('host.environment', [pscustomobject]@{
        DotEnvPath = $DotEnvFull
        LoadedKeys = [string[]]$LoadedKeys.ToArray()
        Restore    = $Restore
      })
  }.GetNewClosure()
}
