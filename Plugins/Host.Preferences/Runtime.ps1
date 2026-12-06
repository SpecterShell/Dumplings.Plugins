#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

$Defaults = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot 'Defaults.psd1')

@{
  Provides = @('host.preferences')
  Requires = @{
    'core.host' = $null
  }
  Apply    = {
    param($Context, $Config)
    $HostContext = $Context.Services['core.host']
    $PrefRel = if ($Config -and $Config.Contains('PreferencePath') -and -not [string]::IsNullOrWhiteSpace([string]$Config['PreferencePath'])) {
      [string]$Config['PreferencePath']
    } else { [string]$Defaults.PreferencePath }
    $ApplyDefaults = if ($Config -and $Config.Contains('ApplyDefaultParameterValues')) { [bool]$Config['ApplyDefaultParameterValues'] } else { [bool]$Defaults.ApplyDefaultParameterValues }
    $InstallMissing = if ($Config -and $Config.Contains('InstallMissingModules')) { [bool]$Config['InstallMissingModules'] } else { [bool]$Defaults.InstallMissingModules }

    $RootPath = if ($HostContext -and $HostContext.Contains('RootPath') -and $HostContext['RootPath']) { [string]$HostContext['RootPath'] } else { $PWD.Path }
    $PrefFull = if ([IO.Path]::IsPathRooted($PrefRel)) { $PrefRel } else { Join-Path $RootPath $PrefRel }

    $HadPrefVar = Test-Path -LiteralPath 'Variable:Global:DumplingsPreference'
    $PriorPref = if ($HadPrefVar) { $Global:DumplingsPreference } else { $null }
    $HadDefVar = Test-Path -LiteralPath 'Variable:Global:DumplingsDefaultParameterValues'
    $PriorDef = if ($HadDefVar) { $Global:DumplingsDefaultParameterValues } else { $null }

    $Preference = [ordered]@{}
    if ([IO.File]::Exists($PrefFull)) {
      try {
        $Loaded = [IO.File]::ReadAllText($PrefFull) | ConvertFrom-Yaml -Ordered
        if ($Loaded -is [Collections.IDictionary]) {
          foreach ($Pair in $Loaded.GetEnumerator()) { $Preference[$Pair.Key] = $Pair.Value }
        }
      } catch {
        if (Get-Command -Name Write-Log -ErrorAction Ignore) {
          Write-Log -Object "Failed to load preferences. Assigning an empty hashtable: $_" -Level Warning
        }
      }
    }

    $CliParams = if ($HostContext -and $HostContext.Contains('Params')) { $HostContext['Params'] } else { $null }
    if ($CliParams -and $CliParams -is [Collections.IEnumerable] -and $CliParams -isnot [string]) {
      $LastKey = $null
      foreach ($Item in $CliParams) {
        if ($Item -cmatch '^-') {
          $LastKey = $Item -creplace '^-'
          $Preference[$LastKey] = $true
        } elseif ($null -ne $LastKey) {
          $Preference[$LastKey] = $Item
        }
      }
    }

    $DefaultParameterValues = $null
    if ($ApplyDefaults -and $Preference.Contains('DefaultParameterValues') -and $null -ne $Preference['DefaultParameterValues']) {
      try {
        $DefaultParameterValues = [Management.Automation.DefaultParameterDictionary]$Preference['DefaultParameterValues']
      } catch {
        if (Get-Command -Name Write-Log -ErrorAction Ignore) {
          Write-Log -Object "Failed to load default parameter values: $_" -Level Warning
        }
      }
    }

    if ($InstallMissing -and $Preference.Contains('PowerShellModules') -and $Preference['PowerShellModules'] -is [Collections.IEnumerable] -and $Preference['PowerShellModules'] -isnot [string]) {
      foreach ($ModuleName in $Preference['PowerShellModules']) {
        if ([string]::IsNullOrWhiteSpace([string]$ModuleName)) { continue }
        if (-not (Get-Module -Name $ModuleName -ListAvailable)) {
          if (Get-Command -Name Write-Log -ErrorAction Ignore) { Write-Log -Object "Installing PowerShell module: $ModuleName" }
          $null = Install-Module -Name $ModuleName -Force -ErrorAction Stop
          if (Get-Command -Name Write-Log -ErrorAction Ignore) { Write-Log -Object "The PowerShell module $ModuleName has been installed" }
        }
      }
    }

    $Global:DumplingsPreference = $Preference
    $Global:DumplingsDefaultParameterValues = $DefaultParameterValues
    if ($HostContext -is [Collections.IDictionary]) {
      $HostContext['Preference'] = $Preference
      $HostContext['DefaultParameterValues'] = $DefaultParameterValues
    }

    $UndoPref = {
      if ($HadPrefVar) { $Global:DumplingsPreference = $PriorPref } else { Remove-Variable -Name DumplingsPreference -Scope Global -ErrorAction Ignore }
      if ($HadDefVar) { $Global:DumplingsDefaultParameterValues = $PriorDef } else { Remove-Variable -Name DumplingsDefaultParameterValues -Scope Global -ErrorAction Ignore }
    }.GetNewClosure()
    $null = $Context.Effect({ $UndoPref }.GetNewClosure())

    $PrefRef = $Preference
    $Context.Provide('host.preferences', [pscustomobject]@{
        Preference             = $Preference
        DefaultParameterValues = $DefaultParameterValues
        Get                    = {
          param([Parameter(Mandatory)][string]$Name, $Default = $null)
          if ($PrefRef.Contains($Name)) { $PrefRef[$Name] } else { $Default }
        }.GetNewClosure()
      })
  }.GetNewClosure()
}
