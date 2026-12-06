# SPDX-License-Identifier: Apache-2.0
# Pure name and publisher normalization for manifest comparison.

if ($DumplingsDefaultParameterValues) { $PSDefaultParameterValues = $DumplingsDefaultParameterValues }
Set-StrictMode -Version 3

$script:WinGetLegalEntitySuffixes = @(
  'AB', 'AD', 'AG', 'APS', 'AS', 'ASA', 'BV', 'CO', 'COMPANY', 'CORP', 'CORPORATION', 'CV', 'DOO',
  'EV', 'GES', 'GESMBH', 'GMBH', 'HOLDING', 'HOLDINGS', 'INC', 'INCORPORATED', 'KG', 'KS', 'LIMITED',
  'LLC', 'LP', 'LTD', 'LTDA', 'MBH', 'NV', 'PLC', 'PS', 'PTY', 'PVT', 'SA', 'SARL', 'SC', 'SCA',
  'SL', 'SP', 'SPA', 'SRL', 'SRO', 'SUBSIDIARY'
)

function Import-WinGetNormalizationFast {
  if (([System.Management.Automation.PSTypeName]'Dumplings.WinGet.WinGetManifestFast').Type) { return }
  $SourcePath = (Get-Item -LiteralPath (Join-Path $PSScriptRoot '../../Source/Managed/WinGetManifestFast.cs') -ErrorAction Stop).FullName
  if (Get-Command -Name 'Import-DumplingsManagedAssembly' -ErrorAction Ignore) {
    $null = Import-DumplingsManagedAssembly -Name 'Dumplings.WinGetManifestFast' -Path @($SourcePath) -RequiredType @('Dumplings.WinGet.WinGetManifestFast')
    return
  }
  if (Get-Command -Name 'Import-InstallerManagedSource' -ErrorAction Ignore) {
    $null = Import-InstallerManagedSource -Path @($SourcePath) -TypeName 'Dumplings.WinGet.WinGetManifestFast'
    return
  }
  $Mutex = [System.Threading.Mutex]::new($false, 'Local\Dumplings-WinGetManifestFast-Loader')
  $Acquired = $false
  try {
    try { $Acquired = $Mutex.WaitOne([TimeSpan]::FromMinutes(2)) } catch [System.Threading.AbandonedMutexException] { $Acquired = $true }
    if (-not $Acquired) { throw 'Timed out waiting for WinGetManifestFast compilation.' }
    if (([System.Management.Automation.PSTypeName]'Dumplings.WinGet.WinGetManifestFast').Type) { return }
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
      $TargetDll = Join-Path $CacheDir "Dumplings.WinGetManifestFast-${Hash16}.dll"
      if ([IO.File]::Exists($TargetDll)) {
        try {
          $null = [Reflection.Assembly]::LoadFrom($TargetDll)
          if (([Management.Automation.PSTypeName]'Dumplings.WinGet.WinGetManifestFast').Type) { $Loaded = $true }
          else { try { [IO.File]::Delete($TargetDll) } catch { $null = $_ } }
        } catch { try { [IO.File]::Delete($TargetDll) } catch { $null = $_ } }
      }
      if (-not $Loaded) {
        $TempDll = $null
        try {
          $null = [IO.Directory]::CreateDirectory($CacheDir)
          $TempDll = Join-Path $CacheDir "Dumplings.WinGetManifestFast-${Hash16}.${PID}.$([guid]::NewGuid().ToString('N').Substring(0, 8)).tmp.dll"
          Add-Type -LiteralPath $SourcePath -OutputAssembly $TempDll -ErrorAction Stop
          $Published = $TargetDll
          try { [IO.File]::Move($TempDll, $TargetDll, $true) } catch {
            if ([IO.File]::Exists($TargetDll)) { try { [IO.File]::Delete($TempDll) } catch { $null = $_ }; $Published = $TargetDll }
            else { $Published = $TempDll }
          }
          $TempDll = $null
          $null = [Reflection.Assembly]::LoadFrom($Published)
          if (([Management.Automation.PSTypeName]'Dumplings.WinGet.WinGetManifestFast').Type) { $Loaded = $true }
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

function ConvertTo-WinGetNameWithoutNoise {
  param (
    [Parameter()]
    [string]$Value,

    [Parameter()]
    [switch]$Publisher
  )

  Import-WinGetNormalizationFast
  return [Dumplings.WinGet.WinGetManifestFast]::RemoveNoise($Value, $Publisher.IsPresent)
}

function ConvertTo-WinGetNormalizedTokenString {
  param (
    [Parameter()]
    [string]$Value,

    [Parameter()]
    [switch]$Publisher
  )

  Import-WinGetNormalizationFast
  return [Dumplings.WinGet.WinGetManifestFast]::NormalizeTokenString($Value, $Publisher.IsPresent)
}

function ConvertTo-WinGetNormalizedNameAndPublisher {
  <#
  .SYNOPSIS
    Generate a WinGet-style normalized name and publisher pair
  .DESCRIPTION
    Generate the normalized package name, normalized publisher, and combined normalized pair used by Dumplings installed-entry matching.
    This follows WinGet's NameNormalizer behavior closely enough for validation workflows, but WinGet itself remains the authority for final repository matching.
  .PARAMETER Name
    The package display name to normalize
  .PARAMETER Publisher
    The package publisher to normalize
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Position = 0, Mandatory, ValueFromPipelineByPropertyName, HelpMessage = 'The package display name to normalize')]
    [Alias('DisplayName', 'PackageName')]
    [string]$Name,

    [Parameter(Position = 1, ValueFromPipelineByPropertyName, HelpMessage = 'The package publisher to normalize')]
    [AllowNull()]
    [string]$Publisher
  )

  process {
    $NormalizedName = ConvertTo-WinGetNormalizedTokenString -Value $Name
    $NormalizedPublisher = ConvertTo-WinGetNormalizedTokenString -Value $Publisher -Publisher

    [pscustomobject]@{
      Name                       = $Name
      Publisher                  = $Publisher
      NormalizedName             = $NormalizedName
      NormalizedPublisher        = $NormalizedPublisher
      NormalizedNameAndPublisher = "${NormalizedPublisher}.${NormalizedName}"
    }
  }
}

Export-ModuleMember -Function ConvertTo-WinGetNormalizedNameAndPublisher
