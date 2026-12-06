# SPDX-License-Identifier: Apache-2.0
# Historical benchmark for the removed aggregate checkout. Use the current per-owner profiling tools.

[CmdletBinding()]
param (
  [string]$NSISPath,
  [string]$NSISBaselineModulePath,
  [string]$ChromiumPath,
  [string]$InnoPath,
  [string]$InnoExtractName,
  [string]$SetupFactoryPath,
  [string]$AdvancedInstallerPath,
  [string]$QtInstallerFrameworkPath,
  [string]$Install4jPath,
  [string]$InstallBuilderPath,
  [string]$SquirrelPath,
  [string]$BurnPath,
  [string]$MsiPath,
  [string]$TauriPath,
  [string]$ActualInstallerPath,
  [string]$ActualInstallerCompanionFile,
  [string[]]$DellUpdatePackagePath,
  [string]$OutputPath,
  [string]$MSIXPath
)

. (Join-Path $PSScriptRoot '..\Support\TestBootstrap.ps1')

$PluginRoot = [IO.Path]::GetFullPath((Join-Path $Script:DumplingsPluginRoot '.'))
if (!(Test-Path -LiteralPath (Join-Path $PluginRoot 'Index.ps1') -PathType Leaf)) {
  throw 'This historical benchmark requires an archived checkout with the removed plugin Index.ps1.'
}

function Invoke-InstallerParserBenchmark {
  <#
  .SYNOPSIS
    Run one parser in an isolated PowerShell process and record time and peak working set
  #>
  param (
    [Parameter(Mandatory)][string]$Name,
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)][string]$Expression,
    [string]$InitializationExpression
  )

  if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
  $ResolvedPath = (Get-Item -LiteralPath $Path -Force).FullName
  $ScriptText = @"
`$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath '$($PluginRoot.Replace("'", "''"))'
`$InstallerPath = '$($ResolvedPath.Replace("'", "''"))'
$InitializationExpression
[GC]::Collect()
[GC]::WaitForPendingFinalizers()
[GC]::Collect()
`$AllocatedBefore = [GC]::GetTotalAllocatedBytes(`$true)
`$OperationStopwatch = [Diagnostics.Stopwatch]::StartNew()
& {
$Expression
} | Out-Null
`$OperationStopwatch.Stop()
`$Metrics = [pscustomobject]@{
  OperationElapsedMilliseconds = `$OperationStopwatch.Elapsed.TotalMilliseconds
  AllocatedBytes = [GC]::GetTotalAllocatedBytes(`$true) - `$AllocatedBefore
  ManagedBytesAfter = [GC]::GetTotalMemory(`$false)
}
[Console]::Out.WriteLine('__DUMPLINGS_BENCHMARK__:' + (`$Metrics | ConvertTo-Json -Compress))
"@
  $EncodedCommand = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($ScriptText))
  $StandardOutput = Join-Path ([IO.Path]::GetTempPath()) "Dumplings-Benchmark-$([guid]::NewGuid().ToString('N')).out"
  $StandardError = "$StandardOutput.err"
  $Stopwatch = [Diagnostics.Stopwatch]::StartNew()
  $Process = Start-Process -FilePath (Get-Command pwsh).Source -ArgumentList '-NoLogo', '-NoProfile', '-EncodedCommand', $EncodedCommand -WindowStyle Hidden -PassThru -RedirectStandardOutput $StandardOutput -RedirectStandardError $StandardError
  $PeakWorkingSetBytes = 0L
  while (-not $Process.HasExited) {
    try { $Process.Refresh(); $PeakWorkingSetBytes = [Math]::Max($PeakWorkingSetBytes, $Process.WorkingSet64) } catch { }
    Start-Sleep -Milliseconds 50
  }
  $Process.WaitForExit()
  $Stopwatch.Stop()
  try {
    $Metrics = $null
    if ($Process.ExitCode -eq 0) {
      $MetricsLine = Get-Content -LiteralPath $StandardOutput | Where-Object { $_.StartsWith('__DUMPLINGS_BENCHMARK__:') } | Select-Object -Last 1
      if ($MetricsLine) { $Metrics = $MetricsLine.Substring('__DUMPLINGS_BENCHMARK__:'.Length) | ConvertFrom-Json }
    }
    [pscustomobject]@{
      Name                         = $Name
      Path                         = $ResolvedPath
      Length                       = (Get-Item -LiteralPath $ResolvedPath).Length
      ElapsedMilliseconds          = $Stopwatch.ElapsedMilliseconds
      OperationElapsedMilliseconds = $Metrics ? [Math]::Round([double]$Metrics.OperationElapsedMilliseconds, 2) : $null
      AllocatedBytes               = $Metrics ? [long]$Metrics.AllocatedBytes : $null
      ManagedBytesAfter            = $Metrics ? [long]$Metrics.ManagedBytesAfter : $null
      PeakWorkingSetBytes          = $PeakWorkingSetBytes
      ExitCode                     = $Process.ExitCode
      Error                        = if ($Process.ExitCode -ne 0) { Get-Content -LiteralPath $StandardError -Raw } else { $null }
    }
  } finally {
    Remove-Item -LiteralPath $StandardOutput, $StandardError -Force -ErrorAction SilentlyContinue
  }
}

function Invoke-InProcessInstallerParserBenchmark {
  param (
    [Parameter(Mandatory)][string]$Name,
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)][string]$Expression,
    [string]$Family = $Name,
    [string]$ModulePath,
    [string]$InitializationExpression
  )

  if (!$ModulePath) { $ModulePath = Join-Path $Script:DumplingsModuleRoot "Plugins/Installer.$Family.InProcess/Libraries/Installers/$Family.psm1" }
  $EscapedModule = $ModulePath.Replace("'", "''")
  $Operation = @"
foreach (`$ModuleName in 'Runtime', 'Binary', 'FileSystem', 'Archive', 'PE', 'InstallerDiagnostics', 'InstallerEvidence') {
  `$Directory = `$ModuleName -eq 'FileSystem' ? 'ParserSupport' : 'Infrastructure'
  Import-Module (Join-Path './Plugins/Installer.Toolkit/Libraries' "`$Directory/`$ModuleName.psm1") -Force
}
Import-Module -Name '$EscapedModule' -Force
$Expression
"@
  Invoke-InstallerParserBenchmark -Name $Name -Path $Path -Expression $Operation -InitializationExpression $InitializationExpression
}

$Results = @(
  if ($NSISPath) {
    if ($NSISBaselineModulePath -and (Test-Path -LiteralPath $NSISBaselineModulePath)) {
      $BaselineModule = (Get-Item -LiteralPath $NSISBaselineModulePath -Force).FullName
      Invoke-InProcessInstallerParserBenchmark -Name NSISBaseline -Path $NSISPath -ModulePath $BaselineModule -InitializationExpression 'if (-not $env:windir) { $env:windir = ''C:\Windows'' }' -Expression "Get-NSISInfo -Path `$InstallerPath"
    }
    Invoke-InProcessInstallerParserBenchmark -Name NSIS -Path $NSISPath -Expression "Get-NSISInfo -Path `$InstallerPath"
  }
  if ($ChromiumPath) {
    Invoke-InstallerParserBenchmark -Name Chromium -Path $ChromiumPath -Expression ". .\Index.ps1; Get-ChromiumSetupInfo -Path `$InstallerPath"
  }
  if ($InnoPath) {
    Invoke-InProcessInstallerParserBenchmark -Name Inno -Path $InnoPath -Expression "Get-InnoInfo -Path `$InstallerPath"
    if ($InnoExtractName) {
      $ExtractName = $InnoExtractName.Replace("'", "''")
      Invoke-InProcessInstallerParserBenchmark -Name InnoExtract -Path $InnoPath -Family Inno -Expression "`$DestinationPath = Join-Path ([IO.Path]::GetTempPath()) ('Dumplings-InnoBenchmark-' + [guid]::NewGuid().ToString('N')); try { Expand-InnoInstaller -Path `$InstallerPath -DestinationPath `$DestinationPath -Name '$ExtractName' -CollisionAction Rename } finally { Remove-Item -LiteralPath `$DestinationPath -Recurse -Force -ErrorAction SilentlyContinue }"
    }
  }
  if ($SetupFactoryPath) {
    Invoke-InProcessInstallerParserBenchmark -Name SetupFactory -Path $SetupFactoryPath -Expression "Get-SetupFactoryInfo -Path `$InstallerPath"
  }
  if ($AdvancedInstallerPath) {
    Invoke-InProcessInstallerParserBenchmark -Name AdvancedInstaller -Path $AdvancedInstallerPath -Expression "Get-AdvancedInstallerInfo -Path `$InstallerPath"
  }
  if ($QtInstallerFrameworkPath) {
    Invoke-InProcessInstallerParserBenchmark -Name QtInstallerFramework -Path $QtInstallerFrameworkPath -Expression "Get-QtInstallerFrameworkInfo -Path `$InstallerPath"
  }
  if ($Install4jPath) {
    Invoke-InstallerParserBenchmark -Name Install4j -Path $Install4jPath -InitializationExpression '. .\Index.ps1' -Expression 'Get-Install4jInfo -Path $InstallerPath'
  }
  if ($InstallBuilderPath) {
    Invoke-InstallerParserBenchmark -Name InstallBuilder -Path $InstallBuilderPath -Expression ". .\Index.ps1; Get-InstallBuilderInfo -Path `$InstallerPath"
  }
  if ($SquirrelPath) {
    Invoke-InstallerParserBenchmark -Name Squirrel -Path $SquirrelPath -Expression ". .\Index.ps1; Get-SquirrelInfo -Path `$InstallerPath"
  }
  if ($BurnPath) {
    Invoke-InstallerParserBenchmark -Name Burn -Path $BurnPath -Expression ". .\Index.ps1; `$Info = Get-BurnEngineInfo -Path `$InstallerPath; `$Stub = Get-BurnStub -Path `$InstallerPath; try { Get-BurnManifest -StubPath `$Stub } finally { Remove-Item -LiteralPath `$Stub -Force -ErrorAction SilentlyContinue }"
  }
  if ($MsiPath) {
    Invoke-InstallerParserBenchmark -Name MSI -Path $MsiPath -Expression ". .\Index.ps1; Get-MsiInstallerInfo -Path `$InstallerPath"
  }
  if ($MSIXPath) {
    Invoke-InstallerParserBenchmark -Name MSIXLayout -Path $MSIXPath -InitializationExpression '. .\Index.ps1' -Expression 'Get-MSIXPackageLayout -Path $InstallerPath'
    Invoke-InstallerParserBenchmark -Name MSIXInfo -Path $MSIXPath -InitializationExpression '. .\Index.ps1' -Expression 'Get-MSIXInfo -Path $InstallerPath'
  }
  if ($TauriPath) {
    Invoke-InstallerParserBenchmark -Name TauriExecutable -Path $TauriPath -Expression ". .\Index.ps1; Get-TauriExecutableInfo -Path `$InstallerPath"
  }
  if ($ActualInstallerPath) {
    $CompanionArgument = if ($ActualInstallerCompanionFile) {
      $ResolvedCompanion = (Get-Item -LiteralPath $ActualInstallerCompanionFile -Force).FullName.Replace("'", "''")
      " -CompanionFile '$ResolvedCompanion'"
    } else { '' }
    Invoke-InstallerParserBenchmark -Name ActualInstallerInfo -Path $ActualInstallerPath -InitializationExpression '. .\Index.ps1' -Expression "Get-ActualInstallerInfo -Path `$InstallerPath$CompanionArgument"
    Invoke-InstallerParserBenchmark -Name ActualInstallerExtract -Path $ActualInstallerPath -InitializationExpression '. .\Index.ps1' -Expression "`$DestinationPath = Join-Path ([IO.Path]::GetTempPath()) ('Dumplings-ActualInstallerBenchmark-' + [guid]::NewGuid().ToString('N')); try { Expand-ActualInstallerInstaller -Path `$InstallerPath$CompanionArgument -DestinationPath `$DestinationPath -CollisionAction Rename } finally { Remove-Item -LiteralPath `$DestinationPath -Recurse -Force -ErrorAction SilentlyContinue }"
  }
  foreach ($DellPath in $DellUpdatePackagePath) {
    Invoke-InstallerParserBenchmark -Name DellConfiguration -Path $DellPath -InitializationExpression '. .\Index.ps1' -Expression 'Get-DellUpdatePackageInfo -Path $InstallerPath -SkipNestedAnalysis'
    Invoke-InstallerParserBenchmark -Name DellNestedAnalysis -Path $DellPath -InitializationExpression '. .\Index.ps1' -Expression 'Get-DellUpdatePackageInfo -Path $InstallerPath'
    Invoke-InstallerParserBenchmark -Name DellWinGetAnalysis -Path $DellPath -InitializationExpression '. .\Index.ps1' -Expression 'Get-WinGetInstallerAnalysis -Path $InstallerPath'
  }
) | Where-Object { $null -ne $_ }

$Report = [pscustomobject]@{
  RecordedAt = [DateTimeOffset]::Now
  PowerShell = $PSVersionTable.PSVersion.ToString()
  Results    = $Results
}
if ($OutputPath) {
  $Parent = [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($OutputPath))
  if ($Parent) { $null = New-Item -Path $Parent -ItemType Directory -Force }
  $Report | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $OutputPath -Encoding utf8NoBOM
}
$Report
