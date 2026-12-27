# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

. (Join-Path $PSScriptRoot '..\Support\TestBootstrap.ps1')

Describe 'Declarative Lazy plugin Exports parity and checkout Import-DumplingsPlugin' -Tag 'Unit' {
  It 'matches Plugin.psd1 Exports exactly against actual imported module exports for every Lazy plugin' {
    $PluginsRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\Plugins'))
    $LazyManifests = @(Get-ChildItem -LiteralPath $PluginsRoot -Filter 'Plugin.psd1' -Recurse -File | Sort-Object FullName | Where-Object {
        $Data = Import-PowerShellDataFile -LiteralPath $_.FullName
        ($Data['Activation'] -ceq 'Lazy') -and (@($Data.Modules).Count -gt 0)
      })
    $LazyManifests.Count | Should -BeGreaterOrEqual 40

    $Mismatches = [Collections.Generic.List[string]]::new()
    foreach ($Manifest in $LazyManifests) {
      $Data = Import-PowerShellDataFile -LiteralPath $Manifest.FullName
      $Id = [string]$Data.Id
      if (-not $Data.Contains('Exports')) {
        $Mismatches.Add("${Id}: missing Exports in Plugin.psd1")
        continue
      }
      $Declared = @([string[]]@($Data.Exports) | Sort-Object -CaseSensitive)
      $Shell = [powershell]::Create()
      try {
        $null = $Shell.AddScript({
            param([string]$Root, [string]$Dir, [string[]]$Modules, [string[]]$Deps)
            $ErrorActionPreference = 'Stop'
            $Visited = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
            $LoadDep = $null
            $LoadDep = {
              param([string]$DepId)
              if (-not $Visited.Add($DepId)) { return }
              $DepDir = Join-Path $Root $DepId
              $DepPsd = Join-Path $DepDir 'Plugin.psd1'
              if (-not (Test-Path -LiteralPath $DepPsd -PathType Leaf)) { return }
              $DepData = Import-PowerShellDataFile -LiteralPath $DepPsd
              foreach ($Sub in @($DepData.Dependencies)) { & $LoadDep $Sub }
              foreach ($ModRel in @($DepData.Modules)) {
                $null = Import-Module -Name (Join-Path $DepDir $ModRel) -Global -ErrorAction Stop
              }
            }
            foreach ($Dep in @($Deps)) { & $LoadDep $Dep }

            $Seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            $Duplicates = [Collections.Generic.List[string]]::new()
            $Unsupported = [Collections.Generic.List[string]]::new()
            $Actual = [Collections.Generic.List[string]]::new()
            foreach ($ModRel in @($Modules)) {
              $Mods = @(Import-Module -Name (Join-Path $Dir $ModRel) -Global -PassThru -ErrorAction Stop)
              foreach ($M in $Mods) {
                foreach ($Entry in $M.ExportedCommands.GetEnumerator()) {
                  if ($Entry.Value.CommandType -notin @('Function', 'Alias')) {
                    $Unsupported.Add("$($Entry.Key):$($Entry.Value.CommandType)")
                  }
                  if (-not $Seen.Add([string]$Entry.Key)) {
                    $Duplicates.Add([string]$Entry.Key)
                  }
                  $Actual.Add([string]$Entry.Key)
                }
              }
            }
            [pscustomobject]@{
              Actual      = @($Actual | Sort-Object -CaseSensitive)
              Duplicates  = $Duplicates.ToArray()
              Unsupported = $Unsupported.ToArray()
            }
          }.ToString()).AddArgument($PluginsRoot).AddArgument($Manifest.DirectoryName).AddArgument([string[]]@($Data.Modules)).AddArgument([string[]]@($Data.Dependencies))
        $Result = $Shell.Invoke()
        if ($Shell.HadErrors) {
          $Mismatches.Add("${Id}: import failed: $($Shell.Streams.Error[0])")
          continue
        }
        $Observed = $Result[0]
        if ($Observed.Unsupported.Count -gt 0) {
          $Mismatches.Add("${Id}: unsupported exported command types: $($Observed.Unsupported -join ', ')")
        }
        if ($Observed.Duplicates.Count -gt 0) {
          $Mismatches.Add("${Id}: duplicate exports across plugin modules: $($Observed.Duplicates -join ', ')")
        }
        $DeclaredSet = [Collections.Generic.HashSet[string]]::new([string[]]$Declared, [StringComparer]::OrdinalIgnoreCase)
        $ActualSet = [Collections.Generic.HashSet[string]]::new([string[]]@($Observed.Actual), [StringComparer]::OrdinalIgnoreCase)
        $Missing = @($ActualSet | Where-Object { -not $DeclaredSet.Contains($_) } | Sort-Object)
        $Extra = @($DeclaredSet | Where-Object { -not $ActualSet.Contains($_) } | Sort-Object)
        if ($Missing.Count -gt 0 -or $Extra.Count -gt 0) {
          $Mismatches.Add("${Id}: missing=[$($Missing -join ', ')] extra=[$($Extra -join ', ')]")
        }
      } finally {
        $Shell.Dispose()
      }
    }
    $Mismatches | Should -BeNullOrEmpty
  }

  It 'exposes Import-DumplingsPlugin to & callers of Import-CheckoutPlugins.ps1 while preserving its return contract' {
    $CheckoutScript = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\Utilities\Import-CheckoutPlugins.ps1'))
    $StoreRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
    $PresetPath = Join-Path $TestDrive 'checkout-lazy-preset.yaml'
    $RelStore = [IO.Path]::GetRelativePath((Split-Path -Parent $PresetPath), $StoreRoot).Replace("'", "''")
    Set-Content -LiteralPath $PresetPath -Value @(
      '- id: store'
      '  name: core:plugin-store'
      '  config:'
      "    path: '$RelStore'"
      '- id: proto'
      '  name: Data.ProtocolBuffers'
    )

    $Shell = [powershell]::Create()
    try {
      $null = $Shell.AddScript({
          param([string]$ScriptPath, [string]$Preset)
          $ErrorActionPreference = 'Stop'
          $Returned = & $ScriptPath -PresetPath $Preset -AllowLazy $true
          $LoadedBefore = $null -ne (Get-Module -Name ProtocolBuffers)
          $RejectedUnselected = $false
          try { Import-DumplingsPlugin -Id 'Provider.Tauri' } catch { $RejectedUnselected = $true }
          $LoadedId = Import-DumplingsPlugin -Id 'Data.ProtocolBuffers' -PassThru
          $LoadedAfter = $null -ne (Get-Module -Name ProtocolBuffers)
          $HasCmd = $null -ne (Get-Command -Name ConvertFrom-ProtoBuf -CommandType Function -ErrorAction Ignore)
          [pscustomobject]@{
            ReturnedNull       = $null -eq $Returned
            LoadedBefore       = $LoadedBefore
            RejectedUnselected = $RejectedUnselected
            LoadedId           = $LoadedId
            LoadedAfter        = $LoadedAfter
            HasCmd             = $HasCmd
          }
        }.ToString()).AddArgument($CheckoutScript).AddArgument($PresetPath)
      $Res = $Shell.Invoke()
      $Shell.Streams.Error | Should -BeNullOrEmpty
      $Res | Should -HaveCount 1
      $Res[0].ReturnedNull | Should -BeTrue
      $Res[0].LoadedBefore | Should -BeFalse
      $Res[0].RejectedUnselected | Should -BeTrue
      $Res[0].LoadedId | Should -BeExactly 'Data.ProtocolBuffers'
      $Res[0].LoadedAfter | Should -BeTrue
      $Res[0].HasCmd | Should -BeTrue
    } finally {
      $Shell.Dispose()
    }

    # Runtime-backed checkout import restores the prior active loader binding when its Runtime is disposed.
    $RuntimePreset = Join-Path $TestDrive 'checkout-runtime-preset.yaml'
    Set-Content -LiteralPath $RuntimePreset -Value @(
      '- id: store'
      '  name: core:plugin-store'
      '  config:'
      "    path: '$RelStore'"
      '- id: content-fmt'
      '  name: Content.Format'
      '- id: browser-common'
      '  name: Browser.Common'
      '- id: pw'
      '  name: Browser.Playwright'
    )
    $Shell2 = [powershell]::Create()
    try {
      $null = $Shell2.AddScript({
          param([string]$ScriptPath, [string]$Preset)
          $ErrorActionPreference = 'Stop'
          $CoreStore = [IO.Path]::GetFullPath((Join-Path (Split-Path -Parent $ScriptPath) '..\..\..\Core\Libraries\PluginStore.psm1'))
          $null = Import-Module $CoreStore -Global -ErrorAction Stop
          $PriorCalls = [Collections.Generic.List[string]]::new()
          $PriorSet = [Collections.Generic.HashSet[string]]::new([string[]]@('Prior.Fake'), [StringComparer]::Ordinal)
          $null = Set-DumplingsActivePluginLoader -Loader { param($Id) $PriorCalls.Add($Id) }.GetNewClosure() -SelectedIds $PriorSet

          $Comp = & $ScriptPath -PresetPath $Preset -AllowLazy $true
          $HasRuntime = $null -ne $Comp -and $null -ne $Comp.Runtime
          $RejectedPriorWhileNested = $false
          try { Import-DumplingsPlugin -Id 'Prior.Fake' } catch { $RejectedPriorWhileNested = $true }
          $Comp.Runtime.Dispose()
          $RestoredPrior = Import-DumplingsPlugin -Id 'Prior.Fake' -PassThru
          [pscustomobject]@{
            HasRuntime               = $HasRuntime
            RejectedPriorWhileNested = $RejectedPriorWhileNested
            RestoredPrior            = $RestoredPrior
            PriorCallCount           = $PriorCalls.Count
          }
        }.ToString()).AddArgument($CheckoutScript).AddArgument($RuntimePreset)
      $Res2 = $Shell2.Invoke()
      $Shell2.Streams.Error | Should -BeNullOrEmpty
      $Res2 | Should -HaveCount 1
      $Res2[0].HasRuntime | Should -BeTrue
      $Res2[0].RejectedPriorWhileNested | Should -BeTrue
      $Res2[0].RestoredPrior | Should -BeExactly 'Prior.Fake'
      $Res2[0].PriorCallCount | Should -Be 1
    } finally {
      $Shell2.Dispose()
    }
  }

  It 'demand-loads Lazy GPL parsers in Invoke-UpdateFamilyCommand when selected and blocks them when excluded from the active preset' {
    $RepoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..\..'))
    if (-not (Test-Path -LiteralPath (Join-Path $RepoRoot 'Preset.yaml') -PathType Leaf) -or
      -not (Test-Path -LiteralPath (Join-Path $RepoRoot 'Core\Libraries\PluginStore.psm1') -PathType Leaf)) {
      Set-ItResult -Skipped -Because 'Requires superproject checkout with Preset.yaml and Core/'
      return
    }
    $Pwsh = Join-Path $PSHOME ($IsWindows ? 'pwsh.exe' : 'pwsh')
    $DummyExe = Join-Path $TestDrive 'cold-dummy.exe'
    # Minimal valid PE32+ (x64) stub so Get-PEArchitectureInfo succeeds while installer parsers reject it cleanly.
    $PeBytes = [byte[]]::new(0x180)
    $PeBytes[0] = 0x4D; $PeBytes[1] = 0x5A # MZ
    $PeBytes[0x3C] = 0x40 # e_lfanew = 0x40
    $PeBytes[0x40] = 0x50; $PeBytes[0x41] = 0x45; $PeBytes[0x42] = 0x00; $PeBytes[0x43] = 0x00 # PE\0\0
    $PeBytes[0x44] = 0x64; $PeBytes[0x45] = 0x86 # Machine = AMD64 (0x8664)
    $PeBytes[0x46] = 0x00; $PeBytes[0x47] = 0x00 # NumberOfSections = 0
    $PeBytes[0x54] = 0xF0; $PeBytes[0x55] = 0x00 # SizeOfOptionalHeader = 0xF0
    $PeBytes[0x56] = 0x22; $PeBytes[0x57] = 0x00 # Characteristics = EXECUTABLE_IMAGE | LARGE_ADDRESS_AWARE
    $PeBytes[0x58] = 0x0B; $PeBytes[0x59] = 0x02 # OptionalHeader Magic = PE32+ (0x020B)
    [IO.File]::WriteAllBytes($DummyExe, $PeBytes)

    # Case 1: Full Preset.yaml (includes Presets/parsers.yaml + Presets/gpl-parsers.yaml) ->
    # ZERO Lazy plugins are promoted to Eager; NSIS, Inno, Burn, MSIX, MSI, InstallShield,
    # DotNetInstaller, and PE start unloaded, then demand-load cleanly through Update & Analysis.
    $OutWithGpl = & $Pwsh -NoProfile -NonInteractive -Command {
      param($Root, $ExePath)
      $ErrorActionPreference = 'Stop'
      Import-Module powershell-yaml -ErrorAction Stop
      foreach ($Lib in 'AssemblyCache', 'Synchronization', 'Execution', 'Logging', 'Framework', 'PluginStore') {
        Import-Module (Join-Path $Root "Core/Libraries/$Lib.psm1") -Global -ErrorAction Stop
      }
      $Plan = Get-DumplingsPluginLoadPlan -Path (Join-Path $Root 'Preset.yaml')
      $PromotedLazy = @($Plan.Entries | Where-Object {
          $_.Metadata -and $_.Metadata['Activation'] -ceq 'Lazy' -and $_.Activation -cne 'Lazy'
        } | ForEach-Object Id)
      $Loaded = . (Join-Path $Root 'Core/Libraries/Import-DumplingsPluginLoadPlan.ps1') -Plan $Plan -ActivationFilter Worker -AllowLazy $true -PassThru
      $Prev = Set-DumplingsActivePluginLoader -Loader $Loaded.LoadPlugin -SelectedIds $Loaded.SelectedIds
      try {
        $UnloadedBefore = @(
          foreach ($ModName in @('NSIS', 'Inno', 'Burn', 'MSIX', 'MSI', 'InstallShield', 'DotNetInstaller', 'PEDependency')) {
            if ($null -ne (Get-Module -Name $ModName)) { $ModName }
          }
        )
        $UpdateMod = Get-Module WinGetManifestUpdate
        $NsisErr = $null
        try { $null = & $UpdateMod { param($P) Get-WinGetKnownInstallerManifestInfo -Path $P -InstallerType nullsoft } $ExePath } catch { $NsisErr = $_.Exception.Message }
        $InnoErr = $null
        try { $null = & $UpdateMod { param($P) Get-WinGetKnownInstallerManifestInfo -Path $P -InstallerType inno } $ExePath } catch { $InnoErr = $_.Exception.Message }
        $BurnErr = $null
        try { $null = & $UpdateMod { param($P) Get-WinGetKnownInstallerManifestInfo -Path $P -InstallerType burn } $ExePath } catch { $BurnErr = $_.Exception.Message }
        $MsixErr = $null
        try { $null = & $UpdateMod { param($P) Get-WinGetKnownInstallerManifestInfo -Path $P -InstallerType msix } $ExePath } catch { $MsixErr = $_.Exception.Message }

        # Analyzer availability helper recognizes selected Lazy parsers without importing them,
        # and Invoke-AnalyzerFamilyCommand demand-loads Installer.PE on first call.
        $AnalysisMod = Get-Module InstallerAnalyzer
        $PeAvail = & $AnalysisMod { Test-AnalyzerFamilyCommandAvailable -Name 'Get-PEDependencyInfo' }
        $PeLoadedBeforeCall = $null -ne (Get-Module -Name PEDependency)
        $DellAvail = & $AnalysisMod { Test-AnalyzerFamilyCommandAvailable -Name 'Get-DellUpdatePackageInfo' }
        $DellLoadedBeforeCall = $null -ne (Get-Module -Name DellUpdatePackage)
        $PeErr = $null
        try { $null = & $AnalysisMod { param($P) Invoke-AnalyzerFamilyCommand -Name 'Get-PEDependencyInfo' -Arguments @{ Path = $P } } $ExePath } catch { $PeErr = $_.Exception.Message }
        $PeLoadedAfterCall = $null -ne (Get-Module -Name PEDependency)

        [pscustomobject]@{
          PromotedLazy         = $PromotedLazy
          UnexpectedLoaded     = $UnloadedBefore
          NsisAfter            = $null -ne (Get-Module -Name NSIS)
          InnoAfter            = $null -ne (Get-Module -Name Inno)
          BurnAfter            = $null -ne (Get-Module -Name Burn)
          MsixAfter            = $null -ne (Get-Module -Name MSIX)
          NsisErr              = $NsisErr
          InnoErr              = $InnoErr
          BurnErr              = $BurnErr
          MsixErr              = $MsixErr
          PeAvail              = $PeAvail
          PeLoadedBeforeCall   = $PeLoadedBeforeCall
          DellAvail            = $DellAvail
          DellLoadedBeforeCall = $DellLoadedBeforeCall
          PeLoadedAfterCall    = $PeLoadedAfterCall
          PeErr                = $PeErr
        } | ConvertTo-Json -Compress
      } finally {
        $null = Set-DumplingsActivePluginLoader -Loader ($Prev ? $Prev.Loader : $null) -SelectedIds ($Prev ? $Prev.SelectedIds : $null)
        if ($Loaded.Runtime) { $Loaded.Runtime.Dispose() }
      }
    } -args $RepoRoot, $DummyExe
    $LASTEXITCODE | Should -Be 0
    $GplRes = ($OutWithGpl | Select-Object -Last 1) | ConvertFrom-Json
    @($GplRes.PromotedLazy) | Should -BeNullOrEmpty
    @($GplRes.UnexpectedLoaded) | Should -BeNullOrEmpty
    $GplRes.NsisAfter | Should -BeTrue
    $GplRes.InnoAfter | Should -BeTrue
    $GplRes.BurnAfter | Should -BeTrue
    $GplRes.MsixAfter | Should -BeTrue
    $GplRes.NsisErr | Should -Not -Match 'not recognized|outside the active selection'
    $GplRes.InnoErr | Should -Not -Match 'not recognized|outside the active selection'
    $GplRes.BurnErr | Should -Not -Match 'not recognized|outside the active selection'
    $GplRes.MsixErr | Should -Not -Match 'not recognized|outside the active selection'
    $GplRes.PeAvail | Should -BeTrue
    $GplRes.PeLoadedBeforeCall | Should -BeFalse
    $GplRes.DellAvail | Should -BeTrue
    $GplRes.DellLoadedBeforeCall | Should -BeFalse
    $GplRes.PeLoadedAfterCall | Should -BeTrue
    $GplRes.PeErr | Should -Not -Match 'not recognized|outside the active selection'

    # Case 2: Minimal preset WITHOUT gpl-parsers.yaml or Installer.PE ->
    # 1) Preloaded decoy Get-NSISInfo is rejected by BOTH Update and Analysis (selection checked first).
    # 2) Analysis without Installer.PE preserves portable architecture evidence and degrades PE dependency fields cleanly.
    $NoGplPreset = Join-Path $TestDrive 'no-gpl-preset.yaml'
    $RelStore = [IO.Path]::GetRelativePath((Split-Path -Parent $NoGplPreset), (Join-Path $RepoRoot 'Modules\Dumplings.Plugins')).Replace("'", "''")
    Set-Content -LiteralPath $NoGplPreset -Value @(
      '- id: store'
      '  name: core:plugin-store'
      '  config:'
      "    path: '$RelStore'"
      '- id: update'
      '  name: WinGet.Update'
    )
    $OutNoGpl = & $Pwsh -NoProfile -NonInteractive -Command {
      param($Root, $Preset, $ExePath)
      $ErrorActionPreference = 'Stop'
      Import-Module powershell-yaml -ErrorAction Stop
      foreach ($Lib in 'AssemblyCache', 'Synchronization', 'Execution', 'Logging', 'Framework', 'PluginStore') {
        Import-Module (Join-Path $Root "Core/Libraries/$Lib.psm1") -Global -ErrorAction Stop
      }
      $Plan = Get-DumplingsPluginLoadPlan -Path $Preset
      $Loaded = . (Join-Path $Root 'Core/Libraries/Import-DumplingsPluginLoadPlan.ps1') -Plan $Plan -ActivationFilter Worker -AllowLazy $true -PassThru
      $Prev = Set-DumplingsActivePluginLoader -Loader $Loaded.LoadPlugin -SelectedIds $Loaded.SelectedIds
      try {
        # Preload a decoy Get-NSISInfo to prove managed workers enforce active-preset selection BEFORE lookup.
        function Global:Get-NSISInfo { 'decoy-bypass' }
        $UpdateBlockedErr = $null
        try {
          $null = & (Get-Module WinGetManifestUpdate) { param($P) Get-WinGetKnownInstallerManifestInfo -Path $P -InstallerType nullsoft } $ExePath
        } catch {
          $UpdateBlockedErr = $_.Exception.Message
        }
        $AnalysisMod = Get-Module InstallerAnalyzer
        $AnalysisNsisAvail = & $AnalysisMod { Test-AnalyzerFamilyCommandAvailable -Name 'Get-NSISInfo' }
        $AnalysisBlockedErr = $null
        try {
          $null = & $AnalysisMod { param($P) Invoke-AnalyzerFamilyCommand -Name 'Get-NSISInfo' -Arguments @{ Path = $P } } $ExePath
        } catch {
          $AnalysisBlockedErr = $_.Exception.Message
        }
        $PeAvail = & $AnalysisMod { Test-AnalyzerFamilyCommandAvailable -Name 'Get-PEDependencyInfo' }
        $PortableRes = & $AnalysisMod { param($P) Get-InstallerPortableEvidence -Path $P } $ExePath
        [pscustomobject]@{
          UpdateBlockedErr   = $UpdateBlockedErr
          AnalysisNsisAvail  = $AnalysisNsisAvail
          AnalysisBlockedErr = $AnalysisBlockedErr
          PeAvail            = $PeAvail
          HasArchInfo        = $null -ne $PortableRes.ArchitectureInfo
          DepInfoIsNull      = $null -eq $PortableRes.DependencyInfo
          RecDepsIsArray     = $PortableRes.RecommendedPackageDependencies -is [array]
          RecDepIdsIsArray   = $PortableRes.RecommendedPackageDependencyIds -is [array]
          RecDepCount        = $PortableRes.RecommendedPackageDependencies.Count
        } | ConvertTo-Json -Compress
      } finally {
        $null = Set-DumplingsActivePluginLoader -Loader ($Prev ? $Prev.Loader : $null) -SelectedIds ($Prev ? $Prev.SelectedIds : $null)
        if ($Loaded.Runtime) { $Loaded.Runtime.Dispose() }
      }
    } -args $RepoRoot, $NoGplPreset, $DummyExe
    $LASTEXITCODE | Should -Be 0
    $NoGplRes = ($OutNoGpl | Select-Object -Last 1) | ConvertFrom-Json
    $NoGplRes.UpdateBlockedErr | Should -Match 'outside the active selection'
    $NoGplRes.AnalysisNsisAvail | Should -BeFalse
    $NoGplRes.AnalysisBlockedErr | Should -Match 'outside the active selection'
    $NoGplRes.PeAvail | Should -BeFalse
    $NoGplRes.HasArchInfo | Should -BeTrue
    $NoGplRes.DepInfoIsNull | Should -BeTrue
    $NoGplRes.RecDepsIsArray | Should -BeTrue
    $NoGplRes.RecDepIdsIsArray | Should -BeTrue
    $NoGplRes.RecDepCount | Should -Be 0
  }

  It 'keeps WinGet.Update and WinGet.Analysis lazy-owner maps bidirectionally synced with AST call sites and Plugin.psd1 Exports' {
    $PluginsRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\Plugins'))
    $LazyExportsByOwner = @{}
    foreach ($Manifest in Get-ChildItem -LiteralPath $PluginsRoot -Filter 'Plugin.psd1' -Recurse -File) {
      $Data = Import-PowerShellDataFile -LiteralPath $Manifest.FullName
      if ($Data['Activation'] -ceq 'Lazy' -and $Data.Contains('Exports')) {
        $Set = [Collections.Generic.HashSet[string]]::new([string[]]@($Data.Exports), [StringComparer]::Ordinal)
        $LazyExportsByOwner[[string]$Data.Id] = $Set
      }
    }

    $Targets = @(
      @{
        Path     = Join-Path $PluginsRoot 'WinGet.Update\Libraries\WinGet\WinGetManifestUpdate.psm1'
        MapVar   = 'WinGetUpdateLazyFamilyOwners'
        GateCmds = @('Invoke-UpdateFamilyCommand')
        SkipCmds = @('Resolve-WinGetPartialArtifactBinding') # Owned by Eager WinGet.Analysis.Partial
      }
      @{
        Path     = Join-Path $PluginsRoot 'WinGet.Analysis\Libraries\Infrastructure\InstallerAnalyzer.psm1'
        MapVar   = 'AnalyzerLazyFamilyOwners'
        GateCmds = @('Invoke-AnalyzerFamilyCommand', 'Test-AnalyzerFamilyCommandAvailable', 'Test-InstallerCandidateFamily')
        SkipCmds = @()
      }
    )

    $Errors = [Collections.Generic.List[string]]::new()
    foreach ($Target in $Targets) {
      $ParseErrors = $null
      $Ast = [System.Management.Automation.Language.Parser]::ParseFile($Target.Path, [ref]$null, [ref]$ParseErrors)
      @($ParseErrors) | Should -BeNullOrEmpty

      # Extract static hashtable literal assigned to $Script:<MapVar>
      $Assign = $Ast.Find({
          param($n)
          $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and
          $n.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and
          $n.Left.VariablePath.UserPath -ceq "Script:$($Target.MapVar)"
        }, $true)
      $Assign | Should -Not -BeNullOrEmpty -Because "Expected `$Script:$($Target.MapVar) in $($Target.Path)"
      $HashAst = $Assign.Right.Find({ param($n) $n -is [System.Management.Automation.Language.HashtableAst] }, $true)
      $Map = @{}
      foreach ($Pair in $HashAst.KeyValuePairs) {
        $K = $Pair.Item1.SafeGetValue()
        $V = $Pair.Item2.PipelineElements[0].Expression.SafeGetValue()
        $Map[[string]$K] = [string]$V
      }

      # Direction 1: Every map entry must point to a real Lazy plugin exporting that command.
      foreach ($Entry in $Map.GetEnumerator()) {
        if (-not $LazyExportsByOwner.ContainsKey($Entry.Value)) {
          $Errors.Add("$($Target.MapVar): '$($Entry.Key)' -> '$($Entry.Value)' is not a Lazy plugin with Exports")
        } elseif (-not $LazyExportsByOwner[$Entry.Value].Contains($Entry.Key)) {
          $Errors.Add("$($Target.MapVar): '$($Entry.Key)' is not exported by Lazy plugin '$($Entry.Value)'")
        }
      }

      # Direction 2: Every literal command dispatched via GateCmds must exist in the map (unless explicitly non-Lazy).
      $Dispatched = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
      foreach ($CmdAst in $Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)) {
        $Callee = $CmdAst.GetCommandName()
        if ($Callee -cnotin $Target.GateCmds) { continue }
        $Elements = $CmdAst.CommandElements
        for ($i = 1; $i -lt $Elements.Count - 1; $i++) {
          if ($Elements[$i] -is [System.Management.Automation.Language.CommandParameterAst] -and
            $Elements[$i].ParameterName -cin @('Name', 'CommandName')) {
            $ValAst = $Elements[$i + 1]
            if ($ValAst -is [System.Management.Automation.Language.StringConstantExpressionAst]) {
              $null = $Dispatched.Add([string]$ValAst.Value)
            }
          }
        }
      }
      foreach ($CmdName in $Dispatched) {
        if ($CmdName -cin $Target.SkipCmds) { continue }
        if (-not $Map.ContainsKey($CmdName)) {
          $Errors.Add("$($Target.MapVar): dispatched command '$CmdName' is missing from owner map")
        }
      }
      # Direction 3: No dead/unused entries left in the owner map.
      foreach ($Key in $Map.Keys) {
        if (-not $Dispatched.Contains($Key)) {
          $Errors.Add("$($Target.MapVar): mapped command '$Key' is never dispatched in $(Split-Path -Leaf $Target.Path)")
        }
      }
    }
    $Errors | Should -BeNullOrEmpty
  }
}
