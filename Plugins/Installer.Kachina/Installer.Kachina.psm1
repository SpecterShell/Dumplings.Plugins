# SPDX-License-Identifier: Apache-2.0

. (Get-NativeInstallerFamilyInitializerPath) -ManifestPath (Join-Path $PSScriptRoot 'Installer.Kachina.psd1')
Export-ModuleMember -Function New-NativeInstallerFamilyPlugin
