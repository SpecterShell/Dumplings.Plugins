#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

New-DumplingsModuleConfigurationDefinition -ModulePath (Join-Path $PSScriptRoot 'Libraries/WinGet/WinGetManifestUpdate.psm1')
