# SPDX-License-Identifier: GPL-3.0-or-later
# NSIS command interpreter and virtual system-effect simulation.
# Instructor Registry plug-in stack and registry semantics are grounded in the
# published v4.2 source: https://nsis.sourceforge.io/Registry_plug-in
# electron-builder payload names and architecture selection:
# https://github.com/electron-userland/electron-builder/blob/master/packages/app-builder-lib/templates/nsis/include/extractAppPackage.nsh

if ($DumplingsDefaultParameterValues) { $PSDefaultParameterValues = $DumplingsDefaultParameterValues }

# The original parser kept format constants and the simulator in one script scope. Import the
# format layer as a nested dependency and copy its documented NSIS constants into this module's
# script scope so existing `$Script:NSIS_*` lookups remain deterministic after the split.
$FormatModule = Import-Module (Join-Path $PSScriptRoot 'NSISFormat.psm1') -PassThru
foreach ($Entry in $FormatModule.ExportedVariables.GetEnumerator()) {
  Set-Variable -Scope Script -Name $Entry.Key -Value $Entry.Value.Value
}

$Script:NSISStringReaderLoaded = $false

. (Join-Path $PSScriptRoot 'NSISSimulation.State.ps1')
. (Join-Path $PSScriptRoot 'NSISSimulation.Runtime.ps1')
. (Join-Path $PSScriptRoot 'NSISSimulation.Projection.ps1')

Export-ModuleMember -Function *
