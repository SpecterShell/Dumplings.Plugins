# SPDX-License-Identifier: Apache-2.0

function Initialize-DumplingsBrowserHookTask {
  <#
  .SYNOPSIS
    Bind the current task invocation as the active lease owner for a browser plugin.
  .PARAMETER Context
    Task hook context containing WorkerName, TaskName, InvocationId, and Items.
  .PARAMETER Name
    Browser broker name (WebDriver or Playwright).
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)][Collections.IDictionary]$Context,
    [Parameter(Mandatory)][ValidateSet('WebDriver', 'Playwright')][string]$Name
  )
  $OwnerId = "$($Context.WorkerName)/$($Context.TaskName)/$($Context.InvocationId)"
  $Context.Items["PackageModule.${Name}.OwnerId"] = $OwnerId
  Set-Variable -Name "Dumplings${Name}LeaseOwnerId" -Value $OwnerId -Scope Global
}

function Complete-DumplingsBrowserHookTask {
  <#
  .SYNOPSIS
    Complete the active browser lease for a task invocation and propagate lease failures.
  .PARAMETER Context
    Task hook context containing Items and Task state.
  .PARAMETER Name
    Browser broker name (WebDriver or Playwright).
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)][Collections.IDictionary]$Context,
    [Parameter(Mandatory)][ValidateSet('WebDriver', 'Playwright')][string]$Name
  )
  $OwnerKey = "PackageModule.${Name}.OwnerId"
  $SuccessKey = 'FlatBrowser.OriginalTaskSuccess'
  try {
    $OwnerId = $Context.Items[$OwnerKey]
    if ([string]::IsNullOrWhiteSpace($OwnerId)) { return }

    # Both pools must see the original invocation result even if one fails completion.
    $TaskWasSuccessful = $Context.Items[$SuccessKey] ?? ($Context.Task.InvocationSucceeded -or $Context.Task.InvocationSkipped)
    $Context.Items[$SuccessKey] = $TaskWasSuccessful
    # Check function table directly without firing CommandNotFoundAction so lazy browser
    # plugins stay unloaded for ordinary tasks while still allowing BrowserCommon Pester mocks.
    $CompleteName = "Complete-Dumplings${Name}Lease"
    if (-not ((Test-Path -LiteralPath "Function:\$CompleteName") -or (Test-Path -LiteralPath "Alias:\$CompleteName"))) { return }
    $Complete = Get-Command -Name $CompleteName -CommandType Alias, Function -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $Complete) { return }
    try {
      $Outcome = & $Complete -OwnerId $OwnerId -Failed:(-not $TaskWasSuccessful)
    } catch {
      $Context.Task.InvocationSucceeded = $false
      $Context.Task.InvocationSkipped = $false
      throw "${Name} lease '${OwnerId}' could not be completed: $($_.Exception.Message)"
    }
    if ($TaskWasSuccessful -and $Outcome -and ([string]$Outcome.Outcome -in @('Failed', 'TimedOut', 'Disposed'))) {
      $Context.Task.InvocationSucceeded = $false
      $Context.Task.InvocationSkipped = $false
      throw "Browser automation for task '$($Context.TaskName)' failed: ${Name} lease '${OwnerId}' ended as $($Outcome.Outcome): $($Outcome.Message)"
    }
  } finally {
    $Context.Items.Remove($OwnerKey)
    if (-not ($Context.Items['PackageModule.WebDriver.OwnerId'] ?? $Context.Items['PackageModule.Playwright.OwnerId'])) {
      $Context.Items.Remove($SuccessKey)
    }
    Remove-Variable -Name "Dumplings${Name}LeaseOwnerId" -Scope Global -ErrorAction SilentlyContinue
  }
}

function Close-DumplingsBrowserHookPool {
  <#
  .SYNOPSIS
    Dispose a browser broker without holding the global shared-storage lock.
  .PARAMETER Storage
    Runner-owned synchronized storage.
  .PARAMETER Name
    Browser broker whose lifetime is ending.
  .PARAMETER KeepInStorage
    Retain the closed broker during forced worker shutdown to prevent recreation.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)][Collections.IDictionary]$Storage,
    [Parameter(Mandatory)][ValidateSet('WebDriver', 'Playwright')][string]$Name,
    [switch]$KeepInStorage
  )
  if ($Storage -isnot [hashtable] -or -not $Storage.IsSynchronized) { return }
  $Key = "__Dumplings${Name}LeasePool"
  [Threading.Monitor]::Enter($Storage.SyncRoot)
  try { $Pool = $Storage[$Key] } finally { [Threading.Monitor]::Exit($Storage.SyncRoot) }
  if ($null -eq $Pool) { return }
  try { $Pool.Dispose() }
  finally {
    if (-not $KeepInStorage) {
      [Threading.Monitor]::Enter($Storage.SyncRoot)
      try { if ([object]::ReferenceEquals($Storage[$Key], $Pool)) { $Storage.Remove($Key) } }
      finally { [Threading.Monitor]::Exit($Storage.SyncRoot) }
    }
  }
}

function Import-DumplingsBrowserLeasePool {
  <#
  .SYNOPSIS
    Load the shared browser lease pool type once across worker runspaces.
  #>
  [CmdletBinding()]
  param ()

  if (([Management.Automation.PSTypeName]'Dumplings.WebDriver.WebDriverLeasePool').Type) { return }
  $SourcePath = (Get-Item -LiteralPath (Join-Path $PSScriptRoot '../../Source/Managed/Browser/WebDriverLeasePool.cs') -ErrorAction Stop).FullName
  if (Get-Command -Name 'Import-DumplingsManagedAssembly' -ErrorAction Ignore) {
    $null = Import-DumplingsManagedAssembly -Name 'Dumplings.BrowserLeasePool' -Path @($SourcePath) -RequiredType @('Dumplings.WebDriver.WebDriverLeasePool')
    return
  }
  $Mutex = [Threading.Mutex]::new($false, 'Local\Dumplings-WebDriverLeaseBroker')
  $Acquired = $false
  try {
    try { $Acquired = $Mutex.WaitOne([timespan]::FromMinutes(2)) } catch [Threading.AbandonedMutexException] { $Acquired = $true }
    if (-not $Acquired) { throw 'Timed out loading the browser lease broker.' }
    if (-not ([Management.Automation.PSTypeName]'Dumplings.WebDriver.WebDriverLeasePool').Type) {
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
        $TargetDll = Join-Path $CacheDir "Dumplings.BrowserLeasePool-${Hash16}.dll"
        if ([IO.File]::Exists($TargetDll)) {
          try {
            $null = [Reflection.Assembly]::LoadFrom($TargetDll)
            if (([Management.Automation.PSTypeName]'Dumplings.WebDriver.WebDriverLeasePool').Type) { $Loaded = $true }
            else { try { [IO.File]::Delete($TargetDll) } catch { $null = $_ } }
          } catch { try { [IO.File]::Delete($TargetDll) } catch { $null = $_ } }
        }
        if (-not $Loaded) {
          $TempDll = $null
          try {
            $null = [IO.Directory]::CreateDirectory($CacheDir)
            $TempDll = Join-Path $CacheDir "Dumplings.BrowserLeasePool-${Hash16}.${PID}.$([guid]::NewGuid().ToString('N').Substring(0, 8)).tmp.dll"
            Add-Type -LiteralPath $SourcePath -OutputAssembly $TempDll -ErrorAction Stop
            $Published = $TargetDll
            try { [IO.File]::Move($TempDll, $TargetDll, $true) } catch {
              if ([IO.File]::Exists($TargetDll)) { try { [IO.File]::Delete($TempDll) } catch { $null = $_ }; $Published = $TargetDll }
              else { $Published = $TempDll }
            }
            $TempDll = $null
            $null = [Reflection.Assembly]::LoadFrom($Published)
            if (([Management.Automation.PSTypeName]'Dumplings.WebDriver.WebDriverLeasePool').Type) { $Loaded = $true }
          } catch {
            if ($TempDll -and [IO.File]::Exists($TempDll)) { try { [IO.File]::Delete($TempDll) } catch { $null = $_ } }
          }
        }
      }
      if (-not $Loaded) { Add-Type -LiteralPath $SourcePath -ErrorAction Stop }
    }
  } finally {
    if ($Acquired) { $Mutex.ReleaseMutex() }
    $Mutex.Dispose()
  }
}

Export-ModuleMember -Function Initialize-DumplingsBrowserHookTask, Complete-DumplingsBrowserHookTask, Close-DumplingsBrowserHookPool, Import-DumplingsBrowserLeasePool
