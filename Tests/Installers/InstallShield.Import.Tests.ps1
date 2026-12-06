# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

. (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')

Describe 'InstallShield module loading' -Tag Unit {
  It 'preserves direct-import metadata <Label>' -ForEach @(
    @{ Label = 'with no preloaded modules'; Prepare = $false }
    @{ Label = 'with preloaded dependencies'; Prepare = $true }
  ) {
    $Plugins = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../../Plugins'))
    $Shell = [powershell]::Create()
    try {
      $null = $Shell.AddScript({
          param ($Plugins, $Prepare)
          $ErrorActionPreference = 'Stop'
          $Family = Join-Path $Plugins 'Installer.InstallShield/Libraries/Installers'
          $Before = @(if ($Prepare) {
              foreach ($RelativePath in @(
                  'Installer.Toolkit/Libraries/Infrastructure/Runtime.psm1'
                  'Installer.Toolkit/Libraries/Infrastructure/Cabinet.psm1'
                  'Installer.MSI/Libraries/Installers/MSI.psm1'
                  'Installer.InstallShield/Libraries/Installers/InstallShieldInstallScript.psm1'
                  'Installer.InstallShield/Libraries/Installers/InstallShieldContainer.psm1'
                )) {
                Import-Module (Join-Path $Plugins $RelativePath) -Global -PassThru
              }
            })
          Import-Module (Join-Path $Family 'InstallShield.psm1') -Global
          $Trace = Get-Command Get-InstallShieldInstallScriptDialogTrace
          $Line = 'Get-InstallShieldInstallScriptDialogTrace -Pro'
          [pscustomobject]@{
            Replaced    = @(foreach ($Module in $Before) {
                if (![object]::ReferenceEquals($Module, (Get-Module -Name $Module.Name))) { $Module.Name }
              })
            Wrapper     = (Get-Command Get-InstallShieldInfo).ModuleName
            Program     = $Trace.Parameters['Program'].ParameterType.FullName
            Trace       = $Trace.OutputType[0].Type.FullName
            Inspection  = (Get-Command Get-InstallShieldClassicArchiveInfo).OutputType[0].Type.FullName
            Completions = [System.Management.Automation.CommandCompletion]::CompleteInput($Line, $Line.Length, $null).CompletionMatches.CompletionText
          }
        }.ToString()).AddArgument($Plugins).AddArgument($Prepare)
      $Result = $Shell.Invoke()
      $Shell.Streams.Error | Should -BeNullOrEmpty
      $Result | Should -HaveCount 1
      $Result[0].Replaced | Should -BeNullOrEmpty
      $Result[0].Wrapper | Should -BeExactly 'InstallShield'
      $Result[0].Program | Should -BeExactly 'Dumplings.InstallShield.InstallScript.InstallScriptProgram'
      $Result[0].Trace | Should -BeExactly 'Dumplings.InstallShield.InstallScript.InstallScriptDialogTrace[]'
      $Result[0].Inspection | Should -BeExactly 'Dumplings.InstallShield.InstallShieldClassicInspection'
      $Result[0].Completions | Should -Contain '-Program'
    } finally { $Shell.Dispose() }
  }
}
