# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

function Invoke-WinGetCachedTypeLoad {
  <#
  .SYNOPSIS
    Load a managed C# helper type for WinGet.Manifest using Core's AssemblyCache or a bounded standalone disk cache.
  #>
  param (
    [Parameter(Mandatory)][string]$Name,
    [Parameter(Mandatory)][string]$SourcePath,
    [Parameter(Mandatory)][string]$TypeName,
    [Parameter(Mandatory)][string]$MutexName
  )

  if (([System.Management.Automation.PSTypeName]$TypeName).Type) { return }
  if (Get-Command -Name 'Import-DumplingsManagedAssembly' -CommandType Function, Alias -ErrorAction Ignore) {
    $null = Import-DumplingsManagedAssembly -Name $Name -Path @($SourcePath) -RequiredType @($TypeName)
    return
  }
  if (Get-Command -Name 'Import-InstallerManagedSource' -CommandType Function, Alias -ErrorAction Ignore) {
    $null = Import-InstallerManagedSource -Path @($SourcePath) -TypeName $TypeName
    return
  }
  $Mutex = [System.Threading.Mutex]::new($false, $MutexName)
  $Acquired = $false
  try {
    try { $Acquired = $Mutex.WaitOne([TimeSpan]::FromMinutes(2)) } catch [System.Threading.AbandonedMutexException] { $Acquired = $true }
    if (-not $Acquired) { throw "Timed out waiting for $Name compilation." }
    if (([System.Management.Automation.PSTypeName]$TypeName).Type) { return }
    $CacheDir = $null
    $Override = $env:DUMPLINGS_ASSEMBLY_CACHE
    if (-not [string]::IsNullOrWhiteSpace($Override)) {
      $Trimmed = $Override.Trim()
      if ($Trimmed -notin '0', 'off', 'none', 'false') { $CacheDir = [IO.Path]::GetFullPath($Trimmed) }
    } elseif ($IsWindows) {
      $CacheDir = [IO.Path]::GetFullPath((Join-Path ($env:LOCALAPPDATA ?? [IO.Path]::GetTempPath()) 'Dumplings/AssemblyCache'))
    } else {
      $Base = if (-not [string]::IsNullOrWhiteSpace($env:XDG_CACHE_HOME)) { $env:XDG_CACHE_HOME } elseif (-not [string]::IsNullOrWhiteSpace($HOME)) { Join-Path $HOME '.cache' } else { [IO.Path]::GetTempPath() }
      $CacheDir = [IO.Path]::GetFullPath((Join-Path $Base 'dumplings/assemblies'))
    }
    $Loaded = $false
    if ($null -ne $CacheDir) {
      $Platform = if ($IsWindows) { 'Windows' } elseif ($IsLinux) { 'Linux' } elseif ($IsMacOS) { 'macOS' } else { 'Other' }
      $Utf8 = [Text.UTF8Encoding]::new($false)
      $Hasher = [Security.Cryptography.IncrementalHash]::CreateHash([Security.Cryptography.HashAlgorithmName]::SHA256)
      try {
        foreach ($Pair in @(
            @('schema', 'v1'), @('framework', [Runtime.InteropServices.RuntimeInformation]::FrameworkDescription),
            @('runtime', [Environment]::Version.ToString()), @('platform', $Platform),
            @('arch', [Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture.ToString()),
            @('ps', $PSVersionTable.PSVersion.ToString()), @('src-name', [IO.Path]::GetFileName($SourcePath))
          )) { $Hasher.AppendData($Utf8.GetBytes("$($Pair[0])=$($Pair[1])`0")) }
        $Hasher.AppendData($Utf8.GetBytes([IO.File]::ReadAllText($SourcePath).Replace("`r`n", "`n")))
        $Hasher.AppendData([byte[]]@(0))
        $Hash16 = [Convert]::ToHexString($Hasher.GetHashAndReset()).ToLowerInvariant().Substring(0, 16)
      } finally { $Hasher.Dispose() }
      $Safe = ($Name -replace '[^A-Za-z0-9._-]', '_')
      $TargetDll = Join-Path $CacheDir "${Safe}-${Hash16}.dll"
      if ([IO.File]::Exists($TargetDll)) {
        try {
          $null = [Reflection.Assembly]::LoadFrom($TargetDll)
          if (([Management.Automation.PSTypeName]$TypeName).Type) { $Loaded = $true }
          else { try { [IO.File]::Delete($TargetDll) } catch { $null = $_ } }
        } catch { try { [IO.File]::Delete($TargetDll) } catch { $null = $_ } }
      }
      if (-not $Loaded) {
        $TempDll = $null
        try {
          $null = [IO.Directory]::CreateDirectory($CacheDir)
          $TempDll = Join-Path $CacheDir "${Safe}-${Hash16}.${PID}.$([guid]::NewGuid().ToString('N').Substring(0, 8)).tmp.dll"
          Add-Type -LiteralPath $SourcePath -OutputAssembly $TempDll -ErrorAction Stop
          $Published = $TargetDll
          try { [IO.File]::Move($TempDll, $TargetDll, $true) } catch {
            if ([IO.File]::Exists($TargetDll)) { try { [IO.File]::Delete($TempDll) } catch { $null = $_ }; $Published = $TargetDll }
            else { $Published = $TempDll }
          }
          $TempDll = $null
          $null = [Reflection.Assembly]::LoadFrom($Published)
          if (([Management.Automation.PSTypeName]$TypeName).Type) { $Loaded = $true }
        } catch {
          if ($TempDll -and [IO.File]::Exists($TempDll)) { try { [IO.File]::Delete($TempDll) } catch { $null = $_ } }
        }
      }
    }
    if (-not $Loaded) { Add-Type -LiteralPath $SourcePath -ErrorAction Stop }
  } finally {
    if ($Acquired) { $Mutex.ReleaseMutex() }
    $Mutex.Dispose()
  }
}

Export-ModuleMember -Function Invoke-WinGetCachedTypeLoad
