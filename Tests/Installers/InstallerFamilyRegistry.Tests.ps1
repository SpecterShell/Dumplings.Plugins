Describe 'Installer family registry' -Tag Unit {
  BeforeAll {
    . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
    Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins/Installer.Toolkit/Libraries/Infrastructure/FileSystem.psm1')
    Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins/Installer.Toolkit/Libraries/Infrastructure/InstallerFamilyRegistry.psm1')
  }

  BeforeEach {
    $plugin = @{
      Id = 'test-family'; Aliases = @('LegacyName')
      Probe      = { param($Path, $Options) @{ Applicability = 'match'; Role = 'outer'; Context = $Path } }
      Operations = @{ Inspect = { param($Path, $Options, $Probe) $Probe.Context } }
    }
  }

  It 'invokes aliases case-insensitively and passes a resolved literal filesystem path' {
    $registry = New-InstallerFamilyRegistry -Plugin $plugin
    $path = (New-Item -Path (Join-Path $TestDrive 'example[1].exe') -ItemType File).FullName
    Push-Location $TestDrive
    try { $result = Invoke-InstallerFamilyOperation './example[1].exe' -Family legacyname -Registry $registry } finally { Pop-Location }
    $result.Family | Should -BeExactly 'test-family'
    $result.Result | Should -BeExactly $path
  }

  It 'rejects collisions between aliases and canonical names' {
    $other = @{ Id = 'legacyNAME'; Probe = {}; Operations = @{} }
    { New-InstallerFamilyRegistry -Plugin $plugin, $other } | Should -Throw '*duplicate*'
  }

  It 'does not route an unknown family to a different engine' {
    $registry = New-InstallerFamilyRegistry -Plugin $plugin
    { Invoke-InstallerFamilyOperation $PSCommandPath -Family unregistered -Registry $registry } | Should -Throw '*Unknown installer family*'
  }

  It 'does not classify a broken probe as a mismatching installer' {
    $plugin.Probe = { throw 'Read failed.' }
    $registry = New-InstallerFamilyRegistry -Plugin $plugin
    { Invoke-InstallerFamilyOperation $PSCommandPath -Registry $registry } | Should -Throw '*Read failed*'
  }

  It 'retains a confirmed family when metadata decoding fails' {
    $plugin.Operations.Inspect = { throw 'Cannot decode this generation.' }
    $result = Invoke-InstallerFamilyOperation $PSCommandPath -Registry (New-InstallerFamilyRegistry -Plugin $plugin)
    $result.Family | Should -BeExactly 'test-family'
    $result.Applicability | Should -BeExactly 'match'
    $result.DiagnosticKind | Should -BeExactly 'Incomplete'
    $result.DiagnosticMessage | Should -BeExactly 'Cannot decode this generation.'
    $result.Result | Should -BeNullOrEmpty
  }

  It 'does not extract a confirmed but unsupported generation' {
    $plugin.Probe = { @{ Applicability = 'match'; Role = 'outer'; Unsupported = $true; Context = @{ IsSupported = $false } } }
    $plugin.Operations.Expand = { throw 'Extractor must not run.' }
    $registry = New-InstallerFamilyRegistry -Plugin $plugin
    $inspection = Invoke-InstallerFamilyOperation $PSCommandPath -Registry $registry
    $inspection.Result.IsSupported | Should -BeFalse
    $expansion = Invoke-InstallerFamilyOperation $PSCommandPath -Registry $registry -Operation Expand
    $expansion.Family | Should -BeExactly $plugin.Id
    $expansion.Applicability | Should -BeExactly 'match'
    $expansion.DiagnosticKind | Should -BeExactly 'Unsupported'
    $expansion.Result | Should -BeNullOrEmpty
  }
}
