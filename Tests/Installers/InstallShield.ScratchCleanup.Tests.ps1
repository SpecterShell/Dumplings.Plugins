# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

. (Join-Path $PSScriptRoot '..\Support\TestBootstrap.ps1')
. (Join-Path $PSScriptRoot '..\Support\InstallShieldTestSetup.ps1')

Describe 'InstallShield inspection scratch ownership and cleanup' -Tag Unit {
  BeforeAll {
    $Script:PluginsRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\Plugins'))
    Import-Module (Join-Path $Script:PluginsRoot 'Installer.Toolkit\Libraries\Infrastructure\InstallerFamilyRegistry.psm1') -Global -ErrorAction Stop
    $Script:InstallShieldNativePath = Join-Path $Script:PluginsRoot 'Installer.InstallShield\Libraries\Installers\InstallShieldNative.psm1'
    $Script:InstallShieldManifestPath = Join-Path $Script:PluginsRoot 'Installer.InstallShield\Installer.InstallShield.psd1'
    Import-Module $Script:InstallShieldNativePath -Global -ErrorAction Stop

    function Write-TestSyntheticInstallShieldOverlay {
      [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Creates a synthetic test fixture under TestDrive.')]
      param ([Parameter(Mandatory)][string]$Path)

      # Minimal valid PE header with 512-byte section + ISSetupStream Type 4 record
      $PeSize = 1024
      $Pe = [byte[]]::new($PeSize)
      $Pe[0] = 0x4D; $Pe[1] = 0x5A # MZ
      [BitConverter]::GetBytes([int]0x80).CopyTo($Pe, 0x3C) # e_lfanew
      $Pe[0x80] = 0x50; $Pe[0x81] = 0x45; $Pe[0x82] = 0x00; $Pe[0x83] = 0x00 # PE\0\0
      [BitConverter]::GetBytes([uint16]0x014C).CopyTo($Pe, 0x84) # Machine x86
      [BitConverter]::GetBytes([uint16]1).CopyTo($Pe, 0x86)      # NumberOfSections = 1
      [BitConverter]::GetBytes([uint16]0xE0).CopyTo($Pe, 0x94)   # SizeOfOptionalHeader
      [BitConverter]::GetBytes([uint16]0x010B).CopyTo($Pe, 0x98) # PE32 magic
      # Section 0 at 0x80 + 24 + 0xE0 = 0x178
      [Text.Encoding]::ASCII.GetBytes('.text').CopyTo($Pe, 0x178)
      [BitConverter]::GetBytes([uint32]512).CopyTo($Pe, 0x178 + 16) # SizeOfRawData
      [BitConverter]::GetBytes([uint32]512).CopyTo($Pe, 0x178 + 20) # PointerToRawData

      $Header = [byte[]]::new(46)
      [Text.Encoding]::ASCII.GetBytes('ISSetupStream').CopyTo($Header, 0)
      [BitConverter]::GetBytes([uint16]1).CopyTo($Header, 14) # NumFiles = 1
      [BitConverter]::GetBytes([uint32]4).CopyTo($Header, 16) # Type = 4

      $FileName = 'Setup.ini'
      $NameBytes = [Text.Encoding]::Unicode.GetBytes($FileName)
      $PayloadBytes = [Text.Encoding]::ASCII.GetBytes("[Startup]`r`nAppName=ScratchTest`r`n")
      $AttrPrefix = [byte[]]::new(48) # 24 fixed + 24 type-4 metadata
      [BitConverter]::GetBytes([uint32]$NameBytes.Length).CopyTo($AttrPrefix, 0)
      [BitConverter]::GetBytes([uint32]0).CopyTo($AttrPrefix, 4) # EncodedFlags = 0 (plain)
      [BitConverter]::GetBytes([uint32]$PayloadBytes.Length).CopyTo($AttrPrefix, 10)

      $Stream = [IO.File]::Create($Path)
      try {
        $Stream.Write($Pe, 0, $Pe.Length)
        $Stream.Write($Header, 0, $Header.Length)
        $Stream.Write($AttrPrefix, 0, $AttrPrefix.Length)
        $Stream.Write($NameBytes, 0, $NameBytes.Length)
        $Stream.Write($PayloadBytes, 0, $PayloadBytes.Length)
      } finally {
        $Stream.Dispose()
      }
      return $Path
    }

    function Invoke-WithIsolatedTemp {
      [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = 'Isolates DumplingsCache for scratch-leak verification.')]
      param ([Parameter(Mandatory)][scriptblock]$ScriptBlock)

      $IsoTemp = Join-Path $TestDrive ("iso-temp-" + [Guid]::NewGuid().ToString('N'))
      $null = New-Item -Path $IsoTemp -ItemType Directory -Force
      $PriorCache = $Global:DumplingsCache
      $PriorTemp = $env:TEMP
      $PriorTmp = $env:TMP
      $Global:DumplingsCache = $IsoTemp
      $env:TEMP = $IsoTemp
      $env:TMP = $IsoTemp
      try {
        $Output = & $ScriptBlock $IsoTemp
        $LeftoverFiles = @(Get-ChildItem -LiteralPath $IsoTemp -Recurse -File -Force -ErrorAction SilentlyContinue)
        $LeftoverDirs = @(Get-ChildItem -LiteralPath $IsoTemp -Directory -Force -ErrorAction SilentlyContinue)
        return [pscustomobject]@{
          Output        = $Output
          IsoTemp       = $IsoTemp
          LeftoverFiles = $LeftoverFiles
          LeftoverDirs  = $LeftoverDirs
        }
      } finally {
        $Global:DumplingsCache = $PriorCache
        $env:TEMP = $PriorTemp
        $env:TMP = $PriorTmp
        Remove-Item -LiteralPath $IsoTemp -Recurse -Force -ErrorAction SilentlyContinue
      }
    }

    $Script:SyntheticOverlay = Write-TestSyntheticInstallShieldOverlay -Path (Join-Path $TestDrive 'synthetic-is.exe')
    $Script:InvalidFile = Join-Path $TestDrive 'not-installshield.exe'
    [IO.File]::WriteAllBytes($Script:InvalidFile, [byte[]]::new(4096))
  }

  It 'leaves zero scratch files on success when DestinationPath is omitted and clears scratch-rooted paths' {
    $Run = Invoke-WithIsolatedTemp {
      Get-InstallShieldSetupInfo -Path $Script:SyntheticOverlay
    }

    $Run.LeftoverFiles | Should -HaveCount 0
    $Run.LeftoverDirs | Should -HaveCount 0
    $Run.Output.ContainerFormat | Should -Be 'InstallShield Overlay'
    $Run.Output.ExtractedPath | Should -BeNullOrEmpty
    $Run.Output.ExtractedFiles | Should -Contain 'Setup.ini'
    foreach ($File in $Run.Output.ExtractedFiles) {
      $File.StartsWith($Run.IsoTemp, [StringComparison]::OrdinalIgnoreCase) | Should -BeFalse
    }
    $Run.Output.InstallShieldCabinetSupport.ExtractionRoot | Should -BeNullOrEmpty
    $Run.Output.MsiPayloadSelection.SelectionRoot | Should -BeNullOrEmpty
    $Run.Output.MsiPayloadSelection.SetupIniResolvedPath | Should -BeNullOrEmpty
  }

  It 'leaves zero scratch files on error when DestinationPath is omitted' {
    $Run = Invoke-WithIsolatedTemp {
      $Threw = $false
      try { $null = Get-InstallShieldSetupInfo -Path $Script:InvalidFile } catch { $Threw = $true }
      $Threw
    }

    $Run.Output | Should -BeTrue
    $Run.LeftoverFiles | Should -HaveCount 0
    $Run.LeftoverDirs | Should -HaveCount 0
  }

  It 'leaves zero scratch files when Get-InstallShieldSuiteInfo fails on non-Advanced-UI media' {
    $Run = Invoke-WithIsolatedTemp {
      $Threw = $false
      try { $null = Get-InstallShieldSuiteInfo -Path $Script:SyntheticOverlay } catch { $Threw = $true }
      $Threw
    }

    $Run.Output | Should -BeTrue
    $Run.LeftoverFiles | Should -HaveCount 0
    $Run.LeftoverDirs | Should -HaveCount 0
  }

  It 'preserves caller-supplied DestinationPath and live extracted paths on success' {
    $CallerDestination = Join-Path $TestDrive 'caller-owned-dest'
    $Run = Invoke-WithIsolatedTemp {
      Get-InstallShieldSetupInfo -Path $Script:SyntheticOverlay -DestinationPath $CallerDestination
    }

    $Run.LeftoverFiles | Should -HaveCount 0
    $Run.LeftoverDirs | Should -HaveCount 0
    $Run.Output.ExtractedPath | Should -Be $CallerDestination
    Test-Path -LiteralPath $CallerDestination -PathType Container | Should -BeTrue
    Test-Path -LiteralPath (Join-Path $CallerDestination 'Setup.ini') -PathType Leaf | Should -BeTrue
    $Run.Output.ExtractedFiles | Should -Contain (Join-Path $CallerDestination 'Setup.ini')
    $Run.Output.MsiPayloadSelection.SetupIniResolvedPath | Should -Be (Join-Path $CallerDestination 'Setup.ini')
  }

  It 'probes valid and invalid files without creating any scratch files' {
    $Run = Invoke-WithIsolatedTemp {
      [pscustomobject]@{
        Match    = Test-InstallShieldSetup -Path $Script:SyntheticOverlay
        Mismatch = Test-InstallShieldSetup -Path $Script:InvalidFile
      }
    }

    $Run.Output.Match | Should -BeTrue
    $Run.Output.Mismatch | Should -BeFalse
    $Run.LeftoverFiles | Should -HaveCount 0
    $Run.LeftoverDirs | Should -HaveCount 0
  }

  It 'leaves zero scratch files when Get-InstallShieldMsiInfo -Path fails on invalid input' {
    $Run = Invoke-WithIsolatedTemp {
      $Threw = $false
      try { $null = Get-InstallShieldMsiInfo -Path $Script:InvalidFile } catch { $Threw = $true }
      $Threw
    }

    $Run.Output | Should -BeTrue
    $Run.LeftoverFiles | Should -HaveCount 0
    $Run.LeftoverDirs | Should -HaveCount 0
  }

  It 'leaves zero scratch files across repeated plugin adapter Probe and Inspect calls on real builder fixture' {
    $Fixture = Join-Path $Script:InstallShieldBuilderRoot '2026R1\Differential\InstallScriptMSIScripted\setup.exe'
    if (-not (Test-Path -LiteralPath $Fixture -PathType Leaf)) {
      Set-ItResult -Skipped -Because 'The persistent InstallScriptMSIScripted fixture is unavailable.'
      return
    }

    $Run = Invoke-WithIsolatedTemp {
      $null = Import-Module -Name $Script:InstallShieldManifestPath -PassThru
      $Plugin = New-InstallShieldFamilyPlugin -Configuration @{} -Services @{}
      $Results = foreach ($Pass in 1..2) {
        $Probe = & $Plugin.Probe $Fixture @{}
        $Info = & $Plugin.Operations.Inspect $Fixture @{}
        [pscustomobject]@{
          Applicability = $Probe.Applicability
          Variant       = $Info.Variant
          ExtractedPath = $Info.ExtractedPath
          MsiPath       = $Info.SelectedMsiPath
          Files         = $Info.ExtractedFiles
        }
      }
      $Results
    }

    $Run.LeftoverFiles | Should -HaveCount 0
    $Run.LeftoverDirs | Should -HaveCount 0
    $Run.Output | Should -HaveCount 2
    foreach ($PassResult in $Run.Output) {
      $PassResult.Applicability | Should -Be 'match'
      $PassResult.Variant | Should -Be 'Basic MSI'
      $PassResult.ExtractedPath | Should -BeNullOrEmpty
      $PassResult.MsiPath | Should -Be 'ScriptSamples.msi'
      $PassResult.Files | Should -Contain 'ScriptSamples.msi'
    }
  }
}
