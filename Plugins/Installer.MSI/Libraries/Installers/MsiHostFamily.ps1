# SPDX-License-Identifier: MIT

$PartialPath = Join-Path $PSScriptRoot 'MSIPartial.psm1'
$PartialModule = Import-Module $PartialPath -Scope Local -PassThru -ErrorAction Stop
$PartialCommand = $PartialModule.ExportedFunctions['Get-MsiPartialInspection']
[pscustomobject]@{
  Id                = 'msi'
  Aliases           = @('wix', 'Windows Installer')
  PartialInspection = @{
    Fields = @('Properties', 'SummaryInformation')
    Invoke = { param($Stream, $Options) & $PartialCommand -Stream $Stream @Options }.GetNewClosure()
  }
  Probe             = {
    param($Path)

    $Database = $null
    try {
      # The native reader validates MSI storage, not just the CFB signature.
      # Read the product identity from its logical table to exclude non-product databases.
      $Database = [Microsoft.Deployment.WindowsInstaller.Database]::new($Path, [Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::ReadOnly)
      if ($Database.IsTablePersistent('Property')) {
        $ProductCode = $Database.ExecutePropertyQuery('ProductCode')
        if ([guid]::TryParseExact($ProductCode, 'B', [ref][guid]::Empty)) {
          return @{ Applicability = 'match'; Role = 'outer'; Context = [pscustomobject]@{ ProductCode = $ProductCode } }
        }
      }
    } catch [Microsoft.Deployment.WindowsInstaller.InstallerException] {
      # The read-only open rejects incompatible storage with ERROR_OPEN_FAILED or ERROR_INSTALL_PACKAGE_INVALID.
      if ($null -ne $Database -or $_.Exception.ErrorCode -notin 110, 1620) { throw }
    } finally {
      if ($null -ne $Database) { $Database.Close() }
    }
    return @{ Applicability = 'mismatch' }
  }
  Operations        = @{
    Inspect = {
      param($Path, $Options)
      MSI\Get-MsiInstallerInfo -Path ([WildcardPattern]::Escape($Path)) @Options
    }
  }
}
