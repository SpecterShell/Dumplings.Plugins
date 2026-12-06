# SPDX-License-Identifier: Apache-2.0
# Full typed database evidence for writer controls. No installer actions execute.
function Read-TestMsiDatabaseEvidence ($Path, [switch]$OmitSummaryHash) {
  $Db = [Microsoft.Deployment.WindowsInstaller.Database]::new($Path, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
  try {
    $Tables = @(foreach ($Name in $Db.ExecuteStringQuery('SELECT `Name` FROM `_Tables`') | Sort-Object -CaseSensitive) {
        $Types = @($Db.ExecuteQuery(('SELECT `Type` FROM `_Columns` WHERE `Table` = ''{0}'' ORDER BY `Number`' -f $Name)))
        $View = $Db.OpenView(('SELECT * FROM `{0}`' -f $Name))
        try {
          $Columns = @($View.Columns | ForEach-Object { [ordered]@{ Name = $_.Name; Type = $_.ColumnDefinitionString } })
          $View.Execute()
          $Rows = @(while ($Record = $View.Fetch()) {
              try {
                $Values = @(for ($c = 1; $c -le $Record.FieldCount; $c++) {
                    if ($Record.IsNull($c)) { $null }
                    elseif (($Types[$c - 1] -band 0x0fff) -eq 0x0900) {
                      $Payload = $Record.GetStream($c)
                      try { [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Payload)) } finally { $Payload.Dispose() }
                    } elseif ($Types[$c - 1] -band 0x0800) { $Record.GetString($c) }
                    else { $Record.GetInteger($c) }
                  })
                ConvertTo-Json -InputObject $Values -Compress
              } finally { $Record.Dispose() }
            })
          [ordered]@{ Name = $Name; Columns = $Columns; Rows = @($Rows | Sort-Object -CaseSensitive) }
        } finally { $View.Dispose() }
      })
    $Streams = @(foreach ($Name in $Db.ExecuteStringQuery('SELECT `Name` FROM `_Streams`') | Sort-Object -CaseSensitive) {
        if ($OmitSummaryHash -and $Name -ceq ([string][char]5 + 'SummaryInformation')) { continue }
        $Record = [Microsoft.Deployment.WindowsInstaller.Record]::new(1)
        $Record[1] = $Name
        $View = $Db.OpenView('SELECT `Data` FROM `_Streams` WHERE `Name` = ?')
        try {
          $View.Execute($Record)
          $Value = $View.Fetch()
          try {
            $Stream = $Value.GetStream(1)
            try { [ordered]@{ Name = $Name; Hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Stream)) } }
            finally { $Stream.Dispose() }
          } finally { $Value.Dispose() }
        } finally { $View.Dispose(); $Record.Dispose() }
      })
    [ordered]@{ Tables = $Tables; Streams = $Streams } | ConvertTo-Json -Depth 8 -Compress
  } finally { $Db.Dispose() }
}
