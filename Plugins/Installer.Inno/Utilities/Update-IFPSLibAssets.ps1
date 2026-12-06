# SPDX-License-Identifier: GPL-3.0-or-later
#Requires -Version 7.4
<#
.SYNOPSIS
  Rebuild and verify the pinned IFPSLib runtime assets.
.DESCRIPTION
  Checks out the exact source revision recorded in IFPSLibAssets.psd1, builds
  IFPSLib for .NET Standard 2.0 using the pinned SDK and a virtual source root,
  verifies versions, SHA-256 and the CodeView path, and optionally replaces the
  redistributed copies. It never runs an installer or IFPS bytecode.
.PARAMETER SourcePath
  Optional local IFPSTools.NET repository containing the pinned revision. The
  build always uses a fresh temporary checkout and never changes the local repository.
.PARAMETER Install
  Replace the verified assemblies and upstream license in their categorized asset directories.
#>
[CmdletBinding()]
param (
  [string]$SourcePath,
  [switch]$Install
)

$ErrorActionPreference = 'Stop'
$AssetRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../Assets'))
$AssemblyRoot = Join-Path $AssetRoot 'Assemblies'
$LicenseRoot = Join-Path $AssetRoot 'Licenses'
$ManifestPath = Join-Path $AssetRoot 'IFPSLibAssets.psd1'
$Manifest = Import-PowerShellDataFile -LiteralPath $ManifestPath
$Repository = if ([string]::IsNullOrWhiteSpace($SourcePath)) { $Manifest.SourceRepository }
else { (Resolve-Path -LiteralPath $SourcePath).Path }
$TempParent = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath([IO.Path]::GetTempPath()))
$TemporaryRoot = [IO.Directory]::CreateTempSubdirectory('Dumplings-IFPSLib-').FullName
$SourcePath = Join-Path $TemporaryRoot 'Source'
$PreviousGitPrompt = $env:GIT_TERMINAL_PROMPT

try {
  $env:GIT_TERMINAL_PROMPT = '0'
  & git clone --quiet --no-checkout --config core.autocrlf=false --config core.eol=lf -- $Repository $SourcePath
  if ($LASTEXITCODE -ne 0) { throw 'Failed to clone the pinned IFPSTools.NET source.' }
  & git -C $SourcePath checkout --quiet --detach $Manifest.SourceCommit
  if ($LASTEXITCODE -ne 0) { throw "Failed to check out IFPSTools.NET commit '$($Manifest.SourceCommit)'." }
  $Head = (& git -C $SourcePath rev-parse HEAD).Trim()
  if ($LASTEXITCODE -ne 0 -or $Head -cne $Manifest.SourceCommit) {
    throw "The IFPSTools.NET checkout is at '$Head', not '$($Manifest.SourceCommit)'."
  }

  @{ sdk = @{ version = $Manifest.TestedDotNetSdk; rollForward = 'disable' } } |
    ConvertTo-Json | Set-Content -LiteralPath (Join-Path $TemporaryRoot 'global.json') -Encoding utf8NoBOM
  $ProjectPath = Join-Path $SourcePath 'IFPSLib\IFPSLib.csproj'
  Push-Location -LiteralPath $TemporaryRoot
  try {
    $DotNetSdk = & dotnet --version
    if ($LASTEXITCODE -ne 0 -or $DotNetSdk -cne $Manifest.TestedDotNetSdk) {
      throw "Install .NET SDK $($Manifest.TestedDotNetSdk) to reproduce the pinned build."
    }
    & dotnet build $ProjectPath --configuration Release --nologo --disable-build-servers "-p:PathMap=$SourcePath=/_/" -p:Deterministic=true -p:DebugType=portable -p:EnableSourceLink=false -p:PdbFile=IFPSLib.pdb
    if ($LASTEXITCODE -ne 0) { throw 'The pinned IFPSLib build failed.' }
  } finally {
    Pop-Location
  }
  $OutputRoot = Join-Path $SourcePath 'IFPSLib\bin\Release\netstandard2.0'
  $Assets = Get-Content -LiteralPath (Join-Path $SourcePath 'IFPSLib\obj\project.assets.json') -Raw | ConvertFrom-Json -AsHashtable
  $Target = $Assets.targets[($Assets.targets.Keys | Select-Object -First 1)]

  $Verified = @(foreach ($Assembly in $Manifest.Assemblies) {
      $BuiltPath = Join-Path $OutputRoot $Assembly.Name
      if (-not (Test-Path -LiteralPath $BuiltPath -PathType Leaf)) {
        # PackageReference assemblies are not copied into a netstandard library's
        # output directory. Resolve the exact restored runtime asset recorded by
        # project.assets.json instead of assuming a user-specific NuGet path.
        foreach ($LibraryEntry in $Target.GetEnumerator()) {
          $RelativeAsset = @($LibraryEntry.Value.runtime.Keys; $LibraryEntry.Value.compile.Keys) |
            Where-Object { [IO.Path]::GetFileName($_) -ceq $Assembly.Name } |
            Select-Object -First 1
          if (-not $RelativeAsset) { continue }
          $PackagePath = $Assets.libraries[$LibraryEntry.Key].path
          foreach ($PackageRoot in $Assets.packageFolders.Keys) {
            $Candidate = Join-Path (Join-Path $PackageRoot $PackagePath) $RelativeAsset
            if (Test-Path -LiteralPath $Candidate -PathType Leaf) {
              $BuiltPath = $Candidate
              break
            }
          }
          if (Test-Path -LiteralPath $BuiltPath -PathType Leaf) { break }
        }
      }
      if (-not (Test-Path -LiteralPath $BuiltPath -PathType Leaf)) { throw "The build did not produce '$($Assembly.Name)'." }
      $Identity = [Reflection.AssemblyName]::GetAssemblyName($BuiltPath)
      if ($Identity.Version.ToString() -cne $Assembly.Version) {
        throw "Assembly '$($Assembly.Name)' has version '$($Identity.Version)', expected '$($Assembly.Version)'."
      }
      $Hash = (Get-FileHash -LiteralPath $BuiltPath -Algorithm SHA256).Hash
      if ($Hash -cne $Assembly.Sha256) {
        throw "Assembly '$($Assembly.Name)' has SHA-256 '$Hash', expected '$($Assembly.Sha256)'. Review the toolchain or update the pinned metadata deliberately."
      }
      if ($Assembly.CodeViewPath) {
        $Reader = [Reflection.PortableExecutable.PEReader]::new([IO.File]::OpenRead($BuiltPath))
        try {
          $Entries = @($Reader.ReadDebugDirectory() | Where-Object Type -EQ CodeView)
          if ($Entries.Count -ne 1 -or !$Entries[0].IsPortableCodeView -or
            $Reader.ReadCodeViewDebugDirectoryData($Entries[0]).Path -cne $Assembly.CodeViewPath) {
            throw "Unexpected CodeView record in '$($Assembly.Name)'."
          }
        } finally { $Reader.Dispose() }
      }
      [pscustomobject]@{ Name = $Assembly.Name; Path = $BuiltPath; Sha256 = $Hash }
    })

  $LicensePath = Join-Path $SourcePath 'LICENSE.txt'
  if ($Install) {
    $null = New-Item -Path $AssemblyRoot -ItemType Directory -Force
    foreach ($Assembly in $Verified) {
      $Destination = Join-Path $AssemblyRoot $Assembly.Name
      if (!(Test-Path -LiteralPath $Destination -PathType Leaf) -or (Get-FileHash -LiteralPath $Destination).Hash -cne $Assembly.Sha256) {
        Copy-Item -LiteralPath $Assembly.Path -Destination $Destination -Force
      }
    }
    $null = New-Item -Path $LicenseRoot -ItemType Directory -Force
    Copy-Item -LiteralPath $LicensePath -Destination (Join-Path $LicenseRoot 'IFPSTools.NET.txt') -Force
  }
  [pscustomobject]@{
    SourceCommit = $Head
    DotNetSdk    = $DotNetSdk
    Installed    = [bool]$Install
    Assemblies   = [string[]]@($Manifest.Assemblies.Name)
  }
} finally {
  $env:GIT_TERMINAL_PROMPT = $PreviousGitPrompt
  if ([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($TemporaryRoot)) -ieq $TempParent -and (Test-Path -LiteralPath $TemporaryRoot)) {
    Remove-Item -LiteralPath $TemporaryRoot -Recurse -Force -ErrorAction SilentlyContinue
  }
}
