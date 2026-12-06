# SPDX-License-Identifier: Apache-2.0

BeforeAll {
  Import-Module (Join-Path $PSScriptRoot '../../Plugins/Installer.Toolkit/Libraries/Infrastructure/InstallerFamilyRegistry.psm1') -Force
  Import-Module (Join-Path $PSScriptRoot '../../../../Core/Libraries/PluginRuntime.psm1') -Force
}

Describe 'Cordis installer.pipeline service' -Tag Unit {
  It 'registers parsers via Cordis Effect and unregisters them on runtime disposal' {
    $ToolkitRuntime = & (Join-Path $PSScriptRoot '../../Plugins/Installer.Toolkit/Runtime.ps1')
    $ToolkitDef = @{
      Id       = 'Installer.Toolkit'
      Provides = $ToolkitRuntime.Provides
      Apply    = $ToolkitRuntime.Apply
    }
    $ParserDef = New-InstallerPipelinePluginDefinition -Descriptor @{
      Id         = 'Synthetic.Alpha'
      Aliases    = @('Alpha')
      Tier       = 'Structured'
      Priority   = 10
      Probe      = { param($Path, $Options) @{ Applicability = 'mismatch'; Role = 'outer' } }
      Operations = @{ Inspect = { param($Path, $Options, $Probe) @{ DisplayName = 'Alpha' } } }
      Analyze    = { param($Ctx) [pscustomobject]@{ Family = 'Synthetic.Alpha'; Confidence = 'high' } }
    }
    $ParserDef['Id'] = 'Installer.SyntheticAlpha'

    $Runtime = Start-DumplingsPluginRuntime -Plugin @($ToolkitDef, $ParserDef) -Confirm:$false
    try {
      $Pipeline = $Runtime.Registry.Resolve('installer.pipeline', 'Installer.Toolkit')
      $Pipeline.ContainsName('Synthetic.Alpha') | Should -BeTrue
      $Pipeline.ContainsName('Alpha') | Should -BeTrue
      (Get-EnabledInstallerFamilyRegistry).ByName.ContainsKey('Synthetic.Alpha') | Should -BeTrue
    } finally {
      $Runtime.Dispose()
    }

    (Get-EnabledInstallerFamilyRegistry).ByName.ContainsKey('Synthetic.Alpha') | Should -BeFalse
  }

  It 'filters families by EnabledFamilies, DisabledFamilies, and DisabledTiers' {
    $Pipeline = New-InstallerPipeline -Configuration @{
      EnabledFamilies  = @('FamilyA', 'FamilyB')
      DisabledFamilies = @('FamilyB')
      DisabledTiers    = @('Wrapper')
    }

    $UndoA = $Pipeline.Register(@{ Id = 'FamilyA'; Tier = 'Structured' })
    $UndoB = $Pipeline.Register(@{ Id = 'FamilyB'; Tier = 'Structured' })
    $UndoC = $Pipeline.Register(@{ Id = 'FamilyC'; Tier = 'Structured' })
    $UndoW = $Pipeline.Register(@{ Id = 'FamilyAWrap'; Aliases = @('FamilyA'); Tier = 'Wrapper' })

    $Pipeline.ContainsName('FamilyA') | Should -BeTrue
    $Pipeline.ContainsName('FamilyB') | Should -BeFalse
    $Pipeline.ContainsName('FamilyC') | Should -BeFalse
    $Pipeline.ContainsName('FamilyAWrap') | Should -BeFalse

    & $UndoA
    & $UndoB
    & $UndoC
    & $UndoW
    $Pipeline.ContainsName('FamilyA') | Should -BeFalse
  }

  It 'sorts descriptors deterministically by Tier, Priority, and Id' {
    $Pipeline = New-InstallerPipeline
    $null = $Pipeline.Register(@{ Id = 'ZKnown'; Tier = 'Known'; Priority = 0 })
    $null = $Pipeline.Register(@{ Id = 'BStruct'; Tier = 'Structured'; Priority = 20 })
    $null = $Pipeline.Register(@{ Id = 'AStruct'; Tier = 'Structured'; Priority = 5 })
    $null = $Pipeline.Register(@{ Id = 'Wrap1'; Tier = 'Wrapper'; Priority = 0 })
    $null = $Pipeline.Register(@{ Id = 'Cont1'; Tier = 'Container'; Priority = 0 })

    @($Pipeline.GetDescriptors($null) | ForEach-Object { $_.Id }) | Should -Be @('Cont1', 'AStruct', 'BStruct', 'Wrap1', 'ZKnown')
    @($Pipeline.GetDescriptors('Structured') | ForEach-Object { $_.Id }) | Should -Be @('AStruct', 'BStruct')
  }
}
