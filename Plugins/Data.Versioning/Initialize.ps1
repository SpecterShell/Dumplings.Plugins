# SPDX-License-Identifier: Apache-2.0

& {
  $SourcePath = (Get-Item -LiteralPath (Join-Path $PSScriptRoot 'Source/Managed/Versioning/Versioning.cs') -ErrorAction Stop).FullName
  if (-not ([System.Management.Automation.PSTypeName]'Dumplings.Versioning.WinGetVersion').Type) {
    if (Get-Command -Name 'Import-DumplingsManagedAssembly' -CommandType Function, Alias -ErrorAction Ignore) {
      $null = Import-DumplingsManagedAssembly -Name 'Dumplings.Versioning' -Path @($SourcePath) -RequiredType @('Dumplings.Versioning.WinGetVersion', 'Dumplings.Versioning.ChunkVersion')
    } else {
      $Mutex = [System.Threading.Mutex]::new($false, 'Local\Dumplings-Versioning-Loader')
      $Acquired = $false
      try {
        try { $Acquired = $Mutex.WaitOne([timespan]::FromMinutes(2)) } catch [System.Threading.AbandonedMutexException] { $Acquired = $true }
        if (-not $Acquired) { throw 'Timed out loading Dumplings.Versioning managed types.' }
        if (-not ([System.Management.Automation.PSTypeName]'Dumplings.Versioning.WinGetVersion').Type) {
          Add-Type -LiteralPath $SourcePath -ErrorAction Stop
        }
      } finally {
        if ($Acquired) { $Mutex.ReleaseMutex() }
        $Mutex.Dispose()
      }
    }
  }
  $accelerators = [psobject].Assembly.GetType('System.Management.Automation.TypeAccelerators')
  [System.Threading.Monitor]::Enter($accelerators)
  try {
    foreach ($type in [Dumplings.Versioning.WinGetVersion], [Dumplings.Versioning.ChunkVersion]) {
      if (-not $accelerators::Get.ContainsKey($type.Name)) { $accelerators::Add($type.Name, $type) }
    }
  } finally {
    [System.Threading.Monitor]::Exit($accelerators)
  }
}
