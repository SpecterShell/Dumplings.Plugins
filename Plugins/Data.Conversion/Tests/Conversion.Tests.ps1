# SPDX-License-Identifier: Apache-2.0

BeforeAll {
  $OwnerRoot = Join-Path $PSScriptRoot '..'
  $Descriptor = Import-PowerShellDataFile -LiteralPath (Join-Path $OwnerRoot 'Plugin.psd1')
  $Module = Import-Module (Join-Path $OwnerRoot $Descriptor.Modules[0]) -PassThru -ErrorAction Stop
}

Describe 'Data.Conversion standalone module' -Tag Unit {
  It 'declares a dependency-free module with no bootstrap' {
    @($Descriptor.Keys | Sort-Object) | Should -Be @('Dependencies', 'Description', 'Id', 'License', 'Modules', 'PowerShellVersion', 'Version')
    $Descriptor.Id | Should -BeExactly 'Data.Conversion'
    $Descriptor.Dependencies | Should -HaveCount 0
    $Descriptor.Modules | Should -Be @('Data.Conversion.psm1')
    Test-Path -LiteralPath (Join-Path $OwnerRoot 'Initialize.ps1') | Should -BeFalse
  }

  It 'exports the same six commands under the owning module name' {
    $Module.Name | Should -BeExactly 'Data.Conversion'
    @($Module.ExportedCommands.Keys | Sort-Object) | Should -Be @(
      'ConvertFrom-PropertyList', 'ConvertFrom-UnixTimeMilliseconds', 'ConvertFrom-UnixTimeSeconds',
      'ConvertTo-UtcDateTime', 'Copy-Object', 'Test-ObjectValueEqual'
    )
    $Help = Get-Help 'Data.Conversion\Copy-Object' -Full -ErrorAction Stop
    ($Help.parameters.parameter | Where-Object Name -EQ 'Depth').description.Text | Should -Not -BeNullOrEmpty
  }

  It 'converts epoch timestamps and property lists without loading the runner' {
    $Epoch = [DateTime]::UnixEpoch
    $Seconds = 1 | Data.Conversion\ConvertFrom-UnixTimeSeconds
    $Seconds | Should -Be $Epoch.AddSeconds(1)
    $Seconds.Kind | Should -Be ([DateTimeKind]::Utc)
    1 | Data.Conversion\ConvertFrom-UnixTimeMilliseconds | Should -Be $Epoch.AddMilliseconds(1)
    ([xml]'<plist><dict><key>Count</key><integer>42</integer></dict></plist>' | Data.Conversion\ConvertFrom-PropertyList)['Count'] | Should -Be 42
  }
}

Describe 'Lossless data operations' -Tag Unit {
  It 'preserves nested empty collections, nulls, dates and scriptblocks without mutating the caller' {
    $Block = { 'value' }
    $Original = [ordered]@{ Date = [datetime]'2026-01-02'; Query = $Block; Null = $null; Empty = @(); Nested = @(@(), [ordered]@{ Name = 'Before' }) }
    $Copy = Copy-Object $Original
    $Copy.Keys | Should -Be @('Date', 'Query', 'Null', 'Empty', 'Nested')
    $Copy.Date | Should -BeOfType datetime
    [object]::ReferenceEquals($Copy.Query, $Block) | Should -BeTrue
    $Copy.Contains('Null') | Should -BeTrue
    $Copy.Empty.Count | Should -Be 0
    $Copy.Nested.Count | Should -Be 2
    $Copy.Nested[0].Count | Should -Be 0
    $Copy.Nested[1].Name = 'After'
    $Original.Nested[1].Name | Should -Be 'Before'
  }

  It 'preserves a case-sensitive hashtable and rejects cycles at the depth bound' {
    $Source = [hashtable]::new([StringComparer]::Ordinal)
    $Source['a'] = 1; $Source['A'] = 2
    $Copy = Copy-Object $Source
    $Copy['a'] | Should -Be 1
    $Copy['A'] | Should -Be 2
    $Source['Cycle'] = $Source
    { Copy-Object $Source -Depth 5 } | Should -Throw '*depth limit*'
  }

  It 'does not mistake PSObject-wrapped scalar arguments for property records' {
    $Wrapped = [psobject]'arm'
    Copy-Object $Wrapped | Should -BeExactly 'arm'
    $Copy = Copy-Object ([pscustomobject]@{ Value = $Wrapped })
    $Copy.Value | Should -BeExactly 'arm'
  }

  It 'preserves distinct case-sensitive ordered keys instead of overwriting data' {
    $Source = [Collections.Specialized.OrderedDictionary]::new()
    $Source.Add('Name', 1)
    $Source.Add('name', 2)
    $Copy = Copy-Object $Source
    $Copy.Keys | Should -Be @('Name', 'name')
    $Copy['Name'] | Should -Be 1
    $Copy['name'] | Should -Be 2
  }

  It 'distinguishes casing, missing properties, nulls and ordered arrays' {
    Test-ObjectValueEqual @{ Value = @('a', 'b') } @{ Value = @('a', 'b') } | Should -BeTrue
    Test-ObjectValueEqual @{ Value = @('a', 'b') } @{ Value = @('b', 'a') } | Should -BeFalse
    Test-ObjectValueEqual @{ Value = 'a' } @{ Value = 'A' } | Should -BeFalse
    Test-ObjectValueEqual @{ Value = $null } @{} | Should -BeFalse
    Test-ObjectValueEqual @{ Value = @() } @{ Value = $null } | Should -BeFalse
    Test-ObjectValueEqual @{ Value = 1 } @{ value = 1 } | Should -BeFalse
  }
}
