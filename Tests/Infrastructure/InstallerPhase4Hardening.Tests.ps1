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
  Import-Module (Join-Path $Script:PluginsRoot 'Installer.Toolkit\Libraries\Infrastructure\Archive.psm1') -Global -ErrorAction Stop
  Import-Module (Join-Path $Script:PluginsRoot 'Installer.Toolkit\Libraries\Infrastructure\PE.psm1') -Global -ErrorAction Stop
  Import-Module (Join-Path $Script:PluginsRoot 'Installer.Toolkit\Libraries\Infrastructure\InstallerDiagnostics.psm1') -Global -ErrorAction Stop
  Import-Module (Join-Path $Script:PluginsRoot 'Installer.Toolkit\Libraries\Infrastructure\InstallerEvidence.psm1') -Global -ErrorAction Stop
  Import-Module (Join-Path $Script:PluginsRoot 'Installer.Toolkit\Libraries\Infrastructure\InstallerFamilyRegistry.psm1') -Global -ErrorAction Stop
  Import-Module (Join-Path $Script:PluginsRoot 'Installer.NSIS\Libraries\Installers\NSIS.psm1') -Global -ErrorAction Stop
  Import-Module (Join-Path $Script:PluginsRoot 'Installer.SetupFactory\Libraries\Installers\SetupFactoryContainer.psm1') -Global -ErrorAction Stop
  Import-Module (Join-Path $Script:PluginsRoot 'Installer.DeployMaster\Libraries\Installers\DeployMasterModern.psm1') -Global -ErrorAction Stop
  Import-Module (Join-Path $Script:PluginsRoot 'Installer.ZeroInstall\Libraries\Installers\ZeroInstall.psm1') -Global -ErrorAction Stop

  function New-SyntheticPeBytes {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Builds an in-memory PE byte array for test fixtures.')]
    param()
    $Pe = [byte[]]::new(0x400)
    [BitConverter]::GetBytes([uint16]0x5A4D).CopyTo($Pe, 0)
    [BitConverter]::GetBytes([uint32]0x80).CopyTo($Pe, 0x3C)
    [BitConverter]::GetBytes([uint32]0x00004550).CopyTo($Pe, 0x80)
    [BitConverter]::GetBytes([uint16]0x014C).CopyTo($Pe, 0x84)
    [BitConverter]::GetBytes([uint16]1).CopyTo($Pe, 0x86)
    [BitConverter]::GetBytes([uint16]0xE0).CopyTo($Pe, 0x94)
    [BitConverter]::GetBytes([uint16]0x010B).CopyTo($Pe, 0x98)
    [Text.Encoding]::ASCII.GetBytes('.text').CopyTo($Pe, 0x178)
    [BitConverter]::GetBytes([uint32]0x200).CopyTo($Pe, 0x178 + 16)
    [BitConverter]::GetBytes([uint32]0x200).CopyTo($Pe, 0x178 + 20)
    return , $Pe
  }
}

Describe 'Phase 4A NSIS truncation and execution-path uncertainty' -Tag Unit {
  It 'preserves Scope uncertainty and suppresses dual-scope/switch claims when init scope-override probe exits early' {
    $SyntheticPath = Join-Path $TestDrive 'synth-truncated-override.exe'
    [IO.File]::WriteAllBytes($SyntheticPath, (New-SyntheticPeBytes))

    $Result = InModuleScope NSISSimulation -Parameters @{ SyntheticPath = $SyntheticPath } {
      Import-NSISManagedEngine
      $StringBytes = [Collections.Generic.List[byte]]::new()
      $StringBytes.AddRange([byte[]](0, 0))
      function Add-Str([string]$Text) {
        $Offset = [int]($StringBytes.Count / 2)
        $StringBytes.AddRange([Text.Encoding]::Unicode.GetBytes($Text + [char]0))
        return $Offset
      }
      function New-Op([int]$Opcode, [int[]]$Operands = @()) {
        $Full = [int[]]@($Opcode) + $Operands
        while ($Full.Count -lt 7) { $Full += 0 }
        $Raw = [uint32[]]::new(7)
        for ($k = 0; $k -lt 7; $k++) { $Raw[$k] = [BitConverter]::ToUInt32([BitConverter]::GetBytes($Full[$k]), 0) }
        [pscustomobject]@{ Opcode = $Opcode; RawOpcode = $Opcode; LayoutOpcode = $Opcode; Raw = $Raw; Values = $Full }
      }

      $SAll = Add-Str 'all'
      $SAllUsers = Add-Str 'AllUsers'
      $SCurrentUser = Add-Str 'CurrentUser'
      $SZero = Add-Str '0'
      $SOne = Add-Str '1'
      $SUninstKey = Add-Str 'Software\Microsoft\Windows\CurrentVersion\Uninstall\TruncApp'
      $SDisplayNameKey = Add-Str 'DisplayName'
      $SDisplayNameVal = Add-Str 'TruncApp'
      $SDisplayVerKey = Add-Str 'DisplayVersion'
      $SDisplayVerVal = Add-Str '1.0.0'
      $SAppPkg = Add-Str 'app-64.7z'
      $null = Add-Str 'make this software available to all users'

      $Entries = [Collections.Generic.List[object]]::new()
      # Entry 0..1: .onInit hits Abort -> incomplete/non-install control flow
      $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SOne)))
      $Entries.Add((New-Op $Script:NSIS_OPCODE_ABORT @()))
      # Entry 2..4: compiled user scope setter (AssignVar 'CurrentUser' + SetShellVarContext current)
      $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(0, $SCurrentUser)))
      $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SZero)))
      $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))
      # Entry 5..7: compiled machine scope setter (AssignVar 'AllUsers' + SetShellVarContext all)
      $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(0, $SAllUsers)))
      $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SOne)))
      $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))
      # Entry 8..11: section writing SHCTX uninstall metadata + app-64.7z
      $Entries.Add((New-Op $Script:NSIS_OPCODE_EXTRACT_FILE @(0, $SAppPkg, 0, 0, 0, 0)))
      $Entries.Add((New-Op $Script:NSIS_OPCODE_WRITE_REG @($Script:NSIS_HKEY_SHELL_CONTEXT, $SUninstKey, $SDisplayNameKey, $SDisplayNameVal, 1, 1)))
      $Entries.Add((New-Op $Script:NSIS_OPCODE_WRITE_REG @($Script:NSIS_HKEY_SHELL_CONTEXT, $SUninstKey, $SDisplayVerKey, $SDisplayVerVal, 1, 1)))
      $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))

      $StrBytesArr = $StringBytes.ToArray()
      $HeaderBytes = $StrBytesArr
      $BlockHeaders = @(
        [pscustomobject]@{ Offset = 0; Count = 0 }
        [pscustomobject]@{ Offset = 0; Count = 0 }
        [pscustomobject]@{ Offset = 0; Count = 0 }
        [pscustomobject]@{ Offset = 0; Count = $StrBytesArr.Length }
      )
      $Table = [Dumplings.InstallerParsers.NSIS.NsisCommandTable]::FromEntries([object[]]$Entries.ToArray(), $false)
      $LayoutObj = [pscustomobject]@{ CodeOnInit = 0; CodeOnInstSuccess = -1; HeaderOffset = 0; InstallDirectoryAutoAppend = $false; InstallDirectoryPointer = 0; LanguageTableSize = 0 }
      $FormatContext = [pscustomobject]@{
        HeaderData     = [pscustomobject]@{
          Path                    = $SyntheticPath
          HeaderBytes             = $HeaderBytes
          BlockHeaders            = $BlockHeaders
          RequestedExecutionLevel = 'asInvoker'
        }
        HeaderBytes    = $HeaderBytes
        BlockHeaders   = $BlockHeaders
        HeaderLayout   = $LayoutObj
        Layout         = $LayoutObj
        VersionInfo    = [pscustomobject]@{
          Unicode              = $true
          IsV3                 = $true
          IsNsisBi             = $false
          Type                 = 'NSIS3'
          StringRoute          = 'nsis3-unicode'
          VariableRoute        = 'current'
          CatalogProfileId     = 'nsis3-standard'
          Profile              = [pscustomobject]@{ Supported = $true }
          BadCommandCount      = 0
          HasSemanticAmbiguity = $false
        }
        CommandTable   = $Table
        StringsBlock   = $StrBytesArr
        LanguageTable  = $null
        LanguageTables = @()
        Sections       = @([pscustomobject]@{ Index = 0; NameOffset = 0; InstallTypes = 0; Flags = 1; CodeOffset = 8; CodeSize = 4; SizeKb = 0 })
      }

      $Sim = Invoke-NSISStaticSimulation -FormatContext $FormatContext -Mode Full
      $FastSim = Invoke-NSISStaticSimulation -FormatContext $FormatContext -Mode Fast
      $EbSim = $Sim
      Mock Invoke-NSISStaticSimulation { $EbSim }
      $EbInfo = Get-ElectronBuilderNSISInfo -Path $SyntheticPath
      [pscustomobject]@{
        Full = $Sim.Metadata
        Fast = $FastSim.Metadata
        Eb   = $EbInfo
      }
    }

    $Result.Full.UnresolvedFields | Should -Contain 'Scope'
    $Result.Full.SupportedScopes | Should -BeNullOrEmpty
    $Result.Full.UserScopeSwitch | Should -BeNullOrEmpty
    $Result.Full.MachineScopeSwitch | Should -BeNullOrEmpty
    $Result.Full.Diagnostics.Id | Should -Contain 'NSIS.Scope.InitOverrideProbeExitedEarly'
    $Result.Full.Diagnostics.Id | Should -Not -Contain 'NSIS.Scope.InitOverrideProbeTruncated'

    $Result.Fast.UnresolvedFields | Should -Contain 'Scope'
    $Result.Fast.Diagnostics.Id | Should -Contain 'NSIS.Scope.InitOverrideProbeExitedEarly'
    $Result.Fast.Diagnostics.Id | Should -Not -Contain 'NSIS.Scope.InitOverrideProbeTruncated'

    $Result.Eb.UnresolvedFields | Should -Contain 'Scope'
    $Result.Eb.SupportsDualScope | Should -BeFalse
    $Result.Eb.SupportsUserScope | Should -BeFalse
    $Result.Eb.SupportsMachineScope | Should -BeFalse
    $Result.Eb.SupportedScopes -is [string[]] | Should -BeTrue
    $Result.Eb.SupportedScopes.Count | Should -Be 0
    $Result.Eb.Evidence.HasDualScopeUi | Should -BeTrue
  }

  It 'emits NSIS.Scope.InitOverrideProbeTruncated with positive truncation count when .onInit exhausts simulation bounds' {
    $SyntheticPath = Join-Path $TestDrive 'synth-trunc-bound.exe'
    [IO.File]::WriteAllBytes($SyntheticPath, (New-SyntheticPeBytes))

    $Result = InModuleScope NSISSimulation -Parameters @{ SyntheticPath = $SyntheticPath } {
      Import-NSISManagedEngine
      $SavedMaxPaths = $Script:NSIS_MAX_BRANCH_PATHS
      $Script:NSIS_MAX_BRANCH_PATHS = 1
      try {
        $StringBytes = [Collections.Generic.List[byte]]::new()
        $StringBytes.AddRange([byte[]](0, 0))
        function Add-Str([string]$Text) {
          $Offset = [int]($StringBytes.Count / 2)
          $StringBytes.AddRange([Text.Encoding]::Unicode.GetBytes($Text + [char]0))
          return $Offset
        }
        function New-Op([int]$Opcode, [int[]]$Operands = @()) {
          $Full = [int[]]@($Opcode) + $Operands
          while ($Full.Count -lt 7) { $Full += 0 }
          $Raw = [uint32[]]::new(7)
          for ($k = 0; $k -lt 7; $k++) { $Raw[$k] = [BitConverter]::ToUInt32([BitConverter]::GetBytes($Full[$k]), 0) }
          [pscustomobject]@{ Opcode = $Opcode; RawOpcode = $Opcode; LayoutOpcode = $Opcode; Raw = $Raw; Values = $Full }
        }

        $SAllUsers = Add-Str 'AllUsers'
        $SCurrentUser = Add-Str 'CurrentUser'
        $SZero = Add-Str '0'
        $SOne = Add-Str '1'
        $SUninstKey = Add-Str 'Software\Microsoft\Windows\CurrentVersion\Uninstall\BoundApp'
        $SDisplayNameKey = Add-Str 'DisplayName'
        $SDisplayNameVal = Add-Str 'BoundApp'
        $SDisplayVerKey = Add-Str 'DisplayVersion'
        $SDisplayVerVal = Add-Str '1.0.0'
        $SProbeFile = Add-Str 'C:\probe-unknown.txt'

        $Entries = [Collections.Generic.List[object]]::new()
        # Entries 0..2: IfFileExists on an unlisted path forks (Present vs Absent),
        # exceeding NSIS_MAX_BRANCH_PATHS=1 so TruncatedBranchCount > 0!
        $Entries.Add((New-Op $Script:NSIS_OPCODE_IF_FILE_EXISTS @($SProbeFile, 3, 0))) # 1-based target 3 -> index 2, fallthrough -> index 1
        $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(1, $SZero)))
        $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))
        # Entries 3..5: user scope setter
        $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(0, $SCurrentUser)))
        $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SZero)))
        $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))
        # Entries 6..8: machine scope setter
        $Entries.Add((New-Op $Script:NSIS_OPCODE_ASSIGN_VAR @(0, $SAllUsers)))
        $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SOne)))
        $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))
        # Entries 9..11: section uninstall writes
        $Entries.Add((New-Op $Script:NSIS_OPCODE_WRITE_REG @($Script:NSIS_HKEY_SHELL_CONTEXT, $SUninstKey, $SDisplayNameKey, $SDisplayNameVal, 1, 1)))
        $Entries.Add((New-Op $Script:NSIS_OPCODE_WRITE_REG @($Script:NSIS_HKEY_SHELL_CONTEXT, $SUninstKey, $SDisplayVerKey, $SDisplayVerVal, 1, 1)))
        $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))

        $StrBytesArr = $StringBytes.ToArray()
        $BlockHeaders = @(
          [pscustomobject]@{ Offset = 0; Count = 0 }
          [pscustomobject]@{ Offset = 0; Count = 0 }
          [pscustomobject]@{ Offset = 0; Count = 0 }
          [pscustomobject]@{ Offset = 0; Count = $StrBytesArr.Length }
        )
        $Table = [Dumplings.InstallerParsers.NSIS.NsisCommandTable]::FromEntries([object[]]$Entries.ToArray(), $false)
        $LayoutObj = [pscustomobject]@{ CodeOnInit = 0; CodeOnInstSuccess = -1; HeaderOffset = 0; InstallDirectoryAutoAppend = $false; InstallDirectoryPointer = 0; LanguageTableSize = 0 }
        $FormatContext = [pscustomobject]@{
          HeaderData     = [pscustomobject]@{
            Path                    = $SyntheticPath
            HeaderBytes             = $StrBytesArr
            BlockHeaders            = $BlockHeaders
            RequestedExecutionLevel = 'asInvoker'
          }
          HeaderBytes    = $StrBytesArr
          BlockHeaders   = $BlockHeaders
          HeaderLayout   = $LayoutObj
          Layout         = $LayoutObj
          VersionInfo    = [pscustomobject]@{
            Unicode = $true; IsV3 = $true; IsNsisBi = $false; Type = 'NSIS3'
            StringRoute = 'nsis3-unicode'; VariableRoute = 'current'; CatalogProfileId = 'nsis3-standard'
            Profile = [pscustomobject]@{ Supported = $true }; BadCommandCount = 0; HasSemanticAmbiguity = $false
          }
          CommandTable   = $Table
          StringsBlock   = $StrBytesArr
          LanguageTable  = $null
          LanguageTables = @()
          Sections       = @([pscustomobject]@{ Index = 0; NameOffset = 0; InstallTypes = 0; Flags = 1; CodeOffset = 9; CodeSize = 3; SizeKb = 0 })
        }

        $Sim = Invoke-NSISStaticSimulation -FormatContext $FormatContext -Mode Full
        $Sim.Metadata
      } finally {
        $Script:NSIS_MAX_BRANCH_PATHS = $SavedMaxPaths
      }
    }

    $Result.UnresolvedFields | Should -Contain 'Scope'
    $Result.SupportedScopes | Should -BeNullOrEmpty
    $Result.Diagnostics.Id | Should -Contain 'NSIS.Scope.InitOverrideProbeTruncated'
    $Result.Diagnostics.Id | Should -Not -Contain 'NSIS.Scope.InitOverrideProbeExitedEarly'
    $Diag = @($Result.Diagnostics | Where-Object Id -CEQ 'NSIS.Scope.InitOverrideProbeTruncated')[0]
    $Diag.Message | Should -Match 'Truncated=[1-9]\d*'
  }

  It 'separates unresolved scope from proven concrete scope on LargeCommandTable early exit' {
    $SyntheticPath = Join-Path $TestDrive 'synth-largetable.exe'
    [IO.File]::WriteAllBytes($SyntheticPath, (New-SyntheticPeBytes))

    $Result = InModuleScope NSISSimulation -Parameters @{ SyntheticPath = $SyntheticPath } {
      Import-NSISManagedEngine
      $SavedLimit = $Script:NSIS_MAX_FULL_SIMULATION_ENTRY_COUNT
      $Script:NSIS_MAX_FULL_SIMULATION_ENTRY_COUNT = 2
      try {
        function Build-LargeTableFixture([bool]$WithConcreteScope) {
          $StringBytes = [Collections.Generic.List[byte]]::new()
          $StringBytes.AddRange([byte[]](0, 0))
          function Add-Str([string]$Text) {
            $Offset = [int]($StringBytes.Count / 2)
            $StringBytes.AddRange([Text.Encoding]::Unicode.GetBytes($Text + [char]0))
            return $Offset
          }
          function New-Op([int]$Opcode, [int[]]$Operands = @()) {
            $Full = [int[]]@($Opcode) + $Operands
            while ($Full.Count -lt 7) { $Full += 0 }
            $Raw = [uint32[]]::new(7)
            for ($k = 0; $k -lt 7; $k++) { $Raw[$k] = [BitConverter]::ToUInt32([BitConverter]::GetBytes($Full[$k]), 0) }
            [pscustomobject]@{ Opcode = $Opcode; RawOpcode = $Opcode; LayoutOpcode = $Opcode; Raw = $Raw; Values = $Full }
          }

          $SOne = Add-Str '1'
          $SUninstKey = Add-Str 'Software\Microsoft\Windows\CurrentVersion\Uninstall\LargeApp'
          $SDisplayNameKey = Add-Str 'DisplayName'
          $SDisplayNameVal = Add-Str 'LargeApp'
          $SDisplayVerKey = Add-Str 'DisplayVersion'
          $SDisplayVerVal = Add-Str '9.0.0'
          $RootConst = if ($WithConcreteScope) { $Script:NSIS_HKEY_LOCAL_MACHINE } else { $Script:NSIS_HKEY_SHELL_CONTEXT }

          $Entries = [Collections.Generic.List[object]]::new()
          if ($WithConcreteScope) {
            $Entries.Add((New-Op $Script:NSIS_OPCODE_SET_FLAG @($Script:NSIS_EXEC_FLAG_SHELL_VAR_CONTEXT, $SOne)))
            $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))
            $SecStart = 2
          } else {
            $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))
            $SecStart = 1
          }
          $Entries.Add((New-Op $Script:NSIS_OPCODE_WRITE_REG @($RootConst, $SUninstKey, $SDisplayNameKey, $SDisplayNameVal, 1, 1)))
          $Entries.Add((New-Op $Script:NSIS_OPCODE_WRITE_REG @($RootConst, $SUninstKey, $SDisplayVerKey, $SDisplayVerVal, 1, 1)))
          $Entries.Add((New-Op $Script:NSIS_OPCODE_RETURN @()))

          $StrBytesArr = $StringBytes.ToArray()
          $BlockHeaders = @(
            [pscustomobject]@{ Offset = 0; Count = 0 }
            [pscustomobject]@{ Offset = 0; Count = 0 }
            [pscustomobject]@{ Offset = 0; Count = 0 }
            [pscustomobject]@{ Offset = 0; Count = $StrBytesArr.Length }
          )
          $Table = [Dumplings.InstallerParsers.NSIS.NsisCommandTable]::FromEntries([object[]]$Entries.ToArray(), $false)
          $LayoutObj = [pscustomobject]@{ CodeOnInit = 0; CodeOnInstSuccess = -1; HeaderOffset = 0; InstallDirectoryAutoAppend = $false; InstallDirectoryPointer = 0; LanguageTableSize = 0 }
          [pscustomobject]@{
            HeaderData     = [pscustomobject]@{
              Path                    = $SyntheticPath
              HeaderBytes             = $StrBytesArr
              BlockHeaders            = $BlockHeaders
              RequestedExecutionLevel = 'asInvoker'
            }
            HeaderBytes    = $StrBytesArr
            BlockHeaders   = $BlockHeaders
            HeaderLayout   = $LayoutObj
            Layout         = $LayoutObj
            VersionInfo    = [pscustomobject]@{
              Unicode              = $true
              IsV3                 = $true
              IsNsisBi             = $false
              Type                 = 'NSIS3'
              StringRoute          = 'nsis3-unicode'
              VariableRoute        = 'current'
              CatalogProfileId     = 'nsis3-standard'
              Profile              = [pscustomobject]@{ Supported = $true }
              BadCommandCount      = 0
              HasSemanticAmbiguity = $false
            }
            CommandTable   = $Table
            StringsBlock   = $StrBytesArr
            LanguageTable  = $null
            LanguageTables = @()
            Sections       = @([pscustomobject]@{ Index = 0; NameOffset = 0; InstallTypes = 0; Flags = 1; CodeOffset = $SecStart; CodeSize = 3; SizeKb = 0 })
          }
        }

        $UnresolvedSim = Invoke-NSISStaticSimulation -FormatContext (Build-LargeTableFixture $false) -Mode Full
        $ProvenSim = Invoke-NSISStaticSimulation -FormatContext (Build-LargeTableFixture $true) -Mode Full
        [pscustomobject]@{
          Unresolved = $UnresolvedSim
          Proven     = $ProvenSim
        }
      } finally {
        $Script:NSIS_MAX_FULL_SIMULATION_ENTRY_COUNT = $SavedLimit
      }
    }

    $Result.Unresolved.EarlyExitReason | Should -BeExactly 'LargeCommandTable'
    $Result.Unresolved.Metadata.UnresolvedFields | Should -Contain 'Scope'
    $Result.Unresolved.Metadata.Scope | Should -BeNullOrEmpty
    $Result.Unresolved.Metadata.Diagnostics.Id | Should -Contain 'NSIS.Simulation.LargeTableScopeUnresolved'

    $Result.Proven.EarlyExitReason | Should -BeExactly 'LargeCommandTable'
    $Result.Proven.Metadata.Scope | Should -BeExactly 'machine'
    $Result.Proven.Metadata.UnresolvedFields | Should -Not -Contain 'Scope'
    $Result.Proven.Metadata.Diagnostics.Id | Should -Not -Contain 'NSIS.Simulation.LargeTableScopeUnresolved'
  }
}

Describe 'Phase 4B BCL cleanup parity and edge cases' -Tag Unit {
  It 'matches SetupFactory 8Plus, 7, and Classic4 signatures with trailing bytes and enforces Classic4 8-byte minimum' {
    $Pe = New-SyntheticPeBytes
    $Sig8 = [byte[]](0xE0, 0xE0, 0xE1, 0xE1, 0xE2, 0xE2, 0xE3, 0xE3, 0xE4, 0xE4, 0xE5, 0xE5, 0xE6, 0xE6, 0xE7, 0xE7)
    $Trailing = [byte[]](0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF, 0x11, 0x22)

    $Path8 = Join-Path $TestDrive 'sf8-trailing.exe'
    [IO.File]::WriteAllBytes($Path8, ($Pe + $Sig8 + $Trailing))
    $Info8 = InModuleScope SetupFactoryContainer -Parameters @{ Path = $Path8 } { Get-SetupFactoryOverlayInfo -Path $Path }
    $Info8.ProfileId | Should -BeExactly 'setup-factory-8-plus'

    $Sig7 = [byte[]](0xE0, 0xE1, 0xE2, 0xE3, 0xE4, 0xE5, 0xE6, 0xE7)
    $Size4 = [BitConverter]::GetBytes([uint32]16)
    $XorMz = [byte[]]((0x4D -bxor 7), (0x5A -bxor 7))
    $Path7 = Join-Path $TestDrive 'sf7-trailing.exe'
    [IO.File]::WriteAllBytes($Path7, ($Pe + $Sig7 + $Size4 + $XorMz + [byte[]]::new(20)))
    $Info7 = InModuleScope SetupFactoryContainer -Parameters @{ Path = $Path7 } { Get-SetupFactoryOverlayInfo -Path $Path }
    $Info7.ProfileId | Should -BeExactly 'setup-factory-7'

    $Sig4Short = [byte[]](0xE0, 0xE1, 0xE2, 0xE3, 0xE4, 0xE5, 0xE6)
    $Path4Short = Join-Path $TestDrive 'sf4-short.exe'
    [IO.File]::WriteAllBytes($Path4Short, ($Pe + $Sig4Short))
    $Info4Short = InModuleScope SetupFactoryContainer -Parameters @{ Path = $Path4Short } { Get-SetupFactoryOverlayInfo -Path $Path }
    $Info4Short.ProfileId | Should -BeNullOrEmpty
  }

  It 'clamps DeployMasterScanner.ScanUtf16Switches length safely for negative and oversized values' {
    InModuleScope DeployMasterModern { Import-DeployMasterManagedType }
    $Buf = [Text.Encoding]::Unicode.GetBytes('/S /D=C:\App')
    $Neg = [Dumplings.DeployMaster.DeployMasterScanner]::ScanUtf16Switches($Buf, -5, @('/S'))
    $Over = [Dumplings.DeployMaster.DeployMasterScanner]::ScanUtf16Switches($Buf, 99999, @('/S', '/MISSING'))
    $Neg[0] | Should -BeFalse
    $Over[0] | Should -BeTrue
    $Over[1] | Should -BeFalse
  }

  It 'preserves ZeroInstallManifest lowercase SHA1/SHA1new/SHA256 digests and BinaryPrimitives big-endian write' {
    InModuleScope ZeroInstall { Import-ZeroInstallManifestRuntime }
    $SampleDir = Join-Path $TestDrive 'zi-manifest'
    $null = [IO.Directory]::CreateDirectory($SampleDir)
    [IO.File]::WriteAllText((Join-Path $SampleDir 'hello.txt'), 'hello', [Text.UTF8Encoding]::new($false))
    foreach ($Alg in 'sha1', 'sha1new', 'sha256') {
      $Res = [Dumplings.ZeroInstall.ImplementationManifest]::Compute($SampleDir, $Alg, [string[]]@(), 100, 1MB)
      $Res.Digest | Should -Match "^${Alg}=[0-9a-f]+$"
    }

    $Be = [byte[]]::new(4)
    [Buffers.Binary.BinaryPrimitives]::WriteUInt32BigEndian($Be, [uint32]0x01020304)
    $Be | Should -Be ([byte[]](0x01, 0x02, 0x03, 0x04))
  }
}

Describe 'Phase 4C split module exports and standalone stage integrity' -Tag Unit {
  It 'preserves complete exported commands for split NSISSimulation, QtInstallerFramework, and InnoFormat in a relocated stage' {
    $StageRoot = Join-Path $TestDrive 'stage-split-modules'
    $null = & $Script:StageScript -Destination $StageRoot -Plugin 'Installer.NSIS', 'Installer.QtInstallerFramework', 'Installer.Inno'
    $Relocated = Join-Path $TestDrive 'stage-split-modules-moved'
    Move-Item -LiteralPath $StageRoot -Destination $Relocated

    $Output = & $Script:PwshExe -NoProfile -NonInteractive -Command {
      param($Stage)
      $ErrorActionPreference = 'Stop'
      $null = . (Join-Path $Stage 'Import-Plugins.ps1') -Plugin 'Installer.NSIS', 'Installer.QtInstallerFramework', 'Installer.Inno'
      $NsisMod = Get-Module -All NSISSimulation | Select-Object -First 1
      $QtMod = Get-Module -All QtInstallerFramework | Select-Object -First 1
      $InnoMod = Get-Module -All InnoFormat | Select-Object -First 1
      if (-not $NsisMod -or $NsisMod.ExportedFunctions.Count -lt 100) {
        throw "NSISSimulation exports missing or incomplete: $($NsisMod.ExportedFunctions.Count)"
      }
      if (-not $QtMod -or $QtMod.ExportedFunctions.Count -ne 17) {
        throw "QtInstallerFramework export count mismatch: $($QtMod.ExportedFunctions.Count)"
      }
      if (-not $InnoMod -or $InnoMod.ExportedFunctions.Count -ne 64) {
        throw "InnoFormat export count mismatch: $($InnoMod.ExportedFunctions.Count)"
      }
      if (-not (Get-Command Get-NSISInfo -ErrorAction Ignore)) { throw 'Missing Get-NSISInfo' }
      if (-not (Get-Command Get-QtInstallerFrameworkInfo -ErrorAction Ignore)) { throw 'Missing Get-QtInstallerFrameworkInfo' }
      if (-not (Get-Command Get-InnoInfo -ErrorAction Ignore)) { throw 'Missing Get-InnoInfo' }
      'SPLIT_STAGE_OK'
    } -args $Relocated 2>&1
    $LASTEXITCODE | Should -Be 0 -Because ($Output -join "`n")
    $Output | Should -Contain 'SPLIT_STAGE_OK'
  }
}
