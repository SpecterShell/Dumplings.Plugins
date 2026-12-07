# SPDX-License-Identifier: Apache-2.0
if (Get-Command -Name Register-DumplingsTaskProvider -ListImported -ErrorAction Ignore) {
  Register-DumplingsTaskProvider -Name PackageTask -IfActive `
    -Create { param($properties) New-DumplingsPackageTaskContext -Properties $properties } `
    -Snapshot {
      param($task)
      $version = $null
      $realVersion = $null
      foreach ($stateName in 'CurrentState', 'LastState') {
        $prop = $task.PSObject.Properties[$stateName]
        $state = $null -ne $prop ? $prop.Value : $null
        if ($state -is [Collections.IDictionary]) {
          if ($null -eq $version -and $state.Contains('Version') -and -not [string]::IsNullOrWhiteSpace([string]$state['Version'])) {
            $version = [string]$state['Version']
          }
          if ($null -eq $realVersion -and $state.Contains('RealVersion') -and -not [string]::IsNullOrWhiteSpace([string]$state['RealVersion'])) {
            $realVersion = [string]$state['RealVersion']
          }
        }
        if ($null -ne $version) { break }
      }
      [ordered]@{
        Version        = $version
        RealVersion    = $realVersion
        PackageVersion = $realVersion ?? $version
      }
    }
}
