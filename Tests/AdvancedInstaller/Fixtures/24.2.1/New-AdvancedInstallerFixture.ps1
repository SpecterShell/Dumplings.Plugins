# SPDX-License-Identifier: MIT
[CmdletBinding(DefaultParameterSetName = 'Prepare')]
param(
  [Parameter(Mandatory)][string]$DestinationPath,
  [Parameter(Mandatory, ParameterSetName = 'Build')][switch]$ApprovedGuestBuild,
  [Parameter(Mandatory, ParameterSetName = 'Build')][string]$CompilerPath,
  [Parameter(Mandatory, ParameterSetName = 'Build')][string]$BuilderMsi
)

$ErrorActionPreference = 'Stop'
$BuilderMsiSha256 = '339962A606722B9458961023288FC899363A5ACD2BC1699E8C49E8E619D757B1'
if ($PSCmdlet.ParameterSetName -eq 'Build') {
  if (-not $ApprovedGuestBuild) { throw 'Build requires explicit approval for use in the validation guest.' }
  $Compiler = Get-Item -LiteralPath $CompilerPath
  $Engine = Get-Item -LiteralPath (Join-Path $Compiler.DirectoryName 'advinst.exe')
  if ($Compiler.Name -ine 'AdvancedInstaller.com' -or $Engine.VersionInfo.FileVersion -notmatch '^24\.2\.1(?:\.0)?$') {
    throw 'Expected AdvancedInstaller.com alongside a 24.2.1 advinst.exe.'
  }
  $Signature = Get-AuthenticodeSignature -LiteralPath $Engine.FullName
  if ($Signature.Status -ne 'Valid' -or $Signature.SignerCertificate.GetNameInfo('SimpleName', $false) -ne 'Caphyon SRL') {
    throw 'The builder engine does not have a valid Caphyon SRL signature.'
  }
  if ((Get-FileHash -LiteralPath $BuilderMsi).Hash -cne $BuilderMsiSha256) {
    throw 'The supplied 24.2.1 builder MSI does not match its published SHA-256.'
  }
}

$DestinationPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($DestinationPath)
if (Test-Path -LiteralPath $DestinationPath) { throw 'The fixture destination must not already exist.' }
$null = New-Item -Path $DestinationPath -ItemType Directory
$Project = Join-Path $DestinationPath 'DumplingsAI2421.aip'
$Script = Join-Path $DestinationPath 'DumplingsAI2421.aic'
$InputFile = Join-Path $DestinationPath 'fixture.txt'
$Bootstrapper = Join-Path $DestinationPath 'DumplingsAI2421-SetupFiles/DumplingsAI2421.exe'

[IO.File]::WriteAllText($InputFile, "Dumplings Advanced Installer fixture.`r`n", [Text.Encoding]::ASCII)
# The AIC format requires a BOM for Unicode input so paths outside ASCII still work.
[IO.File]::WriteAllLines($Script, [string[]]@(
    ';aic'
    'SetProperty ProductName="Dumplings Advanced Installer Fixture"'
    'SetProperty Manufacturer=Dumplings'
    'SetVersion 1.0.0'
    'SetOutputType ExeInside'
    'SetPackageName DumplingsAI2421.msi'
    'SetPackageName DumplingsAI2421.exe'
    "AddFile APPDIR `"$InputFile`""
    'ResetSig'
    'Save'
    'Build'
  ), [Text.Encoding]::Unicode)

if (-not $ApprovedGuestBuild) { return (Get-Item -LiteralPath $Script) }

& $Compiler.FullName /newproject $Project -type professional -lang en
if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $Project -PathType Leaf)) { throw 'Advanced Installer could not create the project.' }
& $Compiler.FullName /execute $Project $Script
if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $Bootstrapper -PathType Leaf)) { throw 'Advanced Installer did not build the requested EXE.' }

$Evidence = [ordered]@{
  BuilderMsiSha256   = $BuilderMsiSha256
  EngineSha256       = (Get-FileHash -LiteralPath $Engine.FullName).Hash
  EngineVersion      = $Engine.VersionInfo.FileVersion
  ProjectSha256      = (Get-FileHash -LiteralPath $Project).Hash
  InputSha256        = (Get-FileHash -LiteralPath $InputFile).Hash
  BootstrapperSize   = (Get-Item -LiteralPath $Bootstrapper).Length
  BootstrapperSha256 = (Get-FileHash -LiteralPath $Bootstrapper).Hash
}
$Evidence | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $DestinationPath 'build-evidence.json') -Encoding utf8
