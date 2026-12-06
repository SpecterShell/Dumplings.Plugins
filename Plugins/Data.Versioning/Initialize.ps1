# SPDX-License-Identifier: Apache-2.0

& {
  $null = Import-InstallerManagedSource -Path (Join-Path $PSScriptRoot 'Source/Managed/Versioning/Versioning.cs') -TypeName 'Dumplings.Versioning.WinGetVersion'
  Use-InstallerRuntimeLoadLock {
    $accelerators = [psobject].Assembly.GetType('System.Management.Automation.TypeAccelerators')
    foreach ($type in [Dumplings.Versioning.WinGetVersion], [Dumplings.Versioning.ChunkVersion]) {
      if (-not $accelerators::Get.ContainsKey($type.Name)) { $accelerators::Add($type.Name, $type) }
    }
  }
}
