# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'Pester shares BeforeAll variables with It blocks.')]
param ()

Describe 'Unified service plugin store' {
  BeforeAll {
    $Root = (Resolve-Path (Join-Path $PSScriptRoot '../../../..')).Path
    $Work = (Get-Item -LiteralPath $TestDrive).FullName
    $Probe = Join-Path $PSScriptRoot 'Support/Test-UnifiedServiceLayout.ps1'
    $Selected = @(
      'Browser.Playwright', 'Content.ElectronBuilderFeed', 'Content.Format', 'Data.Object'
      'Data.ProtocolBuffers', 'Messaging.Matrix', 'Messaging.Telegram', 'Network.InstallerTracking'
      'Network.SourceIdentity', 'Provider.Tauri', 'Task.Commands', 'Task.Simple', 'Validation.Repository'
      'WinGet.Analysis.Partial', 'WinGet.Inventory', 'WinGet.Repository.Local'
    )
  }

  It 'uses canonical module owners and paths from checkout' {
    $Output = & (Join-Path $PSHOME ($IsWindows ? 'pwsh.exe' : 'pwsh')) -NoProfile -File $Probe -Root $Root -Store (Join-Path $Root 'Modules/Dumplings.Plugins') -Work $Work -Plugin ($Selected -join ',') 2>&1
    $LASTEXITCODE | Should -Be 0 -Because ($Output | Out-String)
  }

  It 'uses the same paths and worker behavior after relocating a store' {
    $Stage = & (Join-Path $Root 'Utilities/Testing/New-DumplingsPluginStage.ps1') -Plugin $Selected -Destination (Join-Path $Work 'Relocated')
    $Output = & (Join-Path $PSHOME ($IsWindows ? 'pwsh.exe' : 'pwsh')) -NoProfile -File $Probe -Root $Root -Store $Stage.FullName -Work $Work -Plugin ($Selected -join ',') -Staged 2>&1
    $LASTEXITCODE | Should -Be 0 -Because ($Output | Out-String)
  }
}
