# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

Describe 'Borrowed task service bindings' -Tag Unit, Offline {
  BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../../Plugins/Task.Base/Task.Base.psm1') -Force
  }
  BeforeEach {
    $Directory = New-Item (Join-Path $TestDrive ([guid]::NewGuid())) -ItemType Directory
    Set-Content -LiteralPath (Join-Path $Directory 'Script.ps1') -Value 'param($Context)'
    $Properties = @{ Name = 'Example.Package'; Path = $Directory.FullName; Config = @{} }
  }

  It 'copies the binding map without copying or taking ownership of providers' {
    $Provider = [pscustomobject]@{ Name = 'publication' }
    $Properties.Services = @{ publish = @($Provider) }
    $Task = New-DumplingsTaskContextData -Properties $Properties
    [object]::ReferenceEquals($Task.Services['publish'][0], $Provider) | Should -BeTrue
    $Properties.Services['other'] = 'later'
    $Task.Services.ContainsKey('other') | Should -BeFalse
    { $Task.Services['other'] = 'not allowed' } | Should -Throw
  }

  It 'keeps an explicitly empty publication binding distinct from no binding' {
    $Unbound = New-DumplingsTaskContextData -Properties $Properties
    $Unbound.Services.ContainsKey('publish') | Should -BeFalse
    $Properties.Services = @{ publish = @() }
    $Bound = New-DumplingsTaskContextData -Properties $Properties
    $Bound.Services.ContainsKey('publish') | Should -BeTrue
    $Bound.Services['publish'].Count | Should -Be 0
  }

  It 'rejects a non-map injection contract' {
    $Properties.Services = 'not a binding map'
    { New-DumplingsTaskContextData -Properties $Properties } | Should -Throw '*Services must be a dictionary*'
  }
}
