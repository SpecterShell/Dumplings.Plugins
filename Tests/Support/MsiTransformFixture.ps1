# SPDX-License-Identifier: Apache-2.0
# Native database construction and inspection helpers. They never install a product.

function Set-TestSummaryCodePage ($Summary, [int]$CodePage) {
  if (!('Dumplings.Tests.SummaryCodePage' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace Dumplings.Tests {
    public static class SummaryCodePage {
        [DllImport("msi.dll", CharSet = CharSet.Unicode)]
        private static extern uint MsiSummaryInfoSetPropertyW(uint handle, uint property, uint type, int value, IntPtr time, string text);
        public static void Set(IntPtr handle, int value) {
            uint error = MsiSummaryInfoSetPropertyW((uint)handle.ToInt64(), 1, 2, value, IntPtr.Zero, null);
            if (error != 0) throw new InvalidOperationException("Cannot set native summary code page: " + error);
        }
    }
}
'@
  }
  # DTF exposes Int16, but the native setter takes a positive code-page integer.
  [Dumplings.Tests.SummaryCodePage]::Set($Summary.Handle, $CodePage)
}

function Edit-TestTransformDatabase ($Path, [scriptblock]$Edit) {
  $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Path, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::Transact)
  try {
    & $Edit $Database
    $Database.Commit()
  } finally { $Database.Dispose() }
}

function Add-TestTransformStream ($Database, [string]$Name, [byte[]]$Bytes) {
  $Payload = [IO.MemoryStream]::new($Bytes, $false)
  $Record = [Microsoft.Deployment.WindowsInstaller.Record]::new(2)
  try {
    $Record[1] = $Name
    $Record.SetStream(2, $Payload)
    $Database.Execute('INSERT INTO `_Streams` (`Name`, `Data`) VALUES (?, ?)', $Record)
  } finally { $Record.Dispose(); $Payload.Dispose() }
}

function Add-TestTransformBinaryRow ($Database, [string]$Name, [byte[]]$Bytes = @(17, 27, 0, 9)) {
  $Payload = [IO.MemoryStream]::new($Bytes, $false)
  $Record = [Microsoft.Deployment.WindowsInstaller.Record]::new(2)
  try {
    $Record[1] = $Name
    $Record.SetStream(2, $Payload)
    $Database.Execute('INSERT INTO `Binary` (`Name`, `Data`, `Label`) VALUES (?, ?, ''old'')', $Record)
  } finally { $Record.Dispose(); $Payload.Dispose() }
}

function New-TestTransformDatabase ($Path, [int]$CodePage = 1252, [switch]$EmptyZulu) {
  $Idt = [IO.Path]::ChangeExtension($Path, '.idt')
  [IO.File]::WriteAllText($Idt, "`r`n`r`n$CodePage`t_ForceCodepage`r`n", [Text.Encoding]::ASCII)
  $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Path, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::Create)
  try {
    $Database.Import($Idt)
    $Database.Execute('CREATE TABLE `Property` (`Property` CHAR(72) NOT NULL, `Value` CHAR(0) LOCALIZABLE PRIMARY KEY `Property`)')
    $Database.Execute('INSERT INTO `Property` (`Property`, `Value`) VALUES (''ProductCode'', ''{9AC77279-50AA-4707-829B-81BDCE847294}'')')
    $Database.Execute('INSERT INTO `Property` (`Property`, `Value`) VALUES (''UpgradeCode'', ''{B6D9EA91-2DE9-45E9-A6EE-30C16556971E}'')')
    $Database.Execute('INSERT INTO `Property` (`Property`, `Value`) VALUES (''ProductVersion'', ''1.0.0'')')
    $Database.Execute('INSERT INTO `Property` (`Property`, `Value`) VALUES (''ProductLanguage'', ''1033'')')
    $Database.Execute('INSERT INTO `Property` (`Property`, `Value`) VALUES (''ProductName'', ''Original fixture'')')
    $Database.Execute('CREATE TABLE `Sample` (`Code` CHAR(12) NOT NULL, `Sequence` SHORT NOT NULL, `Count` SHORT, `Score` LONG, `Label` CHAR(64) PRIMARY KEY `Code`, `Sequence`)')
    $Database.Execute('INSERT INTO `Sample` (`Code`, `Sequence`, `Count`, `Score`, `Label`) VALUES (''edit'', 7, 3, 140000, ''retained'')')
    $Database.Execute('INSERT INTO `Sample` (`Code`, `Sequence`, `Label`) VALUES (''drop'', 0, ''shared'')')
    $Database.Execute('CREATE TABLE `Zulu` (`Id` SHORT NOT NULL, `Caption` CHAR(64) PRIMARY KEY `Id`)')
    if (!$EmptyZulu) {
      $Database.Execute('INSERT INTO `Zulu` (`Id`, `Caption`) VALUES (1, ''old'')')
      $Database.Execute('INSERT INTO `Zulu` (`Id`, `Caption`) VALUES (2, ''shared'')')
    }
    $Database.Execute('CREATE TABLE `Binary` (`Name` CHAR(72) NOT NULL, `Data` OBJECT NOT NULL, `Label` CHAR(20) PRIMARY KEY `Name`)')
    Add-TestTransformBinaryRow $Database 'existing'
    Add-TestTransformStream $Database 'Payload' ([byte[]]@(100, 29, 0, 3))
    $Database.Commit()
  } finally { $Database.Dispose(); [IO.File]::Delete($Idt) }
  $Summary = [Microsoft.Deployment.WindowsInstaller.SummaryInfo]::new($Path, $true)
  try {
    Set-TestSummaryCodePage $Summary $CodePage
    $Summary.Template = 'Intel;1033'
    $Summary.RevisionNumber = '{EAB19913-5048-4B9E-AACE-490DBA1ECC79}'
    $Summary.PageCount = 200
    $Summary.Persist()
  } finally { $Summary.Dispose() }
}

function New-TestStandaloneTransform ($BasePath, $ChangedPath, $TransformPath, [switch]$WithoutSummary, $ErrorPolicy = 'None', $Validation = 'Language, Product, UpdateVersion, UpgradeCode') {
  $Base = [Microsoft.Deployment.WindowsInstaller.Database]::new($BasePath, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
  $Changed = [Microsoft.Deployment.WindowsInstaller.Database]::new($ChangedPath, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
  try {
    $Changed.GenerateTransform($Base, $TransformPath) | Should -BeTrue
    if (!$WithoutSummary) {
      $Changed.CreateTransformSummaryInfo($Base, $TransformPath, $ErrorPolicy, $Validation)
    }
  } finally { $Changed.Dispose(); $Base.Dispose() }
}

function Add-TestNullableTransformTable ($Path, [switch]$RequireGroup) {
  Edit-TestTransformDatabase $Path {
    param($Db)
    $GroupType = $RequireGroup ? 'CHAR(12) NOT NULL' : 'CHAR(12)'
    $Db.Execute(('CREATE TABLE `Nullable` (`Group` {0}, `Id` LONG NOT NULL, `Kind` SHORT, `Label` CHAR(64), `Score` LONG PRIMARY KEY `Group`, `Id`, `Kind`)' -f $GroupType))
    $Db.Execute('INSERT INTO `Nullable` (`Group`, `Id`, `Label`) VALUES (''named'', 1, ''named sibling'')')
    if (!$RequireGroup) {
      $Db.Execute('INSERT INTO `Nullable` (`Id`, `Label`, `Score`) VALUES (1, ''old'', 42)')
      $Db.Execute('INSERT INTO `Nullable` (`Id`, `Label`) VALUES (2, ''drop'')')
      $Db.Execute('INSERT INTO `Nullable` (`Id`, `Kind`, `Label`) VALUES (1, 0, ''zero sibling'')')
    }
  }
}

function New-TestNullableTransform ($BasePath, $ChangedPath, $TransformPath, $ErrorPolicy = 'None') {
  Add-TestNullableTransformTable $BasePath
  [IO.File]::Copy($BasePath, $ChangedPath, $true)
  Edit-TestTransformDatabase $ChangedPath {
    param($Db)
    $Db.Execute('UPDATE `Nullable` SET `Label` = ''new'' WHERE `Group` IS NULL AND `Id` = 1 AND `Kind` IS NULL')
    $Db.Execute('DELETE FROM `Nullable` WHERE `Group` IS NULL AND `Id` = 2 AND `Kind` IS NULL')
    $Db.Execute('INSERT INTO `Nullable` (`Id`, `Label`) VALUES (3, ''added'')')
    $Db.Execute('UPDATE `Zulu` SET `Caption` = ''side edit'' WHERE `Id` = 1')
  }
  New-TestStandaloneTransform $BasePath $ChangedPath $TransformPath -ErrorPolicy $ErrorPolicy
}

function Read-TestTransformTables ($Path, [switch]$IncludeNullable) {
  $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Path, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
  try {
    $Result = [ordered]@{}
    $Tables = @('Property', 'Sample', 'Zulu')
    if ($IncludeNullable) { $Tables += 'Nullable' }
    foreach ($Table in $Tables) {
      $Width = @{ Property = 2; Sample = 5; Zulu = 2; Nullable = 5 }[$Table]
      $Cells = @($Database.ExecuteQuery(('SELECT * FROM `{0}`' -f $Table)))
      # The writer and native engine may reuse different string IDs. Compare complete
      # logical rows by key rather than the storage order returned by a native query.
      $Rows = for ($i = 0; $i -lt $Cells.Count; $i += $Width) {
        , $Cells[$i..($i + $Width - 1)]
      }
      $Result[$Table] = @($Rows | Sort-Object -CaseSensitive -Property { $_[0] }, { if ($Table -cin 'Sample', 'Nullable') { $_[1] } }, { if ($Table -ceq 'Nullable') { $_[2] } })
    }
    ConvertTo-Json $Result -Depth 6 -Compress
  } finally { $Database.Dispose() }
}

function Read-TestPreservedStreams ($Path) {
  $Stream = [IO.File]::OpenRead($Path)
  try {
    $Hashes = foreach ($Name in 'Payload', 'Binary.existing', ([char]5 + 'SummaryInformation')) {
      $Target = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
      $null = Export-MsiStream -Stream $Stream -Name $Name -DestinationPath $Target
      (Get-FileHash -LiteralPath $Target).Hash
    }
    $Hashes -join ','
  } finally { $Stream.Dispose() }
}

function Invoke-TestTransformFailure ($FailurePattern) {
  $SourceHash = (Get-FileHash -LiteralPath $Source).Hash
  $TransformHash = (Get-FileHash -LiteralPath $Mst).Hash
  { [Dumplings.WindowsInstaller.Partial.MsiSafeWriter]::ApplyTransform($Source, $Destination, $Mst) } | Should -Throw $FailurePattern
  $Destination | Should -Not -Exist
  @(Get-ChildItem -LiteralPath $CaseDirectory -Filter '.dumplings-msi-*.tmp' -Force) | Should -HaveCount 0
  (Get-FileHash -LiteralPath $Source).Hash | Should -BeExactly $SourceHash
  (Get-FileHash -LiteralPath $Mst).Hash | Should -BeExactly $TransformHash
}

function Read-TestBinaryEvidence ($Path) {
  $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Path, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
  try {
    $View = $Database.OpenView('SELECT `Name`, `Data`, `Label` FROM `Binary` ORDER BY `Name`')
    try {
      $View.Execute()
      $Rows = while ($Record = $View.Fetch()) {
        try {
          $Payload = $Record.GetStream(2)
          try { [ordered]@{ Name = $Record.GetString(1); Label = $Record.GetString(3); Hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Payload)) } }
          finally { $Payload.Dispose() }
        } finally { $Record.Dispose() }
      }
      [ordered]@{ Rows = @($Rows | Sort-Object -Property { $_.Name } -CaseSensitive); Streams = @($Database.ExecuteStringQuery('SELECT `Name` FROM `_Streams`') | Sort-Object -CaseSensitive) } | ConvertTo-Json -Depth 5 -Compress
    } finally { $View.Dispose() }
  } finally { $Database.Dispose() }
}
