#Requires -Version 7.6
# SPDX-License-Identifier: MIT

BeforeAll {
  . (Join-Path $PSScriptRoot '../Support/TestBootstrap.ps1')
  . (Join-Path $PSScriptRoot '../Support/MsiTableDataFixture.ps1')
  $Plugins = Join-Path $Script:DumplingsPluginRoot 'Plugins'
  $MsiModule = Join-Path $Plugins 'Installer.MSI/Libraries/Installers'
  Import-Module (Join-Path $MsiModule 'MSIPartial.psm1') -ErrorAction Stop
  Initialize-TestMsiTableDataGuard

  $RowSets = @(
    'DirectoryRows', 'ComponentRows', 'CustomActionRows', 'SequenceRows', 'LaunchConditionRows',
    'RegistryRows', 'ExtensionRows', 'ProgIdRows', 'VerbRows', 'MimeRows',
    'InstallShieldPrerequisiteRows', 'InstallShieldFeaturePrerequisiteRows'
  )
  $SummaryFields = @('Template', 'CreatingApp', 'Comments', 'WordCount')
  $RequestedTables = @(
    'Property', 'Directory', 'Component', 'Binary', 'CustomAction', 'InstallExecuteSequence',
    'InstallUISequence', 'AdminExecuteSequence', 'AdminUISequence', 'AdvtExecuteSequence',
    'LaunchCondition', 'Registry', 'Extension', 'ProgId', 'Verb', 'MIME',
    'ISSetupPrerequisites', 'ISFeatureSetupPrerequisites'
  )

  function New-TestMsiSnapshotSummary {
    $Bytes = [byte[]]::new(256)
    Set-TestMsiTableDataUInt $Bytes 0 0xfffe 2
    Set-TestMsiTableDataUInt $Bytes 24 1 4
    ([guid]'f29f85e0-4ff9-1068-ab91-08002b27b3d9').ToByteArray().CopyTo($Bytes, 28)
    $Section = 48
    Set-TestMsiTableDataUInt $Bytes 44 $Section 4
    $Fields = [ordered]@{ '1' = 1252; '6' = 'Fixture comment'; '7' = 'Intel;1033'; '15' = 2; '18' = 'Fixture builder' }
    Set-TestMsiTableDataUInt $Bytes ($Section + 4) $Fields.Count 4
    $Index = $Section + 8
    $At = $Index + 8 * $Fields.Count
    foreach ($Field in $Fields.GetEnumerator()) {
      Set-TestMsiTableDataUInt $Bytes $Index ([uint32]$Field.Key) 4
      Set-TestMsiTableDataUInt $Bytes ($Index + 4) ($At - $Section) 4
      switch ($Field.Key) {
        '1' {
          Set-TestMsiTableDataUInt $Bytes $At 2 4
          Set-TestMsiTableDataUInt $Bytes ($At + 4) $Field.Value 2
          $At += 8
        }
        '15' {
          Set-TestMsiTableDataUInt $Bytes $At 3 4
          Set-TestMsiTableDataUInt $Bytes ($At + 4) $Field.Value 4
          $At += 8
        }
        default {
          $Text = [Text.Encoding]::ASCII.GetBytes($Field.Value + [char]0)
          Set-TestMsiTableDataUInt $Bytes $At 30 4
          Set-TestMsiTableDataUInt $Bytes ($At + 4) $Text.Length 4
          $Text.CopyTo($Bytes, $At + 8)
          $At += 8 + (($Text.Length + 3) -band (-bnot 3))
        }
      }
      $Index += 8
    }
    Set-TestMsiTableDataUInt $Bytes $Section ($At - $Section) 4
    return , ([byte[]]$Bytes[0..($At - 1)])
  }

  function New-TestMsiSnapshotMember ([string]$PropertyValueColumn = 'Value') {
    $Prerequisite = 'ISSetupPrerequisites'
    $FeaturePrerequisite = 'ISFeatureSetupPrerequisites'
    $Names = @('Property', $Prerequisite, $FeaturePrerequisite, 'Unrelated')
    $Schema = @(
      @('Property', 1, 'Property', 0x2D48), @('Property', 2, $PropertyValueColumn, 0x1F00)
      @($Prerequisite, 1, $Prerequisite, 0x2D48), @($Prerequisite, 2, 'ISBuildSourcePath', 0x1D00)
      @($Prerequisite, 3, 'Order', 0x1502), @($Prerequisite, 4, 'ISSetupLocation', 0x1502), @($Prerequisite, 5, 'ISReleaseFlags', 0x1D00)
      @($FeaturePrerequisite, 1, 'Feature_', 0x2D26), @($FeaturePrerequisite, 2, 'ISSetupPrerequisites_', 0x2D48)
      , @('Unrelated', 1, 'Value', 0x2D48)
    )
    $Strings = @($Names + @(foreach ($Column in $Schema) { $Column[2] }) +
      @('ProductName', 'Snapshot Fixture', 'requirement.prq', 'source.prq', 'MainFeature') | Select-Object -Unique)
    $Catalog = New-TestMsiTableDataCatalog -Names $Names -ColumnRows $Schema -Strings $Strings
    $Id = $Catalog.Ids
    # These streams contain one row each. 0x8003 is an authored integer 3, and zero is NULL.
    $Streams = [ordered]@{
      '_StringPool'                    = $Catalog.Pool
      '_StringData'                    = $Catalog.StringData
      '_Tables'                        = $Catalog.Tables
      '_Columns'                       = $Catalog.Columns
      'Property'                       = [byte[]]@($Id['ProductName'], 0, $Id['Snapshot Fixture'], 0)
      $Prerequisite                    = [byte[]]@($Id['requirement.prq'], 0, $Id['source.prq'], 0, 3, 0x80, 0, 0, 0, 0)
      $FeaturePrerequisite             = [byte[]]@($Id['MainFeature'], 0, $Id['requirement.prq'], 0)
      ([char]5 + 'SummaryInformation') = New-TestMsiSnapshotSummary
    }
    $Slot = 0
    $Entries = @(
      @{ Name = 'Root Entry'; Start = 5; Size = 1024 }
      foreach ($Stream in $Streams.GetEnumerator()) {
        @{ Name = $Stream.Key; Start = $Slot; Data = $Stream.Value; LiteralName = ($Stream.Key[0] -eq [char]5) }
        $Slot += [int][Math]::Ceiling($Stream.Value.Length / 64)
      }
      @{ Name = 'Unrelated'; Start = 15; Size = 4096 }
    )
    if ($Slot -gt 16) { throw 'Synthetic snapshot streams exceed the mini stream.' }
    New-TestMsiTableDataCompoundMember -Entries $Entries
  }

  function ConvertTo-MsiSnapshotTestRowJson ($Row) {
    $Names = [string[]]$Row.PSObject.Properties.Name
    [Array]::Sort($Names, [StringComparer]::Ordinal)
    $Values = [ordered]@{}
    foreach ($Name in $Names) { $Values[$Name] = $Row.$Name }
    ConvertTo-Json -InputObject $Values -Compress -Depth 4
  }

  function ConvertTo-MsiSnapshotTestSetJson ($Values, [switch]$Rows) {
    $Sorted = [string[]]@(foreach ($Value in $Values) {
        if ($Rows -and $null -ne $Value) { ConvertTo-MsiSnapshotTestRowJson $Value }
        else { ConvertTo-Json -InputObject $Value -Compress }
      })
    [Array]::Sort($Sorted, [StringComparer]::Ordinal)
    ConvertTo-Json -InputObject $Sorted -Compress
  }

  function Assert-MsiSnapshotTestValues ($Actual, $Expected, [string]$Field, [switch]$Rows) {
    (ConvertTo-MsiSnapshotTestSetJson $Actual -Rows:$Rows) | Should -BeExactly (ConvertTo-MsiSnapshotTestSetJson $Expected -Rows:$Rows) -Because $Field
  }

  function Assert-MsiSnapshotTestScope ($Result) {
    $Result.EvidenceScope | Should -BeExactly 'BaseDatabase'
    ($Result.TransformsApplied -is [bool]) | Should -BeTrue
    $Result.TransformsApplied | Should -BeFalse
    ($Result.RequestedTables -is [string[]]) | Should -BeTrue
    Assert-MsiSnapshotTestValues $Result.RequestedTables $RequestedTables 'requested tables'
    ($Result.ReadTables -is [string[]]) | Should -BeTrue
  }
}

Describe 'Portable MSI static snapshot' {
  It 'projects present rows and metadata, leaves absent row sets empty, and does not read unrelated data' {
    $Member = New-TestMsiSnapshotMember
    $Offset = 29
    $Wrapped = [byte[]]::new($Offset + $Member.Bytes.Length + 31)
    $Member.Bytes.CopyTo($Wrapped, $Offset)
    $Stream = [Dumplings.Tests.MsiTableDataReadGuard]::new($Wrapped, $Offset, $Offset + $Member.RegularStreamsOffset)
    try {
      $Stream.Position = 7
      $Result = Get-MsiStaticSnapshot -Stream $Stream -Offset $Offset -Length $Member.Bytes.Length
      $Result.Status | Should -BeExactly 'Complete' -Because $Result.Diagnostic
      $Result.Reason | Should -BeNullOrEmpty
      $Result.Diagnostic | Should -BeNullOrEmpty
      $Result.EvidenceOnly | Should -BeTrue
      Assert-MsiSnapshotTestScope $Result
      Assert-MsiSnapshotTestValues $Result.ReadTables @('Property', 'ISSetupPrerequisites', 'ISFeatureSetupPrerequisites') 'only present requested tables were read'
      $Result.BytesRead | Should -Be $Stream.BytesRead
      $Result.BytesRead | Should -BeGreaterThan 0
      $Stream.Position | Should -Be 7
      $Stream.CanRead | Should -BeTrue

      $Snapshot = $Result.Snapshot
      ($Snapshot.Properties -is [hashtable]) | Should -BeTrue
      $Snapshot.Properties['productname'] | Should -BeExactly 'Snapshot Fixture'
      Assert-MsiSnapshotTestValues $Snapshot.Tables @('Property', 'ISSetupPrerequisites', 'ISFeatureSetupPrerequisites', 'Unrelated') 'persistent tables'
      foreach ($Field in $RowSets) {
        if ($Field -like 'InstallShield*') { continue }
        ($Snapshot.$Field -is [array]) | Should -BeTrue -Because $Field
        $Snapshot.$Field.Count | Should -Be 0 -Because $Field
      }
      $Snapshot.InstallShieldPrerequisiteRows.Count | Should -Be 1
      $Prerequisite = $Snapshot.InstallShieldPrerequisiteRows[0]
      $Expected = [pscustomobject]@{ Name = 'requirement.prq'; BuildSourcePath = 'source.prq'; Order = '3'; SetupLocation = ''; ReleaseFlags = '' }
      (ConvertTo-MsiSnapshotTestRowJson $Prerequisite) | Should -BeExactly (ConvertTo-MsiSnapshotTestRowJson $Expected)
      $Snapshot.InstallShieldFeaturePrerequisiteRows.Count | Should -Be 1
      $Feature = $Snapshot.InstallShieldFeaturePrerequisiteRows[0]
      $Expected = [pscustomobject]@{ Feature = 'MainFeature'; Name = 'requirement.prq' }
      (ConvertTo-MsiSnapshotTestRowJson $Feature) | Should -BeExactly (ConvertTo-MsiSnapshotTestRowJson $Expected)
      $Snapshot.SummaryInfo.Template | Should -BeExactly 'Intel;1033'
      $Snapshot.SummaryInfo.CreatingApp | Should -BeExactly 'Fixture builder'
      $Snapshot.SummaryInfo.Comments | Should -BeExactly 'Fixture comment'
      $Snapshot.SummaryInfo.WordCount | Should -BeOfType ([int])
      $Snapshot.SummaryInfo.WordCount | Should -Be 2
      ($Snapshot.BinaryNames -is [string[]]) | Should -BeTrue
      $Snapshot.BinaryNames.Count | Should -Be 0 -Because 'Binary is absent'
    } finally { $Stream.Dispose() }
  }

  It 'withholds the entire snapshot for <Failure> and preserves the caller stream' -ForEach @(
    @{ Failure = 'a malformed selected table'; ExpectedReason = 'Malformed'; DamageTable = $true }
    @{ Failure = 'an incompatible selected table schema'; ExpectedReason = 'InvalidSchema'; BadSchema = $true }
    @{ Failure = 'an exhausted read budget'; ExpectedReason = 'LimitExceeded'; Limited = $true }
    @{ Failure = 'a truncated MSI member'; ExpectedReason = 'Truncated'; Truncated = $true }
    @{ Failure = 'a Windows Installer patch root'; ExpectedReason = 'NotMsi'; RootClsid = '000c1086-0000-0000-c000-000000000046' }
    @{ Failure = 'a Windows Installer transform root'; ExpectedReason = 'NotMsi'; RootClsid = '000c1082-0000-0000-c000-000000000046' }
    @{ Failure = 'an unknown compound storage root'; ExpectedReason = 'NotMsi'; RootClsid = '00000000-0000-0000-0000-000000000000' }
    @{ Failure = 'an unknown container signature'; ExpectedReason = 'NotMsi'; BadSignature = $true }
    @{ Failure = 'malformed compound storage allocation'; ExpectedReason = 'Malformed'; BadFat = $true }
  ) {
    $Member = New-TestMsiSnapshotMember -PropertyValueColumn ($BadSchema ? 'Other' : 'Value')
    if ($DamageTable) {
      Set-TestMsiTableDataUInt $Member.Bytes $Member.SizeOffsets['ISFeatureSetupPrerequisites'] 3 4
    }
    if ($RootClsid) { ([guid]$RootClsid).ToByteArray().CopyTo($Member.Bytes, $Member.RootClsidOffset) }
    if ($BadSignature) { Set-TestMsiTableDataUInt $Member.Bytes 0 0 4 }
    if ($BadFat) { Set-TestMsiTableDataUInt $Member.Bytes 44 ([uint32]::MaxValue) 4 }
    $Length = if ($Truncated) { 3072 } else { $Member.Bytes.Length }
    $Splat = if ($Limited) { @{ MaximumReadBytes = 512 } } else { @{} }
    $Stream = [Dumplings.Tests.MsiTableDataReadGuard]::new($Member.Bytes, 0, [Math]::Min($Length, $Member.RegularStreamsOffset))
    try {
      $Stream.Position = 73
      $Result = Get-MsiStaticSnapshot -Stream $Stream -Length $Length @Splat
      $Result.Status | Should -BeExactly 'Incomplete'
      $Result.Reason | Should -BeExactly $ExpectedReason
      $Result.Diagnostic | Should -Not -BeNullOrEmpty
      $Result.EvidenceOnly | Should -BeTrue
      Assert-MsiSnapshotTestScope $Result
      ($null -eq $Result.Snapshot) | Should -BeTrue
      $Result.ReadTables.Count | Should -Be 0
      $Result.BytesRead | Should -Be $Stream.BytesRead
      if ($Limited) { $Result.BytesRead | Should -Be 512 }
      $Stream.Position | Should -Be 73
      $Stream.CanRead | Should -BeTrue
    } finally { $Stream.Dispose() }
  }
}

Describe 'Portable MSI snapshot parity with native Windows Installer' -Skip:(-not $IsWindows) {
  BeforeAll {
    Import-Module (Join-Path $Plugins 'Installer.Toolkit/Libraries/Infrastructure/Runtime.psm1') -ErrorAction Stop
    Import-Module (Join-Path $MsiModule 'MSI.psm1') -ErrorAction Stop

    function Get-TestNativeMsiSnapshot ([string]$Path) {
      $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Path, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
      try {
        $Native = Get-MsiStaticTableInfo -Database $Database
        $Summary = $Database.SummaryInfo
        try {
          $ScalarSummary = [ordered]@{}
          foreach ($Field in $SummaryFields) { $ScalarSummary[$Field] = $Summary.$Field }
          $Native.SummaryInfo = [pscustomobject]$ScalarSummary
        } finally { if ($Summary -is [IDisposable]) { $Summary.Dispose() } }
        # Literal DTF queries also check aliases and coercion without relying on the shared projector.
        [pscustomobject]@{
          Snapshot         = $Native
          Components       = @(Get-MsiQueryRow -Database $Database -Query 'SELECT `Component`, `Directory_`, `KeyPath`, `Attributes` FROM `Component`' -FieldNames Component, Directory, KeyPath, Attributes)
          ExecuteSequence  = @(Get-MsiQueryRow -Database $Database -Query 'SELECT `Action`, `Condition`, `Sequence` FROM `InstallExecuteSequence`' -FieldNames Action, Condition, Sequence)
          AuthoredRegistry = @(Get-MsiQueryRow -Database $Database -Query 'SELECT `Registry`, `Root`, `Key`, `Name`, `Value`, `Component_` FROM `Registry`' -FieldNames Registry, Root, OriginalKey, Name, OriginalValue, Component)
        }
      } finally { $Database.Dispose() }
    }
  }

  It 'matches the native raw projection for <FileName>' -ForEach @(
    @{ FileName = 'ScreenToGif-2.43.2-x64.msi'; Present = @('LaunchConditionRows'); Absent = @('ExtensionRows', 'ProgIdRows', 'VerbRows', 'MimeRows') }
    @{ FileName = 'Cisco.NetworkRecordingPlayer.x86.msi'; Present = @('ExtensionRows', 'ProgIdRows', 'VerbRows'); Absent = @('LaunchConditionRows', 'MimeRows') }
    @{ FileName = 'BoxDrive-2.51.234.msi'; Present = @('ExtensionRows', 'ProgIdRows', 'VerbRows', 'MimeRows'); Absent = @() }
    @{ FileName = 'Tulip Player Setup.msi'; Present = @('ComponentRows', 'DirectoryRows'); Absent = @() }
  ) {
    $Path = Resolve-DumplingsTestFixturePath (Resolve-DumplingsTestFixtureCatalogPath $FileName)
    if (!(Test-Path -LiteralPath $Path -PathType Leaf)) { Set-ItResult -Skipped -Because "Missing offline fixture: $Path"; return }
    $Pin = Get-Content -LiteralPath "$Path.fixture.json" -Raw -ErrorAction Stop | ConvertFrom-Json
    (Get-DumplingsTestFixtureHash -Path $Path) | Should -BeExactly $Pin.Sha256
    (Get-Item -LiteralPath $Path).Length | Should -Be $Pin.Length
    $Oracle = Get-TestNativeMsiSnapshot $Path
    $Native = $Oracle.Snapshot
    $Stream = [IO.File]::OpenRead($Path)
    try {
      $Stream.Position = 127
      $Managed = Get-MsiStaticSnapshot -Stream $Stream
      $Managed.Status | Should -BeExactly 'Complete' -Because $Managed.Diagnostic
      $Managed.EvidenceOnly | Should -BeTrue
      $Managed.BytesRead | Should -BeLessThan $Stream.Length
      $Stream.Position | Should -Be 127
      $Stream.CanRead | Should -BeTrue
      $Snapshot = $Managed.Snapshot
      Assert-MsiSnapshotTestValues $Snapshot.PSObject.Properties.Name $Native.PSObject.Properties.Name 'snapshot fields'
      Assert-MsiSnapshotTestValues $Snapshot.Properties.Keys $Native.Properties.Keys 'property names'
      foreach ($Key in $Native.Properties.Keys) {
        $Snapshot.Properties[$Key] | Should -BeOfType ([string]) -Because $Key
        $Snapshot.Properties[$Key] | Should -BeExactly $Native.Properties[$Key] -Because $Key
      }
      foreach ($Field in 'Tables', 'BinaryNames') { Assert-MsiSnapshotTestValues $Snapshot.$Field $Native.$Field $Field }
      foreach ($Field in $RowSets) { Assert-MsiSnapshotTestValues $Snapshot.$Field $Native.$Field $Field -Rows }
      Assert-MsiSnapshotTestValues $Snapshot.ComponentRows $Oracle.Components 'literal Component query' -Rows
      $Execute = @($Snapshot.SequenceRows | Where-Object Table -CEQ 'InstallExecuteSequence' | Select-Object Action, Condition, Sequence)
      Assert-MsiSnapshotTestValues $Execute $Oracle.ExecuteSequence 'literal InstallExecuteSequence query' -Rows
      $AuthoredRegistry = @($Snapshot.RegistryRows | Select-Object Registry, Root, OriginalKey, Name, OriginalValue, Component)
      Assert-MsiSnapshotTestValues $AuthoredRegistry $Oracle.AuthoredRegistry 'literal Registry query' -Rows
      if ($FileName -eq 'Cisco.NetworkRecordingPlayer.x86.msi') {
        $Row = $Snapshot.RegistryRows | Where-Object Registry -CEQ 'Registry1'
        $Row.OriginalKey | Should -BeExactly 'SOFTWARE\Microsoft\Windows\CurrentVersion\UnInstall\[ProductCode]'
        $Row.Key | Should -BeExactly 'SOFTWARE\Microsoft\Windows\CurrentVersion\UnInstall\{4780A7B1-D4A1-9C6D-B913-A2051188CA1A}'
        $Row.OriginalValue | Should -BeExactly '[INSTALLDIR]webex\[WEBEXDIR]\atres.dll,-2098'
        $Row.Value | Should -BeExactly '[INSTALLDIR]webex\500\atres.dll,-2098'
      }
      foreach ($Field in $Present) { $Snapshot.$Field.Count | Should -BeGreaterThan 0 -Because $Field }
      foreach ($Field in $Absent) { $Snapshot.$Field.Count | Should -Be 0 -Because $Field }
      $Snapshot.SummaryInfo.WordCount | Should -BeOfType ([int])
      foreach ($Field in $SummaryFields) {
        $Snapshot.SummaryInfo.$Field | Should -BeExactly $Native.SummaryInfo.$Field -Because "SummaryInfo.$Field"
      }
    } finally { $Stream.Dispose() }
  }
}
