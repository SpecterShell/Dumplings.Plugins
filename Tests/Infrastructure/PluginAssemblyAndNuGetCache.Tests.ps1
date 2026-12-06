# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

BeforeAll {
  $Script:PluginsRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../..'))
  $Script:ToolkitRoot = Join-Path $Script:PluginsRoot 'Plugins/Installer.Toolkit'
  $Script:RuntimeModulePath = Join-Path $Script:ToolkitRoot 'Libraries/Infrastructure/Runtime.psm1'
  $Script:ManifestPath = Join-Path $Script:ToolkitRoot 'Assets/NuGetPackages.psd1'
  Import-Module -Name $Script:RuntimeModulePath -Force -ErrorAction Stop
}

Describe 'Plugin content-hash C# assembly disk cache' {
  It 'honors DUMPLINGS_ASSEMBLY_CACHE overrides, disable tokens, and defaults outside Git' {
    $Prev = $env:DUMPLINGS_ASSEMBLY_CACHE
    try {
      $env:DUMPLINGS_ASSEMBLY_CACHE = ''
      $DefaultDir = Get-DumplingsPluginAssemblyCacheDirectory
      $DefaultDir | Should -Not -BeNullOrEmpty
      $DefaultDir.StartsWith($Script:PluginsRoot, [StringComparison]::OrdinalIgnoreCase) | Should -BeFalse

      $Custom = Join-Path $TestDrive 'custom-asm-cache'
      $env:DUMPLINGS_ASSEMBLY_CACHE = $Custom
      Get-DumplingsPluginAssemblyCacheDirectory | Should -BeExactly ([IO.Path]::GetFullPath($Custom))

      foreach ($Token in '0', 'off', 'none', 'false') {
        $env:DUMPLINGS_ASSEMBLY_CACHE = $Token
        Get-DumplingsPluginAssemblyCacheDirectory | Should -BeNullOrEmpty
      }
    } finally {
      $env:DUMPLINGS_ASSEMBLY_CACHE = $Prev
    }
  }

  It 'computes a CRLF-invariant v1 SHA-256 key that changes when source or options change' {
    $SrcA = Join-Path $TestDrive 'KeyA.cs'
    $SrcB = Join-Path $TestDrive 'KeyB.cs'
    $SrcC = Join-Path $TestDrive 'KeyC.cs'
    [IO.File]::WriteAllText($SrcA, "namespace K { public class C { }`r`n}")
    [IO.File]::WriteAllText($SrcB, "namespace K { public class C { }`n}")
    [IO.File]::WriteAllText($SrcC, "namespace K { public class C { int x; }`n}")

    # Copy KeyB to same filename in another subdir so src-name matches KeyA.
    $Sub = Join-Path $TestDrive 'lf-copy'
    $null = New-Item -ItemType Directory -Path $Sub -Force
    $SrcALf = Join-Path $Sub 'KeyA.cs'
    [IO.File]::Copy($SrcB, $SrcALf, $true)

    $KeyCrLf = Get-DumplingsPluginAssemblyCacheKey -SourcePath @($SrcA)
    $KeyLf = Get-DumplingsPluginAssemblyCacheKey -SourcePath @($SrcALf)
    $KeyChanged = Get-DumplingsPluginAssemblyCacheKey -SourcePath @($SrcC)
    $KeyOpt = Get-DumplingsPluginAssemblyCacheKey -SourcePath @($SrcA) -CompilerOptions @('/optimize+')

    $KeyCrLf | Should -Match '^[0-9a-f]{64}$'
    $KeyCrLf | Should -BeExactly $KeyLf
    $KeyCrLf | Should -Not -BeExactly $KeyChanged
    $KeyCrLf | Should -Not -BeExactly $KeyOpt
  }

  It 'compiles into DUMPLINGS_ASSEMBLY_CACHE on miss and loads from disk on fresh-process hit' {
    $CacheDir = Join-Path $TestDrive 'asm-hit-cache'
    $SrcPath = Join-Path $TestDrive 'PluginCacheProbe.cs'
    [IO.File]::WriteAllText($SrcPath, 'namespace Dumplings.Tests.PluginCache { public static class Probe { public static int Value() => 777; } }')

    $ScriptPath = Join-Path $TestDrive 'RunProbe.ps1'
    @'
param($RuntimeMod, $CacheDir, $SrcPath)
$ErrorActionPreference = 'Stop'
$env:DUMPLINGS_ASSEMBLY_CACHE = $CacheDir
Import-Module -Name $RuntimeMod -Force
$Asm = Import-InstallerManagedSource -Path @($SrcPath) -TypeName 'Dumplings.Tests.PluginCache.Probe'
"$($Asm.Location)|$([Dumplings.Tests.PluginCache.Probe]::Value())"
'@ | Set-Content -LiteralPath $ScriptPath -Encoding utf8NoBOM

    $PwshExe = (Get-Process -Id $PID).Path
    $Out1 = & $PwshExe -NoProfile -NonInteractive -File $ScriptPath $Script:RuntimeModulePath $CacheDir $SrcPath 2>&1
    $LASTEXITCODE | Should -Be 0 -Because ($Out1 -join "`n")
    $Parts1 = ([string]$Out1).Split('|')
    $Parts1[1] | Should -BeExactly '777'
    $Parts1[0].StartsWith([IO.Path]::GetFullPath($CacheDir), [StringComparison]::OrdinalIgnoreCase) | Should -BeTrue
    Test-Path -LiteralPath $Parts1[0] -PathType Leaf | Should -BeTrue
    $MtimeBefore = ([IO.FileInfo]::new($Parts1[0])).LastWriteTimeUtc.Ticks

    $Out2 = & $PwshExe -NoProfile -NonInteractive -File $ScriptPath $Script:RuntimeModulePath $CacheDir $SrcPath 2>&1
    $LASTEXITCODE | Should -Be 0 -Because ($Out2 -join "`n")
    $Parts2 = ([string]$Out2).Split('|')
    $Parts2[0] | Should -BeExactly $Parts1[0]
    $Parts2[1] | Should -BeExactly '777'
    ([IO.FileInfo]::new($Parts2[0])).LastWriteTimeUtc.Ticks | Should -Be $MtimeBefore
  }

  It 'recovers from a corrupt cached DLL and caches standalone Data.Conversion helper' {
    $CacheDir = Join-Path $TestDrive 'asm-corrupt-cache'
    $null = New-Item -ItemType Directory -Path $CacheDir -Force
    $ConvModule = Join-Path $Script:PluginsRoot 'Plugins/Data.Conversion/Data.Conversion.psm1'
    $ConvSource = Join-Path $Script:PluginsRoot 'Plugins/Data.Conversion/Source/Managed/DataConversionHelper.cs'
    $Hash16 = (Get-DumplingsPluginAssemblyCacheKey -SourcePath @($ConvSource)).Substring(0, 16)
    $CachedDll = Join-Path $CacheDir "Dumplings.DataConversion-${Hash16}.dll"
    [IO.File]::WriteAllText($CachedDll, 'NOT-A-VALID-PE-BINARY')

    $ScriptPath = Join-Path $TestDrive 'RunConvRecover.ps1'
    @'
param($ConvMod, $CacheDir)
$ErrorActionPreference = 'Stop'
$env:DUMPLINGS_ASSEMBLY_CACHE = $CacheDir
Import-Module -Name $ConvMod -Force
$Copy = Copy-Object -InputObject ([ordered]@{ A = 1 })
$Asm = [Dumplings.DataConversion.DataConversionHelper].Assembly
"$($Asm.Location)|$($Copy.A)"
'@ | Set-Content -LiteralPath $ScriptPath -Encoding utf8NoBOM

    $PwshExe = (Get-Process -Id $PID).Path
    $Out = & $PwshExe -NoProfile -NonInteractive -File $ScriptPath $ConvModule $CacheDir 2>&1
    $LASTEXITCODE | Should -Be 0 -Because ($Out -join "`n")
    $Parts = ([string]$Out).Split('|')
    $Parts[0] | Should -BeExactly $CachedDll
    $Parts[1] | Should -BeExactly '1'
    ([IO.FileInfo]::new($CachedDll)).Length | Should -BeGreaterThan 1024
  }
}

Describe 'Pinned NuGet external assembly cache and manifest' {
  It 'honors DUMPLINGS_NUGET_CACHE overrides, disable tokens, and defaults outside Git' {
    $Prev = $env:DUMPLINGS_NUGET_CACHE
    try {
      $env:DUMPLINGS_NUGET_CACHE = ''
      $DefaultDir = Get-DumplingsNuGetCacheDirectory
      $DefaultDir | Should -Not -BeNullOrEmpty
      $DefaultDir.StartsWith($Script:PluginsRoot, [StringComparison]::OrdinalIgnoreCase) | Should -BeFalse

      $Custom = Join-Path $TestDrive 'custom-nuget-cache'
      $env:DUMPLINGS_NUGET_CACHE = $Custom
      Get-DumplingsNuGetCacheDirectory | Should -BeExactly ([IO.Path]::GetFullPath($Custom))

      foreach ($Token in '0', 'off', 'none', 'false') {
        $env:DUMPLINGS_NUGET_CACHE = $Token
        Get-DumplingsNuGetCacheDirectory | Should -BeNullOrEmpty
      }
    } finally {
      $env:DUMPLINGS_NUGET_CACHE = $Prev
    }
  }

  It 'validates NuGetPackages.psd1 schema and matching local offline fallback SHA-256 digests' {
    $Manifest = Get-DumplingsNuGetManifest -ManifestPath $Script:ManifestPath
    $Manifest.SchemaVersion | Should -Be 1
    $Manifest.Packages.Keys | Should -Contain 'ZstdSharp.dll'
    $Manifest.Packages.Keys | Should -Contain 'SharpCompress.dll'
    $Manifest.Packages.Keys | Should -Contain 'NativeMemoryArray.dll'
    $Manifest.Packages.Keys | Should -Contain 'Selenium.WebDriver.dll'
    $Manifest.Packages.Keys | Should -Contain 'SabreTools.IO.dll'

    foreach ($Key in $Manifest.Packages.Keys) {
      $Pkg = $Manifest.Packages[$Key]
      $Pkg.PackageId | Should -Not -BeNullOrEmpty
      $Pkg.Version | Should -Not -BeNullOrEmpty
      $Pkg.TargetFramework | Should -Not -BeNullOrEmpty
      $Pkg.RelativeAssemblyPath | Should -Not -BeNullOrEmpty
      $Pkg.PackageUri | Should -Match '^https://api\.nuget\.org/v3-flatcontainer/'
      $Pkg.PackageSha256 | Should -Match '^[0-9A-Fa-f]{64}$'
      $Pkg.AssemblySha256 | Should -Match '^[0-9A-Fa-f]{64}$'
      $Pkg.OwnerPlugin | Should -Not -BeNullOrEmpty
    }

    # Bundled offline fallbacks that match the pinned NuGet version must match AssemblySha256 exactly.
    foreach ($Name in 'ZstdSharp.dll', 'SharpCompress.dll', 'NativeMemoryArray.dll', 'SabreTools.IO.dll') {
      $Pkg = $Manifest.Packages[$Name]
      $Bundled = Join-Path $Script:PluginsRoot "Plugins/$($Pkg.OwnerPlugin)/Assets/Assemblies/$($Pkg.FileName)"
      Test-Path -LiteralPath $Bundled -PathType Leaf | Should -BeTrue
      (Get-FileHash -LiteralPath $Bundled -Algorithm SHA256).Hash | Should -BeExactly $Pkg.AssemblySha256
    }
  }

  It 'resolves verified cached DLLs offline and rejects tampered cache files with fallback' {
    $CacheDir = Join-Path $TestDrive 'nuget-offline-cache'
    $Manifest = Get-DumplingsNuGetManifest -ManifestPath $Script:ManifestPath
    $Zstd = $Manifest.Packages['ZstdSharp.dll']
    $BundledZstd = Join-Path $Script:ToolkitRoot 'Assets/Assemblies/ZstdSharp.dll'
    $Target = Join-Path $CacheDir $Zstd.PackageId.ToLowerInvariant() $Zstd.Version $Zstd.FileName
    $null = New-Item -ItemType Directory -Path ([IO.Path]::GetDirectoryName($Target)) -Force

    # 1. Valid cached file -> NuGetCacheHit offline
    Copy-Item -LiteralPath $BundledZstd -Destination $Target -Force
    $Hit = Resolve-DumplingsNuGetAssembly -Name 'ZstdSharp.dll' -CacheDirectory $CacheDir -LocalFallbackPath @($BundledZstd) -Offline -PassThru
    $Hit.Source | Should -BeExactly 'NuGetCacheHit'
    $Hit.Path | Should -BeExactly $Target

    # 2. Tampered cached file -> SHA-256 rejected, falls back to LocalFallback offline
    [IO.File]::WriteAllText($Target, 'TAMPERED-DLL')
    $Fallback = Resolve-DumplingsNuGetAssembly -Name 'ZstdSharp.dll' -CacheDirectory $CacheDir -LocalFallbackPath @($BundledZstd) -Offline -PassThru
    $Fallback.Source | Should -BeExactly 'LocalFallback'
    $Fallback.Path | Should -BeExactly $BundledZstd

    # 3. Tampered cached file without fallback -> throws offline
    { Resolve-DumplingsNuGetAssembly -Name 'ZstdSharp.dll' -CacheDirectory $CacheDir -Offline } | Should -Throw '*could not be resolved*'
  }
}
