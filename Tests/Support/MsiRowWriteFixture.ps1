# SPDX-License-Identifier: Apache-2.0
# Native database construction and reads are independent oracles, never installation.

function New-RowWriteDatabase ([string]$Path, [int]$CodePage = 1252) {
  $Idt = [IO.Path]::ChangeExtension($Path, '.idt')
  [IO.File]::WriteAllText($Idt, "`r`n`r`n$CodePage`t_ForceCodepage`r`n", [Text.Encoding]::ASCII)
  $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Path, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::CreateDirect)
  try {
    $Database.Import($Idt)
    $Database.Execute('CREATE TABLE `Sample` (`Group` CHAR(12) NOT NULL, `Id` LONG NOT NULL, `Small` SHORT, `Label` CHAR(0), `Required` CHAR(4) NOT NULL PRIMARY KEY `Group`, `Id`)')
    $Database.Execute('CREATE TABLE `Other` (`Id` SHORT NOT NULL, `Caption` CHAR(0) PRIMARY KEY `Id`)')
    $Database.Execute('INSERT INTO `Sample` (`Group`, `Id`, `Small`, `Label`, `Required`) VALUES (''group'', 1, -7, ''shared'', ''stay'')')
    $Database.Execute('INSERT INTO `Sample` (`Group`, `Id`, `Small`, `Label`, `Required`) VALUES (''group'', 3, NULL, ''solo'', ''stay'')')
    $Database.Execute('INSERT INTO `Other` (`Id`, `Caption`) VALUES (1, ''shared'')')
    $Database.Commit()
  } finally { $Database.Dispose(); [IO.File]::Delete($Idt) }
}

function Read-NativeRows ([string]$Path, [string]$Sql = 'SELECT `Group`, `Id`, `Small`, `Label`, `Required` FROM `Sample` ORDER BY `Group`, `Id`') {
  $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Path, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
  try {
    $View = $Database.OpenView($Sql)
    try {
      $View.Execute()
      while ($Record = $View.Fetch()) {
        try {
          , @(for ($i = 1; $i -le $Record.FieldCount; $i++) {
              if ($Record.IsNull($i)) { $null }
              elseif ($i -in 2, 3) { $Record.GetInteger($i) }
              else { $Record.GetString($i) }
            })
        } finally { $Record.Dispose() }
      }
    } finally { $View.Dispose() }
  } finally { $Database.Dispose() }
}

function Read-ManagedRows ([string]$Path) {
  $Stream = [IO.File]::OpenRead($Path)
  try { Get-MsiTableData -Stream $Stream -Table Sample, Other }
  finally { $Stream.Dispose() }
}
