# SPDX-License-Identifier: MIT

$Script:PluginAssemblyCacheSchemaVersion = 'v1'
$Script:DumplingsNuGetManifestCache = $null
$Script:DumplingsNuGetManifestStamp = $null

function Use-InstallerRuntimeLoadLock {
  <#
  .SYNOPSIS
    Serialize process-wide Add-Type and assembly-load operations
  .PARAMETER ScriptBlock
    The loader operation to run while holding the named mutex
  #>
  param (
    [Parameter(Mandatory)]
    [scriptblock]$ScriptBlock
  )

  # Type visibility is process-wide while PowerShell module state is runspace-local. The named
  # mutex closes the race where parallel task runspaces both pass a PSTypeName check before one
  # of their Add-Type calls publishes the shared types.
  $Mutex = [System.Threading.Mutex]::new($false, 'Local\Dumplings-InstallerInfrastructure-Loader')
  $Acquired = $false
  try {
    try {
      $Acquired = $Mutex.WaitOne([TimeSpan]::FromMinutes(2))
    } catch [System.Threading.AbandonedMutexException] {
      $Acquired = $true
    }
    if (-not $Acquired) { throw 'Timed out waiting for the shared installer infrastructure loader' }
    & $ScriptBlock
  } finally {
    if ($Acquired) { $Mutex.ReleaseMutex() }
    $Mutex.Dispose()
  }
}

function Get-DumplingsPluginAssemblyCacheDirectory {
  <#
  .SYNOPSIS
    Resolve the content-hash C# assembly cache directory outside Git.
  .DESCRIPTION
    Delegates to Core's Get-DumplingsAssemblyCacheDirectory when loaded. Otherwise honors
    $env:DUMPLINGS_ASSEMBLY_CACHE ('0', 'off', 'none', 'false' disable disk caching) and
    defaults to a per-user cache directory outside the repository.
  #>
  [CmdletBinding()]
  [OutputType([string])]
  param ()

  if (Get-Command -Name 'Get-DumplingsAssemblyCacheDirectory' -ErrorAction Ignore) {
    return Get-DumplingsAssemblyCacheDirectory
  }

  $Override = $env:DUMPLINGS_ASSEMBLY_CACHE
  if (-not [string]::IsNullOrWhiteSpace($Override)) {
    $Trimmed = $Override.Trim()
    if ($Trimmed -in '0', 'off', 'none', 'false') { return $null }
    return [IO.Path]::GetFullPath($Trimmed)
  }

  if ($IsWindows) {
    if (-not [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
      return [IO.Path]::GetFullPath((Join-Path $env:LOCALAPPDATA 'Dumplings/AssemblyCache'))
    }
    return [IO.Path]::GetFullPath((Join-Path ([IO.Path]::GetTempPath()) 'Dumplings/AssemblyCache'))
  }

  if (-not [string]::IsNullOrWhiteSpace($env:XDG_CACHE_HOME)) {
    return [IO.Path]::GetFullPath((Join-Path $env:XDG_CACHE_HOME 'dumplings/assemblies'))
  }
  if (-not [string]::IsNullOrWhiteSpace($HOME)) {
    return [IO.Path]::GetFullPath((Join-Path $HOME '.cache/dumplings/assemblies'))
  }
  return [IO.Path]::GetFullPath((Join-Path ([IO.Path]::GetTempPath()) 'dumplings/assemblies'))
}

function Get-DumplingsPluginAssemblyCacheKey {
  <#
  .SYNOPSIS
    Compute the deterministic v1 SHA-256 cache key for a C# source set.
  .PARAMETER SourcePath
    Ordered list of C# source file paths.
  .PARAMETER CompilerOptions
    Optional compiler switches passed to Add-Type.
  .PARAMETER ReferencedAssemblies
    Optional referenced assembly names or filesystem paths passed to Add-Type.
  #>
  [CmdletBinding()]
  [OutputType([string])]
  param (
    [Parameter(Mandatory)][string[]]$SourcePath,
    [string[]]$CompilerOptions = @(),
    [string[]]$ReferencedAssemblies = @()
  )

  if (Get-Command -Name 'Get-DumplingsAssemblyCacheKey' -ErrorAction Ignore) {
    return Get-DumplingsAssemblyCacheKey -SourcePath $SourcePath -CompilerOptions $CompilerOptions -ReferencedAssemblies $ReferencedAssemblies
  }

  $Platform = if ($IsWindows) { 'Windows' } elseif ($IsLinux) { 'Linux' } elseif ($IsMacOS) { 'macOS' } else { 'Other' }
  $Utf8 = [Text.UTF8Encoding]::new($false)
  $Hasher = [Security.Cryptography.IncrementalHash]::CreateHash([Security.Cryptography.HashAlgorithmName]::SHA256)
  try {
    $AppendField = {
      param ([string]$Tag, [string]$Value)
      $Hasher.AppendData($Utf8.GetBytes("${Tag}=${Value}`0"))
    }

    & $AppendField 'schema' $Script:PluginAssemblyCacheSchemaVersion
    & $AppendField 'framework' ([Runtime.InteropServices.RuntimeInformation]::FrameworkDescription)
    & $AppendField 'runtime' ([Environment]::Version.ToString())
    & $AppendField 'platform' $Platform
    & $AppendField 'arch' ([Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture.ToString())
    & $AppendField 'ps' ($PSVersionTable.PSVersion.ToString())

    foreach ($Opt in $CompilerOptions) { & $AppendField 'opt' ([string]$Opt) }
    foreach ($Ref in $ReferencedAssemblies) {
      $RefText = [string]$Ref
      if (-not [string]::IsNullOrWhiteSpace($RefText) -and [IO.File]::Exists($RefText)) {
        $Info = [IO.FileInfo]::new($RefText)
        & $AppendField 'ref-file' ("$($Info.Name)|$($Info.Length)|$($Info.LastWriteTimeUtc.Ticks)")
      } else {
        & $AppendField 'ref-name' $RefText
      }
    }
    foreach ($File in $SourcePath) {
      $Full = [IO.Path]::GetFullPath($File)
      if (-not [IO.File]::Exists($Full)) {
        throw [IO.FileNotFoundException]::new("Managed source file not found: '$Full'.", $Full)
      }
      $Normalized = [IO.File]::ReadAllText($Full).Replace("`r`n", "`n")
      & $AppendField 'src-name' ([IO.Path]::GetFileName($Full))
      $Hasher.AppendData($Utf8.GetBytes($Normalized))
      $Hasher.AppendData([byte[]]@(0))
    }
    return [Convert]::ToHexString($Hasher.GetHashAndReset()).ToLowerInvariant()
  } finally {
    $Hasher.Dispose()
  }
}

function Invoke-InstallerCachedManagedLoad {
  param (
    [Parameter(Mandatory)][string]$Name,
    [Parameter(Mandatory)][string[]]$SourceFiles,
    [Parameter(Mandatory)][string]$TypeName,
    [string[]]$CompilerOptions = @(),
    [string[]]$ReferencedAssemblies = @()
  )

  if (Get-Command -Name 'Import-DumplingsManagedAssembly' -ErrorAction Ignore) {
    $CoreParams = @{
      Name         = $Name
      Path         = $SourceFiles
      RequiredType = @($TypeName)
    }
    if ($CompilerOptions.Count -gt 0) { $CoreParams['CompilerOptions'] = $CompilerOptions }
    if ($ReferencedAssemblies.Count -gt 0) { $CoreParams['ReferencedAssemblies'] = $ReferencedAssemblies }
    $null = Import-DumplingsManagedAssembly @CoreParams
    return
  }

  $AddTypeBase = @{ LiteralPath = $SourceFiles; ErrorAction = 'Stop' }
  if ($CompilerOptions.Count -gt 0) { $AddTypeBase['CompilerOptions'] = $CompilerOptions }
  if ($ReferencedAssemblies.Count -gt 0) { $AddTypeBase['ReferencedAssemblies'] = $ReferencedAssemblies }

  $CacheDir = Get-DumplingsPluginAssemblyCacheDirectory
  $Loaded = $false
  if ($null -ne $CacheDir) {
    $FullKey = Get-DumplingsPluginAssemblyCacheKey -SourcePath $SourceFiles -CompilerOptions $CompilerOptions -ReferencedAssemblies $ReferencedAssemblies
    $Hash16 = $FullKey.Substring(0, 16)
    $SafeName = ($Name -replace '[^A-Za-z0-9._-]', '_')
    if ([string]::IsNullOrWhiteSpace($SafeName)) { $SafeName = 'DumplingsPluginAssembly' }
    $TargetDll = Join-Path $CacheDir "${SafeName}-${Hash16}.dll"

    if ([IO.File]::Exists($TargetDll)) {
      try {
        $null = [Reflection.Assembly]::LoadFrom($TargetDll)
        if (([Management.Automation.PSTypeName]$TypeName).Type) {
          $Loaded = $true
        } else {
          try { [IO.File]::Delete($TargetDll) } catch { $null = $_ }
        }
      } catch {
        try { [IO.File]::Delete($TargetDll) } catch { $null = $_ }
      }
    }

    if (-not $Loaded) {
      $TempDll = $null
      try {
        $null = [IO.Directory]::CreateDirectory($CacheDir)
        $TempDll = Join-Path $CacheDir "${SafeName}-${Hash16}.${PID}.$([guid]::NewGuid().ToString('N').Substring(0, 8)).tmp.dll"
        $EmitParams = $AddTypeBase.Clone()
        $EmitParams['OutputAssembly'] = $TempDll
        Add-Type @EmitParams

        $PublishedPath = $TargetDll
        try {
          [IO.File]::Move($TempDll, $TargetDll, $true)
        } catch {
          if ([IO.File]::Exists($TargetDll)) {
            try { [IO.File]::Delete($TempDll) } catch { $null = $_ }
            $PublishedPath = $TargetDll
          } else {
            $PublishedPath = $TempDll
          }
        }
        $TempDll = $null

        $null = [Reflection.Assembly]::LoadFrom($PublishedPath)
        if (([Management.Automation.PSTypeName]$TypeName).Type) { $Loaded = $true }
      } catch {
        if ($TempDll -and [IO.File]::Exists($TempDll)) {
          try { [IO.File]::Delete($TempDll) } catch { $null = $_ }
        }
      }
    }
  }

  if (-not $Loaded) {
    Add-Type @AddTypeBase
  }
}

function Get-DumplingsNuGetCacheDirectory {
  <#
  .SYNOPSIS
    Resolve the external NuGet assembly cache directory outside Git.
  .DESCRIPTION
    Honors $env:DUMPLINGS_NUGET_CACHE when set. Setting DUMPLINGS_NUGET_CACHE to
    '0', 'off', 'none', or 'false' disables downloads and returns $null.
  #>
  [CmdletBinding()]
  [OutputType([string])]
  param ()

  $Override = $env:DUMPLINGS_NUGET_CACHE
  if (-not [string]::IsNullOrWhiteSpace($Override)) {
    $Trimmed = $Override.Trim()
    if ($Trimmed -in '0', 'off', 'none', 'false') { return $null }
    return [IO.Path]::GetFullPath($Trimmed)
  }

  if ($IsWindows) {
    if (-not [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
      return [IO.Path]::GetFullPath((Join-Path $env:LOCALAPPDATA 'Dumplings/NuGetAssemblies'))
    }
    return [IO.Path]::GetFullPath((Join-Path ([IO.Path]::GetTempPath()) 'Dumplings/NuGetAssemblies'))
  }

  if (-not [string]::IsNullOrWhiteSpace($env:XDG_CACHE_HOME)) {
    return [IO.Path]::GetFullPath((Join-Path $env:XDG_CACHE_HOME 'dumplings/nuget-assemblies'))
  }
  if (-not [string]::IsNullOrWhiteSpace($HOME)) {
    return [IO.Path]::GetFullPath((Join-Path $HOME '.cache/dumplings/nuget-assemblies'))
  }
  return [IO.Path]::GetFullPath((Join-Path ([IO.Path]::GetTempPath()) 'dumplings/nuget-assemblies'))
}

function Get-DumplingsNuGetManifest {
  <#
  .SYNOPSIS
    Read the pinned NuGet external assembly manifest (NuGetPackages.psd1).
  .PARAMETER ManifestPath
    Optional override path to a NuGetPackages.psd1 manifest file.
  #>
  [CmdletBinding()]
  [OutputType([hashtable])]
  param ([string]$ManifestPath)

  $ResolvedPath = if ([string]::IsNullOrWhiteSpace($ManifestPath)) {
    [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../../Assets/NuGetPackages.psd1'))
  } else {
    [IO.Path]::GetFullPath($ManifestPath)
  }
  if (-not [IO.File]::Exists($ResolvedPath)) {
    throw "NuGet package manifest not found: '$ResolvedPath'."
  }

  $Info = [IO.FileInfo]::new($ResolvedPath)
  $Stamp = "$ResolvedPath|$($Info.Length)|$($Info.LastWriteTimeUtc.Ticks)"
  if ($null -ne $Script:DumplingsNuGetManifestCache -and $Script:DumplingsNuGetManifestStamp -ceq $Stamp) {
    return $Script:DumplingsNuGetManifestCache
  }

  $Data = Import-PowerShellDataFile -LiteralPath $ResolvedPath
  if ($Data -isnot [Collections.IDictionary] -or -not $Data.Contains('Packages')) {
    throw "Invalid NuGet package manifest (missing Packages map): '$ResolvedPath'."
  }
  $Script:DumplingsNuGetManifestCache = $Data
  $Script:DumplingsNuGetManifestStamp = $Stamp
  return $Data
}

function Test-DumplingsFileSha256 {
  param (
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)][string]$ExpectedSha256
  )

  if (-not [IO.File]::Exists($Path)) { return $false }
  $Actual = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
  return $Actual -ieq $ExpectedSha256
}

function Resolve-DumplingsNuGetAssembly {
  <#
  .SYNOPSIS
    Resolve a pinned external NuGet assembly with SHA-256 verification and local fallback.
  .PARAMETER Name
    Assembly file name (for example 'SharpCompress.dll'), package id ('SharpCompress'), or
    a declared legacy file name ('WebDriver.dll').
  .PARAMETER ManifestPath
    Optional path to a NuGetPackages.psd1 manifest file.
  .PARAMETER CacheDirectory
    Optional override for the NuGet assembly cache directory.
  .PARAMETER LocalFallbackPath
    Optional bundled local assembly path used when offline, cache-disabled, or when the
    default cache has not yet been populated.
  .PARAMETER Offline
    Never attempt network downloads; return an already-cached verified copy or the local fallback.
  .PARAMETER PreferDownload
    Download into the NuGet cache on a cache miss even when LocalFallbackPath exists.
  .PARAMETER PassThru
    Return a structured resolution record instead of only the resolved DLL path.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)][string]$Name,
    [string]$ManifestPath,
    [string]$CacheDirectory,
    [string[]]$LocalFallbackPath = @(),
    [switch]$Offline,
    [switch]$PreferDownload,
    [switch]$PassThru
  )

  $Manifest = Get-DumplingsNuGetManifest -ManifestPath $ManifestPath
  $Entry = $null
  $EntryKey = $null
  foreach ($Key in $Manifest.Packages.Keys) {
    $Candidate = $Manifest.Packages[$Key]
    $LegacyNames = if ($Candidate.Contains('LegacyFileNames') -and $Candidate.LegacyFileNames) { @($Candidate.LegacyFileNames) } else { @() }
    if ($Key -ieq $Name -or $Candidate.FileName -ieq $Name -or $Candidate.PackageId -ieq $Name -or ($LegacyNames -contains $Name)) {
      $Entry = $Candidate
      $EntryKey = $Key
      break
    }
  }
  if ($null -eq $Entry) {
    throw "Assembly '$Name' is not declared in the pinned NuGet package manifest."
  }

  $EffectiveCacheDir = if ($PSBoundParameters.ContainsKey('CacheDirectory')) {
    if ([string]::IsNullOrWhiteSpace($CacheDirectory)) { $null } else { [IO.Path]::GetFullPath($CacheDirectory) }
  } else {
    Get-DumplingsNuGetCacheDirectory
  }

  $ResolvedFallback = $null
  foreach ($CandidatePath in $LocalFallbackPath) {
    if (-not [string]::IsNullOrWhiteSpace($CandidatePath) -and [IO.File]::Exists($CandidatePath)) {
      $ResolvedFallback = [IO.Path]::GetFullPath($CandidatePath)
      break
    }
  }

  $PackageIdLower = ([string]$Entry.PackageId).ToLowerInvariant()
  $Version = [string]$Entry.Version
  $FileName = [string]$Entry.FileName
  $ExpectedDllSha = [string]$Entry.AssemblySha256
  $ExpectedPkgSha = [string]$Entry.PackageSha256
  $CachedDllPath = if ($null -ne $EffectiveCacheDir) {
    Join-Path $EffectiveCacheDir $PackageIdLower $Version $FileName
  } else {
    $null
  }

  # 1. Fast path: verified cached DLL already on disk (0 network I/O).
  if ($null -ne $CachedDllPath -and (Test-DumplingsFileSha256 -Path $CachedDllPath -ExpectedSha256 $ExpectedDllSha)) {
    if ($PassThru) {
      return [pscustomobject]@{
        Name      = $EntryKey
        PackageId = $Entry.PackageId
        Version   = $Version
        Path      = $CachedDllPath
        Source    = 'NuGetCacheHit'
        Sha256    = $ExpectedDllSha
      }
    }
    return $CachedDllPath
  }

  # 2. If offline, downloads disabled, or a matching local fallback exists without explicit download request, use fallback.
  $ExplicitNuGetEnv = (-not [string]::IsNullOrWhiteSpace($env:DUMPLINGS_NUGET_CACHE)) -and ($env:DUMPLINGS_NUGET_CACHE.Trim() -notin '0', 'off', 'none', 'false')
  $ShouldDownload = ($null -ne $CachedDllPath) -and (-not $Offline) -and (
    $PreferDownload -or $ExplicitNuGetEnv -or ($null -eq $ResolvedFallback)
  )

  if (-not $ShouldDownload -and $null -ne $ResolvedFallback) {
    if ($PassThru) {
      return [pscustomobject]@{
        Name      = $EntryKey
        PackageId = $Entry.PackageId
        Version   = $Version
        Path      = $ResolvedFallback
        Source    = 'LocalFallback'
        Sha256    = (Get-FileHash -LiteralPath $ResolvedFallback -Algorithm SHA256).Hash
      }
    }
    return $ResolvedFallback
  }

  # 3. Download pinned .nupkg atomically, verify PackageSha256 + AssemblySha256, publish to cache.
  if ($ShouldDownload) {
    $SafeLock = ($PackageIdLower + '-' + $Version) -replace '[^A-Za-z0-9._-]', '_'
    $Gate = [Threading.Mutex]::new($false, "Local\Dumplings-NuGet-${SafeLock}")
    $Acquired = $false
    try {
      try { $Acquired = $Gate.WaitOne(120000) } catch [Threading.AbandonedMutexException] { $Acquired = $true }
      if (-not $Acquired) { throw "Timed out waiting for NuGet cache lock for '$($Entry.PackageId)' $Version." }

      if (Test-DumplingsFileSha256 -Path $CachedDllPath -ExpectedSha256 $ExpectedDllSha) {
        if ($PassThru) {
          return [pscustomobject]@{
            Name      = $EntryKey
            PackageId = $Entry.PackageId
            Version   = $Version
            Path      = $CachedDllPath
            Source    = 'NuGetCacheHit'
            Sha256    = $ExpectedDllSha
          }
        }
        return $CachedDllPath
      }

      $CacheLeafDir = [IO.Path]::GetDirectoryName($CachedDllPath)
      $TempPkg = $null
      $TempDll = $null
      try {
        $null = [IO.Directory]::CreateDirectory($CacheLeafDir)
        $Token = "${PID}.$([guid]::NewGuid().ToString('N').Substring(0, 8))"
        $TempPkg = Join-Path $CacheLeafDir "${PackageIdLower}.${Version}.${Token}.tmp.nupkg"
        $TempDll = Join-Path $CacheLeafDir "${FileName}.${Token}.tmp.dll"

        Invoke-WebRequest -Uri $Entry.PackageUri -OutFile $TempPkg -UseBasicParsing -TimeoutSec 60 -ErrorAction Stop
        if (-not (Test-DumplingsFileSha256 -Path $TempPkg -ExpectedSha256 $ExpectedPkgSha)) {
          throw "NuGet package SHA-256 mismatch for '$($Entry.PackageId)' $Version."
        }

        Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop
        $Zip = [IO.Compression.ZipFile]::OpenRead($TempPkg)
        try {
          $ZipEntry = $Zip.GetEntry($Entry.RelativeAssemblyPath)
          if ($null -eq $ZipEntry) {
            throw "Entry '$($Entry.RelativeAssemblyPath)' not found in '$($Entry.PackageId)' $Version."
          }
          [IO.Compression.ZipFileExtensions]::ExtractToFile($ZipEntry, $TempDll, $true)
        } finally {
          $Zip.Dispose()
        }

        if (-not (Test-DumplingsFileSha256 -Path $TempDll -ExpectedSha256 $ExpectedDllSha)) {
          throw "Extracted assembly SHA-256 mismatch for '$FileName' in '$($Entry.PackageId)' $Version."
        }

        try {
          [IO.File]::Move($TempDll, $CachedDllPath, $true)
          $TempDll = $null
        } catch {
          if (-not (Test-DumplingsFileSha256 -Path $CachedDllPath -ExpectedSha256 $ExpectedDllSha)) { throw }
        }

        if ($PassThru) {
          return [pscustomobject]@{
            Name      = $EntryKey
            PackageId = $Entry.PackageId
            Version   = $Version
            Path      = $CachedDllPath
            Source    = 'NuGetDownloaded'
            Sha256    = $ExpectedDllSha
          }
        }
        return $CachedDllPath
      } catch {
        if ($null -ne $ResolvedFallback) {
          if ($PassThru) {
            return [pscustomobject]@{
              Name      = $EntryKey
              PackageId = $Entry.PackageId
              Version   = $Version
              Path      = $ResolvedFallback
              Source    = 'LocalFallback'
              Sha256    = (Get-FileHash -LiteralPath $ResolvedFallback -Algorithm SHA256).Hash
            }
          }
          return $ResolvedFallback
        }
        throw
      } finally {
        if ($TempPkg -and [IO.File]::Exists($TempPkg)) { try { [IO.File]::Delete($TempPkg) } catch { $null = $_ } }
        if ($TempDll -and [IO.File]::Exists($TempDll)) { try { [IO.File]::Delete($TempDll) } catch { $null = $_ } }
      }
    } finally {
      if ($Acquired) { $Gate.ReleaseMutex() }
      $Gate.Dispose()
    }
  }

  throw "Pinned NuGet assembly '$Name' could not be resolved from cache or local fallback."
}

function Import-InstallerInfrastructure {
  <#
  .SYNOPSIS
    Compile and load the shared installer infrastructure once
  .NOTES
    The source remains visible and independently consumable in each submodule.
  #>
  if (([System.Management.Automation.PSTypeName]'Dumplings.InstallerInfrastructure.BinaryIO').Type) { return }

  Use-InstallerRuntimeLoadLock {
    # Recheck after entering the critical section because another runspace may have loaded the
    # process-wide types while this caller was waiting.
    if (([System.Management.Automation.PSTypeName]'Dumplings.InstallerInfrastructure.BinaryIO').Type) { return }
    # Checkout and standalone packages keep Libraries and Assets under the same owner.
    # Compile only the shared contract; a family must load its own managed extensions.
    $SourceRoot = Join-Path $PSScriptRoot '../../Source/Managed/InstallerInfrastructure'
    $SourceFiles = @(foreach ($Name in 'BinaryIO.cs', 'PatternSearch.cs', 'PEImageReader.cs') {
        (Get-Item -LiteralPath (Join-Path $SourceRoot $Name) -ErrorAction Stop).FullName
      })
    Invoke-InstallerCachedManagedLoad -Name 'Dumplings.InstallerInfrastructure' -SourceFiles $SourceFiles -TypeName 'Dumplings.InstallerInfrastructure.BinaryIO'
    [Dumplings.InstallerInfrastructure.BinaryIO]::DefaultCopyBufferBytes = [int]$Script:InstallerToolkitActiveLimits.CopyBufferBytes
    [Dumplings.InstallerInfrastructure.PatternSearch]::DefaultChunkSize = [int]$Script:InstallerToolkitActiveLimits.PatternSearchChunkBytes
  }
}

function Import-InstallerManagedAssembly {
  <#
  .SYNOPSIS
    Load a pinned managed assembly from the NuGet cache or submodule asset directory once
  .PARAMETER Name
    File name of the managed assembly below the asset root.
  .PARAMETER Path
    Explicit assembly path, resolved against PowerShell's filesystem location. Use this for
    source-shipped providers outside the standard Assemblies directory.
  .PARAMETER TypeName
    Fully qualified type used to detect whether the assembly is already loaded.
  .PARAMETER AssetRoot
    Explicit asset directory, relative to the caller's PowerShell location. Supply this when
    the active loader and the requested assembly belong to different plugins or submodules.
  #>
  [OutputType([System.Reflection.Assembly])]
  [CmdletBinding(DefaultParameterSetName = 'Asset')]
  param (
    [Parameter(Position = 0, Mandatory, ParameterSetName = 'Asset')][string]$Name,
    [Parameter(Position = 0, Mandatory, ParameterSetName = 'Path')][string]$Path,
    [Parameter(Position = 1, Mandatory)][string]$TypeName,
    [Parameter(Position = 2, ParameterSetName = 'Asset')][string]$AssetRoot
  )

  $LoadedType = [System.Management.Automation.PSTypeName]$TypeName
  if ($LoadedType.Type) { return $LoadedType.Type.Assembly }
  $IsPathParameterSet = $PSCmdlet.ParameterSetName -eq 'Path'
  $ExplicitAssetRoot = (-not $IsPathParameterSet) -and (-not [string]::IsNullOrWhiteSpace($AssetRoot))
  $AssemblyName = if ($IsPathParameterSet) { (Get-Item -LiteralPath $Path -Force -ErrorAction Stop).FullName } else { $Name }
  $SimpleAssemblyName = [IO.Path]::GetFileNameWithoutExtension($AssemblyName)
  Use-InstallerRuntimeLoadLock {
    $LoadedType = [System.Management.Automation.PSTypeName]$TypeName
    if ($LoadedType.Type) { return $LoadedType.Type.Assembly }

    # A compatible dependency may already be loaded from another path before
    # PowerShell caches its public types. Reuse its identity to avoid loading
    # the same strong name twice into the default AssemblyLoadContext.
    $LoadedAssembly = [AppDomain]::CurrentDomain.GetAssemblies() | Where-Object { $_.GetName().Name -ceq $SimpleAssemblyName } | Select-Object -First 1
    if ($LoadedAssembly) {
      if (-not $LoadedAssembly.GetType($TypeName, $false, $false)) {
        throw "Assembly '$SimpleAssemblyName' is already loaded from '$($LoadedAssembly.Location)' but does not expose required type '$TypeName'. Run the incompatible module in a separate PowerShell process."
      }
      return $LoadedAssembly
    }

    $ResolvedAssetRoot = if (-not $ExplicitAssetRoot) {
      [IO.Path]::GetFullPath((Join-Path -Path $PSScriptRoot -ChildPath '..' -AdditionalChildPath '..', 'Assets'))
    } else {
      (Get-Item -LiteralPath $AssetRoot -Force -ErrorAction Stop).FullName
    }
    $LocalAssemblyPath = if ([IO.Path]::IsPathFullyQualified($AssemblyName)) {
      $AssemblyName
    } else {
      Join-Path -Path $ResolvedAssetRoot -ChildPath 'Assemblies' -AdditionalChildPath $AssemblyName
    }

    $AssemblyPath = $LocalAssemblyPath
    if (-not $IsPathParameterSet -and -not [IO.Path]::IsPathFullyQualified($AssemblyName)) {
      # Preserve explicit external test-fixture AssetRoot paths verbatim; for plugin-owned assets,
      # consult the pinned NuGet assembly cache with graceful fallback to the bundled local copy.
      $PluginsRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../../..'))
      $IsPluginOwnedAsset = (-not $ExplicitAssetRoot) -or $ResolvedAssetRoot.StartsWith($PluginsRoot, [StringComparison]::OrdinalIgnoreCase)
      if ($IsPluginOwnedAsset) {
        $ManifestPath = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../../Assets/NuGetPackages.psd1'))
        if ([IO.File]::Exists($ManifestPath)) {
          try {
            $Manifest = Get-DumplingsNuGetManifest -ManifestPath $ManifestPath
            $IsPinned = $false
            foreach ($Key in $Manifest.Packages.Keys) {
              $Candidate = $Manifest.Packages[$Key]
              $Legacy = if ($Candidate.Contains('LegacyFileNames') -and $Candidate.LegacyFileNames) { @($Candidate.LegacyFileNames) } else { @() }
              if ($Key -ieq $AssemblyName -or $Candidate.FileName -ieq $AssemblyName -or ($Legacy -contains $AssemblyName)) {
                $IsPinned = $true
                break
              }
            }
            if ($IsPinned) {
              $AssemblyPath = Resolve-DumplingsNuGetAssembly -Name $AssemblyName -ManifestPath $ManifestPath -LocalFallbackPath @($LocalAssemblyPath)
            }
          } catch {
            if (-not [IO.File]::Exists($LocalAssemblyPath)) { throw }
            $AssemblyPath = $LocalAssemblyPath
          }
        }
      }
    }

    if (-not (Test-Path -LiteralPath $AssemblyPath -PathType Leaf)) { throw "The managed dependency is missing: $AssemblyPath" }
    Add-Type -Path $AssemblyPath -PassThru -ErrorAction Stop | Select-Object -First 1 -ExpandProperty Assembly
  }
}

function Import-InstallerManagedSource {
  <#
  .SYNOPSIS
    Compile or load a related set of managed source files exactly once per process
  .PARAMETER Path
    Source files compiled together. Paths are resolved before Add-Type because the .NET
    process current directory can differ from PowerShell's provider location.
  .PARAMETER TypeName
    A fully qualified type published by the source set and used as the load sentinel.
  .PARAMETER CompilerOptions
    Optional C# compiler switches required by the complete source set, such as /unsafe for a
    reviewed pointer-based implementation. Callers should omit this for ordinary managed code.
  .PARAMETER ReferencedAssemblies
    Optional referenced assembly paths or names required by the source set.
  .OUTPUTS
    The assembly containing TypeName.
  #>
  [OutputType([System.Reflection.Assembly])]
  param (
    [Parameter(Mandatory)][string[]]$Path,
    [Parameter(Mandatory)][string]$TypeName,
    [string[]]$CompilerOptions,
    [string[]]$ReferencedAssemblies
  )

  $LoadedType = [System.Management.Automation.PSTypeName]$TypeName
  if ($LoadedType.Type) { return $LoadedType.Type.Assembly }

  # Resolve the complete source set before taking the process-wide compiler lock. This keeps
  # slow filesystem failures outside the critical section and gives Add-Type absolute paths.
  $SourceFiles = [Collections.Generic.List[string]]::new()
  foreach ($SourcePath in $Path) {
    $SourceFiles.Add((Get-Item -LiteralPath $SourcePath -Force -ErrorAction Stop).FullName)
  }
  if ($SourceFiles.Count -eq 0) { throw 'At least one managed source file is required.' }

  return Use-InstallerRuntimeLoadLock {
    # A competing runspace may have compiled this source set while this caller waited.
    $LoadedType = [System.Management.Automation.PSTypeName]$TypeName
    if ($LoadedType.Type) { return $LoadedType.Type.Assembly }
    $LoadParams = @{
      Name        = $TypeName
      SourceFiles = @($SourceFiles)
      TypeName    = $TypeName
    }
    if ($CompilerOptions) { $LoadParams['CompilerOptions'] = $CompilerOptions }
    if ($ReferencedAssemblies) { $LoadParams['ReferencedAssemblies'] = $ReferencedAssemblies }
    Invoke-InstallerCachedManagedLoad @LoadParams
    $LoadedType = [System.Management.Automation.PSTypeName]$TypeName
    if (-not $LoadedType.Type) { throw "Managed source compilation did not publish the expected type '$TypeName'." }
    return $LoadedType.Type.Assembly
  }
}

$Script:InstallerToolkitDefaultLimits = @{
  CopyBufferBytes                = 1048576
  PatternSearchChunkBytes        = 1048576
  SeekableMemoryThresholdBytes   = 16777216
  PeMaximumResources             = 10000
  PeMaximumResourceBytes         = 134217728
  PePartialMaximumReadBytes      = 1048576
  CabinetMaximumEntries          = 65536
  CabinetMaximumExpandedBytes    = 4294967296L
  CabinetMaximumDecodedBytes     = 4294967296L
  CabinetPartialMaximumReadBytes = 1048576
  ZipMemberMaximumReadBytes      = 8388608
  ArchiveMaximumExpandedBytes       = 2147483648L
  ArchiveMaximumEntries             = 65536
  ArchiveMaximumLzmaDictionaryBytes = 268435456
}
$Script:InstallerToolkitActiveLimits = $Script:InstallerToolkitDefaultLimits.Clone()

function Get-InstallerToolkitLimits {
  <#
  .SYNOPSIS
    Return the active configurable buffer and parser limit defaults for Installer.Toolkit.
  #>
  [OutputType([hashtable])]
  param ()
  return $Script:InstallerToolkitActiveLimits
}

function Set-InstallerToolkitLimits {
  <#
  .SYNOPSIS
    Apply plugin configuration overrides to Installer.Toolkit defaults and return the previous snapshot.
  .PARAMETER Configuration
    Optional key-value overrides matching Installer.Toolkit Defaults.psd1 keys.
  #>
  [OutputType([hashtable])]
  param ([AllowNull()][Collections.IDictionary]$Configuration)
  $Previous = $Script:InstallerToolkitActiveLimits.Clone()
  $Next = $Script:InstallerToolkitDefaultLimits.Clone()
  if ($null -ne $Configuration) {
    foreach ($Key in $Script:InstallerToolkitDefaultLimits.Keys) {
      if ($Configuration.Contains($Key) -and $null -ne $Configuration[$Key]) {
        $Next[$Key] = $Configuration[$Key]
      }
    }
  }
  $Script:InstallerToolkitActiveLimits = $Next
  if (([System.Management.Automation.PSTypeName]'Dumplings.InstallerInfrastructure.BinaryIO').Type) {
    [Dumplings.InstallerInfrastructure.BinaryIO]::DefaultCopyBufferBytes = [int]$Next.CopyBufferBytes
  }
  if (([System.Management.Automation.PSTypeName]'Dumplings.InstallerInfrastructure.PatternSearch').Type) {
    [Dumplings.InstallerInfrastructure.PatternSearch]::DefaultChunkSize = [int]$Next.PatternSearchChunkBytes
  }
  return $Previous
}

function Import-InstallerArchiveDependency {
  <#
  .SYNOPSIS
    Load the pinned ZstdSharp and SharpCompress assemblies in dependency order
  #>
  if (([System.Management.Automation.PSTypeName]'SharpCompress.Archives.ArchiveFactory').Type) { return }
  $null = Import-InstallerManagedAssembly -Name 'ZstdSharp.dll' -TypeName 'ZstdSharp.Decompressor'
  $null = Import-InstallerManagedAssembly -Name 'SharpCompress.dll' -TypeName 'SharpCompress.Archives.ArchiveFactory'
}

Export-ModuleMember -Function Use-InstallerRuntimeLoadLock, Get-DumplingsPluginAssemblyCacheDirectory, Get-DumplingsPluginAssemblyCacheKey, Get-DumplingsNuGetCacheDirectory, Get-DumplingsNuGetManifest, Resolve-DumplingsNuGetAssembly, Import-InstallerInfrastructure, Import-InstallerManagedAssembly, Import-InstallerManagedSource, Import-InstallerArchiveDependency, Get-InstallerToolkitLimits, Set-InstallerToolkitLimits
