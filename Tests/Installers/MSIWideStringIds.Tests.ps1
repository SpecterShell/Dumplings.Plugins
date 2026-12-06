#Requires -Version 7.4
# SPDX-License-Identifier: MIT

param ([string]$EvidencePath)

Describe 'Native Windows Installer databases with 24-bit string IDs' -Skip:(-not $IsWindows) -Tag Offline {
  BeforeAll {
    . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
    . (Join-Path $PSScriptRoot '../Support/MsiTableDataFixture.ps1')
    . (Join-Path $PSScriptRoot '../Support/MsiWideStringFixture.ps1')
    $PluginRoot = Join-Path $Script:DumplingsPluginRoot 'Plugins'
    $MsiRoot = Join-Path $PluginRoot 'Installer.MSI'
    $MsiLibraries = Join-Path $MsiRoot 'Libraries/Installers'
    $null = [Reflection.Assembly]::LoadFrom((Join-Path $MsiRoot 'Assets/Assemblies/Microsoft.Deployment.WindowsInstaller.dll'))
    Import-Module (Join-Path $MsiLibraries 'MSIPartial.psm1') -ErrorAction Stop
    Initialize-TestMsiTableDataGuard

    $FixturePath = Join-Path $TestDrive 'wide-string-ids.msi'
    $Clock = [Diagnostics.Stopwatch]::StartNew()
    $Build = New-TestMsiWideStringDatabase -Path $FixturePath
    $Clock.Stop()
    $Proof = Get-TestMsiWideStringReferences $FixturePath
    $Bytes = [IO.File]::ReadAllBytes($FixturePath)
    $Offset = 37
    $Length = $Bytes.Length
    $Wrapped = [byte[]]::new($Offset + $Length + 35)
    [Array]::Fill[byte]($Wrapped, 0xA5)
    $Bytes.CopyTo($Wrapped, $Offset)
    $Report = [ordered]@{ Build = $Build; BuildMilliseconds = $Clock.Elapsed.TotalMilliseconds; FixtureSHA256 = (Get-FileHash $FixturePath).Hash; Raw = $Proof }

    function Read-NativeRows ($Database, [string]$Table, [bool[]]$StringColumns) {
      $View = $Database.OpenView(('SELECT * FROM `{0}`' -f $Table))
      try {
        $View.Execute()
        while ($Record = $View.Fetch()) {
          try {
            $Row = [object[]]::new($StringColumns.Length)
            for ($i = 0; $i -lt $Row.Length; $i++) {
              $Field = $i + 1
              if ($Record.IsNull($Field)) { continue }
              $Row[$i] = if ($StringColumns[$i]) { $Record.GetString($Field) } else { $Record.GetInteger($Field) }
            }
            , $Row
          } finally { $Record.Dispose() }
        }
      } finally { $View.Dispose() }
    }
  }

  It 'proves genuinely high native IDs in Property keys and values and mixed high, low, and null row references' {
    $Proof.ReferenceBytes | Should -Be 3
    $Proof.PoolSlots | Should -BeGreaterThan 65535
    foreach ($Field in 'ProductCode', 'UpgradeCode') {
      $Entry = $Proof.Properties | Where-Object Key -CEQ $Field
      $Entry.KeyId | Should -BeGreaterThan 65535
      $Entry.ValueId | Should -BeGreaterThan 65535
      $Entry.Value | Should -BeExactly $Build.Properties[$Field]
    }
    $Proof.ProbeLabels[0].Id | Should -BeGreaterThan 65535
    $Proof.ProbeLabels[0].Value | Should -BeExactly 'Wide unique probe'
    $Proof.ProbeLabels[1].Id | Should -Be 0
    $Proof.ProbeLabels[2].Id | Should -BeGreaterThan 0
    $Proof.ProbeLabels[2].Id | Should -BeLessThan 65536
    $Proof.ProbeLabels[2].Value | Should -BeExactly 'A1'
  }

  It 'matches all requested typed rows and sparse Property evidence in a guarded member' {
    $Db = [Microsoft.Deployment.WindowsInstaller.Database]::new($FixturePath, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
    $Stream = [Dumplings.Tests.MsiTableDataReadGuard]::new($Wrapped, $Offset, $Offset + $Length)
    try {
      $Expected = @{
        Property     = @(Read-NativeRows $Db Property @($true, $true))
        ZStringProbe = @(Read-NativeRows $Db ZStringProbe @($false, $true, $false))
      }
      $Stream.Position = 9
      $Data = Get-MsiTableData -Stream $Stream -Offset $Offset -Length $Length -Table Property, ZStringProbe -MaximumReadBytes 512KB
      $Data.Status | Should -BeExactly 'Complete' -Because $Data.Diagnostic
      $Data.Tables.Name | Should -BeExactly @('Property', 'ZStringProbe')
      foreach ($Table in $Data.Tables) {
        $Sorted = @($Table.Rows | Sort-Object { $_[0] })
        $Oracle = @($Expected[$Table.Name] | Sort-Object { $_[0] })
        (ConvertTo-Json -InputObject $Sorted -Compress) | Should -BeExactly (ConvertTo-Json -InputObject $Oracle -Compress)
        for ($i = 0; $i -lt $Sorted.Count; $i++) {
          for ($j = 0; $j -lt $Sorted[$i].Length; $j++) {
            if ($null -ne $Oracle[$i][$j]) { $Sorted[$i][$j] | Should -BeOfType ($Oracle[$i][$j].GetType()) }
          }
        }
      }
      $Stream.Position | Should -Be 9
      $Data.BytesRead | Should -Be $Stream.BytesRead
      $Partial = Get-MsiPartialInfo -Stream $Stream -Offset $Offset -Length $Length -MaximumReadBytes 512KB -IncludeSummaryInformation
      $Partial.Status | Should -BeExactly 'Complete' -Because $Partial.Diagnostic
      $OracleProperties = @{}
      foreach ($Row in $Expected.Property) { $OracleProperties[$Row[0]] = $Row[1] }
      foreach ($Field in 'ProductCode', 'UpgradeCode', 'ProductName', 'ProductVersion', 'Manufacturer', 'ProductLanguage', 'AllUsers') {
        [string]$Partial.Metadata.$Field | Should -BeExactly $OracleProperties[$Field]
      }
      $Partial.SummaryInformation.Template | Should -BeExactly 'x64;1033'
      $Partial.BytesRead | Should -Be ($Stream.BytesRead - $Data.BytesRead)
      $Stream.Position | Should -Be 9
      $Stream.CanRead | Should -BeTrue
      $Report.Rows = $Expected
      $Report.TableBytesRead = $Data.BytesRead
      $Report.PropertyBytesRead = $Partial.BytesRead
    } finally { $Stream.Dispose(); $Db.Dispose() }
  }

  It 'fails atomically on a small read budget and a truncated member, without reading outside either bound' {
    $Bounds = [Collections.Generic.List[object]]::new()
    foreach ($Case in @(
        @{ Length = $Length; Budget = 128KB; Reason = 'LimitExceeded' },
        @{ Length = 512; Budget = 512KB; Reason = 'Malformed' }
      )) {
      foreach ($Command in 'Get-MsiTableData', 'Get-MsiPartialInfo') {
        $Stream = [Dumplings.Tests.MsiTableDataReadGuard]::new($Wrapped, $Offset, $Offset + $Case.Length)
        try {
          $Stream.Position = 13
          $Options = @{ Stream = $Stream; Offset = $Offset; Length = $Case.Length; MaximumReadBytes = $Case.Budget }
          if ($Command -eq 'Get-MsiTableData') { $Options.Table = @('Property', 'ZStringProbe') }
          $Result = & $Command @Options
          $Result.Status | Should -BeExactly 'Incomplete'
          $Result.Reason | Should -BeExactly $Case.Reason -Because $Result.Diagnostic
          if ($Command -eq 'Get-MsiTableData') { $Result.Tables | Should -BeNullOrEmpty }
          else { $Result.Metadata | Should -BeNullOrEmpty }
          $Result.BytesRead | Should -Be $Stream.BytesRead
          $Result.BytesRead | Should -BeLessOrEqual $Case.Budget
          $Stream.Position | Should -Be 13
          $Stream.CanRead | Should -BeTrue
          $Bounds.Add([ordered]@{
              Command = $Command; MemberLength = $Case.Length; Budget = $Case.Budget
              Reason = $Result.Reason; BytesRead = $Result.BytesRead; RestoredPosition = $Stream.Position
            })
        } finally { $Stream.Dispose() }
      }
    }
    $Report.Bounds = $Bounds.ToArray()
  }

  It 'matches full static native inspection for the base MSI' {
    Import-Module (Join-Path $MsiLibraries 'MSIManaged.psm1') -ErrorAction Stop
    Import-Module (Join-Path $PluginRoot 'Installer.Toolkit/Libraries/Infrastructure/Runtime.psm1') -ErrorAction Stop
    Import-Module (Join-Path $MsiLibraries 'MSI.psm1') -ErrorAction Stop
    $Managed = Get-MsiManagedInstallerInfo -Path $FixturePath
    $Native = Get-MsiInstallerInfo -Path $FixturePath
    $Managed.ProductCode | Should -BeExactly $Build.Properties.ProductCode
    $Managed.UpgradeCode | Should -BeExactly $Build.Properties.UpgradeCode
    (ConvertTo-Json -InputObject $Managed -Depth 30 -Compress) | Should -BeExactly (ConvertTo-Json -InputObject $Native -Depth 30 -Compress)
    $Report.FullInspectionMatches = $true
    $Report.FullInspection = $Managed
  }

  AfterAll {
    if ($EvidencePath -and $Report) { $Report | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $EvidencePath }
  }
}
