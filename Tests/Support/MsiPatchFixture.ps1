# SPDX-License-Identifier: Apache-2.0
# Controlled metadata-only patches for the read-only native sequencing oracle.
# The paired transforms prove selection, not installable patch payload servicing.
function New-TestSequencePatch ($BasePath, $Path, $Families, [string[]]$Obsolete, [string]$Version = '1.0.0', [switch]$WithoutCompanion, [string]$ProductCode, [string]$Validation = 'Language, Product, UpdateVersion, UpgradeCode', [string]$CompanionName = '#Target') {
  $Changed = [IO.Path]::ChangeExtension($Path, '.updated.msi')
  $Mst = [IO.Path]::ChangeExtension($Path, '.mst')
  [IO.File]::Copy($BasePath, $Changed)
  Edit-TestTransformDatabase $Changed {
    param($Db)
    $Db.Execute('UPDATE `Zulu` SET `Caption` = ''patched'' WHERE `Id` = 1')
    $Db.Execute(('UPDATE `Property` SET `Value` = ''{0}'' WHERE `Property` = ''ProductVersion''' -f $Version))
    if ($ProductCode) { $Db.Execute(('UPDATE `Property` SET `Value` = ''{0}'' WHERE `Property` = ''ProductCode''' -f $ProductCode)) }
  }
  New-TestStandaloneTransform $BasePath $Changed $Mst -Validation $Validation
  New-TestTransformDatabase $Path
  if ($null -ne $Families) {
    Edit-TestTransformDatabase $Path {
      param($Db)
      $Db.Execute('CREATE TABLE `MsiPatchSequence` (`PatchFamily` CHAR(72) NOT NULL, `ProductCode` CHAR(38), `Sequence` CHAR(72) NOT NULL, `Attributes` SHORT PRIMARY KEY `PatchFamily`, `ProductCode`)')
      foreach ($Family in $Families) {
        $Row = [Microsoft.Deployment.WindowsInstaller.Record]::new(4)
        try {
          $Row[1] = $Family.Name
          if ($Family.Product) { $Row[2] = $Family.Product }
          $Row[3] = $Family.Sequence
          $Row[4] = $Family.Attributes ?? 0
          $Db.Execute('INSERT INTO `MsiPatchSequence` (`PatchFamily`, `ProductCode`, `Sequence`, `Attributes`) VALUES (?, ?, ?, ?)', $Row)
        } finally { $Row.Dispose() }
      }
    }
  }
  [Dumplings.Tests.CompoundStorage]::PackTransform($Mst, $Path, 'Target', $true)
  if (!$WithoutCompanion) { [Dumplings.Tests.CompoundStorage]::PackTransform($Mst, $Path, $CompanionName, $true) }
  $Code = [guid]::NewGuid().ToString('B').ToUpperInvariant()
  $Summary = [Microsoft.Deployment.WindowsInstaller.SummaryInfo]::new($Path, $true)
  try {
    $Summary.Template = '{9AC77279-50AA-4707-829B-81BDCE847294}'
    $Summary.RevisionNumber = $Code + ($Obsolete -join '')
    $Summary.LastSavedBy = $WithoutCompanion ? ':Target' : (':Target;:' + $CompanionName)
    $Summary.WordCount = 3
    $Summary.Persist()
  } finally { $Summary.Dispose() }
  return $Code
}
