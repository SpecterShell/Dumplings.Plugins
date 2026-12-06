# SPDX-License-Identifier: GPL-3.0-or-later
. (Join-Path $PSScriptRoot '..\Support\NSISTestSetup.ps1')

Describe 'NSIS incomplete registry path repair' -Tag Unit {
  BeforeAll {
    $Simulation = Get-DumplingsInProcessTestModule NSIS NSISSimulation
    $Codes = & $Simulation {
      @{
        Assign = $Script:NSIS_OPCODE_ASSIGN_VAR; Write = $Script:NSIS_OPCODE_WRITE_REG
        InstallDir = $Script:NSIS_PREDEFINED_VAR_INSTDIR; HKLM = [uint32]$Script:NSIS_REG_ROOT_HKLM
      }
    }
    $ArpKey = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\App'

    function Get-RepairTestState {
      param (
        [string[]]$Assignments = @('%ProgramFiles%\Vendor\App'),
        [hashtable]$Observed = @{ DisplayName = 'App' },
        [hashtable[]]$Compiled = @(),
        [string[]]$Files = @()
      )

      $Strings = [Collections.Generic.List[byte]]::new()
      $Strings.AddRange([byte[]](0, 0))
      function Get-StringOffset ([string]$Text) {
        $Offset = [int]($Strings.Count / 2)
        $Strings.AddRange([Text.Encoding]::Unicode.GetBytes($Text + [char]0))
        $Offset
      }
      $Entries = @(
        foreach ($Path in $Assignments) {
          [pscustomobject]@{ Opcode = $Codes.Assign; Values = [int[]]@($Codes.Assign, $Codes.InstallDir, (Get-StringOffset $Path), 0, 0, 0, 0) }
        }
        foreach ($Hint in $Compiled) {
          $Key = Get-StringOffset ($Hint.Key ?? $ArpKey)
          $Name = Get-StringOffset $Hint.Name
          $Value = Get-StringOffset $Hint.Value
          $Root = [BitConverter]::ToInt32([BitConverter]::GetBytes([uint32]$Codes.HKLM), 0)
          [pscustomobject]@{
            Opcode = $Codes.Write; RawOpcode = $Codes.Write
            Raw    = [uint32[]]@($Codes.Write, $Codes.HKLM, $Key, $Name, $Value, 1, 1)
            Values = [int[]]@($Codes.Write, $Root, $Key, $Name, $Value, 1, 1)
          }
        }
      )
      $Writes = [Collections.Generic.List[object]]::new()
      foreach ($Name in $Observed.Keys) {
        $Writes.Add([pscustomobject]@{ Root = 'HKLM'; Key = $ArpKey; Name = $Name; Value = $Observed[$Name]; IsUninstallKey = $true; Conditional = $false })
      }
      [pscustomobject]@{
        Entries = $Entries; StringsBlock = $Strings.ToArray()
        VersionInfo = [pscustomobject]@{ Unicode = $true; IsV3 = $true; Type = 'NSIS3' }
        AnsiEncoding = $null; LanguageTable = $null; HasUnknownControlFlow = $false; ConditionalReasons = @()
        Variables = @{ $Codes.InstallDir = '\App' }; Registry = @{ HKLM = @{ $ArpKey = $Observed.Clone() } }; RegistryWrites = $Writes
        Files       = [Collections.Generic.HashSet[string]]::new($Files, [StringComparer]::OrdinalIgnoreCase)
        Metadata    = [ordered]@{
          Scope = 'machine'; ProductCode = 'App'; DefaultInstallLocation = ($Observed['InstallLocation'] ?? '\App').Trim('"')
          UninstallString = $Observed['UninstallString']; QuietUninstallString = $Observed['QuietUninstallString']; DisplayIcon = $Observed['DisplayIcon']
          RegistryValues = $Observed.Clone()
        }
      }
    }
  }

  It 'rebases exact path components and only repairs matching values of the selected uninstall key' {
    $State = Get-RepairTestState -Observed @{ DisplayName = 'App'; InstallLocation = '\App'; DisplayIcon = '"\AppOther\icon.exe"'; UninstallString = '"\App\remove.exe" /S' }
    $Other = 'Software\Vendor\App'
    $State.Registry.HKLM[$Other] = @{ UninstallString = '"\App\other.exe"' }
    $State.RegistryWrites.Add([pscustomobject]@{ Root = 'HKLM'; Key = $Other; Name = 'UninstallString'; Value = '"\App\other.exe"'; IsUninstallKey = $false; Conditional = $false })
    $UnrelatedArp = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\AppOther'
    $State.Registry.HKLM[$UnrelatedArp] = @{ UninstallString = '"\App\other-arp.exe"' }
    $State.RegistryWrites.Add([pscustomobject]@{ Root = 'HKLM'; Key = $UnrelatedArp; Name = 'UninstallString'; Value = '"\App\other-arp.exe"'; IsUninstallKey = $true; Conditional = $false })
    & $Simulation { param($InputState) Repair-NSISIncompleteInstallMetadata -State $InputState } $State
    $State.Metadata.DefaultInstallLocation | Should -BeExactly '%ProgramFiles%\Vendor\App'
    $State.Metadata.UninstallString | Should -BeExactly '"%ProgramFiles%\Vendor\App\remove.exe" /S'
    $State.Metadata.DisplayIcon | Should -BeExactly '"\AppOther\icon.exe"'
    $State.Metadata.RegistryValues.UninstallString | Should -BeExactly $State.Metadata.UninstallString
    $State.Registry.HKLM[$ArpKey].UninstallString | Should -BeExactly $State.Metadata.UninstallString
    ($State.RegistryWrites | Where-Object Key -EQ $Other).Value | Should -BeExactly '"\App\other.exe"'
    ($State.RegistryWrites | Where-Object Key -EQ $UnrelatedArp).Value | Should -BeExactly '"\App\other-arp.exe"'
    $State.Variables[$Codes.InstallDir] | Should -BeExactly '\App'
  }

  It 'does not infer an uninstall hive or identity from compiled writes alone' {
    $State = Get-RepairTestState -Observed @{} -Compiled @(@{ Name = 'InstallLocation'; Value = '\App' })
    $State.Metadata.ProductCode = $State.Metadata.Scope = $null
    & $Simulation { param($InputState) Repair-NSISIncompleteInstallMetadata -State $InputState } $State
    $State.Metadata.Scope | Should -BeNullOrEmpty
    $State.Metadata.ProductCode | Should -BeNullOrEmpty
    $State.RegistryWrites.Count | Should -Be 0
    $State.Registry.HKLM[$ArpKey].Count | Should -Be 0
    $State.Metadata.DefaultInstallLocation | Should -BeExactly '\App'
  }

  It 'does not invent a path from a lookalike root, an unrelated complete assignment or competing assignments' -ForEach @(
    @{ Paths = @('%ProgramFiles%Other\Vendor\App') }
    @{ Paths = @('%ProgramFiles%\Vendor\AppOther') }
    @{ Paths = @('%ProgramFiles%\Vendor\App', '%ProgramFiles%\OtherVendor\App') }
  ) {
    $State = Get-RepairTestState -Assignments $Paths
    & $Simulation { param($InputState) Repair-NSISIncompleteInstallMetadata -State $InputState } $State
    $State.Metadata.DefaultInstallLocation | Should -BeExactly '\App'
  }

  It 'does not use a conditional uninstall write as the identity for repair' {
    $State = Get-RepairTestState
    $State.RegistryWrites[0].Conditional = $true
    & $Simulation { param($InputState) Repair-NSISIncompleteInstallMetadata -State $InputState } $State
    $State.Metadata.DefaultInstallLocation | Should -BeExactly '\App'
  }

  It 'keeps a merged shell context unresolved rather than deriving a concrete hive from path hints' {
    $State = Get-RepairTestState -Assignments @('%LocalAppData%\Vendor\App')
    $State.Registry = @{ SHCTX = $State.Registry.HKLM }
    $State.RegistryWrites[0].Root = 'SHCTX'
    $State.Metadata.Scope = 'user'
    & $Simulation { param($InputState) Repair-NSISIncompleteInstallMetadata -State $InputState } $State
    $State.Metadata.DefaultInstallLocation | Should -BeExactly '\App'
    @($State.Registry.Keys) | Should -BeExactly @('SHCTX')
    $State.RegistryWrites[0].Root | Should -BeExactly 'SHCTX'
  }

  It 'does not repair a path when the recorded hive conflicts with the selected scope' {
    $State = Get-RepairTestState
    $State.Metadata.Scope = 'user'
    & $Simulation { param($InputState) Repair-NSISIncompleteInstallMetadata -State $InputState } $State
    $State.Metadata.Scope | Should -BeExactly 'user'
    $State.Metadata.DefaultInstallLocation | Should -BeExactly '\App'
  }

  It 'recovers corroborated scalar hints without creating any ARP writes or values' {
    $State = Get-RepairTestState -Assignments @('%ProgramFiles%\Vendor\') -Compiled @(
      @{ Name = 'InstallLocation'; Value = '"\App\1.2"' }
      @{ Name = 'UninstallString'; Value = '"\App\1.2\remove.exe"' }
      @{ Name = 'DisplayIcon'; Value = '"\App\icon.exe"' }
    ) -Files @('App\1.2\remove.exe')
    & $Simulation { param($InputState) Repair-NSISIncompleteInstallMetadata -State $InputState } $State
    $State.Metadata.DefaultInstallLocation | Should -BeExactly '%ProgramFiles%\Vendor\App\1.2'
    $State.Metadata.UninstallString | Should -BeExactly '"%ProgramFiles%\Vendor\App\1.2\remove.exe"'
    $State.Metadata.DisplayIcon | Should -BeExactly '"%ProgramFiles%\Vendor\App\icon.exe"'
    @($State.RegistryWrites.Name) | Should -BeExactly @('DisplayName')
    @($State.Metadata.RegistryValues.Keys) | Should -BeExactly @('DisplayName')
    @($State.Registry.HKLM[$ArpKey].Keys) | Should -BeExactly @('DisplayName')
  }

  It 'does not fill missing path fields without a recorded uninstaller or when compiled values conflict' -ForEach @(
    @{ Files = @(); OtherCommand = $null }
    @{ Files = @('App\1.2\remove.exe'); OtherCommand = '"\App\1.2\different.exe"' }
  ) {
    $Hints = @(
      @{ Name = 'InstallLocation'; Value = '"\App\1.2"' }
      @{ Name = 'UninstallString'; Value = '"\App\1.2\remove.exe"' }
      if ($OtherCommand) { @{ Name = 'UninstallString'; Value = $OtherCommand } }
    )
    $State = Get-RepairTestState -Compiled $Hints -Files $Files
    & $Simulation { param($InputState) Repair-NSISIncompleteInstallMetadata -State $InputState } $State
    $State.Metadata.UninstallString | Should -BeNullOrEmpty
    @($State.RegistryWrites.Name) | Should -BeExactly @('DisplayName')
  }
}
