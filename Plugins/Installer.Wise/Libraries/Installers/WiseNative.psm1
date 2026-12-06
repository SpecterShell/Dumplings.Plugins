# SPDX-License-Identifier: Apache-2.0

# DTF must see its cabinet assemblies before its package types are loaded.
Import-CabinetDependency
Import-Module (Join-Path $PSScriptRoot 'Wise.psm1') -Scope Local -ErrorAction Stop

Export-ModuleMember -Function Test-WiseInstaller, Get-WiseInfo, Expand-WiseInstaller
