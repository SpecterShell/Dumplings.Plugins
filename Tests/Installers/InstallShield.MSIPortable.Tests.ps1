#Requires -Version 7.4
# SPDX-License-Identifier: MIT

. (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')

Describe 'DTF-free InstallShield MSI helpers' {
  BeforeAll {
    . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
    $MsiHelper = Join-Path $Script:DumplingsPluginRoot 'Plugins/Installer.InstallShield/Libraries/Installers/InstallShieldMsi.psm1'
  }

  It 'accepts a supplied builder and empty action projection without looking up the native builder' {
    $Exe = Join-Path $PSHOME ($IsWindows ? 'pwsh.exe' : 'pwsh')
    $Output = & $Exe -NoProfile -NonInteractive -Command {
      param($ModulePath)
      $ErrorActionPreference = 'Stop'
      Set-StrictMode -Version 3
      Import-Module $ModulePath
      if (('Microsoft.Deployment.WindowsInstaller.Database' -as [type]) -or
        (Get-Command Get-MsiBuilderFromStaticTableInfo -ErrorAction Ignore)) {
        throw 'The isolated helper must not have a native MSI builder.'
      }

      $Static = [pscustomobject]@{
        Tables           = @()
        BinaryNames      = @('ISSetup.dll')
        CustomActionRows = @([pscustomobject]@{ Action = 'ConfigureProduct'; Type = 1; Source = 'ISSetup.dll'; Target = 'f1' })
        SequenceRows     = @()
      }
      $Project = Get-MsiInstallShieldProjectTypeFromStaticTableInfo -StaticTableInfo $Static -InstallerBuilder 'WiX'
      $Actions = @(Get-MsiInstallShieldScriptActionInfo -StaticTableInfo $Static -ProjectTypeInfo $Project)
      $Export = { throw 'There is nothing to export.' }
      $Result = Get-MsiInstallShieldEmbeddedScriptInfo -StaticTableInfo $Static -ScriptActions $Actions -ExportBinary $Export
      if ($null -ne $Project.ProjectType -or $Actions.Count -ne 0 -or $null -ne $Result) {
        throw 'The caller-supplied no-script projection was not honored.'
      }
      if (Get-Module -All -Name InstallShieldContainer, InstallShieldInstallScript) {
        throw 'Compiled script dependencies were loaded for an explicitly empty projection.'
      }

      $script:BuilderLookups = 0
      function Get-MsiBuilderFromStaticTableInfo {
        param($StaticTableInfo)
        $script:BuilderLookups++
        'WiX'
      }
      $Result = Get-MsiInstallShieldEmbeddedScriptInfo -StaticTableInfo $Static -ExportBinary $Export
      if ($script:BuilderLookups -ne 1 -or $null -ne $Result) {
        throw 'An omitted action projection did not use the existing builder fallback.'
      }
      'ok'
    } -args $MsiHelper 2>&1
    $LASTEXITCODE | Should -Be 0 -Because ($Output -join [Environment]::NewLine)
    $Output | Should -BeExactly 'ok'
  }

  It 'classifies and calls the bounded exporter without DTF, and cleans up a partial export' {
    $Exe = Join-Path $PSHOME ($IsWindows ? 'pwsh.exe' : 'pwsh')
    $Output = & $Exe -NoProfile -NonInteractive -Command {
      param($ModulePath)
      $ErrorActionPreference = 'Stop'
      Set-StrictMode -Version 3
      Import-Module $ModulePath
      if ('Microsoft.Deployment.WindowsInstaller.Database' -as [type]) { throw 'Unexpected native MSI type.' }
      function Export-MsiBinaryTableStream { throw 'Native export must not be invoked.' }

      $Static = [pscustomobject]@{
        Tables           = @('ISInstallScriptAction')
        BinaryNames      = @('ISSetup.dll')
        CustomActionRows = @([pscustomobject]@{ Action = 'ConfigureProduct'; Type = 1; Source = 'ISSetup.dll'; Target = 'f1' })
        SequenceRows     = @()
      }
      $Project = Get-MsiInstallShieldProjectTypeFromStaticTableInfo -StaticTableInfo $Static -InstallerBuilder 'InstallShield'
      $Actions = @(Get-MsiInstallShieldScriptActionInfo -StaticTableInfo $Static -ProjectTypeInfo $Project)
      if ($Project.ProjectType -cne 'InstallScript MSI' -or $Actions.Count -ne 1 -or $Actions[0].Kind -cne 'CompiledFunction') {
        throw 'Unexpected project type or compiled action.'
      }
      $CallbackPaths = [Collections.Generic.List[string]]::new()
      $Result = Get-MsiInstallShieldEmbeddedScriptInfo -StaticTableInfo $Static -ScriptActions $Actions -ExportBinary {
        param($Name, $DestinationPath, $MaximumBytes)
        if ($Name -cne 'ISSetup.dll' -or $MaximumBytes -ne 128MB -or [IO.Path]::GetFileName($DestinationPath) -cne $Name) {
          throw 'Unexpected callback arguments.'
        }
        [IO.File]::WriteAllBytes($DestinationPath, [byte[]]@(1, 2, 3))
        $CallbackPaths.Add($DestinationPath)
        throw 'Simulated partial export.'
      }
      if ($Result.Analysis -or $Result.Diagnostics.Message -cnotlike '*Simulated partial export.*') {
        throw "The callback failure did not produce the original diagnostic: $($Result.Diagnostics.Message)"
      }
      if ($CallbackPaths.Count -ne 1 -or (Test-Path -LiteralPath (Split-Path -Parent $CallbackPaths[0]))) {
        throw 'The temporary directory was not cleaned.'
      }
      if ('Microsoft.Deployment.WindowsInstaller.Database' -as [type]) { throw 'The callback loaded a native MSI type.' }
      'ok'
    } -args $MsiHelper 2>&1
    $LASTEXITCODE | Should -Be 0 -Because ($Output -join [Environment]::NewLine)
    $Output | Should -BeExactly 'ok'
  }
}
