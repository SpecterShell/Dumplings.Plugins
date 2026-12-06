. (Join-Path $PSScriptRoot '..\Support\TestBootstrap.ps1')
. (Join-Path $PSScriptRoot '..\Support\InstallerInfrastructureTestSetup.ps1')

BeforeAll {
  $PackageRoot = $Script:DumplingsModuleRoot
  $ToolkitRoot = Join-Path $PackageRoot 'Plugins\Installer.Toolkit'
  $SourceRoots = @(Join-Path $PackageRoot 'Plugins')
}

Describe 'Shared installer infrastructure ownership' {
  It 'keeps one Toolkit copy of common sources, the adapter and archive assets' {
    $SharedFiles = @(
      foreach ($Name in 'Runtime', 'Binary', 'Archive', 'PE', 'InstallerDiagnostics', 'InstallerEvidence') {
        "Libraries/Infrastructure/$Name.psm1"
      }
      foreach ($Name in 'BinaryIO', 'PatternSearch', 'PEImageReader') {
        "Source/Managed/InstallerInfrastructure/$Name.cs"
      }
      'Assets/Assemblies/SharpCompress.dll'
      'Assets/Assemblies/ZstdSharp.dll'
      'Invoke-IndependentInstallerCommand.ps1'
    )
    $Files = Get-ChildItem -LiteralPath $SourceRoots -File -Recurse
    foreach ($RelativePath in $SharedFiles) {
      $Path = [IO.Path]::GetFullPath((Join-Path $ToolkitRoot $RelativePath))
      $Name = Split-Path $RelativePath -Leaf
      @($Files.Where({ $_.Name -eq $Name }).FullName) |
        Should -Be @($Path) -Because "$RelativePath must have one source owner"
    }
  }

  It 'keeps the worker filesystem API separate from the host task helpers' {
    $Modules = Get-ChildItem -LiteralPath $SourceRoots -Filter 'FileSystem.psm1' -File -Recurse
    $WorkerPath = [IO.Path]::GetFullPath((Join-Path $ToolkitRoot 'Libraries/ParserSupport/FileSystem.psm1'))
    $HostPath = [IO.Path]::GetFullPath((Join-Path $ToolkitRoot 'Libraries/Infrastructure/FileSystem.psm1'))
    $Modules.FullName | Sort-Object | Should -Be (@($HostPath, $WorkerPath) | Sort-Object)
    (Get-Command Get-TempFile -Module FileSystem).Module.Path | Should -Be $HostPath
    $ScriptPath = Join-Path $TestDrive 'WorkerFileSystemExports.ps1'
    @'
param([string]$ModulePath)
$Worker = Import-Module -Name $ModulePath -PassThru -ErrorAction Stop
$Worker.ExportedFunctions.Keys | Sort-Object
'@ | Set-Content -LiteralPath $ScriptPath
    $Output = & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File $ScriptPath -ModulePath $WorkerPath 2>&1
    $LASTEXITCODE | Should -Be 0 -Because ($Output -join [Environment]::NewLine)
    $Output | Should -Be @('Resolve-InstallerFileSystemPath', 'Resolve-SafeExtractionPath')
  }

  It 'loads process-wide Toolkit C# types safely from concurrent runspaces' {
    $RuntimeModule = Join-Path $ToolkitRoot 'Libraries\Infrastructure\Runtime.psm1'
    $ScriptPath = Join-Path $TestDrive 'ConcurrentRuntimeLoad.ps1'
    @'
param([string]$RuntimeModule)
$Jobs = 1..8 | ForEach-Object {
  Start-ThreadJob -ScriptBlock {
    param($ModulePath)
    Import-Module -Name $ModulePath -Force
    Import-InstallerInfrastructure
    if (-not ([System.Management.Automation.PSTypeName]'Dumplings.InstallerInfrastructure.PEImageReader').Type) {
      throw 'The shared PEImageReader type was not loaded'
    }
  } -ArgumentList $RuntimeModule
}

$Jobs | Receive-Job -Wait -AutoRemoveJob -ErrorAction Stop
'@ | Set-Content -LiteralPath $ScriptPath

    & (Get-Process -Id $PID).Path -NoProfile -File $ScriptPath -RuntimeModule $RuntimeModule
    $LASTEXITCODE | Should -Be 0
  }

  It 'resolves an explicit relative asset root from the PowerShell location in a fresh process' {
    $RuntimeModule = Join-Path $ToolkitRoot 'Libraries/Infrastructure/Runtime.psm1'
    $PowerShellLocation = Join-Path $TestDrive 'PowerShell location'
    $ProcessLocation = Join-Path $TestDrive 'Process location'
    $RelativeAssets = 'assets [fixture]'
    $AssemblyDirectory = Join-Path $PowerShellLocation $RelativeAssets 'Assemblies'
    $null = New-Item -ItemType Directory -Path $AssemblyDirectory, $ProcessLocation -Force
    $AssemblyPath = Join-Path $AssemblyDirectory 'ZstdSharp.dll'
    Copy-Item -LiteralPath (Join-Path $ToolkitRoot 'Assets/Assemblies/ZstdSharp.dll') -Destination $AssemblyPath

    $ScriptPath = Join-Path $TestDrive 'RelativeAssetRoot.ps1'
    @'
param($RuntimeModule, $PowerShellLocation, $ProcessLocation, $RelativeAssets)
$ErrorActionPreference = 'Stop'
Import-Module -Name $RuntimeModule
Set-Location -LiteralPath $PowerShellLocation
[Environment]::CurrentDirectory = $ProcessLocation
$TypeName = 'ZstdSharp.Decompressor'
if (([Management.Automation.PSTypeName]$TypeName).Type) { throw 'The test assembly was already loaded.' }
(Import-InstallerManagedAssembly -Name 'ZstdSharp.dll' -TypeName $TypeName -AssetRoot $RelativeAssets).Location
'@ | Set-Content -LiteralPath $ScriptPath

    $Output = & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File $ScriptPath $RuntimeModule $PowerShellLocation $ProcessLocation $RelativeAssets 2>&1
    $LASTEXITCODE | Should -Be 0 -Because ($Output -join "`n")
    $Output | Should -Be $AssemblyPath
  }

  It 'compiles a related managed source set once under concurrent calls' {
    $SourceDirectory = Join-Path $TestDrive 'ManagedSource'
    $null = New-Item -Path $SourceDirectory -ItemType Directory
    $FirstSource = Join-Path $SourceDirectory 'Model.cs'
    $SecondSource = Join-Path $SourceDirectory 'Reader.cs'
    [IO.File]::WriteAllText($FirstSource, 'namespace Dumplings.Tests.ManagedSourceSet { public sealed partial class Marker { public static string Model => "model"; } }')
    [IO.File]::WriteAllText($SecondSource, 'namespace Dumplings.Tests.ManagedSourceSet { public sealed partial class Marker { public static string Reader => "reader"; } }')
    $RuntimeModule = Join-Path $ToolkitRoot 'Libraries\Infrastructure\Runtime.psm1'

    $Jobs = 1..8 | ForEach-Object {
      Start-ThreadJob -ArgumentList $RuntimeModule, $FirstSource, $SecondSource -ScriptBlock {
        param($ModulePath, $First, $Second)
        Import-Module $ModulePath -Force
        (Import-InstallerManagedSource -Path @($First, $Second) -TypeName 'Dumplings.Tests.ManagedSourceSet.Marker').FullName
      }
    }
    $Assemblies = @($Jobs | Receive-Job -Wait -AutoRemoveJob -ErrorAction Stop)

    $Assemblies | Select-Object -Unique | Should -HaveCount 1
    [Dumplings.Tests.ManagedSourceSet.Marker]::Model | Should -Be 'model'
    [Dumplings.Tests.ManagedSourceSet.Marker]::Reader | Should -Be 'reader'
  }

  It 'prevents parser-local whole-file buffers and decoder constructors' {
    $InstallerRoots = @(Get-ChildItem -LiteralPath $SourceRoots -Directory -Filter 'Installer.*')
    $InstallerRoots.Count | Should -BeGreaterThan 0
    $Violations = [Collections.Generic.List[string]]::new()
    foreach ($Root in $InstallerRoots.FullName) {
      foreach ($File in Get-ChildItem -LiteralPath $Root -Include '*.psm1', '*.ps1' -Recurse -File) {
        if ($File.Name -eq 'Archive.psm1') { continue }
        $Text = Get-Content -LiteralPath $File.FullName -Raw
        if ($Text -match '(?i)ReadAllBytes\s*\(') { $Violations.Add("$($File.FullName): unbounded ReadAllBytes") }
        if ($Text -match '\[(?:IO|System\.IO)\.Compression\.(?:ZLibStream|DeflateStream)|SharpCompress\.Compressors\.(?:LZMA\.LzmaStream|BZip2\.BZip2Stream)') {
          $Violations.Add("$($File.FullName): parser-local decoder construction")
        }
      }
    }
    $Violations | Should -BeNullOrEmpty
  }
}

Describe 'Aggregate parser result ownership' {
  It 'keeps canonical result construction in format parsers' {
    $Modules = Get-ChildItem -LiteralPath $SourceRoots -Filter '*.psm1' -Recurse -File
    $Modules.Name | Should -Not -Contain 'InstallerMetadata.psm1'
    $Modules | Select-String -Pattern 'Complete-InstallerParserInfo' | Should -BeNullOrEmpty
  }
}
