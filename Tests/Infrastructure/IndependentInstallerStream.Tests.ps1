#Requires -Version 7.4
# SPDX-License-Identifier: MIT

Describe 'Borrowed streams in independent parser runspaces' -Tag Unit {
  BeforeAll {
    . (Join-Path $PSScriptRoot '../../Plugins/Installer.Toolkit/Invoke-IndependentInstallerCommand.ps1')
    $Library = Join-Path $TestDrive 'Libraries'
    $null = New-Item -ItemType Directory (Join-Path $Library 'Installers')
    @'
function Get-StreamFixture {
  [CmdletBinding()]
  param([IO.Stream]$Stream, [switch]$Fail)
  $Stream.Position = 0
  $Byte = $Stream.ReadByte()
  if ($Fail) { throw 'Controlled stream failure.' }
  [pscustomobject]@{ Byte = $Byte; Identity = [Runtime.CompilerServices.RuntimeHelpers]::GetHashCode($Stream) }
}
'@ | Set-Content (Join-Path $Library 'Installers/StreamFixture.psm1')
  }
  BeforeEach { $Source = [IO.MemoryStream]::new([byte[]]@(10, 20, 30), $false); $Source.Position = 2 }
  AfterEach { $Source.Dispose() }

  It 'passes the same object and restores its position after successful inspection' {
    $Result = Invoke-IndependentInstallerCommand -LibraryRoot $Library -ModuleName StreamFixture -Command Get-StreamFixture -Stream $Source -ImportPath @()
    $Result.Byte | Should -Be 10
    $Result.Identity | Should -Be ([Runtime.CompilerServices.RuntimeHelpers]::GetHashCode($Source))
    $Source.Position | Should -Be 2
    $Source.CanRead | Should -BeTrue
  }
  It 'restores position after a private-runspace parser error' {
    { Invoke-IndependentInstallerCommand -LibraryRoot $Library -ModuleName StreamFixture -Command Get-StreamFixture -Stream $Source -Options @{ Fail = $true } -ImportPath @() } | Should -Throw '*Controlled stream failure*'
    $Source.Position | Should -Be 2
    $Source.CanRead | Should -BeTrue
  }
  It 'rejects replacing the stream through parser options' {
    { Invoke-IndependentInstallerCommand -LibraryRoot $Library -ModuleName StreamFixture -Command Get-StreamFixture -Stream $Source -Options @{ Stream = $Source } -ImportPath @() } | Should -Throw '*not inside Options*'
  }
}
