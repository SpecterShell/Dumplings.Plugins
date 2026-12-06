# SPDX-License-Identifier: Apache-2.0

. (Get-NativeInstallerFamilyInitializerPath) -ManifestPath (Join-Path $PSScriptRoot 'Installer.PaquetBuilder.psd1')
Export-ModuleMember -Function New-NativeInstallerFamilyPlugin
