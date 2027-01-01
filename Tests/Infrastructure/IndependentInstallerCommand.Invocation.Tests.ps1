# SPDX-License-Identifier: MIT

Describe 'Independent parser invocation' -Tag Unit {
  BeforeAll {
    . (Join-Path $PSScriptRoot '../Support/InstallerParserTestPaths.ps1')
    . (Join-Path $Script:DumplingsInstallerToolkit 'Invoke-IndependentInstallerCommand.ps1')
    $library = (New-Item (Join-Path $TestDrive 'Libraries/Installers') -ItemType Directory -Force).Parent.FullName
    Set-Content -LiteralPath (Join-Path $library 'Installers/Example.psm1') -Value @'
function Expand-Example {
  [CmdletBinding()]
  param($Path, $DestinationPath, [string[]]$DiskSourcePath, $CollisionAction)
  [pscustomobject]@{ Source = $Path; Output = $DestinationPath; Disks = $DiskSourcePath; Collision = $CollisionAction; Process = $PID }
}
function Read-Example {
  [CmdletBinding()]
  param($Path)
  throw 'Bad fixture bytes.'
}
Export-ModuleMember -Function Expand-Example, Read-Example
'@
  }

  It 'resolves paths from the caller without mutating its options or importing parser commands there' {
    $options = @{ DestinationPath = 'TestDrive:/output'; DiskSourcePath = @('TestDrive:/a', 'TestDrive:/b') }
    $result = Invoke-IndependentInstallerCommand $library Example Expand-Example 'TestDrive:/setup.exe' $options
    $result.Source | Should -Be (Join-Path $TestDrive 'setup.exe')
    $result.Output | Should -Be (Join-Path $TestDrive 'output')
    $result.Disks | Should -Be @((Join-Path $TestDrive 'a'), (Join-Path $TestDrive 'b'))
    $result.Collision | Should -Be Rename
    $result.Process | Should -Be $PID
    $options.ContainsKey('CollisionAction') | Should -BeFalse
    Get-Command Expand-Example -ErrorAction Ignore | Should -BeNullOrEmpty
  }

  It 'rejects unsupported providers and interactive conflicts before loading a family' {
    { Invoke-IndependentInstallerCommand $library Example Expand-Example 'env:PATH' } | Should -Throw '*filesystem path*'
    { Invoke-IndependentInstallerCommand $library Example Expand-Example 'x' @{ CollisionAction = 'Prompt' } } | Should -Throw '*noninteractive*'
  }

  It 'selects the same narrow Advanced Installer dependencies in the checkout as in an export' {
    $paths = @(Get-IndependentInstallerImportPath -LibraryRoot (Join-Path $Script:DumplingsInstallerToolkit 'Libraries') -ModuleName AdvancedInstaller -RequireAll)
    ($paths | ForEach-Object { [IO.Path]::GetFileNameWithoutExtension($_) }) | Should -Be @('Runtime', 'Binary', 'FileSystem', 'Archive', 'InstallerDiagnostics', 'InstallerEvidence', 'InstallerInspectionContract')
    [IO.Path]::GetFullPath($paths[2]) | Should -Be (Join-Path $Script:DumplingsInstallerToolkit 'Libraries/ParserSupport/FileSystem.psm1')
    { Get-IndependentInstallerImportPath -LibraryRoot $library -ModuleName AdvancedInstaller -RequireAll } | Should -Throw '*Missing infrastructure module*'
  }

  It 'propagates parser failures and closes the private runspace' {
    $before = @(Get-Runspace).InstanceId
    { Invoke-IndependentInstallerCommand $library Example Read-Example 'x' } | Should -Throw '*Bad fixture bytes*'
    @(Get-Runspace).InstanceId | Should -Be $before
  }
}
