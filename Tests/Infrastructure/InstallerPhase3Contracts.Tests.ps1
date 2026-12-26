#Requires -Version 7.6
# SPDX-License-Identifier: Apache-2.0

. (Join-Path $PSScriptRoot '..\Support\TestBootstrap.ps1')

BeforeAll {
  $Script:PluginsRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\Plugins'))
  $Script:RepoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..\..'))
  $Script:StageScript = Join-Path $Script:RepoRoot 'Utilities\Testing\New-DumplingsPluginStage.ps1'
  $Script:PwshExe = (Get-Process -Id $PID).Path

  Import-Module (Join-Path $Script:PluginsRoot 'Installer.Toolkit\Libraries\Infrastructure\Runtime.psm1') -Global -ErrorAction Stop
  Import-Module (Join-Path $Script:PluginsRoot 'Installer.Toolkit\Libraries\Infrastructure\Binary.psm1') -Global -ErrorAction Stop
  Import-Module (Join-Path $Script:PluginsRoot 'Installer.Toolkit\Libraries\Infrastructure\FileSystem.psm1') -Global -ErrorAction Stop
  Import-Module (Join-Path $Script:PluginsRoot 'Installer.Toolkit\Libraries\Infrastructure\PE.psm1') -Global -ErrorAction Stop
  Import-Module (Join-Path $Script:PluginsRoot 'Installer.Toolkit\Libraries\Infrastructure\InstallerDiagnostics.psm1') -Global -ErrorAction Stop
  Import-Module (Join-Path $Script:PluginsRoot 'Installer.Toolkit\Libraries\Infrastructure\InstallerEvidence.psm1') -Global -ErrorAction Stop
  Import-Module (Join-Path $Script:PluginsRoot 'Installer.Toolkit\Libraries\Infrastructure\PEArchitecture.psm1') -Global -ErrorAction Stop
  Import-Module (Join-Path $Script:PluginsRoot 'Installer.Toolkit\Libraries\Infrastructure\InstallerFamilyRegistry.psm1') -Global -ErrorAction Stop
  Import-Module (Join-Path $Script:PluginsRoot 'Installer.MSI\Libraries\Installers\MSIExtraction.psm1') -Global -ErrorAction Stop
  Import-Module (Join-Path $Script:PluginsRoot 'Installer.DeployMaster\Libraries\Installers\DeployMaster.psm1') -Global -ErrorAction Stop
  Import-Module (Join-Path $Script:PluginsRoot 'Installer.ActualInstaller\Libraries\Installers\ActualInstaller.psm1') -Global -ErrorAction Stop

  function Invoke-ChildPwsh {
    param([Parameter(Mandatory)][scriptblock]$ScriptBlock, [object[]]$ArgumentList = @())
    $Output = & $Script:PwshExe -NoProfile -NonInteractive -Command $ScriptBlock -args $ArgumentList 2>&1
    [pscustomobject]@{
      ExitCode = $LASTEXITCODE
      Output   = @($Output | ForEach-Object { [string]$_ })
    }
  }

  function New-SyntheticKachinaFixture {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Writes a synthetic test fixture under TestDrive.')]
    param([Parameter(Mandatory)][string]$Path)
    $Bytes = [byte[]]::new(0x2200)
    [BitConverter]::GetBytes([uint16]0x5A4D).CopyTo($Bytes, 0)
    [BitConverter]::GetBytes([uint32]0x100).CopyTo($Bytes, 0x3C)
    [BitConverter]::GetBytes([uint32]0x00004550).CopyTo($Bytes, 0x100)
    [BitConverter]::GetBytes([uint16]0x8664).CopyTo($Bytes, 0x104)
    [BitConverter]::GetBytes([uint16]1).CopyTo($Bytes, 0x106)
    [BitConverter]::GetBytes([uint16]0xF0).CopyTo($Bytes, 0x114)
    [BitConverter]::GetBytes([uint16]0x0022).CopyTo($Bytes, 0x116)
    [BitConverter]::GetBytes([uint16]0x020B).CopyTo($Bytes, 0x118)
    [BitConverter]::GetBytes([uint32]0x200).CopyTo($Bytes, 0x118 + 60)
    [BitConverter]::GetBytes([uint16]2).CopyTo($Bytes, 0x118 + 68)
    [BitConverter]::GetBytes([uint32]16).CopyTo($Bytes, 0x118 + 108)
    [Text.Encoding]::ASCII.GetBytes('.rdata').CopyTo($Bytes, 0x208)
    [BitConverter]::GetBytes([uint32]0x2000).CopyTo($Bytes, 0x210)
    [BitConverter]::GetBytes([uint32]0x1000).CopyTo($Bytes, 0x214)
    [BitConverter]::GetBytes([uint32]0x2000).CopyTo($Bytes, 0x218)
    [BitConverter]::GetBytes([uint32]0x200).CopyTo($Bytes, 0x21C)
    [Text.Encoding]::ASCII.GetBytes('!KachinaInstaller!').CopyTo($Bytes, 0x40)

    $ConfigJson = '{"appName":"PilotApp","publisher":"PilotPub","regName":"PilotReg","exeName":"Pilot.exe","uninstallName":"Pilot.uninst.exe","updaterName":"Pilot.update.exe","programFilesPath":"PilotApp","title":"PilotApp","description":"Pilot","windowTitle":"Pilot Installer","userDataPath":[],"uacStrategy":"force","source":"https://example.invalid/pilot"}'
    $MetadataJson = '{"repo_name":"pilot/app","tag_name":"1.2.3","hashed":[],"patches":[],"deletes":[],"installer":{"size":0,"md5":null,"xxh":null}}'
    $BuildRecord = {
      param([string]$RecName, [string]$Json)
      $DataBytes = [Text.Encoding]::UTF8.GetBytes($Json)
      $NameBytes = [Text.Encoding]::UTF8.GetBytes($RecName)
      $NameLenBe = [BitConverter]::GetBytes([uint16]$NameBytes.Length); [Array]::Reverse($NameLenBe)
      $DataLenBe = [BitConverter]::GetBytes([uint32]$DataBytes.Length); [Array]::Reverse($DataLenBe)
      [byte[]](0x21, 0x49, 0x4E, 0x53) + $NameLenBe + $NameBytes + $DataLenBe + $DataBytes
    }
    $ConfigRecord = & $BuildRecord '.config.json' $ConfigJson
    $MetadataRecord = & $BuildRecord '.metadata.json' $MetadataJson

    $Fs = [IO.File]::Create($Path)
    try {
      $Fs.Write($Bytes, 0, $Bytes.Length)
      $Fs.Write($ConfigRecord, 0, $ConfigRecord.Length)
      $Fs.Write($MetadataRecord, 0, $MetadataRecord.Length)
    } finally {
      $Fs.Dispose()
    }
    return $Path
  }

  function New-SyntheticBurnPeFixture {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Writes a synthetic test fixture under TestDrive.')]
    param([Parameter(Mandatory)][string]$Path)
    $Bytes = [byte[]]::new(0x600)
    [BitConverter]::GetBytes([uint16]0x5A4D).CopyTo($Bytes, 0)
    [BitConverter]::GetBytes([uint32]0x80).CopyTo($Bytes, 0x3C)
    [BitConverter]::GetBytes([uint32]0x00004550).CopyTo($Bytes, 0x80)
    [BitConverter]::GetBytes([uint16]0x014C).CopyTo($Bytes, 0x84)
    [BitConverter]::GetBytes([uint16]1).CopyTo($Bytes, 0x86)
    [BitConverter]::GetBytes([uint16]0xE0).CopyTo($Bytes, 0x94)
    [BitConverter]::GetBytes([uint16]0x010B).CopyTo($Bytes, 0x98)
    [Text.Encoding]::ASCII.GetBytes('.wixburn').CopyTo($Bytes, 0x178)
    [BitConverter]::GetBytes([uint32]0x200).CopyTo($Bytes, 0x178 + 16)
    [BitConverter]::GetBytes([uint32]0x200).CopyTo($Bytes, 0x178 + 20)
    [BitConverter]::GetBytes([uint32]0x00F14300).CopyTo($Bytes, 0x200)
    [BitConverter]::GetBytes([uint32]2).CopyTo($Bytes, 0x204)
    [IO.File]::WriteAllBytes($Path, $Bytes)
    return $Path
  }
}

Describe 'Phase 3 toolkit helpers and interface alignment' -Tag Unit {
  It 'anchors Resolve-InstallerPluginModulePath to caller store and rejects traversal' {
    $IsolatedStore = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $CallerRoot = Join-Path $IsolatedStore 'Plugins\Installer.MSI'
    $null = [IO.Directory]::CreateDirectory($CallerRoot)

    # Relocated store without ChromiumSetup must NOT borrow ChromiumUpdater from the checkout
    $Missing = Resolve-InstallerPluginModulePath -Owner 'Installer.ChromiumSetup' -RelativePath 'Libraries/Installers/ChromiumUpdater.psm1' -PluginRoot $CallerRoot -Optional
    $Missing | Should -BeNullOrEmpty

    # Toolkit resolves to loaded Toolkit root even from a relocated store
    $TkBinary = Resolve-InstallerPluginModulePath -Owner 'Installer.Toolkit' -RelativePath 'Libraries/Infrastructure/Binary.psm1' -PluginRoot $CallerRoot
    Test-Path -LiteralPath $TkBinary -PathType Leaf | Should -BeTrue

    # Invalid owner IDs and traversal must throw even with -Optional
    { Resolve-InstallerPluginModulePath -Owner '../Evil' -RelativePath 'Libraries/a.psm1' -PluginRoot $CallerRoot -Optional } | Should -Throw '*Invalid plugin owner*'
    { Resolve-InstallerPluginModulePath -Owner 'Installer.MSI' -RelativePath '../Installer.ChromiumSetup/a.psm1' -PluginRoot $CallerRoot -Optional } | Should -Throw '*dot segments*'
    { Resolve-InstallerPluginModulePath -Owner 'Installer.MSI' -RelativePath 'C:\Windows\win.ini' -PluginRoot $CallerRoot -Optional } | Should -Throw '*plugin-relative*'
  }

  It 'exposes DestinationPath with Destination alias on Expand-MsiManagedInstaller' {
    $Cmd = Get-Command -Name Expand-MsiManagedInstaller -ErrorAction Stop
    $Cmd.Parameters.ContainsKey('DestinationPath') | Should -BeTrue
    $Cmd.Parameters['DestinationPath'].Aliases | Should -Contain 'Destination'
  }

  It 'normalizes ARP evidence including WOW6432Node, ParentKeyName, SystemComponent, and dual-hive ambiguity' {
    $Writes = @(
      # Visible WOW6432Node non-GUID key under HKLM
      [pscustomobject]@{ Root = 'HKLM'; Key = 'Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\ContosoApp'; Name = 'DisplayName'; Value = 'Contoso App' }
      [pscustomobject]@{ Root = 'HKLM'; Key = 'Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\ContosoApp'; Name = 'DisplayVersion'; Value = '2.0.0' }
      [pscustomobject]@{ Root = 'HKLM'; Key = 'Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\ContosoApp'; Name = 'Publisher'; Value = 'Contoso' }
      # Same ProductCode also written visible under HKCU -> dual-hive ambiguity
      [pscustomobject]@{ Root = 'HKCU'; Key = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\ContosoApp'; Name = 'DisplayName'; Value = 'Contoso App' }
      # Hidden via SystemComponent=1
      [pscustomobject]@{ Root = 'HKLM'; Key = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\HiddenSys'; Name = 'DisplayName'; Value = 'Hidden Sys' }
      [pscustomobject]@{ Root = 'HKLM'; Key = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\HiddenSys'; Name = 'SystemComponent'; Value = 1 }
      # Hidden via ParentKeyName
      [pscustomobject]@{ Root = 'HKLM'; Key = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\HiddenChild'; Name = 'DisplayName'; Value = 'Hidden Child' }
      [pscustomobject]@{ Root = 'HKLM'; Key = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\HiddenChild'; Name = 'ParentKeyName'; Value = 'ContosoApp' }
      # Hidden via missing DisplayName
      [pscustomobject]@{ Root = 'HKCU'; Key = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\NoName'; Name = 'DisplayVersion'; Value = '1.0' }
    )

    $Arp = Get-InstallerArpEvidence -RegistryWrite $Writes -Source 'TestArp'
    $Arp.VisibleEntries | Should -HaveCount 2
    $Arp.HiddenEntries | Should -HaveCount 3
    ($Arp.VisibleEntries | Where-Object Root -EQ 'HKLM').View | Should -BeExactly '32-bit'
    ($Arp.VisibleEntries | Where-Object Root -EQ 'HKLM').RegistryView | Should -BeExactly '32-bit'
    ($Arp.HiddenEntries | Where-Object ProductCode -EQ 'HiddenSys').HiddenReason | Should -BeExactly 'SystemComponent'
    ($Arp.HiddenEntries | Where-Object ProductCode -EQ 'HiddenChild').HiddenReason | Should -BeExactly 'ParentKeyName'
    ($Arp.HiddenEntries | Where-Object ProductCode -EQ 'NoName').HiddenReason | Should -BeExactly 'MissingDisplayName'
    $Arp.HasDualHiveConflict | Should -BeTrue
    $Arp.DualHiveProductCodes | Should -Be @('ContosoApp')
    $Arp.Diagnostics.Id | Should -Contain 'InstallerEvidence.Arp.DualHiveAmbiguity'
    ($Arp.Diagnostics | Where-Object Id -EQ 'InstallerEvidence.Arp.DualHiveAmbiguity').Kind | Should -BeExactly 'Ambiguous'

    # Hashtable, generic Dictionary[string,object], and SHCTX (HKEY_AUTO dual-scope) writes must be preserved
    $GenericDict = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    $GenericDict['Root'] = 'SHCTX'
    $GenericDict['Key'] = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\AutoScopeApp'
    $GenericDict['Name'] = 'DisplayVersion'
    $GenericDict['Value'] = '3.1'
    $DictAndShctx = @(
      @{ Root = 'SHCTX'; Key = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\AutoScopeApp'; Name = 'DisplayName'; Value = 'Auto Scope App' }
      $GenericDict
    )
    $AutoArp = Get-InstallerArpEvidence -RegistryWrite $DictAndShctx -Source 'TestArp'
    $AutoArp.VisibleEntries | Should -HaveCount 1
    $AutoArp.VisibleEntries[0].Root | Should -BeExactly 'SHCTX'
    $AutoArp.VisibleEntries[0].Scope | Should -BeNullOrEmpty
    $AutoArp.VisibleEntries[0].DisplayName | Should -BeExactly 'Auto Scope App'
    $AutoArp.VisibleEntries[0].DisplayVersion | Should -BeExactly '3.1'
    $AutoArp.HasDualHiveConflict | Should -BeFalse
  }

  It 'does not resurrect a disposed MSI enricher when overlapping registrations are disposed out of order' {
    $UndoA = Register-InstallerMsiEnricher -Kind 'ChromiumEnterprise' -Handler { 'A' }
    $UndoB = Register-InstallerMsiEnricher -Kind 'ChromiumEnterprise' -Handler { 'B' }
    try {
      (& (Get-InstallerMsiEnricher -Kind 'ChromiumEnterprise')) | Should -BeExactly 'B'
      & $UndoA
      (& (Get-InstallerMsiEnricher -Kind 'ChromiumEnterprise')) | Should -BeExactly 'B'
      & $UndoB
      Get-InstallerMsiEnricher -Kind 'ChromiumEnterprise' | Should -BeNullOrEmpty
    } finally {
      & $UndoA
      & $UndoB
    }
  }

  It 'propagates WOW6432Node and ParentKeyName filtering through DeployMaster and ActualInstaller adapters' {
    $Writes = @(
      [pscustomobject]@{ Root = 'HKLM'; RegistryView = $null; Key = 'Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\VisibleApp'; Name = 'DisplayName'; Value = 'Visible App'; OnlyIfMissing = $false }
      [pscustomobject]@{ Root = 'SHCTX'; RegistryView = $null; Key = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\DualScopeApp'; Name = 'DisplayName'; Value = 'Dual Scope App'; OnlyIfMissing = $false }
      [pscustomobject]@{ Root = 'HKLM'; RegistryView = $null; Key = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\ParentHidden'; Name = 'DisplayName'; Value = 'Hidden Update'; OnlyIfMissing = $false }
      [pscustomobject]@{ Root = 'HKLM'; RegistryView = $null; Key = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\ParentHidden'; Name = 'ParentKeyName'; Value = 'VisibleApp'; OnlyIfMissing = $false }
      [pscustomobject]@{ Root = 'HKLM'; RegistryView = $null; Key = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\ConditionalOnly'; Name = 'DisplayName'; Value = 'Conditional'; OnlyIfMissing = $true }
    )

    $Dm = @(InModuleScope DeployMaster -Parameters @{ Writes = $Writes } { Get-DeployMasterCustomAppsAndFeaturesEntry -RegistryWrite $Writes })
    $Dm | Should -HaveCount 2
    ($Dm.ProductCode) | Should -Contain 'VisibleApp'
    ($Dm.ProductCode) | Should -Contain 'DualScopeApp'

    $Ai = @(InModuleScope ActualInstaller -Parameters @{ Writes = $Writes } { Get-ActualInstallerCustomAppsAndFeaturesEntry -RegistryWrite $Writes })
    $Ai | Should -HaveCount 2
    ($Ai | Where-Object ProductCode -EQ 'VisibleApp').RegistryView | Should -BeExactly '32-bit'
    ($Ai.ProductCode) | Should -Not -Contain 'ParentHidden'
    ($Ai.ProductCode) | Should -Not -Contain 'DualScopeApp'
  }

  It 'collects payload PE evidence and emits structured diagnostics on invalid payloads or unavailable dependency tooling' {
    $ValidPe = New-SyntheticBurnPeFixture -Path (Join-Path $TestDrive 'valid-x86.exe')
    $BadFile = Join-Path $TestDrive 'not-a-pe.bin'
    [IO.File]::WriteAllBytes($BadFile, [byte[]](1, 2, 3, 4))

    $Ok = Get-InstallerPayloadPeEvidence -PrimaryPath $ValidPe -Source 'ContractTest'
    $Ok.Architectures | Should -Be @('x86')
    $Ok.DependencyAnalysisAvailable | Should -BeFalse
    $Ok.Diagnostics | Should -BeNullOrEmpty

    $MissingDep = Get-InstallerPayloadPeEvidence -PrimaryPath $ValidPe -IncludeDependencies -Source 'ContractTest'
    $MissingDep.DependencyAnalysisAvailable | Should -BeFalse
    $MissingDep.Diagnostics.Id | Should -Contain 'ContractTest.Payload.DependenciesUnavailable'

    $Mixed = Get-InstallerPayloadPeEvidence -Path @($ValidPe, $BadFile) -Source 'ContractTest'
    $Mixed.ArchitectureResults | Should -HaveCount 1
    $Mixed.Diagnostics.Id | Should -Contain 'ContractTest.Payload.ArchitectureUnavailable'
  }

  It 'gates isolated MSI ChromiumUpdater import on active ChromiumSetup selection in a full checkout' {
    $Res = Invoke-ChildPwsh -ScriptBlock {
      param($PluginsRoot)
      $ErrorActionPreference = 'Stop'
      Import-Module (Join-Path $PluginsRoot 'Installer.Toolkit\Libraries\Infrastructure\InstallerFamilyRegistry.psm1') -Global -ErrorAction Stop
      Import-Module (Join-Path $PluginsRoot 'Installer.MSI\Installer.MSI.psd1') -Global -ErrorAction Stop

      # With ChromiumSetup present on disk but unselected, ChromiumUpdater must NOT be included
      $UnselectedManaged = @(InModuleScope Installer.MSI { Get-MsiActivePluginImports -Reader Managed })
      if (@($UnselectedManaged | Where-Object { $_ -like '*ChromiumUpdater.psm1' }).Count -ne 0) {
        throw 'ChromiumUpdater.psm1 was included in isolated MSI imports despite Installer.ChromiumSetup being unselected.'
      }

      # Once ChromiumEnterprise enricher is registered (or ChromiumUpdater loaded), it IS included
      $Undo = Register-InstallerMsiEnricher -Kind 'ChromiumEnterprise' -Handler { $null }
      try {
        $SelectedManaged = @(InModuleScope Installer.MSI { Get-MsiActivePluginImports -Reader Managed })
        if (@($SelectedManaged | Where-Object { $_ -like '*ChromiumUpdater.psm1' }).Count -ne 1) {
          throw 'ChromiumUpdater.psm1 was missing from isolated MSI imports when ChromiumEnterprise was active.'
        }
      } finally { & $Undo }

      # Even if ChromiumUpdater was previously loaded in the same runspace, an active MSI-only pipeline must NOT include it
      Import-Module (Join-Path $PluginsRoot 'Installer.ChromiumSetup\Libraries\Installers\ChromiumUpdater.psm1') -Global -ErrorAction Stop
      $Pipeline = Get-InstallerPipeline
      $Unreg = $Pipeline.Register([pscustomobject]@{ Id = 'msi'; Tier = 'Container'; Priority = 10 })
      try {
        $MsiOnlyPipeline = @(InModuleScope Installer.MSI { Get-MsiActivePluginImports -Reader Managed })
        if (@($MsiOnlyPipeline | Where-Object { $_ -like '*ChromiumUpdater.psm1' }).Count -ne 0) {
          throw 'Previously loaded ChromiumUpdater.psm1 leaked into active MSI-only pipeline imports.'
        }
      } finally { & $Unreg }
      'MSI_SELECTION_GATE_OK'
    } -ArgumentList @($Script:PluginsRoot)
    $Res.ExitCode | Should -Be 0 -Because ($Res.Output -join "`n")
    $Res.Output | Should -Contain 'MSI_SELECTION_GATE_OK'
  }
}

Describe 'Phase 3 standalone stage matrix, cold workers, and Kachina pipeline pilot' -Tag Unit {
  It 'stages Installer.MSI alone without Installer.ChromiumSetup and inspects cleanly' {
    $StageRoot = Join-Path $TestDrive 'stage-msi-only'
    $null = & $Script:StageScript -Destination $StageRoot -Plugin 'Installer.MSI'
    $PluginDirs = @((Get-ChildItem (Join-Path $StageRoot 'Plugins') -Directory).Name | Sort-Object)
    $PluginDirs | Should -Contain 'Installer.MSI'
    $PluginDirs | Should -Not -Contain 'Installer.ChromiumSetup'
    $PluginDirs | Should -Not -Contain 'Installer.InstallShield'

    $Relocated = Join-Path $TestDrive 'stage-msi-only-moved'
    Move-Item -LiteralPath $StageRoot -Destination $Relocated
    $Res = Invoke-ChildPwsh -ScriptBlock {
      param($Stage)
      $ErrorActionPreference = 'Stop'
      $null = . (Join-Path $Stage 'Import-Plugins.ps1') -Plugin 'Installer.MSI'
      if (Get-Command -Name Get-MsiChromiumEnterpriseInfoFromStaticTableInfo -ErrorAction Ignore) {
        throw 'ChromiumUpdater leaked into MSI-only stage.'
      }
      # Invoke Get-MsiInspectionFromStaticSnapshot via MSIManaged callbacks (no enrichers present)
      $Snapshot = [pscustomobject]@{
        Properties       = @{ ProductCode = '{11111111-1111-1111-1111-111111111111}'; ProductName = 'PlainMsi'; ProductVersion = '1.0.0'; Manufacturer = 'Contoso'; ALLUSERS = '1' }
        SummaryInfo      = [pscustomobject]@{ CreatingApp = 'WiX'; Template = 'x64;1033' }
        BinaryNames      = @()
        CustomActionRows = @()
        SequenceRows     = @()
        RegistryRows     = @()
        DirectoryRows    = @()
        ComponentRows    = @()
        FeatureRows      = @()
        MediaRows        = @()
        FileRows         = @()
        UpgradeRows      = @()
        PropertyRows     = @()
        ExtensionRows    = @()
        ProgIdRows       = @()
        VerbRows         = @()
        LaunchConditionRows = @()
      }
      $Info = InModuleScope MSIManaged -Parameters @{ Snapshot = $Snapshot } {
        Get-MsiManagedEnricherCommands
        $scriptCommand = $Script:MsiInstallShieldScriptCommand
        $chromiumCommand = $Script:MsiChromiumUpdaterCommand
        $inspectScript = { param($s, $a) if ($null -ne $scriptCommand) { & $scriptCommand -StaticTableInfo $s -ScriptActions $a } }.GetNewClosure()
        $inspectChromium = {
          param($s)
          $e = if (Get-Command -Name Get-InstallerMsiEnricher -ErrorAction Ignore) { Get-InstallerMsiEnricher -Kind 'ChromiumEnterprise' } else { $null }
          if ($null -ne $e) { & $e @{ StaticTableInfo = $s } } elseif ($null -ne $chromiumCommand) { & $chromiumCommand -StaticTableInfo $s }
        }.GetNewClosure()
        Get-MsiInspectionFromStaticSnapshot -StaticTableInfo $Snapshot -InspectScript $inspectScript -InspectChromium $inspectChromium -Path $null
      }
      if ($Info.DisplayName -cne 'PlainMsi') { throw "Unexpected DisplayName: $($Info.DisplayName)" }
      'MSI_ONLY_OK'
    } -ArgumentList @($Relocated)
    $Res.ExitCode | Should -Be 0 -Because ($Res.Output -join "`n")
    $Res.Output | Should -Contain 'MSI_ONLY_OK'
  }

  It 'stages Installer.ChromiumSetup alone without Installer.MSI' {
    $StageRoot = Join-Path $TestDrive 'stage-chromium-only'
    $null = & $Script:StageScript -Destination $StageRoot -Plugin 'Installer.ChromiumSetup'
    $PluginDirs = @((Get-ChildItem (Join-Path $StageRoot 'Plugins') -Directory).Name | Sort-Object)
    $PluginDirs | Should -Contain 'Installer.ChromiumSetup'
    $PluginDirs | Should -Not -Contain 'Installer.MSI'
  }

  It 'lazy-loads Installer.ChromiumSetup on first MSI Chromium enrichment in a cold activated worker and unregisters on dispose' {
    $PresetPath = Join-Path $TestDrive 'msi-chromium-preset.yaml'
    $RelPlugins = [IO.Path]::GetRelativePath($TestDrive, (Join-Path $Script:RepoRoot 'Modules\Dumplings.Plugins')).Replace('\', '/')
    Set-Content -LiteralPath $PresetPath -Value @"
- id: plugins
  name: core:plugin-store
  config:
    path: '$RelPlugins'
- id: Installer.Toolkit
  name: Installer.Toolkit
- id: msi
  name: Installer.MSI
- id: Installer.ChromiumSetup
  name: Installer.ChromiumSetup
"@
    $Res = Invoke-ChildPwsh -ScriptBlock {
      param($RepoRoot, $PresetPath)
      $ErrorActionPreference = 'Stop'
      Import-Module (Join-Path $RepoRoot 'Core\Libraries\PluginStore.psm1') -Global -ErrorAction Stop
      $Plan = Get-DumplingsPluginLoadPlan -Path $PresetPath
      $Loaded = . Import-DumplingsPluginLoadPlan -Plan $Plan -AllowLazy $true -PassThru
      try {
        if ($Loaded.LoadedPlugins.Contains('Installer.ChromiumSetup')) {
          throw 'Installer.ChromiumSetup was eagerly loaded despite Activation=Lazy.'
        }
        $Enricher = Get-InstallerMsiEnricher -Kind 'ChromiumEnterprise'
        if ($null -eq $Enricher) { throw 'ChromiumEnterprise MSI enricher was not registered.' }

        $StaticTableInfo = [pscustomobject]@{
          CustomActionRows = @(
            [pscustomobject]@{ Action = 'SetProductTagProperty'; Type = 51; Source = 'ProductTag'; Target = 'appguid={pilot}&needsadmin=true' }
            [pscustomobject]@{ Action = 'BuildInstallCommand'; Type = 51; Source = 'InstallCommand'; Target = '--install="[ProductTag]" --silent' }
            [pscustomobject]@{ Action = 'ExtractTagInfoFromInstaller'; Type = 1; Source = 'MsiInstallerCustomActionDll'; Target = 'ExtractTagInfoFromInstaller' }
            [pscustomobject]@{ Action = 'DoInstall'; Type = 3074; Source = 'NestedInstaller'; Target = '[InstallCommand]' }
          )
          SequenceRows     = @(
            [pscustomobject]@{ Table = 'InstallExecuteSequence'; Action = 'ExtractTagInfoFromInstaller'; Condition = 'NOT Installed'; Sequence = 100 }
            [pscustomobject]@{ Table = 'InstallExecuteSequence'; Action = 'DoInstall'; Condition = 'NOT Installed'; Sequence = 200 }
          )
        }
        $Info = & $Enricher @{ StaticTableInfo = $StaticTableInfo; ReadStream = { param($n) $null } }
        if (-not $Loaded.LoadedPlugins.Contains('Installer.ChromiumSetup')) {
          throw 'Installer.ChromiumSetup did not lazy-load on first enrichment.'
        }
        if ($Info.ProductTagSource -cne 'DefaultProductTag') {
          throw "Unexpected Chromium enrichment result: $($Info.ProductTagSource)"
        }
        'COLD_MSI_CHROMIUM_OK'
      } finally {
        $Loaded.Runtime.Dispose()
      }
      if ($null -ne (Get-InstallerMsiEnricher -Kind 'ChromiumEnterprise')) {
        throw 'ChromiumEnterprise MSI enricher leaked after runtime disposal.'
      }
      'DISPOSED_CLEAN'
    } -ArgumentList @($Script:RepoRoot, $PresetPath)
    $Res.ExitCode | Should -Be 0 -Because ($Res.Output -join "`n")
    $Res.Output | Should -Contain 'COLD_MSI_CHROMIUM_OK'
    $Res.Output | Should -Contain 'DISPOSED_CLEAN'
  }

  It 'verifies Task.InstallerCommands commands and module identities in a relocated standalone stage' {
    $StageRoot = Join-Path $TestDrive 'stage-task-commands'
    $null = & $Script:StageScript -Destination $StageRoot -Plugin 'Task.InstallerCommands'
    $Relocated = Join-Path $TestDrive 'stage-task-commands-moved'
    Move-Item -LiteralPath $StageRoot -Destination $Relocated
    $Res = Invoke-ChildPwsh -ScriptBlock {
      param($Stage)
      $ErrorActionPreference = 'Stop'
      $InitOut = @(. (Join-Path $Stage 'Import-Plugins.ps1') -Plugin 'Task.InstallerCommands')
      if ($InitOut.Count -ne 0) { throw "Unexpected initializer output: $($InitOut -join ', ')" }
      if (-not (Get-Command 'Burn\Read-ProductCodeFromBurn' -ErrorAction Ignore)) { throw 'Missing Burn\Read-ProductCodeFromBurn' }
      if (-not (Get-Command 'MSIX\Get-MSIXInfo' -ErrorAction Ignore)) { throw 'Missing MSIX\Get-MSIXInfo' }
      if (-not (Get-Command 'Source.SquirrelReleases\ConvertFrom-SquirrelReleases' -ErrorAction Ignore)) { throw 'Missing Source.SquirrelReleases\ConvertFrom-SquirrelReleases' }
      if (-not (Get-Command 'ConvertFrom-SquirrelReleases' -ErrorAction Ignore)) { throw 'Missing ConvertFrom-SquirrelReleases' }
      'TASK_COMMANDS_OK'
    } -ArgumentList @($Relocated)
    $Res.ExitCode | Should -Be 0 -Because ($Res.Output -join "`n")
    $Res.Output | Should -Contain 'TASK_COMMANDS_OK'
  }

  It 'keeps Installer.PE lazy with default config and applies/restores custom config overrides' {
    $DefaultPreset = Join-Path $TestDrive 'pe-default.yaml'
    $OverridePreset = Join-Path $TestDrive 'pe-override.yaml'
    $RelPlugins = [IO.Path]::GetRelativePath($TestDrive, (Join-Path $Script:RepoRoot 'Modules\Dumplings.Plugins')).Replace('\', '/')
    Set-Content -LiteralPath $DefaultPreset -Value @"
- id: plugins
  name: core:plugin-store
  config:
    path: '$RelPlugins'
- id: Installer.Toolkit
  name: Installer.Toolkit
- id: Installer.PE
  name: Installer.PE
"@
    Set-Content -LiteralPath $OverridePreset -Value @"
- id: plugins
  name: core:plugin-store
  config:
    path: '$RelPlugins'
- id: Installer.Toolkit
  name: Installer.Toolkit
- id: Installer.PE
  name: Installer.PE
  config:
    DotNetAppHostMaximumBindingLength: 2048
"@
    $Res = Invoke-ChildPwsh -ScriptBlock {
      param($RepoRoot, $DefaultPreset, $OverridePreset)
      $ErrorActionPreference = 'Stop'
      Import-Module (Join-Path $RepoRoot 'Core\Libraries\PluginStore.psm1') -Global -ErrorAction Stop

      $Plan1 = Get-DumplingsPluginLoadPlan -Path $DefaultPreset
      $Loaded1 = . Import-DumplingsPluginLoadPlan -Plan $Plan1 -AllowLazy $true -PassThru
      try {
        if ($Loaded1.LoadedPlugins.Contains('Installer.PE')) {
          throw 'Installer.PE loaded eagerly when using default configuration.'
        }
      } finally { $Loaded1.Runtime.Dispose() }

      $Plan2 = Get-DumplingsPluginLoadPlan -Path $OverridePreset
      $Loaded2 = . Import-DumplingsPluginLoadPlan -Plan $Plan2 -AllowLazy $true -PassThru
      try {
        if (-not $Loaded2.LoadedPlugins.Contains('Installer.PE')) {
          throw 'Installer.PE did not load when given a non-default override.'
        }
        $Cur = (Get-InstallerPEDefaults).DotNetAppHostMaximumBindingLength
        if ($Cur -ne 2048) { throw "Expected override 2048, got $Cur" }
      } finally { $Loaded2.Runtime.Dispose() }
      $Restored = (Get-InstallerPEDefaults).DotNetAppHostMaximumBindingLength
      if ($Restored -ne 1024) { throw "Expected restored default 1024, got $Restored" }
      'PE_LAZY_OK'
    } -ArgumentList @($Script:RepoRoot, $DefaultPreset, $OverridePreset)
    $Res.ExitCode | Should -Be 0 -Because ($Res.Output -join "`n")
    $Res.Output | Should -Contain 'PE_LAZY_OK'
  }

  It 'runs the 1-family Kachina installer.pipeline pilot in a cold worker without loading Kachina on Burn PEs' {
    $PresetPath = Join-Path $TestDrive 'kachina-pilot.yaml'
    $RelPlugins = [IO.Path]::GetRelativePath($TestDrive, (Join-Path $Script:RepoRoot 'Modules\Dumplings.Plugins')).Replace('\', '/')
    Set-Content -LiteralPath $PresetPath -Value @"
- id: plugins
  name: core:plugin-store
  config:
    path: '$RelPlugins'
- id: Installer.Toolkit
  name: Installer.Toolkit
- id: Installer.PE
  name: Installer.PE
- id: WinGet.Analysis
  name: WinGet.Analysis
- id: Installer.Kachina
  name: Installer.Kachina
"@
    $BurnPath = New-SyntheticBurnPeFixture -Path (Join-Path $TestDrive 'burn-early.exe')
    $KachinaPath = New-SyntheticKachinaFixture -Path (Join-Path $TestDrive 'pilot-kachina.exe')

    $Res = Invoke-ChildPwsh -ScriptBlock {
      param($RepoRoot, $PresetPath, $BurnPath, $KachinaPath)
      $ErrorActionPreference = 'Stop'
      Import-Module (Join-Path $RepoRoot 'Core\Libraries\PluginStore.psm1') -Global -ErrorAction Stop
      $Plan = Get-DumplingsPluginLoadPlan -Path $PresetPath
      $Loaded = . Import-DumplingsPluginLoadPlan -Plan $Plan -AllowLazy $true -PassThru
      try {
        if ($Loaded.LoadedPlugins.Contains('Installer.Kachina')) {
          throw 'Installer.Kachina loaded eagerly before any analysis.'
        }

        # Early-confirmed Burn container must short-circuit BEFORE Overlay pipeline probe (Kachina stays unloaded!)
        $BurnAnalysis = Get-InstallerAnalysis -Path $BurnPath
        if ($BurnAnalysis.DetectedFamilies.Family -notcontains 'Burn') { throw 'Burn structural probe did not match.' }
        if ($Loaded.LoadedPlugins.Contains('Installer.Kachina')) {
          throw 'Installer.Kachina was loaded despite early Burn short-circuit.'
        }

        # First real Kachina analysis in cold worker lazy-loads Kachina via pipeline and analyzes exactly once
        $Analysis = Get-InstallerAnalysis -Path $KachinaPath
        if (-not $Loaded.LoadedPlugins.Contains('Installer.Kachina')) {
          throw 'Installer.Kachina was not lazy-loaded on Kachina PE.'
        }
        $KachinaResults = @($Analysis.ParserResults | Where-Object { $_.Name -ceq 'Kachina' -and $_.Success })
        if ($KachinaResults.Count -ne 1) {
          throw "Expected exactly 1 successful Kachina parser result, got $($KachinaResults.Count)."
        }
        $Ev = $KachinaResults[0].Result
        if ($Ev.Family -cne 'Kachina' -or $Ev.ProductName -cne 'PilotApp' -or $Ev.ProductCode -cne 'PilotReg') {
          throw "Unexpected Kachina analysis evidence: Family=$($Ev.Family) ProductName=$($Ev.ProductName) ProductCode=$($Ev.ProductCode)"
        }
        'KACHINA_PILOT_OK'
      } finally {
        $Loaded.Runtime.Dispose()
      }
    } -ArgumentList @($Script:RepoRoot, $PresetPath, $BurnPath, $KachinaPath)
    $Res.ExitCode | Should -Be 0 -Because ($Res.Output -join "`n")
    $Res.Output | Should -Contain 'KACHINA_PILOT_OK'
  }

  It 'exercises Source.GiteeRelease both with explicit CredentialProviderId and absent-token fallback in a cold worker' {
    $PresetPath = Join-Path $TestDrive 'gitee-preset.yaml'
    $RelPlugins = [IO.Path]::GetRelativePath($TestDrive, (Join-Path $Script:RepoRoot 'Modules\Dumplings.Plugins')).Replace('\', '/')
    Set-Content -LiteralPath $PresetPath -Value @"
- id: plugins
  name: core:plugin-store
  config:
    path: '$RelPlugins'
- id: Source.GiteeRelease
  name: Source.GiteeRelease
"@
    $Res = Invoke-ChildPwsh -ScriptBlock {
      param($RepoRoot, $PresetPath)
      $ErrorActionPreference = 'Stop'
      Import-Module (Join-Path $RepoRoot 'Core\Libraries\PluginStore.psm1') -Global -ErrorAction Stop
      Import-Module (Join-Path $RepoRoot 'Core\Libraries\Framework.psm1') -Global -ErrorAction Stop
      $Plan = Get-DumplingsPluginLoadPlan -Path $PresetPath
      $Loaded = . Import-DumplingsPluginLoadPlan -Plan $Plan -AllowLazy $true -PassThru
      try {
        # Fallback path without DumplingsSecret['GiteeToken']
        $Scope1 = [Dumplings.Core.ResourceScope]::new('gitee-fallback')
        $Registry1 = [Dumplings.Core.ProviderRegistry]::new()
        try {
          PluginRuntime\Invoke-DumplingsPluginHook -Runtime $Loaded.Runtime -Name 'providers:register' -Context @{ Registry = $Registry1; Scope = $Scope1 }
          if ($Registry1.GetProviderIds('source') -notcontains 'gitee-release') { throw 'Fallback path did not register gitee-release.' }
          if ($Registry1.GetProviderIds('credential.token').Count -ne 1) { throw 'Fallback path did not register default token credential.' }
        } finally {
          $Scope1.Dispose()
          $Registry1.Dispose()
        }

        # Explicit CredentialProviderId path
        $Scope2 = [Dumplings.Core.ResourceScope]::new('gitee-explicit')
        $Registry2 = [Dumplings.Core.ProviderRegistry]::new()
        try {
          PluginRuntime\Invoke-DumplingsPluginHook -Runtime $Loaded.Runtime -Name 'providers:register' -Context @{ Registry = $Registry2; Scope = $Scope2; CredentialProviderId = 'custom.cred' }
          if ($Registry2.GetProviderIds('source') -notcontains 'gitee-release') { throw 'Explicit credential path did not register gitee-release.' }
          if ($Registry2.GetProviderIds('credential.token').Count -ne 0) { throw 'Explicit CredentialProviderId path should not register fallback token credential.' }
        } finally {
          $Scope2.Dispose()
          $Registry2.Dispose()
        }
        'GITEE_BOTH_OK'
      } finally {
        $Loaded.Runtime.Dispose()
      }
    } -ArgumentList @($Script:RepoRoot, $PresetPath)
    $Res.ExitCode | Should -Be 0 -Because ($Res.Output -join "`n")
    $Res.Output | Should -Contain 'GITEE_BOTH_OK'
  }
}
