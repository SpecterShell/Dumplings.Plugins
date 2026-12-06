# SPDX-License-Identifier: Apache-2.0

. (Get-NativeInstallerFamilyInitializerPath) -ManifestPath (Join-Path $PSScriptRoot 'Installer.ActualInstaller.psd1')
Export-ModuleMember -Function New-NativeInstallerFamilyPlugin
