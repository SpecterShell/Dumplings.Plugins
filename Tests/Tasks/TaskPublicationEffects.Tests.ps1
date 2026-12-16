# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

Describe 'Task publication service selection' -Tag Unit, Offline {
  BeforeAll {
    . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin Task.Package
    Import-Module (Join-Path $PSScriptRoot '../../Plugins/WinGet.Publication/WinGet.Publication.psm1') -ErrorAction Stop
    Import-Module (Join-Path $PSScriptRoot '../../Plugins/WinGet.Publication/WinGet.Publication.psm1') -Force
    function global:Write-Log { param($Object, $Level) }
  }
  BeforeEach {
    $Global:DumplingsPreference = @{ EnableSubmit = $true; Dry = $true }
    $Task = [pscustomobject]@{
      Name = 'Example.Service'; Path = $TestDrive; Config = @{ WinGetIdentifier = 'Example.Service' }
      CurrentState = @{ Version = '1.0'; Installer = @(); Locale = @() }; LastState = @{}; InstallerFiles = @{}
      InstallerFileEvidence = @{}; Logs = [Collections.Generic.List[string]]::new(); MessageEnabled = $false
      Services = @{ publish = @() }; PublicationResults = [Collections.Generic.List[object]]::new()
    }
    Mock Save-WinGetPublicationReceipt -ModuleName WinGet.Publication {}
    Mock Invoke-WinGetManifestPublication -ModuleName WinGet.Publication { @{ Status = 'Planned'; TargetId = $Publication.Id } }
  }

  It 'disables submission for an explicit empty publication binding' {
    Submit-DumplingsTaskManifest -Context $Task
    Should -Invoke Invoke-WinGetManifestPublication -ModuleName WinGet.Publication -Exactly 0
  }

  It 'publishes each target and records its detached result without legacy claims' {
    $Task.Services.publish = @([pscustomobject]@{ Id = 'official'; ManifestPath = 'manifests' }, [pscustomobject]@{ Id = 'internal'; ManifestPath = 'manifests' })
    Submit-DumplingsTaskManifest -Context $Task
    $Task.PublicationResults.Count | Should -Be 2
    Should -Invoke Invoke-WinGetManifestPublication -ModuleName WinGet.Publication -Exactly 2 -ParameterFilter { $Dry }
    Should -Invoke Save-WinGetPublicationReceipt -ModuleName WinGet.Publication -Exactly 2
  }

  It 'preserves explicit candidate state and borrowed services without mutating the ambient state' {
    $Task.Services.publish = @([pscustomobject]@{ Id = 'official'; ManifestPath = 'manifests' })
    $Candidate = @{ Version = '2.0'; Installer = @(); Locale = @() }
    Submit-DumplingsTaskManifest -Context $Task -CurrentState $Candidate
    Should -Invoke Invoke-WinGetManifestPublication -ModuleName WinGet.Publication -Exactly 1 -ParameterFilter {
      $Task.CurrentState.Version -ceq '2.0' -and $Task.Services.publish[0].Id -ceq 'official'
    }
    $Task.CurrentState.Version | Should -BeExactly '1.0'
  }

  It 'attempts remaining targets and retains successful receipts after one target fails' {
    $Task.Services.publish = @([pscustomobject]@{ Id = 'broken'; ManifestPath = 'manifests' }, [pscustomobject]@{ Id = 'working'; ManifestPath = 'manifests' })
    Mock Invoke-WinGetManifestPublication -ModuleName WinGet.Publication {
      if ($Publication.Id -ceq 'broken') { throw 'fixture failure' }
      @{ Status = 'Planned'; TargetId = $Publication.Id }
    }
    { Submit-DumplingsTaskManifest -Context $Task } | Should -Throw '*successful target receipts were retained*'
    $Task.PublicationResults.Count | Should -Be 2
    @($Task.PublicationResults | Where-Object { $_.Status -ceq 'Planned' }).Count | Should -Be 1
    @($Task.PublicationResults | Where-Object { $_.Status -ceq 'Failed' }).Count | Should -Be 1
    Should -Invoke Save-WinGetPublicationReceipt -ModuleName WinGet.Publication -Exactly 1
  }
}
