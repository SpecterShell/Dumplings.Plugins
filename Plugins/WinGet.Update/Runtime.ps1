#Requires -Version 7.6
# SPDX-License-Identifier: Apache-2.0

New-DumplingsModuleConfigurationDefinition -ModulePath (Join-Path $PSScriptRoot 'Libraries/WinGet/WinGetManifestUpdate.psm1')
