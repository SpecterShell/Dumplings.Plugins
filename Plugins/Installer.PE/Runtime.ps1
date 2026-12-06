#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

$SetDefaultsCmd = Get-Command -Name Set-InstallerPEDefaults -ErrorAction Stop

@{
  Apply = {
    param($Context, $Config)
    $SetCmd = $SetDefaultsCmd
    $null = $Context.Effect({
        param($Ctx)
        $UndoCmd = $SetCmd
        $Previous = & $UndoCmd -Configuration $Config
        {
          param($UndoCtx)
          $null = & $UndoCmd -Configuration $Previous
        }.GetNewClosure()
      }.GetNewClosure())
  }.GetNewClosure()
}
