#Requires -Version 7.4
# SPDX-License-Identifier: GPL-2.0-or-later
[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$MsvcRoot,
  [Parameter(Mandatory)][string]$WindowsSdkRoot,
  [string]$Destination = (Join-Path $PSScriptRoot '../../../Assets/Native')
)

$ErrorActionPreference = 'Stop'
$MsvcRoot = (Get-Item -LiteralPath $MsvcRoot).FullName
$WindowsSdkRoot = (Get-Item -LiteralPath $WindowsSdkRoot).FullName
$sdkVersion = (Get-ChildItem -LiteralPath (Join-Path $WindowsSdkRoot 'Lib') -Directory |
    Where-Object { $_.Name -as [version] } | Sort-Object { [version]$_.Name } -Descending | Select-Object -First 1).Name
$source = Join-Path $PSScriptRoot 'LzmaSdk-26.06.zip'
$scratch = [IO.Directory]::CreateTempSubdirectory('dumplings-7z-build-').FullName
$previous = @{ Include = $env:INCLUDE; Lib = $env:LIB; Path = $env:PATH }
try {
  [IO.Compression.ZipFile]::ExtractToDirectory($source, $scratch)
  $env:INCLUDE = @("$MsvcRoot/include", "$WindowsSdkRoot/Include/$sdkVersion/ucrt", "$WindowsSdkRoot/Include/$sdkVersion/shared", "$WindowsSdkRoot/Include/$sdkVersion/um") -join ';'
  foreach ($architecture in 'x64', 'x86', 'arm64') {
    $tools = Join-Path $MsvcRoot "bin/Hostx64/$architecture"
    $env:PATH = "$tools;$($previous.Path)"
    $env:LIB = @("$MsvcRoot/lib/$architecture", "$WindowsSdkRoot/Lib/$sdkVersion/ucrt/$architecture", "$WindowsSdkRoot/Lib/$sdkVersion/um/$architecture") -join ';'
    $output = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath((Join-Path $Destination $architecture))).FullName
    $sources = '7zArcIn', '7zBuf', '7zBuf2', '7zCrc', '7zCrcOpt', '7zFile', '7zStream', 'Bcj2', 'Bra', 'Bra86', 'BraIA64', 'CpuArch', 'Delta', 'LzmaDec', 'Lzma2Dec', 'Ppmd7', 'Ppmd7Dec'
    Push-Location -LiteralPath $scratch
    try {
      & (Join-Path $tools 'cl.exe') /nologo /O2 /MD /Brepro /DWIN32_LEAN_AND_MEAN /DZ7_EXTRACT_ONLY /DZ7_PPMD_SUPPORT /LD `
        "/I$scratch" (Join-Path $PSScriptRoot 'AdvancedInstaller7z.c') @($sources.ForEach({ "$_.c" })) `
        /link /Brepro "/DEF:$PSScriptRoot/AdvancedInstaller7z.def" "/OUT:$output/AdvancedInstaller7z.dll" kernel32.lib
      if ($LASTEXITCODE -ne 0) { throw "The $architecture 7z decoder build failed: $LASTEXITCODE" }
    } finally { Pop-Location }
  }
} finally {
  $env:INCLUDE = $previous.Include
  $env:LIB = $previous.Lib
  $env:PATH = $previous.Path
  $tempRoot = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath([IO.Path]::GetTempPath()))
  if ([IO.Path]::GetDirectoryName($scratch) -eq $tempRoot -and [IO.Path]::GetFileName($scratch) -like 'dumplings-7z-build-*') {
    Remove-Item -LiteralPath $scratch -Recurse -Force
  }
}
