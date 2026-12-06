. (Join-Path $PSScriptRoot '..\Support\TestBootstrap.ps1')
. (Join-Path $PSScriptRoot '..\Support\InstallerInfrastructureTestSetup.ps1')

Describe 'Get-InstallerRegistryAssociationInfo' {
  It 'reads literal protocol, ProgID, and OpenWithProgids evidence' {
    $Writes = @(
      [pscustomobject]@{ Root = 'HKCU'; Key = 'Software\Classes\example'; Name = $null; Value = 'Example protocol'; Type = 'REG_SZ' },
      [pscustomobject]@{ Root = 'HKCU'; Key = 'Software\Classes\example'; Name = 'URL Protocol'; Value = ''; Type = 'REG_SZ' },
      [pscustomobject]@{ Root = 'HKCU'; Key = 'Software\Classes\example\shell\open\command'; Name = $null; Value = '"<InstallLocation>\Example.exe" "%1"'; Type = 'REG_SZ' },
      [pscustomobject]@{ Root = 'HKLM'; Key = 'Software\Classes\.example'; Name = $null; Value = 'Example.Document'; Type = 'REG_SZ' },
      [pscustomobject]@{ Root = 'HKLM'; Key = 'Software\Classes\.example\OpenWithProgids'; Name = 'Example.AlternateDocument'; Value = ''; Type = 'REG_NONE' },
      [pscustomobject]@{ Root = 'HKLM'; Key = 'Software\Classes\Example.Document'; Name = $null; Value = 'Example document'; Type = 'REG_SZ' },
      [pscustomobject]@{ Root = 'HKLM'; Key = 'Software\Classes\Example.Document\shell\open\command'; Name = $null; Value = '"<InstallLocation>\Example.exe" "%1"'; Type = 'REG_SZ' },
      [pscustomobject]@{ Root = 'HKLM'; Key = 'Software\Example'; Name = 'URL Protocol'; Value = ''; Type = 'REG_SZ' }
    )

    $Info = Get-InstallerRegistryAssociationInfo -RegistryWrite $Writes

    $Info.Protocols | Should -Be @('example')
    $Info.FileExtensions | Should -Be @('example')
    $Info.ProtocolAssociations[0].Command | Should -Be '"<InstallLocation>\Example.exe" "%1"'
    $Info.FileExtensionAssociations[0].ProgIds | Should -Be @('Example.Document', 'Example.AlternateDocument')
    $Info.FileExtensionAssociations[0].Command | Should -Be '"<InstallLocation>\Example.exe" "%1"'
  }

  It 'requires URL Protocol evidence and ignores dynamic class keys' {
    $Writes = @(
      [pscustomobject]@{ Root = 'HKCR'; Key = 'not-a-protocol'; Name = $null; Value = 'Not a protocol'; Type = 'REG_SZ' },
      [pscustomobject]@{ Root = 'HKLM'; Key = 'Software\Classes\{code:Protocol}'; Name = 'URL Protocol'; Value = ''; Type = 'REG_SZ' },
      [pscustomobject]@{ Root = 0; Key = '.sample'; Name = $null; Value = 'Sample.Document'; Type = 'REG_SZ' }
    )

    $Info = Get-InstallerRegistryAssociationInfo -RegistryWrite $Writes

    $Info.Protocols | Should -BeNullOrEmpty
    $Info.FileExtensions | Should -Be @('sample')
    $Info.Diagnostics.Message | Should -Contain "Ignored non-literal protocol key '{code:Protocol}'."
  }

  It 'accepts a direct extension shell command without a ProgID' {
    $Writes = @(
      [pscustomobject]@{ Root = 'HKCR'; Key = '.wxproj'; Name = $null; Value = ''; Type = 'REG_SZ' },
      [pscustomobject]@{ Root = 'HKCR'; Key = '.wxproj\DefaultIcon'; Name = $null; Value = '<InstallLocation>\DevTools.exe'; Type = 'REG_SZ' },
      [pscustomobject]@{ Root = 'HKCR'; Key = '.wxproj\shell\Open\command'; Name = $null; Value = '"<InstallLocation>\DevTools.exe" "%1"'; Type = 'REG_SZ' }
    )

    $Info = Get-InstallerRegistryAssociationInfo -RegistryWrite $Writes

    $Info.FileExtensions | Should -Be @('wxproj')
    $Info.FileExtensionAssociations[0].ProgIds | Should -BeNullOrEmpty
    $Info.FileExtensionAssociations[0].Command | Should -Be '"<InstallLocation>\DevTools.exe" "%1"'
    $Info.FileExtensionAssociations[0].DefaultIcon | Should -Be '<InstallLocation>\DevTools.exe'
    $Info.Diagnostics | Should -BeNullOrEmpty
  }

  It 'warns when an extension has neither a ProgID nor a direct command' {
    $Info = Get-InstallerRegistryAssociationInfo -RegistryWrite @(
      [pscustomobject]@{ Root = 'HKCR'; Key = '.incomplete'; Name = $null; Value = ''; Type = 'REG_SZ' }
    )

    $Info.Diagnostics.Message | Should -Contain "File extension '.incomplete' has neither a literal ProgID nor a direct open command."
  }

  It 'keeps the first protocol declaration but reads the last case-insensitive default for each root' {
    $Writes = @(
      [pscustomobject]@{ Id = 'first-url'; Root = 'HKCU'; Key = 'Software\Classes\sample'; Name = 'URL Protocol'; Value = '' },
      [pscustomobject]@{ Id = 'old-command'; Root = 'HKCU'; Key = 'Software\Classes\sample\shell\open\command'; Name = '@'; Value = 'old.exe' },
      [pscustomobject]@{ Id = 'duplicate-url'; Root = 'HKCU'; Key = 'Software\Classes\SAMPLE'; Name = 'url protocol'; Value = '' },
      [pscustomobject]@{ Id = 'new-command'; Root = 'HKEY_CURRENT_USER'; Key = 'Software\Classes\SAMPLE\SHELL\OPEN\COMMAND'; Name = '(Default)'; Value = 'user.exe' },
      [pscustomobject]@{ Id = 'named-value'; Root = 'HKCU'; Key = 'Software\Classes\sample\shell\open\command'; Name = 'Named'; Value = 'not-a-default.exe' },
      [pscustomobject]@{ Id = 'machine-url'; Root = 'HKLM'; Key = 'Software\Classes\sample'; Name = 'URL Protocol'; Value = '' },
      [pscustomobject]@{ Id = 'machine-command'; Root = 'HKLM'; Key = 'Software\Classes\sample\shell\open\command'; Name = '*'; Value = 'machine.exe' }
    )

    $Info = Get-InstallerRegistryAssociationInfo -RegistryWrite $Writes

    $Info.Protocols | Should -HaveCount 1
    ($Info.ProtocolAssociations.Evidence.Id -join ',') | Should -BeExactly 'first-url,machine-url'
    ($Info.ProtocolAssociations.Command -join ',') | Should -BeExactly 'user.exe,machine.exe'
    ($Info.RegistryWrites.Id -join ',') | Should -BeExactly ($Writes.Id -join ',')
  }

  It 'keeps competing ProgIDs and roots as ordered evidence even when the last default is <Case>' -ForEach @(
    @{ Case = 'null'; FinalValue = $null }
    @{ Case = 'blank'; FinalValue = '  ' }
  ) {
    $Alternate = [pscustomobject]@{ Id = 'alternate'; Root = 'HKCU'; Key = 'Software\Classes\.mix\OpenWithProgids'; Name = 'User.Alternate'; Value = '' }
    $Writes = @(
      [pscustomobject]@{ Id = 'old-default'; Root = 'HKCU'; Key = 'Software\Classes\.mix'; Name = ''; Value = 'User.Stale' },
      $Alternate,
      [pscustomobject]@{ Id = 'candidate'; Root = 'HKCU'; Key = 'Software\Classes\.MIX\OPENWITHPROGIDS'; Name = 'User.Candidate'; Value = '' },
      $Alternate,
      [pscustomobject]@{ Id = 'empty-default'; Root = 'HKCU'; Key = 'Software\Classes\.MIX'; Name = $null; Value = $FinalValue },
      [pscustomobject]@{ Id = 'user-command'; Root = 'HKCU'; Key = 'Software\Classes\user.alternate\shell\open\command'; Name = $null; Value = 'alternate.exe' },
      [pscustomobject]@{ Id = 'machine-default'; Root = 'HKLM'; Key = 'Software\Classes\.mix'; Name = $null; Value = 'Machine.Document' }
    )

    $Info = Get-InstallerRegistryAssociationInfo -RegistryWrite $Writes
    $User = $Info.FileExtensionAssociations[0]
    $Machine = $Info.FileExtensionAssociations[1]

    $Info.FileExtensions | Should -HaveCount 1
    $User.Root | Should -BeExactly 'HKCU'
    $User.DefaultProgId | Should -BeNullOrEmpty
    ($User.ProgIds -join ',') | Should -BeExactly 'User.Alternate,User.Candidate'
    $User.Command | Should -BeExactly 'alternate.exe'
    ($User.Evidence.Id -join ',') | Should -BeExactly 'old-default,alternate,candidate,alternate,empty-default'
    $Machine.Root | Should -BeExactly 'HKLM'
    $Machine.DefaultProgId | Should -BeExactly 'Machine.Document'
    ($Info.RegistryWrites.Id -join ',') | Should -BeExactly ($Writes.Id -join ',')
  }
}
