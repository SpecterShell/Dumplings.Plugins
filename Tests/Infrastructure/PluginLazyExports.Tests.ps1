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
    [IO.File]::WriteAllBytes($DummyExe, [byte[]](0x4D, 0x5A, 0x00, 0x00))

    # Case 1: Full Preset.yaml (includes Presets/gpl-parsers.yaml) -> NSIS and Inno start unloaded,
    # then Invoke-UpdateFamilyCommand (via Get-WinGetKnownInstallerManifestInfo) demand-loads them cleanly;
    # Burn and MSIX are already available through WinGet.Update's declared dependencies.
    $OutWithGpl = & $Pwsh -NoProfile -NonInteractive -Command {
      param($Root, $ExePath)
      $ErrorActionPreference = 'Stop'
      Import-Module powershell-yaml -ErrorAction Stop
      foreach ($Lib in 'AssemblyCache', 'Synchronization', 'Execution', 'Logging', 'Framework', 'PluginStore') {
        Import-Module (Join-Path $Root "Core/Libraries/$Lib.psm1") -Global -ErrorAction Stop
      }
      $Plan = Get-DumplingsPluginLoadPlan -Path (Join-Path $Root 'Preset.yaml')
      $Loaded = . (Join-Path $Root 'Core/Libraries/Import-DumplingsPluginLoadPlan.ps1') -Plan $Plan -ActivationFilter Worker -AllowLazy $true -PassThru
      $Prev = Set-DumplingsActivePluginLoader -Loader $Loaded.LoadPlugin -SelectedIds $Loaded.SelectedIds
      try {
        $NsisBefore = $null -ne (Get-Module -Name NSIS)
        $InnoBefore = $null -ne (Get-Module -Name Inno)
        $BurnLoaded = $null -ne (Get-Command -Name Get-BurnInfo -CommandType Function -ErrorAction Ignore)
        $MsixLoaded = $null -ne (Get-Command -Name Get-MSIXInfo -CommandType Function -ErrorAction Ignore)
        $Mod = Get-Module WinGetManifestUpdate
        $NsisErr = $null
        try { $null = & $Mod { param($P) Get-WinGetKnownInstallerManifestInfo -Path $P -InstallerType nullsoft } $ExePath } catch { $NsisErr = $_.Exception.Message }
        $InnoErr = $null
        try { $null = & $Mod { param($P) Get-WinGetKnownInstallerManifestInfo -Path $P -InstallerType inno } $ExePath } catch { $InnoErr = $_.Exception.Message }
        $NsisAfter = $null -ne (Get-Module -Name NSIS)
        $InnoAfter = $null -ne (Get-Module -Name Inno)
        [pscustomobject]@{
          NsisBefore = $NsisBefore
          InnoBefore = $InnoBefore
          BurnLoaded = $BurnLoaded
          MsixLoaded = $MsixLoaded
          NsisAfter  = $NsisAfter
          InnoAfter  = $InnoAfter
          NsisErr    = $NsisErr
          InnoErr    = $InnoErr
        } | ConvertTo-Json -Compress
      } finally {
        $null = Set-DumplingsActivePluginLoader -Loader ($Prev ? $Prev.Loader : $null) -SelectedIds ($Prev ? $Prev.SelectedIds : $null)
        if ($Loaded.Runtime) { $Loaded.Runtime.Dispose() }
      }
    } -args $RepoRoot, $DummyExe
    $LASTEXITCODE | Should -Be 0
    $GplRes = ($OutWithGpl | Select-Object -Last 1) | ConvertFrom-Json
    $GplRes.NsisBefore | Should -BeFalse
    $GplRes.InnoBefore | Should -BeFalse
    $GplRes.BurnLoaded | Should -BeTrue
    $GplRes.MsixLoaded | Should -BeTrue
    $GplRes.NsisAfter | Should -BeTrue
    $GplRes.InnoAfter | Should -BeTrue
    $GplRes.NsisErr | Should -Not -Match 'not recognized|outside the active selection'
    $GplRes.InnoErr | Should -Not -Match 'not recognized|outside the active selection'

    # Case 2: Permissive preset WITHOUT gpl-parsers.yaml -> even if NSIS.psm1 is preloaded in the session,
    # Invoke-UpdateFamilyCommand validates the active preset via Import-DumplingsPlugin first and rejects Installer.NSIS.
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
        $BlockedErr = $null
        try {
          $null = & (Get-Module WinGetManifestUpdate) { param($P) Get-WinGetKnownInstallerManifestInfo -Path $P -InstallerType nullsoft } $ExePath
        } catch {
          $BlockedErr = $_.Exception.Message
        }
        [pscustomobject]@{ BlockedErr = $BlockedErr } | ConvertTo-Json -Compress
      } finally {
        $null = Set-DumplingsActivePluginLoader -Loader ($Prev ? $Prev.Loader : $null) -SelectedIds ($Prev ? $Prev.SelectedIds : $null)
        if ($Loaded.Runtime) { $Loaded.Runtime.Dispose() }
      }
    } -args $RepoRoot, $NoGplPreset, $DummyExe
    $LASTEXITCODE | Should -Be 0
    $NoGplRes = ($OutNoGpl | Select-Object -Last 1) | ConvertFrom-Json
    $NoGplRes.BlockedErr | Should -Match 'outside the active selection'
  }
}
