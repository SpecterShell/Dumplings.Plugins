#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

Describe 'Burn UX cabinet ownership' -Tag WindowsOnly -Skip:(-not $IsWindows) {
  BeforeAll {
    . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
    . (Join-Path $PSScriptRoot '../Support/Import-TestPluginSelection.ps1') -Plugin Installer.Burn
    Import-CabinetDependency
  }

  It 'handles a <Mode> cabinet when <Case>' -ForEach @(
    foreach ($Mode in 'path-owned', 'borrowed') {
      @{ Mode = $Mode; Case = 'the XML is valid'; Xml = '<ApplicationData />'; ErrorPattern = $null; EntryMissing = $false }
      @{ Mode = $Mode; Case = 'the XML is malformed'; Xml = '<ApplicationData>'; ErrorPattern = '*ApplicationData*'; EntryMissing = $false }
      @{ Mode = $Mode; Case = 'the manifest payload is missing'; Xml = $null; ErrorPattern = '*UX payload not found*'; EntryMissing = $false }
      @{ Mode = $Mode; Case = 'the cabinet entry cannot be opened'; Xml = $null; ErrorPattern = '*CAB entry not found*'; EntryMissing = $true }
    }
  ) {
    $FixtureStub = Join-Path $TestDrive 'stub[1].cab'
    [IO.File]::WriteAllText($FixtureStub, $Xml)
    $Reader = $null
    $Arguments = if ($Mode -ceq 'path-owned') { @{ Path = 'bundle.exe' } } else { @{ StubPath = $FixtureStub } }
    try {
      Mock Get-BurnStub -ModuleName Burn { $FixtureStub }
      if ($null -ne $Xml) {
        # Deny delete-sharing so Windows requires the reader to close before cabinet removal.
        $Reader = [IO.StreamReader]::new([IO.File]::Open($FixtureStub, 'Open', 'Read', 'None'))
        $MockPayload = [pscustomobject]@{ Reader = $Reader }
        Add-Member -InputObject $MockPayload -MemberType ScriptMethod -Name OpenText -Value { $this.Reader }
        Mock Get-BurnUXPayload -ModuleName Burn { $MockPayload }
      } elseif ($EntryMissing) {
        $MockPayload = [pscustomobject]@{}
        Add-Member -InputObject $MockPayload -MemberType ScriptMethod -Name OpenText -Value { throw [IO.FileNotFoundException]::new('CAB entry not found') }
        Mock Get-BurnUXPayload -ModuleName Burn { $MockPayload }
      } else {
        Mock Get-BurnUXPayload -ModuleName Burn { throw 'UX payload not found' }
      }

      if ($ErrorPattern) {
        { Get-BurnBootstrapperApplicationData @Arguments } | Should -Throw $ErrorPattern
      } else {
        $Result = Get-BurnBootstrapperApplicationData @Arguments
        $Result.DocumentElement.Name | Should -BeExactly 'ApplicationData'
      }

      Should -Invoke Get-BurnUXPayload -ModuleName Burn -Exactly -Times 1 -ParameterFilter {
        $StubPath -ceq $FixtureStub -and !$Path -and $Name -ceq 'BootstrapperApplicationData.xml'
      }
      $Calls = $Mode -ceq 'path-owned' ? 1 : 0
      Should -Invoke Get-BurnStub -ModuleName Burn -Exactly -Times $Calls
      if ($Reader) { { $Reader.Peek() } | Should -Throw }
      (Test-Path -LiteralPath $FixtureStub -PathType Leaf) | Should -Be ($Calls -eq 0)
    } finally { if ($Reader) { $Reader.Dispose() } }
  }

  It 'keeps the public payload cabinet live until the caller removes it' {
    $PayloadRoot = (New-Item -Path (Join-Path $TestDrive 'ux-source') -ItemType Directory).FullName
    [IO.File]::WriteAllText((Join-Path $PayloadRoot '0'), '<BurnManifest xmlns="urn:burn"><UX><Payload FilePath="BootstrapperApplicationData.xml" SourcePath="u0" /></UX></BurnManifest>')
    [IO.File]::WriteAllText((Join-Path $PayloadRoot 'u0'), '<ApplicationData />')
    $FixtureStub = Join-Path $TestDrive 'public-payload.cab'
    [Microsoft.Deployment.Compression.Cab.CabInfo]::new($FixtureStub).Pack($PayloadRoot)
    Mock Get-BurnStub -ModuleName Burn { $FixtureStub }

    $Payload = Get-BurnUXPayload -Path 'bundle.exe' -Name 'BootstrapperApplicationData.xml'
    $Payload | Should -BeOfType ([Microsoft.Deployment.Compression.Cab.CabFileInfo])
    $Payload.Cabinet.FullName | Should -BeExactly $FixtureStub
    $Payload.RealName | Should -BeExactly 'BootstrapperApplicationData.xml'
    $Reader = $Payload.OpenText()
    try { $Reader.ReadToEnd() | Should -BeExactly '<ApplicationData />' }
    finally { $Reader.Dispose() }
    $FixtureStub | Should -Exist
    Remove-Item -LiteralPath $Payload.Cabinet.FullName
    $FixtureStub | Should -Not -Exist
  }
}
