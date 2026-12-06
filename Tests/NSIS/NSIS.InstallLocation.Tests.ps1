# SPDX-License-Identifier: GPL-3.0-or-later
. (Join-Path $PSScriptRoot '..\Support\NSISTestSetup.ps1')

Describe 'NSIS reported install location' -Tag Unit {
  BeforeAll {
    $Simulation = Get-DumplingsInProcessTestModule NSIS NSISSimulation
  }

  It 'projects SetOutPath <OutputPath> with ARP InstallLocation <ArpLocation>' -ForEach @(
    @{ OutputPath = '$PLUGINSDIR'; ArpLocation = $null; Expected = $null }
    @{ OutputPath = '$pluginsdir/cache'; ArpLocation = '"$PLUGINSDIR\cache"'; Expected = $null }
    @{ OutputPath = '$PLUGINSDIRBackup\Editor'; ArpLocation = $null; Expected = '$PLUGINSDIRBackup\Editor' }
    @{ OutputPath = '$PLUGINSDIR\cache'; ArpLocation = '%ProgramFiles%\Vendor\App'; Expected = '%ProgramFiles%\Vendor\App' }
  ) {
    $Result = & $Simulation {
      param($OutputPath, $ArpLocation)

      $State = [pscustomobject]@{
        Entries = @(); StringsBlock = [Text.Encoding]::Unicode.GetBytes(([string][char]0) + $OutputPath + [char]0)
        VersionInfo = [pscustomobject]@{ Unicode = $true; IsV3 = $true; Type = 'NSIS3' }
        Variables = @{}; Registry = @{}; RegistryWrites = @(); ExecutedPayloads = @()
        Diagnostics = [Collections.Generic.List[object]]::new(); InformationalDiagnosticMessages = [Collections.Generic.List[string]]::new()
        Metadata    = @{ RegistryValues = @{} }
      }
      $Operands = [int[]]@($Script:NSIS_OPCODE_CREATE_DIR, 1, 1, 0, 0, 0, 0)
      $Entry = [pscustomobject]@{ Opcode = $Script:NSIS_OPCODE_CREATE_DIR; Values = $Operands }
      $null = Invoke-NSISEntry -State $State -Entry $Entry
      if ($ArpLocation) {
        Set-NSISRegistryValue -State $State -Root 'HKLM' -Key 'Software\Microsoft\Windows\CurrentVersion\Uninstall\Unit' -Name 'InstallLocation' -Value $ArpLocation
      }
      $IntermediateLocation = (Complete-NSISMetadata -State $State -SkipLocalizedAppsAndFeaturesEntries).DefaultInstallLocation
      $Final = Complete-NSISMetadata -State $State
      @{
        IntermediateLocation = $IntermediateLocation; FinalLocation = $Final.DefaultInstallLocation; RegistryLocation = $Final.RegistryValues['InstallLocation']
        Output = $State.Variables[$Script:NSIS_PREDEFINED_VAR_OUTDIR]; Install = $State.Variables[$Script:NSIS_PREDEFINED_VAR_INSTDIR]
        DirectoryExists = $State.Directories.Contains($OutputPath.Replace('/', '\'))
      }
    } $OutputPath $ArpLocation

    $Result.IntermediateLocation | Should -BeExactly ($ArpLocation ? $ArpLocation.Trim('"') : $OutputPath)
    if ($null -eq $Expected) { ($null -eq $Result.FinalLocation) | Should -BeTrue }
    else { $Result.FinalLocation | Should -BeExactly $Expected }
    $Result.RegistryLocation | Should -BeExactly $ArpLocation
    $Result.Output | Should -BeExactly $OutputPath
    $Result.Install | Should -BeExactly $OutputPath
    $Result.DirectoryExists | Should -BeTrue
  }
}
