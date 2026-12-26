#Requires -Version 7.6
# SPDX-License-Identifier: MIT

Import-Module (Join-Path $PSScriptRoot 'MSIPartial.psm1') -Scope Local -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'MSIAnalysis.psm1') -Scope Local -ErrorAction Stop

# Resolve helper commands once per module load rather than re-importing modules on every MSI inspection.
$Script:MsiInstallShieldScriptCommand = $null
$Script:MsiChromiumUpdaterCommand = $null
$Script:MsiExportStreamCommand = Get-Command Export-MsiStream -ErrorAction Stop

function Get-MsiManagedEnricherCommands {
  if ($null -eq $Script:MsiInstallShieldScriptCommand) {
    $Script:MsiInstallShieldScriptCommand = Get-Command -Name Get-MsiInstallShieldEmbeddedScriptInfo -ErrorAction Ignore
  }
  if ($null -eq $Script:MsiChromiumUpdaterCommand) {
    $Script:MsiChromiumUpdaterCommand = Get-Command -Name Get-MsiChromiumEnterpriseInfoFromStaticTableInfo -ErrorAction Ignore
  }
}

function Get-MsiManagedInstallerInfo {
  <#
  .SYNOPSIS
    Inspect a base MSI without loading Windows Installer or executing payloads.
  .PARAMETER Path
    Literal filesystem path to the MSI. The resolved source file is opened read-only and closed.
  .PARAMETER Stream
    Caller-owned readable, seekable stream. It remains open and each reader restores its position.
  .PARAMETER Offset
    Byte offset of a known MSI member inside Stream.
  .PARAMETER Length
    MSI member length in bytes. Defaults to the remaining stream length after Offset.
  .PARAMETER MaximumReadBytes
    Logical read budget for the metadata snapshot. A transport must separately bound network work.
  .PARAMETER MaximumBinaryBytes
    Maximum bytes copied per selected binary stream. The signature reader uses at most 16 MiB.
    Temporary selected streams are deleted after use. No complete MSI copy is made.
  .OUTPUTS
    The Get-MsiInstallerInfo metadata contract, based on the untransformed database.
    Malformed or unsupported evidence throws. Does not apply transforms or patches.
  #>
  [CmdletBinding(DefaultParameterSetName = 'Path')]
  param(
    [Parameter(Mandatory, Position = 0, ValueFromPipeline, ParameterSetName = 'Path')][string]$Path,
    [Parameter(Mandatory, Position = 0, ParameterSetName = 'Stream')][IO.Stream]$Stream,
    [Parameter(ParameterSetName = 'Stream')][ValidateRange(0, [long]::MaxValue)][long]$Offset = 0,
    [Parameter(ParameterSetName = 'Stream')][ValidateRange(0, [long]::MaxValue)][long]$Length,
    [ValidateRange(1, 33554432)][int]$MaximumReadBytes = [int](Get-MsiReaderDefaults).MaximumReadBytes,
    [ValidateRange(1, 134217728)][long]$MaximumBinaryBytes = [long](Get-MsiReaderDefaults).StreamExportMaximumBytes
  )

  process {
    $owned = $null
    $sourcePath = $null
    if ($PSCmdlet.ParameterSetName -ceq 'Path') {
      $file = Get-Item -LiteralPath $Path -ErrorAction Stop
      if ($file -isnot [IO.FileInfo]) { throw 'Expected a filesystem MSI file.' }
      $sourcePath = $file.FullName
      $owned = $Stream = [IO.File]::OpenRead($sourcePath)
    }
    try {
      $arguments = @{ Stream = $Stream; Offset = $Offset }
      if ($PSBoundParameters.ContainsKey('Length')) { $arguments.Length = $Length }
      $result = Get-MsiStaticSnapshot @arguments -MaximumReadBytes $MaximumReadBytes
      if ($result.Status -cne 'Complete') { throw "Managed MSI inspection is incomplete ($($result.Reason)): $($result.Diagnostic)" }
      $exporter = $Script:MsiExportStreamCommand
      $exportBinary = {
        param($Name, $DestinationPath, $MaximumBytes)
        $limit = [Math]::Min([long]$MaximumBytes, $MaximumBinaryBytes)
        & $exporter @arguments -Name "Binary.$Name" -DestinationPath $DestinationPath -MaximumBytes $limit -MaximumReadBytes ($limit + 32MB)
      }.GetNewClosure()
      $readStream = {
        param($Name)
        $temporary = Join-Path ([IO.Path]::GetTempPath()) ([IO.Path]::GetRandomFileName())
        try {
          $limit = [Math]::Min(16MB, $MaximumBinaryBytes)
          $exported = & $exporter @arguments -Name $Name -DestinationPath $temporary -MaximumBytes $limit -MaximumReadBytes ($limit + 32MB) -AllowMissing
          if (!$exported) { return $null }
          # Chromium owns the returned stream; DeleteOnClose releases its selected temporary member.
          [IO.FileStream]::new($temporary, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read, 65536, [IO.FileOptions]::DeleteOnClose)
        } catch {
          if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary -Force }
          throw
        }
      }.GetNewClosure()
      Get-MsiManagedEnricherCommands
      $scriptCommand = $Script:MsiInstallShieldScriptCommand
      $chromiumCommand = $Script:MsiChromiumUpdaterCommand
      $inspectScript = {
        param($snapshot, $actions)
        if ($null -ne $scriptCommand) {
          & $scriptCommand -StaticTableInfo $snapshot -ScriptActions $actions -ExportBinary $exportBinary -ErrorAction Stop
        }
      }.GetNewClosure()
      $inspectChromium = {
        param($snapshot)
        $Enricher = if (Get-Command -Name Get-InstallerMsiEnricher -ErrorAction Ignore) {
          Get-InstallerMsiEnricher -Kind 'ChromiumEnterprise'
        } else { $null }
        if ($null -ne $Enricher) {
          & $Enricher @{
            StaticTableInfo = $snapshot
            ReadStream      = $readStream
          }
        } elseif ($null -ne $chromiumCommand) {
          & $chromiumCommand -StaticTableInfo $snapshot -ReadStream $readStream -ErrorAction Stop
        }
      }.GetNewClosure()
      Get-MsiInspectionFromStaticSnapshot -StaticTableInfo $result.Snapshot -InspectScript $inspectScript -InspectChromium $inspectChromium -Path $sourcePath -ErrorAction Stop
    } finally { ${owned}?.Dispose() }
  }
}

Export-ModuleMember -Function Get-MsiManagedInstallerInfo
