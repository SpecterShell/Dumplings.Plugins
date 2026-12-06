# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

. (Join-Path $PSScriptRoot 'Libraries/ConvertFrom-SquirrelReleases.ps1')

Export-ModuleMember -Function ConvertFrom-SquirrelReleases
